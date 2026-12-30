namespace TaoWindows;

internal static class TaoClientPreferences
{
    private static TaoAppSettings Store => TaoAppData.Current.LocalSettings;
    internal static string Theme { get => Store.Values["appearance"] as string ?? "System"; set => Store.Values["appearance"] = value; }
    internal static string ColourTheme { get => Store.Values["colour-theme"] as string ?? TaoThemeCatalog.HouseId; set => Store.Values["colour-theme"] = value; }
    internal static string DarkVariantsJson { get => Store.Values["colour-theme-dark-variants"] as string ?? ""; set => Store.Values["colour-theme-dark-variants"] = value; }
    /** TaoCustomColours.ToJson; empty until they are first turned on. */
    internal static string CustomColoursJson { get => Store.Values["custom-colours"] as string ?? ""; set => Store.Values["custom-colours"] = value; }
    internal static string? GetDarkVariant(string themeId) =>
        TaoThemePreferences.ParseDarkVariants(DarkVariantsJson).TryGetValue(themeId, out var variantId) ? variantId : null;
    internal static void SetDarkVariant(string themeId, string variantId)
    {
        var variants = TaoThemePreferences.ParseDarkVariants(DarkVariantsJson);
        variants[themeId] = variantId;
        DarkVariantsJson = TaoThemePreferences.SerializeDarkVariants(variants);
    }
    internal static bool Sound { get => Store.Values["notification-sound"] is not false; set => Store.Values["notification-sound"] = value; }
    internal static bool Notifications { get => Store.Values["desktop-notifications"] is not false; set => Store.Values["desktop-notifications"] = value; }
    internal static string Microphone { get => Store.Values["audio-microphone"] as string ?? ""; set => Store.Values["audio-microphone"] = value; }
    /** The camera of video calls; empty is Windows' first one. */
    internal static string Camera { get => Store.Values["video-camera"] as string ?? ""; set => Store.Values["video-camera"] = value; }
    internal static string Speaker { get => Store.Values["audio-speaker"] as string ?? ""; set => Store.Values["audio-speaker"] = value; }
    internal static bool HandleLinks { get => Store.Values["handle-taos-links"] is not false; set => Store.Values["handle-taos-links"] = value; }
    internal static bool CheckForUpdates { get => Store.Values["check-for-updates"] is not false; set => Store.Values["check-for-updates"] = value; }
    internal static bool KeepInTray { get => Store.Values["keep-in-tray"] is not false; set => Store.Values["keep-in-tray"] = value; }
    internal static bool StartWithWindows { get => Store.Values["start-with-windows"] is true; set => Store.Values["start-with-windows"] = value; }
    internal static string? WindowPlacement { get => Store.Values["window-placement"] as string; set => Store.Values["window-placement"] = value; }
    internal static bool AutoDownload { get => Store.Values["auto-download-media"] is not false; set => Store.Values["auto-download-media"] = value; }
    internal static string QuickReply { get => Store.Values["quick-reply"] as string ?? "auto"; set => Store.Values["quick-reply"] = value; }
}
