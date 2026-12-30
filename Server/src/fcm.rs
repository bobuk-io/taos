use std::fmt;
use std::fs;
use std::time::{Duration, Instant};

use jsonwebtoken::{Algorithm, EncodingKey, Header, encode};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio::sync::Mutex;

use crate::apns::{format_error_chain, notification_thread, scoped_collapse_id};
use crate::protocol::{CallView, MessageEnvelope};
use crate::store::DevicePushToken;

const OAUTH_TOKEN_URL: &str = "https://oauth2.googleapis.com/token";
const OAUTH_SCOPE: &str = "https://www.googleapis.com/auth/firebase.messaging";
const JWT_BEARER_GRANT: &str = "urn:ietf:params:oauth:grant-type:jwt-bearer";
const FCM_API: &str = "https://fcm.googleapis.com";
// Google's access tokens live an hour; fetch a new one this long before the old one expires.
const ACCESS_TOKEN_REFRESH_MARGIN: Duration = Duration::from_secs(5 * 60);
// A wake-up is only worth delivering for a few hours: a phone offline longer polls its inbox when it
// comes back anyway.
const MESSAGE_TTL: &str = "14400s";

struct CachedAccessToken {
    token: String,
    use_until: Instant,
}

pub struct FcmClient {
    http: reqwest::Client,
    project_id: String,
    client_email: String,
    private_key_id: Option<String>,
    signing_key: EncodingKey,
    // Google's endpoints; tests point them at a local stand-in.
    token_url: String,
    api_base: String,
    // Held across the token request, so concurrent sends wait for one fetch instead of each making
    // their own.
    access_token: Mutex<Option<CachedAccessToken>>,
}

#[derive(Debug)]
pub enum FcmError {
    /// FCM will never deliver to this token again, so the broker forgets it.
    DeadToken(String),
    Failed(String),
}

impl fmt::Display for FcmError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::DeadToken(reason) | Self::Failed(reason) => formatter.write_str(reason),
        }
    }
}

#[derive(Deserialize)]
struct ServiceAccountKey {
    project_id: String,
    client_email: String,
    private_key: String,
    #[serde(default)]
    private_key_id: Option<String>,
}

impl FcmClient {
    pub fn from_env() -> Result<Option<Self>, String> {
        let Some(path) = optional_env("TAO_FCM_SERVICE_ACCOUNT_FILE") else {
            return Ok(None);
        };
        let key =
            fs::read_to_string(&path).map_err(|error| format!("failed to read {path}: {error}"))?;
        Self::from_service_account(&key)
            .map(Some)
            .map_err(|error| format!("{path}: {error}"))
    }

    fn from_service_account(key: &str) -> Result<Self, String> {
        let key: ServiceAccountKey = serde_json::from_str(key)
            .map_err(|error| format!("not a Google service-account key: {error}"))?;
        if key.project_id.is_empty() || key.client_email.is_empty() {
            return Err(
                "not a Google service-account key: needs project_id and client_email".into(),
            );
        }
        let signing_key = EncodingKey::from_rsa_pem(key.private_key.as_bytes())
            .map_err(|error| format!("invalid private_key: {error}"))?;
        Ok(Self {
            http: crate::apns::push_http_client(),
            project_id: key.project_id,
            client_email: key.client_email,
            private_key_id: key.private_key_id.filter(|id| !id.is_empty()),
            signing_key,
            token_url: OAUTH_TOKEN_URL.to_string(),
            api_base: FCM_API.to_string(),
            access_token: Mutex::new(None),
        })
    }

    pub async fn send_new_message(
        &self,
        token: &DevicePushToken,
        envelope: &MessageEnvelope,
        sound: &str,
        muted: bool,
    ) -> Result<(), FcmError> {
        let mut message = fcm_message(&token.token, envelope, sound);
        if muted {
            // docs/protocol.md "Muted chats": only a wake-up to sync, at the priority of one.
            message["data"]["muted"] = json!("true");
            message["android"]["priority"] = json!("NORMAL");
        }
        self.send(scoped(message, token)).await
    }

