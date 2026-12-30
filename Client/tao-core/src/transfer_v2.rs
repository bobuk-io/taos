//! docs/protocol.md "Account transfer v2" (schema 46): the QR is an invitation with no keys in it.
//! The device with the account (A) makes a one-time X25519 **offer** pair and a 32-byte secret and
//! shows `taos://link-device?v=2&server=…&t=…&s=…&k=…`; the new device (N) answers through the broker
//! with a one-time **join** pair, a fetch token and a proof (HMAC under the secret); both show the
//! same six-digit code; A seals the ordinary transfer payload to N's key. Pinned by the shared
//! vectors (`tests/vectors/transfer_v2_vectors.json`, a copy of `Bot/tests/transfer_v2_vectors.json`).

use ring::{hkdf, hmac};
use thiserror::Error;
use x25519_dalek::{PublicKey, StaticSecret};
use zeroize::Zeroizing;

use crate::crypto::{self, decode_b64, encode_b64, random_bytes, sha256_hex};
use crate::identity::normalize_server_origin;

const LINK_PREFIX: &str = "taos://link-device?";
const JOIN_DOMAIN: &str = "tao-silence:transfer-join:v2";
const CODE_INFO: &[u8] = b"tao-silence:transfer-code:v2";
const PAYLOAD_INFO: &[u8] = b"tao-silence:transfer:v2";
const NONCE_LENGTH: usize = 12;
const TAG_LENGTH: usize = 16;

#[derive(Debug, Error, PartialEq, Eq)]
pub enum TransferV2Error {
    /// The link is not a v2 transfer link (docs/protocol.md "Account transfer v2", The link).
    #[error("this is not a TaoS transfer code")]
    InvalidLink,
    /// A key that is not 32 bytes, or an exchange that gives all zeros.
    #[error("invalid transfer key")]
    InvalidKey,
    /// The sealed payload does not open with this join key and transfer.
    #[error("this transfer did not come through: show a new code on the other device")]
    NotOpened,
    /// The opened payload is not a transfer payload, or names another server than the link.
    #[error("invalid transfer payload")]
    InvalidPayload,
    #[error("random number generation failed")]
    Random,
}

/// A v2 link, read and checked.
#[derive(Clone, PartialEq, Eq)]
pub struct TransferV2Link {
    /// The server's normalized origin.
    pub server: String,
    pub transfer_id: String,
    pub secret: Zeroizing<[u8; 32]>,
    pub offer_public_key: [u8; 32],
}

impl std::fmt::Debug for TransferV2Link {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter
            .debug_struct("TransferV2Link")
            .field("server", &self.server)
            .field("transfer_id", &self.transfer_id)
            .finish_non_exhaustive()
    }
}

fn is_transfer_id(value: &str) -> bool {
    (1..=64).contains(&value.len())
        && value.bytes().all(|byte| byte.is_ascii_alphanumeric() || byte == b'-' || byte == b'_')
}

fn key_32(value: &str) -> Option<[u8; 32]> {
    decode_b64(value).ok()?.try_into().ok()
}

/// Percent-decoding of a query value; `+` is a space (as a form encoder writes one).
fn percent_decode(value: &str) -> Option<String> {
    let bytes = value.as_bytes();
    let mut output = Vec::with_capacity(bytes.len());
    let mut index = 0;
    while index < bytes.len() {
        match bytes[index] {
            b'%' => {
                let hex = value.get(index + 1..index + 3)?;
                output.push(u8::from_str_radix(hex, 16).ok()?);
                index += 3;
            }
            b'+' => {
                output.push(b' ');
                index += 1;
            }
            byte => {
                output.push(byte);
                index += 1;
            }
        }
    }
    String::from_utf8(output).ok()
}

fn percent_encode(value: &str) -> String {
    value
        .bytes()
        .map(|byte| match byte {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => (byte as char).to_string(),
            _ => format!("%{byte:02X}"),
        })
        .collect()
}

