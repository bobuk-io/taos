using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace TaoWindows;

/**
 * docs/client.md "The fetcher": connections for what a message names. The name is resolved here, every address it has must
 * be public, and the connection goes to one of those checked addresses — it is never resolved again in between.
 */
internal static class TaoGuardedConnection
{
    /** No cookies, credentials, proxy, tracing headers or redirects of its own. */
    internal static SocketsHttpHandler Handler() => new()
    {
        AllowAutoRedirect = false,
        UseCookies = false,
        UseProxy = false, // A proxy would resolve the name itself, past the check.
        Credentials = null,
        PreAuthenticate = false,
        ActivityHeadersPropagator = null,
        AutomaticDecompression = DecompressionMethods.All,
        ConnectTimeout = TimeSpan.FromSeconds(8),
        PooledConnectionLifetime = TimeSpan.FromSeconds(30),
        ConnectCallback = async (context, cancellationToken) =>
            await ConnectAsync(context.DnsEndPoint.Host, context.DnsEndPoint.Port, Dns.GetHostAddressesAsync, OpenAsync, cancellationToken),
    };

    internal static async Task<Stream> ConnectAsync(string host, int port, Func<string, CancellationToken, Task<IPAddress[]>> resolve,
        Func<IPEndPoint, CancellationToken, Task<Stream>> open, CancellationToken cancellationToken)
    {
        if (port != 443) throw new HttpRequestException("Only the default https port is fetched from.");
        var addresses = await resolve(host, cancellationToken);
        if (addresses.Length == 0 || !addresses.All(TaoPublicAddress.IsPublic)) throw new HttpRequestException("The host has an address that is not public.");
        Exception? failure = null;
        foreach (var address in addresses)
        {
            try { return await open(new IPEndPoint(address, port), cancellationToken); }
            catch (Exception error) when (error is SocketException or IOException) { failure = error; }
        }
        throw new HttpRequestException("The host did not answer.", failure);
    }

    private static async Task<Stream> OpenAsync(IPEndPoint address, CancellationToken cancellationToken)
    {
        var socket = new Socket(address.AddressFamily, SocketType.Stream, ProtocolType.Tcp) { NoDelay = true };
        try
        {
            await socket.ConnectAsync(address, cancellationToken);
            return new NetworkStream(socket, ownsSocket: true);
        }
        catch
        {
            socket.Dispose();
            throw;
        }
    }
}

/** A picture made smaller: its JPEG bytes and size. */
internal sealed record TaoPreviewPicture(byte[] Jpeg, int Width, int Height);

/** Pages, video titles and pictures for link previews, under one set of limits. Runs off the UI thread. */
internal sealed partial class TaoLinkPreviewFetcher(HttpMessageHandler handler, Func<byte[], uint, Task<TaoPreviewPicture?>> shrink) : IDisposable
{
    internal const string UserAgent = "Mozilla/5.0 (compatible; TaoS-LinkPreview)";
    internal const int PageLimit = 512 * 1024;
    internal const int ImageLimit = 5 * 1024 * 1024;
    private const int MostRedirects = 5;
    private static readonly TimeSpan Patience = TimeSpan.FromSeconds(8);
    internal static readonly IReadOnlySet<string> ConsentHosts = new HashSet<string>(StringComparer.Ordinal)
        { "consent.youtube.com", "consent.google.com", "consent.yahoo.com", "guce.yahoo.com", "consent.tiktok.com" };

    private readonly HttpMessageInvoker _http = new(handler, disposeHandler: true);

    private sealed record Answer(byte[] Data, string MediaType, string? Charset, Uri Page, bool Consent = false);

    [GeneratedRegex("<meta[^>]+charset\\s*=\\s*[\"']?\\s*([A-Za-z0-9_:.-]+)", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant)]
    private static partial Regex MetaCharset();

    /** Only the caller's own cancellation is thrown; whatever the site did wrong is a failed preview. */
    internal async Task<TaoLinkPreview> FetchAsync(string url, string language, long nowMs, Action pictureComing, CancellationToken cancellationToken)
    {
        var preview = new TaoLinkPreview(url, nowMs);
        if (TaoYouTubeLink.Parse(url) is { } video)
        {
            preview = preview with { YouTubeId = video.Id };
            var about = "https://www.youtube.com/oembed?format=json&url=https://www.youtube.com/watch?v=" + video.Id;
            var (answer, refused) = await GetAsync(about, "application/json", language, 64 * 1024, page: false, cancellationToken);
            if (answer is null)
                return refused ? preview with { Unavailable = true } : preview with { Failed = true };
            var (title, author) = OEmbed(answer.Data);
            preview = preview with { Title = title, Author = author };
            return await WithPictureAsync(preview, $"https://i.ytimg.com/vi/{video.Id}/mqdefault.jpg", language, pictureComing, cancellationToken);
        }
        var (found, _) = await GetAsync(url, "text/html,application/xhtml+xml", language, PageLimit, page: true, cancellationToken);
        if (found is null) return preview with { Failed = true };
        if (found.Consent || found.MediaType is not ("text/html" or "application/xhtml+xml")) return preview with { DomainOnly = true };
        var fields = TaoLinkPreviewHtml.Parse(Text(found), found.Page);
        preview = preview with { Title = fields.Title, Description = fields.Description };
        return fields.Image is { } image ? await WithPictureAsync(preview, image, language, pictureComing, cancellationToken) : preview;
    }

