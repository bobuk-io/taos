use std::{
    ffi::{CStr, CString, c_char},
    panic::{AssertUnwindSafe, catch_unwind},
    ptr,
};

use serde::Deserialize;
use zeroize::{Zeroize, ZeroizeOnDrop, Zeroizing};

use crate::{
    Identity, RawKeyExport,
    crypto::{decode_b64, encode_b64},
    protocol::SignedRequest,
};

#[repr(C)]
pub struct TaoIdentityHandle {
    pub(crate) identity: Identity,
}

#[derive(Deserialize)]
struct SignedRequestInput {
    method: String,
    path: String,
    timestamp: i64,
    nonce: String,
    body_base64: String,
    device_id: String,
}

#[derive(Deserialize)]
struct SignedRequestV2Input {
    method: String,
    path: String,
    #[serde(default)]
    query: String,
    timestamp: i64,
    nonce: String,
    body_base64: String,
    device_id: String,
}

#[derive(Deserialize, Zeroize, ZeroizeOnDrop)]
struct MessageEnvelopeInput {
    sender_device_id: String,
    recipient_account_id: String,
    recipient_encryption_public_key: String,
    plaintext_base64: String,
    push_behavior: Option<String>,
    push_preview: Option<String>,
    /// docs/protocol.md "Envelope v2": `"we"` for a copy in We (signed, in the AAD); absent otherwise.
    #[serde(default)]
    chat_id: Option<String>,
    /// docs/protocol.md "The device's clock": optional Unix-ms timestamp from the corrected clock.
    #[serde(default)]
    sent_at: Option<i64>,
}

#[derive(Deserialize)]
struct VerifyEnvelopeInput {
    envelope: crate::protocol::MessageEnvelope,
    signing_public_key: String,
}

#[derive(Deserialize)]
struct VerifyKeyChainInput {
    account_id: String,
    #[serde(default)]
    key_chain: Option<serde_json::Value>,
    signing_public_key: String,
    #[serde(default)]
    encryption_public_key: Option<String>,
}

#[derive(Deserialize)]
struct VerifyEnvelopeForAccountInput {
    envelope: crate::protocol::MessageEnvelope,
    signer_account_id: String,
    signing_public_key: String,
    #[serde(default)]
    key_chain: Option<serde_json::Value>,
}

#[derive(Deserialize)]
struct KeyBundleSignatureInput {
    signing_public_key: String,
    encryption_public_key: String,
    key_bundle: crate::protocol::KeyBundle,
}

#[derive(Deserialize)]
struct VerifyKeyBundleInput {
    account_id: String,
    signing_public_key: String,
    encryption_public_key: String,
    key_bundle: crate::protocol::KeyBundle,
}

pub(crate) fn ffi_call(error_out: *mut *mut c_char, operation: impl FnOnce() -> Result<(), String>) -> i32 {
    if !error_out.is_null() {
        unsafe { *error_out = ptr::null_mut() };
    }
    match catch_unwind(AssertUnwindSafe(operation)) {
        Ok(Ok(())) => 0,
        Ok(Err(error)) => {
            set_error(error_out, error);
            1
        }
        Err(_) => {
            set_error(error_out, "internal Rust panic".to_string());
            2
        }
    }
}

fn set_error(error_out: *mut *mut c_char, message: String) {
    if error_out.is_null() {
        return;
    }
    unsafe { *error_out = into_c_string(message) };
}

fn into_c_string(value: String) -> *mut c_char {
    CString::new(value)
        .map(CString::into_raw)
        .unwrap_or(ptr::null_mut())
}

pub(crate) unsafe fn read_c_string(value: *const c_char) -> Result<String, String> {
    if value.is_null() {
        return Err("input string is null".to_string());
    }
    unsafe { CStr::from_ptr(value) }
        .to_str()
        .map(str::to_string)
        .map_err(|_| "input string is not valid UTF-8".to_string())
}

pub(crate) unsafe fn write_c_string(output: *mut *mut c_char, value: impl AsRef<str>) -> Result<(), String> {
    if output.is_null() {
        return Err("output pointer is null".to_string());
    }
    let value = CString::new(value.as_ref().as_bytes())
        .map_err(|_| "output contains a null byte".to_string())?;
    unsafe { *output = value.into_raw() };
    Ok(())
}

/// Returns the client-core ABI version.
#[unsafe(no_mangle)]
pub extern "C" fn tao_core_abi_version() -> u32 {
    1
}

