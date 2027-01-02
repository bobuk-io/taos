use std::sync::Arc;

use thiserror::Error;
use zeroize::Zeroizing;

use crate::{
    Identity, IdentityError,
    identity::{account_id_for_signing_public_key, verify_envelope_signature},
    protocol::MessageEnvelope,
};
use crate::identity::{normalize_server_origin, safety_code, verify_key_bundle_v2};
use crate::protocol::KeyBundle;

#[derive(Debug, Error, uniffi::Error)]
pub enum CoreError {
    #[error("{0}")]
    Operation(String),
}

impl From<IdentityError> for CoreError {
    fn from(error: IdentityError) -> Self {
        Self::Operation(error.to_string())
    }
}

#[derive(uniffi::Record)]
pub struct PublicIdentity {
    pub account_id: String,
    pub signing_public_key: String,
    pub encryption_public_key: String,
}

#[derive(uniffi::Record)]
pub struct SignedRequestData {
    pub account_id: String,
    pub device_id: String,
    pub timestamp: i64,
    pub nonce: String,
    pub signature: String,
}

#[derive(Clone, uniffi::Record)]
pub struct MessageEnvelopeData {
    /// docs/protocol.md "Envelope v2": `"v2"` on every envelope sent; `None` is a stored v1 one.
    pub version: Option<String>,
    pub message_id: String,
    pub sender_account_id: String,
    pub sender_device_id: String,
    pub recipient_account_id: String,
    pub sent_at: i64,
    pub nonce: String,
    pub ciphertext: String,
    pub envelope_signature: String,
    pub push_behavior: Option<String>,
    pub push_preview: Option<String>,
    /// docs/protocol.md "Envelope v2": `"we"` for a copy in We, signed on v2; `None` for a direct one.
    pub chat_id: Option<String>,
}

impl SignedRequestData {
    fn from_wire(signed: crate::SignedRequest) -> Self {
        Self {
            account_id: signed.account_id,
            device_id: signed.device_id,
            timestamp: signed.timestamp,
            nonce: signed.nonce,
            signature: signed.signature,
        }
    }
}

impl MessageEnvelopeData {
    fn from_wire(envelope: MessageEnvelope) -> Self {
        Self {
            version: envelope.version,
            message_id: envelope.message_id,
            sender_account_id: envelope.sender_account_id,
            sender_device_id: envelope.sender_device_id,
            recipient_account_id: envelope.recipient_account_id,
            sent_at: envelope.sent_at,
            nonce: envelope.nonce,
            ciphertext: envelope.ciphertext,
            envelope_signature: envelope.envelope_signature,
            push_behavior: envelope.push_behavior,
            push_preview: envelope.push_preview,
            chat_id: envelope.chat_id,
        }
    }

    /// The signed part of the envelope, as the canonical message reads it.
    fn wire(&self) -> MessageEnvelope {
        MessageEnvelope {
            version: self.version.clone(),
            message_id: self.message_id.clone(),
            sender_account_id: self.sender_account_id.clone(),
            sender_device_id: self.sender_device_id.clone(),
            recipient_account_id: self.recipient_account_id.clone(),
            sent_at: self.sent_at,
            nonce: self.nonce.clone(),
            ciphertext: self.ciphertext.clone(),
            envelope_signature: self.envelope_signature.clone(),
            push_behavior: self.push_behavior.clone(),
            push_preview: self.push_preview.clone(),
            chat_id: self.chat_id.clone(),
        }
    }
}

/// Whether `envelope` was signed by the holder of `signing_public_key` — the signer's own key,
/// checked with `account_id_for_signing_public_key_data` first (docs/client.md "Message
/// authenticity"). False for a signature that does not verify, a key or signature that does not
/// decode, or an empty signature.
#[uniffi::export]
pub fn verify_envelope_signature_data(envelope: MessageEnvelopeData, signing_public_key: String) -> bool {
    verify_envelope_signature(&envelope.wire(), &signing_public_key)
}

/// The account id a signing public key names (docs/protocol.md "Identity").
#[uniffi::export]
pub fn account_id_for_signing_public_key_data(signing_public_key: String) -> Result<String, CoreError> {
    account_id_for_signing_public_key(&signing_public_key)
        .map_err(|error| CoreError::Operation(error.to_string()))
}

/// docs/protocol.md "Key bundle v2" as the wire carries it.
#[derive(Clone, uniffi::Record)]
pub struct KeyBundleData {
    pub version: u32,
    pub issued_at: i64,
    pub signature: String,
}

impl KeyBundleData {
    fn wire(&self) -> KeyBundle {
        KeyBundle {
            version: self.version,
            issued_at: self.issued_at,
            signature: self.signature.clone(),
        }
    }

    fn from_wire(bundle: KeyBundle) -> Self {
        Self {
            version: bundle.version,
            issued_at: bundle.issued_at,
            signature: bundle.signature,
        }
    }
}

/// Whether the keys a payload carries for `account_id` are that account's own (docs/client.md "Key
/// pinning and the safety code"): the signing key must hash to the id and the bundle must verify
/// under it over both keys.
#[uniffi::export]
pub fn verify_key_bundle_v2_data(
    account_id: String,
    signing_public_key: String,
    encryption_public_key: String,
    bundle: KeyBundleData,
) -> bool {
    verify_key_bundle_v2(&account_id, &signing_public_key, &encryption_public_key, &bundle.wire())
}

/// docs/protocol.md "Safety code": the 60 digits two people compare, the same from either side.
#[uniffi::export]
pub fn safety_code_data(
    a_signing_public_key: String,
    a_encryption_public_key: String,
    b_signing_public_key: String,
    b_encryption_public_key: String,
) -> Result<String, CoreError> {
    safety_code(
        &a_signing_public_key,
        &a_encryption_public_key,
        &b_signing_public_key,
        &b_encryption_public_key,
    )
    .map_err(|error| CoreError::Operation(error.to_string()))
}

/// docs/protocol.md "The broker's public address": `value` as a server origin (`https://`, or `http://`
/// on this machine or the emulator's host), normalized, or `None`.
#[uniffi::export]
pub fn normalize_server_origin_data(value: String) -> Option<String> {
    normalize_server_origin(&value)
}

/// docs/protocol.md "Request canon v3": the origin a request to `url` signs on its `host:` line; `None`
/// for a URL that is not `http(s)://host[:port]…`.
#[uniffi::export]
pub fn request_origin_data(url: String) -> Option<String> {
    crate::identity::request_origin(&url)
}

/// docs/protocol.md "Device request keys": whether `device_key_json` is a certificate v2 for
/// `(account_id, device_id)` under `signing_public_key` at `key_generation`.
#[uniffi::export]
pub fn verify_device_key_v2_data(
    account_id: String,
    device_id: String,
    device_key_json: String,
    signing_public_key: String,
    key_generation: u32,
) -> bool {
    let Ok(value) = serde_json::from_str::<serde_json::Value>(&device_key_json) else { return false };
    match crate::rotation::listed_device_key(Some(&value)) {
        Some(crate::rotation::ListedDeviceKey::V2(key)) => crate::rotation::device_key_v2_problem(
            &account_id,
            &device_id,
            &key,
            &signing_public_key,
            key_generation,
        )
        .is_none(),
        _ => false,
    }
}

/// What a transfer payload moves, read and checked as an import checks it (docs/protocol.md "Account
/// Transfer QR"): the account and the server it lives on.
#[derive(Clone, uniffi::Record)]
pub struct TransferPayloadInfoData {
    pub account_id: String,
    pub server_url: String,
    pub created_at: u64,
    pub device_id: String,
    pub label: String,
    /// The signing key the payload brings: the same account with other keys asks first
    /// (docs/protocol.md "Account Transfer QR", "Confirmation").
    pub signing_public_key: String,
}

/// Reads a `taos://transfer-account` link or its bare payload without keeping its keys: an expired
/// one, one without `server_url` or one whose keys do not make its account — by their hash, or for a
/// reissued account by its `key_chain` — fails here, before any question is asked.
#[uniffi::export]
pub fn read_transfer_payload(payload: String) -> Result<TransferPayloadInfoData, CoreError> {
    let payload = Zeroizing::new(payload);
    let (_, info) = Identity::read_transfer_payload(&payload)?;
    Ok(TransferPayloadInfoData {
        account_id: info.account_id,
        server_url: info.server_url,
        created_at: info.created_at,
        device_id: info.device_id,
        label: info.label,
        signing_public_key: info.signing_public_key,
    })
}

