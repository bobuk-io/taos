using System.Text;
using System.Text.Json;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.Web.WebView2.Core;
using Windows.Graphics.Imaging;
using Windows.Storage.Streams;

namespace TaoWindows;

/** docs/client.md "Link previews" and "Account settings" on Windows: which rows have a card, the composer's strip, the YouTube player. */
public sealed partial class MainPage
{
    private const string HistoryReadState = "history-read";
    private static readonly TimeSpan DraftPreviewDelay = TimeSpan.FromMilliseconds(500);
    private static readonly Lazy<TaoLinkPreviewFetcher> PreviewFetcher = new(() => new TaoLinkPreviewFetcher(TaoGuardedConnection.Handler(), ShrinkPictureAsync));

    private TaoLinkPreviewCenter? _previews;
    private TaoLocalStore? _previewsStore;
    private HashSet<string> _noPreview = new(StringComparer.Ordinal);
    private bool _linkPreviewsOn = true;
    private bool _youTubeInApp = true;
    private bool _historyRead;
    /** The strips closed with ✕: the chat and the link it showed. Another first link brings the strip back. */
    private readonly Dictionary<string, string> _removedDraftLinks = new(StringComparer.Ordinal);
    private DispatcherQueueTimer? _draftPreviewTimer;
    private CancellationTokenSource? _draftPreviewWait;
    private string? _draftPreviewUrl;
    private Microsoft.UI.Xaml.Controls.WebView2? _youTubeView;
    private string? _youTubeAddress;

    private static string PreviewLanguage => System.Globalization.CultureInfo.CurrentUICulture.Name;

    /** This account's previews and settings; made once per opened store. */
    private async Task LoadPreviewsAsync()
    {
        var store = _localStore;
        if (store is null || ReferenceEquals(store, _previewsStore)) return;
        var held = await Task.Run(async () =>
            (NoPreview: await store.GetNoPreviewAsync(), Settings: await store.GetAccountSettingsAsync(), History: await store.GetStateAsync(HistoryReadState)));
        if (!ReferenceEquals(store, _localStore) || ReferenceEquals(store, _previewsStore)) return;
        if (_previews is not null) _previews.Changed -= DraftPreview_Changed;
        _previewsStore = store;
        _noPreview = held.NoPreview;
        _historyRead = held.History is not null;
        _previews = new TaoLinkPreviewCenter(
            key => Task.Run(() => store.GetPreviewAsync(key, NowMs())),
            (key, value) => Task.Run(() => store.SavePreviewAsync(key, value, NowMs())),
            () => Task.Run(() => store.ClearPreviewsAsync()),
            (url, pictureComing, cancel) => Task.Run(() => PreviewFetcher.Value.FetchAsync(url, PreviewLanguage, NowMs(), pictureComing, cancel)),
            url => Task.Run(() => PreviewFetcher.Value.PictureAsync(url, PreviewLanguage, default)),
            NowMs);
        _previews.Changed += DraftPreview_Changed;
        if (IsShown) TaoMarkdownView.Pictures = _previews;
        await ApplyAccountSettingsAsync(held.Settings);
    }

    private static long NowMs() => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();

    /** The entries as they stand now, from this PC or another device. */
    private async Task ApplyAccountSettingsAsync(IReadOnlyDictionary<string, TaoSettingEntry> entries)
    {
        _linkPreviewsOn = TaoAccountSettings.IsOn(entries, TaoAccountSettings.LinkPreviews);
        _youTubeInApp = TaoAccountSettings.IsOn(entries, TaoAccountSettings.YouTubeInApp);
        if (_previews is { } previews) await previews.SetAllowedAsync(_linkPreviewsOn, _historyRead);
        ShowPreviewsOnRows();
        UpdateDraftPreview();
    }

    /** The account's history was read here once since the account came to this PC: previews may be made. */
    private async Task NoteHistoryReadAsync()
    {
        if (_historyRead || !ReferenceEquals(_previewsStore, _localStore)) return;
        _historyRead = true;
        await _localStore.SetStateAsync(HistoryReadState, "1");
        if (_previews is { } previews) await previews.SetAllowedAsync(_linkPreviewsOn, _historyRead);
        ShowPreviewsOnRows();
    }