/// Reads `taos://link-device?…`: all five parameters, `v=2`, a 32-byte secret and offer key, a
/// transfer id of 1–64 base64url characters and a server origin. Parameters in any order, unknown
/// ones ignored.
pub fn parse_link(link: &str) -> Result<TransferV2Link, TransferV2Error> {
    let query = link.trim().strip_prefix(LINK_PREFIX).ok_or(TransferV2Error::InvalidLink)?;
    let query = query.split('#').next().unwrap_or("");
    let mut values: [Option<String>; 5] = Default::default();
    const NAMES: [&str; 5] = ["v", "server", "t", "s", "k"];
    for part in query.split('&') {
        let (name, raw) = part.split_once('=').unwrap_or((part, ""));
        if let Some(slot) = NAMES.iter().position(|known| *known == name)
            && values[slot].is_none() {
                values[slot] = Some(percent_decode(raw).ok_or(TransferV2Error::InvalidLink)?);
            }
    }
    let [Some(version), Some(server), Some(transfer_id), Some(secret), Some(offer)] = values else {
        return Err(TransferV2Error::InvalidLink);
    };
    if version != "2" || !is_transfer_id(&transfer_id) {
        return Err(TransferV2Error::InvalidLink);
    }
    let server = normalize_server_origin(&server).ok_or(TransferV2Error::InvalidLink)?;
    let secret = Zeroizing::new(key_32(&secret).ok_or(TransferV2Error::InvalidLink)?);
    let offer_public_key = key_32(&offer).ok_or(TransferV2Error::InvalidLink)?;
    Ok(TransferV2Link { server, transfer_id, secret, offer_public_key })
}

/// The link A shows: the server percent-encoded, keys base64url.
pub fn link(server: &str, transfer_id: &str, secret: &[u8; 32], offer_public_key: &[u8; 32]) -> String {
    format!(
        "{LINK_PREFIX}v=2&server={}&t={}&s={}&k={}",
        percent_encode(server),
        percent_encode(transfer_id),
        encode_b64(secret),
        encode_b64(offer_public_key)
    )
}

/// The text the join proof signs.
pub fn join_canon(transfer_id: &str, public_key: &str, label: &str) -> String {
    format!("{JOIN_DOMAIN}\ntransfer-id:{transfer_id}\npublic-key:{public_key}\nlabel:{label}")
}

/// base64url of HMAC-SHA256 under the secret over `join_canon`.
pub fn proof(secret: &[u8; 32], transfer_id: &str, public_key: &str, label: &str) -> String {
    let key = hmac::Key::new(hmac::HMAC_SHA256, secret);
    encode_b64(hmac::sign(&key, join_canon(transfer_id, public_key, label).as_bytes()).as_ref())
}

/// Whether `proof` is the secret's over this join, compared in constant time.
pub fn verify_proof(secret: &[u8; 32], transfer_id: &str, public_key: &str, label: &str, proof: &str) -> bool {
    let Ok(tag) = decode_b64(proof) else { return false };
    let key = hmac::Key::new(hmac::HMAC_SHA256, secret);
    hmac::verify(&key, join_canon(transfer_id, public_key, label).as_bytes(), &tag).is_ok()
}

/// The lowercase hex SHA-256 of the fetch token's text.
pub fn fetch_token_hash(token: &str) -> String {
    sha256_hex(token.as_bytes())
}

fn exchange(private: &[u8; 32], public: &[u8; 32]) -> Result<Zeroizing<[u8; 32]>, TransferV2Error> {
    let shared = Zeroizing::new(*StaticSecret::from(*private).diffie_hellman(&PublicKey::from(*public)).as_bytes());
    if shared.iter().all(|byte| *byte == 0) {
        return Err(TransferV2Error::InvalidKey);
    }
    Ok(shared)
}

