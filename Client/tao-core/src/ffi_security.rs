//! The C ABI (Windows) for the December 2026 security audit, in the style of `ffi.rs`: each function
//! takes plain C strings or one JSON object and writes JSON, a plain string, or 1/0. The same rules
//! the UniFFI face (`mobile.rs`, `transfer_v2_mobile.rs`, `group.rs`) hands Apple and Android —
//! nothing here decides on its own.
//!
//! - docs/protocol.md "Account Transfer QR": the transfer link with the account's `key_chain`.
//! - "Device request keys", "Request canon v3" (3.1): the request key, certificate v2, canon v3.
//! - "Signed orders" (3.2): wipe orders, deletion statements, a proven `key_rotated`.
//! - "Retired keys" (3.3): the envelope verdict, chain replacement, an envelope signed again.
//! - "Envelope v1, read only" (3.7).
//! - "Account transfer v2" (3.6): both sides, stateless — the caller keeps the keys between calls.

use std::{collections::BTreeMap, ffi::c_char};

use serde::Deserialize;
use zeroize::{Zeroize, ZeroizeOnDrop, Zeroizing};

use crate::{
    Identity,
    crypto::{decode_b64, encode_b64},
    ffi::{TaoIdentityHandle, ffi_call, read_c_string, write_c_string},
    rotation::key_chain_from_json,
    transfer_v2::{self, TransferV2Join, TransferV2Offer},
};

unsafe fn read_json<T: for<'de> Deserialize<'de>>(input: *const c_char) -> Result<T, String> {
    let text = Zeroizing::new(unsafe { read_c_string(input)? });
    serde_json::from_str(&text).map_err(|error| error.to_string())
}

unsafe fn write_flag(result_out: *mut i32, value: bool) -> Result<(), String> {
    if result_out.is_null() {
        return Err("result pointer is null".to_string());
    }
    unsafe { *result_out = i32::from(value) };
    Ok(())
}

fn identity_ref<'a>(identity: *const TaoIdentityHandle) -> Result<&'a TaoIdentityHandle, String> {
    unsafe { identity.as_ref() }.ok_or_else(|| "identity handle is null".to_string())
}

fn chain_of(value: Option<&serde_json::Value>) -> Result<Vec<crate::rotation::KeyRotation>, String> {
    key_chain_from_json(value).ok_or_else(|| "the key chain is malformed".to_string())
}

// ---- docs/protocol.md "Account Transfer QR" ----

#[derive(Deserialize)]
struct TransferLinkInput {
    device_id: String,
    label: String,
    server_url: String,
    #[serde(default)]
    key_chain: Option<serde_json::Value>,
    /// Unix seconds, the corrected clock; 0 or absent: now.
    #[serde(default)]
    created_at: u64,
}

/// `{"device_id", "label", "server_url", "key_chain", "created_at"?}` → the `taos://transfer-account`
/// link of this account: the keys a transfer carries (never a device or request key) and, for a
/// reissued account, its chain, which must hold for its keys.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_identity_transfer_link_json(
    identity: *const TaoIdentityHandle,
    input_json: *const c_char,
    output: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let identity = identity_ref(identity)?;
        let input: TransferLinkInput = unsafe { read_json(input_json)? };
        let chain = chain_of(input.key_chain.as_ref())?;
        let link = if input.created_at == 0 {
            identity.identity.transfer_link(&input.device_id, &input.label, &input.server_url, &chain)
        } else {
            identity
                .identity
                .transfer_link_at(&input.device_id, &input.label, &input.server_url, &chain, input.created_at)
        }
        .map_err(|error| error.to_string())?;
        unsafe { write_c_string(output, link.as_str()) }
    })
}

/// `tao_transfer_payload_info_json` as of `now` (Unix seconds, the corrected clock): `{"account_id",
/// "server_url", "created_at", "device_id", "label", "signing_public_key", "key_generation"}`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_transfer_payload_info_at_json(
    payload: *const c_char,
    now: u64,
    output_json: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let payload = Zeroizing::new(unsafe { read_c_string(payload)? });
        let (_, info) = Identity::read_transfer_payload_at(&payload, now).map_err(|error| error.to_string())?;
        let output = serde_json::to_string(&info).map_err(|error| error.to_string())?;
        unsafe { write_c_string(output_json, output) }
    })
}

/// `tao_identity_import_transfer` as of `now` (Unix seconds, the corrected clock).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_identity_import_transfer_at(
    payload: *const c_char,
    now: u64,
    identity_out: *mut *mut TaoIdentityHandle,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        if identity_out.is_null() {
            return Err("identity output pointer is null".to_string());
        }
        let payload = Zeroizing::new(unsafe { read_c_string(payload)? });
        let identity = Identity::import_transfer_payload_at(&payload, now).map_err(|error| error.to_string())?;
        unsafe { *identity_out = Box::into_raw(Box::new(TaoIdentityHandle { identity })) };
        Ok(())
    })
}

// ---- docs/protocol.md "Device request keys", "Request canon v3" (3.1) ----

/// This identity with a device key and a request key (the missing ones made), as a new handle; the
/// caller stores its export and destroys the old handle.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_identity_with_request_key(
    identity: *const TaoIdentityHandle,
    identity_out: *mut *mut TaoIdentityHandle,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let identity = identity_ref(identity)?;
        if identity_out.is_null() {
            return Err("identity output pointer is null".to_string());
        }
        let updated = identity.identity.with_request_key().map_err(|error| error.to_string())?;
        unsafe { *identity_out = Box::into_raw(Box::new(TaoIdentityHandle { identity: updated })) };
        Ok(())
    })
}