/// Releases strings allocated by this library.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_core_string_free(value: *mut c_char) {
    if !value.is_null() {
        let mut bytes = unsafe { CString::from_raw(value) }.into_bytes_with_nul();
        bytes.zeroize();
    }
}

/// Creates an identity and writes its opaque handle to `identity_out`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_identity_generate(
    identity_out: *mut *mut TaoIdentityHandle,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        if identity_out.is_null() {
            return Err("identity output pointer is null".to_string());
        }
        let identity = Identity::generate().map_err(|error| error.to_string())?;
        unsafe { *identity_out = Box::into_raw(Box::new(TaoIdentityHandle { identity })) };
        Ok(())
    })
}

/// Imports the versioned raw-key JSON into an opaque identity handle.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_identity_import_raw(
    raw_export_json: *const c_char,
    identity_out: *mut *mut TaoIdentityHandle,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        if identity_out.is_null() {
            return Err("identity output pointer is null".to_string());
        }
        let raw_export_json = Zeroizing::new(unsafe { read_c_string(raw_export_json)? });
        let raw_export: RawKeyExport =
            serde_json::from_str(&raw_export_json).map_err(|error| error.to_string())?;
        let identity = Identity::import_raw(&raw_export).map_err(|error| error.to_string())?;
        unsafe { *identity_out = Box::into_raw(Box::new(TaoIdentityHandle { identity })) };
        Ok(())
    })
}

/// Imports the account-transfer QR URL or encoded payload into an opaque handle.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_identity_import_transfer(
    payload: *const c_char,
    identity_out: *mut *mut TaoIdentityHandle,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        if identity_out.is_null() {
            return Err("identity output pointer is null".to_string());
        }
        let payload = Zeroizing::new(unsafe { read_c_string(payload)? });
        let identity =
            Identity::import_transfer_payload(&payload).map_err(|error| error.to_string())?;
        unsafe { *identity_out = Box::into_raw(Box::new(TaoIdentityHandle { identity })) };
        Ok(())
    })
}

/// Destroys an identity handle and zeroizes its private keys.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_identity_destroy(identity: *mut TaoIdentityHandle) {
    if !identity.is_null() {
        drop(unsafe { Box::from_raw(identity) });
    }
}

/// Exports private keys for immediate storage in the operating system's secure store.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_identity_export_raw_json(
    identity: *const TaoIdentityHandle,
    output_json: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let identity =
            unsafe { identity.as_ref() }.ok_or_else(|| "identity handle is null".to_string())?;
        let output = Zeroizing::new(
            identity
                .identity
                .export_raw_json()
                .map_err(|error| error.to_string())?,
        );
        unsafe { write_c_string(output_json, output.as_str()) }
    })
}

/// Returns public identity data. Does not include private keys.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_identity_public_json(
    identity: *const TaoIdentityHandle,
    output_json: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let identity =
            unsafe { identity.as_ref() }.ok_or_else(|| "identity handle is null".to_string())?;
        let output = serde_json::json!({
            "account_id": identity.identity.account_id().map_err(|error| error.to_string())?,
            "signing_public_key": identity.identity.signing_public_key().map_err(|error| error.to_string())?,
            "encryption_public_key": identity.identity.encryption_public_key().map_err(|error| error.to_string())?,
            "key_generation": identity.identity.key_generation(),
            "has_device_key": identity.identity.has_device_key(),
        });
        let output = serde_json::to_string(&output).map_err(|error| error.to_string())?;
        unsafe { write_c_string(output_json, output) }
    })
}

/// Creates the signed account-registration JSON accepted by POST /v1/accounts.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_identity_registration_json(
    identity: *const TaoIdentityHandle,
    display_name: *const c_char,
    output_json: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let identity =
            unsafe { identity.as_ref() }.ok_or_else(|| "identity handle is null".to_string())?;
        let display_name = if display_name.is_null() {
            None
        } else {
            Some(unsafe { read_c_string(display_name)? })
        };
        let registration = identity
            .identity
            .registration(display_name)
            .map_err(|error| error.to_string())?;
        let output = serde_json::to_string(&registration).map_err(|error| error.to_string())?;
        unsafe { write_c_string(output_json, output) }
    })
}

