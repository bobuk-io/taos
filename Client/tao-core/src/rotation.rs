//! docs/protocol.md "Key rotation and device keys (schema 32)": the rotation record and the key
//! chain, retired keys and the envelopes they still verify, device key certificates and the
//! packages that carry an account's new keys to its other devices. The shared vectors
//! (`tests/vectors/envelope_vectors.json`, `key_rotation`) run against all of it.

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};
use x25519_dalek::{PublicKey, StaticSecret};
use zeroize::Zeroizing;

use crate::{
    crypto::{self, CryptoError, decode_b64, encode_b64},
    protocol::{KeyBundle, KEY_BUNDLE_V2_VERSION, MessageEnvelope, canonical_key_bundle_v2, canonical_message},
};

pub const KEY_ROTATION_CANON: &str = "tao-silence:key-rotation:v1";
pub const DEVICE_KEY_CANON: &str = "tao-silence:device-key:v1";
pub const KEY_PACKAGE_INFO: &[u8] = b"tao-silence:key-package:v1";
pub const KEY_PACKAGE_VERSION: u32 = 1;

/// One record of an account's `key_chain`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct KeyRotation {
    pub generation: u32,
    pub previous_signing_public_key: String,
    pub signing_public_key: String,
    pub encryption_public_key: String,
    pub issued_at: i64,
    pub previous_signature: String,
    pub signature: String,
}

/// A device key as `GET /v1/devices` lists it and `PUT /v1/devices/{id}/key` takes it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DeviceKey {
    pub public_key: String,
    pub signature: String,
}

/// A payload's `key_chain`: `[]` when absent or null (a broker without `key-rotation`), `None` when
/// it is there and malformed.
pub fn key_chain_from_json(value: Option<&serde_json::Value>) -> Option<Vec<KeyRotation>> {
    match value {
        None | Some(serde_json::Value::Null) => Some(Vec::new()),
        Some(value) => serde_json::from_value(value.clone()).ok(),
    }
}

/// [`key_chain_from_json`] of a JSON string; an empty string is `[]`.
pub fn key_chain_from_str(value: &str) -> Option<Vec<KeyRotation>> {
    if value.trim().is_empty() {
        return Some(Vec::new());
    }
    let parsed: serde_json::Value = serde_json::from_str(value).ok()?;
    key_chain_from_json(Some(&parsed))
}

pub fn canonical_key_rotation(account_id: &str, record: &KeyRotation) -> String {
    format!(
        "{KEY_ROTATION_CANON}\naccount-id:{account_id}\ngeneration:{}\nprevious-signing-public-key:{}\nsigning-public-key:{}\nencryption-public-key:{}\nissued-at:{}",
        record.generation,
        record.previous_signing_public_key,
        record.signing_public_key,
        record.encryption_public_key,
        record.issued_at
    )
}

fn verifies(public_key: &str, message: &[u8], signature: &str) -> bool {
    let (Ok(key), Ok(signature)) = (decode_b64(public_key), decode_b64(signature)) else {
        return false;
    };
    key.len() == 32 && crypto::verify(&key, message, &signature).is_ok()
}

fn names_account(signing_public_key: &str, account_id: &str) -> bool {
    crate::identity::account_id_for_signing_public_key(signing_public_key).ok().as_deref() == Some(account_id)
}

