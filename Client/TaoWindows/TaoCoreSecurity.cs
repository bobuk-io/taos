using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;

namespace TaoWindows;

/// <summary>
/// tao-core's C ABI for the December 2026 security audit (Client/tao-core/src/ffi_security.rs): the same rules the UniFFI
/// face hands Apple and Android, so Windows decides nothing on its own.
/// <list type="bullet">
/// <item>docs/protocol.md "Device request keys", "Request canon v3" (3.1)</item>
/// <item>"Signed orders" (3.2)</item>
/// <item>"Retired keys" (3.3)</item>
/// <item>"Envelope v1, read only" (3.7)</item>
/// <item>"Account transfer v2" (3.6): stateless; the caller keeps the keys of one transfer in memory between calls.</item>
/// </list>
/// </summary>
internal static partial class TaoCore
{
    // ---- 3.1 ----

    /** This identity with a device key and a request key (the missing ones made), as a new handle; store its export. */
    internal static TaoIdentityHandle WithRequestKey(TaoIdentityHandle identity)
    {
        ThrowIfError(TaoCoreSecurityNative.WithRequestKey(identity, out var handle, out var error), error);
        return new TaoIdentityHandle(handle) { Facts = identity.Facts };
    }

    /** Whether this device has its Ed25519 request key, and its public half (base64url). */
    internal static (bool HasRequestKey, string? RequestPublicKey) RequestKey(TaoIdentityHandle identity)
    {
        ThrowIfError(TaoCoreSecurityNative.RequestKeyJson(identity, out var output, out var error), error);
        using var result = JsonDocument.Parse(ReadAndFree(output));
        var key = result.RootElement.GetProperty("request_public_key");
        return (result.RootElement.GetProperty("has_request_key").GetBoolean(), key.ValueKind == JsonValueKind.String ? key.GetString() : null);
    }

    /** The device certificate v2 JSON of <paramref name="deviceId"/> at this identity's generation, issued at <paramref name="issuedAtMs"/>. */
    internal static string DeviceKeyV2Json(TaoIdentityHandle identity, string deviceId, long issuedAtMs)
    {
        ThrowIfError(TaoCoreSecurityNative.DeviceKeyV2Json(identity, deviceId, issuedAtMs, out var output, out var error), error);
        return ReadAndFree(output);
    }

    internal const string RequestSignerDevice = "device";
    internal const string RequestSignerAccount = "account";

    /**
     * docs/protocol.md "Request canon v3": signed for the broker at <paramref name="host"/> (an origin, <see cref="RequestOrigin"/>)
     * by <paramref name="signer"/> — <see cref="RequestSignerDevice"/> or <see cref="RequestSignerAccount"/>; it goes with
     * <c>x-tao-signature-version: v3</c>, <c>x-tao-signer</c> and <c>x-tao-host</c>.
     */
    internal static SignedRequest SignRequestV3(TaoIdentityHandle identity, string host, string signer, string method, string path, string query,
        long timestamp, string nonce, ReadOnlySpan<byte> body, string deviceId)
    {
        var input = new JsonObject
        {
            ["host"] = host, ["signer"] = signer, ["method"] = method, ["path"] = path, ["query"] = query,
            ["timestamp"] = timestamp, ["nonce"] = nonce, ["body_base64"] = EncodeBase64Url(body), ["device_id"] = deviceId,
        };
        ThrowIfError(TaoCoreSecurityNative.SignRequestV3Json(identity, input.ToJsonString(), out var output, out var error), error);
        return JsonSerializer.Deserialize<SignedRequest>(ReadAndFree(output), JsonOptions)
            ?? throw new InvalidOperationException("The Rust core returned an empty v3 request signature.");
    }

    /** The origin a request to <paramref name="url"/> signs on its <c>host:</c> line; null for a URL that is not http(s). */
    internal static string? RequestOrigin(string url)
    {
        var status = TaoCoreSecurityNative.RequestOrigin(url, out var output, out var error);
        if (error != IntPtr.Zero) TaoCoreNative.FreeString(error);
        return status == 0 ? ReadAndFree(output) : null;
    }