/// [`read_transfer_payload`] as of `now` (Unix seconds): the device's clock corrected by the broker's
/// (docs/protocol.md "The device's clock"), for the ten minutes a transfer QR moves an account.
#[uniffi::export]
pub fn read_transfer_payload_at(payload: String, now: u64) -> Result<TransferPayloadInfoData, CoreError> {
    let payload = Zeroizing::new(payload);
    let (_, info) = Identity::read_transfer_payload_at(&payload, now)?;
    Ok(TransferPayloadInfoData {
        account_id: info.account_id,
        server_url: info.server_url,
        created_at: info.created_at,
        device_id: info.device_id,
        label: info.label,
        signing_public_key: info.signing_public_key,
    })
}

/// docs/protocol.md "Key rotation and device keys": whether `key_chain_json` (the payload's
/// `key_chain`, `""` or `null` for none) holds for `account_id` and these keys. With an empty chain
/// the signing key must hash to the id; `encryption_public_key` `None` skips that comparison.
#[uniffi::export]
pub fn verify_key_chain_data(
    account_id: String,
    key_chain_json: String,
    signing_public_key: String,
    encryption_public_key: Option<String>,
) -> bool {
    crate::rotation::key_chain_from_str(&key_chain_json).is_some_and(|chain| {
        crate::rotation::key_chain_problem(&account_id, &chain, &signing_public_key, encryption_public_key.as_deref())
            .is_none()
    })
}

/// Every signing key of a chain, oldest first, the current one last: the keys a pin follows
/// (docs/client.md "Key rotation", contacts). Empty for a malformed chain.
#[uniffi::export]
pub fn key_chain_signing_keys_data(key_chain_json: String, signing_public_key: String) -> Vec<String> {
    crate::rotation::key_chain_from_str(&key_chain_json)
        .map(|chain| {
            crate::rotation::signing_keys(&chain, &signing_public_key)
                .into_iter()
                .map(|(key, _)| key)
                .collect()
        })
        .unwrap_or_default()
}

/// docs/client.md "Message authenticity" with the signer's chain: the chain holds for the signer and
/// its current key, and the signature verifies under the current key or under a retired one when the
/// envelope was sent before that key was retired.
#[uniffi::export]
pub fn verify_envelope_for_account_data(
    envelope: MessageEnvelopeData,
    signer_account_id: String,
    signing_public_key: String,
    key_chain_json: String,
) -> bool {
    crate::rotation::key_chain_from_str(&key_chain_json).is_some_and(|chain| {
        crate::rotation::verify_envelope_for_account(&envelope.wire(), &signer_account_id, &signing_public_key, &chain)
    })
}

/// A key bundle v2 that verifies under `signing_public_key` over the two keys, without comparing the
/// key with the account id — what an account that reissued its keys needs, its chain making that
/// comparison.
#[uniffi::export]
pub fn verify_key_bundle_signature_data(
    signing_public_key: String,
    encryption_public_key: String,
    bundle: KeyBundleData,
) -> bool {
    crate::rotation::key_bundle_verifies(&signing_public_key, &encryption_public_key, &bundle.wire())
}

/// docs/protocol.md "Signed orders": whether `offered_json` is the chain `held_json` with records
/// added at the end (the rule for replacing a chain one holds). A malformed chain extends nothing.
#[uniffi::export]
pub fn chain_extends_data(held_json: String, offered_json: String) -> bool {
    match (
        crate::rotation::key_chain_from_str(&held_json),
        crate::rotation::key_chain_from_str(&offered_json),
    ) {
        (Some(held), Some(offered)) => crate::orders::chain_extends(&held, &offered),
        _ => false,
    }
}

/// docs/protocol.md "Retired keys": what a device holding `held_json` does with `offered_json`, a
/// chain that holds for the same account — `Keep`, `Replace` or `Conflict`. A malformed chain changes
/// nothing (`Keep`).
#[uniffi::export]
pub fn chain_replacement_data(held_json: String, offered_json: String) -> crate::rotation::ChainReplacement {
    match (
        crate::rotation::key_chain_from_str(&held_json),
        crate::rotation::key_chain_from_str(&offered_json),
    ) {
        (Some(held), Some(offered)) => crate::rotation::chain_replacement(&held, &offered),
        _ => crate::rotation::ChainReplacement::Keep,
    }
}

/// docs/protocol.md "Retired keys": the verdict on `envelope` under the signer's chain, given where it
/// came from (`from_history`), when the device learned of each record (`learned_at`, by generation; a
/// record without a mark is learned `now_ms` — record it) and the clock. A malformed chain is
/// `Invalid`.
#[uniffi::export]
pub fn envelope_key_verdict_data(
    envelope: MessageEnvelopeData,
    signer_account_id: String,
    signing_public_key: String,
    key_chain_json: String,
    from_history: bool,
    learned_at: std::collections::HashMap<u32, i64>,
    now_ms: i64,
) -> crate::rotation::EnvelopeKeyVerdict {
    let Some(chain) = crate::rotation::key_chain_from_str(&key_chain_json) else {
        return crate::rotation::EnvelopeKeyVerdict::Invalid;
    };
    crate::rotation::envelope_key_verdict(
        &envelope.wire(),
        &signer_account_id,
        &signing_public_key,
        &chain,
        from_history,
        &learned_at.into_iter().collect(),
        now_ms,
    )
}

/// docs/protocol.md "Retired keys": how long a client takes an envelope from the inbox under a retired
/// key after it learned of the rotation, in ms (7 days).
#[uniffi::export]
pub fn retired_key_client_window_ms() -> i64 {
    crate::rotation::RETIRED_KEY_CLIENT_WINDOW_MS
}

fn order_holder(holder_json: &str) -> Result<crate::orders::Holder, String> {
    serde_json::from_str::<serde_json::Value>(holder_json)
        .ok()
        .as_ref()
        .and_then(crate::orders::holder_from_json)
        .ok_or_else(|| "the holder is malformed".to_string())
}

/// docs/protocol.md "Signed orders": why the wipe order `order_json` with its `signer_json` does not
/// let this device erase itself, or `None` when it does. `holder_json`: `account_id`, `device_id`,
/// `signing_public_key`, `key_generation`, `held_chain`, `pinned_admin` (or null), `admin_held_chain`.
#[uniffi::export]
pub fn wipe_order_problem_data(order_json: String, signer_json: String, holder_json: String) -> Option<String> {
    let holder = match order_holder(&holder_json) {
        Ok(holder) => holder,
        Err(problem) => return Some(problem),
    };
    let Ok(order) = serde_json::from_str::<crate::orders::WipeOrder>(&order_json) else {
        return Some("the order is malformed".to_string());
    };
    let signer: serde_json::Value = serde_json::from_str(&signer_json).unwrap_or(serde_json::Value::Null);
    crate::orders::wipe_order_problem(&order, &signer, &holder).map(str::to_string)
}

/// The same for a deletion statement and leaving the account.
#[uniffi::export]
pub fn deletion_statement_problem_data(
    statement_json: String,
    signer_json: String,
    holder_json: String,
) -> Option<String> {
    let holder = match order_holder(&holder_json) {
        Ok(holder) => holder,
        Err(problem) => return Some(problem),
    };
    let Ok(statement) = serde_json::from_str::<crate::orders::DeletionStatement>(&statement_json) else {
        return Some("the statement is malformed".to_string());
    };
    let signer: serde_json::Value = serde_json::from_str(&signer_json).unwrap_or(serde_json::Value::Null);
    crate::orders::deletion_statement_problem(&statement, &signer, &holder).map(str::to_string)
}

/// docs/protocol.md "Signed orders": whether a `401 key_rotated`'s `key_chain_json` proves a rotation
/// past the keys this device holds (`held_chain_json`: its own chain up to `key_generation`, `""` when
/// unknown).
#[uniffi::export]
pub fn key_rotated_proven_data(
    account_id: String,
    signing_public_key: String,
    key_generation: u32,
    held_chain_json: String,
    key_chain_json: String,
) -> bool {
    match (
        crate::rotation::key_chain_from_str(&held_chain_json),
        crate::rotation::key_chain_from_str(&key_chain_json),
    ) {
        (Some(held), Some(chain)) => {
            crate::orders::key_rotated_proven(&account_id, &signing_public_key, key_generation, &held, &chain)
        }
        _ => false,
    }
}