    /** A person's change in Settings: kept here, and every entry goes to the account's other devices through the outbox. */
    private async Task ChangeAccountSettingsAsync(params (string Key, bool Value)[] changes)
    {
        if (_identity is null || _publicIdentity is not { } own) return;
        var held = await _localStore.GetAccountSettingsAsync();
        var changed = new Dictionary<string, TaoSettingEntry>(held, StringComparer.Ordinal);
        foreach (var (key, value) in changes)
            if (TaoAccountSettings.IsOn(held, key) != value) changed[key] = TaoAccountSettings.Changed(held, key, value, NowMs(), _identityStore.DeviceId);
        if (changed.All(entry => held.GetValueOrDefault(entry.Key) == entry.Value)) return;
        var envelopeJson = TaoCore.CreateMessageEnvelopeJson(_identity, _identityStore.DeviceId, own.AccountId, own.EncryptionPublicKey,
            TaoAccountSettings.Payload(changed), "suppress");
        var envelope = JsonSerializer.Deserialize<MessageEnvelope>(envelopeJson, MessageJsonOptions)
            ?? throw new InvalidDataException("The Rust core returned an empty sync envelope.");
        await _localStore.SetAccountSettingsAsync(changed);
        await _localStore.EnqueueEnvelopeAsync(envelope.MessageId, own.AccountId, envelopeJson, envelope.SentAt, isSelfSync: true);
        _selfSyncDelegates = TaoAccountSettings.Delegates(changed);
        await ApplyAccountSettingsAsync(changed);
        await FlushQuietlyAsync();
    }

    /** A message whose sender asked for no preview; both its ids, on every copy. */
    private async Task NoteNoPreviewAsync(string plaintext, params string?[] messageIds)
    {
        if (!TaoLinkPreviewPayload.AsksNone(plaintext)) return;
        foreach (var id in messageIds)
        {
            if (string.IsNullOrEmpty(id) || !_noPreview.Add(id)) continue;
            await _localStore.SaveNoPreviewAsync(id);
        }
    }

    // ---- the rows ----

    private void ShowPreviewsOnRows()
    {
        if (_selectedContact?.AccountId is not { } chat) return;
        foreach (var message in ShownMessages) ShowPreview(chat, message);
    }

    /** Direct chats and Saved Messages only: never a group, We or the server's feed. */
    private void ShowPreview(string chatId, TaoMessageViewModel message) =>
        message.SetLinkPreview(_previews is { Allowed: true } previews && !TaoGroups.IsSharedChat(chatId) && !IsSystemFeed(chatId)
            && !_noPreview.Contains(message.MessageId) && (message.TransportMessageId is not { } transport || !_noPreview.Contains(transport))
                ? previews : null, OpenPreview);

    /** A card was pressed: <paramref name="play"/> for a video's picture, else the link outside. */
    private async void OpenPreview(string url, bool play) => await GuardAsync(async () =>
    {
        if (!play || !await TryPlayYouTubeAsync(url)) await Windows.System.Launcher.LaunchUriAsync(new Uri(url));
    });

    // ---- the composer's strip ----

    private void UpdateDraftPreview()
    {
        var chat = _selectedContact?.AccountId;
        var url = chat is not null && _previews is { Allowed: true } && !TaoGroups.IsSharedChat(chat) && !IsSystemFeed(chat)
            ? TaoLinkCandidate.First(ComposerBox.Text) : null;
        if (url is not null && _removedDraftLinks.GetValueOrDefault(chat!) == url) url = null;
        if (url == _draftPreviewUrl) return;
        _draftPreviewUrl = url;
        _draftPreviewWait?.Cancel();
        _draftPreviewWait = null;
        _draftPreviewTimer?.Stop();
        ShowDraftPreview();
        if (url is null) return;
        if (_draftPreviewTimer is null)
        {
            _draftPreviewTimer = DispatcherQueue.CreateTimer();
            _draftPreviewTimer.IsRepeating = false;
            _draftPreviewTimer.Tick += (_, _) =>
            {
                if (_draftPreviewUrl is not { } wanted || _previews is not { } previews) return;
                var wait = _draftPreviewWait = new CancellationTokenSource();
                _ = previews.LoadAsync(wanted, wait.Token);
            };
        }
        _draftPreviewTimer.Interval = DraftPreviewDelay;
        _draftPreviewTimer.Start();
    }

