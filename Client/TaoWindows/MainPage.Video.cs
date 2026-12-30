using System.Numerics;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Hosting;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Windows.Media.Core;
using Windows.Media.Playback;
using Windows.Storage;
using Windows.Storage.Streams;

namespace TaoWindows;

/** Video messages and video avatars (docs/protocol.md "Video attachments", "Video avatars"). */
public sealed partial class MainPage
{
    private TaoAvatarVideoCache? _avatarVideos;
    private TaoMessageAttachmentViewModel? _videoViewerAttachment;
    private IRandomAccessStream? _videoViewerStream;

    private TaoAvatarVideoCache AvatarVideos
    {
        get
        {
            EnsureServerClient();
            return _avatarVideos ??= new TaoAvatarVideoCache(Path.Combine(_space.Folder, "avatar-videos"),
                _identityStore.ServerUrl, _publicIdentity!.AccountId,
                (accountId, video, cancellationToken) => _server!.GetAvatarVideoAsync(accountId, video, cancellationToken));
        }
    }

    private async Task<TaoMessageAttachmentPayload> PrepareVideoAttachmentAsync(StorageFile file)
    {
        ConnectionStatus.Text = TaoText.Get("video_preparing", file.Name);
        try
        {
            var video = await TaoVideoFiles.PrepareAttachmentAsync(file, await TemporaryFolderAsync(),
                new Progress<double>(percent => ConnectionStatus.Text = TaoText.Get("video_converting", file.Name, percent)));
            ConnectionStatus.Text = TaoText.Get("video_ready", file.Name);
            return video;
        }
        catch (Exception exception)
        {
            // A video Windows cannot read or convert still goes, as a file the other side can open, whatever its size.
            var bytes = await TaoMediaImages.ReadAllAsync(file);
            var data = await Task.Run(() => TaoCore.EncodeBase64Url(bytes));
            ConnectionStatus.Text = TaoText.Get("video_as_file", file.Name, exception.Message);
            return new TaoMessageAttachmentPayload("file", file.Name,
                string.IsNullOrWhiteSpace(file.ContentType) ? "application/octet-stream" : file.ContentType, data);
        }
    }

    private async void PlayVideo_Click(object sender, RoutedEventArgs eventArgs)
    {
        if (sender is not FrameworkElement { DataContext: TaoMessageAttachmentViewModel attachment } || !attachment.IsReady)
        {
            return;
        }

        await PlayVideoAsync(attachment);
    }

    private async Task PlayVideoAsync(TaoMessageAttachmentViewModel attachment)
    {
        try
        {
            var identity = _identity;
            var bytes = await FetchAttachmentBytesAsync(attachment);
            InMemoryRandomAccessStream stream;
            try { stream = await TaoMediaImages.ToStreamAsync(bytes); }
            finally { Array.Clear(bytes); }
            if (!ReferenceEquals(identity, _identity)) { stream.Dispose(); return; }

            StopActiveAudio();
            CloseVideoViewer();
            _videoViewerStream = stream;
            _videoViewerAttachment = attachment;
            VideoViewerTitle.Text = attachment.Label;
            var mimeType = attachment.MimeType.StartsWith("video/", StringComparison.OrdinalIgnoreCase) ? attachment.MimeType : "video/mp4";
            var player = await PrepareAudioOutputAsync(VideoViewerPlayer);
            if (!ReferenceEquals(identity, _identity) || !ReferenceEquals(_videoViewerAttachment, attachment)) return;
            player.Source = MediaSource.CreateFromStream(stream, mimeType);
            player.Play();
            VideoViewerOverlay.Visibility = Visibility.Visible;
            VideoViewerCloseButton.Focus(FocusState.Programmatic);
        }
        catch (Exception exception)
        {
            ConnectionStatus.Text = TaoText.Get("video_failed", exception.Message);
        }
    }

    private void VideoViewerClose_Click(object sender, RoutedEventArgs eventArgs) => CloseVideoViewer();

    private async void VideoViewerOpenExternally_Click(object sender, RoutedEventArgs eventArgs)
    {
        if (_videoViewerAttachment is not { } attachment)
        {
            return;
        }
        CloseVideoViewer();
        await GuardAsync(() => OpenAttachmentExternallyAsync(attachment));
    }