fn hkdf_expand(shared: &[u8; 32], secret: &[u8; 32], info: &[&[u8]], output: &mut [u8]) {
    struct Length(usize);
    impl hkdf::KeyType for Length {
        fn len(&self) -> usize {
            self.0
        }
    }
    hkdf::Salt::new(hkdf::HKDF_SHA256, secret)
        .extract(shared)
        .expand(info, Length(output.len()))
        .and_then(|okm| okm.fill(output))
        .expect("HKDF-SHA256 gives 8 or 32 bytes");
}

/// The six digits both devices show.
pub fn code(shared: &[u8; 32], secret: &[u8; 32], offer_public: &[u8; 32], join_public: &[u8; 32]) -> String {
    let mut derived = [0u8; 8];
    hkdf_expand(shared, secret, &[CODE_INFO, offer_public, join_public], &mut derived);
    format!("{:06}", u64::from_be_bytes(derived) % 1_000_000)
}

/// The ChaCha20-Poly1305 key the payload is sealed with.
pub fn payload_key(
    shared: &[u8; 32],
    secret: &[u8; 32],
    offer_public: &[u8; 32],
    join_public: &[u8; 32],
) -> Zeroizing<[u8; 32]> {
    let mut key = Zeroizing::new([0u8; 32]);
    hkdf_expand(shared, secret, &[PAYLOAD_INFO, offer_public, join_public], &mut key[..]);
    key
}

fn aad(transfer_id: &str) -> String {
    format!("tao-silence:transfer:v2\ntransfer-id:{transfer_id}")
}

/// base64url(nonce || ciphertext and tag).
pub fn seal_with_nonce(key: &[u8; 32], nonce: &[u8; 12], transfer_id: &str, plaintext: &[u8]) -> String {
    let sealed = crypto::seal(key, nonce, aad(transfer_id).as_bytes(), plaintext).expect("ChaCha20-Poly1305 seals");
    let mut output = nonce.to_vec();
    output.extend_from_slice(&sealed);
    encode_b64(&output)
}

/// The payload `sealed` holds, opened with `key` for `transfer_id`.
pub fn open(key: &[u8; 32], transfer_id: &str, sealed: &str) -> Result<Zeroizing<Vec<u8>>, TransferV2Error> {
    let bytes = decode_b64(sealed).map_err(|_| TransferV2Error::NotOpened)?;
    if bytes.len() < NONCE_LENGTH + TAG_LENGTH {
        return Err(TransferV2Error::NotOpened);
    }
    let nonce: [u8; 12] = bytes[..NONCE_LENGTH].try_into().expect("12 bytes");
    crypto::open(key, &nonce, aad(transfer_id).as_bytes(), &bytes[NONCE_LENGTH..])
        .map(Zeroizing::new)
        .map_err(|_| TransferV2Error::NotOpened)
}

fn x25519_public(private: &[u8; 32]) -> [u8; 32] {
    crypto::encryption_public_key(private)
}

/// A's side: the offer pair and the secret, for one transfer.
pub struct TransferV2Offer {
    private_key: Zeroizing<[u8; 32]>,
    public_key: [u8; 32],
    secret: Zeroizing<[u8; 32]>,
}

impl TransferV2Offer {
    pub fn new() -> Result<Self, TransferV2Error> {
        let private = Zeroizing::new(random_bytes::<32>().map_err(|_| TransferV2Error::Random)?);
        let secret = random_bytes::<32>().map_err(|_| TransferV2Error::Random)?;
        Ok(Self::from_keys(*private, secret))
    }

    /// For the shared vectors.
    pub fn from_keys(private_key: [u8; 32], secret: [u8; 32]) -> Self {
        Self {
            public_key: x25519_public(&private_key),
            private_key: Zeroizing::new(private_key),
            secret: Zeroizing::new(secret),
        }
    }

    pub fn public_key(&self) -> [u8; 32] {
        self.public_key
    }

    pub fn link(&self, server: &str, transfer_id: &str) -> String {
        link(server, transfer_id, &self.secret, &self.public_key)
    }

    pub fn verify_join(&self, transfer_id: &str, public_key: &str, label: &str, proof: &str) -> bool {
        verify_proof(&self.secret, transfer_id, public_key, label, proof)
    }

