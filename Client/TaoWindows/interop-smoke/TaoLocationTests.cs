using System.Net;
using System.Text;
using System.Text.Json;
using Microsoft.Data.Sqlite;
using TaoWindows;

/** docs/protocol.md "Locations", "Maps" and "Payload kinds a client does not know". */
internal static class TaoLocationTests
{
    internal static async Task RunAsync(TaoIdentityHandle identity)
    {
        ReadsLocations();
        SkipsUnknownKinds();
        ReadsMapConfigs();
        DrawsTheMapPage();
        await StoresLocationsAsync();
        ReadsLiveLocations();
        await StoresLiveLocationsAsync();
        await FetchesMapConfigAsync(identity);
        Console.WriteLine("Location parsing, unknown-kind skip, map page, location storage, live location and map configuration tests passed.");
    }

    private static void ReadsLocations()
    {
        var full = Parse("""
            {"latitude": 50.4501, "longitude": 30.5241, "accuracy_m": 12, "captured_at": 1793280000000,
             "title": "Maidan Nezalezhnosti", "address": "Khreshchatyk St, Kyiv"}
            """)!;
        Check(full == new TaoLocation(50.4501, 30.5241, 12, 1793280000000, "Maidan Nezalezhnosti", "Khreshchatyk St, Kyiv"),
            "The protocol's example location must read whole");
        Check(full.Coordinates == "50.45010, 30.52410", "Coordinates show five decimals");
        Check(full.Details == "50.45010, 30.52410 · ±12 m", "Accuracy follows the coordinates");
        Check(full.Preview == "Maidan Nezalezhnosti", "A titled place previews as its title");
        Check(full.OpenStreetMapUri.AbsoluteUri == "https://www.openstreetmap.org/?mlat=50.45010&mlon=30.52410#map=16/50.45010/30.52410",
            "The browser link is the OpenStreetMap point at zoom 16");
        Check(TaoLocation.FromJson(full.ToJson()) == full, "A stored location reads back unchanged");

        var bare = Parse("""{"latitude": -33.867851, "longitude": 151.20732}""")!;
        Check(bare.Coordinates == "-33.86785, 151.20732" && bare.Details == bare.Coordinates && bare.Preview == "Location"
            && bare.Title is null && bare.Address is null && bare.AccuracyM is null && bare.CapturedAt is null,
            "Only the coordinates are required, rounded to five decimals");
        Check(Parse("""{"latitude": -0.0, "longitude": 0}""")!.Coordinates == "0.00000, 0.00000", "No negative zero");
        Check(Parse("""{"latitude": 90, "longitude": -180}""") is not null, "The range bounds are valid");

        foreach (var invalid in new[]
        {
            """{"latitude": 90.5, "longitude": 0}""", """{"latitude": 0, "longitude": -180.1}""",
            """{"latitude": "50.1", "longitude": 30.5}""", """{"latitude": 50.1}""", """{"longitude": 30.5}""",
            """{"latitude": true, "longitude": 30.5}""", """{"latitude": null, "longitude": 30.5}""",
            """[50.1, 30.5]""", "null", "\"50.1, 30.5\""
        })
        {
            Check(Parse(invalid) is null, $"An invalid location must be no location: {invalid}");
        }
        Check(TaoLocation.Read(null) is null, "A message without location has none");

        var odd = Parse($$"""
            {"latitude": 1, "longitude": 2, "accuracy_m": -1, "captured_at": -5, "title": "   ",
             "address": "{{new string('a', 199)}}😀tail"}
            """)!;
        Check(odd.AccuracyM is null && odd.CapturedAt is null && odd.Title is null,
            "Invalid optional fields are dropped, not the location");
        Check(odd.Address == new string('a', 199), "An over-long name is cut at 200 characters, never through a surrogate pair");
        Check(Parse("""{"latitude": 1, "longitude": 2, "accuracy_m": "12", "captured_at": 1.5}""") is { AccuracyM: null, CapturedAt: null },
            "Non-numeric optional fields are dropped");
    }

