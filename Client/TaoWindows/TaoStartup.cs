using Microsoft.Win32;

namespace TaoWindows;

internal static class TaoStartup
{
    internal static void Configure()
    {
        using var key = Registry.CurrentUser.CreateSubKey(@"Software\Microsoft\Windows\CurrentVersion\Run");
        if (TaoClientPreferences.StartWithWindows)
            key.SetValue("TaoSilence", $"\"{Environment.ProcessPath}\" --background");
        else key.DeleteValue("TaoSilence", throwOnMissingValue: false);
    }
}
