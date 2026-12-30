using System.Globalization;
using System.Text.Json;

namespace TaoWindows;

// docs/client-ui.md §2.10 "Custom colours": a palette of one's own instead of a theme, on this PC only.

/// <summary>The seven main colours a person can set. The hues stay the base theme's.</summary>
internal enum TaoCustomColourRole
{
    Background,
    Card,
    Surface,
    Border,
    Text,
    Subtext,
    Primary
}

/// <summary>One look (light or dark) of the custom colours: the seven main colours of a palette.</summary>
internal sealed record TaoCustomPalette(TaoRgb Bg, TaoRgb Card, TaoRgb Surface, TaoRgb Border, TaoRgb Text, TaoRgb Subtext, TaoRgb Primary)
{
    internal static TaoCustomPalette Of(TaoThemePalette palette) =>
        new(palette.Bg, palette.Card, palette.Surface, palette.Border, palette.Text, palette.Subtext, palette.Primary);

    internal TaoRgb Get(TaoCustomColourRole role) => role switch
    {
        TaoCustomColourRole.Background => Bg,
        TaoCustomColourRole.Card => Card,
        TaoCustomColourRole.Surface => Surface,
        TaoCustomColourRole.Border => Border,
        TaoCustomColourRole.Text => Text,
        TaoCustomColourRole.Subtext => Subtext,
        _ => Primary
    };

    internal TaoCustomPalette With(TaoCustomColourRole role, TaoRgb colour) => role switch
    {
        TaoCustomColourRole.Background => this with { Bg = colour },
        TaoCustomColourRole.Card => this with { Card = colour },
        TaoCustomColourRole.Surface => this with { Surface = colour },
        TaoCustomColourRole.Border => this with { Border = colour },
        TaoCustomColourRole.Text => this with { Text = colour },
        TaoCustomColourRole.Subtext => this with { Subtext = colour },
        _ => this with { Primary = colour }
    };

    /// <summary><paramref name="basis"/> with these seven colours: its hues stay.</summary>
    internal TaoThemePalette AppliedTo(TaoThemePalette basis) =>
        basis with { Bg = Bg, Card = Card, Surface = Surface, Border = Border, Text = Text, Subtext = Subtext, Primary = Primary, Incoming = null, Badge = null };
}

/// <summary>
/// The one custom palette of this PC: on or off, the theme (and dark variant) it started from, whose hues it keeps, and
/// its light and dark looks. Off keeps it, so the switch brings the same colours back.
/// </summary>
internal sealed record TaoCustomColours(bool IsOn, string BaseId, string? BaseDarkId, TaoCustomPalette Light, TaoCustomPalette Dark)
{
    /// <summary>Starts from a theme: both looks copied as they are.</summary>
    internal static TaoCustomColours From(TaoColourTheme theme, string? darkVariantId) => new(
        true,
        theme.Id,
        theme.Variant(dark: true, darkVariantId)?.Id,
        TaoCustomPalette.Of(BasePalette(theme, dark: false, darkVariantId)),
        TaoCustomPalette.Of(BasePalette(theme, dark: true, darkVariantId)));

    /// <summary>A theme's palette of one look; the house theme's is <see cref="HousePalette"/>.</summary>
    internal static TaoThemePalette BasePalette(TaoColourTheme theme, bool dark, string? darkVariantId) =>
        theme.Variant(dark, darkVariantId)?.Palette ?? HousePalette(dark);