fn transfer_key_chain(key_chain_json: &str) -> Result<Vec<crate::rotation::KeyRotation>, CoreError> {
    crate::rotation::key_chain_from_str(key_chain_json)
        .ok_or_else(|| CoreError::Operation("the account's key chain is malformed".to_string()))
}

/// What `TaoIdentity::rotate` makes: the identity to store once the broker took `body_json` (the body
/// of `POST /v1/accounts/me/keys/rotate`), and the devices left out.
#[derive(uniffi::Record)]
pub struct KeyRotationData {
    pub identity: Arc<TaoIdentity>,
    pub body_json: String,
    pub left_out: Vec<String>,
}

#[derive(uniffi::Object)]
pub struct TaoIdentity {
    pub(crate) identity: Identity,
}

#[uniffi::export]
impl TaoIdentity {
    /// Fresh keys for an account whose first device is this one: nothing to import. The caller
    /// registers the account and hands the export to its secure store straight away.
    #[uniffi::constructor]
    pub fn generate() -> Result<Arc<Self>, CoreError> {
        Ok(Arc::new(Self {
            identity: Identity::generate()?,
        }))
    }

    #[uniffi::constructor]
    pub fn import_transfer_qr(payload: String) -> Result<Arc<Self>, CoreError> {
        let payload = Zeroizing::new(payload);
        Ok(Arc::new(Self {
            identity: Identity::import_transfer_payload(&payload)?,
        }))
    }

    /// [`Self::import_transfer_qr`] as of `now` (Unix seconds), the corrected clock.
    #[uniffi::constructor]
    pub fn import_transfer_qr_at(payload: String, now: u64) -> Result<Arc<Self>, CoreError> {
        let payload = Zeroizing::new(payload);
        Ok(Arc::new(Self {
            identity: Identity::import_transfer_payload_at(&payload, now)?,
        }))
    }

    #[uniffi::constructor]
    pub fn import_raw_json(raw_json: String) -> Result<Arc<Self>, CoreError> {
        let raw_json = Zeroizing::new(raw_json);
        let export: crate::RawKeyExport = serde_json::from_str(&raw_json)
            .map_err(|error| CoreError::Operation(error.to_string()))?;
        Ok(Arc::new(Self {
            identity: Identity::import_raw(&export)?,
        }))
    }

    pub fn export_raw_json(&self) -> Result<String, CoreError> {
        Ok(self.identity.export_raw_json()?)
    }

    /// docs/protocol.md "Key rotation and device keys": how many times the account reissued its keys.
    pub fn key_generation(&self) -> u32 {
        self.identity.key_generation()
    }

    pub fn has_device_key(&self) -> bool {
        self.identity.has_device_key()
    }

    /// This identity with a device key (a fresh one when it had none). Store its export.
    pub fn with_device_key(&self) -> Result<Arc<TaoIdentity>, CoreError> {
        Ok(Arc::new(Self {
            identity: self.identity.with_device_key()?,
        }))
    }

    /// docs/protocol.md "Device request keys": whether this device has its Ed25519 request key.
    pub fn has_request_key(&self) -> bool {
        self.identity.has_request_key()
    }

    /// This identity with a device key and a request key (the missing ones made). Store its export.
    pub fn with_request_key(&self) -> Result<Arc<TaoIdentity>, CoreError> {
        Ok(Arc::new(Self {
            identity: self.identity.with_request_key()?,
        }))
    }

    /// The public half of the request key, base64url; `None` without one.
    pub fn request_public_key(&self) -> Result<Option<String>, CoreError> {
        Ok(self.identity.request_public_key()?)
    }

    /// The device certificate v2 JSON (docs/protocol.md "Device request keys") for this device at this
    /// identity's key generation, issued at `issued_at` (Unix ms): what `PUT /v1/devices/{id}/key` and
    /// `POST /v1/devices` carry as `device_key`.
    pub fn device_key_v2_json(&self, device_id: String, issued_at: i64) -> Result<String, CoreError> {
        serde_json::to_string(&self.identity.device_key_certificate_v2(&device_id, issued_at)?)
            .map_err(|error| CoreError::Operation(error.to_string()))
    }

    /// docs/protocol.md "Request canon v3": signed for the broker at `host` (an origin,
    /// [`request_origin_data`]) by `signer` — `"device"` (this device's request key) or `"account"`
    /// (the account's key) — over the raw `query`, at `timestamp` (Unix seconds); `nonce` `None` makes
    /// a fresh one. It goes with `x-tao-signature-version: v3`, `x-tao-signer` and `x-tao-host`.
    #[allow(clippy::too_many_arguments)]
    pub fn sign_request_v3(
        &self,
        host: String,
        signer: String,
        method: String,
        path: String,
        query: String,
        body: Vec<u8>,
        device_id: String,
        timestamp: i64,
        nonce: Option<String>,
    ) -> Result<SignedRequestData, CoreError> {
        let nonce = match nonce {
            Some(nonce) => nonce,
            None => Identity::new_request_nonce()?,
        };
        let signed = self
            .identity
            .sign_request_v3(&host, &signer, &method, &path, &query, timestamp, &nonce, &body, &device_id)?;
        Ok(SignedRequestData::from_wire(signed))
    }

    /// `{"public_key", "signature"}` JSON for `PUT /v1/devices/{device_id}/key`.
    pub fn device_key_json(&self, device_id: String) -> Result<String, CoreError> {
        serde_json::to_string(&self.identity.device_key_certificate(&device_id)?)
            .map_err(|error| CoreError::Operation(error.to_string()))
    }

    /// docs/client.md "Key rotation", reissuing: `devices_json` is the `GET /v1/devices` answer.
    /// docs/protocol.md "Signed orders": the wipe order of `device_id` of `account_id`, signed by this
    /// account (`ordered_by` `account` for its own device, `admin` when this account is the server
    /// admin signing its order), as the JSON object `{"order": …}` carries.
    pub fn wipe_order_json(
        &self,
        account_id: String,
        device_id: String,
        ordered_by: String,
        ordered_at: i64,
    ) -> Result<String, CoreError> {
        let mut order = crate::orders::WipeOrder {
            account_id,
            device_id,
            ordered_by,
            signer_account_id: self.identity.account_id()?,
            ordered_at,
            signature: String::new(),
        };
        order.signature = self.identity.sign(crate::orders::canonical_device_wipe(&order).as_bytes())?;
        serde_json::to_string(&order).map_err(|error| CoreError::Operation(error.to_string()))
    }

    /// The deletion statement of `account_id`, signed by this account (`deleted_by` `account` for
    /// itself, `admin` when this account is the server admin).
    pub fn deletion_statement_json(
        &self,
        account_id: String,
        deleted_by: String,
        issued_at: i64,
    ) -> Result<String, CoreError> {
        let mut statement = crate::orders::DeletionStatement {
            account_id,
            deleted_by,
            signer_account_id: self.identity.account_id()?,
            issued_at,
            signature: String::new(),
        };
        statement.signature = self.identity.sign(crate::orders::canonical_account_delete(&statement).as_bytes())?;
        serde_json::to_string(&statement).map_err(|error| CoreError::Operation(error.to_string()))
    }

    pub fn rotate(&self, devices_json: String, own_device_id: String) -> Result<KeyRotationData, CoreError> {
        let answer: serde_json::Value =
            serde_json::from_str(&devices_json).map_err(|error| CoreError::Operation(error.to_string()))?;
        let outcome = self.identity.rotate(&answer, &own_device_id)?;
        Ok(KeyRotationData {
            identity: Arc::new(Self {
                identity: outcome.identity,
            }),
            body_json: outcome.body.to_string(),
            left_out: outcome.left_out,
        })
    }

    /// The account's other devices a rotation now would give no package, by id (docs/client.md "Key
    /// rotation"): `devices_json` is the `GET /v1/devices` answer.
    pub fn rotation_leaves_out(&self, devices_json: String, own_device_id: String) -> Result<Vec<String>, CoreError> {
        let answer: serde_json::Value =
            serde_json::from_str(&devices_json).map_err(|error| CoreError::Operation(error.to_string()))?;
        Ok(self.identity.rotation_leaves_out(&answer, &own_device_id)?)
    }