    /// docs/protocol.md "Calls", "Pushes": a data message that rings an Android device which said it
    /// takes calls. It names the call; the app reads the invite with `GET /v1/calls`.
    pub async fn send_call(
        &self,
        token: &DevicePushToken,
        call: &CallView,
        caller_display_name: Option<&str>,
        now: i64,
    ) -> Result<(), FcmError> {
        self.send(scoped(fcm_call_message(&token.token, call, caller_display_name, now), token)).await
    }

    /// docs/protocol.md "What a push carries", a wipe: a high-priority data message the app acts on
    /// by itself, kept by FCM as long as it keeps anything.
    pub async fn send_wipe(
        &self,
        token: &DevicePushToken,
        device_id: &str,
        by: &str,
        signed: Option<&Value>,
    ) -> Result<(), FcmError> {
        self.send(scoped(fcm_wipe_message(&token.token, device_id, by, signed), token)).await
    }

    /// docs/protocol.md "What a push carries", a system message: a data message the app words itself.
    pub async fn send_system(
        &self,
        token: &DevicePushToken,
        system_id: i64,
        code: &str,
    ) -> Result<(), FcmError> {
        self.send(scoped(fcm_system_message(&token.token, system_id, code), token)).await
    }

    async fn send(&self, message: Value) -> Result<(), FcmError> {
        let access_token = self.access_token().await.map_err(FcmError::Failed)?;
        let response = self
            .http
            .post(format!(
                "{}/v1/projects/{}/messages:send",
                self.api_base, self.project_id
            ))
            .bearer_auth(access_token)
            .json(&json!({ "message": message }))
            .send()
            .await
            .map_err(|error| FcmError::Failed(format_error_chain(error)))?;

        if response.status().is_success() {
            return Ok(());
        }

        let status = response.status();
        let body = response.text().await.unwrap_or_default();
        if is_dead_token(&serde_json::from_str(&body).unwrap_or(Value::Null)) {
            return Err(FcmError::DeadToken(format!(
                "FCM answered {status}: {body}"
            )));
        }
        Err(FcmError::Failed(format!(
            "FCM rejected push with {status}: {body}"
        )))
    }

    /// The signed JWT a service account trades for an access token (RFC 7523).
    fn oauth_assertion(&self, issued_at: i64) -> Result<String, String> {
        let mut header = Header::new(Algorithm::RS256);
        header.kid = self.private_key_id.clone();
        encode(
            &header,
            &OAuthClaims {
                iss: self.client_email.clone(),
                sub: self.client_email.clone(),
                aud: OAUTH_TOKEN_URL.to_string(),
                scope: OAUTH_SCOPE.to_string(),
                iat: issued_at,
                exp: issued_at + 3600,
            },
            &self.signing_key,
        )
        .map_err(|error| error.to_string())
    }

    async fn access_token(&self) -> Result<String, String> {
        let mut cached = self.access_token.lock().await;
        if let Some(token) = cached.as_ref()
            && Instant::now() < token.use_until
        {
            return Ok(token.token.clone());
        }
        let requested_at = Instant::now();
        let assertion = self.oauth_assertion(crate::clock::unix_seconds())?;
        let response = self
            .http
            .post(&self.token_url)
            .form(&[
                ("grant_type", JWT_BEARER_GRANT),
                ("assertion", assertion.as_str()),
            ])
            .send()
            .await
            .map_err(format_error_chain)?;
        if !response.status().is_success() {
            let status = response.status();
            let body = response.text().await.unwrap_or_default();
            return Err(format!(
                "Google OAuth rejected the FCM service account with {status}: {body}"
            ));
        }
        let granted: AccessTokenResponse = response.json().await.map_err(format_error_chain)?;
        let lifetime = Duration::from_secs(granted.expires_in.unwrap_or(3600));
        *cached = Some(CachedAccessToken {
            token: granted.access_token.clone(),
            use_until: requested_at + lifetime.saturating_sub(ACCESS_TOKEN_REFRESH_MARGIN),
        });
        Ok(granted.access_token)
    }
}

