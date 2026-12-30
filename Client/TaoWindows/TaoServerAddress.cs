using System.Linq;
using System.Reflection;

namespace TaoWindows;

/**
 * docs/client.md "The server's address" on Windows. No server is built in: an invitation or a transfer brings it, and
 * the broker's public_url moves it afterwards. An address is an https origin; plain http only for this machine
 * (localhost, 127.0.0.1, [::1]) — the development stack and the tray check's loopback broker. The Android emulator's
 * 10.0.2.2, which tao-core also takes, means nothing on a PC and is refused.
 */
internal static class TaoServerAddress
{
    /**
     * The default server of the publisher's own early builds (TAO_FORMER_SERVER_URL of the build; null without it): an
     * install that has an account but no stored address relied on it, and gets it written once ("Existing installs").
     */
    internal static string? FormerDefault => Assembly.GetExecutingAssembly()
        .GetCustomAttributes<AssemblyMetadataAttribute>()
        .FirstOrDefault(entry => entry.Key == "TaoFormerServerUrl")?.Value is { Length: > 0 } value ? value : null;

    /** <paramref name="value"/> as a normalized origin this client connects to, or null. */
    internal static string? Normalize(string? value)
    {
        if (string.IsNullOrWhiteSpace(value) || value.Length > 2048) return null;
        var origin = TaoCore.NormalizeServerOrigin(value);
        if (origin is null) return null;
        if (origin.StartsWith("https://", StringComparison.Ordinal)) return origin;
        var host = new Uri(origin).Host.Trim('[', ']');
        return host is "localhost" or "127.0.0.1" or "::1" ? origin : null;
    }

    /** Whether two addresses name the same server once normalized; an address that is no origin matches nothing. */
    internal static bool Same(string? first, string? second) =>
        Normalize(first) is { } a && Normalize(second) is { } b && string.Equals(a, b, StringComparison.Ordinal);

    /** "chat.example.org" or "localhost:8787": what "Server: <host>" shows. */
    internal static string Host(string origin) => Uri.TryCreate(origin, UriKind.Absolute, out var uri) ? uri.Authority : origin;
}