    /// <summary>
    /// Windows' own house look (TaoThemeTokens.HouseLight and HouseDark) as a palette, its hairlines made opaque; the
    /// hues no Windows screen draws are Apple's.
    /// </summary>
    internal static TaoThemePalette HousePalette(bool dark) => dark
        ? new TaoThemePalette(
            Bg: TaoRgb.Parse("#121211"), Card: TaoRgb.Parse("#262523"), Surface: TaoRgb.Parse("#22211f"), Border: TaoRgb.Parse("#363532"),
            Text: TaoRgb.Parse("#edeae4"), Subtext: TaoRgb.Parse("#a29d93"), Primary: TaoRgb.Parse("#3b6ca6"),
            Red: TaoRgb.Parse("#f06a57"), Green: TaoRgb.Parse("#39c96e"), Yellow: TaoRgb.Parse("#f2a73b"), Blue: TaoRgb.Parse("#0a84ff"),
            Purple: TaoRgb.Parse("#bf5af2"), Pink: TaoRgb.Parse("#ff375f"), Cyan: TaoRgb.Parse("#64d2ff"))
        : new TaoThemePalette(
            Bg: TaoRgb.Parse("#f3efe7"), Card: TaoRgb.Parse("#ffffff"), Surface: TaoRgb.Parse("#eae5dc"), Border: TaoRgb.Parse("#dcd7ce"),
            Text: TaoRgb.Parse("#1c1b19"), Subtext: TaoRgb.Parse("#6b665e"), Primary: TaoRgb.Parse("#2f5d8c"),
            Red: TaoRgb.Parse("#c23b26"), Green: TaoRgb.Parse("#248a4d"), Yellow: TaoRgb.Parse("#c77714"), Blue: TaoRgb.Parse("#007aff"),
            Purple: TaoRgb.Parse("#af52de"), Pink: TaoRgb.Parse("#ff2d55"), Cyan: TaoRgb.Parse("#32ade6"));

    internal TaoCustomPalette Look(bool dark) => dark ? Dark : Light;

    internal TaoCustomColours WithLook(bool dark, TaoCustomPalette palette) => dark ? this with { Dark = palette } : this with { Light = palette };

    internal TaoCustomColours WithColour(bool dark, TaoCustomColourRole role, TaoRgb colour) => WithLook(dark, Look(dark).With(role, colour));

    /// <summary>The base theme's own colours of one look, which "Reset to" brings back.</summary>
    internal TaoThemePalette BaseLook(TaoThemeCatalog catalog, bool dark) => BasePalette(catalog.Find(BaseId), dark, BaseDarkId);

    /// <summary>The whole palette of one look: the seven colours over the base's hues.</summary>
    internal TaoThemePalette Palette(TaoThemeCatalog catalog, bool dark) => Look(dark).AppliedTo(BaseLook(catalog, dark));

    internal TaoThemeTokens Tokens(TaoThemeCatalog catalog, bool dark) => TaoThemeTokens.FromPalette(Palette(catalog, dark), dark);

    /// <summary>Names everything one look is drawn from, so that a bubble knows when to be drawn again.</summary>
    internal string CacheKey(bool dark)
    {
        var look = Look(dark);
        var colours = Enum.GetValues<TaoCustomColourRole>().Select(role => look.Get(role).Hex);
        return $"custom:{(dark ? "dark" : "light")}:{BaseId}:{BaseDarkId}:{string.Concat(colours)}";
    }

    /// <summary>"Catppuccin · Latte / Mocha"; the house theme, which has no variants, is only its name.</summary>
    internal static string BaseLabel(TaoColourTheme theme, string? darkVariantId)
    {
        var light = theme.Variant(dark: false);
        var dark = theme.Variant(dark: true, darkVariantId);
        return light is null || dark is null ? theme.Name : $"{theme.Name} · {light.Name} / {dark.Name}";
    }

    // The stored form is the Apple clients': {"on":true,"base":"catppuccin","baseDark":"mocha","light":{"bg":"#eff1f5",…},"dark":{…}}.

    private static readonly (TaoCustomColourRole Role, string Key)[] Keys =
    [
        (TaoCustomColourRole.Background, "bg"),
        (TaoCustomColourRole.Card, "card"),
        (TaoCustomColourRole.Surface, "surface"),
        (TaoCustomColourRole.Border, "border"),
        (TaoCustomColourRole.Text, "text"),
        (TaoCustomColourRole.Subtext, "subtext"),
        (TaoCustomColourRole.Primary, "primary")
    ];

