using System.Text.Json;

namespace TaoWindows;

internal sealed record TaoFileVaultStatus(TaoFileVaultConfiguration? Configuration = null,
    bool Enabled = false, bool Retrying = false, int SharedCount = 0, bool? Desired = null);

internal sealed record TaoFileVaultOperations(
    Func<CancellationToken, Task<TaoFileVaultConfiguration?>> Discover,
    Func<CancellationToken, Task<bool>> GetEnabled,
    Func<bool, CancellationToken, Task<bool>> SetEnabled,
    Func<CancellationToken, Task<IReadOnlyList<TaoStoredMessage>>> Backfill,
    Func<string, string, CancellationToken, Task<bool>> AddReader,
    Func<string, CancellationToken, Task<string>> RecipientKey,
    Func<string, string, string, string> Encrypt,
    Func<string, CancellationToken, Task> Send);

/// <summary>One account/server/device lifetime. All persistence/history and network work runs
/// on the pool, serialized together. Neither timer refresh nor config changes scan history.</summary>
internal sealed class TaoFileVaultSession
{
    internal sealed class State
    {
        public bool? Desired { get; set; }
        public bool BackfillRequested { get; set; }
        public bool Known { get; set; }
        public bool Enabled { get; set; }
        public Dictionary<string, TaoFileVaultJournal.Job> Intake { get; set; } = new();
    }
    private readonly string _root, _own, _device;
    // docs/client.md "Local store encryption": the intake and the journals hold file keys, so they are sealed
    // (file-vault/<scope>/preference, file-vault/<scope>/<vault>); only the ON/OFF intent stays plain.
    private readonly TaoLocalSeal? _seal;
    private readonly TaoFileVaultOperations _operations;
    private readonly CancellationToken _token;
    private readonly Func<long> _clock;
    private readonly SemaphoreSlim _gate = new(1, 1);
    private readonly SemaphoreSlim _intentPersistenceGate = new(1, 1);
    private readonly object _intentLock = new();
    private State? _state;
    private TaoFileVaultConfiguration? _configuration;
    private TaoFileVaultJournal? _journal;
    private string? _journalVault;
    private TaoFileVaultStatus _status = new();
    private long _nextDiscovery, _nextSwitch, _nextRetry;
    private int _intent = -1, _intentVersion;
    private bool _blocked;
    internal TaoFileVaultStatus Status => Volatile.Read(ref _status);
    internal event Action? Changed;
    internal TaoFileVaultSession(string root, string ownAccountId, string deviceId,
        TaoFileVaultOperations operations, CancellationToken token = default, Func<long>? clock = null, TaoLocalSeal? seal = null)
    {
        _root = root; _own = ownAccountId; _device = deviceId; _seal = seal;
        _operations = operations; _token = token; _clock = clock ?? (() => Environment.TickCount64);
    }
    private string StatePath => Path.Combine(_root, _seal is null ? "preference.json" : "preference.tsl");
    private string Purpose(string name) => "file-vault/" + Path.GetFileName(_root.TrimEnd(Path.DirectorySeparatorChar)) + "/" + name;
    private string IntentPath => Path.Combine(_root, "desired.json");
    private void Load()
    {
        if (_state is not null) return;
        var stored = _seal is null
            ? File.Exists(StatePath) ? File.ReadAllBytes(StatePath) : null
            : TaoSealedFile.ReadMigrating(_seal, StatePath, Path.Combine(_root, "preference.json"), Purpose("preference"));
        _state = stored is not null ? JsonSerializer.Deserialize<State>(stored)
            ?? throw new InvalidDataException("Invalid file vault preference.") : new();
        // This tiny write-ahead intent is independent of the network gate. An OFF action
        // is durable even while a preceding PUT/readers request is still in flight.
        if (File.Exists(IntentPath) && JsonSerializer.Deserialize<bool?>(File.ReadAllText(IntentPath)) is { } pending)
        { _state.Desired = pending; _state.BackfillRequested = pending; }
        lock (_intentLock)
        {
            if (_intentVersion == 0)
                Volatile.Write(ref _intent, _state.Desired is { } desired ? desired ? 1 : 0 : -1);
        }
    }
    private async Task PersistIntentAsync(int version, bool? desired)
    {
        await _intentPersistenceGate.WaitAsync(_token);
        try
        {
            lock (_intentLock) { if (_intentVersion != version) return; }
            TaoFileVaultPersistence.Save(IntentPath, desired);
        }
        finally { _intentPersistenceGate.Release(); }
    }
    private void Save()
    {
        if (_seal is null) TaoFileVaultPersistence.Save(StatePath, _state!);
        else TaoSealedFile.Write(_seal, StatePath, Purpose("preference"), JsonSerializer.SerializeToUtf8Bytes(_state!));
    }
    private void Publish(bool retrying = false)
    {
        var intent = Volatile.Read(ref _intent);
        var next = new TaoFileVaultStatus(_configuration,
            intent >= 0 ? intent == 1 : _state?.Enabled == true,
            retrying, _journal?.SharedCount ?? 0, intent >= 0 ? intent == 1 : null);
        if (next == Status) return;
        Volatile.Write(ref _status, next); Changed?.Invoke();
    }
    private bool CanGrant() => !_token.IsCancellationRequested && Volatile.Read(ref _intent) != 0
        && _state?.Enabled == true && !_blocked && _configuration is not null;
    private TaoFileVaultJournal Journal()
    {
        var vault = _configuration!.AccountId;
        if (_journal is null || _journalVault != vault)
        {
            var name = TaoStoreScope.Key("vault", vault);
            _journal = new TaoFileVaultJournal(Path.Combine(_root, name + (_seal is null ? ".json" : ".tsl")), _seal, Purpose(name));
            _journalVault = vault;
        }
        return _journal;
    }
    // Setting OFF blocks the current batch immediately, even while this action waits for the gate.
    // The desired value is persisted before any PUT; failed PUTs are never replaced by a GET.
    internal Task ChangeAsync(bool enabled)
    {
        int version;
        lock (_intentLock)
        {
            version = ++_intentVersion;
            Volatile.Write(ref _intent, enabled ? 1 : 0);
        }
        return Task.Run(async () =>
        {
            try { await PersistIntentAsync(version, enabled); }
            catch (OperationCanceledException) when (_token.IsCancellationRequested) { return; }
            catch (Exception) { Publish(retrying: true); return; }
            await ExecuteAsync(async () =>
            {
                if (version != Volatile.Read(ref _intentVersion)) return;
                _state!.Desired = enabled;
                _state.BackfillRequested = enabled;
                if (!enabled) _state.Intake.Clear();
                Save(); Publish();
                _nextRetry = 0;
                await RunAsync(forceSwitch: false, discover: false);
            });
        });
    }
    internal Task RefreshAsync(bool discover = false, bool forceSwitch = false) =>
        ExecuteAsync(() => RunAsync(forceSwitch, discover));

