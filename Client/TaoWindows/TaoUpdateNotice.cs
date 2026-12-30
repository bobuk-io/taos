using System.Net;
using System.Net.Http.Headers;
using System.Reflection;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace TaoWindows;

/**
 * docs/client.md "The new-version notice (Windows)": a build made with a token knows the
 * download page and asks it which build is published. A newer one is only said; the browser opens the page, and nothing is
 * downloaded or run by the client. A build without the address or the token never asks.
 */
internal sealed partial record TaoUpdateSource(Uri Latest, Uri Page, string Token)
{
    /** The assembly metadata the project file writes from the build's environment. */
    internal const string UrlKey = "TaoUpdateUrl";
    internal const string TokenKey = "TaoUpdateToken";
    /** The download page's token is at least 32 characters. */
    private const int MinimumTokenLength = 32;

    /** Never the token, whatever prints a record. */
    public override string ToString() => Latest.ToString();

    /** …/download/windows and its token; null for anything incomplete, and then there is no notice. */
    internal static TaoUpdateSource? From(string? url, string? token)
    {
        if (url is null || token is null || token.Length < MinimumTokenLength || !TokenCharacters().IsMatch(token)) return null;
        var trimmed = url.Trim().TrimEnd('/');
        if (!Uri.TryCreate(trimmed, UriKind.Absolute, out var platform) || platform.Scheme != "https" || platform.UserInfo.Length > 0
            || platform.Query.Length > 0 || platform.Fragment.Length > 0 || !platform.AbsolutePath.EndsWith("/windows", StringComparison.Ordinal)) return null;
        return new TaoUpdateSource(new Uri(trimmed + "/latest"), new Uri(trimmed[..^"/windows".Length]), token);
    }

    internal static TaoUpdateSource? OfThisBuild()
    {
        var metadata = typeof(TaoUpdateSource).Assembly.GetCustomAttributes<AssemblyMetadataAttribute>().ToList();
        string? Value(string key) => metadata.FirstOrDefault(item => item.Key == key)?.Value;
        return From(Value(UrlKey), Value(TokenKey));
    }

    [GeneratedRegex(@"\A[A-Za-z0-9._~+/=-]+\z")] private static partial Regex TokenCharacters();
}

/** What GET /download/windows/latest says is published. */
internal sealed partial record TaoRelease(string Version, string Build)
{
    internal static TaoRelease? Parse(ReadOnlySpan<byte> json)
    {
        try
        {
            var reader = new Utf8JsonReader(json);
            using var document = JsonDocument.ParseValue(ref reader);
            var root = document.RootElement;
            if (root.ValueKind != JsonValueKind.Object || !root.TryGetProperty("build", out var build) || build.ValueKind != JsonValueKind.String
                || Stamp(build.GetString()) is null) return null;
            var version = root.TryGetProperty("version", out var named) && named.ValueKind == JsonValueKind.String ? named.GetString()! : "";
            return new TaoRelease(VersionCharacters().IsMatch(version) ? version : "", build.GetString()!);
        }
        catch (JsonException) { return null; }
    }

    /** Later than this build; both are the UTC moment of the build, 20261228-101500 or without the dash. */
    internal bool IsNewerThan(string? own) => Stamp(Build) is { } published && Stamp(own) is { } mine && string.CompareOrdinal(published, mine) > 0;

    private static string? Stamp(string? build)
    {
        if (build is null) return null;
        var digits = build.Replace("-", "", StringComparison.Ordinal);
        return digits.Length == 14 && digits.All(char.IsAsciiDigit) ? digits : null;
    }

    [GeneratedRegex(@"\A[0-9A-Za-z._+-]{1,32}\z")] private static partial Regex VersionCharacters();
}

/** This build as publish-portable.ps1 stamped it: "1.0.0+20261228-101500.a1b2c3d". */
internal sealed partial record TaoAppVersion(string Version, string? Build)
{
    internal static TaoAppVersion Current { get; } =
        Parse(typeof(TaoAppVersion).Assembly.GetCustomAttribute<AssemblyInformationalVersionAttribute>()?.InformationalVersion);

    internal static TaoAppVersion Parse(string? informational)
    {
        if (string.IsNullOrEmpty(informational)) return new("?", null);
        var parts = informational.Split('+', 2);
        var stamp = parts.Length == 2 ? BuildStamp().Match(parts[1]) : Match.Empty;
        return new(parts[0], stamp.Success ? stamp.Groups[1].Value : null);
    }

    /** "1.0.0 (20261228-101500)". */
    internal string Display => Build is null ? Version : $"{Version} ({Build})";

    [GeneratedRegex(@"\A(\d{8}-\d{6})(\.|\z)")] private static partial Regex BuildStamp();
}

/** One question to the download page. It carries the build's token and nothing of the person, the account or this PC. */
internal sealed class TaoUpdateCheck(HttpMessageHandler? handler = null)
{
    internal static readonly TimeSpan Interval = TimeSpan.FromHours(6);
    /** After a check that got no answer. */
    internal static readonly TimeSpan Retry = TimeSpan.FromMinutes(30);
    private const int AnswerLimit = 16 * 1024;

    // No redirect: the token goes to the page it was made for and nowhere else.
    private readonly HttpClient _http = new(handler ?? new SocketsHttpHandler { AllowAutoRedirect = false, UseCookies = false })
    {
        Timeout = TimeSpan.FromSeconds(15), MaxResponseContentBufferSize = AnswerLimit,
    };

    /** Null when the page could not be asked or said something else. */
    internal async Task<TaoRelease?> LatestAsync(TaoUpdateSource source, CancellationToken cancellationToken = default)
    {
        try
        {
            using var request = new HttpRequestMessage(HttpMethod.Get, source.Latest);
            request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", source.Token);
            using var response = await _http.SendAsync(request, cancellationToken);
            return response.StatusCode == HttpStatusCode.OK ? TaoRelease.Parse(await response.Content.ReadAsByteArrayAsync(cancellationToken)) : null;
        }
        catch (Exception error) when (error is HttpRequestException or TaskCanceledException or IOException) { return null; }
    }
}
