using System.Net;
using System.Reflection;
using System.Text;
using System.Text.Json;
using TaoWindows;

/** docs/client.md "Link previews", "Account settings": the shared vectors, the guarded fetcher and what is kept. */
internal static class TaoLinkPreviewTests
{
    internal static async Task RunAsync()
    {
        Vectors();
        Settings();
        await ConnectionAsync();
        await FetcherAsync();
        await CenterAsync();
        await StoreAsync();
        Console.WriteLine("Link previews: shared vectors, checked addresses, redirects, limits and the kept previews passed.");
    }

    private static void Vectors()
    {
        using var stream = Assembly.GetExecutingAssembly().GetManifestResourceStream("link_preview.json") ?? throw new InvalidOperationException("link_preview.json is not embedded");
        using var document = JsonDocument.Parse(stream);
        var root = document.RootElement;
        foreach (var row in root.GetProperty("candidates").EnumerateArray())
            Check(TaoLinkCandidate.First(row.GetProperty("text").GetString()!) == row.GetProperty("url").GetString(), "candidate: " + row.GetProperty("name").GetString());
        foreach (var row in root.GetProperty("youtube").EnumerateArray())
        {
            var url = row.GetProperty("url").GetString()!;
            var link = TaoYouTubeLink.Parse(url);
            Check(link?.Id == row.GetProperty("id").GetString(), "video: " + url);
            Check(link?.Start == (row.GetProperty("start").ValueKind == JsonValueKind.Null ? (int?)null : row.GetProperty("start").GetInt32()), "start: " + url);
        }
        foreach (var row in root.GetProperty("html").EnumerateArray())
        {
            var name = row.GetProperty("name").GetString();
            var fields = TaoLinkPreviewHtml.Parse(row.GetProperty("html").GetString()!, new Uri(row.GetProperty("base_url").GetString()!));
            var expect = row.GetProperty("expect");
            Check(fields == new TaoPageFields(expect.GetProperty("title").GetString(), expect.GetProperty("description").GetString(),
                expect.GetProperty("site_name").GetString(), expect.GetProperty("image").GetString()), "html: " + name);
        }
        foreach (var row in root.GetProperty("addresses").EnumerateArray())
            Check(TaoPublicAddress.IsPublic(IPAddress.Parse(row.GetProperty("address").GetString()!)) == row.GetProperty("public").GetBoolean(), "address: " + row.GetProperty("address").GetString());
        Check(TaoLinkPreviewFetcher.ConsentHosts.SetEquals(root.GetProperty("consent_hosts").EnumerateArray().Select(host => host.GetString()!)), "The consent hosts");

        Check(new TaoYouTubeLink("aqz-KE-bpKQ", 90).StartLabel == "1:30" && new TaoYouTubeLink("aqz-KE-bpKQ", 3723).StartLabel == "1:02:03", "Where it starts, in words");
        Check(TaoLinkCandidate.DisplayHost("https://www.example.org/x") == "example.org", "The domain line");
        Check(TaoLinkPreviewPayload.AsksNone("""{"kind":"tao-silence-message","link_preview":false}""")
            && !TaoLinkPreviewPayload.AsksNone("""{"kind":"tao-silence-message","link_preview":"no"}""")
            && !TaoLinkPreviewPayload.AsksNone("""{"kind":"tao-silence-edit","link_preview":false}""")
            && !TaoLinkPreviewPayload.AsksNone("a link_preview in words"), "Only a message's own false counts");
        Check(TaoYouTubePlayer.FrameMayOpen("https://www.youtube-nocookie.com/embed/x") && !TaoYouTubePlayer.FrameMayOpen("https://youtube.com.evil.example/")
            && !TaoYouTubePlayer.FrameMayOpen("http://www.youtube.com/") && !TaoYouTubePlayer.FrameMayOpen("file:///c:/"), "The player's frames");
        Check(TaoYouTubePlayer.Html(new("aqz-KE-bpKQ", 90)).Contains("start:90", StringComparison.Ordinal), "The player starts where the link says");
    }