    private void CloseVideoViewer()
    {
        StopMediaElement(VideoViewerPlayer);
        VideoViewerOverlay.Visibility = Visibility.Collapsed;
        _videoViewerStream?.Dispose();
        _videoViewerStream = null;
        _videoViewerAttachment = null;
    }

    /** Roster and account avatars at display scale; the digest of the roster picture spares decoding it twice. */
    private async Task ApplyRosterAvatarsAsync(IReadOnlyList<(string AccountId, AccountAvatar? Avatar, TaoAvatarVideo? Video)> profiles)
    {
        var store = _localStore;
        var sources = await store.GetContactAvatarSourcesAsync();
        var avatars = new List<TaoRosterAvatar>();
        foreach (var (accountId, avatar, video) in profiles)
        {
            if (accountId == _publicIdentity?.AccountId)
            {
                continue;
            }
            var source = avatar is { Data.Length: > 0 } ? TaoRosterAvatar.SourceOf(avatar) : null;
            if (source is not null && sources.GetValueOrDefault(accountId) == source)
            {
                avatars.Add(new TaoRosterAvatar(accountId, null, source, video, KeepImage: true));
                continue;
            }
            TaoMessageAttachmentPayload? image = null;
            if (avatar is { Data.Length: > 0 })
            {
                try { image = await TaoMediaImages.ContactAvatarAsync(avatar); }
                catch (Exception) { /* An undecodable picture shows initials and is not decoded again until it changes. */ }
            }
            avatars.Add(new TaoRosterAvatar(accountId, image, source, video));
        }
        await store.SaveRosterAvatarsAsync(avatars);
    }

    private static async Task<TaoMessageAttachmentPayload> ContactAvatarAsync(TaoMessageAttachmentPayload avatar)
    {
        try { return await TaoMediaImages.ContactAvatarAsync(new AccountAvatar("image", avatar.Filename, avatar.MimeType, avatar.Data)); }
        catch (Exception) { return avatar; }
    }

    private void PruneAvatarVideos()
    {
        try { AvatarVideos.Prune(_contacts.Select(contact => contact.AvatarVideo).Append(AccountProfileState.Current.AvatarVideo)); }
        catch (IOException) { /* Pruned with the next sync. */ }
    }

    private Func<Task<MediaSource>> CachedAvatarVideo(string accountId, TaoAvatarVideo video)
    {
        var cache = AvatarVideos;
        return async () => MediaSource.CreateFromStorageFile(await StorageFile.GetFileFromPathAsync(await cache.GetAsync(accountId, video)));
    }

    /**
     * A large avatar: the still at once, then the video muted and looped (unless animations are off).
     * A circle unless <paramref name="cornerRadius"/> is given; <paramref name="empty"/> fills it when there is no picture.
     */
    private static FrameworkElement CreateLargeAvatar(ImageSource? still, string initials, Func<Task<MediaSource>>? video,
        TaoAvatarPlayers players, double size = 120, double? cornerRadius = null, Brush? empty = null)
    {
        var radius = cornerRadius ?? size / 2;
        var host = new Grid { Width = size, Height = size, HorizontalAlignment = HorizontalAlignment.Center };
        var initialsText = new TextBlock
        {
            Text = string.IsNullOrWhiteSpace(initials) ? "T" : initials,
            FontSize = size / 3,
            FontWeight = FontWeights.SemiBold,
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center
        };
        if (empty is not null) initialsText.Foreground = new SolidColorBrush(Microsoft.UI.Colors.White);
        host.Children.Add(new Border
        {
            CornerRadius = new CornerRadius(radius),
            Background = still is null
                ? empty ?? (Brush)Application.Current.Resources["ControlFillColorSecondaryBrush"]
                : new ImageBrush { ImageSource = still, Stretch = Stretch.UniformToFill },
            Child = still is null ? initialsText : null
        });
        if (video is not null && new Windows.UI.ViewManagement.UISettings().AnimationsEnabled)
        {
            _ = PlayAvatarVideoAsync(host, video, players, players.Generation, size, radius);
        }
        return host;
    }

    /** Contact info's hero: a rounded square as wide as the dialog allows, at most 420 px. */
    private FrameworkElement CreateContactHeroAvatar(TaoContactViewModel contact, TaoAvatarPlayers players)
    {
        const double side = 420;
        var avatar = CreateLargeAvatar(contact.AvatarImage, contact.Initials,
            contact.AvatarVideo is { } video ? CachedAvatarVideo(contact.AccountId, video) : null,
            players, side, cornerRadius: 20, empty: InitialsGradient(contact.AccountId));
        return new Viewbox { Child = avatar, MaxWidth = side, Stretch = Stretch.Uniform, StretchDirection = StretchDirection.DownOnly };
    }