/// `{"has_request_key", "request_public_key"}` (`null` without a request key).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_identity_request_key_json(
    identity: *const TaoIdentityHandle,
    output_json: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let identity = identity_ref(identity)?;
        let public_key = identity.identity.request_public_key().map_err(|error| error.to_string())?;
        let output = serde_json::json!({
            "has_request_key": identity.identity.has_request_key(),
            "request_public_key": public_key,
        });
        unsafe { write_c_string(output_json, output.to_string()) }
    })
}

/// The device certificate v2 of `device_id` at this identity's key generation, issued at `issued_at`
/// (Unix ms): the `device_key` of `PUT /v1/devices/{id}/key`, `POST /v1/devices` and the rotation.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_identity_device_key_v2_json(
    identity: *const TaoIdentityHandle,
    device_id: *const c_char,
    issued_at: i64,
    output_json: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let identity = identity_ref(identity)?;
        let device_id = unsafe { read_c_string(device_id)? };
        let key = identity
            .identity
            .device_key_certificate_v2(&device_id, issued_at)
            .map_err(|error| error.to_string())?;
        unsafe { write_c_string(output_json, serde_json::to_string(&key).map_err(|error| error.to_string())?) }
    })
}

#[derive(Deserialize)]
struct SignedRequestV3Input {
    host: String,
    signer: String,
    method: String,
    path: String,
    #[serde(default)]
    query: String,
    timestamp: i64,
    nonce: String,
    body_base64: String,
    device_id: String,
}

/// `{"host", "signer": "device" | "account", "method", "path", "query", "timestamp", "nonce",
/// "body_base64", "device_id"}` → the signed request (`{"account_id", "device_id", "timestamp",
/// "nonce", "signature"}`), sent with `x-tao-signature-version: v3`, `x-tao-signer` and `x-tao-host`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_identity_sign_request_v3_json(
    identity: *const TaoIdentityHandle,
    input_json: *const c_char,
    output_json: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let identity = identity_ref(identity)?;
        let input: SignedRequestV3Input = unsafe { read_json(input_json)? };
        let body = decode_b64(&input.body_base64).map_err(|error| error.to_string())?;
        let signed = identity
            .identity
            .sign_request_v3(
                &input.host,
                &input.signer,
                &input.method,
                &input.path,
                &input.query,
                input.timestamp,
                &input.nonce,
                &body,
                &input.device_id,
            )
            .map_err(|error| error.to_string())?;
        unsafe { write_c_string(output_json, serde_json::to_string(&signed).map_err(|error| error.to_string())?) }
    })
}

/// docs/protocol.md "Request canon v3": the origin a request to `url` signs on its `host:` line; an
/// error for a URL that is not `http(s)://host[:port]…`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_request_origin(
    url: *const c_char,
    output: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let url = unsafe { read_c_string(url)? };
        let origin = crate::identity::request_origin(&url).ok_or_else(|| "not a request URL".to_string())?;
        unsafe { write_c_string(output, origin) }
    })
}

#[derive(Deserialize)]
struct DeviceKeyV2VerifyInput {
    account_id: String,
    device_id: String,
    device_key: serde_json::Value,
    signing_public_key: String,
    key_generation: u32,
}

/// `{"account_id", "device_id", "device_key", "signing_public_key", "key_generation"}`: whether
/// `device_key` is a certificate v2 for that device under that key and generation.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_device_key_v2_verify_json(
    input_json: *const c_char,
    result_out: *mut i32,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let input: DeviceKeyV2VerifyInput = unsafe { read_json(input_json)? };
        let verified = match crate::rotation::listed_device_key(Some(&input.device_key)) {
            Some(crate::rotation::ListedDeviceKey::V2(key)) => crate::rotation::device_key_v2_problem(
                &input.account_id,
                &input.device_id,
                &key,
                &input.signing_public_key,
                input.key_generation,
            )
            .is_none(),
            _ => false,
        };
        unsafe { write_flag(result_out, verified) }
    })
}

// ---- docs/protocol.md "Signed orders" (3.2) ----

#[derive(Deserialize)]
struct WipeOrderInput {
    account_id: String,
    device_id: String,
    ordered_by: String,
    ordered_at: i64,
}

/// `{"account_id", "device_id", "ordered_by": "account" | "admin", "ordered_at"}` → the wipe order
/// signed by this account, as `{"order": …}` carries it.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_identity_wipe_order_json(
    identity: *const TaoIdentityHandle,
    input_json: *const c_char,
    output_json: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let identity = identity_ref(identity)?;
        let input: WipeOrderInput = unsafe { read_json(input_json)? };
        let mut order = crate::orders::WipeOrder {
            account_id: input.account_id,
            device_id: input.device_id,
            ordered_by: input.ordered_by,
            signer_account_id: identity.identity.account_id().map_err(|error| error.to_string())?,
            ordered_at: input.ordered_at,
            signature: String::new(),
        };
        order.signature = identity
            .identity
            .sign(crate::orders::canonical_device_wipe(&order).as_bytes())
            .map_err(|error| error.to_string())?;
        unsafe { write_c_string(output_json, serde_json::to_string(&order).map_err(|error| error.to_string())?) }
    })
}

#[derive(Deserialize)]
struct DeletionStatementInput {
    account_id: String,
    deleted_by: String,
    issued_at: i64,
}

