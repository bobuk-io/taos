use std::error::Error;
use std::fs;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use jsonwebtoken::{Algorithm, EncodingKey, Header, encode};
use serde::{Deserialize, Serialize};
use serde_json::json;

use crate::protocol::{CallView, MessageEnvelope};
use crate::store::{DevicePushToken, DeviceVoipToken};

// APNs requires the provider JWT to be reused: minting a new one more than once every 20 minutes is
// rejected with 429 TooManyProviderTokenUpdates, while a token older than 60 minutes is rejected with
// ExpiredProviderToken. Refresh at 50 minutes, comfortably inside that window.
const TOKEN_REFRESH_AFTER: Duration = Duration::from_secs(50 * 60);
/// A push service that stops answering holds up no task for long: connecting and the whole request
/// each have a limit.
const PUSH_CONNECT_TIMEOUT: Duration = Duration::from_secs(10);
const PUSH_REQUEST_TIMEOUT: Duration = Duration::from_secs(30);

/// The HTTP client APNs and FCM (and its OAuth token) are reached with.
pub(crate) fn push_http_client() -> reqwest::Client {
    reqwest::Client::builder()
        .connect_timeout(PUSH_CONNECT_TIMEOUT)
        .timeout(PUSH_REQUEST_TIMEOUT)
        .build()
        .expect("a reqwest client with timeouts always builds")
}

struct CachedToken {
    jwt: String,
    minted_at: Instant,
}

#[derive(Clone)]
pub struct ApnsClient {
    http: reqwest::Client,
    key_id: String,
    team_id: String,
    signing_key: EncodingKey,
    default_topic: Option<String>,
    // Shared across all clones (the client is held behind an Arc) so the signed JWT is minted once and
    // reused until it ages out, instead of per push.
    token_cache: Arc<Mutex<Option<CachedToken>>>,
}

impl ApnsClient {
    pub fn from_env() -> Result<Option<Self>, String> {
        let key_id = optional_env("APNS_KEY_ID");
        let team_id = optional_env("APNS_TEAM_ID");
        let private_key = if let Some(private_key) = optional_env("APNS_PRIVATE_KEY") {
            Some(private_key)
        } else if let Some(path) = optional_env("APNS_PRIVATE_KEY_PATH") {
            Some(read_private_key(path)?)
        } else {
            None
        };

        match (key_id, team_id, private_key) {
            (None, None, None) => Ok(None),
            (Some(key_id), Some(team_id), Some(private_key)) => {
                let signing_key = EncodingKey::from_ec_pem(private_key.as_bytes())
                    .map_err(|error| format!("invalid APNS private key: {error}"))?;
                Ok(Some(Self {
                    http: crate::apns::push_http_client(),
                    key_id,
                    team_id,
                    signing_key,
                    default_topic: optional_env("APNS_TOPIC"),
                    token_cache: Arc::new(Mutex::new(None)),
                }))
            }
            _ => Err(
                "APNS_KEY_ID, APNS_TEAM_ID, and APNS_PRIVATE_KEY or APNS_PRIVATE_KEY_PATH must be set together"
                    .to_string(),
            ),
        }
    }

    pub async fn send_new_message(
        &self,
        token: &DevicePushToken,
        envelope: &MessageEnvelope,
        context: PushNotificationContext,
    ) -> Result<(), String> {
        let endpoint = match token.environment.as_str() {
            "production" => "https://api.push.apple.com",
            _ => "https://api.sandbox.push.apple.com",
        };
        let topic = self
            .default_topic
            .as_deref()
            .unwrap_or(token.bundle_id.as_str());
        let url = format!("{endpoint}/3/device/{}", token.token);
        let jwt = self.jwt()?;
        let collapse_id = scoped_collapse_id(
            token.push_tag.as_deref(),
            notification_thread(&envelope.sender_account_id, context.chat_id.as_deref()),
        );
        let payload = tagged(apns_payload(envelope, &context), token.push_tag.as_deref());

        let response = self
            .http
            .post(url)
            .bearer_auth(jwt)
            .header("apns-topic", topic)
            .header("apns-push-type", "alert")
            .header("apns-priority", "10")
            .header("apns-collapse-id", collapse_id)
            .json(&payload)
            .send()
            .await
            .map_err(format_error_chain)?;

        if response.status().is_success() {
            return Ok(());
        }

        let status = response.status();
        let body = response.text().await.unwrap_or_default();
        Err(format!("APNs rejected push with {status}: {body}"))
    }

