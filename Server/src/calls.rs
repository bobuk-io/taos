//! Calls (docs/protocol.md "Calls"): the broker's state of every call, in memory like live
//! delivery, and the LiveKit room tokens it gives the two parties.

use std::collections::HashMap;
use std::sync::Mutex;
use std::time::Duration;

use jsonwebtoken::{Algorithm, EncodingKey, Header, encode};
use ring::rand::{SecureRandom, SystemRandom};
use serde::Serialize;
use tokio::sync::broadcast;

use crate::protocol::{CallState, CallView, LiveKitJoin, MessageEnvelope};
use crate::store::BrokerError;

pub const RING_TIMEOUT_MS: i64 = 60_000;
/// An ended call stays readable this long, so a device that was away learns how it ended.
pub const ENDED_RETENTION_MS: i64 = 60_000;
/// An active call nobody hung up (both apps died) is ended after this long.
pub const ACTIVE_MAX_MS: i64 = 12 * 3600 * 1000;
/// A room token only has to be good when the device connects (LiveKit refreshes it for a connected
/// participant), so it lives a minute: one handed out and not used is soon worth nothing.
pub const LIVEKIT_TOKEN_TTL_SECONDS: i64 = 60;
/// The broker's own token for one LiveKit server API call.
const LIVEKIT_SERVER_TOKEN_TTL_SECONDS: i64 = 60;
const LIVEKIT_SERVER_API_TIMEOUT: Duration = Duration::from_secs(10);
pub const CALL_SWEEP_INTERVAL: Duration = Duration::from_secs(1);
const CALL_ID_MAX_LENGTH: usize = 128;

const MEDIA: [&str; 2] = ["audio", "video"];
/// How long a party's request waits for LiveKit to take a new permission.
pub const LIVEKIT_INTERACTIVE_TIMEOUT: Duration = Duration::from_secs(4);
/// What a party may send to `/end`; `missed` is the broker's own.
const PARTY_END_REASONS: [&str; 5] = ["declined", "busy", "cancelled", "hangup", "failed"];

/// The LiveKit server calls go through: TAO_LIVEKIT_URL, TAO_LIVEKIT_API_KEY and
/// TAO_LIVEKIT_API_SECRET. Calls are on only with all three.
#[derive(Debug, Clone)]
pub struct LiveKitConfig {
    url: String,
    api_key: String,
    api_secret: String,
}

impl LiveKitConfig {
    pub fn from_env() -> Result<Option<Self>, String> {
        Self::from_values(
            std::env::var("TAO_LIVEKIT_URL").ok(),
            std::env::var("TAO_LIVEKIT_API_KEY").ok(),
            std::env::var("TAO_LIVEKIT_API_SECRET").ok(),
        )
    }

    /// `None` when none is set; an error when only some are.
    pub fn from_values(
        url: Option<String>,
        api_key: Option<String>,
        api_secret: Option<String>,
    ) -> Result<Option<Self>, String> {
        let present = |value: Option<String>| {
            value
                .map(|value| value.trim().to_string())
                .filter(|value| !value.is_empty())
        };
        match (present(url), present(api_key), present(api_secret)) {
            (None, None, None) => Ok(None),
            (Some(url), Some(api_key), Some(api_secret)) => Ok(Some(Self {
                url,
                api_key,
                api_secret,
            })),
            _ => Err(
                "TAO_LIVEKIT_URL, TAO_LIVEKIT_API_KEY and TAO_LIVEKIT_API_SECRET must be set together"
                    .to_string(),
            ),
        }
    }

    /// A token that lets this one device into this one call's room: to publish its microphone, and its
    /// camera only when the call gave it one (docs/protocol.md "Video"); never a screen.
    pub fn join(&self, call_id: &str, account_id: &str, device_id: &str, camera: bool) -> LiveKitJoin {
        let room = format!("call-{call_id}");
        let identity = format!("{account_id}:{device_id}");
        let issued_at = crate::clock::unix_seconds();
        let expires_at = issued_at + LIVEKIT_TOKEN_TTL_SECONDS;
        let claims = LiveKitClaims {
            iss: &self.api_key,
            sub: &identity,
            jti: &identity,
            nbf: issued_at,
            exp: expires_at,
            video: LiveKitVideoGrant {
                room: &room,
                room_join: true,
                can_publish: true,
                can_subscribe: true,
                can_publish_data: true,
                can_publish_sources: if camera { &["microphone", "camera"] } else { &["microphone"] },
            },
        };
        let token = encode(
            &Header::new(Algorithm::HS256),
            &claims,
            &self.signing_key(),
        )
        .expect("an HS256 token always encodes");
        LiveKitJoin {
            url: self.url.clone(),
            room,
            identity,
            token,
            expires_at,
        }
    }

    fn signing_key(&self) -> EncodingKey {
        EncodingKey::from_secret(self.api_secret.as_bytes()).expect("from_values refuses an empty secret")
    }