    private static void Settings()
    {
        var none = new Dictionary<string, TaoSettingEntry>();
        Check(TaoAccountSettings.IsOn(none, TaoAccountSettings.LinkPreviews) && TaoAccountSettings.IsOn(none, TaoAccountSettings.YouTubeInApp)
            && !TaoAccountSettings.IsOn(none, TaoAccountSettings.DelegatePrefix + "bot"), "On until turned off; a delegate is not one until granted");
        var held = new Dictionary<string, TaoSettingEntry> { [TaoAccountSettings.LinkPreviews] = new("true", 5_000, "phone"), ["later"] = new("{\"a\":1}", 7, "phone") };
        held[TaoAccountSettings.LinkPreviews] = TaoAccountSettings.Changed(held, TaoAccountSettings.LinkPreviews, false, 1_000, "pc");
        Check(held[TaoAccountSettings.LinkPreviews] == new TaoSettingEntry("false", 5_001, "pc"), "A change is later than what it replaces");
        Check(TaoAccountSettings.TryRead(TaoAccountSettings.Payload(held), out var settings), "The payload is one of ours");
        var merged = TaoAccountSettings.Merge(none, settings, "pc");
        Check(merged.Count == 2 && !TaoAccountSettings.IsOn(merged, TaoAccountSettings.LinkPreviews) && merged["later"].UpdatedAt == 7, "Every entry goes, unknown ones too");
    }

    private static async Task ConnectionAsync()
    {
        var opened = new List<IPEndPoint>();
        Task<Stream> Open(IPEndPoint address, CancellationToken cancel) { opened.Add(address); return Task.FromResult<Stream>(new MemoryStream()); }
        Task<IPAddress[]> Resolve(string host, CancellationToken cancel) => Task.FromResult(host switch
        {
            "good.example" => new[] { IPAddress.Parse("93.184.215.14") },
            "mixed.example" => [IPAddress.Parse("93.184.215.14"), IPAddress.Parse("192.168.1.1")],
            "inside.example" => [IPAddress.Parse("::ffff:127.0.0.1")],
            _ => [],
        });
        await using (await TaoGuardedConnection.ConnectAsync("good.example", 443, Resolve, Open, default)) { }
        Check(opened.Single().Address.ToString() == "93.184.215.14", "The connection goes to the checked address");
        foreach (var (host, port) in new[] { ("mixed.example", 443), ("inside.example", 443), ("nowhere.example", 443), ("good.example", 80) })
        {
            var refused = false;
            try { await TaoGuardedConnection.ConnectAsync(host, port, Resolve, Open, default); }
            catch (HttpRequestException) { refused = true; }
            Check(refused && opened.Count == 1, "Nothing is opened: " + host);
        }
    }