    /// docs/protocol.md "What a push carries", a wipe: an alert the notification extension acts on
    /// even while the phone is locked, kept by APNs for 30 days, without a sound.
    pub async fn send_wipe(
        &self,
        token: &DevicePushToken,
        device_id: &str,
        by: &str,
        signed: Option<&serde_json::Value>,
    ) -> Result<(), String> {
        let topic = self
            .default_topic
            .as_deref()
            .unwrap_or(token.bundle_id.as_str());
        let url = format!("{}/3/device/{}", endpoint(&token.environment), token.token);
        let jwt = self.jwt()?;
        let expiration = crate::clock::unix_seconds() + WIPE_PUSH_LIFETIME_SECONDS;
        let response = self
            .http
            .post(url)
            .bearer_auth(jwt)
            .header("apns-topic", topic)
            .header("apns-push-type", "alert")
            .header("apns-priority", "10")
            .header("apns-expiration", expiration.to_string())
            .header(
                "apns-collapse-id",
                scoped_collapse_id(token.push_tag.as_deref(), "taos-wipe".to_string()),
            )
            .json(&tagged(wipe_payload(device_id, by, signed), token.push_tag.as_deref()))
            .send()
            .await
            .map_err(format_error_chain)?;
        if response.status().is_success() {
            return Ok(());
        }
        let status = response.status();
        let body = response.text().await.unwrap_or_default();
        Err(format!("APNs rejected the wipe push with {status}: {body}"))
    }

    /// docs/protocol.md "What a push carries", a system message: a neutral alert the notification
    /// extension words from `code` (it reads the message itself, by `system_id`).
    pub async fn send_system(
        &self,
        token: &DevicePushToken,
        system_id: i64,
        code: &str,
    ) -> Result<(), String> {
        let topic = self
            .default_topic
            .as_deref()
            .unwrap_or(token.bundle_id.as_str());
        let url = format!("{}/3/device/{}", endpoint(&token.environment), token.token);
        let jwt = self.jwt()?;
        let response = self
            .http
            .post(url)
            .bearer_auth(jwt)
            .header("apns-topic", topic)
            .header("apns-push-type", "alert")
            .header("apns-priority", "10")
            .json(&tagged(system_payload(system_id, code), token.push_tag.as_deref()))
            .send()
            .await
            .map_err(format_error_chain)?;
        if response.status().is_success() {
            return Ok(());
        }
        let status = response.status();
        let body = response.text().await.unwrap_or_default();
        Err(format!("APNs rejected the system push with {status}: {body}"))
    }

    /// Rings an iPhone through PushKit (docs/protocol.md "Calls"): the app must report it to
    /// CallKit at once, so the payload carries all it needs, the invite included.
    pub async fn send_call_voip(
        &self,
        token: &DeviceVoipToken,
        call: &CallView,
        caller_display_name: Option<&str>,
    ) -> Result<(), VoipPushError> {
        let url = format!("{}/3/device/{}", endpoint(&token.environment), token.token);
        let jwt = self.jwt().map_err(VoipPushError::Failed)?;
        let response = self
            .http
            .post(url)
            .bearer_auth(jwt)
            .header("apns-topic", format!("{}.voip", token.bundle_id))
            .header("apns-push-type", "voip")
            .header("apns-priority", "10")
            .header("apns-expiration", call_voip_expiration(call).to_string())
            .json(&tagged(call_voip_payload(call, caller_display_name), token.push_tag.as_deref()))
            .send()
            .await
            .map_err(|error| VoipPushError::Failed(format_error_chain(error)))?;

        let status = response.status();
        if status.is_success() {
            return Ok(());
        }
        let body = response.text().await.unwrap_or_default();
        if status == reqwest::StatusCode::GONE {
            return Err(VoipPushError::DeadToken(body));
        }
        Err(VoipPushError::Failed(format!(
            "APNs rejected VoIP push with {status}: {body}"
        )))
    }

