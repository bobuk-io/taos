//! Server-side crypto for server-trusted bots.
//!
//! A "server-trusted bot" is NOT end-to-end encrypted: the server holds the bot's private keys and
//! performs, on the bot's behalf, the exact same message crypto a human client would run locally.
//! This module therefore has to reproduce `Bot/tao_bot/crypto.py` **byte-for-byte** so that a human
//! recipient's client (Swift/Python/web) can decrypt a bot's message with no changes:
//!
//! * X25519 ECDH with a fresh ephemeral key per message (RFC 7748, matches PyCA `exchange()`).
//! * Envelope v2 (docs/protocol.md "Envelope v2"): HKDF-SHA256, empty salt, `info =
//!   "tao-silence:message:v2" || epk || rpk`, 32-byte output; the plaintext padded with 0x80 and
//!   zeros to 256 B / 1 KiB / 4 KiB / multiples of 4 KiB; ChaCha20-Poly1305 with the envelope's
//!   random 12-byte nonce and its header (the canon up to the nonce line) as AAD, tag appended
//!   (`ct || tag`). A stored v1 envelope opens with `info = "tao-silence-message-v1"`, no AAD and
//!   no padding.
//! * The ciphertext wrapper is compact, key-sorted JSON `{"ciphertext":..,"ephemeral_public_key":..}`
//!   base64url-no-pad encoded, exactly like Python's `json_bytes` + `b64encode`.
//! * Ed25519 signatures over the canonical strings (deterministic, RFC 8032 — identical across
//!   ring / dalek / PyCA, so existing verifiers accept them unchanged).
//!
//! `ring` cannot load a *static* X25519 private key from raw bytes (its agreement API only exposes
//! one-shot ephemeral keys), so the bot's reusable decryption key is handled with `x25519-dalek`;
//! everything else (Ed25519 signing, HKDF, ChaCha20-Poly1305) uses `ring`, already a dependency.

use std::collections::BTreeMap;

use ring::aead::{Aad, CHACHA20_POLY1305, LessSafeKey, Nonce, UnboundKey};
use ring::hkdf;
use ring::rand::{SecureRandom, SystemRandom};
use ring::signature::{Ed25519KeyPair, KeyPair};
use serde::Deserialize;
use x25519_dalek::{PublicKey, StaticSecret};
use zeroize::Zeroize;

use crate::crypto::{CryptoError, account_id_from_signing_key, decode_b64, encode_b64};
use crate::protocol::{ENVELOPE_VERSION, MessageEnvelope, envelope_header};

/// HKDF info of a v2 envelope's key, followed by epk and rpk (Bot/tao_bot/crypto.py
/// `MESSAGE_KEY_INFO_V2`), and of a stored v1 envelope's.
const MESSAGE_KEY_INFO_V2: &[u8] = b"tao-silence:message:v2";
const MESSAGE_KEY_INFO_V1: &[u8] = b"tao-silence-message-v1";
/// docs/protocol.md "Envelope v2", Padding: the buckets; past the last, multiples of it.
const PADDING_BUCKETS: [usize; 3] = [256, 1024, 4096];
const MESSAGE_NONCE_LEN: usize = 12;
const KEY_LEN: usize = 32;

#[derive(Debug, PartialEq, Eq)]
pub enum BotCryptoError {
    InvalidBase64,
    InvalidKeyLength,
    Encryption,
    Decryption,
    Signing,
    Json,
    MissingMasterKey,
}

impl From<CryptoError> for BotCryptoError {
    fn from(value: CryptoError) -> Self {
        match value {
            CryptoError::InvalidBase64 => Self::InvalidBase64,
            CryptoError::InvalidSignature => Self::Decryption,
        }
    }
}

/// A freshly generated bot key bundle. Raw private material — never log or serialize in the clear.
pub struct BotSecretKeys {
    /// Ed25519 signing seed (32 bytes).
    pub ed_seed: [u8; 32],
    /// X25519 encryption secret (32 bytes).
    pub x_secret: [u8; 32],
}

impl Drop for BotSecretKeys {
    fn drop(&mut self) {
        self.ed_seed.zeroize();
        self.x_secret.zeroize();
    }
}

/// Inner JSON wrapper of a message ciphertext (see `encrypt_for`).
#[derive(Deserialize)]
struct InnerPayload {
    ephemeral_public_key: String,
    ciphertext: String,
}