    /// The LiveKit server API's origin: TAO_LIVEKIT_URL with `ws` / `wss` read as `http` / `https`.
    pub fn api_base(&self) -> String {
        let url = self.url.trim_end_matches('/');
        if let Some(rest) = url.strip_prefix("wss://") {
            format!("https://{rest}")
        } else if let Some(rest) = url.strip_prefix("ws://") {
            format!("http://{rest}")
        } else {
            url.to_string()
        }
    }

    /// The broker's token for the server API: it may delete and moderate this one room
    /// (`roomCreate` deletes, `roomAdmin` removes participants), for a minute.
    fn server_token(&self, room: &str) -> String {
        let issued_at = crate::clock::unix_seconds();
        let claims = LiveKitServerClaims {
            iss: &self.api_key,
            sub: "tao-broker",
            nbf: issued_at,
            exp: issued_at + LIVEKIT_SERVER_TOKEN_TTL_SECONDS,
            video: LiveKitServerGrant {
                room,
                room_create: true,
                room_admin: true,
            },
        };
        encode(
            &Header::new(Algorithm::HS256),
            &claims,
            &self.signing_key(),
        )
        .expect("an HS256 token always encodes")
    }

    /// `RoomService/DeleteRoom` (Twirp, JSON): disconnects everyone in the room. A room that is not
    /// there (nobody connected, or it closed already) is as good as deleted.
    pub async fn delete_room(&self, client: &reqwest::Client, room: &str) -> Result<(), String> {
        let response = client
            .post(format!("{}/twirp/livekit.RoomService/DeleteRoom", self.api_base()))
            .bearer_auth(self.server_token(room))
            .json(&serde_json::json!({ "room": room }))
            .send()
            .await
            .map_err(|error| error.to_string())?;
        let status = response.status();
        if status.is_success() || status == reqwest::StatusCode::NOT_FOUND {
            Ok(())
        } else {
            let body = response.text().await.unwrap_or_default();
            Err(format!("{status}: {}", body.chars().take(200).collect::<String>()))
        }
    }
}

impl LiveKitConfig {
    /// `RoomService/UpdateParticipant` (Twirp, JSON): lets a connected device publish its camera
    /// beside its microphone. `false` when it is not in the room; it then joins with a token that
    /// allows it.
    pub async fn allow_camera(
        &self,
        client: &reqwest::Client,
        room: &str,
        identity: &str,
    ) -> Result<bool, String> {
        let response = client
            .post(format!("{}/twirp/livekit.RoomService/UpdateParticipant", self.api_base()))
            .bearer_auth(self.server_token(room))
            .json(&serde_json::json!({
                "room": room,
                "identity": identity,
                // The whole permission is replaced, so it says again what the token allowed.
                "permission": {
                    "canSubscribe": true,
                    "canPublish": true,
                    "canPublishData": true,
                    "canPublishSources": ["MICROPHONE", "CAMERA"],
                },
            }))
            .send()
            .await
            .map_err(|error| error.to_string())?;
        let status = response.status();
        if status.is_success() {
            Ok(true)
        } else if status == reqwest::StatusCode::NOT_FOUND {
            Ok(false)
        } else {
            let body = response.text().await.unwrap_or_default();
            Err(format!("{status}: {}", body.chars().take(200).collect::<String>()))
        }
    }
}

/// The HTTP client for LiveKit's server API.
pub fn livekit_client(timeout: Duration) -> reqwest::Client {
    reqwest::Client::builder()
        .timeout(timeout)
        .connect_timeout(timeout)
        .build()
        .expect("a reqwest client with timeouts always builds")
}

/// Closes a call's LiveKit room once the call ends (docs/protocol.md "Calls"), so neither party,
/// nor a device erased or removed meanwhile, stays connected past the end.
pub struct LiveKitRooms {
    config: std::sync::Arc<LiveKitConfig>,
    client: reqwest::Client,
}

impl LiveKitRooms {
    pub fn new(config: std::sync::Arc<LiveKitConfig>) -> Self {
        Self { config, client: livekit_client(LIVEKIT_SERVER_API_TIMEOUT) }
    }

    /// Deletes the room of an ended call, in the background; a failure is logged, not retried
    /// (the room's tokens expire within a minute and LiveKit closes an empty room by itself).
    pub fn close(&self, call: &Call) {
        if call.state != CallState::Ended || tokio::runtime::Handle::try_current().is_err() {
            return;
        }
        let config = self.config.clone();
        let client = self.client.clone();
        let room = format!("call-{}", call.call_id);
        tokio::spawn(async move {
            if let Err(error) = config.delete_room(&client, &room).await {
                eprintln!("LiveKit DeleteRoom for {room} failed: {error}");
            }
        });
    }
}