    /** docs/client.md "Inline images": a remote picture of a message the person tapped, made again here; null when anything refuses it. */
    internal async Task<byte[]?> PictureAsync(string url, string language, CancellationToken cancellationToken)
    {
        var (answer, _) = await GetAsync(url, "image/*", language, ImageLimit, page: false, cancellationToken);
        return answer is { } picture && IsImage(picture) ? (await ShrinkAsync(picture.Data, 1600))?.Jpeg : null;
    }

    private async Task<TaoLinkPreview> WithPictureAsync(TaoLinkPreview preview, string url, string language, Action pictureComing, CancellationToken cancellationToken)
    {
        pictureComing();
        var (answer, _) = await GetAsync(url, "image/*", language, ImageLimit, page: false, cancellationToken);
        if (answer is null || !IsImage(answer) || await ShrinkAsync(answer.Data, 600) is not { } picture) return preview;
        return preview with { Image = picture.Jpeg, ImageWidth = picture.Width, ImageHeight = picture.Height };
    }

    private static bool IsImage(Answer answer) => answer.MediaType.StartsWith("image/", StringComparison.Ordinal);

    private async Task<TaoPreviewPicture?> ShrinkAsync(byte[] data, uint side)
    {
        try { return await shrink(data, side); }
        catch (Exception) { return null; } // Not a picture Windows can read.
    }

    private static (string? Title, string? Author) OEmbed(byte[] data)
    {
        try
        {
            using var document = JsonDocument.Parse(data);
            string? Field(string name) => document.RootElement.ValueKind == JsonValueKind.Object
                && document.RootElement.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.String ? value.GetString() : null;
            return (TaoLinkPreviewHtml.Clean(Field("title"), 200), TaoLinkPreviewHtml.Clean(Field("author_name"), 100));
        }
        catch (JsonException) { return (null, null); }
    }

    /**
     * Up to <paramref name="limit"/> bytes, through at most five redirects, each to a link that itself qualifies. A page is
     * read up to `</head>` or the limit; anything else over the limit is refused. Refused is true for 401 and 404.
     */
    private async Task<(Answer? Answer, bool Refused)> GetAsync(string url, string accept, string language, int limit, bool page, CancellationToken cancellationToken)
    {
        using var patience = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        patience.CancelAfter(Patience);
        try
        {
            for (var hop = 0; hop <= MostRedirects; hop++)
            {
                if (!TaoLinkCandidate.Qualifies(url) || !Uri.TryCreate(url, UriKind.Absolute, out var address) || address.HostNameType != UriHostNameType.Dns) return (null, false);
                using var request = new HttpRequestMessage(HttpMethod.Get, address);
                request.Headers.TryAddWithoutValidation("User-Agent", UserAgent);
                request.Headers.TryAddWithoutValidation("Accept", accept);
                request.Headers.TryAddWithoutValidation("Accept-Language", language);
                using var response = await _http.SendAsync(request, patience.Token);
                if ((int)response.StatusCode is 301 or 302 or 303 or 307 or 308)
                {
                    if (response.Headers.Location is not { } location) return (null, false);
                    var next = new Uri(address, location);
                    if (ConsentHosts.Contains(next.Host.ToLowerInvariant())) return (new([], "text/html", null, next, Consent: true), false);
                    url = next.AbsoluteUri;
                    continue;
                }
                if (!response.IsSuccessStatusCode) return (null, response.StatusCode is HttpStatusCode.Unauthorized or HttpStatusCode.NotFound);
                if (!page && response.Content.Headers.ContentLength > limit) return (null, false);
                if (await ReadAsync(response.Content, limit, page, patience.Token) is not { } data) return (null, false);
                var type = response.Content.Headers.ContentType;
                return (new(data, type?.MediaType?.ToLowerInvariant() ?? "", type?.CharSet?.Trim('"'), address), false);
            }
            return (null, false);
        }
        catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested) { throw; }
        catch (Exception error) when (error is HttpRequestException or IOException or OperationCanceledException or UriFormatException
            or InvalidDataException or InvalidOperationException or System.Security.Authentication.AuthenticationException) { return (null, false); }
    }

    private static async Task<byte[]?> ReadAsync(HttpContent content, int limit, bool page, CancellationToken cancellationToken)
    {
        await using var stream = await content.ReadAsStreamAsync(cancellationToken);
        using var data = new MemoryStream();
        var buffer = new byte[16 * 1024];
        while (true)
        {
            var read = await stream.ReadAsync(buffer, cancellationToken);
            if (read == 0) return data.ToArray();
            if (data.Length + read > limit)
            {
                if (!page) return null;
                data.Write(buffer, 0, (int)(limit - data.Length));
                return data.ToArray();
            }
            var from = (int)Math.Max(0, data.Length - 8);
            data.Write(buffer, 0, read);
            if (page && Encoding.Latin1.GetString(data.GetBuffer(), from, (int)data.Length - from).Contains("</head>", StringComparison.OrdinalIgnoreCase)) return data.ToArray();
        }
    }

    /** The page's text by `Content-Type`'s charset, else its own `meta charset`, else UTF-8. */
    private static string Text(Answer answer)
    {
        var named = answer.Charset ?? (MetaCharset().Match(Encoding.Latin1.GetString(answer.Data, 0, Math.Min(answer.Data.Length, 4096))) is { Success: true } match
            ? match.Groups[1].Value : null);
        if (named is not null)
        {
            try
            {
                Encoding.RegisterProvider(CodePagesEncodingProvider.Instance);
                return Encoding.GetEncoding(named).GetString(answer.Data);
            }
            catch (Exception error) when (error is ArgumentException or NotSupportedException) { }
        }
        return Encoding.UTF8.GetString(answer.Data);
    }

    public void Dispose() => _http.Dispose();
}