/// Signs a request described by JSON with `method`, `path`, `timestamp`, `nonce`, `body_base64`,
/// and `device_id` fields. The path must not include its query string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_identity_sign_request_json(
    identity: *const TaoIdentityHandle,
    input_json: *const c_char,
    output_json: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let identity =
            unsafe { identity.as_ref() }.ok_or_else(|| "identity handle is null".to_string())?;
        let input_json = unsafe { read_c_string(input_json)? };
        let input: SignedRequestInput =
            serde_json::from_str(&input_json).map_err(|error| error.to_string())?;
        let body = decode_b64(&input.body_base64).map_err(|error| error.to_string())?;
        let signed_request: SignedRequest = identity
            .identity
            .sign_request(
                &input.method,
                &input.path,
                input.timestamp,
                &input.nonce,
                &body,
                &input.device_id,
            )
            .map_err(|error| error.to_string())?;
        let output = serde_json::to_string(&signed_request).map_err(|error| error.to_string())?;
        unsafe { write_c_string(output_json, output) }
    })
}

/// Signs a request using Request canon v2 (docs/protocol.md "Request canon v2"), covering `query`
/// (raw query without leading `?`) alongside `method`, `path`, `timestamp`, `nonce`, `body_base64`, and `device_id`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_identity_sign_request_v2_json(
    identity: *const TaoIdentityHandle,
    input_json: *const c_char,
    output_json: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let identity =
            unsafe { identity.as_ref() }.ok_or_else(|| "identity handle is null".to_string())?;
        let input_json = unsafe { read_c_string(input_json)? };
        let input: SignedRequestV2Input =
            serde_json::from_str(&input_json).map_err(|error| error.to_string())?;
        let body = decode_b64(&input.body_base64).map_err(|error| error.to_string())?;
        let signed_request: SignedRequest = identity
            .identity
            .sign_request_v2(
                &input.method,
                &input.path,
                &input.query,
                input.timestamp,
                &input.nonce,
                &body,
                &input.device_id,
            )
            .map_err(|error| error.to_string())?;
        let output = serde_json::to_string(&signed_request).map_err(|error| error.to_string())?;
        unsafe { write_c_string(output_json, output) }
    })
}

/// Encrypts plaintext bytes for a recipient and returns the signed envelope JSON.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_identity_message_envelope_json(
    identity: *const TaoIdentityHandle,
    input_json: *const c_char,
    output_json: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let identity =
            unsafe { identity.as_ref() }.ok_or_else(|| "identity handle is null".to_string())?;
        let input_json = Zeroizing::new(unsafe { read_c_string(input_json)? });
        let mut input: MessageEnvelopeInput =
            serde_json::from_str(&input_json).map_err(|error| error.to_string())?;
        let plaintext =
            Zeroizing::new(decode_b64(&input.plaintext_base64).map_err(|error| error.to_string())?);
        let envelope = if let Some(sent_at) = input.sent_at {
            identity.identity.message_envelope_at(
                &input.sender_device_id,
                &input.recipient_account_id,
                &input.recipient_encryption_public_key,
                &plaintext,
                input.push_behavior.take(),
                input.push_preview.take(),
                input.chat_id.take(),
                sent_at,
            )
        } else {
            identity.identity.message_envelope(
                &input.sender_device_id,
                &input.recipient_account_id,
                &input.recipient_encryption_public_key,
                &plaintext,
                input.push_behavior.take(),
                input.push_preview.take(),
                input.chat_id.take(),
            )
        }
        .map_err(|error| error.to_string())?;
        let output = serde_json::to_string(&envelope).map_err(|error| error.to_string())?;
        unsafe { write_c_string(output_json, output) }
    })
}

/// Whether the envelope of `input_json` (`{"envelope": {...}, "signing_public_key": "..."}`) was
/// signed by that key (docs/client.md "Message authenticity"): `result_out` is set to 1 or 0. Needs
/// no identity: anyone can check a signature.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_envelope_signature_verify_json(
    input_json: *const c_char,
    result_out: *mut i32,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        if result_out.is_null() {
            return Err("result pointer is null".to_string());
        }
        let input_json = unsafe { read_c_string(input_json)? };
        let input: VerifyEnvelopeInput =
            serde_json::from_str(&input_json).map_err(|error| error.to_string())?;
        let verified =
            crate::identity::verify_envelope_signature(&input.envelope, &input.signing_public_key);
        unsafe { *result_out = i32::from(verified) };
        Ok(())
    })
}