    private void DraftPreview_Changed(string url) { if (url == _draftPreviewUrl) ShowDraftPreview(); }

    private void ShowDraftPreview()
    {
        DraftPreviewStrip.Visibility = _draftPreviewUrl is null ? Visibility.Collapsed : Visibility.Visible;
        DraftPreviewPicture.Child = null;
        if (_draftPreviewUrl is not { } url) return;
        var preview = _previews?.Get(url);
        DraftPreviewHost.Text = TaoLinkCandidate.DisplayHost(url);
        DraftPreviewTitle.Text = preview?.Title ?? "";
        DraftPreviewProgress.IsActive = preview is null;
        DraftPreviewPicture.Child = preview?.Image is { } image ? TaoLinkPreviewCard.Picture(image, 36, 36) : new SymbolIcon(Symbol.Link);
    }

    private void DraftPreviewRemove_Click(object sender, RoutedEventArgs args)
    {
        if (_draftPreviewUrl is not { } url || _selectedContact is not { } contact) return;
        _removedDraftLinks[contact.AccountId] = url;
        UpdateDraftPreview();
        FocusComposer(ComposerBox);
    }

    /** Whether the message about to go asks for no preview; the ✕ is spent either way. */
    private bool TakeDraftPreviewRemoval(string chatId, string text) =>
        _removedDraftLinks.Remove(chatId, out var removed) && removed == TaoLinkCandidate.First(text);

    // ---- pictures ----

    /** At most <paramref name="side"/> px, made again as a JPEG; nothing of the original's bytes is kept. */
    private static async Task<TaoPreviewPicture?> ShrinkPictureAsync(byte[] source, uint side)
    {
        using var stream = await TaoMediaImages.ToStreamAsync(source);
        var decoder = await BitmapDecoder.CreateAsync(stream);
        if (decoder.PixelWidth is 0 or > 8000 || decoder.PixelHeight is 0 or > 8000) return null;
        // Decoded straight to the small size: a big picture never takes its full size in memory.
        var scale = Math.Min(1.0, side / (double)Math.Max(decoder.PixelWidth, decoder.PixelHeight));
        var transform = new BitmapTransform
        {
            ScaledWidth = Math.Max(1, (uint)Math.Round(decoder.PixelWidth * scale)),
            ScaledHeight = Math.Max(1, (uint)Math.Round(decoder.PixelHeight * scale)),
            InterpolationMode = BitmapInterpolationMode.Fant,
        };
        using var bitmap = await decoder.GetSoftwareBitmapAsync(BitmapPixelFormat.Bgra8, BitmapAlphaMode.Premultiplied, transform,
            ExifOrientationMode.RespectExifOrientation, ColorManagementMode.ColorManageToSRgb);
        using var small = new InMemoryRandomAccessStream();
        var encoder = await BitmapEncoder.CreateAsync(BitmapEncoder.PngEncoderId, small);
        encoder.SetSoftwareBitmap(bitmap);
        await encoder.FlushAsync();
        small.Seek(0);
        return new(await TaoMediaImages.EncodeJpegAsync(small, side), bitmap.PixelWidth, bitmap.PixelHeight);
    }

    // ---- the player ----