    /// An "Incoming call" alert for an Apple device without a VoIP token.
    pub async fn send_call_alert(
        &self,
        token: &DevicePushToken,
        call: &CallView,
        caller_display_name: Option<&str>,
        caller_sound: &str,
    ) -> Result<(), String> {
        let topic = self
            .default_topic
            .as_deref()
            .unwrap_or(token.bundle_id.as_str());
        let url = format!("{}/3/device/{}", endpoint(&token.environment), token.token);
        let jwt = self.jwt()?;
        let response = self
            .http
            .post(url)
            .bearer_auth(jwt)
            .header("apns-topic", topic)
            .header("apns-push-type", "alert")
            .header("apns-priority", "10")
            .header("apns-collapse-id", format!("taos-call-{}", call.call_id))
            .json(&tagged(
                call_alert_payload(call, caller_display_name, caller_sound),
                token.push_tag.as_deref(),
            ))
            .send()
            .await
            .map_err(format_error_chain)?;

        if response.status().is_success() {
            return Ok(());
        }

        let status = response.status();
        let body = response.text().await.unwrap_or_default();
        Err(format!("APNs rejected push with {status}: {body}"))
    }

    fn jwt(&self) -> Result<String, String> {
        let mut cache = self
            .token_cache
            .lock()
            .map_err(|_| "APNs token cache poisoned".to_string())?;
        if let Some(cached) = cache.as_ref()
            && cached.minted_at.elapsed() < TOKEN_REFRESH_AFTER
        {
            return Ok(cached.jwt.clone());
        }
        let jwt = self.sign_jwt()?;
        *cache = Some(CachedToken {
            jwt: jwt.clone(),
            minted_at: Instant::now(),
        });
        Ok(jwt)
    }

    fn sign_jwt(&self) -> Result<String, String> {
        let mut header = Header::new(Algorithm::ES256);
        header.kid = Some(self.key_id.clone());
        encode(
            &header,
            &ApnsClaims {
                iss: self.team_id.clone(),
                iat: crate::clock::unix_seconds(),
            },
            &self.signing_key,
        )
        .map_err(|error| error.to_string())
    }
}

#[cfg(test)]
impl ApnsClient {
    /// A client with a throwaway signing key, for tests that never get as far as sending.
    pub(crate) fn for_tests() -> Self {
        let pkcs8 = ring::signature::EcdsaKeyPair::generate_pkcs8(
            &ring::signature::ECDSA_P256_SHA256_FIXED_SIGNING,
            &ring::rand::SystemRandom::new(),
        )
        .expect("a P-256 key");
        Self {
            http: crate::apns::push_http_client(),
            key_id: "test-key".to_string(),
            team_id: "test-team".to_string(),
            signing_key: EncodingKey::from_ec_der(pkcs8.as_ref()),
            default_topic: None,
            token_cache: Arc::new(Mutex::new(None)),
        }
    }
}

#[derive(Debug)]
pub enum VoipPushError {
    /// APNs says the VoIP token is no longer valid (410): the app was removed or re-registered.
    DeadToken(String),
    Failed(String),
}

fn endpoint(environment: &str) -> &'static str {
    match environment {
        "production" => "https://api.push.apple.com",
        _ => "https://api.sandbox.push.apple.com",
    }
}

/// APNs keeps a wipe push this long for a phone that is off.
const WIPE_PUSH_LIFETIME_SECONDS: i64 = 30 * 24 * 60 * 60;

/// The wipe push: localized on the device (`push.title`, `push.wipe`), naming the device it is for.
/// docs/protocol.md "Signed orders": once the order is signed, the push carries it and the key that
/// signed it (not the signer's chain: the push stays small).
pub(crate) fn wipe_payload(device_id: &str, by: &str, signed: Option<&serde_json::Value>) -> serde_json::Value {
    let mut payload = json!({
        "aps": {
            "alert": { "title-loc-key": "push.title", "loc-key": "push.wipe" },
            "mutable-content": 1,
        },
        "kind": "wipe",
        "device_id": device_id,
        "by": by,
    });
    if let Some((order, key)) = signed_wipe_fields(signed) {
        payload["order"] = order;
        payload["signing_public_key"] = serde_json::Value::String(key);
    }
    payload
}