    internal Task LocalSavedAsync(PendingMessage pending) => ExecuteAsync(async () =>
    {
        if (pending.IsSelfSync || pending.ContactId != _own || Volatile.Read(ref _intent) == 0
            || (_state!.Known && !_state.Enabled && Volatile.Read(ref _intent) != 1)) return;
        using var envelope = JsonDocument.Parse(pending.EnvelopeJson);
        var wire = envelope.RootElement;
        // Only the callback of this device's own Saved send can enter ongoing intake.
        if (wire.GetProperty("sender_account_id").GetString() != _own
            || wire.GetProperty("recipient_account_id").GetString() != _own
            || wire.GetProperty("sender_device_id").GetString() != _device) return;
        var jobs = pending.Attachments.Where(a => a.Blob is not null).Select(a =>
            new TaoFileVaultJournal.Job(a with { Data = "" }, pending.MessageId,
                TaoTimestamp.Milliseconds(wire.GetProperty("sent_at").GetInt64()))).ToList();
        if (jobs.Count == 0) return;
        foreach (var job in jobs) job.Attachment.Blob!.Validate();
        if (_configuration is not null) Journal().EnqueueJobs(jobs, _own);
        else
        {
            var changed = false;
            foreach (var job in jobs) changed |= _state.Intake.TryAdd(job.Attachment.Blob!.FileId, job);
            if (changed) Save();
        }
        await RunAsync(forceSwitch: false, discover: false);
    });