#[derive(Serialize)]
struct LiveKitServerClaims<'a> {
    iss: &'a str,
    sub: &'a str,
    nbf: i64,
    exp: i64,
    video: LiveKitServerGrant<'a>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct LiveKitServerGrant<'a> {
    room: &'a str,
    room_create: bool,
    room_admin: bool,
}

#[derive(Serialize)]
struct LiveKitClaims<'a> {
    iss: &'a str,
    sub: &'a str,
    jti: &'a str,
    nbf: i64,
    exp: i64,
    video: LiveKitVideoGrant<'a>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct LiveKitVideoGrant<'a> {
    room: &'a str,
    room_join: bool,
    can_publish: bool,
    can_subscribe: bool,
    can_publish_data: bool,
    can_publish_sources: &'static [&'static str],
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Call {
    pub call_id: String,
    pub media: String,
    pub caller_account_id: String,
    pub caller_device_id: String,
    pub callee_account_id: String,
    pub invite: MessageEnvelope,
    pub created_at_ms: i64,
    pub revision: u64,
    pub state: CallState,
    pub answered_at_ms: Option<i64>,
    pub answered_device_id: Option<String>,
    pub ended_at_ms: Option<i64>,
    pub end_reason: Option<String>,
    pub ended_by_account_id: Option<String>,
    /// What each side's device said it can do (docs/protocol.md "Video"), and whether it may publish
    /// its camera: from the start of a video call, or since it asked in a call that began with voice.
    caller_video: bool,
    callee_video: bool,
    caller_camera: bool,
    callee_camera: bool,
    /// A bot is a party: no video at all.
    voice_only: bool,
    /// When the registry learned of it, among the calls it holds: the order calls started in.
    started: u64,
}

impl Call {
    /// Its two accounts, each once.
    pub fn accounts(&self) -> Vec<&str> {
        let mut accounts = vec![self.caller_account_id.as_str()];
        if self.callee_account_id != self.caller_account_id {
            accounts.push(&self.callee_account_id);
        }
        accounts
    }

    fn has(&self, account_id: &str) -> bool {
        self.caller_account_id == account_id || self.callee_account_id == account_id
    }

    /// The account is a party; with a device, that device is the caller's or the one that
    /// answered.
    fn involves(&self, account_id: &str, device_id: Option<&str>) -> bool {
        match device_id {
            None => self.has(account_id),
            Some(device_id) => {
                (self.caller_account_id == account_id && self.caller_device_id == device_id)
                    || (self.callee_account_id == account_id
                        && self.answered_device_id.as_deref() == Some(device_id))
            }
        }
    }

    /// Whether this party's device may publish its camera.
    pub fn has_camera(&self, account_id: &str) -> bool {
        if account_id == self.caller_account_id { self.caller_camera } else { self.callee_camera }
    }

    pub fn view(&self, viewer_account_id: &str) -> CallView {
        CallView {
            call_id: self.call_id.clone(),
            media: self.media.clone(),
            state: self.state,
            caller_account_id: self.caller_account_id.clone(),
            caller_device_id: self.caller_device_id.clone(),
            callee_account_id: self.callee_account_id.clone(),
            created_at_ms: self.created_at_ms,
            ring_expires_at_ms: (self.state == CallState::Ringing)
                .then_some(self.created_at_ms + RING_TIMEOUT_MS),
            answered_at_ms: self.answered_at_ms,
            answered_device_id: self.answered_device_id.clone(),
            ended_at_ms: self.ended_at_ms,
            end_reason: self.end_reason.clone(),
            ended_by_account_id: self.ended_by_account_id.clone(),
            caller_video: self.caller_video,
            callee_video: self.callee_video,
            revision: self.revision,
            invite: (viewer_account_id == self.callee_account_id
                && self.state != CallState::Ended)
                .then(|| self.invite.clone()),
            key: None,
        }
    }
}

/// What a call starts as.
#[derive(Debug, Clone, Copy)]
pub struct CallTerms<'a> {
    pub media: &'a str,
    /// The calling device can show and send video.
    pub video: bool,
    /// A bot is a party, so there is no video whatever the devices say.
    pub voice_only: bool,
}

/// Every call the broker knows. Each method changes it under one lock, so each change is atomic.
/// Every change, the ones a read makes when it finds a call past its time included, goes to
/// `on_change` (the broker publishes it to the live sockets). Methods hand out copies.
#[derive(Default)]
pub struct CallRegistry {
    inner: Mutex<Calls>,
}

#[derive(Default)]
struct Calls {
    calls: HashMap<String, Call>,
    revision: u64,
    started: u64,
    watchers: HashMap<String, broadcast::Sender<()>>,
    on_change: Option<CallChanged>,
}

/// Told of a call as it changes, under the registry's lock: the call as it is at that moment, and
/// changes in the order they happen.
pub type CallChanged = Box<dyn Fn(&Call) + Send + Sync>;