/// Generate a new bot key bundle from the process CSPRNG.
pub fn generate_keys(rng: &SystemRandom) -> Result<BotSecretKeys, BotCryptoError> {
    let mut ed_seed = [0u8; 32];
    let mut x_secret = [0u8; 32];
    rng.fill(&mut ed_seed)
        .map_err(|_| BotCryptoError::Encryption)?;
    rng.fill(&mut x_secret)
        .map_err(|_| BotCryptoError::Encryption)?;
    Ok(BotSecretKeys { ed_seed, x_secret })
}

/// Derive the base64url public keys and the account id for a bot key bundle. The account id is
/// `base62(sha256(signing_public_key))`, matching `crypto::account_id_from_signing_key`.
pub fn derive_identity(keys: &BotSecretKeys) -> Result<(String, String, String), BotCryptoError> {
    let key_pair =
        Ed25519KeyPair::from_seed_unchecked(&keys.ed_seed).map_err(|_| BotCryptoError::Signing)?;
    let signing_public_key = encode_b64(key_pair.public_key().as_ref());
    let secret = StaticSecret::from(keys.x_secret);
    let encryption_public_key = encode_b64(PublicKey::from(&secret).as_bytes());
    let account_id =
        account_id_from_signing_key(&signing_public_key).map_err(BotCryptoError::from)?;
    Ok((account_id, signing_public_key, encryption_public_key))
}

/// Ed25519-sign `message` with the bot's signing seed, returning a base64url signature.
pub fn sign_ed25519(ed_seed: &[u8; 32], message: &[u8]) -> Result<String, BotCryptoError> {
    let key_pair =
        Ed25519KeyPair::from_seed_unchecked(ed_seed).map_err(|_| BotCryptoError::Signing)?;
    Ok(encode_b64(key_pair.sign(message).as_ref()))
}

/// The `ciphertext` field of the v2 `envelope` (docs/protocol.md "Envelope v2", Sealing): `plaintext`
/// padded and sealed for the recipient's base64url X25519 key with a fresh ephemeral key, bound to
/// the envelope's header (version, ids, `sent_at` and `nonce` already set) as AAD. Byte-compatible
/// with `seal_envelope_ciphertext` in the Python bot library; the caller signs after.
pub fn seal_envelope_ciphertext(
    envelope: &MessageEnvelope,
    recipient_encryption_public_key: &str,
    plaintext: &[u8],
    rng: &SystemRandom,
) -> Result<String, BotCryptoError> {
    let mut ephemeral = [0u8; 32];
    rng.fill(&mut ephemeral)
        .map_err(|_| BotCryptoError::Encryption)?;
    let sealed = seal_with_ephemeral(envelope, recipient_encryption_public_key, plaintext, &ephemeral);
    ephemeral.zeroize();
    sealed
}

fn seal_with_ephemeral(
    envelope: &MessageEnvelope,
    recipient_encryption_public_key: &str,
    plaintext: &[u8],
    ephemeral: &[u8; 32],
) -> Result<String, BotCryptoError> {
    if envelope.version.as_deref() != Some(ENVELOPE_VERSION) {
        return Err(BotCryptoError::Encryption);
    }
    let recipient_public = public_key_from_b64(recipient_encryption_public_key)?;
    let ephemeral_secret = StaticSecret::from(*ephemeral);
    let ephemeral_public = PublicKey::from(&ephemeral_secret);
    let shared = ephemeral_secret.diffie_hellman(&recipient_public);
    let mut message_key = derive_message_key(
        shared.as_bytes(),
        &[MESSAGE_KEY_INFO_V2, ephemeral_public.as_bytes(), recipient_public.as_bytes()],
    );
    let nonce = nonce_from_b64(&envelope.nonce)?;
    let mut padded = pad(plaintext);
    let sealed = aead_seal(
        &message_key,
        &nonce,
        envelope_header(envelope).as_bytes(),
        &padded,
    );
    padded.zeroize();
    message_key.zeroize();
    let sealed = sealed?;

    // Compact, key-sorted JSON — a BTreeMap yields the same ordering + separators as Python's
    // json.dumps(sort_keys=True, separators=(",",":")).
    let mut wrapper: BTreeMap<&str, String> = BTreeMap::new();
    wrapper.insert("ciphertext", encode_b64(&sealed));
    wrapper.insert(
        "ephemeral_public_key",
        encode_b64(ephemeral_public.as_bytes()),
    );
    let wrapper_json = serde_json::to_vec(&wrapper).map_err(|_| BotCryptoError::Json)?;
    Ok(encode_b64(&wrapper_json))
}

