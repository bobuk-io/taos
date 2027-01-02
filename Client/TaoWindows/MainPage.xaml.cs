using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Text.Json;
using System.Text.Json.Serialization;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Windows.ApplicationModel.DataTransfer;
using Windows.Storage;
using Windows.Storage.Pickers;
using Windows.Storage.Streams;
using Windows.Media.Capture;
using Windows.UI.Core;
using Windows.Media.Core;
using Windows.Media.MediaProperties;

namespace TaoWindows;

public sealed partial class MainPage : Page
{
    private static readonly JsonSerializerOptions MessageJsonOptions = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower,
        PropertyNameCaseInsensitive = true
    };

    private readonly TaoIdentityStore _identityStore;
    private TaoLocalStore _localStore = null!;
    private readonly SemaphoreSlim _accountGate = new(1, 1);
    private readonly ObservableCollection<TaoContactViewModel> _contacts = [];
    private readonly Dictionary<string, List<PinnedMessage>> _pinsByContact = new(StringComparer.Ordinal);
    private TaoIdentityHandle? _identity;
    private PublicIdentity? _publicIdentity;
    private TaoServerClient? _server;
    private TaoAttachmentFiles? _attachmentFiles;
    private string? _registeredScope;
    private readonly SemaphoreSlim _outboxGate = new(1, 1);
    private bool _supportsMiniAppLaunchpad;
    private bool _supportsMessageDelete;
    /** docs/protocol.md "Read State": the broker keeps how far each chat was read, for the account's other devices. */
    private bool _supportsReadState;
    private readonly Dictionary<string, long> _reportedReadPositions = [];
    /// <summary>docs/client.md "Message authenticity": signing keys the broker gave for accounts outside the roster.</summary>
    private readonly Dictionary<string, string> _fetchedSigningKeys = new(StringComparer.Ordinal);
    private readonly Dictionary<string, string> _fetchedDisplayNames = new(StringComparer.Ordinal);
    private readonly Dictionary<string, Task<ImageSource?>> _contactCardAvatars = new(StringComparer.Ordinal);
    private List<MiniAppSummary> _miniApps = [];
    private event Action? MiniAppMetadataChanged;
    private TaoContactViewModel? _selectedContact;
    private DispatcherQueueTimer? _inboxTimer;
    private MediaCapture? _audioRecorder;
    private StorageFile? _audioRecordingFile;
    private TaoContactViewModel? _audioRecordingContact;
    private DateTimeOffset? _audioRecordingStartedAt;
    private DispatcherQueueTimer? _audioRecordingTimer;
    private bool _audioRecordingPreparing;
    private CancellationTokenSource? _audioPreparationCancellation;
    private bool _audioReleasePending;
    private bool _audioRecordingCanceled;
    private bool _audioPointerGesture;
    private MediaPlayerElement? _activeAudioPlayer;
    private bool _syncInProgress;
    private ScrollViewer? _messagesScrollViewer;
    private int _newMessagesBelowViewport;

    public ObservableCollection<TaoMessageViewModel> Messages { get; } = [];
    public ObservableCollection<TaoMessageViewModel> ThreadMessages { get; } = [];
    public ObservableCollection<TaoStagedAttachmentViewModel> StagedAttachments { get; } = [];
    /** What the open thread's next reply carries; not kept with its draft. */
    public ObservableCollection<TaoStagedAttachmentViewModel> ThreadStagedAttachments { get; } = [];
    public ObservableCollection<TaoBannerButtonViewModel> BotBannerButtons { get; } = [];
    private string? _selectedThreadRootMessageId;
    private readonly HashSet<string> _botButtonSendsInFlight = new(StringComparer.Ordinal);

    public MainPage() : this(TaoThisPc.Space(TaoAccountSlot.Primary), isNewSpace: false) { }

    /** The page of one account space; <paramref name="isNewSpace"/>: Add Account's, which has no account to look for. */
    internal MainPage(TaoSpace space, bool isNewSpace)
    {
        _space = space;
        _isNewSpace = isNewSpace;
        _identityStore = new TaoIdentityStore(space);
        InitializeComponent();
        InitializeOnboardingText();
        Facts.Clock.Load(space.ClockOffsetSeconds);
        ApplyAppearance();
        ActualThemeChanged += MainPage_ActualThemeChanged;
        KeepActivity();
        // Ctrl+; has no name of its own among the keys: it is the one of code 186 (VK_OEM_1).
        var threadKey = new Microsoft.UI.Xaml.Input.KeyboardAccelerator { Key = (Windows.System.VirtualKey)186, Modifiers = Windows.System.VirtualKeyModifiers.Control };
        threadKey.Invoked += ChatKey_Invoked;
        WorkspacePanel.KeyboardAccelerators.Add(threadKey);
        ContactsList.ItemsSource = _contacts;
        GlobalHistorySearchButton.Content = TaoHistorySearchText.Get("Search messages");
        // The spoken "Server bot" belongs to the 🤖 line only: any other header line is read as written.
        ChatSubtitle.RegisterPropertyChangedCallback(TextBlock.TextProperty, (_, _) =>
        {
            if (!ChatSubtitle.Text.StartsWith(TaoServerTrust.Mark, StringComparison.Ordinal)) ChatSubtitle.ClearValue(AutomationProperties.NameProperty);
        });
        Loaded += MainPage_Loaded;
        Unloaded += MainPage_Unloaded;
    }

    /**
     * Queued, never from here: Loaded is raised inside XAML's own frame, and reading the keys waits for the Credential Vault
     * through COM, which runs the message loop. A frame asked for meanwhile (a decoded picture) ends the process with E_UNEXPECTED.
     */
    private void MainPage_Loaded(object sender, RoutedEventArgs eventArgs) => DispatcherQueue.TryEnqueue(() => _ = StartOnceAsync());

    /** The account's launch. */
    private async Task StartAsync()
    {
        try
        {
            if (FinishWipeAtLaunch()) return; // docs/client.md "Remote wipe": the erased screen, once.
            var cleaned = TaoAccountCleanup.Retry(_space.Folder, _space.Settings);
            _identityStore.AdoptFormerDefaultServer();
            _identity = LoadIdentityAtLaunch();
            if (_identity is null)
            {
                if (!_isNewSpace && Host?.DropEmpty(this) == true) return;
                ShowOnboarding();
                if (!cleaned) OnboardingStatus.Text = TaoText.Get("delete_account_in_use");
                return;
            }

            _publicIdentity = TaoCore.ReadPublicIdentity(_identity);
            _localStore = await OpenScopedStoreAsync(_publicIdentity.AccountId, _identityStore.ServerUrl, claimLegacy: true);
            await BindProfileAsync(_publicIdentity.AccountId, _identityStore.ServerUrl, claimLegacy: true);
            ShowWorkspace();
            await LoadOwnAvatarAsync();
            await LoadCachedDataAsync();
            await LoadKeptBlocksAsync();
            await LoadKeyChainMarksAsync(); // docs/client.md "Retired keys": the learned_at marks of this account.
            if (TaoActivation.StartInBackground && IsShown) Host?.HideToTray();
            // docs/client.md "Signed orders", "Key rotation": a remembered stop asks first, before any network answer.
            if (ResumeStoppedAtLaunch()) return;
            // docs/client.md "Device request keys": an id another installation took stays off the network across launches.
            if (ResumeDeviceKeyBoundAtLaunch()) return;
            // docs/client.md "Frozen accounts": a remembered freeze runs only its check until it is over.
            if (ResumeFrozenAtLaunch()) return;
            StartInboxTimer();
            await SynchronizeAsync();
        }
        catch (TaoAccountUnreadableException unreadable)
        {
            ShowAccountUnreadable(unreadable.InnerException?.Message ?? unreadable.Message); // Never onboarding: that would set a new account up over this one.
            return;
        }
        catch (Exception exception) when (_identity is null && !_isNewSpace)
        {
            ShowAccountUnreadable(exception.Message); // Whether an account is here was not learnt: that is no first run either.
        }
        catch (Exception exception)
        {
            ShowOnboarding();
            OnboardingStatus.Text = exception.Message;
        }
        finally
        {
            _opened.TrySetResult(); // Links and notifications answered meanwhile are handled now.
            Host?.ShowAccounts();
        }
    }

    private async void MainPage_Unloaded(object sender, RoutedEventArgs eventArgs) => await GuardAsync(ClosePageAsync);

    private async Task ClosePageAsync()
    {
        TaoMarkdownView.LinkOpened -= MessageLink_Opened;
        _inboxTimer?.Stop();
        StopLiveConnection();
        SuspendCameraScan();
        await StopVoiceRecordingAsync(discard: true);
        StopActiveAudio();
        DiscardSecretReplies();
        _readReportTimer?.Stop();
        try { await SaveComposerDraftAsync(); } catch (Exception) { }
        CloseVideoViewer(); CloseYouTube();
        StopRosterAvatar();
        ResetFileVault();
        _server?.Dispose();
        _identity?.Dispose();
    }

    private async void Connect_Click(object sender, RoutedEventArgs eventArgs) => await GuardAsync(() => ConnectAccountAsync());

    /**
     * Every transfer link and code — Settings › Connect another account…, onboarding, a taos://transfer-account link, a
     * scanned code — comes through here (docs/client-ui.md §4.18). The payload is read first: a broken or expired one
     * fails at once; then the transfer asks whenever it would change the account, its keys or its server here, or is
     * a link on a PC with no account (MainPage.Transfer.cs, docs/protocol.md "Account Transfer QR", "Confirmation").
     * <paramref name="scanned"/>: the camera scanner or a picture of the code; <paramref name="madeHere"/>: the account the
     * invitation dialog has just registered, which asks nothing.
     */
    private async Task ConnectAccountAsync(bool scanned = false, bool madeHere = false, string? payload = null)
    {
        var offered = payload ?? TransferPayloadBox.Text.Trim();
        // docs/client.md "Moving the account with a code": a link-device link joins its rendezvous; what it opens comes back here.
        if (payload is null && TaoCore.IsTransferV2Link(offered)) { await JoinTransferV2Async(offered, scanned); return; }
        // docs/client.md "Several accounts": a transfer never replaces the account here; it goes to its own space or a new one.
        if (offered.Length > 0 && !madeHere && Host is { } host)
        {
            var place = host.PageForTransfer(this, offered);
            if (place is null) return;
            if (!ReferenceEquals(place, this))
            {
                TransferPayloadBox.Text = string.Empty;
                await place.Opened;
                await place.ConnectAccountAsync(scanned, payload: offered);
                return;
            }
        }
        if (offered.Length > 0 && !madeHere && !await ConfirmTransferAsync(offered, scanned)) return;
        if (_retired) return;
        IsConnecting = true;
        ConnectButton.IsEnabled = false;
        ConnectProgress.IsActive = true;
        OnboardingStatus.Text = string.Empty;

        try
        {
            var transferPayload = payload ?? TransferPayloadBox.Text.Trim();
            if (transferPayload.Length == 0)
            {
                throw new InvalidOperationException(TaoText.Get("transfer_paste"));
            }

            await _accountGate.WaitAsync();
            try
            {
                await _outboxGate.WaitAsync();
                try
                {
                    if (_publicIdentity is not null)
                        TaoStoreScope.ClaimLegacy(LegacyDatabasePath, _identityStore.ServerUrl, _publicIdentity.AccountId);
                    else TaoStoreScope.PreserveUnclaimedLegacy(LegacyDatabasePath);
                    await SaveComposerDraftAsync();
                    await PreserveLegacyProfileAsync();
                    // docs/protocol.md "Account Transfer QR": the account and its server come together.
                    var server = TaoServerAddress.Normalize(TaoCore.ReadTransferInfo(transferPayload, Facts.Clock).ServerUrl)
                        ?? throw new InvalidOperationException(TaoText.Get("transfer_no_server"));
                    // docs/client.md "Device request keys": this device's own keys before the account is stored.
                    var identity = TaoDeviceKeys.Equip(TaoCore.ImportTransfer(transferPayload, Facts.Clock));
                    try
                    {
                        var own = TaoCore.ReadPublicIdentity(identity);
                        identity.Facts = Facts;
                        var replacement = await OpenScopedStoreAsync(own.AccountId, server, claimLegacy: false);
                        await replacement.SetStateAsync(HistoryReadState, null); // The account arrives again: its history is read before any link preview.
                        StopLiveConnection();
                        await TaoDesktopNotifications.ClearAllAsync(Slot);
                        SuspendCameraScan();
                        await StopVoiceRecordingAsync(discard: true);
                        DiscardSecretReplies();
                        _publicIdentity = _identityStore.SaveIdentity(identity);
                        _identityStore.ServerUrl = server;
                        LeaveWipedScreen(); // An account came here: the erased screen has been seen.
                        await BindProfileAsync(own.AccountId, _identityStore.ServerUrl, claimLegacy: false);
                        ResetFileVault();
                        CloseVideoViewer(); CloseYouTube();
                        StopRosterAvatar();
                        _server?.Dispose(); _server = null; _attachmentFiles = null; _avatarVideos = null;
                        _identity?.Dispose(); _identity = identity;
                        _localStore = replacement;
                        _contacts.Clear(); ShowUnreadTotal(); Messages.Clear(); ThreadMessages.Clear(); _longTexts.Clear(); StagedAttachments.Clear();
                        _selectedContact = null; CloseThread(); CloseThreadWindow(keepDraft: false); _pinsByContact.Clear();
                        _miniApps = []; _supportsMiniAppLaunchpad = false; MiniAppsButton.Visibility = Visibility.Collapsed; BotBannerButtons.Clear();
                        _supportsMessageDelete = false; _contactCardAvatars.Clear(); _fetchedSigningKeys.Clear(); _fetchedDisplayNames.Clear();
                        _supportsReadState = false; _reportedReadPositions.Clear();
                        _pendingReadReports.Clear(); _readStateRevision = null; _readReportTimer?.Stop();
                        _we = new(false, []); _supportsWe = false; _weAuthors.Clear(); _wePins.Clear(); _weKeysBlocked = false; ResetGroups();
                        _presence.Clear(); _presenceChecked.Clear(); _pinnedChats.Clear(); ChatFilterBox.Text = "";
                        _contactRequests.Clear(); _lastRequestRefresh = default; ContactRequestsButton.Content = TaoText.Get("requests");
                        _blocked.Clear(); _supportsBlocks = _supportsReports = _supportsDeviceWipe = _supportsKeyRotation = _deviceKeyRegistered = false; _serverMoveFailed = false;
                        ForgetFrozenState(null);
                        _fullSync.Reset();
                        StopActiveAudio();
                        ComposerBox.Text = ""; ThreadComposerBox.Text = "";
                        ChatTitle.Text = ""; ChatSubtitle.Text = ""; EmptyChatPanel.Visibility = Visibility.Visible;
                    }
                    catch { identity.Dispose(); throw; }
                }
                finally { _outboxGate.Release(); }
            }
            finally { _accountGate.Release(); }
            TransferPayloadBox.Text = string.Empty;
            TransferSection.Visibility = Visibility.Collapsed;
            ShowWorkspace();
            await LoadOwnAvatarAsync();
            await LoadCachedDataAsync();
            await LoadKeptBlocksAsync();
            await LoadKeyChainMarksAsync(); // docs/client.md "Retired keys": the learned_at marks of this account.
            StartInboxTimer();
            await SynchronizeAsync();
        }
        catch (Exception exception)
        {
            OnboardingStatus.Text = TaoAccountTransfer.Describe(exception);
        }
        finally
        {
            IsConnecting = false;
            ConnectProgress.IsActive = false;
            ConnectButton.IsEnabled = true;
        }
    }

    private async void EditProfile_Click(object sender, RoutedEventArgs eventArgs) => await GuardAsync(EditProfileAsync);

    private async Task EditProfileAsync()
    {
        var profileIdentity = _identity;
        var nameBox = new TextBox
        {
            Header = TaoText.Get("profile_name"),
            Text = ProfileDisplayName,
            PlaceholderText = TaoText.Get("profile_name_hint")
        };
        var avatar = await LoadProfileAvatarAsync();
        var avatarEdited = false;
        byte[]? editedAvatarVideo = null;
        var avatarStatus = new TextBlock
        {
            Text = avatar is null ? TaoText.Get("profile_no_photo")
                : AccountProfileState.Current.AvatarVideo is null ? TaoText.Get("profile_photo") : TaoText.Get("profile_video")
        };
        using var avatarPlayers = new TaoAvatarPlayers();
        var avatarPreview = new ContentControl { HorizontalAlignment = HorizontalAlignment.Center };
        async Task ShowAvatarPreviewAsync()
        {
            avatarPlayers.Stop();
            var still = avatar is null ? null : await TaoImageSources.FromBase64UrlAsync(avatar.Data);
            Func<Task<MediaSource>>? video = editedAvatarVideo is { } pickedVideo
                ? () => TaoImageSources.VideoFromBytesAsync(pickedVideo)
                : !avatarEdited && AccountProfileState.Current.AvatarVideo is { } published && _publicIdentity is { } own
                    ? CachedAvatarVideo(own.AccountId, published)
                    : null;
            avatarPreview.Content = CreateLargeAvatar(still, OwnAvatarInitials.Text, video, avatarPlayers);
        }
        await ShowAvatarPreviewAsync();
        var chooseAvatarButton = new Button { Content = TaoText.Get("profile_choose") };
        chooseAvatarButton.Click += async (_, _) =>
        {
            chooseAvatarButton.IsEnabled = false;
            try
            {
                var selectedAvatar = await PickProfileAvatarAsync(status => avatarStatus.Text = status);
                if (selectedAvatar is not null)
                {
                    avatar = selectedAvatar.Still;
                    editedAvatarVideo = selectedAvatar.Video;
                    avatarEdited = true;
                    avatarStatus.Text = selectedAvatar.Video is null ? TaoText.Get("profile_photo_picked") : TaoText.Get("profile_video_picked");
                    await ShowAvatarPreviewAsync();
                }
            }
            catch (Exception exception)
            {
                avatarStatus.Text = TaoText.Get("profile_photo_unreadable", exception.Message);
            }
            finally { chooseAvatarButton.IsEnabled = true; }
        };
        var removeAvatarButton = new Button { Content = TaoText.Get("profile_remove_photo") };
        removeAvatarButton.Click += async (_, _) =>
        {
            avatar = null;
            editedAvatarVideo = null;
            avatarEdited = true;
            avatarStatus.Text = TaoText.Get("profile_no_photo");
            await GuardAsync(ShowAvatarPreviewAsync);
        };
        var dialog = new ContentDialog
        {
            Title = TaoText.Get("profile_edit"),
            Content = new StackPanel
            {
                Spacing = 10,
                Children =
                {
                    avatarPreview,
                    nameBox,
                    new StackPanel
                    {
                        Orientation = Orientation.Horizontal,
                        Spacing = 8,
                        Children = { chooseAvatarButton, removeAvatarButton }
                    },
                    avatarStatus,
                    new TextBlock
                    {
                        Text = TaoText.Get("profile_explain"),
                        TextWrapping = TextWrapping.Wrap
                    }
                }
            },
            PrimaryButtonText = TaoText.Get("profile_save"),
            CloseButtonText = TaoText.Get("common_cancel"),
            DefaultButton = ContentDialogButton.Primary,
            XamlRoot = Content.XamlRoot
        };
        var result = await dialog.ShowAsync();
        avatarPlayers.Dispose();
        if (result != ContentDialogResult.Primary)
        {
            return;
        }

        var displayName = nameBox.Text.Trim();
        if (displayName.Length == 0)
        {
            ConnectionStatus.Text = TaoText.Get("profile_name_missing");
            return;
        }

        await _accountGate.WaitAsync();
        try
        {
            if (!ReferenceEquals(profileIdentity, _identity)) throw new InvalidOperationException(TaoText.Get("profile_account_changed"));
            EnsureServerClient();
            await EnsureDeviceRegisteredAsync();
            string? videoNote = null;
            if (editedAvatarVideo is not null && !(await _server!.GetCapabilitiesAsync()).Contains("avatar-video"))
            {
                editedAvatarVideo = null; // Older brokers keep the still only.
                videoNote = TaoText.Get("profile_first_frame");
            }
            videoNote = await AccountProfileState.PublishAsync(_server!, displayName, avatarEdited, avatar, editedAvatarVideo) is { } videoError
                ? TaoText.Get("profile_video_not_saved", videoError)
                : videoNote;
            OwnDisplayName.Text = ProfileDisplayName;
            RecordSpace();
            await UpdateOwnAvatarImageAsync(await LoadProfileAvatarAsync());
            var failedContacts = await TaoProfileSharing.ShareAsync(await _localStore.GetContactsAsync(), _publicIdentity!.AccountId,
                contact => SendOwnIAMToContactAsync(new TaoContactViewModel(contact)));
            ConnectionStatus.Text = (failedContacts.Count == 0
                ? TaoText.Get("profile_saved")
                : TaoText.Count("profile_share_failed", failedContacts.Count))
                + (videoNote is null ? "" : $" · {videoNote}");
        }
        catch (Exception exception)
        {
            ConnectionStatus.Text = TaoText.Get("profile_failed", exception.Message);
        }
        finally { _accountGate.Release(); }
    }

    /** A photo becomes a 512 px JPEG; a video also becomes the silent square loop that goes out after it. */
    private async Task<TaoPickedAvatar?> PickProfileAvatarAsync(Action<string> status)
    {
        var picker = new FileOpenPicker();
        foreach (var extension in new[] { ".png", ".jpg", ".jpeg", ".webp", ".gif", ".heic", ".heif" }.Concat(TaoVideoFiles.Extensions))
        {
            picker.FileTypeFilter.Add(extension);
        }
        WinRT.Interop.InitializeWithWindow.Initialize(
            picker,
            WinRT.Interop.WindowNative.GetWindowHandle(App.MainWindowInstance!));
        var file = await picker.PickSingleFileAsync();
        if (file is null)
        {
            return null;
        }

        if (TaoVideoFiles.IsVideo(file))
        {
            status(TaoText.Get("profile_video_preparing"));
            var (still, video) = await TaoVideoFiles.PrepareAvatarAsync(file, await TemporaryFolderAsync());
            return new TaoPickedAvatar(still, video);
        }

        await using var source = await file.OpenStreamForReadAsync();
        if (source.Length == 0 || source.Length > 4 * 1024 * 1024)
        {
            throw new InvalidDataException(TaoText.Get("profile_photo_large"));
        }
        using var memory = new MemoryStream();
        await source.CopyToAsync(memory);
        try
        {
            return new TaoPickedAvatar(await TaoMediaImages.OwnAvatarAsync(memory.ToArray()), null);
        }
        catch (Exception exception) when (exception is not InvalidDataException)
        {
            throw new InvalidDataException(TaoText.Get("profile_photo_broken"), exception);
        }
    }

    private async Task UpdateOwnAvatarImageAsync(TaoMessageAttachmentPayload? avatar)
    {
        var initials = string.Concat(ProfileDisplayName
            .Split(' ', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries)
            .Take(2)
            .Select(word => char.ToUpperInvariant(word[0])));
        OwnAvatarInitials.Text = string.IsNullOrWhiteSpace(initials) ? "T" : initials;
        if (avatar is null)
        {
            OwnAvatarImage.Source = null;
            OwnAvatarImage.Visibility = Visibility.Collapsed;
            OwnAvatarInitials.Visibility = Visibility.Visible;
            return;
        }

        using var stream = new InMemoryRandomAccessStream();
        using (var writer = new DataWriter(stream))
        {
            writer.WriteBytes(TaoCore.DecodeBase64Url(avatar.Data));
            await writer.StoreAsync();
            await writer.FlushAsync();
            writer.DetachStream();
        }
        stream.Seek(0);
        var bitmap = new BitmapImage();
        await bitmap.SetSourceAsync(stream);
        OwnAvatarImage.Source = bitmap;
        OwnAvatarImage.Visibility = Visibility.Visible;
        OwnAvatarInitials.Visibility = Visibility.Collapsed;
    }

    private async Task SendOwnIAMToContactAsync(TaoContactViewModel contact)
    {
        if (contact.PendingKeys is not null) return; // docs/client.md "Key pinning": nothing is sealed to a key held aside.
        if (_publicIdentity is null || !TaoProfileSharing.IsRecipient(contact.AccountId, contact.Kind, _publicIdentity.AccountId)) return;
        var displayName = ProfileDisplayName;
        if (string.IsNullOrWhiteSpace(displayName))
        {
            return;
        }

        var avatar = await LoadProfileAvatarAsync();
        var payload = JsonSerializer.Serialize(
            new TaoIAMPayload("v1", "tao-silence-iam", displayName, avatar, avatar is null ? null : AccountProfileState.Current.AvatarVideo),
            MessageJsonOptions);
        await SendControlEnvelopeAsync(
            contact.AccountId,
            contact.EncryptionPublicKey,
            payload,
            contact.AccountId);
    }

    private async void AddContact_Click(object sender, RoutedEventArgs eventArgs)
    {
        var accountIdBox = new TextBox
        {
            Header = TaoText.Get("contact_add_field"),
            PlaceholderText = TaoText.Get("contact_add_hint")
        };
        var dialog = new ContentDialog
        {
            Title = TaoText.Get("contact_add"),
            Content = accountIdBox,
            PrimaryButtonText = TaoText.Get("common_add"),
            SecondaryButtonText = TaoText.Get("qr_scan"),
            CloseButtonText = TaoText.Get("common_cancel"),
            DefaultButton = ContentDialogButton.Close,
            XamlRoot = Content.XamlRoot
        };
        var result = await dialog.ShowAsync();
        if (result == ContentDialogResult.Secondary)
        {
            try { await ScanCameraQrAsync(); } catch (Exception error) { ReportLinkError(error.Message); }
            return;
        }
        if (result != ContentDialogResult.Primary || string.IsNullOrWhiteSpace(accountIdBox.Text))
        {
            return;
        }

        try
        {
            EnsureServerClient();
            var input = accountIdBox.Text.Trim();
            if (input.StartsWith("taos://invite", StringComparison.OrdinalIgnoreCase)
                || (input.StartsWith("http", StringComparison.OrdinalIgnoreCase) && input.Contains("/invite/", StringComparison.Ordinal)))
                throw new InvalidOperationException(TaoText.Get("contact_add_invitation"));
            if (input.StartsWith("taos:", StringComparison.OrdinalIgnoreCase)) { await HandleTaoLinkAsync(input); return; }
            var profile = await _server!.GetAccountAsync(input);
            await AddAccountContactAsync(profile);
            if (_contacts.FirstOrDefault(contact => contact.AccountId == profile.AccountId) is { } added) await SelectContactAsync(added);
        }
        catch (Exception exception)
        {
            ConnectionStatus.Text = TaoText.Get("contact_add_failed", exception.Message);
        }
    }

    private async void ContactInfo_Click(object sender, RoutedEventArgs eventArgs)
    {
        try { await ShowContactInfoAsync(); }
        catch (Exception error) { ConnectionStatus.Text = TaoText.Get("contact_info_failed", error.Message); }
    }

    private async Task ShowContactInfoAsync(TaoContactViewModel? target = null)
    {
        var contact = target ?? _selectedContact;
        if (contact is null) return;
        if (contact.AccountId == TaoWe.ChatId)
        {
            await ShowWeInfoAsync();
            return;
        }
        if (IsGroupChat(contact.AccountId))
        {
            await ShowGroupInfoAsync(contact.AccountId);
            return;
        }
        // docs/client.md "Blocking and reporting": the block list is read again when Contact info opens; "Frozen accounts":
        // so is whether the contact is switched off.
        try { await RefreshBlocksAsync(); } catch (Exception) { /* The kept list stands. */ }
        if (_supportsAccountFreeze && _server is { } lookup && contact.AccountId != _publicIdentity?.AccountId)
        {
            try { NoteFrozenMark(await lookup.GetAccountAsync(contact.AccountId)); } catch (Exception) { /* The mark stands. */ }
        }
        using var avatarPlayers = new TaoAvatarPlayers();
        ContentDialog? dialog = null;
        var removeContact = false;
        string? safetyAction = null;
        var content = new StackPanel { Spacing = 10 };
        content.Children.Add(CreateContactHeroAvatar(contact, avatarPlayers));
        content.Children.Add(new TextBlock
        {
            Text = contact.DisplayName,
            TextWrapping = TextWrapping.Wrap
        });
        if (IsFrozenContact(contact.AccountId))
            content.Children.Add(new TextBlock { Text = TaoText.Get("frozen_contact_info"), TextWrapping = TextWrapping.Wrap, Opacity = 0.75 });
        content.Children.Add(new TextBox
        {
            Header = TaoText.Get("account_id"),
            Text = contact.AccountId,
            IsReadOnly = true,
            TextWrapping = TextWrapping.Wrap
        });
        // docs/protocol.md "Account trust": the server's own bot wears 🤖 and says why.
        var kindLine = new TextBlock
        {
            Text = TaoServerTrust.Marked(contact.Kind == "bot" || contact.ServerReads ? TaoText.Get("contact_kind_bot") : TaoText.Get("contact_kind_tao"), contact.ServerReads)
        };
        if (contact.ServerReads) AutomationProperties.SetName(kindLine, TaoServerTrust.SpokenMarked(TaoText.Get("contact_kind_bot"), serverReads: true));
        content.Children.Add(kindLine);
        if (contact.ServerReads)
            content.Children.Add(new TextBlock { Text = TaoServerTrust.Explanation, TextWrapping = TextWrapping.Wrap, Opacity = 0.75 });
        AddNotificationsRow(content, contact.AccountId);
        AddOtherApps(content, contact);
        PinnedMessage? openPin = null;
        await AddPinsAsync(content, contact, pin => { openPin = pin; dialog?.Hide(); });
        var openShared = false;
        var shared = new Button { Content = TaoText.Get("shared_title") + "…" };
        shared.Click += (_, _) => { openShared = true; dialog?.Hide(); };
        content.Children.Add(shared);
        if (contact.AccountId != _publicIdentity?.AccountId) AddFingerprint(content, contact);
        // docs/client.md "Key pinning and the safety code": the 60 digits, the held key and the local verified mark.
        var safetyCode = _publicIdentity is null || contact.AccountId == _publicIdentity.AccountId || string.IsNullOrEmpty(contact.SigningPublicKey)
            ? null
            : TaoCore.SafetyCode(_publicIdentity.SigningPublicKey, _publicIdentity.EncryptionPublicKey, contact.SigningPublicKey, contact.EncryptionPublicKey);
        if (safetyCode is not null)
        {
            if (contact.PendingKeys is { } pending)
            {
                content.Children.Add(new TextBlock
                {
                    // No signed key yet — the code below is of the keys the broker gave; compare it first.
                    Text = pending.Unsigned ? TaoText.Get("key_unsigned_footnote", contact.DisplayName)
                        : TaoText.Get("key_other_arrived", contact.DisplayName, DateTimeOffset.FromUnixTimeMilliseconds(pending.SeenAt).LocalDateTime),
                    TextWrapping = TextWrapping.Wrap
                });
                var accept = new Button { Content = pending.Unsigned ? TaoText.Get("key_unsigned_accept") : TaoText.Get("key_accept_new") };
                accept.Click += async (_, _) => await GuardAsync(async () =>
                {
                    await _localStore.AcceptPendingKeysAsync(contact.AccountId, expected: pending);
                    dialog?.Hide();
                    await ReloadContactAsync(contact.AccountId);
                });
                content.Children.Add(accept);
            }
            content.Children.Add(new TextBox
            {
                Header = TaoText.Get("safety_code"),
                Text = TaoKeyPinning.Formatted(safetyCode),
                IsReadOnly = true,
                AcceptsReturn = true,
                FontFamily = new Microsoft.UI.Xaml.Media.FontFamily("Consolas")
            });
            content.Children.Add(await CodeImageAsync(TaoKeyPinning.Link(_publicIdentity!.AccountId, contact.AccountId, safetyCode), LargeCodeSize));
            content.Children.Add(new TextBlock
            {
                Text = TaoText.Get("safety_compare", contact.DisplayName),
                TextWrapping = TextWrapping.Wrap
            });
            var verify = new Button
            {
                Content = contact.KeysVerifiedAt is null
                    ? TaoText.Get("safety_mark")
                    : TaoText.Get("safety_unmark_at", DateTimeOffset.FromUnixTimeMilliseconds(contact.KeysVerifiedAt.Value).LocalDateTime)
            };
            verify.Click += async (_, _) => await GuardAsync(async () =>
            {
                // A compared code also accepts a first key nobody signed.
                if (contact.KeysVerifiedAt is null) await MarkKeysVerifiedAsync(contact.AccountId, memberPin: false);
                else await _localStore.SetKeysVerifiedAsync(contact.AccountId, false);
                dialog?.Hide();
                await ReloadContactAsync(contact.AccountId);
            });
            content.Children.Add(verify);
        }
        if (contact.AccountId != _publicIdentity?.AccountId)
        {
            // docs/client-ui.md §4.22.4: Block / Unblock and Report, above Remove Contact….
            if (_supportsBlocks)
            {
                var blocked = IsBlocked(contact.AccountId);
                var block = new Button { Content = TaoText.Get(blocked ? "unblock_contact" : "block_contact", contact.DisplayName) };
                if (!blocked) block.Foreground = (Microsoft.UI.Xaml.Media.Brush)Application.Current.Resources["SystemFillColorCriticalBrush"];
                block.Click += (_, _) => { safetyAction = blocked ? "unblock" : "block"; dialog?.Hide(); };
                content.Children.Add(block);
            }
            if (_supportsReports)
            {
                var report = new Button { Content = TaoText.Get("report_contact", contact.DisplayName) };
                report.Click += (_, _) => { safetyAction = "report"; dialog?.Hide(); };
                content.Children.Add(report);
            }
            var remove = new Button { Content = TaoText.Get("contact_remove_menu") };
            remove.Click += (_, _) => { removeContact = true; dialog?.Hide(); };
            content.Children.Add(remove);
        }
        dialog = new ContentDialog
        {
            Title = TaoText.Get("contact_info"),
            Content = new ScrollViewer { Content = content, MaxHeight = 480 },
            PrimaryButtonText = TaoText.Get("contact_copy_id"),
            // Saved Messages is not a contact one can share.
            SecondaryButtonText = contact.AccountId == _publicIdentity?.AccountId ? "" : TaoText.Get("contact_share_menu"),
            CloseButtonText = TaoText.Get("common_done"),
            DefaultButton = ContentDialogButton.None,
            XamlRoot = Content.XamlRoot
        };
        var result = await dialog.ShowAsync();
        avatarPlayers.Dispose();
        if (removeContact) { await ConfirmRemoveContactAsync(contact); return; }
        if (openPin is { } pinned) { await GuardAsync(() => GoToPinAsync(contact, pinned)); return; }
        if (openShared) { await GuardAsync(() => ShowSharedFilesAsync(contact)); return; }
        switch (safetyAction)
        {
            case "block": await ConfirmBlockAsync(contact.AccountId); return;
            case "unblock": await UnblockAsync(contact.AccountId); return;
            case "report": await ShowReportAsync(contact.AccountId, contact.AccountId); return;
        }
        if (result == ContentDialogResult.Primary)
        {
            var package = new DataPackage();
            package.SetText(contact.AccountId);
            Clipboard.SetContent(package);
        }
        else if (result == ContentDialogResult.Secondary)
        {
            await ShareContactAsync(contact); // WinUI shows one ContentDialog at a time: the picker follows Contact info.
        }
    }

    /// <summary>The contact list and the open chat as the store has them now, after a key was accepted or marked verified.</summary>
    private async Task ReloadContactAsync(string accountId)
    {
        await LoadCachedDataAsync();
        var refreshed = _contacts.FirstOrDefault(contact => contact.AccountId == accountId);
        if (refreshed is not null)
        {
            await SelectContactAsync(refreshed);
        }
    }

    /// <summary>
    /// docs/client.md "Key pinning and the safety code", step 4: an account registered before the bundle existed
    /// sends its checkable signature once a launch until the broker shows it; an older broker has no such route.
    /// </summary>
    private async Task PublishKeyBundleAsync()
    {
        if (_identity is null) return;
        try
        {
            await _server!.UpdateOwnKeysAsync(TaoCore.KeyBundle(_identity));
        }
        catch (Exception exception)
        {
            ConnectionStatus.Text = TaoText.Get("key_bundle_failed", exception.Message);
        }
    }

    private async void Contact_ItemClick(object sender, ItemClickEventArgs eventArgs)
    {
        if (eventArgs.ClickedItem is not TaoContactViewModel contact)
        {
            return;
        }

        await GuardAsync(() => SelectContactAsync(contact));
    }

    private readonly SemaphoreSlim _selectionGate = new(1, 1);
    private async Task SelectContactAsync(TaoContactViewModel contact)
    {
        await _selectionGate.WaitAsync();
        try { await SelectContactCoreAsync(contact); }
        finally { _selectionGate.Release(); }
    }

    private async Task SelectContactCoreAsync(TaoContactViewModel contact)
    {
        var identity = _identity;
        var changingChat = _selectedContact?.AccountId != contact.AccountId;
        if (changingChat)
        {
            await SaveComposerDraftAsync();
            await StopVoiceRecordingAsync(discard: true);
        }
        if (!ReferenceEquals(identity, _identity) || !_contacts.Any(current => current.AccountId == contact.AccountId)) return;
        ContactsList.SelectedItem = contact;
        CloseThread();
        if (_selectedContact?.AccountId != contact.AccountId) StopActiveAudio();
        _selectedContact = contact;
        if (changingChat) { _groupMentions.Clear(); _groupThreadMentions.Clear(); ClearPendingReply(); await RestoreComposerDraftAsync(contact); }
        if (!ReferenceEquals(identity, _identity) || _selectedContact != contact) return;
        EmptyChatPanel.Visibility = Visibility.Collapsed;
        ChatTitle.Text = contact.DisplayName;
        UpdateMutedTitle();
        UpdateDraftPreview();
        UpdateChatSubtitle();
        _ = RefreshSelectedPresenceAsync();
        ContactInfoButton.IsEnabled = true;
        SearchButton.IsEnabled = true;
        // docs/client.md "Key pinning and the safety code": nothing is sent while the contact's offered key is held aside.
        if (IsSystemFeed(contact.AccountId))
        {
            ChatSubtitle.Text = TaoText.Get("system_feed_subtitle");
            ContactInfoButton.IsEnabled = SearchButton.IsEnabled = ComposerBox.IsEnabled = SendButton.IsEnabled = RecordVoiceButton.IsEnabled = false;
            UpdateBlockedComposer();
            await LoadMessagesAsync(contact);
            if (!ReferenceEquals(identity, _identity) || _selectedContact != contact) return;
            ScrollMainChatToLatest();
            await MarkSystemFeedReadAsync();
            return;
        }
        var sendingPaused = !CanSendTo(contact);
        if (contact.AccountId == TaoWe.ChatId) ChatSubtitle.Text = _we.Member ? TaoText.Count("we_members", _we.Members.Count) : TaoText.Get("we_not_member");
        ComposerBox.IsEnabled = !sendingPaused;
        SendButton.IsEnabled = !sendingPaused;
        RecordVoiceButton.IsEnabled = !sendingPaused;
        UpdateBlockedComposer();
        FocusComposer(ComposerBox);
        if (IsGroupChat(contact.AccountId)) { /* UpdateGroupChatState (from UpdateBlockedComposer) says why on the chat itself. */ }
        else if (sendingPaused && contact.AccountId == TaoWe.ChatId)
            ConnectionStatus.Text = _we.Member ? TaoText.Get("we_member_key_compare") : TaoText.Get("we_not_member");
        else if (sendingPaused)
        {
            ConnectionStatus.Text = TaoText.Get("key_changed_open", contact.DisplayName);
        }
        await LoadMessagesAsync(contact);
        if (!ReferenceEquals(identity, _identity) || _selectedContact != contact) return;
        ScrollMainChatToLatest();
        await LoadPinnedMessagesAsync(contact);
        await LoadBotBannerAsync(contact);
        await SendPendingReadReceiptsAsync(contact);
        await ReportChatReadAsync(contact, explicitOpen: true);
    }

    /**
     * docs/protocol.md "Read State": the chat on screen is read up to its newest message, on the account's other devices
     * too. This client keeps no unread counts of its own yet (README), so it only reports; a position already reported
     * is not sent again, and a failure is retried with the next poll.
     */
    private async Task ReportChatReadAsync(TaoContactViewModel contact, bool explicitOpen = false)
    {
        if (WorkspacePanel.Visibility != Visibility.Visible || contact.AccountId == _publicIdentity?.AccountId || (!explicitOpen && !InFront)) return;
        var position = await _localStore.GetLatestServerSequenceAsync(contact.AccountId) ?? 0;
        if (!explicitOpen && _pendingReadReports.TryGetValue(contact.AccountId, out var pending) && pending.Unread) return;
        await _localStore.ApplyReadPositionAsync(contact.AccountId, position);
        if (_supportsReadState && (!_reportedReadPositions.TryGetValue(contact.AccountId, out var reported) || reported < position || explicitOpen))
        {
            _pendingReadReports[contact.AccountId] = (position, false);
            ScheduleReadReport();
        }
        await RefreshUnreadAsync();
    }

    private async Task SendPendingReadReceiptsAsync(TaoContactViewModel contact, bool fromNotification = false)
    {
        if (!fromNotification && (!InFront || WorkspacePanel.Visibility != Visibility.Visible)) return;
        if (TaoGroups.IsSharedChat(contact.AccountId) || contact.PendingKeys is not null) return; // docs/client.md "Key pinning": nothing is sealed to a key held aside; We and groups have no receipts.
        if (contact.AccountId == _publicIdentity?.AccountId || IsBlocked(contact.AccountId)) return; // 2.4: no receipt to anyone blocked.
        while (_identity is not null && _publicIdentity is not null)
        {
            var targets = await _localStore.GetPendingReadReceiptTargetsAsync(contact.AccountId);
            if (targets.Count == 0)
            {
                return;
            }

            var payload = JsonSerializer.Serialize(
                new TaoReadPayload("v1", "tao-silence-read", targets.Select(target => target.ClientMessageId).ToList()),
                MessageJsonOptions);
            try
            {
                await SendControlEnvelopeAsync(
                    contact.AccountId,
                    contact.EncryptionPublicKey,
                    payload,
                    contact.AccountId);
                await _localStore.MarkReadReceiptTargetsSentAsync(targets.Select(target => target.MessageId).ToList());
            }
            catch (Exception exception)
            {
                ConnectionStatus.Text = TaoText.Get("read_receipt_queued", exception.Message);
                return;
            }
        }
    }

    private async void RecordVoice_Click(object sender, RoutedEventArgs eventArgs)
    {
        if (_audioPointerGesture)
        {
            _audioPointerGesture = false;
            return;
        }

        if (_audioRecorder is not null || _audioRecordingPreparing)
        {
            await GuardAsync(() => StopVoiceRecordingAsync(discard: false));
        }
        else
        {
            await GuardAsync(() => StartVoiceRecordingAsync());
        }
    }

    private async void RecordVoice_PointerPressed(object sender, PointerRoutedEventArgs eventArgs)
    {
        _audioPointerGesture = true;
        if (sender is UIElement element)
        {
            element.CapturePointer(eventArgs.Pointer);
        }
        await GuardAsync(() => StartVoiceRecordingAsync());
    }

    private async void RecordVoice_PointerReleased(object sender, PointerRoutedEventArgs eventArgs)
    {
        _audioReleasePending = true;
        if (sender is UIElement element)
        {
            element.ReleasePointerCapture(eventArgs.Pointer);
        }
        if (_audioRecorder is not null)
        {
            await GuardAsync(() => StopVoiceRecordingAsync(discard: false));
        }
    }

    private async void RecordVoice_PointerCanceled(object sender, PointerRoutedEventArgs eventArgs)
    {
        _audioPointerGesture = false;
        _audioRecordingCanceled = true;
        if (_audioRecorder is not null)
        {
            await GuardAsync(() => StopVoiceRecordingAsync(discard: true));
        }
    }

    private async Task StartVoiceRecordingAsync()
    {
        if (_selectedContact is null || _audioRecorder is not null || _audioRecordingPreparing)
        {
            return;
        }

        _audioRecordingPreparing = true;
        var recordingIdentity = _identity;
        using var preparation = new CancellationTokenSource();
        _audioPreparationCancellation = preparation;
        StorageFile? preparationFile = null;
        _audioRecordingContact = _selectedContact;
        _audioReleasePending = false;
        _audioRecordingCanceled = false;
        MediaCapture? recorder = null;
        try
        {
            recorder = new MediaCapture();
            await recorder.InitializeAsync(new MediaCaptureInitializationSettings
            {
                StreamingCaptureMode = StreamingCaptureMode.Audio,
                AudioDeviceId = TaoClientPreferences.Microphone,
                MediaCategory = MediaCategory.Communications
            }).AsTask(preparation.Token);
            var recordingFile = preparationFile = await (await TemporaryFolderAsync()).CreateFileAsync(
                "voice-message.m4a",
                CreationCollisionOption.GenerateUniqueName);
            preparation.Token.ThrowIfCancellationRequested();
            if (!ReferenceEquals(recordingIdentity, _identity)) throw new OperationCanceledException();
            await recorder.StartRecordToStorageFileAsync(
                MediaEncodingProfile.CreateM4a(AudioEncodingQuality.Auto),
                recordingFile).AsTask(preparation.Token);
            _audioRecorder = recorder;
            _audioRecordingFile = recordingFile;
            _audioRecordingStartedAt = DateTimeOffset.UtcNow;
            _audioRecordingPreparing = false;
            SetVoiceRecordingButtonState(isRecording: true);
            StartAudioRecordingTimer();
            if (_audioRecordingCanceled || _audioReleasePending)
            {
                await StopVoiceRecordingAsync(discard: _audioRecordingCanceled);
            }
        }
        catch (Exception exception)
        {
            _audioRecordingPreparing = false;
            recorder?.Dispose();
            _audioRecorder = null;
            _audioRecordingContact = null;
            _audioReleasePending = false;
            if (preparationFile is not null)
                try { await preparationFile.DeleteAsync(); } catch (Exception) { }
            SetVoiceRecordingButtonState(isRecording: false);
            ConnectionStatus.Text = exception is OperationCanceledException ? TaoText.Get("voice_canceled") : exception is UnauthorizedAccessException
                ? TaoText.Get("voice_no_access")
                : TaoText.Get("voice_failed", exception.Message);
        }
        finally { if (ReferenceEquals(_audioPreparationCancellation, preparation)) _audioPreparationCancellation = null; }
    }

    private void SetVoiceRecordingButtonState(bool isRecording)
    {
        var accessibleName = isRecording ? TaoText.Get("voice_release") : TaoText.Get("voice_record");
        RecordVoiceButton.Content = new SymbolIcon(isRecording ? Symbol.Stop : Symbol.Microphone);
        ToolTipService.SetToolTip(RecordVoiceButton, accessibleName);
        AutomationProperties.SetName(RecordVoiceButton, accessibleName);
    }

    private void StartAudioRecordingTimer()
    {
        _audioRecordingTimer?.Stop();
        _audioRecordingTimer = DispatcherQueue.CreateTimer();
        _audioRecordingTimer.Interval = TimeSpan.FromSeconds(1);
        _audioRecordingTimer.Tick += (_, _) => UpdateAudioRecordingStatus();
        UpdateAudioRecordingStatus();
        _audioRecordingTimer.Start();
    }

    private void UpdateAudioRecordingStatus()
    {
        if (_audioRecordingStartedAt is not DateTimeOffset startedAt)
        {
            return;
        }

        var elapsed = DateTimeOffset.UtcNow - startedAt;
        ConnectionStatus.Text = TaoText.Get("voice_recording", elapsed);
    }

    private async Task StopVoiceRecordingAsync(bool discard)
    {
        _audioRecordingCanceled |= discard;
        if (_audioRecordingPreparing)
        {
            _audioReleasePending = true;
            _audioPreparationCancellation?.Cancel();
            return;
        }

        var recorder = _audioRecorder;
        var file = _audioRecordingFile;
        var startedAt = _audioRecordingStartedAt;
        var targetContact = _audioRecordingContact;
        if (recorder is null || file is null)
        {
            return;
        }

        _audioRecorder = null;
        _audioRecordingFile = null;
        _audioRecordingStartedAt = null;
        _audioRecordingContact = null;
        _audioRecordingTimer?.Stop();
        _audioRecordingTimer = null;
        SetVoiceRecordingButtonState(isRecording: false);
        try
        {
            await recorder.StopRecordAsync();
            recorder.Dispose();
            if (_audioRecordingCanceled || startedAt is null
                || DateTimeOffset.UtcNow - startedAt.Value < TimeSpan.FromMilliseconds(500))
            {
                ConnectionStatus.Text = _audioRecordingCanceled ? TaoText.Get("voice_canceled") : TaoText.Get("voice_hold");
                await file.DeleteAsync();
                return;
            }

            var bytes = await FileIO.ReadBufferAsync(file);
            var data = new byte[bytes.Length];
            using (var reader = DataReader.FromBuffer(bytes))
            {
                reader.ReadBytes(data);
            }
            var voice = new TaoMessageAttachmentPayload("audio", file.Name, "audio/mp4", TaoCore.EncodeBase64Url(data));
            try { await SendAttachmentAsync(voice, targetContact, caption: string.Empty); }
            catch
            {
                if (_selectedContact?.AccountId == targetContact?.AccountId) StagedAttachments.Add(new TaoStagedAttachmentViewModel(voice));
                throw;
            }
            await file.DeleteAsync();
        }
        catch (Exception exception)
        {
            recorder.Dispose();
            ConnectionStatus.Text = TaoText.Get("voice_failed", exception.Message);
        }
        finally
        {
            _audioRecordingCanceled = false;
            _audioReleasePending = false;
        }
    }

    private async void Attach_Click(object sender, RoutedEventArgs eventArgs)
    {
        if (_selectedContact is null || _identity is null)
        {
            return;
        }

        try
        {
            var picker = new FileOpenPicker();
            picker.FileTypeFilter.Add("*");
            WinRT.Interop.InitializeWithWindow.Initialize(
                picker,
                WinRT.Interop.WindowNative.GetWindowHandle(App.MainWindowInstance!));
            await StageFilesAsync(await picker.PickMultipleFilesAsync());
        }
        catch (Exception exception)
        {
            ConnectionStatus.Text = TaoText.Get("attachment_failed", exception.Message);
        }
    }

    private async Task StageFilesAsync(IEnumerable<StorageFile> files, ObservableCollection<TaoStagedAttachmentViewModel>? into = null)
    {
        var tray = into ?? StagedAttachments;
        var stagedCount = 0;
        foreach (var file in files)
        {
            // One message carries up to ten (docs/protocol.md "Several attachments"); the rest are refused.
            if (tray.Count >= TaoAlbum.PerMessage)
            {
                ConnectionStatus.Text = TaoAlbum.LimitMessage;
                return;
            }
            if (TaoVideoFiles.IsVideo(file))
            {
                tray.Add(new TaoStagedAttachmentViewModel(await PrepareVideoAttachmentAsync(file)));
                stagedCount++;
                continue;
            }

            // Reading and base64-encoding runs on the thread pool, not the UI thread (docs/client.md "File transfer"). There
            // is no size limit: a file over 64 MiB goes in parts (docs/protocol.md "Big files in parts").
            var data = await Task.Run(async () =>
            {
                await using var source = await file.OpenStreamForReadAsync();
                using var buffer = new MemoryStream();
                var block = new byte[81920];
                while (true)
                {
                    var count = await source.ReadAsync(block);
                    if (count == 0) break;
                    buffer.Write(block, 0, count);
                }
                return TaoCore.EncodeBase64Url(buffer.GetBuffer().AsSpan(0, (int)buffer.Length));
            });

            var mimeType = string.IsNullOrWhiteSpace(file.ContentType)
                ? "application/octet-stream"
                : file.ContentType;
            // A message has one voice note at most: a second audio file goes as a plain file.
            var kind = mimeType.StartsWith("image/", StringComparison.OrdinalIgnoreCase)
                ? "image"
                : mimeType.StartsWith("audio/", StringComparison.OrdinalIgnoreCase)
                    && !tray.Any(staged => staged.Payload.Kind == "audio")
                    ? "audio"
                    : "file";
            tray.Add(new TaoStagedAttachmentViewModel(new TaoMessageAttachmentPayload(
                kind,
                file.Name,
                mimeType,
                data)));
            stagedCount++;
        }

        if (stagedCount > 0)
        {
            ConnectionStatus.Text = TaoText.Count("attachments_ready", tray.Count);
        }
    }

    private async void PlayAudio_Click(object sender, RoutedEventArgs eventArgs)
    {
        if (sender is not FrameworkElement { DataContext: TaoMessageAttachmentViewModel attachment }
            || attachment.AudioPlayer is null)
        {
            return;
        }

        var identity = _identity;
        var chatId = _selectedContact?.AccountId;
        var generation = ++_audioPlayGeneration;
        try
        {
            var filename = Path.GetFileName(attachment.Filename);
            if (string.IsNullOrWhiteSpace(filename))
            {
                filename = "voice-message.m4a";
            }
            var file = await (await TemporaryFolderAsync()).CreateFileAsync(
                filename,
                CreationCollisionOption.GenerateUniqueName);
            TrackPlaybackFile(file.Path); // Deleted when this playback stops.
            await FileIO.WriteBytesAsync(file, await FetchAttachmentBytesAsync(attachment));
            if (!ReferenceEquals(identity, _identity) || chatId != _selectedContact?.AccountId || generation != _audioPlayGeneration) return;
            if (_activeAudioPlayer is not null && _activeAudioPlayer != attachment.AudioPlayer)
            {
                StopMediaElement(_activeAudioPlayer);
                _activeAudioPlayer.Visibility = Visibility.Collapsed;
            }
            var player = await PrepareAudioOutputAsync(attachment.AudioPlayer);
            if (!ReferenceEquals(identity, _identity) || chatId != _selectedContact?.AccountId || generation != _audioPlayGeneration) return;
            player.Source = MediaSource.CreateFromStorageFile(file);
            player.Play();
            attachment.AudioPlayer.Visibility = Visibility.Visible;
            _activeAudioPlayer = attachment.AudioPlayer;
        }
        catch (Exception exception)
        {
            ConnectionStatus.Text = TaoText.Get("audio_failed", exception.Message);
        }
    }

    /** An album tile: a video plays as its own bubble would, a photo opens like the Open button. */
    private async void AlbumTile_Click(object sender, RoutedEventArgs eventArgs)
    {
        if (sender is not FrameworkElement { DataContext: TaoMessageAttachmentViewModel attachment }) return;
        if (attachment.IsVideo)
        {
            PlayVideo_Click(sender, eventArgs);
            return;
        }
        await GuardAsync(() => OpenAttachmentExternallyAsync(attachment));
    }

    private async void OpenAttachment_Click(object sender, RoutedEventArgs eventArgs)
    {
        if (sender is not FrameworkElement { DataContext: TaoMessageAttachmentViewModel attachment })
        {
            return;
        }

        await GuardAsync(() => OpenAttachmentExternallyAsync(attachment));
    }

    private async Task OpenAttachmentExternallyAsync(TaoMessageAttachmentViewModel attachment)
    {
        try
        {
            var filename = Path.GetFileName(attachment.Filename);
            if (string.IsNullOrWhiteSpace(filename))
            {
                filename = "attachment.bin";
            }
            var file = await (await TemporaryFolderAsync()).CreateFileAsync(
                filename,
                CreationCollisionOption.GenerateUniqueName);
            await FileIO.WriteBytesAsync(file, await FetchAttachmentBytesAsync(attachment));
            await Windows.System.Launcher.LaunchFileAsync(file);
        }
        catch (Exception exception)
        {
            ConnectionStatus.Text = TaoText.Get("attachment_open_failed", exception.Message);
        }
    }

    private async void SaveAttachment_Click(object sender, RoutedEventArgs eventArgs)
    {
        if (sender is not FrameworkElement { DataContext: TaoMessageAttachmentViewModel attachment })
        {
            return;
        }

        await SaveAttachmentAsync(attachment);
    }

    private async Task SaveAttachmentAsync(TaoMessageAttachmentViewModel attachment)
    {
        try
        {
            var extension = Path.GetExtension(attachment.Filename);
            if (string.IsNullOrWhiteSpace(extension))
            {
                extension = ".bin";
            }
            var picker = new FileSavePicker
            {
                SuggestedFileName = string.IsNullOrWhiteSpace(attachment.Filename)
                    ? "attachment"
                    : Path.GetFileName(attachment.Filename)
            };
            picker.FileTypeChoices.Add(TaoText.Get("attachment"), [extension]);
            WinRT.Interop.InitializeWithWindow.Initialize(
                picker,
                WinRT.Interop.WindowNative.GetWindowHandle(App.MainWindowInstance!));
            var file = await picker.PickSaveFileAsync();
            if (file is not null)
            {
                await FileIO.WriteBytesAsync(file, await FetchAttachmentBytesAsync(attachment));
                ConnectionStatus.Text = TaoText.Get("attachment_saved");
            }
        }
        catch (Exception exception)
        {
            ConnectionStatus.Text = TaoText.Get("attachment_save_failed", exception.Message);
        }
    }

    private async Task SendAttachmentAsync(
        TaoMessageAttachmentPayload attachment,
        TaoContactViewModel? targetContact = null,
        string? caption = null)
    {
        var contact = targetContact ?? _selectedContact;
        if (contact is null || _identity is null || _publicIdentity is null)
        {
            return;
        }
        if (contact.PendingKeys is not null)
        {
            // docs/client.md "Key pinning and the safety code": nothing is sealed to a key held aside.
            ConnectionStatus.Text = HeldKeysNotice(contact);
            return;
        }

        var text = caption ?? ComposerBox.Text.Trim();
        var clearComposer = contact.AccountId == _selectedContact?.AccountId
            && string.Equals(ComposerBox.Text.Trim(), text, StringComparison.Ordinal);
        var clientMessageId = Guid.NewGuid().ToString("N");
        var replyTo = contact.AccountId == _selectedContact?.AccountId ? _pendingReply : null;
        var attachments = new[] { await PrepareAttachmentAsync(contact.AccountId, attachment) };
        var payloadJson = JsonSerializer.Serialize(new TaoSyncPayload(
            "v1",
            "tao-silence-message",
            text,
            attachments,
            null,
            clientMessageId,
            null,
            ReplyTo: replyTo?.ToElement()), MessageJsonOptions);
        var envelopeJson = CreateChatEnvelope(contact.AccountId, contact.EncryptionPublicKey, payloadJson);
        var envelope = JsonSerializer.Deserialize<MessageEnvelope>(envelopeJson, MessageJsonOptions)
            ?? throw new InvalidDataException("The Rust core returned an empty message envelope.");
        await _localStore.SaveOutgoingAsync(
            clientMessageId,
            contact.AccountId,
            text,
            envelope.SentAt,
            envelopeJson,
            clientMessageId,
            envelope.MessageId,
            attachments: attachments);
        await _localStore.SaveReplyAsync(clientMessageId, replyTo);
        if (replyTo is not null) ClearPendingReply();
        if (clearComposer && text.Length > 0)
        {
            ComposerBox.Text = string.Empty;
            await SaveComposerDraftAsync();
        }
        await LoadMessagesAsync(contact);
        if (_selectedContact?.AccountId == contact.AccountId)
        {
            ClearUnreadBand();
            ScrollMainChatToLatest();
        }
        try
        {
            await FlushOutboxAsync();
            await LoadMessagesAsync(contact);
            ConnectionStatus.Text = TakeBlockedNotice() ?? TaoText.Get("attachment_sent");
        }
        catch (Exception exception)
        {
            ConnectionStatus.Text = Queued(TaoText.Get("attachment"), exception, _selectedContact?.AccountId);
        }
    }

    private void RemoveStagedAttachment_Click(object sender, RoutedEventArgs eventArgs)
    {
        if (sender is FrameworkElement { DataContext: TaoStagedAttachmentViewModel attachment })
        {
            // The same tile is drawn in the chat's tray, the thread's and the thread window's.
            if (!StagedAttachments.Remove(attachment) && !ThreadStagedAttachments.Remove(attachment)) _threadView?.Staged.Remove(attachment);
        }
    }

    private async Task SendStagedAttachmentsAsync(string text)
    {
        var contact = _selectedContact;
        if (contact is null || _identity is null || _publicIdentity is null)
        {
            return;
        }

        var clientMessageId = Guid.NewGuid().ToString("N");
        var replyTo = _pendingReply;
        var attachments = new List<TaoMessageAttachmentPayload>();
        foreach (var staged in StagedAttachments.ToArray())
            attachments.Add(await PrepareAttachmentAsync(contact.AccountId, staged.Payload));
        var payload = JsonSerializer.Serialize(new TaoSyncPayload(
            "v1",
            "tao-silence-message",
            text,
            attachments,
            null,
            clientMessageId,
            null,
            ReplyTo: replyTo?.ToElement()), MessageJsonOptions);
        var envelopeJson = CreateChatEnvelope(contact.AccountId, contact.EncryptionPublicKey, payload);
        var envelope = JsonSerializer.Deserialize<MessageEnvelope>(envelopeJson, MessageJsonOptions)
            ?? throw new InvalidDataException("The Rust core returned an empty message envelope.");
        await _localStore.SaveOutgoingAsync(
            clientMessageId,
            contact.AccountId,
            text,
            envelope.SentAt,
            envelopeJson,
            clientMessageId,
            envelope.MessageId,
            attachments: attachments);
        await _localStore.SaveReplyAsync(clientMessageId, replyTo);
        ClearPendingReply();
        await _localStore.SaveDraftAsync(contact.AccountId, new("", []));
        if (_selectedContact?.AccountId == contact.AccountId)
        {
            ComposerBox.Text = string.Empty;
            StagedAttachments.Clear();
            await LoadMessagesAsync(contact);
            ClearUnreadBand();
            ScrollMainChatToLatest();
        }
        try
        {
            await FlushOutboxAsync();
            await LoadMessagesAsync(contact);
            ConnectionStatus.Text = TakeBlockedNotice() ?? TaoText.Get("attachments_sent");
        }
        catch (Exception exception)
        {
            ConnectionStatus.Text = Queued(TaoText.Get("attachments"), exception, _selectedContact?.AccountId);
        }
    }

    private async void ComposerBox_KeyDown(object sender, KeyRoutedEventArgs eventArgs)
    {
        if (eventArgs.Key != Windows.System.VirtualKey.Enter || IsShiftPressed())
        {
            return;
        }

        eventArgs.Handled = true;
        await GuardAsync(() => SendCurrentMessageAsync());
    }

    private async void ThreadComposerBox_KeyDown(object sender, KeyRoutedEventArgs eventArgs)
    {
        if (eventArgs.Key != Windows.System.VirtualKey.Enter || IsShiftPressed())
        {
            return;
        }

        eventArgs.Handled = true;
        if (ThreadSendButton.IsEnabled)
        {
            await GuardAsync(() => SendThreadReplyAsync());
        }
    }

    private static bool IsShiftPressed() =>
        InputKeyboardSource.GetKeyStateForCurrentThread(Windows.System.VirtualKey.Shift).HasFlag(CoreVirtualKeyStates.Down);

    private async void Send_Click(object sender, RoutedEventArgs eventArgs) => await GuardAsync(() => SendCurrentMessageAsync());

    private async Task SendCurrentMessageAsync()
    {
        var contact = _selectedContact;
        var identity = _identity;
        var text = ComposerBox.Text.Trim();
        if (!SendButton.IsEnabled
            || (text.Length == 0 && StagedAttachments.Count == 0)
            || _selectedContact is null || _identity is null || _publicIdentity is null)
        {
            return;
        }

        SendButton.IsEnabled = false;
        ComposerBox.IsEnabled = false;
        try
        {
            if (StagedAttachments.Count > 0)
            {
                await SendStagedAttachmentsAsync(text);
                return;
            }

            // A client_message_id names the message the same way on every copy, so it can be deleted everywhere.
            var clientMessageId = Guid.NewGuid().ToString("N");
            var replyTo = _pendingReply;
            var payloadJson = JsonSerializer.Serialize(
                new TaoSyncPayload("v1", "tao-silence-message", text, [], null, clientMessageId, null, ReplyTo: replyTo?.ToElement(),
                    LinkPreview: TakeDraftPreviewRemoval(contact!.AccountId, text) ? TaoLinkPreviewPayload.No : null),
                MessageJsonOptions);
            await NoteNoPreviewAsync(payloadJson, clientMessageId);
            var envelopeJson = CreateChatEnvelope(contact.AccountId, contact.EncryptionPublicKey, payloadJson);
            var envelope = JsonSerializer.Deserialize<MessageEnvelope>(envelopeJson, MessageJsonOptions)
                ?? throw new InvalidDataException("The Rust core returned an empty message envelope.");

            await _localStore.SaveOutgoingAsync(
                clientMessageId,
                contact.AccountId,
                text,
                envelope.SentAt,
                envelopeJson,
                clientMessageId,
                envelope.MessageId);
            await _localStore.SaveReplyAsync(clientMessageId, replyTo);
            ClearPendingReply();
            await _localStore.SaveDraftAsync(contact.AccountId, new("", []));
            if (!ReferenceEquals(identity, _identity)) return;
            if (_selectedContact?.AccountId != contact.AccountId) { await FlushOutboxAsync(); return; }
            Messages.Add(new TaoMessageViewModel(
                new TaoStoredMessage(
                    clientMessageId,
                    contact.AccountId,
                    "outgoing",
                    text,
                    envelope.SentAt,
                    null,
                    "pending",
                    clientMessageId,
                    envelope.MessageId),
                _publicIdentity.AccountId,
                ActualTheme));
            ComposerBox.Text = string.Empty;
            await SaveComposerDraftAsync();
            ClearUnreadBand();
            ScrollMainChatToLatest();
            // The message is kept: the next one can be written while this one goes out.
            ComposerBox.IsEnabled = CanSendTo(_selectedContact);
            FocusComposer(ComposerBox);

            try
            {
                await FlushOutboxAsync();
                await LoadMessagesAsync(_selectedContact);
                ConnectionStatus.Text = TakeBlockedNotice() ?? TaoText.Get("status_connected");
            }
            catch (Exception exception)
            {
                ConnectionStatus.Text = Queued(TaoText.Get("status_message"), exception, _selectedContact?.AccountId);
            }
        }
        catch (Exception exception)
        {
            ConnectionStatus.Text = Describe(exception, _selectedContact?.AccountId);
        }
        finally
        {
            var canSend = CanSendTo(_selectedContact);
            var typing = ComposerBox.IsEnabled;
            ComposerBox.IsEnabled = canSend;
            SendButton.IsEnabled = canSend;
            if (!typing && _selectedContact?.AccountId == contact?.AccountId) FocusComposer(ComposerBox);
        }
    }

    private void MessageActions_Click(object sender, RoutedEventArgs eventArgs)
    {
        if (sender is not FrameworkElement element || element.DataContext is not TaoMessageViewModel message)
        {
            return;
        }

        ShowMessageActions(element, message);
    }

    private void ShowMessageActions(FrameworkElement element, TaoMessageViewModel message)
    {
        if (message.IsSystem || _messageMenuOpen) return; // One right click can reach both the text and its bubble.
        var flyout = new MenuFlyout();
        if (message.IsBlockedByPeer && IsGroupChat(message.ContactId))
        {
            // A group send that could not go: this account left the group or it is archived (docs/group-chats.md §6.2).
            flyout.Items.Add(new MenuFlyoutItem { Text = TaoText.Get(GroupOf(message.ContactId)?.Archived == true ? "group_readonly_archived" : "group_readonly_removed"), Icon = new FontIcon { Glyph = "\uE783" }, IsEnabled = false });
            flyout.Items.Add(new MenuFlyoutSeparator());
        }
        else if (message.IsBlockedByPeer)
        {
            // docs/client-ui.md §4.22.4: a message refused with 403 blocked says why in its menu; there is no Retry.
            flyout.Items.Add(new MenuFlyoutItem { Text = TaoText.Get("blocked_by_peer", NameOf(message.ContactId)), Icon = new FontIcon { Glyph = "\uE783" }, IsEnabled = false });
            flyout.Items.Add(new MenuFlyoutSeparator());
        }
        if (message.IsFrozenPeer)
        {
            // docs/client-ui.md §4.22.7: a message refused with 403 account_frozen says why in its menu; there is no Retry.
            flyout.Items.Add(new MenuFlyoutItem { Text = TaoText.Get("frozen_peer"), Icon = new FontIcon { Glyph = "\uE783" }, IsEnabled = false });
            flyout.Items.Add(new MenuFlyoutSeparator());
        }
        if (message.CanRetry)
        {
            flyout.Items.Add(new MenuFlyoutItem
            {
                Text = message.RetryLabel,
                Icon = new SymbolIcon(Symbol.Refresh),
                Tag = new TaoMessageAction("retry", message.ContactId, message.MessageId, null)
            });
            flyout.Items.Add(new MenuFlyoutSeparator());
        }
        var chatKind = _contacts.FirstOrDefault(item => item.AccountId == message.ContactId)?.Kind ?? "person";
        var canThread = message.ThreadRootMessageId is null && message.ContactId != _publicIdentity?.AccountId;
        var defaultMode = TaoReplies.DefaultReply(chatKind, canThread, TaoReplies.ParseQuickReply(TaoClientPreferences.QuickReply));
        var replyItem = new MenuFlyoutItem
        {
            Text = TaoText.Get("reply"),
            Tag = new TaoMessageAction("reply", message.ContactId, message.MessageId, null, message.ThreadRootMessageId)
        };
        var threadItem = new MenuFlyoutItem
        {
            Text = message.ThreadRootMessageId is null ? TaoText.Get("reply_in_thread") : TaoText.Get("message_open_thread"),
            Tag = new TaoMessageAction(
                "thread",
                message.ContactId,
                message.MessageId,
                null,
                message.ThreadRootMessageId)
        };
        if (defaultMode == TaoReplyMode.Quote)
        {
            flyout.Items.Add(replyItem);
            flyout.Items.Add(threadItem);
        }
        else
        {
            flyout.Items.Add(threadItem);
            flyout.Items.Add(replyItem);
        }
        // docs/client-ui.md §4.8: only for a message that has a thread.
        if (message.ThreadRootMessageId is null && message.HasThreadReplies)
        {
            flyout.Items.Add(new MenuFlyoutItem
            {
                Text = TaoText.Get("thread_window"),
                Icon = new FontIcon { Glyph = "\uE8A7" },
                Tag = new TaoMessageAction("thread-window", message.ContactId, message.MessageId, null)
            });
        }
        foreach (var item in CopyTextMenuItems(message)) flyout.Items.Add(item);
        foreach (var item in LinkMenuItems(message)) flyout.Items.Add(item);
        flyout.Items.Add(new MenuFlyoutSeparator());
        flyout.Items.Add(new MenuFlyoutItem
        {
            Text = FindPin(message) is null ? TaoText.Get("message_pin") : TaoText.Get("message_unpin"),
            Tag = new TaoMessageAction(
                FindPin(message) is null ? "pin" : "unpin",
                message.ContactId,
                message.MessageId,
                null)
        });
        if (TaoGroups.IsSharedChat(message.ContactId)) flyout.Items.RemoveAt(flyout.Items.Count - 1); // We and groups have no pins.
        flyout.Items.Add(new MenuFlyoutItem { Text = TaoText.Get("forward_menu"), Tag = new TaoMessageAction("forward", message.ContactId, message.MessageId, null) });
        foreach (var emoji in new[] { "👍", "❤️", "😂", "🎉", "🔥", "😮", "😢", "🙏" })
        {
            flyout.Items.Add(new MenuFlyoutItem
            {
                Text = emoji,
                Tag = new TaoMessageAction("reaction", message.ContactId, message.MessageId, emoji)
            });
        }
        if (CopyMediaMenuItem(message) is { } copyMedia)
        {
            flyout.Items.Add(new MenuFlyoutSeparator());
            flyout.Items.Add(copyMedia);
        }
        if (!string.IsNullOrWhiteSpace(message.Text))
        {
            flyout.Items.Add(new MenuFlyoutSeparator());
            flyout.Items.Add(new MenuFlyoutItem
            {
                Text = TaoText.Get("ai_translate"),
                Tag = new TaoMessageAction("ai-translate", message.ContactId, message.MessageId, null)
            });
            flyout.Items.Add(new MenuFlyoutItem
            {
                Text = TaoText.Get("ai_extract_tasks"),
                Tag = new TaoMessageAction("ai-extract-tasks", message.ContactId, message.MessageId, null)
            });
        }
        if (message.CanEdit)
        {
            flyout.Items.Add(new MenuFlyoutSeparator());
            flyout.Items.Add(new MenuFlyoutItem
            {
                Text = TaoText.Get("common_edit"),
                Tag = new TaoMessageAction("edit", message.ContactId, message.MessageId, null)
            });
        }
        if (ReportableAuthor(message) is not null)
        {
            // docs/client-ui.md §4.22.4: report_message, others' messages only, in the last group before Delete.
            flyout.Items.Add(new MenuFlyoutSeparator());
            flyout.Items.Add(new MenuFlyoutItem
            {
                Text = TaoText.Get("report_message"),
                Icon = new FontIcon { Glyph = "\uE730" },
                Tag = new TaoMessageAction("report", message.ContactId, message.MessageId, null)
            });
        }
        if (_supportsMessageDelete && (!TaoGroups.IsSharedChat(message.ContactId) || message.CanEdit))
        {
            // Any message of a direct chat or Saved Messages, the other side's too; destructive, so last.
            flyout.Items.Add(new MenuFlyoutSeparator());
            flyout.Items.Add(DeleteMessageMenuItem(message));
        }
        foreach (var item in flyout.Items.OfType<MenuFlyoutItem>())
        {
            item.Click += MessageAction_Click;
        }
        flyout.Closed += (_, _) => _messageMenuOpen = false;
        _messageMenuOpen = true;
        flyout.ShowAt(element);
    }

    private static MenuFlyoutItem DeleteMessageMenuItem(TaoMessageViewModel message) => new()
    {
        Text = TaoText.Get("delete_menu"),
        Icon = new SymbolIcon(Symbol.Delete),
        Tag = new TaoMessageAction("delete", message.ContactId, message.MessageId, null)
    };

    /** Thread replies have no actions button; right-click offers Delete… there. */
    private void ThreadMessage_RightTapped(object sender, RightTappedRoutedEventArgs args)
    {
        if (sender is not FrameworkElement { DataContext: TaoMessageViewModel message } element) return;
        ShowMessageActions(element, message);
        args.Handled = true;
    }

    private PinnedMessage? FindPin(TaoMessageViewModel message)
    {
        if (!_pinsByContact.TryGetValue(message.ContactId, out var pins))
        {
            return null;
        }

        return pins.FirstOrDefault(pin =>
            (!string.IsNullOrWhiteSpace(message.ClientMessageId)
                && pin.MessageRef.ClientMessageId == message.ClientMessageId)
            || (!string.IsNullOrWhiteSpace(message.TransportMessageId)
                && pin.MessageRef.TransportMessageId == message.TransportMessageId)
            || pin.MessageRef.ClientMessageId == message.MessageId
            || pin.MessageRef.TransportMessageId == message.MessageId);
    }

    private async Task LoadPinnedMessagesAsync(TaoContactViewModel contact)
    {
        if (contact.AccountId == _publicIdentity?.AccountId || TaoGroups.IsSharedChat(contact.AccountId)) { _pinsByContact[contact.AccountId] = []; UpdatePinnedMessageBar(); return; }
        try
        {
            EnsureServerClient();
            var response = await _server!.GetPinnedMessagesAsync(contact.AccountId);
            _pinsByContact[contact.AccountId] = await WithoutDeletedPinsAsync(contact.AccountId, response.Pins);
            if (_selectedContact?.AccountId == contact.AccountId)
            {
                UpdatePinnedMessageBar();
            }
        }
        catch (Exception exception)
        {
            _pinsByContact[contact.AccountId] = [];
            if (_selectedContact?.AccountId == contact.AccountId)
            {
                UpdatePinnedMessageBar();
                ConnectionStatus.Text = TaoText.Get("pins_failed", exception.Message);
            }
        }
    }

    private async Task TogglePinAsync(TaoContactViewModel contact, TaoMessageViewModel message)
    {
        try
        {
            EnsureServerClient();
            var existing = FindPin(message);
            if (existing is null)
            {
                await _server!.PinMessageAsync(
                    contact.AccountId,
                    message.ClientMessageId,
                    message.TransportMessageId ?? message.MessageId);
            }
            else
            {
                await _server!.DeletePinnedMessageAsync(contact.AccountId, existing.PinId);
            }
            await LoadPinnedMessagesAsync(contact);
            ConnectionStatus.Text = existing is null ? TaoText.Get("message_pinned") : TaoText.Get("message_unpinned");
        }
        catch (Exception exception)
        {
            ConnectionStatus.Text = TaoText.Get("pin_failed", exception.Message);
        }
    }

    private void UpdatePinnedMessageBar()
    {
        if (_selectedContact is null
            || !_pinsByContact.TryGetValue(_selectedContact.AccountId, out var pins)
            || pins.Count == 0)
        {
            PinnedMessagePanel.Visibility = Visibility.Collapsed;
            return;
        }

        var pin = pins.MaxBy(item => item.PinnedAt)!;
        var message = Messages.FirstOrDefault(item =>
            (!string.IsNullOrWhiteSpace(pin.MessageRef.ClientMessageId)
                && item.ClientMessageId == pin.MessageRef.ClientMessageId)
            || (!string.IsNullOrWhiteSpace(pin.MessageRef.TransportMessageId)
                && item.TransportMessageId == pin.MessageRef.TransportMessageId)
            || item.MessageId == pin.MessageRef.ClientMessageId
            || item.MessageId == pin.MessageRef.TransportMessageId);
        PinnedMessageText.Text = message is null
            ? TaoText.Get("pinned_message")
            : message.Location is { } location
                ? location.Preview
                : string.IsNullOrWhiteSpace(message.Text)
                    ? message.ContactCard?.Summary ?? message.Attachments.FirstOrDefault()?.Label ?? TaoText.Get("pinned_message")
                    : message.Text.ReplaceLineEndings(" ");
        PinnedMessagePanel.Visibility = Visibility.Visible;
    }

    private async void JumpToPinnedMessage_Click(object sender, RoutedEventArgs eventArgs)
    {
        if (_selectedContact is not { } contact
            || !_pinsByContact.TryGetValue(contact.AccountId, out var pins)
            || pins.Count == 0)
        {
            return;
        }

        var pin = pins.MaxBy(item => item.PinnedAt)!;
        await GuardAsync(async () =>
        {
            TaoMessageViewModel? message = null;
            foreach (var id in new[] { pin.MessageRef.ClientMessageId, pin.MessageRef.TransportMessageId })
                if (message is null && !string.IsNullOrWhiteSpace(id)) message = await ReachMessageAsync(contact, id);
            if (message is null) ConnectionStatus.Text = TaoText.Get("pinned_not_loaded");
            else JumpTo(MessagesList, message);
        });
    }

    private async void BotButton_Click(object sender, RoutedEventArgs eventArgs)
    {
        if (sender is not FrameworkElement { DataContext: TaoBotButtonViewModel button }
            || !button.IsEnabled
            || !_botButtonSendsInFlight.Add(button.SourceMessageId))
        {
            return;
        }

        var contact = _contacts.FirstOrDefault(item => item.AccountId == button.ContactId);
        var source = ShownMessages
            .FirstOrDefault(message => message.MessageId == button.SourceMessageId);
        if (_identity is null)
        {
            _botButtonSendsInFlight.Remove(button.SourceMessageId);
            return;
        }

        if (button.MiniAppInstanceId is { } miniAppInstanceId)
        {
            try
            {
                // A Mini App's button only from a bot; its header names the app and bot this PC knows.
                if (MiniAppButtonBot(button) is { } buttonBot) await OpenMiniAppAsync(button.Title, miniAppInstanceId, buttonBot);
            }
            catch (Exception exception)
            {
                ConnectionStatus.Text = TaoText.Get("mini_app_failed", exception.Message);
            }
            finally
            {
                _botButtonSendsInFlight.Remove(button.SourceMessageId);
            }
            return;
        }

        if (contact is null || source is null)
        {
            _botButtonSendsInFlight.Remove(button.SourceMessageId);
            return;
        }

        try
        {
            var clientMessageId = Guid.NewGuid().ToString("N");
            var buttonReply = new TaoButtonReplyPayload(button.Title, button.ChatText, button.MessageText);
            var payloadJson = JsonSerializer.Serialize(
                new TaoSyncPayload(
                    "v1",
                    "tao-silence-message",
                    button.MessageText,
                    [],
                    null,
                    clientMessageId,
                    null,
                    source.ThreadRootMessageId,
                    buttonReply),
                MessageJsonOptions);
            var envelopeJson = CreateChatEnvelope(contact.AccountId, contact.EncryptionPublicKey, payloadJson);
            var envelope = JsonSerializer.Deserialize<MessageEnvelope>(envelopeJson, MessageJsonOptions)
                ?? throw new InvalidDataException("The Rust core returned an empty message envelope.");
            await _localStore.SaveOutgoingAsync(
                clientMessageId,
                contact.AccountId,
                button.ChatText,
                envelope.SentAt,
                envelopeJson,
                clientMessageId,
                envelope.MessageId,
                source.ThreadRootMessageId,
                buttonReply);
            await _localStore.MarkBotButtonsAnsweredAsync(source.MessageId);
            await LoadMessagesAsync(contact);
            try
            {
                await FlushOutboxAsync();
                await LoadMessagesAsync(contact);
                ConnectionStatus.Text = TakeBlockedNotice() ?? TaoText.Get("status_connected");
            }
            catch (Exception exception)
            {
                ConnectionStatus.Text = Queued(TaoText.Get("status_button_reply"), exception, _selectedContact?.AccountId);
            }
        }
        catch (Exception exception)
        {
            ConnectionStatus.Text = TaoText.Get("button_failed", exception.Message);
        }
        finally
        {
            _botButtonSendsInFlight.Remove(button.SourceMessageId);
        }
    }

    private async Task RefreshMiniAppsAsync()
    {
        if (_server is null) return;
        _supportsMiniAppLaunchpad = await _server.SupportsMiniAppLaunchpadAsync();
        var label = TaoMiniAppText.Get("Apps");
        MiniAppsLabel.Text = label;
        ToolTipService.SetToolTip(MiniAppsButton, label);
        AutomationProperties.SetName(MiniAppsButton, label);
        // Not only once there are apps: an empty launchpad says how apps arrive.
        MiniAppsButton.Visibility = _server.SupportsMiniApps || _supportsMiniAppLaunchpad ? Visibility.Visible : Visibility.Collapsed;
        _miniApps = _supportsMiniAppLaunchpad ? (await _server.GetMiniAppsAsync()).Instances : [];
        MiniAppMetadataChanged?.Invoke();
    }

    private bool IsMiniAppPinned(string id) => _miniApps.Any(app => app.InstanceId == id && app.PinnedAt is not null);

    private async Task ToggleMiniAppPinAsync(string id)
    {
        if (_server is null || !_supportsMiniAppLaunchpad) return;
        var updated = await _server.PinMiniAppAsync(id, !IsMiniAppPinned(id));
        var index = _miniApps.FindIndex(app => app.InstanceId == id);
        if (index >= 0) _miniApps[index] = updated;
        else _miniApps.Insert(0, updated);
        if (_server.SupportsMiniAppOrder) await RefreshMiniAppsAsync();
    }

    private async void MiniApps_Click(object sender, RoutedEventArgs args)
    {
        try
        {
            var editing = false;
            string? lastError = null;
            while (true)
            {
            await RefreshMiniAppsAsync();
            if (_server is null || !(_server.SupportsMiniApps || _supportsMiniAppLaunchpad)) return;
            MiniAppSummary? selected = null;
            MiniAppSummary? removing = null;
            var busy = false;
            var rows = new StackPanel { Spacing = 12, MinWidth = 440 };
            var status = new TextBlock { Text = lastError ?? "", TextWrapping = TextWrapping.Wrap };
            var dialog = new ContentDialog { Title = TaoMiniAppText.Get("Apps"), CloseButtonText = TaoMiniAppText.Get("Close"), XamlRoot = Content.XamlRoot,
                Content = new ScrollViewer { Content = rows, MaxHeight = 560 } };
            void Render()
            {
                rows.Children.Clear();
                rows.Children.Add(status);
                if (_server is { SupportsMiniAppOrder: true })
                {
                    var edit = new Button { Content = TaoMiniAppText.Get(editing ? "Done" : "Edit Apps") };
                    edit.Click += (_, _) => { editing = !editing; Render(); };
                    rows.Children.Add(edit);
                    if (editing) rows.Children.Add(new TextBlock { Text = TaoMiniAppText.Get("Use the arrows to rearrange icons within a group."), TextWrapping = TextWrapping.Wrap });
                }
                if (_miniApps.Count == 0) rows.Children.Add(new TextBlock { Text = TaoMiniAppText.Get("No Mini Apps. Apps shared by your subscribed bots will appear here."), TextWrapping = TextWrapping.Wrap });
                foreach (var pinned in new[] { true, false })
                {
                    var apps = _miniApps.Where(app => (app.PinnedAt is not null) == pinned).ToList();
                    if (apps.Count == 0) continue;
                    rows.Children.Add(new TextBlock { Text = TaoMiniAppText.Get(pinned ? "Pinned Apps" : "Other Apps"), FontSize = 18 });
                    var grid = new GridView { SelectionMode = ListViewSelectionMode.None, IsItemClickEnabled = false,
                        ItemsPanel = (ItemsPanelTemplate)Microsoft.UI.Xaml.Markup.XamlReader.Load("<ItemsPanelTemplate xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation'><ItemsWrapGrid Orientation='Horizontal'/></ItemsPanelTemplate>") };
                    ScrollViewer.SetVerticalScrollBarVisibility(grid, ScrollBarVisibility.Disabled);
                    foreach (var app in apps)
                    {
                        var label = new StackPanel { Spacing = 8, Width = 86 };
                        label.Children.Add(CreateMiniAppIcon(app.InstanceId, app.Title, 60));
                        label.Children.Add(new TextBlock { Text = app.Title, TextAlignment = TextAlignment.Center,
                            TextWrapping = TextWrapping.Wrap, TextTrimming = TextTrimming.CharacterEllipsis, MaxLines = 2, Height = 36, FontSize = 12 });
                        var open = new Button { Content = label, Width = 100, Padding = new Thickness(4), Background = new SolidColorBrush(Microsoft.UI.Colors.Transparent), BorderThickness = new Thickness(0) };
                        void Open() { if (!busy) { selected = app; dialog.Hide(); } }
                        open.Click += (_, _) => { if (!editing) Open(); };
                        ToolTipService.SetToolTip(open, app.Title + " · " + (_contacts.FirstOrDefault(c => c.AccountId == app.BotAccountId)?.DisplayName ?? app.BotAccountId));
                        var menu = new MenuFlyout();
                        var openItem = new MenuFlyoutItem { Text = TaoMiniAppText.Get("Open") };
                        openItem.Click += (_, _) => Open();
                        menu.Items.Add(openItem);
                        var pin = new MenuFlyoutItem { Text = TaoMiniAppText.Get(pinned ? "Unpin Mini App" : "Pin Mini App") };
                        pin.Click += async (_, _) => await Mutate(() => ToggleMiniAppPinAsync(app.InstanceId));
                        menu.Items.Add(pin);
                        var cell = new StackPanel { Spacing = 4 };
                        cell.Children.Add(open);
                        if (_server is { SupportsMiniAppOrder: true })
                        {
                            var remove = new MenuFlyoutItem { Text = TaoMiniAppText.Get("Delete Mini App") };
                            remove.Click += (_, _) => { if (!busy) { removing = app; dialog.Hide(); } };
                            menu.Items.Add(remove);
                            var editItem = new MenuFlyoutItem { Text = TaoMiniAppText.Get("Edit Apps") };
                            editItem.Click += (_, _) => { editing = true; Render(); };
                            menu.Items.Add(editItem);
                            if (editing)
                            {
                                var controls = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Center, Spacing = 4 };
                                foreach (var offset in new[] { -1, 1 })
                                {
                                    var index = apps.IndexOf(app) + offset;
                                    var move = new Button { Content = offset < 0 ? "←" : "→", IsEnabled = index >= 0 && index < apps.Count, MinWidth = 44, MinHeight = 40 };
                                    var labelText = TaoMiniAppText.Get(offset < 0 ? "Move earlier" : "Move later");
                                    ToolTipService.SetToolTip(move, labelText);
                                    Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(move, labelText);
                                    move.Click += async (_, _) => await Mutate(async () => {
                                        if (_server is not { SupportsMiniAppOrder: true }) return;
                                        var ids = _miniApps.Select(item => item.InstanceId).ToList();
                                        var source = ids.IndexOf(app.InstanceId);
                                        var destination = ids.IndexOf(apps[index].InstanceId);
                                        ids.RemoveAt(source);
                                        ids.Insert(destination, app.InstanceId);
                                        _miniApps = (await _server.OrderMiniAppsAsync(ids)).Instances;
                                    });
                                    controls.Children.Add(move);
                                }
                                cell.Children.Add(controls);
                            }
                        }
                        open.ContextFlyout = menu;
                        grid.Items.Add(cell);
                    }
                    rows.Children.Add(grid);
                }
                rows.Children.Add(new TextBlock { Text = TaoMiniAppText.Get("Mini App content and state are readable by the server and bot."), TextWrapping = TextWrapping.Wrap });
            }
            async Task Mutate(Func<Task> action)
            {
                if (busy) return;
                busy = true;
                dialog.IsEnabled = false;
                try { await action(); status.Text = ""; }
                catch (Exception exception) { status.Text = exception.Message; try { await RefreshMiniAppsAsync(); } catch { } }
                finally { busy = false; dialog.IsEnabled = true; Render(); }
            }
            Render();
            await dialog.ShowAsync();
            if (removing is not null && _server is { SupportsMiniAppOrder: true })
            {
                // WinUI permits one ContentDialog at a time: close the grid before confirming.
                var confirmation = new ContentDialog {
                    Title = TaoMiniAppText.Get("Delete Mini App"), XamlRoot = Content.XamlRoot,
                    Content = new TextBlock { Text = string.Format(TaoMiniAppText.Get("Delete “{0}” and its data for this account on all devices? This cannot be undone."), removing.Title), TextWrapping = TextWrapping.Wrap },
                    PrimaryButtonText = TaoMiniAppText.Get("Delete"), CloseButtonText = TaoMiniAppText.Get("Cancel"), DefaultButton = ContentDialogButton.Close
                };
                if (await confirmation.ShowAsync() == ContentDialogResult.Primary)
                {
                    try { await _server.DeleteMiniAppAsync(removing.InstanceId); lastError = null; }
                    catch (Exception exception) { lastError = exception.Message; }
                }
                continue; // Both cancel and delete return to a refreshed launchpad.
            }
            if (selected is not null) await OpenMiniAppAsync(selected.Title, selected.InstanceId);
            break;
            }
        }
        catch (Exception exception) { ConnectionStatus.Text = exception.Message; }
    }

    private Border CreateMiniAppIcon(string id, string title, double size)
    {
        uint seed = 2166136261;
        foreach (var c in id) seed = unchecked((seed ^ c) * 16777619);
        var palette = new[] { 0x256A9Du, 0x397653u, 0x936223u, 0x9B4B4Bu, 0x516193u, 0x367B7Cu };
        var rgb = palette[seed % (uint)palette.Length];
        var color = Windows.UI.Color.FromArgb(255, (byte)(rgb >> 16), (byte)(rgb >> 8), (byte)rgb);
        var tile = new Border { Width = size, Height = size, CornerRadius = new CornerRadius(size * .23), HorizontalAlignment = HorizontalAlignment.Center };
        void Fallback() {
            var name = _miniApps.FirstOrDefault(app => app.InstanceId == id)?.Title ?? title;
            tile.Background = new SolidColorBrush(color);
            tile.Child = new TextBlock { Text = System.Globalization.StringInfo.GetNextTextElement(string.IsNullOrWhiteSpace(name) ? "?" : name.Trim()).ToUpperInvariant(), FontSize = size * .45,
                Foreground = new SolidColorBrush(Microsoft.UI.Colors.White), HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
        }
        var generation = 0;
        async void Refresh() {
            var current = ++generation;
            Fallback();
            var hash = _miniApps.FirstOrDefault(app => app.InstanceId == id)?.IconSha256;
            if (_server is not { SupportsMiniAppIcons: true } server || hash is null) return;
            try {
                var data = await server.GetMiniAppIconAsync(id, hash);
                using var stream = new InMemoryRandomAccessStream();
                using (var writer = new DataWriter(stream)) { writer.WriteBytes(data); await writer.StoreAsync(); writer.DetachStream(); }
                stream.Seek(0);
                var image = new BitmapImage { DecodePixelWidth = (int)(size * 2), DecodePixelHeight = (int)(size * 2) };
                await image.SetSourceAsync(stream);
                if (current != generation || server != _server || !tile.IsLoaded) return;
                tile.Child = null;
                tile.Background = new ImageBrush { ImageSource = image, Stretch = Stretch.UniformToFill };
            } catch (Exception) { /* Generated tile remains available offline. */ }
        }
        Fallback();
        tile.Loaded += (_, _) => { MiniAppMetadataChanged += Refresh; Refresh(); };
        tile.Unloaded += (_, _) => { MiniAppMetadataChanged -= Refresh; generation++; };
        return tile;
    }

    private void MiniAppButton_Loaded(object sender, RoutedEventArgs args)
    {
        if (sender is not Button { DataContext: TaoBotButtonViewModel viewModel } button || viewModel.MiniAppInstanceId is not { } id) return;
        // A person's message never offers a Mini App.
        if (MiniAppButtonBot(viewModel) is null) { button.Visibility = Visibility.Collapsed; return; }
        var label = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        label.Children.Add(CreateMiniAppIcon(id, viewModel.Title, 20));
        label.Children.Add(new TextBlock { Text = viewModel.Title, VerticalAlignment = VerticalAlignment.Center });
        button.Content = label;
    }

    private void MiniAppButton_RightTapped(object sender, RightTappedRoutedEventArgs args)
    {
        if (!_supportsMiniAppLaunchpad || sender is not Button { DataContext: TaoBotButtonViewModel { MiniAppInstanceId: { } id } } button) return;
        var menu = new MenuFlyout();
        var pin = new MenuFlyoutItem { Text = TaoMiniAppText.Get(IsMiniAppPinned(id) ? "Unpin Mini App" : "Pin Mini App") };
        pin.Click += async (_, _) => {
            try { await ToggleMiniAppPinAsync(id); } catch (Exception exception) { ConnectionStatus.Text = exception.Message; }
        };
        menu.Items.Add(pin);
        menu.ShowAt(button, args.GetPosition(button));
        args.Handled = true;
    }

    /** A build without a browser of its own (publish-portable.ps1 -WithoutWebView2) on a PC that has none either. */
    private async Task OfferWebViewAsync()
    {
        var dialog = new ContentDialog
        {
            Title = TaoText.Get("webview_missing_title"),
            Content = new TextBlock { Text = TaoText.Get("webview_missing_text"), TextWrapping = TextWrapping.Wrap },
            PrimaryButtonText = TaoText.Get("webview_missing_open"),
            CloseButtonText = TaoText.Get("common_cancel"),
            DefaultButton = ContentDialogButton.Primary,
            XamlRoot = Content.XamlRoot
        };
        if (await dialog.ShowAsync() == ContentDialogResult.Primary)
            await Windows.System.Launcher.LaunchUriAsync(new Uri("https://developer.microsoft.com/microsoft-edge/webview2/consumer/"));
    }

    private async Task OpenMiniAppAsync(string title, string instanceId, string? botAccountId = null)
    {
        // The header is the app's own — its launchpad record's title (else the button's) and bot (else the bot whose
        // message held the button), and says the app is not end-to-end encrypted.
        var record = _miniApps.FirstOrDefault(app => app.InstanceId == instanceId);
        if (record is { Title: { } recordTitle } && !string.IsNullOrWhiteSpace(recordTitle)) title = recordTitle;
        if (instanceId.Length is < 8 or > 128
            || instanceId.Any(character => !(char.IsAsciiLetterOrDigit(character) || character is '-' or '_')))
        {
            throw new InvalidDataException("Invalid Mini App instance id.");
        }
        if (_server is null)
        {
            throw new InvalidOperationException(TaoText.Get("mini_app_connect"));
        }
        if (TaoPortableRuntime.BrowserVersion() is null)
        {
            await OfferWebViewAsync();
            return;
        }

        var server = _server;
        var launchUrl = await server.CreateMiniAppLaunchUrlAsync(instanceId);
        var webView = new Microsoft.UI.Xaml.Controls.WebView2
        {
            MinHeight = 420,
            MinWidth = 560,
        };
        if (_space.IsPrimary) await webView.EnsureCoreWebView2Async();
        else
        {
            // What a Mini App keeps belongs to its account (docs/client.md "Several accounts").
            var environment = await Microsoft.Web.WebView2.Core.CoreWebView2Environment.CreateAsync();
            var options = environment.CreateCoreWebView2ControllerOptions();
            options.ProfileName = Slot;
            await webView.EnsureCoreWebView2Async(environment, options);
        }
        webView.CoreWebView2.Settings.AreDefaultContextMenusEnabled = false;
        webView.CoreWebView2.Settings.AreDevToolsEnabled = false;
        webView.CoreWebView2.Settings.IsStatusBarEnabled = false;
        webView.CoreWebView2.Settings.IsZoomControlEnabled = true;
        webView.CoreWebView2.Settings.IsWebMessageEnabled = true;

        ContentDialog? dialog = null;
        await webView.CoreWebView2.AddScriptToExecuteOnDocumentCreatedAsync("""
            (() => {
              let nextId = 0;
              const pending = new Map();
              window.chrome.webview.addEventListener('message', event => {
                const message = event.data;
                const resolve = pending.get(message.requestId);
                if (!resolve) return;
                pending.delete(message.requestId);
                message.error ? resolve.reject(new Error(message.error)) : resolve.resolve(message.result);
              });
              const call = (method, params = {}) => new Promise((resolve, reject) => {
                const requestId = String(++nextId);
                pending.set(requestId, { resolve, reject });
                window.chrome.webview.postMessage({ requestId, method, ...params });
              });
              Object.defineProperty(window, 'tao', { value: Object.freeze({
                getState: () => call('getState'),
                setState: (state, expectedVersion) => call('setState', { state, expectedVersion }),
                sendEvent: event => call('sendEvent', { eventId: crypto.randomUUID(), event }),
                close: () => call('close')
              }), configurable: false, writable: false });
            })();
            """);
        webView.CoreWebView2.WebMessageReceived += async (_, args) =>
        {
            var requestId = "";
            try
            {
                using var message = JsonDocument.Parse(args.WebMessageAsJson);
                var root = message.RootElement;
                requestId = root.GetProperty("requestId").GetString() ?? "";
                var method = root.GetProperty("method").GetString();
                object result;
                switch (method)
                {
                    case "getState":
                    {
                        var state = await server.GetMiniAppStateAsync(instanceId);
                        result = new { state = state.State, version = state.Version };
                        break;
                    }
                    case "setState":
                    {
                        var stateValue = root.GetProperty("state").Clone();
                        var expectedVersion = root.GetProperty("expectedVersion").GetInt64();
                        var state = await server.SetMiniAppStateAsync(
                            instanceId, stateValue, expectedVersion);
                        result = new { state = state.State, version = state.Version };
                        break;
                    }
                    case "sendEvent":
                    {
                        var eventId = root.GetProperty("eventId").GetString()
                            ?? throw new InvalidOperationException("Missing event id.");
                        var eventPayload = root.GetProperty("event").Clone();
                        await server.SendMiniAppEventAsync(instanceId, eventId, eventPayload);
                        // Server Admin changed who is on We's list: this, the admin's PC, signs it (docs/client.md "We's signed member list").
                        if (eventPayload.ValueKind == JsonValueKind.Object && eventPayload.TryGetProperty("type", out var commandType)
                            && commandType.ValueKind == JsonValueKind.String && TaoWe.ChangesList(commandType.GetString()) && _supportsWe)
                        {
                            try { await RefreshWeAsync(); } catch (Exception) { /* The next poll reads We again. */ }
                        }
                        result = new { accepted = true, eventId };
                        break;
                    }
                    case "close":
                        dialog?.Hide();
                        result = new { closed = true };
                        break;
                    default:
                        throw new InvalidOperationException("Unsupported Mini App bridge method.");
                }
                webView.CoreWebView2.PostWebMessageAsJson(JsonSerializer.Serialize(new
                {
                    requestId,
                    result,
                }));
            }
            catch (Exception exception)
            {
                webView.CoreWebView2.PostWebMessageAsJson(JsonSerializer.Serialize(new
                {
                    requestId,
                    error = exception.Message,
                }));
            }
        };
        var expectedNavigation = launchUrl.AbsoluteUri;
        webView.CoreWebView2.NavigationStarting += (_, args) =>
        {
            if (!string.Equals(args.Uri, expectedNavigation, StringComparison.Ordinal))
            {
                args.Cancel = true;
            }
        };
        var header = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        header.Children.Add(CreateMiniAppIcon(instanceId, title, 24));
        var bot = record?.BotAccountId ?? botAccountId;
        header.Children.Add(MiniAppHeaderTitle(title, bot));
        // docs/client-ui.md §4.22.4: the header's ⋯ — Report This App… and Block for its bot, never on Server Admin (the
        // account's own app) nor on an app whose bot this PC does not know.
        string? safetyAction = null;
        if (bot is not null && bot != _publicIdentity?.AccountId && (_supportsReports || (_supportsBlocks && !IsBlocked(bot))))
        {
            var menu = new MenuFlyout();
            if (_supportsReports)
            {
                var report = new MenuFlyoutItem { Text = TaoText.Get("report_app"), Icon = new FontIcon { Glyph = "\uE730" } };
                report.Click += (_, _) => { safetyAction = "report"; dialog?.Hide(); };
                menu.Items.Add(report);
            }
            if (_supportsBlocks && !IsBlocked(bot))
            {
                var block = new MenuFlyoutItem { Text = TaoText.Get("block_contact", NameOf(bot)), Icon = new FontIcon { Glyph = "\uE8F8" } };
                block.Click += (_, _) => { safetyAction = "block"; dialog?.Hide(); };
                menu.Items.Add(block);
            }
            var more = new Button { Content = new SymbolIcon(Symbol.More), Flyout = menu, Padding = new Thickness(6, 2, 6, 2), VerticalAlignment = VerticalAlignment.Center };
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(more, TaoText.Get("common_more"));
            header.Children.Add(more);
        }
        dialog = new ContentDialog
        {
            Title = header,
            Content = webView,
            CloseButtonText = TaoText.Get("common_close"),
            DefaultButton = ContentDialogButton.Close,
            XamlRoot = Content.XamlRoot,
            MinWidth = 600,
        };
        if (_supportsMiniAppLaunchpad)
        {
            dialog.SecondaryButtonText = TaoMiniAppText.Get(IsMiniAppPinned(instanceId) ? "Unpin Mini App" : "Pin Mini App");
            dialog.SecondaryButtonClick += async (_, args) => {
                args.Cancel = true;
                var deferral = args.GetDeferral();
                dialog.IsSecondaryButtonEnabled = false;
                try { await ToggleMiniAppPinAsync(instanceId); dialog.SecondaryButtonText = TaoMiniAppText.Get(IsMiniAppPinned(instanceId) ? "Unpin Mini App" : "Pin Mini App"); }
                catch (Exception exception) { dialog.Title = $"{title} — {exception.Message}"; }
                finally { dialog.IsSecondaryButtonEnabled = true; deferral.Complete(); }
            };
        }
        // Typing goes to the page, not the Close button: the field it focuses takes the keys at once.
        dialog.Opened += (_, _) => webView.Focus(FocusState.Programmatic);
        webView.CoreWebView2.NavigationCompleted += (_, _) => webView.Focus(FocusState.Programmatic);
        webView.Source = launchUrl;
        await dialog.ShowAsync();
        webView.Close(); // The page and its browser process go with the dialog.
        if (bot is null) return;
        if (safetyAction == "report") await ShowReportAsync(bot, chatId: null, miniAppInstanceId: instanceId);
        else if (safetyAction == "block") await ConfirmBlockAsync(bot);
    }

    private async Task RunAIActionAsync(string action, TaoMessageViewModel message)
    {
        if (_identity is null)
        {
            return;
        }

        var actionTitle = action == "ai-translate" ? TaoText.Get("ai_translate") : TaoText.Get("ai_extract_tasks");
        var prompt = action == "ai-translate"
            ? $"Translate the supplied message into {System.Globalization.CultureInfo.CurrentUICulture.NativeName}. Preserve its meaning, tone, names, and formatting. Return only the translation."
            : "Extract actionable tasks and any dates or deadlines from the supplied text. Reply in concise Markdown as a checklist. Do not invent tasks or dates. If there are no actionable tasks, say so.";
        EnsureServerClient();
        var models = new List<AIModelInfo>();
        try
        {
            models = (await _server!.GetAIModelsAsync()).Models;
        }
        catch (Exception exception)
        {
            ConnectionStatus.Text = TaoText.Get("ai_models_failed", exception.Message);
        }
        if (models.Count == 0)
        {
            models.Add(new AIModelInfo("openai/gpt-4o-mini", "GPT-4o mini", null));
        }
        var modelPicker = new ComboBox { Header = TaoText.Get("ai_model"), HorizontalAlignment = HorizontalAlignment.Stretch };
        foreach (var model in models)
        {
            modelPicker.Items.Add(new ComboBoxItem { Content = model.Name, Tag = model.Id });
        }
        modelPicker.SelectedIndex = 0;
        var confirmation = new ContentDialog
        {
            Title = TaoText.Get("ai_title", actionTitle),
            Content = new StackPanel
            {
                Spacing = 12,
                Children =
                {
                    modelPicker,
                    new TextBox
                    {
                        Text = message.Text,
                        IsReadOnly = true,
                        AcceptsReturn = true,
                        MaxHeight = 180,
                        TextWrapping = TextWrapping.Wrap
                    },
                    new TextBlock
                    {
                        Text = TaoText.Get("ai_warning"),
                        TextWrapping = TextWrapping.Wrap
                    }
                }
            },
            PrimaryButtonText = TaoText.Get("ai_send"),
            CloseButtonText = TaoText.Get("common_cancel"),
            DefaultButton = ContentDialogButton.Primary,
            XamlRoot = Content.XamlRoot
        };
        if (await confirmation.ShowAsync() != ContentDialogResult.Primary)
        {
            return;
        }

        try
        {
            var modelId = (modelPicker.SelectedItem as ComboBoxItem)?.Tag as string
                ?? "openai/gpt-4o-mini";
            var result = await _server!.CompleteAIAsync(prompt, message.Text, modelId);
            var resultText = new TextBox
            {
                Text = result.Text,
                IsReadOnly = true,
                AcceptsReturn = true,
                TextWrapping = TextWrapping.Wrap,
                MinWidth = 360,
                MaxHeight = 420
            };
            var resultDialog = new ContentDialog
            {
                Title = actionTitle,
                Content = resultText,
                PrimaryButtonText = TaoText.Get("ai_copy"),
                CloseButtonText = TaoText.Get("common_done"),
                DefaultButton = ContentDialogButton.None,
                XamlRoot = Content.XamlRoot
            };
            if (await resultDialog.ShowAsync() == ContentDialogResult.Primary)
            {
                var package = new DataPackage();
                package.SetText(result.Text);
                Clipboard.SetContent(package);
            }
        }
        catch (Exception exception)
        {
            ConnectionStatus.Text = TaoText.Get("ai_failed", exception.Message);
        }
    }

    private async void ReactionChip_Click(object sender, RoutedEventArgs eventArgs)
    {
        if (sender is FrameworkElement { DataContext: TaoReactionViewModel reaction })
        {
            await GuardAsync(() => ToggleReactionAsync(
                reaction.ContactId,
                reaction.MessageId,
                reaction.Emoji,
                reaction.IsMine));
        }
    }

    private async void MessageAction_Click(object sender, RoutedEventArgs eventArgs)
    {
        if (sender is MenuFlyoutItem { Tag: TaoMessageAction action }) await GuardAsync(() => RunMessageActionAsync(action));
    }

    private async Task RunMessageActionAsync(TaoMessageAction action)
    {
        if (action.Kind == "thread")
        {
            await OpenThreadAsync(action.ContactId, action.ThreadRootMessageId ?? action.MessageId);
            return;
        }

        if (action.Kind == "thread-window")
        {
            await OpenThreadWindowAsync(action.ContactId, action.ThreadRootMessageId ?? action.MessageId);
            return;
        }

        if (action.Kind == "reply")
        {
            var replyTarget = ShownMessages.FirstOrDefault(item => item.MessageId == action.MessageId);
            if (replyTarget is not null) BeginQuoteReply(replyTarget);
            return;
        }

        if (action.Kind == "reaction")
        {
            var message = ShownMessages.FirstOrDefault(item => item.MessageId == action.MessageId);
            var isMine = message?.Reactions.FirstOrDefault(item => item.Emoji == action.Emoji)?.IsMine ?? false;
            await ToggleReactionAsync(action.ContactId, action.MessageId, action.Emoji!, isMine);
            return;
        }

        var target = ShownMessages.FirstOrDefault(item => item.MessageId == action.MessageId);
        var contact = _contacts.FirstOrDefault(item => item.AccountId == action.ContactId);
        if (action.Kind == "delete")
        {
            target ??= ThreadMessages.FirstOrDefault(item => item.MessageId == action.MessageId);
            if (target is not null && contact is not null) await ConfirmDeleteMessageAsync(contact, target);
            return;
        }
        if (action.Kind == "report")
        {
            if (target is not null && ReportableAuthor(target) is { } author)
            {
                try { await ShowReportAsync(author, target.ContactId, target.TransportMessageId ?? target.MessageId); }
                catch (Exception error) { ConnectionStatus.Text = TaoText.Get("report_failed", error.Message); }
            }
            return;
        }
        if (target is null || contact is null)
        {
            return;
        }

        if (action.Kind == "copy") { CopyText(target.Text); return; }
        if (action.Kind is "link-copy" or "link-open" or "link-watch") { await RunLinkActionAsync(action.Kind, target.Text); return; }
        if (action.Kind == "copy-code") { if (TaoMarkdown.FencedCode(target.Text) is { } code) CopyText(code); return; }

        if (action.Kind == "retry") { await RetryMessageAsync(contact, target); return; }

        if (action.Kind == "forward") { await ForwardMessageAsync(target); return; }

        if (action.Kind is "ai-translate" or "ai-extract-tasks")
        {
            await RunAIActionAsync(action.Kind, target);
            return;
        }

        if (action.Kind is "pin" or "unpin")
        {
            await TogglePinAsync(contact, target);
            return;
        }

        var editor = new TextBox
        {
            Text = target.Text,
            AcceptsReturn = true,
            MaxHeight = 240,
            TextWrapping = TextWrapping.Wrap
        };
        editor.Loaded += (_, _) => editor.Select(editor.Text.Length, 0);
        var dialog = new ContentDialog
        {
            Title = TaoText.Get("edit_title"),
            Content = editor,
            PrimaryButtonText = TaoText.Get("common_save"),
            CloseButtonText = TaoText.Get("common_cancel"),
            DefaultButton = ContentDialogButton.Primary,
            XamlRoot = Content.XamlRoot
        };
        // As in the message field: Enter saves, Shift+Enter is a new line.
        var saved = false;
        editor.PreviewKeyDown += (_, key) =>
        {
            if (key.Key != Windows.System.VirtualKey.Enter || IsShiftPressed()) return;
            key.Handled = true;
            saved = true;
            dialog.Hide();
        };
        if ((await dialog.ShowAsync() != ContentDialogResult.Primary && !saved) || string.IsNullOrWhiteSpace(editor.Text))
        {
            return;
        }

        var updatedText = editor.Text.Trim();
        // docs/protocol.md "The order of updates": kept here by the same edited_at it is sent with.
        var editedAt = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        await _localStore.ApplyEditAsync(
            $"local-edit-{Guid.NewGuid():N}",
            contact.AccountId,
            target.MessageId,
            "outgoing",
            updatedText,
            sentAt: editedAt,
            orderAt: editedAt);
        await LoadMessagesAsync(contact);
        try
        {
            var directPayload = JsonSerializer.Serialize(
                new TaoEditPayload("v1", "tao-silence-edit", target.MessageId, updatedText, null, editedAt),
                MessageJsonOptions);
            var syncPayload = JsonSerializer.Serialize(
                new TaoEditPayload("v1", "tao-silence-edit", target.MessageId, updatedText, contact.AccountId, editedAt),
                MessageJsonOptions);
            await SendChatControlAsync(contact.AccountId, contact.EncryptionPublicKey, directPayload, syncPayload);
            ConnectionStatus.Text = TaoText.Get("edit_done");
        }
        catch (Exception exception)
        {
            ConnectionStatus.Text = TaoText.Get("edit_failed", exception.Message);
        }
    }

    private async Task ToggleReactionAsync(string contactId, string messageId, string emoji, bool isMine)
    {
        if (_publicIdentity is null)
        {
            return;
        }

        var contact = _contacts.FirstOrDefault(item => item.AccountId == contactId);
        if (contact is null)
        {
            return;
        }

        var add = !isMine;
        // docs/protocol.md "The order of updates": kept here by the same reacted_at it is sent with.
        var reactedAt = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        await _localStore.ApplyReactionAsync(
            $"local-reaction-{Guid.NewGuid():N}",
            contact.AccountId,
            messageId,
            _publicIdentity.AccountId,
            emoji,
            add,
            sentAt: reactedAt,
            orderAt: reactedAt);
        await LoadMessagesAsync(contact);
        try
        {
            var directPayload = JsonSerializer.Serialize(
                new TaoReactionPayload("v1", "tao-silence-reaction", messageId, emoji, add ? "add" : "remove", null, reactedAt),
                MessageJsonOptions);
            var syncPayload = JsonSerializer.Serialize(
                new TaoReactionPayload("v1", "tao-silence-reaction", messageId, emoji, add ? "add" : "remove", contact.AccountId, reactedAt),
                MessageJsonOptions);
            await SendChatControlAsync(contact.AccountId, contact.EncryptionPublicKey, directPayload, syncPayload);
            ConnectionStatus.Text = TaoText.Get("reaction_sent");
        }
        catch (Exception exception)
        {
            ConnectionStatus.Text = TaoText.Get("reaction_failed", exception.Message);
        }
    }

    private async Task SendControlEnvelopeAsync(
        string recipientAccountId,
        string recipientEncryptionPublicKey,
        string plaintext,
        string? subscriptionAccountId)
    {
        if (_identity is null || _publicIdentity is null)
        {
            throw new InvalidOperationException(TaoText.Get("no_account"));
        }

        EnsureServerClient();
        await EnsureDeviceRegisteredAsync();
        if (subscriptionAccountId is not null)
        {
            await _server!.RequestSubscriptionAsync(subscriptionAccountId);
        }
        var envelopeJson = TaoCore.CreateMessageEnvelopeJson(
            _identity,
            _identityStore.DeviceId,
            recipientAccountId,
            recipientEncryptionPublicKey,
            plaintext,
            "suppress");
        await _server!.SendEnvelopeAsync(envelopeJson);
    }

    private void ShowOnboarding()
    {
        if (WipedPanel.Visibility == Visibility.Visible) LeaveWipedScreen();
        WorkspacePanel.Visibility = Visibility.Collapsed;
        OnboardingPanel.Visibility = Visibility.Visible;
        BackToAccountButton.Visibility = _identity is null ? Visibility.Collapsed : Visibility.Visible;
        // An invitation makes a new account; with one here only a transfer replaces it (docs/client-ui.md §4.22.1).
        InvitationButton.Visibility = TransferButton.Visibility = _identity is null ? Visibility.Visible : Visibility.Collapsed;
        if (_identity is not null) TransferSection.Visibility = Visibility.Visible;
    }

    private async void BackToAccount_Click(object sender, RoutedEventArgs args)
    {
        if (_identity is null) return;
        ShowWorkspace();
        await GuardAsync(() => LoadOwnAvatarAsync());
    }

    private void ShowWorkspace()
    {
        if (WipedPanel.Visibility == Visibility.Visible) LeaveWipedScreen();
        OnboardingPanel.Visibility = Visibility.Collapsed;
        WorkspacePanel.Visibility = Visibility.Visible;
        OwnAvatarImage.Source = null;
        OwnAvatarImage.Visibility = Visibility.Collapsed;
        OwnAvatarInitials.Text = "T";
        OwnAvatarInitials.Visibility = Visibility.Visible;
        AccountLabel.Text = _publicIdentity?.AccountId ?? string.Empty;
        OwnDisplayName.Text = string.IsNullOrWhiteSpace(ProfileDisplayName)
            ? TaoText.Get("profile_set_name")
            : ProfileDisplayName;
        RecordSpace();
        // docs/client.md "Frozen accounts": while the notice is up it stays over everything.
        if (_frozen is not null) ShowFrozen();
        if (_stop is not null) ShowStopped(); // "Signed orders": so does the stop screen, unless Keep hid it.
        if (_deviceKeyBound is not null) ShowDeviceKeyBound();
    }

    private async Task LoadOwnAvatarAsync()
    {
        try
        {
            await UpdateOwnAvatarImageAsync(await LoadProfileAvatarAsync());
        }
        catch (Exception exception)
        {
            ConnectionStatus.Text = TaoText.Get("profile_photo_failed", exception.Message);
        }
    }

    private async Task LoadOwnProfileFromServerAsync()
    {
        if (_publicIdentity is null)
        {
            return;
        }

        var identity = _identity;
        var profile = await _server!.GetAccountAsync(_publicIdentity.AccountId);
        if (!ReferenceEquals(identity, _identity)) return;
        ApplyServerProfile(profile); // Absent name/avatar clear this owner's previous values too.
        if (profile.KeyBundle is null)
        {
            await PublishKeyBundleAsync();
        }
        OwnDisplayName.Text = string.IsNullOrWhiteSpace(ProfileDisplayName) ? TaoText.Get("profile_set_name") : ProfileDisplayName;
        RecordSpace();
        await UpdateOwnAvatarImageAsync(await LoadProfileAvatarAsync());
    }

    private async Task LoadCachedDataAsync()
    {
        var identity = _identity;
        var own = _publicIdentity;
        var store = _localStore;
        await LoadMutesAsync();
        await LoadPreviewsAsync();
        if (own is not null) await store.ReplaceRosterAsync([TaoSavedMessages.Contact(own)], []);
        var contacts = await Task.Run(() => store.GetContactsAsync());
        if (!ReferenceEquals(identity, _identity)) return;
        _contacts.Clear();
        foreach (var contact in contacts)
        {
            var row = new TaoContactViewModel(contact);
            row.SetFrozen(IsFrozenContact(contact.AccountId));
            _contacts.Add(row);
        }
        await LoadWeCachedAsync();
        await LoadGroupsCachedAsync();
        await LoadSystemMessagesCachedAsync();

        if (_selectedContact is not null)
        {
            _selectedContact = _contacts.FirstOrDefault(contact => contact.AccountId == _selectedContact.AccountId);
            if (_selectedContact is not null)
            {
                UpdateChatSubtitle();
                if (_selectedContact.PendingKeys is not null) ComposerBox.IsEnabled = SendButton.IsEnabled = RecordVoiceButton.IsEnabled = false;
                await LoadMessagesAsync(_selectedContact);
            }
            else
            {
                Messages.Clear(); CloseThread(); StagedAttachments.Clear(); ComposerBox.Text = "";
                ChatTitle.Text = ""; ChatSubtitle.Text = ""; EmptyChatPanel.Visibility = Visibility.Visible;
                ComposerBox.IsEnabled = SendButton.IsEnabled = RecordVoiceButton.IsEnabled = ContactInfoButton.IsEnabled = SearchButton.IsEnabled = false;
            }
        }
        await RefreshUnreadAsync();
        await RefreshChatPreviewsAsync();
    }

    private void MessagesList_Loaded(object sender, RoutedEventArgs eventArgs)
    {
        var scrollViewer = FindVisualChild<ScrollViewer>(MessagesList);
        if (ReferenceEquals(_messagesScrollViewer, scrollViewer))
        {
            return;
        }

        if (_messagesScrollViewer is not null)
        {
            _messagesScrollViewer.ViewChanged -= MessagesScrollViewer_ViewChanged;
        }

        _messagesScrollViewer = scrollViewer;
        if (_messagesScrollViewer is not null)
        {
            _messagesScrollViewer.ViewChanged += MessagesScrollViewer_ViewChanged;
        }

        UpdateJumpToLatestButton();
    }

    private void MessagesList_Unloaded(object sender, RoutedEventArgs eventArgs)
    {
        if (_messagesScrollViewer is not null)
        {
            _messagesScrollViewer.ViewChanged -= MessagesScrollViewer_ViewChanged;
            _messagesScrollViewer = null;
        }
    }

    private void MessagesScrollViewer_ViewChanged(object? sender, ScrollViewerViewChangedEventArgs eventArgs)
    {
        if (IsListAtBottom(MessagesList, Messages.Count))
        {
            _newMessagesBelowViewport = 0;
        }
        UpdateJumpToLatestButton();
        if (_messagesScrollViewer is { } viewer && viewer.VerticalOffset < 600) _ = LoadOlderMessagesAsync();
    }

    private void UpdateJumpToLatestButton()
    {
        UpdateJumpToUnreadButton();
        var isAwayFromLatest = _selectedContact is not null
            && Messages.Count > 0
            && !IsListAtBottom(MessagesList, Messages.Count);
        JumpToLatestButton.Visibility = isAwayFromLatest ? Visibility.Visible : Visibility.Collapsed;
        NewMessageCountBadge.Visibility = _newMessagesBelowViewport > 0
            ? Visibility.Visible
            : Visibility.Collapsed;
        NewMessageCountText.Text = _newMessagesBelowViewport > 99
            ? "99+"
            : _newMessagesBelowViewport.ToString();
        var accessibleName = _newMessagesBelowViewport > 0
            ? TaoText.Count("jump_latest_new", _newMessagesBelowViewport)
            : TaoText.Get("jump_latest");
        AutomationProperties.SetName(JumpToLatestButton, accessibleName);
        ToolTipService.SetToolTip(JumpToLatestButton, accessibleName);
    }

    private void ScrollMainChatToLatest()
    {
        _newMessagesBelowViewport = 0;
        if (Messages.Count > 0)
        {
            MessagesList.ScrollIntoView(Messages[^1]);
        }
        UpdateJumpToLatestButton();
    }

    private void JumpToLatest_Click(object sender, RoutedEventArgs eventArgs) => ScrollMainChatToLatest();

    private int ReconcileMessages(
        ObservableCollection<TaoMessageViewModel> current,
        IReadOnlyList<TaoStoredMessage> desired,
        ListView list,
        bool followLatestMessage)
    {
        var addedMessages = 0;
        for (var index = 0; index < desired.Count; index++)
        {
            var storedMessage = desired[index];
            var inRoster = IsInRoster(storedMessage);
            var cardTechnical = IsContactCardTechnical(storedMessage);
            if (index < current.Count && current[index].MessageId == storedMessage.MessageId)
            {
                if (!current[index].Matches(storedMessage, _publicIdentity?.AccountId, ActualTheme, inRoster, cardTechnical))
                {
                    current[index].Absorb(new TaoMessageViewModel(storedMessage, _publicIdentity?.AccountId, ActualTheme, inRoster, cardTechnical));
                }
                continue;
            }

            var existingIndex = -1;
            for (var candidateIndex = index + 1; candidateIndex < current.Count; candidateIndex++)
            {
                if (current[candidateIndex].MessageId == storedMessage.MessageId)
                {
                    existingIndex = candidateIndex;
                    break;
                }
            }

            if (existingIndex >= 0)
            {
                current.Move(existingIndex, index);
                if (!current[index].Matches(storedMessage, _publicIdentity?.AccountId, ActualTheme, inRoster, cardTechnical))
                {
                    current[index].Absorb(new TaoMessageViewModel(storedMessage, _publicIdentity?.AccountId, ActualTheme, inRoster, cardTechnical));
                }
            }
            else
            {
                current.Insert(index, new TaoMessageViewModel(storedMessage, _publicIdentity?.AccountId, ActualTheme, inRoster, cardTechnical));
                addedMessages++;
            }
        }

        while (current.Count > desired.Count)
        {
            current.RemoveAt(current.Count - 1);
        }

        foreach (var row in current) row.SetTextOpen(_longTexts.Draw(row.MessageId));

        if (addedMessages > 0 && followLatestMessage && current.Count > 0)
        {
            list.ScrollIntoView(current[^1]);
        }

        RefreshAttachmentPins(current);
        return addedMessages;
    }

    private bool IsListAtBottom(ListView list, int messageCount)
    {
        var scrollViewer = FindVisualChild<ScrollViewer>(list);
        return messageCount == 0
            || scrollViewer is null
            || scrollViewer.ScrollableHeight - scrollViewer.VerticalOffset <= 48;
    }

    private static T? FindVisualChild<T>(DependencyObject parent) where T : DependencyObject
    {
        for (var index = 0; index < VisualTreeHelper.GetChildrenCount(parent); index++)
        {
            var child = VisualTreeHelper.GetChild(parent, index);
            if (child is T match)
            {
                return match;
            }

            var descendant = FindVisualChild<T>(child);
            if (descendant is not null)
            {
                return descendant;
            }
        }

        return null;
    }

    private async Task LoadBotBannerAsync(TaoContactViewModel contact)
    {
        BotBannerButtons.Clear();
        BotBannerPanel.Visibility = Visibility.Collapsed;
        BotBannerText.Text = string.Empty;
        if (contact.Kind != "bot" || _identity is null)
        {
            return;
        }

        try
        {
            EnsureServerClient();
            var response = await _server!.GetChatBannerAsync(contact.AccountId);
            if (response.Banner is null)
            {
                return;
            }

            // docs/client.md "Message authenticity": a banner is the bot's, or it is nothing.
            var bannerContacts = new Dictionary<string, TaoContact>(StringComparer.Ordinal)
            {
                [contact.AccountId] = new TaoContact(
                    contact.AccountId, contact.DisplayName, contact.EncryptionPublicKey, contact.SigningPublicKey, contact.Kind),
            };
            if (await VerifyIncomingAsync(response.Banner.Envelope, bannerContacts, fromHistory: true) != TaoEnvelopeVerification.Disposition.Take)
            {
                return;
            }
            var plaintext = TaoCore.DecryptText(_identity, response.Banner.Envelope);
            if (TaoFileGrant.IsHidden(plaintext) || TaoPayloadKinds.IsUnknown(plaintext)) return;
            var payload = DeserializeMessagePayload(plaintext);
            var parsed = TaoInlineBotParser.Parse(payload is null ? plaintext : payload.Text ?? string.Empty);
            BotBannerText.Text = parsed.Text;
            foreach (var button in parsed.Buttons)
            {
                BotBannerButtons.Add(new TaoBannerButtonViewModel(contact, button));
            }
            BotBannerPanel.Visibility = parsed.Text.Length > 0 || BotBannerButtons.Count > 0
                ? Visibility.Visible
                : Visibility.Collapsed;
        }
        catch (Exception exception)
        {
            ConnectionStatus.Text = TaoText.Get("banner_failed", exception.Message);
        }
    }

    private async void BeginSecretAnswer_Click(object sender, RoutedEventArgs eventArgs)
    {
        if (sender is FrameworkElement { DataContext: TaoMessageViewModel message }) await GuardAsync(() => AnswerSecretRequestAsync(message));
    }

    private async Task ShowIncomingSecretAsync(string secret, string senderName)
    {
        var dialog = new ContentDialog
        {
            Title = TaoText.Get("secret_from", senderName),
            Content = new TextBlock
            {
                Text = secret,
                TextWrapping = TextWrapping.Wrap,
                MaxWidth = 520
            },
            PrimaryButtonText = TaoText.Get("common_copy"),
            CloseButtonText = TaoText.Get("common_close"),
            DefaultButton = ContentDialogButton.None,
            XamlRoot = Content.XamlRoot
        };
        var identity = _identity;
        _secretReplyDialog = dialog;
        try
        {
            if (await dialog.ShowAsync() == ContentDialogResult.Primary && ReferenceEquals(identity, _identity))
                TaoSecretClipboard.Copy(secret); // Local only, off again after 60 s.
        }
        finally { if (ReferenceEquals(_secretReplyDialog, dialog)) _secretReplyDialog = null; }
    }

    private async void BannerButton_Click(object sender, RoutedEventArgs eventArgs)
    {
        if (sender is not FrameworkElement { DataContext: TaoBannerButtonViewModel button }
            || !_botButtonSendsInFlight.Add($"banner:{button.Contact.AccountId}:{button.Title}"))
        {
            return;
        }

        try
        {
            EnsureServerClient();
            await EnsureDeviceRegisteredAsync();
            await _server!.RequestSubscriptionAsync(button.Contact.AccountId);
            var clientMessageId = Guid.NewGuid().ToString("N");
            var buttonReply = new TaoButtonReplyPayload(button.Title, button.ChatText, button.MessageText);
            var payload = JsonSerializer.Serialize(new TaoSyncPayload(
                "v1",
                "tao-silence-message",
                button.MessageText,
                [],
                null,
                clientMessageId,
                null,
                null,
                buttonReply), MessageJsonOptions);
            var envelope = TaoCore.CreateMessageEnvelopeJson(
                _identity!,
                _identityStore.DeviceId,
                button.Contact.AccountId,
                button.Contact.EncryptionPublicKey,
                payload,
                "suppress");
            await _server.SendEnvelopeAsync(envelope);
            await LoadBotBannerAsync(button.Contact);
            ConnectionStatus.Text = TaoText.Get("banner_sent");
        }
        catch (Exception exception)
        {
            ConnectionStatus.Text = TaoText.Get("button_failed", exception.Message);
        }
        finally
        {
            _botButtonSendsInFlight.Remove($"banner:{button.Contact.AccountId}:{button.Title}");
        }
    }

    private async void OpenThreadFromMessage_Click(object sender, RoutedEventArgs eventArgs)
    {
        if (sender is FrameworkElement { DataContext: TaoMessageViewModel message })
        {
            await GuardAsync(() => OpenThreadAsync(message.ContactId, message.ThreadRootMessageId ?? message.MessageId));
        }
    }

    private async Task OpenThreadAsync(string contactId, string rootMessageId)
    {
        var contact = _contacts.FirstOrDefault(item => item.AccountId == contactId);
        if (contact is null)
        {
            return;
        }

        if (ThreadWindowShows(contactId, rootMessageId)) { _threadWindow?.Activate(); return; } // One place to write in.
        if (_selectedContact?.AccountId != contactId) await SelectContactAsync(contact);
        await SaveThreadDraftAsync();
        ThreadStagedAttachments.Clear();
        _selectedThreadRootMessageId = rootMessageId;
        ThreadComposerBox.Text = "";
        ThreadColumn.Width = new GridLength(360);
        ThreadPanel.Visibility = Visibility.Visible;
        _groupThreadMentions.Clear();
        await RefreshThreadAsync(contact, rootMessageId);
        await RestoreThreadDraftAsync(contactId); // Under the root's own id, which the refresh has just found.
        UpdateGroupBotNotice(); // docs/group-chats.md §6.3: the bot's thread says the bot reads it.
        FocusComposer(ThreadComposerBox);
    }

    private async Task RefreshThreadAsync(TaoContactViewModel contact, string rootMessageId)
    {
        var identity = _identity;
        var store = _localStore;
        var page = await Task.Run(() => store.GetThreadPageAsync(contact.AccountId, rootMessageId));
        if (!ReferenceEquals(identity, _identity) || _selectedContact?.AccountId != contact.AccountId) return;
        var root = RootOf(page, rootMessageId);
        if (root is null)
        {
            _selectedThreadRootMessageId = null; // Deleted: its unsent reply is not kept either.
            CloseThread();
            return;
        }

        _selectedThreadRootMessageId = root.MessageId;
        ThreadRootText.Text = root.Text;
        ShowThreadRows(contact.AccountId, root, page, ThreadMessages, ThreadMessagesList);
    }

    private static TaoStoredMessage? RootOf(TaoChatPage page, string rootMessageId) => page.Messages.FirstOrDefault(message =>
        message.MessageId == rootMessageId || message.ClientMessageId == rootMessageId || message.TransportMessageId == rootMessageId);

    /** The replies under <paramref name="root"/>, in the panel's list or in the thread window's. */
    private void ShowThreadRows(string contactId, TaoStoredMessage root, TaoChatPage page, ObservableCollection<TaoMessageViewModel> rows, ListView list)
    {
        var replies = page.Messages
            .Where(message => message.MessageId != root.MessageId && !TryGetControlKind(message.Text, out _))
            .ToList();
        ReconcileMessages(rows, replies, list, IsListAtBottom(list, rows.Count));
        foreach (var message in rows)
        {
            message.SetAuthorName(contactId == TaoWe.ChatId ? WeAuthorName(message.MessageId)
                : IsGroupChat(contactId) ? GroupAuthorName(contactId, message.MessageId) : null);
            ApplyBlockedCollapse(contactId, message);
            message.SetForwarded(page.Forwards.GetValueOrDefault(message.MessageId));
            if (page.Calls.ContainsKey(message.MessageId)) message.BecomeCall();
            ShowPreview(contactId, message);
        }
        ApplyQuotes(contactId, page, rows);
    }

    private void CloseThread()
    {
        _ = SaveThreadDraftAsync(); // Reads the box before it is emptied.
        ThreadComposerBox.Text = "";
        ClearPendingReply(threadOnly: true);
        _selectedThreadRootMessageId = null;
        ThreadMessages.Clear();
        ThreadStagedAttachments.Clear();
        ThreadPanel.Visibility = Visibility.Collapsed;
        ThreadColumn.Width = new GridLength(0);
    }

    private void CloseThread_Click(object sender, RoutedEventArgs eventArgs) => CloseThread();

    private async void SendThreadReply_Click(object sender, RoutedEventArgs eventArgs) => await GuardAsync(() => SendThreadReplyAsync());

    private async Task SendThreadReplyAsync()
    {
        var text = ThreadComposerBox.Text.Trim();
        var contact = _selectedContact;
        var rootMessageId = _selectedThreadRootMessageId;
        if (!ThreadSendButton.IsEnabled
            || (text.Length == 0 && ThreadStagedAttachments.Count == 0)
            || contact is null || rootMessageId is null || _identity is null || _publicIdentity is null)
        {
            return;
        }

        ThreadSendButton.IsEnabled = false;
        ThreadComposerBox.IsEnabled = false;
        try
        {
            await SaveThreadReplyAsync(contact, rootMessageId, text, _pendingThreadReply,
                ThreadStagedAttachments.Select(item => item.Payload).ToList(), _groupThreadMentions);
            if (_selectedContact?.AccountId == contact.AccountId && _selectedThreadRootMessageId == rootMessageId)
            {
                ClearPendingReply(threadOnly: true);
                ThreadStagedAttachments.Clear();
                ThreadComposerBox.Text = string.Empty;
                await SaveThreadDraftAsync();
            }
            await LoadMessagesAsync(contact);
            await SendThreadOutboxAsync(contact);
        }
        catch (Exception exception)
        {
            ConnectionStatus.Text = exception.Message;
        }
        finally
        {
            var canSend = CanSendTo(_selectedContact);
            ThreadComposerBox.IsEnabled = canSend;
            ThreadSendButton.IsEnabled = canSend;
            if (_selectedThreadRootMessageId is not null) FocusComposer(ThreadComposerBox);
        }
    }

    /** Seals a reply in a thread and puts it into the outbox; throws when this chat takes none now. */
    private async Task SaveThreadReplyAsync(TaoContactViewModel contact, string rootMessageId, string text, TaoReplyTo? replyTo,
        IReadOnlyList<TaoMessageAttachmentPayload> staged, List<(string Token, string AccountId)> mentions)
    {
        // docs/client.md "Key pinning and the safety code": nothing is sealed to a key held aside.
        if (contact.PendingKeys is not null) throw new InvalidOperationException(HeldKeysNotice(contact));
        var clientMessageId = Guid.NewGuid().ToString("N");
        var attachments = new List<TaoMessageAttachmentPayload>();
        foreach (var attachment in staged) attachments.Add(await PrepareAttachmentAsync(contact.AccountId, attachment));
        var payloadJson = JsonSerializer.Serialize(
            new TaoSyncPayload("v1", "tao-silence-message", text, attachments, null, clientMessageId, null, rootMessageId,
                ReplyTo: replyTo?.ToElement()),
            MessageJsonOptions);
        _threadMentions = mentions;
        var envelopeJson = CreateChatEnvelope(contact.AccountId, contact.EncryptionPublicKey, payloadJson);
        var envelope = JsonSerializer.Deserialize<MessageEnvelope>(envelopeJson, MessageJsonOptions)
            ?? throw new InvalidDataException("The Rust core returned an empty message envelope.");
        await _localStore.SaveOutgoingAsync(
            clientMessageId,
            contact.AccountId,
            text,
            envelope.SentAt,
            envelopeJson,
            clientMessageId,
            envelope.MessageId,
            rootMessageId,
            attachments: attachments.Count > 0 ? attachments : null);
        await _localStore.SaveReplyAsync(clientMessageId, replyTo);
    }

    private async Task SendThreadOutboxAsync(TaoContactViewModel contact)
    {
        try
        {
            await FlushOutboxAsync();
            await LoadMessagesAsync(contact);
            ConnectionStatus.Text = TakeBlockedNotice() ?? TaoText.Get("status_connected");
        }
        catch (Exception exception)
        {
            ConnectionStatus.Text = Queued(TaoText.Get("status_thread_reply"), exception, contact.AccountId);
        }
    }

    private void StartInboxTimer()
    {
        if (_inboxTimer is not null)
        {
            return;
        }

        _inboxTimer = DispatcherQueue.GetForCurrentThread().CreateTimer();
        _inboxTimer.Interval = TimeSpan.FromSeconds(15);
        _inboxTimer.IsRepeating = true;
        _inboxTimer.Tick += async (_, _) =>
        {
            if (_inboxTickRunning) return; // A slow server: one round at a time, not a queue of them.
            _inboxTickRunning = true;
            try { await InboxTickAsync(); }
            catch (Exception error) { ConnectionStatus.Text = TaoText.Get("status_offline", error.Message); }
            finally { _inboxTickRunning = false; }
        };
        _inboxTimer.Start();
    }

    private readonly TaoFullSync _fullSync = new();
    private bool _inboxTickRunning;

    /** Reads the inbox; the full sync instead while it is still owed (TaoFullSync), as after a start without the network. */
    private async Task InboxTickAsync()
    {
        TaoTemporaryFiles.SweepIfDue(TaoAppData.Current.TemporaryFolder.Path);
        if (_syncInProgress) return; // The launch's own sync is still running.
        if (!_fullSync.IsDue(DateTimeOffset.UtcNow)) await PollInboxAsync();
        if (_fullSync.IsDue(DateTimeOffset.UtcNow)) await SynchronizeAsync();
    }

    private async Task SynchronizeAsync()
    {
        await _accountGate.WaitAsync();
        try { await SynchronizeCoreGuardedAsync(); }
        finally { _accountGate.Release(); KickFileVault(discover: true); }
    }

    private async Task SynchronizeCoreGuardedAsync()
    {
        // docs/client.md "Frozen accounts": nothing syncs while this account is frozen; the check brings it back.
        if (_syncInProgress || _identity is null || _publicIdentity is null || _frozen is not null || _stop is not null || _deviceKeyBound is not null)
        {
            return;
        }

        _syncInProgress = true;
        string? profileSyncError = null;
        var complete = true;
        try
        {
            EnsureServerClient();
            await EnsureDeviceRegisteredAsync();
            await FollowPublicUrlAsync(); // Startup step 1a.
            try
            {
                await LoadOwnProfileFromServerAsync();
            }
            catch (Exception exception)
            {
                profileSyncError = TaoText.Get("profile_sync_failed", exception.Message);
            }

            await LearnContentRulesAsync(); // Whether first keys need a signed bundle, before the roster pins any (2.3).
            var roster = await _server!.GetRosterAsync();
            _lastRosterRefresh = DateTimeOffset.UtcNow;
            var contacts = (roster.Contacts ?? []).Select(contact => new TaoContact(
                contact.AccountId,
                string.IsNullOrWhiteSpace(contact.DisplayName) ? contact.AccountId : contact.DisplayName,
                contact.EncryptionPublicKey,
                contact.SigningPublicKey,
                contact.Kind ?? "person",
                KeyBundle: contact.KeyBundle,
                Trust: TaoServerTrust.Normalize(contact.Trust),
                Technical: contact.Technical == true,
                NotificationSound: TaoNotificationSounds.Parse(contact.NotificationSound))).Where(contact => contact.AccountId != _publicIdentity.AccountId).ToList();
            contacts.Add(TaoSavedMessages.Contact(_publicIdentity));
            // docs/client.md "Key pinning and the safety code": the store keeps the pinned keys; a changed one is held aside.
            var heldKeys = await _localStore.ReplaceRosterAsync(
                contacts,
                (roster.Removed ?? []).Select(contact => contact.AccountId).Where(id => id != _publicIdentity.AccountId).ToList());
            if (heldKeys.Count > 0)
            {
                profileSyncError ??= TaoText.Get("key_changed_many", string.Join(", ", heldKeys));
            }
            var rosterAvatars = (roster.Contacts ?? []).Select(contact => (contact.AccountId, contact.Avatar, contact.AvatarVideo)).ToList();
            await ApplyRosterAvatarsAsync(rosterAvatars);
            await LoadCachedDataAsync();
            ReplaceFrozenMarks(TaoFreeze.FromRoster(roster.Contacts ?? [])); // docs/client.md "Frozen accounts".
            NoteCallableBots(roster.Contacts ?? []);
            try { await RefreshMiniAppsAsync(); } catch (Exception) { /* Optional capability; keep chat working offline. */ }
            try
            {
                var capabilities = await _server!.GetCapabilitiesAsync();
                _supportsMessageDelete = capabilities.Contains(TaoMessageDeletion.Capability);
                _supportsReadState = capabilities.Contains("read-state");
                _supportsWe = capabilities.Contains(TaoWe.Capability);
                _supportsGroups = capabilities.Contains(TaoGroups.Capability);
                _supportsSystemMessages = capabilities.Contains(TaoSystemMessages.Capability);
                var mutes = capabilities.Contains(TaoChatMuteCenter.Capability);
                NoteCallSupport(capabilities);
                var calls = _supportsCalls && _calls is not null;
                if (_server!.LiveGroups != _supportsGroups || _server.LiveSystem != _supportsSystemMessages || _server.LiveMutes != mutes || _server.LiveCalls != calls)
                {
                    // The socket opened before server-info was read: open it again asking for the groups/system frames.
                    _server.LiveGroups = _supportsGroups;
                    _server.LiveSystem = _supportsSystemMessages;
                    _server.LiveMutes = mutes;
                    _server.LiveCalls = calls;
                    StopLiveConnection();
                    StartLiveConnection();
                }
                await NoteMuteSupportAsync(capabilities.Contains(TaoChatMuteCenter.Capability));
                _supportsDeviceWipe = capabilities.Contains("device-wipe");
                _supportsSignOut = capabilities.Contains(TaoSignOut.Capability);
                _supportsBlocks = capabilities.Contains("blocks");
                _supportsReports = capabilities.Contains("reports");
                _supportsAccountFreeze = capabilities.Contains(TaoFreeze.Capability);
                _supportsKeyRotation = capabilities.Contains(TaoKeyChains.Capability);
                _supportsSignedOrders = capabilities.Contains(TaoSignedOrders.Capability);
                await RegisterDeviceKeyIfNeededAsync();
                await RefreshWeAsync();
                try { await RefreshSystemMessagesAsync(); } catch (Exception) { }
            }
            catch (Exception error) { complete &= !TaoOutbox.IsUnreachable(error); /* Delete and read state stay as the last server-info said. */ }
            try { await RefreshBlocksAsync(); } // Startup step 4a.
            catch (Exception error) { complete &= !TaoOutbox.IsUnreachable(error); /* The kept list stands until the next sync. */ }
            // docs/group-chats.md §6.2: the groups before the history, or it meets chat_ids it does not know; a transport
            // failure stops here, as one of server-info's does. Anything else is said and the sync goes on.
            try { await RefreshGroupsAsync(); }
            catch (Exception error) when (error is not (HttpRequestException or TaskCanceledException or TimeoutException))
            {
                profileSyncError ??= TaoText.Get("status_groups_failed", error.Message);
            }
            await SignGroupsAgainIfDueAsync(); // docs/client.md "Retired keys": what this account administers, under its current key.
            await HydrateHistoryAsync(contacts);
            // Replayed IAMs may carry older pictures; the roster is the current public profile.
            await ApplyRosterAvatarsAsync(rosterAvatars);
            await LoadCachedDataAsync();
            PruneAvatarVideos();
            var outboxFailure = await TryFlushOutboxAsync();
            await PollInboxCoreAsync();
            await RefreshContactRequestsAsync(force: true);
            ConnectionStatus.Text = TakeLocalStoreNotice() ?? TakeServerMovedNotice() ?? TakeBlockedNotice() ?? outboxFailure ?? profileSyncError ?? TaoText.Get("status_connected_checked");
            if (complete) _fullSync.Completed();
            else _fullSync.Failed(DateTimeOffset.UtcNow, unreachable: false);
        }
        catch (Exception exception)
        {
            _fullSync.Failed(DateTimeOffset.UtcNow, TaoOutbox.IsUnreachable(exception));
            ConnectionStatus.Text = TaoText.Get("status_offline", exception.Message);
        }
        finally
        {
            _syncInProgress = false;
        }
    }

    private async Task HydrateHistoryAsync(IReadOnlyList<TaoContact> contacts)
    {
        var contactsById = contacts.ToDictionary(contact => contact.AccountId);
        var legacyControlMessageIds = new List<string>();
        var lookups = new Dictionary<string, TaoEnvelopeVerification.Lookup>(StringComparer.Ordinal);
        await TaoHistoryHydrator.ReplayAsync(cursor => _server!.GetHistoryAsync(cursor), async (envelope, sequence) =>
        {
            // docs/client.md "Message authenticity": a copy that is not its signer's is skipped.
            if (await VerifyIncomingAsync(envelope, contactsById, fromHistory: true, lookups: lookups) != TaoEnvelopeVerification.Disposition.Take) return;
            if (await StoreEnvelopeAsync(envelope, sequence, contactsById)) legacyControlMessageIds.Add(envelope.MessageId);
        });
        await _localStore.RemoveLegacyControlMessagesAsync(legacyControlMessageIds);
        await NoteHistoryReadAsync(); // docs/client.md "Link previews": an old message's "no preview" and the switches are known now.
        if (_selectedContact is not null)
        {
            await RefreshOpenChatAsync(_selectedContact);
        }
    }

    private async Task PollInboxAsync()
    {
        await _accountGate.WaitAsync();
        try { await PollInboxCoreGuardedAsync(); }
        finally { _accountGate.Release(); KickFileVault(); }
    }

    private DateTimeOffset _lastRosterRefresh;

    /** docs/client.md "Default contacts": daily roster pull from the poll loop so operator-added bots appear without a relaunch. */
    private async Task RefreshRosterPeriodicAsync()
    {
        if (_publicIdentity is null || _server is null || DateTimeOffset.UtcNow - _lastRosterRefresh < TimeSpan.FromDays(1)) return;
        _lastRosterRefresh = DateTimeOffset.UtcNow;
        try
        {
            var roster = await _server.GetRosterAsync();
            var contacts = (roster.Contacts ?? []).Select(contact => new TaoContact(
                contact.AccountId,
                string.IsNullOrWhiteSpace(contact.DisplayName) ? contact.AccountId : contact.DisplayName,
                contact.EncryptionPublicKey,
                contact.SigningPublicKey,
                contact.Kind ?? "person",
                KeyBundle: contact.KeyBundle,
                Trust: TaoServerTrust.Normalize(contact.Trust),
                Technical: contact.Technical == true,
                NotificationSound: TaoNotificationSounds.Parse(contact.NotificationSound))).Where(contact => contact.AccountId != _publicIdentity.AccountId).ToList();
            contacts.Add(TaoSavedMessages.Contact(_publicIdentity));
            await _localStore.ReplaceRosterAsync(contacts,
                (roster.Removed ?? []).Select(contact => contact.AccountId).Where(id => id != _publicIdentity.AccountId).ToList());
            await ApplyRosterAvatarsAsync((roster.Contacts ?? []).Select(contact => (contact.AccountId, contact.Avatar, contact.AvatarVideo)).ToList());
            ReplaceFrozenMarks(TaoFreeze.FromRoster(roster.Contacts ?? []));
            NoteCallableBots(roster.Contacts ?? []);
            await LoadCachedDataAsync();
        }
        catch (Exception) { /* Next daily check or relaunch retries. */ }
    }

    private async Task PollInboxCoreGuardedAsync()
    {
        if (_syncInProgress || _identity is null || _publicIdentity is null || _frozen is not null || _stop is not null || _deviceKeyBound is not null)
        {
            return;
        }

        _syncInProgress = true;
        try
        {
            EnsureServerClient();
            await EnsureDeviceRegisteredAsync();
            await RefreshRosterPeriodicAsync();
            await RefreshContactRequestsAsync();
            var outboxFailure = await TryFlushOutboxAsync();
            if (_selectedContact is not null)
            {
                await RefreshOpenChatAsync(_selectedContact);
            }
            await PollInboxCoreAsync();
            ConnectionStatus.Text = TakeBlockedNotice() ?? outboxFailure ?? TaoText.Get("status_connected");
            _fullSync.InboxPolled(reached: true);
        }
        catch (Exception exception)
        {
            _fullSync.InboxPolled(reached: false);
            ConnectionStatus.Text = TaoText.Get("status_offline", exception.Message);
        }
        finally
        {
            _syncInProgress = false;
        }
    }

    private async Task PollInboxCoreAsync()
    {
        if (_supportsWe) await RefreshWeAsync();
        await FlushReadReportsAsync();
        var inbox = await _server!.GetInboxAsync();
        if (inbox.KeyRotationDue == true) ReissueKeysWhenDue(); // docs/client.md "Key rotation".
        if (_supportsCalls && inbox.Calls is { } calls) _calls?.Apply(TaoCallInfo.List(calls)); // First: a call rings now.
        await ApplyRemoteReadStateAsync(inbox.ReadStateRevision);
        await SyncMutesAsync(inbox.MutesRevision); // Before the messages: a chat muted on another device is silent already.
        // docs/protocol.md "When groups change": the inbox (or the live socket's groups frame, which wakes it) says when.
        if (GroupsMovedOn(inbox.GroupsRevision))
        {
            try { await RefreshGroupsAsync(); }
            catch (Exception error) { ConnectionStatus.Text = TaoText.Get("status_groups_failed", error.Message); } // Read again with the next poll.
        }
        if (SystemMovedOn(inbox.SystemRevision))
        {
            try { await RefreshSystemMessagesAsync(inbox.SystemRevision); }
            catch (Exception) { /* Retried on the next poll. */ }
        }
        var contacts = (await _localStore.GetContactsAsync()).ToDictionary(contact => contact.AccountId);
        var acknowledged = new List<string>();
        var rosterChanged = false;
        var soundFor = new HashSet<string>();
        var newest = new Dictionary<string, (string MessageId, long? Sequence)>(StringComparer.Ordinal); // What a chat's notification is about.
        var groupAuthorsToNotify = new Dictionary<string, string>(StringComparer.Ordinal);
        var groupsRead = false;
        var lookups = new Dictionary<string, TaoEnvelopeVerification.Lookup>(StringComparer.Ordinal);
        foreach (var item in inbox.Messages)
        {
            var envelope = item.Envelope;
            // docs/client.md "Message authenticity": the signature, under the signer's key, first.
            switch (await VerifyIncomingAsync(envelope, contacts, lookups: lookups))
            {
                case TaoEnvelopeVerification.Disposition.DropAcked:
                    acknowledged.Add(envelope.MessageId);
                    continue;
                case TaoEnvelopeVerification.Disposition.RetryLater:
                    continue;
            }
            var plaintext = TaoCore.DecryptText(_identity!, envelope);
            // docs/group-chats.md §6.1: both chat marks agree (direct, We or a group), or the copy is acknowledged and dropped.
            var (route, routeGroup) = TaoGroups.RouteOf(envelope.ChatId, plaintext);
            if (route == "drop") { acknowledged.Add(envelope.MessageId); continue; }
            if (route == "group" && routeGroup is not null)
            {
                if (GroupOf(routeGroup) is null && !groupsRead)
                {
                    groupsRead = true; // A copy from a group this PC does not know: read the groups once, then drop it if still unknown.
                    try { await RefreshGroupsAsync(); } catch (Exception) { continue; }
                }
                var groupMessageId = DeserializeMessagePayload(plaintext)?.ClientMessageId ?? envelope.MessageId;
                var knownGroupDelivery = await _localStore.IsMessageKnownAsync(routeGroup, groupMessageId, envelope.MessageId);
                bool groupControl;
                try { groupControl = await StoreGroupEnvelopeAsync(envelope, plaintext, envelope.ServerSequence, routeGroup); }
                catch (Exception error) when (error is JsonException or InvalidDataException or InvalidOperationException or FormatException)
                {
                    // A copy this client cannot read is acknowledged and dropped rather than holding the inbox back.
                    ConnectionStatus.Text = TaoText.Get("status_group_dropped", error.Message);
                    acknowledged.Add(envelope.MessageId);
                    continue;
                }
                // A blocked member's message is kept, collapsed, and never notified.
                if (!groupControl && !knownGroupDelivery && !IsQuiet(plaintext) && envelope.SenderAccountId != _publicIdentity!.AccountId
                    && !IsBlocked(envelope.SenderAccountId)
                    && envelope.PushBehavior != "suppress" && (await _localStore.GetUnreadAsync(routeGroup)).Count > 0)
                {
                    soundFor.Add(routeGroup);
                    newest[routeGroup] = (envelope.MessageId, envelope.ServerSequence);
                    if (GroupOf(routeGroup) is { } notifying) groupAuthorsToNotify[routeGroup] = GroupMemberName(notifying, envelope.SenderAccountId);
                }
                acknowledged.Add(envelope.MessageId);
                continue;
            }
            var weCopy = TaoWe.IsWe(envelope.ChatId, plaintext, out var validChat);
            if (!validChat) { acknowledged.Add(envelope.MessageId); continue; }
            if (TaoFileGrant.IsHidden(plaintext))
            {
                acknowledged.Add(envelope.MessageId);
                continue; // Before discovery: grants never create a vault chat or unread entry.
            }
            // docs/client.md "Account settings": the account's own settings are merged (the delegates it granted), never shown.
            if (await MergeAccountSettingsAsync(envelope, plaintext) || TaoPayloadKinds.IsUnknown(plaintext))
            {
                acknowledged.Add(envelope.MessageId);
                continue; // A kind this client does not handle is never shown, sounded or a reason to add its sender.
            }
            // A tombstone is not new traffic: from someone not in the roster it is acknowledged and dropped.
            if (!weCopy && envelope.SenderAccountId != _publicIdentity!.AccountId
                && envelope.DelegatedBy is null
                && !contacts.ContainsKey(envelope.SenderAccountId)
                && !(TryGetControlKind(plaintext, out var inboxKind) && inboxKind == "tao-silence-delete"))
            {
                AccountProfile profile;
                try { profile = await _server!.GetAccountAsync(envelope.SenderAccountId); }
                catch (Exception error) when (TaoSenderGone.Is(error))
                {
                    // The broker does not know this sender (or the id is no account id): acknowledged and dropped.
                    ConnectionStatus.Text = TaoText.Get("activity_unknown_sender_dropped", envelope.MessageId, TaoWe.Short(envelope.SenderAccountId));
                    acknowledged.Add(envelope.MessageId);
                    continue;
                }
                try { CheckContactKeys(profile); }
                catch (InvalidDataException error)
                {
                    ConnectionStatus.Text = error.Message;
                    acknowledged.Add(envelope.MessageId);
                    continue;
                }
                await _server.AddRosterContactAsync(profile.AccountId);
                contacts[profile.AccountId] = await StoreDiscoveredContactAsync(profile);
                await ApplyRosterAvatarsAsync([(profile.AccountId, profile.Avatar, profile.AvatarVideo)]);
                rosterChanged = true;
            }

            var incomingChat = weCopy ? TaoWe.ChatId : envelope.SenderAccountId;
            var incomingId = DeserializeMessagePayload(plaintext)?.ClientMessageId ?? envelope.MessageId;
            var knownDelivery = await _localStore.IsMessageKnownAsync(incomingChat, incomingId, envelope.MessageId);
            // True for a control, hidden or unknown payload; a message for the timeline returns false.
            var control = await StoreEnvelopeAsync(envelope, envelope.ServerSequence, contacts, isLiveDelivery: true);
            // What a phone would get a push for: someone else's message, sent to notify.
            if (!control && !knownDelivery && !IsQuiet(plaintext) && envelope.SenderAccountId != _publicIdentity!.AccountId && envelope.PushBehavior != "suppress"
                && !IsBlocked(envelope.SenderAccountId) // A blocked We member's message is collapsed and never notified.
                && (await _localStore.GetUnreadAsync(weCopy ? TaoWe.ChatId : envelope.SenderAccountId)).Count > 0)
            {
                soundFor.Add(incomingChat);
                newest[incomingChat] = (envelope.MessageId, envelope.ServerSequence);
            }
            acknowledged.Add(envelope.MessageId);
        }

        await RefreshUnreadAsync();
        await RefreshChatPreviewsAsync();
        soundFor.RemoveWhere(chatId => MuteOf(chatId) is not null); // docs/client.md "Muted chats": counted, never announced.
        if (TaoClientPreferences.Sound) TaoNotificationSound.Sound(Slot, soundFor, chatId =>
        {
            var contact = _contacts.FirstOrDefault(item => item.AccountId == chatId);
            return TaoNotificationSounds.Choose(contact?.NotificationSound, contact?.Kind == "bot");
        }, InFront);
        foreach (var chatId in soundFor)
        {
            var (messageId, sequence) = newest.GetValueOrDefault(chatId);
            var toast = await MessageToastAsync(chatId, messageId, sequence);
            // docs/group-chats.md §6.5: a group's notification is its title, the author and "New message", written here.
            TaoDesktopNotifications.Show(toast with { Subtitle = groupAuthorsToNotify.GetValueOrDefault(chatId) }, InFront);
        }
        await _server.AcknowledgeMessagesAsync(acknowledged);
        await SettleSharedCopiesAsync(); // docs/protocol.md: a copy named a member list not read yet.
        if (rosterChanged || (!_contacts.Any(contact => contact.AccountId == TaoWe.ChatId) && await _localStore.HasMessagesAsync(TaoWe.ChatId)))
        {
            await LoadCachedDataAsync();
        }
        if (_selectedContact is not null && acknowledged.Count > 0)
        {
            await RefreshOpenChatAsync(_selectedContact);
            await SendPendingReadReceiptsAsync(_selectedContact);
            await ReportChatReadAsync(_selectedContact);
        }
        ShowPendingSecretReplies();
        _ = RefreshSelectedPresenceAsync();
    }

    /// <summary>
    /// The signing key this PC holds for <paramref name="accountId"/> — its own, a contact's or one
    /// fetched before — else the broker's answer, cached for the launch; null when the broker cannot say either.
    /// </summary>
    private async Task<string?> SigningKeyAsync(string accountId, IDictionary<string, TaoContact> contacts)
    {
        if (_publicIdentity is not null && accountId == _publicIdentity.AccountId)
        {
            return _publicIdentity.SigningPublicKey;
        }
        // docs/client.md "Key rotation": a key that does not name its account needs the chain, which the lookup brings.
        if (contacts.TryGetValue(accountId, out var contact) && !string.IsNullOrEmpty(contact.SigningPublicKey)
            && !Facts.KeyChains.NeedsLookup(accountId, contact.SigningPublicKey))
        {
            return contact.SigningPublicKey;
        }
        // The pin store We and groups share (docs/group-chats.md §4.2).
        if (_wePins.TryGetValue(accountId, out var memberPin) && !string.IsNullOrEmpty(memberPin.SigningPublicKey)
            && !Facts.KeyChains.NeedsLookup(accountId, memberPin.SigningPublicKey)) return memberPin.SigningPublicKey;
        if (_we.Members.FirstOrDefault(member => member.AccountId == accountId) is { } weMember
            && TaoKeyPinning.Check(accountId, weMember.SigningPublicKey, weMember.EncryptionPublicKey, weMember.KeyBundle, Facts)
                is TaoKeyPinning.Verdict.Verified or TaoKeyPinning.Verdict.Unbound) return weMember.SigningPublicKey;
        if (_fetchedSigningKeys.TryGetValue(accountId, out var fetched) && !Facts.KeyChains.NeedsLookup(accountId, fetched))
        {
            return fetched;
        }
        try
        {
            EnsureServerClient();
            var profile = await _server!.GetAccountAsync(accountId);
            if (string.IsNullOrEmpty(profile.SigningPublicKey))
            {
                return null;
            }
            _fetchedSigningKeys[accountId] = profile.SigningPublicKey;
            _fetchedDisplayNames[accountId] = string.IsNullOrWhiteSpace(profile.DisplayName) ? accountId : profile.DisplayName;
            return profile.SigningPublicKey;
        }
        catch (Exception error)
        {
            NoteSenderLookupFailure(accountId, error); // A sender the broker does not know is dropped, not waited for.
            return null;
        }
    }

    /// <summary>
    /// Asks the broker about <paramref name="signer"/> whatever key is held here. The answer's chain is registered as it is
    /// read, and only when it continues the one held, so a key pinned here then verifies what the account signs with its newer
    /// one. Keys that are not the held one make the roster due, which brings the contact's new encryption key and the note in
    /// its chat.
    /// </summary>
    private async Task<TaoEnvelopeVerification.Lookup> LookUpSignerAsync(string signer, string? held)
    {
        try
        {
            EnsureServerClient();
            var profile = await _server!.GetAccountAsync(signer);
            if (!string.IsNullOrEmpty(profile.SigningPublicKey)) _fetchedSigningKeys[signer] = profile.SigningPublicKey;
            if (profile.SigningPublicKey != held) _lastRosterRefresh = DateTimeOffset.MinValue;
            return TaoEnvelopeVerification.Lookup.Answered;
        }
        catch (Exception error)
        {
            return TaoSenderGone.Is(error) ? TaoEnvelopeVerification.Lookup.Gone : TaoEnvelopeVerification.Lookup.Unreachable;
        }
    }

    /// <summary>
    /// docs/client.md "Message authenticity": checks who signed <paramref name="envelope"/>, puts a
    /// failure on the status line, and returns what the policy makes of it. <paramref name="lookups"/>: the signers
    /// asked about again so far, kept by the caller for the page the envelope came in.
    /// </summary>
    private async Task<TaoEnvelopeVerification.Disposition> VerifyIncomingAsync(
        MessageEnvelope envelope, IDictionary<string, TaoContact> contacts, bool fromHistory = false, bool dropBlocked = true,
        IDictionary<string, TaoEnvelopeVerification.Lookup>? lookups = null)
    {
        var signer = TaoEnvelopeVerification.Signer(envelope);
        // Wire's account ids: before any lookup or decryption.
        if (DropBeforeVerifying(envelope, dropBlocked) is { } early) return early;
        // docs/protocol.md "Envelope v1, read only": a v1 envelope only from a stored page, sent before the flag day.
        TaoEnvelopeVerification.Outcome outcome;
        if (TaoEnvelopeVerification.V1Problem(envelope, fromHistory) is { } v1Problem)
        {
            outcome = new TaoEnvelopeVerification.Outcome(TaoEnvelopeVerification.Verdict.Failed, v1Problem);
        }
        else
        {
            var key = await SigningKeyAsync(signer, contacts);
            TaoEnvelopeVerification.Outcome Check() =>
                TaoEnvelopeVerification.Check(envelope, key, fromHistory: fromHistory, facts: Facts); // "Retired keys": the window or sent_at.
            outcome = await TaoEnvelopeVerification.SettleAsync(envelope, Check(), _publicIdentity?.AccountId,
                lookups ?? new Dictionary<string, TaoEnvelopeVerification.Lookup>(StringComparer.Ordinal), account => LookUpSignerAsync(account, key), Check);
        }
        if (outcome.Verdict == TaoEnvelopeVerification.Verdict.UnknownKey && SenderIsGone(envelope)) return TaoEnvelopeVerification.Disposition.DropAcked;
        if (outcome.Verdict == TaoEnvelopeVerification.Verdict.Failed)
        {
            var name = contacts.TryGetValue(signer, out var contact) ? contact.DisplayName : signer;
            ConnectionStatus.Text = TaoText.Get("status_unverified", name, outcome.Reason);
        }
        return TaoEnvelopeVerification.DispositionFor(outcome);
    }

    private async Task<bool> StoreEnvelopeAsync(
        MessageEnvelope envelope,
        long? sequence,
        IDictionary<string, TaoContact> contacts,
        bool isLiveDelivery = false)
    {
        if (_identity is null || _publicIdentity is null)
        {
            return false;
        }

        var plaintext = TaoCore.DecryptText(_identity, envelope);
        // docs/client.md "Delegated Self-Sync": a delegate this account granted writes only its
        // own chat with this account — a message, a stream, an edit or a reaction, in no shared chat. Anything else is
        // dropped before routing; the inbox poll still acknowledges it.
        if (envelope.DelegatedBy is not null
            && !TaoDelegatedSelfSync.Accepts(envelope, plaintext, _publicIdentity.AccountId, await SelfSyncDelegatesAsync()))
        {
            return false;
        }
        var (route, routeGroup) = TaoGroups.RouteOf(envelope.ChatId, plaintext);
        if (route == "drop") return true;
        if (route == "group" && routeGroup is not null) return await StoreGroupEnvelopeAsync(envelope, plaintext, sequence, routeGroup);
        var weCopy = TaoWe.IsWe(envelope.ChatId, plaintext, out var validChat);
        if (!validChat) return true;
        if (weCopy) return await StoreWeEnvelopeAsync(envelope, plaintext, sequence);
        if (TaoFileGrant.IsHidden(plaintext)) return true;
        // docs/client.md "Account settings": merged from history too; never a message.
        if (await MergeAccountSettingsAsync(envelope, plaintext)) return true;
        // docs/protocol.md "Payload kinds a client does not know"; true also drops a raw-JSON row an older build stored.
        if (TaoPayloadKinds.IsUnknown(plaintext)) return true;
        await NoteNoPreviewAsync(plaintext, envelope.MessageId, DeserializeMessagePayload(plaintext)?.ClientMessageId);
        var isSelf = envelope.SenderAccountId == _publicIdentity.AccountId;
        if (TryGetControlKind(plaintext, out var controlKind))
        {
            if (controlKind == "tao-silence-secret-response")
            {
                if (isLiveDelivery && !isSelf
                    && DeserializePayload<TaoSecretResponsePayload>(plaintext) is { Version: "v1", Text.Length: > 0 } secret
                    // Only an answer to a request this account made in this chat is shown.
                    && await _localStore.IsOwnSecretRequestAsync(envelope.SenderAccountId, secret.RequestId)
                    && await _localStore.MarkSecretResponseShownAsync(envelope.MessageId)
                    && contacts.TryGetValue(envelope.SenderAccountId, out var sender))
                {
                    if (_pendingSecretReplies.Count >= 16) _pendingSecretReplies.Dequeue();
                    _pendingSecretReplies.Enqueue((secret.Text, sender.DisplayName));
                    ShowPendingSecretReplies();
                }
            }
            else
            {
                await ApplyControlEnvelopeAsync(envelope, plaintext, isSelf, contacts, sequence);
            }
            return true;
        }

        var secretRequest = DeserializePayload<TaoSecretRequestPayload>(plaintext);
        if (secretRequest is not { Version: "v1", Kind: "tao-silence-secret-request" })
        {
            secretRequest = null;
        }

        if (isSelf)
        {
            var payload = DeserializeMessagePayload(plaintext);
            var contactId = secretRequest?.SyncRecipientAccountId ?? payload?.SyncRecipientAccountId;
            if (contactId is null || !contacts.ContainsKey(contactId))
            {
                return false;
            }

            var selfClientMessageId = secretRequest?.ClientMessageId ?? payload?.ClientMessageId;
            var messageId = string.IsNullOrWhiteSpace(selfClientMessageId) ? envelope.MessageId : selfClientMessageId;
            await _localStore.SaveForwardAsync(messageId, payload?.ForwardedFrom);
            var ownCall = TaoCallRecord.Read(payload?.Call);
            await _localStore.SaveCallAsync(messageId, ownCall);
            await _localStore.SaveReplyAsync(messageId, TaoReplyTo.Read(payload?.ReplyTo));
            await _localStore.SaveIncomingAsync(new TaoStoredMessage(
                messageId,
                contactId,
                "outgoing",
                ownCall?.Label(outgoing: true) ?? secretRequest?.Prompt ?? payload?.ButtonReply?.ChatText ??
                    DisplayMiniAppAction(payload?.Text ?? string.Empty, payload?.MiniAppAction),
                envelope.SentAt,
                payload?.SyncServerSequence ?? sequence,
                "sent",
                selfClientMessageId,
                envelope.MessageId,
                ThreadRootMessageId: payload?.ThreadRootMessageId,
                ButtonReply: payload?.ButtonReply,
                SecretRequest: secretRequest is null ? null : new TaoSecretRequestInfo(
                    secretRequest.RequestId,
                    secretRequest.Prompt,
                    secretRequest.Placeholder),
                Attachments: payload?.Attachments ?? [],
                Origin: ReadOrigin(payload?.Origin),
                ContactCard: TaoContactCard.Read(payload?.Contact),
                Location: TaoLocation.Read(payload?.Location)));
            return false;
        }

        if (!contacts.ContainsKey(envelope.SenderAccountId))
        {
            return false;
        }

        var parsedPayload = DeserializeMessagePayload(plaintext);
        // Only legacy plaintext is its own text: a payload without text (a card, a location) never shows its JSON.
        var call = TaoCallRecord.Read(parsedPayload?.Call);
        var text = call?.Label(outgoing: false) ?? secretRequest?.Prompt ?? parsedPayload?.ButtonReply?.ChatText ??
            DisplayMiniAppAction(parsedPayload is null ? plaintext : parsedPayload.Text ?? string.Empty, parsedPayload?.MiniAppAction);
        var clientMessageId = secretRequest?.ClientMessageId ?? parsedPayload?.ClientMessageId;
        if (string.IsNullOrWhiteSpace(clientMessageId))
        {
            clientMessageId = envelope.MessageId;
        }
        await _localStore.SaveIncomingAsync(new TaoStoredMessage(
            clientMessageId,
            envelope.SenderAccountId,
            "incoming",
            text,
            envelope.SentAt,
            sequence,
            "received",
            parsedPayload?.ClientMessageId,
            envelope.MessageId,
            ThreadRootMessageId: parsedPayload?.ThreadRootMessageId,
            ButtonReply: parsedPayload?.ButtonReply,
            SecretRequest: secretRequest is null ? null : new TaoSecretRequestInfo(
                secretRequest.RequestId,
                secretRequest.Prompt,
                secretRequest.Placeholder),
            Attachments: parsedPayload?.Attachments ?? [],
            Origin: ReadOrigin(parsedPayload?.Origin),
            ContactCard: TaoContactCard.Read(parsedPayload?.Contact),
            Location: TaoLocation.Read(parsedPayload?.Location)));
        if (parsedPayload?.Streaming is { ValueKind: JsonValueKind.True }) await NoteStreamingAsync(clientMessageId);
        await _localStore.SaveForwardAsync(clientMessageId, parsedPayload?.ForwardedFrom);
        await _localStore.SaveCallAsync(clientMessageId, call);
        await _localStore.SaveCallSummaryAsync(clientMessageId, TaoCallSummary.Read(parsedPayload?.CallSummary));
        await _localStore.SaveReplyAsync(clientMessageId, TaoReplyTo.Read(parsedPayload?.ReplyTo));
        // What the call's card shows is seen there; it stays in the chat like any message.
        if (!isLiveDelivery || !ShowInCall(parsedPayload, clientMessageId, envelope.SenderAccountId, text))
            await _localStore.TrackUnreadAsync(clientMessageId, IsQuiet(plaintext));
        return false;
    }

    private async Task ApplyControlEnvelopeAsync(
        MessageEnvelope envelope,
        string plaintext,
        bool isSelf,
        IDictionary<string, TaoContact> contacts,
        long? sequence)
    {
        if (_publicIdentity is null || !TryGetControlKind(plaintext, out var kind))
        {
            return;
        }

        switch (kind)
        {
            case "tao-silence-iam":
                var iam = DeserializePayload<TaoIAMPayload>(plaintext);
                if (isSelf || iam is not { Version: "v1", Kind: "tao-silence-iam" }
                    || !contacts.TryGetValue(envelope.SenderAccountId, out var existingContact))
                {
                    return;
                }
                var iamDisplayName = string.IsNullOrWhiteSpace(iam.DisplayName)
                    ? existingContact.DisplayName
                    : iam.DisplayName.Trim();
                var iamAvatar = iam.Avatar is { Kind: "image", Data.Length: > 0 } ? await ContactAvatarAsync(iam.Avatar) : null;
                // An IAM without an avatar keeps the contact's avatar; a new still comes with its own video hint.
                var updatedContact = existingContact with
                {
                    DisplayName = iamDisplayName,
                    Avatar = iamAvatar ?? existingContact.Avatar,
                    AvatarVideo = iamAvatar is null ? existingContact.AvatarVideo : TaoAvatarVideo.Valid(iam.AvatarVideo)
                };
                contacts[envelope.SenderAccountId] = updatedContact;
                await _localStore.SaveContactProfileAsync(
                    envelope.SenderAccountId,
                    iamDisplayName,
                    iamAvatar,
                    iam.AvatarVideo);
                await LoadCachedDataAsync();
                return;

            case "tao-silence-stream":
                if (!TryDeserializeStreamPayload(plaintext, out var streamPayload))
                {
                    return;
                }
                var streamContactId = isSelf ? streamPayload.SyncRecipientAccountId : envelope.SenderAccountId;
                if (string.IsNullOrWhiteSpace(streamContactId) || !contacts.ContainsKey(streamContactId))
                {
                    return;
                }
                await _localStore.ApplyStreamUpdateAsync(
                    envelope.MessageId,
                    streamPayload.TargetClientMessageId,
                    streamContactId,
                    isSelf ? "outgoing" : "incoming",
                    streamPayload.State,
                    // docs/protocol.md "The order of updates": done without text keeps what was streamed; deltas by seq.
                    streamPayload.State == "done" ? streamPayload.Text : streamPayload.Delta ?? string.Empty,
                    envelope.SentAt,
                    sequence,
                    streamPayload.State == "done" ? null : TaoUpdateOrder.Seq(plaintext));
                await NoteStreamingAsync(streamPayload.TargetClientMessageId);
                return;

            case "tao-silence-reaction":
            case "tao-silence-edit":
            case "tao-silence-delete":
                if (await TaoRetainedControlIngestion.ApplyAsync(_localStore, envelope, plaintext, isSelf,
                    _publicIdentity.AccountId, contacts.Keys.ToHashSet(StringComparer.Ordinal), sequence) is { } deletion)
                {
                    OnMessagesDeleted(deletion);
                }
                return;

            case "tao-silence-read":
                var read = DeserializePayload<TaoReadPayload>(plaintext);
                if (isSelf || read is null || read.Version != "v1"
                    || read.ClientMessageIds is null || read.ClientMessageIds.Count == 0
                    || !contacts.ContainsKey(envelope.SenderAccountId))
                {
                    return;
                }
                await _localStore.ApplyReadReceiptAsync(
                    envelope.MessageId,
                    envelope.SenderAccountId,
                    envelope.SenderAccountId,
                    read.ClientMessageIds);
                return;

            case TaoLocationUpdate.Kind:
                // docs/protocol.md "Live locations": only the live message's author moves or stops it, in seq order.
                var locationContactId = isSelf ? ReadSyncRecipientAccountId(plaintext) : envelope.SenderAccountId;
                if (TaoLocationUpdate.Read(plaintext) is { } locationUpdate
                    && !string.IsNullOrWhiteSpace(locationContactId) && contacts.ContainsKey(locationContactId)
                    && locationContactId != TaoWe.ChatId)
                {
                    await _localStore.ApplyLiveLocationAsync(locationContactId, isSelf ? "outgoing" : "incoming", locationUpdate);
                }
                return;

            case "tao-silence-secret-response":
            case "tao-silence-secret-request":
                return;
        }
    }

    private static T? DeserializePayload<T>(string plaintext)
    {
        try
        {
            return JsonSerializer.Deserialize<T>(plaintext, MessageJsonOptions);
        }
        catch (JsonException)
        {
            return default;
        }
    }

    private static string? ReadSyncRecipientAccountId(string plaintext)
    {
        if (!plaintext.StartsWith('{'))
        {
            return null;
        }

        try
        {
            using var document = JsonDocument.Parse(plaintext);
            return document.RootElement.ValueKind == JsonValueKind.Object
                && document.RootElement.TryGetProperty("sync_recipient_account_id", out var recipient)
                && recipient.ValueKind == JsonValueKind.String
                    ? recipient.GetString()
                    : null;
        }
        catch (JsonException)
        {
            return null;
        }
    }

    private static TaoMessageOrigin? ReadOrigin(JsonElement? origin)
    {
        if (origin is not { ValueKind: JsonValueKind.Object } value)
        {
            return null;
        }

        var surface = ReadNonBlankString(value, "surface");
        var label = ReadNonBlankString(value, "label");
        return surface is null && label is null ? null : new TaoMessageOrigin(surface, label);
    }

    private static string? ReadNonBlankString(JsonElement element, string propertyName)
    {
        return element.TryGetProperty(propertyName, out var property)
            && property.ValueKind == JsonValueKind.String
            && property.GetString() is { } text
            && !string.IsNullOrWhiteSpace(text)
                ? text.Trim()
                : null;
    }

    private static bool TryGetControlKind(string text, out string kind)
    {
        kind = string.Empty;
        if (!text.StartsWith('{'))
        {
            return false;
        }

        try
        {
            using var document = JsonDocument.Parse(text);
            if (document.RootElement.ValueKind != JsonValueKind.Object
                || !document.RootElement.TryGetProperty("kind", out var kindValue)
                || kindValue.ValueKind != JsonValueKind.String)
            {
                return false;
            }

            var parsedKind = kindValue.GetString();
            if (parsedKind is not string recognizedKind
                || recognizedKind is not ("tao-silence-stream" or "tao-silence-reaction" or "tao-silence-edit"
                    or "tao-silence-read" or "tao-silence-secret-response" or "tao-silence-iam" or "tao-silence-delete"
                    or TaoLocationUpdate.Kind))
            {
                return false;
            }
            kind = recognizedKind;
            return true;
        }
        catch (JsonException)
        {
            return false;
        }
    }

    private static bool TryDeserializeStreamPayload(string text, out TaoStreamPayload payload)
    {
        payload = null!;
        if (!text.StartsWith('{'))
        {
            return false;
        }

        try
        {
            var parsed = JsonSerializer.Deserialize<TaoStreamPayload>(text, MessageJsonOptions);
            if (parsed?.Version != "v1"
                || parsed.Kind != "tao-silence-stream"
                || string.IsNullOrWhiteSpace(parsed.TargetClientMessageId)
                || parsed.State is not ("append" or "done"))
            {
                return false;
            }

            payload = parsed;
            return true;
        }
        catch (JsonException)
        {
            return false;
        }
    }

    private static string DisplayMiniAppAction(string text, TaoMiniAppActionPayload? action)
    {
        if (action is not { Type: "mini_app" }
            || string.IsNullOrWhiteSpace(action.Title)
            || action.InstanceId.Length is < 8 or > 128
            || action.InstanceId.Any(character => !char.IsAsciiLetterOrDigit(character) && character is not ('_' or '-')))
        {
            return text;
        }
        var title = action.Title.Trim().Replace("|", "｜").Replace("]", "］").Replace('\n', ' ');
        return string.IsNullOrEmpty(title) ? text : $"{text}\n:::[{title}|{title}=>tao-mini-app:{action.InstanceId}]";
    }

    private static TaoSyncPayload? DeserializeMessagePayload(string text)
    {
        if (!text.StartsWith('{'))
        {
            return null;
        }

        try
        {
            var payload = JsonSerializer.Deserialize<TaoSyncPayload>(text, MessageJsonOptions);
            return payload?.Kind == "tao-silence-message" ? payload : null;
        }
        catch (JsonException)
        {
            return null;
        }
    }

    private async Task EnsureDeviceRegisteredAsync()
    {
        var scope = TaoStoreScope.Key(_identityStore.ServerUrl, _publicIdentity!.AccountId);
        if (_registeredScope != scope)
        {
            try { await _server!.RegisterDeviceAsync(DeviceLabelBox.Text); }
            catch (TaoDeviceKeyBoundException) { EnterDeviceKeyBound(); throw; }
            _registeredScope = scope;
        }
        StartLiveConnection();
    }

    private void EnsureServerClient()
    {
        if (_identity is null)
        {
            throw new InvalidOperationException(TaoText.Get("no_account"));
        }

        if (_server is null)
        {
            var boundIdentity = _identity;
            _server = new TaoServerClient(_identityStore.ServerUrl, boundIdentity, _identityStore.DeviceId);
            _server.PersistClockOffset = offset => _space.ClockOffsetSeconds = offset;
            _server.AccountDeleted += signal => AccountDeletedRemotely(boundIdentity, signal);
            _server.DeviceWiped += signal => DeviceWipedRemotely(boundIdentity, signal);
            _server.AccountFrozen += account => AccountFrozenRemotely(boundIdentity, account);
            _server.KeyRotated += chain => KeyRotatedRemotely(boundIdentity, chain);
            _server.CertificateStale += () => CertificateStaleRemotely(boundIdentity);
            _server.Stopped = () => AccountStopped; // docs/client.md "Signed orders": nothing leaves a stopped account.
        }
    }
}