    internal string ToJson()
    {
        var root = new Dictionary<string, object?> { ["on"] = IsOn, ["base"] = BaseId };
        if (BaseDarkId is not null) root["baseDark"] = BaseDarkId;
        root["light"] = Colours(Light);
        root["dark"] = Colours(Dark);
        return JsonSerializer.Serialize(root);
    }

    private static Dictionary<string, string> Colours(TaoCustomPalette look)
    {
        var map = new Dictionary<string, string>();
        foreach (var (role, key) in Keys) map[key] = look.Get(role).Hex;
        return map;
    }

    /// <summary>Null for anything that is not a whole palette: the app then has no custom colours yet.</summary>
    internal static TaoCustomColours? Parse(string? json)
    {
        if (string.IsNullOrWhiteSpace(json)) return null;
        try
        {
            using var document = JsonDocument.Parse(json);
            var root = document.RootElement;
            if (root.ValueKind != JsonValueKind.Object) return null;
            if (!root.TryGetProperty("base", out var basis) || basis.ValueKind != JsonValueKind.String) return null;
            var isOn = root.TryGetProperty("on", out var on) && on.ValueKind == JsonValueKind.True;
            var baseDark = root.TryGetProperty("baseDark", out var variant) && variant.ValueKind == JsonValueKind.String ? variant.GetString() : null;
            var light = ParseLook(root, "light");
            var dark = ParseLook(root, "dark");
            return light is null || dark is null ? null : new TaoCustomColours(isOn, basis.GetString() ?? "", baseDark, light, dark);
        }
        catch (JsonException)
        {
            return null;
        }
    }

    private static TaoCustomPalette? ParseLook(JsonElement root, string name)
    {
        if (!root.TryGetProperty(name, out var element) || element.ValueKind != JsonValueKind.Object) return null;
        var look = new TaoCustomPalette(default, default, default, default, default, default, default);
        foreach (var (role, key) in Keys)
        {
            if (!element.TryGetProperty(key, out var value) || value.ValueKind != JsonValueKind.String) return null;
            if (!TaoRgb.TryParse(value.GetString(), out var colour)) return null;
            look = look.With(role, colour);
        }
        return look;
    }
}

/// <summary>
/// What the editor shows next to text, secondary text and the accent: the colour's contrast with the page and, when
/// §2.10's derivation does not keep the colour, what the app draws instead and that colour's contrast.
/// </summary>
internal sealed record TaoCustomColourCheck(double Ratio, TaoRgb? Adjusted, double AdjustedRatio)
{
    /// <summary>Null for the surfaces, which nobody reads.</summary>
    internal static TaoCustomColourCheck? Of(TaoCustomColourRole role, TaoThemePalette palette, bool dark)
    {
        var tokens = TaoThemeTokens.FromPalette(palette, dark);
        TaoRgb chosen;
        uint argb;
        switch (role)
        {
            case TaoCustomColourRole.Text:
                chosen = palette.Text;
                argb = tokens.IncomingText;
                break;
            case TaoCustomColourRole.Subtext:
                chosen = palette.Subtext;
                argb = tokens.IncomingSecondary;
                break;
            case TaoCustomColourRole.Primary:
                chosen = palette.Primary;
                argb = tokens.AccentText;
                break;
            default:
                return null;
        }
        var drawn = new TaoRgb((byte)(argb >> 16), (byte)(argb >> 8), (byte)argb);
        var ratio = TaoRgb.Contrast(chosen, palette.Bg);
        return drawn == chosen
            ? new TaoCustomColourCheck(ratio, null, 0)
            : new TaoCustomColourCheck(ratio, drawn, TaoRgb.Contrast(drawn, palette.Bg));
    }

    /// <summary>One decimal, cut and not rounded: a 4.46 under a 4.5 threshold never shows 4.5.</summary>
    internal static string RatioText(double ratio) =>
        (Math.Floor(ratio * 10) / 10).ToString("0.0", CultureInfo.CurrentCulture);
}