    /** Opens the app's player for a YouTube link while the account's switch is on; false: it goes outside. */
    private async Task<bool> TryPlayYouTubeAsync(string url)
    {
        if (!_youTubeInApp || _publicIdentity is null || TaoYouTubeLink.Parse(url) is not { } link) return false;
        CloseYouTube();
        var known = _previews?.Get(url);
        _youTubeAddress = link.WatchAddress;
        YouTubeTitle.Text = known?.Title ?? "YouTube";
        YouTubeAuthor.Text = known?.Author ?? "";
        YouTubeFailure.Visibility = Visibility.Collapsed;
        YouTubeOverlay.Visibility = Visibility.Visible;
        YouTubeCloseButton.Focus(FocusState.Programmatic);
        var view = new Microsoft.UI.Xaml.Controls.WebView2 { DefaultBackgroundColor = Microsoft.UI.Colors.Black };
        _youTubeView = view;
        YouTubeHost.Children.Add(view);
        try
        {
            // Private: no YouTube account, nothing kept between plays.
            var environment = await CoreWebView2Environment.CreateAsync();
            var options = environment.CreateCoreWebView2ControllerOptions();
            options.IsInPrivateModeEnabled = true;
            await view.EnsureCoreWebView2Async(environment, options);
        }
        catch (Exception)
        {
            if (ReferenceEquals(_youTubeView, view)) CloseYouTube();
            return false; // No web view here: the browser plays it.
        }
        if (!ReferenceEquals(_youTubeView, view)) return true; // Closed meanwhile.
        var core = view.CoreWebView2;
        core.Settings.AreDefaultContextMenusEnabled = false;
        core.Settings.AreDevToolsEnabled = false;
        core.Settings.AreHostObjectsAllowed = false;
        core.Settings.IsStatusBarEnabled = false;
        core.Settings.IsZoomControlEnabled = false;
        core.Settings.IsWebMessageEnabled = true;
        var page = Encoding.UTF8.GetBytes(TaoYouTubePlayer.Html(link));
        core.AddWebResourceRequestedFilter(TaoYouTubePlayer.Page + "*", CoreWebView2WebResourceContext.All);
        core.WebResourceRequested += (_, request) =>
        {
            request.Response = request.Request.Uri == TaoYouTubePlayer.Page
                ? core.Environment.CreateWebResourceResponse(new MemoryStream(page).AsRandomAccessStream(), 200, "OK",
                    "Content-Type: text/html; charset=utf-8\r\nCache-Control: no-store")
                : core.Environment.CreateWebResourceResponse(null, 404, "Not Found", "");
        };
        core.NavigationStarting += (_, navigation) => { if (navigation.Uri != TaoYouTubePlayer.Page) navigation.Cancel = true; };
        core.FrameNavigationStarting += (_, navigation) => { if (!TaoYouTubePlayer.FrameMayOpen(navigation.Uri)) navigation.Cancel = true; };
        core.PermissionRequested += (_, permission) => permission.State = CoreWebView2PermissionState.Deny;
        core.NewWindowRequested += async (_, window) =>
        {
            window.Handled = true;
            if (!window.IsUserInitiated || TaoLinkPolicy.Of(window.Uri) != TaoLinkKind.Outside) return;
            try { await Windows.System.Launcher.LaunchUriAsync(new Uri(window.Uri)); }
            catch (Exception) { /* A link of the player's own. */ }
        };
        core.WebMessageReceived += (_, message) =>
        {
            if (message.Source != TaoYouTubePlayer.Page || !TaoYouTubePlayer.IsFailure(message.TryGetWebMessageAsString()) || !ReferenceEquals(_youTubeView, view)) return;
            YouTubeHost.Children.Clear();
            YouTubeFailure.Visibility = Visibility.Visible;
        };
        core.Navigate(TaoYouTubePlayer.Page);
        return true;
    }

    private void CloseYouTube()
    {
        YouTubeOverlay.Visibility = Visibility.Collapsed;
        YouTubeHost.Children.Clear();
        _youTubeAddress = null;
        try { _youTubeView?.Close(); }
        catch (Exception) { /* It never started. */ }
        _youTubeView = null;
    }

    private void YouTubeClose_Click(object sender, RoutedEventArgs args) => CloseYouTube();

    private async void YouTubeOpen_Click(object sender, RoutedEventArgs args)
    {
        if (_youTubeAddress is not { } address) return;
        CloseYouTube();
        await GuardAsync(async () => await Windows.System.Launcher.LaunchUriAsync(new Uri(address)));
    }

    private void YouTubeCopy_Click(object sender, RoutedEventArgs args)
    {
        if (_youTubeAddress is not { } address) return;
        var package = new Windows.ApplicationModel.DataTransfer.DataPackage();
        package.SetText(address);
        Windows.ApplicationModel.DataTransfer.Clipboard.SetContent(package);
    }

    /** The video keeps 16:9, as wide as the window allows and never under 200 px high. */
    private void YouTubeArea_SizeChanged(object sender, SizeChangedEventArgs args)
    {
        var width = Math.Min(args.NewSize.Width, args.NewSize.Height * 16 / 9);
        YouTubeHost.Width = Math.Max(356, width);
        YouTubeHost.Height = Math.Max(200, width * 9 / 16);
    }
}
