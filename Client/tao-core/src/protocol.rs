use serde::{Deserialize, Serialize};

use crate::crypto::sha256_hex;

pub const PROTOCOL_VERSION: &str = "v1";
/// docs/protocol.md "Envelope v2": the version of every envelope anyone sends. An envelope without
/// `version` is a stored v1 one from before the flag day, read and never sent.
pub const ENVELOPE_VERSION: &str = "v2";

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AccountRegistration {
    pub display_name: Option<String>,
    pub signing_public_key: String,
    pub encryption_public_key: String,
    pub key_bundle_signature: String,
    /// docs/protocol.md "Key bundle v2": the checkable signature over the keys; an older broker
    /// ignores it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub key_bundle: Option<KeyBundle>,
}

/// docs/protocol.md "Key bundle v2": an account's Ed25519 signature over its signing and encryption
/// keys and `issued_at` (ms), with no display name in the canon, so a client can check that the
/// encryption key the broker hands out for an account is the account's.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct KeyBundle {
    pub version: u32,
    pub issued_at: i64,
    pub signature: String,
}

pub const KEY_BUNDLE_V2_VERSION: u32 = 2;

pub fn canonical_key_bundle_v2(
    signing_public_key: &str,
    encryption_public_key: &str,
    issued_at: i64,
) -> String {
    format!(
        "tao-silence:key-bundle:v2\nsigning-public-key:{signing_public_key}\nencryption-public-key:{encryption_public_key}\nissued-at:{issued_at}"
    )
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SignedRequest {
    pub account_id: String,
    pub device_id: String,
    pub timestamp: i64,
    pub nonce: String,
    pub signature: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MessageEnvelope {
    /// docs/protocol.md "Envelope v2": `"v2"` on every envelope sent; `None` is a stored v1
    /// envelope, read and never sent. Signed through the first line of `canonical_message`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    pub message_id: String,
    pub sender_account_id: String,
    pub sender_device_id: String,
    pub recipient_account_id: String,
    pub sent_at: i64,
    pub nonce: String,
    pub ciphertext: String,
    pub envelope_signature: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub push_behavior: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub push_preview: Option<String>,
    /// docs/protocol.md "Envelope v2": the chat this copy belongs to — `"we"` for We, `None` (or
    /// empty) for a direct message. The sender's and signed on v2 (the canon's `chat-id:` line, and
    /// so the AAD); the broker's on a stored v1 envelope.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub chat_id: Option<String>,
}

pub fn canonical_key_bundle(registration: &AccountRegistration) -> String {
    format!(
        "tao-silence:key-bundle:{PROTOCOL_VERSION}\nsigning-public-key:{}\nencryption-public-key:{}\ndisplay-name:{}",
        registration.signing_public_key,
        registration.encryption_public_key,
        registration.display_name.as_deref().unwrap_or("")
    )
}

pub fn canonical_request(
    method: &str,
    path: &str,
    timestamp: i64,
    nonce: &str,
    body: &[u8],
    account_id: &str,
    device_id: &str,
) -> String {
    format!(
        "tao-silence:request:{PROTOCOL_VERSION}\nmethod:{method}\npath:{path}\ntimestamp:{timestamp}\nnonce:{nonce}\nbody-sha256:{}\naccount-id:{account_id}\ndevice-id:{device_id}",
        sha256_hex(body)
    )
}

/// docs/protocol.md "Request canon v2": the v1 canon with the query signed as well. `query` is the
/// raw query string byte for byte as it is sent, without the `?`, and empty when the URL has none:
/// nothing here normalizes, sorts or re-encodes it.
#[allow(clippy::too_many_arguments)]
pub fn canonical_request_v2(
    method: &str,
    path: &str,
    query: &str,
    timestamp: i64,
    nonce: &str,
    body: &[u8],
    account_id: &str,
    device_id: &str,
) -> String {
    format!(
        "tao-silence:request:v2\nmethod:{method}\npath:{path}\nquery:{query}\ntimestamp:{timestamp}\nnonce:{nonce}\nbody-sha256:{}\naccount-id:{account_id}\ndevice-id:{device_id}",
        sha256_hex(body)
    )
}

/// docs/protocol.md "Request canon v3": who signed it (`signer`: [`REQUEST_SIGNER_DEVICE`], the
/// device's request key, or [`REQUEST_SIGNER_ACCOUNT`], the account's key) and the broker it is meant
/// for (`host`: the origin the request goes to, [`crate::request_origin`]) before the v2 lines.
#[allow(clippy::too_many_arguments)]
pub fn canonical_request_v3(
    host: &str,
    signer: &str,
    method: &str,
    path: &str,
    query: &str,
    timestamp: i64,
    nonce: &str,
    body: &[u8],
    account_id: &str,
    device_id: &str,
) -> String {
    format!(
        "tao-silence:request:v3\nhost:{host}\nsigner:{signer}\nmethod:{method}\npath:{path}\nquery:{query}\ntimestamp:{timestamp}\nnonce:{nonce}\nbody-sha256:{}\naccount-id:{account_id}\ndevice-id:{device_id}",
        sha256_hex(body)
    )
}

/// `signer:device`: the request key of the device in `device-id` signed a canon v3 request.
pub const REQUEST_SIGNER_DEVICE: &str = "device";
/// `signer:account`: the account's signing key signed it.
pub const REQUEST_SIGNER_ACCOUNT: &str = "account";

/// The canon of `envelope` up to and including its nonce line: what a v2 envelope's ciphertext is
/// bound to as AAD (docs/protocol.md "Envelope v2"). Its first line names the version — v1 for a
/// stored envelope without one; `None` for a version nobody knows.
pub fn envelope_header(envelope: &MessageEnvelope) -> Option<String> {
    // v2 signs the chat (`chat-id:`, empty for a direct message); v1 has no such line.
    let (tag, chat_line) = match envelope.version.as_deref() {
        None => ("v1", String::new()),
        Some(ENVELOPE_VERSION) => (
            ENVELOPE_VERSION,
            format!("chat-id:{}\n", envelope.chat_id.as_deref().unwrap_or("")),
        ),
        Some(_) => return None,
    };
    Some(format!(
        "tao-silence:message:{tag}\nmessage-id:{}\nsender-account-id:{}\nsender-device-id:{}\nrecipient-account-id:{}\n{chat_line}sent-at:{}\nnonce:{}",
        envelope.message_id,
        envelope.sender_account_id,
        envelope.sender_device_id,
        envelope.recipient_account_id,
        envelope.sent_at,
        envelope.nonce,
    ))
}

/// What `envelope_signature` signs (docs/protocol.md "Messages"): `tao-silence:message:v2` for a v2
/// envelope, the v1 canon for a stored one without `version`; `None` for an unknown version, which
/// therefore never verifies.
pub fn canonical_message(envelope: &MessageEnvelope) -> Option<String> {
    envelope_header(envelope).map(|header| format!("{header}\nciphertext:{}", envelope.ciphertext))
}

/// docs/protocol.md "Envelope v1, read only": 2026-11-11T00:00Z in Unix ms. A v1 envelope is taken
/// from history alone, and only when its signed `sent_at` is before it.
pub const ENVELOPE_V1_CUTOFF_MS: i64 = 1_794_355_200_000;

/// Why a v1 envelope (no `version`) is not taken here, or `None` (docs/protocol.md "Envelope v1,
/// read only"). `from_history`: a history page, `history/around`, Saved Messages or a report; the
/// inbox, the live socket and a call's invite never take v1. `sent_at` is read in milliseconds, an
/// old client's seconds scaled ("Timestamp units"). A v2 envelope is not this rule's business.
pub fn envelope_v1_problem(envelope: &MessageEnvelope, from_history: bool) -> Option<&'static str> {
    if envelope.version.is_some() {
        return None;
    }
    if !from_history {
        return Some("a v1 envelope is read from history only");
    }
    let sent_at_ms = if envelope.sent_at < 100_000_000_000 {
        envelope.sent_at.saturating_mul(1000)
    } else {
        envelope.sent_at
    };
    (sent_at_ms >= ENVELOPE_V1_CUTOFF_MS).then_some("a v1 envelope sent after the flag day (2026-11-11)")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn v1_is_read_from_history_alone_and_only_before_the_flag_day() {
        let vectors: serde_json::Value =
            serde_json::from_str(include_str!("../tests/vectors/envelope_vectors.json")).unwrap();
        let stored: MessageEnvelope =
            serde_json::from_value(vectors["message_key"]["envelope"].clone()).unwrap();
        assert!(stored.version.is_none() && stored.sent_at < ENVELOPE_V1_CUTOFF_MS);
        assert_eq!(envelope_v1_problem(&stored, true), None);
        assert!(envelope_v1_problem(&stored, false).is_some());
        let at = |sent_at| MessageEnvelope { sent_at, ..stored.clone() };
        assert_eq!(envelope_v1_problem(&at(ENVELOPE_V1_CUTOFF_MS - 1), true), None);
        assert!(envelope_v1_problem(&at(ENVELOPE_V1_CUTOFF_MS), true).is_some());
        // An old client's seconds.
        assert_eq!(envelope_v1_problem(&at(1_793_000_001), true), None);
        assert!(envelope_v1_problem(&at(1_795_000_000), true).is_some());
        let v2: MessageEnvelope =
            serde_json::from_value(vectors["envelope_v2"]["cases"][0]["envelope"].clone()).unwrap();
        assert_eq!(envelope_v1_problem(&v2, false), None);
        assert_eq!(envelope_v1_problem(&v2, true), None);
    }

    #[test]
    fn canonical_strings_match_protocol_contract() {
        let registration = AccountRegistration {
            display_name: Some("Alice".to_string()),
            signing_public_key: "signing-key".to_string(),
            encryption_public_key: "encryption-key".to_string(),
            key_bundle_signature: String::new(),
            key_bundle: None,
        };
        assert_eq!(
            canonical_key_bundle_v2("signing-key", "encryption-key", 1_790_000_000_000),
            "tao-silence:key-bundle:v2\nsigning-public-key:signing-key\nencryption-public-key:encryption-key\nissued-at:1790000000000"
        );
        assert_eq!(
            canonical_key_bundle(&registration),
            "tao-silence:key-bundle:v1\nsigning-public-key:signing-key\nencryption-public-key:encryption-key\ndisplay-name:Alice"
        );

        let request = canonical_request(
            "POST",
            "/v1/messages",
            1_790_000_000,
            "nonce",
            b"{}",
            "account",
            "device",
        );
        assert_eq!(
            request,
            "tao-silence:request:v1\nmethod:POST\npath:/v1/messages\ntimestamp:1790000000\nnonce:nonce\nbody-sha256:44136fa355b3678a1146ad16f7e8649e94fb4fc21fe77e8310c060f61caaff8a\naccount-id:account\ndevice-id:device"
        );
    }
}
