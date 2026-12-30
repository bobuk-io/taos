using TaoWindows;

/// <summary>docs/client-ui.md §2.10 "Custom colours": the stored palette, its derivation and the contrast chip.</summary>
internal static class TaoCustomColoursTests
{
    internal static void Run()
    {
        var catalog = TaoThemeCatalog.Bundled;
        var catppuccin = catalog.Find("catppuccin");
        var colours = TaoCustomColours.From(catppuccin, "frappe");
        Check(colours.IsOn && colours.BaseId == "catppuccin" && colours.BaseDarkId == "frappe", "Starting from a theme keeps its id and dark variant.");
        Check(colours.Tokens(catalog, dark: true) == TaoThemeTokens.Resolve(catalog, "catppuccin", dark: true, "frappe"), "A fresh copy must look like its theme.");
        Check(TaoCustomColours.From(catppuccin, null).BaseDarkId == "mocha", "No chosen dark variant is the first one.");
        Check(TaoCustomColours.BaseLabel(catppuccin, "mocha").Contains(" / ", StringComparison.Ordinal), "The base names both variants.");

        var stored = TaoCustomColours.Parse(colours.ToJson());
        Check(stored == colours, "The stored form must round-trip.");
        Check(TaoCustomColours.Parse((colours with { IsOn = false }).ToJson()) is { IsOn: false }, "Off must stay off and keep the colours.");
        Check(TaoCustomColours.Parse(null) is null && TaoCustomColours.Parse("not json") is null && TaoCustomColours.Parse("[]") is null, "Rubbish is no palette.");
        Check(TaoCustomColours.Parse(colours.ToJson().Replace("\"subtext\"", "\"other\"", StringComparison.Ordinal)) is null, "A palette without one of its colours is no palette.");

        var red = TaoRgb.Parse("#ff0000");
        var edited = colours.WithColour(dark: false, TaoCustomColourRole.Primary, red);
        Check(edited.Light.Primary == red && edited.Dark == colours.Dark, "An edit touches only its own look.");
        Check(edited.Palette(catalog, dark: false).Green == catppuccin.Light[0].Palette.Green, "The hues stay the base theme's.");
        Check(edited.CacheKey(dark: false) != colours.CacheKey(dark: false) && edited.CacheKey(dark: true) == colours.CacheKey(dark: true), "The key follows the look's colours.");
        foreach (var role in Enum.GetValues<TaoCustomColourRole>())
        {
            Check(colours.Light.With(role, red).Get(role) == red, $"{role} must read back what was set.");
        }

        var house = TaoCustomColours.From(catalog.Find("taos"), null);
        Check(house.BaseDarkId is null && house.Tokens(catalog, dark: false).ChatBackground == TaoThemeTokens.HouseLight.ChatBackground
            && house.Tokens(catalog, dark: true).OutgoingBubble == TaoThemeTokens.HouseDark.OutgoingBubble, "The house palette must follow the house tokens.");

        // Pale grey on white cannot be read: the chip shows what is drawn instead.
        var pale = house.WithColour(dark: false, TaoCustomColourRole.Background, TaoRgb.White)
            .WithColour(dark: false, TaoCustomColourRole.Subtext, TaoRgb.Parse("#cccccc"))
            .WithColour(dark: false, TaoCustomColourRole.Text, TaoRgb.Black);
        var palette = pale.Palette(catalog, dark: false);
        var weak = TaoCustomColourCheck.Of(TaoCustomColourRole.Subtext, palette, dark: false);
        Check(weak is not null && weak.Ratio < 4.5 && weak.Adjusted is not null && weak.AdjustedRatio >= 4.5, "An unreadable colour must be adjusted.");
        var strong = TaoCustomColourCheck.Of(TaoCustomColourRole.Text, palette, dark: false);
        Check(strong is not null && strong.Adjusted is null && strong.Ratio > 20, "A readable colour is drawn as chosen.");
        Check(TaoCustomColourCheck.Of(TaoCustomColourRole.Card, palette, dark: false) is null, "The surfaces have no chip.");
        Check(TaoCustomColourCheck.RatioText(4.46) == 4.4.ToString("0.0", System.Globalization.CultureInfo.CurrentCulture), "The contrast is cut, not rounded.");
        Console.WriteLine("Custom colours: ok");
    }

    private static void Check(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException(message);
    }
}
