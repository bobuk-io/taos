using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;

namespace TaoWindows;

/** The new-version notice of this PC (TaoUpdateNotice.cs): a bar over the accounts, whichever of them is shown. */
public sealed partial class MainWindow
{
    internal static TaoUpdateSource? UpdateSource { get; } = TaoUpdateSource.OfThisBuild();

    private readonly TaoUpdateCheck _updateCheck = new();
    private DispatcherQueueTimer? _updateTimer;

    /** At launch, then every six hours. */
    private void StartUpdateChecks()
    {
        if (UpdateSource is null || TaoAppVersion.Current.Build is null || IsUiCheck) return;
        _updateTimer = DispatcherQueue.CreateTimer();
        _updateTimer.IsRepeating = false;
        _updateTimer.Interval = TimeSpan.FromSeconds(10);
        _updateTimer.Tick += async (_, _) =>
        {
            var answered = !TaoClientPreferences.CheckForUpdates || await CheckForUpdateAsync() is not null;
            if (_updateTimer is not { } timer) return;
            timer.Interval = answered ? TaoUpdateCheck.Interval : TaoUpdateCheck.Retry;
            timer.Start();
        };
        _updateTimer.Start();
    }

    private void StopUpdateChecks()
    {
        _updateTimer?.Stop();
        _updateTimer = null;
    }

    /** Whether a newer build is published, which the bar then says; null when the page did not answer. */
    internal async Task<bool?> CheckForUpdateAsync()
    {
        if (UpdateSource is not { } source || await _updateCheck.LatestAsync(source) is not { } release) return null;
        var newer = release.IsNewerThan(TaoAppVersion.Current.Build);
        UpdateNotice.Message = newer ? TaoText.Get("update_notice_text", release.Version.Length == 0 ? release.Build : $"{release.Version} ({release.Build})") : "";
        UpdateNotice.IsOpen = newer; // Closed by the person it stays closed until the next check.
        return newer;
    }

    private async void UpdateOpen_Click(object sender, RoutedEventArgs args)
    {
        if (UpdateSource is not { } source) return;
        try { await Windows.System.Launcher.LaunchUriAsync(source.Page); }
        catch (Exception error) { Tell(error.Message); }
    }
}
