use std::collections::BTreeMap;

use serde::Deserializer;
use serde::{Deserialize, Serialize};

use crate::crypto::sha256_hex;

pub const PROTOCOL_VERSION: &str = "v1";
/// docs/protocol.md "Envelope v2": the only version the broker accepts. A stored envelope without
/// `version` is a v1 one from before the flag day, handed out as it was.
pub const ENVELOPE_VERSION: &str = "v2";

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AccountRegistration {
    pub display_name: Option<String>,
    pub signing_public_key: String,
    pub encryption_public_key: String,
    pub key_bundle_signature: String,
    /// docs/protocol.md "Key bundle v2": the second, checkable signature over the keys; absent from
    /// an older client's registration.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub key_bundle: Option<KeyBundle>,
    /// An invitation's code (docs/protocol.md "Invites"); outside the key-bundle signature.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub invite_code: Option<String>,
}

/// docs/protocol.md "Key bundle v2": an account's Ed25519 signature over its signing and encryption
/// keys and `issued_at`, with no display name in the canon, so a client can check that the
/// encryption key is the account's. Returned wherever the keys are; `null` until the account sent one.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct KeyBundle {
    pub version: u32,
    pub issued_at: i64,
    pub signature: String,
}

pub const KEY_BUNDLE_V2_VERSION: u32 = 2;

/// `PUT /v1/accounts/me/keys`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct KeyBundleUpdate {
    pub key_bundle: KeyBundle,
}

/// docs/protocol.md "Key rotation and device keys" (schema 32): one record of an account's
/// `key_chain`, signed by the signing key it replaces and by the new one.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct KeyRotation {
    pub generation: u32,
    pub previous_signing_public_key: String,
    pub signing_public_key: String,
    pub encryption_public_key: String,
    pub issued_at: i64,
    pub previous_signature: String,
    pub signature: String,
}

pub fn canonical_key_rotation(account_id: &str, record: &KeyRotation) -> String {
    format!(
        "tao-silence:key-rotation:v1\naccount-id:{account_id}\ngeneration:{}\nprevious-signing-public-key:{}\nsigning-public-key:{}\nencryption-public-key:{}\nissued-at:{}",
        record.generation,
        record.previous_signing_public_key,
        record.signing_public_key,
        record.encryption_public_key,
        record.issued_at
    )
}

/// A device's certificate. Version 1 (`version` absent): the device's own X25519 key, certified by
/// the account's signing key. Version 2 (docs/protocol.md "Device request keys", schema 44): its
/// Ed25519 request key and its X25519 package key, certified by the account's key of
/// `key_generation` and by the request key itself. A v2 certificate the broker gives out carries
/// `public_key` too, the package key, for readers from before.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct DeviceKey {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub version: Option<u32>,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub public_key: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub request_public_key: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub package_public_key: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub key_generation: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub issued_at: Option<i64>,
    pub signature: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub request_signature: Option<String>,
}

/// docs/protocol.md "Device request keys": the version of a device certificate.
pub const DEVICE_KEY_V2_VERSION: u32 = 2;

impl DeviceKey {
    /// A version 1 certificate.
    pub fn v1(public_key: impl Into<String>, signature: impl Into<String>) -> Self {
        Self {
            public_key: public_key.into(),
            signature: signature.into(),
            ..Self::default()
        }
    }

    /// Whether this is a version 2 certificate (any other `version` is not one the broker takes).
    pub fn is_v2(&self) -> bool {
        self.version == Some(DEVICE_KEY_V2_VERSION)
    }
}

pub fn canonical_device_key(account_id: &str, device_id: &str, public_key: &str) -> String {
    format!("tao-silence:device-key:v1\naccount-id:{account_id}\ndevice-id:{device_id}\npublic-key:{public_key}")
}

/// docs/protocol.md "Device request keys": the canon both signatures of a certificate v2 cover.
pub fn canonical_device_key_v2(
    account_id: &str,
    device_id: &str,
    request_public_key: &str,
    package_public_key: &str,
    key_generation: u32,
    issued_at: i64,
) -> String {
    format!(
        "tao-silence:device-key:v2\naccount-id:{account_id}\ndevice-id:{device_id}\nrequest-public-key:{request_public_key}\npackage-public-key:{package_public_key}\nkey-generation:{key_generation}\nissued-at:{issued_at}"
    )
}

/// `PUT /v1/devices/{device_id}/key`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DeviceKeyUpdate {
    pub device_key: DeviceKey,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DeviceKeyResponse {
    pub device_id: String,
    pub device_key: DeviceKey,
}

/// One package of `POST /v1/accounts/me/keys/rotate`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct KeyPackageUpload {
    pub device_id: String,
    pub package: String,
}

/// `POST /v1/accounts/me/keys/rotate`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct KeyRotationRequest {
    pub rotation: KeyRotation,
    pub key_bundle: KeyBundle,
    #[serde(default)]
    pub packages: Vec<KeyPackageUpload>,
    /// The account's other active devices the rotation leaves without a package, named on purpose:
    /// every one of them is either here or in `packages` (docs/protocol.md "Key rotation and device
    /// keys").
    #[serde(default)]
    pub leave_out: Vec<String>,
    /// docs/protocol.md "Device request keys": the rotating device's certificate v2 under the new
    /// keys, stored with the rotation; required when that device is bound.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub device_key: Option<DeviceKey>,
}

/// `GET /v1/devices/{device_id}/key-package`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct KeyPackageResponse {
    pub key_generation: u32,
    pub package: String,
    pub key_chain: Vec<KeyRotation>,
}

