using Microsoft.UI.Xaml;

namespace TaoWindows;

public partial class App : Application
{
    private Window? _window;
    internal static Window? MainWindowInstance { get; private set; }
    internal static string? PlatformRegistrationError { get; private set; }

    public App()
    {
        TaoPortableRuntime.Initialize();
        UnhandledException += (_, args) =>
        {
            try
            {
                var directory = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "TaoSilence", "LocalState");
                Directory.CreateDirectory(directory);
                File.AppendAllText(Path.Combine(directory, "crash.log"), $"{DateTimeOffset.UtcNow:o} {args.Message}\n{args.Exception}\n");
            }
            catch (Exception) { }
        };
        InitializeComponent();
    }

    protected override async void OnLaunched(Microsoft.UI.Xaml.LaunchActivatedEventArgs args)
    {
        if (await TaoPortableRuntime.RunCheckIfRequestedAsync()) return;
        await TaoAppData.InitializeAsync();
        TaoDesktopNotifications.Register(force: true); // Done in Main already, unless it failed there.
        if (!MainWindow.IsUiCheck)
        {
            try { TaoActivation.RegisterProtocol(); TaoStartup.Configure(); }
            catch (Exception error) { PlatformRegistrationError = error.Message; }
        }
        TaoLiveKitMedia.Start(); // Before the accounts open: they look whether there is a media layer.
        _window = new MainWindow();
        MainWindowInstance = _window;
        _window.Activate();
    }
}
