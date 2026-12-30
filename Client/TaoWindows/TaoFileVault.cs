using System.Text.Json;
using System.Text.Json.Serialization;

namespace TaoWindows;

internal sealed record TaoFileVaultConfiguration(
    [property: JsonPropertyName("account_id")] string AccountId,
    [property: JsonPropertyName("label")] string Label);
internal sealed record TaoFileVaultPreference([property: JsonPropertyName("enabled")] bool Enabled);

internal sealed class TaoFileVaultRequestException(System.Net.HttpStatusCode status, string? code)
    : HttpRequestException(TaoText.Get("vault_failed", (int)status, code ?? "unknown"), null, status)
{
    internal string? ErrorCode => code;
}

internal static class TaoFileGrant
{
    internal static bool IsHidden(string plaintext)
    {
        try
        {
            using var json = JsonDocument.Parse(plaintext);
            return json.RootElement.ValueKind == JsonValueKind.Object && json.RootElement.TryGetProperty("kind", out var kind)
                && kind.ValueKind == JsonValueKind.String && kind.GetString() == "tao-silence-file-grant";
        }
        catch (JsonException) { return false; }
    }
    internal static TaoFileVaultConfiguration? Advertised(JsonElement info)
    {
        if (!info.TryGetProperty("capabilities", out var capabilities) || capabilities.ValueKind != JsonValueKind.Array
            || !capabilities.EnumerateArray().Any(value => value.ValueKind == JsonValueKind.String && value.GetString() == "file-vault")
            || !info.TryGetProperty("file_vault", out var config) || config.ValueKind != JsonValueKind.Object) return null;
        var result = config.Deserialize<TaoFileVaultConfiguration>();
        return result is not null && !string.IsNullOrWhiteSpace(result.AccountId) ? result with { Label = result.Label ?? "server" } : null;
    }
}

/// <summary>Only file keys/metadata, scoped by account/server/device/vault. No account keys.</summary>
internal sealed class TaoFileVaultJournal
{
    internal sealed record Job(TaoMessageAttachmentPayload Attachment, string SourceMessageId, long SavedAt, string? Envelope = null)
    {
        internal string Payload() => JsonSerializer.Serialize(new
        {
            version = "v1", kind = "tao-silence-file-grant", quiet = true,
            attachment = Attachment, source = "saved", source_message_id = SourceMessageId, saved_at = SavedAt
        });
    }
    internal sealed class State
    {
        public Dictionary<string, Job> Pending { get; set; } = new();
        public HashSet<string> Completed { get; set; } = new();
        public HashSet<string> Skipped { get; set; } = new();
    }
    private readonly string _path;
    private readonly TaoLocalSeal? _seal;
    private readonly string? _purpose;
    private readonly State _state;
    internal int SharedCount => _state.Completed.Count;
    internal int PendingCount => _state.Pending.Count;
    /**
     * With <paramref name="seal"/>, <paramref name="path"/> is the sealed journal (.tsl) and a plaintext one beside it
     * (.json) is converted on load; a sealed journal that does not open starts empty and the backfill fills it again.
     */
    internal TaoFileVaultJournal(string path, TaoLocalSeal? seal = null, string? purpose = null)
    {
        _path = path; _seal = seal; _purpose = purpose;
        if (seal is not null && string.IsNullOrEmpty(purpose)) throw new ArgumentException("A sealed journal needs its purpose.");
        var stored = seal is null
            ? File.Exists(path) ? File.ReadAllBytes(path) : null
            : TaoSealedFile.ReadMigrating(seal, path, Path.ChangeExtension(path, ".json"), purpose!);
        _state = stored is not null ? JsonSerializer.Deserialize<State>(stored) ?? throw new InvalidDataException("Invalid file grant journal.") : new();
    }
    internal void Enqueue(IEnumerable<TaoStoredMessage> messages, string ownAccountId)
    {
        var changed = false;
        foreach (var message in messages.OrderBy(message => TaoTimestamp.Milliseconds(message.SentAt)))
        {
            if (message.ContactId != ownAccountId || message.Direction != "outgoing" || message.Status is "pending" or TaoOutbox.FailedStatus) continue;
            foreach (var attachment in message.Attachments ?? [])
            {
                if (attachment.Blob is not { } blob) continue;
                blob.Validate();
                if (_state.Pending.ContainsKey(blob.FileId) || _state.Completed.Contains(blob.FileId) || _state.Skipped.Contains(blob.FileId)) continue;
                _state.Pending[blob.FileId] = new(attachment with { Data = "" }, message.ClientMessageId ?? message.TransportMessageId ?? message.MessageId, TaoTimestamp.Milliseconds(message.SentAt));
                changed = true;
            }
        }
        if (changed) Save();
    }
    internal void EnqueueJobs(IEnumerable<Job> jobs, string ownAccountId) => Enqueue(jobs.Select(job =>
        new TaoStoredMessage(job.SourceMessageId, ownAccountId, "outgoing", "", job.SavedAt, null, "sent",
            ClientMessageId: job.SourceMessageId, Attachments: [job.Attachment])), ownAccountId);

    internal async Task FlushAsync(Func<Task<bool>> enabled, Func<string, Task<bool>> addReader,
        Func<string, string> encrypt, Func<string, Task> send, Action validate, Action<int>? progress = null)
    {
        foreach (var id in _state.Pending.Keys.Order(StringComparer.Ordinal).ToList())
        {
            validate();
            if (!await enabled()) return;
            validate();
            var job = _state.Pending[id];
            // A file in parts is every part's reader (docs/protocol.md "Big files in parts").
            var added = true;
            foreach (var fileId in job.Attachment.Blob?.FileIds ?? [id])
            {
                if (!await addReader(fileId)) { added = false; break; }
                validate();
            }
            if (!added)
            {
                validate(); _state.Pending.Remove(id); _state.Skipped.Add(id); Save(); continue;
            }
            validate();
            if (job.Envelope is null)
            {
                job = job with { Envelope = encrypt(job.Payload()) };
                _state.Pending[id] = job; Save(); // Stable transport id before network side effect.
            }
            if (!await enabled()) return;
            validate();
            await send(job.Envelope!);
            validate();
            _state.Pending.Remove(id); _state.Completed.Add(id); Save();
            progress?.Invoke(SharedCount);
        }
    }
    private void Save()
    {
        if (_seal is null) TaoFileVaultPersistence.Save(_path, _state);
        else TaoSealedFile.Write(_seal, _path, _purpose!, JsonSerializer.SerializeToUtf8Bytes(_state));
    }
}

internal static class TaoFileVaultPersistence
{
    // Only called by the session's serialized thread-pool operations (also by smoke tests).
    internal static void Save<T>(string path, T state)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        var temporary = path + "." + Guid.NewGuid().ToString("N") + ".tmp";
        try
        {
            using (var stream = new FileStream(temporary, FileMode.CreateNew, FileAccess.Write, FileShare.None))
            {
                JsonSerializer.Serialize(stream, state); stream.Flush(flushToDisk: true);
            }
            File.Move(temporary, path, overwrite: true);
        }
        finally { if (File.Exists(temporary)) File.Delete(temporary); }
    }
}
