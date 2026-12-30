using TaoWindows;

/// <summary>
/// docs/client-ui.md §2.10: the embedded docs/themes.json catalogue, colour arithmetic matching
/// the Apple and Android clients, readability of every variant, and dark-variant persistence.
/// </summary>
internal static class TaoThemeTests
{
    internal static void Run()
    {
        var catalog = TaoThemeCatalog.Bundled;
        Assert(catalog.DefaultId == "taos", $"Expected default 'taos', got '{catalog.DefaultId}'.");
        var expectedIds = new[]
        {
            "taos", "wuxing", "xuanmo", "qingci", "qinglu", "bauhaus",
            "catppuccin", "dracula", "nord", "gruvbox", "solarized", "tokyo-night", "rose-pine",
            "one", "github", "everforest", "kanagawa", "ayu", "monokai", "night-owl"
        };
        Assert(catalog.Themes.Select(theme => theme.Id).SequenceEqual(expectedIds),
            $"Unexpected theme list: {string.Join(", ", catalog.Themes.Select(theme => theme.Id))}");
        Assert(catalog.Themes[0].House && catalog.Themes[0].Light.Count == 0 && catalog.Themes[0].Dark.Count == 0,
            "House theme must be first with empty variant lists.");
        Assert(catalog.Find("no-such-theme").Id == "taos" && catalog.Find(null).Id == "taos",
            "Unknown or null theme id must fall back to 'taos'.");

        // A theme may give the incoming bubble and the unread badge colours of their own.
        var bauhausLight = TaoThemeTokens.Resolve(catalog, "bauhaus", dark: false);
        Assert(bauhausLight is { MessageFill: 0xFFFFD500u, IncomingBubble: 0xFFFFFFFFu, BadgeFill: 0xFFE2001Au, OnBadge: 0xFFFFFFFFu },
            "Bauhaus colours the incoming bubble yellow and the badge red.");
        Assert(TaoThemeTokens.Resolve(catalog, "bauhaus", dark: true).MessageFill == 0xFF0048BAu, "Bauhaus's dark incoming bubble is blue.");
        var plain = TaoThemeTokens.Resolve(catalog, "nord", dark: false);
        Assert(plain.MessageFill == plain.IncomingBubble && plain.BadgeFill == plain.AccentFill, "Other themes keep the card and the accent.");

        var catppuccin = catalog.Find("catppuccin");
        Assert(catppuccin.Variant(dark: false, "frappe")?.Id == "latte", "Light mode must pick Latte.");
        Assert(catppuccin.Variant(dark: true, "frappe")?.Id == "frappe", "Chosen dark variant must be respected.");
        Assert(catppuccin.Variant(dark: true, null)?.Id == "mocha", "Missing dark variant must pick first.");
        Assert(catppuccin.Variant(dark: true, "gone")?.Id == "mocha", "Unknown dark variant must pick first.");
        Assert(catalog.Find("taos").Variant(dark: true) is null, "House theme has no variants.");

        // WCAG contrast & mixing parity with web/Apple/Android.
        Assert(Math.Abs(TaoRgb.Contrast(TaoRgb.White, TaoRgb.Black) - 21.0) < 1e-6, "Black/white contrast must be 21.");
        Assert(TaoRgb.Mix(TaoRgb.Black, TaoRgb.White, 0.5) == new TaoRgb(128, 128, 128), "Halfway grey mix mismatch.");

        var latte = TaoThemeTokens.FromPalette(catppuccin.Variant(dark: false)!.Palette, dark: false);
        Assert(latte.AccentText == 0xFF8839EFu && latte.OnAccent == 0xFFFFFFFFu && latte.SoftAccent == 0xFFE1D7F4u,
            "Catppuccin Latte derivation drifted from web/Apple/Android.");
        var mocha = TaoThemeTokens.FromPalette(catppuccin.Variant(dark: true, "mocha")!.Palette, dark: true);
        Assert(mocha.AccentText == 0xFFCBA6F7u && mocha.OnAccent == 0xFF000000u && mocha.SoftAccent == 0xFF36314Au,
            "Catppuccin Mocha derivation drifted from web/Apple/Android.");

        // Every Daoist and popular variant satisfies §2.10 readability rules.
        foreach (var theme in catalog.Themes.Where(entry => !entry.House))
        {
            Assert(theme.Light.Count > 0 && theme.Dark.Count > 0, $"Theme {theme.Id} must have light and dark variants.");
            foreach (var (variant, dark) in theme.Light.Select(v => (v, false)).Concat(theme.Dark.Select(v => (v, true))))
            {
                var p = variant.Palette;
                var t = TaoThemeTokens.FromPalette(p, dark);
                var accentText = FromArgb(t.AccentText);
                var secondary = FromArgb(t.IncomingSecondary);
                var danger = FromArgb(t.Danger);
                var success = FromArgb(t.Success);
                var warning = FromArgb(t.Warning);
                Assert(TaoRgb.Contrast(accentText, p.Bg) >= 3.0, $"{theme.Id}/{variant.Id} accentText contrast < 3.");
                Assert(TaoRgb.Contrast(secondary, p.Bg) >= 4.5, $"{theme.Id}/{variant.Id} secondary contrast < 4.5.");
                Assert(TaoRgb.Contrast(danger, p.Bg) >= 3.5, $"{theme.Id}/{variant.Id} danger contrast < 3.5.");
                Assert(TaoRgb.Contrast(success, p.Bg) >= 3.5, $"{theme.Id}/{variant.Id} success contrast < 3.5.");
                Assert(TaoRgb.Contrast(warning, p.Bg) >= 3.5, $"{theme.Id}/{variant.Id} warning contrast < 3.5.");
            }
        }

        // Per-theme dark variant persistence round-trip.
        var saved = TaoThemePreferences.SerializeDarkVariants(new Dictionary<string, string>
        {
            ["catppuccin"] = "frappe",
            ["tokyo-night"] = "moon"
        });
        var restored = TaoThemePreferences.ParseDarkVariants(saved);
        Assert(restored["catppuccin"] == "frappe" && restored["tokyo-night"] == "moon",
            "Dark variant preferences round-trip failed.");
        Assert(TaoThemePreferences.ParseDarkVariants("not-json").Count == 0,
            "Malformed dark variant JSON must fall back to empty map.");
    }

    private static TaoRgb FromArgb(uint argb) =>
        new((byte)((argb >> 16) & 0xFF), (byte)((argb >> 8) & 0xFF), (byte)(argb & 0xFF));

    private static void Assert(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException(message);
    }
}
