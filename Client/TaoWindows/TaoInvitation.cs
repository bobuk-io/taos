namespace TaoWindows;

/**
 * docs/client.md "Registration by invitation", "The server's address": an invitation arrives as the app link
 * taos://invite?server=&lt;url&gt;&amp;code=&lt;code&gt; (a Baukode or the landing page's button) or the landing page's own
 * link https://&lt;server&gt;/invite/&lt;code&gt;, and sets the server as well as the code. A bare code names no server, and
 * Windows never has one waiting for it (its first run registers only from a link), so it says invite_need_link; a
 * server that is not an https origin says invite_https_only.
 */
internal sealed record TaoInvitation(string Server, string Code)
{
    internal static TaoInvitation Parse(string input)
    {
        var text = input.Trim();
        if (!Uri.TryCreate(text, UriKind.Absolute, out var link) || link.Scheme is not ("taos" or "https" or "http"))
            throw new ArgumentException(TaoText.Get("invite_need_link"));
        string server, code;
        if (link.Scheme == "taos")
        {
            if (!link.Host.Equals("invite", StringComparison.OrdinalIgnoreCase)) throw new ArgumentException(TaoText.Get("invite_need_link"));
            var query = link.Query.TrimStart('?').Split('&', StringSplitOptions.RemoveEmptyEntries)
                .Select(part => part.Split('=', 2))
                .GroupBy(part => Uri.UnescapeDataString(part[0]))
                .ToDictionary(group => group.Key, group => group.First() is { Length: 2 } pair ? Uri.UnescapeDataString(pair[1]) : "");
            server = query.GetValueOrDefault("server") ?? throw new ArgumentException(TaoText.Get("invite_need_link"));
            code = query.GetValueOrDefault("code") ?? "";
        }
        else
        {
            // The landing page lives at the broker's root: <origin>/invite/<code>, nothing before it.
            const string prefix = "/invite/";
            if (!link.AbsolutePath.StartsWith(prefix, StringComparison.Ordinal) || link.Query.Length > 0 || link.Fragment.Length > 0)
                throw new ArgumentException(TaoText.Get("invite_need_link"));
            server = link.GetLeftPart(UriPartial.Authority);
            code = Uri.UnescapeDataString(link.AbsolutePath[prefix.Length..].TrimEnd('/'));
        }
        var origin = TaoServerAddress.Normalize(server) ?? throw new ArgumentException(TaoText.Get("invite_https_only"));
        if (code.Length != 20 || !code.All(char.IsAsciiLetterOrDigit)) throw new ArgumentException(TaoText.Get("invite_code_shape"));
        return new(origin, code);
    }
}