impl CallRegistry {
    pub fn new(on_change: impl Fn(&Call) + Send + Sync + 'static) -> Self {
        Self {
            inner: Mutex::new(Calls {
                on_change: Some(Box::new(on_change)),
                ..Calls::default()
            }),
        }
    }

    pub fn revision(&self) -> u64 {
        self.lock().revision
    }

    pub fn start(
        &self,
        call_id: &str,
        terms: CallTerms<'_>,
        invite: MessageEnvelope,
        now: i64,
    ) -> Result<Call, BrokerError> {
        validate_call_id(call_id)?;
        let CallTerms { media, video, voice_only } = terms;
        if !MEDIA.contains(&media) {
            return Err(BrokerError::InvalidInput("media must be audio or video".to_string()));
        }
        let camera = media == "video";
        if camera && voice_only {
            return Err(BrokerError::InvalidInput("a call with a bot is audio only".to_string()));
        }
        let mut inner = self.lock();
        if inner.calls.contains_key(call_id) {
            return Err(BrokerError::CallExists);
        }
        if invite.is_self_sync() {
            return Err(BrokerError::InvalidInput(
                "an account cannot call itself".to_string(),
            ));
        }
        // docs/protocol.md "Calls": one ringing call per pair, in either direction, so a caller
        // cannot ring a phone with a stream of VoIP pushes. An answered call does not count.
        inner.sweep(now);
        let (caller, callee) = (&invite.sender_account_id, &invite.recipient_account_id);
        if let Some(ringing) = inner.calls.values().find(|call| {
            call.state == CallState::Ringing
                && ((&call.caller_account_id == caller && &call.callee_account_id == callee)
                    || (&call.caller_account_id == callee && &call.callee_account_id == caller))
        }) {
            return Err(BrokerError::CallAlreadyRinging(ringing.call_id.clone()));
        }
        inner.started += 1;
        let mut call = Call {
            call_id: call_id.to_string(),
            media: media.to_string(),
            caller_account_id: invite.sender_account_id.clone(),
            caller_device_id: invite.sender_device_id.clone(),
            callee_account_id: invite.recipient_account_id.clone(),
            // The unsigned fields a broker attests are never taken from a sender.
            invite: MessageEnvelope {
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
                ..invite
            },
            created_at_ms: now,
            revision: 0,
            state: CallState::Ringing,
            answered_at_ms: None,
            answered_device_id: None,
            ended_at_ms: None,
            end_reason: None,
            ended_by_account_id: None,
            caller_video: (video || camera) && !voice_only,
            callee_video: false,
            caller_camera: camera,
            callee_camera: false,
            voice_only,
            started: inner.started,
        };
        inner.touch(&mut call);
        inner.calls.insert(call.call_id.clone(), call.clone());
        Ok(call)
    }

    pub fn get(&self, call_id: &str, account_id: &str, now: i64) -> Result<Call, BrokerError> {
        let mut inner = self.lock();
        inner.sweep(now);
        inner.get(call_id, account_id).cloned()
    }

    /// The call answered by this device, and whether that changed it (a repeated answer from the
    /// device that answered changes nothing).
    pub fn answer(
        &self,
        call_id: &str,
        account_id: &str,
        device_id: &str,
        video: bool,
        now: i64,
    ) -> Result<(Call, bool), BrokerError> {
        let mut inner = self.lock();
        inner.sweep(now);
        let mut call = inner.get(call_id, account_id)?.clone();
        if account_id != call.callee_account_id {
            return Err(BrokerError::InvalidInput(
                "only the callee answers a call".to_string(),
            ));
        }
        match call.state {
            CallState::Ended => return Err(BrokerError::CallEnded),
            CallState::Active if call.answered_device_id.as_deref() == Some(device_id) => {
                return Ok((call, false));
            }
            CallState::Active => return Err(BrokerError::CallAnswered),
            CallState::Ringing => {}
        }
        call.state = CallState::Active;
        call.answered_at_ms = Some(now);
        call.answered_device_id = Some(device_id.to_string());
        call.callee_video = video && !call.voice_only;
        call.callee_camera = call.callee_video && call.media == "video";
        inner.touch(&mut call);
        inner.calls.insert(call.call_id.clone(), call.clone());
        Ok((call, true))
    }