    private static void SkipsUnknownKinds()
    {
        foreach (var unknown in new[]
        {
            """{"version":"v1","kind":"tao-silence-later","target_client_message_id":"m1","latitude":1}""",
            """{"version":"v1","kind":"tao-silence-something-new"}""",
            """{"version":"v1","kind":42}"""
        })
        {
            Check(TaoPayloadKinds.IsUnknown(unknown), $"An unknown v1 kind must be skipped: {unknown}");
        }
        foreach (var kind in new[]
        {
            "tao-silence-message", "tao-silence-stream", "tao-silence-reaction", "tao-silence-edit", "tao-silence-read",
            "tao-silence-delete", "tao-silence-iam", "tao-silence-secret-request", "tao-silence-secret-response",
            "tao-silence-file-grant", "tao-silence-location"
        })
        {
            Check(!TaoPayloadKinds.IsUnknown($$"""{"version":"v1","kind":"{{kind}}"}"""), $"{kind} is handled");
        }
        foreach (var text in new[]
        {
            "hello", "{not json", "[1,2]", """{"kind":"tao-silence-location"}""", """{"version":"v2","kind":"tao-silence-location"}""",
            """{"version":"v1","text":"no kind"}""", " {\"version\":\"v1\",\"kind\":\"x\"}"
        })
        {
            Check(!TaoPayloadKinds.IsUnknown(text), $"Plaintext that is not a v1 object with a kind is text: {text}");
        }
    }

    private static void ReadsMapConfigs()
    {
        var both = ReadConfig("""{"style_url":"https://tiles.example/light.json?api_key=secret","dark_style_url":"https://tiles.example/dark.json?api_key=secret"}""")!;
        Check(both.Style(false) == "https://tiles.example/light.json?api_key=secret"
            && both.Style(true) == "https://tiles.example/dark.json?api_key=secret", "Light and dark styles");
        Check(!both.ToString().Contains("secret", StringComparison.Ordinal), "A map configuration never prints its URLs");
        Check(ReadConfig("""{"style_url":"https://tiles.example/light.json"}""")!.Style(true) == "https://tiles.example/light.json",
            "The dark style defaults to the light one");
        Check(ReadConfig("""{"style_url":"https://tiles.example/light.json","dark_style_url":"http://tiles.example/dark.json"}""")!
            .Style(true) == "https://tiles.example/light.json", "A dark style that is not https is not used");
        Check(ReadConfig("""{"style_url":"http://tiles.example/light.json"}""") is null
            && ReadConfig("""{"dark_style_url":"https://tiles.example/dark.json"}""") is null
            && ReadConfig("""{"style_url":"styles/light.json"}""") is null && ReadConfig("[]") is null,
            "No https light style, no map");
    }

    private static void DrawsTheMapPage()
    {
        var location = new TaoLocation(50.4501, 30.5241, Title: "</script><script>alert(1)</script>");
        var html = TaoMapPage.Html(location, "https://tiles.example/style.json?api_key=k&v=</script>", dark: true);
        Check(html.Contains($"https://cdnjs.cloudflare.com/ajax/libs/maplibre-gl/{TaoMapPage.MapLibreVersion}/maplibre-gl.js\" integrity=\"sha512-",
            StringComparison.Ordinal), "MapLibre GL JS is a pinned cdnjs file with its integrity");
        Check(html.Split("</script>").Length - 1 == 2, "Nothing in the data can end the page's scripts");
        Check(html.Contains("api_key=k\\u0026v=\\u003C/script\\u003E", StringComparison.Ordinal), "The style URL is embedded JSON-escaped");
        Check(!html.Contains("alert(1)", StringComparison.Ordinal), "The page needs no title");
        Check(html.Contains("\"latitude\":50.4501", StringComparison.Ordinal) && html.Contains("\"longitude\":30.5241", StringComparison.Ordinal),
            "The pin is at the point");
        Check(html.Contains("#121211", StringComparison.Ordinal)
            && TaoMapPage.Html(location, "https://tiles.example/style.json", dark: false).Contains("#F3EFE7", StringComparison.Ordinal),
            "The page follows the theme");
    }

