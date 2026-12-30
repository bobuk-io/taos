use base64::{
    Engine,
    engine::general_purpose::{STANDARD_NO_PAD, URL_SAFE_NO_PAD},
};
use ring::signature;
use sha2::{Digest, Sha256};

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CryptoError {
    InvalidBase64,
    InvalidSignature,
}

pub fn encode_b64(data: &[u8]) -> String {
    URL_SAFE_NO_PAD.encode(data)
}

/// Any spelling of base64 a peer may send: the URL-safe or the standard alphabet, padded or not —
/// so values written elsewhere in either spelling (TAO_BOT_MASTER_KEY among them) still read.
/// The broker itself always writes URL-safe without padding.
pub fn decode_b64(value: &str) -> Result<Vec<u8>, CryptoError> {
    let unpadded = value.trim_end_matches('=');
    URL_SAFE_NO_PAD
        .decode(unpadded)
        .or_else(|_| STANDARD_NO_PAD.decode(unpadded))
        .map_err(|_| CryptoError::InvalidBase64)
}

pub fn sha256_hex(data: &[u8]) -> String {
    let digest = Sha256::digest(data);
    digest.iter().map(|byte| format!("{byte:02x}")).collect()
}

pub fn sha256_base62(data: &[u8]) -> String {
    encode_base62(&Sha256::digest(data))
}

pub fn account_id_from_signing_key(signing_public_key: &str) -> Result<String, CryptoError> {
    let public_key = decode_b64(signing_public_key)?;
    Ok(sha256_base62(&public_key))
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
        encoded.push(ALPHABET[remainder as usize]);
    }

    encoded.reverse();
    String::from_utf8(encoded).expect("base62 alphabet is ascii")
}

pub fn verify_ed25519(
    signing_public_key: &str,
    message: &[u8],
    signature_b64: &str,
) -> Result<(), CryptoError> {
    let public_key = decode_b64(signing_public_key)?;
    let signature = decode_b64(signature_b64)?;
    let verifier = signature::UnparsedPublicKey::new(&signature::ED25519, public_key);

    verifier
        .verify(message, &signature)
        .map_err(|_| CryptoError::InvalidSignature)
}

#[cfg(test)]
mod tests {
    use super::{CryptoError, decode_b64, encode_b64, sha256_base62};

    /// The vectors every implementation checks (Client/tao-core/src/crypto.rs has the same ones).
    #[test]
    fn base64url_and_base62_vectors() {
        assert_eq!(encode_b64(b"\x00\xfftao"), "AP90YW8");
        assert_eq!(decode_b64("AP90YW8"), Ok(b"\x00\xfftao".to_vec()));
        assert_eq!(sha256_base62(b"tao"), "rEaFtHHgfixtqaJwFJEjGFfe3VQzI93nd0i2upQPizv");
    }

    #[test]
    fn every_base64_spelling_decodes_to_the_same_bytes() {
        let bytes: Vec<u8> = (0u8..=255).step_by(7).chain([0xfb, 0xff, 0xfe]).collect();
        let url = encode_b64(&bytes);
        let standard = url.replace('-', "+").replace('_', "/");
        assert!(url.contains('-') || url.contains('_'), "the sample needs URL-safe characters");
        let pad = "=".repeat((4 - url.len() % 4) % 4);
        for spelling in [url.clone(), format!("{url}{pad}"), standard.clone(), format!("{standard}{pad}")] {
            assert_eq!(decode_b64(&spelling), Ok(bytes.clone()), "{spelling}");
        }
        assert_eq!(decode_b64("not base64!"), Err(CryptoError::InvalidBase64));
        assert_eq!(decode_b64("ab-+"), Err(CryptoError::InvalidBase64), "mixed alphabets");
    }
}