    /// Lets this party's device publish its camera (docs/protocol.md "Video"), and whether that changed
    /// the call: a voice call becomes a video call with the first camera. Only an active call between
    /// two devices that both said they can do video, and only for the device that talks.
    pub fn allow_camera(
        &self,
        call_id: &str,
        account_id: &str,
        device_id: &str,
        now: i64,
    ) -> Result<(Call, bool), BrokerError> {
        let mut inner = self.lock();
        inner.sweep(now);
        let mut call = inner.get(call_id, account_id)?.clone();
        match call.state {
            CallState::Ended => return Err(BrokerError::CallEnded),
            CallState::Ringing => return Err(BrokerError::CallNotActive),
            CallState::Active if !call.involves(account_id, Some(device_id)) => {
                return Err(BrokerError::CallAnswered);
            }
            CallState::Active => {}
        }
        if !(call.caller_video && call.callee_video) {
            return Err(BrokerError::VideoUnsupported);
        }
        if call.has_camera(account_id) {
            return Ok((call, false));
        }
        if account_id == call.caller_account_id {
            call.caller_camera = true;
        } else {
            call.callee_camera = true;
        }
        call.media = "video".to_string();
        inner.touch(&mut call);
        inner.calls.insert(call.call_id.clone(), call.clone());
        Ok((call, true))
    }

    /// The call ended by this party, and whether that changed it (ending an ended call does not).
    pub fn end(
        &self,
        call_id: &str,
        account_id: &str,
        reason: &str,
        now: i64,
    ) -> Result<(Call, bool), BrokerError> {
        if !PARTY_END_REASONS.contains(&reason) {
            return Err(BrokerError::InvalidInput(
                "reason must be declined, busy, cancelled, hangup or failed".to_string(),
            ));
        }
        let mut inner = self.lock();
        inner.sweep(now);
        let mut call = inner.get(call_id, account_id)?.clone();
        if call.state == CallState::Ended {
            return Ok((call, false));
        }
        let reason = read_reason(&call, account_id, reason);
        inner.finish(&mut call, reason, Some(account_id), now);
        inner.calls.insert(call.call_id.clone(), call.clone());
        Ok((call, true))
    }

    /// The account's calls, oldest first.
    pub fn calls_for(&self, account_id: &str, now: i64) -> Vec<Call> {
        let mut inner = self.lock();
        inner.sweep(now);
        let mut calls: Vec<Call> = inner
            .calls
            .values()
            .filter(|call| call.has(account_id))
            .cloned()
            .collect();
        calls.sort_by_key(|call| (call.created_at_ms, call.started));
        calls
    }

    /// Ends, as `failed` and by nobody, every call still ringing or talking that the account is
    /// in — or, with a device, that this device of the account placed or answered: the device was
    /// erased or removed, or the account frozen or deleted. Returns the calls it ended.
    pub fn end_for(&self, account_id: &str, device_id: Option<&str>, now: i64) -> Vec<Call> {
        let mut inner = self.lock();
        inner.sweep(now);
        let mut calls: Vec<Call> = inner
            .calls
            .values()
            .filter(|call| call.state != CallState::Ended && call.involves(account_id, device_id))
            .cloned()
            .collect();
        calls.sort_by_key(|call| call.started);
        for call in &mut calls {
            inner.finish(call, "failed", None, now);
            inner.calls.insert(call.call_id.clone(), call.clone());
        }
        calls
    }

    /// Ends calls that rang or talked too long and forgets the ones that ended a while ago.
    /// Returns the calls it ended.
    pub fn sweep(&self, now: i64) -> Vec<Call> {
        self.lock().sweep(now)
    }

    /// Receives a signal on every change of a call of this account from now on.
    pub fn watch(&self, account_id: &str) -> broadcast::Receiver<()> {
        let mut inner = self.lock();
        inner
            .watchers
            .retain(|_, sender| sender.receiver_count() > 0);
        inner
            .watchers
            .entry(account_id.to_string())
            .or_insert_with(|| broadcast::channel(16).0)
            .subscribe()
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, Calls> {
        self.inner.lock().expect("call registry lock poisoned")
    }
}

impl Calls {
    fn get(&self, call_id: &str, account_id: &str) -> Result<&Call, BrokerError> {
        self.calls
            .get(call_id)
            .filter(|call| call.has(account_id))
            .ok_or(BrokerError::CallNotFound)
    }

    fn sweep(&mut self, now: i64) -> Vec<Call> {
        let mut call_ids: Vec<(u64, String)> = self
            .calls
            .values()
            .map(|call| (call.started, call.call_id.clone()))
            .collect();
        call_ids.sort();
        let mut ended = Vec::new();
        for (_, call_id) in call_ids {
            let Some(call) = self.calls.get(&call_id) else {
                continue;
            };
            let reason = match call.state {
                CallState::Ringing if now >= call.created_at_ms + RING_TIMEOUT_MS => "missed",
                CallState::Active
                    if call
                        .answered_at_ms
                        .is_some_and(|answered_at| now >= answered_at + ACTIVE_MAX_MS) =>
                {
                    "failed"
                }
                CallState::Ended
                    if call
                        .ended_at_ms
                        .is_some_and(|ended_at| now >= ended_at + ENDED_RETENTION_MS) =>
                {
                    self.calls.remove(&call_id);
                    continue;
                }
                _ => continue,
            };
            let mut call = call.clone();
            self.finish(&mut call, reason, None, now);
            self.calls.insert(call_id, call.clone());
            ended.push(call);
        }
        ended
    }

