namespace TaoWindows;

/**
 * docs/client.md "Local data", decrypted temporary files on Windows. The video viewer plays from
 * memory and writes nothing. A voice message plays from a decrypted copy in TempState: it is deleted when its playback
 * stops (another one starts, the chat or the account changes, the page unloads). Copies handed to other apps — Open,
 * Copy — must stay readable for them: they go with the hourly sweep, at quit (MainWindow) and at the next launch.
 */
public sealed partial class MainPage
{
    /** Playback copies not yet deleted: the current one last; one still held by a player is tried again later. */
    private readonly List<string> _playbackFiles = [];

    private void TrackPlaybackFile(string path)
    {
        DeletePlaybackFiles(keep: path);
        _playbackFiles.Add(path);
    }

    private void ReleasePlaybackFile() => DeletePlaybackFiles(keep: null);

    private void DeletePlaybackFiles(string? keep)
    {
        _playbackFiles.RemoveAll(path => path != keep && TaoTemporaryFiles.TryDelete(path));
    }
}