public sealed class TaoContactViewModel : INotifyPropertyChanged
{
    private ImageSource? _avatarImage;

    internal TaoContactViewModel(TaoContact contact)
    {
        AccountId = contact.AccountId;
        DisplayName = contact.DisplayName;
        EncryptionPublicKey = contact.EncryptionPublicKey;
        SigningPublicKey = contact.SigningPublicKey;
        Kind = contact.Kind;
        Initials = contact.Kind == "group" ? "" : CreateInitials(contact.DisplayName);
        if (contact.Kind == "group") GroupAvatarBrush = GroupBrush(contact.AccountId);
        AvatarVideo = contact.AvatarVideo;
        KeyBundle = contact.KeyBundle;
        PendingKeys = contact.PendingKeys;
        KeysVerifiedAt = contact.KeysVerifiedAt;
        ServerReads = contact.ServerReads;
        Technical = contact.Technical;
        NotificationSound = contact.NotificationSound;
        if (contact.Avatar is { Kind: "image", Data.Length: > 0 } avatar)
        {
            _ = LoadAvatarAsync(avatar.Data);
        }
    }

    public event PropertyChangedEventHandler? PropertyChanged;
    public string AccountId { get; }
    public string DisplayName { get; }
    public string EncryptionPublicKey { get; }
    internal string SigningPublicKey { get; }
    /// docs/client.md "Key pinning and the safety code": the verified bundle, the key held aside (sending is paused while set)
    /// and when the person marked the contact verified.
    internal KeyBundle? KeyBundle { get; }
    internal PendingKeys? PendingKeys { get; }
    internal long? KeysVerifiedAt { get; }
    /// docs/protocol.md "Account trust": one of the broker's server-trusted bots, whose chat the server's operator can read.
    internal bool ServerReads { get; }
    /// docs/protocol.md "Technical accounts": server machinery account, hidden unless its chat holds messages.
    internal bool Technical { get; }
    /// docs/protocol.md "Notification sounds": one of docs/notification-sounds.json's ids, or null.
    internal string? NotificationSound { get; }
    public string Kind { get; }
    private string? _preview;
    public string PreviewText => _preview ?? AccountId;
    internal long PreviewTime { get; private set; }
    public bool IsPinned { get; private set; }
    public Visibility ChatPinVisibility => IsPinned ? Visibility.Visible : Visibility.Collapsed;
    internal void SetChatPreview(string text, long time, bool pinned)
    {
        if (_preview == text && PreviewTime == time && IsPinned == pinned) return;
        _preview = text; PreviewTime = time; IsPinned = pinned;
        foreach (var property in new[] { nameof(PreviewText), nameof(IsPinned), nameof(ChatPinVisibility) })
            PropertyChanged?.Invoke(this, new(property));
    }
    public int UnreadCount { get; private set; }
    internal string? UnreadAnchor { get; private set; }
    public string UnreadLabel => UnreadCount > 99 ? "99+" : UnreadCount.ToString();
    public Visibility UnreadVisibility => UnreadCount > 0 && !IsMuted ? Visibility.Visible : Visibility.Collapsed;
    /** docs/client.md "Muted chats": its messages count, in grey, and a crossed bell stands after the name. */
    public bool IsMuted { get; private set; }
    public Visibility MutedVisibility => IsMuted ? Visibility.Visible : Visibility.Collapsed;
    public Visibility MutedUnreadVisibility => UnreadCount > 0 && IsMuted ? Visibility.Visible : Visibility.Collapsed;
    internal void SetMuted(bool muted)
    {
        if (IsMuted == muted) return;
        IsMuted = muted;
        foreach (var property in new[] { nameof(IsMuted), nameof(MutedVisibility), nameof(UnreadVisibility), nameof(MutedUnreadVisibility) })
            PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(property));
    }
    internal void SetUnread(int count, string? anchor)
    {
        UnreadCount = count; UnreadAnchor = anchor;
        foreach (var property in new[] { nameof(UnreadCount), nameof(UnreadLabel), nameof(UnreadVisibility), nameof(MutedUnreadVisibility) })
            PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(property));
    }
    public string Initials { get; }
    /** docs/client.md "Frozen accounts": frozen_contact_badge after the name and the avatar at half opacity. */
    public bool IsFrozen { get; private set; }
    public Visibility FrozenVisibility => IsFrozen ? Visibility.Visible : Visibility.Collapsed;
    public double AvatarOpacity => IsFrozen ? 0.5 : 1.0;
    public string FrozenLabel => TaoText.Get("frozen_contact_badge");
    internal void SetFrozen(bool frozen)
    {
        if (IsFrozen == frozen) return;
        IsFrozen = frozen;
        foreach (var property in new[] { nameof(IsFrozen), nameof(FrozenVisibility), nameof(AvatarOpacity) })
            PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(property));
    }
    /** Loops where the avatar is large (Contact info); in the chat list it plays once when the avatar is clicked. */
    internal TaoAvatarVideo? AvatarVideo { get; }
    public Visibility AvatarVideoVisibility => AvatarVideo is null ? Visibility.Collapsed : Visibility.Visible;
    public ImageSource? AvatarImage
    {
        get => _avatarImage;
        private set
        {
            _avatarImage = value;
            PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(AvatarImage)));
            PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(AvatarVisibility)));
            PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(InitialsVisibility)));
        }
    }
    public Visibility AvatarVisibility => AvatarImage is null ? Visibility.Collapsed : Visibility.Visible;
    public Visibility InitialsVisibility => AvatarImage is null && Kind != "group" ? Visibility.Visible : Visibility.Collapsed;
    /** docs/group-chats.md §6.3: a group's avatar is the People glyph on a colour of the palette, chosen by its id. */
    public Brush? GroupAvatarBrush { get; }
    public Visibility GroupAvatarVisibility => Kind == "group" ? Visibility.Visible : Visibility.Collapsed;
    private static readonly Windows.UI.Color[] GroupPalette =
    [
        Windows.UI.Color.FromArgb(255, 0x2F, 0x80, 0xED), Windows.UI.Color.FromArgb(255, 0x27, 0xAE, 0x60), Windows.UI.Color.FromArgb(255, 0xEB, 0x57, 0x57),
        Windows.UI.Color.FromArgb(255, 0x9B, 0x51, 0xE0), Windows.UI.Color.FromArgb(255, 0xF2, 0x99, 0x4A), Windows.UI.Color.FromArgb(255, 0x56, 0xCC, 0xF2),
        Windows.UI.Color.FromArgb(255, 0xBB, 0x6B, 0xD9), Windows.UI.Color.FromArgb(255, 0x21, 0x96, 0x53),
    ];
    internal static Brush GroupBrush(string groupId) =>
        new SolidColorBrush(GroupPalette[System.Security.Cryptography.SHA256.HashData(System.Text.Encoding.UTF8.GetBytes(groupId))[0] % GroupPalette.Length]);

    private async Task LoadAvatarAsync(string encodedData)
    {
        try
        {
            using var stream = new InMemoryRandomAccessStream();
            using (var writer = new DataWriter(stream))
            {
                writer.WriteBytes(TaoCore.DecodeBase64Url(encodedData));
                await writer.StoreAsync();
                await writer.FlushAsync();
                writer.DetachStream();
            }
            stream.Seek(0);
            var bitmap = new BitmapImage();
            await bitmap.SetSourceAsync(stream);
            AvatarImage = bitmap;
        }
        catch (Exception)
        {
            AvatarImage = null;
        }
    }

    internal static string CreateInitials(string displayName)
    {
        var words = displayName.Split(' ', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
        return string.Concat(words.Take(2).Select(word => char.ToUpperInvariant(word[0])));
    }
}

