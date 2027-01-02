using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.Json.Serialization;
using Microsoft.Win32.SafeHandles;

namespace TaoWindows;

internal sealed class TaoIdentityHandle : SafeHandleZeroOrMinusOneIsInvalid
{
    internal TaoIdentityHandle(IntPtr handle) : base(ownsHandle: true)
    {
        SetHandle(handle);
    }

    /** What this identity's account knows of its server (docs/client.md "Account spaces"); a handle made from another keeps its. */
    internal TaoServerFacts Facts { get; set; } = TaoServerFacts.Shared;

    protected override bool ReleaseHandle()
    {
        TaoCoreNative.DestroyIdentity(handle);
        return true;
    }
}

internal static partial class TaoCore
{
    static TaoCore()
    {
        if (TaoCoreNative.AbiVersion() != 1)
        {
            throw new InvalidOperationException("The installed Tao Rust core has an incompatible ABI version.");
        }
    }

    internal static readonly JsonSerializerOptions JsonOptions = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower
    };

    internal static TaoIdentityHandle Generate()
    {
        var status = TaoCoreNative.Generate(out var handle, out var error);
        ThrowIfError(status, error);
        return new TaoIdentityHandle(handle);
    }

    /** docs/protocol.md "Account Transfer QR", read as of the corrected clock (docs/protocol.md "The device's clock"). */
    internal static TaoIdentityHandle ImportTransfer(string transferPayload, TaoServerClock? clock = null)
    {
        var status = TaoCoreSecurityNative.ImportTransferAt(transferPayload, (ulong)(clock ?? TaoServerFacts.Shared.Clock).UtcNow.ToUnixTimeSeconds(), out var handle, out var error);
        ThrowIfError(status, error);
        return new TaoIdentityHandle(handle);
    }

    internal static TaoIdentityHandle ImportRaw(string rawExport)
    {
        var status = TaoCoreNative.ImportRaw(rawExport, out var handle, out var error);
        ThrowIfError(status, error);
        return new TaoIdentityHandle(handle);
    }

    /**
     * docs/protocol.md "Account Transfer QR": the link moves the account for ten minutes from `madeAt` (now by default)
     * and names its server, <paramref name="serverUrl"/>, normalized as an origin; an address that is not one is
     * refused here, since every importer would refuse the link. tao-core makes the payload: the account's keys, never
     * the device or request key (docs/protocol.md "Key rotation and device keys"), and for a reissued account its
     * <paramref name="keyChainJson"/>, which must hold for those keys — without it the core refuses.
     */
    internal static string TransferLink(TaoIdentityHandle identity, string deviceId, string label, string serverUrl, DateTimeOffset? madeAt = null,
        string? keyChainJson = null)
    {
        var server = NormalizeServerOrigin(serverUrl) ?? throw new InvalidOperationException(TaoText.Get("transfer_no_server"));
        var input = new System.Text.Json.Nodes.JsonObject
        {
            ["device_id"] = deviceId,
            ["label"] = label,
            ["server_url"] = server,
            ["key_chain"] = string.IsNullOrWhiteSpace(keyChainJson) ? null : System.Text.Json.Nodes.JsonNode.Parse(keyChainJson),
            ["created_at"] = (madeAt ?? identity.Facts.Clock.UtcNow).ToUnixTimeSeconds(),
        };
        var status = TaoCoreSecurityNative.TransferLinkJson(identity, input.ToJsonString(), out var output, out var error);
        ThrowIfError(status, error);
        return ReadAndFree(output);
    }

    /**
     * The account a transfer link or payload moves and the server it lives on, read and checked as an import checks
     * it (expired, without <c>server_url</c>, keys that do not make the account: refused) — without its keys.
     */
    internal static TransferInfo ReadTransferInfo(string transferPayload, TaoServerClock? clock = null)
    {
        var status = TaoCoreSecurityNative.TransferPayloadInfoAtJson(transferPayload, (ulong)(clock ?? TaoServerFacts.Shared.Clock).UtcNow.ToUnixTimeSeconds(), out var output, out var error);
        ThrowIfError(status, error);
        return JsonSerializer.Deserialize<TransferInfo>(ReadAndFree(output), JsonOptions)
            ?? throw new InvalidOperationException("The Rust core returned an empty transfer payload.");
    }

    /**
     * docs/protocol.md "The broker's public address": <paramref name="value"/> as a server origin (lowercase scheme and
     * host, no default port, no trailing /), or null when it is not one. tao-core takes https anywhere and http only
     * for localhost, 127.0.0.1, [::1] and 10.0.2.2; TaoServerAddress narrows that for Windows.
     */
    internal static string? NormalizeServerOrigin(string value)
    {
        var status = TaoCoreNative.NormalizeServerOrigin(value, out var output, out var error);
        if (error != IntPtr.Zero) TaoCoreNative.FreeString(error);
        return status == 0 ? ReadAndFree(output) : null;
    }

    /**
     * docs/protocol.md "Reports": the base64url key that opens this one envelope addressed to <paramref name="identity"/>,
     * checked by opening it — what a report sends as <c>message_key</c>.
     */
    internal static string MessageKeyForEnvelope(TaoIdentityHandle identity, MessageEnvelope envelope) =>
        MessageKeyForEnvelope(identity, JsonSerializer.Serialize(envelope, JsonOptions));

    /** The same from the envelope's JSON as the broker sent it. */
    internal static string MessageKeyForEnvelope(TaoIdentityHandle identity, string envelopeJson)
    {
        var status = TaoCoreNative.MessageKeyForEnvelope(identity, envelopeJson, out var output, out var error);
        ThrowIfError(status, error);
        return ReadAndFree(output);
    }

    internal static string ExportRaw(TaoIdentityHandle identity)
    {
        var status = TaoCoreNative.ExportRaw(identity, out var output, out var error);
        ThrowIfError(status, error);
        return ReadAndFree(output);
    }

    internal static PublicIdentity ReadPublicIdentity(TaoIdentityHandle identity)
    {
        var status = TaoCoreNative.PublicJson(identity, out var output, out var error);
        ThrowIfError(status, error);
        return JsonSerializer.Deserialize<PublicIdentity>(ReadAndFree(output), JsonOptions)
            ?? throw new InvalidOperationException("The Rust core returned an empty identity.");
    }

    internal static string RegistrationJson(TaoIdentityHandle identity, string? displayName)
    {
        var status = TaoCoreNative.RegistrationJson(identity, displayName, out var output, out var error);
        ThrowIfError(status, error);
        return ReadAndFree(output);
    }

    internal static SignedRequest SignRequest(
        TaoIdentityHandle identity,
        string method,
        string path,
        long timestamp,
        string nonce,
        ReadOnlySpan<byte> body,
        string deviceId)
    {
        var input = new SignedRequestInput(
            method,
            path,
            timestamp,
            nonce,
            EncodeBase64Url(body),
            deviceId);
        var inputJson = JsonSerializer.Serialize(input, JsonOptions);
        var status = TaoCoreNative.SignRequestJson(identity, inputJson, out var output, out var error);
        ThrowIfError(status, error);
        return JsonSerializer.Deserialize<SignedRequest>(ReadAndFree(output), JsonOptions)
            ?? throw new InvalidOperationException("The Rust core returned an empty request signature.");
    }

    internal static SignedRequest SignRequestV2(
        TaoIdentityHandle identity,
        string method,
        string path,
        string query,
        long timestamp,
        string nonce,
        ReadOnlySpan<byte> body,
        string deviceId)
    {
        var input = new SignedRequestV2Input(
            method,
            path,
            query,
            timestamp,
            nonce,
            EncodeBase64Url(body),
            deviceId);
        var inputJson = JsonSerializer.Serialize(input, JsonOptions);
        var status = TaoCoreNative.SignRequestV2Json(identity, inputJson, out var output, out var error);
        ThrowIfError(status, error);
        return JsonSerializer.Deserialize<SignedRequest>(ReadAndFree(output), JsonOptions)
            ?? throw new InvalidOperationException("The Rust core returned an empty v2 request signature.");
    }

    internal static string CreateMessageEnvelopeJson(
        TaoIdentityHandle identity,
        string senderDeviceId,
        string recipientAccountId,
        string recipientEncryptionPublicKey,
        string text,
        string pushBehavior = "notify",
        string? chatId = null,
        long? sentAtMs = null)
    {
        // Never a push_preview: retired in schema 27, a push carries no text (docs/protocol.md "What a push carries").
        // chatId is "we" for a copy in We: envelope v2 signs it and binds it to the ciphertext (docs/protocol.md "Envelope v2").
        var input = new MessageEnvelopeInput(
            senderDeviceId,
            recipientAccountId,
            recipientEncryptionPublicKey,
            EncodeBase64Url(System.Text.Encoding.UTF8.GetBytes(text)),
            pushBehavior,
            chatId,
            sentAtMs ?? (identity.Facts.Clock.OffsetSeconds != 0 ? identity.Facts.Clock.NowMillis() : null));
        var inputJson = JsonSerializer.Serialize(input, JsonOptions);
        var status = TaoCoreNative.MessageEnvelopeJson(identity, inputJson, out var output, out var error);
        ThrowIfError(status, error);
        // Every route takes the unsigned deletion keys and file_ids; adding them here covers every envelope this client seals.
        return TaoDeletionKeys.Attach(ReadAndFree(output), text);
    }

    /**
     * The text of <paramref name="envelope"/> (docs/protocol.md "Envelope v2"): the core opens a v2 envelope with its
     * header as AAD and removes the padding, and a stored v1 one (no version) the old way — so it takes the whole
     * envelope, not its nonce and ciphertext alone. Check its signature first.
     */
    internal static string DecryptText(TaoIdentityHandle identity, MessageEnvelope envelope) =>
        DecryptText(identity, JsonSerializer.Serialize(envelope, JsonOptions));

    /** The same from the envelope's JSON as the broker sent it or the core sealed it. */
    internal static string DecryptText(TaoIdentityHandle identity, string envelopeJson)
    {
        var status = TaoCoreNative.DecryptJson(identity, envelopeJson, out var output, out var error);
        ThrowIfError(status, error);
        var plaintextBase64 = ReadAndFree(output);
        return System.Text.Encoding.UTF8.GetString(DecodeBase64Url(plaintextBase64));
    }

    /// <summary>
    /// docs/client.md "Message authenticity": whether <paramref name="envelope"/> was signed by the holder
    /// of <paramref name="signingPublicKey"/>. Only the signed fields reach the core; the broker's unsigned
    /// ones (sequence, delegate, push hints) are ignored there.
    /// </summary>
    internal static bool VerifyEnvelopeSignature(MessageEnvelope envelope, string signingPublicKey)
    {
        var inputJson = JsonSerializer.Serialize(new VerifyEnvelopeInput(envelope, signingPublicKey), JsonOptions);
        var status = TaoCoreNative.VerifyEnvelopeSignatureJson(inputJson, out var verified, out var error);
        ThrowIfError(status, error);
        return verified == 1;
    }

    /// <summary>The account id a signing public key names (docs/protocol.md "Identity"); null for a key that is not one.</summary>
    internal static string? AccountIdForSigningKey(string signingPublicKey)
    {
        var status = TaoCoreNative.AccountIdForSigningKey(signingPublicKey, out var output, out var error);
        if (status != 0)
        {
            if (error != IntPtr.Zero)
            {
                TaoCoreNative.FreeString(error);
            }
            return null;
        }
        if (error != IntPtr.Zero)
        {
            TaoCoreNative.FreeString(error);
        }
        return ReadAndFree(output);
    }

    /// <summary>docs/client.md "Key pinning and the safety code": whether an account's keys and bundle are its own.</summary>
    internal static bool VerifyKeyBundle(string accountId, string signingPublicKey, string encryptionPublicKey, KeyBundle bundle)
    {
        var inputJson = JsonSerializer.Serialize(new VerifyKeyBundleInput(accountId, signingPublicKey, encryptionPublicKey, bundle), JsonOptions);
        var status = TaoCoreNative.VerifyKeyBundleJson(inputJson, out var verified, out var error);
        ThrowIfError(status, error);
        return verified == 1;
    }

    /// <summary>docs/protocol.md "Safety code": the 60 digits for two accounts' keys; null for keys that are not keys.</summary>
    internal static string? SafetyCode(string aSigning, string aEncryption, string bSigning, string bEncryption)
    {
        var status = TaoCoreNative.SafetyCode(aSigning, aEncryption, bSigning, bEncryption, out var output, out var error);
        if (status != 0)
        {
            if (error != IntPtr.Zero)
            {
                TaoCoreNative.FreeString(error);
            }
            return null;
        }
        if (error != IntPtr.Zero)
        {
            TaoCoreNative.FreeString(error);
        }
        return ReadAndFree(output);
    }

    /// <summary>docs/protocol.md "Key bundle v2" over this identity's keys, issued now (0) or at <paramref name="issuedAt"/> ms.</summary>
    internal static KeyBundle KeyBundle(TaoIdentityHandle identity, long issuedAt = 0)
    {
        var status = TaoCoreNative.KeyBundleJson(identity, issuedAt, out var output, out var error);
        ThrowIfError(status, error);
        return JsonSerializer.Deserialize<KeyBundle>(ReadAndFree(output), JsonOptions)
            ?? throw new InvalidOperationException("The Rust core returned an empty key bundle.");
    }

    // ---- docs/protocol.md "Key rotation and device keys" ----

    /** Whether <paramref name="keyChainJson"/> (a JSON array, or null for none) holds for the account and these keys. */
    internal static bool VerifyKeyChain(string accountId, string? keyChainJson, string signingPublicKey, string? encryptionPublicKey)
    {
        var input = new System.Text.Json.Nodes.JsonObject
        {
            ["account_id"] = accountId,
            ["key_chain"] = keyChainJson is null ? null : System.Text.Json.Nodes.JsonNode.Parse(keyChainJson),
            ["signing_public_key"] = signingPublicKey,
            ["encryption_public_key"] = encryptionPublicKey,
        };
        var status = TaoCoreNative.KeyChainVerifyJson(input.ToJsonString(), out var holds, out var error);
        ThrowIfError(status, error);
        return holds == 1;
    }

    /** The signing keys of a chain, oldest first, the current one last; empty for a malformed one. */
    internal static IReadOnlyList<string> KeyChainSigningKeys(string keyChainJson, string currentSigningKey)
    {
        var input = new System.Text.Json.Nodes.JsonObject
        {
            ["key_chain"] = System.Text.Json.Nodes.JsonNode.Parse(keyChainJson),
            ["signing_public_key"] = currentSigningKey,
        };
        var status = TaoCoreNative.KeyChainSigningKeysJson(input.ToJsonString(), out var output, out var error);
        ThrowIfError(status, error);
        using var keys = JsonDocument.Parse(ReadAndFree(output));
        return keys.RootElement.EnumerateArray().Select(item => item.GetProperty("key").GetString() ?? "").ToList();
    }

    /** docs/client.md "Message authenticity" under the signer's chain: a retired key verifies only what it signed in time. */
    internal static bool VerifyEnvelopeForAccount(MessageEnvelope envelope, string signerAccountId, string signingPublicKey, string keyChainJson)
    {
        var input = new System.Text.Json.Nodes.JsonObject
        {
            ["envelope"] = JsonSerializer.SerializeToNode(envelope, JsonOptions),
            ["signer_account_id"] = signerAccountId,
            ["signing_public_key"] = signingPublicKey,
            ["key_chain"] = System.Text.Json.Nodes.JsonNode.Parse(keyChainJson),
        };
        var status = TaoCoreNative.EnvelopeVerifyForAccountJson(input.ToJsonString(), out var verified, out var error);
        ThrowIfError(status, error);
        return verified == 1;
    }

    /** A key bundle that verifies under the signing key over both keys, without comparing the key with the account id. */
    internal static bool VerifyKeyBundleSignature(string signingPublicKey, string encryptionPublicKey, KeyBundle bundle)
    {
        var input = new System.Text.Json.Nodes.JsonObject
        {
            ["signing_public_key"] = signingPublicKey,
            ["encryption_public_key"] = encryptionPublicKey,
            ["key_bundle"] = JsonSerializer.SerializeToNode(bundle, JsonOptions),
        };
        var status = TaoCoreNative.KeyBundleSignatureVerifyJson(input.ToJsonString(), out var verified, out var error);
        ThrowIfError(status, error);
        return verified == 1;
    }

    /** This identity with a device key (a fresh one when it had none), as a new handle; store its export. */
    internal static TaoIdentityHandle WithDeviceKey(TaoIdentityHandle identity)
    {
        var status = TaoCoreNative.WithDeviceKey(identity, out var handle, out var error);
        ThrowIfError(status, error);
        return new TaoIdentityHandle(handle) { Facts = identity.Facts };
    }

    /** `{"public_key","signature"}` for PUT /v1/devices/{id}/key. */
    internal static string DeviceKeyJson(TaoIdentityHandle identity, string deviceId)
    {
        var status = TaoCoreNative.DeviceKeyJson(identity, deviceId, out var output, out var error);
        ThrowIfError(status, error);
        return ReadAndFree(output);
    }

    /** docs/client.md "Key rotation", reissuing: the new identity (store it only once the broker took the body) and the body. */
    internal static (TaoIdentityHandle Identity, string BodyJson, IReadOnlyList<string> LeftOut) Rotate(
        TaoIdentityHandle identity, string devicesJson, string ownDeviceId)
    {
        var status = TaoCoreNative.RotateJson(identity, devicesJson, ownDeviceId, out var handle, out var output, out var error);
        ThrowIfError(status, error);
        var rotated = new TaoIdentityHandle(handle) { Facts = identity.Facts };
        using var result = JsonDocument.Parse(ReadAndFree(output));
        var body = result.RootElement.GetProperty("body").GetRawText();
        var leftOut = result.RootElement.GetProperty("left_out").EnumerateArray().Select(item => item.GetString() ?? "").ToList();
        return (rotated, body, leftOut);
    }

    /// <summary>The account's other devices a rotation now would give no package, by id: <paramref name="devicesJson"/> is the
    /// <c>GET /v1/devices</c> answer (docs/client.md "Key rotation").</summary>
    internal static IReadOnlyList<string> RotationLeavesOut(TaoIdentityHandle identity, string devicesJson, string ownDeviceId)
    {
        var status = TaoCoreNative.RotationLeavesOutJson(identity, devicesJson, ownDeviceId, out var output, out var error);
        ThrowIfError(status, error);
        using var result = JsonDocument.Parse(ReadAndFree(output));
        return result.RootElement.EnumerateArray().Select(item => item.GetString() ?? "").ToList();
    }

    /** The identity a GET /v1/devices/{id}/key-package answer hands this device, checked, as a new handle. */
    internal static TaoIdentityHandle InstallKeyPackage(TaoIdentityHandle identity, string responseJson, string deviceId)
    {
        var status = TaoCoreNative.InstallKeyPackageJson(identity, responseJson, deviceId, out var handle, out var error);
        ThrowIfError(status, error);
        return new TaoIdentityHandle(handle) { Facts = identity.Facts };
    }

    internal static string EncodeBase64Url(ReadOnlySpan<byte> value) =>
        Convert.ToBase64String(value).TrimEnd('=').Replace('+', '-').Replace('/', '_');

    internal static byte[] DecodeBase64Url(string value)
    {
        var normalized = value.Replace('-', '+').Replace('_', '/');
        normalized = normalized.PadRight(normalized.Length + ((4 - normalized.Length % 4) % 4), '=');
        return Convert.FromBase64String(normalized);
    }

    private static string ReadAndFree(IntPtr value)
    {
        try
        {
            return Marshal.PtrToStringUTF8(value)
                ?? throw new InvalidOperationException("The Rust core returned a null string.");
        }
        finally
        {
            TaoCoreNative.FreeString(value);
        }
    }

    private static void ThrowIfError(int status, IntPtr error)
    {
        if (status == 0)
        {
            if (error != IntPtr.Zero)
            {
                TaoCoreNative.FreeString(error);
            }
            return;
        }

        var message = error == IntPtr.Zero ? "Unknown Rust core error." : Marshal.PtrToStringUTF8(error);
        if (error != IntPtr.Zero)
        {
            TaoCoreNative.FreeString(error);
        }
        throw new InvalidOperationException(message ?? "Unknown Rust core error.");
    }

    private sealed record SignedRequestInput(
        [property: JsonPropertyName("method")] string Method,
        [property: JsonPropertyName("path")] string Path,
        [property: JsonPropertyName("timestamp")] long Timestamp,
        [property: JsonPropertyName("nonce")] string Nonce,
        [property: JsonPropertyName("body_base64")] string BodyBase64,
        [property: JsonPropertyName("device_id")] string DeviceId);

    private sealed record SignedRequestV2Input(
        [property: JsonPropertyName("method")] string Method,
        [property: JsonPropertyName("path")] string Path,
        [property: JsonPropertyName("query")] string Query,
        [property: JsonPropertyName("timestamp")] long Timestamp,
        [property: JsonPropertyName("nonce")] string Nonce,
        [property: JsonPropertyName("body_base64")] string BodyBase64,
        [property: JsonPropertyName("device_id")] string DeviceId);

    private sealed record MessageEnvelopeInput(
        [property: JsonPropertyName("sender_device_id")] string SenderDeviceId,
        [property: JsonPropertyName("recipient_account_id")] string RecipientAccountId,
        [property: JsonPropertyName("recipient_encryption_public_key")] string RecipientEncryptionPublicKey,
        [property: JsonPropertyName("plaintext_base64")] string PlaintextBase64,
        [property: JsonPropertyName("push_behavior")] string? PushBehavior,
        [property: JsonPropertyName("chat_id"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? ChatId = null,
        [property: JsonPropertyName("sent_at"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] long? SentAt = null);

    private sealed record VerifyEnvelopeInput(
        [property: JsonPropertyName("envelope")] MessageEnvelope Envelope,
        [property: JsonPropertyName("signing_public_key")] string SigningPublicKey);

    private sealed record VerifyKeyBundleInput(
        [property: JsonPropertyName("account_id")] string AccountId,
        [property: JsonPropertyName("signing_public_key")] string SigningPublicKey,
        [property: JsonPropertyName("encryption_public_key")] string EncryptionPublicKey,
        [property: JsonPropertyName("key_bundle")] KeyBundle KeyBundle);
}

internal sealed record PublicIdentity(
    [property: JsonPropertyName("account_id")] string AccountId,
    [property: JsonPropertyName("signing_public_key")] string SigningPublicKey,
    [property: JsonPropertyName("encryption_public_key")] string EncryptionPublicKey,
    // docs/protocol.md "Key rotation and device keys".
    [property: JsonPropertyName("key_generation")] uint KeyGeneration = 0,
    [property: JsonPropertyName("has_device_key")] bool HasDeviceKey = false);

/** What a transfer payload says besides its keys (tao-core TransferPayloadInfo). */
internal sealed record TransferInfo(
    [property: JsonPropertyName("account_id")] string AccountId,
    [property: JsonPropertyName("server_url")] string ServerUrl,
    [property: JsonPropertyName("created_at")] long CreatedAt,
    [property: JsonPropertyName("device_id")] string DeviceId,
    [property: JsonPropertyName("label")] string Label,
    // docs/protocol.md "Account Transfer QR", "Confirmation": the same account with other keys asks first.
    [property: JsonPropertyName("signing_public_key")] string SigningPublicKey = "",
    [property: JsonPropertyName("key_generation")] uint KeyGeneration = 0);

internal sealed record SignedRequest(
    [property: JsonPropertyName("account_id")] string AccountId,
    [property: JsonPropertyName("device_id")] string DeviceId,
    [property: JsonPropertyName("timestamp")] long Timestamp,
    [property: JsonPropertyName("nonce")] string Nonce,
    [property: JsonPropertyName("signature")] string Signature);

internal static class TaoCoreNative
{
    private const string Library = "tao_core";

    [DllImport(Library, EntryPoint = "tao_core_abi_version", CallingConvention = CallingConvention.Cdecl)]
    internal static extern uint AbiVersion();

    [DllImport(Library, EntryPoint = "tao_core_string_free", CallingConvention = CallingConvention.Cdecl)]
    internal static extern void FreeString(IntPtr value);

    [DllImport(Library, EntryPoint = "tao_identity_import_transfer", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int ImportTransfer(
        [MarshalAs(UnmanagedType.LPUTF8Str)] string payload,
        out IntPtr identity,
        out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_transfer_payload_info_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int TransferPayloadInfoJson(
        [MarshalAs(UnmanagedType.LPUTF8Str)] string payload,
        out IntPtr output,
        out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_normalize_server_origin", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int NormalizeServerOrigin(
        [MarshalAs(UnmanagedType.LPUTF8Str)] string value,
        out IntPtr output,
        out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_identity_message_key_for_envelope", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int MessageKeyForEnvelope(
        TaoIdentityHandle identity,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string inputJson,
        out IntPtr output,
        out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_identity_generate", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int Generate(out IntPtr identity, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_identity_import_raw", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int ImportRaw(
        [MarshalAs(UnmanagedType.LPUTF8Str)] string rawExportJson,
        out IntPtr identity,
        out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_identity_destroy", CallingConvention = CallingConvention.Cdecl)]
    internal static extern void DestroyIdentity(IntPtr identity);

    [DllImport(Library, EntryPoint = "tao_identity_export_raw_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int ExportRaw(TaoIdentityHandle identity, out IntPtr output, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_identity_public_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int PublicJson(TaoIdentityHandle identity, out IntPtr output, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_identity_registration_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int RegistrationJson(
        TaoIdentityHandle identity,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string? displayName,
        out IntPtr output,
        out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_identity_sign_request_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int SignRequestJson(
        TaoIdentityHandle identity,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string inputJson,
        out IntPtr output,
        out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_identity_sign_request_v2_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int SignRequestV2Json(
        TaoIdentityHandle identity,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string inputJson,
        out IntPtr output,
        out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_identity_message_envelope_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int MessageEnvelopeJson(
        TaoIdentityHandle identity,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string inputJson,
        out IntPtr output,
        out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_identity_decrypt_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int DecryptJson(
        TaoIdentityHandle identity,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string inputJson,
        out IntPtr output,
        out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_envelope_signature_verify_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int VerifyEnvelopeSignatureJson(
        [MarshalAs(UnmanagedType.LPUTF8Str)] string inputJson,
        out int verified,
        out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_account_id_for_signing_key", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int AccountIdForSigningKey(
        [MarshalAs(UnmanagedType.LPUTF8Str)] string signingPublicKey,
        out IntPtr output,
        out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_key_bundle_verify_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int VerifyKeyBundleJson(
        [MarshalAs(UnmanagedType.LPUTF8Str)] string inputJson,
        out int verified,
        out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_safety_code", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int SafetyCode(
        [MarshalAs(UnmanagedType.LPUTF8Str)] string aSigningPublicKey,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string aEncryptionPublicKey,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string bSigningPublicKey,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string bEncryptionPublicKey,
        out IntPtr output,
        out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_identity_key_bundle_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int KeyBundleJson(
        TaoIdentityHandle identity,
        long issuedAt,
        out IntPtr output,
        out IntPtr error);

    // docs/protocol.md "Key rotation and device keys".
    [DllImport(Library, EntryPoint = "tao_key_chain_verify_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int KeyChainVerifyJson([MarshalAs(UnmanagedType.LPUTF8Str)] string inputJson, out int holds, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_key_chain_signing_keys_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int KeyChainSigningKeysJson([MarshalAs(UnmanagedType.LPUTF8Str)] string inputJson, out IntPtr output, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_envelope_verify_for_account_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int EnvelopeVerifyForAccountJson([MarshalAs(UnmanagedType.LPUTF8Str)] string inputJson, out int verified, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_key_bundle_signature_verify_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int KeyBundleSignatureVerifyJson([MarshalAs(UnmanagedType.LPUTF8Str)] string inputJson, out int verified, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_identity_with_device_key", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int WithDeviceKey(TaoIdentityHandle identity, out IntPtr identityOut, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_identity_device_key_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int DeviceKeyJson(TaoIdentityHandle identity, [MarshalAs(UnmanagedType.LPUTF8Str)] string deviceId, out IntPtr output, out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_identity_rotate_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int RotateJson(
        TaoIdentityHandle identity,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string devicesJson,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string ownDeviceId,
        out IntPtr identityOut,
        out IntPtr output,
        out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_identity_rotation_leaves_out_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int RotationLeavesOutJson(
        TaoIdentityHandle identity,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string devicesJson,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string ownDeviceId,
        out IntPtr output,
        out IntPtr error);

    [DllImport(Library, EntryPoint = "tao_identity_install_key_package_json", CallingConvention = CallingConvention.Cdecl)]
    internal static extern int InstallKeyPackageJson(
        TaoIdentityHandle identity,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string responseJson,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string deviceId,
        out IntPtr identityOut,
        out IntPtr error);
}
