using Windows.Media.Core;
using Windows.Media.Playback;
using Windows.Storage;

namespace TaoWindows;

/** The caller hears the other side ring on the speaker chosen for calls, not on Windows' own. */
internal static class TaoRingback
{
    private static MediaPlayer? _player;

    internal static async void Start()
    {
        if (_player is not null) return;
        var player = new MediaPlayer { IsLoopingEnabled = true };
        _player = player;
        try
        {
            player.CommandManager.IsEnabled = false; // No "now playing" of Windows for it.
            var file = await StorageFile.GetFileFromPathAsync(Path.Combine(AppContext.BaseDirectory, "Assets", "tao-ringback.wav"));
            await UseSpeakerAsync(player);
            if (!ReferenceEquals(player, _player)) return; // Answered or hung up meanwhile.
            player.Source = MediaSource.CreateFromStorageFile(file);
            player.Play();
        }
        catch (Exception) { /* A call without its ringback is still a call. */ }
    }

    /** Another speaker was chosen while it rings. */
    internal static async void SpeakerChanged()
    {
        try { if (_player is { } player) await UseSpeakerAsync(player); }
        catch (Exception) { }
    }

    internal static void Stop()
    {
        var player = _player;
        _player = null;
        player?.Dispose();
    }

    private static async Task UseSpeakerAsync(MediaPlayer player)
    {
        try { await TaoAudioDevices.ApplySpeakerAsync(player); }
        catch (InvalidOperationException) { player.AudioDevice = null; } // Unplugged: Windows' own.
    }
}