/// A data-only, high-priority message: it wakes the app, which polls its inbox and builds the
/// notification itself, so nothing here is shown as is. It carries no text of the message
/// (docs/protocol.md "What a push carries").
/// `sound`: the sender's notification sound (docs/protocol.md "Notification sounds"), for a sender the
/// phone does not know yet.
fn fcm_message(registration_token: &str, envelope: &MessageEnvelope, sound: &str) -> Value {
    let mut data = json!({
        "kind": "message",
        "sender_account_id": envelope.sender_account_id,
        "message_id": envelope.message_id,
        "notification_sound": sound,
    });
    if let Some(chat_id) = &envelope.chat_id {
        data["chat_id"] = Value::String(chat_id.clone());
    }
    json!({
        "token": registration_token,
        "data": data,
        "android": {
            "priority": "HIGH",
            "ttl": MESSAGE_TTL,
            "collapse_key": notification_thread(
                &envelope.sender_account_id,
                envelope.chat_id.as_deref(),
            ),
        }
    })
}

/// FCM's longest time to live: a wipe waits for a phone that is off.
const WIPE_TTL: &str = "2419200s";

/// docs/protocol.md "Signed orders": a signed order goes as its JSON text, with the signer's key (FCM
/// data values are strings).
fn fcm_wipe_message(registration_token: &str, device_id: &str, by: &str, signed: Option<&Value>) -> Value {
    let mut message = json!({
        "token": registration_token,
        "data": { "kind": "wipe", "device_id": device_id, "by": by },
        "android": { "priority": "HIGH", "ttl": WIPE_TTL, "collapse_key": "taos-wipe" }
    });
    if let Some((order, key)) = crate::apns::signed_wipe_fields(signed) {
        message["data"]["order"] = Value::String(order.to_string());
        message["data"]["signing_public_key"] = Value::String(key);
    }
    message
}

pub(crate) fn fcm_system_message(registration_token: &str, system_id: i64, code: &str) -> Value {
    json!({
        "token": registration_token,
        "data": { "kind": "system", "system_id": system_id.to_string(), "code": code },
        "android": { "priority": "HIGH" }
    })
}

/// The ring window is all a call push is worth; FCM drops it after that.
fn fcm_call_message(
    registration_token: &str,
    call: &CallView,
    caller_display_name: Option<&str>,
    now: i64,
) -> Value {
    let ring_expires_at_ms = call.ring_expires_at_ms.unwrap_or(call.created_at_ms);
    let mut data = json!({
        "kind": "call",
        "call_id": call.call_id,
        "media": call.media,
        "caller_account_id": call.caller_account_id,
        "ring_expires_at_ms": ring_expires_at_ms.to_string(),
    });
    if let Some(name) = caller_display_name {
        data["caller_display_name"] = json!(name);
    }
    let ttl = (ring_expires_at_ms - now).max(0) / 1000;
    json!({
        "token": registration_token,
        "data": data,
        "android": { "priority": "HIGH", "ttl": format!("{ttl}s") }
    })
}

/// docs/protocol.md "Push tags and extra pushes": the device's own name for the account in `data`, and
/// a collapse key of that account's own.
fn scoped(mut message: Value, token: &DevicePushToken) -> Value {
    if let Some(tag) = &token.push_tag {
        message["data"]["push_tag"] = json!(tag);
        if let Some(key) = message.pointer("/android/collapse_key").and_then(Value::as_str) {
            message["android"]["collapse_key"] = json!(scoped_collapse_id(Some(tag), key.to_string()));
        }
    }
    message
}

/// UNREGISTERED means the app is gone or its token rotated. INVALID_ARGUMENT counts only when FCM
/// blames `message.token` itself, so a payload mistake never costs a device its token.
fn is_dead_token(body: &Value) -> bool {
    let details = body.pointer("/error/details").and_then(Value::as_array);
    details.into_iter().flatten().any(|detail| {
        detail.get("errorCode").and_then(Value::as_str) == Some("UNREGISTERED")
            || detail
                .get("fieldViolations")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .any(|violation| {
                    violation.get("field").and_then(Value::as_str) == Some("message.token")
                })
    })
}

#[derive(Debug, Serialize, Deserialize)]
struct OAuthClaims {
    iss: String,
    sub: String,
    aud: String,
    scope: String,
    iat: i64,
    exp: i64,
}