/// The order and the signer's key of a signed wipe, for its push.
pub(crate) fn signed_wipe_fields(signed: Option<&serde_json::Value>) -> Option<(serde_json::Value, String)> {
    let signed = signed?;
    let key = signed.pointer("/signer/signing_public_key")?.as_str()?.to_string();
    Some((signed.get("order")?.clone(), key))
}

/// The system message push: localized on the device (`push.title`, `push.system`), with a sound.
pub(crate) fn system_payload(system_id: i64, code: &str) -> serde_json::Value {
    json!({
        "aps": {
            "alert": { "title-loc-key": "push.title", "loc-key": "push.system" },
            "mutable-content": 1,
            "sound": "default",
            "thread-id": "taos-system",
        },
        "kind": "system",
        "system_id": system_id,
        "code": code,
    })
}

/// A VoIP push is worth nothing after the ring window: it expires with it (seconds).
fn call_voip_expiration(call: &CallView) -> i64 {
    call.ring_expires_at_ms.unwrap_or(call.created_at_ms) / 1000
}

/// What PushKit hands the app: the call as the callee sees it, invite included.
fn call_voip_payload(call: &CallView, caller_display_name: Option<&str>) -> serde_json::Value {
    json!({
        "call": call,
        "caller_display_name": notification_alert_title(caller_display_name),
    })
}

/// `caller_sound`: the caller's notification sound (docs/protocol.md "Notification sounds").
fn call_alert_payload(
    call: &CallView,
    caller_display_name: Option<&str>,
    caller_sound: &str,
) -> serde_json::Value {
    json!({
        "aps": {
            "alert": {
                "title": notification_alert_title(caller_display_name),
                "body": if call.media == "video" { "Incoming video call" } else { "Incoming call" },
            },
            "sound": crate::protocol::notification_sound_file(caller_sound),
            "thread-id": notification_thread(&call.caller_account_id, None),
        },
        "kind": "call",
        "call_id": call.call_id,
        "media": call.media,
        "sender_account_id": call.caller_account_id,
        "sender_display_name": caller_display_name,
    })
}

#[derive(Clone, Debug, Default)]
pub struct PushNotificationContext {
    /// `<public_url>/v1/accounts/{sender}/avatar`, only when the sender has an avatar and the broker
    /// a public address (docs/protocol.md "The broker's public address").
    pub sender_avatar_url: Option<String>,
    /// "we" for a copy of a We message (docs/protocol.md "We"); `None` for a direct message.
    pub chat_id: Option<String>,
    /// The newest message of a burst, released when its push window ends (`PushNotificationLimiter`
    /// in http.rs): it updates the alert the burst already made, without a sound.
    pub quiet: bool,
    /// The sender's notification sound (docs/protocol.md "Notification sounds"); empty reads as `family`.
    pub sound: String,
    /// Whether the recipient may write back to the chat, as far as the broker knows: the alert then
    /// has the category whose actions are Reply and Mark as Read.
    pub can_answer: bool,
}

impl PushNotificationContext {
    /// The sender's sound, `family` when none is known.
    pub fn sound(&self) -> &str {
        if self.sound.is_empty() { "family" } else { &self.sound }
    }
}

/// The notification category of an ordinary message (docs/protocol.md "What a push carries"); its
/// actions are the Apple clients' (`TaoNotificationPrivacy.messageCategory`).
const MESSAGE_CATEGORY: &str = "taos.message";

/// The thread a push groups under and collapses by: the sender's chat, or the shared chat.
pub(crate) fn notification_thread(sender_account_id: &str, chat_id: Option<&str>) -> String {
    match chat_id {
        Some(chat_id) => format!("taos-{chat_id}"),
        None => format!("taos-{sender_account_id}"),
    }
}

/// docs/protocol.md "Push tags and extra pushes": the payload with the device's own name for the
/// account it is for, when the device gave one with its token.
fn tagged(mut payload: serde_json::Value, push_tag: Option<&str>) -> serde_json::Value {
    if let Some(tag) = push_tag {
        payload["push_tag"] = json!(tag);
    }
    payload
}

/// A collapse id replaces the earlier push of the same id on the whole device, so with a push tag it
/// is one of that account's own: two accounts of one phone may both have the same chat (We of two
/// servers, one friend). Without a tag it is `id` as it is. APNs takes at most 64 bytes.
pub(crate) fn scoped_collapse_id(push_tag: Option<&str>, id: String) -> String {
    match push_tag {
        Some(tag) => {
            let digest = crate::crypto::sha256_hex(format!("{tag}\n{id}").as_bytes());
            format!("taos-{}", &digest[..40])
        }
        None => id,
    }
}