/// Decrypt an envelope addressed to the bot with its X25519 secret: v2 with the header as AAD and
/// the padding removed, or a stored v1 one the old way. Mirrors `AccountKeys.decrypt_from_payload`
/// in the Python bot library.
pub fn decrypt_envelope(
    x_secret: &[u8; 32],
    envelope: &MessageEnvelope,
) -> Result<Vec<u8>, BotCryptoError> {
    let wrapper_bytes = decode_b64(&envelope.ciphertext).map_err(BotCryptoError::from)?;
    let wrapper: InnerPayload =
        serde_json::from_slice(&wrapper_bytes).map_err(|_| BotCryptoError::Json)?;

    let ephemeral_public = public_key_from_b64(&wrapper.ephemeral_public_key)?;
    let secret = StaticSecret::from(*x_secret);
    let own_public = PublicKey::from(&secret);
    let shared = secret.diffie_hellman(&ephemeral_public);
    let mut message_key = match envelope.version.as_deref() {
        None => derive_message_key(shared.as_bytes(), &[MESSAGE_KEY_INFO_V1]),
        Some(ENVELOPE_VERSION) => derive_message_key(
            shared.as_bytes(),
            &[MESSAGE_KEY_INFO_V2, ephemeral_public.as_bytes(), own_public.as_bytes()],
        ),
        Some(_) => return Err(BotCryptoError::Decryption),
    };
    let opened = open_with_message_key(&message_key, envelope);
    message_key.zeroize();
    opened
}

/// Open an envelope with its own message key (docs/protocol.md "Reports", `message_key`): the
/// inner `ciphertext` of the JSON the envelope's `ciphertext` field encodes, with the envelope's
/// `nonce` — for v2 with its header as AAD and the padding removed, for a stored v1 envelope as
/// ChaCha20-Poly1305 without AAD. The ephemeral public key is not needed: the key is already the
/// HKDF output of the envelope's own sealing.
pub fn open_with_message_key(
    message_key: &[u8; KEY_LEN],
    envelope: &MessageEnvelope,
) -> Result<Vec<u8>, BotCryptoError> {
    let wrapper_bytes = decode_b64(&envelope.ciphertext).map_err(BotCryptoError::from)?;
    let wrapper: InnerPayload =
        serde_json::from_slice(&wrapper_bytes).map_err(|_| BotCryptoError::Json)?;
    let nonce_bytes = nonce_from_b64(&envelope.nonce)?;
    let sealed = decode_b64(&wrapper.ciphertext).map_err(BotCryptoError::from)?;
    match envelope.version.as_deref() {
        None => aead_open(message_key, &nonce_bytes, &[], &sealed),
        Some(ENVELOPE_VERSION) => {
            let padded = aead_open(
                message_key,
                &nonce_bytes,
                envelope_header(envelope).as_bytes(),
                &sealed,
            )?;
            unpad(padded).ok_or(BotCryptoError::Decryption)
        }
        Some(_) => Err(BotCryptoError::Decryption),
    }
}

/// How long a `length`-byte plaintext is once padded (docs/protocol.md "Envelope v2", Padding).
fn padded_length(length: usize) -> usize {
    let need = length + 1;
    if let Some(bucket) = PADDING_BUCKETS.iter().find(|bucket| need <= **bucket) {
        return *bucket;
    }
    let step = PADDING_BUCKETS[PADDING_BUCKETS.len() - 1];
    need.div_ceil(step) * step
}

/// `plaintext` || 0x80 || 0x00.. to `padded_length`.
fn pad(plaintext: &[u8]) -> Vec<u8> {
    let mut padded = Vec::with_capacity(padded_length(plaintext.len()));
    padded.extend_from_slice(plaintext);
    padded.push(0x80);
    padded.resize(padded_length(plaintext.len()), 0);
    padded
}