pub fn canonical_key_bundle_v2(
    signing_public_key: &str,
    encryption_public_key: &str,
    issued_at: i64,
) -> String {
    format!(
        "tao-silence:key-bundle:v2\nsigning-public-key:{signing_public_key}\nencryption-public-key:{encryption_public_key}\nissued-at:{issued_at}"
    )
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AccountAvatar {
    pub kind: String,
    pub filename: String,
    pub mime_type: String,
    pub data: String,
}

#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
pub struct AccountProfileUpdate {
    #[serde(default)]
    pub display_name: Option<String>,
    #[serde(default)]
    pub avatar: AccountAvatarUpdate,
    #[serde(default)]
    pub kind: Option<String>,
    /// A bot that takes calls says so (docs/protocol.md "Registration"); omitted, it stays as it was.
    #[serde(default)]
    pub accepts_calls: Option<bool>,
    /// The sound a bot's messages knock with (docs/protocol.md "Notification sounds"): omitted (None), it
    /// stays as it was; `null` or `""` (Some(None) / Some(Some(""))) clears it.
    #[serde(default, deserialize_with = "present_or_null")]
    pub notification_sound: Option<Option<String>>,
}

/// A field that may be absent (None), `null` (Some(None)) or a value (Some(Some(value))).
fn present_or_null<'de, D, T>(deserializer: D) -> Result<Option<Option<T>>, D::Error>
where
    D: Deserializer<'de>,
    T: Deserialize<'de>,
{
    Option::<T>::deserialize(deserializer).map(Some)
}

/// The catalog's bot sounds (docs/notification-sounds.json, `"for": "bot"`), in its order; a test checks
/// the two agree.
pub const BOT_NOTIFICATION_SOUNDS: &[&str] = &[
    "rise",
    "ladder",
    "high-ladder",
    "repeat-step",
    "question",
    "swing",
    "long-short",
    "short-long",
    "low-fish",
    "run",
    "down-to-d",
    "fifth-up",
    "woodpecker",
    "grace-up",
    "two-tones",
    "e-g-e",
];

/// The sounds people knock with, by circle: `family` for a member, `friends` for an outer account.
pub const PEOPLE_NOTIFICATION_SOUNDS: &[&str] = &["family", "friends"];

/// The file an Apple app plays for a sound (docs/protocol.md "Notification sounds").
pub fn notification_sound_file(sound: &str) -> String {
    format!("tao-{sound}.caf")
}

#[derive(Debug, Clone, PartialEq, Eq)]
#[derive(Default)]
pub enum AccountAvatarUpdate {
    #[default]
    Unchanged,
    Clear,
    Set(AccountAvatar),
}


impl<'de> Deserialize<'de> for AccountAvatarUpdate {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: Deserializer<'de>,
    {
        let avatar = Option::<AccountAvatar>::deserialize(deserializer)?;
        Ok(match avatar {
            Some(avatar) => Self::Set(avatar),
            None => Self::Clear,
        })
    }
}

#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
pub struct AccountAvatarVideoUpload {
    pub mime_type: String,
    pub data: String,
}

/// A video avatar as account JSON names it; the bytes are only at its own GET route.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AccountAvatarVideo {
    pub mime_type: String,
    pub sha256: String,
    pub size_bytes: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AccountResponse {
    pub account_id: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AccountPublicResponse {
    pub account_id: String,
    pub display_name: Option<String>,
    pub avatar: Option<AccountAvatar>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub avatar_video: Option<AccountAvatarVideo>,
    pub signing_public_key: String,
    pub encryption_public_key: String,
    #[serde(default)]
    pub key_bundle: Option<KeyBundle>,
    /// docs/protocol.md "Key rotation": the account's records, `[]` when it never reissued its keys.
    #[serde(default)]
    pub key_chain: Vec<KeyRotation>,
    pub active_device_ids: Vec<String>,
    pub kind: String,
    /// "server" for one of the broker's server-trusted bots, whose messages the server operator reads; "e2e"
    /// for every other account (docs/protocol.md "Account trust").
    pub trust: String,
    /// The account takes calls: clients show a bot's call button only when it is set. Sent only when true.
    #[serde(default, skip_serializing_if = "is_false")]
    pub accepts_calls: bool,
    /// The server admin switched the account off (docs/protocol.md "Frozen accounts"): nothing reaches
    /// it. Sent only when true.
    #[serde(default, skip_serializing_if = "is_false")]
    pub frozen: bool,
    /// What the account's messages knock with (docs/protocol.md "Notification sounds"): a bot's own sound
    /// (or rise), `family` or `friends` for a person by circle.
    #[serde(default = "family_sound")]
    pub notification_sound: String,
    /// The server's own account (docs/protocol.md "Technical accounts"): clients do not list it as a
    /// contact. Sent only when true.
    #[serde(default, skip_serializing_if = "is_false")]
    pub technical: bool,
}

fn family_sound() -> String {
    "family".to_string()
}

fn is_false(value: &bool) -> bool {
    !*value
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ContactBundleCreateRequest {
    pub title: Option<String>,
    pub account_ids: Vec<String>,
    pub expires_at: Option<i64>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ContactBundleAccount {
    pub account_id: String,
    pub display_name: Option<String>,
    pub avatar: Option<AccountAvatar>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub avatar_video: Option<AccountAvatarVideo>,
    pub signing_public_key: String,
    pub encryption_public_key: String,
    #[serde(default)]
    pub key_bundle: Option<KeyBundle>,
    #[serde(default)]
    pub key_chain: Vec<KeyRotation>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ContactBundleResponse {
    pub code: String,
    pub title: Option<String>,
    pub issuer_account_id: String,
    pub created_at: i64,
    pub expires_at: Option<i64>,
    pub contacts: Vec<ContactBundleAccount>,
    pub short_path: String,
    pub bundle_url: String,
    pub qr_payload: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DeviceRegistration {
    pub device_id: String,
    pub label: String,
    /// docs/protocol.md "Key rotation": the device's own key, certified by the account.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub device_key: Option<DeviceKey>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DeviceResponse {
    pub account_id: String,
    pub device_id: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct PushTokenRegistration {
    pub platform: String,
    pub token: String,
    /// Required for apns; optional for fcm, which has one environment and no bundle.
    #[serde(default)]
    pub environment: Option<String>,
    #[serde(default)]
    pub bundle_id: Option<String>,
    /// docs/protocol.md "Push tags and extra pushes": the device's own opaque name for the account,
    /// sent back in every push. Registering without one clears it.
    #[serde(default)]
    pub push_tag: Option<String>,
    /// The extra pushes the device understands: `call` (an FCM ring), `muted` (a silent wake-up for a
    /// message in a muted chat). An unknown one is ignored.
    #[serde(default)]
    pub accepts: Vec<String>,
}

/// `POST /v1/devices/{device_id}/voip-token`: an iPhone's PushKit token (docs/protocol.md "Calls").
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct VoipTokenRegistration {
    pub token: String,
    pub environment: String,
    pub bundle_id: String,
    /// As for a push token.
    #[serde(default)]
    pub push_tag: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct PushTokenResponse {
    pub account_id: String,
    pub device_id: String,
    pub platform: String,
    pub environment: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SubscriptionRequest {
    pub target_account_id: String,
    /// docs/protocol.md "Contact Bundle Invites": the code of the contact bundle the requester
    /// scanned. A live bundle the target itself issued is a standing invitation, and the
    /// subscription is accepted at once; any other code changes nothing.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bundle_code: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SubscriptionAccept {
    pub requester_account_id: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SubscriptionRevoke {
    pub other_account_id: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SubscriptionResponse {
    pub account_a: String,
    pub account_b: String,
    pub state: SubscriptionState,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct PendingSubscriptionRequest {
    pub requester_account_id: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct PendingSubscriptionsResponse {
    pub requests: Vec<PendingSubscriptionRequest>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct RosterEntryUpsert {
    #[serde(default)]
    pub display_name: Option<String>,
    #[serde(default)]
    pub kind: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct RosterContact {
    pub account_id: String,
    pub display_name: Option<String>,
    pub profile_display_name: Option<String>,
    pub roster_display_name: Option<String>,
    pub avatar: Option<AccountAvatar>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub avatar_video: Option<AccountAvatarVideo>,
    pub signing_public_key: String,
    pub encryption_public_key: String,
    #[serde(default)]
    pub key_bundle: Option<KeyBundle>,
    #[serde(default)]
    pub key_chain: Vec<KeyRotation>,
    pub active_device_ids: Vec<String>,
    pub kind: String,
    /// As in AccountPublicResponse.
    pub trust: String,
    /// As in AccountPublicResponse.
    #[serde(default, skip_serializing_if = "is_false")]
    pub accepts_calls: bool,
    /// As in AccountPublicResponse.
    #[serde(default, skip_serializing_if = "is_false")]
    pub frozen: bool,
    /// As in AccountPublicResponse.
    #[serde(default = "family_sound")]
    pub notification_sound: String,
    /// The server's own account (docs/protocol.md "Technical accounts"): clients do not list it as a
    /// contact. Sent only when true.
    #[serde(default, skip_serializing_if = "is_false")]
    pub technical: bool,
    pub created_at: i64,
    pub updated_at: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct RosterResponse {
    pub contacts: Vec<RosterContact>,
    /// Contacts this account removed on some device. Clients drop them locally and must not upload
    /// them again, or a sibling device would undo a deliberate removal.
    #[serde(default)]
    pub removed: Vec<RosterRemoval>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct RosterRemoval {
    pub account_id: String,
    pub removed_at: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct RosterDeleteResponse {
    pub account_id: String,
    pub removed: bool,
    pub removed_at: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct PresenceResponse {
    pub account_id: String,
    pub online: bool,
    pub online_device_ids: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ServerInfoResponse {
    pub name: String,
    pub version: String,
    pub protocol_version: String,
    pub server_time: i64,
    pub stats: ServerStats,
    /// Optional server feature flags (e.g. "server-trusted-bots"), advertised without bumping the
    /// wire protocol version. Older clients that do not know the field simply ignore it.
    #[serde(default)]
    pub capabilities: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub file_vault: Option<FileVaultInfo>,
    /// TAO_REGISTRATION in effect: `open` or `invite` (docs/protocol.md "Invites").
    pub registration: String,
    /// TAO_INSTALL_URL: where to get the apps; absent when the broker names none.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub install_url: Option<String>,
    /// The broker's public address (docs/protocol.md "The broker's public address"); absent
    /// without a valid TAO_PUBLIC_BASE_URL.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub public_url: Option<String>,
    /// The phones' app lock (docs/protocol.md "App lock interval"): how long after a successful
    /// unlock the app does not ask again. TAO_APP_LOCK_MIN_INTERVAL_SECONDS.
    pub app_lock: AppLockInfo,
    /// The one bot groups may have (docs/protocol.md "Groups"), TAO_GROUP_BOT_ACCOUNT_ID while it
    /// names an end-to-end bot account; absent otherwise.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub group_bot: Option<GroupBotInfo>,
}

/// `group_bot` of `GET /v1/server-info`: for the admin's client to offer when it makes a group.
/// Members learn a group's bot from its signed document, never from here.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct GroupBotInfo {
    pub account_id: String,
    pub display_name: Option<String>,
}

/// `app_lock` of `GET /v1/server-info`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AppLockInfo {
    /// 0 – 86400; 0 asks every time the clients' rule says.
    pub min_interval_seconds: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
pub struct ServerStats {
    pub account_count: usize,
    pub device_count: usize,
    pub active_device_count: usize,
    pub dormant_device_count: usize,
    pub push_token_count: usize,
    pub subscription_count: usize,
    pub requested_subscription_count: usize,
    pub accepted_subscription_count: usize,
    pub revoked_subscription_count: usize,
    pub message_count: usize,
    pub pending_delivery_count: usize,
    pub contact_bundle_count: usize,
    pub online_account_count: usize,
    pub online_device_count: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum SubscriptionState {
    Requested,
    Accepted,
    Revoked,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct MessageEnvelope {
    /// docs/protocol.md "Envelope v2": `"v2"` on every envelope the broker accepts (anything else is
    /// `400 envelope_v2_required`); `None` on a stored v1 envelope from before schema 30. Signed
    /// through the first line of `canonical_message`.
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
    pub push_behavior: Option<PushBehavior>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub push_preview: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub push_image_url: Option<String>,
    /// Broker-attested transport order; excluded from the sender's envelope signature.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub server_sequence: Option<i64>,
    /// Broker-attested delegate account that wrote this self-sync copy; excluded from the
    /// envelope signature and never accepted from a sender.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub delegated_by: Option<String>,
    /// Broker acceptance time in milliseconds, unsigned and never taken from the sender.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub accepted_at_ms: Option<i64>,
    /// Broker-attested chat of this copy: "we" for We, the server's shared chat; absent for a
    /// direct message. Excluded from the signature and never taken from a sender (docs/protocol.md
    /// "We").
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub chat_id: Option<String>,
    /// Unsigned deletion key (schema 22): the `client_message_id` of the message this envelope
    /// carries, so the broker finds every copy of it (docs/protocol.md "Deleting Messages"). Taken
    /// from the sender, stored, and never echoed.
    #[serde(default, skip_serializing)]
    pub client_message_id: Option<String>,
    /// Unsigned deletion key: the `client_message_id` a reaction, edit or stream chunk is for.
    /// Taken from the sender, stored, and never echoed.
    #[serde(default, skip_serializing)]
    pub target_client_message_id: Option<String>,
    /// Unsigned deletion key: the thread a reply belongs to, its payload's `thread_root_id`, so
    /// deleting the root takes the whole thread. Taken from the sender, stored, and never echoed.
    #[serde(default, skip_serializing)]
    pub thread_root_id: Option<String>,
    /// Unsigned hint (schema 27): the encrypted files the payload's attachments point at, so the
    /// broker can tell a file nobody points at any more (docs/protocol.md "Orphan files"). Taken
    /// from the sender, recorded for the ids it holds a file for, and never echoed.
    #[serde(default, skip_serializing)]
    pub file_ids: Option<Vec<String>>,
    /// Unsigned hint (schema 31): this envelope replaces the earlier ones of its kind with the same
    /// sender, recipient, chat and `target_client_message_id` — `"location"` on each update of a live
    /// location (docs/protocol.md "Messages", `supersede`). Taken from the sender, stored, and never
    /// echoed.
    #[serde(default, skip_serializing)]
    pub supersede: Option<String>,
}

/// The one `supersede` value there is (docs/protocol.md "Live locations").
pub const SUPERSEDE_LOCATION: &str = "location";

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum PushBehavior {
    Notify,
    Suppress,
}

impl MessageEnvelope {
    /// A copy the author sent to its own account so its other devices show it.
    pub fn is_self_sync(&self) -> bool {
        self.sender_account_id == self.recipient_account_id
    }

    pub fn should_send_push_notification(&self) -> bool {
        // A self-sync copy is delivered (that is how a sibling device learns about it) but never
        // announced to the person who just wrote it.
        if self.is_self_sync() {
            return false;
        }
        !matches!(self.push_behavior, Some(PushBehavior::Suppress))
    }
}

pub const DELEGATION_SCOPE_SELF_SYNC: &str = "self-sync";

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DelegationGrant {
    pub scope: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct Delegation {
    pub delegate_account_id: String,
    pub scope: String,
    pub created_at: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DelegationsResponse {
    pub delegations: Vec<Delegation>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SendMessageResponse {
    pub message_id: String,
    pub delivered_device_ids: Vec<String>,
    pub server_sequence: i64,
    pub accepted_at_ms: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct InboxMessage {
    pub delivery_id: String,
    pub device_id: String,
    pub envelope: MessageEnvelope,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct InboxResponse {
    pub messages: Vec<InboxMessage>,
    /// The account's current calls, when there are any (docs/protocol.md "Calls").
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub calls: Option<Vec<CallView>>,
    /// The account's read-state revision, once it is above 0 (docs/protocol.md "Read State").
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub read_state_revision: Option<i64>,
    /// How many times the account's groups changed, once above 0 (docs/protocol.md "Groups"): a
    /// client reads `GET /v1/groups` again when it grows.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub groups_revision: Option<i64>,
    /// How many times the account's mutes changed, once above 0 (docs/protocol.md "Muted chats"): a
    /// client reads `GET /v1/mutes` again when it grows.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mutes_revision: Option<i64>,
    /// docs/protocol.md "Key rotation": the account's keys are due to be reissued. Sent only when true.
    #[serde(default, skip_serializing_if = "is_false")]
    pub key_rotation_due: bool,
    /// docs/protocol.md "System messages": the account's newest system message id, once above 0; a
    /// client reads `GET /v1/system-messages` again when it grows.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub system_revision: Option<i64>,
}

/// One muted chat of an account (docs/protocol.md "Muted chats").
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ChatMute {
    /// The other account's id of a direct chat, `we`, or a group's `grp_…`.
    pub chat_id: String,
    /// Unix ms when it ends by itself; absent when `forever`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub until_ms: Option<i64>,
    pub forever: bool,
    /// `account` or `admin`.
    pub set_by: String,
    /// The account's device that set it; absent when the admin did.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub set_by_device_id: Option<String>,
    pub set_at_ms: i64,
}

/// `GET /v1/mutes`: the mutes in force, by chat.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ChatMutesResponse {
    pub revision: i64,
    pub mutes: Vec<ChatMute>,
}

/// `PUT` and `DELETE /v1/chats/{chat_id}/mute`: the chat's mute as it is now, `null` for none.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ChatMuteResponse {
    pub revision: i64,
    pub mute: Option<ChatMute>,
}

/// A mute as the Server Admin app lists it, with the chat's name on the server.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ServerAdminMute {
    #[serde(flatten)]
    pub mute: ChatMute,
    /// The group's title or the other account's own name; `null` for We and a nameless account.
    pub name: Option<String>,
}

/// A group a person is in, as the Server Admin app offers it to be muted.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ServerAdminGroupChat {
    pub chat_id: String,
    pub title: String,
}

/// One system message (docs/protocol.md "System messages"): what the server itself says to an
/// account. Not an envelope: neither sealed nor signed, and it never carries anyone's words.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct SystemMessage {
    pub id: i64,
    pub code: String,
    /// `security` or `info`.
    pub severity: String,
    pub params: serde_json::Value,
    /// English, for a client that does not know `code`.
    pub text: String,
    pub created_at_ms: i64,
}

/// `GET /v1/system-messages`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct SystemMessagesResponse {
    pub messages: Vec<SystemMessage>,
    pub has_more: bool,
    pub read_up_to_id: i64,
}

/// `PUT /v1/system-messages/read`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SystemMessagesReadRequest {
    pub up_to_id: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SystemMessagesReadResponse {
    pub read_up_to_id: i64,
}

/// `POST /v1/server-admin/system-messages`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SystemAnnouncementRequest {
    pub text: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SystemAnnouncementResponse {
    pub sent: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct HistoryResponse {
    pub messages: Vec<MessageEnvelope>,
    pub has_more: bool,
    #[serde(default)]
    pub server_sequences: BTreeMap<String, i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub next_before_sequence: Option<i64>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct HistoryAroundResponse {
    pub target_message_id: String,
    pub messages: Vec<MessageEnvelope>,
    pub has_more_before: bool,
    pub has_more_after: bool,
    #[serde(default)]
    pub server_sequences: BTreeMap<String, i64>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ChatMessageRef {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub client_message_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub transport_message_id: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct PinMessageRequest {
    pub message_ref: ChatMessageRef,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct PinnedMessage {
    pub pin_id: String,
    pub owner_account_id: String,
    pub peer_account_id: String,
    pub message_ref: ChatMessageRef,
    pub pinned_by_device_id: String,
    pub pinned_at: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct PinnedMessagesResponse {
    pub pins: Vec<PinnedMessage>,
}

/// How far the signed account has read one chat (docs/protocol.md "Read State").
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ChatReadState {
    pub peer_account_id: String,
    pub server_sequence: i64,
    pub unread: bool,
    pub updated_at: i64,
    pub updated_by_device_id: String,
    pub revision: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ReadStateResponse {
    pub revision: i64,
    pub chats: Vec<ChatReadState>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ChatBanner {
    pub bot_account_id: String,
    pub viewer_account_id: String,
    pub envelope: MessageEnvelope,
    pub updated_at: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ChatBannerResponse {
    pub banner: Option<ChatBanner>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AdminPushTokenSummary {
    pub platform: String,
    pub environment: String,
    pub bundle_id: String,
    pub updated_at: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AdminDeviceSummary {
    pub device_id: String,
    pub label: String,
    pub active: bool,
    pub created_at: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub push_token: Option<AdminPushTokenSummary>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AdminAccountSummary {
    pub account_id: String,
    pub display_name: Option<String>,
    pub signing_public_key: String,
    pub encryption_public_key: String,
    #[serde(default)]
    pub key_bundle: Option<KeyBundle>,
    #[serde(default)]
    pub key_chain: Vec<KeyRotation>,
    pub devices: Vec<AdminDeviceSummary>,
    pub sent_message_count: usize,
    pub received_message_count: usize,
    pub pending_delivery_count: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AdminAccountsResponse {
    pub accounts: Vec<AdminAccountSummary>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AdminChatSummary {
    pub account_a: String,
    pub account_b: String,
    pub message_count: usize,
    pub pending_delivery_count: usize,
    pub first_sent_at: i64,
    pub last_sent_at: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AdminChatsResponse {
    pub chats: Vec<AdminChatSummary>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AdminDeliverySummary {
    pub delivery_id: String,
    pub device_id: String,
    pub state: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AdminMessageSummary {
    pub envelope: MessageEnvelope,
    pub server_sequence: i64,
    pub deliveries: Vec<AdminDeliverySummary>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AdminMessagesResponse {
    pub messages: Vec<AdminMessageSummary>,
    pub has_more: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub next_before_sequence: Option<i64>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AdminDeleteMessageResponse {
    pub message_id: String,
    pub removed: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AdminDeleteChatMessagesResponse {
    pub account_a: String,
    pub account_b: String,
    pub removed_message_ids: Vec<String>,
}

// ---- Server Admin (docs/protocol.md "Server Admin") ----

/// One configuration variable: the value in effect (`None` when unset or a secret) and whether the
/// environment sets it.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ServerAdminConfigRow {
    pub group: String,
    pub name: String,
    pub value: Option<String>,
    pub is_set: bool,
    pub secret: bool,
    /// What is wrong with the value, when something is (docs/protocol.md "Admin token": one too
    /// short to use). The value itself stays hidden.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub problem: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ServerAdminAccount {
    pub account_id: String,
    pub display_name: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ServerAdminServer {
    pub name: String,
    pub implementation: String,
    pub version: String,
    pub protocol_version: String,
    pub server_time: i64,
    pub capabilities: Vec<String>,
    /// The broker's public address, `null` without one.
    #[serde(default)]
    pub public_url: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ServerAdminDevice {
    pub device_id: String,
    pub label: String,
    pub created_at: i64,
    pub last_seen_at: Option<i64>,
    pub dormant: bool,
    pub online: bool,
    pub push: Option<String>,
    /// The wipe ordered for this device and not yet acknowledged (docs/protocol.md "Remote wipe").
    #[serde(default)]
    pub wipe: Option<DeviceWipeState>,
    /// Whether the admin exempts it from the phones' app lock (docs/protocol.md "App lock interval").
    #[serde(default)]
    pub app_lock_exempt: bool,
    /// The canon of its latest verified request, `None` before its first (docs/protocol.md
    /// "Request canon floor").
    #[serde(default)]
    pub request_canon: Option<String>,
    /// Its verified requests per canon, the latest used first.
    #[serde(default)]
    pub request_canons: Vec<DeviceRequestCanon>,
}

/// One device's requests with one canon (docs/protocol.md "Request canon floor").
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DeviceRequestCanon {
    pub canon: String,
    pub request_count: i64,
    /// Unix ms.
    pub last_at: i64,
}

/// `requests` of the Server Admin snapshot (docs/protocol.md "Request canon floor"): the floor in
/// effect and, per canon, what the broker counted.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
pub struct ServerAdminRequests {
    /// TAO_REQUEST_MIN_VERSION in effect: `v1`, `v2` or `v3`.
    pub min_version: String,
    /// The window of `recent_device_count`, in days.
    pub recent_days: i64,
    pub canons: Vec<RequestCanonTotal>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct RequestCanonTotal {
    pub canon: String,
    pub request_count: i64,
    /// Devices that ever signed with it (removed ones not counted).
    pub device_count: i64,
    /// Devices that signed with it in the last `recent_days`.
    pub recent_device_count: i64,
    /// Unix ms.
    pub first_at: i64,
    pub last_at: i64,
}

/// A wipe still waiting for its device: `state` is `ordered`, `by` `account` or `admin`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DeviceWipeState {
    pub state: String,
    pub ordered_at: i64,
    pub by: String,
    /// The order carries the signature of the account or the admin (docs/protocol.md "Signed orders").
    #[serde(default)]
    pub signed: bool,
}

/// docs/protocol.md "Signed orders": an admin order still waiting for the admin's signature.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct UnsignedWipeOrder {
    pub account_id: String,
    pub display_name: Option<String>,
    pub device_id: String,
    pub label: Option<String>,
    pub ordered_at: i64,
}

/// An admin deletion still waiting for the admin's signature.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct UnsignedDeletion {
    pub account_id: String,
    pub display_name: Option<String>,
    pub deleted_at: i64,
}

/// `GET /v1/server-admin/wipe-orders`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct WipeOrdersResponse {
    pub unsigned: Vec<UnsignedWipeOrder>,
    pub unsigned_deletions: Vec<UnsignedDeletion>,
}

/// `PUT /v1/server-admin/accounts/{account_id}/statement`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AccountDeletionSigned {
    pub account_id: String,
    pub deleted: bool,
    pub signed: bool,
}

/// A wipe the device acknowledged (the device itself is gone).
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct WipedDevice {
    pub device_id: String,
    pub label: Option<String>,
    pub ordered_at: i64,
    pub acknowledged_at: i64,
    pub by: String,
}

/// The answer to an order (docs/protocol.md "Remote wipe").
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DeviceWipeOrder {
    pub account_id: String,
    pub device_id: String,
    pub wipe: DeviceWipeState,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DeviceWipeOrders {
    pub account_id: String,
    pub devices: Vec<DeviceWipeOrder>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DeviceWipeAck {
    pub device_id: String,
    pub wiped: bool,
}

/// The answer of `POST /v1/devices/{device_id}/sign-out` (docs/protocol.md "Signing out").
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DeviceSignedOut {
    pub device_id: String,
    pub signed_out: bool,
}

/// One device of `GET /v1/devices`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AccountDevice {
    pub device_id: String,
    pub label: String,
    pub created_at: i64,
    pub last_seen_at: Option<i64>,
    pub dormant: bool,
    pub online: bool,
    pub push: Option<String>,
    pub this_device: bool,
    pub wipe: Option<DeviceWipeState>,
    /// docs/protocol.md "Key rotation": the device's certified key, `null` before it registered one.
    #[serde(default)]
    pub device_key: Option<DeviceKey>,
    /// docs/protocol.md "App lock interval" (schema 40): the server admin exempts this device from the
    /// phones' app lock.
    #[serde(default)]
    pub app_lock_exempt: bool,
    /// docs/protocol.md "Late devices": the last rotation left a package for this device and it has
    /// not taken those keys yet; the next rotation may give it a package all the same.
    #[serde(default, skip_serializing_if = "is_false")]
    pub key_package_waiting: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AccountDevicesResponse {
    pub devices: Vec<AccountDevice>,
    pub wiped: Vec<WipedDevice>,
    /// The account's own key chain.
    #[serde(default)]
    pub key_chain: Vec<KeyRotation>,
    #[serde(default, skip_serializing_if = "is_false")]
    pub key_rotation_due: bool,
}

/// A person as the Server Admin app lists it: its devices, what the server keeps for it (which
/// deleting it takes with it), and whether it is in We.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ServerAdminPerson {
    pub account_id: String,
    pub display_name: Option<String>,
    pub created_at: i64,
    pub last_seen_at: Option<i64>,
    pub device_count: usize,
    pub devices: Vec<ServerAdminDevice>,
    pub contact_count: usize,
    pub contact_of_count: usize,
    pub message_count: usize,
    pub file_count: usize,
    pub file_bytes: i64,
    /// `member` or `outer` (docs/protocol.md "Account circles").
    pub circle: String,
    pub we_member: bool,
    pub we_added_at: Option<i64>,
    /// Whether the latest list of We the admin's client signed names it (docs/protocol.md "We's
    /// signed member list"): on the admin's list but not on a signed one, it is not in We yet.
    #[serde(default)]
    pub we_signed: bool,
    /// The wipes its devices acknowledged in the last 30 days.
    #[serde(default)]
    pub wiped_devices: Vec<WipedDevice>,
    /// When the admin froze it (docs/protocol.md "Frozen accounts"), `null` while it is not.
    #[serde(default)]
    pub frozen_at: Option<i64>,
    /// docs/protocol.md "Technical accounts".
    #[serde(default)]
    pub technical: bool,
    /// The chats muted for it now (docs/protocol.md "Muted chats"), the latest first.
    #[serde(default)]
    pub mutes: Vec<ServerAdminMute>,
    /// The groups it is in now.
    #[serde(default)]
    pub group_chats: Vec<ServerAdminGroupChat>,
}

/// A bot as the Server Admin app lists it; the same fields as a person, but We.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ServerAdminBot {
    pub account_id: String,
    pub display_name: Option<String>,
    pub created_at: i64,
    pub last_seen_at: Option<i64>,
    pub device_count: usize,
    pub devices: Vec<ServerAdminDevice>,
    pub contact_count: usize,
    pub contact_of_count: usize,
    pub message_count: usize,
    pub file_count: usize,
    pub file_bytes: i64,
    /// `member` or `outer`: a declared kind does not change it.
    pub circle: String,
    pub server_trusted: bool,
    #[serde(default)]
    pub wiped_devices: Vec<WipedDevice>,
    /// As for a person; a server-trusted bot is never frozen.
    #[serde(default)]
    pub frozen_at: Option<i64>,
    /// docs/protocol.md "Technical accounts".
    #[serde(default)]
    pub technical: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ServerAdminWe {
    pub member_count: usize,
}

/// docs/protocol.md "Handing over to a new admin": what an earlier server admin still has to hand
/// over to this one — We's signed list and groups whose latest revision it signed.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct ServerAdminHandOver {
    #[serde(default)]
    pub we: Option<ServerAdminPendingChat>,
    #[serde(default)]
    pub groups: Vec<ServerAdminPendingChat>,
}

/// One chat waiting for its previous admin's hand-over.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ServerAdminPendingChat {
    /// `we`, or the group's id.
    pub chat_id: String,
    pub title: String,
    /// The latest revision, which the previous admin signed.
    pub revision: i64,
    pub admin_account_id: String,
    /// The previous admin's name; `null` when it has none or its account is gone.
    pub admin_display_name: Option<String>,
    /// The previous admin's account was deleted: nobody can hand this over any more.
    pub admin_deleted: bool,
}

/// What the Server Admin Mini App shows, computed on every read.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ServerAdminSnapshot {
    pub kind: String,
    pub admin: Option<ServerAdminAccount>,
    /// The admin's device that read it; `None` with the operator's token.
    pub viewer_device_id: Option<String>,
    pub server: ServerAdminServer,
    pub stats: ServerStats,
    pub config: Vec<ServerAdminConfigRow>,
    pub we: ServerAdminWe,
    /// TAO_REGISTRATION in effect, `open` or `invite`.
    pub registration: String,
    /// Every invitation, newest first.
    pub invites: Vec<Invite>,
    pub people: Vec<ServerAdminPerson>,
    pub bots: Vec<ServerAdminBot>,
    /// The latest orphan-file scan since the broker started (docs/protocol.md "Orphan files").
    #[serde(default)]
    pub files_report: Option<FilesReport>,
    /// How many reports are open, and the newest open ones (docs/protocol.md "Reports").
    #[serde(default)]
    pub reports_open: usize,
    #[serde(default)]
    pub reports: Vec<Report>,
    /// Chats an earlier server admin has not handed over yet.
    #[serde(default)]
    pub hand_over: ServerAdminHandOver,
    /// The request canon floor and the canon counters.
    #[serde(default)]
    pub requests: ServerAdminRequests,
}

/// One file of the orphan report.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct FilesReportFile {
    pub file_id: String,
    pub owner_account_id: String,
    pub recipient_account_id: String,
    pub chat_id: Option<String>,
    pub size_bytes: i64,
    pub created_at: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
pub struct FilesReportList {
    pub count: usize,
    pub bytes: i64,
    pub files: Vec<FilesReportFile>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
pub struct FilesReportCount {
    pub count: usize,
    pub bytes: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
pub struct FilesReportMissing {
    pub count: usize,
    pub files: Vec<FilesReportFile>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
pub struct FilesReportStray {
    pub count: usize,
    pub bytes: i64,
    /// Relative to the file store's root, as `<owner>/<folder>/<file_id>.enc`.
    pub paths: Vec<String>,
}

/// docs/protocol.md "Orphan files": what a scan of the file store and the tables found. Lists hold
/// at most `FILES_REPORT_LIST_MAX` entries; counts and bytes are complete.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
pub struct FilesReport {
    pub scanned_at: i64,
    pub unreferenced: FilesReportList,
    pub untracked: FilesReportCount,
    pub missing_blobs: FilesReportMissing,
    pub stray_blobs: FilesReportStray,
}

pub const FILES_REPORT_LIST_MAX: usize = 500;

/// An account that registered with an invitation.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct InviteUse {
    pub account_id: String,
    pub display_name: Option<String>,
    pub used_at: i64,
}

/// An invitation as the admin sees it (docs/protocol.md "Invites and circles").
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct Invite {
    pub code: String,
    pub label: Option<String>,
    pub circle: String,
    pub created_at: i64,
    pub expires_at: i64,
    pub max_uses: i64,
    pub use_count: i64,
    pub revoked_at: Option<i64>,
    /// `revoked`, `used`, `expired` or `active`.
    pub status: String,
    /// `null` while the broker has no public address.
    pub link: Option<String>,
    pub https_link: Option<String>,
    /// Sealed invite token (`taos1:<base64url>`) carrying encrypted server URL and invite code.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub token: Option<String>,
    /// Schema 47: the admin account that made it, whose contact everyone who registers with it
    /// becomes; `null` for one made before that or with the operator's token and no admin account.
    #[serde(default)]
    pub created_by: Option<String>,
    pub uses: Vec<InviteUse>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct InvitesResponse {
    pub invites: Vec<Invite>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct InviteRevoked {
    pub code: String,
    pub revoked: bool,
}

/// `GET /v1/invites/{code}`: public, so it says only whether the code works now.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct InviteLookup {
    pub valid: bool,
    /// The broker's public address and its host; both absent without one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub server_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub server: Option<String>,
    pub expires_at: Option<i64>,
    /// TAO_INSTALL_URL: where to get the apps; absent when the broker names none.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub install_url: Option<String>,
    /// Sealed invite token (`taos1:<base64url>`) when valid and `public_url` is set.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub token: Option<String>,
    /// TAO_INSTALL_URL_IOS: where iPhones and iPads get the app; absent when the broker names none.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub install_url_ios: Option<String>,
    /// The builds the broker serves for this invitation (TAO_DOWNLOADS_DIR) while it may still be
    /// installed with: valid, or used up but neither expired nor revoked. Absent otherwise.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub downloads: Vec<InviteDownload>,
}

/// One build of `downloads` in `GET /v1/invites/{code}` (docs/protocol.md "Downloads").
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct InviteDownload {
    /// `mac`, `windows` or `android`.
    pub platform: String,
    pub file: String,
    pub version: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub build: Option<String>,
    pub size: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sha256: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub published_at: Option<String>,
    /// The broker's own path that serves the file: `/invite/{code}/download/{platform}`.
    pub url: String,
}

/// `PUT /v1/server-admin/accounts/{account_id}/circle`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AccountCircleUpdate {
    pub circle: String,
}

/// `PUT /v1/server-admin/accounts/{account_id}/technical` (docs/protocol.md "Technical accounts").
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AccountTechnical {
    pub account_id: String,
    pub technical: bool,
    pub technical_at: Option<i64>,
}

/// `PUT /v1/server-admin/accounts/{account_id}/default-contacts` (docs/protocol.md "Default contacts").
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DefaultContactsUpdate {
    pub account_ids: Vec<String>,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum DefaultContactOutcome {
    Added,
    Present,
    Removed,
    Revoked,
    Blocked,
    Frozen,
    Unknown,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DefaultContact {
    pub account_id: String,
    pub outcome: DefaultContactOutcome,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DefaultContactsApplied {
    pub account_id: String,
    pub contacts: Vec<DefaultContact>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AccountCircle {
    pub account_id: String,
    pub circle: String,
    pub set_at: i64,
    /// Whether making the account `outer` took it out of We.
    pub we_removed: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct WeMember {
    pub account_id: String,
    pub display_name: Option<String>,
    pub added_at: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct WeMembersResponse {
    pub members: Vec<WeMember>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct WeMembersUpdate {
    pub account_ids: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct WeMemberRemoved {
    pub account_id: String,
    pub removed: bool,
}

pub const WE_CHAT_ID: &str = "we";
/// One request carries at most this many copies; a bigger We takes several requests.
pub const WE_COPIES_MAX: usize = 1_000;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct WeChatMember {
    pub account_id: String,
    pub display_name: Option<String>,
    pub signing_public_key: String,
    pub encryption_public_key: String,
    pub added_at: i64,
    #[serde(default)]
    pub key_bundle: Option<KeyBundle>,
    #[serde(default)]
    pub key_chain: Vec<KeyRotation>,
    /// A frozen member (docs/protocol.md "Frozen accounts"): no copy for it is stored. Sent only when
    /// true.
    #[serde(default, skip_serializing_if = "is_false")]
    pub frozen: bool,
}

/// `GET /v1/we`: whether the signed account is in We, and who is (only for a member). A member and
/// the server admin also get the latest list the admin signed (docs/protocol.md "We's signed
/// member list") and the admin's keys to check it; the server admin also gets the list Server
/// Admin keeps, which its client signs.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct WeChatResponse {
    pub chat_id: String,
    pub member: bool,
    pub members: Vec<WeChatMember>,
    /// The latest We document (a group document with the id `we`); `null` before the admin signed
    /// one, and for anyone who is neither a member nor the server admin.
    #[serde(default)]
    pub document: Option<GroupDocument>,
    /// The highest `server_sequence` when the broker accepted `document`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub after_sequence: Option<i64>,
    /// The server admin, with the keys that check `document`; `null` without one (or for anyone
    /// who is neither a member nor the server admin).
    #[serde(default)]
    pub admin: Option<GroupAccount>,
    /// Whether the signed account is the server admin, who signs We's members.
    #[serde(default)]
    pub manager: bool,
    /// The server admin's list as Server Admin keeps it (`we_members`), only for the server admin:
    /// what its client signs.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub list: Option<Vec<WeMember>>,
    /// docs/protocol.md "Handing over to a new admin": this account signed the latest list but is
    /// no longer the server admin — its client hands We over to `admin`.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub hand_over: bool,
}

/// `GET /v1/we/revisions`: every We document the account may see, oldest first.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct WeRevisionsResponse {
    pub revisions: Vec<GroupRevisionEntry>,
}

/// `PUT /v1/we/document`: the server admin's next We document.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct WeDocumentPutRequest {
    pub document: GroupDocument,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct WeSendRequest {
    pub copies: Vec<MessageEnvelope>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct WeCopyAccepted {
    pub message_id: String,
    pub recipient_account_id: String,
    pub server_sequence: i64,
    pub accepted_at_ms: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct WeCopyRejected {
    pub message_id: String,
    pub recipient_account_id: String,
    pub error: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct WeSendResponse {
    pub accepted: Vec<WeCopyAccepted>,
    pub rejected: Vec<WeCopyRejected>,
    pub missing_account_ids: Vec<String>,
}

// ---- Groups (docs/protocol.md "Groups", schema 33) ----

/// Every group id starts so: `grp_` and 22 base62 characters. `_` is not base62, so a group id is
/// never an account id, nor `we`.
pub const GROUP_ID_PREFIX: &str = "grp_";
pub const GROUP_ID_RANDOM_LENGTH: usize = 22;
/// A group's title: 1 to 120 characters once trimmed.
pub const GROUP_TITLE_MAX_CHARS: usize = 120;

/// Whether `value` is a group id: `grp_` and 22 base62 characters.
pub fn is_group_id(value: &str) -> bool {
    value.strip_prefix(GROUP_ID_PREFIX).is_some_and(|random| {
        random.len() == GROUP_ID_RANDOM_LENGTH && random.bytes().all(|byte| byte.is_ascii_alphanumeric())
    })
}

/// One revision of a group, signed by its admin's account key. Clients seal copies only to the
/// accounts a checked document lists, so the broker cannot add a reader.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct GroupDocument {
    pub group_id: String,
    pub revision: i64,
    /// SHA-256 (lowercase hex) of the previous revision's canon; empty for revision 1.
    #[serde(default, deserialize_with = "null_as_empty")]
    pub previous: String,
    pub admin_account_id: String,
    pub title: String,
    pub archived: bool,
    /// People, sorted by bytes, without repeats.
    pub members: Vec<String>,
    /// The group's bot, apart from the people; `null` (or empty) for none.
    #[serde(default, deserialize_with = "empty_as_none")]
    pub bot_account_id: Option<String>,
    /// Milliseconds.
    pub issued_at: i64,
    /// base64url Ed25519 over `canonical_group_document`.
    pub signature: String,
}

/// The text a group document's signature covers: lines joined by `\n`, no trailing newline.
pub fn canonical_group_document(document: &GroupDocument) -> String {
    format!(
        "tao-silence:group:v1\ngroup-id:{}\nrevision:{}\nprevious:{}\nadmin-account-id:{}\ntitle:{}\narchived:{}\nmembers:{}\nbot-account-id:{}\nissued-at:{}",
        document.group_id,
        document.revision,
        document.previous,
        document.admin_account_id,
        document.title,
        document.archived,
        document.members.join(","),
        document.bot_account_id.as_deref().unwrap_or(""),
        document.issued_at,
    )
}

/// A member's own statement that it left, against the revision it names.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct GroupLeaveStatement {
    pub group_id: String,
    pub account_id: String,
    pub revision: i64,
    /// Milliseconds.
    pub issued_at: i64,
    /// base64url Ed25519 over `canonical_group_leave` by the leaving account's key.
    pub signature: String,
}

pub fn canonical_group_leave(statement: &GroupLeaveStatement) -> String {
    format!(
        "tao-silence:group-leave:v1\ngroup-id:{}\naccount-id:{}\nrevision:{}\nissued-at:{}",
        statement.group_id, statement.account_id, statement.revision, statement.issued_at,
    )
}

/// `PUT /v1/groups/{group_id}`: a new revision. `readd` names accounts that left against the
/// current revision and come back with this one.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct GroupPutRequest {
    pub document: GroupDocument,
    #[serde(default)]
    pub readd: Vec<String>,
}

/// `POST /v1/groups/{group_id}/leave`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct GroupLeaveRequest {
    pub statement: GroupLeaveStatement,
}

/// An account a group document names (a member, the bot or the admin), with the keys to seal to
/// it and check its signatures. A hint: who is in the group is the document alone.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct GroupAccount {
    pub account_id: String,
    pub display_name: Option<String>,
    pub kind: String,
    pub signing_public_key: String,
    pub encryption_public_key: String,
    #[serde(default)]
    pub key_bundle: Option<KeyBundle>,
    /// docs/protocol.md "Frozen accounts": no copy for it is stored. Sent only when true.
    #[serde(default, skip_serializing_if = "is_false")]
    pub frozen: bool,
}

/// A group as one account sees it: the latest revision it may see and the leaves against it.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct GroupView {
    pub group_id: String,
    /// Whether the account is among the group's members now.
    pub member: bool,
    pub archived: bool,
    pub document: GroupDocument,
    pub leaves: Vec<GroupLeaveStatement>,
    pub members: Vec<GroupAccount>,
    /// The highest `server_sequence` when the broker accepted `document`.
    pub after_sequence: i64,
}

/// `GET /v1/groups`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct GroupsResponse {
    /// The account's groups revision (0 before its first change).
    pub revision: i64,
    /// The server admin (TAO_ADMIN_ACCOUNT_ID), who signs groups; `null` without one.
    pub admin: Option<GroupAccount>,
    /// Whether the account is the server admin, who manages every group.
    pub manager: bool,
    pub groups: Vec<GroupView>,
    /// docs/protocol.md "Handing over to a new admin": the groups this account still manages
    /// although it is no longer the server admin — its client hands them over to `admin`.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub hand_over: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct GroupRevisionEntry {
    #[serde(flatten)]
    pub document: GroupDocument,
    pub after_sequence: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct GroupLeaveEntry {
    #[serde(flatten)]
    pub statement: GroupLeaveStatement,
    pub after_sequence: i64,
}

/// `GET /v1/groups/{group_id}/revisions`: the chain, as far as the account may see it.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct GroupRevisionsResponse {
    pub revisions: Vec<GroupRevisionEntry>,
    pub leaves: Vec<GroupLeaveEntry>,
}

fn null_as_empty<'de, D: Deserializer<'de>>(deserializer: D) -> Result<String, D::Error> {
    Ok(Option::<String>::deserialize(deserializer)?.unwrap_or_default())
}

fn empty_as_none<'de, D: Deserializer<'de>>(deserializer: D) -> Result<Option<String>, D::Error> {
    Ok(Option::<String>::deserialize(deserializer)?.filter(|value| !value.is_empty()))
}

// ---- Deleting messages (docs/protocol.md "Deleting Messages") ----

/// At most this many ids in each list of one deletion.
pub const DELETE_IDS_MAX: usize = 500;

/// `POST /v1/messages/delete` and `POST /v1/bot-api/messages/delete`: the chat, named by
/// `peer_account_id` (a direct chat; one's own id for Saved Messages) or `chat_id: "we"`, and what
/// to delete in it.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
pub struct MessageDeleteRequest {
    #[serde(default)]
    pub peer_account_id: Option<String>,
    #[serde(default)]
    pub chat_id: Option<String>,
    #[serde(default)]
    pub client_message_ids: Vec<String>,
    /// Transport ids of messages that have no `client_message_id`.
    #[serde(default)]
    pub message_ids: Vec<String>,
    /// The encrypted files the deleted messages referenced.
    #[serde(default)]
    pub file_ids: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
pub struct MessageDeleteResponse {
    pub deleted_message_ids: Vec<String>,
    pub deleted_file_ids: Vec<String>,
    /// We messages with a copy from someone else, which the signer may not delete.
    pub refused_client_message_ids: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AccountDeleted {
    pub account_id: String,
    pub deleted: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DeviceRemoved {
    pub account_id: String,
    pub device_id: String,
    pub removed: bool,
}

/// `GET /v1/maps/config`: the MapLibre styles clients draw maps with (docs/protocol.md "Maps").
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct MapConfigResponse {
    pub style_url: String,
    pub dark_style_url: String,
}

// ---- AI gateway (docs/protocol.md "AI Gateway") ----

/// One model of the configured provider's catalog. OpenAI names none, so `name` is then the id.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AiModel {
    pub id: String,
    pub name: String,
    pub context_length: Option<u64>,
}

/// `GET /v1/ai/models`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AiModelsResponse {
    pub models: Vec<AiModel>,
}

/// `POST /v1/ai/complete`. The model is the operator's (TAO_AI_MODEL): a `model` a client still
/// sends is ignored, like any other extra field.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AiCompleteRequest {
    pub prompt: String,
    pub text: String,
}

/// The completion's text and the model the provider says answered.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AiCompleteResponse {
    pub model: String,
    pub text: String,
}

// ---- Calls (docs/protocol.md "Calls") ----

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum CallState {
    Ringing,
    Active,
    Ended,
}

/// A call as one of its two accounts sees it.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct CallView {
    pub call_id: String,
    pub media: String,
    pub state: CallState,
    pub caller_account_id: String,
    pub caller_device_id: String,
    pub callee_account_id: String,
    pub created_at_ms: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ring_expires_at_ms: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub answered_at_ms: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub answered_device_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ended_at_ms: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub end_reason: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ended_by_account_id: Option<String>,
    /// docs/protocol.md "Video": the calling, and once it answered the answering, device can show and
    /// send video. Sent only when true.
    #[serde(default, skip_serializing_if = "is_false")]
    pub caller_video: bool,
    #[serde(default, skip_serializing_if = "is_false")]
    pub callee_video: bool,
    pub revision: u64,
    /// Only the callee's devices see the invite, and only until the call ends.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub invite: Option<MessageEnvelope>,
    /// Bot API only: the key a server-trusted bot's ringing call carries, opened from its invite.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub key: Option<String>,
}

fn default_call_media() -> String {
    "audio".to_string()
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CallStartRequest {
    pub call_id: String,
    #[serde(default = "default_call_media")]
    pub media: String,
    /// The calling device can show and send video (docs/protocol.md "Video"); a client from before
    /// video does not say, and `media: "video"` says it too.
    #[serde(default)]
    pub video: bool,
    pub invite: MessageEnvelope,
}

/// `POST /v1/calls/{call_id}/answer`.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct CallAnswerRequest {
    /// The answering device can show and send video.
    #[serde(default)]
    pub video: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CallEndRequest {
    pub reason: String,
}

/// What a party needs to join the call's LiveKit room.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct LiveKitJoin {
    pub url: String,
    pub room: String,
    pub identity: String,
    pub token: String,
    pub expires_at: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CallJoinResponse {
    pub call: CallView,
    pub livekit: LiveKitJoin,
    /// Bot API only: the call's frame-encryption key.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub key: Option<String>,
    /// `POST /v1/calls/{call_id}/video` only: whether the device's room session may publish the
    /// camera already; `false` means it has to join again with this token.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub camera_granted: Option<bool>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CallResponse {
    pub call: CallView,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CallsResponse {
    pub calls: Vec<CallView>,
    /// Bot API only: the revision to pass as the next `after`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cursor: Option<u64>,
}

/// A live-socket frame for a call change, sent to sockets opened with `?calls=1`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct LiveCallFrame {
    #[serde(rename = "type")]
    pub frame_type: String,
    pub call: CallView,
}

impl LiveCallFrame {
    pub fn new(call: CallView) -> Self {
        Self {
            frame_type: "call".to_string(),
            call,
        }
    }
}

#[derive(Debug, Clone, Deserialize)]
pub struct BotCallStartRequest {
    pub recipient_account_id: String,
    #[serde(default = "default_call_media")]
    pub media: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct LiveTicketResponse {
    pub ticket: String,
    pub account_id: String,
    pub device_id: String,
    pub expires_at: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AckRequest {
    pub message_ids: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AckResponse {
    pub acked_message_ids: Vec<String>,
}

// ---- Bot API (server-trusted bots) ----

#[derive(Debug, Clone, Deserialize)]
pub struct CreateBotRequest {
    #[serde(default)]
    pub display_name: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct CreateBotResponse {
    pub account_id: String,
    pub device_id: String,
    /// Raw bearer token — shown once. Only its sha256 is stored server-side.
    pub token: String,
    pub signing_public_key: String,
    pub encryption_public_key: String,
    pub key_bundle: Option<KeyBundle>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct BotIssueTokenRequest {
    #[serde(default)]
    pub label: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct BotTokenResponse {
    /// Opaque token id (the token's sha256) used to revoke it later.
    pub token_id: String,
    /// Present only when a token is freshly minted; never on listings.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub token: Option<String>,
    pub label: Option<String>,
    pub created_at: i64,
    pub revoked_at: Option<i64>,
}

#[derive(Debug, Clone, Serialize)]
pub struct BotTokensResponse {
    pub tokens: Vec<BotTokenResponse>,
}

#[derive(Debug, Clone, Serialize)]
pub struct BotWhoamiResponse {
    pub account_id: String,
    pub device_id: String,
    pub display_name: Option<String>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct BotSendRequest {
    pub recipient_account_id: String,
    /// Base64url of the raw plaintext payload the server will encrypt for the recipient.
    pub plaintext_b64: String,
    #[serde(default)]
    pub push_behavior: Option<PushBehavior>,
    #[serde(default)]
    pub push_preview: Option<String>,
    #[serde(default)]
    pub push_image_url: Option<String>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct MiniAppIcon {
    pub mime_type: String,
    pub data_b64: String,
}

// Distinguish an omitted field (preserve) from explicit null (clear icon).
fn present<'de, D, T>(deserializer: D) -> Result<Option<Option<T>>, D::Error>
where D: serde::Deserializer<'de>, T: Deserialize<'de> {
    Option::<T>::deserialize(deserializer).map(Some)
}

#[derive(Debug, Clone, Deserialize)]
pub struct MiniAppUpdateRequest {
    #[serde(default, deserialize_with = "present")]
    pub title: Option<Option<String>>,
    #[serde(default, deserialize_with = "present")]
    pub icon: Option<Option<MiniAppIcon>>,
    #[serde(default, deserialize_with = "present")]
    pub html: Option<Option<String>>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct MiniAppPublishRequest {
    pub recipient_account_id: String,
    pub title: String,
    pub html: String,
    #[serde(default)]
    pub pinned: bool,
    #[serde(default)]
    pub icon: Option<MiniAppIcon>,
}

#[derive(Debug, Clone, Serialize)]
pub struct MiniAppSummary {
    pub instance_id: String,
    pub title: String,
    pub bot_account_id: String,
    pub created_at: i64,
    pub pinned_at: Option<i64>,
    pub position: i64,
    pub icon_sha256: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct MiniAppListResponse {
    pub instances: Vec<MiniAppSummary>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct MiniAppOrderRequest {
    pub instance_ids: Vec<String>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct MiniAppPinRequest {
    pub pinned: bool,
}

#[derive(Debug, Clone, Serialize)]
pub struct MiniAppDeleteResponse {
    pub deleted_instance_id: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct MiniAppPublishResponse {
    pub app_id: String,
    pub instance_id: String,
    pub title: String,
    pub url: String,
}

#[derive(Debug, Clone, Deserialize)]
pub struct MiniAppStateUpdateRequest {
    pub expected_version: i64,
    pub state: serde_json::Value,
}

#[derive(Debug, Clone, Serialize)]
pub struct MiniAppStateResponse {
    pub instance_id: String,
    pub state: serde_json::Value,
    pub version: i64,
}

#[derive(Debug, Clone, Serialize)]
pub struct MiniAppLaunchResponse {
    pub instance_id: String,
    pub ticket: String,
    pub expires_at: i64,
    pub url: String,
}

#[derive(Debug, Clone, Deserialize)]
pub struct MiniAppEventSendRequest {
    pub event_id: String,
    pub event: serde_json::Value,
}

#[derive(Debug, Clone, Serialize)]
pub struct MiniAppEvent {
    pub event_id: String,
    pub instance_id: String,
    pub sender_account_id: String,
    pub event: serde_json::Value,
    pub created_at: i64,
}

#[derive(Debug, Clone, Serialize)]
pub struct MiniAppEventsResponse {
    pub events: Vec<MiniAppEvent>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct MiniAppEventAckRequest {
    pub event_ids: Vec<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct MiniAppEventAckResponse {
    pub acked_event_ids: Vec<String>,
}

/// At most this many events in one read of the bot-wide stream, and acknowledgements in one call.
pub const MINI_APP_EVENT_STREAM_MAX: usize = 100;

/// One event of the bot-wide stream, named by its instance and its id.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MiniAppEventKey {
    pub instance_id: String,
    pub event_id: String,
}

#[derive(Debug, Clone, Deserialize)]
pub struct MiniAppEventStreamAckRequest {
    pub acks: Vec<MiniAppEventKey>,
}

#[derive(Debug, Clone, Serialize)]
pub struct MiniAppEventStreamAckResponse {
    pub acked: Vec<MiniAppEventKey>,
}

#[derive(Debug, Clone, Serialize)]
pub struct BotUpdate {
    pub accepted_at_ms: i64,
    pub message_id: String,
    pub sender_account_id: String,
    pub sender_device_id: String,
    pub sender_display_name: Option<String>,
    pub sent_at: i64,
    /// Base64url of the server-decrypted plaintext the bot handles directly.
    pub plaintext_b64: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub push_behavior: Option<PushBehavior>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub push_preview: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub push_image_url: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct BotUpdatesResponse {
    pub updates: Vec<BotUpdate>,
    /// Opaque resume hint (currently the newest message id); durability is via ack, not the cursor.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cursor: Option<String>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct BotBroadcastRequest {
    /// Base64url of the raw plaintext payload, encrypted per subscriber by the server.
    pub plaintext_b64: String,
    #[serde(default)]
    pub push_behavior: Option<PushBehavior>,
    #[serde(default)]
    pub push_preview: Option<String>,
    #[serde(default)]
    pub push_image_url: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct BotBroadcastResponse {
    /// Number of subscribers the post was fanned out to.
    pub recipient_count: usize,
    pub message_ids: Vec<String>,
    /// Subscribers that block the bot, skipped (docs/protocol.md "Blocking").
    #[serde(default)]
    pub blocked: Vec<String>,
    /// Subscribers the server admin froze, skipped (docs/protocol.md "Frozen accounts").
    #[serde(default)]
    pub frozen: Vec<String>,
}

/// `POST /v1/reports` (docs/protocol.md "Reports").
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ReportRequest {
    pub report_id: String,
    pub reported_account_id: String,
    pub reason: String,
    #[serde(default)]
    pub comment: Option<String>,
    #[serde(default)]
    pub mini_app_instance_id: Option<String>,
    #[serde(default)]
    pub messages: Vec<ReportMessageRequest>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ReportMessageRequest {
    pub message_id: String,
    /// base64url of the 32-byte key that opens this one envelope.
    #[serde(default)]
    pub message_key: Option<String>,
    #[serde(default)]
    pub text: Option<String>,
    #[serde(default)]
    pub attachments: Vec<ReportAttachment>,
}

/// What a report keeps of an attachment: never bytes, file ids or keys.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ReportAttachment {
    pub kind: String,
    #[serde(default)]
    pub filename: Option<String>,
    #[serde(default)]
    pub mime_type: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ReportCreated {
    pub report_id: String,
    pub created_at: i64,
    pub messages: Vec<ReportMessageCreated>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ReportMessageCreated {
    pub message_id: String,
    pub verified: bool,
}

/// A report as the server admin reads it.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct Report {
    pub report_id: String,
    pub created_at: i64,
    /// `open` or `resolved`.
    pub status: String,
    pub reason: String,
    pub comment: Option<String>,
    pub reporter: ReportAccount,
    pub reported: ReportedAccount,
    pub mini_app: Option<ReportMiniApp>,
    pub messages: Vec<ReportMessage>,
    pub resolved_at: Option<i64>,
    pub resolution_note: Option<String>,
    /// What resolving it did: `frozen` (the reported account was frozen), or `null`.
    #[serde(default)]
    pub resolution_action: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ReportAccount {
    pub account_id: String,
    pub display_name: Option<String>,
    pub deleted: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ReportedAccount {
    pub account_id: String,
    pub display_name: Option<String>,
    /// `person` or `bot`; `None` once the account is deleted.
    pub kind: Option<String>,
    pub circle: Option<String>,
    pub deleted: bool,
    /// Frozen now (docs/protocol.md "Frozen accounts").
    #[serde(default)]
    pub frozen: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ReportMiniApp {
    pub instance_id: String,
    pub app_id: Option<String>,
    pub title: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ReportMessage {
    pub message_id: String,
    pub sent_at: Option<i64>,
    pub verified: bool,
    pub text: Option<String>,
    pub attachments: Vec<ReportAttachment>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ReportsResponse {
    pub reports: Vec<Report>,
    pub open_count: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
pub struct ReportResolve {
    #[serde(default)]
    pub note: Option<String>,
    /// `frozen`: freeze the reported account and record it (docs/protocol.md "Frozen accounts").
    #[serde(default)]
    pub action: Option<String>,
}

/// An account's freeze (docs/protocol.md "Frozen accounts"): `GET /v1/accounts/me/freeze` and the
/// admin's freeze and unfreeze answer it.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AccountFreeze {
    pub account_id: String,
    pub frozen: bool,
    /// When it was frozen, `null` while it is not.
    pub frozen_at: Option<i64>,
}

/// An account on the signed account's block list (docs/protocol.md "Blocking").
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AccountBlock {
    pub account_id: String,
    pub blocked_at: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct BlocksResponse {
    pub blocks: Vec<AccountBlock>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AccountUnblocked {
    pub account_id: String,
    pub unblocked: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SignedRequest {
    pub account_id: String,
    pub device_id: String,
    pub timestamp: i64,
    pub nonce: String,
    pub signature: String,
    /// docs/protocol.md "Request canon v2": `Some(raw query)` (empty when the URL has none) when the
    /// request names `x-tao-signature-version: v2`, so the query is signed too; `None` for the v1
    /// canon, which signs the path alone. A v3 request has it too.
    pub v2_query: Option<String>,
    /// docs/protocol.md "Request canon v3": the host and the signer, when the request names
    /// `x-tao-signature-version: v3`.
    pub v3: Option<RequestV3>,
}

/// What a v3 request adds to the canon (docs/protocol.md "Request canon v3").
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RequestV3 {
    /// The origin the client signed (`x-tao-host`).
    pub host: String,
    pub signer: RequestSigner,
    /// The request's own `Host`, as it arrived: what a broker without a `public_url` checks the
    /// signed origin against. Never part of the canon.
    pub arrived_host: Option<String>,
}

/// docs/protocol.md "Device request keys": whose key signed a v3 request.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RequestSigner {
    /// The request key of the device the request names.
    Device,
    /// The account's signing key.
    Account,
}

impl RequestSigner {
    pub fn name(self) -> &'static str {
        match self {
            Self::Device => "device",
            Self::Account => "account",
        }
    }

    pub fn parse(value: &str) -> Option<Self> {
        match value {
            "device" => Some(Self::Device),
            "account" => Some(Self::Account),
            _ => None,
        }
    }
}

impl SignedRequest {
    /// Whether the device's request key signed this (a v3 `signer:device` request); every other
    /// request — v1, v2, v3 `signer:account` — is the account's.
    pub fn signed_by_device(&self) -> bool {
        self.v3.as_ref().is_some_and(|v3| v3.signer == RequestSigner::Device)
    }
}

impl SignedRequest {
    /// The canon it was signed with, as the counters keep it (docs/protocol.md "Request canon
    /// floor"): `v3` with a host and a signer, `v2` when it names a query, else `v1`.
    pub fn canon(&self) -> &'static str {
        if self.v3.is_some() {
            "v3"
        } else if self.v2_query.is_some() {
            "v2"
        } else {
            "v1"
        }
    }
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
    canonical_signed_request_hashed(
        &SignedRequest {
            account_id: account_id.to_string(),
            device_id: device_id.to_string(),
            timestamp,
            nonce: nonce.to_string(),
            signature: String::new(),
            v2_query: None,
            v3: None,
        },
        method,
        path,
        &sha256_hex(body),
    )
}

/// docs/protocol.md "Request canon v2": the v1 canon with the raw query string (as it went, without
/// `?`, empty when there is none) on a `query:` line after the path.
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
    canonical_signed_request_hashed(
        &SignedRequest {
            account_id: account_id.to_string(),
            device_id: device_id.to_string(),
            timestamp,
            nonce: nonce.to_string(),
            signature: String::new(),
            v2_query: Some(query.to_string()),
            v3: None,
        },
        method,
        path,
        &sha256_hex(body),
    )
}

/// The canon `signed` was made over: v2 when it names a query, else v1.
pub fn canonical_signed_request(signed: &SignedRequest, method: &str, path: &str, body: &[u8]) -> String {
    canonical_signed_request_hashed(signed, method, path, &sha256_hex(body))
}

/// `canonical_signed_request` for a body already hashed (`body_sha256`, lowercase hex): a body
/// streamed to disk is hashed as it arrives and never held whole (docs/protocol.md "Opaque file
/// transport").
pub fn canonical_signed_request_hashed(
    signed: &SignedRequest,
    method: &str,
    path: &str,
    body_sha256: &str,
) -> String {
    let (account_id, device_id, timestamp, nonce) =
        (&signed.account_id, &signed.device_id, signed.timestamp, &signed.nonce);
    if let Some(v3) = &signed.v3 {
        let query = signed.v2_query.as_deref().unwrap_or("");
        let (host, signer) = (&v3.host, v3.signer.name());
        return format!(
            "tao-silence:request:v3\nhost:{host}\nsigner:{signer}\nmethod:{method}\npath:{path}\nquery:{query}\ntimestamp:{timestamp}\nnonce:{nonce}\nbody-sha256:{body_sha256}\naccount-id:{account_id}\ndevice-id:{device_id}"
        );
    }
    match &signed.v2_query {
        Some(query) => format!(
            "tao-silence:request:v2\nmethod:{method}\npath:{path}\nquery:{query}\ntimestamp:{timestamp}\nnonce:{nonce}\nbody-sha256:{body_sha256}\naccount-id:{account_id}\ndevice-id:{device_id}"
        ),
        None => format!(
            "tao-silence:request:{PROTOCOL_VERSION}\nmethod:{method}\npath:{path}\ntimestamp:{timestamp}\nnonce:{nonce}\nbody-sha256:{body_sha256}\naccount-id:{account_id}\ndevice-id:{device_id}"
        ),
    }
}

/// The canon of `envelope` up to and including its nonce line (docs/protocol.md "Envelope v2"):
/// what a v2 envelope's ciphertext is bound to as AAD. Its first line names the version — `v1` for
/// a stored envelope without one. The broker takes nothing but v2 (`validate_envelope`), so no
/// other version reaches a check.
pub fn envelope_header(envelope: &MessageEnvelope) -> String {
    // v2 signs the chat (`chat-id:`, empty for a direct message); a stored v1 envelope has no
    // such line, its `chat_id` was the broker's.
    let chat_line = match envelope.version {
        Some(_) => format!("chat-id:{}\n", envelope.chat_id.as_deref().unwrap_or("")),
        None => String::new(),
    };
    format!(
        "tao-silence:message:{}\nmessage-id:{}\nsender-account-id:{}\nsender-device-id:{}\nrecipient-account-id:{}\n{chat_line}sent-at:{}\nnonce:{}",
        envelope.version.as_deref().unwrap_or("v1"),
        envelope.message_id,
        envelope.sender_account_id,
        envelope.sender_device_id,
        envelope.recipient_account_id,
        envelope.sent_at,
        envelope.nonce,
    )
}

/// What `envelope_signature` signs (docs/protocol.md "Messages"): `tao-silence:message:v2` for a v2
/// envelope, the v1 canon for a stored one.
pub fn canonical_message(envelope: &MessageEnvelope) -> String {
    format!("{}\nciphertext:{}", envelope_header(envelope), envelope.ciphertext)
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
pub struct FileVaultInfo {
    pub account_id: String,
    pub label: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FileVaultSwitch {
    pub enabled: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FileReaderRequest {
    pub account_id: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FileReadersResponse {
    pub file_id: String,
    pub readers: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FileUploadRequest {
    /// The one account the file is for; absent for a We file.
    #[serde(default)]
    pub recipient_account_id: Option<String>,
    /// "we" for a We file, which every current We member may read, in place of a recipient
    /// (schema 22).
    #[serde(default)]
    pub chat_id: Option<String>,
    pub ciphertext: String,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct FileUploadResponse {
    pub file_id: String,
    pub sha256: String,
    pub size_bytes: usize,
    pub created_at: i64,
}



#[cfg(test)]
mod tests {
    use super::*;

    fn envelope_json(extra: &str) -> String {
        format!(
            r#"{{
                "message_id": "msg-1",
                "sender_account_id": "sender",
                "sender_device_id": "sender-device",
                "recipient_account_id": "recipient",
                "sent_at": 1790000000,
                "nonce": "nonce",
                "ciphertext": "ciphertext",
                "envelope_signature": "signature"{extra}
            }}"#
        )
    }

    #[test]
    fn message_envelope_push_behavior_defaults_to_notify() {
        let envelope: MessageEnvelope =
            serde_json::from_str(&envelope_json("")).expect("decode envelope");

        assert_eq!(envelope.push_behavior, None);
        assert!(envelope.should_send_push_notification());

        let serialized = serde_json::to_value(&envelope).expect("serialize envelope");
        assert!(serialized.get("push_behavior").is_none());
        assert!(serialized.get("push_preview").is_none());
        assert!(serialized.get("server_sequence").is_none());
    }

    #[test]
    fn message_envelope_can_suppress_push_without_changing_canonical_message() {
        let notify: MessageEnvelope =
            serde_json::from_str(&envelope_json(r#", "push_behavior": "notify""#))
                .expect("decode notify envelope");
        let suppress: MessageEnvelope =
            serde_json::from_str(&envelope_json(r#", "push_behavior": "suppress""#))
                .expect("decode suppress envelope");

        assert!(notify.should_send_push_notification());
        assert!(!suppress.should_send_push_notification());
        assert_eq!(canonical_message(&notify), canonical_message(&suppress));
    }

    #[test]
    fn message_envelope_server_sequence_does_not_change_canonical_message() {
        let plain: MessageEnvelope =
            serde_json::from_str(&envelope_json("")).expect("decode plain envelope");
        let sequenced: MessageEnvelope =
            serde_json::from_str(&envelope_json(r#", "server_sequence": 42"#))
                .expect("decode sequenced envelope");

        assert_eq!(sequenced.server_sequence, Some(42));
        assert_eq!(canonical_message(&plain), canonical_message(&sequenced));
    }

    #[test]
    fn message_envelope_delegated_by_is_optional_and_unsigned() {
        let plain: MessageEnvelope =
            serde_json::from_str(&envelope_json("")).expect("decode plain envelope");
        let delegated: MessageEnvelope =
            serde_json::from_str(&envelope_json(r#", "delegated_by": "bot""#))
                .expect("decode delegated envelope");

        assert_eq!(plain.delegated_by, None);
        assert_eq!(delegated.delegated_by.as_deref(), Some("bot"));
        assert_eq!(canonical_message(&plain), canonical_message(&delegated));
        let serialized = serde_json::to_value(&plain).expect("serialize envelope");
        assert!(serialized.get("delegated_by").is_none());
    }

    #[test]
    fn deletion_keys_are_unsigned_and_never_serialized() {
        let plain: MessageEnvelope =
            serde_json::from_str(&envelope_json("")).expect("decode plain envelope");
        let keyed: MessageEnvelope = serde_json::from_str(&envelope_json(
            r#", "client_message_id": "c-1", "target_client_message_id": "t-1",
                "thread_root_id": "r-1""#,
        ))
        .expect("decode keyed envelope");

        assert_eq!(keyed.client_message_id.as_deref(), Some("c-1"));
        assert_eq!(keyed.target_client_message_id.as_deref(), Some("t-1"));
        assert_eq!(keyed.thread_root_id.as_deref(), Some("r-1"));
        assert_eq!(plain.client_message_id, None);
        assert_eq!(canonical_message(&plain), canonical_message(&keyed));
        let serialized = serde_json::to_value(&keyed).expect("serialize envelope");
        assert!(serialized.get("client_message_id").is_none());
        assert!(serialized.get("target_client_message_id").is_none());
        assert!(serialized.get("thread_root_id").is_none());
    }

    #[test]
    fn self_sync_envelope_is_never_pushed() {
        let mut envelope: MessageEnvelope =
            serde_json::from_str(&envelope_json(r#", "push_behavior": "notify""#))
                .expect("decode envelope");
        assert!(envelope.should_send_push_notification());

        envelope.recipient_account_id = envelope.sender_account_id.clone();
        assert!(envelope.is_self_sync());
        assert!(!envelope.should_send_push_notification());
    }

    #[test]
    fn message_envelope_push_preview_does_not_change_canonical_message() {
        let plain: MessageEnvelope =
            serde_json::from_str(&envelope_json("")).expect("decode plain envelope");
        let preview: MessageEnvelope =
            serde_json::from_str(&envelope_json(r#", "push_preview": "hello from tao""#))
                .expect("decode preview envelope");

        assert_eq!(preview.push_preview.as_deref(), Some("hello from tao"));
        assert_eq!(canonical_message(&plain), canonical_message(&preview));

        let serialized = serde_json::to_value(&preview).expect("serialize envelope");
        assert_eq!(
            serialized.get("push_preview").and_then(|v| v.as_str()),
            Some("hello from tao")
        );
    }
}