public sealed class TaoBannerButtonViewModel
{
    internal TaoBannerButtonViewModel(TaoContactViewModel contact, TaoBotButton button)
    {
        Contact = contact;
        Title = button.Title;
        ChatText = button.ChatText;
        MessageText = button.MessageText;
    }

    internal TaoContactViewModel Contact { get; }
    public string Title { get; }
    public string ChatText { get; }
    public string MessageText { get; }
}

public sealed class TaoCallSummaryChipViewModel
{
    internal TaoCallSummaryChipViewModel(string contactId, TaoCallSummaryChip chip)
    {
        ContactId = contactId;
        MessageId = chip.MessageId;
        Label = chip.Label;
        Glyph = chip.Glyph;
    }

    internal string ContactId { get; }
    internal string MessageId { get; }
    public string Label { get; }
    public string Glyph { get; }
}

public sealed class TaoMessageViewModel : INotifyPropertyChanged
{
    public event PropertyChangedEventHandler? PropertyChanged;
    public Visibility UnreadSeparatorVisibility { get; private set; } = Visibility.Collapsed;
    /** "Unread messages", or for a root that is only here for its new replies, "New replies in a thread". */
    public string UnreadSeparatorText { get; private set; } = "";
    internal void SetUnreadMarker(bool visible, bool isReply)
    {
        UnreadSeparatorVisibility = visible ? Visibility.Visible : Visibility.Collapsed;
        UnreadSeparatorText = visible ? TaoText.Get(isReply ? "unread_replies" : "unread_messages") : "";
        PropertyChanged?.Invoke(this, new(nameof(UnreadSeparatorVisibility)));
        PropertyChanged?.Invoke(this, new(nameof(UnreadSeparatorText)));
    }
    /** The local day the message was sent on. */
    internal DateTime Day => DateTimeOffset.FromUnixTimeMilliseconds(TaoTimestamp.Milliseconds(_storedMessage.SentAt)).LocalDateTime.Date;
    public string DayLabel { get; private set; } = "";
    public Visibility DayVisibility => DayLabel.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
    internal void SetDayLabel(string? label)
    {
        if (DayLabel == (label ?? "")) return;
        DayLabel = label ?? "";
        PropertyChanged?.Invoke(this, new(nameof(DayLabel)));
        PropertyChanged?.Invoke(this, new(nameof(DayVisibility)));
    }
    /** docs/client-ui.md §4.9.2: a long text shown whole; the page keeps it by message id (TaoLongTextState). */
    public bool IsTextOpen { get; private set; }
    internal void SetTextOpen(bool open)
    {
        if (open == IsTextOpen) return;
        IsTextOpen = open;
        PropertyChanged?.Invoke(this, new(nameof(IsTextOpen)));
    }
    public string? ForwardedLabel { get; private set; }
    public Visibility ForwardedVisibility => ForwardedLabel is null ? Visibility.Collapsed : Visibility.Visible;
    /** A call's line is what the call was: it is not edited. */
    internal void BecomeCall() => CanEdit = IsUnsentText = false;
    /** docs/protocol.md "The call summary": its header, and a chip for each thing shown in the call. */
    public string CallSummaryTitle { get; private set; } = "";
    public Visibility CallSummaryVisibility => CallSummaryTitle.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
    public IReadOnlyList<TaoCallSummaryChipViewModel> CallSummaryChips { get; private set; } = [];
    public Visibility CallSummaryChipsVisibility => CallSummaryChips.Count == 0 ? Visibility.Collapsed : Visibility.Visible;
    private IReadOnlyList<TaoCallSummaryChip> _callSummaryChips = [];
    internal void SetCallSummary(TaoCallSummaryView? summary)
    {
        var title = summary?.Title ?? "";
        IReadOnlyList<TaoCallSummaryChip> chips = summary?.Chips ?? [];
        if (title == CallSummaryTitle && chips.SequenceEqual(_callSummaryChips)) return;
        CallSummaryTitle = title;
        _callSummaryChips = chips;
        CallSummaryChips = chips.Select(chip => new TaoCallSummaryChipViewModel(ContactId, chip)).ToList();
        foreach (var property in new[] { nameof(CallSummaryTitle), nameof(CallSummaryVisibility), nameof(CallSummaryChips), nameof(CallSummaryChipsVisibility) })
            PropertyChanged?.Invoke(this, new(property));
    }
    internal void SetForwarded(TaoForwardedFrom? author)
    {
        ForwardedLabel = author is null ? null : TaoText.Get("forwarded_from", author.DisplayName);
        PropertyChanged?.Invoke(this, new(nameof(ForwardedLabel)));
        PropertyChanged?.Invoke(this, new(nameof(ForwardedVisibility)));
    }
    /** The card under the text (docs/client-ui.md §4.9.1), a TaoPreviewRequest; null without one. */
    public object? LinkPreview { get; private set; }
    public Visibility LinkPreviewVisibility => LinkPreview is null ? Visibility.Collapsed : Visibility.Visible;
    private string? _previewText;
    private string? _previewUrl;
    /** <paramref name="center"/> is null where this message has no card, whatever its text. */
    internal void SetLinkPreview(TaoLinkPreviewCenter? center, Action<string, bool> open)
    {
        if (_previewText != Text)
        {
            _previewText = Text;
            _previewUrl = TaoLinkCandidate.First(Text);
        }
        var request = center is null || _previewUrl is null || IsSystem || SecretRequest is not null || TextVisibility != Visibility.Visible ? null
            : new TaoPreviewRequest(_previewUrl, center, BubbleTextBrush, IsOutgoing ? BubbleTextBrush : BubbleLinkBrush, open);
        if (Equals(request, LinkPreview)) return;
        LinkPreview = request;
        PropertyChanged?.Invoke(this, new(nameof(LinkPreview)));
        PropertyChanged?.Invoke(this, new(nameof(LinkPreviewVisibility)));
    }
    public string? QuoteAuthor { get; private set; }
    public string? QuoteText { get; private set; }
    internal string? QuoteTargetMessageId { get; private set; }
    public Visibility QuoteVisibility => QuoteAuthor is null ? Visibility.Collapsed : Visibility.Visible;
    internal void SetQuote(string? author, string? text, string? targetMessageId)
    {
        if (QuoteAuthor == author && QuoteText == text && QuoteTargetMessageId == targetMessageId) return;
        QuoteAuthor = author;
        QuoteText = text;
        QuoteTargetMessageId = targetMessageId;
        PropertyChanged?.Invoke(this, new(nameof(QuoteAuthor)));
        PropertyChanged?.Invoke(this, new(nameof(QuoteText)));
        PropertyChanged?.Invoke(this, new(nameof(QuoteVisibility)));
    }
    public string? AuthorName { get; private set; }
    public Visibility AuthorVisibility => string.IsNullOrEmpty(AuthorName) ? Visibility.Collapsed : Visibility.Visible;
    internal void SetAuthorName(string? name)
    {
        if (name == AuthorName) return;
        AuthorName = name;
        PropertyChanged?.Invoke(this, new(nameof(AuthorName)));
        PropertyChanged?.Invoke(this, new(nameof(AuthorVisibility)));
    }
    /** docs/client.md "Blocking and reporting": a blocked member's message in We or a group, collapsed until Show. */
    internal bool IsBlockedCollapsed { get; private set; }
    public Visibility BlockedCollapsedVisibility => IsBlockedCollapsed ? Visibility.Visible : Visibility.Collapsed;
    public Visibility BlockedContentVisibility => IsBlockedCollapsed ? Visibility.Collapsed : Visibility.Visible;
    public string BlockedCollapsedLabel => TaoText.Get("blocked_message_collapsed") + " · " + TaoText.Get("blocked_message_show");
    internal void SetBlockedCollapsed(bool collapsed)
    {
        if (collapsed == IsBlockedCollapsed) return;
        IsBlockedCollapsed = collapsed;
        PropertyChanged?.Invoke(this, new(nameof(BlockedCollapsedVisibility)));
        PropertyChanged?.Invoke(this, new(nameof(BlockedContentVisibility)));
    }
    /** docs/group-chats.md §6.2: a group's system line — a centred caption without a bubble, menu or unread mark. */
    internal bool IsSystem => _storedMessage.Direction == "system";
    public string SystemText => IsSystem ? _storedMessage.Text : "";
    public Visibility SystemVisibility => IsSystem ? Visibility.Visible : Visibility.Collapsed;
    public Visibility BubbleVisibility => IsSystem ? Visibility.Collapsed : Visibility.Visible;
    private TaoStoredMessage _storedMessage;
    private string? _currentAccountId;
    private ElementTheme _theme;
    private string _themeKey;
    private bool _contactCardInRoster;
    private bool _contactCardTechnical;