    /** Whether <paramref name="deviceKeyJson"/> is a certificate v2 for that device under that key and generation. */
    internal static bool VerifyDeviceKeyV2(string accountId, string deviceId, string deviceKeyJson, string signingPublicKey, uint keyGeneration) =>
        SecurityFlag(TaoCoreSecurityNative.DeviceKeyV2Verify, new JsonObject
        {
            ["account_id"] = accountId, ["device_id"] = deviceId, ["device_key"] = JsonNode.Parse(deviceKeyJson),
            ["signing_public_key"] = signingPublicKey, ["key_generation"] = keyGeneration,
        });

    // ---- 3.2 ----

    /** The wipe order of <paramref name="deviceId"/> signed by this account (<c>ordered_by</c> account or admin), as <c>{"order": …}</c> carries it. */
    internal static string WipeOrderJson(TaoIdentityHandle identity, string accountId, string deviceId, string orderedBy, long orderedAtMs)
    {
        var input = new JsonObject { ["account_id"] = accountId, ["device_id"] = deviceId, ["ordered_by"] = orderedBy, ["ordered_at"] = orderedAtMs };
        ThrowIfError(TaoCoreSecurityNative.WipeOrderJson(identity, input.ToJsonString(), out var output, out var error), error);
        return ReadAndFree(output);
    }

    /** The deletion statement of <paramref name="accountId"/> signed by this account, as <c>{"statement": …}</c> carries it. */
    internal static string DeletionStatementJson(TaoIdentityHandle identity, string accountId, string deletedBy, long issuedAtMs)
    {
        var input = new JsonObject { ["account_id"] = accountId, ["deleted_by"] = deletedBy, ["issued_at"] = issuedAtMs };
        ThrowIfError(TaoCoreSecurityNative.DeletionStatementJson(identity, input.ToJsonString(), out var output, out var error), error);
        return ReadAndFree(output);
    }

    /**
     * Why the wipe order (with the broker's <c>signer</c> beside it) does not let this device erase itself, or null when it
     * does. <paramref name="holderJson"/>: <c>account_id</c>, <c>device_id</c>, <c>signing_public_key</c>,
     * <c>key_generation</c>, <c>held_chain</c>, <c>pinned_admin</c> (or null), <c>admin_held_chain</c>.
     */
    internal static string? WipeOrderProblem(string orderJson, string? signerJson, string holderJson) =>
        Problem(TaoCoreSecurityNative.WipeOrderProblem, new JsonObject
        {
            ["order"] = JsonNode.Parse(orderJson), ["signer"] = signerJson is null ? null : JsonNode.Parse(signerJson), ["holder"] = JsonNode.Parse(holderJson),
        });

    /** The same for a deletion statement and leaving the account. */
    internal static string? DeletionStatementProblem(string statementJson, string? signerJson, string holderJson) =>
        Problem(TaoCoreSecurityNative.DeletionStatementProblem, new JsonObject
        {
            ["statement"] = JsonNode.Parse(statementJson), ["signer"] = signerJson is null ? null : JsonNode.Parse(signerJson), ["holder"] = JsonNode.Parse(holderJson),
        });

    /** Whether a <c>401 key_rotated</c>'s chain proves a rotation past the keys this device holds (its chain up to its generation). */
    internal static bool KeyRotatedProven(string accountId, string signingPublicKey, uint keyGeneration, string? heldChainJson, string? keyChainJson) =>
        SecurityFlag(TaoCoreSecurityNative.KeyRotatedProven, new JsonObject
        {
            ["account_id"] = accountId, ["signing_public_key"] = signingPublicKey, ["key_generation"] = keyGeneration,
            ["held_chain"] = ChainNode(heldChainJson), ["key_chain"] = ChainNode(keyChainJson),
        });

    // ---- 3.3 ----

    /** Whether <paramref name="offeredJson"/> is <paramref name="heldJson"/> with records added at the end. */
    internal static bool ChainExtends(string? heldJson, string? offeredJson) =>
        SecurityFlag(TaoCoreSecurityNative.ChainExtends, new JsonObject { ["held"] = ChainNode(heldJson), ["offered"] = ChainNode(offeredJson) });

    /** "keep", "replace" or "conflict": what a device holding one chain does with another of the same account. */
    internal static string ChainReplacement(string? heldJson, string? offeredJson)
    {
        var input = new JsonObject { ["held"] = ChainNode(heldJson), ["offered"] = ChainNode(offeredJson) };
        ThrowIfError(TaoCoreSecurityNative.ChainReplacement(input.ToJsonString(), out var output, out var error), error);
        return ReadAndFree(output);
    }