/// Whether the keys of `input_json` (`{"account_id", "signing_public_key", "encryption_public_key",
/// "key_bundle": {...}}`) are that account's own (docs/client.md "Key pinning and the safety code"):
/// `result_out` is set to 1 or 0.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_key_bundle_verify_json(
    input_json: *const c_char,
    result_out: *mut i32,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        if result_out.is_null() {
            return Err("result pointer is null".to_string());
        }
        let input_json = unsafe { read_c_string(input_json)? };
        let input: VerifyKeyBundleInput =
            serde_json::from_str(&input_json).map_err(|error| error.to_string())?;
        let verified = crate::identity::verify_key_bundle_v2(
            &input.account_id,
            &input.signing_public_key,
            &input.encryption_public_key,
            &input.key_bundle,
        );
        unsafe { *result_out = i32::from(verified) };
        Ok(())
    })
}

/// docs/protocol.md "Safety code": the 60 digits for two accounts' keys, as a C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_safety_code(
    a_signing_public_key: *const c_char,
    a_encryption_public_key: *const c_char,
    b_signing_public_key: *const c_char,
    b_encryption_public_key: *const c_char,
    output: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let code = crate::identity::safety_code(
            &unsafe { read_c_string(a_signing_public_key)? },
            &unsafe { read_c_string(a_encryption_public_key)? },
            &unsafe { read_c_string(b_signing_public_key)? },
            &unsafe { read_c_string(b_encryption_public_key)? },
        )
        .map_err(|error| error.to_string())?;
        unsafe { write_c_string(output, code) }
    })
}

/// docs/protocol.md "Key bundle v2" over the identity's keys as JSON, issued at `issued_at` ms, or
/// now when `issued_at` is 0.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_identity_key_bundle_json(
    identity: *const TaoIdentityHandle,
    issued_at: i64,
    output_json: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let identity =
            unsafe { identity.as_ref() }.ok_or_else(|| "identity handle is null".to_string())?;
        let bundle = identity
            .identity
            .key_bundle(if issued_at > 0 { Some(issued_at) } else { None })
            .map_err(|error| error.to_string())?;
        let output = serde_json::to_string(&bundle).map_err(|error| error.to_string())?;
        unsafe { write_c_string(output_json, output) }
    })
}

/// The account id a signing public key names (docs/protocol.md "Identity"), as a C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_account_id_for_signing_key(
    signing_public_key: *const c_char,
    output: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let key = unsafe { read_c_string(signing_public_key)? };
        let account_id = crate::identity::account_id_for_signing_public_key(&key)
            .map_err(|error| error.to_string())?;
        unsafe { write_c_string(output, account_id) }
    })
}

/// Decrypts the envelope of `input_json` — the whole envelope's JSON, `version` included, since a v2
/// envelope's header is bound to its ciphertext (docs/protocol.md "Envelope v2"); a stored v1 one has
/// no `version` — and returns the plaintext as base64url.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_identity_decrypt_json(
    identity: *const TaoIdentityHandle,
    input_json: *const c_char,
    output_json: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let identity =
            unsafe { identity.as_ref() }.ok_or_else(|| "identity handle is null".to_string())?;
        let input_json = unsafe { read_c_string(input_json)? };
        let envelope: crate::protocol::MessageEnvelope =
            serde_json::from_str(&input_json).map_err(|error| error.to_string())?;
        let plaintext = Zeroizing::new(
            identity
                .identity
                .decrypt_envelope(&envelope)
                .map_err(|error| error.to_string())?,
        );
        unsafe { write_c_string(output_json, encode_b64(&plaintext)) }
    })
}

/// docs/protocol.md "Account Transfer QR": reads a `taos://transfer-account` link or its bare payload
/// as an import checks it (expired, no `server_url`, keys that do not make the account: refused) and
/// writes `{"account_id", "server_url", "created_at", "device_id", "label"}` — no keys.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_transfer_payload_info_json(
    payload: *const c_char,
    output_json: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let payload = Zeroizing::new(unsafe { read_c_string(payload)? });
        let (_, info) =
            Identity::read_transfer_payload(&payload).map_err(|error| error.to_string())?;
        let output = serde_json::to_string(&info).map_err(|error| error.to_string())?;
        unsafe { write_c_string(output_json, output) }
    })
}

/// docs/protocol.md "The broker's public address": `value` as a normalized server origin, or an
/// error when it is not one.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_normalize_server_origin(
    value: *const c_char,
    output: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let value = unsafe { read_c_string(value)? };
        let origin = crate::identity::normalize_server_origin(&value)
            .ok_or_else(|| "not a server origin".to_string())?;
        unsafe { write_c_string(output, origin) }
    })
}