    private static async Task StoresLocationsAsync()
    {
        var path = Path.Combine(Path.GetTempPath(), $"tao-location-smoke-{Guid.NewGuid():N}.db");
        try
        {
            var store = new TaoLocalStore(path);
            await store.InitializeAsync();
            await store.InitializeAsync();
            await store.ReplaceRosterAsync([new TaoContact("peer", "Peer", "encryption-key", "signing-key", "person")], []);
            var location = new TaoLocation(50.4501, 30.5241, 12, 1793280000000, "Maidan", "Khreshchatyk St");
            var message = new TaoStoredMessage("located", "peer", "incoming", "📍 50.45010, 30.52410 (±12 m)", 1_790_000_000_000, 1, "received",
                Location: location);
            await store.SaveIncomingAsync(message);
            await store.SaveIncomingAsync(message with { ServerSequence = 2 }); // A history replay.
            await store.SaveIncomingAsync(new TaoStoredMessage("plain", "peer", "incoming", "hi", 1_790_000_000_001, 3, "received"));
            var stored = await store.GetMessagesAsync("peer");
            Check(stored.Single(item => item.MessageId == "located").Location == location, "A location is stored with its message");
            Check(stored.Single(item => item.MessageId == "plain").Location is null, "A message without one has none");

            await store.ApplyDeletionAsync("peer", ["located"]);
            Check(await CountLocationsAsync(path) == 0, "Deleting a message deletes its location");
            await store.SaveIncomingAsync(message with { MessageId = "again", ClientMessageId = "again" });
            Check(await CountLocationsAsync(path) == 1, "Another location is stored");
            await store.ReplaceRosterAsync([], ["peer"]);
            Check(await CountLocationsAsync(path) == 0, "Removing a contact removes its locations");
        }
        finally
        {
            SqliteConnection.ClearAllPools();
            File.Delete(path);
        }
    }

    /** docs/protocol.md "Live locations": the start's end, the updates in seq order, the stop, the hints. */
    private static void ReadsLiveLocations()
    {
        var start = Parse("""
            {"latitude": 50.4501, "longitude": 30.5241, "accuracy_m": 8, "captured_at": 1793280000000,
             "heading_deg": 270, "speed_mps": 1.3, "live": {"until": 1793600000000}}
            """)!;
        Check(start.Live == new TaoLiveLocation(1793280000000 + TaoLiveLocation.MaxDurationMs), "A share never lasts more than a day");
        Check(start.HeadingDeg == 270 && start.SpeedMps == 1.3, "Heading and speed are read");
        Check(start.IsLive(1793280000000) && !start.IsLive(1793280000000 + TaoLiveLocation.MaxDurationMs), "Live until its end");
        Check(Parse("""{"latitude": 1, "longitude": 2, "live": {"until": "soon"}}""")!.Live is null, "A broken live is an ordinary location");
        Check(Parse("""{"latitude": 1, "longitude": 2, "heading_deg": 360, "speed_mps": -1, "stationary": "yes"}""")
            is { HeadingDeg: null, SpeedMps: null, Stationary: null }, "Bad motion reads as absent");
        Check(start.Preview == TaoText.Get("live_fallback"), "A live location previews as one, never its point");
        Check(start.Forwarded() is { Live: null, HeadingDeg: null, SpeedMps: null } forwarded && forwarded.Latitude == 50.4501,
            "A forward is the point alone");
        var kept = start with { Live = new TaoLiveLocation(1793283600000, 4, true) };
        Check(TaoLocation.FromJson(kept.ToJson()) is { Live: { Seq: 4, Stopped: true } }, "The device's record is kept with the message");
        Check(!new TaoLocation(1, 2, Live: new TaoLiveLocation(5)).ToJson().Contains("seq", StringComparison.Ordinal),
            "A start goes out without the device's record");

        string Update(long? seq, string state, double latitude = 50.46) =>
            "{\"version\":\"v1\",\"kind\":\"tao-silence-location\",\"target_client_message_id\":\"live-1\","
            + (seq is { } n ? $"\"seq\":{n}," : "") + $"\"state\":\"{state}\",\"location\":{{\"latitude\":"
            + latitude.ToString(System.Globalization.CultureInfo.InvariantCulture) + ",\"longitude\":30.53}}";
        var second = TaoLocationUpdate.Read(Update(2, "update", 50.47))!;
        var moved = TaoLiveLocation.Applying(second, start)!;
        Check(moved.Latitude == 50.47 && moved.Live is { Seq: 2, Stopped: false } && moved.Live.Until == start.Live!.Until, "An update moves the point");
        Check(TaoLiveLocation.Applying(TaoLocationUpdate.Read(Update(1, "update"))!, moved) is null, "An older seq is dropped");
        var stopped = TaoLiveLocation.Applying(TaoLocationUpdate.Read("""{"version":"v1","kind":"tao-silence-location","target_client_message_id":"live-1","state":"stopped"}""")!, moved)!;
        Check(stopped.Live is { Stopped: true } && stopped.Latitude == 50.47, "The stop keeps the last point");
        Check(TaoLiveLocation.Applying(second, stopped) is null && TaoLiveLocation.Applying(second, start.Forwarded()) is null,
            "Nothing moves a stopped share or an ordinary location");
        Check(TaoLocationUpdate.Read(Update(null, "update")) is null && TaoLocationUpdate.Read(Update(3, "paused")) is null
            && TaoLocationUpdate.Read("""{"version":"v1","kind":"tao-silence-location","target_client_message_id":"l","seq":1,"state":"update"}""") is null,
            "An update a receiver cannot apply is none");

        var updateEnvelope = TaoDeletionKeys.Attach("{}", Update(3, "update"));
        Check(updateEnvelope.Contains("\"target_client_message_id\":\"live-1\"", StringComparison.Ordinal)
            && updateEnvelope.Contains("\"supersede\":\"location\"", StringComparison.Ordinal), "An update supersedes the earlier ones");
        var stopEnvelope = TaoDeletionKeys.Attach("{}", TaoLocationUpdate.StopPayload("live-1", 4, "peer"));
        Check(stopEnvelope.Contains("\"target_client_message_id\":\"live-1\"", StringComparison.Ordinal)
            && !stopEnvelope.Contains("supersede", StringComparison.Ordinal), "A stop keeps the last update beside it");
        Check(TaoLocationUpdate.Read(TaoLocationUpdate.StopPayload("live-1", 4, null)) is { Stopped: true, Seq: 4, Target: "live-1" },
            "The stop this device sends reads back");
    }