    /**
     * "current", "retired", "retired_window_closed" or "invalid": the verdict on an envelope under its signer's chain, given
     * where it came from (<paramref name="fromHistory"/>), when the device learned of each record (by generation; a record
     * without a mark is learned <paramref name="nowMs"/> — record it) and the clock. "current" and "retired" are taken.
     */
    internal static string EnvelopeKeyVerdict(string envelopeJson, string signerAccountId, string signingPublicKey, string? keyChainJson,
        bool fromHistory, IReadOnlyDictionary<uint, long> learnedAt, long nowMs)
    {
        var learned = new JsonObject();
        foreach (var (generation, at) in learnedAt) learned[generation.ToString(System.Globalization.CultureInfo.InvariantCulture)] = at;
        var input = new JsonObject
        {
            ["envelope"] = JsonNode.Parse(envelopeJson), ["signer_account_id"] = signerAccountId, ["signing_public_key"] = signingPublicKey,
            ["key_chain"] = ChainNode(keyChainJson), ["from_history"] = fromHistory, ["learned_at"] = learned, ["now_ms"] = nowMs,
        };
        ThrowIfError(TaoCoreSecurityNative.EnvelopeKeyVerdict(input.ToJsonString(), out var output, out var error), error);
        return ReadAndFree(output);
    }

    /** How long a client takes an envelope from the inbox under a retired key after it learned of the rotation (7 days). */
    internal static long RetiredKeyClientWindowMs => TaoCoreSecurityNative.RetiredKeyClientWindowMs();

    /** This account's own envelope JSON signed again with the current key: every field kept, a new <c>envelope_signature</c>. */
    internal static string ResignEnvelope(TaoIdentityHandle identity, string envelopeJson)
    {
        ThrowIfError(TaoCoreSecurityNative.ResignEnvelope(identity, envelopeJson, out var output, out var error), error);
        return ReadAndFree(output);
    }

    // ---- 3.7 ----

    /** Null when the envelope may be read (v2, or v1 from history sent before 2026-11-11); why not otherwise. */
    internal static string? EnvelopeV1Problem(string envelopeJson, bool fromHistory) =>
        Problem(TaoCoreSecurityNative.EnvelopeV1Problem, new JsonObject { ["envelope"] = JsonNode.Parse(envelopeJson), ["from_history"] = fromHistory });

    // ---- 3.6 ----

    /** A's side of one v2 transfer, made fresh: keep it in memory for this transfer only. */
    internal sealed record TransferOffer(
        [property: JsonPropertyName("offer_private_key")] string OfferPrivateKey,
        [property: JsonPropertyName("secret")] string Secret,
        [property: JsonPropertyName("public_key")] string PublicKey);

    /** N's side of one v2 transfer, read from its link: keep it in memory for this transfer only. */
    internal sealed record TransferJoin(
        [property: JsonPropertyName("server")] string Server,
        [property: JsonPropertyName("transfer_id")] string TransferId,
        [property: JsonPropertyName("join_private_key")] string JoinPrivateKey,
        [property: JsonPropertyName("fetch_token")] string FetchToken,
        [property: JsonPropertyName("public_key")] string PublicKey,
        [property: JsonPropertyName("fetch_token_hash")] string FetchTokenHash)
    {
        [JsonIgnore] internal string Link { get; init; } = "";
    }

    internal static TransferOffer TransferOfferNew()
    {
        ThrowIfError(TaoCoreSecurityNative.TransferOfferNew(out var output, out var error), error);
        return JsonSerializer.Deserialize<TransferOffer>(ReadAndFree(output)) ?? throw new InvalidOperationException("The Rust core returned an empty transfer offer.");
    }

    /** The <c>taos://link-device</c> link to show for the broker's transfer id. */
    internal static string TransferOfferLink(TransferOffer offer, string server, string transferId) =>
        SecurityString(TaoCoreSecurityNative.TransferOfferLink, OfferInput(offer, new JsonObject { ["server"] = server, ["transfer_id"] = transferId }));

    /** Whether the join the broker reports carries the secret's proof. */
    internal static bool TransferOfferVerifyJoin(TransferOffer offer, string transferId, string joinPublicKey, string label, string proof) =>
        SecurityFlag(TaoCoreSecurityNative.TransferOfferVerifyJoin, OfferInput(offer, new JsonObject
        {
            ["transfer_id"] = transferId, ["join_public_key"] = joinPublicKey, ["label"] = label, ["proof"] = proof,
        }));

