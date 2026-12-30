namespace TaoWindows;

internal abstract record TaoLink
{
    internal sealed record Transfer(string Value) : TaoLink;
    /** docs/protocol.md "Account transfer v2": a rendezvous invitation; tao-core reads its parameters. */
    internal sealed record LinkDevice(string Value) : TaoLink;
    internal sealed record Invite(TaoInvitation Invitation) : TaoLink;
    internal sealed record Bundle(string Code, string? Server = null) : TaoLink
    {
        /**
         * docs/client.md "Several accounts": whether an account on <paramref name="accountServer"/> may take this link. A link that
         * names its server is for that one; <paramref name="mark"/>, the server mark of a scanned Baukode, leaves the servers that have it.
         */
        internal bool IsFor(string? accountServer, int? mark) =>
            (Server is null || TaoServerAddress.Same(accountServer, Server)) && (mark is null || TaoCore.BaukodeMark(accountServer) == mark);

        /** What is said when no account here may take it. */
        internal string OtherServerNotice =>
            Server is null ? TaoText.Get("baukode_other_server") : TaoText.Get("link_other_server", TaoServerAddress.Host(Server));
    }
    internal sealed record Safety(string FirstAccount, string SecondAccount, string Digits) : TaoLink;

    internal static TaoLink Parse(string text)
    {
        // The landing page's own link (a pasted or scanned https://<server>/invite/<code>) is an invitation too.
        if (text.Length <= 8192 && Uri.TryCreate(text.Trim(), UriKind.Absolute, out var page) && page.Scheme is "https" or "http"
            && page.AbsolutePath.StartsWith("/invite/", StringComparison.Ordinal))
            return new Invite(TaoInvitation.Parse(text));
        if (text.Length > 8192 || !Uri.TryCreate(text.Trim(), UriKind.Absolute, out var uri)
            || !uri.Scheme.Equals("taos", StringComparison.OrdinalIgnoreCase) || uri.UserInfo.Length > 0
            || uri.Fragment.Length > 0 || uri.Port != -1) throw new ArgumentException(TaoText.Get("link_invalid"));
        var path = uri.AbsolutePath.Trim('/').Split('/', StringSplitOptions.RemoveEmptyEntries).Select(Uri.UnescapeDataString).ToArray();
        return uri.Host.ToLowerInvariant() switch
        {
            "transfer-account" when uri.Query.StartsWith("?payload=", StringComparison.Ordinal) && uri.Query.Length > 9 => new Transfer(text.Trim()),
            "link-device" when uri.Query.Length > 1 => new LinkDevice(text.Trim()),
            "invite" => new Invite(TaoInvitation.Parse(text)),
            "contact-bundle" when path.Length == 1 && path[0].Length is > 0 and <= 128
                && path[0].All(c => char.IsAsciiLetterOrDigit(c) || c is '-' or '_') && ServerOf(uri, out var server) => new Bundle(path[0], server),
            "safety-code" when path.Length == 3 && Account(path[0]) && Account(path[1]) && path[2].Length == 60
                && path[2].All(char.IsAsciiDigit) && uri.Query.Length == 0 => new Safety(path[0], path[1], path[2]),
            _ => throw new ArgumentException(TaoText.Get("link_unsupported"))
        };
    }

    /** ?server=origin of a contact link (docs/client.md "Several accounts"); nothing else may stand there. */
    private static bool ServerOf(Uri uri, out string? server)
    {
        server = null;
        if (uri.Query.Length == 0) return true;
        if (!uri.Query.StartsWith("?server=", StringComparison.Ordinal) || uri.Query.Contains('&')) return false;
        server = TaoServerAddress.Normalize(Uri.UnescapeDataString(uri.Query[8..]));
        return server is not null;
    }

    private static bool Account(string id) => id.Length is >= 40 and <= 64 && id.All(char.IsAsciiLetterOrDigit);
}
