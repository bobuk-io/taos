using System.Globalization;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace TaoWindows;

/**
 * One point on the map shared in a message (docs/protocol.md "Locations"). A missing, non-numeric or out-of-range
 * coordinate is no location at all, and the message shows its fallback text; the optional fields are dropped one by
 * one when they are not what the protocol says.
 */
internal sealed record TaoLocation(
    [property: JsonPropertyName("latitude")] double Latitude,
    [property: JsonPropertyName("longitude")] double Longitude,
    [property: JsonPropertyName("accuracy_m"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] double? AccuracyM = null,
    [property: JsonPropertyName("captured_at"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] long? CapturedAt = null,
    [property: JsonPropertyName("title"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Title = null,
    [property: JsonPropertyName("address"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Address = null,
    [property: JsonPropertyName("heading_deg"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] double? HeadingDeg = null,
    [property: JsonPropertyName("speed_mps"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] double? SpeedMps = null,
    [property: JsonPropertyName("stationary"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] bool? Stationary = null,
    [property: JsonPropertyName("live"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] TaoLiveLocation? Live = null)
{
    internal const int MaxNameLength = 200;

    /** "50.45010, 30.52410": five decimals, about a metre. */
    internal string Coordinates => $"{Degrees(Latitude)}, {Degrees(Longitude)}";
    internal string? AccuracyLabel => AccuracyM is { } accuracy
        ? string.Create(CultureInfo.InvariantCulture, $"±{Math.Round(accuracy):0} m")
        : null;
    internal string Details => AccuracyLabel is { } accuracy ? $"{Coordinates} · {accuracy}" : Coordinates;
    /** What a pinned bar or a dialog title says: the place's title, never the coordinates. */
    internal string Preview => Live is not null ? TaoText.Get("live_fallback") : Title ?? TaoText.Get("location");

    /** docs/protocol.md "Live locations": a share that has neither reached its end nor been stopped. */
    internal bool IsLive(long now) => Live is { Stopped: false } live && now < live.Until;

    /** Live, and its last point older than 15 minutes without saying it stopped moving: its mark greys. */
    internal bool IsQuiet(long now) => IsLive(now) && Stationary != true && CapturedAt is { } taken && now - taken > TaoLiveLocation.QuietAfterMs;

    /** What a forward sends: the point as an ordinary location, without the share. */
    internal TaoLocation Forwarded() => this with { Live = null, Stationary = null, HeadingDeg = null, SpeedMps = null };

    /** Moved to <paramref name="point"/> (a live update): its coordinates, accuracy, time and motion; the place and the share stay. */
    internal TaoLocation MovedTo(TaoLocation point) => this with
    {
        Latitude = point.Latitude, Longitude = point.Longitude, AccuracyM = point.AccuracyM, CapturedAt = point.CapturedAt,
        HeadingDeg = point.HeadingDeg, SpeedMps = point.SpeedMps, Stationary = point.Stationary
    };
    internal Uri OpenStreetMapUri => new(
        $"https://www.openstreetmap.org/?mlat={Degrees(Latitude)}&mlon={Degrees(Longitude)}#map=16/{Degrees(Latitude)}/{Degrees(Longitude)}");

    internal string ToJson() => JsonSerializer.Serialize(this);

    internal static TaoLocation? FromJson(string json)
    {
        try
        {
            using var document = JsonDocument.Parse(json);
            return Read(document.RootElement);
        }
        catch (JsonException)
        {
            return null;
        }
    }

    internal static TaoLocation? Read(JsonElement? location)
    {
        if (location is not { ValueKind: JsonValueKind.Object } value
            || Number(value, "latitude") is not { } latitude || latitude is < -90 or > 90
            || Number(value, "longitude") is not { } longitude || longitude is < -180 or > 180)
        {
            return null;
        }

        double? accuracy = Number(value, "accuracy_m") is { } metres && metres >= 0 ? metres : null;
        long? capturedAt = value.TryGetProperty("captured_at", out var captured) && captured.ValueKind == JsonValueKind.Number
            && captured.TryGetInt64(out var milliseconds) && milliseconds > 0 ? milliseconds : null;
        double? heading = Number(value, "heading_deg") is { } degrees && degrees >= 0 && degrees < 360 ? degrees : null;
        double? speed = Number(value, "speed_mps") is { } metresPerSecond && metresPerSecond >= 0 ? metresPerSecond : null;
        bool? stationary = value.TryGetProperty("stationary", out var still) && still.ValueKind is JsonValueKind.True or JsonValueKind.False
            ? still.GetBoolean() : null;
        return new TaoLocation(Math.Round(latitude, 5), Math.Round(longitude, 5), accuracy, capturedAt,
            Name(value, "title"), Name(value, "address"), heading, speed, stationary, TaoLiveLocation.Read(value, capturedAt));
    }

    private static double? Number(JsonElement value, string field) =>
        value.TryGetProperty(field, out var property) && property.ValueKind == JsonValueKind.Number
        && property.TryGetDouble(out var number) && double.IsFinite(number) ? number : null;

    private static string? Name(JsonElement value, string field)
    {
        if (!value.TryGetProperty(field, out var property) || property.ValueKind != JsonValueKind.String
            || property.GetString()?.Trim() is not { Length: > 0 } text)
        {
            return null;
        }
        if (text.Length <= MaxNameLength) return text;
        // Longer than the protocol allows: cut, never through a surrogate pair.
        return text[..(char.IsHighSurrogate(text[MaxNameLength - 1]) ? MaxNameLength - 1 : MaxNameLength)].TrimEnd();
    }

    // -0.0 would print as "-0.00000".
    private static string Degrees(double value) => (value == 0 ? 0 : value).ToString("F5", CultureInfo.InvariantCulture);
}

/**
 * `location.live` (docs/protocol.md "Live locations"): when the share ends, ms since the epoch. Seq and Stopped are this
 * device's record — the last update applied (the start is 0) and whether it was stopped — kept with the message.
 */
internal sealed record TaoLiveLocation(
    [property: JsonPropertyName("until")] long Until,
    [property: JsonPropertyName("seq"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)] long Seq = 0,
    [property: JsonPropertyName("stopped"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)] bool Stopped = false)
{
    /** A share is never live longer than this after it started. */
    internal const long MaxDurationMs = 24L * 60 * 60 * 1000;
    internal const long QuietAfterMs = 15L * 60 * 1000;

    /** `until` as a number, never more than a day after the start's capture (or now); null for anything else. */
    internal static TaoLiveLocation? Read(JsonElement location, long? capturedAt)
    {
        if (!location.TryGetProperty("live", out var live) || live.ValueKind != JsonValueKind.Object
            || !live.TryGetProperty("until", out var until) || until.ValueKind != JsonValueKind.Number
            || !until.TryGetDouble(out var end) || !double.IsFinite(end) || end <= 0)
        {
            return null;
        }
        var seq = live.TryGetProperty("seq", out var number) && number.ValueKind == JsonValueKind.Number && number.TryGetInt64(out var applied)
            ? Math.Max(0, applied) : 0;
        var stopped = live.TryGetProperty("stopped", out var flag) && flag.ValueKind == JsonValueKind.True;
        var start = capturedAt ?? DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        return new TaoLiveLocation(Math.Min((long)end, start + MaxDurationMs), seq, stopped);
    }

    /**
     * <paramref name="location"/> after <paramref name="update"/>, or null when it does not apply: no live location, stopped
     * already, or a seq not past the last one applied. A stop is final whatever its seq; the end time never changes. Who
     * may move it (the author) is the caller's to check.
     */
    internal static TaoLocation? Applying(TaoLocationUpdate update, TaoLocation location)
    {
        if (location.Live is not { Stopped: false } live) return null;
        if (update.Stopped)
            return (update.Location is { } last ? location.MovedTo(last) : location) with { Live = live with { Stopped = true } };
        if (update.Seq is not { } seq || update.Location is not { } point || seq <= live.Seq) return null;
        return location.MovedTo(point) with { Live = live with { Seq = seq } };
    }
}

/** A `tao-silence-location` (docs/protocol.md "Live locations"): a move of the live message Target, or its stop. */
internal sealed record TaoLocationUpdate(string Target, long? Seq, bool Stopped, TaoLocation? Location)
{
    internal const string Kind = "tao-silence-location";

    /** One a receiver can apply: a target, and an update with a valid point and a seq, or a stop; else null. */
    internal static TaoLocationUpdate? Read(string plaintext)
    {
        try
        {
            using var document = JsonDocument.Parse(plaintext);
            var root = document.RootElement;
            if (root.ValueKind != JsonValueKind.Object
                || !root.TryGetProperty("version", out var version) || version.GetString() != "v1"
                || !root.TryGetProperty("kind", out var kind) || kind.GetString() != Kind
                || !root.TryGetProperty("target_client_message_id", out var target) || target.ValueKind != JsonValueKind.String
                || target.GetString() is not { Length: > 0 } targetId
                || !root.TryGetProperty("state", out var state) || state.ValueKind != JsonValueKind.String)
            {
                return null;
            }
            long? seq = root.TryGetProperty("seq", out var number) && number.ValueKind == JsonValueKind.Number
                && number.TryGetInt64(out var value) && value >= 0 ? value : null;
            var location = root.TryGetProperty("location", out var point) ? TaoLocation.Read(point) is { } read ? read with { Live = null } : null : null;
            return state.GetString() switch
            {
                "update" when seq is not null && location is not null => new TaoLocationUpdate(targetId, seq, false, location),
                "stopped" => new TaoLocationUpdate(targetId, seq, true, location),
                _ => null
            };
        }
        catch (Exception exception) when (exception is JsonException or InvalidOperationException)
        {
            return null;
        }
    }

    /** The payload of a stop this device sends: to the peer, or with <paramref name="syncRecipientAccountId"/> as the self-sync copy. */
    internal static string StopPayload(string target, long seq, string? syncRecipientAccountId)
    {
        var payload = new Dictionary<string, object?>
        {
            ["version"] = "v1", ["kind"] = Kind, ["target_client_message_id"] = target, ["seq"] = seq, ["state"] = "stopped"
        };
        if (syncRecipientAccountId is not null) payload["sync_recipient_account_id"] = syncRecipientAccountId;
        return JsonSerializer.Serialize(payload);
    }
}

/** GET /v1/maps/config (docs/protocol.md "Maps"). The URLs may carry the map provider's key: never log or show them. */
internal sealed record TaoMapConfig(string StyleUrl, string DarkStyleUrl)
{
    internal string Style(bool dark) => dark ? DarkStyleUrl : StyleUrl;

    /** Both styles must be https URLs (the map page is a secure context); a dark one defaults to the light one. */
    internal static TaoMapConfig? Read(JsonElement root)
    {
        if (root.ValueKind != JsonValueKind.Object) return null;
        string? Url(string field) => root.TryGetProperty(field, out var value) && value.ValueKind == JsonValueKind.String
            && value.GetString() is { } text && Uri.TryCreate(text, UriKind.Absolute, out var uri)
            && uri.Scheme == Uri.UriSchemeHttps ? text : null;
        return Url("style_url") is { } light ? new TaoMapConfig(light, Url("dark_style_url") ?? light) : null;
    }

    // The generated record ToString would print the URLs, and with them the key.
    public override string ToString() => nameof(TaoMapConfig);
}

/** The page the map dialog shows: MapLibre GL JS drawing the server's style, with a pin at the point. */
internal static class TaoMapPage
{
    /** The page is served from memory at this origin, so MapLibre runs in an ordinary secure context. */
    internal const string Origin = "https://taos-map.example/";
    internal const string MapLibreVersion = "5.24.0";
    private const string ScriptUrl = "https://cdnjs.cloudflare.com/ajax/libs/maplibre-gl/" + MapLibreVersion + "/maplibre-gl.js";
    private const string ScriptIntegrity = "sha512-rOFgoUgWaVi69JW1dzBu6PWF9xKW9rxYfY5u2SexFABHhWk0qUWkJoWNz4UuZRMvSXsNZG66+tU5B+HlwWF5kA==";
    private const string StyleSheetUrl = "https://cdnjs.cloudflare.com/ajax/libs/maplibre-gl/" + MapLibreVersion + "/maplibre-gl.css";
    private const string StyleSheetIntegrity = "sha512-KIMsMWIdnoG9OwZa+oaIafmbDonqck1UCmq+/zcUi2aaZ97N9QE6TqpTM+n36EO40HGh64hU/375zxtjx7WTyQ==";

    internal static string Html(TaoLocation location, string styleUrl, bool dark)
    {
        // The serializer escapes <, > and &, so nothing in the data can end the script element.
        var point = JsonSerializer.Serialize(new { style = styleUrl, latitude = location.Latitude, longitude = location.Longitude });
        var background = dark ? "#121211" : "#F3EFE7";
        var foreground = dark ? "#EDEAE4" : "#1C1B19";
        return $$"""
            <!doctype html>
            <html>
            <head>
            <meta charset="utf-8">
            <meta name="referrer" content="no-referrer">
            <meta name="viewport" content="width=device-width, initial-scale=1">
            <link rel="stylesheet" href="{{StyleSheetUrl}}" integrity="{{StyleSheetIntegrity}}" crossorigin="anonymous">
            <script src="{{ScriptUrl}}" integrity="{{ScriptIntegrity}}" crossorigin="anonymous"></script>
            <style>
            html, body, #map { margin: 0; width: 100%; height: 100%; background: {{background}}; }
            #error { position: absolute; inset: 0; display: flex; align-items: center; justify-content: center;
                     font: 14px "Segoe UI", sans-serif; color: {{foreground}}; }
            #error[hidden] { display: none; }
            </style>
            </head>
            <body>
            <div id="map"></div>
            <div id="error" hidden>The map could not be loaded.</div>
            <script>
            (() => {
              const point = {{point}};
              const container = document.getElementById('map');
              const error = document.getElementById('error');
              const failed = value => { error.hidden = !value; container.style.visibility = value ? 'hidden' : ''; };
              if (typeof maplibregl === 'undefined') { failed(true); return; }
              const center = [point.longitude, point.latitude];
              const map = new maplibregl.Map({
                container: 'map', style: point.style, center, zoom: 16, attributionControl: { compact: true }
              });
              map.addControl(new maplibregl.NavigationControl({ showCompass: false }));
              new maplibregl.Marker({ color: '#D93A2B' }).setLngLat(center).addTo(map);
              // A style that does not load (a wrong key, no network) leaves an empty map: say so. A tile is not that.
              let styled = false;
              map.on('styledata', () => { styled = true; failed(false); });
              map.on('error', () => { if (!styled) failed(true); });
            })();
            </script>
            </body>
            </html>
            """;
    }
}
