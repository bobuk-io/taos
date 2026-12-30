using System.Text.Json.Nodes;

namespace TaoWindows;

/**
 * Why a transfer link or QR asks before it is imported (docs/protocol.md "Account Transfer QR", "Confirmation"): another account is here; this account with other signing keys; this account on another
 * server; or no account here and the payload came through a link, not the camera scanner or a picture of the code.
 */
internal enum TaoTransferQuestionKind { AnotherAccount, OtherKeys, OtherServer, OpenedLink }

/** The account on this PC, as a transfer is compared with it. */
internal sealed record TaoTransferHere(string AccountId, string SigningPublicKey, string? ServerUrl);

/** What a transfer payload, read and checked by tao-core, brings. */
internal sealed record TaoTransferIncoming(string AccountId, string SigningPublicKey, string ServerUrl);

/** A transfer waiting for the person's answer: why it asks and what the question names. */
internal sealed record TaoTransferQuestion(
    TaoTransferQuestionKind Kind,
    /** The account here: its name, or its short id; null on a PC with no account. */
    string? CurrentName,
    string IncomingAccountId,
    string ServerUrl,
    string? CurrentServerUrl)
{
    /** Replace for another account or other keys (the keys here leave the PC); Continue otherwise. */
    internal bool Replaces => Kind is TaoTransferQuestionKind.AnotherAccount or TaoTransferQuestionKind.OtherKeys;

    internal string Title => TaoText.Get(Kind switch
    {
        TaoTransferQuestionKind.AnotherAccount => "replace_account_title",
        TaoTransferQuestionKind.OtherKeys => "transfer_other_keys_title",
        TaoTransferQuestionKind.OtherServer => "transfer_other_server_title",
        _ => "transfer_opened_link_title",
    });

    internal string Message
    {
        get
        {
            var incoming = TaoTransferConfirmation.ShortAccount(IncomingAccountId);
            var host = TaoServerAddress.Host(ServerUrl);
            var here = CurrentName ?? incoming;
            return Kind switch
            {
                TaoTransferQuestionKind.AnotherAccount => TaoText.Get("replace_account_message", incoming, host, here),
                TaoTransferQuestionKind.OtherKeys => TaoText.Get("transfer_other_keys_message", here, host),
                TaoTransferQuestionKind.OtherServer => TaoText.Get("transfer_other_server_message", here, host,
                    TaoServerAddress.Host(TaoServerAddress.Normalize(CurrentServerUrl) ?? CurrentServerUrl ?? "")),
                _ => TaoText.Get("transfer_opened_link_message", incoming, host),
            };
        }
    }

    internal string ConfirmButton => TaoText.Get(Replaces ? "replace_account_confirm" : "transfer_continue");
}

internal static class TaoTransferConfirmation
{
    /**
     * The payload has been read first (a broken, expired or serverless one failed before this). Anything that would
     * change the account, its keys or its server here asks, and so does a link on a PC with no account; the scanner
     * (or a picture of the code) on an empty PC, and the same keys on the same server, import at once.
     */
    internal static TaoTransferQuestionKind? Decide(TaoTransferHere? here, TaoTransferIncoming incoming, bool viaLink)
    {
        if (here is null) return viaLink ? TaoTransferQuestionKind.OpenedLink : null;
        if (here.AccountId != incoming.AccountId) return TaoTransferQuestionKind.AnotherAccount;
        if (here.SigningPublicKey != incoming.SigningPublicKey) return TaoTransferQuestionKind.OtherKeys;
        if (!string.IsNullOrWhiteSpace(here.ServerUrl) && !TaoServerAddress.Same(here.ServerUrl, incoming.ServerUrl))
            return TaoTransferQuestionKind.OtherServer;
        return null;
    }

    /** "abcdef...uvwxyz": what a question shows for an account it has no name for. */
    internal static string ShortAccount(string accountId) =>
        accountId.Length <= 12 ? accountId : accountId[..6] + "..." + accountId[^6..];

    /**
     * The key chain this account's transfer code carries (docs/protocol.md "Account Transfer QR"): "" for an account
     * that never reissued its keys; else the first <paramref name="generation"/> records of
     * <paramref name="knownChainJson"/>, when they hold for this account and end at its own keys; null otherwise.
     */
    internal static string? ChainForTransfer(string accountId, uint generation, string signingPublicKey, string encryptionPublicKey,
        string? knownChainJson)
    {
        if (generation == 0) return "";
        if (string.IsNullOrWhiteSpace(knownChainJson)) return null;
        JsonArray known;
        try { known = JsonNode.Parse(knownChainJson) as JsonArray ?? throw new FormatException(); }
        catch (Exception error) when (error is System.Text.Json.JsonException or FormatException) { return null; }
        if (known.Count < generation) return null;
        var chain = new JsonArray();
        for (var index = 0; index < generation; index++) chain.Add(known[index]?.DeepClone());
        var json = chain.ToJsonString();
        try { return TaoCore.VerifyKeyChain(accountId, json, signingPublicKey, encryptionPublicKey) ? json : null; }
        catch (InvalidOperationException) { return null; }
    }
}