    internal TaoMessageViewModel(TaoStoredMessage message, string? currentAccountId, ElementTheme theme, bool contactCardInRoster = false, bool contactCardTechnical = false)
    {
        _storedMessage = message;
        _currentAccountId = currentAccountId;
        _theme = theme;
        _themeKey = MainPage.CurrentThemeCacheKey(theme == ElementTheme.Dark);
        _contactCardInRoster = contactCardInRoster;
        _contactCardTechnical = contactCardTechnical;
        MessageId = message.MessageId;
        ClientMessageId = message.ClientMessageId;
        TransportMessageId = message.TransportMessageId;
        ContactId = message.ContactId;
        Text = message.Text;
        IsOutgoing = message.Direction == "outgoing";
        IsRead = message.IsRead;
        IsEdited = message.IsEdited;
        ThreadRootMessageId = message.ThreadRootMessageId;
        ThreadReplyCount = message.ThreadReplyCount;
        BotButtonsAnswered = message.BotButtonsAnswered;
        ButtonReply = message.ButtonReply;
        SecretRequest = message.SecretRequest;
        var parsedContent = TaoInlineBotParser.Parse(message.Text);
        Text = message.ButtonReply?.ChatText ?? parsedContent.Text;
        Buttons = parsedContent.Buttons.Select(button => new TaoBotButtonViewModel(
            message.MessageId,
            message.ContactId,
            button,
            message.Direction != "outgoing" && !message.BotButtonsAnswered)).ToList();
        Attachments = (message.Attachments ?? []).Select(attachment =>
            new TaoMessageAttachmentViewModel(message.MessageId, message.ContactId, attachment)).ToList();
        // Several photos and videos are drawn as one album (docs/client-ui.md §4.9 "Album"), in the order they came;
        // a lone one keeps its own view. Everything else stays listed under it.
        var album = Attachments.Where(attachment => attachment.IsImage || attachment.IsVideo).ToList();
        if (album.Count > 1)
        {
            var rows = new List<TaoAlbumRowViewModel>();
            var start = 0;
            foreach (var tiles in TaoAlbum.Rows(album.Count))
            {
                var row = album.Skip(start).Take(tiles).ToList();
                foreach (var tile in row) tile.AlbumTileSize = TaoAlbum.TileSize(tiles);
                rows.Add(new TaoAlbumRowViewModel(row));
                start += tiles;
            }
            AlbumRows = rows;
            ListedAttachments = Attachments.Where(attachment => !album.Contains(attachment)).ToList();
        }
        else
        {
            AlbumRows = [];
            ListedAttachments = Attachments;
        }
        foreach (var attachment in Attachments.Where(attachment => attachment.IsImage && attachment.Payload.Blob is null))
        {
            _ = attachment.LoadPreviewAsync();
        }
        foreach (var attachment in Attachments.Where(attachment => attachment.IsVideo))
        {
            _ = attachment.LoadPosterAsync();
        }
        // A location is not edited (docs/protocol.md "Locations").
        var isOwnText = IsOutgoing && !string.IsNullOrWhiteSpace(message.Text) && message.Location is null;
        IsUnsentText = isOwnText && message.Status is ("pending" or "blocked" or TaoFreeze.MessageStatus or TaoOutbox.FailedStatus);
        CanEdit = isOwnText && !IsUnsentText;
        ContactCard = message.ContactCard;
        var isOwnCard = ContactCard is not null && ContactCard.AccountId == currentAccountId;
        ContactCardVisibility = ContactCard is null ? Visibility.Collapsed : Visibility.Visible;
        ContactCardName = ContactCard?.Name ?? "";
        ContactCardKind = ContactCard?.KindLabel ?? "";
        ContactCardAction = TaoText.Get(contactCardInRoster ? "contact_write" : "common_add");
        ContactCardActionVisibility = ContactCard is null || isOwnCard || contactCardTechnical ? Visibility.Collapsed : Visibility.Visible;
        ContactCardSelfVisibility = isOwnCard ? Visibility.Visible : Visibility.Collapsed;
        Location = message.Location;
        LocationVisibility = Location is null ? Visibility.Collapsed : Visibility.Visible;
        LocationTitle = Location?.Preview ?? "";
        LocationAddress = Location?.Address ?? "";
        LocationAddressVisibility = LocationAddress.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
        LocationDetails = Location?.Details ?? "";
        // docs/client-ui.md "Live location": the share's state under the card, and Stop on the account's own running one.
        var now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        LocationLiveText = Location is { Live: { } live } shared
            ? shared.IsLive(now)
                ? string.Join(" · ", new[]
                {
                    "● " + TaoText.Get("live_mark"),
                    TaoText.Get("live_until", DateTimeOffset.FromUnixTimeMilliseconds(live.Until).ToLocalTime().ToString("t", System.Globalization.CultureInfo.CurrentCulture)),
                    shared.CapturedAt is { } taken ? LiveUpdatedText(now - taken) : null
                }.OfType<string>())
                : TaoText.Get("live_ended")
            : "";
        LocationLiveVisibility = LocationLiveText.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
        LocationStopVisibility = IsOutgoing && Location?.IsLive(now) == true ? Visibility.Visible : Visibility.Collapsed;
        // A card's comment sits under it like a caption; a card without one shows no empty line. A location's text
        // is only the fallback for clients that cannot draw it, so it is never shown next to the card.
        TextVisibility = Location is not null || (ContactCard is not null && Text.Length == 0) ? Visibility.Collapsed : Visibility.Visible;
        Alignment = IsOutgoing ? HorizontalAlignment.Right : HorizontalAlignment.Left;
        // An incoming bubble (an answer, often with a table) may take the row's whole width; an
        // outgoing one keeps the 680 cap (docs/client-ui.md §4.8.1).
        BubbleMaxWidth = IsOutgoing ? 680 : double.PositiveInfinity;
        var darkTheme = theme == ElementTheme.Dark;
        var tokens = MainPage.CurrentThemeTokens(darkTheme);
        BubbleBackgroundBrush = CreateBrush(IsOutgoing ? tokens.OutgoingBubble : tokens.MessageFill);
        ChatBackgroundBrush = CreateBrush(tokens.ChatBackground);
        BubbleStrokeBrush = CreateBrush(IsOutgoing ? tokens.OutgoingStroke : tokens.IncomingStroke);
        BubbleTextBrush = CreateBrush(IsOutgoing ? tokens.OutgoingText : tokens.IncomingText);
        BubbleLinkBrush = CreateBrush(IsOutgoing ? tokens.OutgoingText : tokens.AccentText);
        BubbleSecondaryBrush = CreateBrush(IsOutgoing ? tokens.OutgoingSecondary : tokens.IncomingSecondary);
        IsBlockedByPeer = message.Status == "blocked";
        IsFrozenPeer = message.Status == TaoFreeze.MessageStatus;
        CanRetry = message.Status == TaoOutbox.FailedStatus;
        var delivery = message.Status == "pending"
            ? TaoText.Get("delivery_sending")
            : IsBlockedByPeer || IsFrozenPeer || CanRetry ? "⚠ " + TaoText.Get("delivery_failed")
            : IsOutgoing ? (IsRead ? TaoText.Get("delivery_read") : TaoText.Get("delivery_sent")) : null;
        TimeLabel = string.Join(" · ", new[]
        {
            OriginCaption(message.Origin),
            DateTimeOffset.FromUnixTimeMilliseconds(TaoTimestamp.Milliseconds(message.SentAt)).ToLocalTime().ToString("HH:mm"),
            message.IsEdited ? TaoText.Get("message_edited") : null,
            delivery
        }.Where(value => value is not null));
        Reactions = (message.Reactions ?? [])
            .GroupBy(reaction => reaction.Emoji)
            .Select(group => new TaoReactionViewModel(
                message.ContactId,
                message.MessageId,
                group.Key,
                group.Select(reaction => reaction.ReactorAccountId).ToList(),
                currentAccountId is not null && group.Any(reaction => reaction.ReactorAccountId == currentAccountId)))
            .OrderBy(reaction => reaction.Emoji, StringComparer.Ordinal)
            .ToList();
    }

