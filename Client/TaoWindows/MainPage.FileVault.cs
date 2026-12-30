using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace TaoWindows;

public sealed partial class MainPage
{
    private CancellationTokenSource _fileVaultCancellation = new();
    private TaoFileVaultSession? _fileVaultSession;
    private Task? _fileVaultWork;
    private ToggleSwitch? _fileVaultToggle;
    private TextBlock? _fileVaultProgress;
    private TextBlock? _fileVaultExplanation;
    private bool _updatingFileVaultToggle;

    private void ResetFileVault()
    {
        _fileVaultCancellation.Cancel(); _fileVaultCancellation.Dispose(); _fileVaultCancellation = new();
        _fileVaultSession = null; _fileVaultWork = null;
        UpdateFileVaultControls();
    }
    private TaoFileVaultSession? EnsureFileVaultSession()
    {
        if (_fileVaultSession is not null) return _fileVaultSession;
        if (_identity is null || _publicIdentity is null || _server is null) return null;
        var identity = _identity;
        var own = _publicIdentity;
        var server = _server;
        var store = _localStore;
        var device = _identityStore.DeviceId;
        var token = _fileVaultCancellation.Token;
        var scope = TaoStoreScope.Key(_identityStore.ServerUrl, own.AccountId + "|" + device);
        var operations = new TaoFileVaultOperations(
            server.GetFileVaultConfigurationAsync, server.GetFileVaultEnabledAsync, server.SetFileVaultEnabledAsync,
            cancellation => store.GetFileVaultCandidatesAsync(own.AccountId, cancellation), server.AddFileReaderAsync,
            async (vault, cancellation) => (await server.GetFileVaultAccountAsync(vault, cancellation)).EncryptionPublicKey,
            (vault, key, payload) =>
            {
                token.ThrowIfCancellationRequested();
                return TaoCore.CreateMessageEnvelopeJson(identity, device, vault, key, payload, "suppress");
            }, server.SendFileGrantEnvelopeAsync);
        var session = new TaoFileVaultSession(Path.Combine(_space.Folder, "file-vault", scope),
            own.AccountId, device, operations, token, seal: TaoLocalStoreKey.ForProcess(_space.Folder));
        session.Changed += () => DispatcherQueue.TryEnqueue(() =>
        {
            if (ReferenceEquals(session, _fileVaultSession)) UpdateFileVaultControls();
        });
        return _fileVaultSession = session;
    }
    private void KickFileVault(bool discover = false)
    {
        if (_fileVaultWork is { IsCompleted: false }) return;
        if (EnsureFileVaultSession() is { } session) _fileVaultWork = session.RefreshAsync(discover: discover);
    }
    private void OnLocalSavedForFileVault(PendingMessage pending)
    {
        // The successful local Saved-send callback is the ONLY ongoing intake. Never scan on poll.
        if (EnsureFileVaultSession() is { } session) _ = session.LocalSavedAsync(pending);
    }
    private void UpdateFileVaultControls()
    {
        var status = _fileVaultSession?.Status ?? new TaoFileVaultStatus();
        if (_fileVaultToggle is not null)
        {
            _updatingFileVaultToggle = true;
            try
            {
                _fileVaultToggle.IsOn = status.Enabled;
                _fileVaultToggle.Visibility = status.Configuration is null ? Visibility.Collapsed : Visibility.Visible;
                _fileVaultToggle.IsEnabled = status.Configuration is not null;
            }
            finally { _updatingFileVaultToggle = false; }
        }
        if (_fileVaultExplanation is not null)
        {
            _fileVaultExplanation.Visibility = status.Configuration is null ? Visibility.Collapsed : Visibility.Visible;
            _fileVaultExplanation.Text = string.Format(TaoFileVaultText.Get(TaoFileVaultText.Explanation), status.Configuration?.Label ?? "server");
        }
        if (_fileVaultProgress is not null)
            _fileVaultProgress.Text = status.Retrying ? TaoFileVaultText.Get("File access update will retry when connected.")
                : status.Enabled ? string.Format(TaoFileVaultText.Get("Files shared: {0}"), status.SharedCount) : "";
    }
    private void AddFileVaultSettings(StackPanel panel)
    {
        var session = EnsureFileVaultSession();
        var toggle = new ToggleSwitch
        {
            Header = new TextBlock { Text = TaoFileVaultText.Get("Allow the server to access files"), TextWrapping = TextWrapping.Wrap },
            IsEnabled = false, Visibility = Visibility.Collapsed
        };
        _fileVaultToggle = toggle;
        _fileVaultProgress = new TextBlock { TextWrapping = TextWrapping.Wrap };
        _fileVaultExplanation = new TextBlock { TextWrapping = TextWrapping.Wrap, Visibility = Visibility.Collapsed };
        toggle.Toggled += async (_, _) =>
        {
            if (_updatingFileVaultToggle || session is null || !ReferenceEquals(session, _fileVaultSession)) return;
            await GuardAsync(() => session.ChangeAsync(toggle.IsOn));
        };
        panel.Children.Add(toggle); panel.Children.Add(_fileVaultExplanation); panel.Children.Add(_fileVaultProgress);
        UpdateFileVaultControls();
    }
    private Task FillFileVaultSettingsAsync() => EnsureFileVaultSession()?.RefreshAsync(forceSwitch: true) ?? Task.CompletedTask;
}

internal static class TaoFileVaultText
{
    internal const string Explanation = "Files in Saved Messages become available to {0}: you can open them in the browser and show them to assistants. Your chats stay hidden from the server. Files already shared stay on the server when you turn this off.";
    internal static string Get(string text) => (System.Globalization.CultureInfo.CurrentUICulture.TwoLetterISOLanguageName, text) switch
    {
        ("ru", "Files") => "Файлы",
        ("uk", "Files") => "Файли",
        ("ru", "File cache · this device") => "Кэш файлов · это устройство",
        ("uk", "File cache · this device") => "Кеш файлів · цей пристрій",
        ("ru", "Allow the server to access files") => "Разрешить серверу доступ к файлам",
        ("uk", "Allow the server to access files") => "Дозволити серверу доступ до файлів",
        ("ru", Explanation) => "Файлы из Избранного станут доступны серверу {0}: их можно будет открыть в браузере и показать ассистентам. Переписка серверу по-прежнему не видна. Если выключить, уже переданные файлы останутся на сервере.",
        ("uk", Explanation) => "Файли зі Збережених повідомлень стануть доступні серверу {0}: їх можна буде відкрити в браузері та показати асистентам. Листування сервер, як і раніше, не бачить. Якщо вимкнути, вже передані файли залишаться на сервері.",
        ("ru", "Files shared: {0}") => "Передано файлов: {0}",
        ("uk", "Files shared: {0}") => "Передано файлів: {0}",
        ("ru", "File access update will retry when connected.") => "Предоставление доступа повторится после подключения.",
        ("uk", "File access update will retry when connected.") => "Надання доступу повториться після підключення.",
        _ => text
    };
}
