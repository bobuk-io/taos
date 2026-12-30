using System.Net;
using System.Text;
using TaoWindows;

/** docs/client.md "The new-version notice (Windows)": when it is asked for, what is sent and when it shows. */
internal static class TaoUpdateNoticeTests
{
    // Not a real token: thirty-two characters of the kind one has.
    private static readonly string Token = new('x', 32);

    internal static async Task RunAsync()
    {
        Check(TaoUpdateSource.OfThisBuild() is null, "a test build asks nobody");
        var source = TaoUpdateSource.From("https://page.example/download/windows/", Token) ?? throw new InvalidOperationException("source");
        Check(source.Latest.AbsoluteUri == "https://page.example/download/windows/latest" && source.Page.AbsoluteUri == "https://page.example/download", "addresses");
        Check(!source.ToString().Contains(Token, StringComparison.Ordinal), "the token is not printed");
        foreach (var (url, token) in new (string?, string?)[]
        {
            (null, Token), ("", Token), ("https://page.example/download/windows", null), ("https://page.example/download/windows", "short"),
            ("https://page.example/download/windows", Token + "\n"), ("http://page.example/download/windows", Token),
            ("https://page.example/download/android", Token), ("https://page.example/download/windows?x=1", Token),
        }) Check(TaoUpdateSource.From(url, token) is null, "no notice from " + url);

        Check(TaoAppVersion.Parse("1.0.0+20261228-101500.a1b2c3d") is { Version: "1.0.0", Build: "20261228-101500", Display: "1.0.0 (20261228-101500)" }, "this build");
        Check(TaoAppVersion.Parse("1.0.0") is { Build: null } && TaoAppVersion.Parse("1.0.0+a1b2c3d") is { Build: null } && TaoAppVersion.Parse(null) is { Build: null }, "a build without a stamp");

        var release = TaoRelease.Parse("""{"platform":"windows","version":"1.0.0","build":"20261229-080000","size":1}"""u8) ?? throw new InvalidOperationException("release");
        Check(release.IsNewerThan("20261228-101500") && !release.IsNewerThan("20261229-080000") && !release.IsNewerThan("20261230-000000") && !release.IsNewerThan(null), "newer only");
        Check(new TaoRelease("", "20261229080000").IsNewerThan("20261228-101500"), "with or without the dash");
        foreach (var body in new[] { "", "[]", "{}", """{"build":5}""", """{"build":"next"}""", "<html>" }) Check(TaoRelease.Parse(Encoding.UTF8.GetBytes(body)) is null, "not a release: " + body);

        var page = new Page();
        var check = new TaoUpdateCheck(page);
        Check(await check.LatestAsync(source) is { Build: "20261229-080000" }, "asked");
        Check(page.Asked is { } asked && asked.RequestUri == source.Latest && asked.Headers.Authorization?.Scheme == "Bearer"
            && asked.Headers.Select(header => header.Key).SequenceEqual(new[] { "Authorization" }) && asked.Content is null, "nothing but the token is sent");
        page.Status = HttpStatusCode.Redirect;
        Check(await check.LatestAsync(source) is null, "a redirect is no answer");
        page.Status = HttpStatusCode.Unauthorized;
        Check(await check.LatestAsync(source) is null, "a refusal is no answer");
        page.Fails = true;
        Check(await check.LatestAsync(source) is null, "no network is no answer");
        Console.WriteLine("New-version notice: address, token rules, request and comparison passed.");
    }

    private sealed class Page : HttpMessageHandler
    {
        internal HttpStatusCode Status = HttpStatusCode.OK;
        internal bool Fails;
        internal HttpRequestMessage? Asked;

        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            if (Fails) throw new HttpRequestException("no network");
            Asked = request;
            return Task.FromResult(new HttpResponseMessage(Status) { Content = new StringContent("""{"version":"1.0.0","build":"20261229-080000"}""") });
        }
    }

    private static void Check(bool condition, string what)
    {
        if (!condition) throw new InvalidOperationException("New-version notice: " + what);
    }
}