    fn finish(&mut self, call: &mut Call, reason: &str, by: Option<&str>, now: i64) {
        call.state = CallState::Ended;
        call.ended_at_ms = Some(now);
        call.end_reason = Some(reason.to_string());
        call.ended_by_account_id = by.map(str::to_string);
        self.touch(call);
    }

    fn touch(&mut self, call: &mut Call) {
        self.revision += 1;
        call.revision = self.revision;
        for account_id in call.accounts() {
            if let Some(sender) = self.watchers.get(account_id) {
                let _ = sender.send(());
            }
        }
        if let Some(on_change) = &self.on_change {
            on_change(call);
        }
    }
}

/// A call id is a deletion key (docs/protocol.md "Messages"): 1 to 128 characters of
/// `[A-Za-z0-9._:-]`.
pub fn validate_call_id(call_id: &str) -> Result<(), BrokerError> {
    let valid = (1..=CALL_ID_MAX_LENGTH).contains(&call_id.len())
        && call_id
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'.' | b'_' | b':' | b'-'));
    if valid {
        Ok(())
    } else {
        Err(BrokerError::InvalidInput(
            "call_id must be 1 to 128 characters of [A-Za-z0-9._:-]".to_string(),
        ))
    }
}

/// A fresh call id for a call the broker places for a bot: a random (version 4) UUID.
pub fn new_call_id() -> String {
    let mut bytes = [0_u8; 16];
    SystemRandom::new()
        .fill(&mut bytes)
        .expect("system rng must produce call id bytes");
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    let hex: String = bytes.iter().map(|byte| format!("{byte:02x}")).collect();
    format!(
        "{}-{}-{}-{}-{}",
        &hex[..8],
        &hex[8..12],
        &hex[12..16],
        &hex[16..20],
        &hex[20..]
    )
}

/// The reason as the call's state reads it (docs/protocol.md "Calls").
fn read_reason(call: &Call, account_id: &str, reason: &str) -> &'static str {
    if reason == "failed" {
        return "failed";
    }
    if call.state == CallState::Ringing {
        if account_id == call.caller_account_id {
            return "cancelled";
        }
        return if reason == "busy" { "busy" } else { "declined" };
    }
    "hangup"
}

#[cfg(test)]
mod tests {
    use jsonwebtoken::{DecodingKey, Validation, decode};
    use serde_json::{Value, json};

    use super::*;

    const VOICE: CallTerms<'static> = CallTerms { media: "audio", video: false, voice_only: false };
    const LIVEKIT_URL: &str = "ws://127.0.0.1:7880";

    fn invite(caller: &str, callee: &str, message_id: &str) -> MessageEnvelope {
        MessageEnvelope {
            version: Some(crate::protocol::ENVELOPE_VERSION.to_string()),
            message_id: message_id.to_string(),
            sender_account_id: caller.to_string(),
            sender_device_id: "phone".to_string(),
            recipient_account_id: callee.to_string(),
            sent_at: 1_000,
            nonce: "nonce".to_string(),
            ciphertext: "sealed call invite".to_string(),
            envelope_signature: "signature".to_string(),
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
        }
    }

    #[test]
    fn the_registry_ends_calls_nobody_answers_and_forgets_ended_ones() {
        let registry = CallRegistry::default();
        let call = registry
            .start("ring", VOICE, invite("caller", "callee", "ring"), 1_000)
            .unwrap();
        assert!(registry.sweep(1_000 + RING_TIMEOUT_MS - 1).is_empty());
        let ended = registry.sweep(1_000 + RING_TIMEOUT_MS);
        assert_eq!(ended.len(), 1);
        let ended = &ended[0];
        assert_eq!(ended.call_id, call.call_id);
        assert_eq!(ended.state, CallState::Ended);
        assert_eq!(ended.end_reason.as_deref(), Some("missed"));
        assert_eq!(ended.ended_by_account_id, None);
        assert!(ended.revision > call.revision);
        assert!(matches!(
            registry.answer("ring", "callee", "mac", false, 1_000 + RING_TIMEOUT_MS),
            Err(BrokerError::CallEnded)
        ));
        registry.sweep(1_000 + RING_TIMEOUT_MS + ENDED_RETENTION_MS);
        assert!(
            registry
                .calls_for("caller", 1_000 + RING_TIMEOUT_MS + ENDED_RETENTION_MS)
                .is_empty()
        );

        registry
            .start("talk", VOICE, invite("caller", "callee", "talk"), 0)
            .unwrap();
        registry.answer("talk", "callee", "mac", false, 10).unwrap();
        let ended = registry.sweep(10 + ACTIVE_MAX_MS);
        assert_eq!(ended.len(), 1);
        assert_eq!(ended[0].call_id, "talk");
        assert_eq!(ended[0].end_reason.as_deref(), Some("failed"));
    }