/// Why `chain` does not hold for `account_id` and these keys (docs/protocol.md "Key rotation", the
/// key chain), or `None` when it does. An empty chain holds when the signing key hashes to the id;
/// `encryption_public_key` `None` skips the comparison of the last record's encryption key.
pub fn key_chain_problem(
    account_id: &str,
    chain: &[KeyRotation],
    signing_public_key: &str,
    encryption_public_key: Option<&str>,
) -> Option<&'static str> {
    let Some(first) = chain.first() else {
        return (!names_account(signing_public_key, account_id))
            .then_some("the signing key is not the one the account id names");
    };
    if !names_account(&first.previous_signing_public_key, account_id) {
        return Some("the key chain does not start at the key the account id names");
    }
    let mut previous_key = first.previous_signing_public_key.as_str();
    let mut previous_issued_at = 0_i64;
    for (index, record) in chain.iter().enumerate() {
        if record.generation as usize != index + 1 {
            return Some("the key chain's generations are out of order");
        }
        if record.previous_signing_public_key != previous_key {
            return Some("a record of the key chain does not follow the one before it");
        }
        if record.issued_at <= previous_issued_at {
            return Some("the key chain's records are not in time order");
        }
        let canon = canonical_key_rotation(account_id, record);
        if !verifies(&record.previous_signing_public_key, canon.as_bytes(), &record.previous_signature) {
            return Some("a record of the key chain is not signed by the key it replaces");
        }
        if !verifies(&record.signing_public_key, canon.as_bytes(), &record.signature) {
            return Some("a record of the key chain is not signed by its new key");
        }
        previous_key = &record.signing_public_key;
        previous_issued_at = record.issued_at;
    }
    let last = chain.last().expect("a chain with a first record has a last");
    if last.signing_public_key != signing_public_key {
        return Some("the key chain does not end at the signing key offered");
    }
    if encryption_public_key.is_some_and(|key| key != last.encryption_public_key) {
        return Some("the key chain does not end at the encryption key offered");
    }
    None
}

/// Every signing key of a chain that holds, oldest first, with when each was retired (the
/// `issued_at` of the record that replaced it); the current key's is `None`.
pub fn signing_keys(chain: &[KeyRotation], signing_public_key: &str) -> Vec<(String, Option<i64>)> {
    let Some(first) = chain.first() else {
        return vec![(signing_public_key.to_string(), None)];
    };
    let mut keys = vec![(first.previous_signing_public_key.clone(), Some(first.issued_at))];
    for (index, record) in chain.iter().enumerate() {
        keys.push((record.signing_public_key.clone(), chain.get(index + 1).map(|next| next.issued_at)));
    }
    keys
}

/// docs/client.md "Message authenticity": whether `envelope` is `signer_account_id`'s — its chain
/// holds for the signer and its current `signing_public_key`, and the signature verifies under the
/// current key, or under a retired key of the chain when `sent_at` is not later than that key's
/// retirement.
pub fn verify_envelope_for_account(
    envelope: &MessageEnvelope,
    signer_account_id: &str,
    signing_public_key: &str,
    chain: &[KeyRotation],
) -> bool {
    if key_chain_problem(signer_account_id, chain, signing_public_key, None).is_some() {
        return false;
    }
    let Some(canon) = canonical_message(envelope) else {
        return false;
    };
    signing_keys(chain, signing_public_key).iter().rev().any(|(key, retired_at)| {
        retired_at.is_none_or(|retired_at| envelope.sent_at <= retired_at)
            && verifies(key, canon.as_bytes(), &envelope.envelope_signature)
    })
}

/// docs/protocol.md "Retired keys": the broker takes an envelope under a retired key this long after
/// it stored the rotation that retired it, by its own clock.
pub const RETIRED_KEY_BROKER_WINDOW_MS: i64 = 24 * 60 * 60 * 1000;
/// docs/protocol.md "Retired keys": a client takes an envelope from the inbox under a retired key this
/// long after it learned of the rotation that retired it.
pub const RETIRED_KEY_CLIENT_WINDOW_MS: i64 = 7 * 24 * 60 * 60 * 1000;

/// Which key of the signer's chain signed an envelope, and whether a client takes it from there
/// (docs/protocol.md "Retired keys").
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, uniffi::Enum)]
#[serde(rename_all = "snake_case")]
pub enum EnvelopeKeyVerdict {
    /// The signer's current key: taken.
    Current,
    /// A retired key, before its retirement, from history or within the window: taken.
    Retired,
    /// A retired key, before its retirement, from the inbox, learned of 7 days ago or more: failed.
    RetiredWindowClosed,
    /// Anything else: failed.
    Invalid,
}

impl EnvelopeKeyVerdict {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Current => "current",
            Self::Retired => "retired",
            Self::RetiredWindowClosed => "retired_window_closed",
            Self::Invalid => "invalid",
        }
    }

    /// Whether a client takes the envelope.
    pub fn accepted(self) -> bool {
        matches!(self, Self::Current | Self::Retired)
    }
}