/// What APNs shows until the app's notification extension replaces it (docs/protocol.md "What a
/// push carries"): a neutral alert the device localizes (`push.title`, `push.new_message`), and what
/// the extension needs to fetch and decrypt the message itself. No text and no name of the sender:
/// the device names the sender from its own contacts. A quiet push asks for no sound.
fn apns_payload(envelope: &MessageEnvelope, context: &PushNotificationContext) -> serde_json::Value {
    let mut aps = json!({
        "alert": { "title-loc-key": "push.title", "loc-key": "push.new_message" },
        "mutable-content": 1,
        "thread-id": notification_thread(
            &envelope.sender_account_id,
            context.chat_id.as_deref(),
        )
    });
    if context.can_answer {
        aps["category"] = json!(MESSAGE_CATEGORY);
    }
    if !context.quiet {
        aps["sound"] = json!(crate::protocol::notification_sound_file(context.sound()));
    }
    let mut payload = json!({
        "aps": aps,
        "kind": "message",
        "message_id": envelope.message_id,
        "sender_account_id": envelope.sender_account_id,
        "sender_device_id": envelope.sender_device_id,
    });
    if let Some(url) = &context.sender_avatar_url {
        payload["sender_avatar_url"] = json!(url);
    }
    if let Some(url) = &envelope.push_image_url {
        payload["image_url"] = json!(url);
    }
    if let Some(chat_id) = &context.chat_id {
        payload["chat_id"] = json!(chat_id);
    }
    payload
}

fn notification_alert_title(sender_display_name: Option<&str>) -> String {
    let Some(name) = sender_display_name else {
        return "TaoS".to_string();
    };
    let compact = name.split_whitespace().collect::<Vec<_>>().join(" ");
    if compact.is_empty() {
        "TaoS".to_string()
    } else {
        compact
    }
}

#[derive(Debug, Serialize, Deserialize)]
struct ApnsClaims {
    iss: String,
    iat: i64,
}

fn optional_env(name: &str) -> Option<String> {
    std::env::var(name)
        .ok()
        .map(|value| value.trim().to_string())
        .filter(|value| !value.is_empty())
}

fn read_private_key(path: String) -> Result<String, String> {
    fs::read_to_string(&path).map_err(|error| format!("failed to read {path}: {error}"))
}