    public string MessageId { get; private set; }
    public string? ClientMessageId { get; private set; }
    public string? TransportMessageId { get; private set; }
    public string ContactId { get; private set; }
    public string Text { get; private set; }
    public string TimeLabel { get; private set; }
    public HorizontalAlignment Alignment { get; private set; }
    public double BubbleMaxWidth { get; private set; }
    public Brush BubbleBackgroundBrush { get; private set; }
    /** Behind a thread's translucent bubbles. */
    public Brush ChatBackgroundBrush { get; private set; }
    public Brush BubbleStrokeBrush { get; private set; }
    public Brush BubbleTextBrush { get; private set; }
    public Brush BubbleLinkBrush { get; private set; }
    public Brush BubbleSecondaryBrush { get; private set; }
    public IReadOnlyList<TaoBotButtonViewModel> Buttons { get; private set; }
    public IReadOnlyList<TaoMessageAttachmentViewModel> Attachments { get; private set; }
    /** The attachments drawn one under another: all of them, less an album's photos and videos. */
    public IReadOnlyList<TaoMessageAttachmentViewModel> ListedAttachments { get; private set; }
    /** An album's rows of square tiles (docs/client-ui.md §4.9 "Album"); empty unless the message has several. */
    public IReadOnlyList<TaoAlbumRowViewModel> AlbumRows { get; private set; }
    public Visibility AlbumVisibility => AlbumRows.Count == 0 ? Visibility.Collapsed : Visibility.Visible;
    public bool BotButtonsAnswered { get; private set; }
    internal TaoButtonReplyPayload? ButtonReply { get; private set; }
    internal TaoSecretRequestInfo? SecretRequest { get; private set; }
    public Visibility SecretRequestVisibility => SecretRequest is null ? Visibility.Collapsed : Visibility.Visible;
    public string SecretRequestButtonLabel => SecretRequest?.IsAnswered == true ? TaoText.Get("delivery_sent") : TaoText.Get("secret_enter");
    public bool SecretRequestButtonEnabled => !IsOutgoing && SecretRequest?.IsAnswered == false;
    public bool IsOutgoing { get; private set; }
    /** Refused with 403 blocked (docs/client.md "Being blocked"): Not sent, no Retry; its menu says why. */
    public bool IsBlockedByPeer { get; private set; }
    /** Refused with 403 account_frozen for its recipient (docs/client.md "Frozen accounts"): the same, in frozen_peer's words. */
    public bool IsFrozenPeer { get; private set; }
    /** Refused by the server for good (docs/client.md "Inbox And Outgoing Messages"): Not sent, with Retry. */
    public bool CanRetry { get; private set; }
    public Visibility RetryVisibility => CanRetry ? Visibility.Visible : Visibility.Collapsed;
    public string RetryLabel => TaoText.Get("message_retry");
    public bool IsRead { get; private set; }
    public bool IsEdited { get; private set; }
    public bool CanEdit { get; private set; }
    /** An own text that has not reached the other side: it can be edited only once it is sent. */
    internal bool IsUnsentText { get; private set; }
    public string? ThreadRootMessageId { get; private set; }
    public int ThreadReplyCount { get; private set; }
    public bool HasThreadReplies => ThreadReplyCount > 0;
    public string ThreadLinkLabel => TaoText.Count("thread_replies", ThreadReplyCount);
    public Visibility ThreadLinkVisibility => HasThreadReplies ? Visibility.Visible : Visibility.Collapsed;
    public IReadOnlyList<TaoReactionViewModel> Reactions { get; private set; }
    public Visibility TextVisibility { get; private set; }
    internal TaoContactCard? ContactCard { get; private set; }
    public Visibility ContactCardVisibility { get; private set; }
    public string ContactCardName { get; private set; }
    public string ContactCardKind { get; private set; }
    public string ContactCardAccessibleName => TaoText.Get("contact_card_name", ContactCardName);
    public string ContactCardAction { get; private set; }
    public Visibility ContactCardActionVisibility { get; private set; }
    public Visibility ContactCardSelfVisibility { get; private set; }
    internal TaoLocation? Location { get; private set; }
    public Visibility LocationVisibility { get; private set; }
    public string LocationTitle { get; private set; }
    public string LocationAddress { get; private set; }
    public Visibility LocationAddressVisibility { get; private set; }
    public string LocationDetails { get; private set; }
    public string LocationLiveText { get; private set; }
    public Visibility LocationLiveVisibility { get; private set; }
    public Visibility LocationStopVisibility { get; private set; }
    public string LocationStopLabel => TaoText.Get("live_stop");