    /// The identity a `GET /v1/devices/{device_id}/key-package` answer hands this device, checked.
    pub fn install_key_package(&self, response_json: String, device_id: String) -> Result<Arc<TaoIdentity>, CoreError> {
        let response: serde_json::Value =
            serde_json::from_str(&response_json).map_err(|error| CoreError::Operation(error.to_string()))?;
        Ok(Arc::new(Self {
            identity: self.identity.install_key_package(&response, &device_id)?,
        }))
    }

    /// The `taos://transfer-account` link that moves this account, and its server, to another device.
    /// Private keys. `key_chain_json` is the account's own chain (`""` for an account that never
    /// reissued its keys), which a reissued account's link carries (docs/protocol.md "Account Transfer QR").
    pub fn transfer_link(
        &self,
        device_id: String,
        label: String,
        server_url: String,
        key_chain_json: String,
    ) -> Result<String, CoreError> {
        let chain = transfer_key_chain(&key_chain_json)?;
        Ok(self.identity.transfer_link(&device_id, &label, &server_url, &chain)?.to_string())
    }

    /// [`Self::transfer_link`] made at `created_at` (Unix seconds), the corrected clock.
    pub fn transfer_link_at(
        &self,
        device_id: String,
        label: String,
        server_url: String,
        key_chain_json: String,
        created_at: u64,
    ) -> Result<String, CoreError> {
        let chain = transfer_key_chain(&key_chain_json)?;
        Ok(self
            .identity
            .transfer_link_at(&device_id, &label, &server_url, &chain, created_at)?
            .to_string())
    }

    /// docs/protocol.md "Reports": base64url of the 32-byte key that opens this one envelope, of its
    /// own version, checked by opening it. A v2 envelope's header is part of what it opens with, so
    /// this takes the whole envelope.
    pub fn message_key_for_envelope(&self, envelope: MessageEnvelopeData) -> Result<String, CoreError> {
        let key = self.identity.message_key_for_envelope(&envelope.wire())?;
        Ok(crate::encode_b64(&key[..]))
    }

    pub fn public_identity(&self) -> Result<PublicIdentity, CoreError> {
        Ok(PublicIdentity {
            account_id: self.identity.account_id()?,
            signing_public_key: self.identity.signing_public_key()?,
            encryption_public_key: self.identity.encryption_public_key()?,
        })
    }

    pub fn registration_json(&self, display_name: Option<String>) -> Result<String, CoreError> {
        serde_json::to_string(&self.identity.registration(display_name)?)
            .map_err(|error| CoreError::Operation(error.to_string()))
    }

    /// docs/protocol.md "Key bundle v2" over this account's keys, issued now or at `issued_at` ms.
    pub fn key_bundle(&self, issued_at: Option<i64>) -> Result<KeyBundleData, CoreError> {
        Ok(KeyBundleData::from_wire(self.identity.key_bundle(issued_at)?))
    }

    pub fn sign_request(
        &self,
        method: String,
        path: String,
        body: Vec<u8>,
        device_id: String,
    ) -> Result<SignedRequestData, CoreError> {
        let signed = self
            .identity
            .signed_request_now(&method, &path, &body, &device_id)?;
        Ok(SignedRequestData {
            account_id: signed.account_id,
            device_id: signed.device_id,
            timestamp: signed.timestamp,
            nonce: signed.nonce,
            signature: signed.signature,
        })
    }

    /// The v1 request canon signed at `timestamp` (Unix seconds, the corrected clock) with a fresh
    /// nonce (docs/protocol.md "The device's clock").
    pub fn sign_request_at(
        &self,
        method: String,
        path: String,
        body: Vec<u8>,
        device_id: String,
        timestamp: i64,
    ) -> Result<SignedRequestData, CoreError> {
        let nonce = Identity::new_request_nonce()?;
        let signed = self
            .identity
            .sign_request(&method, &path, timestamp, &nonce, &body, &device_id)?;
        Ok(SignedRequestData::from_wire(signed))
    }

    /// docs/protocol.md "Request canon v2": signed over `query` — the raw query string as it is sent,
    /// without the `?`, empty when there is none — at `timestamp`; `nonce` `None` makes a fresh one.
    /// It goes with `x-tao-signature-version: v2`.
    #[allow(clippy::too_many_arguments)]
    pub fn sign_request_v2(
        &self,
        method: String,
        path: String,
        query: String,
        body: Vec<u8>,
        device_id: String,
        timestamp: i64,
        nonce: Option<String>,
    ) -> Result<SignedRequestData, CoreError> {
        let nonce = match nonce {
            Some(nonce) => nonce,
            None => Identity::new_request_nonce()?,
        };
        let signed = self
            .identity
            .sign_request_v2(&method, &path, &query, timestamp, &nonce, &body, &device_id)?;
        Ok(SignedRequestData::from_wire(signed))
    }

    /// [`Self::create_message_envelope`] with `sent_at` (Unix ms) given: the corrected clock.
    #[allow(clippy::too_many_arguments)]
    pub fn create_message_envelope_at(
        &self,
        sender_device_id: String,
        recipient_account_id: String,
        recipient_encryption_public_key: String,
        plaintext: String,
        push_behavior: Option<String>,
        chat_id: Option<String>,
        sent_at: i64,
    ) -> Result<MessageEnvelopeData, CoreError> {
        let plaintext = Zeroizing::new(plaintext);
        let envelope = self.identity.message_envelope_at(
            &sender_device_id,
            &recipient_account_id,
            &recipient_encryption_public_key,
            plaintext.as_bytes(),
            push_behavior,
            None,
            chat_id,
            sent_at,
        )?;
        Ok(MessageEnvelopeData::from_wire(envelope))
    }

    /// docs/protocol.md "Retired keys": `envelope`, sent by this account, signed again with the current
    /// key — the same envelope (id, header, ciphertext), a new `envelope_signature` over the same canon.
    /// What an outbox does with an envelope a retired key signed, once the device took new keys.
    pub fn resign_envelope(&self, envelope: MessageEnvelopeData) -> Result<MessageEnvelopeData, CoreError> {
        let mut wire = envelope.wire();
        if wire.sender_account_id != self.identity.account_id()? {
            return Err(CoreError::Operation("only this account's own envelope is signed again".to_string()));
        }
        let canonical = crate::protocol::canonical_message(&wire)
            .ok_or_else(|| CoreError::Operation("the envelope has no canon".to_string()))?;
        wire.envelope_signature = self.identity.sign(canonical.as_bytes())?;
        Ok(MessageEnvelopeData::from_wire(wire))
    }

    pub fn create_message_envelope(
        &self,
        sender_device_id: String,
        recipient_account_id: String,
        recipient_encryption_public_key: String,
        plaintext: String,
        push_behavior: Option<String>,
        chat_id: Option<String>,
    ) -> Result<MessageEnvelopeData, CoreError> {
        let plaintext = Zeroizing::new(plaintext);
        let envelope = self.identity.message_envelope(
            &sender_device_id,
            &recipient_account_id,
            &recipient_encryption_public_key,
            plaintext.as_bytes(),
            push_behavior,
            None,
            chat_id,
        )?;
        Ok(MessageEnvelopeData {
            version: envelope.version,
            message_id: envelope.message_id,
            sender_account_id: envelope.sender_account_id,
            sender_device_id: envelope.sender_device_id,
            recipient_account_id: envelope.recipient_account_id,
            sent_at: envelope.sent_at,
            nonce: envelope.nonce,
            ciphertext: envelope.ciphertext,
            envelope_signature: envelope.envelope_signature,
            push_behavior: envelope.push_behavior,
            push_preview: envelope.push_preview,
            chat_id: envelope.chat_id,
        })
    }