/// docs/protocol.md "Reports": the base64url key that opens one envelope addressed to this identity,
/// from the whole envelope's JSON (as `tao_identity_decrypt_json` takes it), checked by opening it.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_identity_message_key_for_envelope(
    identity: *const TaoIdentityHandle,
    input_json: *const c_char,
    output: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let identity =
            unsafe { identity.as_ref() }.ok_or_else(|| "identity handle is null".to_string())?;
        let input_json = unsafe { read_c_string(input_json)? };
        let envelope: crate::protocol::MessageEnvelope =
            serde_json::from_str(&input_json).map_err(|error| error.to_string())?;
        let key = identity
            .identity
            .message_key_for_envelope(&envelope)
            .map_err(|error| error.to_string())?;
        unsafe { write_c_string(output, encode_b64(&key[..])) }
    })
}

/// docs/protocol.md "Key rotation and device keys": whether the chain of `input_json`
/// (`{"account_id", "key_chain": [...], "signing_public_key", "encryption_public_key"?}`) holds for
/// that account and those keys: `result_out` is set to 1 or 0.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_key_chain_verify_json(
    input_json: *const c_char,
    result_out: *mut i32,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        if result_out.is_null() {
            return Err("result pointer is null".to_string());
        }
        let input: VerifyKeyChainInput =
            serde_json::from_str(&unsafe { read_c_string(input_json)? }).map_err(|error| error.to_string())?;
        let holds = crate::rotation::key_chain_from_json(input.key_chain.as_ref()).is_some_and(|chain| {
            crate::rotation::key_chain_problem(
                &input.account_id,
                &chain,
                &input.signing_public_key,
                input.encryption_public_key.as_deref(),
            )
            .is_none()
        });
        unsafe { *result_out = i32::from(holds) };
        Ok(())
    })
}

/// The signing keys of `input_json`'s chain (`{"key_chain": [...], "signing_public_key"}`), oldest
/// first, as a JSON array of `{"key", "retired_at"}`; `[]` for a malformed chain.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_key_chain_signing_keys_json(
    input_json: *const c_char,
    output_json: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let input: serde_json::Value =
            serde_json::from_str(&unsafe { read_c_string(input_json)? }).map_err(|error| error.to_string())?;
        let current = input.get("signing_public_key").and_then(serde_json::Value::as_str).unwrap_or("");
        let keys: Vec<serde_json::Value> = crate::rotation::key_chain_from_json(input.get("key_chain"))
            .map(|chain| {
                crate::rotation::signing_keys(&chain, current)
                    .into_iter()
                    .map(|(key, retired_at)| serde_json::json!({"key": key, "retired_at": retired_at}))
                    .collect()
            })
            .unwrap_or_default();
        unsafe { write_c_string(output_json, serde_json::Value::Array(keys).to_string()) }
    })
}

/// docs/client.md "Message authenticity" with the signer's chain (`{"envelope", "signer_account_id",
/// "signing_public_key", "key_chain"}`): `result_out` is set to 1 or 0.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_envelope_verify_for_account_json(
    input_json: *const c_char,
    result_out: *mut i32,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        if result_out.is_null() {
            return Err("result pointer is null".to_string());
        }
        let input: VerifyEnvelopeForAccountInput =
            serde_json::from_str(&unsafe { read_c_string(input_json)? }).map_err(|error| error.to_string())?;
        let verified = crate::rotation::key_chain_from_json(input.key_chain.as_ref()).is_some_and(|chain| {
            crate::rotation::verify_envelope_for_account(
                &input.envelope,
                &input.signer_account_id,
                &input.signing_public_key,
                &chain,
            )
        });
        unsafe { *result_out = i32::from(verified) };
        Ok(())
    })
}

/// A key bundle v2 that verifies under the signing key over both keys, without the id comparison
/// (`{"signing_public_key", "encryption_public_key", "key_bundle"}`): `result_out` is 1 or 0.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_key_bundle_signature_verify_json(
    input_json: *const c_char,
    result_out: *mut i32,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        if result_out.is_null() {
            return Err("result pointer is null".to_string());
        }
        let input: KeyBundleSignatureInput =
            serde_json::from_str(&unsafe { read_c_string(input_json)? }).map_err(|error| error.to_string())?;
        let verified = crate::rotation::key_bundle_verifies(
            &input.signing_public_key,
            &input.encryption_public_key,
            &input.key_bundle,
        );
        unsafe { *result_out = i32::from(verified) };
        Ok(())
    })
}

