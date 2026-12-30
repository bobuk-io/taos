using System.Runtime.InteropServices;
using Microsoft.Windows.AppLifecycle;
using Microsoft.Windows.AppNotifications;

namespace TaoWindows;

internal static class TaoActivation
{
    private static readonly Queue<string?> Pending = new();
    internal static event Action? Ready;
    internal static bool StartInBackground => Environment.GetCommandLineArgs().Contains("--background", StringComparer.Ordinal)
        || TaoDesktopNotifications.StaysInTray;

    internal static void RegisterProtocol()
    {
        if (TaoClientPreferences.HandleLinks)
            ActivationRegistrationManager.RegisterForProtocolActivation("taos", Path.Combine(AppContext.BaseDirectory, "Assets", "AppIcon.ico"), "Tao Silence", "");
        else ActivationRegistrationManager.UnregisterForProtocolActivation("taos", "");
    }

    internal static void Receive(AppActivationArguments activation)
    {
        if (activation.Data is AppNotificationActivatedEventArgs toast)
        {
            TaoDesktopNotifications.Receive(toast);
            return;
        }
        var link = (activation.Data as Windows.ApplicationModel.Activation.IProtocolActivatedEventArgs)?.Uri.AbsoluteUri;
        if (link is null && activation.Data is Windows.ApplicationModel.Activation.ILaunchActivatedEventArgs launch)
        {
            // Windows started the client for a notification and says what was pressed through NotificationInvoked.
            if (TaoDesktopNotifications.StartedByNotification) return;
            var args = SplitCommandLine(launch.Arguments);
            link = args.FirstOrDefault(arg => arg.StartsWith("taos:", StringComparison.OrdinalIgnoreCase));
            if (link is null && args.Contains("--background", StringComparer.Ordinal)) return;
        }
        if (link?.Length > 8192) return;
        lock (Pending)
        {
            if (Pending.Count >= 16) return;
            Pending.Enqueue(link);
        }
        Ready?.Invoke();
    }

    internal static bool TryTake(out string? link)
    {
        lock (Pending) return Pending.TryDequeue(out link);
    }

    private static string[] SplitCommandLine(string command)
    {
        if (string.IsNullOrWhiteSpace(command)) return [];
        var pointer = CommandLineToArgvW(command, out var count);
        if (pointer == IntPtr.Zero) return [];
        try { return Enumerable.Range(0, count).Select(index => Marshal.PtrToStringUni(Marshal.ReadIntPtr(pointer, index * IntPtr.Size)) ?? "").ToArray(); }
        finally { LocalFree(pointer); }
    }

    [DllImport("shell32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr CommandLineToArgvW(string command, out int count);
    [DllImport("kernel32.dll")]
    private static extern IntPtr LocalFree(IntPtr pointer);
}