    /** "Updated just now", or "Updated 12 min ago" in the UI's words. */
    private static string LiveUpdatedText(long ageMs)
    {
        if (ageMs < 60_000) return TaoText.Get("live_updated_now");
        var minutes = ageMs / 60_000;
        var ago = minutes < 60 ? TaoText.Get("live_minutes_ago", minutes) : TaoText.Get("live_hours_ago", minutes / 60);
        return TaoText.Get("live_updated", ago);
    }
    public string LocationAccessibleName => Location is null
        ? ""
        : TaoText.Get("location_spoken") + string.Join(", ", new[] { Location.Title, Location.Address, Location.Details }.OfType<string>());

    internal bool Matches(TaoStoredMessage message, string? currentAccountId, ElementTheme theme, bool contactCardInRoster = false, bool contactCardTechnical = false)
    {
        return _currentAccountId == currentAccountId
            && _theme == theme
            && _themeKey == MainPage.CurrentThemeCacheKey(theme == ElementTheme.Dark)
            && _contactCardInRoster == contactCardInRoster
            && _contactCardTechnical == contactCardTechnical
            && _storedMessage.ContactCard == message.ContactCard
            && _storedMessage.Location == message.Location
            && _storedMessage.MessageId == message.MessageId
            && _storedMessage.ContactId == message.ContactId
            && _storedMessage.Direction == message.Direction
            && _storedMessage.Text == message.Text
            && _storedMessage.SentAt == message.SentAt
            && _storedMessage.Status == message.Status
            && _storedMessage.IsEdited == message.IsEdited
            && _storedMessage.IsRead == message.IsRead
            && _storedMessage.ThreadRootMessageId == message.ThreadRootMessageId
            && _storedMessage.ThreadReplyCount == message.ThreadReplyCount
            && _storedMessage.BotButtonsAnswered == message.BotButtonsAnswered
            && _storedMessage.ButtonReply == message.ButtonReply
            && _storedMessage.SecretRequest == message.SecretRequest
            && _storedMessage.Origin == message.Origin
            && SameSequence(_storedMessage.Reactions, message.Reactions)
            && SameSequence(_storedMessage.Attachments, message.Attachments);
    }

