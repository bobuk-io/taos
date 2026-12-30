using System.Globalization;
using System.Text.Json;

namespace TaoWindows;

// docs/client-ui.md §2.10 "Appearance and colour themes". The palettes come from docs/themes.json,
// embedded directly into the assembly (TaoWindows.csproj / InteropSmoke.csproj): that file is the
// one source shared with the Apple and Android clients.

/// <summary>An opaque 8-bit sRGB colour with WCAG luminance, contrast and mixing arithmetic.</summary>
internal readonly record struct TaoRgb(byte Red, byte Green, byte Blue)
{
    internal static readonly TaoRgb White = new(255, 255, 255);
    internal static readonly TaoRgb Black = new(0, 0, 0);

    internal string Hex => $"#{Red:x2}{Green:x2}{Blue:x2}";

    internal uint Argb(byte alpha = 0xFF) =>
        ((uint)alpha << 24) | ((uint)Red << 16) | ((uint)Green << 8) | Blue;

    internal static bool TryParse(string? hex, out TaoRgb rgb)
    {
        rgb = default;
        if (string.IsNullOrWhiteSpace(hex)) return false;
        var span = hex.AsSpan().Trim();
        if (span.Length > 0 && span[0] == '#') span = span[1..];
        if (span.Length != 6) return false;
        if (!uint.TryParse(span, NumberStyles.AllowHexSpecifier, CultureInfo.InvariantCulture, out var value)) return false;
        rgb = new TaoRgb((byte)((value >> 16) & 0xFF), (byte)((value >> 8) & 0xFF), (byte)(value & 0xFF));
        return true;
    }

    internal static TaoRgb Parse(string hex) =>
        TryParse(hex, out var rgb) ? rgb : throw new FormatException($"Not a #rrggbb colour: {hex}");

    internal double Luminance
    {
        get
        {
            static double Linear(byte channel)
            {
                var s = channel / 255.0;
                return s <= 0.03928 ? s / 12.92 : Math.Pow((s + 0.055) / 1.055, 2.4);
            }
            return 0.2126 * Linear(Red) + 0.7152 * Linear(Green) + 0.0722 * Linear(Blue);
        }
    }

    internal static double Contrast(TaoRgb a, TaoRgb b)
    {
        var x = a.Luminance;
        var y = b.Luminance;
        return (Math.Max(x, y) + 0.05) / (Math.Min(x, y) + 0.05);
    }

    /// <summary>Move <paramref name="a"/> toward <paramref name="b"/> by <paramref name="t"/> (0..1).</summary>
    internal static TaoRgb Mix(TaoRgb a, TaoRgb b, double t)
    {
        static byte Lerp(byte x, byte y, double amount) =>
            (byte)Math.Clamp((int)Math.Round(x + (y - x) * amount, MidpointRounding.AwayFromZero), 0, 255);
        return new TaoRgb(Lerp(a.Red, b.Red, t), Lerp(a.Green, b.Green, t), Lerp(a.Blue, b.Blue, t));
    }

    /// <summary>
    /// Keep <paramref name="color"/> when it already reads at <paramref name="ratio"/> on <paramref name="bg"/>;
    /// otherwise mix toward <paramref name="toward"/> in steps of 10 % until it does (docs/client-ui.md §2.10).
    /// </summary>
    internal static TaoRgb Readable(TaoRgb color, TaoRgb bg, TaoRgb toward, double ratio)
    {
        var output = color;
        for (var t = 0.1; Contrast(output, bg) < ratio && t <= 1.0; t += 0.1)
        {
            output = Mix(color, toward, t);
        }
        return output;
    }

    internal static TaoRgb Readable(TaoRgb color, TaoRgb bg1, TaoRgb bg2, TaoRgb toward, double ratio)
    {
        var output = color;
        for (var t = 0.1; (Contrast(output, bg1) < ratio || Contrast(output, bg2) < ratio) && t <= 1.0; t += 0.1)
        {
            output = Mix(color, toward, t);
        }
        return output;
    }

    /// <summary>Text and glyphs on a fill: whichever of bg, text, white or black contrasts most.</summary>
    internal static TaoRgb ForegroundOn(TaoRgb fill, TaoThemePalette palette)
    {
        var candidates = new[] { palette.Bg, palette.Text, White, Black };
        var best = candidates[0];
        var bestContrast = Contrast(best, fill);
        for (var index = 1; index < candidates.Length; index++)
        {
            var contrast = Contrast(candidates[index], fill);
            if (contrast > bestContrast)
            {
                best = candidates[index];
                bestContrast = contrast;
            }
        }
        return best;
    }
}

