using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.Json.Nodes;
using TaoWindows;

/**
 * On Windows, the device side: the transfer's questions and its key chain, the
 * app-lock system lines, an unreadable account, secrets on the clipboard, the API handler, decrypted copies, S-36.
 */
internal static class TaoW12DeviceTests
{
    internal static void Run()
    {
        // "Confirmation": what asks, and what imports at once.
        var here = new TaoTransferHere("acct-a", "key-a", "https://chat.example.org");
        TaoTransferIncoming Incoming(string account = "acct-a", string key = "key-a", string server = "https://chat.example.org") => new(account, key, server);
        Check(TaoTransferConfirmation.Decide(null, Incoming(), viaLink: false) is null, "The scanner on an empty PC imports at once");
        Check(TaoTransferConfirmation.Decide(null, Incoming(), viaLink: true) == TaoTransferQuestionKind.OpenedLink, "A link on an empty PC asks");
        Check(TaoTransferConfirmation.Decide(here, Incoming(), viaLink: true) is null, "The same keys on the same server import at once, link or not");
        Check(TaoTransferConfirmation.Decide(here, Incoming(server: "https://CHAT.example.org/"), viaLink: false) is null, "Servers are compared as normalized origins");
        Check(TaoTransferConfirmation.Decide(here, Incoming(account: "acct-b"), viaLink: false) == TaoTransferQuestionKind.AnotherAccount, "Another account asks");
        Check(TaoTransferConfirmation.Decide(here, Incoming(key: "key-b"), viaLink: false) == TaoTransferQuestionKind.OtherKeys, "Other keys for this account ask");
        Check(TaoTransferConfirmation.Decide(here, Incoming(server: "https://other.example.net"), viaLink: false) == TaoTransferQuestionKind.OtherServer, "Another server asks");
        Check(TaoTransferConfirmation.Decide(here with { ServerUrl = null }, Incoming(server: "https://other.example.net"), viaLink: false) is null,
            "A PC without a stored server has no server to compare");

        var longId = "ABCDEFGHIJKLMNOPQRSTUVWXYZ";
        Check(TaoTransferConfirmation.ShortAccount(longId) == "ABCDEF...UVWXYZ" && TaoTransferConfirmation.ShortAccount("short") == "short", "Short account ids");
        var replace = new TaoTransferQuestion(TaoTransferQuestionKind.AnotherAccount, "Anna", longId, "https://new.example.org", "https://chat.example.org");
        Check(replace.Replaces && replace.Message.Contains("Anna", StringComparison.Ordinal) && replace.Message.Contains("ABCDEF...UVWXYZ", StringComparison.Ordinal)
            && replace.Message.Contains("new.example.org", StringComparison.Ordinal), "Replace names the account here, the incoming one and the server's host: " + replace.Message);
        var keys = replace with { Kind = TaoTransferQuestionKind.OtherKeys };
        Check(keys.Replaces && keys.Title == TaoText.Get("transfer_other_keys_title"), "Other keys are a replacement");
        var moved = replace with { Kind = TaoTransferQuestionKind.OtherServer };
        Check(!moved.Replaces && moved.Message.Contains("new.example.org", StringComparison.Ordinal) && moved.Message.Contains("chat.example.org", StringComparison.Ordinal)
            && moved.ConfirmButton == TaoText.Get("transfer_continue"), "Another server names both hosts and continues: " + moved.Message);
        var opened = new TaoTransferQuestion(TaoTransferQuestionKind.OpenedLink, null, longId, "https://new.example.org", null);
        Check(!opened.Replaces && opened.Message.Contains("ABCDEF...UVWXYZ", StringComparison.Ordinal) && opened.Title == TaoText.Get("transfer_opened_link_title"),
            "A link on an empty PC names the incoming account");

        // The QR of a reissued account carries its chain; one of an account that never reissued carries none.
        using var generated = TaoCore.Generate();
        using var keyed = TaoCore.WithDeviceKey(generated);
        var original = TaoCore.ReadPublicIdentity(keyed);
        Check(TaoTransferConfirmation.ChainForTransfer(original.AccountId, 0, original.SigningPublicKey, original.EncryptionPublicKey, null) == "",
            "Generation 0 carries no chain");
        var devices = new JsonObject { ["devices"] = new JsonArray(), ["key_chain"] = new JsonArray() };
        var (rotated, body, _) = TaoCore.Rotate(keyed, devices.ToJsonString(), "pc");
        using (rotated)
        {
            var own = TaoCore.ReadPublicIdentity(rotated);
            Check(own.AccountId == original.AccountId && own.KeyGeneration == 1, "The reissue is generation 1");
            using var parsed = JsonDocument.Parse(body);
            var rotation = JsonNode.Parse(parsed.RootElement.GetProperty("rotation").GetRawText())!;
            var chain = new JsonArray(rotation.DeepClone()).ToJsonString();
            var longer = new JsonArray(rotation.DeepClone(), rotation.DeepClone()).ToJsonString();
            Check(TaoTransferConfirmation.ChainForTransfer(own.AccountId, 1, own.SigningPublicKey, own.EncryptionPublicKey, null) is null, "No chain known: no QR");
            Check(TaoTransferConfirmation.ChainForTransfer(own.AccountId, 1, own.SigningPublicKey, own.EncryptionPublicKey, chain) == chain, "The held chain goes as it is");
            Check(TaoTransferConfirmation.ChainForTransfer(own.AccountId, 1, own.SigningPublicKey, own.EncryptionPublicKey, longer) == chain,
                "A longer chain is cut to this PC's generation");
            Check(TaoTransferConfirmation.ChainForTransfer(own.AccountId, 1, original.SigningPublicKey, original.EncryptionPublicKey, chain) is null,
                "A chain that does not end at this PC's keys is not sent");
            Check(TaoTransferConfirmation.ChainForTransfer(own.AccountId, 1, own.SigningPublicKey, own.EncryptionPublicKey, "{not json") is null, "A malformed chain is not sent");

            var refused = false;
            try { TaoCore.TransferLink(rotated, "pc", "Windows", "https://chat.example.org"); }
            catch (InvalidOperationException) { refused = true; }
            Check(refused, "tao-core makes no QR of a reissued account without its chain");
            var link = TaoCore.TransferLink(rotated, "pc", "Windows", "https://chat.example.org", keyChainJson: chain);
            var info = TaoCore.ReadTransferInfo(link);
            Check(info.AccountId == own.AccountId && info.SigningPublicKey == own.SigningPublicKey && info.KeyGeneration == 1, "The payload names the keys and the generation");
            using var imported = TaoCore.ImportTransfer(link);
            Check(TaoCore.ReadPublicIdentity(imported).SigningPublicKey == own.SigningPublicKey, "The reissued account moves with its chain");
            Check(TaoTransferConfirmation.Decide(new TaoTransferHere(original.AccountId, original.SigningPublicKey, "https://chat.example.org"),
                new TaoTransferIncoming(info.AccountId, info.SigningPublicKey, info.ServerUrl), viaLink: false) == TaoTransferQuestionKind.OtherKeys,
                "The old keys here ask before the reissued ones replace them");
        }
        Check(TaoAccountTransfer.Describe(new InvalidOperationException(TaoAccountTransfer.CoreNoKeyChain + ": it is from an older TaoS")) == TaoText.Get("transfer_no_server"),
            "A payload without its chain says to update TaoS on the other device");

        // App-lock system lines (docs/client.md "App lock"): told, in the PC's language.
        var devicesForgotten = new TaoSystemMessage(1, "devices.forgotten", TaoSystemMessages.Info, new() { ["count"] = "4", ["devices"] = "iPhone ×3, Mac" }, "fallback", 1);
        Check(TaoSystemMessages.Words(devicesForgotten, "en").Contains("your devices: iPhone ×3, Mac."), "devices.forgotten in English");
        var lockOff = new TaoSystemMessage(1, "device.app_lock_off", TaoSystemMessages.Security, new() { ["label"] = "Kid's phone" }, "fallback", 1);
        Check(TaoSystemMessages.Words(lockOff, "en") == "The server admin turned off the app lock on Kid's phone.", "device.app_lock_off in English");
        Check(TaoSystemMessages.Words(lockOff with { Code = "device.app_lock_on" }, "ru").Contains("снова включил", StringComparison.Ordinal), "device.app_lock_on in Russian");
        Check(TaoSystemMessages.Words(lockOff with { Code = "device.app_lock_on" }, "uk").Contains("знову ввімкнув", StringComparison.Ordinal), "device.app_lock_on in Ukrainian");

        // An unreadable account is an error, never "no account".
        var forgotten = 0;
        Check(TaoIdentityLaunch.Load(() => null, () => forgotten++) is null && forgotten == 0, "No account recorded: a first run");
        Check(TaoIdentityLaunch.Load(() => throw new COMException("Element not found.", TaoIdentityLaunch.ElementNotFound), () => forgotten++) is null && forgotten == 1,
            "A vault entry that is gone: the record goes, a first run");
        var unreadable = false;
        try { TaoIdentityLaunch.Load(() => TaoCore.ImportRaw("{\"version\":\"v1\",\"signing_private_key\":\"damaged\"}"), () => forgotten++); }
        catch (TaoAccountUnreadableException) { unreadable = true; }
        Check(unreadable && forgotten == 1, "A damaged entry is the unreadable screen, and nothing is forgotten");
        unreadable = false;
        try { TaoIdentityLaunch.Load(() => throw new COMException("The RPC server is unavailable.", unchecked((int)0x800706BA)), () => forgotten++); }
        catch (TaoAccountUnreadableException) { unreadable = true; }
        Check(unreadable && forgotten == 1, "A vault that cannot answer now is unreadable too");

        // Secrets on the clipboard: local only, off after a minute if still ours.
        var options = TaoSecretClipboard.Options;
        Check(!options.IsAllowedInHistory && !options.IsRoamable, "A secret stays out of the clipboard history and the cloud");
        var ours = TaoSecretClipboard.Digest("the secret");
        Check(ours != TaoSecretClipboard.Digest("other") && !ours.Contains("secret", StringComparison.Ordinal), "Only a digest is kept");
        Check(TaoSecretClipboard.Decide(ours, ours, readable: true) == TaoSecretClipboard.Check.Clear, "Still ours: cleared");
        Check(TaoSecretClipboard.Decide(ours, TaoSecretClipboard.Digest("other"), readable: true) == TaoSecretClipboard.Check.Forget, "Someone else's: left alone");
        Check(TaoSecretClipboard.Decide(ours, null, readable: true) == TaoSecretClipboard.Check.Forget, "No text now: nothing to clear");
        Check(TaoSecretClipboard.Decide(ours, null, readable: false) == TaoSecretClipboard.Check.Wait, "Unreadable now: the next check decides");
        Check(TaoSecretClipboard.Lifetime == TimeSpan.FromSeconds(60), "Sixty seconds");

        // API requests: no cookies, no redirects.
        using (var handler = TaoApiHttp.NewHandler())
            Check(!handler.AllowAutoRedirect && !handler.UseCookies, "The API handler follows no redirect and keeps no cookie");

        // Decrypted copies: one held open stays, then goes.
        var folder = Directory.CreateDirectory(Path.Combine(Path.GetTempPath(), "tao-w12-" + Guid.NewGuid().ToString("N"))).FullName;
        try
        {
            var copy = Path.Combine(folder, "voice.m4a");
            File.WriteAllBytes(copy, [1, 2, 3]);
            using (File.Open(copy, FileMode.Open, FileAccess.Read, FileShare.Read))
                Check(!TaoTemporaryFiles.TryDelete(copy) && File.Exists(copy), "A copy a player still holds stays");
            Check(TaoTemporaryFiles.TryDelete(copy) && !File.Exists(copy), "Released, it goes");
            Check(TaoTemporaryFiles.TryDelete(copy), "One already gone counts as gone");
        }
        finally { Directory.Delete(folder, recursive: true); }

        // The report says the administrator gets each message's key.
        Check(TaoText.In("en", "report_messages_footer").Contains("key", StringComparison.Ordinal)
            && TaoText.In("ru", "report_messages_footer").Contains("ключ", StringComparison.Ordinal)
            && TaoText.In("uk", "report_messages_footer").Contains("ключ", StringComparison.Ordinal), "The report footer is honest about the message key");

        Console.WriteLine("Sec-audit w12 device: transfer questions and key chain, app-lock lines, unreadable account, secret clipboard, API handler, decrypted copies and S-36 passed.");
    }

    private static void Check(bool pass, string message) { if (!pass) throw new InvalidOperationException(message); }
}