/// docs/protocol.md "Retired keys": [`verify_envelope_for_account`] with the time bound of a retired
/// key. `learned_at` is when the device learned of each record of the chain, by `generation` (a record
/// without one is learned `now_ms`: the caller records it); `from_history` an envelope from a stored
/// page (history, `around`, Saved Messages, a report, a banner), which needs no window.
pub fn envelope_key_verdict(
    envelope: &MessageEnvelope,
    signer_account_id: &str,
    signing_public_key: &str,
    chain: &[KeyRotation],
    from_history: bool,
    learned_at: &BTreeMap<u32, i64>,
    now_ms: i64,
) -> EnvelopeKeyVerdict {
    if key_chain_problem(signer_account_id, chain, signing_public_key, None).is_some() {
        return EnvelopeKeyVerdict::Invalid;
    }
    let Some(canon) = canonical_message(envelope) else {
        return EnvelopeKeyVerdict::Invalid;
    };
    if verifies(signing_public_key, canon.as_bytes(), &envelope.envelope_signature) {
        return EnvelopeKeyVerdict::Current;
    }
    // The key record `generation` retired is that record's `previous_signing_public_key`.
    for record in chain.iter().rev() {
        if envelope.sent_at > record.issued_at
            || !verifies(&record.previous_signing_public_key, canon.as_bytes(), &envelope.envelope_signature)
        {
            continue;
        }
        if from_history {
            return EnvelopeKeyVerdict::Retired;
        }
        let learned = learned_at.get(&record.generation).copied().unwrap_or(now_ms);
        return if now_ms.saturating_sub(learned) < RETIRED_KEY_CLIENT_WINDOW_MS {
            EnvelopeKeyVerdict::Retired
        } else {
            EnvelopeKeyVerdict::RetiredWindowClosed
        };
    }
    EnvelopeKeyVerdict::Invalid
}

/// What a device holding the chain `held` for an account does with `offered`, a chain that holds for
/// it (docs/protocol.md "Retired keys": a chain is replaced only by its continuation).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, uniffi::Enum)]
#[serde(rename_all = "snake_case")]
pub enum ChainReplacement {
    /// The held chain, or a shorter one it continues: nothing changes.
    Keep,
    /// The held chain with records added at the end: take it.
    Replace,
    /// Two chains for one account: keep the held one, treat the offered one as a changed key.
    Conflict,
}

impl ChainReplacement {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Keep => "keep",
            Self::Replace => "replace",
            Self::Conflict => "conflict",
        }
    }
}

/// [`ChainReplacement`] by `chain_extends` of docs/protocol.md "Signed orders".
pub fn chain_replacement(held: &[KeyRotation], offered: &[KeyRotation]) -> ChainReplacement {
    if crate::orders::chain_extends(held, offered) {
        if offered.len() > held.len() {
            ChainReplacement::Replace
        } else {
            ChainReplacement::Keep
        }
    } else if crate::orders::chain_extends(offered, held) {
        ChainReplacement::Keep
    } else {
        ChainReplacement::Conflict
    }
}

/// docs/protocol.md "Key bundle v2" without the id comparison, which the chain makes for an account
/// that reissued its keys: the bundle verifies under `signing_public_key` over the two keys.
pub fn key_bundle_verifies(signing_public_key: &str, encryption_public_key: &str, bundle: &KeyBundle) -> bool {
    bundle.version == KEY_BUNDLE_V2_VERSION
        && bundle.issued_at > 0
        && verifies(
            signing_public_key,
            canonical_key_bundle_v2(signing_public_key, encryption_public_key, bundle.issued_at).as_bytes(),
            &bundle.signature,
        )
}

pub fn canonical_device_key(account_id: &str, device_id: &str, public_key: &str) -> String {
    format!("{DEVICE_KEY_CANON}\naccount-id:{account_id}\ndevice-id:{device_id}\npublic-key:{public_key}")
}

/// Whether a device key certificate was signed by one of `account_signing_keys` — the account's
/// chain, since a device registered before a rotation was certified by a key now retired.
pub fn device_key_verifies(
    account_id: &str,
    device_id: &str,
    key: &DeviceKey,
    account_signing_keys: &[String],
) -> bool {
    if decode_b64(&key.public_key).map(|bytes| bytes.len()).ok() != Some(32) {
        return false;
    }
    let canon = canonical_device_key(account_id, device_id, &key.public_key);
    account_signing_keys
        .iter()
        .any(|signer| verifies(signer, canon.as_bytes(), &key.signature))
}