    /**
     * Takes what changed from a newer row of the same message, keeping this one in the list: a streamed answer, a receipt or a
     * reaction then changes the bubble in place, without the row being made again. Unchanged attachments keep what they loaded.
     */
    internal void Absorb(TaoMessageViewModel fresh)
    {
        if (!SameSequence(_storedMessage.Attachments, fresh._storedMessage.Attachments))
        {
            Attachments = fresh.Attachments;
            ListedAttachments = fresh.ListedAttachments;
            AlbumRows = fresh.AlbumRows;
        }
        _storedMessage = fresh._storedMessage;
        _currentAccountId = fresh._currentAccountId;
        _theme = fresh._theme;
        _themeKey = fresh._themeKey;
        _contactCardInRoster = fresh._contactCardInRoster;
        _contactCardTechnical = fresh._contactCardTechnical;
        ClientMessageId = fresh.ClientMessageId;
        TransportMessageId = fresh.TransportMessageId;
        ContactId = fresh.ContactId;
        Text = fresh.Text;
        TimeLabel = fresh.TimeLabel;
        Alignment = fresh.Alignment;
        BubbleMaxWidth = fresh.BubbleMaxWidth;
        BubbleBackgroundBrush = fresh.BubbleBackgroundBrush;
        ChatBackgroundBrush = fresh.ChatBackgroundBrush;
        BubbleStrokeBrush = fresh.BubbleStrokeBrush;
        BubbleTextBrush = fresh.BubbleTextBrush;
        BubbleLinkBrush = fresh.BubbleLinkBrush;
        BubbleSecondaryBrush = fresh.BubbleSecondaryBrush;
        Buttons = fresh.Buttons;
        BotButtonsAnswered = fresh.BotButtonsAnswered;
        ButtonReply = fresh.ButtonReply;
        SecretRequest = fresh.SecretRequest;
        IsOutgoing = fresh.IsOutgoing;
        IsBlockedByPeer = fresh.IsBlockedByPeer;
        IsFrozenPeer = fresh.IsFrozenPeer;
        CanRetry = fresh.CanRetry;
        IsRead = fresh.IsRead;
        IsEdited = fresh.IsEdited;
        CanEdit = fresh.CanEdit;
        IsUnsentText = fresh.IsUnsentText;
        ThreadRootMessageId = fresh.ThreadRootMessageId;
        ThreadReplyCount = fresh.ThreadReplyCount;
        Reactions = fresh.Reactions;
        TextVisibility = fresh.TextVisibility;
        ContactCard = fresh.ContactCard;
        ContactCardVisibility = fresh.ContactCardVisibility;
        ContactCardName = fresh.ContactCardName;
        ContactCardKind = fresh.ContactCardKind;
        ContactCardAction = fresh.ContactCardAction;
        ContactCardActionVisibility = fresh.ContactCardActionVisibility;
        ContactCardSelfVisibility = fresh.ContactCardSelfVisibility;
        Location = fresh.Location;
        LocationVisibility = fresh.LocationVisibility;
        LocationTitle = fresh.LocationTitle;
        LocationAddress = fresh.LocationAddress;
        LocationAddressVisibility = fresh.LocationAddressVisibility;
        LocationDetails = fresh.LocationDetails;
        LocationLiveText = fresh.LocationLiveText;
        LocationLiveVisibility = fresh.LocationLiveVisibility;
        LocationStopVisibility = fresh.LocationStopVisibility;
        PropertyChanged?.Invoke(this, new(string.Empty)); // Every binding reads its value again.
    }