/// `padded` without its trailing zeros and its 0x80 marker; `None` without a marker.
fn unpad(mut padded: Vec<u8>) -> Option<Vec<u8>> {
    let end = padded.iter().rposition(|byte| *byte != 0)?;
    if padded[end] != 0x80 {
        return None;
    }
    padded.truncate(end);
    Some(padded)
}

/// Read the 32-byte at-rest master key from `TAO_BOT_MASTER_KEY` (base64url).
pub fn master_key_from_env() -> Result<[u8; 32], BotCryptoError> {
    let raw = std::env::var("TAO_BOT_MASTER_KEY").map_err(|_| BotCryptoError::MissingMasterKey)?;
    let raw = raw.trim();
    if raw.is_empty() {
        return Err(BotCryptoError::MissingMasterKey);
    }
    let bytes = decode_b64(raw).map_err(BotCryptoError::from)?;
    bytes
        .try_into()
        .map_err(|_| BotCryptoError::InvalidKeyLength)
}

/// Encrypt a bot secret at rest under the master key. `aad` binds the ciphertext to its row
/// (we pass the bot account id). Returns `(ciphertext_b64, nonce_b64)`.
pub fn seal_secret(
    master_key: &[u8; 32],
    plaintext: &[u8],
    aad: &[u8],
    rng: &SystemRandom,
) -> Result<(String, String), BotCryptoError> {
    let mut nonce = [0u8; MESSAGE_NONCE_LEN];
    rng.fill(&mut nonce)
        .map_err(|_| BotCryptoError::Encryption)?;
    let sealed = aead_seal(master_key, &nonce, aad, plaintext)?;
    Ok((encode_b64(&sealed), encode_b64(&nonce)))
}

/// Decrypt a bot secret sealed with `seal_secret`.
pub fn open_secret(
    master_key: &[u8; 32],
    ciphertext: &str,
    nonce: &str,
    aad: &[u8],
) -> Result<Vec<u8>, BotCryptoError> {
    let nonce_bytes = nonce_from_b64(nonce)?;
    let sealed = decode_b64(ciphertext).map_err(BotCryptoError::from)?;
    aead_open(master_key, &nonce_bytes, aad, &sealed)
}

fn public_key_from_b64(value: &str) -> Result<PublicKey, BotCryptoError> {
    let bytes = decode_b64(value).map_err(BotCryptoError::from)?;
    let array: [u8; 32] = bytes
        .try_into()
        .map_err(|_| BotCryptoError::InvalidKeyLength)?;
    Ok(PublicKey::from(array))
}

fn nonce_from_b64(value: &str) -> Result<[u8; MESSAGE_NONCE_LEN], BotCryptoError> {
    let bytes = decode_b64(value).map_err(BotCryptoError::from)?;
    bytes
        .try_into()
        .map_err(|_| BotCryptoError::InvalidKeyLength)
}

fn derive_message_key(shared: &[u8], info: &[&[u8]]) -> [u8; KEY_LEN] {
    // Empty salt == Python `salt=None`: HMAC zero-pads any short/empty salt to the 64-byte block,
    // so an empty salt and a 32-zero-byte salt derive the identical PRK. `info` is the
    // concatenation of its parts.
    let prk = hkdf::Salt::new(hkdf::HKDF_SHA256, &[]).extract(shared);
    let okm = prk
        .expand(info, HkdfLen(KEY_LEN))
        .expect("hkdf expand with a valid length never fails");
    let mut out = [0u8; KEY_LEN];
    okm.fill(&mut out)
        .expect("hkdf fill into a matching-length buffer never fails");
    out
}

/// Length adapter so `ring::hkdf` can emit a raw 32-byte key.
struct HkdfLen(usize);

impl hkdf::KeyType for HkdfLen {
    fn len(&self) -> usize {
        self.0
    }
}

fn aead_seal(
    key: &[u8; KEY_LEN],
    nonce: &[u8; MESSAGE_NONCE_LEN],
    aad: &[u8],
    plaintext: &[u8],
) -> Result<Vec<u8>, BotCryptoError> {
    let unbound =
        UnboundKey::new(&CHACHA20_POLY1305, key).map_err(|_| BotCryptoError::Encryption)?;
    let sealing_key = LessSafeKey::new(unbound);
    let mut in_out = plaintext.to_vec();
    sealing_key
        .seal_in_place_append_tag(
            Nonce::assume_unique_for_key(*nonce),
            Aad::from(aad),
            &mut in_out,
        )
        .map_err(|_| BotCryptoError::Encryption)?;
    Ok(in_out)
}