    /// The plaintext of `envelope` (docs/protocol.md "Envelope v2"): a v2 envelope opened with its
    /// header as AAD and its padding removed, a stored v1 one (no `version`) the old way. Check its
    /// signature first.
    pub fn decrypt_envelope(&self, envelope: MessageEnvelopeData) -> Result<String, CoreError> {
        String::from_utf8(self.identity.decrypt_envelope(&envelope.wire())?)
            .map_err(|error| CoreError::Operation(error.to_string()))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// docs/protocol.md "Retired keys": an envelope signed again keeps everything but its signature,
    /// which verifies under the signer's key; another account's envelope is not signed.
    #[test]
    fn an_envelope_signed_again_is_the_same_envelope() {
        let sender = TaoIdentity::generate().unwrap();
        let other = TaoIdentity::generate().unwrap();
        let recipient = other.public_identity().unwrap();
        let envelope = sender
            .create_message_envelope_at(
                "phone".into(), recipient.account_id.clone(), recipient.encryption_public_key.clone(), "hi".into(), None, None,
                1_795_000_000_000,
            )
            .unwrap();
        let mut tampered = envelope.clone();
        tampered.envelope_signature = other.create_message_envelope_at(
            "x".into(), recipient.account_id.clone(), recipient.encryption_public_key.clone(), "x".into(), None, None, 1,
        ).unwrap().envelope_signature;
        let again = sender.resign_envelope(tampered).unwrap();
        assert_eq!(again.message_id, envelope.message_id);
        assert_eq!(again.ciphertext, envelope.ciphertext);
        assert_eq!(again.sent_at, envelope.sent_at);
        let key = sender.public_identity().unwrap().signing_public_key;
        assert!(verify_envelope_signature_data(again, key));
        let theirs = other
            .create_message_envelope_at("x".into(), recipient.account_id.clone(), recipient.encryption_public_key, "x".into(), None, None, 1)
            .unwrap();
        assert!(sender.resign_envelope(theirs).is_err());
    }

    /// docs/protocol.md "Signed orders": an order and a statement this identity signs pass the checks
    /// of a device of the same account, and fail on another device or with a byte changed.
    #[test]
    fn signed_orders_round_trip() {
        let identity = TaoIdentity::generate().unwrap();
        let public = identity.public_identity().unwrap();
        let account = public.account_id.clone();
        let holder = serde_json::json!({
            "account_id": account, "device_id": "phone", "signing_public_key": public.signing_public_key,
            "key_generation": 0, "held_chain": [], "pinned_admin": null, "admin_held_chain": [],
        })
        .to_string();
        let signer = serde_json::json!({
            "account_id": account, "signing_public_key": public.signing_public_key, "key_chain": [],
        })
        .to_string();
        let order = identity.wipe_order_json(account.clone(), "phone".into(), "account".into(), 1_795_000_000_000).unwrap();
        assert_eq!(wipe_order_problem_data(order.clone(), signer.clone(), holder.clone()), None);
        let other = identity.wipe_order_json(account.clone(), "mac".into(), "account".into(), 1_795_000_000_000).unwrap();
        assert!(wipe_order_problem_data(other, signer.clone(), holder.clone()).is_some());
        let forged = order.replace("1795000000000", "1795000000001");
        assert!(wipe_order_problem_data(forged, signer.clone(), holder.clone()).is_some());
        let statement = identity.deletion_statement_json(account, "account".into(), 1_795_000_000_000).unwrap();
        assert_eq!(deletion_statement_problem_data(statement, signer.clone(), holder.clone()), None);
        assert!(deletion_statement_problem_data("{}".into(), signer, holder).is_some());
    }

    /// `Bot/tests/envelope_vectors.json`, the key bundles and safety codes: the good bundle verifies,
    /// the forged ones do not, the 60 digits agree with the Python library from either side, and a
    /// registration made here carries a bundle that verifies (docs/protocol.md "Key bundle v2").
    #[test]
    fn python_key_bundle_and_safety_code_vectors_agree() {
        let vectors: serde_json::Value =
            serde_json::from_str(include_str!("../tests/vectors/envelope_vectors.json"))
                .expect("vectors parse");
        let bundle = |value: &serde_json::Value| KeyBundleData {
            version: u32::try_from(value["key_bundle"]["version"].as_i64().unwrap()).unwrap(),
            issued_at: value["key_bundle"]["issued_at"].as_i64().unwrap(),
            signature: value["key_bundle"]["signature"].as_str().unwrap().to_string(),
        };
        let text = |value: &serde_json::Value, key: &str| value[key].as_str().unwrap().to_string();
        let good = &vectors["key_bundle_v2"]["valid"][0];
        assert_eq!(
            crate::canonical_key_bundle_v2(
                good["signing_public_key"].as_str().unwrap(),
                good["encryption_public_key"].as_str().unwrap(),
                good["key_bundle"]["issued_at"].as_i64().unwrap(),
            ),
            vectors["key_bundle_v2"]["canonical_of_good"].as_str().unwrap()
        );
        assert!(verify_key_bundle_v2_data(
            text(good, "account_id"),
            text(good, "signing_public_key"),
            text(good, "encryption_public_key"),
            bundle(good),
        ));
        for forged in vectors["key_bundle_v2"]["invalid"].as_array().unwrap() {
            assert!(
                !verify_key_bundle_v2_data(
                    text(forged, "account_id"),
                    text(forged, "signing_public_key"),
                    text(forged, "encryption_public_key"),
                    bundle(forged),
                ),
                "{} must not verify",
                forged["why"]
            );
        }
        for pair in vectors["safety_code"]["pairs"].as_array().unwrap() {
            let (a, b) = (&vectors[pair["a"].as_str().unwrap()], &vectors[pair["b"].as_str().unwrap()]);
            let code = safety_code_data(
                text(a, "signing_public_key"),
                text(a, "encryption_public_key"),
                text(b, "signing_public_key"),
                text(b, "encryption_public_key"),
            )
            .unwrap();
            assert_eq!(code, pair["code"].as_str().unwrap());
            assert_eq!(
                code,
                safety_code_data(
                    text(b, "signing_public_key"),
                    text(b, "encryption_public_key"),
                    text(a, "signing_public_key"),
                    text(a, "encryption_public_key"),
                )
                .unwrap()
            );
        }
        assert!(safety_code_data("x".into(), "y".into(), "z".into(), "w".into()).is_err());

        let me = TaoIdentity::generate().unwrap();
        let public = me.public_identity().unwrap();
        let registration: serde_json::Value =
            serde_json::from_str(&me.registration_json(None).unwrap()).unwrap();
        let own = KeyBundleData {
            version: 2,
            issued_at: registration["key_bundle"]["issued_at"].as_i64().unwrap(),
            signature: registration["key_bundle"]["signature"].as_str().unwrap().to_string(),
        };
        assert!(own.issued_at > 1_700_000_000_000);
        assert!(verify_key_bundle_v2_data(
            public.account_id.clone(),
            public.signing_public_key.clone(),
            public.encryption_public_key.clone(),
            own,
        ));
        let dated = me.key_bundle(Some(1_790_000_000_000)).unwrap();
        assert_eq!(dated.issued_at, 1_790_000_000_000);
        assert!(verify_key_bundle_v2_data(
            public.account_id,
            public.signing_public_key,
            public.encryption_public_key,
            dated,
        ));
    }

    /// The envelopes `Bot/tests/envelope_vectors.json` holds, signed by the Python library: what
    /// every client must accept, and what it must refuse (docs/client.md "Message authenticity").
    #[test]
    fn python_envelope_vectors_verify_here_and_the_forged_ones_do_not() {
        let vectors: serde_json::Value =
            serde_json::from_str(include_str!("../tests/vectors/envelope_vectors.json"))
                .expect("vectors parse");
        let data = |value: &serde_json::Value| MessageEnvelopeData {
            version: value["version"].as_str().map(str::to_string),
            message_id: value["message_id"].as_str().unwrap().to_string(),
            sender_account_id: value["sender_account_id"].as_str().unwrap().to_string(),
            sender_device_id: value["sender_device_id"].as_str().unwrap().to_string(),
            recipient_account_id: value["recipient_account_id"].as_str().unwrap().to_string(),
            sent_at: value["sent_at"].as_i64().unwrap(),
            nonce: value["nonce"].as_str().unwrap().to_string(),
            ciphertext: value["ciphertext"].as_str().unwrap().to_string(),
            envelope_signature: value["envelope_signature"].as_str().unwrap().to_string(),
            push_behavior: value["push_behavior"].as_str().map(str::to_string),
            push_preview: value["push_preview"].as_str().map(str::to_string),
            chat_id: value["chat_id"].as_str().map(str::to_string),
        };
        let alice = vectors["alice"]["signing_public_key"].as_str().unwrap().to_string();
        let mallory = vectors["mallory"]["signing_public_key"].as_str().unwrap().to_string();
        assert_eq!(
            account_id_for_signing_public_key_data(alice.clone()).unwrap(),
            vectors["alice"]["account_id"].as_str().unwrap()
        );
        assert_eq!(
            account_id_for_signing_public_key_data(mallory.clone()).unwrap(),
            vectors["mallory"]["account_id"].as_str().unwrap()
        );
        assert!(account_id_for_signing_public_key_data("not base64!".to_string()).is_err());
        assert!(account_id_for_signing_public_key_data(crate::encode_b64(&[1; 31])).is_err());

        let good = data(&vectors["valid"][0]);
        assert_eq!(
            crate::canonical_message(&good.wire()).unwrap(),
            vectors["canonical_of_good"].as_str().unwrap()
        );
        for valid in vectors["valid"].as_array().unwrap() {
            let envelope = data(valid);
            assert!(
                verify_envelope_signature_data(envelope.clone(), alice.clone()),
                "{} must verify under Alice's key",
                valid["message_id"]
            );
            assert!(
                !verify_envelope_signature_data(envelope, mallory.clone()),
                "{} must not verify under Mallory's key",
                valid["message_id"]
            );
        }
        for invalid in vectors["invalid"].as_array().unwrap() {
            assert!(
                !verify_envelope_signature_data(data(&invalid["envelope"]), alice.clone()),
                "{} must not verify",
                invalid["why"]
            );
        }
        // A key or a signature that is not base64 is a refusal, not a panic.
        assert!(!verify_envelope_signature_data(good.clone(), "not base64!".to_string()));
        let mut broken = good;
        broken.envelope_signature = "???".to_string();
        assert!(!verify_envelope_signature_data(broken, alice));
    }

    /// `Bot/tests/envelope_vectors.json` "request_v2" (docs/protocol.md "Request canon v2"): each valid
    /// request reproduces its canon, verifies under alice's key and signs the same here; each invalid one,
    /// checked as it reached the broker — the v2 canon over its `query` with the header, else the v1
    /// canon — does not verify.
    #[test]
    fn request_v2_vectors_verify_here_and_the_tampered_ones_do_not() {
        let vectors: serde_json::Value =
            serde_json::from_str(include_str!("../tests/vectors/envelope_vectors.json"))
                .expect("vectors parse");
        let set = &vectors["request_v2"];
        let account = set["account_id"].as_str().unwrap();
        let device = set["device_id"].as_str().unwrap();
        let key = crate::decode_b64(vectors["alice"]["signing_public_key"].as_str().unwrap()).unwrap();
        // key_bundle_v2.derivation: alice's seeds are bytes((1 + i) % 256) and bytes((101 + i) % 256).
        let seed: Vec<u8> = (0..32u16).map(|i| ((1 + i) % 256) as u8).collect();
        let secret: Vec<u8> = (0..32u16).map(|i| ((101 + i) % 256) as u8).collect();
        let raw = crate::RawKeyExport::keys(crate::encode_b64(&seed), crate::encode_b64(&secret));
        let alice = TaoIdentity::import_raw_json(serde_json::to_string(&raw).unwrap()).unwrap();
        assert_eq!(alice.public_identity().unwrap().account_id, account);
        let text = |case: &serde_json::Value, name: &str| case[name].as_str().unwrap().to_string();
        let verifies = |canon: &str, signature: &str| {
            crate::crypto::verify(&key, canon.as_bytes(), &crate::decode_b64(signature).unwrap()).is_ok()
        };
        let valid = set["valid"].as_array().unwrap();
        assert_eq!(valid.len(), 5);
        for case in valid {
            assert_eq!(case["signature_version"], "v2");
            let canon = crate::canonical_request_v2(
                case["method"].as_str().unwrap(),
                case["path"].as_str().unwrap(),
                case["query"].as_str().unwrap(),
                case["timestamp"].as_i64().unwrap(),
                case["nonce"].as_str().unwrap(),
                case["body"].as_str().unwrap().as_bytes(),
                account,
                device,
            );
            assert_eq!(canon, text(case, "canonical"), "{}", case["name"]);
            assert!(verifies(&canon, case["signature"].as_str().unwrap()), "{}", case["name"]);
            // The URL as sent splits into the path and the raw query that were signed.
            let url = text(case, "url");
            let (path, query) = url.split_once('?').unwrap_or((url.as_str(), ""));
            assert_eq!((path, query), (case["path"].as_str().unwrap(), case["query"].as_str().unwrap()));
            let signed = alice
                .sign_request_v2(
                    text(case, "method"),
                    text(case, "path"),
                    text(case, "query"),
                    case["body"].as_str().unwrap().as_bytes().to_vec(),
                    device.to_string(),
                    case["timestamp"].as_i64().unwrap(),
                    Some(text(case, "nonce")),
                )
                .unwrap();
            assert_eq!(signed.signature, text(case, "signature"), "{}", case["name"]);
            assert_eq!(signed.account_id, account);
            // A v2 signature never passes as v1.
            let v1 = crate::canonical_request(
                case["method"].as_str().unwrap(),
                case["path"].as_str().unwrap(),
                case["timestamp"].as_i64().unwrap(),
                case["nonce"].as_str().unwrap(),
                case["body"].as_str().unwrap().as_bytes(),
                account,
                device,
            );
            assert!(!verifies(&v1, case["signature"].as_str().unwrap()));
        }
        let invalid = set["invalid"].as_array().unwrap();
        assert_eq!(invalid.len(), 4);
        for case in invalid {
            let (method, path, timestamp, nonce, body) = (
                case["method"].as_str().unwrap(),
                case["path"].as_str().unwrap(),
                case["timestamp"].as_i64().unwrap(),
                case["nonce"].as_str().unwrap(),
                case["body"].as_str().unwrap().as_bytes(),
            );
            let canon = if case["signature_version"] == "v2" {
                crate::canonical_request_v2(method, path, case["query"].as_str().unwrap(), timestamp, nonce, body, account, device)
            } else {
                crate::canonical_request(method, path, timestamp, nonce, body, account, device)
            };
            // What alice did sign holds; the request as it arrived does not.
            assert!(verifies(case["signed_canonical"].as_str().unwrap(), case["signature"].as_str().unwrap()), "{}", case["name"]);
            assert!(!verifies(&canon, case["signature"].as_str().unwrap()), "{} must not verify", case["name"]);
        }
        // A fresh nonce each time, and the v1 canon at a given time.
        let first = alice
            .sign_request_v2("GET".into(), "/v1/roster".into(), "".into(), Vec::new(), device.into(), 1_790_000_000, None)
            .unwrap();
        let second = alice
            .sign_request_v2("GET".into(), "/v1/roster".into(), "".into(), Vec::new(), device.into(), 1_790_000_000, None)
            .unwrap();
        assert_ne!(first.nonce, second.nonce);
        let v1 = alice
            .sign_request_at("GET".into(), "/v1/roster".into(), Vec::new(), device.into(), 1_790_000_123)
            .unwrap();
        assert_eq!(v1.timestamp, 1_790_000_123);
        assert!(verifies(
            &crate::canonical_request("GET", "/v1/roster", 1_790_000_123, &v1.nonce, &[], account, device),
            &v1.signature
        ));
    }

    /// `Bot/tests/envelope_vectors.json` "request_v3" (docs/protocol.md "Request canon v3"): each valid
    /// request reproduces its canon and signature here, by alice-phone's request key or alice's account
    /// key as its signer says; each forgery, rebuilt from what reached the broker, does not verify
    /// under the key its signer names.
    #[test]
    fn request_v3_vectors_verify_here_and_the_forged_ones_do_not() {
        let vectors: serde_json::Value =
            serde_json::from_str(include_str!("../tests/vectors/envelope_vectors.json")).expect("vectors parse");
        let set = &vectors["request_v3"];
        let account = set["account_id"].as_str().unwrap();
        let seed = |start: u16| -> String { crate::encode_b64(&(0..32u16).map(|i| ((start + i) % 256) as u8).collect::<Vec<u8>>()) };
        let mut raw = crate::RawKeyExport::keys(seed(1), seed(101));
        // device_key_v2.derivation: alice-phone's request key is the ed25519 seed s=80, its package key x25519 s=60.
        raw.request_private_key = Some(seed(80));
        raw.device_private_key = Some(seed(60));
        let alice = TaoIdentity::import_raw_json(serde_json::to_string(&raw).unwrap()).unwrap();
        assert_eq!(alice.public_identity().unwrap().account_id, account);
        assert_eq!(alice.request_public_key().unwrap().as_deref(), set["device_request_public_key"].as_str());
        let key_of = |signer: &str| {
            crate::decode_b64(if signer == "device" {
                set["device_request_public_key"].as_str().unwrap()
            } else {
                set["account_signing_public_key"].as_str().unwrap()
            })
            .unwrap()
        };
        let text = |case: &serde_json::Value, name: &str| case[name].as_str().unwrap().to_string();
        let canon = |case: &serde_json::Value| {
            crate::canonical_request_v3(
                case["host"].as_str().unwrap(),
                case["signer"].as_str().unwrap(),
                case["method"].as_str().unwrap(),
                case["path"].as_str().unwrap(),
                case["query"].as_str().unwrap(),
                case["timestamp"].as_i64().unwrap(),
                case["nonce"].as_str().unwrap(),
                case["body"].as_str().unwrap().as_bytes(),
                account,
                case["device_id"].as_str().unwrap(),
            )
        };
        let valid = set["valid"].as_array().unwrap();
        assert_eq!(valid.len(), 5);
        for case in valid {
            assert_eq!(canon(case), text(case, "canonical"), "{}", case["name"]);
            let url = text(case, "url");
            assert_eq!(crate::request_origin(&format!("{}{url}", text(case, "host"))).as_deref(), case["host"].as_str());
            let signed = alice
                .sign_request_v3(
                    text(case, "host"),
                    text(case, "signer"),
                    text(case, "method"),
                    text(case, "path"),
                    text(case, "query"),
                    case["body"].as_str().unwrap().as_bytes().to_vec(),
                    text(case, "device_id"),
                    case["timestamp"].as_i64().unwrap(),
                    Some(text(case, "nonce")),
                )
                .unwrap();
            assert_eq!(signed.signature, text(case, "signature"), "{}", case["name"]);
            let signer = case["signer"].as_str().unwrap();
            assert!(crate::crypto::verify(&key_of(signer), canon(case).as_bytes(), &crate::decode_b64(&signed.signature).unwrap()).is_ok());
        }
        let invalid = set["invalid"].as_array().unwrap();
        assert_eq!(invalid.len(), 5);
        for case in invalid {
            let arrived = canon(case);
            let signature = crate::decode_b64(case["signature"].as_str().unwrap()).unwrap();
            assert!(
                crate::crypto::verify(&key_of(case["signer"].as_str().unwrap()), arrived.as_bytes(), &signature).is_err(),
                "{}",
                case["name"]
            );
        }
        // The certificate this identity makes checks as the vectors' do.
        let cert = alice.device_key_v2_json("alice-phone".to_string(), 1_795_000_000_000).unwrap();
        assert!(verify_device_key_v2_data(
            account.to_string(),
            "alice-phone".to_string(),
            cert.clone(),
            set["account_signing_public_key"].as_str().unwrap().to_string(),
            0
        ));
        assert_eq!(
            serde_json::from_str::<serde_json::Value>(&cert).unwrap(),
            vectors["device_key_v2"]["valid"][1]["device_key"],
            "byte for byte the vectors' alice-phone certificate"
        );
        assert!(!verify_device_key_v2_data(account.to_string(), "alice-mac".to_string(), cert, set["account_signing_public_key"].as_str().unwrap().to_string(), 0));
    }

    /// The device's clock corrected by the broker's (docs/protocol.md "The device's clock"): an
    /// envelope's `sent_at` and a transfer link's `created_at` are the ones given, and the transfer's
    /// ten minutes are checked against the `now` given.
    #[test]
    fn corrected_clock_dates_envelopes_and_transfers() {
        let me = TaoIdentity::generate().unwrap();
        let public = me.public_identity().unwrap();
        let envelope = me
            .create_message_envelope_at(
                "pixel".into(),
                public.account_id.clone(),
                public.encryption_public_key.clone(),
                "hello".into(),
                None,
                None,
                1_790_000_000_000,
            )
            .unwrap();
        assert_eq!(envelope.sent_at, 1_790_000_000_000);
        assert!(verify_envelope_signature_data(envelope.clone(), public.signing_public_key.clone()));
        assert_eq!(me.decrypt_envelope(envelope).unwrap(), "hello");

        let made = 1_790_000_000u64;
        let link = me
            .transfer_link_at("pixel".into(), "Pixel".into(), "https://chat.example.org".into(), String::new(), made)
            .unwrap();
        assert_eq!(read_transfer_payload_at(link.clone(), made + 60).unwrap().created_at, made);
        assert!(read_transfer_payload_at(link.clone(), made + 10 * 60 + 121).is_err());
        // The device's own clock is months past `made`: only the corrected one reads it.
        assert!(read_transfer_payload(link.clone()).is_err());
        assert!(TaoIdentity::import_transfer_qr_at(link.clone(), made + 60).is_ok());
        assert!(TaoIdentity::import_transfer_qr_at(link, made + 3600).is_err());
    }

    /// `Bot/tests/envelope_vectors.json` "transfer_payload": the good payload moves the account and its
    /// server, and each refused one — no `server_url`, one with a path, `http://` off this machine — says
    /// it is from an older TaoS (docs/protocol.md "Account Transfer QR").
    #[test]
    fn transfer_payload_requires_server_url() {
        let vectors: serde_json::Value =
            serde_json::from_str(include_str!("../tests/vectors/envelope_vectors.json"))
                .expect("vectors parse");
        let vector = &vectors["transfer_payload"];
        let check_at = vector["check_at"].as_u64().unwrap();
        for valid in vector["valid"].as_array().unwrap() {
            for form in ["payload", "url"] {
                let (identity, info) =
                    Identity::read_transfer_payload_at(valid[form].as_str().unwrap(), check_at)
                        .expect("the good payload reads");
                assert_eq!(info.server_url, valid["server_url"].as_str().unwrap());
                assert_eq!(info.account_id, valid["account_id"].as_str().unwrap());
                assert_eq!(info.device_id, valid["device_id"].as_str().unwrap());
                assert_eq!(info.label, valid["label"].as_str().unwrap());
                assert_eq!(info.created_at, valid["created_at"].as_u64().unwrap());
                assert_eq!(identity.account_id().unwrap(), info.account_id);
            }
        }
        for invalid in vector["invalid"].as_array().unwrap() {
            assert_eq!(invalid["error"], "no_server_url");
            let result = Identity::read_transfer_payload_at(invalid["payload"].as_str().unwrap(), check_at);
            assert!(
                matches!(result, Err(IdentityError::TransferNoServer)),
                "{} must be refused as from an older TaoS",
                invalid["why"]
            );
            assert!(CoreError::from(IdentityError::TransferNoServer)
                .to_string()
                .starts_with("this transfer QR has no server address"));
        }

        // What this device writes reads back with the same server, normalized.
        let me = TaoIdentity::generate().unwrap();
        let link = me
            .transfer_link("pixel".into(), "Pixel".into(), "HTTPS://Chat.Example.org:443/".into(), String::new())
            .unwrap();
        let info = read_transfer_payload(link.clone()).unwrap();
        assert_eq!(info.server_url, "https://chat.example.org");
        assert_eq!(info.account_id, me.public_identity().unwrap().account_id);
        assert!(TaoIdentity::import_transfer_qr(link).is_ok());
        assert!(me.transfer_link("pixel".into(), "Pixel".into(), "".into(), String::new()).is_err());
        assert!(me
            .transfer_link("pixel".into(), "Pixel".into(), "http://chat.example.org".into(), String::new())
            .is_err());
    }

    #[test]
    fn server_origins_normalize_as_the_broker_does() {
        let ok = [
            ("https://chat.example.org", "https://chat.example.org"),
            ("https://Chat.Example.ORG/", "https://chat.example.org"),
            ("HTTPS://chat.example.org:443", "https://chat.example.org"),
            ("https://chat.example.org:8443", "https://chat.example.org:8443"),
            ("  https://chat.example.org  ", "https://chat.example.org"),
            ("http://localhost:8000", "http://localhost:8000"),
            ("http://127.0.0.1", "http://127.0.0.1"),
            ("http://[::1]:8000/", "http://[::1]:8000"),
            ("http://10.0.2.2:8000", "http://10.0.2.2:8000"),
            ("http://localhost:80", "http://localhost"),
            ("https://[2001:DB8::1]", "https://[2001:db8::1]"),
        ];
        for (input, expected) in ok {
            assert_eq!(normalize_server_origin_data(input.into()).as_deref(), Some(expected), "{input}");
        }
        for bad in [
            "",
            "chat.example.org",
            "ftp://chat.example.org",
            "http://chat.example.org",
            "http://10.0.2.3",
            "https://chat.example.org/taos",
            "https://chat.example.org?x=1",
            "https://chat.example.org#x",
            "https://user@chat.example.org",
            "https://chat.example.org:0",
            "https://chat.example.org:99999",
            "https://chat.example.org:",
            "https://",
            "https://chat example.org",
            "https://.example.org",
            "https://[::1",
        ] {
            assert_eq!(normalize_server_origin_data(bad.into()), None, "{bad}");
        }
    }

    /// `Bot/tests/envelope_vectors.json` "message_key": the key the recipient derives for the envelope is
    /// the vector's, it opens that envelope, and a key cannot be derived by anyone else (docs/protocol.md
    /// "Reports").
    #[test]
    fn message_key_matches_vector() {
        let vectors: serde_json::Value =
            serde_json::from_str(include_str!("../tests/vectors/envelope_vectors.json"))
                .expect("vectors parse");
        let vector = &vectors["message_key"];
        // The vector gives only the recipient's encryption key; any 32 bytes do as the signing seed,
        // which plays no part in the message key.
        let raw = serde_json::json!({
            "version": "v1",
            "signing_private_key": vector["recipient_encryption_private_key"],
            "encryption_private_key": vector["recipient_encryption_private_key"],
        });
        let recipient = TaoIdentity::import_raw_json(raw.to_string()).unwrap();
        // A stored v1 envelope (docs/protocol.md "Envelope v1, read only"): still opens.
        let envelope = envelope_data(&vector["envelope"]);
        assert_eq!(envelope.version, None);
        assert_eq!(
            recipient.message_key_for_envelope(envelope.clone()).unwrap(),
            vector["message_key"].as_str().unwrap()
        );
        assert_eq!(
            recipient.decrypt_envelope(envelope.clone()).unwrap(),
            vector["plaintext"].as_str().unwrap()
        );
        let stranger = TaoIdentity::generate().unwrap();
        assert!(stranger.message_key_for_envelope(envelope.clone()).is_err());
        let mut broken = envelope;
        broken.ciphertext = "not an envelope".into();
        assert!(recipient.message_key_for_envelope(broken).is_err());

        // And the v2 envelopes, through the same calls Android makes.
        let v2 = &vectors["envelope_v2"];
        let raw = serde_json::json!({
            "version": "v1",
            "signing_private_key": v2["recipient_encryption_private_key"],
            "encryption_private_key": v2["recipient_encryption_private_key"],
        });
        let bob = TaoIdentity::import_raw_json(raw.to_string()).unwrap();
        let alice = vectors["alice"]["signing_public_key"].as_str().unwrap().to_string();
        for case in v2["cases"].as_array().unwrap() {
            let envelope = envelope_data(&case["envelope"]);
            assert_eq!(envelope.version.as_deref(), Some("v2"));
            assert!(verify_envelope_signature_data(envelope.clone(), alice.clone()));
            assert_eq!(
                bob.message_key_for_envelope(envelope.clone()).unwrap(),
                case["message_key"].as_str().unwrap()
            );
            let plaintext = crate::decode_b64(case["plaintext"].as_str().unwrap()).unwrap();
            assert_eq!(
                bob.decrypt_envelope(envelope).unwrap().into_bytes(),
                plaintext
            );
        }
        for case in v2["must_not_open"].as_array().unwrap() {
            let envelope = envelope_data(&case["envelope"]);
            assert!(verify_envelope_signature_data(envelope.clone(), alice.clone()));
            assert!(bob.decrypt_envelope(envelope.clone()).is_err(), "{}", case["why"]);
            assert!(bob.message_key_for_envelope(envelope).is_err(), "{}", case["why"]);
        }
        for case in v2["invalid"].as_array().unwrap() {
            assert!(
                !verify_envelope_signature_data(envelope_data(&case["envelope"]), alice.clone()),
                "{}",
                case["why"]
            );
        }
    }

    fn envelope_data(value: &serde_json::Value) -> MessageEnvelopeData {
        MessageEnvelopeData {
            version: value["version"].as_str().map(str::to_string),
            message_id: value["message_id"].as_str().unwrap().to_string(),
            sender_account_id: value["sender_account_id"].as_str().unwrap().to_string(),
            sender_device_id: value["sender_device_id"].as_str().unwrap().to_string(),
            recipient_account_id: value["recipient_account_id"].as_str().unwrap().to_string(),
            sent_at: value["sent_at"].as_i64().unwrap(),
            nonce: value["nonce"].as_str().unwrap().to_string(),
            ciphertext: value["ciphertext"].as_str().unwrap().to_string(),
            envelope_signature: value["envelope_signature"].as_str().unwrap().to_string(),
            push_behavior: None,
            push_preview: None,
            chat_id: value["chat_id"].as_str().map(str::to_string),
        }
    }

    const PY_RECIPIENT_X_SECRET: [u8; 32] = [
        1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25,
        26, 27, 28, 29, 30, 31, 32,
    ];
    const PY_SIGNING_SEED: [u8; 32] = [
        32, 31, 30, 29, 28, 27, 26, 25, 24, 23, 22, 21, 20, 19, 18, 17, 16, 15, 14, 13, 12, 11, 10,
        9, 8, 7, 6, 5, 4, 3, 2, 1,
    ];

    #[test]
    fn generated_identity_survives_its_own_export() {
        let identity = TaoIdentity::generate().expect("generated identity");
        let public = identity.public_identity().expect("public identity");
        let restored = TaoIdentity::import_raw_json(identity.export_raw_json().expect("raw export"))
            .expect("re-imported identity");
        assert_eq!(restored.public_identity().expect("public identity").account_id, public.account_id);
        let other = TaoIdentity::generate().expect("second identity");
        assert_ne!(other.public_identity().expect("public identity").account_id, public.account_id);
        let registration: serde_json::Value = serde_json::from_str(
            &identity.registration_json(Some("Android".to_string())).expect("registration"),
        )
        .expect("registration json");
        assert_eq!(registration["signing_public_key"], public.signing_public_key);
    }

    #[test]
    fn mobile_identity_import_signs_and_encrypts() {
        let raw_export = crate::RawKeyExport::keys(
            crate::encode_b64(&PY_SIGNING_SEED),
            crate::encode_b64(&PY_RECIPIENT_X_SECRET),
        );
        let raw_json = serde_json::to_string(&raw_export).expect("serializable raw export");
        let identity = TaoIdentity::import_raw_json(raw_json).expect("valid mobile identity");
        let recipient = identity.public_identity().expect("public identity");
        assert_eq!(
            recipient.account_id,
            "AEdMLa1Yg4jfrbvWb5ql3OyCPRVwISKaF20kqsuxIfO"
        );

        let request = identity
            .sign_request(
                "GET".to_string(),
                "/v1/roster".to_string(),
                Vec::new(),
                "android-test-device".to_string(),
            )
            .expect("signed request");
        assert_eq!(request.account_id, recipient.account_id);
        let canonical_request = crate::protocol::canonical_request(
            "GET",
            "/v1/roster",
            request.timestamp,
            &request.nonce,
            &[],
            &request.account_id,
            &request.device_id,
        );
        crate::crypto::verify(
            &crate::decode_b64(&recipient.signing_public_key).expect("public key bytes"),
            canonical_request.as_bytes(),
            &crate::decode_b64(&request.signature).expect("signature bytes"),
        )
        .expect("request signature verifies");

        let envelope = identity
            .create_message_envelope(
                "android-test-device".to_string(),
                recipient.account_id,
                recipient.encryption_public_key,
                "UniFFI round-trip".to_string(),
                None,
                None,
            )
            .expect("encrypted envelope");
        assert_eq!(envelope.version.as_deref(), Some("v2"));
        assert_eq!(
            identity
                .decrypt_envelope(envelope)
                .expect("decrypted message"),
            "UniFFI round-trip"
        );
    }
}