/// `{"account_id", "deleted_by": "account" | "admin", "issued_at"}` → the deletion statement signed
/// by this account, as `{"statement": …}` carries it.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_identity_deletion_statement_json(
    identity: *const TaoIdentityHandle,
    input_json: *const c_char,
    output_json: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let identity = identity_ref(identity)?;
        let input: DeletionStatementInput = unsafe { read_json(input_json)? };
        let mut statement = crate::orders::DeletionStatement {
            account_id: input.account_id,
            deleted_by: input.deleted_by,
            signer_account_id: identity.identity.account_id().map_err(|error| error.to_string())?,
            issued_at: input.issued_at,
            signature: String::new(),
        };
        statement.signature = identity
            .identity
            .sign(crate::orders::canonical_account_delete(&statement).as_bytes())
            .map_err(|error| error.to_string())?;
        unsafe {
            write_c_string(output_json, serde_json::to_string(&statement).map_err(|error| error.to_string())?)
        }
    })
}

#[derive(Deserialize)]
struct OrderProblemInput {
    /// The order (`tao_wipe_order_problem_json`) or the statement (`tao_deletion_statement_problem_json`).
    #[serde(alias = "statement")]
    order: serde_json::Value,
    #[serde(default)]
    signer: serde_json::Value,
    holder: serde_json::Value,
}

fn write_problem(output_json: *mut *mut c_char, problem: Option<String>) -> Result<(), String> {
    unsafe { write_c_string(output_json, serde_json::json!({ "problem": problem }).to_string()) }
}

/// `{"order", "signer", "holder"}` (holder: `account_id`, `device_id`, `signing_public_key`,
/// `key_generation`, `held_chain`, `pinned_admin` or null, `admin_held_chain`) → `{"problem": null}`
/// when the wipe order lets this device erase itself, `{"problem": "<why not>"}` otherwise.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_wipe_order_problem_json(
    input_json: *const c_char,
    output_json: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let input: OrderProblemInput = unsafe { read_json(input_json)? };
        let problem = match crate::orders::holder_from_json(&input.holder) {
            None => Some("the holder is malformed".to_string()),
            Some(holder) => match serde_json::from_value::<crate::orders::WipeOrder>(input.order) {
                Err(_) => Some("the order is malformed".to_string()),
                Ok(order) => crate::orders::wipe_order_problem(&order, &input.signer, &holder).map(str::to_string),
            },
        };
        write_problem(output_json, problem)
    })
}

/// `{"statement", "signer", "holder"}` → `{"problem": null | "<why not>"}`, the same for a deletion
/// statement and leaving the account.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_deletion_statement_problem_json(
    input_json: *const c_char,
    output_json: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let input: OrderProblemInput = unsafe { read_json(input_json)? };
        let problem = match crate::orders::holder_from_json(&input.holder) {
            None => Some("the holder is malformed".to_string()),
            Some(holder) => match serde_json::from_value::<crate::orders::DeletionStatement>(input.order) {
                Err(_) => Some("the statement is malformed".to_string()),
                Ok(statement) => {
                    crate::orders::deletion_statement_problem(&statement, &input.signer, &holder).map(str::to_string)
                }
            },
        };
        write_problem(output_json, problem)
    })
}

#[derive(Deserialize)]
struct KeyRotatedInput {
    account_id: String,
    signing_public_key: String,
    key_generation: u32,
    #[serde(default)]
    held_chain: Option<serde_json::Value>,
    #[serde(default)]
    key_chain: Option<serde_json::Value>,
}

/// `{"account_id", "signing_public_key", "key_generation", "held_chain", "key_chain"}`: whether a
/// `401 key_rotated`'s `key_chain` proves a rotation past the keys this device holds.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_key_rotated_proven_json(
    input_json: *const c_char,
    result_out: *mut i32,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let input: KeyRotatedInput = unsafe { read_json(input_json)? };
        let proven = match (key_chain_from_json(input.held_chain.as_ref()), key_chain_from_json(input.key_chain.as_ref()))
        {
            (Some(held), Some(chain)) => crate::orders::key_rotated_proven(
                &input.account_id,
                &input.signing_public_key,
                input.key_generation,
                &held,
                &chain,
            ),
            _ => false,
        };
        unsafe { write_flag(result_out, proven) }
    })
}

// ---- docs/protocol.md "Retired keys" (3.3) ----

#[derive(Deserialize)]
struct ChainPairInput {
    #[serde(default)]
    held: Option<serde_json::Value>,
    #[serde(default)]
    offered: Option<serde_json::Value>,
}

/// `{"held", "offered"}` (two chains): whether `offered` is `held` with records added at the end.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_chain_extends_json(
    input_json: *const c_char,
    result_out: *mut i32,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let input: ChainPairInput = unsafe { read_json(input_json)? };
        let extends = match (key_chain_from_json(input.held.as_ref()), key_chain_from_json(input.offered.as_ref())) {
            (Some(held), Some(offered)) => crate::orders::chain_extends(&held, &offered),
            _ => false,
        };
        unsafe { write_flag(result_out, extends) }
    })
}

/// `{"held", "offered"}` (two chains of one account) → `keep`, `replace` or `conflict` (a malformed
/// chain changes nothing: `keep`).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_chain_replacement_json(
    input_json: *const c_char,
    output: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let input: ChainPairInput = unsafe { read_json(input_json)? };
        let replacement = match (key_chain_from_json(input.held.as_ref()), key_chain_from_json(input.offered.as_ref())) {
            (Some(held), Some(offered)) => crate::rotation::chain_replacement(&held, &offered),
            _ => crate::rotation::ChainReplacement::Keep,
        };
        let text = match replacement {
            crate::rotation::ChainReplacement::Keep => "keep",
            crate::rotation::ChainReplacement::Replace => "replace",
            crate::rotation::ChainReplacement::Conflict => "conflict",
        };
        unsafe { write_c_string(output, text) }
    })
}