#[derive(Deserialize)]
struct AccessTokenResponse {
    access_token: String,
    expires_in: Option<u64>,
}

fn optional_env(name: &str) -> Option<String> {
    std::env::var(name)
        .ok()
        .map(|value| value.trim().to_string())
        .filter(|value| !value.is_empty())
}

/// Google's OAuth and FCM endpoints on a local port, answering from memory.
#[cfg(test)]
pub(crate) mod fake {
    use std::sync::{Arc, Mutex};

    use axum::Router;
    use axum::body::Bytes;
    use axum::extract::State;
    use axum::http::{HeaderMap, StatusCode, Uri};
    use axum::response::Json;
    use serde_json::{Value, json};
    use tokio::sync::mpsc;

    use super::FcmClient;

    // A throwaway RSA key made with openssl for these tests only; it signs nothing anywhere else.
    pub(crate) const TEST_KEY: &str = include_str!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/src/testdata/fcm-test-key.pem"
    ));
    pub(crate) const TEST_PUBLIC_KEY: &str = include_str!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/src/testdata/fcm-test-key.pub.pem"
    ));

    // What FCM answered the live smoke test for a malformed and for a never-issued token.
    pub(crate) fn invalid_token_error() -> Value {
        json!({"error": {
            "code": 400,
            "message": "The registration token is not a valid FCM registration token",
            "status": "INVALID_ARGUMENT",
            "details": [
                {"@type": "type.googleapis.com/google.firebase.fcm.v1.FcmError",
                 "errorCode": "INVALID_ARGUMENT"},
                {"@type": "type.googleapis.com/google.rpc.BadRequest",
                 "fieldViolations": [{"field": "message.token",
                     "description": "The registration token is not a valid FCM registration token"}]}
            ]
        }})
    }

    pub(crate) fn unregistered_error() -> Value {
        json!({"error": {
            "code": 404,
            "message": "NotRegistered",
            "status": "NOT_FOUND",
            "details": [{"@type": "type.googleapis.com/google.firebase.fcm.v1.FcmError",
                         "errorCode": "UNREGISTERED"}]
        }})
    }

    pub(crate) struct FakeGoogle {
        pub(crate) expires_in: u64,
        /// What a send answers: status and body.
        pub(crate) send_answer: Mutex<(u16, Value)>,
        pub(crate) token_requests: Mutex<Vec<String>>,
        /// Each send's authorization header and body, also streamed to the receiver `start` returns.
        pub(crate) sends: Mutex<Vec<(String, Value)>>,
        sent: mpsc::UnboundedSender<Value>,
    }

    pub(crate) async fn start(
        expires_in: u64,
    ) -> (Arc<FakeGoogle>, FcmClient, mpsc::UnboundedReceiver<Value>) {
        let (sent, receiver) = mpsc::unbounded_channel();
        let google = Arc::new(FakeGoogle {
            expires_in,
            send_answer: Mutex::new((200, json!({ "name": "projects/taos-test/messages/1" }))),
            token_requests: Mutex::new(Vec::new()),
            sends: Mutex::new(Vec::new()),
            sent,
        });
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("bind");
        let base = format!("http://{}", listener.local_addr().expect("address"));
        let app = Router::new().fallback(answer).with_state(google.clone());
        tokio::spawn(async move { axum::serve(listener, app).await.expect("serve") });

        let key = json!({
            "project_id": "taos-test",
            "client_email": "push@taos-test.iam.gserviceaccount.com",
            "private_key": TEST_KEY,
            "private_key_id": "key-1",
        });
        let mut client = FcmClient::from_service_account(&key.to_string()).expect("client");
        client.token_url = format!("{base}/token");
        client.api_base = base;
        (google, client, receiver)
    }

    async fn answer(
        State(google): State<Arc<FakeGoogle>>,
        uri: Uri,
        headers: HeaderMap,
        body: Bytes,
    ) -> (StatusCode, Json<Value>) {
        if uri.path() == "/token" {
            let mut requests = google.token_requests.lock().unwrap();
            requests.push(String::from_utf8_lossy(&body).into_owned());
            let access_token = format!("access-{}", requests.len());
            return (
                StatusCode::OK,
                Json(json!({ "access_token": access_token, "expires_in": google.expires_in })),
            );
        }
        assert_eq!(uri.path(), "/v1/projects/taos-test/messages:send");
        let body: Value = serde_json::from_slice(&body).expect("json send");
        let authorization = headers["authorization"].to_str().unwrap().to_string();
        google
            .sends
            .lock()
            .unwrap()
            .push((authorization, body.clone()));
        let _ = google.sent.send(body);
        let (status, answer) = google.send_answer.lock().unwrap().clone();
        (StatusCode::from_u16(status).unwrap(), Json(answer))
    }
}