    private static Brush InitialsGradient(string seed)
    {
        static Windows.UI.Color Color(uint argb) =>
            Windows.UI.Color.FromArgb((byte)(argb >> 24), (byte)(argb >> 16), (byte)(argb >> 8), (byte)argb);
        var (start, end) = TaoAvatarPalette.Gradients[TaoAvatarPalette.Index(seed)];
        return new LinearGradientBrush
        {
            StartPoint = new Windows.Foundation.Point(0, 0),
            EndPoint = new Windows.Foundation.Point(1, 1),
            GradientStops = new GradientStopCollection
            {
                new GradientStop { Color = Color(start), Offset = 0 },
                new GradientStop { Color = Color(end), Offset = 1 }
            }
        };
    }

    private static async Task PlayAvatarVideoAsync(Grid host, Func<Task<MediaSource>> video, TaoAvatarPlayers players, int generation,
        double size, double radius)
    {
        try
        {
            var player = new MediaPlayer { IsMuted = true, IsLoopingEnabled = true, AutoPlay = true, Source = await video() };
            if (!players.Add(player, generation))
            {
                return;
            }
            host.Children.Add(CreateAvatarVideoElement(player, size, radius));
        }
        catch (Exception) { /* The still stays where the video cannot be fetched or played. */ }
    }

    /** The video over the still, clipped to the avatar's shape (a Border's corners do not clip a video). */
    private static MediaPlayerElement CreateAvatarVideoElement(MediaPlayer player, double size, double radius)
    {
        var element = new MediaPlayerElement { Width = size, Height = size, Stretch = Stretch.UniformToFill, IsHitTestVisible = false };
        element.SetMediaPlayer(player);
        var visual = ElementCompositionPreview.GetElementVisual(element);
        var shape = visual.Compositor.CreateRoundedRectangleGeometry();
        shape.Size = new Vector2((float)size);
        shape.CornerRadius = new Vector2((float)radius);
        visual.Clip = visual.Compositor.CreateGeometricClip(shape);
        return element;
    }

    // A chat-list avatar with a video plays it once, muted, when clicked (the row itself is not opened).
    private readonly TaoAvatarTapState _rosterAvatarTap = new();
    private (Button Button, Grid Host, MediaPlayer Player, MediaPlayerElement Element, TaoContactViewModel Contact)? _rosterAvatarPlayback;
    private ScrollViewer? _contactsScrollViewer;

    private async void RosterAvatar_Click(object sender, RoutedEventArgs eventArgs)
    {
        if (sender is not Button { DataContext: TaoContactViewModel { AvatarVideo: { } video } contact, Content: Grid host } button)
        {
            return;
        }

        StopRosterAvatarPlayer();
        if (_rosterAvatarTap.Toggle(contact.AccountId) is not { } generation)
        {
            return; // A second click stops it.
        }
        try
        {
            var path = await AvatarVideos.GetAsync(contact.AccountId, video);
            if (!_rosterAvatarTap.IsCurrent(contact.AccountId, generation) || !ReferenceEquals(button.DataContext, contact))
            {
                return;
            }
            var player = new MediaPlayer
            {
                IsMuted = true,
                AutoPlay = true,
                Source = MediaSource.CreateFromStorageFile(await StorageFile.GetFileFromPathAsync(path))
            };
            if (!_rosterAvatarTap.IsCurrent(contact.AccountId, generation))
            {
                player.Dispose();
                return;
            }
            void Finished(MediaPlayer _, object __) => DispatcherQueue.TryEnqueue(() =>
            {
                if (_rosterAvatarTap.IsCurrent(contact.AccountId, generation)) StopRosterAvatar();
            });
            player.MediaEnded += Finished;
            player.MediaFailed += (_, _) => Finished(player, player);
            var size = button.ActualWidth > 0 ? button.ActualWidth : 36;
            var element = CreateAvatarVideoElement(player, size, size / 2);
            host.Children.Add(element);
            _rosterAvatarPlayback = (button, host, player, element, contact);
        }
        catch (Exception exception)
        {
            if (_rosterAvatarTap.IsCurrent(contact.AccountId, generation)) _rosterAvatarTap.Stop();
            ConnectionStatus.Text = TaoText.Get("avatar_video_failed", exception.Message);
        }
    }