#[derive(Deserialize)]
struct EnvelopeKeyVerdictInput {
    envelope: crate::protocol::MessageEnvelope,
    signer_account_id: String,
    signing_public_key: String,
    #[serde(default)]
    key_chain: Option<serde_json::Value>,
    #[serde(default)]
    from_history: bool,
    /// When the device learned of each record, by generation (`{"1": ms, …}`).
    #[serde(default)]
    learned_at: BTreeMap<String, i64>,
    now_ms: i64,
}

/// `{"envelope", "signer_account_id", "signing_public_key", "key_chain", "from_history", "learned_at":
/// {"<generation>": ms}, "now_ms"}` → `current`, `retired`, `retired_window_closed` or `invalid`. A
/// record without a `learned_at` mark is learned `now_ms`: the caller records it.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_envelope_key_verdict_json(
    input_json: *const c_char,
    output: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let input: EnvelopeKeyVerdictInput = unsafe { read_json(input_json)? };
        let mut learned_at = BTreeMap::new();
        for (generation, at) in input.learned_at {
            let generation: u32 = generation.parse().map_err(|_| "learned_at keys are generations".to_string())?;
            learned_at.insert(generation, at);
        }
        let verdict = match key_chain_from_json(input.key_chain.as_ref()) {
            Some(chain) => crate::rotation::envelope_key_verdict(
                &input.envelope,
                &input.signer_account_id,
                &input.signing_public_key,
                &chain,
                input.from_history,
                &learned_at,
                input.now_ms,
            ),
            None => crate::rotation::EnvelopeKeyVerdict::Invalid,
        };
        unsafe { write_c_string(output, verdict.as_str()) }
    })
}

/// How long a client takes an envelope from the inbox under a retired key after it learned of the
/// rotation, in ms (7 days).
#[unsafe(no_mangle)]
pub extern "C" fn tao_retired_key_client_window_ms() -> i64 {
    crate::rotation::RETIRED_KEY_CLIENT_WINDOW_MS
}

/// The envelope JSON this account sent, signed again with the current key: every field kept (the
/// unsigned ones the routes take too), a new `envelope_signature` over the same canon. What an outbox
/// does with an envelope a retired key signed, once the device took new keys.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_identity_resign_envelope_json(
    identity: *const TaoIdentityHandle,
    envelope_json: *const c_char,
    output_json: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let identity = identity_ref(identity)?;
        let mut value: serde_json::Value = unsafe { read_json(envelope_json)? };
        let envelope: crate::protocol::MessageEnvelope =
            serde_json::from_value(value.clone()).map_err(|error| error.to_string())?;
        if envelope.sender_account_id != identity.identity.account_id().map_err(|error| error.to_string())? {
            return Err("only this account's own envelope is signed again".to_string());
        }
        let canonical =
            crate::protocol::canonical_message(&envelope).ok_or_else(|| "the envelope has no canon".to_string())?;
        let signature = identity.identity.sign(canonical.as_bytes()).map_err(|error| error.to_string())?;
        let object = value.as_object_mut().ok_or_else(|| "the envelope is not an object".to_string())?;
        object.insert("envelope_signature".to_string(), serde_json::Value::String(signature));
        unsafe { write_c_string(output_json, value.to_string()) }
    })
}

// ---- docs/protocol.md "Envelope v1, read only" (3.7) ----

#[derive(Deserialize)]
struct EnvelopeV1Input {
    envelope: crate::protocol::MessageEnvelope,
    #[serde(default)]
    from_history: bool,
}

/// `{"envelope", "from_history"}` → `{"problem": null}` when the envelope may be read (v2, or v1
/// from history sent before 2026-11-11), `{"problem": "<why not>"}` otherwise.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_envelope_v1_problem_json(
    input_json: *const c_char,
    output_json: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let input: EnvelopeV1Input = unsafe { read_json(input_json)? };
        let problem = crate::protocol::envelope_v1_problem(&input.envelope, input.from_history).map(str::to_string);
        write_problem(output_json, problem)
    })
}

// ---- docs/protocol.md "Account transfer v2" (3.6) ----

fn key_32(value: &str) -> Result<[u8; 32], String> {
    let mut bytes = decode_b64(value).map_err(|_| "invalid transfer key".to_string())?;
    let key: Result<[u8; 32], _> = bytes.as_slice().try_into();
    bytes.zeroize();
    key.map_err(|_| "invalid transfer key".to_string())
}

fn random_32() -> Result<Zeroizing<[u8; 32]>, String> {
    crate::crypto::random_bytes::<32>()
        .map(Zeroizing::new)
        .map_err(|error| error.to_string())
}

#[derive(Deserialize, Zeroize, ZeroizeOnDrop)]
struct OfferInput {
    offer_private_key: String,
    secret: String,
    #[serde(default)]
    server: String,
    #[serde(default)]
    transfer_id: String,
    #[serde(default)]
    join_public_key: String,
    #[serde(default)]
    label: String,
    #[serde(default)]
    proof: String,
    #[serde(default)]
    transfer_link: String,
}

impl OfferInput {
    fn offer(&self) -> Result<TransferV2Offer, String> {
        Ok(TransferV2Offer::from_keys(*Zeroizing::new(key_32(&self.offer_private_key)?), *Zeroizing::new(key_32(&self.secret)?)))
    }
}