/// <summary>One variant's 14-colour palette (docs/client-ui.md §2.10).</summary>
internal sealed record TaoThemePalette(
    TaoRgb Bg,
    TaoRgb Card,
    TaoRgb Surface,
    TaoRgb Border,
    TaoRgb Text,
    TaoRgb Subtext,
    TaoRgb Primary,
    TaoRgb Red,
    TaoRgb Green,
    TaoRgb Yellow,
    TaoRgb Blue,
    TaoRgb Purple,
    TaoRgb Pink,
    TaoRgb Cyan,
    // The incoming bubble when it is not a card, and the unread badge when it is not the accent.
    TaoRgb? Incoming = null,
    TaoRgb? Badge = null);

internal sealed record TaoThemeVariant(string Id, string Name, TaoThemePalette Palette);

/// <summary>One theme from docs/themes.json: the house theme (no palettes) or light and dark variant lists.</summary>
internal sealed record TaoColourTheme(
    string Id,
    string Name,
    bool House,
    IReadOnlyList<TaoThemeVariant> Light,
    IReadOnlyList<TaoThemeVariant> Dark)
{
    internal TaoThemeVariant? Variant(bool dark, string? chosenDark = null)
    {
        if (House) return null;
        if (dark)
        {
            if (!string.IsNullOrEmpty(chosenDark))
            {
                foreach (var variant in Dark)
                {
                    if (variant.Id == chosenDark) return variant;
                }
            }
            return Dark.Count > 0 ? Dark[0] : null;
        }
        return Light.Count > 0 ? Light[0] : null;
    }
}

/// <summary>The colour theme catalog loaded from the embedded docs/themes.json.</summary>
internal sealed class TaoThemeCatalog
{
    internal const string HouseId = "taos";
    internal const string ResourceName = "themes.json";

    internal int Version { get; }
    internal string DefaultId { get; }
    internal IReadOnlyList<TaoColourTheme> Themes { get; }

    internal static readonly TaoThemeCatalog HouseOnly = new(
        1,
        HouseId,
        [new TaoColourTheme(HouseId, "TaoS", House: true, [], [])]);

    private static readonly Lazy<TaoThemeCatalog> LazyBundled = new(LoadBundled);
    internal static TaoThemeCatalog Bundled => LazyBundled.Value;

    private TaoThemeCatalog(int version, string defaultId, IReadOnlyList<TaoColourTheme> themes)
    {
        Version = version;
        DefaultId = defaultId;
        Themes = themes;
    }

    internal TaoColourTheme DefaultTheme =>
        Themes.FirstOrDefault(theme => theme.Id == DefaultId)
        ?? Themes.FirstOrDefault(theme => theme.House)
        ?? Themes[0];

    internal TaoColourTheme Find(string? id)
    {
        if (!string.IsNullOrEmpty(id))
        {
            foreach (var theme in Themes)
            {
                if (theme.Id == id) return theme;
            }
        }
        return DefaultTheme;
    }

    private static TaoThemeCatalog LoadBundled()
    {
        try
        {
            using var stream = typeof(TaoThemeCatalog).Assembly.GetManifestResourceStream(ResourceName);
            if (stream is null) return HouseOnly;
            using var reader = new StreamReader(stream);
            return Parse(reader.ReadToEnd());
        }
        catch (Exception)
        {
            return HouseOnly;
        }
    }

