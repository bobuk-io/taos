use std::{
    collections::BTreeMap,
    time::{SystemTime, UNIX_EPOCH},
};

use ring::rand::SecureRandom;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha512};
use thiserror::Error;
use x25519_dalek::{PublicKey, StaticSecret};
use zeroize::{Zeroize, ZeroizeOnDrop, Zeroizing};

use crate::{
    crypto::{self, CryptoError, decode_b64, encode_b64},
    protocol::{
        AccountRegistration, ENVELOPE_VERSION, KEY_BUNDLE_V2_VERSION, KeyBundle, MessageEnvelope,
        SignedRequest, canonical_key_bundle, canonical_key_bundle_v2, canonical_message,
        canonical_request, canonical_request_v2, envelope_header,
    },
};

const MESSAGE_NONCE_LENGTH: usize = 12;

/// An envelope's message key, its nonce and its sealed bytes (ciphertext ‖ tag), as decryption needs them.
type EnvelopeKeyParts = (Zeroizing<[u8; 32]>, [u8; MESSAGE_NONCE_LENGTH], Vec<u8>);

/// Whether `envelope` was signed by the holder of `signing_public_key` over its canonical message
/// (docs/protocol.md "Messages"; docs/client.md "Message authenticity"). The key must be the
/// signer's own — the roster's or the account lookup's key for `sender_account_id` (or for
/// `delegated_by` on a delegated self-sync copy), checked first with
/// `account_id_for_signing_public_key`. Sealing an envelope needs only the recipient's public key,
/// so this signature is all that ties an envelope to its sender; a broker that is wrong or hostile
/// can forge anything but this.
pub fn verify_envelope_signature(envelope: &MessageEnvelope, signing_public_key: &str) -> bool {
    let (Ok(key), Ok(signature)) = (
        decode_b64(signing_public_key),
        decode_b64(&envelope.envelope_signature),
    ) else {
        return false;
    };
    // An unknown version has no canon, so it never verifies (docs/client.md "Message authenticity").
    let Some(canonical) = canonical_message(envelope) else {
        return false;
    };
    crypto::verify(&key, canonical.as_bytes(), &signature).is_ok()
}

/// The account id a signing public key names (docs/protocol.md "Identity"): the base62 SHA-256 of
/// the raw Ed25519 key. A key the broker hands out for an account must name that account.
pub fn account_id_for_signing_public_key(signing_public_key: &str) -> Result<String, CryptoError> {
    let key = decode_b64(signing_public_key)?;
    if key.len() != 32 {
        return Err(CryptoError::InvalidKeyLength);
    }
    Ok(crypto::sha256_base62(&key))
}

/// docs/protocol.md "Key bundle v2", docs/client.md "Key pinning and the safety code": whether the
/// keys a payload carries for `account_id` are that account's own — the signing key must hash to
/// the id and `bundle` must verify under it over both keys and `issued_at`. False for a malformed
/// bundle, a key that names another account, or a signature that does not verify.
pub fn verify_key_bundle_v2(
    account_id: &str,
    signing_public_key: &str,
    encryption_public_key: &str,
    bundle: &KeyBundle,
) -> bool {
    if bundle.version != KEY_BUNDLE_V2_VERSION
        || bundle.issued_at <= 0
        || bundle.signature.is_empty()
    {
        return false;
    }
    if account_id_for_signing_public_key(signing_public_key).ok().as_deref() != Some(account_id) {
        return false;
    }
    let (Ok(key), Ok(signature)) = (decode_b64(signing_public_key), decode_b64(&bundle.signature))
    else {
        return false;
    };
    let canon = canonical_key_bundle_v2(signing_public_key, encryption_public_key, bundle.issued_at);
    crypto::verify(&key, canon.as_bytes(), &signature).is_ok()
}

/// docs/protocol.md "Safety code": the 60 digits two people compare, the same from either side.
/// Each account is its raw signing key followed by its raw encryption key; the two blobs in
/// byte-wise order are hashed with SHA-512, and each 5-byte group of the digest, read big-endian
/// modulo 100000, is one group of five digits.
pub fn safety_code(
    a_signing_public_key: &str,
    a_encryption_public_key: &str,
    b_signing_public_key: &str,
    b_encryption_public_key: &str,
) -> Result<String, CryptoError> {
    let blob = |signing: &str, encryption: &str| -> Result<Vec<u8>, CryptoError> {
        let (signing, encryption) = (decode_b64(signing)?, decode_b64(encryption)?);
        if signing.len() != 32 || encryption.len() != 32 {
            return Err(CryptoError::InvalidKeyLength);
        }
        Ok([signing, encryption].concat())
    };
    let (mut a, mut b) = (
        blob(a_signing_public_key, a_encryption_public_key)?,
        blob(b_signing_public_key, b_encryption_public_key)?,
    );
    if b < a {
        std::mem::swap(&mut a, &mut b);
    }
    let digest = Sha512::digest([a, b].concat());
    Ok((0..12)
        .map(|group| {
            let value = digest[5 * group..5 * group + 5]
                .iter()
                .fold(0_u64, |acc, byte| (acc << 8) | u64::from(*byte));
            format!("{:05}", value % 100_000)
        })
        .collect())
}

#[derive(Debug, Error)]
pub enum IdentityError {
    #[error(transparent)]
    Crypto(#[from] CryptoError),
    #[error("invalid raw key export")]
    InvalidRawExport,
    #[error("invalid transfer payload")]
    InvalidTransferPayload,
    #[error("this transfer QR has expired: show a new one on the other device")]
    TransferExpired,
    /// docs/protocol.md "Account Transfer QR": a payload without `server_url`, or with one that is not
    /// a server origin, comes from a TaoS older than schema 27's clients and is refused.
    #[error("this transfer QR has no server address: it is from an older TaoS")]
    TransferNoServer,
    /// docs/protocol.md "Account Transfer QR": the payload of an account that reissued its keys without
    /// its `key_chain` comes from an older TaoS and is refused: nothing else ties its id to its keys.
    #[error("this transfer QR carries no key chain: it is from an older TaoS")]
    TransferNoKeyChain,
    #[error("invalid message ciphertext")]
    InvalidMessageCiphertext,
    #[error("system clock is before the Unix epoch")]
    Clock,
    #[error("JSON encoding or decoding failed: {0}")]
    Json(#[from] serde_json::Error),
    /// docs/protocol.md "Key rotation and device keys": a rotation or a package that does not check.
    #[error("key rotation: {0}")]
    KeyRotation(String),
}

#[derive(Debug, PartialEq, Eq, Serialize, Deserialize, Zeroize, ZeroizeOnDrop)]
pub struct RawKeyExport {
    pub version: String,
    pub signing_private_key: String,
    pub encryption_private_key: String,
    /// docs/protocol.md "Key rotation and device keys": the account's id once it reissued its keys
    /// (it is no longer the hash of the signing key); absent before.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub account_id: Option<String>,
    /// How many times the account reissued its keys; absent for none.
    #[serde(default, skip_serializing_if = "is_zero")]
    pub key_generation: u32,
    /// Every earlier encryption key, oldest first, so what was sealed to them still opens.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub previous_encryption_private_keys: Vec<String>,
    /// This device's own X25519 key. Kept with the account's keys, never in a transfer.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub device_private_key: Option<String>,
    /// docs/protocol.md "Device request keys": this device's Ed25519 request key (the 32-byte seed).
    /// Kept with the device key, never in a transfer.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub request_private_key: Option<String>,
    /// docs/protocol.md "Late devices": the devices the last rotation gave a package. Never in a transfer.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub packaged_devices: Vec<crate::rotation::PackagedDevice>,
}

fn is_zero(value: &u32) -> bool {
    *value == 0
}

impl RawKeyExport {
    /// The two current keys alone, as every build before key rotation wrote them.
    pub fn keys(signing_private_key: String, encryption_private_key: String) -> Self {
        Self {
            version: "v1".to_string(),
            signing_private_key,
            encryption_private_key,
            account_id: None,
            key_generation: 0,
            previous_encryption_private_keys: Vec::new(),
            device_private_key: None,
            request_private_key: None,
            packaged_devices: Vec::new(),
        }
    }
}

/// What `transfer_link` writes: the Apple clients' `AccountTransferPayload`, field for field.
#[derive(Serialize)]
struct AccountTransferExport<'a> {
    version: &'static str,
    kind: &'static str,
    created_at: u64,
    device_id: &'a str,
    label: &'a str,
    account_id: String,
    server_url: String,
    /// The account's key chain, only once it reissued its keys.
    #[serde(skip_serializing_if = "no_key_chain")]
    key_chain: &'a [crate::rotation::KeyRotation],
    account: RawKeyExport,
}

fn no_key_chain(chain: &&[crate::rotation::KeyRotation]) -> bool {
    chain.is_empty()
}

#[derive(Deserialize, Zeroize, ZeroizeOnDrop)]
struct AccountTransferPayload {
    version: String,
    kind: String,
    created_at: u64,
    #[serde(default)]
    device_id: String,
    #[serde(default)]
    label: String,
    account_id: String,
    #[serde(default)]
    server_url: Option<String>,
    /// docs/protocol.md "Account Transfer QR": required when `account.key_generation` is above 0.
    #[serde(default)]
    #[zeroize(skip)]
    key_chain: Option<Vec<crate::rotation::KeyRotation>>,
    account: RawKeyExport,
}

/// What a transfer payload says besides its keys, once it has been read and checked
/// (`Identity::read_transfer_payload_at`): the account it moves and the server that account lives on.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct TransferPayloadInfo {
    pub account_id: String,
    pub server_url: String,
    pub created_at: u64,
    pub device_id: String,
    pub label: String,
    /// The signing key the payload brings: a client asks before it replaces other keys of the same
    /// account (docs/protocol.md "Account Transfer QR", "Confirmation").
    pub signing_public_key: String,
    pub key_generation: u32,
}

/// docs/protocol.md "The broker's public address", "Account Transfer QR": `value` as a server origin —
/// `https://` with a host and an optional port, nothing else (a lone trailing `/` aside); `http://` only
/// for this machine (`localhost`, `127.0.0.1`, `[::1]`) or the Android emulator's host `10.0.2.2`. The
/// scheme and host are lowercased, a default port and the trailing `/` dropped. `None` for anything else.
/// Whether a local `http://` origin is acceptable in a given build is the client's call.
pub fn normalize_server_origin(value: &str) -> Option<String> {
    let value = value.trim();
    let (scheme, rest) = value.split_once("://")?;
    let scheme = scheme.to_ascii_lowercase();
    if scheme != "https" && scheme != "http" {
        return None;
    }
    let authority = rest.strip_suffix('/').unwrap_or(rest);
    if authority.is_empty()
        || authority
            .chars()
            .any(|c| matches!(c, '/' | '?' | '#' | '@' | '\\') || c.is_whitespace() || c.is_control())
    {
        return None;
    }
    let (host, port) = if let Some(after) = authority.strip_prefix('[') {
        let (inside, tail) = after.split_once(']')?;
        if inside.is_empty() || !inside.chars().all(|c| c.is_ascii_hexdigit() || c == ':' || c == '.') {
            return None;
        }
        let port = match tail {
            "" => None,
            tail => Some(tail.strip_prefix(':')?),
        };
        (format!("[{}]", inside.to_ascii_lowercase()), port)
    } else {
        let (host, port) = match authority.rsplit_once(':') {
            Some((host, port)) => (host, Some(port)),
            None => (authority, None),
        };
        if host.is_empty()
            || host.starts_with('.')
            || host.starts_with('-')
            || !host.chars().all(|c| c.is_ascii_alphanumeric() || c == '.' || c == '-')
        {
            return None;
        }
        (host.to_ascii_lowercase(), port)
    };
    let port = match port {
        None => None,
        Some(port) => {
            if port.is_empty() || port.len() > 5 || !port.chars().all(|c| c.is_ascii_digit()) {
                return None;
            }
            let number: u32 = port.parse().ok()?;
            if number == 0 || number > 65_535 {
                return None;
            }
            Some(number)
        }
    };
    if scheme == "http" && !matches!(host.as_str(), "localhost" | "127.0.0.1" | "[::1]" | "10.0.2.2") {
        return None;
    }
    let default_port = if scheme == "https" { 443 } else { 80 };
    Some(match port {
        Some(port) if port != default_port => format!("{scheme}://{host}:{port}"),
        _ => format!("{scheme}://{host}"),
    })
}