/// This identity with a device key, as a new handle (a fresh key when it had none; the caller stores
/// its export and destroys the old handle).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_identity_with_device_key(
    identity: *const TaoIdentityHandle,
    identity_out: *mut *mut TaoIdentityHandle,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let identity =
            unsafe { identity.as_ref() }.ok_or_else(|| "identity handle is null".to_string())?;
        if identity_out.is_null() {
            return Err("identity output pointer is null".to_string());
        }
        let updated = identity.identity.with_device_key().map_err(|error| error.to_string())?;
        unsafe { *identity_out = Box::into_raw(Box::new(TaoIdentityHandle { identity: updated })) };
        Ok(())
    })
}

/// `{"public_key", "signature"}` for `PUT /v1/devices/{device_id}/key`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_identity_device_key_json(
    identity: *const TaoIdentityHandle,
    device_id: *const c_char,
    output_json: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let identity =
            unsafe { identity.as_ref() }.ok_or_else(|| "identity handle is null".to_string())?;
        let device_id = unsafe { read_c_string(device_id)? };
        let key = identity
            .identity
            .device_key_certificate(&device_id)
            .map_err(|error| error.to_string())?;
        unsafe { write_c_string(output_json, serde_json::to_string(&key).map_err(|error| error.to_string())?) }
    })
}

/// docs/client.md "Key rotation", reissuing: `devices_json` is the `GET /v1/devices` answer. Writes
/// the new identity's handle (store it only once the broker took the body) and
/// `{"body": {...}, "left_out": [...]}`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_identity_rotate_json(
    identity: *const TaoIdentityHandle,
    devices_json: *const c_char,
    own_device_id: *const c_char,
    identity_out: *mut *mut TaoIdentityHandle,
    output_json: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let identity =
            unsafe { identity.as_ref() }.ok_or_else(|| "identity handle is null".to_string())?;
        if identity_out.is_null() {
            return Err("identity output pointer is null".to_string());
        }
        let answer: serde_json::Value =
            serde_json::from_str(&unsafe { read_c_string(devices_json)? }).map_err(|error| error.to_string())?;
        let own_device_id = unsafe { read_c_string(own_device_id)? };
        let outcome = identity
            .identity
            .rotate(&answer, &own_device_id)
            .map_err(|error| error.to_string())?;
        let output = serde_json::json!({"body": outcome.body, "left_out": outcome.left_out}).to_string();
        unsafe { write_c_string(output_json, output)? };
        unsafe { *identity_out = Box::into_raw(Box::new(TaoIdentityHandle { identity: outcome.identity })) };
        Ok(())
    })
}

/// The account's other devices a rotation now would give no package, as a JSON array of ids
/// (docs/client.md "Key rotation"): `devices_json` is the `GET /v1/devices` answer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_identity_rotation_leaves_out_json(
    identity: *const TaoIdentityHandle,
    devices_json: *const c_char,
    own_device_id: *const c_char,
    output_json: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let identity =
            unsafe { identity.as_ref() }.ok_or_else(|| "identity handle is null".to_string())?;
        let answer: serde_json::Value =
            serde_json::from_str(&unsafe { read_c_string(devices_json)? }).map_err(|error| error.to_string())?;
        let own_device_id = unsafe { read_c_string(own_device_id)? };
        let left_out = identity
            .identity
            .rotation_leaves_out(&answer, &own_device_id)
            .map_err(|error| error.to_string())?;
        unsafe { write_c_string(output_json, serde_json::json!(left_out).to_string()) }
    })
}

/// The identity a `GET /v1/devices/{device_id}/key-package` answer hands this device, checked, as a
/// new handle.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_identity_install_key_package_json(
    identity: *const TaoIdentityHandle,
    response_json: *const c_char,
    device_id: *const c_char,
    identity_out: *mut *mut TaoIdentityHandle,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let identity =
            unsafe { identity.as_ref() }.ok_or_else(|| "identity handle is null".to_string())?;
        if identity_out.is_null() {
            return Err("identity output pointer is null".to_string());
        }
        let response: serde_json::Value =
            serde_json::from_str(&unsafe { read_c_string(response_json)? }).map_err(|error| error.to_string())?;
        let device_id = unsafe { read_c_string(device_id)? };
        let installed = identity
            .identity
            .install_key_package(&response, &device_id)
            .map_err(|error| error.to_string())?;
        unsafe { *identity_out = Box::into_raw(Box::new(TaoIdentityHandle { identity: installed })) };
        Ok(())
    })
}