/// A's side, a fresh offer: `{"offer_private_key", "secret", "public_key"}` (base64url). The caller
/// keeps the first two for this one transfer and passes them to the other `tao_transfer_offer_*`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_transfer_offer_new_json(output_json: *mut *mut c_char, error_out: *mut *mut c_char) -> i32 {
    ffi_call(error_out, || {
        let private_key = random_32()?;
        let secret = random_32()?;
        let offer = TransferV2Offer::from_keys(*private_key, *secret);
        let output = Zeroizing::new(
            serde_json::json!({
                "offer_private_key": encode_b64(&private_key[..]),
                "secret": encode_b64(&secret[..]),
                "public_key": encode_b64(&offer.public_key()),
            })
            .to_string(),
        );
        unsafe { write_c_string(output_json, output.as_str()) }
    })
}

/// `{"offer_private_key", "secret", "server", "transfer_id"}` → the `taos://link-device` link to show.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_transfer_offer_link_json(
    input_json: *const c_char,
    output: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let input: OfferInput = unsafe { read_json(input_json)? };
        let link = Zeroizing::new(input.offer()?.link(&input.server, &input.transfer_id));
        unsafe { write_c_string(output, link.as_str()) }
    })
}

/// `{"offer_private_key", "secret", "transfer_id", "join_public_key", "label", "proof"}`: whether the
/// join the broker reports carries the secret's proof.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_transfer_offer_verify_join_json(
    input_json: *const c_char,
    result_out: *mut i32,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let input: OfferInput = unsafe { read_json(input_json)? };
        let verified = input
            .offer()?
            .verify_join(&input.transfer_id, &input.join_public_key, &input.label, &input.proof);
        unsafe { write_flag(result_out, verified) }
    })
}

/// `{"offer_private_key", "secret", "join_public_key"}` → the six-digit code A shows.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_transfer_offer_code_json(
    input_json: *const c_char,
    output: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let input: OfferInput = unsafe { read_json(input_json)? };
        let code = input.offer()?.code(&input.join_public_key).map_err(|error| error.to_string())?;
        unsafe { write_c_string(output, code) }
    })
}

/// `{"offer_private_key", "secret", "transfer_id", "join_public_key", "transfer_link"}` → `sealed` for
/// `PUT /v1/transfers/{t}/payload`: the payload of `transfer_link` (a `taos://transfer-account` link
/// or its body) sealed to the join key.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_transfer_offer_seal_json(
    input_json: *const c_char,
    output: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let input: OfferInput = unsafe { read_json(input_json)? };
        let body = input
            .transfer_link
            .strip_prefix("taos://transfer-account?")
            .map(|query| query.split('&').find_map(|part| part.strip_prefix("payload=")).unwrap_or(""))
            .unwrap_or(input.transfer_link.as_str());
        let payload = Zeroizing::new(decode_b64(body).map_err(|_| "invalid transfer payload".to_string())?);
        let sealed = input
            .offer()?
            .seal(&input.transfer_id, &input.join_public_key, &payload)
            .map_err(|error| error.to_string())?;
        unsafe { write_c_string(output, sealed) }
    })
}

#[derive(Deserialize, Zeroize, ZeroizeOnDrop)]
struct JoinInput {
    link: String,
    join_private_key: String,
    fetch_token: String,
    #[serde(default)]
    label: String,
    #[serde(default)]
    sealed: String,
}

impl JoinInput {
    fn join(&self) -> Result<TransferV2Join, String> {
        let link = transfer_v2::parse_link(&self.link).map_err(|error| error.to_string())?;
        let private_key = Zeroizing::new(key_32(&self.join_private_key)?);
        Ok(TransferV2Join::from_keys(link, *private_key, self.fetch_token.to_string()))
    }
}

/// N's side, reading a `taos://link-device` link: `{"server", "transfer_id", "join_private_key",
/// "fetch_token", "public_key", "fetch_token_hash"}` with a fresh join pair and fetch token, or an
/// error for anything that is not a valid v2 link. The caller keeps the link, the private key and
/// the token for this one transfer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_transfer_join_new_json(
    link: *const c_char,
    output_json: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let link = Zeroizing::new(unsafe { read_c_string(link)? });
        let parsed = transfer_v2::parse_link(&link).map_err(|error| error.to_string())?;
        let private_key = random_32()?;
        let token = random_32()?;
        let join = TransferV2Join::from_keys(parsed, *private_key, encode_b64(&token[..]));
        let output = Zeroizing::new(
            serde_json::json!({
                "server": join.link().server,
                "transfer_id": join.link().transfer_id,
                "join_private_key": encode_b64(&private_key[..]),
                "fetch_token": join.fetch_token(),
                "public_key": join.public_key(),
                "fetch_token_hash": join.fetch_token_hash(),
            })
            .to_string(),
        );
        unsafe { write_c_string(output_json, output.as_str()) }
    })
}

/// `{"link", "join_private_key", "fetch_token", "label"}` → the body of `POST /v1/transfers/{t}/join`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_transfer_join_body_json(
    input_json: *const c_char,
    output_json: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let input: JoinInput = unsafe { read_json(input_json)? };
        let body = input.join()?.join_body(&input.label);
        unsafe { write_c_string(output_json, body) }
    })
}

/// `{"link", "join_private_key", "fetch_token"}` → the six-digit code N shows.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_transfer_join_code_json(
    input_json: *const c_char,
    output: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let input: JoinInput = unsafe { read_json(input_json)? };
        let code = input.join()?.code().map_err(|error| error.to_string())?;
        unsafe { write_c_string(output, code) }
    })
}

/// `{"link", "join_private_key", "fetch_token", "sealed"}` → the payload `sealed` holds, as the
/// base64url body a transfer import reads; an error when it does not open or names another server.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_transfer_join_open_json(
    input_json: *const c_char,
    output: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let input: JoinInput = unsafe { read_json(input_json)? };
        let payload = input.join()?.open_payload(&input.sealed).map_err(|error| error.to_string())?;
        unsafe { write_c_string(output, payload.as_str()) }
    })
}