/// docs/protocol.md "Request canon v3": the `host:` line of a request to `url` — its origin, scheme and
/// host lowercased, the default port (443, 80) dropped, without path, query or fragment. Any `https`
/// or `http` host (the broker decides which it takes); `None` for anything else.
pub fn request_origin(url: &str) -> Option<String> {
    let (scheme, rest) = url.trim().split_once("://")?;
    let scheme = scheme.to_ascii_lowercase();
    if scheme != "https" && scheme != "http" {
        return None;
    }
    let end = rest.find(['/', '?', '#']).unwrap_or(rest.len());
    let authority = &rest[..end];
    if authority.is_empty() || authority.contains('@') || authority.chars().any(|c| c.is_whitespace() || c.is_control()) {
        return None;
    }
    let (host, port) = if authority.starts_with('[') {
        let close = authority.find(']')?;
        let tail = &authority[close + 1..];
        let port = match tail {
            "" => None,
            tail => Some(tail.strip_prefix(':')?),
        };
        (authority[..=close].to_ascii_lowercase(), port)
    } else {
        match authority.rsplit_once(':') {
            Some((host, port)) => (host.to_ascii_lowercase(), Some(port)),
            None => (authority.to_ascii_lowercase(), None),
        }
    };
    if host.is_empty() || host == "[]" {
        return None;
    }
    let port = match port {
        None => None,
        Some(port) => {
            if port.is_empty() || port.len() > 5 || !port.chars().all(|c| c.is_ascii_digit()) {
                return None;
            }
            let number: u32 = port.parse().ok()?;
            if number == 0 || number > 65_535 {
                return None;
            }
            Some(number)
        }
    };
    let default_port = if scheme == "https" { 443 } else { 80 };
    Some(match port {
        Some(port) if port != default_port => format!("{scheme}://{host}:{port}"),
        _ => format!("{scheme}://{host}"),
    })
}

/// How long a transfer QR moves an account (docs/protocol.md "Account Transfer QR"): ten minutes from the
/// moment it was made, with this much leeway either way for the two devices' clocks.
pub const TRANSFER_LIFETIME_SECONDS: u64 = 600;
pub const TRANSFER_CLOCK_LEEWAY_SECONDS: u64 = 120;

fn unix_now() -> Result<u64, IdentityError> {
    Ok(SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_err(|_| IdentityError::Clock)?
        .as_secs())
}

#[derive(Deserialize)]
struct EncryptedMessagePayload {
    ephemeral_public_key: String,
    ciphertext: String,
}

#[derive(Zeroize, ZeroizeOnDrop)]
pub struct Identity {
    signing_seed: Zeroizing<[u8; 32]>,
    encryption_secret: Zeroizing<[u8; 32]>,
    /// docs/protocol.md "Key rotation and device keys": set once the account reissued its keys, when
    /// its id is no longer the hash of the current signing key.
    account_id: Option<String>,
    key_generation: u32,
    /// The account's earlier encryption keys, oldest first.
    previous_encryption_secrets: Vec<Zeroizing<[u8; 32]>>,
    /// This device's own X25519 key, which packages are sealed to; never exported for a transfer.
    device_secret: Option<Zeroizing<[u8; 32]>>,
    /// docs/protocol.md "Device request keys": this device's Ed25519 request key (its seed), which
    /// signs `signer:device` requests; never exported for a transfer.
    request_seed: Option<Zeroizing<[u8; 32]>>,
    /// docs/protocol.md "Late devices": whom the rotation that made these keys gave a package, and the
    /// key each was sealed to; empty before the first one, and from a client that did not say.
    packaged_devices: Vec<crate::rotation::PackagedDevice>,
}

/// What `Identity::rotate` makes: the new identity to store once the broker took `body`, the body of
/// `POST /v1/accounts/me/keys/rotate`, and the devices left out (no device key, or one that does not
/// verify under the account's chain).
pub struct KeyRotationOutcome {
    pub identity: Identity,
    pub body: serde_json::Value,
    pub left_out: Vec<String>,
}

#[derive(Deserialize, Zeroize, ZeroizeOnDrop)]
struct KeyPackageContent {
    version: u32,
    account_id: String,
    key_generation: u32,
    signing_private_key: String,
    encryption_private_key: String,
    #[serde(default)]
    previous_encryption_private_keys: Vec<String>,
    #[serde(default)]
    packaged_devices: Vec<crate::rotation::PackagedDevice>,
}

/// The devices of a `GET /v1/devices` answer a rotation from `own_device_id` has to account for: every
/// other one that is not being erased, with its id.
fn other_devices<'a>(
    devices_answer: &'a serde_json::Value,
    own_device_id: &'a str,
) -> impl Iterator<Item = (&'a str, &'a serde_json::Value)> {
    devices_answer
        .get("devices")
        .and_then(serde_json::Value::as_array)
        .into_iter()
        .flatten()
        .filter(|device| device.get("wipe").is_none_or(serde_json::Value::is_null))
        .filter_map(|device| Some((device.get("device_id")?.as_str()?, device)))
        .filter(move |(device_id, _)| *device_id != own_device_id)
}

impl Identity {
    fn from_keys(signing_seed: Zeroizing<[u8; 32]>, encryption_secret: Zeroizing<[u8; 32]>) -> Self {
        Self {
            signing_seed,
            encryption_secret,
            account_id: None,
            key_generation: 0,
            previous_encryption_secrets: Vec::new(),
            device_secret: None,
            request_seed: None,
            packaged_devices: Vec::new(),
        }
    }

    pub fn generate() -> Result<Self, IdentityError> {
        Ok(Self::from_keys(random_private_key()?, random_private_key()?))
    }

    pub fn import_raw(export: &RawKeyExport) -> Result<Self, IdentityError> {
        if export.version != "v1" {
            return Err(IdentityError::InvalidRawExport);
        }
        let mut identity = Self::from_keys(
            decode_private_key(&export.signing_private_key)?,
            decode_private_key(&export.encryption_private_key)?,
        );
        identity.public_keys()?;
        identity.key_generation = export.key_generation;
        if export.key_generation > 0 {
            identity.account_id = export.account_id.clone();
        }
        identity.previous_encryption_secrets = export
            .previous_encryption_private_keys
            .iter()
            .map(|key| decode_private_key(key))
            .collect::<Result<_, _>>()?;
        identity.device_secret = export.device_private_key.as_deref().map(decode_private_key).transpose()?;
        identity.request_seed = export.request_private_key.as_deref().map(decode_private_key).transpose()?;
        identity.packaged_devices = export.packaged_devices.clone();
        Ok(identity)
    }

    /// The same identity, keys and all: `Identity` is not `Clone`, so that copies of private keys are
    /// made on purpose.
    pub fn duplicate(&self) -> Self {
        Self {
            signing_seed: self.signing_seed.clone(),
            encryption_secret: self.encryption_secret.clone(),
            account_id: self.account_id.clone(),
            key_generation: self.key_generation,
            previous_encryption_secrets: self.previous_encryption_secrets.clone(),
            device_secret: self.device_secret.clone(),
            request_seed: self.request_seed.clone(),
            packaged_devices: self.packaged_devices.clone(),
        }
    }

    pub fn key_generation(&self) -> u32 {
        self.key_generation
    }

    pub fn has_device_key(&self) -> bool {
        self.device_secret.is_some()
    }

    /// This identity with a device key: itself when it has one, a copy with a fresh one otherwise
    /// (docs/client.md "Key rotation": made at the first start that needs it). Store what comes back.
    pub fn with_device_key(&self) -> Result<Self, IdentityError> {
        let mut identity = self.duplicate();
        if identity.device_secret.is_none() {
            identity.device_secret = Some(random_private_key()?);
        }
        Ok(identity)
    }

    /// `{"public_key", "signature"}` for `PUT /v1/devices/{device_id}/key`: this device's key,
    /// certified by the account's current signing key.
    pub fn device_key_certificate(&self, device_id: &str) -> Result<crate::rotation::DeviceKey, IdentityError> {
        let secret = self
            .device_secret
            .as_ref()
            .ok_or_else(|| IdentityError::KeyRotation("this device has no device key".to_string()))?;
        let public_key = encode_b64(&crypto::encryption_public_key(secret));
        let canon = crate::rotation::canonical_device_key(&self.account_id()?, device_id, &public_key);
        Ok(crate::rotation::DeviceKey {
            public_key,
            signature: self.sign(canon.as_bytes())?,
        })
    }

    pub fn has_request_key(&self) -> bool {
        self.request_seed.is_some()
    }

    /// This identity with a device key and a request key (docs/protocol.md "Device request keys"):
    /// itself when it has both, a copy with the missing ones made otherwise. Store what comes back.
    pub fn with_request_key(&self) -> Result<Self, IdentityError> {
        let mut identity = self.with_device_key()?;
        if identity.request_seed.is_none() {
            identity.request_seed = Some(random_private_key()?);
        }
        Ok(identity)
    }

    /// The public half of this device's request key, base64url; `None` without one.
    pub fn request_public_key(&self) -> Result<Option<String>, IdentityError> {
        self.request_seed
            .as_ref()
            .map(|seed| Ok(encode_b64(&crypto::signing_public_key(seed)?)))
            .transpose()
    }

    /// The device certificate v2 for `PUT /v1/devices/{device_id}/key`, `POST /v1/devices` and the
    /// rotation's `device_key` (docs/protocol.md "Device request keys"): both public keys, this
    /// identity's key generation and `issued_at` (ms), signed by the account's current key and by
    /// the request key.
    pub fn device_key_certificate_v2(
        &self,
        device_id: &str,
        issued_at: i64,
    ) -> Result<crate::rotation::DeviceKeyV2, IdentityError> {
        let refuse = |reason: &str| IdentityError::KeyRotation(reason.to_string());
        let package = self.device_secret.as_ref().ok_or_else(|| refuse("this device has no device key"))?;
        let request = self.request_seed.as_ref().ok_or_else(|| refuse("this device has no request key"))?;
        let request_public_key = encode_b64(&crypto::signing_public_key(request)?);
        let package_public_key = encode_b64(&crypto::encryption_public_key(package));
        let canon = crate::rotation::canonical_device_key_v2(
            &self.account_id()?,
            device_id,
            &request_public_key,
            &package_public_key,
            self.key_generation,
            issued_at,
        );
        Ok(crate::rotation::DeviceKeyV2 {
            version: crate::rotation::DEVICE_KEY_V2_VERSION,
            request_public_key,
            package_public_key,
            key_generation: self.key_generation,
            issued_at,
            signature: self.sign(canon.as_bytes())?,
            request_signature: encode_b64(&crypto::sign(request, canon.as_bytes())?),
        })
    }

    /// docs/protocol.md "Request canon v3": the request signed for the broker at `host` (its origin)
    /// by `signer` — `device`, this device's request key, or `account`, the account's key — which goes
    /// with `x-tao-signature-version: v3`, `x-tao-signer` and `x-tao-host`.
    #[allow(clippy::too_many_arguments)]
    pub fn sign_request_v3(
        &self,
        host: &str,
        signer: &str,
        method: &str,
        path: &str,
        query: &str,
        timestamp: i64,
        nonce: &str,
        body: &[u8],
        device_id: &str,
    ) -> Result<SignedRequest, IdentityError> {
        let account_id = self.account_id()?;
        let canonical = crate::protocol::canonical_request_v3(
            host, signer, method, path, query, timestamp, nonce, body, &account_id, device_id,
        );
        let signature = match signer {
            crate::protocol::REQUEST_SIGNER_ACCOUNT => self.sign(canonical.as_bytes())?,
            crate::protocol::REQUEST_SIGNER_DEVICE => {
                let seed = self
                    .request_seed
                    .as_ref()
                    .ok_or_else(|| IdentityError::KeyRotation("this device has no request key".to_string()))?;
                encode_b64(&crypto::sign(seed, canonical.as_bytes())?)
            }
            _ => return Err(IdentityError::KeyRotation(format!("unknown request signer {signer}"))),
        };
        Ok(SignedRequest {
            account_id,
            device_id: device_id.to_string(),
            timestamp,
            nonce: nonce.to_string(),
            signature,
        })
    }