fn aead_open(
    key: &[u8; KEY_LEN],
    nonce: &[u8; MESSAGE_NONCE_LEN],
    aad: &[u8],
    ciphertext_and_tag: &[u8],
) -> Result<Vec<u8>, BotCryptoError> {
    let unbound =
        UnboundKey::new(&CHACHA20_POLY1305, key).map_err(|_| BotCryptoError::Decryption)?;
    let opening_key = LessSafeKey::new(unbound);
    let mut in_out = ciphertext_and_tag.to_vec();
    let plaintext = opening_key
        .open_in_place(
            Nonce::assume_unique_for_key(*nonce),
            Aad::from(aad),
            &mut in_out,
        )
        .map_err(|_| BotCryptoError::Decryption)?;
    Ok(plaintext.to_vec())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::crypto::verify_ed25519;
    use crate::protocol::canonical_message;

    // Fixed recipient X25519 secret used to produce the Python interop vector below. Any 32 bytes
    // work as a raw scalar; x25519-dalek clamps on use exactly like PyCA.
    const PY_RECIPIENT_X_SECRET: [u8; 32] = [
        1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25,
        26, 27, 28, 29, 30, 31, 32,
    ];

    // Fixed Ed25519 seed used for the deterministic signature interop vector below.
    const PY_ED_SEED: [u8; 32] = [
        32, 31, 30, 29, 28, 27, 26, 25, 24, 23, 22, 21, 20, 19, 18, 17, 16, 15, 14, 13, 12, 11, 10,
        9, 8, 7, 6, 5, 4, 3, 2, 1,
    ];

    fn envelope_of(value: &serde_json::Value) -> MessageEnvelope {
        serde_json::from_value(value.clone()).unwrap()
    }

    /// The shared `message_key` vector (Bot/tests/envelope_vectors.json), a stored v1 envelope: the
    /// recipient's key derives the vector's key, and that key alone opens the envelope.
    #[test]
    fn the_message_key_vector_derives_and_opens() {
        let vectors: serde_json::Value =
            serde_json::from_str(include_str!("../../Bot/tests/envelope_vectors.json")).unwrap();
        let vector = &vectors["message_key"];
        let envelope = envelope_of(&vector["envelope"]);
        assert_eq!(envelope.version, None);
        let secret: [u8; 32] = decode_b64(vector["recipient_encryption_private_key"].as_str().unwrap())
            .unwrap()
            .try_into()
            .unwrap();
        let wrapper: InnerPayload =
            serde_json::from_slice(&decode_b64(&envelope.ciphertext).unwrap()).unwrap();
        let shared = StaticSecret::from(secret)
            .diffie_hellman(&public_key_from_b64(&wrapper.ephemeral_public_key).unwrap());
        let key = derive_message_key(shared.as_bytes(), &[MESSAGE_KEY_INFO_V1]);
        assert_eq!(encode_b64(&key), vector["message_key"].as_str().unwrap());
        let plaintext = open_with_message_key(&key, &envelope).unwrap();
        assert_eq!(
            String::from_utf8(plaintext.clone()).unwrap(),
            vector["plaintext"].as_str().unwrap()
        );
        assert_eq!(decrypt_envelope(&secret, &envelope).unwrap(), plaintext);
        let mut wrong = key;
        wrong[0] ^= 1;
        assert!(open_with_message_key(&wrong, &envelope).is_err());
    }

    /// `envelope_v2` (docs/protocol.md "Envelope v2"): each case's key opens it — a report's key
    /// included — its sealed bytes are reproduced from its ephemeral key, and the signed envelopes
    /// that must not open do not.
    #[test]
    fn the_envelope_v2_vectors_open_and_seal_byte_for_byte() {
        let vectors: serde_json::Value =
            serde_json::from_str(include_str!("../../Bot/tests/envelope_vectors.json")).unwrap();
        let v2 = &vectors["envelope_v2"];
        let secret: [u8; 32] = decode_b64(v2["recipient_encryption_private_key"].as_str().unwrap())
            .unwrap()
            .try_into()
            .unwrap();
        let alice = vectors["alice"]["signing_public_key"].as_str().unwrap();
        for pair in v2["padding"].as_array().unwrap() {
            let length = pair[0].as_u64().unwrap() as usize;
            assert_eq!(padded_length(length) as u64, pair[1].as_u64().unwrap());
            assert_eq!(unpad(pad(&vec![7u8; length])).unwrap(), vec![7u8; length]);
        }
        for case in v2["cases"].as_array().unwrap() {
            let envelope = envelope_of(&case["envelope"]);
            assert!(
                crate::crypto::verify_ed25519(
                    alice,
                    canonical_message(&envelope).as_bytes(),
                    &envelope.envelope_signature
                )
                .is_ok()
            );
            assert_eq!(envelope_header(&envelope), case["aad"].as_str().unwrap());
            let plaintext = decode_b64(case["plaintext"].as_str().unwrap()).unwrap();
            assert_eq!(decrypt_envelope(&secret, &envelope).unwrap(), plaintext);
            let key: [u8; 32] = decode_b64(case["message_key"].as_str().unwrap())
                .unwrap()
                .try_into()
                .unwrap();
            assert_eq!(open_with_message_key(&key, &envelope).unwrap(), plaintext);
            let ephemeral: [u8; 32] = decode_b64(case["ephemeral_private_key"].as_str().unwrap())
                .unwrap()
                .try_into()
                .unwrap();
            let sealed = seal_with_ephemeral(
                &envelope,
                v2["recipient_encryption_public_key"].as_str().unwrap(),
                &plaintext,
                &ephemeral,
            )
            .unwrap();
            assert_eq!(sealed, envelope.ciphertext, "{}", case["name"]);
        }
        for case in v2["must_not_open"].as_array().unwrap() {
            let envelope = envelope_of(&case["envelope"]);
            assert!(decrypt_envelope(&secret, &envelope).is_err(), "{}", case["why"]);
        }
    }

    #[test]
    fn round_trips_within_rust() {
        let rng = SystemRandom::new();
        let keys = generate_keys(&rng).unwrap();
        let (_account_id, _signing_pub, encryption_pub) = derive_identity(&keys).unwrap();

        let plaintext = b"hello from the server-trusted bot";
        let mut envelope = MessageEnvelope {
            version: Some(ENVELOPE_VERSION.to_string()),
            message_id: "m-1".into(),
            sender_account_id: "bot".into(),
            sender_device_id: "server".into(),
            recipient_account_id: "recipient".into(),
            sent_at: 1_700_000_000_000,
            nonce: encode_b64(&[9u8; 12]),
            ciphertext: String::new(),
            envelope_signature: String::new(),
            push_behavior: None,
            push_preview: None,
            push_image_url: None,
            server_sequence: None,
            delegated_by: None,
            accepted_at_ms: None,
            chat_id: None,
            client_message_id: None,
            target_client_message_id: None,
            thread_root_id: None,
            file_ids: None,
            supersede: None,
        };
        envelope.ciphertext =
            seal_envelope_ciphertext(&envelope, &encryption_pub, plaintext, &rng).unwrap();
        assert_eq!(decrypt_envelope(&keys.x_secret, &envelope).unwrap(), plaintext);
        // The header is bound: another id does not open.
        envelope.message_id = "m-2".into();
        assert!(decrypt_envelope(&keys.x_secret, &envelope).is_err());
    }

    #[test]
    fn envelope_signature_verifies() {
        let rng = SystemRandom::new();
        let keys = generate_keys(&rng).unwrap();
        let (account_id, signing_pub, _enc) = derive_identity(&keys).unwrap();

        let envelope = MessageEnvelope {
            version: Some(crate::protocol::ENVELOPE_VERSION.to_string()),
            message_id: "m-1".into(),
            sender_account_id: account_id.clone(),
            sender_device_id: "server".into(),
            recipient_account_id: "recipient".into(),
            sent_at: 1_700_000_000_000,
            nonce: "bm9uY2U".into(),
            ciphertext: "Y2lwaGVy".into(),
            envelope_signature: String::new(),
            push_behavior: None,
            push_preview: None,
            push_image_url: None,
            server_sequence: None,
            delegated_by: None,
            accepted_at_ms: None,
            chat_id: None,
            client_message_id: None,
            target_client_message_id: None,
            thread_root_id: None,
            file_ids: None,
            supersede: None,
        };
        let canonical = canonical_message(&envelope);
        let signature = sign_ed25519(&keys.ed_seed, canonical.as_bytes()).unwrap();
        assert!(verify_ed25519(&signing_pub, canonical.as_bytes(), &signature).is_ok());
    }

    #[test]
    fn at_rest_seal_open_round_trip() {
        let rng = SystemRandom::new();
        let master_key = [7u8; 32];
        let secret = b"super secret seed bytes";
        let aad = b"bot-account-id";
        let (ciphertext, nonce) = seal_secret(&master_key, secret, aad, &rng).unwrap();
        let opened = open_secret(&master_key, &ciphertext, &nonce, aad).unwrap();
        assert_eq!(opened, secret);

        // Wrong AAD must fail (binds the ciphertext to its account row).
        assert!(open_secret(&master_key, &ciphertext, &nonce, b"other").is_err());
    }

    // Vectors below are produced by Bot/tao_bot/crypto.py so the Rust implementation is proven
    // byte-compatible with the human clients. Regenerate them by running the interop snippet in
    // the plan against Bot/ if the wire format ever changes.
    const PY_RECIPIENT_PUB: &str = "B6N8vBQgk8i3VdwbEOhstCY3StFqqFPtC9_AsrhtHHw";
    const PY_ACCOUNT_ID: &str = "AEdMLa1Yg4jfrbvWb5ql3OyCPRVwISKaF20kqsuxIfO";
    const PY_SIGNING_PUB: &str = "PD7RRr20v975Z4znW-lJ4kWXvUSvs0JxhDNZATxFU3k";

    #[test]
    fn decrypts_python_generated_v1_vector() {
        // A v1 envelope the Python library sealed before envelope v2 (recipient key =
        // PY_RECIPIENT_X_SECRET): v1 binds nothing to the header, so any header opens it.
        const PY_PLAINTEXT: &[u8] = b"interop check: python encrypt -> rust decrypt";
        let envelope = envelope_of(&serde_json::json!({
            "message_id": "m",
            "sender_account_id": "a",
            "sender_device_id": "d",
            "recipient_account_id": "b",
            "sent_at": 1,
            "nonce": "CLTRXkwX77yA1f_n",
            "ciphertext": "eyJjaXBoZXJ0ZXh0IjoieGd2TktrdDdmR1VJZGVJcVNRdFlHc0dtc1U2alpCdjdyX2dzWGo4YzRtVlpzb1J4VlNSamUxT05WMmpmcUJYSHhNd044Z0U1Y29zN052b3hZdyIsImVwaGVtZXJhbF9wdWJsaWNfa2V5IjoiWjlKSUNlbDFFQUxjc2JzX1RuT1M1ZG9MRU4zSWxvbHFIb1BSM2ptWmlrMCJ9",
            "envelope_signature": "",
        }));
        let decrypted = decrypt_envelope(&PY_RECIPIENT_X_SECRET, &envelope).unwrap();
        assert_eq!(decrypted, PY_PLAINTEXT);
    }

    #[test]
    fn signature_matches_python() {
        // Deterministic Ed25519 signature of PY_SIG_MESSAGE under PY_ED_SEED, produced by Python.
        const PY_SIG_MESSAGE: &[u8] = b"tao-silence interop signature message";
        const PY_SIGNATURE: &str = "KAoxgCUf7o-svTDyY6kPkyluq14_7bDIemtK3qylW1V6mCopCj5QfgB3W_A8DePttYRHmfQz8iW03nOTxrdkCQ";
        let signature = sign_ed25519(&PY_ED_SEED, PY_SIG_MESSAGE).unwrap();
        assert_eq!(signature, PY_SIGNATURE);
    }

    #[test]
    fn identity_derivation_matches_python() {
        let keys = BotSecretKeys {
            ed_seed: PY_ED_SEED,
            x_secret: PY_RECIPIENT_X_SECRET,
        };
        let (account_id, signing_pub, encryption_pub) = derive_identity(&keys).unwrap();
        assert_eq!(signing_pub, PY_SIGNING_PUB);
        assert_eq!(account_id, PY_ACCOUNT_ID);
        assert_eq!(encryption_pub, PY_RECIPIENT_PUB);
    }
}
