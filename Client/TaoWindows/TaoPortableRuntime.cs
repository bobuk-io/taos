using System.Runtime.InteropServices;
using System.Text.Json;
using Microsoft.Data.Sqlite;

namespace TaoWindows;

internal static class TaoPortableRuntime
{
    internal static void Initialize()
    {
        if (!TaoAppData.HasPackageIdentity)
            Marshal.ThrowExceptionForHR(SetCurrentProcessExplicitAppUserModelID("TaoSilence.Desktop"));
        var browser = Path.Combine(AppContext.BaseDirectory, "WebView2Runtime");
        if (File.Exists(Path.Combine(browser, "msedgewebview2.exe")))
            Environment.SetEnvironmentVariable("WEBVIEW2_BROWSER_EXECUTABLE_FOLDER", browser);
        // Never put browser state next to the executable (e.g. a read-only USB/program folder).
        Environment.SetEnvironmentVariable("WEBVIEW2_USER_DATA_FOLDER", Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "TaoSilence", "WebView2"));
    }

    /// <summary>The bundled browser's version, else that of the WebView2 Runtime installed in Windows; null when there is none.</summary>
    internal static string? BrowserVersion()
    {
        try { return Microsoft.Web.WebView2.Core.CoreWebView2Environment.GetAvailableBrowserVersionString() is { Length: > 0 } version ? version : null; }
        catch (Exception) { return null; }
    }

    /// <summary>No window, network, identity lookup or persistent settings changes.</summary>
    internal static async Task<bool> RunCheckIfRequestedAsync()
    {
        var args = Environment.GetCommandLineArgs();
        var flag = Array.IndexOf(args, "--portable-check");
        if (flag < 0) return false;
        if (flag + 1 >= args.Length) Environment.Exit(2);
        var report = new Dictionary<string, object?>();
        var success = false;
        try
        {
            if (TaoCoreNative.AbiVersion() != 1) throw new InvalidOperationException("Rust ABI mismatch");
            using (var database = new SqliteConnection("Data Source=:memory:"))
            {
                database.Open();
                using var command = database.CreateCommand();
                command.CommandText = "SELECT sqlite_version()";
                report["sqlite"] = command.ExecuteScalar();
            }
            await TaoAppData.InitializeAsync();
            var storage = TaoAppData.Current;
            report["has_package_identity"] = TaoAppData.HasPackageIdentity;
            report["local_data"] = storage.LocalFolder.Path;
            var probe = Path.Combine(storage.TemporaryFolder.Path, $"portable-check-{Guid.NewGuid():N}.txt");
            try
            {
                File.WriteAllText(probe, "TaoS portable check");
                if (File.ReadAllText(probe) != "TaoS portable check") throw new IOException("Temporary storage roundtrip failed");
            }
            finally { File.Delete(probe); }
            // Check settings API activation without touching actual account/profile keys.
            var key = $"portable-check-{Guid.NewGuid():N}";
            try
            {
                storage.LocalSettings.Values[key] = "ok";
                if (storage.LocalSettings.Values[key] as string != "ok") throw new IOException("Settings roundtrip failed");
            }
            finally { storage.LocalSettings.Values.Remove(key); }
            var vault = new Windows.Security.Credentials.PasswordVault();
            var credential = new Windows.Security.Credentials.PasswordCredential("TaoS.PortableCheck." + Guid.NewGuid().ToString("N"), "probe", "temporary-probe");
            vault.Add(credential);
            try
            {
                var copy = vault.Retrieve(credential.Resource, credential.UserName);
                copy.RetrievePassword();
                if (copy.Password != "temporary-probe") throw new IOException("Credential Vault roundtrip failed");
            }
            finally { vault.Remove(credential); }
            report["credential_vault"] = true;
            var executable = Environment.ProcessPath!;
            report["exe_icon_groups"] = ExtractIconEx(executable, -1, IntPtr.Zero, IntPtr.Zero, 0);
            if ((uint)report["exe_icon_groups"]! == 0) throw new IOException("Executable icon missing");
            if (!File.Exists(Path.Combine(AppContext.BaseDirectory, "Assets", "AppIcon.ico"))) throw new IOException("Window icon missing");
            foreach (var resource in new[] { "TaoWindows.pri", "App.xbf", "MainWindow.xbf", "MainPage.xbf", "Microsoft.WindowsAppRuntime.Insights.Resource.dll" })
                if (!File.Exists(Path.Combine(AppContext.BaseDirectory, resource))) throw new IOException($"Windows UI/runtime resource missing: {resource}");
            // A build may go without the browser and use the one in Windows, which this PC need not have (publish-portable.ps1).
            var bundled = File.Exists(Path.Combine(AppContext.BaseDirectory, "WebView2Runtime", "msedgewebview2.exe"));
            report["webview2_bundled"] = bundled;
            report["webview2"] = BrowserVersion();
            if (bundled && report["webview2"] is null) throw new IOException("The bundled WebView2 does not answer");
            // Without the file this build has no calls; a file that is there has to load. Nothing of it is started.
            var liveKit = File.Exists(Path.Combine(AppContext.BaseDirectory, "livekit_ffi.dll"));
            if (liveKit && !TaoLiveKitNative.Probe()) throw new DllNotFoundException("livekit_ffi.dll does not load");
            report["livekit_ffi"] = liveKit;
            report["rust_abi"] = 1;
            report["runtime"] = RuntimeInformation.FrameworkDescription;
            report["base_directory"] = AppContext.BaseDirectory;
            success = true;
        }
        catch (Exception exception) { report["error"] = exception.ToString(); }
        report["passed"] = success;
        File.WriteAllText(Path.GetFullPath(args[flag + 1]), JsonSerializer.Serialize(report, new JsonSerializerOptions { WriteIndented = true }));
        Environment.Exit(success ? 0 : 1);
        return true;
    }

    [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
    private static extern int SetCurrentProcessExplicitAppUserModelID(string appId);

    [DllImport("shell32.dll", CharSet = CharSet.Unicode, EntryPoint = "ExtractIconExW")]
    private static extern uint ExtractIconEx(string path, int index, IntPtr large, IntPtr small, uint count);
}