    /// The key a rotation now seals `device`'s package to (an entry of `GET /v1/devices`), or `None` when
    /// it is left out. docs/protocol.md "Device request keys", "Retired keys": a certificate counts only
    /// under the account's current key, a v2 one at the current generation too. "Late devices": one that
    /// has not taken the last keys yet has no such certificate; it gets a package when the broker still
    /// holds the last one for it and this device knows, from the rotation itself, that it was sealed to
    /// the very key listed — a retired key alone certifies nothing.
    fn package_key_for(&self, account_id: &str, signing_public_key: &str, device: &serde_json::Value) -> Option<String> {
        use crate::rotation::{self, ListedDeviceKey};
        let device_id = device.get("device_id").and_then(serde_json::Value::as_str)?;
        let (certified, package_key) = match rotation::listed_device_key(device.get("device_key"))? {
            ListedDeviceKey::V2(key) => (
                rotation::device_key_v2_problem(account_id, device_id, &key, signing_public_key, self.key_generation).is_none(),
                key.package_public_key,
            ),
            ListedDeviceKey::V1(key) => (
                rotation::device_key_verifies(account_id, device_id, &key, &[signing_public_key.to_string()]),
                key.public_key,
            ),
        };
        let late = || {
            device.get("key_package_waiting").and_then(serde_json::Value::as_bool) == Some(true)
                && self
                    .packaged_devices
                    .iter()
                    .any(|known| known.device_id == device_id && known.package_public_key == package_key)
        };
        (certified || late()).then_some(package_key)
    }

    /// The account's other devices a rotation now would give no package (docs/client.md "Key
    /// rotation": Erase… and Reissue Keys… name them first), by id, as [`Self::rotate`] decides it.
    pub fn rotation_leaves_out(&self, devices_answer: &serde_json::Value, own_device_id: &str) -> Result<Vec<String>, IdentityError> {
        let (account_id, signing) = (self.account_id()?, self.signing_public_key()?);
        Ok(other_devices(devices_answer, own_device_id)
            .filter(|(_, device)| self.package_key_for(&account_id, &signing, device).is_none())
            .map(|(device_id, _)| device_id.to_string())
            .collect())
    }

    /// docs/client.md "Key rotation", reissuing: new keys for this account, the record signed by
    /// the current signing key and the new one, the new keys' bundle, and a package for every other
    /// device of `devices_answer` (the `GET /v1/devices` answer: its devices and the account's
    /// `key_chain`) that is not being erased and whose package key it can trust. Store the new identity only once the broker took the body.
    pub fn rotate(&self, devices_answer: &serde_json::Value, own_device_id: &str) -> Result<KeyRotationOutcome, IdentityError> {
        let now = i64::try_from(
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .map_err(|_| IdentityError::Clock)?
                .as_millis(),
        )
        .map_err(|_| IdentityError::Clock)?;
        self.rotate_with(devices_answer, own_device_id, Self::generate()?, now, None)
    }

    /// [`Self::rotate`] with the new keys, the moment and the packages' ephemeral keys and nonces
    /// given, for tests.
    pub fn rotate_with(
        &self,
        devices_answer: &serde_json::Value,
        own_device_id: &str,
        fresh: Identity,
        issued_at: i64,
        fixed_randomness: Option<([u8; 32], [u8; 12])>,
    ) -> Result<KeyRotationOutcome, IdentityError> {
        use crate::rotation::{self, KeyRotation};
        let account_id = self.account_id()?;
        let chain = rotation::key_chain_from_json(devices_answer.get("key_chain"))
            .ok_or_else(|| IdentityError::KeyRotation("the account's key chain is malformed".to_string()))?;
        if let Some(problem) = rotation::key_chain_problem(
            &account_id,
            &chain,
            &self.signing_public_key()?,
            Some(&self.encryption_public_key()?),
        ) {
            return Err(IdentityError::KeyRotation(format!("this account's own key chain does not hold: {problem}")));
        }
        let issued_at = chain.last().map_or(issued_at, |last| issued_at.max(last.issued_at + 1));
        let generation = self.key_generation + 1;
        let mut record = KeyRotation {
            generation,
            previous_signing_public_key: self.signing_public_key()?,
            signing_public_key: fresh.signing_public_key()?,
            encryption_public_key: fresh.encryption_public_key()?,
            issued_at,
            previous_signature: String::new(),
            signature: String::new(),
        };
        let canon = rotation::canonical_key_rotation(&account_id, &record);
        record.previous_signature = self.sign(canon.as_bytes())?;
        record.signature = fresh.sign(canon.as_bytes())?;
        let bundle = fresh.key_bundle(Some(issued_at))?;
        let mut previous = self.previous_encryption_secrets.clone();
        previous.push(self.encryption_secret.clone());
        let current_signing_key = self.signing_public_key()?;
        let mut packaged = Vec::new();
        let mut left_out = Vec::new();
        for (device_id, device) in other_devices(devices_answer, own_device_id) {
            match self.package_key_for(&account_id, &current_signing_key, device) {
                Some(package_public_key) => packaged.push(rotation::PackagedDevice {
                    device_id: device_id.to_string(),
                    package_public_key,
                }),
                None => left_out.push(device_id.to_string()),
            }
        }
        let plaintext = Zeroizing::new(serde_json::to_vec(&serde_json::json!({
            "version": rotation::KEY_PACKAGE_VERSION,
            "account_id": account_id,
            "key_generation": generation,
            "signing_private_key": encode_b64(&fresh.signing_seed[..]),
            "encryption_private_key": encode_b64(&fresh.encryption_secret[..]),
            "previous_encryption_private_keys": previous.iter().map(|key| encode_b64(&key[..])).collect::<Vec<_>>(),
            "packaged_devices": packaged.iter().take(rotation::PACKAGED_DEVICES_MAX).collect::<Vec<_>>(),
        }))?);
        let mut packages = Vec::new();
        for device in &packaged {
            let (ephemeral, nonce) = match fixed_randomness {
                Some(fixed) => fixed,
                None => (crypto::random_bytes::<32>()?, crypto::random_bytes::<12>()?),
            };
            let ephemeral = Zeroizing::new(ephemeral);
            packages.push(serde_json::json!({
                "device_id": device.device_id,
                "package": rotation::seal_key_package(
                    &device.package_public_key, &account_id, &device.device_id, generation, &plaintext, &ephemeral, &nonce,
                )?,
            }));
        }
        let mut body = serde_json::json!({
            "rotation": record,
            "key_bundle": bundle,
            "packages": packages,
            // docs/protocol.md "Key rotation and device keys": every other active device that is
            // not being erased gets a package or is named here; the broker refuses a rotation
            // that skips one silently.
            "leave_out": left_out,
        });
        let mut identity = fresh;
        identity.account_id = Some(account_id);
        identity.key_generation = generation;
        identity.previous_encryption_secrets = previous;
        identity.device_secret = self.device_secret.clone();
        identity.request_seed = self.request_seed.clone();
        identity.packaged_devices = packaged;
        // docs/protocol.md "Device request keys": a device with a request key recertifies itself in
        // the rotation, under the new keys and generation (its request key unchanged).
        if identity.has_request_key() && identity.has_device_key() {
            body["device_key"] = serde_json::to_value(identity.device_key_certificate_v2(own_device_id, issued_at)?)?;
        }
        Ok(KeyRotationOutcome { identity, body, left_out })
    }

    /// The identity a `GET /v1/devices/{device_id}/key-package` answer hands this device, checked as
    /// docs/protocol.md "Key rotation" says: the package opens with this device's key and names this
    /// account at the chain's generation, the chain holds for the new keys, and it contains the
    /// signing key this device held. The earlier encryption keys are kept.
    pub fn install_key_package(&self, response: &serde_json::Value, device_id: &str) -> Result<Self, IdentityError> {
        use crate::rotation;
        let refuse = |reason: &str| IdentityError::KeyRotation(reason.to_string());
        let device_secret = self.device_secret.as_ref().ok_or_else(|| refuse("this device has no device key"))?;
        let chain = rotation::key_chain_from_json(response.get("key_chain"))
            .ok_or_else(|| refuse("the key package's chain is malformed"))?;
        let generation = response
            .get("key_generation")
            .and_then(serde_json::Value::as_u64)
            .and_then(|value| u32::try_from(value).ok())
            .ok_or_else(|| refuse("the key package answer has no generation"))?;
        let package = response
            .get("package")
            .and_then(serde_json::Value::as_str)
            .ok_or_else(|| refuse("the key package answer has no package"))?;
        if generation as usize != chain.len() || generation <= self.key_generation {
            return Err(refuse("the key package is not for the account's current generation"));
        }
        let account_id = self.account_id()?;
        let plaintext = rotation::open_key_package(device_secret, package, &account_id, device_id, generation)
            .map_err(|_| refuse("the key package does not open with this device's key"))?;
        let content: KeyPackageContent =
            serde_json::from_slice(&plaintext).map_err(|_| refuse("the key package is malformed"))?;
        if content.version != rotation::KEY_PACKAGE_VERSION
            || content.account_id != account_id
            || content.key_generation != generation
        {
            return Err(refuse("the key package is not this account's at this generation"));
        }
        let mut fresh = Self::from_keys(
            decode_private_key(&content.signing_private_key)?,
            decode_private_key(&content.encryption_private_key)?,
        );
        if let Some(problem) = rotation::key_chain_problem(
            &account_id,
            &chain,
            &fresh.signing_public_key()?,
            Some(&fresh.encryption_public_key()?),
        ) {
            return Err(IdentityError::KeyRotation(format!("the key package's chain does not hold: {problem}")));
        }
        let own_signing = self.signing_public_key()?;
        if !rotation::signing_keys(&chain, &fresh.signing_public_key()?)
            .iter()
            .any(|(key, _)| *key == own_signing)
        {
            return Err(refuse("the key package's chain does not contain this device's signing key"));
        }
        let mut previous: Vec<Zeroizing<[u8; 32]>> = content
            .previous_encryption_private_keys
            .iter()
            .map(|key| decode_private_key(key))
            .collect::<Result<_, _>>()?;
        for key in self.previous_encryption_secrets.iter().chain(std::iter::once(&self.encryption_secret)) {
            if !previous.iter().any(|known| known[..] == key[..]) {
                previous.push(key.clone());
            }
        }
        fresh.account_id = Some(account_id);
        fresh.key_generation = generation;
        fresh.previous_encryption_secrets = previous;
        fresh.device_secret = self.device_secret.clone();
        fresh.request_seed = self.request_seed.clone();
        fresh.packaged_devices = content.packaged_devices.clone();
        Ok(fresh)
    }

    pub fn import_transfer_payload(payload: &str) -> Result<Self, IdentityError> {
        Self::import_transfer_payload_at(payload, unix_now()?)
    }

    /// ``import_transfer_payload`` as of ``now`` (Unix seconds): a payload made more than
    /// TRANSFER_LIFETIME_SECONDS before, or after ``now``, is refused (the clocks' leeway aside), and so
    /// is one without a `server_url` origin (docs/protocol.md "Account Transfer QR").
    pub fn import_transfer_payload_at(payload: &str, now: u64) -> Result<Self, IdentityError> {
        Ok(Self::read_transfer_payload_at(payload, now)?.0)
    }

    /// The account a transfer payload moves, and where it lives, read and checked as an import
    /// checks it: what a client shows or asks about before it replaces an account, and the server it
    /// connects to afterwards.
    pub fn read_transfer_payload(payload: &str) -> Result<(Self, TransferPayloadInfo), IdentityError> {
        Self::read_transfer_payload_at(payload, unix_now()?)
    }