pub const DEVICE_KEY_V2_CANON: &str = "tao-silence:device-key:v2";
pub const DEVICE_KEY_V2_VERSION: u32 = 2;

/// docs/protocol.md "Device request keys": a device certificate v2 — the device's Ed25519 request key
/// and X25519 package key, certified by the account's key of generation `key_generation` (`signature`)
/// and by the request key itself (`request_signature`). The broker adds `public_key` (the package key)
/// when it gives one out, for readers from before; it is not part of the canon.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DeviceKeyV2 {
    pub version: u32,
    pub request_public_key: String,
    pub package_public_key: String,
    pub key_generation: u32,
    pub issued_at: i64,
    pub signature: String,
    pub request_signature: String,
}

#[allow(clippy::too_many_arguments)]
pub fn canonical_device_key_v2(
    account_id: &str,
    device_id: &str,
    request_public_key: &str,
    package_public_key: &str,
    key_generation: u32,
    issued_at: i64,
) -> String {
    format!(
        "{DEVICE_KEY_V2_CANON}\naccount-id:{account_id}\ndevice-id:{device_id}\nrequest-public-key:{request_public_key}\npackage-public-key:{package_public_key}\nkey-generation:{key_generation}\nissued-at:{issued_at}"
    )
}

/// A `device_key` as `GET /v1/devices` lists it: a certificate v2, or v1, or none that parses.
pub enum ListedDeviceKey {
    V1(DeviceKey),
    V2(DeviceKeyV2),
}

/// The certificate in a device entry's `device_key` (`None` for `null`, absent or malformed): v2 when
/// it says `"version": 2`, else v1.
pub fn listed_device_key(value: Option<&serde_json::Value>) -> Option<ListedDeviceKey> {
    let value = value.filter(|value| value.is_object())?;
    if value.get("version").and_then(serde_json::Value::as_u64) == Some(u64::from(DEVICE_KEY_V2_VERSION)) {
        serde_json::from_value(value.clone()).ok().map(ListedDeviceKey::V2)
    } else if value.get("version").is_some_and(|version| !version.is_null() && version.as_u64() != Some(1)) {
        None
    } else {
        serde_json::from_value(value.clone()).ok().map(ListedDeviceKey::V1)
    }
}

/// Why `key` is not a certificate v2 for `(account_id, device_id)` under `signing_public_key` at
/// `key_generation`, or `None` when it is (docs/protocol.md "Device request keys"): version 2, both keys
/// 32 bytes, `issued_at` positive, the generation the given one, `signature` by the account's key and
/// `request_signature` by the request key, both over the canon of the certificate's own fields.
pub fn device_key_v2_problem(
    account_id: &str,
    device_id: &str,
    key: &DeviceKeyV2,
    signing_public_key: &str,
    key_generation: u32,
) -> Option<&'static str> {
    if key.version != DEVICE_KEY_V2_VERSION {
        return Some("the certificate is not version 2");
    }
    let is_key = |value: &str| decode_b64(value).map(|bytes| bytes.len()).ok() == Some(32);
    if !is_key(&key.request_public_key) || !is_key(&key.package_public_key) {
        return Some("the certificate's keys are not 32 bytes");
    }
    if key.issued_at <= 0 {
        return Some("the certificate has no issued_at");
    }
    if key.key_generation != key_generation {
        return Some("the certificate is not at the account's key generation");
    }
    let canon = canonical_device_key_v2(
        account_id,
        device_id,
        &key.request_public_key,
        &key.package_public_key,
        key.key_generation,
        key.issued_at,
    );
    if !verifies(signing_public_key, canon.as_bytes(), &key.signature) {
        return Some("the certificate is not signed by the account's key");
    }
    if !verifies(&key.request_public_key, canon.as_bytes(), &key.request_signature) {
        return Some("the certificate is not signed by its request key");
    }
    None
}

/// docs/protocol.md "Late devices": a device the last rotation gave a package, and the key it was
/// sealed to. The rotating device keeps the list with the account's keys and every package carries it,
/// so whoever reissues next knows, without the broker's word, whose package key that is.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, zeroize::Zeroize)]
pub struct PackagedDevice {
    pub device_id: String,
    pub package_public_key: String,
}