    /** The six-digit code A shows beside the joiner's label. */
    internal static string TransferOfferCode(TransferOffer offer, string joinPublicKey) =>
        SecurityString(TaoCoreSecurityNative.TransferOfferCode, OfferInput(offer, new JsonObject { ["join_public_key"] = joinPublicKey }));

    /** <c>sealed</c> for <c>PUT /v1/transfers/{t}/payload</c>: <paramref name="transferLink"/>'s payload sealed to the join key. */
    internal static string TransferOfferSeal(TransferOffer offer, string transferId, string joinPublicKey, string transferLink) =>
        SecurityString(TaoCoreSecurityNative.TransferOfferSeal, OfferInput(offer, new JsonObject
        {
            ["transfer_id"] = transferId, ["join_public_key"] = joinPublicKey, ["transfer_link"] = transferLink,
        }));

    /** Reads a <c>taos://link-device</c> link with a fresh join pair and fetch token; throws for anything that is not a valid v2 link. */
    internal static TransferJoin TransferJoinNew(string link)
    {
        ThrowIfError(TaoCoreSecurityNative.TransferJoinNew(link, out var output, out var error), error);
        var join = JsonSerializer.Deserialize<TransferJoin>(ReadAndFree(output)) ?? throw new InvalidOperationException("The Rust core returned an empty transfer join.");
        return join with { Link = link.Trim() };
    }

    /** Whether <paramref name="value"/> is a <c>taos://link-device</c> link at all (valid or not): such a link is read as v2. */
    internal static bool IsTransferV2Link(string? value) => value?.Trim().StartsWith("taos://link-device", StringComparison.Ordinal) == true;

    /** The body of <c>POST /v1/transfers/{t}/join</c>. */
    internal static string TransferJoinBody(TransferJoin join, string label) =>
        SecurityString(TaoCoreSecurityNative.TransferJoinBody, JoinInput(join, new JsonObject { ["label"] = label }));

    /** The six-digit code N shows. */
    internal static string TransferJoinCode(TransferJoin join) => SecurityString(TaoCoreSecurityNative.TransferJoinCode, JoinInput(join, new JsonObject()));

    /** The payload <paramref name="sealed"/> holds, as the base64url body a transfer import reads. */
    internal static string TransferJoinOpen(TransferJoin join, string @sealed) =>
        SecurityString(TaoCoreSecurityNative.TransferJoinOpen, JoinInput(join, new JsonObject { ["sealed"] = @sealed }));

    private static JsonObject OfferInput(TransferOffer offer, JsonObject extra)
    {
        extra["offer_private_key"] = offer.OfferPrivateKey;
        extra["secret"] = offer.Secret;
        return extra;
    }

    private static JsonObject JoinInput(TransferJoin join, JsonObject extra)
    {
        extra["link"] = join.Link;
        extra["join_private_key"] = join.JoinPrivateKey;
        extra["fetch_token"] = join.FetchToken;
        return extra;
    }

    private static JsonNode? ChainNode(string? keyChainJson) => string.IsNullOrWhiteSpace(keyChainJson) ? null : JsonNode.Parse(keyChainJson);

    private delegate int SecurityFlagCall(string input, out int result, out IntPtr error);
    private delegate int SecurityStringCall(string input, out IntPtr output, out IntPtr error);

    private static bool SecurityFlag(SecurityFlagCall call, JsonObject input)
    {
        ThrowIfError(call(input.ToJsonString(), out var result, out var error), error);
        return result == 1;
    }

    private static string SecurityString(SecurityStringCall call, JsonObject input)
    {
        ThrowIfError(call(input.ToJsonString(), out var output, out var error), error);
        return ReadAndFree(output);
    }

    private static string? Problem(SecurityStringCall call, JsonObject input)
    {
        using var result = JsonDocument.Parse(SecurityString(call, input));
        var problem = result.RootElement.GetProperty("problem");
        return problem.ValueKind == JsonValueKind.String ? problem.GetString() : null;
    }
}

/** tao-core's C ABI for the security audit (Client/tao-core/src/ffi_security.rs and the group additions in group.rs). */
internal static class TaoCoreSecurityNative
{
    private const string Library = "tao_core";

