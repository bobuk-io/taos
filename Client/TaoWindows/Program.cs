using System.Runtime.InteropServices;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.Windows.AppLifecycle;

namespace TaoWindows;

internal static class Program
{
    private static AppInstance? _instance;

    [STAThread]
    private static int Main(string[] args)
    {
        WinRT.ComWrappersSupport.InitializeComWrappers();
        TaoPortableRuntime.Initialize(); // Stable unpackaged AUMID before AppInstance or shell activation.
        // A portable verification process must NEVER redirect into or alter a running user's client.
        if (!args.Contains("--portable-check", StringComparer.Ordinal))
        {
            _instance = AppInstance.FindOrRegisterForKey("TaoSilence.Desktop");
            if (!_instance.IsCurrent)
            {
                var activation = AppInstance.GetCurrent().GetActivatedEventArgs();
                using var completed = new EventWaitHandle(false, EventResetMode.ManualReset);
                Exception? failure = null;
                _ = Task.Run(async () =>
                {
                    try { await _instance.RedirectActivationToAsync(activation); }
                    catch (Exception error) { failure = error; }
                    finally { completed.Set(); }
                });
                var hr = CoWaitForMultipleObjects(0, 30000, 1, [completed.SafeWaitHandle.DangerousGetHandle()], out _);
                if (hr != 0 || failure is not null) return 1; // Never launch a second writer after redirection fails.
                return 0;
            }
            _instance.Activated += (_, activationArgs) => TaoActivation.Receive(activationArgs);
            // Windows App SDK: Register comes before GetActivatedEventArgs, or a notification that started this process is lost.
            TaoDesktopNotifications.Register();
            TaoActivation.Receive(AppInstance.GetCurrent().GetActivatedEventArgs());
        }
        Application.Start(parameters =>
        {
            SynchronizationContext.SetSynchronizationContext(new DispatcherQueueSynchronizationContext(DispatcherQueue.GetForCurrentThread()));
            _ = new App();
        });
        return 0;
    }

    [DllImport("ole32.dll")]
    private static extern int CoWaitForMultipleObjects(uint flags, uint milliseconds, uint count, IntPtr[] handles, out uint index);
}