    private static async Task StoresLiveLocationsAsync()
    {
        var path = Path.Combine(Path.GetTempPath(), $"tao-live-location-smoke-{Guid.NewGuid():N}.db");
        try
        {
            var store = new TaoLocalStore(path);
            await store.InitializeAsync();
            await store.ReplaceRosterAsync([new TaoContact("peer", "Peer", "encryption-key", "signing-key", "person")], []);
            var now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
            var start = new TaoLocation(50.4501, 30.5241, CapturedAt: now, Live: new TaoLiveLocation(now + 3_600_000));
            await store.SaveIncomingAsync(new TaoStoredMessage("live-1", "peer", "incoming", "📍 Live location: 50.45010, 30.52410",
                1_790_000_000_000, 1, "received", ClientMessageId: "live-1", Location: start));
            TaoLocationUpdate Move(long seq, double latitude) => new("live-1", seq, false, new TaoLocation(latitude, 30.53, CapturedAt: now));
            Check(await store.ApplyLiveLocationAsync("peer", "incoming", Move(2, 50.47)), "The author's update applies");
            Check(!await store.ApplyLiveLocationAsync("peer", "incoming", Move(1, 50.46)), "An older one does not");
            Check(!await store.ApplyLiveLocationAsync("peer", "outgoing", Move(5, 50.48)), "Nobody else moves the peer's share");
            var row = (await store.GetMessagesAsync("peer")).Single();
            Check(row.Location is { Latitude: 50.47, Live: { Seq: 2, Stopped: false } }, "The card shows the newest point");
            Check(await store.ApplyLiveLocationAsync("peer", "incoming", new TaoLocationUpdate("live-1", null, true, null)), "The stop applies");
            row = (await store.GetMessagesAsync("peer")).Single();
            Check(row.Location is { Latitude: 50.47, Live.Stopped: true } && !row.Location.IsLive(now), "A stopped share is over");
            Check(!await store.ApplyLiveLocationAsync("peer", "incoming", Move(3, 50.49)), "Nothing after the stop");
        }
        finally
        {
            SqliteConnection.ClearAllPools();
            File.Delete(path);
        }
    }

