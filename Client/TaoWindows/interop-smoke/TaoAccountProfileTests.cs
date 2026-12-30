using System.Net;
using System.Text.Json;
using TaoWindows;

internal static class TaoAccountProfileTests
{
    private sealed class Handler(string own) : HttpMessageHandler
    {
        internal bool Offline;
        internal AccountAvatar? CanonicalAvatar;
        internal readonly List<(string Path, string Body)> Requests = [];
        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            var body = request.Content is null ? "" : await request.Content.ReadAsStringAsync(cancellationToken);
            Requests.Add((request.RequestUri!.AbsolutePath, body));
            if (request.Headers.GetValues("x-tao-account-id").Single() != own) throw new Exception("Wrong profile publisher");
            if (Offline) throw new HttpRequestException("Fixture offline");
            var response = request.RequestUri.AbsolutePath == "/v1/accounts/me/profile" || request.Method == HttpMethod.Get
                ? JsonSerializer.Serialize(new { account_id = own, display_name = (string?)null, avatar = CanonicalAvatar, signing_public_key = "sign", encryption_public_key = "enc" })
                : "{\"server_sequence\":1}";
            return new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent(response) };
        }
    }
    internal static async Task RunAsync(TaoIdentityHandle a, PublicIdentity ownA)
    {
        var rawB = JsonSerializer.Serialize(new { version = "v1", signing_private_key = TaoBlobCrypto.Encode(Enumerable.Repeat((byte)9, 32).ToArray()), encryption_private_key = TaoBlobCrypto.Encode(Enumerable.Repeat((byte)10, 32).ToArray()) });
        using var b = TaoCore.ImportRaw(rawB); var ownB = TaoCore.ReadPublicIdentity(b);
        var root = Path.Combine(Path.GetTempPath(), "tao-profiles-" + Guid.NewGuid().ToString("N"));
        var avatarA = new TaoMessageAttachmentPayload("image", "A-private-photo.png", "image/png", TaoBlobCrypto.Encode([1, 2, 3]));
        try
        {
            // First upgrade may already have A's global profile under a saved B credential: never auto-claim it.
            TaoAccountProfileStore.PreserveLegacy(root, new TaoLocalProfile("Name A", avatarA));
            var profileB = TaoAccountProfileStore.Bind(root, "https://one", ownB.AccountId);
            Check(profileB.Current == new TaoLocalProfile("", null), "First-upgrade/offline B inherited stale global A");
            var profileA = TaoAccountProfileStore.Bind(root, "https://one", ownA.AccountId);
            Check(profileA.Current == new TaoLocalProfile("", null), "Unproven legacy globals were auto-assigned to current identity");
            Check(File.ReadAllText(Path.Combine(root, "legacy-profile.json")).Contains("A-private-photo"), "Legacy archive was deleted");
            profileA.Save(new TaoLocalProfile("Name A", avatarA)); // Previously proven/scoped A state.
            var handler = new Handler(ownB.AccountId) { Offline = true };
            using var server = new TaoServerClient("https://one", b, "profile-device", handler);
            try { await profileB.PublishAsync(server, "Entered B name", avatarEdited: false, editedAvatar: null); throw new Exception("Unknown offline avatar must not be published as a clear intent"); }
            catch (HttpRequestException) { }
            Check(handler.Requests.All(r => r.Path != "/v1/accounts/me/profile"), "Offline missing-profile state was auto-published");
            handler.Offline = false;
            handler.CanonicalAvatar = new AccountAvatar("image", "B-photo.png", "image/png", TaoBlobCrypto.Encode([4, 5, 6]));
            await profileB.PublishAsync(server, "Entered B name", avatarEdited: false, editedAvatar: avatarA); // Stale editor snapshot is ignored unless explicitly changed.
            using (var put = JsonDocument.Parse(handler.Requests.Last(r => r.Path == "/v1/accounts/me/profile").Body))
                Check(put.RootElement.GetProperty("display_name").GetString() == "Entered B name" && !put.RootElement.TryGetProperty("avatar", out _)
                    && profileB.Current.Avatar?.Filename == "B-photo.png", "Captured B PUT inherited A, or touched (and so dropped a video of) the unchanged B photo");
            await profileB.PublishAsync(server, "Explicit B removal", avatarEdited: true, editedAvatar: null);
            using (var put = JsonDocument.Parse(handler.Requests.Last(r => r.Path == "/v1/accounts/me/profile").Body))
                Check(put.RootElement.GetProperty("avatar").ValueKind == JsonValueKind.Null, "Explicit own-photo removal was blocked");
            profileB.Save(new TaoLocalProfile("Old B", avatarA with { Filename = "old-B.png" }));
            handler.CanonicalAvatar = null;
            profileB.ApplyServer(await server.GetAccountAsync(ownB.AccountId));
            Check(profileB.Current == new TaoLocalProfile("", null), "Absent B server fields did not clear previous profile");
            await profileB.PublishAsync(server, "B after nil hydration", avatarEdited: false, editedAvatar: null);
            var finalPut = handler.Requests.Last(r => r.Path == "/v1/accounts/me/profile").Body;
            using (var json = JsonDocument.Parse(finalPut))
                Check(!json.RootElement.TryGetProperty("avatar", out _) && profileB.Current.Avatar is null && !finalPut.Contains("Name A") && !finalPut.Contains("A-private"), "Captured post-hydration B PUT inherited A");
            var requestCount = handler.Requests.Count;
            try { await profileB.PublishAsync(server, "", false, null); throw new Exception("Empty profile publication accepted"); }
            catch (ArgumentException) { }
            Check(handler.Requests.Count == requestCount, "Empty profile triggered network publication");
            Check(TaoAccountProfileStore.Bind(root, "https://two", ownB.AccountId).Current == new TaoLocalProfile("", null), "Another server inherited profile");
            Check(TaoAccountProfileStore.Bind(root, "https://one", ownA.AccountId).Current == new TaoLocalProfile("Name A", avatarA), "B edits/removal destroyed proven A profile");
            TaoAccountProfileStore.PreserveLegacy(root, new TaoLocalProfile("B should not overwrite archive", null));
            Check(File.ReadAllText(Path.Combine(root, "legacy-profile.json")).Contains("A-private-photo"), "Import replaced the unclaimed archive");

            var saved = TaoSavedMessages.Contact(ownB);
            var peer = new TaoContact(ownA.AccountId, "Peer A", ownA.EncryptionPublicKey, ownA.SigningPublicKey, "person");
            var sends = 0;
            async Task SendIAM(TaoContact contact)
            {
                sends++;
                await server.RequestSubscriptionAsync(contact.AccountId);
                var payload = JsonSerializer.Serialize(new TaoIAMPayload("v1", "tao-silence-iam", profileB.Current.DisplayName, profileB.Current.Avatar));
                await server.SendEnvelopeAsync(TaoCore.CreateMessageEnvelopeJson(b, "profile-device", contact.AccountId, contact.EncryptionPublicKey, payload, "suppress"));
            }
            Check((await TaoProfileSharing.ShareAsync([saved], ownB.AccountId, SendIAM)).Count == 0 && sends == 0, "Saved-only share attempted self IAM/subscription");
            Check((await TaoProfileSharing.ShareAsync([saved, peer, saved with { AccountId = "another-system" }], ownB.AccountId, SendIAM)).Count == 0 && sends == 1, "Saved+peer share did not filter own/system");
            using (var json = JsonDocument.Parse(handler.Requests.Single(r => r.Path == "/v1/subscriptions/request").Body))
                Check(json.RootElement.GetProperty("target_account_id").GetString() == peer.AccountId, "Profile broadcast subscribed to self");
            Check(handler.Requests.Count(r => r.Path == "/v1/messages") == 1 && handler.Requests.All(r => r.Path != "/v1/saved-messages"), "IAM was duplicated or made visible Saved content");
        }
        finally { if (Directory.Exists(root)) Directory.Delete(root, true); }
        Console.WriteLine("Unclaimed legacy/scoped profile, canonical hydration, explicit photo intent, captured PUT and Saved-excluding IAM tests passed.");
    }
    private static void Check(bool value, string message) { if (!value) throw new InvalidOperationException(message); }
}
