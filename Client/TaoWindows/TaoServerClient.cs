using System.Net.Http.Headers;
using System.Security.Cryptography;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace TaoWindows;

internal sealed partial class TaoServerClient : IDisposable
{
    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower,
        PropertyNameCaseInsensitive = true
    };

    internal const string RequestV2Capability = "request-v2";
    internal const string SignedStatsCapability = "signed-stats";
    internal const string SignatureVersionHeader = "x-tao-signature-version";
    private static readonly System.Collections.Concurrent.ConcurrentDictionary<string, bool> RequestV2Servers = new(StringComparer.OrdinalIgnoreCase);

    private readonly Uri _baseUri;
    private readonly HttpMessageHandler _handler;
    private readonly HttpClient _httpClient;
    // Encrypted files go through a client without a whole-request timeout: HttpClient.Timeout also covers sending
    // the body, so 30 s failed an 85 MB upload on any uplink slower than about 23 Mbit/s. Each file request is
    // stopped by its own idle watchdog instead (TaoTransferIdle).
    private readonly HttpClient _fileHttpClient;
    private readonly TaoIdentityHandle _identity;
    private readonly string _deviceId;
    private readonly System.Collections.Concurrent.ConcurrentDictionary<string, Lazy<Task<byte[]>>> _miniAppIcons = new();
    private (TaoMapConfig? Config, DateTimeOffset FetchedAt, DateTimeOffset Until)? _mapConfig;
    /** The account's clock, key chains and server rules (docs/client.md "Account spaces"). */
    private TaoServerFacts Facts => _identity.Facts;
    private string OriginKey => _baseUri.GetLeftPart(UriPartial.Authority);
    internal bool SignsV2 => RequestV2Servers.TryGetValue(OriginKey, out var enabled) && enabled;
    internal Action<long>? PersistClockOffset { get; set; }
    internal bool SupportsMiniApps { get; private set; }
    internal bool SupportsMiniAppIcons { get; private set; }
    internal bool SupportsMiniAppOrder { get; private set; }
    /** How long a file upload or download may go without moving a byte (docs/client.md "File transfer"). */
    internal TimeSpan FileIdleTimeout { get; init; } = TimeSpan.FromSeconds(60);
    /**
     * The pause before a broken download is resumed. A reset from a broker restart or a network handover is
     * rarely over within milliseconds, and three immediate retries would all land in the same outage.
     */
    internal TimeSpan FileRetryPause { get; init; } = TimeSpan.FromSeconds(1);

    internal TaoServerClient(string serverUrl, TaoIdentityHandle identity, string deviceId, HttpMessageHandler? handler = null)
    {
        if (!Uri.TryCreate(serverUrl.TrimEnd('/') + "/", UriKind.Absolute, out var baseUri))
        {
            throw new ArgumentException(TaoText.Get("server_url_invalid"), nameof(serverUrl));
        }
        _baseUri = baseUri;
        if (_baseUri.Scheme != Uri.UriSchemeHttps && !_baseUri.IsLoopback)
        {
            throw new ArgumentException(TaoText.Get("server_url_https"), nameof(serverUrl));
        }
        // Both clients share one handler, and with it the connection pool.
        _handler = handler ?? TaoApiHttp.NewHandler(); // No cookies, no redirects (TaoApiHttp).
        _httpClient = new HttpClient(_handler, disposeHandler: false) { Timeout = TimeSpan.FromSeconds(30) };
        _fileHttpClient = new HttpClient(_handler, disposeHandler: false) { Timeout = Timeout.InfiniteTimeSpan };
        _identity = identity;
        _deviceId = deviceId;
    }

    /** A signed request answered 410: this account is gone, with the deletion statement and its signer when there is one. */
    internal event Action<TaoDeletionSignal>? AccountDeleted;

    /**
     * docs/protocol.md "Remote wipe": any signed request of this device answered 403 {"error":"device_wiped","by":…}.
     * Carries who the broker names ("admin" or "account") and, docs/protocol.md "Signed orders", the order and its signer.
     */
    internal event Action<TaoWipeSignal>? DeviceWiped;

    /**
     * docs/protocol.md "Frozen accounts": a signed request answered 403 {"error":"account_frozen","account_id":…}. Carries the
     * account it names: this one (the frozen notice) or the one the request reached (marked, its message not delivered).
     */
    internal event Action<string>? AccountFrozen;

    /**
     * docs/protocol.md "Key rotation and device keys": a signed request answered 401 {"error":"key_rotated"} — another device
     * reissued the account's keys; this PC takes its package and binds the new keys. Carries the answer's key_chain (raw
     * JSON, null when there is none): docs/protocol.md "Signed orders", the proof the device asks for.
     */
    internal event Action<string?>? KeyRotated;

    /** The last live socket's handshake was refused with 403: the next signed request says why (a wipe, most likely). */
    internal bool LastLiveRefused { get; private set; }

    internal async Task DeleteAccountAsync(CancellationToken cancellationToken = default)
    {
        // docs/protocol.md "Signed orders": the account's own signed statement; an old broker ignores it.
        using var response = await SendAsync(HttpMethod.Delete, "/v1/accounts/me", SignedDeletionBody(), cancellationToken);
        if (response.StatusCode == System.Net.HttpStatusCode.Gone) return;
        await EnsureSuccessAsync(response, cancellationToken);
    }

    internal async Task RegisterAccountAsync(string displayName, string? inviteCode = null, CancellationToken cancellationToken = default)
    {
        var registration = System.Text.Json.Nodes.JsonNode.Parse(TaoCore.RegistrationJson(_identity, displayName))!.AsObject();
        if (!string.IsNullOrEmpty(inviteCode)) registration["invite_code"] = inviteCode;
        using var content = new StringContent(registration.ToJsonString(), System.Text.Encoding.UTF8, "application/json");
        using var response = await _httpClient.PostAsync(new Uri(_baseUri, "v1/accounts"), content, cancellationToken);
        if (response.StatusCode == System.Net.HttpStatusCode.Conflict) return;
        await EnsureSuccessAsync(response, cancellationToken);
    }

    internal async Task<bool> CheckInvitationAsync(string code, CancellationToken cancellationToken = default)
    {
        using var response = await _httpClient.GetAsync(new Uri(_baseUri, $"v1/invites/{Uri.EscapeDataString(code)}"), cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        using var json = JsonDocument.Parse(await TaoResponseBytes.ReadAsync(response.Content, TaoResponseBytes.SmallResponseLimit, cancellationToken));
        return json.RootElement.TryGetProperty("valid", out var valid) && valid.ValueKind == JsonValueKind.True;
    }

    /**
     * The public GET /v1/server-info: the broker's public_url (docs/protocol.md "The broker's public address"; null when
     * it has none) and its capabilities. Unsigned, so it also asks an address this account has not moved to yet.
     */
    internal async Task<TaoServerInfo> GetServerInfoAsync(CancellationToken cancellationToken = default)
    {
        using var response = await _httpClient.GetAsync(new Uri(_baseUri, "v1/server-info"), cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        using var json = JsonDocument.Parse(await TaoResponseBytes.ReadAsync(response.Content, TaoResponseBytes.SmallResponseLimit, cancellationToken));
        var root = json.RootElement;
        var publicUrl = root.TryGetProperty("public_url", out var url) && url.ValueKind == JsonValueKind.String ? url.GetString() : null;
        var capabilities = root.TryGetProperty("capabilities", out var values) && values.ValueKind == JsonValueKind.Array
            ? values.EnumerateArray().Where(value => value.ValueKind == JsonValueKind.String).Select(value => value.GetString()!).ToHashSet(StringComparer.Ordinal)
            : new HashSet<string>(StringComparer.Ordinal);
        long? serverTime = root.TryGetProperty("server_time", out var timeEl) && timeEl.TryGetInt64(out var parsedTime) && parsedTime > 0 ? parsedTime : null;
        if (serverTime is { } st) Facts.Clock.Adopt(st, persist: PersistClockOffset);
        NoteCapabilities(capabilities);
        return new TaoServerInfo(publicUrl, capabilities, serverTime);
    }

    /** Signed GET /v1/server-info/stats (docs/protocol.md "Server stats"). */
    internal async Task<string> GetServerStatsJsonAsync(CancellationToken cancellationToken = default)
    {
        using var response = await SendAsync(HttpMethod.Get, "/v1/server-info/stats", [], cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        return System.Text.Encoding.UTF8.GetString(await TaoResponseBytes.ReadAsync(response.Content, TaoResponseBytes.SmallResponseLimit, cancellationToken));
    }

    /** GET /v1/system-messages?after=...&limit=... (docs/protocol.md "System messages"). */
    internal async Task<TaoSystemPage> GetSystemMessagesAsync(long after = 0, int limit = TaoSystemMessages.Page, CancellationToken cancellationToken = default)
    {
        using var response = await SendAsync(HttpMethod.Get, "/v1/system-messages", [], cancellationToken, $"?after={after}&limit={limit}");
        await EnsureSuccessAsync(response, cancellationToken);
        var json = System.Text.Encoding.UTF8.GetString(await TaoResponseBytes.ReadAsync(response.Content, 4 * 1024 * 1024, cancellationToken));
        return TaoSystemPage.FromJson(json);
    }

    /** PUT /v1/system-messages/read (docs/protocol.md "System messages"). */
    internal async Task<long> MarkSystemMessagesReadAsync(long upToId, CancellationToken cancellationToken = default)
    {
        var body = JsonSerializer.SerializeToUtf8Bytes(new { up_to_id = upToId }, JsonOptions);
        using var response = await SendAsync(HttpMethod.Put, "/v1/system-messages/read", body, cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        using var doc = JsonDocument.Parse(await TaoResponseBytes.ReadAsync(response.Content, TaoResponseBytes.SmallResponseLimit, cancellationToken));
        return doc.RootElement.TryGetProperty("read_up_to_id", out var el) && el.TryGetInt64(out var val) ? val : upToId;
    }

    internal async Task<bool> RequiresInvitationAsync(CancellationToken cancellationToken = default)
    {
        using var response = await _httpClient.GetAsync(new Uri(_baseUri, "v1/server-info"), cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        using var json = JsonDocument.Parse(await TaoResponseBytes.ReadAsync(response.Content, TaoResponseBytes.SmallResponseLimit, cancellationToken));
        return json.RootElement.TryGetProperty("registration", out var mode) && mode.GetString() == "invite";
    }

    /** Whether the live socket asks for the groups frame: the broker lists "groups". */
    internal bool LiveGroups { get; set; }

    /** Whether the live socket asks for the system frame: the broker lists "system-messages". */
    internal bool LiveSystem { get; set; }

    internal async Task<System.Net.WebSockets.ClientWebSocket> OpenLiveSocketAsync(CancellationToken cancellationToken)
    {
        var path = $"/v1/live/{Uri.EscapeDataString(_deviceId)}";
        var queryParts = new List<string>(4);
        if (LiveGroups) queryParts.Add("groups=1");
        if (LiveSystem) queryParts.Add("system=1");
        if (LiveMutes) queryParts.Add("mutes=1");
        if (LiveCalls) queryParts.Add("calls=1"); // Only when this build can take a call.
        var query = queryParts.Count == 0 ? "" : "?" + string.Join("&", queryParts);
        using var request = CreateSignedRequest(HttpMethod.Get, path, [], query);
        var socket = new System.Net.WebSockets.ClientWebSocket();
        socket.Options.CollectHttpResponseDetails = true;
        socket.Options.KeepAliveInterval = TimeSpan.FromSeconds(20);
        socket.Options.KeepAliveTimeout = TimeSpan.FromSeconds(20);
        foreach (var header in request.Headers.Where(header => header.Key.StartsWith("x-tao-", StringComparison.OrdinalIgnoreCase)))
            socket.Options.SetRequestHeader(header.Key, string.Join(",", header.Value));
        var uri = new UriBuilder(request.RequestUri!) { Scheme = _baseUri.Scheme == "https" ? "wss" : "ws", Port = _baseUri.IsDefaultPort ? -1 : _baseUri.Port }.Uri;
        try
        {
            using var timeout = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
            timeout.CancelAfter(TimeSpan.FromSeconds(20));
            await socket.ConnectAsync(uri, timeout.Token);
            LastLiveRefused = false;
            return socket;
        }
        catch
        {
            // A 403 (a wipe) or 410 (a deletion) handshake carries no order: the next signed request says it, with its signature.
            // So does a 401 (device_key_required, device_key_unknown): that request changes the signer, and the next handshake follows.
            LastLiveRefused = socket.HttpStatusCode is System.Net.HttpStatusCode.Unauthorized or System.Net.HttpStatusCode.Forbidden or System.Net.HttpStatusCode.Gone;
            socket.Dispose();
            throw;
        }
    }

    /// <summary>With <paramref name="bundleCode"/> the broker accepts at once when the contact issued that bundle (docs/protocol.md "Contact Bundle Invites").</summary>
    internal async Task<bool> RequestSubscriptionAsync(string contactAccountId, string? bundleCode = null, CancellationToken cancellationToken = default)
    {
        var body = JsonSerializer.SerializeToUtf8Bytes(
            new SubscriptionRequest(contactAccountId, bundleCode),
            JsonOptions);
        using var response = await SendAsync(HttpMethod.Post, "/v1/subscriptions/request", body, cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        using var json = JsonDocument.Parse(await TaoResponseBytes.ReadAsync(response.Content, TaoResponseBytes.SmallResponseLimit, cancellationToken));
        return json.RootElement.TryGetProperty("state", out var state) && state.GetString() == "accepted";
    }

    internal async Task<TaoPendingSubscriptions> GetPendingSubscriptionsAsync(CancellationToken cancellationToken = default)
    {
        using var response = await SendAsync(HttpMethod.Get, "/v1/subscriptions/pending", [], cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        return await DeserializeAsync<TaoPendingSubscriptions>(response, cancellationToken);
    }

    internal async Task RevokeSubscriptionAsync(string accountId, CancellationToken cancellationToken = default)
    {
        using var response = await SendAsync(HttpMethod.Post, "/v1/subscriptions/revoke",
            JsonSerializer.SerializeToUtf8Bytes(new { other_account_id = accountId }, JsonOptions), cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
    }

    internal async Task<TaoContactBundle> GetContactBundleAsync(string code, CancellationToken cancellationToken = default)
    {
        using var response = await _httpClient.GetAsync(new Uri(_baseUri, "v1/contact-bundles/" + Uri.EscapeDataString(code)), cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        var bytes = await TaoResponseBytes.ReadAsync(response.Content, 2 * 1024 * 1024, cancellationToken);
        var bundle = JsonSerializer.Deserialize<TaoContactBundle>(bytes, JsonOptions) ?? throw new InvalidDataException(TaoText.Get("contact_bundle_invalid"));
        foreach (var contact in bundle.Contacts ?? []) Facts.KeyChains.Register(contact.AccountId, contact.KeyChain?.GetRawText());
        return bundle;
    }

    internal async Task<TaoContactBundle> CreateContactBundleAsync(IReadOnlyList<string> accountIds, CancellationToken cancellationToken = default)
    {
        using var response = await SendAsync(HttpMethod.Post, "/v1/contact-bundles",
            JsonSerializer.SerializeToUtf8Bytes(new { account_ids = accountIds }, JsonOptions), cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        return await DeserializeAsync<TaoContactBundle>(response, cancellationToken);
    }

    /** docs/protocol.md "Frozen accounts": GET /v1/accounts/me/freeze, the one request a frozen account may sign. */
    internal async Task<TaoFreezeState> GetFreezeStateAsync(CancellationToken cancellationToken = default)
    {
        using var response = await SendAsync(HttpMethod.Get, "/v1/accounts/me/freeze", [], cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        return await DeserializeAsync<TaoFreezeState>(response, cancellationToken);
    }

    internal async Task<AccountProfile> GetAccountAsync(
        string accountId,
        CancellationToken cancellationToken = default)
    {
        TaoAccountIds.Require(accountId); // An id from the wire goes into a path only with an account id's form.
        var path = $"/v1/accounts/{Uri.EscapeDataString(accountId)}";
        using var response = await SendAsync(HttpMethod.Get, path, [], cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        var profile = await DeserializeAsync<AccountProfile>(response, cancellationToken);
        if (profile.AccountId != accountId) throw new InvalidDataException("The account lookup returned another account's keys.");
        Facts.KeyChains.Register(profile.AccountId, profile.KeyChain?.GetRawText());
        return profile;
    }

    /** Without <paramref name="setAvatar"/> the avatar is omitted: a PUT that sets or clears it also drops a video avatar. */
    internal async Task<AccountProfile> UpdateOwnProfileAsync(
        string displayName,
        bool setAvatar,
        TaoMessageAttachmentPayload? avatar,
        CancellationToken cancellationToken = default)
    {
        var accountAvatar = avatar is null
            ? null
            : new AccountAvatar(avatar.Kind, avatar.Filename, avatar.MimeType, avatar.Data);
        var body = setAvatar
            ? JsonSerializer.SerializeToUtf8Bytes(new AccountProfileUpdate(displayName, accountAvatar), JsonOptions)
            : JsonSerializer.SerializeToUtf8Bytes(new { display_name = displayName }, JsonOptions);
        using var response = await SendAsync(HttpMethod.Put, "/v1/accounts/me/profile", body, cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        return await DeserializeAsync<AccountProfile>(response, cancellationToken);
    }

    /// <summary>docs/protocol.md "Key bundle v2": this account's checkable signature over its own keys.</summary>
    internal async Task<AccountProfile> UpdateOwnKeysAsync(KeyBundle bundle, CancellationToken cancellationToken = default)
    {
        var body = JsonSerializer.SerializeToUtf8Bytes(new KeyBundleUpdate(bundle), JsonOptions);
        using var response = await SendAsync(HttpMethod.Put, "/v1/accounts/me/keys", body, cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        return await DeserializeAsync<AccountProfile>(response, cancellationToken);
    }

    internal async Task<AccountProfile> UploadOwnAvatarVideoAsync(byte[] mp4, CancellationToken cancellationToken = default)
    {
        if (mp4.Length == 0 || mp4.Length > TaoAvatarVideo.MaxBytes) throw new InvalidDataException(TaoText.Get("avatar_video_limit"));
        var body = JsonSerializer.SerializeToUtf8Bytes(new { mime_type = "video/mp4", data = TaoCore.EncodeBase64Url(mp4) }, JsonOptions);
        using var response = await SendAsync(HttpMethod.Put, "/v1/accounts/me/avatar-video", body, cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        return await DeserializeAsync<AccountProfile>(response, cancellationToken);
    }

    /** Public and unsigned; the caller checks the bytes against the digest it was announced with. */
    internal async Task<byte[]> GetAvatarVideoAsync(string accountId, TaoAvatarVideo video, CancellationToken cancellationToken = default)
    {
        if (!video.IsValid) throw new InvalidDataException("Invalid video avatar descriptor.");
        using var request = new HttpRequestMessage(HttpMethod.Get, new Uri(_baseUri, $"/v1/accounts/{Uri.EscapeDataString(accountId)}/avatar-video"));
        using var response = await _httpClient.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        if (response.Content.Headers.ContentType?.MediaType is { } type && type != "video/mp4")
            throw new InvalidDataException("Invalid video avatar content type.");
        var bytes = await TaoResponseBytes.ReadAsync(response.Content, (int)video.SizeBytes, cancellationToken);
        if (bytes.LongLength != video.SizeBytes || TaoBlobCrypto.Hash(bytes) != video.Sha256)
            throw new InvalidDataException(TaoText.Get("avatar_video_changed"));
        return bytes;
    }

    internal async Task RemoveRosterContactAsync(string accountId, CancellationToken cancellationToken = default)
    {
        using var response = await SendAsync(HttpMethod.Delete, $"/v1/roster/{Uri.EscapeDataString(accountId)}", [], cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
    }

    /** Without a known <paramref name="kind"/> (person or bot) the broker keeps the stored one. */
    internal async Task AddRosterContactAsync(string accountId, string? kind = null, CancellationToken cancellationToken = default)
    {
        var body = kind is "person" or "bot" ? JsonSerializer.SerializeToUtf8Bytes(new { kind }) : "{}"u8.ToArray();
        using var response = await SendAsync(
            HttpMethod.Put,
            $"/v1/roster/{Uri.EscapeDataString(accountId)}",
            body,
            cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
    }

    /** The account's public profile picture, or null when it has none; nothing signs or stores it. */
    internal async Task<byte[]?> GetAccountAvatarAsync(string accountId, CancellationToken cancellationToken = default)
    {
        using var request = new HttpRequestMessage(HttpMethod.Get, new Uri(_baseUri, $"/v1/accounts/{Uri.EscapeDataString(accountId)}/avatar"));
        using var response = await _httpClient.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, cancellationToken);
        if (response.StatusCode == System.Net.HttpStatusCode.NotFound) return null;
        await EnsureSuccessAsync(response, cancellationToken);
        if (response.Content.Headers.ContentType?.MediaType is not { } type || !type.StartsWith("image/", StringComparison.OrdinalIgnoreCase)) return null;
        return await TaoResponseBytes.ReadAsync(response.Content, 4 * 1024 * 1024, cancellationToken);
    }

    internal async Task<AIModelsResponse> GetAIModelsAsync(CancellationToken cancellationToken = default)
    {
        using var response = await SendAsync(HttpMethod.Get, "/v1/ai/models", [], cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        return await DeserializeAsync<AIModelsResponse>(response, cancellationToken);
    }

    internal async Task<AICompleteResponse> CompleteAIAsync(
        string prompt,
        string text,
        string model = "openai/gpt-4o-mini",
        CancellationToken cancellationToken = default)
    {
        var body = JsonSerializer.SerializeToUtf8Bytes(new AICompleteRequest(model, prompt, text), JsonOptions);
        using var response = await SendAsync(HttpMethod.Post, "/v1/ai/complete", body, cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        return await DeserializeAsync<AICompleteResponse>(response, cancellationToken);
    }

    internal async Task<bool> GetPresenceAsync(string accountId, CancellationToken cancellationToken = default)
    {
        using var response = await SendAsync(HttpMethod.Get, $"/v1/presence/{Uri.EscapeDataString(accountId)}", [], cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        using var json = JsonDocument.Parse(await TaoResponseBytes.ReadAsync(response.Content, TaoResponseBytes.SmallResponseLimit, cancellationToken));
        var root = json.RootElement;
        if (!root.TryGetProperty("account_id", out var id) || id.GetString() != accountId) throw new InvalidDataException("Presence response names another account.");
        return root.TryGetProperty("online", out var online) && online.ValueKind == JsonValueKind.True;
    }

    internal async Task<PinnedMessagesResponse> GetPinnedMessagesAsync(
        string peerAccountId,
        CancellationToken cancellationToken = default)
    {
        var path = $"/v1/chats/{Uri.EscapeDataString(peerAccountId)}/pins";
        using var response = await SendAsync(HttpMethod.Get, path, [], cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        return await DeserializeAsync<PinnedMessagesResponse>(response, cancellationToken);
    }

    internal async Task PinMessageAsync(
        string peerAccountId,
        string? clientMessageId,
        string? transportMessageId,
        CancellationToken cancellationToken = default)
    {
        var body = JsonSerializer.SerializeToUtf8Bytes(
            new PinMessageRequest(new ChatMessageReference(clientMessageId, transportMessageId)),
            JsonOptions);
        using var response = await SendAsync(
            HttpMethod.Post,
            $"/v1/chats/{Uri.EscapeDataString(peerAccountId)}/pins",
            body,
            cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
    }

    /**
     * docs/protocol.md "Read State": this account has read the chat up to `serverSequence`, so its other devices stop
     * counting those messages as unread. The broker keeps the highest position it was told.
     */
    internal async Task<TaoReadState> GetReadStateAsync(CancellationToken cancellationToken = default)
    {
        using var response = await SendAsync(HttpMethod.Get, "/v1/read-state", [], cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        return await DeserializeAsync<TaoReadState>(response, cancellationToken);
    }

    internal async Task MarkChatUnreadAsync(string chatId, CancellationToken cancellationToken = default)
    {
        using var response = await SendAsync(HttpMethod.Put, $"/v1/chats/{Uri.EscapeDataString(chatId)}/read",
            JsonSerializer.SerializeToUtf8Bytes(new { unread = true }, JsonOptions), cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
    }

    internal async Task ReportChatReadAsync(
        string peerAccountId,
        long serverSequence,
        CancellationToken cancellationToken = default)
    {
        var body = JsonSerializer.SerializeToUtf8Bytes(new ReadReportRequest(serverSequence), JsonOptions);
        using var response = await SendAsync(
            HttpMethod.Put,
            $"/v1/chats/{Uri.EscapeDataString(peerAccountId)}/read",
            body,
            cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
    }

    internal async Task DeletePinnedMessageAsync(
        string peerAccountId,
        string pinId,
        CancellationToken cancellationToken = default)
    {
        using var response = await SendAsync(
            HttpMethod.Delete,
            $"/v1/chats/{Uri.EscapeDataString(peerAccountId)}/pins/{Uri.EscapeDataString(pinId)}",
            [],
            cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
    }

    internal async Task<ChatBannerResponse> GetChatBannerAsync(
        string botAccountId,
        CancellationToken cancellationToken = default)
    {
        var path = $"/v1/chats/{Uri.EscapeDataString(botAccountId)}/banner";
        using var response = await SendAsync(HttpMethod.Get, path, [], cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        return await DeserializeAsync<ChatBannerResponse>(response, cancellationToken);
    }

    internal async Task<RosterResponse> GetRosterAsync(CancellationToken cancellationToken = default)
    {
        using var response = await SendAsync(HttpMethod.Get, "/v1/roster", [], cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        var roster = await DeserializeAsync<RosterResponse>(response, cancellationToken);
        foreach (var contact in roster.Contacts ?? []) Facts.KeyChains.Register(contact.AccountId, contact.KeyChain?.GetRawText());
        return roster;
    }

    internal async Task<HistoryPage> GetHistoryAsync(
        long beforeSequence,
        CancellationToken cancellationToken = default)
    {
        using var response = await SendAsync(
            HttpMethod.Get,
            $"/v1/history/{Uri.EscapeDataString(_deviceId)}",
            [],
            cancellationToken,
            $"?limit=500&before_sequence={beforeSequence}");
        await EnsureSuccessAsync(response, cancellationToken);
        return await DeserializeAsync<HistoryPage>(response, cancellationToken);
    }

    internal async Task<InboxResponse> GetInboxAsync(CancellationToken cancellationToken = default)
    {
        var path = $"/v1/inbox/{Uri.EscapeDataString(_deviceId)}";
        using var response = await SendAsync(HttpMethod.Get, path, [], cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        return await DeserializeAsync<InboxResponse>(response, cancellationToken);
    }

    internal async Task AcknowledgeMessagesAsync(
        IReadOnlyList<string> messageIds,
        CancellationToken cancellationToken = default)
    {
        if (messageIds.Count == 0)
        {
            return;
        }

        var body = JsonSerializer.SerializeToUtf8Bytes(new AcknowledgeRequest(messageIds), JsonOptions);
        using var response = await SendAsync(
            HttpMethod.Post,
            $"/v1/inbox/{Uri.EscapeDataString(_deviceId)}/ack",
            body,
            cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
    }

    internal async Task<bool> SupportsMiniAppLaunchpadAsync()
    {
        using var response = await SendAsync(HttpMethod.Get, "/v1/server-info", [], default);
        await EnsureSuccessAsync(response, default);
        using var info = JsonDocument.Parse(await response.Content.ReadAsByteArrayAsync());
        var capabilities = info.RootElement.TryGetProperty("capabilities", out var values) && values.ValueKind == JsonValueKind.Array
            ? values.EnumerateArray().Select(value => value.GetString()).ToHashSet() : [];
        SupportsMiniApps = capabilities.Contains("mini-apps");
        SupportsMiniAppIcons = capabilities.Contains("mini-apps-icons");
        SupportsMiniAppOrder = capabilities.Contains("mini-apps-order");
        return capabilities.Contains("mini-apps-launchpad");
    }

    internal async Task<byte[]> GetMiniAppIconAsync(string instanceId, string hash)
    {
        if (!SupportsMiniAppIcons) throw new InvalidOperationException("Mini App icons not supported");
        if (_miniAppIcons.Count >= 256 && !_miniAppIcons.ContainsKey(hash))
            _miniAppIcons.TryRemove(_miniAppIcons.Keys.First(), out _);
        var load = _miniAppIcons.GetOrAdd(hash, _ => new Lazy<Task<byte[]>>(async () => {
            using var response = await SendAsync(HttpMethod.Get, $"/v1/mini-apps/{Uri.EscapeDataString(instanceId)}/icon", [], default);
            await EnsureSuccessAsync(response, default);
            if (response.Content.Headers.ContentType?.MediaType is not ("image/png" or "image/jpeg" or "image/webp"))
                throw new InvalidDataException("Unsupported Mini App icon");
            await using var stream = await response.Content.ReadAsStreamAsync();
            var buffer = new byte[65537];
            var count = 0;
            while (count < buffer.Length) {
                var read = await stream.ReadAsync(buffer.AsMemory(count));
                if (read == 0) break;
                count += read;
            }
            var bytes = buffer[..count];
            if (count > 65536 || Convert.ToHexString(SHA256.HashData(bytes)).ToLowerInvariant() != hash)
                throw new InvalidDataException("Mini App icon changed; refresh the list");
            return bytes;
        }));
        try { return await load.Value; }
        catch { _miniAppIcons.TryRemove(hash, out _); throw; }
    }

    internal async Task<MiniAppListResponse> GetMiniAppsAsync()
    {
        using var response = await SendAsync(HttpMethod.Get, "/v1/mini-apps", [], default);
        await EnsureSuccessAsync(response, default);
        return await DeserializeAsync<MiniAppListResponse>(response, default);
    }

    internal async Task<MiniAppListResponse> OrderMiniAppsAsync(IEnumerable<string> instanceIds)
    {
        var body = JsonSerializer.SerializeToUtf8Bytes(new { instance_ids = instanceIds });
        using var response = await SendAsync(HttpMethod.Put, "/v1/mini-apps/order", body, default);
        await EnsureSuccessAsync(response, default);
        return await DeserializeAsync<MiniAppListResponse>(response, default);
    }

    internal async Task DeleteMiniAppAsync(string instanceId)
    {
        using var response = await SendAsync(HttpMethod.Delete, $"/v1/mini-apps/{Uri.EscapeDataString(instanceId)}", [], default);
        await EnsureSuccessAsync(response, default);
    }

    internal async Task<MiniAppSummary> PinMiniAppAsync(string instanceId, bool pinned)
    {
        var body = JsonSerializer.SerializeToUtf8Bytes(new { pinned });
        using var response = await SendAsync(HttpMethod.Put, $"/v1/mini-apps/{Uri.EscapeDataString(instanceId)}/pin", body, default);
        await EnsureSuccessAsync(response, default);
        return await DeserializeAsync<MiniAppSummary>(response, default);
    }

    internal async Task<MiniAppStateResponse> GetMiniAppStateAsync(
        string instanceId,
        CancellationToken cancellationToken = default)
    {
        var path = $"/v1/mini-apps/{Uri.EscapeDataString(instanceId)}/state";
        using var response = await SendAsync(HttpMethod.Get, path, [], cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        return await DeserializeAsync<MiniAppStateResponse>(response, cancellationToken);
    }

    internal async Task SendMiniAppEventAsync(
        string instanceId,
        string eventId,
        JsonElement eventPayload,
        CancellationToken cancellationToken = default)
    {
        var path = $"/v1/mini-apps/{Uri.EscapeDataString(instanceId)}/events";
        var body = JsonSerializer.SerializeToUtf8Bytes(
            new MiniAppEventSendRequest(eventId, eventPayload), JsonOptions);
        using var response = await SendAsync(HttpMethod.Post, path, body, cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
    }

    internal async Task<MiniAppStateResponse> SetMiniAppStateAsync(
        string instanceId,
        JsonElement state,
        long expectedVersion,
        CancellationToken cancellationToken = default)
    {
        var path = $"/v1/mini-apps/{Uri.EscapeDataString(instanceId)}/state";
        var body = JsonSerializer.SerializeToUtf8Bytes(
            new MiniAppStateUpdate(expectedVersion, state), JsonOptions);
        using var response = await SendAsync(HttpMethod.Put, path, body, cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        return await DeserializeAsync<MiniAppStateResponse>(response, cancellationToken);
    }

    internal async Task<Uri> CreateMiniAppLaunchUrlAsync(
        string instanceId,
        CancellationToken cancellationToken = default)
    {
        using (var infoResponse = await SendAsync(HttpMethod.Get, "/v1/server-info", [], cancellationToken))
        {
            await EnsureSuccessAsync(infoResponse, cancellationToken);
            using var info = JsonDocument.Parse(await infoResponse.Content.ReadAsByteArrayAsync(cancellationToken));
            if (!info.RootElement.TryGetProperty("capabilities", out var capabilities)
                || capabilities.ValueKind != JsonValueKind.Array
                || !capabilities.EnumerateArray().Any(value =>
                    value.ValueKind == JsonValueKind.String && value.GetString() == "mini-apps"))
            {
                throw new InvalidOperationException(TaoText.Get("mini_apps_unsupported"));
            }
        }

        var path = $"/v1/mini-apps/{Uri.EscapeDataString(instanceId)}/launch";
        using var response = await SendAsync(HttpMethod.Post, path, [], cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        var launch = await DeserializeAsync<MiniAppLaunchResponse>(response, cancellationToken);
        return new Uri(_baseUri, launch.Url);
    }

    internal async Task<TaoWeState> GetWeAsync(CancellationToken cancellationToken = default)
    {
        using var response = await SendAsync(HttpMethod.Get, "/v1/we", [], cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        var we = await DeserializeAsync<TaoWeState>(response, cancellationToken);
        foreach (var member in we.Members ?? []) Facts.KeyChains.Register(member.AccountId, member.KeyChain?.GetRawText());
        return we;
    }

    /** PUT /v1/we/document: the next list of We this account, the server admin, signed (docs/protocol.md "We's signed member list"). */
    internal async Task<TaoWeState> PutWeDocumentAsync(TaoGroupDocument document, CancellationToken cancellationToken = default)
    {
        var body = JsonSerializer.SerializeToUtf8Bytes(new { document });
        using var response = await SendAsync(HttpMethod.Put, "/v1/we/document", body, cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        return await DeserializeAsync<TaoWeState>(response, cancellationToken);
    }

    /** GET /v1/we/revisions: We's chain of signed member lists, each with its after_sequence (docs/protocol.md "We's signed member list"). */
    internal async Task<IReadOnlyList<TaoGroupRevision>> GetWeRevisionsAsync(CancellationToken cancellationToken = default)
    {
        using var response = await SendAsync(HttpMethod.Get, "/v1/we/revisions", [], cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        using var json = JsonDocument.Parse(await TaoResponseBytes.ReadAsync(response.Content, 4 * 1024 * 1024, cancellationToken));
        if (!json.RootElement.TryGetProperty("revisions", out var items) || items.ValueKind != JsonValueKind.Array) return [];
        return items.EnumerateArray().Select(TaoGroups.ReadRevision).Where(record => record.Document.GroupId == TaoWe.ChatId).ToList();
    }

    internal async Task<TaoWeResult> SendWeCopiesAsync(IEnumerable<JsonElement> copies, CancellationToken cancellationToken = default)
    {
        copies = SignedNow(copies); // docs/client.md "Retired keys": queued under a retired key, signed again.
        using var response = await SendAsync(HttpMethod.Post, "/v1/we/messages",
            JsonSerializer.SerializeToUtf8Bytes(new { copies }, JsonOptions), cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        return await DeserializeAsync<TaoWeResult>(response, cancellationToken);
    }

    // ---- docs/protocol.md "Groups" ----

    /** GET /v1/groups: the groups this account is or was in (every group, for the server admin), the admin and the revision. */
    internal async Task<TaoGroupsAnswer> GetGroupsAsync(CancellationToken cancellationToken = default)
    {
        using var response = await SendAsync(HttpMethod.Get, "/v1/groups", [], cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        var answer = await DeserializeAsync<TaoGroupsAnswer>(response, cancellationToken);
        if (answer.Admin is { } admin) Facts.KeyChains.Register(admin.AccountId, admin.KeyChain?.GetRawText());
        foreach (var member in (answer.Groups ?? []).SelectMany(group => group.Members ?? []))
            Facts.KeyChains.Register(member.AccountId, member.KeyChain?.GetRawText());
        return answer;
    }

    /** GET /v1/groups/{id}/revisions: the whole chain this account may see, each with its after_sequence. */
    internal async Task<TaoGroupChain> GetGroupRevisionsAsync(string groupId, CancellationToken cancellationToken = default)
    {
        using var response = await SendAsync(HttpMethod.Get, $"/v1/groups/{Uri.EscapeDataString(groupId)}/revisions", [], cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        using var json = JsonDocument.Parse(await response.Content.ReadAsByteArrayAsync(cancellationToken));
        IEnumerable<JsonElement> Items(string name) => json.RootElement.TryGetProperty(name, out var items) && items.ValueKind == JsonValueKind.Array
            ? items.EnumerateArray() : [];
        return new TaoGroupChain(Items("revisions").Select(TaoGroups.ReadRevision).ToList(), Items("leaves").Select(TaoGroups.ReadLeave).ToList());
    }

    /** PUT /v1/groups/{id}: the admin's next signed revision (revision 1 makes the group). */
    internal async Task<TaoGroupWire> PutGroupAsync(TaoGroupDocument document, IReadOnlyList<string>? readd = null, CancellationToken cancellationToken = default)
    {
        var body = JsonSerializer.SerializeToUtf8Bytes(new { document, readd = readd ?? [] });
        using var response = await SendAsync(HttpMethod.Put, $"/v1/groups/{Uri.EscapeDataString(document.GroupId)}", body, cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        return await DeserializeAsync<TaoGroupWire>(response, cancellationToken);
    }

    /** POST /v1/groups/{id}/leave with this account's signed statement. */
    internal async Task LeaveGroupAsync(TaoGroupLeave statement, CancellationToken cancellationToken = default)
    {
        var body = JsonSerializer.SerializeToUtf8Bytes(new { statement });
        using var response = await SendAsync(HttpMethod.Post, $"/v1/groups/{Uri.EscapeDataString(statement.GroupId!)}/leave", body, cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
    }

    /** POST /v1/groups/{id}/messages: the copies of one message, answered as We's. */
    internal async Task<TaoWeResult> SendGroupCopiesAsync(string groupId, IEnumerable<JsonElement> copies, CancellationToken cancellationToken = default)
    {
        copies = SignedNow(copies); // docs/client.md "Retired keys": queued under a retired key, signed again.
        using var response = await SendAsync(HttpMethod.Post, $"/v1/groups/{Uri.EscapeDataString(groupId)}/messages",
            JsonSerializer.SerializeToUtf8Bytes(new { copies }, JsonOptions), cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        return await DeserializeAsync<TaoWeResult>(response, cancellationToken);
    }

    /** server-info's `group_bot` (docs/protocol.md "The group bot"): the bot the admin may put in a group, or null. */
    internal async Task<TaoGroupMember?> GetGroupBotAsync(CancellationToken cancellationToken = default)
    {
        using var response = await SendAsync(HttpMethod.Get, "/v1/server-info", [], cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        using var info = JsonDocument.Parse(await response.Content.ReadAsByteArrayAsync(cancellationToken));
        return info.RootElement.TryGetProperty("group_bot", out var bot) && bot.ValueKind == JsonValueKind.Object
            ? bot.Deserialize<TaoGroupMember>() : null;
    }

    /** The people of GET /v1/server-admin (signed by the admin's device), with their circle, for the admin's New Group. */
    internal async Task<IReadOnlyList<(string AccountId, string Name, string Circle)>> GetServerPeopleAsync(CancellationToken cancellationToken = default)
    {
        using var response = await SendAsync(HttpMethod.Get, "/v1/server-admin", [], cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        using var json = JsonDocument.Parse(await response.Content.ReadAsByteArrayAsync(cancellationToken));
        if (!json.RootElement.TryGetProperty("people", out var people) || people.ValueKind != JsonValueKind.Array) return [];
        string Text(JsonElement item, string field) => item.TryGetProperty(field, out var value) && value.ValueKind == JsonValueKind.String ? value.GetString() ?? "" : "";
        return people.EnumerateArray().Where(item => Text(item, "account_id").Length > 0 && !TaoTechnical.IsTechnicalRow(item))
            .Select(item => (Text(item, "account_id"), Text(item, "display_name") is { Length: > 0 } name ? name : Text(item, "account_id"),
                Text(item, "circle") is { Length: > 0 } circle ? circle : "member"))
            .ToList();
    }

    internal async Task<SendMessageResponse> SendEnvelopeAsync(
        string envelopeJson,
        CancellationToken cancellationToken = default)
    {
        var body = System.Text.Encoding.UTF8.GetBytes(SignedNow(envelopeJson)); // docs/client.md "Retired keys".
        using var response = await SendAsync(HttpMethod.Post, "/v1/messages", body, cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        return await DeserializeAsync<SendMessageResponse>(response, cancellationToken);
    }

    /** POST /v1/messages/delete (docs/protocol.md "Deleting Messages"); the body is what the outbox queued. */
    internal async Task DeleteMessagesAsync(string bodyJson, CancellationToken cancellationToken = default)
    {
        using var response = await SendAsync(HttpMethod.Post, "/v1/messages/delete", System.Text.Encoding.UTF8.GetBytes(bodyJson), cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
    }

    internal async Task<TaoFileVaultConfiguration?> GetFileVaultConfigurationAsync(CancellationToken cancellationToken = default)
    {
        var info = await FileVaultJsonAsync<JsonElement>(HttpMethod.Get, "/v1/server-info", null, cancellationToken);
        return TaoFileGrant.Advertised(info);
    }

    internal async Task<bool> GetFileVaultEnabledAsync(CancellationToken cancellationToken = default) =>
        (await FileVaultJsonAsync<TaoFileVaultPreference>(HttpMethod.Get, "/v1/accounts/me/file-vault", null, cancellationToken)).Enabled;

    internal async Task<bool> SetFileVaultEnabledAsync(bool enabled, CancellationToken cancellationToken = default) =>
        (await FileVaultJsonAsync<TaoFileVaultPreference>(HttpMethod.Put, "/v1/accounts/me/file-vault", new { enabled }, cancellationToken)).Enabled;

    internal async Task<bool> AddFileReaderAsync(string fileId, string accountId, CancellationToken cancellationToken = default)
    {
        try
        {
            _ = await FileVaultJsonAsync<JsonElement>(HttpMethod.Post, $"/v1/files/{Uri.EscapeDataString(fileId)}/readers", new { account_id = accountId }, cancellationToken);
            return true;
        }
        catch (TaoFileVaultRequestException error) when (error.StatusCode == System.Net.HttpStatusCode.NotFound
            && error.ErrorCode == "file_not_found") { return false; }
    }

    internal Task<AccountProfile> GetFileVaultAccountAsync(string accountId, CancellationToken cancellationToken = default) =>
        FileVaultJsonAsync<AccountProfile>(HttpMethod.Get, $"/v1/accounts/{Uri.EscapeDataString(accountId)}", null, cancellationToken);

    internal async Task SendFileGrantEnvelopeAsync(string envelopeJson, CancellationToken cancellationToken = default)
    {
        using var envelope = JsonDocument.Parse(SignedNow(envelopeJson)); // docs/client.md "Retired keys".
        _ = await FileVaultJsonAsync<JsonElement>(HttpMethod.Post, "/v1/messages", envelope.RootElement, cancellationToken);
    }

    private async Task<T> FileVaultJsonAsync<T>(HttpMethod method, string path, object? payload, CancellationToken cancellationToken)
    {
        var body = payload is null ? Array.Empty<byte>() : JsonSerializer.SerializeToUtf8Bytes(payload, JsonOptions);
        try
        {
            using var response = await SendAsync(method, path, body, cancellationToken);
            var bytes = await TaoResponseBytes.ReadAsync(response.Content,
                response.IsSuccessStatusCode ? 1024 * 1024 : TaoResponseBytes.SmallResponseLimit, cancellationToken);
            if (!response.IsSuccessStatusCode)
            {
                string? code = null;
                try
                {
                    using var error = JsonDocument.Parse(bytes);
                    var root = error.RootElement;
                    if (root.ValueKind == JsonValueKind.Object)
                    {
                        if (root.TryGetProperty("code", out var value) && value.ValueKind == JsonValueKind.String) code = value.GetString();
                        else if (root.TryGetProperty("error", out value) && value.ValueKind == JsonValueKind.String) code = value.GetString();
                    }
                    // The broker uses this exact legacy string for opaque file 404s.
                    if (code == "file not found") code = "file_not_found";
                }
                catch (JsonException) { }
                throw new TaoFileVaultRequestException(response.StatusCode, code);
            }
            return JsonSerializer.Deserialize<T>(bytes, JsonOptions) ?? throw new InvalidDataException("Invalid file vault response.");
        }
        catch (OperationCanceledException error) when (!cancellationToken.IsCancellationRequested)
        {
            throw new TimeoutException(TaoText.Get("vault_timeout"), error);
        }
    }

    internal async Task<HashSet<string>> GetCapabilitiesAsync(CancellationToken cancellationToken = default)
    {
        using var response = await SendAsync(HttpMethod.Get, "/v1/server-info", [], cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        using var info = JsonDocument.Parse(await response.Content.ReadAsByteArrayAsync(cancellationToken));
        var root = info.RootElement;
        if (root.TryGetProperty("server_time", out var timeEl) && timeEl.TryGetInt64(out var parsedTime) && parsedTime > 0)
        {
            Facts.Clock.Adopt(parsedTime, persist: PersistClockOffset);
        }
        var capabilities = root.TryGetProperty("capabilities", out var values) && values.ValueKind == JsonValueKind.Array
            ? values.EnumerateArray().Where(value => value.ValueKind == JsonValueKind.String).Select(value => value.GetString()!).ToHashSet()
            : [];
        NoteCapabilities(capabilities);
        TaoContentRules.Learn(capabilities, Facts); // Key-bundle-v2 and we-signed.
        return capabilities;
    }

    /**
     * The server's map styles (docs/protocol.md "Maps"), or null when it draws no maps. Asked only when server-info
     * advertises "maps", and kept for at most a day (an hour when there are none, so a server that starts drawing
     * maps is noticed). The URLs may carry the map provider's key: no exception here ever contains them.
     */
    internal async Task<TaoMapConfig?> GetMapConfigAsync(DateTimeOffset? now = null, CancellationToken cancellationToken = default)
    {
        var time = now ?? DateTimeOffset.UtcNow;
        if (_mapConfig is { } cached && time >= cached.FetchedAt && time < cached.Until) return cached.Config;
        TaoMapConfig? config = null;
        if ((await GetCapabilitiesAsync(cancellationToken)).Contains("maps"))
        {
            using var response = await SendAsync(HttpMethod.Get, "/v1/maps/config", [], cancellationToken);
            if (response.StatusCode != System.Net.HttpStatusCode.NotFound)
            {
                if (!response.IsSuccessStatusCode)
                    throw new HttpRequestException(TaoText.Get("map_server_status", (int)response.StatusCode), null, response.StatusCode);
                using var json = JsonDocument.Parse(await TaoResponseBytes.ReadAsync(response.Content, TaoResponseBytes.SmallResponseLimit, cancellationToken));
                config = TaoMapConfig.Read(json.RootElement);
            }
        }
        _mapConfig = (config, time, time + (config is null ? TimeSpan.FromHours(1) : TimeSpan.FromDays(1)));
        return config;
    }

    internal async Task<SendMessageResponse> SendSavedEnvelopeAsync(string envelopeJson, CancellationToken cancellationToken = default)
    {
        using var response = await SendAsync(HttpMethod.Post, "/v1/saved-messages", System.Text.Encoding.UTF8.GetBytes(SignedNow(envelopeJson)), cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        return await DeserializeAsync<SendMessageResponse>(response, cancellationToken);
    }

    /**
     * Encrypts and uploads a file (docs/protocol.md "Opaque file transport"). With <paramref name="raw"/> — the
     * broker lists "raw-file-upload" — the ciphertext itself is the body, a quarter fewer bytes than its base64 in
     * the JSON form. A file over 64 MiB less 28 bytes goes in parts (docs/protocol.md "Big files in parts"): each
     * part sealed under the file's one key and uploaded in turn, again when its upload breaks off; the parts already
     * up are kept while the app runs (<see cref="TaoFilePartUploads"/>), so sending the same file again uploads only
     * what is missing. Encrypting, hashing and signing is CPU work: callers run this off the UI thread.
     */
    internal async Task<TaoBlobDescriptor> UploadFileAsync(string recipientAccountId, byte[] plaintext, bool raw = false, CancellationToken cancellationToken = default)
    {
        var size = TaoBlobCrypto.PartPlaintextBytes;
        if (plaintext.Length <= size)
        {
            var key = RandomNumberGenerator.GetBytes(32);
            try { return await UploadPartAsync(recipientAccountId, plaintext, key, raw, cancellationToken); }
            finally { CryptographicOperations.ZeroMemory(key); }
        }
        var resume = TaoFilePartUploads.Key(_baseUri.AbsoluteUri, TaoCore.ReadPublicIdentity(_identity).AccountId, recipientAccountId, plaintext);
        var progress = TaoFilePartUploads.Shared.Progress(resume) ?? new TaoFilePartUploads.Upload(RandomNumberGenerator.GetBytes(32), []);
        for (var offset = progress.Parts.Count * (long)size; offset < plaintext.LongLength; offset += size)
        {
            var length = (int)Math.Min(size, plaintext.LongLength - offset);
            var part = await UploadPartAsync(recipientAccountId, plaintext.AsMemory((int)offset, length), progress.Key, raw, cancellationToken);
            progress = progress with { Parts = [.. progress.Parts, part] };
            TaoFilePartUploads.Shared.Record(resume, progress);
        }
        TaoFilePartUploads.Shared.Record(resume, null);
        var first = progress.Parts[0];
        var blob = new TaoBlobDescriptor(first.FileId, first.KeyB64, first.Sha256, plaintext.LongLength,
            progress.Parts.Select(one => new TaoBlobPart(one.FileId, one.Sha256, one.SizeBytes + 28)).ToList());
        blob.Validate();
        return blob;
    }

    /**
     * Seals one encrypted file — a whole small one, or one part — under <paramref name="key"/> and uploads it, as a
     * fresh signed request each time a broken upload is tried again (up to three more). The receipt must describe
     * exactly the bytes sent. Returns the one-file descriptor.
     */
    private async Task<TaoBlobDescriptor> UploadPartAsync(string recipientAccountId, ReadOnlyMemory<byte> plaintext, byte[] key, bool raw,
        CancellationToken cancellationToken)
    {
        var encrypted = TaoBlobCrypto.Seal(plaintext.Span, key);
        var digest = TaoBlobCrypto.Hash(encrypted);
        // The raw form names the recipient in the path because the signature covers the path and the body, not the query.
        // docs/protocol.md "Group files": a group's file goes once, as the group's, raw at /v1/files/raw/{group_id}.
        var (path, body, mediaType) = recipientAccountId == TaoWe.ChatId || (TaoGroups.IsGroupId(recipientAccountId) && !raw)
            ? ("/v1/files", JsonSerializer.SerializeToUtf8Bytes(new { chat_id = recipientAccountId, ciphertext = TaoBlobCrypto.Encode(encrypted) }), "application/json")
            : raw
            ? ($"/v1/files/raw/{Uri.EscapeDataString(recipientAccountId)}", encrypted, "application/octet-stream")
            : ("/v1/files", JsonSerializer.SerializeToUtf8Bytes(new { recipient_account_id = recipientAccountId, ciphertext = TaoBlobCrypto.Encode(encrypted) }), "application/json");
        for (var attempt = 0; ; attempt++)
        {
            using var idle = new TaoTransferIdle(FileIdleTimeout, cancellationToken);
            try
            {
                using var response = await SendFileAsync(HttpMethod.Post, path, body,
                    request =>
                    {
                        idle.Progress(); // Only the network counts against the watchdog, not the signing.
                        request.Content = new TaoUploadContent(body, mediaType, idle.Progress);
                    }, idle.Token);
                await EnsureSuccessAsync(response, idle.Token);
                using var receipt = JsonDocument.Parse(await TaoResponseBytes.ReadAsync(response.Content, TaoResponseBytes.SmallResponseLimit, idle.Token));
                var root = receipt.RootElement;
                if (root.GetProperty("size_bytes").GetInt64() != encrypted.LongLength || root.GetProperty("sha256").GetString() != digest)
                    throw new InvalidDataException("Invalid file upload receipt.");
                var blob = new TaoBlobDescriptor(root.GetProperty("file_id").GetString()!, TaoBlobCrypto.Encode(key), digest, plaintext.Length);
                blob.Validate();
                return blob;
            }
            catch (Exception error) when (attempt < TaoFileResume.MaxRetries
                && TaoFileResume.IsBreak(error, idle.TimedOut, cancellationToken.IsCancellationRequested))
            {
                await Task.Delay(FileRetryPause, cancellationToken);
            }
            catch (OperationCanceledException error) when (idle.TimedOut) { throw idle.Stalled(error); }
        }
    }

    /**
     * The ciphertext of a file, read in chunks into a buffer of exactly the size the descriptor names. A download
     * that breaks off is resumed (docs/client.md "File transfer"): up to three more signed requests, each asking for
     * <c>Range: bytes=&lt;received&gt;-</c> and appending a 206 that starts there; a 200 starts the file over.
     * The caller verifies the assembled bytes exactly like a whole download.
     */
    internal async Task<byte[]> FetchFileAsync(TaoBlobDescriptor blob, CancellationToken cancellationToken = default)
    {
        blob.Validate();
        if (blob.Parts is not null) throw new InvalidDataException("A file in parts is fetched part by part.");
        var buffer = new byte[checked((int)blob.SizeBytes + 28)];
        var received = 0;
        for (var attempt = 0; ; attempt++)
        {
            using var idle = new TaoTransferIdle(FileIdleTimeout, cancellationToken);
            try
            {
                // Every attempt is a fresh signed request: nonces are single-use, so a retry never replays the first.
                var range = TaoFileResume.RangeHeader(received);
                using var response = await SendFileAsync(HttpMethod.Get, $"/v1/files/{blob.FileId}", [],
                    request => { if (range is not null) request.Headers.TryAddWithoutValidation("Range", range); }, idle.Token);
                switch (TaoFileResume.Decide(received, buffer.Length, response.StatusCode, response.Content.Headers.ContentRange))
                {
                    case TaoFileResumeStep.Restart:
                        received = 0;
                        break;
                    case TaoFileResumeStep.Fail:
                        await EnsureSuccessAsync(response, idle.Token);
                        throw new InvalidDataException(TaoText.Get("download_not_resumed"));
                }
                if (response.Content.Headers.ContentType?.MediaType != "application/octet-stream") throw new InvalidDataException("Invalid file content type.");
                await using var stream = await response.Content.ReadAsStreamAsync(idle.Token);
                while (received < buffer.Length)
                {
                    var read = await stream.ReadAsync(buffer.AsMemory(received), idle.Token);
                    // A body that ends short of its length broke off like a reset connection; the next attempt resumes it.
                    if (read == 0) throw new IOException(TaoText.Get("download_ended"));
                    received += read;
                    idle.Progress();
                }
                // One byte more would be a body longer than the descriptor allows.
                if (await stream.ReadAsync(new byte[1], idle.Token) != 0) throw new InvalidDataException("Encrypted file size mismatch.");
                return buffer;
            }
            catch (Exception error) when (attempt < TaoFileResume.MaxRetries
                && TaoFileResume.IsBreak(error, idle.TimedOut, cancellationToken.IsCancellationRequested))
            {
                await Task.Delay(FileRetryPause, cancellationToken);
            }
            catch (OperationCanceledException error) when (idle.TimedOut) { throw idle.Stalled(error); }
        }
    }

    /**
     * A signed request, signed afresh and sent once more when the broker refuses it for its clock, its canon or its signer
     * (docs/client.md "Device request keys", <see cref="TaoSigningRetries"/>); each kind of retry at most once. A forced
     * <paramref name="signer"/> (canon v3, the claim) is never changed here.
     */
    private async Task<HttpResponseMessage> SendAsync(
        HttpMethod method,
        string path,
        byte[] body,
        CancellationToken cancellationToken,
        string query = "",
        string? signer = null) =>
        await SendSignedAsync(method, path, signer, signing => SendOnceAsync(method, path, body, query, signing, cancellationToken), cancellationToken);

    /** A file's request: signed again like any other (<see cref="SendAsync"/>), over the file connection. */
    private async Task<HttpResponseMessage> SendFileAsync(HttpMethod method, string path, byte[] body, Action<HttpRequestMessage> prepare,
        CancellationToken cancellationToken) =>
        await SendSignedAsync(method, path, null, async signing =>
        {
            using var request = CreateSignedRequest(method, path, body, signing: signing);
            prepare(request);
            return await ObserveAccountStateAsync(await _fileHttpClient.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, cancellationToken), cancellationToken);
        }, cancellationToken);

    private async Task<HttpResponseMessage> SendSignedAsync(HttpMethod method, string path, string? signer,
        Func<TaoRequestSigning, Task<HttpResponseMessage>> send, CancellationToken cancellationToken)
    {
        var used = new HashSet<string>(StringComparer.Ordinal);
        while (true)
        {
            var signing = SigningFor(method.Method, path, signer);
            var response = await send(signing);
            if (response.StatusCode is not (System.Net.HttpStatusCode.BadRequest or System.Net.HttpStatusCode.Unauthorized)) return response;
            var refusal = await RefusalAsync(response, cancellationToken);
            if (refusal is null
                || TaoSigningRetries.For((int)response.StatusCode, refusal.Code, refusal.ServerTime, signing, CanSignAsDevice(method.Method, path)) is not { } retry
                || (signer is not null && retry is TaoSigningRetry.Device or TaoSigningRetry.Account)
                || !used.Add(TaoSigningRetries.Budget(retry)))
                return response;
            Prepare(retry, refusal.ServerTime);
            response.Dispose();
        }
    }

    private async Task<HttpResponseMessage> SendOnceAsync(
        HttpMethod method,
        string path,
        byte[] body,
        string query,
        TaoRequestSigning signing,
        CancellationToken cancellationToken)
    {
        using var request = CreateSignedRequest(method, path, body, query, signing);
        if (method != HttpMethod.Get && method != HttpMethod.Head)
        {
            request.Content = new ByteArrayContent(body);
            request.Content.Headers.ContentType = new MediaTypeHeaderValue("application/json");
        }

        return await ObserveAccountStateAsync(await _httpClient.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, cancellationToken), cancellationToken);
    }

    /**
     * A signed answer that says something about this account or device: 410, the account is gone; 403 device_wiped,
     * this device is to erase itself. The 403's small body is buffered, so the caller still reads it.
     */
    private async Task<HttpResponseMessage> ObserveAccountStateAsync(HttpResponseMessage response, CancellationToken cancellationToken)
    {
        if (response.StatusCode == System.Net.HttpStatusCode.Gone)
        {
            // docs/protocol.md "Signed orders": the 410 carries the deletion statement and its signer once there is one.
            var words = TaoOrderWords.None;
            try
            {
                await response.Content.LoadIntoBufferAsync(OrderResponseLimit, cancellationToken);
                words = TaoSignedOrders.Read(await response.Content.ReadAsByteArrayAsync(cancellationToken));
            }
            catch (HttpRequestException) { /* A body too large or broken carries no statement. */ }
            AccountDeleted?.Invoke(new TaoDeletionSignal(words.StatementJson, words.SignerJson));
        }
        if (response.StatusCode == System.Net.HttpStatusCode.Unauthorized)
        {
            try
            {
                await response.Content.LoadIntoBufferAsync(OrderResponseLimit, cancellationToken);
                var refusalBody = await response.Content.ReadAsByteArrayAsync(cancellationToken);
                if (TaoBrokerError.Read(refusalBody) is { Code: "key_rotated" }) NoteKeyRotated(refusalBody);
            }
            catch (HttpRequestException) { /* A body too large or broken is not a rotation; the caller sees the 401. */ }
        }
        if (response.StatusCode == System.Net.HttpStatusCode.Forbidden)
        {
            try
            {
                await response.Content.LoadIntoBufferAsync(OrderResponseLimit, cancellationToken);
                var bytes = await response.Content.ReadAsByteArrayAsync(cancellationToken);
                var refusal = TaoBrokerError.Read(bytes);
                if (refusal is { Code: "device_wiped" } wiped)
                {
                    var words = TaoSignedOrders.Read(bytes);
                    DeviceWiped?.Invoke(new TaoWipeSignal(TaoSignedOrders.By(wiped.By), words.OrderJson, words.SignerJson));
                }
                if (refusal is { Code: TaoFreeze.ErrorCode } frozen) AccountFrozen?.Invoke(frozen.AccountId ?? "");
            }
            catch (HttpRequestException) { /* A body too large or broken is not a wipe; the caller sees the 403. */ }
        }
        return response;
    }

    /**
     * docs/client.md "Remote wipe": POST /v1/devices/{id}/wiped, signed now with the keys still in memory, to be sent
     * once they are gone (SendPreparedAsync) within the request's five minutes.
     */
    internal HttpRequestMessage PrepareWipeAcknowledgement()
    {
        var body = "{}"u8.ToArray();
        // The erase was decided: it goes even while the account stands stopped.
        using var bypass = AllowWhileStopped();
        var request = CreateSignedRequest(HttpMethod.Post, $"/v1/devices/{Uri.EscapeDataString(_deviceId)}/wiped", body);
        request.Content = new ByteArrayContent(body);
        request.Content.Headers.ContentType = new MediaTypeHeaderValue("application/json");
        return request;
    }

    /** Sends a request signed earlier, with a client of its own: the one that signed it may be gone. Best effort. */
    internal static async Task<bool> SendPreparedAsync(HttpRequestMessage request, HttpMessageHandler? handler = null)
    {
        using var client = handler is null ? new HttpClient(TaoApiHttp.NewHandler()) { Timeout = TimeSpan.FromSeconds(30) } : new HttpClient(handler, disposeHandler: false);
        try
        {
            using var response = await client.SendAsync(request);
            return response.IsSuccessStatusCode;
        }
        catch (Exception error) when (error is HttpRequestException or TaskCanceledException) { return false; }
        finally { request.Dispose(); }
    }

    /** docs/protocol.md "Blocking": the accounts this account blocks, newest first. */
    internal async Task<IReadOnlyList<TaoBlock>> GetBlocksAsync(CancellationToken cancellationToken = default)
    {
        using var response = await SendAsync(HttpMethod.Get, "/v1/blocks", [], cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        return (await DeserializeAsync<TaoBlocks>(response, cancellationToken)).Blocks ?? [];
    }

    /** PUT /v1/blocks/{id}: idempotent, keeping the first blocked_at. */
    internal async Task<TaoBlock> BlockAsync(string accountId, CancellationToken cancellationToken = default)
    {
        using var response = await SendAsync(HttpMethod.Put, $"/v1/blocks/{Uri.EscapeDataString(accountId)}", "{}"u8.ToArray(), cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        return await DeserializeAsync<TaoBlock>(response, cancellationToken);
    }

    internal async Task UnblockAsync(string accountId, CancellationToken cancellationToken = default)
    {
        using var response = await SendAsync(HttpMethod.Delete, $"/v1/blocks/{Uri.EscapeDataString(accountId)}", [], cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
    }

    /** docs/protocol.md "Reports": POST /v1/reports with the body TaoReport.Body made. */
    internal async Task ReportAsync(string bodyJson, CancellationToken cancellationToken = default)
    {
        using var response = await SendAsync(HttpMethod.Post, "/v1/reports", System.Text.Encoding.UTF8.GetBytes(bodyJson), cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
    }

    /**
     * The envelope of one transport message, while the broker still holds it (GET /v1/history/{device}/around/{id}?limit=1);
     * null once it does not (404).
     */
    internal async Task<MessageEnvelope?> GetEnvelopeAsync(string messageId, CancellationToken cancellationToken = default)
    {
        using var response = await SendAsync(HttpMethod.Get, $"/v1/history/{Uri.EscapeDataString(_deviceId)}/around/{Uri.EscapeDataString(messageId)}",
            [], cancellationToken, "?limit=1");
        if (response.StatusCode == System.Net.HttpStatusCode.NotFound) return null;
        await EnsureSuccessAsync(response, cancellationToken);
        var page = await DeserializeAsync<HistoryPage>(response, cancellationToken);
        return page.Messages.FirstOrDefault(envelope => envelope.MessageId == messageId);
    }

    /** docs/protocol.md "Remote wipe": this account's devices, and the wipes they acknowledged in the last 30 days. */
    internal async Task<TaoDevices> GetDevicesAsync(CancellationToken cancellationToken = default)
    {
        var json = await GetDevicesJsonAsync(cancellationToken);
        var devices = JsonSerializer.Deserialize<TaoDevices>(json, JsonOptions)
            ?? throw new InvalidDataException("The broker returned no device list.");
        Facts.KeyChains.Register(TaoCore.ReadPublicIdentity(_identity).AccountId, devices.KeyChain?.GetRawText());
        devices.LeftOut = TaoCore.RotationLeavesOut(_identity, json, _deviceId).ToHashSet(StringComparer.Ordinal);
        return devices;
    }

    // ---- docs/protocol.md "Key rotation and device keys" ----

    /** GET /v1/devices as JSON, as the core's rotation takes it. */
    internal async Task<string> GetDevicesJsonAsync(CancellationToken cancellationToken = default)
    {
        using var response = await SendAsync(HttpMethod.Get, "/v1/devices", [], cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
        return System.Text.Encoding.UTF8.GetString(await TaoResponseBytes.ReadAsync(response.Content, 1024 * 1024, cancellationToken));
    }

    /** PUT /v1/devices/{own}/key: this PC's own key, certified by the current signing key. */
    internal async Task RegisterDeviceKeyAsync(CancellationToken cancellationToken = default)
    {
        var body = System.Text.Encoding.UTF8.GetBytes($"{{\"device_key\":{TaoCore.DeviceKeyJson(_identity, _deviceId)}}}");
        using var response = await SendAsync(HttpMethod.Put, $"/v1/devices/{Uri.EscapeDataString(_deviceId)}/key", body, cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
    }

    /**
     * GET /v1/devices/{own}/key-package, signed with the key this PC still holds: the answer's JSON, or null when the last
     * rotation left this device out (404 key_package_not_found, the device gone).
     */
    internal async Task<string?> GetKeyPackageJsonAsync(CancellationToken cancellationToken = default)
    {
        using var response = await SendAsync(HttpMethod.Get, $"/v1/devices/{Uri.EscapeDataString(_deviceId)}/key-package", [], cancellationToken);
        if (response.StatusCode is System.Net.HttpStatusCode.NotFound or System.Net.HttpStatusCode.Unauthorized) return null;
        await EnsureSuccessAsync(response, cancellationToken);
        return System.Text.Encoding.UTF8.GetString(await TaoResponseBytes.ReadAsync(response.Content, 1024 * 1024, cancellationToken));
    }

    /** POST /v1/accounts/me/keys/rotate with the core's body; false when another device was first (409 key_rotation_stale). */
    internal async Task<bool> RotateKeysAsync(string bodyJson, CancellationToken cancellationToken = default)
    {
        using var response = await SendAsync(HttpMethod.Post, "/v1/accounts/me/keys/rotate", System.Text.Encoding.UTF8.GetBytes(bodyJson), cancellationToken);
        if (response.StatusCode == System.Net.HttpStatusCode.Conflict)
        {
            var refusal = TaoBrokerError.Read(await response.Content.ReadAsByteArrayAsync(cancellationToken));
            if (refusal is { Code: "key_rotation_stale" }) return false;
        }
        await EnsureSuccessAsync(response, cancellationToken);
        var account = await DeserializeAsync<AccountProfile>(response, cancellationToken);
        Facts.KeyChains.Register(account.AccountId, account.KeyChain?.GetRawText());
        // docs/protocol.md "Device request keys": a body with this device's certificate v2 under the new keys binds it.
        if (SupportsDeviceKeysV2 && System.Text.Json.Nodes.JsonNode.Parse(bodyJson)?["device_key"] is not null) SetBound(true);
        return true;
    }

    /** Orders another device of this account to erase itself; ordering again answers the first order. */
    internal async Task WipeDeviceAsync(string deviceId, CancellationToken cancellationToken = default)
    {
        // docs/protocol.md "Signed orders": {"order": …} signed by this account; an old broker ignores it.
        using var response = await SendAsync(HttpMethod.Post, $"/v1/devices/{Uri.EscapeDataString(deviceId)}/wipe", SignedWipeBody(deviceId), cancellationToken);
        await EnsureSuccessAsync(response, cancellationToken);
    }

    /**
     * A request signed over its method, path, query (v2, v3) and body (docs/client.md "Device request keys"): canon v3 by
     * this device's request key once bound, or by the account's key; v2 or v1 by the account's key with an older broker.
     * The caller adds the body itself. A device off the network signs nothing.
     */
    private HttpRequestMessage CreateSignedRequest(HttpMethod method, string path, byte[] body, string query = "", TaoRequestSigning? signing = null)
    {
        ThrowIfStopped(); // docs/client.md "Signed orders", "Key rotation": nothing leaves a stopped account.
        if (TaoDeviceBindings.IsStopped(AccountIdOfIdentity, _deviceId)) throw new TaoDeviceStoppedException();
        var timestamp = Facts.Clock.NowSeconds();
        var nonce = TaoCore.EncodeBase64Url(RandomNumberGenerator.GetBytes(18));
        var how = signing ?? SigningFor(method.Method, path);
        var rawQuery = query.StartsWith('?') ? query[1..] : query;
        var signature = how.Canon switch
        {
            3 => TaoCore.SignRequestV3(_identity, RequestOrigin, how.Signer, method.Method, path, rawQuery, timestamp, nonce, body, _deviceId),
            2 => TaoCore.SignRequestV2(_identity, method.Method, path, rawQuery, timestamp, nonce, body, _deviceId),
            _ => TaoCore.SignRequest(_identity, method.Method, path, timestamp, nonce, body, _deviceId),
        };
        var request = new HttpRequestMessage(method, new Uri(_baseUri, path + query));
        request.Headers.TryAddWithoutValidation("x-tao-account-id", signature.AccountId);
        request.Headers.TryAddWithoutValidation("x-tao-device-id", signature.DeviceId);
        request.Headers.TryAddWithoutValidation("x-tao-timestamp", signature.Timestamp.ToString());
        request.Headers.TryAddWithoutValidation("x-tao-nonce", signature.Nonce);
        request.Headers.TryAddWithoutValidation("x-tao-signature", signature.Signature);
        AddCanonHeaders(request, how);
        request.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        return request;
    }

    private static async Task EnsureSuccessAsync(HttpResponseMessage response, CancellationToken cancellationToken)
    {
        if (response.IsSuccessStatusCode)
        {
            return;
        }

        var bytes = await TaoResponseBytes.ReadAsync(response.Content, TaoResponseBytes.SmallResponseLimit, cancellationToken);
        var details = System.Text.Encoding.UTF8.GetString(bytes);
        var failure = new HttpRequestException(
            TaoText.Get("server_status", (int)response.StatusCode, response.ReasonPhrase, details),
            null,
            response.StatusCode);
        // The broker's code ("blocked", "device_wiped", "too many reports"…) travels with it for the callers that act on it,
        // and the account an account_frozen names.
        if (TaoBrokerError.Read(bytes) is { } error)
        {
            failure.Data["tao-error"] = error.Code;
            if (error.AccountId is not null) failure.Data["tao-account"] = error.AccountId;
        }
        throw failure;
    }

    private static async Task<T> DeserializeAsync<T>(HttpResponseMessage response, CancellationToken cancellationToken)
    {
        await using var stream = await response.Content.ReadAsStreamAsync(cancellationToken);
        return await JsonSerializer.DeserializeAsync<T>(stream, JsonOptions, cancellationToken)
            ?? throw new InvalidDataException(TaoText.Get("server_empty"));
    }

    public void Dispose()
    {
        _fileHttpClient.Dispose();
        _httpClient.Dispose();
        _handler.Dispose();
    }
}

internal sealed record TaoServerInfo(string? PublicUrl, IReadOnlySet<string> Capabilities, long? ServerTime = null);

/** A broker refusal's {"error": "…", "by": "…", "account_id": "…", "server_time": …} (docs/protocol.md). */
internal sealed record TaoBrokerError(string Code, string? By, string? AccountId = null, long? ServerTime = null)
{
    internal static TaoBrokerError? Read(ReadOnlySpan<byte> body)
    {
        try
        {
            var reader = new Utf8JsonReader(body);
            using var json = JsonDocument.ParseValue(ref reader);
            var root = json.RootElement;
            if (root.ValueKind != JsonValueKind.Object || !root.TryGetProperty("error", out var error) || error.ValueKind != JsonValueKind.String) return null;
            var by = root.TryGetProperty("by", out var who) && who.ValueKind == JsonValueKind.String ? who.GetString() : null;
            var account = root.TryGetProperty("account_id", out var named) && named.ValueKind == JsonValueKind.String ? named.GetString() : null;
            long? serverTime = root.TryGetProperty("server_time", out var timeEl) && timeEl.TryGetInt64(out var parsed) ? parsed : null;
            return new(error.GetString()!, by, account, serverTime);
        }
        catch (JsonException) { return null; }
    }

    /** The code in a refusal EnsureSuccessAsync turned into an exception, e.g. "blocked"; null for another failure. */
    internal static string? Of(Exception error) => error is HttpRequestException { Data: var data } && data["tao-error"] is string code ? code : null;

    /** The account an account_frozen refusal names; null for another failure. */
    internal static string? FrozenAccountOf(Exception error) =>
        Of(error) == TaoFreeze.ErrorCode && error is HttpRequestException { Data: var data } ? data["tao-account"] as string ?? "" : null;
}

/** GET /v1/accounts/me/freeze (docs/protocol.md "Frozen accounts"). */
internal sealed record TaoFreezeState(
    [property: JsonPropertyName("account_id")] string AccountId,
    [property: JsonPropertyName("frozen")] bool Frozen,
    [property: JsonPropertyName("frozen_at")] long? FrozenAt);

internal sealed record TaoBlocks([property: JsonPropertyName("blocks")] List<TaoBlock>? Blocks);

internal sealed record TaoBlock(
    [property: JsonPropertyName("account_id")] string AccountId,
    [property: JsonPropertyName("blocked_at")] long BlockedAt);

internal sealed record TaoDevices(
    [property: JsonPropertyName("devices")] List<TaoDevice> Devices,
    [property: JsonPropertyName("wiped")] List<TaoWipedDevice>? Wiped,
    // docs/protocol.md "Key rotation and device keys": the account's own chain, and whether its keys are due.
    [property: JsonPropertyName("key_chain")] JsonElement? KeyChain = null,
    [property: JsonPropertyName("key_rotation_due")] bool? KeyRotationDue = null,
    /// docs/protocol.md "When groups change": the account's groups revision, once above 0.
    [property: JsonPropertyName("groups_revision")] long? GroupsRevision = null)
{
    /** The ids a rotation now would leave without the account's keys, as the core decides it (docs/client.md "Key rotation"). */
    [JsonIgnore] internal IReadOnlySet<string> LeftOut { get; set; } = new HashSet<string>();
}

internal sealed record TaoDevice(
    [property: JsonPropertyName("device_id")] string DeviceId,
    [property: JsonPropertyName("label")] string? Label,
    [property: JsonPropertyName("last_seen_at")] long? LastSeenAt,
    [property: JsonPropertyName("this_device")] bool ThisDevice,
    [property: JsonPropertyName("wipe")] TaoDeviceWipe? Wipe,
    [property: JsonPropertyName("device_key")] JsonElement? DeviceKey = null);

internal sealed record TaoDeviceWipe(
    [property: JsonPropertyName("state")] string State,
    [property: JsonPropertyName("ordered_at")] long OrderedAt,
    [property: JsonPropertyName("by")] string? By);

internal sealed record TaoWipedDevice(
    [property: JsonPropertyName("device_id")] string DeviceId,
    [property: JsonPropertyName("label")] string? Label,
    [property: JsonPropertyName("acknowledged_at")] long? AcknowledgedAt,
    [property: JsonPropertyName("by")] string? By);

internal sealed record MiniAppSummary(
    [property: JsonPropertyName("instance_id")] string InstanceId,
    [property: JsonPropertyName("title")] string Title,
    [property: JsonPropertyName("bot_account_id")] string BotAccountId,
    [property: JsonPropertyName("created_at")] long CreatedAt,
    [property: JsonPropertyName("pinned_at")] long? PinnedAt,
    [property: JsonPropertyName("icon_sha256")] string? IconSha256 = null,
    [property: JsonPropertyName("position")] long? Position = null);
internal sealed record MiniAppListResponse(
    [property: JsonPropertyName("instances")] List<MiniAppSummary> Instances);

internal sealed record MiniAppEventSendRequest(
    [property: JsonPropertyName("event_id")] string EventId,
    [property: JsonPropertyName("event")] JsonElement Event);

internal sealed record MiniAppStateUpdate(
    [property: JsonPropertyName("expected_version")] long ExpectedVersion,
    [property: JsonPropertyName("state")] JsonElement State);

internal sealed record MiniAppStateResponse(
    [property: JsonPropertyName("instance_id")] string InstanceId,
    [property: JsonPropertyName("state")] JsonElement State,
    [property: JsonPropertyName("version")] long Version);

internal sealed record MiniAppLaunchResponse(
    [property: JsonPropertyName("instance_id")] string InstanceId,
    [property: JsonPropertyName("ticket")] string Ticket,
    [property: JsonPropertyName("expires_at")] long ExpiresAt,
    [property: JsonPropertyName("url")] string Url);

internal sealed record AccountProfile(
    [property: JsonPropertyName("account_id")] string AccountId,
    [property: JsonPropertyName("display_name")] string? DisplayName,
    [property: JsonPropertyName("avatar")] AccountAvatar? Avatar,
    [property: JsonPropertyName("signing_public_key")] string SigningPublicKey,
    [property: JsonPropertyName("encryption_public_key")] string EncryptionPublicKey,
    [property: JsonPropertyName("avatar_video")] TaoAvatarVideo? AvatarVideo = null,
    [property: JsonPropertyName("key_bundle")] KeyBundle? KeyBundle = null,
    [property: JsonPropertyName("kind")] string? Kind = null,
    /// docs/protocol.md "Account trust": "server" for the broker's own server-trusted bots, "e2e" otherwise; absent on older brokers.
    [property: JsonPropertyName("trust")] string? Trust = null,
    /// docs/protocol.md "Frozen accounts": true while the server admin has switched the account off; absent otherwise.
    [property: JsonPropertyName("frozen")] bool? Frozen = null,
    /// docs/protocol.md "Key rotation and device keys": the account's records; absent or empty when it never reissued its keys.
    [property: JsonPropertyName("key_chain")] JsonElement? KeyChain = null,
    /// docs/protocol.md "Technical accounts": true for server machinery accounts not shown as contacts.
    [property: JsonPropertyName("technical")] bool? Technical = null,
    /// docs/protocol.md "Notification sounds": one of docs/notification-sounds.json's ids, or null.
    [property: JsonPropertyName("notification_sound")] string? NotificationSound = null);

/** Video avatar metadata (schema 19); the bytes are only ever at GET /v1/accounts/{id}/avatar-video. */
internal sealed record TaoAvatarVideo(
    [property: JsonPropertyName("mime_type")] string MimeType,
    [property: JsonPropertyName("sha256")] string Sha256,
    [property: JsonPropertyName("size_bytes")] long SizeBytes)
{
    internal const int MaxBytes = 4 * 1024 * 1024;
    internal bool IsValid => MimeType == "video/mp4" && Sha256 is { Length: 64 } digest
        && digest.All(character => character is >= '0' and <= '9' or >= 'a' and <= 'f')
        && SizeBytes is > 0 and <= MaxBytes;
    internal static TaoAvatarVideo? Valid(TaoAvatarVideo? video) => video is { IsValid: true } ? video : null;
}

internal sealed record AccountAvatar(
    [property: JsonPropertyName("kind")] string Kind,
    [property: JsonPropertyName("filename")] string Filename,
    [property: JsonPropertyName("mime_type")] string MimeType,
    [property: JsonPropertyName("data")] string Data);

internal sealed record AccountProfileUpdate(
    [property: JsonPropertyName("display_name")] string DisplayName,
    [property: JsonPropertyName("avatar")] AccountAvatar? Avatar);

internal sealed record RosterResponse(
    [property: JsonPropertyName("contacts")] List<RosterContact> Contacts,
    [property: JsonPropertyName("removed")] List<RemovedContact>? Removed);

internal sealed record AIModelsResponse(
    [property: JsonPropertyName("models")] List<AIModelInfo> Models);

internal sealed record AIModelInfo(
    [property: JsonPropertyName("id")] string Id,
    [property: JsonPropertyName("name")] string Name,
    [property: JsonPropertyName("context_length")] int? ContextLength);

internal sealed record AICompleteRequest(
    [property: JsonPropertyName("model")] string Model,
    [property: JsonPropertyName("prompt")] string Prompt,
    [property: JsonPropertyName("text")] string Text);

internal sealed record AICompleteResponse(
    [property: JsonPropertyName("model")] string Model,
    [property: JsonPropertyName("text")] string Text);

internal sealed record PinnedMessagesResponse(
    [property: JsonPropertyName("pins")] List<PinnedMessage> Pins);

internal sealed record PinnedMessage(
    [property: JsonPropertyName("pin_id")] string PinId,
    [property: JsonPropertyName("message_ref")] ChatMessageReference MessageRef,
    [property: JsonPropertyName("pinned_at")] long PinnedAt);

internal sealed record ReadReportRequest(
    [property: JsonPropertyName("server_sequence")] long ServerSequence);

internal sealed record PinMessageRequest(
    [property: JsonPropertyName("message_ref")] ChatMessageReference MessageRef);

internal sealed record ChatMessageReference(
    [property: JsonPropertyName("client_message_id")] string? ClientMessageId,
    [property: JsonPropertyName("transport_message_id")] string? TransportMessageId);

internal sealed record ChatBannerResponse(
    [property: JsonPropertyName("banner")] ChatBanner? Banner);

internal sealed record ChatBanner(
    [property: JsonPropertyName("bot_account_id")] string BotAccountId,
    [property: JsonPropertyName("viewer_account_id")] string ViewerAccountId,
    [property: JsonPropertyName("envelope")] MessageEnvelope Envelope,
    [property: JsonPropertyName("updated_at")] long UpdatedAt);

internal sealed record RosterContact(
    [property: JsonPropertyName("account_id")] string AccountId,
    [property: JsonPropertyName("display_name")] string? DisplayName,
    [property: JsonPropertyName("signing_public_key")] string SigningPublicKey,
    [property: JsonPropertyName("encryption_public_key")] string EncryptionPublicKey,
    [property: JsonPropertyName("kind")] string? Kind,
    [property: JsonPropertyName("avatar")] AccountAvatar? Avatar = null,
    [property: JsonPropertyName("avatar_video")] TaoAvatarVideo? AvatarVideo = null,
    [property: JsonPropertyName("key_bundle")] KeyBundle? KeyBundle = null,
    /// docs/protocol.md "Account trust", as on AccountProfile.
    [property: JsonPropertyName("trust")] string? Trust = null,
    /// docs/protocol.md "Frozen accounts", as on AccountProfile.
    [property: JsonPropertyName("frozen")] bool? Frozen = null,
    /// docs/protocol.md "Key rotation and device keys", as on AccountProfile.
    [property: JsonPropertyName("key_chain")] JsonElement? KeyChain = null,
    /// docs/protocol.md "Technical accounts", as on AccountProfile.
    [property: JsonPropertyName("technical")] bool? Technical = null,
    /// docs/protocol.md "Notification sounds", as on AccountProfile.
    [property: JsonPropertyName("notification_sound")] string? NotificationSound = null,
    /// docs/protocol.md "Calls": a bot that can be called says so; nothing is said of a person.
    [property: JsonPropertyName("accepts_calls")] bool? AcceptsCalls = null);

internal sealed record KeyBundleUpdate([property: JsonPropertyName("key_bundle")] KeyBundle KeyBundle);

internal sealed record RemovedContact(
    [property: JsonPropertyName("account_id")] string AccountId,
    [property: JsonPropertyName("removed_at")] long RemovedAt);

internal sealed record HistoryPage(
    [property: JsonPropertyName("messages")] List<MessageEnvelope> Messages,
    [property: JsonPropertyName("has_more")] bool HasMore,
    [property: JsonPropertyName("server_sequences")] Dictionary<string, long>? ServerSequences,
    [property: JsonPropertyName("next_before_sequence")] long? NextBeforeSequence);

internal sealed record InboxResponse(
    [property: JsonPropertyName("messages")] List<InboxItem> Messages,
    [property: JsonPropertyName("read_state_revision")] long? ReadStateRevision = null,
    /// docs/protocol.md "Key rotation and device keys": the account's keys are due to be reissued.
    [property: JsonPropertyName("key_rotation_due")] bool? KeyRotationDue = null,
    /// docs/protocol.md "When groups change": the account's groups revision, once above 0.
    [property: JsonPropertyName("groups_revision")] long? GroupsRevision = null,
    /// docs/protocol.md "System messages": the account's system messages revision, once above 0.
    [property: JsonPropertyName("system_revision")] long? SystemRevision = null,
    /// docs/protocol.md "Muted chats": the revision of the account's mutes; absent is 0.
    [property: JsonPropertyName("mutes_revision")] long? MutesRevision = null,
    /// docs/protocol.md "Calls": the account's current calls, when there are any; read through TaoCallInfo.List.
    [property: JsonPropertyName("calls")] JsonElement? Calls = null);

internal sealed record InboxItem(
    [property: JsonPropertyName("envelope")] MessageEnvelope Envelope);

internal sealed record MessageEnvelope(
    [property: JsonPropertyName("message_id")] string MessageId,
    [property: JsonPropertyName("sender_account_id")] string SenderAccountId,
    [property: JsonPropertyName("sender_device_id")] string SenderDeviceId,
    [property: JsonPropertyName("recipient_account_id")] string RecipientAccountId,
    [property: JsonPropertyName("sent_at")] long SentAt,
    [property: JsonPropertyName("nonce")] string Nonce,
    [property: JsonPropertyName("ciphertext")] string Ciphertext,
    [property: JsonPropertyName("envelope_signature")] string EnvelopeSignature,
    [property: JsonPropertyName("server_sequence")] long? ServerSequence,
    [property: JsonPropertyName("delegated_by")] string? DelegatedBy = null,
    [property: JsonPropertyName("push_behavior")] string? PushBehavior = null,
    [property: JsonPropertyName("chat_id")] string? ChatId = null,
    // docs/protocol.md "Envelope v2": "v2" on everything sent since the flag day; null on a stored v1 envelope,
    // read and never sent. Signed through the canon's first line, so it travels with the envelope to the core.
    [property: JsonPropertyName("version"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Version = null);

internal sealed record SubscriptionRequest(
    [property: JsonPropertyName("target_account_id")] string TargetAccountId,
    [property: JsonPropertyName("bundle_code"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? BundleCode = null);

internal sealed record AcknowledgeRequest(
    [property: JsonPropertyName("message_ids")] IReadOnlyList<string> MessageIds);

internal sealed record SendMessageResponse(
    [property: JsonPropertyName("server_sequence")] long? ServerSequence);
