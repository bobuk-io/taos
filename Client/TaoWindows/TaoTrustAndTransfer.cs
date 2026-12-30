namespace TaoWindows;

/**
 * docs/protocol.md "Account trust": whether the server reads what is sent to an account. "server" is one of the
 * broker's own server-trusted bots (the broker decrypts and encrypts for it, so the server's operator reads what
 * is sent to it); "e2e" is everyone else. An older broker says nothing, which reads as e2e; so does a value this
 * client does not know. A source that does not say (an older broker, a We member, a contact card) keeps what the
 * roster said before.
 */
internal static class TaoServerTrust
{
    internal const string Server = "server";
    internal const string EndToEnd = "e2e";

    /** The mark before a server-trusted bot's resting words: "🤖 Bot · online". */
    internal const string Mark = "🤖";

    /** What a screen reader says for the mark. */
    internal static string Spoken => TaoText.Get("bot_server");

    internal static string Explanation => TaoText.Get("bot_server_explain");
    internal static string SecretTitle => TaoText.Get("bot_secret_title");
    internal static string SecretQuestion => TaoText.Get("bot_secret_ask");

    /** The broker's word as this client keeps it: "server", "e2e", or null when the source did not say. */
    internal static string? Normalize(string? trust) => trust is null ? null : trust == Server ? Server : EndToEnd;

    internal static bool IsServer(string? trust) => trust == Server;

    /** "🤖 Bot · online" for a server-trusted bot, the words alone for anyone else. */
    internal static string Marked(string words, bool serverReads) => serverReads ? $"{Mark} {words}" : words;

    /** The same words for a screen reader: "Server bot, Bot · online". */
    internal static string SpokenMarked(string words, bool serverReads) => serverReads ? $"{Spoken}, {words}" : words;
}

/**
 * docs/protocol.md "Account Transfer QR": a transfer payload moves the account for ten minutes after its
 * created_at (the showing device's clock), with two minutes of leeway either way at the importer (tao-core); the
 * PC that shows the QR hides it once its own ten minutes are up. Which transfers ask first ("Confirmation") is
 * TaoTransferConfirmation's.
 */
internal static class TaoAccountTransfer
{
    internal static readonly TimeSpan Lifetime = TimeSpan.FromMinutes(10);
    internal static readonly TimeSpan ClockLeeway = TimeSpan.FromMinutes(2);

    /** tao-core's words for a payload past its ten minutes (identity.rs IdentityError::TransferExpired). */
    internal const string CoreExpired = "this transfer QR has expired";

    internal static string Expired => TaoText.Get("transfer_expired");
    internal static string LifetimeNote => TaoText.Get("transfer_ten_minutes");
    internal static string Hidden => TaoText.Get("transfer_hidden");

    /** Whether the QR made at madeAt is to be hidden now: its ten minutes are up, or the clock went back past the leeway. */
    internal static bool IsHidden(DateTimeOffset madeAt, DateTimeOffset now) => now - madeAt >= Lifetime || madeAt - now > ClockLeeway;

    /** tao-core's words for a payload without a server address (IdentityError::TransferNoServer). */
    internal const string CoreNoServer = "this transfer QR has no server address";

    /** tao-core's words for a reissued account's payload without its key_chain (IdentityError::TransferNoKeyChain). */
    internal const string CoreNoKeyChain = "this transfer QR carries no key chain";

    /**
     * A failed import in the person's words: an expired QR says so; one from an older TaoS — no server address, or a
     * reissued account without its key chain — says to update TaoS on the other device; anything else as
     * tao-core put it.
     */
    internal static string Describe(Exception error) =>
        error.Message.StartsWith(CoreExpired, StringComparison.Ordinal) ? Expired
        : error.Message.StartsWith(CoreNoServer, StringComparison.Ordinal) || error.Message.StartsWith(CoreNoKeyChain, StringComparison.Ordinal)
            ? TaoText.Get("transfer_no_server")
        : error.Message;
}