    #[test]
    fn only_the_parties_see_a_call_and_only_the_callee_its_invite() {
        let registry = CallRegistry::default();
        let first = registry
            .start("first", VOICE, invite("caller", "callee", "first"), 5)
            .unwrap();
        // One ringing call per pair: the second one is answered first, then another rings.
        assert!(matches!(
            registry.start("second", VOICE, invite("caller", "callee", "second"), 5),
            Err(BrokerError::CallAlreadyRinging(ref ringing)) if ringing == "first"
        ));
        assert!(matches!(
            registry.start("second", VOICE, invite("callee", "caller", "second"), 5),
            Err(BrokerError::CallAlreadyRinging(_))
        ));
        registry.answer("first", "callee", "mac", false, 5).unwrap();
        registry
            .start("second", VOICE, invite("caller", "callee", "second"), 5)
            .unwrap();
        assert!(matches!(
            registry.start("first", VOICE, invite("caller", "callee", "again"), 6),
            Err(BrokerError::CallExists)
        ));
        assert!(matches!(
            registry.start("video", CallTerms { media: "screen", ..VOICE }, invite("caller", "callee", "video"), 6),
            Err(BrokerError::InvalidInput(_))
        ));
        // Oldest first; calls started in the same millisecond in the order they started.
        let ids = |account_id| {
            registry
                .calls_for(account_id, 6)
                .into_iter()
                .map(|call| call.call_id)
                .collect::<Vec<_>>()
        };
        assert_eq!(ids("caller"), ["first", "second"]);
        assert_eq!(ids("callee"), ["first", "second"]);
        assert!(ids("stranger").is_empty());
        assert!(matches!(
            registry.get("first", "stranger", 6),
            Err(BrokerError::CallNotFound)
        ));
        assert!(first.view("caller").invite.is_none());
        assert_eq!(
            first.view("callee").invite.map(|invite| invite.message_id),
            Some("first".to_string())
        );
        assert_eq!(
            first.view("caller").ring_expires_at_ms,
            Some(5 + RING_TIMEOUT_MS)
        );
    }

    #[test]
    fn end_reasons_are_read_by_the_call_state() {
        let registry = CallRegistry::default();
        let end = |call_id: &str, account_id: &str, reason: &str| {
            registry
                .start(call_id, VOICE, invite("caller", "callee", call_id), 0)
                .unwrap();
            let (call, changed) = registry.end(call_id, account_id, reason, 1).unwrap();
            assert!(changed);
            call.end_reason.unwrap()
        };
        assert_eq!(end("a", "caller", "hangup"), "cancelled");
        assert_eq!(end("b", "callee", "hangup"), "declined");
        assert_eq!(end("c", "callee", "busy"), "busy");
        assert_eq!(end("d", "caller", "failed"), "failed");
        registry
            .start("e", VOICE, invite("caller", "callee", "e"), 0)
            .unwrap();
        registry.answer("e", "callee", "mac", false, 1).unwrap();
        let (call, _) = registry.end("e", "callee", "declined", 2).unwrap();
        assert_eq!(call.end_reason.as_deref(), Some("hangup"));
        assert_eq!(call.ended_by_account_id.as_deref(), Some("callee"));
        let (again, changed) = registry.end("e", "caller", "hangup", 3).unwrap();
        assert!(!changed);
        assert_eq!(again, call);
        assert!(matches!(
            registry.end("e", "caller", "missed", 3),
            Err(BrokerError::InvalidInput(_))
        ));
    }

    #[test]
    fn a_call_the_registry_ends_by_itself_is_published() {
        let changes = std::sync::Arc::new(Mutex::new(Vec::new()));
        let registry = {
            let changes = changes.clone();
            CallRegistry::new(move |call| {
                changes
                    .lock()
                    .unwrap()
                    .push((call.call_id.clone(), call.state, call.revision));
            })
        };
        registry
            .start("lazy", VOICE, invite("caller", "callee", "lazy"), 0)
            .unwrap();
        // A read in the second after the ring window, before the sweeper runs, ends it, and says so.
        let calls = registry.calls_for("callee", RING_TIMEOUT_MS);
        assert_eq!(calls[0].end_reason.as_deref(), Some("missed"));
        assert_eq!(
            *changes.lock().unwrap(),
            [
                ("lazy".to_string(), CallState::Ringing, 1),
                ("lazy".to_string(), CallState::Ended, 2),
            ]
        );
        // Answers and ends go out too; a repeated end changes nothing and says nothing.
        registry
            .start("talk", VOICE, invite("caller", "callee", "talk"), RING_TIMEOUT_MS)
            .unwrap();
        registry
            .answer("talk", "callee", "mac", false, RING_TIMEOUT_MS)
            .unwrap();
        registry
            .end("talk", "caller", "hangup", RING_TIMEOUT_MS)
            .unwrap();
        registry
            .end("talk", "callee", "hangup", RING_TIMEOUT_MS)
            .unwrap();
        let states: Vec<CallState> = changes.lock().unwrap()[2..]
            .iter()
            .map(|(_, state, _)| *state)
            .collect();
        assert_eq!(
            states,
            [CallState::Ringing, CallState::Active, CallState::Ended]
        );
    }