pub(crate) fn format_error_chain(error: reqwest::Error) -> String {
    let mut message = error.to_string();
    let mut source = error.source();
    while let Some(error) = source {
        message.push_str(": ");
        message.push_str(&error.to_string());
        source = error.source();
    }
    message
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::{
        PushNotificationContext, apns_payload, call_alert_payload, call_voip_expiration,
        call_voip_payload, notification_alert_title, scoped_collapse_id, system_payload, tagged, wipe_payload,
    };
    use crate::protocol::{CallState, CallView, MessageEnvelope};

    /// docs/protocol.md "What a push carries": the alert is neutral and localized on the device; the
    /// payload names what happened and nothing of what was said.
    #[test]
    fn apns_message_payload_is_neutral_with_kind_and_loc_keys() {
        let envelope = MessageEnvelope {
            version: Some(crate::protocol::ENVELOPE_VERSION.to_string()),
            message_id: "m".to_string(),
            sender_account_id: "alice".to_string(),
            sender_device_id: "alice-mac".to_string(),
            recipient_account_id: "bob".to_string(),
            sent_at: 1,
            nonce: "n".to_string(),
            ciphertext: "c".to_string(),
            envelope_signature: "s".to_string(),
            push_behavior: None,
            push_preview: Some("the card is 4111 1111 1111 1111".to_string()),
            push_image_url: None,
            server_sequence: None,
            delegated_by: None,
            accepted_at_ms: None,
            chat_id: Some("we".to_string()),
            client_message_id: None,
            target_client_message_id: None,
            thread_root_id: None,
            file_ids: None,
            supersede: None,
        };
        let neutral = json!({ "title-loc-key": "push.title", "loc-key": "push.new_message" });
        let we = apns_payload(
            &envelope,
            &PushNotificationContext {
                sender_avatar_url: None,
                chat_id: Some("we".to_string()),
                quiet: false,
                sound: "rise".to_string(),
                can_answer: true,
            },
        );
        assert_eq!(
            we,
            json!({
                "aps": { "alert": neutral, "mutable-content": 1, "category": "taos.message",
                         "thread-id": "taos-we", "sound": "tao-rise.caf" },
                "kind": "message",
                "message_id": "m",
                "sender_account_id": "alice",
                "sender_device_id": "alice-mac",
                "chat_id": "we",
            })
        );
        assert!(!we.to_string().contains("4111"), "no text of the message");
        // A group's copy (docs/protocol.md "Groups"): grouped and collapsed by the group, and as
        // neutral: no title of the group, no name of the author.
        let group_id = "grp_family0000000000000000";
        let group = apns_payload(
            &MessageEnvelope { chat_id: Some(group_id.to_string()), ..envelope.clone() },
            &PushNotificationContext {
                sender_avatar_url: None,
                chat_id: Some(group_id.to_string()),
                quiet: false,
                sound: "friends".to_string(),
                can_answer: true,
            },
        );
        assert_eq!(
            group,
            json!({
                "aps": { "alert": neutral, "mutable-content": 1, "category": "taos.message",
                         "thread-id": format!("taos-{group_id}"), "sound": "tao-friends.caf" },
                "kind": "message",
                "message_id": "m",
                "sender_account_id": "alice",
                "sender_device_id": "alice-mac",
                "chat_id": group_id,
            })
        );
        assert_eq!(super::notification_thread("alice", Some(group_id)), format!("taos-{group_id}"));
        let direct_envelope = MessageEnvelope {
            version: Some(crate::protocol::ENVELOPE_VERSION.to_string()),
            chat_id: None,
            push_image_url: Some("https://example.com/p.png".to_string()),
            ..envelope
        };
        let direct = apns_payload(
            &direct_envelope,
            &PushNotificationContext {
                sender_avatar_url: Some("https://chat.example.org/v1/accounts/alice/avatar".to_string()),
                ..PushNotificationContext::default()
            },
        );
        assert_eq!(direct["aps"]["alert"], neutral);
        // The recipient cannot answer: no actions to offer.
        assert!(direct["aps"].get("category").is_none());
        assert_eq!(direct["aps"]["thread-id"], "taos-alice");
        // No sound known: a person of the family.
        assert_eq!(direct["aps"]["sound"], "tao-family.caf");
        assert_eq!(direct["kind"], "message");
        assert_eq!(direct["sender_avatar_url"], "https://chat.example.org/v1/accounts/alice/avatar");
        assert_eq!(direct["image_url"], "https://example.com/p.png");
        assert!(direct.get("chat_id").is_none());
        assert!(direct.get("sender_display_name").is_none());
        let quiet = apns_payload(
            &direct_envelope,
            &PushNotificationContext {
                quiet: true,
                can_answer: true,
                ..PushNotificationContext::default()
            },
        );
        assert_eq!(quiet["aps"]["category"], "taos.message");
        // APNs refuses more than 4096 bytes. Every field at its longest: ids and the device id as
        // long as the broker takes, a push picture of 2048 characters, a host name of 253.
        let account_id = "A".repeat(64);
        let longest = apns_payload(
            &MessageEnvelope {
                message_id: "m".repeat(200),
                sender_account_id: account_id.clone(),
                sender_device_id: "d".repeat(128),
                push_image_url: Some(format!("https://{}", "p".repeat(2_040))),
                ..direct_envelope.clone()
            },
            &PushNotificationContext {
                sender_avatar_url: Some(format!(
                    "https://{}:65535/v1/accounts/{account_id}/avatar",
                    "h".repeat(253)
                )),
                chat_id: Some("grp_".to_string() + &"g".repeat(60)),
                quiet: false,
                sound: "friends".to_string(),
                can_answer: true,
            },
        );
        let longest = tagged(longest, Some("t".repeat(64).as_str())).to_string();
        assert!(longest.len() <= 4096, "{} bytes", longest.len());
        assert!(quiet["aps"].get("sound").is_none());
        assert!(quiet.get("sender_avatar_url").is_none());
        assert_eq!(quiet["aps"]["alert"], neutral);
    }

    fn ringing_call() -> CallView {
        CallView {
            call_id: "call-1".to_string(),
            media: "audio".to_string(),
            state: CallState::Ringing,
            caller_account_id: "alice".to_string(),
            caller_device_id: "alice-phone".to_string(),
            callee_account_id: "bob".to_string(),
            created_at_ms: 1_793_280_000_500,
            ring_expires_at_ms: Some(1_793_280_060_500),
            answered_at_ms: None,
            answered_device_id: None,
            ended_at_ms: None,
            end_reason: None,
            ended_by_account_id: None,
            caller_video: false,
            callee_video: false,
            revision: 3,
            invite: None,
            key: None,
        }
    }

    /// docs/protocol.md "Push tags and extra pushes".
    #[test]
    fn a_push_tag_names_the_account_and_keeps_its_pushes_apart() {
        let plain = || "taos-we".to_string();
        assert_eq!(scoped_collapse_id(None, plain()), "taos-we");
        let scoped = scoped_collapse_id(Some("first"), plain());
        assert_eq!(scoped, scoped_collapse_id(Some("first"), plain()));
        assert_ne!(scoped, scoped_collapse_id(Some("second"), plain()));
        assert_ne!(scoped, scoped_collapse_id(Some("first"), "taos-wipe".to_string()));
        assert!(scoped.starts_with("taos-") && scoped.len() <= 64, "{scoped}");

        for payload in [
            wipe_payload("phone", "admin", None),
            system_payload(41, "device.added"),
            call_voip_payload(&ringing_call(), None),
            call_alert_payload(&ringing_call(), None, "family"),
        ] {
            assert_eq!(tagged(payload.clone(), None), payload);
            let named = tagged(payload.clone(), Some("first"));
            assert_eq!(named["push_tag"], "first");
            assert_eq!(named["kind"], payload["kind"]);
        }
    }

    #[test]
    fn a_video_calls_alert_says_so() {
        let video = CallView { media: "video".to_string(), ..ringing_call() };
        let payload = call_alert_payload(&video, Some("Alice"), "family");
        assert_eq!(payload["aps"]["alert"], json!({ "title": "Alice", "body": "Incoming video call" }));
        assert_eq!(payload["media"], "video");
    }

    #[test]
    fn a_voip_push_carries_the_call_and_expires_with_the_ring() {
        let call = ringing_call();
        let payload = call_voip_payload(&call, Some("  Alice\n Smith "));
        assert_eq!(payload["call"], serde_json::to_value(&call).unwrap());
        assert_eq!(payload["call"]["state"], "ringing");
        assert!(payload["call"].get("answered_at_ms").is_none());
        assert_eq!(payload["caller_display_name"], "Alice Smith");
        assert_eq!(call_voip_payload(&call, None)["caller_display_name"], "TaoS");
        assert_eq!(call_voip_expiration(&call), 1_793_280_060);
        let ended = CallView {
            state: CallState::Ended,
            ring_expires_at_ms: None,
            ..call
        };
        assert_eq!(call_voip_expiration(&ended), 1_793_280_000);
    }

    #[test]
    fn a_call_alert_names_the_caller() {
        assert_eq!(
            call_alert_payload(&ringing_call(), Some("Alice"), "family"),
            json!({
                "aps": {
                    "alert": { "title": "Alice", "body": "Incoming call" },
                    "sound": "tao-family.caf",
                    "thread-id": "taos-alice",
                },
                "kind": "call",
                "media": "audio",
                "call_id": "call-1",
                "sender_account_id": "alice",
                "sender_display_name": "Alice",
            })
        );
        let anonymous = call_alert_payload(&ringing_call(), None, "rise");
        assert_eq!(anonymous["aps"]["alert"]["title"], "TaoS");
        assert!(anonymous["sender_display_name"].is_null());
        assert_eq!(anonymous["aps"]["sound"], "tao-rise.caf");
    }

    #[test]
    fn notification_alert_title_uses_sender_display_name() {
        assert_eq!(notification_alert_title(Some("  Bei\nFeng  ")), "Bei Feng");
        assert_eq!(notification_alert_title(Some("  ")), "TaoS");
        assert_eq!(notification_alert_title(None), "TaoS");
    }
}