#[cfg(test)]
mod tests {
    use std::{
        ffi::{CStr, CString},
        ptr,
    };

    use serde_json::{Value, json};

    use super::*;
    use crate::ffi::{tao_core_string_free, tao_identity_destroy, tao_identity_generate};

    fn c(value: &str) -> CString {
        CString::new(value).unwrap()
    }

    fn take(value: *mut c_char) -> String {
        assert!(!value.is_null());
        let text = unsafe { CStr::from_ptr(value) }.to_str().unwrap().to_string();
        unsafe { tao_core_string_free(value) };
        text
    }

    fn generate() -> *mut TaoIdentityHandle {
        let mut handle = ptr::null_mut();
        let mut error = ptr::null_mut();
        assert_eq!(unsafe { tao_identity_generate(&mut handle, &mut error) }, 0);
        handle
    }

    fn string_call(
        call: unsafe extern "C" fn(*const c_char, *mut *mut c_char, *mut *mut c_char) -> i32,
        input: &Value,
    ) -> Result<String, String> {
        let input = c(&input.to_string());
        let mut output = ptr::null_mut();
        let mut error = ptr::null_mut();
        if unsafe { call(input.as_ptr(), &mut output, &mut error) } == 0 {
            Ok(take(output))
        } else {
            Err(take(error))
        }
    }

    fn flag_call(call: unsafe extern "C" fn(*const c_char, *mut i32, *mut *mut c_char) -> i32, input: &Value) -> bool {
        let input = c(&input.to_string());
        let mut result = -1;
        let mut error = ptr::null_mut();
        assert_eq!(unsafe { call(input.as_ptr(), &mut result, &mut error) }, 0);
        result == 1
    }

    fn identity_call(
        call: unsafe extern "C" fn(*const TaoIdentityHandle, *const c_char, *mut *mut c_char, *mut *mut c_char) -> i32,
        identity: *const TaoIdentityHandle,
        input: &str,
    ) -> Result<String, String> {
        let input = c(input);
        let mut output = ptr::null_mut();
        let mut error = ptr::null_mut();
        if unsafe { call(identity, input.as_ptr(), &mut output, &mut error) } == 0 {
            Ok(take(output))
        } else {
            Err(take(error))
        }
    }

    /// A request key, its certificate and a v3 request signed by each signer, through the C ABI:
    /// the certificate verifies for its own device and generation only.
    #[test]
    fn request_key_certificate_and_canon_v3() {
        let identity = generate();
        let mut with_key = ptr::null_mut();
        let mut error = ptr::null_mut();
        assert_eq!(unsafe { tao_identity_with_request_key(identity, &mut with_key, &mut error) }, 0);
        let mut output = ptr::null_mut();
        assert_eq!(unsafe { tao_identity_request_key_json(with_key, &mut output, &mut error) }, 0);
        let keys: Value = serde_json::from_str(&take(output)).unwrap();
        assert_eq!(keys["has_request_key"], json!(true));
        let request_public_key = keys["request_public_key"].as_str().unwrap().to_string();

        let device = c("dev_1");
        assert_eq!(unsafe { tao_identity_device_key_v2_json(with_key, device.as_ptr(), 1_795_000_000_000, &mut output, &mut error) }, 0);
        let certificate: Value = serde_json::from_str(&take(output)).unwrap();
        assert_eq!(certificate["request_public_key"].as_str(), Some(request_public_key.as_str()));
        let public = with_key_public(with_key);
        let verify = |device_id: &str, generation: u32| {
            flag_call(
                tao_device_key_v2_verify_json,
                &json!({"account_id": public.0, "device_id": device_id, "device_key": certificate,
                        "signing_public_key": public.1, "key_generation": generation}),
            )
        };
        assert!(verify("dev_1", 0));
        assert!(!verify("dev_2", 0));
        assert!(!verify("dev_1", 1));

        let origin = string_call_plain(tao_request_origin, "https://Example.org:443/v1/x?y=1").unwrap();
        assert_eq!(origin, "https://example.org");
        for signer in ["device", "account"] {
            let signed = identity_call(
                tao_identity_sign_request_v3_json,
                with_key,
                &json!({"host": origin, "signer": signer, "method": "GET", "path": "/v1/devices", "query": "",
                        "timestamp": 1_795_000_000, "nonce": "n", "body_base64": "", "device_id": "dev_1"})
                .to_string(),
            )
            .unwrap();
            let signed: Value = serde_json::from_str(&signed).unwrap();
            let canon = crate::protocol::canonical_request_v3(
                &origin, signer, "GET", "/v1/devices", "", 1_795_000_000, "n", b"", &public.0, "dev_1",
            );
            let key = if signer == "device" { request_public_key.clone() } else { public.1.clone() };
            let key = decode_b64(&key).unwrap();
            let signature = decode_b64(signed["signature"].as_str().unwrap()).unwrap();
            assert!(crate::crypto::verify(&key, canon.as_bytes(), &signature).is_ok());
        }
        // An identity without a request key does not sign as the device.
        assert!(
            identity_call(
                tao_identity_sign_request_v3_json,
                identity,
                &json!({"host": origin, "signer": "device", "method": "GET", "path": "/", "timestamp": 1,
                        "nonce": "n", "body_base64": "", "device_id": "dev_1"})
                .to_string(),
            )
            .is_err()
        );
        unsafe {
            tao_identity_destroy(with_key);
            tao_identity_destroy(identity);
        }
    }