    fn shared(&self, join_public_key: &str) -> Result<([u8; 32], Zeroizing<[u8; 32]>), TransferV2Error> {
        let join_public = key_32(join_public_key).ok_or(TransferV2Error::InvalidKey)?;
        Ok((join_public, exchange(&self.private_key, &join_public)?))
    }

    pub fn code(&self, join_public_key: &str) -> Result<String, TransferV2Error> {
        let (join_public, shared) = self.shared(join_public_key)?;
        Ok(code(&shared, &self.secret, &self.public_key, &join_public))
    }

    pub fn seal_with_nonce(
        &self,
        transfer_id: &str,
        join_public_key: &str,
        plaintext: &[u8],
        nonce: &[u8; 12],
    ) -> Result<String, TransferV2Error> {
        let (join_public, shared) = self.shared(join_public_key)?;
        let key = payload_key(&shared, &self.secret, &self.public_key, &join_public);
        Ok(seal_with_nonce(&key, nonce, transfer_id, plaintext))
    }

    pub fn seal(&self, transfer_id: &str, join_public_key: &str, plaintext: &[u8]) -> Result<String, TransferV2Error> {
        let nonce = random_bytes::<12>().map_err(|_| TransferV2Error::Random)?;
        self.seal_with_nonce(transfer_id, join_public_key, plaintext, &nonce)
    }
}

/// N's side: the link it read, its join pair and its fetch token.
pub struct TransferV2Join {
    link: TransferV2Link,
    private_key: Zeroizing<[u8; 32]>,
    public_key: [u8; 32],
    fetch_token: Zeroizing<String>,
}

impl TransferV2Join {
    pub fn new(link: TransferV2Link) -> Result<Self, TransferV2Error> {
        let private = Zeroizing::new(random_bytes::<32>().map_err(|_| TransferV2Error::Random)?);
        let token = Zeroizing::new(random_bytes::<32>().map_err(|_| TransferV2Error::Random)?);
        Ok(Self::from_keys(link, *private, encode_b64(&token[..])))
    }

    /// For the shared vectors.
    pub fn from_keys(link: TransferV2Link, private_key: [u8; 32], fetch_token: String) -> Self {
        Self {
            link,
            public_key: x25519_public(&private_key),
            private_key: Zeroizing::new(private_key),
            fetch_token: Zeroizing::new(fetch_token),
        }
    }

    pub fn link(&self) -> &TransferV2Link {
        &self.link
    }

    pub fn public_key(&self) -> String {
        encode_b64(&self.public_key)
    }

    pub fn fetch_token(&self) -> &str {
        &self.fetch_token
    }

    pub fn fetch_token_hash(&self) -> String {
        fetch_token_hash(&self.fetch_token)
    }

    pub fn proof(&self, label: &str) -> String {
        proof(&self.link.secret, &self.link.transfer_id, &self.public_key(), label)
    }

    /// The body of `POST /v1/transfers/{t}/join`.
    pub fn join_body(&self, label: &str) -> String {
        serde_json::json!({
            "public_key": self.public_key(),
            "label": label,
            "fetch_token_hash": self.fetch_token_hash(),
            "proof": self.proof(label),
        })
        .to_string()
    }

    pub fn code(&self) -> Result<String, TransferV2Error> {
        let shared = exchange(&self.private_key, &self.link.offer_public_key)?;
        Ok(code(&shared, &self.link.secret, &self.link.offer_public_key, &self.public_key))
    }

    /// The payload's JSON bytes, opened.
    pub fn open(&self, sealed: &str) -> Result<Zeroizing<Vec<u8>>, TransferV2Error> {
        let shared = exchange(&self.private_key, &self.link.offer_public_key)?;
        let key = payload_key(&shared, &self.link.secret, &self.link.offer_public_key, &self.public_key);
        open(&key, &self.link.transfer_id, sealed)
    }