#[cfg(test)]
mod tests {
    use jsonwebtoken::{DecodingKey, Validation, decode, decode_header};
    use serde_json::json;

    use super::fake::{self, TEST_PUBLIC_KEY, invalid_token_error, unregistered_error};
    use super::{FcmError, OAuthClaims, fcm_message, fcm_wipe_message, is_dead_token};
    use crate::protocol::MessageEnvelope;
    use crate::store::DevicePushToken;

    fn envelope(message_id: &str, push_preview: Option<&str>) -> MessageEnvelope {
        MessageEnvelope {
            version: Some(crate::protocol::ENVELOPE_VERSION.to_string()),
            message_id: message_id.to_string(),
            sender_account_id: "alice".to_string(),
            sender_device_id: "alice-mac".to_string(),
            recipient_account_id: "bob".to_string(),
            sent_at: 1_790_000_000_000,
            nonce: "nonce".to_string(),
            ciphertext: "ciphertext".to_string(),
            envelope_signature: "signature".to_string(),
            push_behavior: None,
            push_preview: push_preview.map(str::to_string),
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
        }
    }

    fn device_token() -> DevicePushToken {
        DevicePushToken {
            account_id: "bob".to_string(),
            device_id: "bob-phone".to_string(),
            platform: "fcm".to_string(),
            environment: "production".to_string(),
            token: "fcm-token".to_string(),
            bundle_id: String::new(),
            updated_at: 0,
            push_tag: None,
            accepts: String::new(),
        }
    }

    #[tokio::test]
    async fn oauth_assertion_names_the_service_account_and_the_messaging_scope() {
        let (_, client, _) = fake::start(3599).await;
        let assertion = client.oauth_assertion(1_790_000_000).expect("assertion");

        let header = decode_header(&assertion).expect("header");
        assert_eq!(header.alg, jsonwebtoken::Algorithm::RS256);
        assert_eq!(header.kid.as_deref(), Some("key-1"));
        let mut validation = Validation::new(jsonwebtoken::Algorithm::RS256);
        validation.set_audience(&["https://oauth2.googleapis.com/token"]);
        validation.validate_exp = false;
        let claims = decode::<OAuthClaims>(
            &assertion,
            &DecodingKey::from_rsa_pem(TEST_PUBLIC_KEY.as_bytes()).expect("public key"),
            &validation,
        )
        .expect("signature verifies")
        .claims;
        assert_eq!(claims.iss, "push@taos-test.iam.gserviceaccount.com");
        assert_eq!(claims.sub, "push@taos-test.iam.gserviceaccount.com");
        assert_eq!(claims.aud, "https://oauth2.googleapis.com/token");
        assert_eq!(
            claims.scope,
            "https://www.googleapis.com/auth/firebase.messaging"
        );
        assert_eq!((claims.iat, claims.exp), (1_790_000_000, 1_790_003_600));
    }

    #[test]
    fn the_message_is_data_only_and_high_priority() {
        // Even an older sender's preview never reaches the push (docs/protocol.md "What a push
        // carries").
        for preview in [None, Some("  hi\nthere  ")] {
            assert_eq!(
                fcm_message("fcm-token", &envelope("msg-1", preview), "friends"),
                json!({
                    "token": "fcm-token",
                    "data": {
                        "kind": "message",
                        "sender_account_id": "alice",
                        "message_id": "msg-1",
                        "notification_sound": "friends"
                    },
                    "android": {"priority": "HIGH", "ttl": "14400s", "collapse_key": "taos-alice"}
                })
            );
        }
    }