    fn with_key_public(identity: *const TaoIdentityHandle) -> (String, String) {
        let handle = unsafe { identity.as_ref() }.unwrap();
        (handle.identity.account_id().unwrap(), handle.identity.signing_public_key().unwrap())
    }

    fn string_call_plain(
        call: unsafe extern "C" fn(*const c_char, *mut *mut c_char, *mut *mut c_char) -> i32,
        input: &str,
    ) -> Result<String, String> {
        let input = c(input);
        let mut output = ptr::null_mut();
        let mut error = ptr::null_mut();
        if unsafe { call(input.as_ptr(), &mut output, &mut error) } == 0 {
            Ok(take(output))
        } else {
            Err(take(error))
        }
    }

    /// A wipe order and a deletion statement this account signs pass for its own device; another
    /// device's order, a changed one and a bare holder do not.
    #[test]
    fn signed_orders_through_the_c_abi() {
        let identity = generate();
        let (account_id, signing_public_key) = with_key_public(identity);
        let order = identity_call(
            tao_identity_wipe_order_json,
            identity,
            &json!({"account_id": account_id, "device_id": "dev_1", "ordered_by": "account", "ordered_at": 1_795_000_000_000_i64})
                .to_string(),
        )
        .unwrap();
        let order: Value = serde_json::from_str(&order).unwrap();
        let holder = |device_id: &str| {
            json!({"account_id": account_id, "device_id": device_id, "signing_public_key": signing_public_key,
                   "key_generation": 0, "held_chain": [], "pinned_admin": null, "admin_held_chain": []})
        };
        let signer = json!({"account_id": account_id, "signing_public_key": signing_public_key, "key_chain": []});
        let problem = |order: &Value, device_id: &str| -> Value {
            let text = string_call(
                tao_wipe_order_problem_json,
                &json!({"order": order, "signer": signer, "holder": holder(device_id)}),
            )
            .unwrap();
            serde_json::from_str::<Value>(&text).unwrap()["problem"].clone()
        };
        assert_eq!(problem(&order, "dev_1"), Value::Null);
        assert!(problem(&order, "dev_2").is_string());
        let mut changed = order.clone();
        changed["ordered_at"] = json!(1);
        assert!(problem(&changed, "dev_1").is_string());

        let statement = identity_call(
            tao_identity_deletion_statement_json,
            identity,
            &json!({"account_id": account_id, "deleted_by": "account", "issued_at": 1_795_000_000_000_i64}).to_string(),
        )
        .unwrap();
        let statement: Value = serde_json::from_str(&statement).unwrap();
        let text = string_call(
            tao_deletion_statement_problem_json,
            &json!({"statement": statement, "signer": signer, "holder": holder("dev_1")}),
        )
        .unwrap();
        assert_eq!(serde_json::from_str::<Value>(&text).unwrap()["problem"], Value::Null);
        unsafe { tao_identity_destroy(identity) };
    }

    /// The shared retired-key vectors (`retired_keys` in `envelope_vectors.json`) through the C ABI.
    #[test]
    fn retired_key_vectors_through_the_c_abi() {
        let all: Value = serde_json::from_str(include_str!("../tests/vectors/envelope_vectors.json")).unwrap();
        let set = &all["retired_keys"];
        let mut seen = 0;
        for case in set["envelopes"].as_array().unwrap() {
            let input = json!({
                "envelope": case["envelope"],
                "signer_account_id": set["account_id"],
                "signing_public_key": set["signing_public_key"],
                "key_chain": set["key_chain"],
                "from_history": case["from_history"],
                "learned_at": case["learned_at"],
                "now_ms": case["now"],
            });
            let verdict = string_call(tao_envelope_key_verdict_json, &input).unwrap();
            assert_eq!(Some(verdict.as_str()), case["verdict"].as_str(), "{}", case["name"]);
            seen += 1;
        }
        assert!(seen > 0);
        for case in set["chain_replacement"].as_array().unwrap() {
            let input = json!({"held": case["held"], "offered": case["offered"]});
            assert_eq!(
                Some(string_call(tao_chain_replacement_json, &input).unwrap().as_str()),
                case["replacement"].as_str(),
                "{}",
                case["name"]
            );
            let extends = flag_call(tao_chain_extends_json, &input);
            if case["replacement"] == json!("replace") {
                assert!(extends, "{}", case["name"]);
            } else if case["replacement"] == json!("conflict") {
                assert!(!extends, "{}", case["name"]);
            }
        }
        assert_eq!(tao_retired_key_client_window_ms(), 7 * 24 * 60 * 60 * 1000);
    }

    /// An envelope signed again keeps every field, its unsigned ones too, and verifies under the
    /// sender's key; another account's envelope is refused.
    #[test]
    fn an_envelope_is_signed_again_with_its_unsigned_fields() {
        let sender = generate();
        let other = generate();
        let recipient = unsafe { other.as_ref() }.unwrap();
        let sender_ref = unsafe { sender.as_ref() }.unwrap();
        let envelope = sender_ref
            .identity
            .message_envelope(
                "dev_1",
                &recipient.identity.account_id().unwrap(),
                &recipient.identity.encryption_public_key().unwrap(),
                b"hello",
                None,
                None,
                None,
            )
            .unwrap();
        let mut value = serde_json::to_value(&envelope).unwrap();
        value["envelope_signature"] = json!("AAAA");
        value["file_ids"] = json!(["f1"]);
        let signed = identity_call(tao_identity_resign_envelope_json, sender, &value.to_string()).unwrap();
        let signed: Value = serde_json::from_str(&signed).unwrap();
        assert_eq!(signed["file_ids"], json!(["f1"]));
        assert_eq!(signed["message_id"], value["message_id"]);
        let wire: crate::protocol::MessageEnvelope = serde_json::from_value(signed).unwrap();
        assert!(crate::identity::verify_envelope_signature(&wire, &sender_ref.identity.signing_public_key().unwrap()));
        assert!(identity_call(tao_identity_resign_envelope_json, other, &value.to_string()).is_err());
        unsafe {
            tao_identity_destroy(sender);
            tao_identity_destroy(other);
        }
    }