/// At most this many devices are named inside a package, which the broker takes up to 16 KiB.
pub const PACKAGED_DEVICES_MAX: usize = 40;

pub fn key_package_aad(account_id: &str, device_id: &str, key_generation: u32) -> String {
    format!(
        "tao-silence:key-package:v1\naccount-id:{account_id}\ndevice-id:{device_id}\nkey-generation:{key_generation}"
    )
}

fn package_key(shared: &[u8], ephemeral_public_key: &[u8; 32], device_public_key: &[u8; 32]) -> Result<[u8; 32], CryptoError> {
    crypto::derive_message_key(shared, &[KEY_PACKAGE_INFO, ephemeral_public_key, device_public_key])
}

/// `plaintext` sealed to one device's key: the `package` of docs/protocol.md "Key rotation".
pub fn seal_key_package(
    device_public_key: &str,
    account_id: &str,
    device_id: &str,
    key_generation: u32,
    plaintext: &[u8],
    ephemeral_secret: &[u8; 32],
    nonce: &[u8; 12],
) -> Result<String, CryptoError> {
    let device_public_key: [u8; 32] = decode_b64(device_public_key)?
        .try_into()
        .map_err(|_| CryptoError::InvalidKeyLength)?;
    let ephemeral = StaticSecret::from(*ephemeral_secret);
    let ephemeral_public_key = *PublicKey::from(&ephemeral).as_bytes();
    let shared = ephemeral.diffie_hellman(&PublicKey::from(device_public_key));
    let key = Zeroizing::new(package_key(shared.as_bytes(), &ephemeral_public_key, &device_public_key)?);
    let sealed = crypto::seal(
        &key,
        nonce,
        key_package_aad(account_id, device_id, key_generation).as_bytes(),
        plaintext,
    )?;
    let mut wrapper = BTreeMap::new();
    wrapper.insert("ciphertext", encode_b64(&sealed));
    wrapper.insert("ephemeral_public_key", encode_b64(&ephemeral_public_key));
    wrapper.insert("nonce", encode_b64(nonce));
    Ok(encode_b64(&serde_json::to_vec(&wrapper).map_err(|_| CryptoError::Encryption)?))
}

#[derive(Deserialize)]
struct PackageWrapper {
    ephemeral_public_key: String,
    nonce: String,
    ciphertext: String,
}