    #[test]
    fn a_call_keeps_no_field_only_the_broker_attests_and_nobody_calls_themselves() {
        let registry = CallRegistry::default();
        let attested = MessageEnvelope {
            push_behavior: Some(crate::protocol::PushBehavior::Notify),
            push_preview: Some("preview".to_string()),
            push_image_url: Some("https://example.com/i.png".to_string()),
            server_sequence: Some(7),
            delegated_by: Some("caller".to_string()),
            accepted_at_ms: Some(1),
            chat_id: Some("we".to_string()),
            client_message_id: Some("client".to_string()),
            target_client_message_id: Some("target".to_string()),
            thread_root_id: Some("root".to_string()),
            file_ids: None,
            supersede: None,
            ..invite("caller", "callee", "attested")
        };
        let call = registry.start("call", VOICE, attested, 0).unwrap();
        assert_eq!(call.invite, invite("caller", "callee", "attested"));
        assert!(matches!(
            registry.start("self", VOICE, invite("caller", "caller", "self"), 0),
            Err(BrokerError::InvalidInput(message)) if message == "an account cannot call itself"
        ));
    }

    #[test]
    fn a_watcher_hears_the_changes_of_its_accounts_calls() {
        let registry = CallRegistry::default();
        let mut callee = registry.watch("callee");
        let mut stranger = registry.watch("stranger");
        registry
            .start("call", VOICE, invite("caller", "callee", "call"), 0)
            .unwrap();
        assert!(callee.try_recv().is_ok());
        assert!(stranger.try_recv().is_err());
        registry.sweep(RING_TIMEOUT_MS);
        assert!(callee.try_recv().is_ok());
        assert_eq!(registry.revision(), 2);
    }

    #[test]
    fn livekit_config_needs_all_three_settings() {
        let some = |value: &str| Some(value.to_string());
        assert!(LiveKitConfig::from_values(some(LIVEKIT_URL), None, None).is_err());
        assert!(
            LiveKitConfig::from_values(some(LIVEKIT_URL), some("devkey"), some(" "))
                .is_err()
        );
        assert!(
            LiveKitConfig::from_values(None, some("  "), None)
                .unwrap()
                .is_none()
        );
        assert!(
            LiveKitConfig::from_values(some(LIVEKIT_URL), some("devkey"), some("secret"))
                .unwrap()
                .is_some()
        );
    }

    #[test]
    fn a_livekit_token_lets_one_device_into_one_room() {
        const SECRET: &str = "a-livekit-secret-of-at-least-32-bytes";
        let config = LiveKitConfig::from_values(
            Some(LIVEKIT_URL.to_string()),
            Some("devkey".to_string()),
            Some(SECRET.to_string()),
        )
        .unwrap()
        .unwrap();
        let join = config.join("call-id", "alice", "alice-phone", false);
        assert_eq!(join.url, LIVEKIT_URL);
        assert_eq!(join.room, "call-call-id");
        assert_eq!(join.identity, "alice:alice-phone");
        let claims = decode::<Value>(
            &join.token,
            &DecodingKey::from_secret(SECRET.as_bytes()).unwrap(),
            &Validation::new(Algorithm::HS256),
        )
        .unwrap()
        .claims;
        assert_eq!(claims["iss"], "devkey");
        assert_eq!(claims["sub"], "alice:alice-phone");
        assert_eq!(claims["jti"], "alice:alice-phone");
        assert_eq!(claims["exp"], join.expires_at);
        assert_eq!(
            claims["exp"].as_i64().unwrap() - claims["nbf"].as_i64().unwrap(),
            LIVEKIT_TOKEN_TTL_SECONDS
        );
        assert_eq!(
            claims["video"],
            json!({
                "room": "call-call-id",
                "roomJoin": true,
                "canPublish": true,
                "canSubscribe": true,
                "canPublishData": true,
                "canPublishSources": ["microphone"],
            })
        );
    }

    #[test]
    fn a_new_call_id_is_a_version_4_uuid() {
        let call_id = new_call_id();
        assert_eq!(call_id.len(), 36);
        assert_eq!(&call_id[14..15], "4");
        assert!(matches!(&call_id[19..20], "8" | "9" | "a" | "b"));
        assert!(validate_call_id(&call_id).is_ok());
        assert_ne!(new_call_id(), call_id);
        for invalid in ["", "not a call id", &"x".repeat(129)] {
            assert!(validate_call_id(invalid).is_err());
        }
        assert!(validate_call_id(&"x".repeat(128)).is_ok());
    }
}
