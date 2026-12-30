namespace TaoWindows;

/**
 * docs/client.md "Local data", "API requests": the broker's API is reached through a handler that
 * keeps no cookies and never follows a redirect — a 3xx is the answer, so a signed request's signature and body never
 * reach another host or path. .NET's HttpClient keeps no response cache of its own.
 */
internal static class TaoApiHttp
{
    internal static HttpClientHandler NewHandler() => new() { AllowAutoRedirect = false, UseCookies = false };
}
