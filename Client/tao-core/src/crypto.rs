use base64::{
    Engine,
    engine::general_purpose::{STANDARD, URL_SAFE, URL_SAFE_NO_PAD},
};
use ring::{
    aead::{Aad, CHACHA20_POLY1305, LessSafeKey, Nonce, UnboundKey},
    hkdf,
    rand::{SecureRandom, SystemRandom},
    signature::{Ed25519KeyPair, KeyPair},
};
use sha2::{Digest, Sha256};
use thiserror::Error;

/// docs/protocol.md "Envelope v2": the HKDF info of a v2 envelope's key, followed by the raw
/// ephemeral and recipient public keys.
pub const MESSAGE_KEY_INFO_V2: &[u8] = b"tao-silence:message:v2";
/// docs/protocol.md "Envelope v1, read only": the HKDF info of a stored v1 envelope's key.
pub const MESSAGE_KEY_INFO_V1: &[u8] = b"tao-silence-message-v1";
/// docs/protocol.md "Envelope v2", Padding: the buckets; past the last, multiples of it.
const PADDING_BUCKETS: [usize; 3] = [256, 1024, 4096];

#[derive(Debug, Error)]
pub enum CryptoError {
    #[error("invalid base64")]
    InvalidBase64,
    #[error("invalid key length")]
    InvalidKeyLength,
    #[error("invalid key")]
    InvalidKey,
    #[error("invalid signature")]
    InvalidSignature,
    #[error("random number generation failed")]
    Random,
    #[error("encryption failed")]
    Encryption,
    #[error("decryption failed")]
    Decryption,
}

pub fn encode_b64(data: &[u8]) -> String {
    URL_SAFE_NO_PAD.encode(data)
}

pub fn decode_b64(value: &str) -> Result<Vec<u8>, CryptoError> {
    URL_SAFE_NO_PAD
        .decode(value)
        .or_else(|_| URL_SAFE.decode(value))
        .or_else(|_| STANDARD.decode(value))
        .map_err(|_| CryptoError::InvalidBase64)
}

pub fn sha256_hex(data: &[u8]) -> String {
    Sha256::digest(data).iter().map(|byte| format!("{byte:02x}")).collect()
}

pub fn sha256_base62(data: &[u8]) -> String {
    encode_base62(&Sha256::digest(data))
}

fn encode_base62(data: &[u8]) -> String {
    const ALPHABET: &[u8; 62] = b"0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";

    if data.is_empty() || data.iter().all(|byte| *byte == 0) {
        return "0".to_string();
    }

    let mut number = data.to_vec();
    let mut encoded = Vec::new();

    while number.iter().any(|byte| *byte != 0) {
        let mut remainder: u16 = 0;
        for byte in &mut number {
            let value = (remainder << 8) + u16::from(*byte);
            *byte = (value / 62) as u8;
            remainder = value % 62;
        }
        encoded.push(ALPHABET[usize::from(remainder)]);
    }

    encoded.reverse();
    encoded.into_iter().map(char::from).collect()
}

pub(crate) fn random_bytes<const N: usize>() -> Result<[u8; N], CryptoError> {
    let mut output = [0u8; N];
    SystemRandom::new()
        .fill(&mut output)
        .map_err(|_| CryptoError::Random)?;
    Ok(output)
}

pub(crate) fn signing_public_key(seed: &[u8; 32]) -> Result<[u8; 32], CryptoError> {
    let key_pair =
        Ed25519KeyPair::from_seed_unchecked(seed).map_err(|_| CryptoError::InvalidKey)?;
    let public_key: [u8; 32] = key_pair
        .public_key()
        .as_ref()
        .try_into()
        .map_err(|_| CryptoError::InvalidKeyLength)?;
    Ok(public_key)
}

pub(crate) fn encryption_public_key(secret: &[u8; 32]) -> [u8; 32] {
    use x25519_dalek::{PublicKey, StaticSecret};
    let secret = StaticSecret::from(*secret);
    *PublicKey::from(&secret).as_bytes()
}

pub(crate) fn sign(seed: &[u8; 32], message: &[u8]) -> Result<Vec<u8>, CryptoError> {
    let key_pair =
        Ed25519KeyPair::from_seed_unchecked(seed).map_err(|_| CryptoError::InvalidKey)?;
    Ok(key_pair.sign(message).as_ref().to_vec())
}

