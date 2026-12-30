using System.Runtime.InteropServices;
using Windows.Storage;

namespace TaoWindows;

/// <summary>Keep MSIX storage unchanged; unpackaged binaries need a stable per-user store.</summary>
internal sealed class TaoAppData
{
    private static readonly SemaphoreSlim Initialization = new(1, 1);
    private static TaoAppData? _current;
    internal static TaoAppData Current => _current ?? throw new InvalidOperationException("Application data not initialized.");
    internal StorageFolder LocalFolder { get; }
    internal StorageFolder TemporaryFolder { get; }
    internal TaoAppSettings LocalSettings { get; }

    internal static bool HasPackageIdentity
    {
        get
        {
            uint length = 0;
            var result = GetCurrentPackageFullName(ref length, IntPtr.Zero);
            if (result == 15700) return false; // APPMODEL_ERROR_NO_PACKAGE
            if (result is 0 or 122) return true; // ERROR_INSUFFICIENT_BUFFER
            throw new System.ComponentModel.Win32Exception(result);
        }
    }

    private TaoAppData(StorageFolder local, StorageFolder temporary, TaoAppSettings settings)
    {
        LocalFolder = local;
        TemporaryFolder = temporary;
        LocalSettings = settings;
    }

    internal static async Task InitializeAsync()
    {
        await Initialization.WaitAsync();
        try
        {
            if (_current is not null) return;
            if (HasPackageIdentity)
            {
                var packaged = Windows.Storage.ApplicationData.Current;
                _current = new(packaged.LocalFolder, packaged.TemporaryFolder, new(packaged.LocalSettings.Values));
            }
            else
            {
                var root = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "TaoSilence");
                var local = Directory.CreateDirectory(Path.Combine(root, "LocalState")).FullName;
                var temporary = Directory.CreateDirectory(Path.Combine(root, "TempState")).FullName;
                _current = new(await StorageFolder.GetFolderFromPathAsync(local),
                    await StorageFolder.GetFolderFromPathAsync(temporary), new(Path.Combine(local, "settings.json")));
            }
        }
        finally { Initialization.Release(); }
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
    private static extern int GetCurrentPackageFullName(ref uint length, IntPtr name);
}
