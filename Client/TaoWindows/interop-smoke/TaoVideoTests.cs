using System.Net;
using System.Text.Json;
using Microsoft.Data.Sqlite;
using TaoWindows;

/** Video attachments and video avatars (docs/protocol.md "Video attachments", "Video avatars"). */
internal static class TaoVideoTests
{
    private static readonly JsonSerializerOptions MessageJsonOptions = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower,
        PropertyNameCaseInsensitive = true
    };

    internal static async Task RunAsync(TaoIdentityHandle identity, PublicIdentity own)
    {
        VerifyWireFormat();
        VerifyAvatarPresentation();
        var root = Path.Combine(Path.GetTempPath(), "tao-video-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(root);
        try
        {
            await VerifyStoreAsync(Path.Combine(root, "video.db"));
            await VerifyAvatarStoreAsync(Path.Combine(root, "avatars.db"));
            await VerifyAvatarVideoCacheAsync(Path.Combine(root, "avatar-videos"));
            await VerifyAvatarVideoTransportAsync(identity, own, Path.Combine(root, "profiles"));
        }
        finally { SqliteConnection.ClearAllPools(); Directory.Delete(root, true); }
        Console.WriteLine("Video attachment fields, roster/IAM avatars, video avatar cache and publish order tests passed.");
    }

    private static readonly TaoMessageAttachmentPayload Video = new("video", "clip.mp4", "video/mp4", "",
        DocumentType: "public.mpeg-4",
        Blob: new TaoBlobDescriptor(new string('d', 32), TaoBlobCrypto.Encode(new byte[32]), new string('e', 64), 7340032),
        Poster: new TaoAttachmentPoster("image/jpeg", TaoBlobCrypto.Encode([0xFF, 0xD8, 0xFF])),
        DurationMs: 12480, Width: 1280, Height: 720);

    private static void VerifyWireFormat()
    {
        using (var json = JsonDocument.Parse(JsonSerializer.Serialize(Video, MessageJsonOptions)))
        {
            var root = json.RootElement;
            Check(root.GetProperty("poster").GetProperty("mime_type").GetString() == "image/jpeg"
                && root.GetProperty("duration_ms").GetInt64() == 12480
                && root.GetProperty("width").GetInt64() == 1280 && root.GetProperty("height").GetInt64() == 720
                && root.GetProperty("data").GetString() == "", "Video fields encoded");
        }
        using (var json = JsonDocument.Parse(JsonSerializer.Serialize(new TaoMessageAttachmentPayload("file", "a.txt", "text/plain", ""), MessageJsonOptions)))
            Check(!json.RootElement.TryGetProperty("poster", out _) && !json.RootElement.TryGetProperty("duration_ms", out _)
                && !json.RootElement.TryGetProperty("width", out _), "Absent video fields are not written as null");
        Check(JsonSerializer.Deserialize<TaoMessageAttachmentPayload>(JsonSerializer.Serialize(Video, MessageJsonOptions), MessageJsonOptions) == Video,
            "Video fields round trip");

        // A sender's fractional or malformed number drops that field, never the message.
        const string loose = """
            {"version":"v1","kind":"tao-silence-message","text":"","client_message_id":"m1",
             "attachments":[{"kind":"video","filename":"v.mp4","mime_type":"video/mp4","data":"",
               "duration_ms":12480.6,"width":"wide","height":720,"future_field":{"x":1}}]}
            """;
        var payload = JsonSerializer.Deserialize<MessageShape>(loose, MessageJsonOptions)!;
        var attachment = payload.Attachments.Single();
        Check(attachment is { DurationMs: 12481, Width: null, Height: 720, Poster: null }, "Lenient video numbers");

        var video = new TaoAvatarVideo("video/mp4", new string('a', 64), 812345);
        using (var json = JsonDocument.Parse(JsonSerializer.Serialize(new TaoIAMPayload("v1", "tao-silence-iam", "Name", null, video), MessageJsonOptions)))
            Check(json.RootElement.GetProperty("avatar_video").GetProperty("sha256").GetString() == video.Sha256, "IAM carries avatar_video");
        using (var json = JsonDocument.Parse(JsonSerializer.Serialize(new TaoIAMPayload("v1", "tao-silence-iam", "Name", null), MessageJsonOptions)))
            Check(!json.RootElement.TryGetProperty("avatar_video", out _), "IAM without a video avatar omits the field");
        Check(video.IsValid && !(video with { Sha256 = new string('A', 64) }).IsValid && !(video with { MimeType = "video/webm" }).IsValid
            && !(video with { SizeBytes = TaoAvatarVideo.MaxBytes + 1 }).IsValid && !(video with { SizeBytes = 0 }).IsValid, "Avatar video validation");
        var account = JsonSerializer.Deserialize<RosterContact>("""
            {"account_id":"peer","display_name":"Peer","signing_public_key":"s","encryption_public_key":"e","kind":"person",
             "avatar":{"kind":"image","filename":"a.jpg","mime_type":"image/jpeg","data":"AQID"},
             "avatar_video":{"mime_type":"video/mp4","sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","size_bytes":812345}}
            """)!;
        Check(account.Avatar?.Data == "AQID" && account.AvatarVideo == video, "Roster contacts carry avatar and avatar_video");
    }

    private static void VerifyAvatarPresentation()
    {
        // The same pair per account as TaoUIAvatarPalette on macOS/iOS (values from its ×31 hash over Unicode scalars).
        Check(TaoAvatarPalette.Index("AEdMLa1Yg4jfrbvWb5ql3OyCPRVwISKaF20kqsuxIfO") == 3 && TaoAvatarPalette.Index("peer") == 2
            && TaoAvatarPalette.Index("") == 0, "Avatar gradient index");
        Check(TaoAvatarPalette.Index("\u0401\u0436\U0001F642") == 1, "Avatar gradient hashes scalars, not UTF-16 units");

        var tap = new TaoAvatarTapState();
        var first = tap.Toggle("a");
        Check(first is { } a && tap.IsCurrent("a", a), "A click starts that avatar");
        var second = tap.Toggle("b");
        Check(second is { } b && tap.IsCurrent("b", b) && !tap.IsCurrent("a", first!.Value), "Only one avatar plays at a time");
        Check(tap.Toggle("b") is null && tap.Active is null && !tap.IsCurrent("b", second!.Value), "A second click stops it");
        var restarted = tap.Toggle("b");
        tap.Stop();
        Check(restarted is { } r && !tap.IsCurrent("b", r) && tap.Toggle("b") is not null, "A stopped load does not start; the next click starts again");
    }

    private static async Task VerifyStoreAsync(string path)
    {
        // An existing database from before video details.
        await using (var connection = new SqliteConnection($"Data Source={path}"))
        {
            await connection.OpenAsync();
            await using var command = connection.CreateCommand();
            command.CommandText = """
                CREATE TABLE message_attachments(message_id TEXT NOT NULL, position INTEGER NOT NULL, kind TEXT NOT NULL, filename TEXT NOT NULL,
                    mime_type TEXT NOT NULL, document_type TEXT, data TEXT NOT NULL, description TEXT, blob_json TEXT, PRIMARY KEY(message_id, position));
                CREATE TABLE contact_profiles(account_id TEXT PRIMARY KEY, display_name TEXT NOT NULL, avatar_filename TEXT, avatar_mime_type TEXT,
                    avatar_data TEXT, avatar_document_type TEXT, avatar_description TEXT);
                """;
            await command.ExecuteNonQueryAsync();
        }
        var store = new TaoLocalStore(path);
        await store.InitializeAsync();
        await store.InitializeAsync();
        await store.ReplaceRosterAsync([new TaoContact("peer", "Peer", "enc", "sign", "person")], []);
        var plain = new TaoMessageAttachmentPayload("file", "a.txt", "text/plain", TaoBlobCrypto.Encode([1]));
        await store.SaveOutgoingAsync("video-message", "peer", "", 1000, "{}", attachments: [Video, plain]);
        Check((await store.GetPendingMessagesAsync()).Single().Attachments.SequenceEqual([Video, plain]), "Outbox keeps video fields");
        await store.MarkMessageSentAsync("video-message", 5);
        Check((await store.GetMessagesAsync("peer")).Single().Attachments!.SequenceEqual([Video, plain]), "History keeps video fields");
        await store.SaveIncomingAsync(new TaoStoredMessage("incoming-video", "peer", "incoming", "", 2000, 6, "received",
            Attachments: [Video with { Poster = null, Width = null, Height = null }]));
        Check((await store.GetMessagesAsync("peer")).Single(message => message.MessageId == "incoming-video").Attachments!.Single()
            is { Poster: null, DurationMs: 12480, Width: null }, "Partial video fields");
    }

    private static async Task VerifyAvatarStoreAsync(string path)
    {
        var store = new TaoLocalStore(path);
        await store.InitializeAsync();
        var contact = TaoTestIdentity.Contact("avatar-store", "Roster Name");
        var peerId = contact.AccountId;
        await store.ReplaceRosterAsync([contact], []);
        TaoMessageAttachmentPayload Avatar(byte value) => new("image", "avatar.jpg", "image/jpeg", TaoBlobCrypto.Encode([value]));
        var video = new TaoAvatarVideo("video/mp4", new string('b', 64), 1000);
        async Task<TaoContact> Peer() => (await store.GetContactsAsync()).Single();

        await store.SaveRosterAvatarsAsync([new TaoRosterAvatar(peerId, Avatar(1), "source-1", video)]);
        Check(await Peer() is { DisplayName: "Roster Name" } peer && peer.Avatar == Avatar(1) && peer.AvatarVideo == video,
            "Roster avatar without an IAM name keeps the roster name");
        Check((await store.GetContactAvatarSourcesAsync())[peerId] == "source-1", "Roster avatar source");

        await store.SaveContactProfileAsync(peerId, "IAM Name", null);
        Check(await Peer() is { DisplayName: "IAM Name" } kept && kept.Avatar == Avatar(1) && kept.AvatarVideo == video,
            "An IAM without an avatar keeps the avatar and its video");
        await store.SaveContactProfileAsync(peerId, "IAM Name", Avatar(1));
        Check((await store.GetContactAvatarSourcesAsync()).ContainsKey(peerId) && (await Peer()).AvatarVideo is null,
            "The same picture keeps its roster source; an IAM still without a hint drops the video hint");
        await store.SaveRosterAvatarsAsync([new TaoRosterAvatar(peerId, null, "source-1", video, KeepImage: true)]);
        Check(await Peer() is { DisplayName: "IAM Name" } restored && restored.Avatar == Avatar(1) && restored.AvatarVideo == video,
            "Kept roster image refreshes only the video hint");
        await store.SaveContactProfileAsync(peerId, "IAM Name", Avatar(2), video with { Sha256 = new string('c', 64) });
        Check(!(await store.GetContactAvatarSourcesAsync()).ContainsKey(peerId) && (await Peer()).Avatar == Avatar(2)
            && (await Peer()).AvatarVideo!.Sha256 == new string('c', 64), "A new IAM picture replaces the avatar and its hint");
        await store.SaveRosterAvatarsAsync([new TaoRosterAvatar(peerId, null, null, null)]);
        Check(await Peer() is { DisplayName: "IAM Name", Avatar: null, AvatarVideo: null }, "The roster clears a removed avatar");
    }

    private static async Task VerifyAvatarVideoCacheAsync(string root)
    {
        var bytes = Enumerable.Range(0, 2000).Select(value => (byte)value).ToArray();
        var video = new TaoAvatarVideo("video/mp4", TaoBlobCrypto.Hash(bytes), bytes.Length);
        var downloads = 0;
        var served = bytes;
        var cache = new TaoAvatarVideoCache(root, "https://one", "account", (_, _, _) => { downloads++; return Task.FromResult(served); });
        var file = await cache.GetAsync("peer", video);
        Check(File.ReadAllBytes(file).SequenceEqual(bytes) && downloads == 1, "Video avatar downloaded and stored by digest");
        Check(await cache.GetAsync("peer", video) == file && downloads == 1, "Video avatar fetched once per digest");
        var reopened = new TaoAvatarVideoCache(root, "https://one", "account", (_, _, _) => { downloads++; return Task.FromResult(served); });
        Check(await reopened.GetAsync("peer", video) == file && downloads == 1, "Cached file verified after restart");
        File.WriteAllBytes(file, new byte[bytes.Length]);
        var fresh = new TaoAvatarVideoCache(root, "https://one", "account", (_, _, _) => { downloads++; return Task.FromResult(served); });
        Check(File.ReadAllBytes(await fresh.GetAsync("peer", video)).SequenceEqual(bytes) && downloads == 2, "Altered file fetched again");
        served = new byte[bytes.Length];
        var other = video with { Sha256 = new string('f', 64) };
        try { await fresh.GetAsync("peer", other); throw new Exception("Mismatched video avatar accepted"); }
        catch (InvalidDataException) { }
        Check(!File.Exists(Path.Combine(Path.GetDirectoryName(file)!, other.Sha256 + ".mp4")), "Mismatched bytes never cached");
        Check(await new TaoAvatarVideoCache(root, "https://two", "account", (_, _, _) => Task.FromResult(bytes)).GetAsync("peer", video) != file,
            "Server namespace");
        fresh.Prune([video, null]);
        Check(File.Exists(file), "Referenced video kept");
        fresh.Prune([]);
        Check(!File.Exists(file), "Unreferenced video pruned");
    }

    private sealed class Handler(string own, byte[] video) : HttpMessageHandler
    {
        internal readonly List<(HttpMethod Method, string Path, string Body, bool Signed)> Requests = [];
        internal bool RejectVideo;
        private TaoAvatarVideo? _stored;
        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            var body = request.Content is null ? "" : await request.Content.ReadAsStringAsync(cancellationToken);
            var path = request.RequestUri!.AbsolutePath;
            Requests.Add((request.Method, path, body, request.Headers.Contains("x-tao-signature")));
            if (path == $"/v1/accounts/{own}/avatar-video")
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new ByteArrayContent(video) { Headers = { ContentType = new("video/mp4") } }
                };
            if (path == "/v1/accounts/me/avatar-video")
            {
                if (RejectVideo) return new HttpResponseMessage(HttpStatusCode.BadRequest) { Content = new StringContent("{\"error\":\"bad video\"}") };
                using var json = JsonDocument.Parse(body);
                var bytes = TaoBlobCrypto.Decode(json.RootElement.GetProperty("data").GetString()!);
                _stored = new TaoAvatarVideo(json.RootElement.GetProperty("mime_type").GetString()!, TaoBlobCrypto.Hash(bytes), bytes.Length);
            }
            else if (path == "/v1/accounts/me/profile" && body.Contains("\"avatar\"")) _stored = null; // Setting or clearing the still drops the video.
            var response = JsonSerializer.Serialize(new
            {
                account_id = own, display_name = "Name",
                avatar = new { kind = "image", filename = "avatar.jpg", mime_type = "image/jpeg", data = "AQID" },
                avatar_video = _stored, signing_public_key = "sign", encryption_public_key = "enc"
            });
            return new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent(response) };
        }
    }

    private static async Task VerifyAvatarVideoTransportAsync(TaoIdentityHandle identity, PublicIdentity own, string root)
    {
        var bytes = "....ftypisom-video-avatar"u8.ToArray();
        var handler = new Handler(own.AccountId, bytes);
        using var server = new TaoServerClient("https://one", identity, "video-device", handler);
        var profile = TaoAccountProfileStore.Bind(root, "https://one", own.AccountId);
        var still = new TaoMessageAttachmentPayload("image", "avatar.jpg", "image/jpeg", "AQID");

        Check(await profile.PublishAsync(server, "Name", avatarEdited: true, still, bytes) is null, "Video avatar published");
        var puts = handler.Requests.Where(request => request.Method == HttpMethod.Put).Select(request => request.Path).ToList();
        Check(puts.SequenceEqual(["/v1/accounts/me/profile", "/v1/accounts/me/avatar-video"]), "The still goes before the video");
        using (var json = JsonDocument.Parse(handler.Requests.Last().Body))
            Check(json.RootElement.GetProperty("mime_type").GetString() == "video/mp4"
                && TaoBlobCrypto.Decode(json.RootElement.GetProperty("data").GetString()!).SequenceEqual(bytes), "Avatar video body");
        var published = profile.Current.AvatarVideo;
        Check(published is { MimeType: "video/mp4" } && published.Sha256 == TaoBlobCrypto.Hash(bytes) && profile.Current.Avatar == still,
            "Published video avatar is remembered with its still");

        await profile.PublishAsync(server, "New name", avatarEdited: false, null);
        Check(profile.Current.AvatarVideo == published, "A name change keeps the video avatar");
        handler.RejectVideo = true;
        Check(await profile.PublishAsync(server, "Name", avatarEdited: true, still, bytes) is { Length: > 0 }
            && profile.Current.Avatar == still && profile.Current.AvatarVideo is null, "A refused video leaves the still published");

        var downloaded = await server.GetAvatarVideoAsync(own.AccountId, published!);
        Check(downloaded.SequenceEqual(bytes) && !handler.Requests.Last().Signed, "Public avatar video fetched unsigned");
        try { await server.GetAvatarVideoAsync(own.AccountId, published! with { Sha256 = new string('0', 64) }); throw new Exception("Changed video accepted"); }
        catch (InvalidDataException) { }
    }

    /** The part of MainPage's TaoSyncPayload that decodes attachments. */
    private sealed record MessageShape(
        [property: System.Text.Json.Serialization.JsonPropertyName("attachments")] IReadOnlyList<TaoMessageAttachmentPayload> Attachments);

    private static void Check(bool value, string message) { if (!value) throw new InvalidOperationException(message); }
}