    /// The payload opened and checked to be a transfer payload for the link's server, as the
    /// base64url body any transfer import reads (docs/protocol.md "Account Transfer QR").
    pub fn open_payload(&self, sealed: &str) -> Result<Zeroizing<String>, TransferV2Error> {
        let plaintext = self.open(sealed)?;
        let value: serde_json::Value =
            serde_json::from_slice(&plaintext).map_err(|_| TransferV2Error::InvalidPayload)?;
        let server = value.get("server_url").and_then(serde_json::Value::as_str).and_then(normalize_server_origin);
        if value.get("kind").and_then(serde_json::Value::as_str) != Some("tao-account-transfer")
            || server.as_deref() != Some(self.link.server.as_str())
        {
            return Err(TransferV2Error::InvalidPayload);
        }
        Ok(Zeroizing::new(encode_b64(&plaintext)))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::Value;

    const VECTORS: &str = include_str!("../tests/vectors/transfer_v2_vectors.json");

    fn vectors() -> Value {
        serde_json::from_str(VECTORS).expect("vectors parse")
    }

    fn text<'a>(value: &'a Value, name: &str) -> &'a str {
        value[name].as_str().unwrap_or_else(|| panic!("{name}"))
    }

    fn key(value: &Value, name: &str) -> [u8; 32] {
        key_32(text(value, name)).expect(name)
    }

    #[test]
    fn this_copy_of_the_vectors_is_the_bot_librarys() {
        let original = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../Bot/tests/transfer_v2_vectors.json");
        if let Ok(text) = std::fs::read_to_string(original) {
            assert_eq!(text, VECTORS, "run Bot/tests/make_transfer_v2_vectors.py");
        }
    }

    #[test]
    fn links_read_as_the_vectors_say() {
        let v = vectors();
        for case in v["links"]["valid"].as_array().unwrap() {
            let link = parse_link(text(case, "link")).unwrap_or_else(|error| panic!("{}: {error}", case["why"]));
            assert_eq!(link.server, text(&v, "server"));
            assert_eq!(link.transfer_id, text(&v, "transfer_id"));
            assert_eq!(*link.secret, key(&v, "secret"));
            assert_eq!(link.offer_public_key, key(&v, "offer_public_key"));
        }
        for case in v["links"]["invalid"].as_array().unwrap() {
            assert_eq!(parse_link(text(case, "link")), Err(TransferV2Error::InvalidLink), "{}", case["why"]);
        }
    }

    #[test]
    fn the_offer_makes_the_link_checks_the_proof_and_seals_the_payload() {
        let v = vectors();
        let offer = TransferV2Offer::from_keys(key(&v, "offer_private_key"), key(&v, "secret"));
        let transfer_id = text(&v, "transfer_id");
        assert_eq!(encode_b64(&offer.public_key()), text(&v, "offer_public_key"));
        assert_eq!(offer.link(text(&v, "server"), transfer_id), text(&v, "link"));
        assert!(offer.verify_join(transfer_id, text(&v, "join_public_key"), text(&v, "label"), text(&v, "proof")));
        for case in v["bad_proofs"].as_array().unwrap() {
            assert!(
                !offer.verify_join(transfer_id, text(case, "public_key"), text(case, "label"), text(case, "proof")),
                "{}",
                case["why"]
            );
        }
        assert_eq!(offer.code(text(&v, "join_public_key")).unwrap(), text(&v, "code"));
        let nonce: [u8; 12] = decode_b64(text(&v, "nonce")).unwrap().try_into().unwrap();
        let plaintext = decode_b64(text(&v, "plaintext")).unwrap();
        assert_eq!(
            offer.seal_with_nonce(transfer_id, text(&v, "join_public_key"), &plaintext, &nonce).unwrap(),
            text(&v, "sealed")
        );
        assert_eq!(offer.code(&encode_b64(&[0u8; 32])), Err(TransferV2Error::InvalidKey));
    }

    #[test]
    fn the_join_answers_shows_the_code_and_opens_the_payload() {
        let v = vectors();
        let link = parse_link(text(&v, "link")).unwrap();
        let join = TransferV2Join::from_keys(link, key(&v, "join_private_key"), text(&v, "fetch_token").to_string());
        assert_eq!(join.public_key(), text(&v, "join_public_key"));
        assert_eq!(join.fetch_token_hash(), text(&v, "fetch_token_hash"));
        assert_eq!(join_canon(text(&v, "transfer_id"), &join.public_key(), text(&v, "label")), text(&v, "join_canon"));
        assert_eq!(join.proof(text(&v, "label")), text(&v, "proof"));
        let body: Value = serde_json::from_str(&join.join_body(text(&v, "label"))).unwrap();
        assert_eq!(body["proof"], v["proof"]);
        assert_eq!(body["fetch_token_hash"], v["fetch_token_hash"]);
        assert_eq!(join.code().unwrap(), "090718");
        assert_eq!(join.code().unwrap(), text(&v, "code"));
        let shared = exchange(&key(&v, "join_private_key"), &key(&v, "offer_public_key")).unwrap();
        assert_eq!(encode_b64(&shared[..]), text(&v, "shared_secret"));
        let payload_key = payload_key(&shared, &key(&v, "secret"), &key(&v, "offer_public_key"), &key(&v, "join_public_key"));
        assert_eq!(encode_b64(&payload_key[..]), text(&v, "payload_key"));
        assert_eq!(aad(text(&v, "transfer_id")), text(&v, "aad"));
        assert_eq!(encode_b64(&join.open(text(&v, "sealed")).unwrap()), text(&v, "plaintext"));
        let payload = join.open_payload(text(&v, "sealed")).unwrap();
        let (_, info) = crate::Identity::read_transfer_payload_at(&payload, v["check_at"].as_u64().unwrap()).unwrap();
        assert_eq!(info.server_url, text(&v, "server"));
    }

    #[test]
    fn bad_sealed_payloads_never_open() {
        let v = vectors();
        let private = key(&v, "join_private_key");
        for case in v["bad_sealed"].as_array().unwrap() {
            let mut link = parse_link(text(&v, "link")).unwrap();
            link.transfer_id = text(case, "transfer_id").to_string();
            let join = TransferV2Join::from_keys(link, private, text(&v, "fetch_token").to_string());
            assert_eq!(join.open(text(case, "sealed")).map(|_| ()), Err(TransferV2Error::NotOpened), "{}", case["why"]);
        }
    }

    #[test]
    fn a_payload_for_another_server_than_the_link_is_refused() {
        let v = vectors();
        let offer = TransferV2Offer::from_keys(key(&v, "offer_private_key"), key(&v, "secret"));
        let link_text = offer.link("https://other.example.org", text(&v, "transfer_id"));
        let join = TransferV2Join::new(parse_link(&link_text).unwrap()).unwrap();
        let plaintext = decode_b64(text(&v, "plaintext")).unwrap();
        let sealed = offer.seal(text(&v, "transfer_id"), &join.public_key(), &plaintext).unwrap();
        assert_eq!(offer.code(&join.public_key()).unwrap(), join.code().unwrap());
        assert_eq!(join.open_payload(&sealed).map(|_| ()), Err(TransferV2Error::InvalidPayload));
    }

    #[test]
    fn fresh_offers_and_joins_agree() {
        let offer = TransferV2Offer::new().unwrap();
        let join = TransferV2Join::new(parse_link(&offer.link("https://chat.example.org", "abc_DEF-1")).unwrap()).unwrap();
        assert!(offer.verify_join("abc_DEF-1", &join.public_key(), "Pixel", &join.proof("Pixel")));
        assert_eq!(offer.code(&join.public_key()).unwrap(), join.code().unwrap());
        let sealed = offer.seal("abc_DEF-1", &join.public_key(), b"{}").unwrap();
        assert_eq!(&join.open(&sealed).unwrap()[..], b"{}");
        assert_eq!(join.fetch_token_hash().len(), 64);
    }
}