    internal static TaoThemeCatalog Parse(string json)
    {
        using var document = JsonDocument.Parse(json);
        var root = document.RootElement;
        var version = root.TryGetProperty("version", out var versionProp) ? versionProp.GetInt32() : 1;
        var defaultId = root.TryGetProperty("default", out var defaultProp) && defaultProp.ValueKind == JsonValueKind.String
            ? defaultProp.GetString() ?? HouseId
            : HouseId;
        var themes = new List<TaoColourTheme>();
        var seen = new HashSet<string>(StringComparer.Ordinal);
        foreach (var entry in root.GetProperty("themes").EnumerateArray())
        {
            var id = entry.GetProperty("id").GetString() ?? throw new InvalidDataException("Theme id is missing.");
            var name = entry.GetProperty("name").GetString() ?? throw new InvalidDataException($"Theme name is missing for {id}.");
            if (!seen.Add(id)) throw new InvalidDataException($"Duplicate theme id: {id}.");
            var house = entry.TryGetProperty("house", out var houseProp) && houseProp.ValueKind == JsonValueKind.True;
            var light = ParseVariants(entry, "light");
            var dark = ParseVariants(entry, "dark");
            if (!house && (light.Count == 0 || dark.Count == 0)) continue;
            themes.Add(new TaoColourTheme(id, name, house, light, dark));
        }
        if (themes.Count == 0 || !themes.Any(theme => theme.House))
        {
            throw new InvalidDataException("themes.json must contain the house theme.");
        }
        return new TaoThemeCatalog(version, defaultId, themes);
    }

    private static List<TaoThemeVariant> ParseVariants(JsonElement themeElement, string property)
    {
        var result = new List<TaoThemeVariant>();
        if (!themeElement.TryGetProperty(property, out var list) || list.ValueKind != JsonValueKind.Array)
        {
            return result;
        }
        foreach (var item in list.EnumerateArray())
        {
            var id = item.GetProperty("id").GetString() ?? throw new InvalidDataException("Variant id is missing.");
            var name = item.GetProperty("name").GetString() ?? throw new InvalidDataException($"Variant name is missing for {id}.");
            var p = item.GetProperty("palette");
            static TaoRgb ReadColor(JsonElement palette, string key) =>
                TaoRgb.Parse(palette.GetProperty(key).GetString() ?? throw new InvalidDataException($"Missing colour {key}."));
            static TaoRgb? OptionalColor(JsonElement palette, string key) =>
                palette.TryGetProperty(key, out _) ? ReadColor(palette, key) : null;
            result.Add(new TaoThemeVariant(id, name, new TaoThemePalette(
                Bg: ReadColor(p, "bg"),
                Card: ReadColor(p, "card"),
                Surface: ReadColor(p, "surface"),
                Border: ReadColor(p, "border"),
                Text: ReadColor(p, "text"),
                Subtext: ReadColor(p, "subtext"),
                Primary: ReadColor(p, "primary"),
                Red: ReadColor(p, "red"),
                Green: ReadColor(p, "green"),
                Yellow: ReadColor(p, "yellow"),
                Blue: ReadColor(p, "blue"),
                Purple: ReadColor(p, "purple"),
                Pink: ReadColor(p, "pink"),
                Cyan: ReadColor(p, "cyan"),
                Incoming: OptionalColor(p, "incoming"),
                Badge: OptionalColor(p, "badge"))));
        }
        return result;
    }
}