    private sealed class Site(Func<HttpRequestMessage, HttpResponseMessage> answer) : HttpMessageHandler
    {
        internal readonly List<string> Asked = [];
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            lock (Asked) Asked.Add(request.RequestUri!.AbsoluteUri);
            return Task.FromResult(answer(request));
        }
    }

    private static HttpResponseMessage Page(string html, string type = "text/html") =>
        new(HttpStatusCode.OK) { Content = new StringContent(html, Encoding.UTF8, type) };

    private static HttpResponseMessage To(string location)
    {
        var response = new HttpResponseMessage(HttpStatusCode.Found);
        response.Headers.Location = new Uri(location, UriKind.RelativeOrAbsolute);
        return response;
    }

    private static async Task FetcherAsync()
    {
        var loops = 0;
        var site = new Site(request => request.RequestUri!.AbsoluteUri switch
        {
            "https://example.org/a" => To("/b"),
            "https://example.org/b" => Page("<head><title>Title</title><meta property=\"og:image\" content=\"/i.png\"></head>" + new string('x', 700_000)),
            "https://example.org/i.png" => new HttpResponseMessage(HttpStatusCode.OK) { Content = new ByteArrayContent([1, 2, 3]) { Headers = { ContentType = new("image/png") } } },
            "https://example.org/down" => To("http://example.org/a"),
            "https://example.org/inside" => To("https://192.168.1.1/admin"),
            "https://example.org/wall" => To("https://consent.youtube.com/m"),
            "https://example.org/file" => Page("%PDF", "application/pdf"),
            "https://example.org/big.png" => new HttpResponseMessage(HttpStatusCode.OK) { Content = new ByteArrayContent(new byte[TaoLinkPreviewFetcher.ImageLimit + 1]) { Headers = { ContentType = new("image/png") } } },
            var loop when loop.StartsWith("https://example.org/loop", StringComparison.Ordinal) => To("/loop" + ++loops),
            _ => new HttpResponseMessage(HttpStatusCode.NotFound),
        });
        using var fetcher = new TaoLinkPreviewFetcher(site, (bytes, side) => Task.FromResult<TaoPreviewPicture?>(new(bytes, 30, 20)));
        Task<TaoLinkPreview> Fetch(string url) => fetcher.FetchAsync(url, "en", 1, () => { }, default);

        var preview = await Fetch("https://example.org/a");
        Check(preview is { Title: "Title", Image.Length: 3, ImageWidth: 30, Failed: false } && preview.WideImage && preview.Url == "https://example.org/a", "A page through a redirect, with its picture");
        Check((await Fetch("https://example.org/down")).Failed && (await Fetch("https://example.org/inside")).Failed, "A redirect goes by the same rules");
        Check(!site.Asked.Any(url => url.StartsWith("http://", StringComparison.Ordinal) || url.Contains("192.168", StringComparison.Ordinal)), "And is not followed when it breaks them");
        Check((await Fetch("https://example.org/wall")).DomainOnly && !site.Asked.Any(url => url.Contains("consent", StringComparison.Ordinal)), "A consent wall is not asked");
        Check((await Fetch("https://example.org/file")).DomainOnly, "Not a page: the domain alone");
        Check((await Fetch("https://example.org/loop")).Failed && loops == 6, "Five redirects at most");
        Check(await fetcher.PictureAsync("https://example.org/big.png", "en", default) is null, "A picture over the limit is refused");
        Check((await Fetch("https://youtu.be/aqz-KE-bpKQ")) is { YouTubeId: "aqz-KE-bpKQ", Unavailable: true }, "A video YouTube does not know");
    }

    private static async Task CenterAsync()
    {
        var kept = new Dictionary<string, string>();
        var fetched = 0;
        var gate = new TaskCompletionSource();
        var clock = 1_000L;
        var center = new TaoLinkPreviewCenter(
            key => Task.FromResult(kept.GetValueOrDefault(key)),
            (key, value) => { kept[key] = value; return Task.CompletedTask; },
            () => { kept.Clear(); return Task.CompletedTask; },
            async (url, picture, cancel) => { fetched++; await gate.Task.WaitAsync(cancel); return new TaoLinkPreview(url, clock) { Title = "T" }; },
            address => Task.FromResult<byte[]?>([1]),
            () => clock);
        const string link = "https://example.org/a";
        await center.LoadAsync(link, default);
        Check(fetched == 0 && await center.TapPictureAsync(link) is null, "Nothing is fetched before it is allowed");
        await center.SetAllowedAsync(on: true, historyRead: false);
        Check(!center.Allowed, "Nor before the history was read");
        await center.SetAllowedAsync(on: true, historyRead: true);

        using (var leaving = new CancellationTokenSource())
        {
            var waiting = center.LoadAsync(link, leaving.Token);
            leaving.Cancel();
            await waiting;
        }
        Check(center.Get(link) is null && fetched == 1, "A row that left takes its fetch along");
        var one = center.LoadAsync(link, default);
        var two = center.LoadAsync(link, default);
        gate.SetResult();
        await Task.WhenAll(one, two);
        Check(fetched == 2 && center.Get(link)?.Title == "T" && kept.Count == 1, "Two rows, one fetch");
        await center.LoadAsync(link, default);
        Check(fetched == 2, "Fresh: not asked again");
        clock += 8 * 86_400_000L;
        await center.LoadAsync(link, default);
        Check(fetched == 3, "After a week it is");
        await center.TapPictureAsync("https://example.org/p.png");
        Check(center.TappedPicture("https://example.org/p.png") is not null, "A tapped picture stays for the run");
        await center.SetAllowedAsync(on: false, historyRead: true);
        Check(kept.Count == 0 && center.Get(link) is null && center.TappedPicture("https://example.org/p.png") is null, "Switched off: everything goes");
    }

    private static async Task StoreAsync()
    {
        var path = Path.Combine(Path.GetTempPath(), $"taos-previews-{Guid.NewGuid():N}.db");
        try
        {
            var store = new TaoLocalStore(path);
            await store.InitializeAsync();
            await store.SavePreviewAsync("a", "12345", 1, limit: 10);
            await store.SavePreviewAsync("b", "12345", 2, limit: 10);
            Check(await store.GetPreviewAsync("a", 3) == "12345", "Kept, and used now");
            await store.SavePreviewAsync("c", "12345", 4, limit: 10);
            Check(await store.GetPreviewAsync("b", 5) is null && await store.GetPreviewAsync("a", 5) is not null, "The least recently used goes first");
            await store.ClearPreviewsAsync();
            Check(await store.GetPreviewAsync("c", 6) is null, "Cleared");
            await store.SaveNoPreviewAsync("m");
            await store.SaveNoPreviewAsync("m");
            Check((await store.GetNoPreviewAsync()).SetEquals(["m"]), "Messages that asked for none");
        }
        finally
        {
            Microsoft.Data.Sqlite.SqliteConnection.ClearAllPools();
            File.Delete(path);
        }
    }

    private static void Check(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException(message);
    }
}
