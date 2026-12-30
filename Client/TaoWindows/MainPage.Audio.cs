using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Windows.Media.Playback;

namespace TaoWindows;

public sealed partial class MainPage
{
    private int _audioPlayGeneration;

    private static void StopMediaElement(MediaPlayerElement element)
    {
        if (element.MediaPlayer is { } player) { player.Pause(); player.Source = null; }
        else element.Source = null;
    }

    private void StopActiveAudio()
    {
        _audioPlayGeneration++;
        if (_activeAudioPlayer is not { } element) { ReleasePlaybackFile(); return; }
        StopMediaElement(element);
        element.Visibility = Visibility.Collapsed;
        _activeAudioPlayer = null;
        ReleasePlaybackFile();
    }

    private static async Task<MediaPlayer> PrepareAudioOutputAsync(MediaPlayerElement element)
    {
        var player = element.MediaPlayer;
        if (player is null) { player = new MediaPlayer(); element.SetMediaPlayer(player); }
        player.AutoPlay = false;
        player.Pause();
        player.Source = null;
        await TaoAudioDevices.ApplySpeakerAsync(player); // Never briefly play through the wrong speaker.
        return player;
    }
}