    pub fn read_transfer_payload_at(
        payload: &str,
        now: u64,
    ) -> Result<(Self, TransferPayloadInfo), IdentityError> {
        let encoded = transfer_payload_component(payload)?;
        let payload_bytes = Zeroizing::new(decode_b64(encoded)?);
        let transfer: AccountTransferPayload = serde_json::from_slice(&payload_bytes)?;
        if transfer.version != "v1" || transfer.kind != "tao-account-transfer" {
            return Err(IdentityError::InvalidTransferPayload);
        }
        if transfer.created_at + TRANSFER_LIFETIME_SECONDS + TRANSFER_CLOCK_LEEWAY_SECONDS < now
            || transfer.created_at > now + TRANSFER_CLOCK_LEEWAY_SECONDS
        {
            return Err(IdentityError::TransferExpired);
        }
        let server_url = transfer
            .server_url
            .as_deref()
            .and_then(normalize_server_origin)
            .ok_or(IdentityError::TransferNoServer)?;
        let mut identity = Self::import_raw(&transfer.account)?;
        // docs/protocol.md "Account Transfer QR": an account that reissued its keys carries its
        // generation and its key chain, and its id is the payload's only when that chain runs from the
        // key the id names to the keys carried (the id alone is anyone's to write); the device
        // key never travels.
        identity.device_secret = None;
        identity.request_seed = None;
        let chain = transfer.key_chain.as_deref().unwrap_or_default();
        if identity.key_generation > 0 {
            if identity.account_id.as_deref().is_some_and(|id| id != transfer.account_id) {
                return Err(IdentityError::InvalidTransferPayload);
            }
            if chain.is_empty() {
                return Err(IdentityError::TransferNoKeyChain);
            }
            identity.account_id = Some(transfer.account_id.clone());
        } else if !chain.is_empty() {
            return Err(IdentityError::InvalidTransferPayload);
        }
        let signing_public_key = identity.signing_public_key()?;
        let encryption_public_key = identity.encryption_public_key()?;
        if identity.account_id()? != transfer.account_id
            || chain.len() != identity.key_generation as usize
            || crate::rotation::key_chain_problem(
                &transfer.account_id,
                chain,
                &signing_public_key,
                (identity.key_generation > 0).then_some(encryption_public_key.as_str()),
            )
            .is_some()
        {
            return Err(IdentityError::InvalidTransferPayload);
        }
        let info = TransferPayloadInfo {
            account_id: transfer.account_id.clone(),
            server_url,
            created_at: transfer.created_at,
            device_id: transfer.device_id.clone(),
            label: transfer.label.clone(),
            signing_public_key,
            key_generation: identity.key_generation,
        };
        Ok((identity, info))
    }

    /// Everything this identity holds, for the device's own secure store: the keys, the account id
    /// and generation once the account reissued its keys, the earlier encryption keys and the device
    /// key.
    pub fn export_raw(&self) -> RawKeyExport {
        let mut export = self.export_for_transfer();
        export.device_private_key = self.device_secret.as_ref().map(|key| encode_b64(&key[..]));
        export.request_private_key = self.request_seed.as_ref().map(|key| encode_b64(&key[..]));
        export.packaged_devices = self.packaged_devices.clone();
        export
    }

    /// What a transfer carries: [`Self::export_raw`] without the device key, the request key and the
    /// devices packaged last.
    pub fn export_for_transfer(&self) -> RawKeyExport {
        let mut export = RawKeyExport::keys(
            encode_b64(&self.signing_seed[..]),
            encode_b64(&self.encryption_secret[..]),
        );
        if self.key_generation > 0 {
            export.account_id = self.account_id.clone();
            export.key_generation = self.key_generation;
        }
        export.previous_encryption_private_keys = self
            .previous_encryption_secrets
            .iter()
            .map(|key| encode_b64(&key[..]))
            .collect();
        export
    }

    pub fn export_raw_json(&self) -> Result<String, IdentityError> {
        Ok(serde_json::to_string(&self.export_raw())?)
    }

    /// The `taos://transfer-account` link another device imports this account from, in the
    /// format the Apple clients write (`TaoAccount.transferQRPayload`). It carries the private keys,
    /// and `server_url`, this device's server, normalized (docs/protocol.md "Account Transfer QR"); a
    /// server that is not an origin is refused, since the link would be refused by every importer.
    /// `key_chain` is the account's own chain: an account that reissued its keys sends it so the
    /// importer can tie the id to these keys, and without one that holds for them there is no link.
    pub fn transfer_link(
        &self,
        device_id: &str,
        label: &str,
        server_url: &str,
        key_chain: &[crate::rotation::KeyRotation],
    ) -> Result<Zeroizing<String>, IdentityError> {
        self.transfer_link_at(device_id, label, server_url, key_chain, unix_now()?)
    }

    /// [`Self::transfer_link`] made at `created_at` (Unix seconds): the device's clock corrected by
    /// the broker's (docs/protocol.md "The device's clock").
    pub fn transfer_link_at(
        &self,
        device_id: &str,
        label: &str,
        server_url: &str,
        key_chain: &[crate::rotation::KeyRotation],
        created_at: u64,
    ) -> Result<Zeroizing<String>, IdentityError> {
        let server_url = normalize_server_origin(server_url).ok_or(IdentityError::TransferNoServer)?;
        let key_chain = if self.key_generation > 0 {
            if key_chain.len() != self.key_generation as usize
                || crate::rotation::key_chain_problem(
                    &self.account_id()?,
                    key_chain,
                    &self.signing_public_key()?,
                    Some(&self.encryption_public_key()?),
                )
                .is_some()
            {
                return Err(IdentityError::KeyRotation(
                    "this account's key chain is not known yet: connect to the server and try again".to_string(),
                ));
            }
            key_chain
        } else {
            &[]
        };
        let payload = Zeroizing::new(serde_json::to_vec(&AccountTransferExport {
            version: "v1",
            kind: "tao-account-transfer",
            created_at,
            device_id,
            label,
            account_id: self.account_id()?,
            server_url,
            key_chain,
            account: self.export_for_transfer(),
        })?);
        Ok(Zeroizing::new(format!(
            "taos://transfer-account?payload={}",
            encode_b64(&payload)
        )))
    }

    pub fn account_id(&self) -> Result<String, IdentityError> {
        if let Some(account_id) = &self.account_id {
            return Ok(account_id.clone());
        }
        Ok(crypto::sha256_base62(&self.public_keys()?.0))
    }

    pub fn signing_public_key(&self) -> Result<String, IdentityError> {
        Ok(encode_b64(&self.public_keys()?.0))
    }

    pub fn encryption_public_key(&self) -> Result<String, IdentityError> {
        Ok(encode_b64(&self.public_keys()?.1))
    }

    pub fn registration(
        &self,
        display_name: Option<String>,
    ) -> Result<AccountRegistration, IdentityError> {
        let (signing_public_key, encryption_public_key) = self.public_keys()?;
        let mut registration = AccountRegistration {
            display_name: display_name.filter(|name| !name.is_empty()),
            signing_public_key: encode_b64(&signing_public_key),
            encryption_public_key: encode_b64(&encryption_public_key),
            key_bundle_signature: String::new(),
            key_bundle: None,
        };
        registration.key_bundle_signature =
            self.sign(canonical_key_bundle(&registration).as_bytes())?;
        registration.key_bundle = Some(self.key_bundle(None)?);
        Ok(registration)
    }

    /// docs/protocol.md "Key bundle v2" over this account's keys, issued now or at `issued_at` ms:
    /// what a registration carries, and what `PUT /v1/accounts/me/keys` sends for an account
    /// registered before the bundle existed.
    pub fn key_bundle(&self, issued_at: Option<i64>) -> Result<KeyBundle, IdentityError> {
        let issued_at = match issued_at {
            Some(issued_at) => issued_at,
            None => i64::try_from(
                SystemTime::now()
                    .duration_since(UNIX_EPOCH)
                    .map_err(|_| IdentityError::Clock)?
                    .as_millis(),
            )
            .map_err(|_| IdentityError::Clock)?,
        };
        let (signing_public_key, encryption_public_key) = self.public_keys()?;
        let canon = canonical_key_bundle_v2(
            &encode_b64(&signing_public_key),
            &encode_b64(&encryption_public_key),
            issued_at,
        );
        Ok(KeyBundle {
            version: KEY_BUNDLE_V2_VERSION,
            issued_at,
            signature: self.sign(canon.as_bytes())?,
        })
    }

    pub fn sign(&self, message: &[u8]) -> Result<String, IdentityError> {
        Ok(encode_b64(&crypto::sign(&self.signing_seed, message)?))
    }

    pub fn sign_request(
        &self,
        method: &str,
        path: &str,
        timestamp: i64,
        nonce: &str,
        body: &[u8],
        device_id: &str,
    ) -> Result<SignedRequest, IdentityError> {
        let account_id = self.account_id()?;
        let canonical =
            canonical_request(method, path, timestamp, nonce, body, &account_id, device_id);
        Ok(SignedRequest {
            account_id,
            device_id: device_id.to_string(),
            timestamp,
            nonce: nonce.to_string(),
            signature: self.sign(canonical.as_bytes())?,
        })
    }

    pub fn signed_request_now(
        &self,
        method: &str,
        path: &str,
        body: &[u8],
        device_id: &str,
    ) -> Result<SignedRequest, IdentityError> {
        let timestamp = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_err(|_| IdentityError::Clock)?
            .as_secs() as i64;
        let nonce = encode_b64(&crypto::random_bytes::<18>()?);
        self.sign_request(method, path, timestamp, &nonce, body, device_id)
    }

    /// A fresh nonce, as [`Self::signed_request_now`] makes one.
    pub fn new_request_nonce() -> Result<String, IdentityError> {
        Ok(encode_b64(&crypto::random_bytes::<18>()?))
    }

    /// docs/protocol.md "Request canon v2": the request signed over its raw `query` as well, which
    /// goes with the header `x-tao-signature-version: v2`.
    #[allow(clippy::too_many_arguments)]
    pub fn sign_request_v2(
        &self,
        method: &str,
        path: &str,
        query: &str,
        timestamp: i64,
        nonce: &str,
        body: &[u8],
        device_id: &str,
    ) -> Result<SignedRequest, IdentityError> {
        let account_id = self.account_id()?;
        let canonical =
            canonical_request_v2(method, path, query, timestamp, nonce, body, &account_id, device_id);
        Ok(SignedRequest {
            account_id,
            device_id: device_id.to_string(),
            timestamp,
            nonce: nonce.to_string(),
            signature: self.sign(canonical.as_bytes())?,
        })
    }

    #[allow(clippy::too_many_arguments)] // The fields of docs/protocol.md "Envelope", in its order.
    pub fn message_envelope(
        &self,
        sender_device_id: &str,
        recipient_account_id: &str,
        recipient_encryption_public_key: &str,
        plaintext: &[u8],
        push_behavior: Option<String>,
        push_preview: Option<String>,
        chat_id: Option<String>,
    ) -> Result<MessageEnvelope, IdentityError> {
        let sent_at = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_err(|_| IdentityError::Clock)?
            .as_millis() as i64;
        self.message_envelope_at(
            sender_device_id,
            recipient_account_id,
            recipient_encryption_public_key,
            plaintext,
            push_behavior,
            push_preview,
            chat_id,
            sent_at,
        )
    }

    /// [`Self::message_envelope`] with `sent_at` (Unix ms) given: the device's clock corrected by the
    /// broker's (docs/protocol.md "The device's clock").
    #[allow(clippy::too_many_arguments)]
    pub fn message_envelope_at(
        &self,
        sender_device_id: &str,
        recipient_account_id: &str,
        recipient_encryption_public_key: &str,
        plaintext: &[u8],
        push_behavior: Option<String>,
        push_preview: Option<String>,
        chat_id: Option<String>,
        sent_at: i64,
    ) -> Result<MessageEnvelope, IdentityError> {
        // docs/protocol.md "Envelope v2": the header first, since the ciphertext is bound to it.
        let mut envelope = MessageEnvelope {
            version: Some(ENVELOPE_VERSION.to_string()),
            message_id: uuid::Uuid::new_v4().to_string().to_uppercase(),
            sender_account_id: self.account_id()?,
            sender_device_id: sender_device_id.to_string(),
            recipient_account_id: recipient_account_id.to_string(),
            sent_at,
            nonce: encode_b64(&crypto::random_bytes::<MESSAGE_NONCE_LENGTH>()?),
            ciphertext: String::new(),
            envelope_signature: String::new(),
            push_behavior,
            push_preview,
            // "we" for a copy in We, signed and in the AAD; an empty one is a direct message.
            chat_id: chat_id.filter(|chat| !chat.is_empty()),
        };
        let ephemeral_secret = Zeroizing::new(crypto::random_bytes::<32>()?);
        envelope.ciphertext = seal_envelope_ciphertext(
            &envelope,
            recipient_encryption_public_key,
            plaintext,
            &ephemeral_secret,
        )?;
        let canonical =
            canonical_message(&envelope).ok_or(IdentityError::InvalidMessageCiphertext)?;
        envelope.envelope_signature = self.sign(canonical.as_bytes())?;
        Ok(envelope)
    }