/// The plaintext of a package sealed to the device whose X25519 secret is `device_secret`, for this
/// account, device and generation (the AAD); an error when it does not open.
pub fn open_key_package(
    device_secret: &[u8; 32],
    package: &str,
    account_id: &str,
    device_id: &str,
    key_generation: u32,
) -> Result<Zeroizing<Vec<u8>>, CryptoError> {
    let wrapper: PackageWrapper =
        serde_json::from_slice(&decode_b64(package)?).map_err(|_| CryptoError::Decryption)?;
    let ephemeral_public_key: [u8; 32] = decode_b64(&wrapper.ephemeral_public_key)?
        .try_into()
        .map_err(|_| CryptoError::InvalidKeyLength)?;
    let nonce: [u8; 12] = decode_b64(&wrapper.nonce)?
        .try_into()
        .map_err(|_| CryptoError::Decryption)?;
    let secret = StaticSecret::from(*device_secret);
    let device_public_key = *PublicKey::from(&secret).as_bytes();
    let shared = secret.diffie_hellman(&PublicKey::from(ephemeral_public_key));
    let key = Zeroizing::new(package_key(shared.as_bytes(), &ephemeral_public_key, &device_public_key)?);
    Ok(Zeroizing::new(crypto::open(
        &key,
        &nonce,
        key_package_aad(account_id, device_id, key_generation).as_bytes(),
        &decode_b64(&wrapper.ciphertext)?,
    )?))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::Value;

    fn vectors() -> Value {
        serde_json::from_str(include_str!("../tests/vectors/envelope_vectors.json")).expect("vectors parse")
    }

    fn chain(value: &Value) -> Vec<KeyRotation> {
        serde_json::from_value(value.clone()).expect("chain parses")
    }

    #[test]
    fn the_chain_holds_and_the_broken_ones_do_not() {
        let vectors = vectors();
        let rotation = &vectors["key_rotation"];
        let account = rotation["account_id"].as_str().unwrap();
        let good = chain(&rotation["key_chain"]);
        assert_eq!(canonical_key_rotation(account, &good[0]), rotation["canonical_of_first"].as_str().unwrap());
        assert_eq!(
            key_chain_problem(
                account,
                &good,
                rotation["signing_public_key"].as_str().unwrap(),
                rotation["encryption_public_key"].as_str()
            ),
            None
        );
        let keys: Vec<Value> = signing_keys(&good, rotation["signing_public_key"].as_str().unwrap())
            .into_iter()
            .map(|(key, retired)| serde_json::json!({"key": key, "retired_at": retired}))
            .collect();
        assert_eq!(Value::Array(keys), rotation["signing_keys"]);
        for case in rotation["invalid_chains"].as_array().unwrap() {
            assert_eq!(
                key_chain_problem(
                    case["account_id"].as_str().unwrap(),
                    &chain(&case["key_chain"]),
                    case["signing_public_key"].as_str().unwrap(),
                    case["encryption_public_key"].as_str()
                ),
                case["problem"].as_str(),
                "{}",
                case["why"]
            );
        }
    }

    #[test]
    fn retired_keys_verify_only_what_they_signed_before_they_were_retired() {
        let vectors = vectors();
        let rotation = &vectors["key_rotation"];
        let good = chain(&rotation["key_chain"]);
        for case in rotation["envelopes"].as_array().unwrap() {
            let envelope: MessageEnvelope = serde_json::from_value(case["envelope"].clone()).unwrap();
            assert_eq!(
                verify_envelope_for_account(
                    &envelope,
                    rotation["account_id"].as_str().unwrap(),
                    rotation["signing_public_key"].as_str().unwrap(),
                    &good
                ),
                case["valid"].as_bool().unwrap(),
                "{}",
                case["why"]
            );
        }
    }

    /// `retired_keys` (docs/protocol.md "Retired keys"): the verdict on each envelope given where it
    /// came from, the device's marks and its clock.
    #[test]
    fn retired_keys_are_taken_from_the_inbox_for_seven_days_and_from_history_by_sent_at() {
        let vectors = vectors();
        let set = &vectors["retired_keys"];
        assert_eq!(set["client_window_ms"].as_i64(), Some(RETIRED_KEY_CLIENT_WINDOW_MS));
        assert_eq!(set["broker_window_ms"].as_i64(), Some(RETIRED_KEY_BROKER_WINDOW_MS));
        let good = chain(&set["key_chain"]);
        for case in set["envelopes"].as_array().unwrap() {
            let envelope: MessageEnvelope = serde_json::from_value(case["envelope"].clone()).unwrap();
            let learned_at: BTreeMap<u32, i64> = case["learned_at"]
                .as_object()
                .unwrap()
                .iter()
                .map(|(generation, at)| (generation.parse().unwrap(), at.as_i64().unwrap()))
                .collect();
            let verdict = envelope_key_verdict(
                &envelope,
                set["account_id"].as_str().unwrap(),
                set["signing_public_key"].as_str().unwrap(),
                &good,
                case["from_history"].as_bool().unwrap(),
                &learned_at,
                case["now"].as_i64().unwrap(),
            );
            assert_eq!(verdict.as_str(), case["verdict"].as_str().unwrap(), "{}", case["name"]);
            assert_eq!(verdict.accepted(), case["accept"].as_bool().unwrap(), "{}", case["name"]);
        }
    }

    #[test]
    fn a_chain_is_replaced_only_by_its_continuation() {
        let vectors = vectors();
        for case in vectors["retired_keys"]["chain_replacement"].as_array().unwrap() {
            assert_eq!(
                chain_replacement(&chain(&case["held"]), &chain(&case["offered"])).as_str(),
                case["replacement"].as_str().unwrap(),
                "{}",
                case["name"]
            );
        }
    }

    /// `device_key_v2` (docs/protocol.md "Device request keys"): the two good certificates check and
    /// reproduce their canon; each forgery is refused — one that does not even parse as v2 included.
    #[test]
    fn device_key_v2_certificates_agree_with_python() {
        let vectors = vectors();
        let set = &vectors["device_key_v2"];
        let account = set["account_id"].as_str().unwrap();
        let signer = set["account_signing_public_key"].as_str().unwrap();
        let generation = set["account_key_generation"].as_u64().unwrap() as u32;
        let check = |case: &Value| -> Option<String> {
            let device = case["device_id"].as_str().unwrap();
            match listed_device_key(Some(&case["device_key"])) {
                Some(ListedDeviceKey::V2(key)) => {
                    device_key_v2_problem(account, device, &key, signer, generation).map(str::to_string)
                }
                _ => Some("not a certificate v2".to_string()),
            }
        };
        let valid = set["valid"].as_array().unwrap();
        assert_eq!(valid.len(), 2);
        for case in valid {
            assert_eq!(check(case), None, "{}", case["why"]);
            let key: DeviceKeyV2 = serde_json::from_value(case["device_key"].clone()).unwrap();
            assert_eq!(
                canonical_device_key_v2(
                    account,
                    case["device_id"].as_str().unwrap(),
                    &key.request_public_key,
                    &key.package_public_key,
                    key.key_generation,
                    key.issued_at
                ),
                case["canonical"].as_str().unwrap()
            );
            assert_eq!(key.request_public_key, set["request_keys"][case["device_id"].as_str().unwrap()].as_str().unwrap());
        }
        let invalid = set["invalid"].as_array().unwrap();
        assert_eq!(invalid.len(), 10);
        for case in invalid {
            assert!(check(case).is_some(), "{}", case["why"]);
        }
    }

    #[test]
    fn device_key_certificates_and_the_package_agree_with_python() {
        let vectors = vectors();
        let rotation = &vectors["key_rotation"];
        let account = rotation["account_id"].as_str().unwrap();
        let keys: Vec<String> = rotation["signing_keys"]
            .as_array()
            .unwrap()
            .iter()
            .map(|item| item["key"].as_str().unwrap().to_string())
            .collect();
        let device_key = |case: &Value| DeviceKey {
            public_key: case["public_key"].as_str().unwrap().to_string(),
            signature: case["signature"].as_str().unwrap().to_string(),
        };
        let first = &rotation["device_key"]["valid"][0];
        assert_eq!(
            canonical_device_key(account, "alice-mac", first["public_key"].as_str().unwrap()),
            rotation["device_key"]["canonical_of_first"].as_str().unwrap()
        );
        for case in rotation["device_key"]["valid"].as_array().unwrap() {
            assert!(device_key_verifies(account, case["device_id"].as_str().unwrap(), &device_key(case), &keys));
        }
        for case in rotation["device_key"]["invalid"].as_array().unwrap() {
            assert!(
                !device_key_verifies(account, case["device_id"].as_str().unwrap(), &device_key(case), &keys),
                "{}",
                case["why"]
            );
        }

        let package = &rotation["package"];
        let bytes32 = |key: &str| -> [u8; 32] { decode_b64(package[key].as_str().unwrap()).unwrap().try_into().unwrap() };
        let nonce: [u8; 12] = decode_b64(package["nonce"].as_str().unwrap()).unwrap().try_into().unwrap();
        assert_eq!(key_package_aad(account, "alice-mac", 2), package["aad"].as_str().unwrap());
        let sealed = seal_key_package(
            package["device_public_key"].as_str().unwrap(),
            account,
            "alice-mac",
            2,
            package["plaintext"].as_str().unwrap().as_bytes(),
            &bytes32("ephemeral_private_key"),
            &nonce,
        )
        .unwrap();
        let wrapper: Value = serde_json::from_slice(&decode_b64(&sealed).unwrap()).unwrap();
        assert_eq!(wrapper["ciphertext"], package["sealed"]);
        let response_package = package["response"]["package"].as_str().unwrap();
        let opened = open_key_package(&bytes32("device_private_key"), response_package, account, "alice-mac", 2).unwrap();
        assert_eq!(opened.as_slice(), package["plaintext"].as_str().unwrap().as_bytes());
        assert!(open_key_package(&bytes32("wrong_device_private_key"), response_package, account, "alice-mac", 2).is_err());
        assert!(open_key_package(&bytes32("device_private_key"), response_package, account, "alice-phone", 2).is_err());
        assert!(open_key_package(&bytes32("device_private_key"), response_package, account, "alice-mac", 3).is_err());
    }
}