    #[test]
    fn the_wipe_is_high_priority_data_kept_as_long_as_fcm_keeps_anything() {
        assert_eq!(
            fcm_wipe_message("fcm-token", "old-pixel", "admin", None),
            json!({
                "token": "fcm-token",
                "data": { "kind": "wipe", "device_id": "old-pixel", "by": "admin" },
                "android": { "priority": "HIGH", "ttl": "2419200s", "collapse_key": "taos-wipe" }
            })
        );
    }

    #[test]
    fn only_a_token_fcm_disowns_counts_as_dead() {
        assert!(is_dead_token(&unregistered_error()));
        assert!(is_dead_token(&invalid_token_error()));
        // The payload, not the token, is wrong: the token stays.
        assert!(!is_dead_token(&json!({"error": {
            "status": "INVALID_ARGUMENT",
            "details": [{"errorCode": "INVALID_ARGUMENT"},
                        {"fieldViolations": [{"field": "message.android.ttl"}]}]
        }})));
        assert!(!is_dead_token(
            &json!({"error": {"status": "UNAVAILABLE", "details": [{"errorCode": "UNAVAILABLE"}]}})
        ));
        assert!(!is_dead_token(
            &json!({"error": {"status": "PERMISSION_DENIED"}})
        ));
        assert!(!is_dead_token(&serde_json::Value::Null));
    }

    #[tokio::test]
    async fn one_access_token_serves_sends_until_shortly_before_it_expires() {
        let (google, client, _) = fake::start(3599).await;
        for message_id in ["one", "two"] {
            client
                .send_new_message(&device_token(), &envelope(message_id, None), "family", false)
                .await
                .expect("sent");
        }
        let token_requests = google.token_requests.lock().unwrap().clone();
        assert_eq!(token_requests.len(), 1);
        assert!(token_requests[0].starts_with(
            "grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Ajwt-bearer&assertion="
        ));
        let sends = google.sends.lock().unwrap().clone();
        assert_eq!(
            sends
                .iter()
                .map(|(authorization, body)| (
                    authorization.as_str(),
                    body["message"]["data"]["message_id"].as_str().unwrap()
                ))
                .collect::<Vec<_>>(),
            vec![("Bearer access-1", "one"), ("Bearer access-1", "two")]
        );
        assert!(
            sends
                .iter()
                .all(|(_, body)| body.as_object().unwrap().len() == 1)
        );

        // A token that expires within the refresh margin is never reused.
        let (google, client, _) = fake::start(60).await;
        for message_id in ["one", "two"] {
            client
                .send_new_message(&device_token(), &envelope(message_id, None), "family", false)
                .await
                .expect("sent");
        }
        assert_eq!(google.token_requests.lock().unwrap().len(), 2);
        let authorizations = google
            .sends
            .lock()
            .unwrap()
            .iter()
            .map(|(authorization, _)| authorization.clone())
            .collect::<Vec<_>>();
        assert_eq!(authorizations, ["Bearer access-1", "Bearer access-2"]);
    }

    #[tokio::test]
    async fn a_send_reports_a_dead_token_apart_from_other_failures() {
        let (google, client, _) = fake::start(3599).await;
        for (status, body, dead) in [
            (404, unregistered_error(), true),
            (400, invalid_token_error(), true),
            (503, json!({"error": {"status": "UNAVAILABLE"}}), false),
        ] {
            *google.send_answer.lock().unwrap() = (status, body);
            let error = client
                .send_new_message(&device_token(), &envelope("m", None), "family", false)
                .await
                .expect_err("rejected");
            assert_eq!(matches!(error, FcmError::DeadToken(_)), dead, "{error}");
        }
    }

    #[test]
    fn a_service_account_key_needs_its_fields_and_an_rsa_key() {
        assert!(super::FcmClient::from_service_account("not json").is_err());
        assert!(
            super::FcmClient::from_service_account(
                &json!({"project_id": "p", "client_email": "e"}).to_string()
            )
            .is_err()
        );
        assert!(
            super::FcmClient::from_service_account(
                &json!({"project_id": "p", "client_email": "e", "private_key": "nope"}).to_string()
            )
            .is_err()
        );
    }
}