    /// The plaintext of `envelope`, addressed to this identity: a v2 envelope opened with its header
    /// as AAD and its padding removed, or a stored v1 one opened the old way (docs/protocol.md
    /// "Envelope v2", "Envelope v1, read only"). Check its signature first.
    pub fn decrypt_envelope(&self, envelope: &MessageEnvelope) -> Result<Vec<u8>, IdentityError> {
        Ok(self.open_with_any_key(envelope)?.1)
    }

    /// The message key and plaintext of `envelope` under the current encryption key or, for an
    /// account that reissued its keys, an earlier one, newest first (docs/client.md "Key rotation").
    fn open_with_any_key(
        &self,
        envelope: &MessageEnvelope,
    ) -> Result<(Zeroizing<[u8; 32]>, Vec<u8>), IdentityError> {
        let mut last_error = IdentityError::InvalidMessageCiphertext;
        for secret in std::iter::once(&self.encryption_secret).chain(self.previous_encryption_secrets.iter().rev()) {
            match self
                .envelope_message_key(envelope, secret)
                .and_then(|(key, nonce, sealed)| open_envelope(&key, &nonce, &sealed, envelope).map(|plain| (key, plain)))
            {
                Ok(opened) => return Ok(opened),
                Err(error) => last_error = error,
            }
        }
        Err(last_error)
    }

    /// docs/protocol.md "Reports": the 32-byte key that opens this one envelope — HKDF-SHA256 of the
    /// X25519 secret of the envelope's ephemeral key and this account's encryption key, with the
    /// info of the envelope's version, as decryption derives it. Each envelope has its own ephemeral
    /// key, so the key opens this envelope and nothing else. It is returned only once it has opened
    /// the envelope, so a key handed to the broker is one the broker can check.
    pub fn message_key_for_envelope(
        &self,
        envelope: &MessageEnvelope,
    ) -> Result<Zeroizing<[u8; 32]>, IdentityError> {
        Ok(self.open_with_any_key(envelope)?.0)
    }

    fn envelope_message_key(
        &self,
        envelope: &MessageEnvelope,
        encryption_secret: &Zeroizing<[u8; 32]>,
    ) -> Result<EnvelopeKeyParts, IdentityError> {
        let payload_bytes =
            decode_b64(&envelope.ciphertext).map_err(|_| IdentityError::InvalidMessageCiphertext)?;
        let payload: EncryptedMessagePayload = serde_json::from_slice(&payload_bytes)
            .map_err(|_| IdentityError::InvalidMessageCiphertext)?;
        let ephemeral_public_key: [u8; 32] = decode_b64(&payload.ephemeral_public_key)
            .map_err(|_| IdentityError::InvalidMessageCiphertext)?
            .try_into()
            .map_err(|_| IdentityError::InvalidMessageCiphertext)?;
        let nonce: [u8; MESSAGE_NONCE_LENGTH] = decode_b64(&envelope.nonce)
            .map_err(|_| IdentityError::InvalidMessageCiphertext)?
            .try_into()
            .map_err(|_| IdentityError::InvalidMessageCiphertext)?;
        let sealed =
            decode_b64(&payload.ciphertext).map_err(|_| IdentityError::InvalidMessageCiphertext)?;
        let secret = StaticSecret::from(**encryption_secret);
        let own_public_key = PublicKey::from(&secret);
        let shared_secret = secret.diffie_hellman(&PublicKey::from(ephemeral_public_key));
        let message_key = Zeroizing::new(match envelope.version.as_deref() {
            None => crypto::derive_message_key(
                shared_secret.as_bytes(),
                &[crypto::MESSAGE_KEY_INFO_V1],
            )?,
            Some(ENVELOPE_VERSION) => crypto::derive_message_key(
                shared_secret.as_bytes(),
                &[
                    crypto::MESSAGE_KEY_INFO_V2,
                    &ephemeral_public_key,
                    own_public_key.as_bytes(),
                ],
            )?,
            Some(_) => return Err(IdentityError::InvalidMessageCiphertext),
        });
        Ok((message_key, nonce, sealed))
    }

    fn public_keys(&self) -> Result<([u8; 32], [u8; 32]), IdentityError> {
        Ok((
            crypto::signing_public_key(&self.signing_seed)?,
            crypto::encryption_public_key(&self.encryption_secret),
        ))
    }
}

/// The `ciphertext` field of the v2 `envelope` (docs/protocol.md "Envelope v2", Sealing):
/// `plaintext` padded and sealed for the recipient's key with the ephemeral X25519 secret
/// `ephemeral_secret`, bound to the envelope's header (version, ids, `sent_at`, `nonce` already
/// set) as AAD. The caller signs the envelope after.
pub(crate) fn seal_envelope_ciphertext(
    envelope: &MessageEnvelope,
    recipient_encryption_public_key: &str,
    plaintext: &[u8],
    ephemeral_secret: &[u8; 32],
) -> Result<String, IdentityError> {
    if envelope.version.as_deref() != Some(ENVELOPE_VERSION) {
        return Err(IdentityError::InvalidMessageCiphertext);
    }
    let aad = envelope_header(envelope).ok_or(IdentityError::InvalidMessageCiphertext)?;
    let recipient_public_key: [u8; 32] = decode_b64(recipient_encryption_public_key)?
        .try_into()
        .map_err(|_| CryptoError::InvalidKeyLength)?;
    let nonce: [u8; MESSAGE_NONCE_LENGTH] = decode_b64(&envelope.nonce)?
        .try_into()
        .map_err(|_| IdentityError::InvalidMessageCiphertext)?;
    let ephemeral_secret = StaticSecret::from(*ephemeral_secret);
    let ephemeral_public_key = PublicKey::from(&ephemeral_secret);
    let shared_secret = ephemeral_secret.diffie_hellman(&PublicKey::from(recipient_public_key));
    let message_key = Zeroizing::new(crypto::derive_message_key(
        shared_secret.as_bytes(),
        &[
            crypto::MESSAGE_KEY_INFO_V2,
            ephemeral_public_key.as_bytes(),
            &recipient_public_key,
        ],
    )?);
    let padded = Zeroizing::new(crypto::pad(plaintext));
    let sealed = crypto::seal(&message_key, &nonce, aad.as_bytes(), &padded)?;
    let mut payload = BTreeMap::new();
    payload.insert("ciphertext", encode_b64(&sealed));
    payload.insert(
        "ephemeral_public_key",
        encode_b64(ephemeral_public_key.as_bytes()),
    );
    Ok(encode_b64(&serde_json::to_vec(&payload)?))
}

/// Opens `sealed` with the envelope's own key: for v2 with its header as AAD and the padding
/// removed, for a stored v1 envelope with neither.
fn open_envelope(
    message_key: &[u8; 32],
    nonce: &[u8; MESSAGE_NONCE_LENGTH],
    sealed: &[u8],
    envelope: &MessageEnvelope,
) -> Result<Vec<u8>, IdentityError> {
    match envelope.version.as_deref() {
        None => crypto::open(message_key, nonce, &[], sealed)
            .map_err(|_| IdentityError::InvalidMessageCiphertext),
        Some(ENVELOPE_VERSION) => {
            let aad = envelope_header(envelope).ok_or(IdentityError::InvalidMessageCiphertext)?;
            let padded = crypto::open(message_key, nonce, aad.as_bytes(), sealed)
                .map_err(|_| IdentityError::InvalidMessageCiphertext)?;
            crypto::unpad(padded).ok_or(IdentityError::InvalidMessageCiphertext)
        }
        Some(_) => Err(IdentityError::InvalidMessageCiphertext),
    }
}

fn random_private_key() -> Result<Zeroizing<[u8; 32]>, IdentityError> {
    let mut output = Zeroizing::new([0u8; 32]);
    ring::rand::SystemRandom::new()
        .fill(&mut *output)
        .map_err(|_| CryptoError::Random)?;
    Ok(output)
}

fn decode_private_key(value: &str) -> Result<Zeroizing<[u8; 32]>, IdentityError> {
    let decoded = Zeroizing::new(decode_b64(value)?);
    let key: [u8; 32] = decoded
        .as_slice()
        .try_into()
        .map_err(|_| IdentityError::InvalidRawExport)?;
    Ok(Zeroizing::new(key))
}