    private static async Task FetchesMapConfigAsync(TaoIdentityHandle identity)
    {
        const string config = """{"style_url":"https://tiles.example/light.json?api_key=secret","dark_style_url":"https://tiles.example/dark.json?api_key=secret"}""";
        var now = DateTimeOffset.FromUnixTimeSeconds(1_790_000_000);

        var plain = new MapsHandler(advertise: false, HttpStatusCode.OK, config);
        using (var client = new TaoServerClient("https://broker.invalid", identity, "maps-test", plain))
        {
            Check(await client.GetMapConfigAsync(now) is null, "A server that does not advertise maps draws none");
            Check(plain.Paths.SequenceEqual(["/v1/server-info"]), "Without the capability the config is not asked for");
        }

        var maps = new MapsHandler(advertise: true, HttpStatusCode.OK, config);
        using (var client = new TaoServerClient("https://broker.invalid", identity, "maps-test", maps))
        {
            var fetched = await client.GetMapConfigAsync(now);
            Check(fetched?.Style(true) == "https://tiles.example/dark.json?api_key=secret", "The advertised config is read");
            Check(maps.Paths.SequenceEqual(["/v1/server-info", "/v1/maps/config"]), "server-info, then the signed config request");
            Check(await client.GetMapConfigAsync(now.AddHours(23)) == fetched && maps.Paths.Count == 2, "The config is kept for a day");
            Check(await client.GetMapConfigAsync(now.AddHours(25)) == fetched && maps.Paths.Count == 4, "but not longer");
        }

        var missing = new MapsHandler(advertise: true, HttpStatusCode.NotFound, """{"detail":"maps are not configured"}""");
        using (var client = new TaoServerClient("https://broker.invalid", identity, "maps-test", missing))
        {
            Check(await client.GetMapConfigAsync(now) is null, "404: no maps");
            Check(await client.GetMapConfigAsync(now.AddMinutes(30)) is null && missing.Paths.Count == 2, "No maps is kept for a while");
            _ = await client.GetMapConfigAsync(now.AddMinutes(61));
            Check(missing.Paths.Count == 4, "A server that starts drawing maps is noticed within an hour");
        }

        var failing = new MapsHandler(advertise: true, HttpStatusCode.InternalServerError, config);
        using (var client = new TaoServerClient("https://broker.invalid", identity, "maps-test", failing))
        {
            try
            {
                _ = await client.GetMapConfigAsync(now);
                throw new InvalidOperationException("A failing config request must throw");
            }
            catch (HttpRequestException error)
            {
                Check(!error.Message.Contains("secret", StringComparison.Ordinal), "An error never carries the map URLs");
            }
            failing.Status = HttpStatusCode.OK;
            Check(await client.GetMapConfigAsync(now) is not null, "A failure is not cached");
        }
    }

    private sealed class MapsHandler(bool advertise, HttpStatusCode status, string config) : HttpMessageHandler
    {
        internal readonly List<string> Paths = [];
        internal HttpStatusCode Status = status;

        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            if (!request.Headers.Contains("x-tao-signature")) throw new InvalidOperationException("Map requests must be signed");
            var path = request.RequestUri!.AbsolutePath;
            Paths.Add(path);
            var (code, body) = path switch
            {
                "/v1/server-info" => (HttpStatusCode.OK, advertise ? """{"capabilities":["message-delete","maps"]}""" : """{"capabilities":["message-delete"]}"""),
                "/v1/maps/config" => (Status, config),
                _ => throw new InvalidOperationException($"Unexpected request {path}")
            };
            return Task.FromResult(new HttpResponseMessage(code) { Content = new StringContent(body, Encoding.UTF8, "application/json") });
        }
    }

    private static async Task<long> CountLocationsAsync(string path)
    {
        await using var connection = new SqliteConnection($"Data Source={path}");
        await connection.OpenAsync();
        await using var command = connection.CreateCommand();
        command.CommandText = "SELECT count(*) FROM message_locations;";
        return (long)(await command.ExecuteScalarAsync())!;
    }

    private static TaoLocation? Parse(string json)
    {
        using var document = JsonDocument.Parse(json);
        return TaoLocation.Read(document.RootElement);
    }

    private static TaoMapConfig? ReadConfig(string json)
    {
        using var document = JsonDocument.Parse(json);
        return TaoMapConfig.Read(document.RootElement);
    }

    private static void Check(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException(message);
    }
}