    /// A v1 envelope is read from history only, and only before the flag day.
    #[test]
    fn envelope_v1_from_history_only() {
        let envelope = json!({"message_id": "m", "sender_account_id": "a", "sender_device_id": "d",
                              "recipient_account_id": "b", "sent_at": 1_700_000_000_000_i64, "nonce": "n",
                              "ciphertext": "c", "envelope_signature": "s"});
        let problem = |envelope: &Value, from_history: bool| -> Value {
            let text = string_call(tao_envelope_v1_problem_json, &json!({"envelope": envelope, "from_history": from_history})).unwrap();
            serde_json::from_str::<Value>(&text).unwrap()["problem"].clone()
        };
        assert_eq!(problem(&envelope, true), Value::Null);
        assert!(problem(&envelope, false).is_string());
        let mut late = envelope.clone();
        late["sent_at"] = json!(crate::protocol::ENVELOPE_V1_CUTOFF_MS);
        assert!(problem(&late, true).is_string());
        let mut v2 = envelope.clone();
        v2["version"] = json!("v2");
        assert_eq!(problem(&v2, false), Value::Null);
    }

    /// Both sides of a v2 transfer through the stateless C ABI: the codes match, the proof verifies,
    /// and the sealed payload opens for the joiner as the transfer link's body.
    #[test]
    fn transfer_v2_both_sides() {
        let identity = generate();
        let mut output = ptr::null_mut();
        let mut error = ptr::null_mut();
        assert_eq!(unsafe { tao_transfer_offer_new_json(&mut output, &mut error) }, 0);
        let offer: Value = serde_json::from_str(&take(output)).unwrap();
        let keys = |extra: Value| {
            let mut input = json!({"offer_private_key": offer["offer_private_key"], "secret": offer["secret"]});
            for (name, value) in extra.as_object().unwrap() {
                input[name] = value.clone();
            }
            input
        };
        let link = string_call(tao_transfer_offer_link_json, &keys(json!({"server": "https://example.org", "transfer_id": "t1"}))).unwrap();
        assert!(link.starts_with("taos://link-device?"));

        let join = string_call_plain(tao_transfer_join_new_json, &link).unwrap();
        let join: Value = serde_json::from_str(&join).unwrap();
        assert_eq!(join["server"], json!("https://example.org"));
        assert_eq!(join["transfer_id"], json!("t1"));
        let join_keys = |extra: Value| {
            let mut input = json!({"link": link, "join_private_key": join["join_private_key"], "fetch_token": join["fetch_token"]});
            for (name, value) in extra.as_object().unwrap() {
                input[name] = value.clone();
            }
            input
        };
        let body = string_call(tao_transfer_join_body_json, &join_keys(json!({"label": "PC"}))).unwrap();
        let body: Value = serde_json::from_str(&body).unwrap();
        assert_eq!(body["public_key"], join["public_key"]);
        assert_eq!(body["fetch_token_hash"], join["fetch_token_hash"]);
        let verify = |label: &str| {
            flag_call(
                tao_transfer_offer_verify_join_json,
                &keys(json!({"transfer_id": "t1", "join_public_key": body["public_key"], "label": label, "proof": body["proof"]})),
            )
        };
        assert!(verify("PC"));
        assert!(!verify("Other"));
        let offer_code = string_call(tao_transfer_offer_code_json, &keys(json!({"join_public_key": body["public_key"]}))).unwrap();
        let join_code = string_call(tao_transfer_join_code_json, &join_keys(json!({}))).unwrap();
        assert_eq!(offer_code.len(), 6);
        assert_eq!(offer_code, join_code);

        let transfer_link = identity_call(
            tao_identity_transfer_link_json,
            identity,
            &json!({"device_id": "dev_1", "label": "Mac", "server_url": "https://example.org", "key_chain": null}).to_string(),
        )
        .unwrap();
        let sealed = string_call(
            tao_transfer_offer_seal_json,
            &keys(json!({"transfer_id": "t1", "join_public_key": body["public_key"], "transfer_link": transfer_link})),
        )
        .unwrap();
        let opened = string_call(tao_transfer_join_open_json, &join_keys(json!({"sealed": sealed}))).unwrap();
        assert_eq!(format!("taos://transfer-account?payload={opened}"), transfer_link);
        let info = string_call_plain(tao_transfer_payload_info_json_now, &opened).unwrap();
        let info: Value = serde_json::from_str(&info).unwrap();
        assert_eq!(info["account_id"].as_str().unwrap(), with_key_public(identity).0);
        assert!(info["signing_public_key"].is_string());
        // The transfer payload carries no device or request key.
        let payload = String::from_utf8(decode_b64(&opened).unwrap()).unwrap();
        assert!(!payload.contains("device_private_key") && !payload.contains("request"));
        assert!(string_call_plain(tao_transfer_join_new_json, "taos://link-device?v=2").is_err());
        unsafe { tao_identity_destroy(identity) };
    }

    unsafe extern "C" fn tao_transfer_payload_info_json_now(
        payload: *const c_char,
        output: *mut *mut c_char,
        error_out: *mut *mut c_char,
    ) -> i32 {
        let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs();
        unsafe { tao_transfer_payload_info_at_json(payload, now, output, error_out) }
    }
}