    private static string? OriginCaption(TaoMessageOrigin? origin)
    {
        return origin?.Surface switch
        {
            "browser" => TaoText.Get("origin_browser"),
            "web" => TaoText.Get("origin_web"),
            _ => origin?.Label
        };
    }

    private static bool SameSequence<T>(IReadOnlyList<T>? first, IReadOnlyList<T>? second)
    {
        if (first is null || first.Count == 0)
        {
            return second is null || second.Count == 0;
        }

        return second is not null && first.SequenceEqual(second);
    }

    private static Brush CreateBrush(uint argb)
    {
        return new SolidColorBrush(Windows.UI.Color.FromArgb(
            (byte)(argb >> 24),
            (byte)(argb >> 16),
            (byte)(argb >> 8),
            (byte)argb));
    }
}

public sealed class TaoStagedAttachmentViewModel : INotifyPropertyChanged
{
    private ImageSource? _previewImage;

    internal TaoStagedAttachmentViewModel(TaoMessageAttachmentPayload payload)
    {
        Payload = payload;
        Filename = string.IsNullOrWhiteSpace(payload.Filename) ? TaoText.Get("attachment") : payload.Filename;
        if (payload.Kind == "image")
        {
            _ = LoadPreviewAsync(payload.Data);
        }
        else if (payload is { Kind: "video", Poster.Data.Length: > 0 })
        {
            _ = LoadPreviewAsync(payload.Poster.Data);
        }
    }

    public event PropertyChangedEventHandler? PropertyChanged;
    internal TaoMessageAttachmentPayload Payload { get; }
    public string Filename { get; }
    public ImageSource? PreviewImage
    {
        get => _previewImage;
        private set
        {
            _previewImage = value;
            PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(PreviewImage)));
            PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(PreviewVisibility)));
        }
    }
    public Visibility PreviewVisibility => PreviewImage is null ? Visibility.Collapsed : Visibility.Visible;

    private async Task LoadPreviewAsync(string encodedData)
    {
        try
        {
            using var stream = new InMemoryRandomAccessStream();
            using (var writer = new DataWriter(stream))
            {
                writer.WriteBytes(TaoCore.DecodeBase64Url(encodedData));
                await writer.StoreAsync();
                await writer.FlushAsync();
                writer.DetachStream();
            }
            stream.Seek(0);
            var bitmap = new BitmapImage();
            await bitmap.SetSourceAsync(stream);
            PreviewImage = bitmap;
        }
        catch (Exception)
        {
            PreviewImage = null;
        }
    }
}

/** One row of an album: two or three tiles (docs/client-ui.md §4.9 "Album"). */
public sealed class TaoAlbumRowViewModel
{
    internal TaoAlbumRowViewModel(IReadOnlyList<TaoMessageAttachmentViewModel> tiles) => Tiles = tiles;

    public IReadOnlyList<TaoMessageAttachmentViewModel> Tiles { get; }
}

public sealed class TaoMessageAttachmentViewModel : INotifyPropertyChanged
{
    private ImageSource? _previewImage;

    internal TaoMessageAttachmentViewModel(
        string messageId,
        string contactId,
        TaoMessageAttachmentPayload attachment)
    {
        Payload = attachment;
        MessageId = messageId;
        ContactId = contactId;
        Kind = attachment.Kind;
        Filename = attachment.Filename;
        MimeType = attachment.MimeType;
        Data = attachment.Data;
        Description = attachment.Description;
        IsImage = Kind == "image";
        IsAudio = Kind == "audio";
        IsVideo = Kind == "video";
        // The bubble keeps the video's aspect ratio (16:9 when unknown) within 360×320.
        var aspect = attachment is { Width: > 0, Height: > 0 } ? Math.Clamp(attachment.Width.Value / (double)attachment.Height.Value, 0.4, 2.5) : 16.0 / 9;
        (VideoTileWidth, VideoTileHeight) = aspect >= 360.0 / 320 ? (360.0, 360 / aspect) : (320 * aspect, 320.0);
        DurationLabel = attachment.DurationMs is { } duration ? FormatDuration(TimeSpan.FromMilliseconds(duration)) : "";
        WaveformBars = IsAudio ? CreateWaveform(Data) : [];
        AudioPlayer = IsAudio
            ? new MediaPlayerElement
            {
                AreTransportControlsEnabled = true,
                AutoPlay = true,
                MaxWidth = 420,
                Visibility = Visibility.Collapsed
            }
            : null;
        Label = string.IsNullOrWhiteSpace(Filename) ? TaoText.Get("attachment") : Filename;
    }

    internal TaoMessageAttachmentPayload Payload { get; }
    private bool _pinned;
    private bool _isReady = true;
    private string _status = "";
    public string PinLabel => _pinned ? TaoText.Get("offline_pinned") : TaoText.Get("offline_keep");
    public Visibility RemoteVisibility => Payload.Blob is null ? Visibility.Collapsed : Visibility.Visible;
    // A photo or a video loads by itself once on screen (docs/client.md "Attachments"); other files on Open.
    public string RemoteInfo => Payload.Blob is { } blob
        ? IsVideo ? TaoText.Get("video_size", blob.SizeBytes / 1048576.0) : IsImage ? "" : TaoText.Get("attachment_size", Kind, blob.SizeBytes)
        : "";
    public Visibility RemoteInfoVisibility => RemoteInfo.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
    private bool _autoLoadStarted;
    /** True once per attachment shown: the automatic download starts only the first time its row is realized. */
    internal bool BeginAutoLoad()
    {
        if (_autoLoadStarted) return false;
        _autoLoadStarted = true;
        return true;
    }
    /** A failed automatic download is tried again the next time the row is realized. */
    internal void AutoLoadFailed() => _autoLoadStarted = false;
    public bool IsReady { get => _isReady; internal set { _isReady = value; PropertyChanged?.Invoke(this, new(nameof(IsReady))); } }
    public string Status { get => _status; internal set { _status = value; PropertyChanged?.Invoke(this, new(nameof(Status))); } }
    internal bool IsPinned => _pinned;
    internal void UpdatePin(bool pinned) { _pinned = pinned; PropertyChanged?.Invoke(this, new(nameof(PinLabel))); }

    public event PropertyChangedEventHandler? PropertyChanged;
    public string MessageId { get; }
    public string ContactId { get; }
    public string Kind { get; }
    public string Filename { get; }
    public string MimeType { get; }
    public string Data { get; }
    public string? Description { get; }
    public string Transcript => string.IsNullOrWhiteSpace(Description) ? TaoText.Get("voice_message") : Description;
    public Visibility TranscriptVisibility => IsAudio ? Visibility.Visible : Visibility.Collapsed;
    internal bool HasTranscript => IsAudio && !string.IsNullOrWhiteSpace(Description);
    /** Four lines and More (docs/client-ui.md §2.3); 0 is no limit. */
    public int TranscriptLines { get; private set; } = 4;
    public Visibility TranscriptMoreVisibility =>
        HasTranscript && (Description!.Length > 160 || Description.Count(letter => letter == '\n') > 3) ? Visibility.Visible : Visibility.Collapsed;
    public string TranscriptMoreLabel => TaoText.Get(TranscriptLines == 0 ? "transcript_less" : "common_more");
    internal void ToggleTranscript()
    {
        TranscriptLines = TranscriptLines == 0 ? 4 : 0;
        PropertyChanged?.Invoke(this, new(nameof(TranscriptLines)));
        PropertyChanged?.Invoke(this, new(nameof(TranscriptMoreLabel)));
    }
    public string Label { get; }
    public bool IsImage { get; }
    public bool IsAudio { get; }
    public IReadOnlyList<TaoWaveformBar> WaveformBars { get; }
    public Visibility AudioVisibility => IsAudio ? Visibility.Visible : Visibility.Collapsed;
    public MediaPlayerElement? AudioPlayer { get; }
    public ImageSource? PreviewImage
    {
        get => _previewImage;
        private set
        {
            _previewImage = value;
            PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(PreviewImage)));
            PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(ImageVisibility)));
        }
    }
    public Visibility ImageVisibility => IsImage && PreviewImage is not null ? Visibility.Visible : Visibility.Collapsed;
    public bool IsVideo { get; }
    public Visibility VideoVisibility => IsVideo ? Visibility.Visible : Visibility.Collapsed;
    /** The side of this attachment's square tile when it is part of an album. */
    public double AlbumTileSize { get; internal set; }
    public double VideoTileWidth { get; }
    public double VideoTileHeight { get; }
    public string DurationLabel { get; }
    public Visibility DurationVisibility => DurationLabel.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
    private ImageSource? _posterImage;
    public ImageSource? PosterImage
    {
        get => _posterImage;
        private set
        {
            _posterImage = value;
            PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(PosterImage)));
        }
    }

    /** The poster is inline in the message; the movie itself is fetched only when it is played. */
    internal async Task LoadPosterAsync()
    {
        if (Payload.Poster is not { Data.Length: > 0 } poster) return;
        PosterImage = await TaoImageSources.FromBase64UrlAsync(poster.Data);
    }

    private static string FormatDuration(TimeSpan duration) => duration.TotalHours >= 1
        ? $"{(int)duration.TotalHours}:{duration.Minutes:00}:{duration.Seconds:00}"
        : $"{duration.Minutes}:{duration.Seconds:00}";

    private static IReadOnlyList<TaoWaveformBar> CreateWaveform(string encodedData)
    {
        const string alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
        if (encodedData.Length == 0)
        {
            return [];
        }

        return Enumerable.Range(0, 30)
            .Select(index =>
            {
                var sampleIndex = (int)((long)index * (encodedData.Length - 1) / 29);
                var sample = alphabet.IndexOf(encodedData[sampleIndex]);
                return new TaoWaveformBar(4 + Math.Max(0, sample) * 16.0 / (alphabet.Length - 1));
            })
            .ToArray();
    }

    /** A server-held photo's bytes, fetched once its row is on screen (`MainPage.Attachment_DataContextChanged`). */
    internal async Task ShowPreviewAsync(byte[] bytes)
    {
        PreviewImage = await TaoImageSources.FromBytesAsync(bytes);
    }

    internal async Task LoadPreviewAsync()
    {
        if (Payload.Blob is not null) return; // Never turn history construction into network/media loading.
        try
        {
            using var stream = new InMemoryRandomAccessStream();
            using (var writer = new DataWriter(stream))
            {
                writer.WriteBytes(TaoCore.DecodeBase64Url(Data));
                await writer.StoreAsync();
                await writer.FlushAsync();
                writer.DetachStream();
            }
            stream.Seek(0);
            var bitmap = new BitmapImage();
            await bitmap.SetSourceAsync(stream);
            PreviewImage = bitmap;
        }
        catch (Exception)
        {
            PreviewImage = null;
        }
    }
}

public sealed record TaoWaveformBar(double Height);

public sealed class TaoBotButtonViewModel
{
    internal TaoBotButtonViewModel(string sourceMessageId, string contactId, TaoBotButton button, bool isEnabled)
    {
        SourceMessageId = sourceMessageId;
        ContactId = contactId;
        Title = button.Title;
        ChatText = button.ChatText;
        MessageText = button.MessageText;
        MiniAppInstanceId = button.MiniAppInstanceId;
        IsEnabled = isEnabled;
    }

    public string SourceMessageId { get; }
    public string ContactId { get; }
    public string Title { get; }
    public string ChatText { get; }
    public string MessageText { get; }
    public string? MiniAppInstanceId { get; }
    public bool IsEnabled { get; }
}

public sealed class TaoReactionViewModel
{
    internal TaoReactionViewModel(string contactId, string messageId, string emoji, IReadOnlyList<string> reactors, bool isMine)
    {
        ContactId = contactId;
        MessageId = messageId;
        Emoji = emoji;
        Reactors = reactors;
        Count = reactors.Count;
        IsMine = isMine;
    }

    public string ContactId { get; }
    public string MessageId { get; }
    public string Emoji { get; }
    internal IReadOnlyList<string> Reactors { get; }
    public int Count { get; }
    public bool IsMine { get; }
    public double Opacity => IsMine ? 1 : 0.75;
    public string Label => Count > 1 ? $"{Emoji} {Count}" : Emoji;
}

internal sealed record TaoMessageAction(
    string Kind,
    string ContactId,
    string MessageId,
    string? Emoji,
    string? ThreadRootMessageId = null);

internal sealed record TaoReactionPayload(
    [property: JsonPropertyName("version")] string Version,
    [property: JsonPropertyName("kind")] string Kind,
    [property: JsonPropertyName("target_client_message_id")] string TargetClientMessageId,
    [property: JsonPropertyName("emoji")] string Emoji,
    [property: JsonPropertyName("action")] string Action,
    [property: JsonPropertyName("sync_recipient_account_id")] string? SyncRecipientAccountId,
    // docs/protocol.md "The order of updates": when the user reacted, in milliseconds.
    [property: JsonPropertyName("reacted_at"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] long? ReactedAt = null);

internal sealed record TaoEditPayload(
    [property: JsonPropertyName("version")] string Version,
    [property: JsonPropertyName("kind")] string Kind,
    [property: JsonPropertyName("target_client_message_id")] string TargetClientMessageId,
    [property: JsonPropertyName("text")] string Text,
    [property: JsonPropertyName("sync_recipient_account_id")] string? SyncRecipientAccountId,
    // docs/protocol.md "The order of updates": when the user edited, in milliseconds.
    [property: JsonPropertyName("edited_at"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] long? EditedAt = null);

internal sealed record TaoReadPayload(
    [property: JsonPropertyName("version")] string Version,
    [property: JsonPropertyName("kind")] string Kind,
    [property: JsonPropertyName("client_message_ids")] IReadOnlyList<string>? ClientMessageIds);

internal sealed record TaoStreamPayload(
    [property: JsonPropertyName("version")] string Version,
    [property: JsonPropertyName("kind")] string Kind,
    [property: JsonPropertyName("target_client_message_id")] string TargetClientMessageId,
    [property: JsonPropertyName("delta")] string? Delta,
    [property: JsonPropertyName("state")] string State,
    [property: JsonPropertyName("text")] string? Text,
    [property: JsonPropertyName("sync_recipient_account_id")] string? SyncRecipientAccountId);

internal sealed record TaoMiniAppActionPayload(
    [property: JsonPropertyName("type")] string Type,
    [property: JsonPropertyName("title")] string Title,
    [property: JsonPropertyName("instance_id")] string InstanceId);

internal sealed record TaoSyncPayload(
    [property: JsonPropertyName("version")] string Version,
    [property: JsonPropertyName("kind")] string Kind,
    [property: JsonPropertyName("text")] string? Text,
    [property: JsonPropertyName("attachments")] IReadOnlyList<TaoMessageAttachmentPayload> Attachments,
    [property: JsonPropertyName("sync_recipient_account_id")] string? SyncRecipientAccountId,
    [property: JsonPropertyName("client_message_id")] string? ClientMessageId,
    [property: JsonPropertyName("sync_server_sequence")] long? SyncServerSequence,
    [property: JsonPropertyName("thread_root_id")] string? ThreadRootMessageId = null,
    [property: JsonPropertyName("button")] TaoButtonReplyPayload? ButtonReply = null,
    [property: JsonPropertyName("origin"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    JsonElement? Origin = null,
    [property: JsonPropertyName("mini_app_action"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    TaoMiniAppActionPayload? MiniAppAction = null,
    // A contact card (docs/protocol.md "Contact Cards"); read leniently through TaoContactCard.Read.
    [property: JsonPropertyName("contact"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    JsonElement? Contact = null,
    // docs/protocol.md "Link Previews": false asks for none; read through TaoLinkPreviewPayload.
    [property: JsonPropertyName("link_preview"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    JsonElement? LinkPreview = null,
    // A shared point (docs/protocol.md "Locations"); validated through TaoLocation.Read.
    [property: JsonPropertyName("location"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    JsonElement? Location = null,
    [property: JsonPropertyName("forwarded_from"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    TaoForwardedFrom? ForwardedFrom = null,
    // A quote reply (docs/protocol.md "Replies"); read leniently through TaoReplyTo.Read.
    [property: JsonPropertyName("reply_to"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    JsonElement? ReplyTo = null,
    // docs/protocol.md "The call in the chat"; read leniently through TaoCallRecord.Read.
    [property: JsonPropertyName("call"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    JsonElement? Call = null,
    // docs/protocol.md "Messages in a call"; read leniently through TaoInCall.CallId.
    [property: JsonPropertyName("in_call"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    JsonElement? InCall = null,
    // docs/protocol.md "The call summary"; read leniently through TaoCallSummary.Read.
    [property: JsonPropertyName("call_summary"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    JsonElement? CallSummary = null,
    // docs/protocol.md "Streaming": true on the empty message a stream then writes into.
    [property: JsonPropertyName("streaming"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    JsonElement? Streaming = null);