    [DllImport(Library, EntryPoint = "tao_identity_transfer_link_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int TransferLinkJson(TaoIdentityHandle identity, [MarshalAs(UnmanagedType.LPUTF8Str)] string input, out IntPtr output, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_transfer_payload_info_at_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int TransferPayloadInfoAtJson([MarshalAs(UnmanagedType.LPUTF8Str)] string payload, ulong now, out IntPtr output, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_identity_import_transfer_at", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int ImportTransferAt([MarshalAs(UnmanagedType.LPUTF8Str)] string payload, ulong now, out IntPtr identity, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_identity_with_request_key", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int WithRequestKey(TaoIdentityHandle identity, out IntPtr identityOut, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_identity_request_key_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int RequestKeyJson(TaoIdentityHandle identity, out IntPtr output, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_identity_device_key_v2_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int DeviceKeyV2Json(TaoIdentityHandle identity, [MarshalAs(UnmanagedType.LPUTF8Str)] string deviceId, long issuedAt, out IntPtr output, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_identity_sign_request_v3_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int SignRequestV3Json(TaoIdentityHandle identity, [MarshalAs(UnmanagedType.LPUTF8Str)] string input, out IntPtr output, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_request_origin", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int RequestOrigin([MarshalAs(UnmanagedType.LPUTF8Str)] string url, out IntPtr output, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_device_key_v2_verify_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int DeviceKeyV2Verify([MarshalAs(UnmanagedType.LPUTF8Str)] string input, out int result, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_identity_wipe_order_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int WipeOrderJson(TaoIdentityHandle identity, [MarshalAs(UnmanagedType.LPUTF8Str)] string input, out IntPtr output, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_identity_deletion_statement_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int DeletionStatementJson(TaoIdentityHandle identity, [MarshalAs(UnmanagedType.LPUTF8Str)] string input, out IntPtr output, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_wipe_order_problem_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int WipeOrderProblem([MarshalAs(UnmanagedType.LPUTF8Str)] string input, out IntPtr output, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_deletion_statement_problem_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int DeletionStatementProblem([MarshalAs(UnmanagedType.LPUTF8Str)] string input, out IntPtr output, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_key_rotated_proven_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int KeyRotatedProven([MarshalAs(UnmanagedType.LPUTF8Str)] string input, out int result, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_chain_extends_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int ChainExtends([MarshalAs(UnmanagedType.LPUTF8Str)] string input, out int result, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_chain_replacement_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int ChainReplacement([MarshalAs(UnmanagedType.LPUTF8Str)] string input, out IntPtr output, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_envelope_key_verdict_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int EnvelopeKeyVerdict([MarshalAs(UnmanagedType.LPUTF8Str)] string input, out IntPtr output, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_retired_key_client_window_ms", CallingConvention = CallingConvention.Cdecl)]
    internal static extern long RetiredKeyClientWindowMs();

    [DllImport(Library, EntryPoint = "tao_identity_resign_envelope_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int ResignEnvelope(TaoIdentityHandle identity, [MarshalAs(UnmanagedType.LPUTF8Str)] string envelopeJson, out IntPtr output, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_envelope_v1_problem_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int EnvelopeV1Problem([MarshalAs(UnmanagedType.LPUTF8Str)] string input, out IntPtr output, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_transfer_offer_new_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int TransferOfferNew(out IntPtr output, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_transfer_offer_link_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int TransferOfferLink([MarshalAs(UnmanagedType.LPUTF8Str)] string input, out IntPtr output, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_transfer_offer_verify_join_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int TransferOfferVerifyJoin([MarshalAs(UnmanagedType.LPUTF8Str)] string input, out int result, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_transfer_offer_code_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int TransferOfferCode([MarshalAs(UnmanagedType.LPUTF8Str)] string input, out IntPtr output, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_transfer_offer_seal_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int TransferOfferSeal([MarshalAs(UnmanagedType.LPUTF8Str)] string input, out IntPtr output, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_transfer_join_new_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int TransferJoinNew([MarshalAs(UnmanagedType.LPUTF8Str)] string link, out IntPtr output, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_transfer_join_body_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int TransferJoinBody([MarshalAs(UnmanagedType.LPUTF8Str)] string input, out IntPtr output, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_transfer_join_code_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int TransferJoinCode([MarshalAs(UnmanagedType.LPUTF8Str)] string input, out IntPtr output, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_transfer_join_open_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int TransferJoinOpen([MarshalAs(UnmanagedType.LPUTF8Str)] string input, out IntPtr output, out IntPtr error);
}