fn transfer_payload_component(payload: &str) -> Result<&str, IdentityError> {
    if let Some(query) = payload.strip_prefix("taos://transfer-account?") {
        let value = query
            .split('&')
            .find_map(|part| part.strip_prefix("payload="))
            .ok_or(IdentityError::InvalidTransferPayload)?;
        return Ok(value);
    }
    if payload.contains("://") {
        return Err(IdentityError::InvalidTransferPayload);
    }
    Ok(payload)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::crypto::verify;

    const PY_RECIPIENT_X_SECRET: [u8; 32] = [
        1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25,
        26, 27, 28, 29, 30, 31, 32,
    ];
    const PY_SIGNING_SEED: [u8; 32] = [
        32, 31, 30, 29, 28, 27, 26, 25, 24, 23, 22, 21, 20, 19, 18, 17, 16, 15, 14, 13, 12, 11, 10,
        9, 8, 7, 6, 5, 4, 3, 2, 1,
    ];

    #[test]
    fn identity_derivation_matches_python_and_swift_vectors() {
        let export = RawKeyExport::keys(
            encode_b64(&PY_SIGNING_SEED),
            encode_b64(&PY_RECIPIENT_X_SECRET),
        );
        let identity = Identity::import_raw(&export).expect("valid identity");
        assert_eq!(
            identity.account_id().expect("account id"),
            "AEdMLa1Yg4jfrbvWb5ql3OyCPRVwISKaF20kqsuxIfO"
        );
        assert_eq!(
            identity.signing_public_key().expect("signing key"),
            "PD7RRr20v975Z4znW-lJ4kWXvUSvs0JxhDNZATxFU3k"
        );
        assert_eq!(
            identity.encryption_public_key().expect("encryption key"),
            "B6N8vBQgk8i3VdwbEOhstCY3StFqqFPtC9_AsrhtHHw"
        );

        let signature = identity
            .sign(b"tao-silence interop signature message")
            .expect("sign");
        assert_eq!(
            signature,
            "KAoxgCUf7o-svTDyY6kPkyluq14_7bDIemtK3qylW1V6mCopCj5QfgB3W_A8DePttYRHmfQz8iW03nOTxrdkCQ"
        );
    }

    #[test]
    fn registration_signature_verifies() {
        let identity = Identity::import_raw(&RawKeyExport::keys(
            encode_b64(&PY_SIGNING_SEED),
            encode_b64(&PY_RECIPIENT_X_SECRET),
        ))
        .expect("valid identity");
        let registration = identity
            .registration(Some("Alice".to_string()))
            .expect("registration");
        let canonical = canonical_key_bundle(&registration);
        let signature = decode_b64(&registration.key_bundle_signature).expect("signature");
        let public_key = decode_b64(&registration.signing_public_key).expect("public key");
        verify(&public_key, canonical.as_bytes(), &signature).expect("verify signature");
    }

    #[test]
    fn a_transfer_link_imports_the_same_account() {
        let identity = Identity::generate().expect("identity");
        let link = identity
            .transfer_link("android-device", "Pixel", "https://chat.example.org", &[])
            .expect("transfer link");
        assert!(link.starts_with("taos://transfer-account?payload="));
        let imported = Identity::import_transfer_payload(&link).expect("import");
        assert_eq!(identity.account_id().unwrap(), imported.account_id().unwrap());
        let encoded = link.trim_start_matches("taos://transfer-account?payload=");
        let wrapper: serde_json::Value = serde_json::from_slice(&decode_b64(encoded).unwrap()).unwrap();
        assert_eq!(wrapper["device_id"], "android-device");
        assert_eq!(wrapper["label"], "Pixel");
        assert_eq!(wrapper["server_url"], "https://chat.example.org");
        assert!(wrapper["created_at"].as_u64().unwrap() > 1_700_000_000);
    }

    #[test]
    fn imports_the_existing_account_transfer_qr_format() {
        let export = RawKeyExport::keys(
            encode_b64(&PY_SIGNING_SEED),
            encode_b64(&PY_RECIPIENT_X_SECRET),
        );
        let transfer = serde_json::json!({
            "version": "v1",
            "kind": "tao-account-transfer",
            "created_at": 1_718_764_800,
            "device_id": "windows-device",
            "label": "Windows PC",
            "account_id": "AEdMLa1Yg4jfrbvWb5ql3OyCPRVwISKaF20kqsuxIfO",
            "server_url": "https://chat.example.org",
            "account": export,
        });
        let encoded = encode_b64(&serde_json::to_vec(&transfer).expect("encode transfer"));
        let link = format!("taos://transfer-account?payload={encoded}");
        let identity = Identity::import_transfer_payload_at(&link, 1_718_764_800 + 60).expect("import transfer QR");
        assert_eq!(
            identity.account_id().expect("account id"),
            "AEdMLa1Yg4jfrbvWb5ql3OyCPRVwISKaF20kqsuxIfO"
        );
        // Ten minutes after it was made, give or take the clocks' leeway, the same QR moves nothing.
        let made = 1_718_764_800;
        assert!(Identity::import_transfer_payload_at(&link, made + TRANSFER_LIFETIME_SECONDS + TRANSFER_CLOCK_LEEWAY_SECONDS).is_ok());
        assert!(matches!(
            Identity::import_transfer_payload_at(&link, made + TRANSFER_LIFETIME_SECONDS + TRANSFER_CLOCK_LEEWAY_SECONDS + 1),
            Err(IdentityError::TransferExpired)
        ));
        // One from the other device's future beyond the leeway is no more trusted than a stale one.
        assert!(Identity::import_transfer_payload_at(&link, made - TRANSFER_CLOCK_LEEWAY_SECONDS).is_ok());
        assert!(matches!(
            Identity::import_transfer_payload_at(&link, made - TRANSFER_CLOCK_LEEWAY_SECONDS - 1),
            Err(IdentityError::TransferExpired)
        ));
        // And the real one, now: long expired.
        assert!(matches!(Identity::import_transfer_payload(&link), Err(IdentityError::TransferExpired)));
    }

    /// A v1 envelope the Python library sealed before envelope v2: it opens the old way, whatever
    /// its header says, since v1 binds nothing to it (docs/protocol.md "Envelope v1, read only").
    #[test]
    fn decrypts_python_generated_v1_ciphertext() {
        let identity = Identity::import_raw(&RawKeyExport::keys(
            encode_b64(&PY_SIGNING_SEED),
            encode_b64(&PY_RECIPIENT_X_SECRET),
        ))
        .expect("valid identity");
        let envelope = MessageEnvelope {
            version: None,
            message_id: "m".into(),
            sender_account_id: "a".into(),
            sender_device_id: "d".into(),
            recipient_account_id: "b".into(),
            sent_at: 1,
            nonce: "CLTRXkwX77yA1f_n".into(),
            ciphertext: "eyJjaXBoZXJ0ZXh0IjoieGd2TktrdDdmR1VJZGVJcVNRdFlHc0dtc1U2alpCdjdyX2dzWGo4YzRtVlpzb1J4VlNSamUxT05WMmpmcUJYSHhNd044Z0U1Y29zN052b3hZdyIsImVwaGVtZXJhbF9wdWJsaWNfa2V5IjoiWjlKSUNlbDFFQUxjc2JzX1RuT1M1ZG9MRU4zSWxvbHFIb1BSM2ptWmlrMCJ9".into(),
            envelope_signature: String::new(),
            push_behavior: None,
            push_preview: None,
            chat_id: None,
        };
        let plaintext = identity.decrypt_envelope(&envelope).expect("decrypt");
        assert_eq!(plaintext, b"interop check: python encrypt -> rust decrypt");
    }

    #[test]
    fn encrypts_and_decrypts_between_identities() {
        let sender = Identity::generate().expect("sender");
        let recipient = Identity::generate().expect("recipient");
        let envelope = sender
            .message_envelope(
                "device",
                &recipient.account_id().expect("id"),
                &recipient.encryption_public_key().expect("public key"),
                b"hello",
                None,
                None,
                None,
            )
            .expect("envelope");
        assert_eq!(envelope.version.as_deref(), Some("v2"));
        assert!(verify_envelope_signature(
            &envelope,
            &sender.signing_public_key().expect("signing key")
        ));
        assert_eq!(recipient.decrypt_envelope(&envelope).expect("decrypt"), b"hello");
        assert!(sender.decrypt_envelope(&envelope).is_err());
        // Moved into another envelope, the ciphertext does not open, even signed again.
        let mut moved = envelope.clone();
        moved.message_id = "another".into();
        moved.envelope_signature = sender
            .sign(canonical_message(&moved).expect("canon").as_bytes())
            .expect("sign");
        assert!(verify_envelope_signature(
            &moved,
            &sender.signing_public_key().expect("signing key")
        ));
        assert!(recipient.decrypt_envelope(&moved).is_err());
        // Without its version it is no v1 envelope: the signature no longer holds.
        let mut unversioned = envelope.clone();
        unversioned.version = None;
        assert!(!verify_envelope_signature(
            &unversioned,
            &sender.signing_public_key().expect("signing key")
        ));
    }

    /// `Bot/tests/envelope_vectors.json` `envelope_v2` (docs/protocol.md "Envelope v2"): each case's
    /// canon, AAD, key and plaintext, and the sealed bytes reproduced from its ephemeral key; the
    /// padding table; the signed envelopes that must not open; the forged signatures.
    #[test]
    fn envelope_v2_vectors_agree_with_python() {
        let vectors: serde_json::Value =
            serde_json::from_str(include_str!("../tests/vectors/envelope_vectors.json"))
                .expect("vectors");
        let v2 = &vectors["envelope_v2"];
        let alice = vectors["alice"]["signing_public_key"].as_str().unwrap();
        let bob = Identity::import_raw(&RawKeyExport::keys(
            encode_b64(&[0u8; 32]),
            v2["recipient_encryption_private_key"].as_str().unwrap().to_string(),
        ))
        .expect("bob");
        assert_eq!(
            bob.encryption_public_key().unwrap(),
            v2["recipient_encryption_public_key"].as_str().unwrap()
        );
        let envelope_of = |value: &serde_json::Value| -> MessageEnvelope {
            serde_json::from_value(value.clone()).expect("envelope")
        };

        for pair in v2["padding"].as_array().unwrap() {
            let (length, padded) = (pair[0].as_u64().unwrap() as usize, pair[1].as_u64().unwrap() as usize);
            assert_eq!(crypto::padded_length(length), padded);
            let plaintext = vec![0x41u8; length];
            assert_eq!(crypto::pad(&plaintext).len(), padded);
            assert_eq!(crypto::unpad(crypto::pad(&plaintext)).unwrap(), plaintext);
        }
        assert!(crypto::unpad(vec![0u8; 256]).is_none());
        assert!(crypto::unpad(b"abc\x81".to_vec()).is_none());

        let first = envelope_of(&v2["cases"][0]["envelope"]);
        assert_eq!(
            canonical_message(&first).unwrap(),
            v2["canonical_of_first"].as_str().unwrap()
        );
        for case in v2["cases"].as_array().unwrap() {
            let envelope = envelope_of(&case["envelope"]);
            let plaintext = crypto::decode_b64(case["plaintext"].as_str().unwrap()).unwrap();
            assert!(verify_envelope_signature(&envelope, alice), "{}", case["name"]);
            assert_eq!(envelope_header(&envelope).unwrap(), case["aad"].as_str().unwrap());
            let key = bob.message_key_for_envelope(&envelope).expect("key");
            assert_eq!(encode_b64(&key[..]), case["message_key"].as_str().unwrap());
            assert_eq!(bob.decrypt_envelope(&envelope).expect("opens"), plaintext);
            assert_eq!(
                crypto::padded_length(plaintext.len()) as u64,
                case["padded_length"].as_u64().unwrap()
            );
            let ephemeral: [u8; 32] =
                crypto::decode_b64(case["ephemeral_private_key"].as_str().unwrap())
                    .unwrap()
                    .try_into()
                    .unwrap();
            let mut unsealed = envelope.clone();
            unsealed.ciphertext = String::new();
            let sealed = seal_envelope_ciphertext(
                &unsealed,
                v2["recipient_encryption_public_key"].as_str().unwrap(),
                &plaintext,
                &ephemeral,
            )
            .expect("seal");
            let wrapper: serde_json::Value =
                serde_json::from_slice(&crypto::decode_b64(&sealed).unwrap()).unwrap();
            assert_eq!(wrapper["ciphertext"], case["sealed"]);
            assert_eq!(wrapper["ephemeral_public_key"], case["ephemeral_public_key"]);
        }
        for case in v2["must_not_open"].as_array().unwrap() {
            let envelope = envelope_of(&case["envelope"]);
            assert!(verify_envelope_signature(&envelope, alice), "{}", case["why"]);
            assert!(bob.decrypt_envelope(&envelope).is_err(), "{}", case["why"]);
            assert!(bob.message_key_for_envelope(&envelope).is_err(), "{}", case["why"]);
        }
        for case in v2["invalid"].as_array().unwrap() {
            let envelope = envelope_of(&case["envelope"]);
            assert!(!verify_envelope_signature(&envelope, alice), "{}", case["why"]);
        }
    }
    fn rotation_vectors() -> serde_json::Value {
        let vectors: serde_json::Value =
            serde_json::from_str(include_str!("../tests/vectors/envelope_vectors.json")).expect("vectors");
        vectors["key_rotation"].clone()
    }

    /// The vector's alice-mac before the second rotation: gen1 keys, the first encryption key kept,
    /// its device key.
    fn vector_holder(rotation: &serde_json::Value) -> Identity {
        let holder = &rotation["package"]["holder"];
        let mut export = RawKeyExport::keys(
            holder["signing_private_key"].as_str().unwrap().to_string(),
            holder["encryption_private_key"].as_str().unwrap().to_string(),
        );
        export.account_id = Some(rotation["account_id"].as_str().unwrap().to_string());
        export.key_generation = 1;
        export.previous_encryption_private_keys = holder["previous_encryption_private_keys"]
            .as_array()
            .unwrap()
            .iter()
            .map(|key| key.as_str().unwrap().to_string())
            .collect();
        export.device_private_key = Some(rotation["package"]["device_private_key"].as_str().unwrap().to_string());
        Identity::import_raw(&export).expect("holder")
    }

    /// A transfer payload of a reissued account, as anyone could write one (docs/protocol.md "Account
    /// Transfer QR"): `signing`/`encryption` private keys, the id claimed, the generation and the chain.
    fn forged_transfer(
        signing: &str,
        encryption: &str,
        account_id: &str,
        generation: u32,
        chain: Option<serde_json::Value>,
        now: u64,
    ) -> String {
        let mut export = RawKeyExport::keys(signing.to_string(), encryption.to_string());
        if generation > 0 {
            export.account_id = Some(account_id.to_string());
            export.key_generation = generation;
        }
        let mut transfer = serde_json::json!({
            "version": "v1",
            "kind": "tao-account-transfer",
            "created_at": now,
            "device_id": "d",
            "label": "L",
            "account_id": account_id,
            "server_url": "https://evil.example.net",
            "account": export,
        });
        if let Some(chain) = chain {
            transfer["key_chain"] = chain;
        }
        encode_b64(&serde_json::to_vec(&transfer).unwrap())
    }

    /// A reissued account's id is believed only through its chain, from the key the id names to
    /// the signing key carried; the attacker's own keys under the victim's id are refused.
    #[test]
    fn a_transfer_with_someone_elses_id_and_own_keys_is_refused() {
        let rotation = rotation_vectors();
        let victim = rotation["account_id"].as_str().unwrap();
        let now = 1_790_000_000;
        let attacker = Identity::generate().unwrap();
        let attacker_keys = attacker.export_raw();
        let (signing, encryption) = (&attacker_keys.signing_private_key, &attacker_keys.encryption_private_key);
        let first_record = serde_json::json!([rotation["key_chain"][0]]);

        let no_chain = forged_transfer(signing, encryption, victim, 1, None, now);
        assert!(matches!(
            Identity::read_transfer_payload_at(&no_chain, now),
            Err(IdentityError::TransferNoKeyChain)
        ));
        assert!(IdentityError::TransferNoKeyChain.to_string().contains("older TaoS"));
        let empty_chain = forged_transfer(signing, encryption, victim, 1, Some(serde_json::json!([])), now);
        assert!(matches!(
            Identity::read_transfer_payload_at(&empty_chain, now),
            Err(IdentityError::TransferNoKeyChain)
        ));
        // The victim's real chain does not end at the attacker's key.
        let real_chain = forged_transfer(signing, encryption, victim, 1, Some(first_record.clone()), now);
        assert!(matches!(
            Identity::read_transfer_payload_at(&real_chain, now),
            Err(IdentityError::InvalidTransferPayload)
        ));
        // A chain the attacker signed starts at a key that names another account.
        let stranger = Identity::generate().unwrap();
        let forged = stranger
            .rotate_with(&serde_json::json!({"devices": [], "key_chain": []}), "x", attacker.duplicate(), 1_793_000_000_000, None)
            .unwrap();
        let own_chain = forged_transfer(signing, encryption, victim, 1, Some(serde_json::json!([forged.body["rotation"]])), now);
        assert!(matches!(
            Identity::read_transfer_payload_at(&own_chain, now),
            Err(IdentityError::InvalidTransferPayload)
        ));
        // The right keys, but a generation the chain does not have; a chain on an account that never reissued.
        let gen1 = &rotation["keys"]["gen1"];
        let (gen1_signing, gen1_encryption) =
            (gen1["signing_private_key"].as_str().unwrap(), gen1["encryption_private_key"].as_str().unwrap());
        let wrong_generation = forged_transfer(gen1_signing, gen1_encryption, victim, 2, Some(first_record.clone()), now);
        assert!(Identity::read_transfer_payload_at(&wrong_generation, now).is_err());
        let first = &rotation["keys"]["first"];
        let chain_on_first = forged_transfer(
            first["signing_private_key"].as_str().unwrap(),
            first["encryption_private_key"].as_str().unwrap(),
            victim,
            0,
            Some(first_record.clone()),
            now,
        );
        assert!(matches!(
            Identity::read_transfer_payload_at(&chain_on_first, now),
            Err(IdentityError::InvalidTransferPayload)
        ));
        // The chain that holds imports, at either generation, and says which keys it brings.
        let good = forged_transfer(gen1_signing, gen1_encryption, victim, 1, Some(first_record), now);
        let (moved, info) = Identity::read_transfer_payload_at(&good, now).expect("a chain that holds");
        assert_eq!(moved.account_id().unwrap(), victim);
        assert_eq!(info.signing_public_key, gen1["signing_public_key"].as_str().unwrap());
        assert_eq!(info.key_generation, 1);
        let gen2 = &rotation["keys"]["gen2"];
        let latest = forged_transfer(
            gen2["signing_private_key"].as_str().unwrap(),
            gen2["encryption_private_key"].as_str().unwrap(),
            victim,
            2,
            Some(rotation["key_chain"].clone()),
            now,
        );
        assert_eq!(Identity::read_transfer_payload_at(&latest, now).unwrap().0.key_generation(), 2);
    }

    #[test]
    fn the_vector_package_installs_on_its_device_only() {
        let rotation = rotation_vectors();
        let holder = vector_holder(&rotation);
        assert_eq!(holder.account_id().unwrap(), rotation["account_id"].as_str().unwrap());
        let installed = holder
            .install_key_package(&rotation["package"]["response"], "alice-mac")
            .expect("installs");
        assert_eq!(installed.account_id().unwrap(), rotation["account_id"].as_str().unwrap());
        assert_eq!(installed.key_generation(), 2);
        assert_eq!(installed.signing_public_key().unwrap(), rotation["signing_public_key"].as_str().unwrap());
        assert_eq!(installed.encryption_public_key().unwrap(), rotation["encryption_public_key"].as_str().unwrap());
        assert_eq!(
            serde_json::to_value(&installed.export_raw().previous_encryption_private_keys).unwrap(),
            rotation["package"]["installed_previous_encryption_private_keys"]
        );
        assert!(installed.has_device_key());
        // Another device's package, another device's key, or a stranger's signing key: refused.
        assert!(holder.install_key_package(&rotation["package"]["response"], "alice-phone").is_err());
        let mut wrong = holder.export_raw();
        wrong.device_private_key = Some(rotation["package"]["wrong_device_private_key"].as_str().unwrap().to_string());
        assert!(Identity::import_raw(&wrong).unwrap().install_key_package(&rotation["package"]["response"], "alice-mac").is_err());
        let mut stranger = holder.export_raw();
        stranger.signing_private_key = encode_b64(&[9u8; 32]);
        assert!(Identity::import_raw(&stranger).unwrap().install_key_package(&rotation["package"]["response"], "alice-mac").is_err());
        assert!(installed.install_key_package(&rotation["package"]["response"], "alice-mac").is_err());
    }

    /// docs/protocol.md "Device request keys": the request key is kept with the device key, never in a
    /// transfer; the certificate v2 checks for its own ids at its own generation only.
    #[test]
    fn the_request_key_stays_on_the_device_and_certifies_it() {
        let first = Identity::generate().unwrap();
        assert!(!first.has_request_key());
        assert!(first.device_key_certificate_v2("phone", 1).is_err());
        let phone = first.with_request_key().unwrap();
        assert!(phone.has_request_key() && phone.has_device_key());
        let again = phone.with_request_key().unwrap();
        assert_eq!(again.request_public_key().unwrap(), phone.request_public_key().unwrap(), "kept, not made anew");
        let stored = Identity::import_raw(&phone.export_raw()).unwrap();
        assert_eq!(stored.request_public_key().unwrap(), phone.request_public_key().unwrap());
        assert!(phone.export_for_transfer().request_private_key.is_none());
        let link = phone.transfer_link("phone", "Phone", "https://chat.example.org", &[]).unwrap();
        assert!(!link.contains("request_private_key"));
        let (moved, _) = Identity::read_transfer_payload(&link).unwrap();
        assert!(!moved.has_request_key());

        let account = first.account_id().unwrap();
        let signer = first.signing_public_key().unwrap();
        let cert = phone.device_key_certificate_v2("phone", 1_795_000_000_000).unwrap();
        assert_eq!(cert.request_public_key, phone.request_public_key().unwrap().unwrap());
        assert_eq!(crate::rotation::device_key_v2_problem(&account, "phone", &cert, &signer, 0), None);
        assert!(crate::rotation::device_key_v2_problem(&account, "mac", &cert, &signer, 0).is_some());
        assert!(crate::rotation::device_key_v2_problem(&account, "phone", &cert, &signer, 1).is_some());

        // Signed by the device: verifies under the request key, not the account's; and the other way round.
        let device = phone.sign_request_v3("https://chat.example.org", "device", "GET", "/v1/roster", "", 1, "n", b"", "phone").unwrap();
        let account_signed = phone.sign_request_v3("https://chat.example.org", "account", "GET", "/v1/roster", "", 1, "n", b"", "phone").unwrap();
        let canon = |signer: &str| crate::protocol::canonical_request_v3("https://chat.example.org", signer, "GET", "/v1/roster", "", 1, "n", b"", &account, "phone");
        let request_key = decode_b64(&cert.request_public_key).unwrap();
        let account_key = decode_b64(&signer).unwrap();
        assert!(crypto::verify(&request_key, canon("device").as_bytes(), &decode_b64(&device.signature).unwrap()).is_ok());
        assert!(crypto::verify(&account_key, canon("device").as_bytes(), &decode_b64(&device.signature).unwrap()).is_err());
        assert!(crypto::verify(&account_key, canon("account").as_bytes(), &decode_b64(&account_signed.signature).unwrap()).is_ok());
        assert!(first.sign_request_v3("https://chat.example.org", "device", "GET", "/", "", 1, "n", b"", "phone").is_err());
        assert!(phone.sign_request_v3("https://chat.example.org", "nobody", "GET", "/", "", 1, "n", b"", "phone").is_err());
    }

    /// docs/client.md "Device request keys", Rotation: a certificate v2 counts under the current key at
    /// the current generation only, a v1 one as before; the rotating device recertifies itself in the
    /// body under the new keys, and the package opens with the v2 certificate's package key.
    #[test]
    fn a_rotation_seals_to_current_v2_certificates_and_recertifies_its_device() {
        let first = Identity::generate().unwrap();
        let mac = first.with_request_key().unwrap();
        let phone = first.with_request_key().unwrap();
        let ipad = first.with_device_key().unwrap();
        let account = first.account_id().unwrap();
        let stale = {
            let mut cert = phone.device_key_certificate_v2("tablet", 5).unwrap();
            cert.key_generation = 1; // claims another generation than it was signed at
            cert
        };
        let answer = serde_json::json!({
            "devices": [
                {"device_id": "mac", "wipe": null, "device_key": mac.device_key_certificate_v2("mac", 7).unwrap()},
                {"device_id": "phone", "wipe": null, "device_key": phone.device_key_certificate_v2("phone", 7).unwrap()},
                {"device_id": "ipad", "wipe": null, "device_key": ipad.device_key_certificate("ipad").unwrap()},
                {"device_id": "tablet", "wipe": null, "device_key": stale},
                {"device_id": "elsewhere", "wipe": null, "device_key": phone.device_key_certificate_v2("phone", 7).unwrap()},
            ],
            "key_chain": [],
        });
        let outcome = mac.rotate(&answer, "mac").unwrap();
        assert_eq!(outcome.left_out, vec!["tablet".to_string(), "elsewhere".to_string()]);
        let packaged: Vec<&str> = outcome.body["packages"].as_array().unwrap().iter().map(|p| p["device_id"].as_str().unwrap()).collect();
        assert_eq!(packaged, vec!["phone", "ipad"]);
        let rotated = &outcome.identity;
        assert!(rotated.has_request_key());
        assert_eq!(rotated.request_public_key().unwrap(), mac.request_public_key().unwrap(), "the request key does not change");
        let own: crate::rotation::DeviceKeyV2 = serde_json::from_value(outcome.body["device_key"].clone()).unwrap();
        assert_eq!(own.key_generation, 1);
        assert_eq!(
            crate::rotation::device_key_v2_problem(&account, "mac", &own, &rotated.signing_public_key().unwrap(), 1),
            None
        );
        let record: crate::rotation::KeyRotation = serde_json::from_value(outcome.body["rotation"].clone()).unwrap();
        let response = serde_json::json!({"key_generation": 1, "package": outcome.body["packages"][0]["package"], "key_chain": [record]});
        let phone_now = phone.install_key_package(&response, "phone").unwrap();
        assert_eq!(phone_now.request_public_key().unwrap(), phone.request_public_key().unwrap());
        assert_eq!(phone_now.device_key_certificate_v2("phone", 8).unwrap().key_generation, 1);

        // A device without a request key sends no device_key of its own (an older build's rotation).
        let plain = ipad.rotate(&answer, "ipad").unwrap();
        assert!(plain.body.get("device_key").is_none());
    }

    /// An account of `GET /v1/devices` entries for the "Late devices" tests: `devices` with their
    /// certificates v2 as they were published, and whether the broker holds a package they did not take.
    fn listed(devices: &[(&str, &Identity, bool)], chain: &[serde_json::Value]) -> serde_json::Value {
        let entries: Vec<serde_json::Value> = devices
            .iter()
            .map(|(id, identity, waiting)| {
                let mut entry = serde_json::json!({
                    "device_id": id, "wipe": null, "device_key": identity.device_key_certificate_v2(id, 7).unwrap(),
                });
                if *waiting {
                    entry["key_package_waiting"] = serde_json::json!(true);
                }
                entry
            })
            .collect();
        serde_json::json!({"devices": entries, "key_chain": chain})
    }

    fn package_for(outcome: &KeyRotationOutcome, device_id: &str) -> Option<serde_json::Value> {
        outcome.body["packages"].as_array().unwrap().iter().find(|p| p["device_id"] == device_id).map(|p| p["package"].clone())
    }

    /// docs/protocol.md "Late devices": two reissues in a row (two erasures) while the phone is offline;
    /// it takes the last package, two generations on, and everything sealed in between opens.
    #[test]
    fn a_device_offline_through_two_reissues_keeps_the_account() {
        let first = Identity::generate().unwrap();
        let (mac, phone, tablet) =
            (first.with_request_key().unwrap(), first.with_request_key().unwrap(), first.with_request_key().unwrap());
        let one = mac.rotate(&listed(&[("mac", &mac, false), ("phone", &phone, false), ("tablet", &tablet, false)], &[]), "mac").unwrap();
        assert!(one.left_out.is_empty());
        let chain1 = vec![one.body["rotation"].clone()];
        // What the device keeps between the two is its stored export.
        let mac1 = Identity::import_raw(&serde_json::from_str(&one.identity.export_raw_json().unwrap()).unwrap()).unwrap();
        assert!(mac1.export_for_transfer().packaged_devices.is_empty(), "never in a transfer");
        // The tablet took the first package; it knows about the phone from inside it.
        let tablet1 = tablet
            .install_key_package(&serde_json::json!({"key_generation": 1, "package": package_for(&one, "tablet"), "key_chain": chain1}), "tablet")
            .unwrap();

        for (reissuer, own) in [(&mac1, "mac"), (&tablet1, "tablet")] {
            let list = listed(&[("mac", &mac1, false), ("phone", &phone, true), ("tablet", &tablet1, false)], &chain1);
            assert!(reissuer.rotation_leaves_out(&list, own).unwrap().is_empty());
            let two = reissuer.rotate(&list, own).unwrap();
            assert_eq!(two.body["leave_out"], serde_json::json!([]), "{own}");
            let chain2 = vec![chain1[0].clone(), two.body["rotation"].clone()];
            let phone2 = phone
                .install_key_package(&serde_json::json!({"key_generation": 2, "package": package_for(&two, "phone"), "key_chain": chain2}), "phone")
                .expect("the phone keeps the account");
            assert_eq!(phone2.signing_public_key().unwrap(), two.identity.signing_public_key().unwrap());
            assert_eq!(phone2.key_generation(), 2);
            let sender = Identity::generate().unwrap();
            for key in [&first, &one.identity, &two.identity] {
                let envelope = sender
                    .message_envelope("s", &first.account_id().unwrap(), &key.encryption_public_key().unwrap(), b"kept", None, None, None)
                    .unwrap();
                assert_eq!(phone2.decrypt_envelope(&envelope).unwrap(), b"kept");
            }
            // Still offline at a third one: the phone is known from the second too.
            let list = listed(&[("mac", &two.identity, false), ("phone", &phone, true)], &chain2);
            assert!(two.identity.rotation_leaves_out(&list, own).unwrap().is_empty());
        }
    }

    /// A retired key alone certifies nothing: a late device gets a package only under the id and the
    /// package key the last rotation gave one, and only while the broker holds that package.
    #[test]
    fn a_retired_key_earns_no_package_for_a_late_device() {
        let first = Identity::generate().unwrap();
        let (mac, phone) = (first.with_request_key().unwrap(), first.with_request_key().unwrap());
        let one = mac.rotate(&listed(&[("mac", &mac, false), ("phone", &phone, false)], &[]), "mac").unwrap();
        let (mac1, chain) = (&one.identity, [one.body["rotation"].clone()]);
        // A thief with the retired keys, under the phone's id with a package key of its own, and under another id.
        let thief = first.with_request_key().unwrap();
        for (why, list) in [
            ("another package key", listed(&[("phone", &thief, true)], &chain)),
            ("another device id", listed(&[("burner", &thief, true)], &chain)),
            ("the phone's certificate under another id", {
                let mut list = listed(&[("phone", &phone, true)], &chain);
                list["devices"][0]["device_id"] = serde_json::json!("burner");
                list
            }),
            ("an old broker, or no package left", listed(&[("phone", &phone, false)], &chain)),
        ] {
            let outcome = mac1.rotate(&list, "mac").unwrap();
            assert!(outcome.body["packages"].as_array().unwrap().is_empty(), "{why}");
            assert_eq!(outcome.left_out.len(), 1, "{why}");
            assert_eq!(mac1.rotation_leaves_out(&list, "mac").unwrap(), outcome.left_out, "{why}");
        }
        // Keys a client from before made: its package says nothing about the others, which changes nothing.
        let mut export = mac1.export_raw();
        export.packaged_devices.clear();
        let from_before = Identity::import_raw(&export).unwrap();
        assert!(!from_before.export_raw_json().unwrap().contains("packaged_devices"));
        assert_eq!(from_before.rotation_leaves_out(&listed(&[("phone", &phone, true)], &chain), "mac").unwrap(), ["phone"]);
    }

    /// A package stays under the broker's 16 KiB with more devices than it names.
    #[test]
    fn many_devices_still_fit_in_a_package() {
        let mac = Identity::generate().unwrap().with_request_key().unwrap();
        let ids: Vec<String> = (0..60).map(|n| format!("01234567-89AB-CDEF-0123-4567{n:08}")).collect();
        let list = listed(&ids.iter().map(|id| (id.as_str(), &mac, false)).collect::<Vec<_>>(), &[]);
        let outcome = mac.rotate(&list, "mac").unwrap();
        let largest = outcome.body["packages"].as_array().unwrap().iter().map(|p| p["package"].as_str().unwrap().len()).max().unwrap();
        assert!(largest <= 16 * 1024 / 4 * 3, "{largest}");
        assert_eq!(outcome.identity.export_raw().packaged_devices.len(), 60, "the device itself keeps them all");
    }

    #[test]
    fn request_origins_are_normalized() {
        assert_eq!(request_origin("https://Chat.Example.org/v1/x?y=1").as_deref(), Some("https://chat.example.org"));
        assert_eq!(request_origin("https://chat.example.org:443").as_deref(), Some("https://chat.example.org"));
        assert_eq!(request_origin("HTTP://10.0.2.2:80/").as_deref(), Some("http://10.0.2.2"));
        assert_eq!(request_origin("http://10.0.2.2:8080").as_deref(), Some("http://10.0.2.2:8080"));
        assert_eq!(request_origin("http://tao-silence:1033/v1").as_deref(), Some("http://tao-silence:1033"));
        assert_eq!(request_origin("https://[::1]:8443/").as_deref(), Some("https://[::1]:8443"));
        assert_eq!(request_origin("ftp://x"), None);
        assert_eq!(request_origin("https://"), None);
        assert_eq!(request_origin("https://a@b"), None);
        assert_eq!(request_origin("https://x:0"), None);
    }

    #[test]
    fn a_rotation_reaches_the_other_devices_and_leaves_out_the_rest() {
        let first = Identity::generate().unwrap();
        let mac = first.with_device_key().unwrap();
        let phone = first.with_device_key().unwrap();
        let account = first.account_id().unwrap();
        let answer = serde_json::json!({
            "devices": [
                {"device_id": "mac", "wipe": null, "device_key": mac.device_key_certificate("mac").unwrap()},
                {"device_id": "phone", "wipe": null, "device_key": phone.device_key_certificate("phone").unwrap()},
                {"device_id": "old", "wipe": null, "device_key": null},
                {"device_id": "lost", "wipe": {"state": "ordered"}, "device_key": phone.device_key_certificate("lost").unwrap()},
                {"device_id": "forged", "wipe": null, "device_key": {"public_key": phone.device_key_certificate("x").unwrap().public_key, "signature": "AAAA"}},
            ],
            "key_chain": [],
        });
        let outcome = mac.rotate(&answer, "mac").unwrap();
        assert_eq!(outcome.left_out, vec!["old".to_string(), "forged".to_string()]);
        // The broker refuses a rotation that skips an active device silently: the ones left out
        // are named (a device being erased is neither packaged nor named).
        assert_eq!(outcome.body["leave_out"], serde_json::json!(["old", "forged"]));
        let packages = outcome.body["packages"].as_array().unwrap();
        assert_eq!(packages.len(), 1);
        assert_eq!(packages[0]["device_id"], "phone");
        let record: crate::rotation::KeyRotation = serde_json::from_value(outcome.body["rotation"].clone()).unwrap();
        assert_eq!(record.generation, 1);
        let rotated = outcome.identity;
        assert_eq!(rotated.account_id().unwrap(), account);
        assert!(crate::rotation::key_chain_problem(
            &account,
            std::slice::from_ref(&record),
            &rotated.signing_public_key().unwrap(),
            Some(&rotated.encryption_public_key().unwrap())
        )
        .is_none());
        let bundle: KeyBundle = serde_json::from_value(outcome.body["key_bundle"].clone()).unwrap();
        assert_eq!(bundle.issued_at, record.issued_at);
        assert!(crate::rotation::key_bundle_verifies(
            &rotated.signing_public_key().unwrap(),
            &rotated.encryption_public_key().unwrap(),
            &bundle
        ));
        let response = serde_json::json!({"key_generation": 1, "package": packages[0]["package"], "key_chain": [record]});
        let phone_now = phone.install_key_package(&response, "phone").unwrap();
        assert_eq!(phone_now.signing_public_key().unwrap(), rotated.signing_public_key().unwrap());
        assert!(first.install_key_package(&response, "phone").is_err(), "no device key: nothing opens");

        // Mail sealed before and after both open on both devices; the first keys open only the old.
        let sender = Identity::generate().unwrap();
        let old = sender
            .message_envelope("s", &account, &first.encryption_public_key().unwrap(), b"before", None, None, None)
            .unwrap();
        let new = sender
            .message_envelope("s", &account, &rotated.encryption_public_key().unwrap(), b"after", None, None, None)
            .unwrap();
        for device in [&rotated, &phone_now] {
            assert_eq!(device.decrypt_envelope(&old).unwrap(), b"before");
            assert_eq!(device.decrypt_envelope(&new).unwrap(), b"after");
            assert_eq!(device.message_key_for_envelope(&old).unwrap()[..], first.message_key_for_envelope(&old).unwrap()[..]);
        }
        assert!(first.decrypt_envelope(&new).is_err());

        // What the device stores comes back whole; a transfer carries all but the device key.
        let stored = Identity::import_raw(&serde_json::from_str(&phone_now.export_raw_json().unwrap()).unwrap()).unwrap();
        assert_eq!(stored.account_id().unwrap(), account);
        assert_eq!(stored.key_generation(), 1);
        assert!(stored.has_device_key());
        assert_eq!(stored.decrypt_envelope(&old).unwrap(), b"before");
        assert!(stored.transfer_link("new", "New", "https://chat.example.org", &[]).is_err(), "a reissued account's link needs its chain");
        let link = stored.transfer_link("new", "New", "https://chat.example.org", std::slice::from_ref(&record)).unwrap();
        let (moved, info) = Identity::read_transfer_payload(&link).unwrap();
        assert_eq!(info.account_id, account);
        assert_eq!(moved.account_id().unwrap(), account);
        assert_eq!(moved.key_generation(), 1);
        assert!(!moved.has_device_key());
        assert_eq!(moved.decrypt_envelope(&old).unwrap(), b"before");
        assert!(!link.contains("device_private_key"));

        // docs/protocol.md "Retired keys": a certificate the retired key made (the mac's from before
        // the rotation) gets no package from the next rotation; the mac certifies its key again.
        let stale = serde_json::json!({
            "devices": [{"device_id": "mac", "wipe": null, "device_key": mac.device_key_certificate("mac").unwrap()}],
            "key_chain": [record],
        });
        assert_eq!(phone_now.rotate(&stale, "phone").unwrap().left_out, vec!["mac".to_string()]);
        // A second rotation, from the phone, follows the chain and reaches the mac.
        let answer = serde_json::json!({
            "devices": [{"device_id": "mac", "wipe": null, "device_key": rotated.device_key_certificate("mac").unwrap()}],
            "key_chain": [record],
        });
        let again = phone_now.rotate(&answer, "phone").unwrap();
        let record2: crate::rotation::KeyRotation = serde_json::from_value(again.body["rotation"].clone()).unwrap();
        assert_eq!(record2.generation, 2);
        let mac_now = rotated
            .install_key_package(
                &serde_json::json!({"key_generation": 2, "package": again.body["packages"][0]["package"], "key_chain": [record, record2]}),
                "mac",
            )
            .unwrap();
        assert_eq!(mac_now.signing_public_key().unwrap(), again.identity.signing_public_key().unwrap());
        assert_eq!(mac_now.decrypt_envelope(&old).unwrap(), b"before");
        assert_eq!(mac_now.decrypt_envelope(&new).unwrap(), b"after");
        // Keys a newer chain retired (another device was first) are refused before anything is signed.
        let newer = serde_json::json!({"devices": [], "key_chain": [record, record2]});
        assert!(rotated.rotate(&newer, "mac").is_err());
    }

}