/// <summary>Derived ARGB (0xAARRGGBB) tokens for one appearance (light or dark) of a theme.</summary>
internal sealed record TaoThemeTokens(
    uint ChatBackground,
    uint IncomingBubble,
    uint IncomingStroke,
    uint IncomingText,
    uint IncomingSecondary,
    uint OutgoingBubble,
    uint OutgoingStroke,
    uint OutgoingText,
    uint OutgoingSecondary,
    uint AccentFill,
    uint AccentText,
    uint OnAccent,
    uint SoftAccent,
    uint OnSoftAccent,
    uint Surface,
    uint Border,
    uint Danger,
    uint Success,
    uint Warning,
    uint MessageFill,
    uint BadgeFill,
    uint OnBadge)
{
    /// <summary>Windows' existing house look (unchanged when the default "taos" theme is active).</summary>
    internal static readonly TaoThemeTokens HouseLight = new(
        ChatBackground: 0xFFF3EFE7u,
        IncomingBubble: 0xFFFFFFFFu,
        IncomingStroke: 0x14000000u,
        IncomingText: 0xFF1C1B19u,
        IncomingSecondary: 0xFF6B665Eu,
        OutgoingBubble: 0xFF2F5D8Cu,
        OutgoingStroke: 0xFF2F5D8Cu,
        OutgoingText: 0xFFFFFFFFu,
        OutgoingSecondary: 0xDDFFFFFFu,
        AccentFill: 0xFF2F5D8Cu,
        AccentText: 0xFF2F5D8Cu,
        OnAccent: 0xFFFFFFFFu,
        SoftAccent: 0xFFDDE6EEu,
        OnSoftAccent: 0xFF2F5D8Cu,
        Surface: 0xFFEAE5DCu,
        Border: 0x14000000u,
        Danger: 0xFFC23B26u,
        Success: 0xFF248A4Du,
        Warning: 0xFFC77714u,
        MessageFill: 0xFFFFFFFFu,
        BadgeFill: 0xFF2F5D8Cu,
        OnBadge: 0xFFFFFFFFu);

    internal static readonly TaoThemeTokens HouseDark = new(
        ChatBackground: 0xFF121211u,
        IncomingBubble: 0xFF262523u,
        IncomingStroke: 0x14FFFFFFu,
        IncomingText: 0xFFEDEAE4u,
        IncomingSecondary: 0xFFA29D93u,
        OutgoingBubble: 0xFF3B6CA6u,
        OutgoingStroke: 0xFF3B6CA6u,
        OutgoingText: 0xFFFFFFFFu,
        OutgoingSecondary: 0xEBFFFFFFu,
        AccentFill: 0xFF3B6CA6u,
        AccentText: 0xFF7EA6DBu,
        OnAccent: 0xFFFFFFFFu,
        SoftAccent: 0xFF1F2A36u,
        OnSoftAccent: 0xFF7EA6DBu,
        Surface: 0xFF22211Fu,
        Border: 0x14FFFFFFu,
        Danger: 0xFFF06A57u,
        Success: 0xFF39C96Eu,
        Warning: 0xFFF2A73Bu,
        MessageFill: 0xFF262523u,
        BadgeFill: 0xFF3B6CA6u,
        OnBadge: 0xFFFFFFFFu);

    internal static TaoThemeTokens ForHouse(bool dark) => dark ? HouseDark : HouseLight;

    /// <summary>Derive every token from a palette following docs/client-ui.md §2.10.</summary>
    internal static TaoThemeTokens FromPalette(TaoThemePalette p, bool dark)
    {
        var extreme = TaoRgb.Contrast(dark ? TaoRgb.White : TaoRgb.Black, p.Bg)
            >= TaoRgb.Contrast(dark ? TaoRgb.Black : TaoRgb.White, p.Bg)
            ? (dark ? TaoRgb.White : TaoRgb.Black)
            : (dark ? TaoRgb.Black : TaoRgb.White);
        var text = TaoRgb.Readable(p.Text, p.Bg, p.Card, extreme, 4.5);
        var accentText = TaoRgb.Readable(p.Primary, p.Bg, text, 3.0);
        var onAccent = TaoRgb.ForegroundOn(p.Primary, p);
        var softAccent = TaoRgb.Mix(p.Bg, p.Primary, 0.14);
        var onSoftAccent = TaoRgb.Readable(p.Primary, softAccent, text, 4.5);
        var secondary = TaoRgb.Readable(p.Subtext, p.Bg, text, 4.5);
        var danger = TaoRgb.Readable(p.Red, p.Bg, text, 3.5);
        var success = TaoRgb.Readable(p.Green, p.Bg, text, 3.5);
        var badge = p.Badge ?? p.Primary;
        var warning = TaoRgb.Readable(p.Yellow, p.Bg, text, 3.5);
        return new TaoThemeTokens(
            ChatBackground: p.Bg.Argb(),
            IncomingBubble: p.Card.Argb(),
            IncomingStroke: p.Border.Argb(0x99),
            IncomingText: text.Argb(),
            IncomingSecondary: secondary.Argb(),
            OutgoingBubble: p.Primary.Argb(),
            OutgoingStroke: p.Primary.Argb(),
            OutgoingText: onAccent.Argb(),
            OutgoingSecondary: onAccent.Argb(dark ? (byte)0xEB : (byte)0xDD),
            AccentFill: p.Primary.Argb(),
            AccentText: accentText.Argb(),
            OnAccent: onAccent.Argb(),
            SoftAccent: softAccent.Argb(),
            OnSoftAccent: onSoftAccent.Argb(),
            Surface: p.Surface.Argb(),
            Border: p.Border.Argb(),
            Danger: danger.Argb(),
            Success: success.Argb(),
            Warning: warning.Argb(),
            MessageFill: (p.Incoming ?? p.Card).Argb(),
            BadgeFill: badge.Argb(),
            OnBadge: TaoRgb.ForegroundOn(badge, p).Argb());
    }

    internal static TaoThemeTokens Resolve(TaoThemeCatalog catalog, string? themeId, bool dark, string? chosenDarkVariant = null)
    {
        var theme = catalog.Find(themeId);
        var variant = theme.Variant(dark, chosenDarkVariant);
        return variant is null ? ForHouse(dark) : FromPalette(variant.Palette, dark);
    }

    internal static string CacheKey(TaoThemeCatalog catalog, string? themeId, bool dark, string? chosenDarkVariant = null)
    {
        var theme = catalog.Find(themeId);
        var variant = theme.Variant(dark, chosenDarkVariant);
        return $"{theme.Id}:{(dark ? "dark" : "light")}:{variant?.Id ?? "house"}";
    }
}