    private void StopRosterAvatar()
    {
        _rosterAvatarTap.Stop();
        StopRosterAvatarPlayer();
    }

    private void StopRosterAvatarPlayer()
    {
        if (_rosterAvatarPlayback is not { } playback)
        {
            return;
        }
        _rosterAvatarPlayback = null;
        playback.Host.Children.Remove(playback.Element);
        playback.Player.Dispose();
    }

    // A recycled or unloaded row, or one scrolled out of the list, stops its avatar.
    private void RosterAvatar_DataContextChanged(FrameworkElement sender, DataContextChangedEventArgs eventArgs)
    {
        if (_rosterAvatarPlayback is { } playback && ReferenceEquals(playback.Button, sender) && !ReferenceEquals(eventArgs.NewValue, playback.Contact))
        {
            StopRosterAvatar();
        }
    }

    private void RosterAvatar_Unloaded(object sender, RoutedEventArgs eventArgs)
    {
        if (_rosterAvatarPlayback is { } playback && ReferenceEquals(playback.Button, sender))
        {
            StopRosterAvatar();
        }
    }

    private void ContactsList_Loaded(object sender, RoutedEventArgs eventArgs)
    {
        var scrollViewer = FindVisualChild<ScrollViewer>(ContactsList);
        if (ReferenceEquals(_contactsScrollViewer, scrollViewer))
        {
            return;
        }
        if (_contactsScrollViewer is not null)
        {
            _contactsScrollViewer.ViewChanged -= ContactsScrollViewer_ViewChanged;
        }
        _contactsScrollViewer = scrollViewer;
        if (_contactsScrollViewer is not null)
        {
            _contactsScrollViewer.ViewChanged += ContactsScrollViewer_ViewChanged;
        }
    }

    private void ContactsScrollViewer_ViewChanged(object? sender, ScrollViewerViewChangedEventArgs eventArgs)
    {
        if (_rosterAvatarPlayback is not { } playback)
        {
            return;
        }
        try
        {
            var bounds = playback.Button.TransformToVisual(ContactsList)
                .TransformBounds(new Windows.Foundation.Rect(0, 0, playback.Button.ActualWidth, playback.Button.ActualHeight));
            if (bounds.Bottom > 0 && bounds.Top < ContactsList.ActualHeight)
            {
                return;
            }
        }
        catch (ArgumentException) { /* No longer in the list's tree. */ }
        StopRosterAvatar();
    }
}

/** The muted avatar loops of one dialog. Stop ends the current ones, also those still loading. */
internal sealed class TaoAvatarPlayers : IDisposable
{
    private readonly List<MediaPlayer> _players = [];
    private bool _disposed;
    internal int Generation { get; private set; }

    internal bool Add(MediaPlayer player, int generation)
    {
        if (_disposed || generation != Generation)
        {
            player.Dispose();
            return false;
        }
        _players.Add(player);
        return true;
    }

    internal void Stop()
    {
        Generation++;
        foreach (var player in _players) player.Dispose();
        _players.Clear();
    }

    public void Dispose()
    {
        Stop();
        _disposed = true;
    }
}

internal sealed record TaoPickedAvatar(TaoMessageAttachmentPayload Still, byte[]? Video);

internal static class TaoImageSources
{
    internal static async Task<ImageSource?> FromBase64UrlAsync(string data)
    {
        try
        {
            using var stream = await TaoMediaImages.ToStreamAsync(TaoCore.DecodeBase64Url(data));
            var bitmap = new BitmapImage();
            await bitmap.SetSourceAsync(stream);
            return bitmap;
        }
        catch (Exception)
        {
            return null;
        }
    }

    internal static async Task<ImageSource?> FromBytesAsync(byte[] bytes)
    {
        try
        {
            using var stream = await TaoMediaImages.ToStreamAsync(bytes);
            var bitmap = new BitmapImage();
            await bitmap.SetSourceAsync(stream);
            return bitmap;
        }
        catch (Exception)
        {
            return null;
        }
    }

    internal static async Task<MediaSource> VideoFromBytesAsync(byte[] bytes) =>
        MediaSource.CreateFromStream(await TaoMediaImages.ToStreamAsync(bytes), "video/mp4");
}