    private Task ExecuteAsync(Func<Task> work) => Task.Run(async () =>
    {
        try
        {
            await _gate.WaitAsync(_token);
            try { _token.ThrowIfCancellationRequested(); Load(); await work(); }
            finally { _gate.Release(); }
        }
        catch (OperationCanceledException) when (_token.IsCancellationRequested) { }
        catch (Exception)
        {
            _nextRetry = _clock() + 60_000;
            Publish(retrying: true); // Includes HttpClient timeouts, not just HTTP errors.
        }
    });

    private async Task RunAsync(bool forceSwitch, bool discover)
    {
        var now = _clock();
        if (!discover && !forceSwitch && now < _nextRetry) { Publish(retrying: true); return; }
        if (discover || now >= _nextDiscovery)
        {
            _configuration = await _operations.Discover(_token);
            _token.ThrowIfCancellationRequested();
            _nextDiscovery = now + 300_000;
            if (_configuration?.AccountId != _journalVault) { _journal = null; _journalVault = null; }
        }
        if (_configuration is null) { Publish(_state!.Desired is not null); return; }
        var desired = _state!.Desired;
        if (desired is not null)
        {
            var version = Volatile.Read(ref _intentVersion);
            var confirmed = await _operations.SetEnabled(desired.Value, _token);
            _token.ThrowIfCancellationRequested();
            if (confirmed != desired) throw new InvalidDataException(TaoText.Get("vault_not_confirmed"));
            _state.Known = true; _state.Enabled = confirmed;
            // A newer UI action already blocks grants; let it persist/PUT when it takes this gate.
            bool stale;
            lock (_intentLock)
            {
                stale = version != _intentVersion;
                if (!stale) { _state.Desired = null; Volatile.Write(ref _intent, -1); }
            }
            Save();
            if (stale) { Publish(); return; }
            await PersistIntentAsync(version, null);
            _nextSwitch = now + 60_000; _blocked = false;
        }
        else if (forceSwitch || now >= _nextSwitch)
        {
            var enabled = await _operations.GetEnabled(_token);
            _token.ThrowIfCancellationRequested();
            _nextSwitch = now + 60_000;
            if (!_state.Known || enabled != _state.Enabled)
            { _state.Known = true; _state.Enabled = enabled; Save(); }
            _blocked = false;
        }
        _nextRetry = 0;
        if (!CanGrant())
        {
            if (_state.Intake.Count != 0 && !_state.Enabled) { _state.Intake.Clear(); Save(); }
            Publish(); return;
        }
        var journal = Journal();
        if (_state.Intake.Count != 0)
        { journal.EnqueueJobs(_state.Intake.Values, _own); _state.Intake.Clear(); Save(); }
        if (_state.BackfillRequested)
        {
            var history = await _operations.Backfill(_token);
            _token.ThrowIfCancellationRequested();
            if (!CanGrant()) { Publish(); return; }
            journal.Enqueue(history, _own);
            _state.BackfillRequested = false; Save();
        }
        Publish();
        if (journal.PendingCount == 0) return;
        var config = _configuration;
        var key = await _operations.RecipientKey(config.AccountId, _token);
        _token.ThrowIfCancellationRequested();
        try
        {
            await journal.FlushAsync(() => Task.FromResult(CanGrant()),
                id => _operations.AddReader(id, config.AccountId, _token),
                payload => _operations.Encrypt(config.AccountId, key, payload),
                envelope => _operations.Send(envelope, _token), _token.ThrowIfCancellationRequested,
                _ => Publish());
        }
        catch (HttpRequestException error) when (error.StatusCode == System.Net.HttpStatusCode.Forbidden)
        {
            // Stop this entire batch. Do not skip a file or keep sending against stale config.
            _blocked = true; _nextDiscovery = now + 60_000; _nextSwitch = now + 60_000;
            throw;
        }
        Publish();
    }
}

internal static class TaoFileVaultSettingsDialog
{
    internal static Task ShowAsync(Func<Task> show, Func<Task> fill)
    {
        var shown = show(); // Show first; never await optional discovery before displaying settings.
        _ = FillAsync(fill);
        return shown;
    }
    private static async Task FillAsync(Func<Task> fill)
    {
        try { await fill(); } catch (Exception) { /* Optional settings cannot break offline cache UI. */ }
    }
}