/// <summary>Serializes per-theme remembered dark variants as compact JSON in local preferences.</summary>
internal static class TaoThemePreferences
{
    internal static Dictionary<string, string> ParseDarkVariants(string? json)
    {
        var map = new Dictionary<string, string>(StringComparer.Ordinal);
        if (string.IsNullOrWhiteSpace(json)) return map;
        try
        {
            using var document = JsonDocument.Parse(json);
            if (document.RootElement.ValueKind != JsonValueKind.Object) return map;
            foreach (var property in document.RootElement.EnumerateObject())
            {
                if (property.Value.ValueKind == JsonValueKind.String && property.Value.GetString() is { Length: > 0 } variantId)
                {
                    map[property.Name] = variantId;
                }
            }
        }
        catch (Exception)
        {
            // Ignore malformed preference data and fall back to each theme's first dark variant.
        }
        return map;
    }

    internal static string SerializeDarkVariants(IReadOnlyDictionary<string, string> variants)
    {
        if (variants.Count == 0) return string.Empty;
        var sorted = new SortedDictionary<string, string>(StringComparer.Ordinal);
        foreach (var pair in variants)
        {
            if (!string.IsNullOrEmpty(pair.Key) && !string.IsNullOrEmpty(pair.Value))
            {
                sorted[pair.Key] = pair.Value;
            }
        }
        return sorted.Count == 0 ? string.Empty : JsonSerializer.Serialize(sorted);
    }
}