pub(crate) fn verify(
    public_key: &[u8],
    message: &[u8],
    signature_bytes: &[u8],
) -> Result<(), CryptoError> {
    ring::signature::UnparsedPublicKey::new(&ring::signature::ED25519, public_key)
        .verify(message, signature_bytes)
        .map_err(|_| CryptoError::InvalidSignature)
}

/// HKDF-SHA256 with an empty salt, `info` the concatenation of its parts, 32 bytes.
pub(crate) fn derive_message_key(
    shared_secret: &[u8],
    info: &[&[u8]],
) -> Result<[u8; 32], CryptoError> {
    struct OutputLength(usize);

    impl hkdf::KeyType for OutputLength {
        fn len(&self) -> usize {
            self.0
        }
    }

    let pseudorandom_key = hkdf::Salt::new(hkdf::HKDF_SHA256, &[]).extract(shared_secret);
    let output_key_material = pseudorandom_key
        .expand(info, OutputLength(32))
        .map_err(|_| CryptoError::Encryption)?;
    let mut output = [0u8; 32];
    output_key_material
        .fill(&mut output)
        .map_err(|_| CryptoError::Encryption)?;
    Ok(output)
}

/// How long a `length`-byte plaintext is once padded (docs/protocol.md "Envelope v2", Padding): the
/// smallest of 256, 1024 and 4096 bytes that holds it and the 0x80 marker, past that the next
/// multiple of 4096.
pub fn padded_length(length: usize) -> usize {
    let need = length + 1;
    if let Some(bucket) = PADDING_BUCKETS.iter().find(|bucket| need <= **bucket) {
        return *bucket;
    }
    let step = PADDING_BUCKETS[PADDING_BUCKETS.len() - 1];
    need.div_ceil(step) * step
}

/// `plaintext` || 0x80 || 0x00.. to `padded_length`.
pub(crate) fn pad(plaintext: &[u8]) -> Vec<u8> {
    let mut padded = Vec::with_capacity(padded_length(plaintext.len()));
    padded.extend_from_slice(plaintext);
    padded.push(0x80);
    padded.resize(padded_length(plaintext.len()), 0);
    padded
}

/// `padded` without its trailing zeros and its 0x80 marker; `None` without a marker.
pub(crate) fn unpad(mut padded: Vec<u8>) -> Option<Vec<u8>> {
    let end = padded.iter().rposition(|byte| *byte != 0)?;
    if padded[end] != 0x80 {
        return None;
    }
    padded.truncate(end);
    Some(padded)
}

pub(crate) fn seal(
    key: &[u8; 32],
    nonce: &[u8; 12],
    aad: &[u8],
    plaintext: &[u8],
) -> Result<Vec<u8>, CryptoError> {
    let unbound_key =
        UnboundKey::new(&CHACHA20_POLY1305, key).map_err(|_| CryptoError::Encryption)?;
    let sealing_key = LessSafeKey::new(unbound_key);
    let mut output = plaintext.to_vec();
    sealing_key
        .seal_in_place_append_tag(
            Nonce::assume_unique_for_key(*nonce),
            Aad::from(aad),
            &mut output,
        )
        .map_err(|_| CryptoError::Encryption)?;
    Ok(output)
}

pub(crate) fn open(
    key: &[u8; 32],
    nonce: &[u8; 12],
    aad: &[u8],
    ciphertext_and_tag: &[u8],
) -> Result<Vec<u8>, CryptoError> {
    let unbound_key =
        UnboundKey::new(&CHACHA20_POLY1305, key).map_err(|_| CryptoError::Decryption)?;
    let opening_key = LessSafeKey::new(unbound_key);
    let mut output = ciphertext_and_tag.to_vec();
    let plaintext = opening_key
        .open_in_place(
            Nonce::assume_unique_for_key(*nonce),
            Aad::from(aad),
            &mut output,
        )
        .map_err(|_| CryptoError::Decryption)?;
    Ok(plaintext.to_vec())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn base64_and_base62_match_shared_vectors() {
        assert_eq!(encode_b64(b"\x00\xfftao"), "AP90YW8");
        assert_eq!(decode_b64("AP90YW8").expect("valid base64"), b"\x00\xfftao");
        assert_eq!(
            sha256_base62(b"tao"),
            "rEaFtHHgfixtqaJwFJEjGFfe3VQzI93nd0i2upQPizv"
        );
    }

    #[test]
    fn invalid_base64_is_rejected() {
        assert!(matches!(
            decode_b64("not unicode: \u{2603}"),
            Err(CryptoError::InvalidBase64)
        ));
    }
}
