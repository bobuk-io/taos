mod app_lock;
mod blocks;
mod default_contacts;
mod deletion;
mod expiry;
mod files;
mod freeze;
mod orders;
mod groups;
mod invites;
mod mutes;
mod read_state;
mod reports;
mod request_keys;
#[cfg(test)]
pub(crate) use request_keys::check_device_key_for_test;
mod rotation;
mod server_admin;
mod sign_out;
mod system_messages;
mod technical;
mod transfers;
mod we;
mod wipes;

pub use files::{Ciphertext, StoredFile, create_private};
pub use invites::{
    CIRCLE_MEMBER, CIRCLE_OUTER, InviteCreate, RegistrationMode, normalize_public_url,
    open_invite_token, parse_circle, seal_invite_token,
};
pub use groups::GroupsChanged;
pub use read_state::ReadReport;
pub use server_admin::{Removal, ServerAdminApplied};
pub use system_messages::{SystemPosted, system_posted};
pub use we::WeDelivery;
pub use transfers::{TransferError, TransferJoin, TransferSeal};
pub use sign_out::says_last_device;
pub use wipes::{WipeBy, WipeSignal};
pub use orders::{DeletionStatementBody, SignedOrderRequest, WipeOrderBody, canonical_account_delete, canonical_device_wipe};

use std::collections::{BTreeMap, HashSet};
use std::path::PathBuf;
use std::sync::{Mutex, MutexGuard};
use std::time::Duration;

use ring::rand::{SecureRandom, SystemRandom};
use rusqlite::{Connection, OptionalExtension, Row, Transaction, named_params, params};
use zeroize::Zeroize;

use super::queries;
use crate::bot_crypto;
use crate::crypto::{
    CryptoError, account_id_from_signing_key, decode_b64, encode_b64, sha256_hex, verify_ed25519,
};
use crate::protocol::{
    BOT_NOTIFICATION_SOUNDS,
    AccountAvatar, AccountAvatarUpdate, AccountAvatarVideo, AccountAvatarVideoUpload,
    AccountProfileUpdate, AccountPublicResponse,
    AccountRegistration, AccountResponse, AckResponse, AdminAccountSummary, AdminAccountsResponse,
    AdminChatSummary, AdminChatsResponse, AdminDeleteChatMessagesResponse,
    AdminDeleteMessageResponse, AdminDeliverySummary, AdminDeviceSummary, AdminMessageSummary,
    AdminMessagesResponse, AdminPushTokenSummary, BotBroadcastRequest, BotSendRequest,
    BotTokenResponse, BotTokensResponse, BotUpdate, BotUpdatesResponse, BotWhoamiResponse,
    ChatBanner, ChatBannerResponse, ChatMessageRef, ContactBundleAccount,
    ContactBundleCreateRequest, ContactBundleResponse, CreateBotResponse,
    DELEGATION_SCOPE_SELF_SYNC, Delegation, DelegationGrant, DelegationsResponse,
    DeviceRegistration, DeviceResponse, HistoryAroundResponse, HistoryResponse, InboxMessage,
    InboxResponse, MINI_APP_EVENT_STREAM_MAX, MessageEnvelope, MiniAppEvent,
    MiniAppEventAckRequest, MiniAppEventAckResponse, MiniAppEventSendRequest,
    MiniAppEventStreamAckRequest, MiniAppEventStreamAckResponse, MiniAppEventsResponse,
    MiniAppPublishRequest, MiniAppPublishResponse,
    MiniAppStateResponse, MiniAppStateUpdateRequest, MiniAppSummary, MiniAppListResponse,
    MiniAppDeleteResponse, MiniAppIcon, MiniAppUpdateRequest, PendingSubscriptionRequest,
    PendingSubscriptionsResponse, PinMessageRequest, PinnedMessage, PinnedMessagesResponse,
    PushBehavior, PushTokenRegistration, PushTokenResponse, RosterContact, RosterDeleteResponse,
    RosterEntryUpsert, RosterRemoval, RosterResponse, SendMessageResponse, ServerStats, SignedRequest,
    SubscriptionAccept, SubscriptionRequest, SubscriptionResponse, SubscriptionRevoke,
    SubscriptionState,
    PROTOCOL_VERSION, VoipTokenRegistration,
    KEY_BUNDLE_V2_VERSION, KeyBundle, KeyBundleUpdate,
    canonical_key_bundle, canonical_key_bundle_v2, canonical_message,
};

const REQUEST_MAX_SKEW_SECONDS: i64 = 300;
/// How long a request's body may take to arrive after its head (docs/protocol.md "Signed
/// Requests"): a 64 MiB upload over a slow link outlasts the skew window, so the window is
/// measured when the head arrived and the body gets this long on top.
pub const REQUEST_MAX_TRANSFER_SECONDS: i64 = 3_600;
const BOT_DEVICE_ID: &str = "server";
const BOT_BROADCAST_MAX_RECIPIENTS: usize = 5_000;
/// No history window unless TAO_HISTORY_LIMIT sets one (schema 27; it was 5000): whoever
/// runs the server decides about quotas (docs/protocol.md "History").
const HISTORY_DEFAULT_LIMIT: usize = 0;
const HISTORY_MAX_PAGE: usize = 500;
const ADMIN_MESSAGES_MAX_PAGE: usize = 1_000;
const PROFILE_DISPLAY_NAME_MAX_LENGTH: usize = 120;
const PROFILE_AVATAR_MAX_BYTES: usize = 4 * 1024 * 1024;
const PROFILE_AVATAR_FILENAME_MAX_LENGTH: usize = 255;
const PROFILE_AVATAR_MIME_TYPE_MAX_LENGTH: usize = 120;
const PROFILE_AVATAR_VIDEO_MAX_BYTES: usize = 4 * 1024 * 1024;
const ROSTER_DISPLAY_NAME_MAX_LENGTH: usize = 120;
const MESSAGE_ID_MAX_LENGTH: usize = 200;
/// docs/protocol.md "Registration": a new device's id (bytes) and label (characters) at most.
const DEVICE_ID_MAX_LENGTH: usize = 128;
const DEVICE_LABEL_MAX_CHARS: usize = 128;
/// No account needs more active devices than this; a runaway client or script stops here.
const DEVICES_PER_ACCOUNT_MAX: i64 = 100;
const MESSAGE_REF_ID_MAX_LENGTH: usize = 200;
const PUSH_IMAGE_URL_MAX_LENGTH: usize = 2_048;

/// Whether `value` may be a `push_image_url` (docs/protocol.md "Messages"): an `https://` URL
/// with a host, nothing else. The iOS notification extension fetches it off the device without
/// asking anyone, so the broker lets through only what it would fetch itself — never `http://`,
/// `file:` or a custom scheme, and never a URL with credentials in it.
fn is_push_image_url(value: &str) -> bool {
    let Some(rest) = value
        .get(..8)
        .filter(|prefix| prefix.eq_ignore_ascii_case("https://"))
        .and_then(|_| value.get(8..))
    else {
        return false;
    };
    let authority = rest.split(['/', '?', '#']).next().unwrap_or_default();
    !authority.is_empty()
        && !authority.contains('@')
        && !value.chars().any(|c| c.is_whitespace() || c.is_control())
}

/// Who signs a request, as the checks before its signature found them.
struct PrecheckedRequest {
    account: Account,
    /// The device was ordered to wipe itself: by whom, and the signed order, if any.
    wiped_by: Option<(String, Option<serde_json::Value>)>,
    /// The device's own request key (docs/protocol.md "Device request keys"); of a device that
    /// signed out, the one it had.
    binding: Option<request_keys::DeviceBinding>,
    /// The device signed itself out (docs/protocol.md "Signing out").
    signed_out: bool,
}

#[derive(Debug)]
pub enum BrokerError {
    Crypto(CryptoError),
    InvalidInput(String),
    AccountExists,
    AccountNotFound,
    /// The signer's own account was deleted (docs/protocol.md "Deleting an account"); the signed
    /// statement with its signer, once there is one (docs/protocol.md "Signed orders").
    AccountDeleted(Option<Box<serde_json::Value>>),
    DeviceExists,
    DeviceNotFound,
    ContactBundleNotFound,
    MessageNotFound,
    FileNotFound,
    FileTooLarge,
    FileQuotaExceeded,
    /// An orphan-file scan already runs (docs/protocol.md "Orphan files").
    FilesScanRunning,
    /// The recipient blocks the sender (docs/protocol.md "Blocking"): final, never retried.
    Blocked,
    /// The signing device was ordered to wipe itself (docs/protocol.md "Remote wipe"); who ordered
    /// it, `account` or `admin`, and the signed order with its signer, once there is one
    /// (docs/protocol.md "Signed orders").
    DeviceWiped(String, Option<Box<serde_json::Value>>),
    /// The signing device signed itself out (docs/protocol.md "Signing out"): its id stays refused.
    DeviceSignedOut,
    /// A sign-out of the account's only active device that does not say it knows (docs/protocol.md
    /// "Signing out").
    LastDevice,
    /// The server admin froze this account (docs/protocol.md "Frozen accounts"): the signer's own, or
    /// the one a request reaches. Final, never retried.
    AccountFrozen(String),
    /// docs/protocol.md "Reports".
    ReportConflict,
    ReportKeyInvalid,
    TooManyReports,
    /// docs/protocol.md "Envelope v2": an envelope without `"version": "v2"`.
    EnvelopeV2Required,
    /// docs/protocol.md "Envelope v2": the chat a v2 envelope signs is not its route's.
    ChatIdMismatch,
    ReportNotFound,
    MessageConflict,
    MiniAppNotFound,
    MiniAppStateConflict,
    MiniAppEventConflict,
    SubscriptionNotFound,
    SubscriptionRequired,
    DelegationRequired,
    /// Only a member writes to We (docs/protocol.md "We").
    WeMembershipRequired,
    /// docs/protocol.md "Groups": no such group, or the account never was in it.
    GroupNotFound,
    /// docs/protocol.md "Groups": the group exists already or changed under the request; the text
    /// says which.
    GroupConflict(String),
    /// A key bundle older than the one stored (docs/protocol.md "Key bundle v2").
    KeyBundleStale,
    /// TAO_REGISTRATION is `invite` and the registration has no invitation (docs/protocol.md
    /// "Invites").
    InviteRequired,
    /// The invitation is unknown, expired, revoked or used up.
    InviteInvalid,
    /// The admin named an invitation that does not exist.
    InviteNotFound,
    /// Refused for what the account is, e.g. an `outer` account and the file vault.
    Forbidden(String),
    InvalidSubscriptionTransition,
    ReplayDetected,
    /// docs/protocol.md "The device's clock": the request's timestamp is outside the skew window;
    /// the broker's time, Unix seconds.
    ClockSkew(i64),
    SignatureRequired,
    /// Calls (docs/protocol.md "Calls") without a LiveKit server to carry them.
    CallsNotConfigured,
    CallNotFound,
    CallExists,
    /// Another device answered the call, or it no longer rings.
    CallAnswered,
    /// A call between the same two accounts rings already: its call id (docs/protocol.md "Calls").
    CallAlreadyRinging(String),
    CallEnded,
    /// docs/protocol.md "Video": the call still rings, so nobody's camera can start.
    CallNotActive,
    /// docs/protocol.md "Video": one of the two devices cannot do video, or a bot is a party.
    VideoUnsupported,
    /// docs/protocol.md "Key rotation": the request was signed with a key the account retired; the
    /// account's current generation and its key chain (docs/protocol.md "Signed orders").
    KeyRotated(u32, Box<serde_json::Value>),
    /// Another device reissued the keys first (the generation or the key replaced is not current).
    KeyRotationStale,
    /// The new signing key is already some account's.
    KeyInUse,
    /// The account's keys are due to be reissued: no new device joins it until they are.
    KeyRotationDue,
    /// The last rotation left no package for this device.
    KeyPackageNotFound,
    /// A rotation neither gave a package to nor left out these active devices of the account.
    KeyRotationDevicesUnlisted(Vec<String>),
    /// docs/protocol.md "Device request keys": a `signer:device` request for a device that has no
    /// request key at the broker.
    DeviceKeyUnknown,
    /// docs/protocol.md "Account transfer v2": what a rendezvous route refuses.
    Transfer(TransferError),
    /// The account's key signed for a device that is bound: only its request key signs for it.
    DeviceKeyRequired,
    /// Another request key is bound to this device id already.
    DeviceKeyBound,
    /// docs/protocol.md "Request canon v3": the request was signed for another origin; the broker's
    /// `public_url`, when it has one.
    WrongHost(Option<String>),
    Storage(String),
}

impl From<CryptoError> for BrokerError {
    fn from(value: CryptoError) -> Self {
        Self::Crypto(value)
    }
}

impl From<bot_crypto::BotCryptoError> for BrokerError {
    fn from(value: bot_crypto::BotCryptoError) -> Self {
        use bot_crypto::BotCryptoError::*;
        match value {
            InvalidBase64 => Self::Crypto(CryptoError::InvalidBase64),
            Decryption => Self::Crypto(CryptoError::InvalidSignature),
            MissingMasterKey => Self::Storage("TAO_BOT_MASTER_KEY is not configured".to_string()),
            InvalidKeyLength | Encryption | Signing | Json => {
                Self::Storage("bot crypto failure".to_string())
            }
        }
    }
}

#[derive(Debug, Clone)]
struct Account {
    account_id: String,
    display_name: Option<String>,
    avatar: Option<AccountAvatar>,
    avatar_video: Option<AccountAvatarVideo>,
    signing_public_key: String,
    encryption_public_key: String,
    key_bundle: Option<KeyBundle>,
    declared_kind: Option<String>,
    kind: String,
    trust: String,
    accepts_calls: bool,
    /// docs/protocol.md "Frozen accounts": set while the admin has switched the account off.
    frozen_at: Option<i64>,
    /// docs/protocol.md "Notification sounds": what a bot chose (None: nothing), and what the account's
    /// messages knock with.
    chosen_notification_sound: Option<String>,
    notification_sound: String,
    /// docs/protocol.md "Technical accounts": the admin marked it as the server's own.
    technical: bool,
}

/// A video avatar as GET /v1/accounts/{account_id}/avatar-video serves it.
#[derive(Debug, Clone)]
pub struct AvatarVideoFile {
    pub mime_type: String,
    pub data: Vec<u8>,
    pub sha256: String,
}

#[derive(Debug, Clone)]
pub struct DevicePushToken {
    pub account_id: String,
    pub device_id: String,
    pub platform: String,
    pub environment: String,
    pub token: String,
    pub bundle_id: String,
    pub updated_at: i64,
    /// docs/protocol.md "Push tags and extra pushes": the device's own name for this account.
    pub push_tag: Option<String>,
    /// The extra pushes the device understands, separated by spaces.
    pub accepts: String,
}

impl DevicePushToken {
    /// Whether the device said it understands this extra push (`call`, `muted`).
    pub fn accepts(&self, push: &str) -> bool {
        self.accepts.split(' ').any(|accepted| accepted == push)
    }
}

/// An iPhone's PushKit token, for ringing it (docs/protocol.md "Calls").
#[derive(Debug, Clone)]
pub struct DeviceVoipToken {
    pub account_id: String,
    pub device_id: String,
    pub environment: String,
    pub token: String,
    pub bundle_id: String,
    pub updated_at: i64,
    pub push_tag: Option<String>,
}

#[derive(Debug, Clone)]
struct StoredMessage {
    envelope: MessageEnvelope,
    server_sequence: i64,
    accepted_at_ms: i64,
}

#[derive(Debug, Clone)]
struct BotRecord {
    bot_device_id: String,
    ed_seed_ciphertext: String,
    ed_seed_nonce: String,
    x_secret_ciphertext: String,
    x_secret_nonce: String,
}

#[derive(Debug)]
pub struct Broker {
    db: Mutex<Connection>,
    history_limit: usize,
    file_root: PathBuf,
    file_max_bytes: usize,
    file_owner_quota_bytes: u64,
    file_vault_account_id: Option<String>,
    file_vault_label: String,
    /// TAO_ADMIN_ACCOUNT_ID: the server's one admin, while it names a person account.
    admin_account_id: Option<String>,
    /// TAO_REGISTRATION (docs/protocol.md "Invites").
    registration_mode: RegistrationMode,
    /// TAO_PUBLIC_BASE_URL normalized, the broker's `public_url`: what invitation links and push
    /// avatars point at; `None` without a valid one (docs/protocol.md "The broker's public address").
    public_base_url: Option<String>,
    /// TAO_REQUEST_HOST_ALIASES normalized: the origins a v3 request may be signed for besides
    /// `public_url` (docs/protocol.md "Request canon v3").
    request_host_aliases: Vec<String>,
    /// TAO_INSTALL_URL: where people get the apps (docs/protocol.md "Invites").
    install_url: Option<String>,
    /// TAO_INSTALL_URL_IOS: where iPhones and iPads get the app (docs/protocol.md "Downloads").
    install_url_ios: Option<String>,
    /// TAO_DOWNLOADS_DIR: the builds an invitation's page offers (docs/protocol.md "Downloads").
    downloads_dir: Option<PathBuf>,
    /// TAO_SUPPORT_EMAIL: contact email rendered on `/privacy`, `/terms`, and `/support`.
    support_email: Option<String>,
    /// Where the database lives; `None` for an in-memory broker.
    database_path: Option<PathBuf>,
    /// The latest orphan-file scan since the broker started, and whether one runs now
    /// (docs/protocol.md "Orphan files").
    files_report: Mutex<Option<crate::protocol::FilesReport>>,
    files_scan_running: std::sync::atomic::AtomicBool,
    /// TAO_GROUP_BOT_ACCOUNT_ID: the one bot a group may have (docs/protocol.md "Groups").
    group_bot_account_id: Option<String>,
    /// Test-only: holds a send where it checks its copies' signatures with the database unlocked.
    #[cfg(test)]
    pub(crate) copy_check_gate: CopyCheckGate,
}

/// Test-only: stops the next send that reaches its copies' signature checks (`verify_copies_unlocked`)
/// until the test lets it go, so a test can show what the broker does meanwhile.
#[cfg(test)]
#[derive(Default)]
pub(crate) struct CopyCheckGate {
    armed: Mutex<Option<(std::sync::mpsc::Sender<()>, std::sync::mpsc::Receiver<()>)>>,
}

#[cfg(test)]
impl std::fmt::Debug for CopyCheckGate {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str("CopyCheckGate")
    }
}

#[cfg(test)]
impl CopyCheckGate {
    /// Arms the gate for the next send: it says so on the first receiver once it reaches the
    /// checks, then waits for a word on the sender.
    pub(crate) fn arm(&self) -> (std::sync::mpsc::Receiver<()>, std::sync::mpsc::Sender<()>) {
        let (entered, reached) = std::sync::mpsc::channel();
        let (release, go) = std::sync::mpsc::channel();
        *self.armed.lock().unwrap() = Some((entered, go));
        (reached, release)
    }

    pub(crate) fn pass(&self) {
        let armed = self.armed.lock().unwrap().take();
        if let Some((entered, go)) = armed {
            let _ = entered.send(());
            let _ = go.recv();
        }
    }
}

impl Broker {
    pub fn new() -> Self {
        let connection = Connection::open_in_memory().expect("in-memory SQLite must open");
        configure_connection(&connection, false).expect("in-memory SQLite must migrate");
        Self {
            db: Mutex::new(connection),
            history_limit: HISTORY_DEFAULT_LIMIT,
            file_vault_account_id: files::vault_id_from_env(),
            file_vault_label: files::vault_label_from_env(),
            file_root: files::file_root(None),
            file_max_bytes: files::max_bytes_from_env(),
            file_owner_quota_bytes: files::quota_from_env(),
            admin_account_id: server_admin::admin_account_id_from_env(),
            #[cfg(test)]
            registration_mode: RegistrationMode::Open,
            #[cfg(not(test))]
            registration_mode: invites::registration_mode_from_env(),
            public_base_url: invites::public_base_url_from_env(),
            request_host_aliases: request_keys::request_host_aliases_from_env(),
            install_url: invites::install_url_from_env(),
            install_url_ios: invites::install_url_ios_from_env(),
            downloads_dir: crate::downloads::downloads_dir_from_env(),
            support_email: invites::support_email_from_env(),
            database_path: None,
            files_report: Mutex::new(None),
            files_scan_running: Default::default(),
            group_bot_account_id: groups::group_bot_account_id_from_env(),
            #[cfg(test)]
            copy_check_gate: Default::default(),
        }
    }

    pub fn new_persistent(path: impl Into<PathBuf>) -> Result<Self, BrokerError> {
        let path = path.into();
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent)
                .map_err(|error| BrokerError::Storage(error.to_string()))?;
        }
        let connection = Connection::open(&path).map_err(storage_error)?;
        configure_connection(&connection, true)?;
        let file_root = files::file_root(Some(&path));
        files::clear_staging(&file_root);
        Ok(Self {
            db: Mutex::new(connection),
            history_limit: history_limit_from_env(),
            file_vault_account_id: files::vault_id_from_env(),
            file_vault_label: files::vault_label_from_env(),
            file_root,
            file_max_bytes: files::max_bytes_from_env(),
            file_owner_quota_bytes: files::quota_from_env(),
            admin_account_id: server_admin::admin_account_id_from_env(),
            #[cfg(test)]
            registration_mode: RegistrationMode::Open,
            #[cfg(not(test))]
            registration_mode: invites::registration_mode_from_env(),
            public_base_url: invites::public_base_url_from_env(),
            request_host_aliases: request_keys::request_host_aliases_from_env(),
            install_url: invites::install_url_from_env(),
            install_url_ios: invites::install_url_ios_from_env(),
            downloads_dir: crate::downloads::downloads_dir_from_env(),
            support_email: invites::support_email_from_env(),
            database_path: Some(path),
            files_report: Mutex::new(None),
            files_scan_running: Default::default(),
            group_bot_account_id: groups::group_bot_account_id_from_env(),
            #[cfg(test)]
            copy_check_gate: Default::default(),
        })
    }

    /// Register an account as anyone may: in `invite` mode only with a valid `invite_code`.
    pub fn register_account(
        &self,
        registration: AccountRegistration,
    ) -> Result<AccountResponse, BrokerError> {
        self.register_account_as(registration, false)
    }

    /// Register an account; `operator` (the request carried the operator's token) waives the
    /// invitation. The order is the protocol's (docs/protocol.md "Invites"): the signature, then a
    /// deleted account (410) and an existing one (409) whatever the mode — clients send this again
    /// on every sync — and only then the invitation rules.
    pub fn register_account_as(
        &self,
        registration: AccountRegistration,
        operator: bool,
    ) -> Result<AccountResponse, BrokerError> {
        let account_id = verified_registration(&registration)?;
        let display_name = normalize_display_name(registration.display_name)?;
        let invite_code = registration
            .invite_code
            .as_deref()
            .map(str::trim)
            .filter(|code| !code.is_empty());
        let now = crate::clock::unix_millis();
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        registration_conflict_on(&transaction, &account_id)?;
        // docs/protocol.md "Key rotation", Registration: a key some account reissued to is that account's.
        if rotation::signing_key_in_a_chain_on(&transaction, &registration.signing_public_key)? {
            return Err(BrokerError::AccountExists);
        }
        if invite_code.is_none() && !operator && self.registration_mode == RegistrationMode::Invite
        {
            return Err(BrokerError::InviteRequired);
        }
        transaction
            .execute(
                queries::REGISTER_ACCOUNT,
                params![
                    account_id,
                    display_name,
                    registration.signing_public_key,
                    registration.encryption_public_key,
                    now,
                ],
            )
            .map_err(storage_error)?;
        if let Some(bundle) = &registration.key_bundle {
            store_key_bundle_on(&transaction, &account_id, bundle)?;
        }
        if let Some(code) = invite_code {
            invites::consume_invite_on(&transaction, code, &account_id, now)?;
            // docs/protocol.md "Invites": the invitation's creator and the new account are each
            // other's contacts from the start. The creator's devices learn of it as of any accepted
            // subscription; when the creator is the admin, the message below wakes them.
            let creator = invites::connect_with_creator_on(&transaction, code, &account_id, now)?;
            // docs/protocol.md "System messages": the admin hears who came in by invitation, and
            // whether the newcomer is now the admin's contact (a client may pull its roster then).
            if self.admin_account_id.as_deref() != Some(account_id.as_str()) {
                let contact_added = creator.is_some() && creator == self.admin_account_id;
                let mut params =
                    serde_json::json!({ "account_id": account_id, "display_name": display_name });
                if contact_added {
                    params["contact_added"] = serde_json::Value::Bool(true);
                }
                self.post_to_admin_on(
                    &transaction,
                    "account.joined",
                    system_messages::Severity::Info,
                    params,
                    None,
                )?;
            }
        }
        transaction.commit().map_err(storage_error)?;
        Ok(AccountResponse { account_id })
    }

    /// docs/protocol.md "Key bundle v2": the account's checkable signature over its own keys, sent
    /// once by a client whose account was registered without one. The keys cannot change here; a
    /// bundle that does not verify is refused like a bad registration, one older than the stored
    /// bundle with 409.
    pub fn update_account_keys(
        &self,
        account_id: &str,
        update: KeyBundleUpdate,
    ) -> Result<AccountPublicResponse, BrokerError> {
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        let current = account_on(&transaction, account_id)?;
        verify_key_bundle_v2(
            &current.signing_public_key,
            &current.encryption_public_key,
            &update.key_bundle,
        )?;
        if current
            .key_bundle
            .as_ref()
            .is_some_and(|stored| stored.issued_at > update.key_bundle.issued_at)
        {
            return Err(BrokerError::KeyBundleStale);
        }
        store_key_bundle_on(&transaction, account_id, &update.key_bundle)?;
        let account = account_public_on(&transaction, account_id)?;
        transaction.commit().map_err(storage_error)?;
        Ok(account)
    }

    /// What `POST /v1/accounts` answers before any invitation rule: a bad body or signature, a
    /// deleted account (410) or an existing one (409). `Ok` means the keys are free to register.
    pub fn registration_conflict(
        &self,
        registration: &AccountRegistration,
    ) -> Result<(), BrokerError> {
        let account_id = verified_registration(registration)?;
        normalize_display_name(registration.display_name.clone())?;
        let connection = self.connection();
        registration_conflict_on(&connection, &account_id)?;
        if rotation::signing_key_in_a_chain_on(&connection, &registration.signing_public_key)? {
            return Err(BrokerError::AccountExists);
        }
        Ok(())
    }

    pub fn add_device(
        &self,
        account_id: &str,
        registration: DeviceRegistration,
    ) -> Result<DeviceResponse, BrokerError> {
        self.add_device_signed(account_id, registration, false)
    }

    /// `POST /v1/devices`; `by_device`: the device's own request key signed it (docs/protocol.md
    /// "Device request keys"), so it is bound already. For an id the account has, `409
    /// device_key_bound` when that device is bound and the account's key signed with a certificate
    /// whose request key is not the bound one; `409` "device already exists" otherwise.
    pub fn add_device_signed(
        &self,
        account_id: &str,
        registration: DeviceRegistration,
        by_device: bool,
    ) -> Result<DeviceResponse, BrokerError> {
        if registration.device_id.trim().is_empty() || registration.label.trim().is_empty() {
            return Err(BrokerError::InvalidInput(
                "device_id and label must not be empty".to_string(),
            ));
        }
        // docs/protocol.md "Registration": bounded, so no device id or label grows a row, a header
        // or a list without end.
        if registration.device_id.len() > DEVICE_ID_MAX_LENGTH
            || registration.label.chars().count() > DEVICE_LABEL_MAX_CHARS
        {
            return Err(BrokerError::InvalidInput(format!(
                "device_id must be at most {DEVICE_ID_MAX_LENGTH} bytes and label at most \
                 {DEVICE_LABEL_MAX_CHARS} characters"
            )));
        }
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        let account = account_on(&transaction, account_id)?;
        if device_exists(&transaction, account_id, &registration.device_id)? {
            let binding = request_keys::device_binding_on(&transaction, account_id, &registration.device_id)?;
            if let Some(binding) = binding.filter(|_| !by_device) {
                let same_key = registration.device_key.as_ref().is_some_and(|key| {
                    key.is_v2() && key.request_public_key.as_deref() == Some(binding.request_public_key.as_str())
                });
                if !same_key {
                    return Err(BrokerError::DeviceKeyBound);
                }
            }
            return Err(BrokerError::DeviceExists);
        }
        let active_devices: i64 = transaction
            .query_row(
                "SELECT COUNT(*) FROM devices WHERE account_id = ?1 AND active = 1",
                [account_id],
                |row| row.get(0),
            )
            .map_err(storage_error)?;
        if active_devices >= DEVICES_PER_ACCOUNT_MAX {
            return Err(BrokerError::InvalidInput(format!(
                "an account has at most {DEVICES_PER_ACCOUNT_MAX} active devices; remove one first"
            )));
        }
        // docs/protocol.md "Key rotation": while the keys are due, no device joins the account — so a
        // removed one cannot come back, under its own id or another, before they change.
        if rotation::rotation_due_on(&transaction, account_id)? {
            return Err(BrokerError::KeyRotationDue);
        }
        let had_active_device: bool = transaction
            .query_row(
                "SELECT EXISTS (SELECT 1 FROM devices WHERE account_id = ?1 AND active = 1)",
                [account_id],
                |row| row.get(0),
            )
            .map_err(storage_error)?;
        transaction
            .execute(
                "INSERT INTO devices (account_id, device_id, label, active, created_at)
                 VALUES (?1, ?2, ?3, 1, ?4)",
                params![
                    account_id,
                    registration.device_id,
                    registration.label,
                    crate::clock::unix_millis(),
                ],
            )
            .map_err(storage_error)?;
        if let Some(key) = &registration.device_key {
            let generation = rotation::key_generation_on(&transaction, account_id)?;
            request_keys::store_device_key_on(
                &transaction,
                account_id,
                &registration.device_id,
                &account.signing_public_key,
                generation,
                key,
            )?;
        }
        // docs/protocol.md "System messages": the account's other devices hear of a new one (its
        // first device is no news).
        if had_active_device {
            system_messages::post_system_on(
                &transaction,
                account_id,
                "device.added",
                system_messages::Severity::Security,
                system_messages::device_params(&registration.device_id, Some(registration.label.clone())),
                None,
            )?;
        }
        transaction.commit().map_err(storage_error)?;
        Ok(DeviceResponse {
            account_id: account_id.to_string(),
            device_id: registration.device_id,
        })
    }

    pub fn account_public(&self, account_id: &str) -> Result<AccountPublicResponse, BrokerError> {
        account_public_on(&self.connection(), account_id)
    }

    /// The device is the account's and active (not removed, erased or asleep).
    pub fn check_active_device(&self, account_id: &str, device_id: &str) -> Result<(), BrokerError> {
        ensure_active_device(&self.connection(), account_id, device_id)
    }

    /// The account as `viewer` sees it: `active_device_ids` stays empty unless the viewer may see
    /// the account's devices (`sees_devices_of`).
    pub fn account_public_for(
        &self,
        viewer: &str,
        account_id: &str,
    ) -> Result<AccountPublicResponse, BrokerError> {
        let connection = self.connection();
        let mut account = account_public_on(&connection, account_id)?;
        if !sees_devices_on(&connection, viewer, account_id)? {
            account.active_device_ids.clear();
        }
        Ok(account)
    }

    /// Whether `viewer` may see `account_id`'s device ids and presence (docs/protocol.md "Accounts
    /// and devices are seen only by their own"): the account itself, an accepted subscription
    /// between the two, or both in We or in one group.
    pub fn sees_devices_of(&self, viewer: &str, account_id: &str) -> Result<bool, BrokerError> {
        sees_devices_on(&self.connection(), viewer, account_id)
    }

    pub fn update_account_profile(
        &self,
        account_id: &str,
        update: AccountProfileUpdate,
    ) -> Result<AccountPublicResponse, BrokerError> {
        let clears_display_name = update
            .display_name
            .as_ref()
            .is_some_and(|display_name| display_name.trim().is_empty());
        let normalized_name = normalize_display_name(update.display_name)?;
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        let current = account_on(&transaction, account_id)?;
        let display_name = if clears_display_name {
            None
        } else {
            normalized_name.or(current.display_name)
        };
        let (avatar, avatar_changed) = match update.avatar {
            AccountAvatarUpdate::Unchanged => (current.avatar, false),
            AccountAvatarUpdate::Clear => (None, current.avatar.is_some()),
            AccountAvatarUpdate::Set(avatar) => {
                let avatar = normalize_avatar(avatar)?;
                let changed = current.avatar.as_ref() != Some(&avatar);
                (Some(avatar), changed)
            }
        };
        let kind = normalize_account_kind(update.kind)?.or(current.declared_kind);
        // Omitted, it stays as it was (docs/protocol.md "Registration": accepts_calls).
        let accepts_calls = update.accepts_calls.unwrap_or(current.accepts_calls);
        // docs/protocol.md "Notification sounds": omitted, as it was; "" or null, none (the default).
        let notification_sound = match update.notification_sound {
            None => current.chosen_notification_sound,
            Some(chosen) => normalize_notification_sound(chosen)?,
        };
        transaction
            .execute(
                "UPDATE accounts SET
                    display_name = ?2,
                    avatar_kind = ?3,
                    avatar_filename = ?4,
                    avatar_mime_type = ?5,
                    avatar_data = ?6,
                    kind = ?7,
                    accepts_calls = ?8,
                    notification_sound = ?9
                 WHERE account_id = ?1",
                params![
                    account_id,
                    display_name,
                    avatar.as_ref().map(|value| &value.kind),
                    avatar.as_ref().map(|value| &value.filename),
                    avatar.as_ref().map(|value| &value.mime_type),
                    avatar.as_ref().map(|value| &value.data),
                    kind,
                    accepts_calls,
                    notification_sound,
                ],
            )
            .map_err(storage_error)?;
        // A different still, or none, is a new avatar: the video made from the old one goes.
        // Re-sending the stored still (clients do on every connect) keeps it.
        if avatar_changed {
            transaction
                .execute(queries::DELETE_AVATAR_VIDEO, [account_id])
                .map_err(storage_error)?;
        }
        let account = account_public_on(&transaction, account_id)?;
        transaction.commit().map_err(storage_error)?;
        Ok(account)
    }

    pub fn set_avatar_video(
        &self,
        account_id: &str,
        upload: AccountAvatarVideoUpload,
    ) -> Result<AccountPublicResponse, BrokerError> {
        let data = decode_avatar_video(&upload.mime_type, &upload.data)?;
        let connection = self.connection();
        ensure_account_exists(&connection, account_id)?;
        connection
            .execute(
                queries::UPSERT_AVATAR_VIDEO,
                params![
                    account_id,
                    upload.mime_type,
                    data,
                    sha256_hex(&data),
                    data.len() as i64,
                    crate::clock::unix_millis(),
                ],
            )
            .map_err(storage_error)?;
        account_public_on(&connection, account_id)
    }

    pub fn delete_avatar_video(
        &self,
        account_id: &str,
    ) -> Result<AccountPublicResponse, BrokerError> {
        let connection = self.connection();
        ensure_account_exists(&connection, account_id)?;
        connection
            .execute(queries::DELETE_AVATAR_VIDEO, [account_id])
            .map_err(storage_error)?;
        account_public_on(&connection, account_id)
    }

    pub fn avatar_video(&self, account_id: &str) -> Result<Option<AvatarVideoFile>, BrokerError> {
        self.connection()
            .query_row(queries::AVATAR_VIDEO, [account_id], |row| {
                Ok(AvatarVideoFile {
                    mime_type: row.get(0)?,
                    data: row.get(1)?,
                    sha256: row.get(2)?,
                })
            })
            .optional()
            .map_err(storage_error)
    }

    pub fn register_push_token(
        &self,
        account_id: &str,
        device_id: &str,
        registration: PushTokenRegistration,
    ) -> Result<PushTokenResponse, BrokerError> {
        let bundle_id = registration
            .bundle_id
            .as_deref()
            .unwrap_or_default()
            .trim()
            .to_string();
        let environment = match registration.platform.as_str() {
            "apns" => {
                let environment = registration.environment.unwrap_or_default();
                if !matches!(environment.as_str(), "development" | "production") {
                    return Err(BrokerError::InvalidInput(
                        "push environment must be development or production".to_string(),
                    ));
                }
                if registration.token.trim().is_empty() || bundle_id.is_empty() {
                    return Err(BrokerError::InvalidInput(
                        "push token and bundle_id must not be empty".to_string(),
                    ));
                }
                validate_apns_token(&registration.token)?;
                environment
            }
            // FCM has one environment; bundle_id (the Android application id) is optional and kept
            // only for the admin view.
            "fcm" => {
                if registration.token.trim().is_empty() {
                    return Err(BrokerError::InvalidInput(
                        "push token must not be empty".to_string(),
                    ));
                }
                "production".to_string()
            }
            _ => {
                return Err(BrokerError::InvalidInput(
                    "push platform must be apns or fcm".to_string(),
                ));
            }
        };
        let push_tag = validated_push_tag(registration.push_tag)?;
        let accepts = PUSH_ACCEPTS
            .into_iter()
            .filter(|known| registration.accepts.iter().any(|accepted| accepted == known))
            .collect::<Vec<_>>()
            .join(" ");
        let connection = self.connection();
        ensure_active_device(&connection, account_id, device_id)?;
        connection
            .execute(
                "INSERT INTO device_push_tokens (
                    account_id, device_id, platform, environment, token, bundle_id, updated_at,
                    push_tag, accepts
                 ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
                 ON CONFLICT(account_id, device_id) DO UPDATE SET
                    platform = excluded.platform,
                    environment = excluded.environment,
                    token = excluded.token,
                    bundle_id = excluded.bundle_id,
                    updated_at = excluded.updated_at,
                    push_tag = excluded.push_tag,
                    accepts = excluded.accepts",
                params![
                    account_id,
                    device_id,
                    registration.platform,
                    environment,
                    registration.token,
                    bundle_id,
                    crate::clock::unix_millis(),
                    push_tag,
                    accepts,
                ],
            )
            .map_err(storage_error)?;
        Ok(PushTokenResponse {
            account_id: account_id.to_string(),
            device_id: device_id.to_string(),
            platform: registration.platform,
            environment,
        })
    }

    /// Forget a token the push service says is dead — unless the device has registered a new one
    /// meanwhile.
    pub fn delete_push_token(
        &self,
        account_id: &str,
        device_id: &str,
        token: &str,
    ) -> Result<bool, BrokerError> {
        let deleted = self
            .connection()
            .execute(
                queries::DELETE_PUSH_TOKEN,
                params![account_id, device_id, token],
            )
            .map_err(storage_error)?;
        Ok(deleted == 1)
    }

    /// The device's push token for a message push: none for a frozen account (docs/protocol.md
    /// "Frozen accounts").
    pub fn push_token_for_device(
        &self,
        account_id: &str,
        device_id: &str,
    ) -> Option<DevicePushToken> {
        if self.is_frozen(account_id).unwrap_or(true) {
            return None;
        }
        self.wipe_push_token_for_device(account_id, device_id)
    }

    /// The device's push token whatever the account's state: the wipe signal still goes to a frozen
    /// account's device (docs/protocol.md "Remote wipe").
    pub fn wipe_push_token_for_device(
        &self,
        account_id: &str,
        device_id: &str,
    ) -> Option<DevicePushToken> {
        let connection = self.connection();
        connection
            .query_row(
                "SELECT account_id, device_id, platform, environment, token, bundle_id, updated_at,
                        push_tag, accepts
                 FROM device_push_tokens WHERE account_id = ?1 AND device_id = ?2",
                params![account_id, device_id],
                |row| {
                    Ok(DevicePushToken {
                        account_id: row.get(0)?,
                        device_id: row.get(1)?,
                        platform: row.get(2)?,
                        environment: row.get(3)?,
                        token: row.get(4)?,
                        bundle_id: row.get(5)?,
                        updated_at: row.get(6)?,
                        push_tag: row.get(7)?,
                        accepts: row.get(8)?,
                    })
                },
            )
            .optional()
            .ok()
            .flatten()
    }

    /// The push tokens of the account's active devices.
    pub fn push_tokens(&self, account_id: &str) -> Result<Vec<DevicePushToken>, BrokerError> {
        let connection = self.connection();
        let mut statement = connection
            .prepare(queries::PUSH_TOKENS)
            .map_err(storage_error)?;
        statement
            .query_map([account_id], |row| {
                Ok(DevicePushToken {
                    account_id: row.get(0)?,
                    device_id: row.get(1)?,
                    platform: row.get(2)?,
                    environment: row.get(3)?,
                    token: row.get(4)?,
                    bundle_id: row.get(5)?,
                    updated_at: row.get(6)?,
                    push_tag: row.get(7)?,
                    accepts: row.get(8)?,
                })
            })
            .map_err(storage_error)?
            .collect::<Result<Vec<_>, _>>()
            .map_err(storage_error)
    }

    /// `POST /v1/devices/{device_id}/voip-token` (docs/protocol.md "Calls"): the same rules as an
    /// APNs push token. A device has at most one.
    pub fn register_voip_token(
        &self,
        account_id: &str,
        device_id: &str,
        registration: VoipTokenRegistration,
    ) -> Result<PushTokenResponse, BrokerError> {
        let environment = registration.environment;
        if !matches!(environment.as_str(), "development" | "production") {
            return Err(BrokerError::InvalidInput(
                "push environment must be development or production".to_string(),
            ));
        }
        let bundle_id = registration.bundle_id.trim();
        if registration.token.trim().is_empty() || bundle_id.is_empty() {
            return Err(BrokerError::InvalidInput(
                "push token and bundle_id must not be empty".to_string(),
            ));
        }
        validate_apns_token(&registration.token)?;
        let push_tag = validated_push_tag(registration.push_tag)?;
        let connection = self.connection();
        ensure_active_device(&connection, account_id, device_id)?;
        connection
            .execute(
                queries::UPSERT_VOIP_TOKEN,
                params![
                    account_id,
                    device_id,
                    environment,
                    registration.token,
                    bundle_id,
                    crate::clock::unix_millis(),
                    push_tag,
                ],
            )
            .map_err(storage_error)?;
        Ok(PushTokenResponse {
            account_id: account_id.to_string(),
            device_id: device_id.to_string(),
            platform: "voip".to_string(),
            environment,
        })
    }

    /// The VoIP tokens of the account's active devices.
    pub fn voip_tokens(&self, account_id: &str) -> Result<Vec<DeviceVoipToken>, BrokerError> {
        let connection = self.connection();
        let mut statement = connection
            .prepare(queries::VOIP_TOKENS)
            .map_err(storage_error)?;
        statement
            .query_map([account_id], |row| {
                Ok(DeviceVoipToken {
                    account_id: row.get(0)?,
                    device_id: row.get(1)?,
                    environment: row.get(2)?,
                    token: row.get(3)?,
                    bundle_id: row.get(4)?,
                    updated_at: row.get(5)?,
                    push_tag: row.get(6)?,
                })
            })
            .map_err(storage_error)?
            .collect::<Result<Vec<_>, _>>()
            .map_err(storage_error)
    }

    /// Forget a VoIP token APNs says is dead, unless the device has registered a new one.
    pub fn delete_voip_token(
        &self,
        account_id: &str,
        device_id: &str,
        token: &str,
    ) -> Result<bool, BrokerError> {
        let deleted = self
            .connection()
            .execute(
                queries::DELETE_VOIP_TOKEN,
                params![account_id, device_id, token],
            )
            .map_err(storage_error)?;
        Ok(deleted == 1)
    }

    pub fn create_contact_bundle(
        &self,
        issuer_account_id: &str,
        request: ContactBundleCreateRequest,
    ) -> Result<ContactBundleResponse, BrokerError> {
        let title = request
            .title
            .map(|value| value.trim().to_string())
            .filter(|value| !value.is_empty());
        if title.as_ref().is_some_and(|value| value.len() > 120) {
            return Err(BrokerError::InvalidInput(
                "contact bundle title must be at most 120 characters".to_string(),
            ));
        }
        if request.account_ids.is_empty() || request.account_ids.len() > 100 {
            return Err(BrokerError::InvalidInput(
                "contact bundle must contain 1-100 accounts".to_string(),
            ));
        }
        let now = crate::clock::unix_millis();
        let expires_at = request.expires_at.map(epoch_ms);
        if expires_at
            .is_some_and(|expires_at| expires_at <= now)
        {
            return Err(BrokerError::InvalidInput(
                "contact bundle expiration must be in the future".to_string(),
            ));
        }

        let mut unique = Vec::new();
        let mut seen = HashSet::new();
        for account_id in request.account_ids {
            if account_id.trim().is_empty() {
                return Err(BrokerError::InvalidInput(
                    "contact bundle account ids must not be empty".to_string(),
                ));
            }
            if seen.insert(account_id.clone()) {
                unique.push(account_id);
            }
        }

        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        ensure_account_exists(&transaction, issuer_account_id)?;
        for account_id in &unique {
            ensure_account_exists(&transaction, account_id)?;
            // docs/protocol.md "Blocking": no bundle puts an account next to someone it blocks.
            blocks::ensure_not_blocked(&transaction, account_id, issuer_account_id)?;
        }
        let code = loop {
            let candidate = random_contact_bundle_code()?;
            let exists = transaction
                .query_row(
                    "SELECT 1 FROM contact_bundles WHERE code = ?1",
                    [&candidate],
                    |_| Ok(()),
                )
                .optional()
                .map_err(storage_error)?
                .is_some();
            if !exists {
                break candidate;
            }
        };
        transaction
            .execute(
                "INSERT INTO contact_bundles (code, title, issuer_account_id, created_at, expires_at)
                 VALUES (?1, ?2, ?3, ?4, ?5)",
                params![code, title, issuer_account_id, now, expires_at],
            )
            .map_err(storage_error)?;
        for (position, account_id) in unique.iter().enumerate() {
            transaction
                .execute(
                    "INSERT INTO contact_bundle_accounts (code, account_id, position)
                     VALUES (?1, ?2, ?3)",
                    params![code, account_id, position as i64],
                )
                .map_err(storage_error)?;
        }
        let response = contact_bundle_on(&transaction, &code, now)?;
        transaction.commit().map_err(storage_error)?;
        Ok(response)
    }

    pub fn contact_bundle(&self, code: &str) -> Result<ContactBundleResponse, BrokerError> {
        contact_bundle_on(&self.connection(), code, crate::clock::unix_millis())
    }

    pub fn stats(&self) -> ServerStats {
        stats_on(&self.connection()).unwrap_or_default()
    }

    /// A request whose head arrived just now.
    pub fn verify_signed_request(
        &self,
        signed: &SignedRequest,
        method: &str,
        path: &str,
        body: &[u8],
        require_active_device: bool,
    ) -> Result<(), BrokerError> {
        self.verify_signed_request_received(
            signed,
            method,
            path,
            body,
            require_active_device,
            crate::clock::unix_seconds(),
        )
    }

    /// `received_at`: when the request's head reached the broker (Unix seconds). The timestamp
    /// must be within the skew window of that moment, not of now, so a body that is still arriving
    /// minutes later is not refused for it; the body itself gets `REQUEST_MAX_TRANSFER_SECONDS`.
    pub fn verify_signed_request_received(
        &self,
        signed: &SignedRequest,
        method: &str,
        path: &str,
        body: &[u8],
        require_active_device: bool,
        received_at: i64,
    ) -> Result<(), BrokerError> {
        self.verify_signed_request_hashed(
            signed,
            method,
            path,
            &crate::crypto::sha256_hex(body),
            require_active_device,
            received_at,
        )
    }

    /// docs/protocol.md "Signed Requests": what the headers alone can show, before a byte of the
    /// body is read — the nonce's shape, the clock, an account that exists (410 when it was
    /// deleted) and, with `require_active_device`, an active device (a wiped one passes: it is
    /// told so after its signature). The signature, which covers the body's hash, the freeze and
    /// the nonce's first use are checked once the body is in (`verify_signed_request_hashed`).
    /// The same checks in the same order, so a request refused here gets the answer it would have
    /// got there.
    pub fn precheck_signed_request(
        &self,
        signed: &SignedRequest,
        require_active_device: bool,
        received_at: i64,
    ) -> Result<(), BrokerError> {
        let connection = self.connection();
        self.precheck_signed_request_on(&connection, signed, require_active_device, received_at)
            .map(|_| ())
    }

    /// `precheck_signed_request` on `connection`, with what it read of the signer. For a
    /// v3 request, the host it was signed for (`401 wrong_host`) and, when its device signed it, that the device is bound
    /// (`401 device_key_unknown`).
    fn precheck_signed_request_on(
        &self,
        connection: &Connection,
        signed: &SignedRequest,
        require_active_device: bool,
        received_at: i64,
    ) -> Result<PrecheckedRequest, BrokerError> {
        if signed.nonce.trim().is_empty() || signed.nonce.len() > MESSAGE_ID_MAX_LENGTH {
            return Err(BrokerError::InvalidInput(
                "request nonce must be 1-200 characters".to_string(),
            ));
        }
        let now = crate::clock::unix_seconds();
        let received_at = received_at.min(now);
        // docs/protocol.md "The device's clock": the client corrects its clock by `server_time` and
        // signs again.
        if received_at.abs_diff(signed.timestamp) > REQUEST_MAX_SKEW_SECONDS as u64 {
            return Err(BrokerError::ClockSkew(now));
        }
        if now - received_at > REQUEST_MAX_TRANSFER_SECONDS {
            return Err(BrokerError::InvalidInput(
                "request body took too long to arrive".to_string(),
            ));
        }
        let account = match account_on(connection, &signed.account_id) {
            // 410 tells a client that its own account is gone, so it leaves it (only here: a
            // deleted contact stays an unknown account, 404).
            // docs/protocol.md "Signed orders": with the statement, once signed.
            Err(BrokerError::AccountNotFound) => {
                return Err(match orders::deletion_on(connection, &signed.account_id)? {
                    Some(statement) => BrokerError::AccountDeleted(statement.map(Box::new)),
                    None => BrokerError::AccountNotFound,
                });
            }
            result => result?,
        };
        // docs/protocol.md "Remote wipe": a wiped device is refused after the signature and the 410,
        // whatever it asks, but the acknowledgement of its wipe; it is no longer active.
        let wiped_by = wipes::wipe_refusal_on(connection, &signed.account_id, &signed.device_id)?;
        // docs/protocol.md "Signing out": the same for a device that signed itself out, but the
        // sign-out sent again.
        let sign_out =
            sign_out::signed_out_binding_on(connection, &signed.account_id, &signed.device_id)?;
        let signed_out = sign_out.is_some();
        if require_active_device && wiped_by.is_none() && !signed_out {
            ensure_active_device(connection, &signed.account_id, &signed.device_id)?;
        }
        if let Some(v3) = &signed.v3 {
            self.check_request_host(v3)?;
        }
        let binding = match sign_out {
            Some(binding) => Some(binding),
            None => request_keys::device_binding_on(connection, &signed.account_id, &signed.device_id)?,
        };
        if signed.signed_by_device() && binding.is_none() {
            return Err(BrokerError::DeviceKeyUnknown);
        }
        Ok(PrecheckedRequest {
            account,
            wiped_by,
            binding,
            signed_out,
        })
    }

    /// `verify_signed_request_received` for a body already hashed (`body_sha256`, lowercase hex):
    /// a raw upload is hashed as it streams to disk.
    pub fn verify_signed_request_hashed(
        &self,
        signed: &SignedRequest,
        method: &str,
        path: &str,
        body_sha256: &str,
        require_active_device: bool,
        received_at: i64,
    ) -> Result<(), BrokerError> {
        let now = crate::clock::unix_seconds();
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        let PrecheckedRequest {
            account,
            wiped_by,
            binding,
            signed_out,
        } = self.precheck_signed_request_on(&transaction, signed, require_active_device, received_at)?;
        // docs/protocol.md "Request canon v2" and "v3": the query is signed too when the request
        // says v2 or v3; v3 also signs the host and the signer.
        let canonical =
            crate::protocol::canonical_signed_request_hashed(signed, method, path, body_sha256);
        let package_path = format!("/v1/devices/{}{}", signed.device_id, rotation::KEY_PACKAGE_PATH_SUFFIX);
        let own_package = method == "GET" && path == package_path;
        let own_key = method == "PUT" && path == format!("/v1/devices/{}/key", signed.device_id);
        // `POST /v1/devices` answers a bound id itself (`device_key_bound`, `add_device_signed`).
        let registration = method == "POST" && path == "/v1/devices";
        match &binding {
            // docs/protocol.md "Device request keys": the device's own request key (the precheck
            // refused a device that has none).
            Some(binding) if signed.signed_by_device() => {
                verify_ed25519(&binding.request_public_key, canonical.as_bytes(), &signed.signature)?;
            }
            _ => {
                if let Err(error) =
                    verify_ed25519(&account.signing_public_key, canonical.as_bytes(), &signed.signature)
                {
                    // docs/protocol.md "Key rotation": a key the account retired is told so — and
                    // may still fetch its own device's package, nothing else.
                    if !rotation::signed_by_retired_key_on(&transaction, &signed.account_id, &canonical, &signed.signature)? {
                        return Err(error.into());
                    }
                    if binding.is_some() && !registration && !signed_out {
                        return Err(BrokerError::DeviceKeyRequired);
                    }
                    // A wiped device signing with a retired key is still told it was wiped, and may
                    // still acknowledge it (below); one that signed out is told so.
                    if wiped_by.is_none() && !signed_out && !own_package {
                        return Err(rotation::key_rotated_on(&transaction, &signed.account_id));
                    }
                }
                // Once a device is bound, the account's key signs nothing in its name.
                if binding.is_some() && !registration && !signed_out {
                    return Err(BrokerError::DeviceKeyRequired);
                }
            }
        }
        // docs/protocol.md "Signing out": the device's own key repeats the sign-out, whatever became
        // of the account's keys or of the account since; nothing else is taken in its name.
        let signs_out = method == "POST" && path == format!("/v1/devices/{}/sign-out", signed.device_id);
        if signed_out && !(signs_out && signed.signed_by_device()) {
            return Err(BrokerError::DeviceSignedOut);
        }
        if let Some((by, order)) = &wiped_by {
            let acknowledgement = format!("/v1/devices/{}/wiped", signed.device_id);
            if method != "POST" || path != acknowledgement {
                return Err(BrokerError::DeviceWiped(by.clone(), order.clone().map(Box::new)));
            }
        }
        // docs/protocol.md "Device request keys": a bound device whose certificate is from before the
        // account's last rotation has not taken the new keys yet: it may fetch them and recertify.
        // A wiped device got here only to acknowledge its wipe, which it may whatever its certificate.
        if let Some(binding) = binding.as_ref().filter(|_| signed.signed_by_device() && wiped_by.is_none() && !signed_out) {
            let generation = rotation::key_generation_on(&transaction, &signed.account_id)?;
            if binding.key_generation < generation && !own_package && !own_key && !registration {
                // The same answer as for a retired key: the generation and the chain (docs/protocol.md
                // "Signed orders").
                return Err(rotation::key_rotated_on(&transaction, &signed.account_id));
            }
        }
        // docs/protocol.md "Frozen accounts": after the wipe, whatever a frozen account's devices
        // sign, but the read of the freeze itself.
        if account.frozen_at.is_some() && !signed_out && (method != "GET" || path != freeze::FREEZE_STATUS_PATH) {
            return Err(BrokerError::AccountFrozen(signed.account_id.clone()));
        }
        transaction
            .execute(
                "DELETE FROM request_nonces WHERE timestamp < ?1",
                // A nonce is kept as long as a request carrying it could still be accepted: its head
                // within the skew window, its body within the transfer time after that.
                [now - REQUEST_MAX_SKEW_SECONDS - REQUEST_MAX_TRANSFER_SECONDS],
            )
            .map_err(storage_error)?;
        let inserted = transaction.execute(
            "INSERT INTO request_nonces (account_id, device_id, nonce, timestamp)
             VALUES (?1, ?2, ?3, ?4)
             ON CONFLICT(account_id, device_id, nonce) DO NOTHING",
            params![
                signed.account_id,
                signed.device_id,
                signed.nonce,
                signed.timestamp
            ],
        );
        match inserted {
            Ok(1) => {
                let now_ms = crate::clock::unix_millis();
                seen_on(&transaction, &signed.account_id, &signed.device_id, now_ms)?;
                // docs/protocol.md "Request canon floor": which canon this device still signs.
                transaction
                    .execute(
                        queries::NOTE_REQUEST_CANON,
                        params![signed.account_id, signed.device_id, signed.canon(), now_ms],
                    )
                    .map_err(storage_error)?;
                transaction.commit().map_err(storage_error)
            }
            Ok(_) => Err(BrokerError::ReplayDetected),
            Err(error) => Err(storage_error(error)),
        }
    }

    /// docs/protocol.md "One event stream per bot": deletes an acknowledged Mini App event 7 days
    /// after `acked_at` and one nobody acknowledged 30 days after `created_at` (the Server Admin
    /// app's command records too). Returns how many went.
    pub fn sweep_mini_app_events(&self, now: i64) -> Result<usize, BrokerError> {
        const DAY_MS: i64 = 24 * 60 * 60 * 1000;
        self.connection()
            .execute(
                "DELETE FROM mini_app_events
                 WHERE (acked_at IS NOT NULL AND acked_at < ?1)
                    OR (acked_at IS NULL AND created_at < ?2)",
                params![now - 7 * DAY_MS, now - 30 * DAY_MS],
            )
            .map_err(storage_error)
    }

    /// Put to sleep every device unseen for `idle_seconds` that is not connected right now
    /// (`awake`): its pending copies are dropped and it gets no new ones until it is seen again, so
    /// a device nobody uses any more stops holding the account's history hostage.
    pub fn sleep_idle_devices(
        &self,
        idle_seconds: i64,
        awake: &HashSet<(String, String)>,
    ) -> Result<Vec<(String, String)>, BrokerError> {
        let now = crate::clock::unix_millis();
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        let idle: Vec<(String, String)> = {
            let mut statement = transaction
                .prepare(queries::IDLE_DEVICES)
                .map_err(storage_error)?;
            statement
                .query_map([now - idle_seconds * 1000], |row| Ok((row.get(0)?, row.get(1)?)))
                .map_err(storage_error)?
                .collect::<Result<Vec<_>, _>>()
                .map_err(storage_error)?
        };
        let mut slept = Vec::new();
        for key in idle {
            if awake.contains(&key) {
                continue;
            }
            transaction
                .execute(queries::PUT_DEVICE_TO_SLEEP, params![key.0, key.1, now])
                .map_err(storage_error)?;
            transaction
                .execute(queries::DROP_PENDING_FOR_DEVICE, params![key.0, key.1])
                .map_err(storage_error)?;
            slept.push(key);
        }
        transaction.commit().map_err(storage_error)?;
        Ok(slept)
    }

    pub fn request_subscription(
        &self,
        requester: &str,
        request: SubscriptionRequest,
    ) -> Result<SubscriptionResponse, BrokerError> {
        if requester == request.target_account_id {
            return Err(BrokerError::InvalidInput(
                "cannot subscribe to self".to_string(),
            ));
        }
        let connection = self.connection();
        ensure_account_exists(&connection, requester)?;
        ensure_account_exists(&connection, &request.target_account_id)?;
        blocks::ensure_reachable(&connection, &request.target_account_id, requester)?;
        // docs/protocol.md "Contact Bundle Invites": scanning the target's own live bundle is the
        // target's standing invitation, so the request is accepted without the target's answer.
        let invited = request.bundle_code.as_deref().is_some_and(|code| {
            bundle_issuer_on(&connection, code, crate::clock::unix_millis())
                .ok()
                .flatten()
                .is_some_and(|issuer| issuer == request.target_account_id)
        });
        let (account_a, account_b) = subscription_key(requester, &request.target_account_id);
        if let Some((requested_by, state)) = subscription_on(&connection, &account_a, &account_b)? {
            if state == SubscriptionState::Accepted {
                return Ok(SubscriptionResponse {
                    account_a,
                    account_b,
                    state: SubscriptionState::Accepted,
                });
            }
            if state == SubscriptionState::Requested
                && (requested_by == request.target_account_id || invited)
            {
                connection
                    .execute(
                        "UPDATE subscriptions SET state = 'accepted', updated_at = ?3
                         WHERE account_a = ?1 AND account_b = ?2",
                        params![account_a, account_b, crate::clock::unix_millis()],
                    )
                    .map_err(storage_error)?;
                return Ok(SubscriptionResponse {
                    account_a,
                    account_b,
                    state: SubscriptionState::Accepted,
                });
            }
        }
        let target_is_bot = connection
            .query_row(
                "SELECT 1 FROM bots WHERE account_id = ?1",
                [&request.target_account_id],
                |_| Ok(()),
            )
            .optional()
            .map_err(storage_error)?
            .is_some();
        let state = if target_is_bot || invited {
            SubscriptionState::Accepted
        } else {
            SubscriptionState::Requested
        };
        connection
            .execute(
                "INSERT INTO subscriptions (account_a, account_b, requested_by, state, updated_at)
                 VALUES (?1, ?2, ?3, ?4, ?5)
                 ON CONFLICT(account_a, account_b) DO UPDATE SET
                    requested_by = excluded.requested_by,
                    state = excluded.state,
                    updated_at = excluded.updated_at",
                params![
                    account_a,
                    account_b,
                    requester,
                    subscription_state_to_db(&state),
                    crate::clock::unix_millis(),
                ],
            )
            .map_err(storage_error)?;
        Ok(SubscriptionResponse {
            account_a,
            account_b,
            state,
        })
    }

    pub fn accept_subscription(
        &self,
        accepter: &str,
        accept: SubscriptionAccept,
    ) -> Result<SubscriptionResponse, BrokerError> {
        let connection = self.connection();
        let (account_a, account_b) = subscription_key(accepter, &accept.requester_account_id);
        let Some((requested_by, state)) = subscription_on(&connection, &account_a, &account_b)?
        else {
            return Err(BrokerError::SubscriptionNotFound);
        };
        if requested_by != accept.requester_account_id || state != SubscriptionState::Requested {
            return Err(BrokerError::InvalidSubscriptionTransition);
        }
        connection
            .execute(
                "UPDATE subscriptions SET state = 'accepted', updated_at = ?3
                 WHERE account_a = ?1 AND account_b = ?2",
                params![account_a, account_b, crate::clock::unix_millis()],
            )
            .map_err(storage_error)?;
        Ok(SubscriptionResponse {
            account_a,
            account_b,
            state: SubscriptionState::Accepted,
        })
    }

    pub fn pending_subscriptions(
        &self,
        account_id: &str,
    ) -> Result<PendingSubscriptionsResponse, BrokerError> {
        let connection = self.connection();
        ensure_account_exists(&connection, account_id)?;
        let mut statement = connection
            .prepare(
                "SELECT requested_by FROM subscriptions
                 WHERE state = 'requested' AND requested_by <> ?1
                   AND (account_a = ?1 OR account_b = ?1)
                 ORDER BY requested_by",
            )
            .map_err(storage_error)?;
        let requests = statement
            .query_map([account_id], |row| {
                Ok(PendingSubscriptionRequest {
                    requester_account_id: row.get(0)?,
                })
            })
            .map_err(storage_error)?
            .collect::<Result<Vec<_>, _>>()
            .map_err(storage_error)?;
        Ok(PendingSubscriptionsResponse { requests })
    }

    pub fn revoke_subscription(
        &self,
        revoker: &str,
        revoke: SubscriptionRevoke,
    ) -> Result<SubscriptionResponse, BrokerError> {
        let connection = self.connection();
        let (account_a, account_b) = subscription_key(revoker, &revoke.other_account_id);
        let changed = connection
            .execute(
                "UPDATE subscriptions SET state = 'revoked', updated_at = ?3
                 WHERE account_a = ?1 AND account_b = ?2",
                params![account_a, account_b, crate::clock::unix_millis()],
            )
            .map_err(storage_error)?;
        if changed == 0 {
            return Err(BrokerError::SubscriptionNotFound);
        }
        Ok(SubscriptionResponse {
            account_a,
            account_b,
            state: SubscriptionState::Revoked,
        })
    }

    /// Lets `delegate_account_id` write the owner's own side of their chat. Idempotent: a
    /// repeated grant keeps the original `created_at`.
    pub fn grant_delegation(
        &self,
        owner_account_id: &str,
        delegate_account_id: &str,
        grant: DelegationGrant,
    ) -> Result<Delegation, BrokerError> {
        if grant.scope != DELEGATION_SCOPE_SELF_SYNC {
            return Err(BrokerError::InvalidInput(format!(
                "delegation scope must be {DELEGATION_SCOPE_SELF_SYNC}"
            )));
        }
        if owner_account_id == delegate_account_id {
            return Err(BrokerError::InvalidInput(
                "cannot delegate to self".to_string(),
            ));
        }
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        ensure_account_exists(&transaction, delegate_account_id)?;
        if !has_accepted_subscription(&transaction, owner_account_id, delegate_account_id)? {
            return Err(BrokerError::SubscriptionRequired);
        }
        transaction
            .execute(
                queries::UPSERT_DELEGATION,
                params![
                    owner_account_id,
                    delegate_account_id,
                    DELEGATION_SCOPE_SELF_SYNC,
                    crate::clock::unix_millis()
                ],
            )
            .map_err(storage_error)?;
        let delegation = delegation_on(&transaction, owner_account_id, delegate_account_id)?
            .ok_or_else(|| BrokerError::Storage("failed to record delegation".to_string()))?;
        transaction.commit().map_err(storage_error)?;
        Ok(delegation)
    }

    /// Stops new delegated envelopes; copies already delivered stay in history.
    pub fn revoke_delegation(
        &self,
        owner_account_id: &str,
        delegate_account_id: &str,
    ) -> Result<(), BrokerError> {
        self.connection()
            .execute(
                queries::DELETE_DELEGATION,
                params![owner_account_id, delegate_account_id],
            )
            .map_err(storage_error)?;
        Ok(())
    }

    pub fn delegations(&self, owner_account_id: &str) -> Result<DelegationsResponse, BrokerError> {
        let connection = self.connection();
        let mut statement = connection
            .prepare(queries::DELEGATIONS)
            .map_err(storage_error)?;
        let delegations = statement
            .query_map([owner_account_id], delegation_from_row)
            .map_err(storage_error)?
            .collect::<Result<Vec<_>, _>>()
            .map_err(storage_error)?;
        Ok(DelegationsResponse { delegations })
    }

    pub fn roster(&self, account_id: &str, device_id: &str) -> Result<RosterResponse, BrokerError> {
        let connection = self.connection();
        ensure_active_device(&connection, account_id, device_id)?;
        roster_on(&connection, account_id)
    }

    pub fn upsert_roster_entry(
        &self,
        account_id: &str,
        device_id: &str,
        contact_account_id: &str,
        upsert: RosterEntryUpsert,
    ) -> Result<RosterContact, BrokerError> {
        if account_id == contact_account_id {
            return Err(BrokerError::InvalidInput(
                "cannot add self to roster".to_string(),
            ));
        }
        let display_name = normalize_roster_display_name(upsert.display_name)?;
        let kind = normalize_roster_kind(upsert.kind)?;
        let now = crate::clock::unix_millis();
        let connection = self.connection();
        ensure_active_device(&connection, account_id, device_id)?;
        ensure_account_exists(&connection, contact_account_id)?;
        // Also clears a removal tombstone: re-adding a contact undoes its removal.
        connection
            .execute(
                queries::UPSERT_ROSTER_ENTRY,
                params![account_id, contact_account_id, display_name, kind, now],
            )
            .map_err(storage_error)?;
        roster_contact_on(&connection, account_id, contact_account_id)
    }

    pub fn remove_roster_entry(
        &self,
        account_id: &str,
        device_id: &str,
        contact_account_id: &str,
    ) -> Result<RosterDeleteResponse, BrokerError> {
        if account_id == contact_account_id {
            return Err(BrokerError::InvalidInput(
                "cannot remove self from roster".to_string(),
            ));
        }
        // A tombstone, not a row delete: `GET /v1/roster` reports it to sibling devices, which
        // would otherwise upload the contact again on their next sync. The chat history stays, so
        // re-adding the contact restores the chat; the owner's pins, thread summaries and the
        // peer's banner for this chat go. Idempotent, and a success even when the contact account
        // is gone (its roster rows went with it and cannot be tombstoned) — failing there would
        // strand an unremovable contact in the client.
        let removed_at = crate::clock::unix_millis();
        let mut connection = self.connection();
        ensure_active_device(&connection, account_id, device_id)?;
        let transaction = connection.transaction().map_err(storage_error)?;
        let contact_is_known = account_exists(&transaction, contact_account_id)?;
        let removed = transaction
            .query_row(
                queries::LIVE_ROSTER_ENTRY,
                params![account_id, contact_account_id],
                |_| Ok(()),
            )
            .optional()
            .map_err(storage_error)?
            .is_some();
        if contact_is_known {
            transaction
                .execute(
                    queries::DELETE_ROSTER_ENTRY,
                    params![account_id, contact_account_id, removed_at],
                )
                .map_err(storage_error)?;
        }
        transaction
            .execute(queries::DELETE_CHAT_PINS, params![account_id, contact_account_id])
            .map_err(storage_error)?;
        transaction
            .execute(queries::DELETE_CHAT_BANNER, params![contact_account_id, account_id])
            .map_err(storage_error)?;
        transaction.commit().map_err(storage_error)?;
        Ok(RosterDeleteResponse {
            account_id: contact_account_id.to_string(),
            removed,
            removed_at,
        })
    }

    pub fn send_message(
        &self,
        signed: &SignedRequest,
        envelope: MessageEnvelope,
    ) -> Result<SendMessageResponse, BrokerError> {
        if signed.account_id != envelope.sender_account_id
            || signed.device_id != envelope.sender_device_id
        {
            return Err(BrokerError::InvalidInput(
                "signed sender and envelope sender must match".to_string(),
            ));
        }
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        ensure_envelope_sender(&transaction, &envelope)?;
        ensure_account_exists(&transaction, &envelope.recipient_account_id)?;
        verify_envelope(&transaction, &envelope)?;
        blocks::ensure_reachable(
            &transaction,
            &envelope.recipient_account_id,
            &envelope.sender_account_id,
        )?;
        if message_on(&transaction, &envelope.message_id)?.is_none()
            && !has_accepted_subscription(
                &transaction,
                &envelope.sender_account_id,
                &envelope.recipient_account_id,
            )?
            // The broker cannot inspect the E2E kind; this is a one-way, opt-in
            // suppressed-envelope exception, not a plaintext file-kind check.
            && !(matches!(
                envelope.push_behavior,
                Some(crate::protocol::PushBehavior::Suppress)
            ) && self
                .configured_vault_on(&transaction)?
                .is_some_and(|v| v.account_id == envelope.recipient_account_id)
                && files::vault_enabled_on(&transaction, &envelope.sender_account_id)?)
        {
            return Err(BrokerError::SubscriptionRequired);
        }
        self.store_verified_message(transaction, envelope, None, false)
    }

    /// A call's invite (docs/protocol.md "Calls"): checked like a message to the callee, and never
    /// stored.
    pub fn verify_call_invite(
        &self,
        signed: &SignedRequest,
        envelope: &MessageEnvelope,
    ) -> Result<(), BrokerError> {
        if signed.account_id != envelope.sender_account_id
            || signed.device_id != envelope.sender_device_id
        {
            return Err(BrokerError::InvalidInput(
                "signed caller and invite sender must match".to_string(),
            ));
        }
        if envelope.is_self_sync() {
            return Err(BrokerError::InvalidInput(
                "an account cannot call itself".to_string(),
            ));
        }
        let connection = self.connection();
        ensure_envelope_sender(&connection, envelope)?;
        ensure_account_exists(&connection, &envelope.recipient_account_id)?;
        verify_envelope(&connection, envelope)?;
        blocks::ensure_reachable(
            &connection,
            &envelope.recipient_account_id,
            &envelope.sender_account_id,
        )?;
        if !has_accepted_subscription(
            &connection,
            &envelope.sender_account_id,
            &envelope.recipient_account_id,
        )? {
            return Err(BrokerError::SubscriptionRequired);
        }
        Ok(())
    }

    pub fn send_saved_message(
        &self,
        signed: &SignedRequest,
        envelope: MessageEnvelope,
    ) -> Result<SendMessageResponse, BrokerError> {
        if signed.account_id != envelope.sender_account_id
            || signed.account_id != envelope.recipient_account_id
            || signed.device_id != envelope.sender_device_id
        {
            return Err(BrokerError::InvalidInput(
                "saved message must be signed by its own sender and recipient".into(),
            ));
        }
        let mut connection = self.connection();
        ensure_active_device(&connection, &signed.account_id, &signed.device_id)?;
        verify_envelope(&connection, &envelope)?;
        let transaction = connection.transaction().map_err(storage_error)?;
        self.store_verified_message(transaction, envelope, None, true)
    }

    /// Stores a self-sync copy of the owner's account written by a delegate it trusts. `signed` is
    /// the delegate's own request; the envelope is signed with the delegate's key, never the
    /// owner's.
    pub fn send_delegated_message(
        &self,
        signed: &SignedRequest,
        envelope: MessageEnvelope,
    ) -> Result<SendMessageResponse, BrokerError> {
        if !envelope.is_self_sync() || envelope.sender_account_id == signed.account_id {
            return Err(BrokerError::InvalidInput(
                "delegated envelope must be a self-sync of the granting account".to_string(),
            ));
        }
        if signed.device_id != envelope.sender_device_id {
            return Err(BrokerError::InvalidInput(
                "signed device and envelope sender device must match".to_string(),
            ));
        }
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        ensure_active_device(&transaction, &signed.account_id, &signed.device_id)?;
        ensure_account_exists(&transaction, &envelope.recipient_account_id)?;
        verify_envelope_signed_by(&transaction, &envelope, &signed.account_id)?;
        // The bot writes into the owner's own account: the owner blocking the bot refuses it.
        blocks::ensure_reachable(&transaction, &envelope.recipient_account_id, &signed.account_id)?;
        // Only an exact retry of this delegate's own copy survives a revoked grant; any other
        // existing id must not tell a delegate without a grant more than a new one would.
        let is_own_retry =
            message_on(&transaction, &envelope.message_id)?.is_some_and(|existing| {
                existing.envelope.delegated_by.as_deref() == Some(signed.account_id.as_str())
            });
        if !is_own_retry {
            ensure_delegation(
                &transaction,
                &envelope.sender_account_id,
                &signed.account_id,
            )?;
        }
        self.store_verified_message(transaction, envelope, Some(&signed.account_id), false)
    }

    pub fn history(
        &self,
        account_id: &str,
        device_id: &str,
        limit: usize,
        before: Option<i64>,
    ) -> Result<HistoryResponse, BrokerError> {
        self.history_page(account_id, device_id, limit, before, None)
    }

    pub fn history_page(
        &self,
        account_id: &str,
        device_id: &str,
        limit: usize,
        before_sent_at: Option<i64>,
        before_sequence: Option<i64>,
    ) -> Result<HistoryResponse, BrokerError> {
        let connection = self.connection();
        ensure_active_device(&connection, account_id, device_id)?;
        let limit = limit.clamp(1, HISTORY_MAX_PAGE);
        let mut statement = connection
            .prepare(queries::HISTORY)
            .map_err(storage_error)?;
        let mut stored = statement
            .query_map(
                named_params! {
                    ":account_id": account_id,
                    ":before_sent_at": before_sent_at,
                    ":before_sequence": before_sequence,
                    ":limit": (limit + 1) as i64,
                },
                stored_message_from_row,
            )
            .map_err(storage_error)?
            .collect::<Result<Vec<_>, _>>()
            .map_err(storage_error)?;
        let has_more = stored.len() > limit;
        stored.truncate(limit);
        Ok(history_response(stored, has_more))
    }

    /// A window of the account's history centred on one retained envelope (docs/protocol.md
    /// "History"): the envelopes just before it and just after it by broker sequence. Three bounded
    /// queries — it used to read the account's whole history to find the one in the middle, which
    /// made the route an authenticated way to make the broker lift every stored envelope.
    pub fn history_around(
        &self,
        account_id: &str,
        device_id: &str,
        message_id: &str,
        limit: usize,
    ) -> Result<HistoryAroundResponse, BrokerError> {
        let connection = self.connection();
        ensure_active_device(&connection, account_id, device_id)?;
        let target = connection
            .query_row(
                queries::HISTORY_AROUND,
                params![account_id, message_id],
                stored_message_from_row,
            )
            .optional()
            .map_err(storage_error)?
            .ok_or(BrokerError::MessageNotFound)?;
        let limit = limit.clamp(1, HISTORY_MAX_PAGE);
        let before = (limit.saturating_sub(1)) / 2;
        let after = limit.saturating_sub(1 + before);
        let neighbours = |query: &str, count: usize| -> Result<Vec<StoredMessage>, BrokerError> {
            let mut statement = connection.prepare(query).map_err(storage_error)?;
            let rows = statement
                .query_map(
                    params![account_id, target.server_sequence, (count + 1) as i64],
                    stored_message_from_row,
                )
                .map_err(storage_error)?
                .collect::<Result<Vec<_>, _>>()
                .map_err(storage_error)?;
            Ok(rows)
        };
        // One more than shown on each side tells whether the window could go on.
        let mut earlier = neighbours(queries::HISTORY_AROUND_BEFORE, before)?;
        let has_more_before = earlier.len() > before;
        earlier.truncate(before);
        earlier.reverse();
        let mut later = neighbours(queries::HISTORY_AROUND_AFTER, after)?;
        let has_more_after = later.len() > after;
        later.truncate(after);
        let selected: Vec<StoredMessage> = earlier
            .into_iter()
            .chain(std::iter::once(target))
            .chain(later)
            .collect();
        Ok(HistoryAroundResponse {
            target_message_id: message_id.to_string(),
            messages: selected.iter().map(envelope_with_server_sequence).collect(),
            has_more_before,
            has_more_after,
            server_sequences: selected
                .iter()
                .map(|message| (message.envelope.message_id.clone(), message.server_sequence))
                .collect(),
        })
    }

    pub fn chat_pins(
        &self,
        account_id: &str,
        device_id: &str,
        peer_account_id: &str,
    ) -> Result<PinnedMessagesResponse, BrokerError> {
        let connection = self.connection();
        ensure_active_chat_access(&connection, account_id, device_id, peer_account_id)?;
        let mut statement = connection
            .prepare(
                "SELECT pin_id, owner_account_id, peer_account_id, client_message_id,
                        transport_message_id, pinned_by_device_id, pinned_at
                 FROM chat_pins
                 WHERE owner_account_id = ?1 AND peer_account_id = ?2
                 ORDER BY pinned_at DESC, pin_id",
            )
            .map_err(storage_error)?;
        let pins = statement
            .query_map(
                params![account_id, peer_account_id],
                pinned_message_from_row,
            )
            .map_err(storage_error)?
            .collect::<Result<Vec<_>, _>>()
            .map_err(storage_error)?;
        Ok(PinnedMessagesResponse { pins })
    }

    pub fn pin_message(
        &self,
        signed: &SignedRequest,
        peer_account_id: &str,
        request: PinMessageRequest,
    ) -> Result<PinnedMessage, BrokerError> {
        let message_ref = normalize_message_ref(request.message_ref)?;
        let pin_id = pin_id_for_ref(&message_ref);
        let pinned_at = crate::clock::unix_millis();
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        ensure_active_chat_access(
            &transaction,
            &signed.account_id,
            &signed.device_id,
            peer_account_id,
        )?;
        transaction
            .execute(
                "DELETE FROM chat_pins
                 WHERE owner_account_id = ?1 AND peer_account_id = ?2
                   AND ((?3 IS NOT NULL AND client_message_id = ?3)
                     OR (?4 IS NOT NULL AND transport_message_id = ?4))",
                params![
                    signed.account_id,
                    peer_account_id,
                    message_ref.client_message_id,
                    message_ref.transport_message_id,
                ],
            )
            .map_err(storage_error)?;
        transaction
            .execute(
                "INSERT INTO chat_pins (
                    owner_account_id, peer_account_id, pin_id, client_message_id,
                    transport_message_id, pinned_by_device_id, pinned_at
                 ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
                params![
                    signed.account_id,
                    peer_account_id,
                    pin_id,
                    message_ref.client_message_id,
                    message_ref.transport_message_id,
                    signed.device_id,
                    pinned_at,
                ],
            )
            .map_err(storage_error)?;
        transaction.commit().map_err(storage_error)?;
        Ok(PinnedMessage {
            pin_id,
            owner_account_id: signed.account_id.clone(),
            peer_account_id: peer_account_id.to_string(),
            message_ref,
            pinned_by_device_id: signed.device_id.clone(),
            pinned_at,
        })
    }

    pub fn unpin_message(
        &self,
        account_id: &str,
        device_id: &str,
        peer_account_id: &str,
        pin_id: &str,
    ) -> Result<PinnedMessage, BrokerError> {
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        ensure_active_chat_access(&transaction, account_id, device_id, peer_account_id)?;
        let pin = transaction
            .query_row(
                "SELECT pin_id, owner_account_id, peer_account_id, client_message_id,
                        transport_message_id, pinned_by_device_id, pinned_at
                 FROM chat_pins
                 WHERE owner_account_id = ?1 AND peer_account_id = ?2 AND pin_id = ?3",
                params![account_id, peer_account_id, pin_id],
                pinned_message_from_row,
            )
            .optional()
            .map_err(storage_error)?
            .ok_or(BrokerError::MessageNotFound)?;
        transaction
            .execute(
                "DELETE FROM chat_pins
                 WHERE owner_account_id = ?1 AND peer_account_id = ?2 AND pin_id = ?3",
                params![account_id, peer_account_id, pin_id],
            )
            .map_err(storage_error)?;
        transaction.commit().map_err(storage_error)?;
        Ok(pin)
    }

    pub fn chat_banner(
        &self,
        account_id: &str,
        device_id: &str,
        bot_account_id: &str,
    ) -> Result<ChatBannerResponse, BrokerError> {
        let connection = self.connection();
        ensure_active_chat_access(&connection, account_id, device_id, bot_account_id)?;
        Ok(ChatBannerResponse {
            banner: chat_banner_on(&connection, bot_account_id, account_id)?,
        })
    }

    pub fn bot_chat_banner(
        &self,
        account_id: &str,
        device_id: &str,
        viewer_account_id: &str,
    ) -> Result<ChatBannerResponse, BrokerError> {
        let connection = self.connection();
        ensure_active_chat_access(&connection, account_id, device_id, viewer_account_id)?;
        Ok(ChatBannerResponse {
            banner: chat_banner_on(&connection, account_id, viewer_account_id)?,
        })
    }

    pub fn set_chat_banner(
        &self,
        signed: &SignedRequest,
        viewer_account_id: &str,
        mut envelope: MessageEnvelope,
    ) -> Result<ChatBanner, BrokerError> {
        envelope.accepted_at_ms = None;
        let connection = self.connection();
        blocks::ensure_reachable(&connection, viewer_account_id, &signed.account_id)?;
        ensure_active_chat_access(
            &connection,
            &signed.account_id,
            &signed.device_id,
            viewer_account_id,
        )?;
        if envelope.sender_account_id != signed.account_id
            || envelope.sender_device_id != signed.device_id
            || envelope.recipient_account_id != viewer_account_id
        {
            return Err(BrokerError::InvalidInput(
                "signed bot, viewer, and banner envelope must match".to_string(),
            ));
        }
        verify_envelope(&connection, &envelope)?;
        let updated_at = crate::clock::unix_millis();
        connection
            .execute(
                "INSERT INTO chat_banners (
                    bot_account_id, viewer_account_id, message_id, sender_device_id, sent_at,
                    nonce, ciphertext, envelope_signature, updated_at, envelope_version
                 ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)
                 ON CONFLICT(bot_account_id, viewer_account_id) DO UPDATE SET
                    message_id = excluded.message_id,
                    sender_device_id = excluded.sender_device_id,
                    sent_at = excluded.sent_at,
                    nonce = excluded.nonce,
                    ciphertext = excluded.ciphertext,
                    envelope_signature = excluded.envelope_signature,
                    updated_at = excluded.updated_at,
                    envelope_version = excluded.envelope_version",
                params![
                    signed.account_id,
                    viewer_account_id,
                    envelope.message_id,
                    envelope.sender_device_id,
                    envelope.sent_at,
                    envelope.nonce,
                    envelope.ciphertext,
                    envelope.envelope_signature,
                    updated_at,
                    envelope.version,
                ],
            )
            .map_err(storage_error)?;
        Ok(ChatBanner {
            bot_account_id: signed.account_id.clone(),
            viewer_account_id: viewer_account_id.to_string(),
            envelope,
            updated_at,
        })
    }

    pub fn clear_chat_banner(
        &self,
        account_id: &str,
        device_id: &str,
        viewer_account_id: &str,
    ) -> Result<ChatBannerResponse, BrokerError> {
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        ensure_active_chat_access(&transaction, account_id, device_id, viewer_account_id)?;
        let banner = chat_banner_on(&transaction, account_id, viewer_account_id)?;
        transaction
            .execute(
                "DELETE FROM chat_banners WHERE bot_account_id = ?1 AND viewer_account_id = ?2",
                params![account_id, viewer_account_id],
            )
            .map_err(storage_error)?;
        transaction.commit().map_err(storage_error)?;
        Ok(ChatBannerResponse { banner })
    }

    pub fn pending_inbox(
        &self,
        account_id: &str,
        device_id: &str,
    ) -> Result<InboxResponse, BrokerError> {
        let connection = self.connection();
        ensure_active_device(&connection, account_id, device_id)?;
        let mut statement = connection.prepare(queries::INBOX).map_err(storage_error)?;
        let messages = statement
            .query_map(params![account_id, device_id], |row| {
                let mut envelope = envelope_from_row(row, 2)?;
                envelope.server_sequence = Some(row.get(13)?);
                envelope.accepted_at_ms = Some(row.get(15)?);
                Ok(InboxMessage {
                    delivery_id: row.get(0)?,
                    device_id: row.get(1)?,
                    envelope,
                })
            })
            .map_err(storage_error)?
            .collect::<Result<Vec<_>, _>>()
            .map_err(storage_error)?;
        // Only once the account has a read state, so that older answers stay as they were.
        let revision = read_state::revision_on(&connection, account_id)?;
        // docs/protocol.md "Groups": likewise, once the account's groups changed.
        let groups_revision = groups::groups_revision_on(&connection, account_id)?;
        // docs/protocol.md "Muted chats": likewise, once the account's mutes changed.
        let mutes_revision = mutes::revision_on(&connection, account_id)?;
        Ok(InboxResponse {
            messages,
            calls: None,
            read_state_revision: (revision > 0).then_some(revision),
            groups_revision: (groups_revision > 0).then_some(groups_revision),
            mutes_revision: (mutes_revision > 0).then_some(mutes_revision),
            key_rotation_due: rotation::rotation_due_on(&connection, account_id)?,
            system_revision: Some(system_messages::system_revision_on(&connection, account_id)?)
                .filter(|revision| *revision > 0),
        })
    }

    pub fn ack_inbox(
        &self,
        account_id: &str,
        device_id: &str,
        message_ids: Vec<String>,
    ) -> Result<AckResponse, BrokerError> {
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        ensure_active_device(&transaction, account_id, device_id)?;
        let mut acked = Vec::new();
        let now = crate::clock::unix_millis();
        let mut seen = HashSet::new();
        for message_id in message_ids {
            if !seen.insert(message_id.clone()) {
                continue;
            }
            let changed = transaction
                .execute(
                    "UPDATE device_deliveries SET state = 'acked', acked_at = ?4
                     WHERE message_id = ?1 AND account_id = ?2 AND device_id = ?3
                       AND state = 'pending'",
                    params![message_id, account_id, device_id, now],
                )
                .map_err(storage_error)?;
            if changed > 0 {
                acked.push(message_id);
            }
        }
        transaction.commit().map_err(storage_error)?;
        Ok(AckResponse {
            acked_message_ids: acked,
        })
    }

    pub fn admin_accounts(&self) -> AdminAccountsResponse {
        admin_accounts_on(&self.connection()).unwrap_or(AdminAccountsResponse {
            accounts: Vec::new(),
        })
    }

    pub fn admin_chats(&self) -> AdminChatsResponse {
        let connection = self.connection();
        let result = (|| -> Result<Vec<AdminChatSummary>, BrokerError> {
            let mut statement = connection
                .prepare(queries::ADMIN_CHATS)
                .map_err(storage_error)?;
            statement
                .query_map([], |row| {
                    Ok(AdminChatSummary {
                        account_a: row.get(0)?,
                        account_b: row.get(1)?,
                        message_count: row.get(2)?,
                        pending_delivery_count: row.get(3)?,
                        first_sent_at: row.get(4)?,
                        last_sent_at: row.get(5)?,
                    })
                })
                .map_err(storage_error)?
                .collect::<Result<Vec<_>, _>>()
                .map_err(storage_error)
        })();
        AdminChatsResponse {
            chats: result.unwrap_or_default(),
        }
    }

    pub fn admin_messages(
        &self,
        sender_account_id: Option<&str>,
        recipient_account_id: Option<&str>,
        chat_account_a: Option<&str>,
        chat_account_b: Option<&str>,
        limit: usize,
        before: Option<i64>,
    ) -> Result<AdminMessagesResponse, BrokerError> {
        self.admin_messages_page(
            sender_account_id,
            recipient_account_id,
            chat_account_a,
            chat_account_b,
            limit,
            before,
            None,
        )
    }

    #[allow(clippy::too_many_arguments)]
    pub fn admin_messages_page(
        &self,
        sender_account_id: Option<&str>,
        recipient_account_id: Option<&str>,
        chat_account_a: Option<&str>,
        chat_account_b: Option<&str>,
        limit: usize,
        before_sent_at: Option<i64>,
        before_sequence: Option<i64>,
    ) -> Result<AdminMessagesResponse, BrokerError> {
        let connection = self.connection();
        for account_id in [
            sender_account_id,
            recipient_account_id,
            chat_account_a,
            chat_account_b,
        ]
        .into_iter()
        .flatten()
        {
            ensure_account_exists(&connection, account_id)?;
        }
        if chat_account_a.is_some() != chat_account_b.is_some() {
            return Err(BrokerError::InvalidInput(
                "account_a and account_b must be provided together".to_string(),
            ));
        }
        let limit = limit.clamp(1, ADMIN_MESSAGES_MAX_PAGE);
        let mut statement = connection
            .prepare(queries::ADMIN_MESSAGES)
            .map_err(storage_error)?;
        let mut stored = statement
            .query_map(
                named_params! {
                    ":sender": sender_account_id,
                    ":recipient": recipient_account_id,
                    ":chat_a": chat_account_a,
                    ":chat_b": chat_account_b,
                    ":before_sent_at": before_sent_at,
                    ":before_sequence": before_sequence,
                    ":limit": (limit + 1) as i64,
                },
                stored_message_from_row,
            )
            .map_err(storage_error)?
            .collect::<Result<Vec<_>, _>>()
            .map_err(storage_error)?;
        let has_more = stored.len() > limit;
        stored.truncate(limit);
        let next_before_sequence = stored.last().map(|message| message.server_sequence);
        let messages = stored
            .into_iter()
            .map(|message| {
                let deliveries = admin_deliveries_on(&connection, &message.envelope.message_id)?;
                Ok(AdminMessageSummary {
                    envelope: MessageEnvelope { accepted_at_ms: Some(message.accepted_at_ms), ..message.envelope },
                    server_sequence: message.server_sequence,
                    deliveries,
                })
            })
            .collect::<Result<Vec<_>, BrokerError>>()?;
        Ok(AdminMessagesResponse {
            messages,
            has_more,
            next_before_sequence,
        })
    }

    pub fn admin_send_message(
        &self,
        envelope: MessageEnvelope,
    ) -> Result<SendMessageResponse, BrokerError> {
        let mut connection = self.connection();
        ensure_envelope_sender(&connection, &envelope)?;
        ensure_account_exists(&connection, &envelope.recipient_account_id)?;
        verify_envelope(&connection, &envelope)?;
        // docs/protocol.md "Frozen accounts": not even the operator delivers to a frozen account.
        if envelope.recipient_account_id != envelope.sender_account_id {
            freeze::ensure_not_frozen(&connection, &envelope.recipient_account_id)?;
        }
        let transaction = connection.transaction().map_err(storage_error)?;
        self.store_verified_message(transaction, envelope, None, false)
    }

    pub fn create_bot(
        &self,
        display_name: Option<String>,
    ) -> Result<CreateBotResponse, BrokerError> {
        let master_key = bot_crypto::master_key_from_env()?;
        let rng = SystemRandom::new();
        let keys = bot_crypto::generate_keys(&rng)?;
        let (account_id, signing_public_key, encryption_public_key) =
            bot_crypto::derive_identity(&keys)?;
        let display_name = normalize_display_name(display_name)?;
        let (ed_seed_ciphertext, ed_seed_nonce) =
            bot_crypto::seal_secret(&master_key, &keys.ed_seed, account_id.as_bytes(), &rng)?;
        let (x_secret_ciphertext, x_secret_nonce) =
            bot_crypto::seal_secret(&master_key, &keys.x_secret, account_id.as_bytes(), &rng)?;
        let token = encode_b64(&random_bytes(&rng, 32)?);
        let token_sha256 = sha256_hex(token.as_bytes());
        let now = crate::clock::unix_millis();
        // The broker holds the bot's keys, so it signs the bot's key bundle itself.
        let key_bundle = KeyBundle {
            version: KEY_BUNDLE_V2_VERSION,
            issued_at: now,
            signature: bot_crypto::sign_ed25519(
                &keys.ed_seed,
                canonical_key_bundle_v2(&signing_public_key, &encryption_public_key, now)
                    .as_bytes(),
            )?,
        };
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        if account_exists(&transaction, &account_id)? {
            return Err(BrokerError::AccountExists);
        }
        transaction
            .execute(
                "INSERT INTO accounts (
                    account_id, display_name, signing_public_key, encryption_public_key, created_at,
                    key_bundle_version, key_bundle_issued_at, key_bundle_signature
                 ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
                params![
                    account_id,
                    display_name,
                    signing_public_key,
                    encryption_public_key,
                    now,
                    key_bundle.version,
                    key_bundle.issued_at,
                    key_bundle.signature,
                ],
            )
            .map_err(storage_error)?;
        transaction
            .execute(
                "INSERT INTO devices (account_id, device_id, label, active, created_at)
                 VALUES (?1, ?2, 'server', 1, ?3)",
                params![account_id, BOT_DEVICE_ID, now],
            )
            .map_err(storage_error)?;
        transaction
            .execute(
                "INSERT INTO bots (
                    account_id, bot_device_id, ed_seed_ciphertext, ed_seed_nonce,
                    x_secret_ciphertext, x_secret_nonce, key_version, created_at
                 ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, 1, ?7)",
                params![
                    account_id,
                    BOT_DEVICE_ID,
                    ed_seed_ciphertext,
                    ed_seed_nonce,
                    x_secret_ciphertext,
                    x_secret_nonce,
                    now,
                ],
            )
            .map_err(storage_error)?;
        transaction
            .execute(
                "INSERT INTO bot_tokens (account_id, token_sha256, label, created_at, revoked_at)
                 VALUES (?1, ?2, NULL, ?3, NULL)",
                params![account_id, token_sha256, now],
            )
            .map_err(storage_error)?;
        transaction.commit().map_err(storage_error)?;
        Ok(CreateBotResponse {
            account_id,
            device_id: BOT_DEVICE_ID.to_string(),
            token,
            signing_public_key,
            encryption_public_key,
            key_bundle: Some(key_bundle),
        })
    }

    pub fn bot_account_for_token(&self, token: &str) -> Option<String> {
        self.connection()
            .query_row(
                "SELECT account_id FROM bot_tokens
                 WHERE token_sha256 = ?1 AND revoked_at IS NULL",
                [sha256_hex(token.as_bytes())],
                |row| row.get(0),
            )
            .optional()
            .ok()
            .flatten()
    }

    pub fn issue_bot_token(
        &self,
        bot_account_id: &str,
        label: Option<String>,
    ) -> Result<BotTokenResponse, BrokerError> {
        let label = normalize_optional_text(label, 120, "token label")?;
        let rng = SystemRandom::new();
        let token = encode_b64(&random_bytes(&rng, 32)?);
        let token_sha256 = sha256_hex(token.as_bytes());
        let now = crate::clock::unix_millis();
        let connection = self.connection();
        bot_record_on(&connection, bot_account_id)?;
        connection
            .execute(
                "INSERT INTO bot_tokens (account_id, token_sha256, label, created_at, revoked_at)
                 VALUES (?1, ?2, ?3, ?4, NULL)",
                params![bot_account_id, token_sha256, label, now],
            )
            .map_err(storage_error)?;
        Ok(BotTokenResponse {
            token_id: token_sha256,
            token: Some(token),
            label,
            created_at: now,
            revoked_at: None,
        })
    }

    pub fn revoke_bot_token(
        &self,
        bot_account_id: &str,
        token_id: &str,
    ) -> Result<(), BrokerError> {
        let changed = self
            .connection()
            .execute(
                "UPDATE bot_tokens SET revoked_at = COALESCE(revoked_at, ?3)
                 WHERE account_id = ?1 AND token_sha256 = ?2",
                params![bot_account_id, token_id, crate::clock::unix_millis()],
            )
            .map_err(storage_error)?;
        if changed == 0 {
            return Err(BrokerError::InvalidInput("token not found".to_string()));
        }
        Ok(())
    }

    pub fn list_bot_tokens(&self, bot_account_id: &str) -> Result<BotTokensResponse, BrokerError> {
        let connection = self.connection();
        bot_record_on(&connection, bot_account_id)?;
        let mut statement = connection
            .prepare(
                "SELECT token_sha256, label, created_at, revoked_at
                 FROM bot_tokens WHERE account_id = ?1
                 ORDER BY created_at, token_sha256",
            )
            .map_err(storage_error)?;
        let tokens = statement
            .query_map([bot_account_id], |row| {
                Ok(BotTokenResponse {
                    token_id: row.get(0)?,
                    token: None,
                    label: row.get(1)?,
                    created_at: row.get(2)?,
                    revoked_at: row.get(3)?,
                })
            })
            .map_err(storage_error)?
            .collect::<Result<Vec<_>, _>>()
            .map_err(storage_error)?;
        Ok(BotTokensResponse { tokens })
    }

    pub fn bot_whoami(&self, bot_account_id: &str) -> Result<BotWhoamiResponse, BrokerError> {
        let connection = self.connection();
        let bot = bot_record_on(&connection, bot_account_id)?;
        let display_name = account_on(&connection, bot_account_id)?.display_name;
        Ok(BotWhoamiResponse {
            account_id: bot_account_id.to_string(),
            device_id: bot.bot_device_id,
            display_name,
        })
    }

    pub fn bot_publish_mini_app(
        &self,
        bot_account_id: &str,
        request: MiniAppPublishRequest,
    ) -> Result<MiniAppPublishResponse, BrokerError> {
        let (icon_mime, icon_data, icon_hash) = validate_mini_app_icon(request.icon.as_ref())?;
        let title = request.title.trim();
        if title.is_empty() || title.chars().count() > 120 {
            return Err(BrokerError::InvalidInput(
                "mini-app title must be 1..120 characters".to_string(),
            ));
        }
        validate_mini_app_html(&request.html)?;
        let rng = SystemRandom::new();
        let app_id = encode_b64(&random_bytes(&rng, 24)?);
        let instance_id = encode_b64(&random_bytes(&rng, 24)?);
        let now = crate::clock::unix_millis();
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        bot_record_on(&transaction, bot_account_id)?;
        account_on(&transaction, &request.recipient_account_id)?;
        blocks::ensure_reachable(&transaction, &request.recipient_account_id, bot_account_id)?;
        if !has_accepted_subscription(&transaction, bot_account_id, &request.recipient_account_id)?
        {
            return Err(BrokerError::SubscriptionRequired);
        }
        transaction
            .execute(
                "INSERT INTO mini_apps(app_id, bot_account_id, title, html, created_at, icon_mime_type, icon_data, icon_sha256) \
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
                params![app_id, bot_account_id, title, request.html, now, icon_mime, icon_data, icon_hash],
            )
            .map_err(storage_error)?;
        transaction.execute(
            "INSERT INTO mini_app_instances(instance_id, app_id, recipient_account_id, created_at, pinned_at, position) \
             VALUES (?1, ?2, ?3, ?4, ?5, (SELECT COALESCE(MAX(position), -1) + 1 FROM mini_app_instances WHERE recipient_account_id = ?3))",
            params![instance_id, app_id, request.recipient_account_id, now, request.pinned.then_some(now)],
        ).map_err(storage_error)?;
        transaction.commit().map_err(storage_error)?;
        Ok(MiniAppPublishResponse {
            app_id,
            url: format!("/mini-apps/{instance_id}"),
            instance_id,
            title: title.to_string(),
        })
    }

    pub fn list_mini_apps(&self, account_id: &str) -> Result<MiniAppListResponse, BrokerError> {
        let connection = self.connection();
        let mut statement = connection.prepare(include_str!("../../sql/queries/bots/available_mini_apps.sql")).map_err(storage_error)?;
        let instances = statement.query_map([account_id], |row| Ok(MiniAppSummary {
            instance_id: row.get(0)?, title: row.get(1)?, bot_account_id: row.get(2)?,
            created_at: row.get(3)?, pinned_at: row.get(4)?, icon_sha256: row.get(5)?, position: row.get(6)?,
        })).map_err(storage_error)?.collect::<Result<Vec<_>, _>>().map_err(storage_error)?;
        Ok(MiniAppListResponse { instances })
    }

    pub fn order_mini_apps(&self, account_id: &str, instance_ids: Vec<String>) -> Result<MiniAppListResponse, BrokerError> {
        let requested: HashSet<&str> = instance_ids.iter().map(String::as_str).collect();
        if instance_ids.len() > 1000 || requested.len() != instance_ids.len() {
            return Err(BrokerError::InvalidInput("mini-app order must contain at most 1000 unique instance ids".to_string()));
        }
        {
            let mut connection = self.connection();
            let transaction = connection.transaction().map_err(storage_error)?;
            let own_ids = {
                let mut statement = transaction.prepare(include_str!("../../sql/queries/bots/ordered_mini_app_ids.sql")).map_err(storage_error)?;
                statement.query_map([account_id], |row| row.get::<_, String>(0)).map_err(storage_error)?
                    .collect::<Result<Vec<_>, _>>().map_err(storage_error)?
            };
            let owned: HashSet<&str> = own_ids.iter().map(String::as_str).collect();
            if !requested.is_subset(&owned) { return Err(BrokerError::MiniAppNotFound); }
            let order = instance_ids.iter().chain(own_ids.iter().filter(|id| !requested.contains(id.as_str())));
            for (position, id) in order.enumerate() {
                transaction.execute("UPDATE mini_app_instances SET position = ?1 WHERE instance_id = ?2 AND recipient_account_id = ?3",
                    params![position as i64, id, account_id]).map_err(storage_error)?;
            }
            transaction.commit().map_err(storage_error)?;
        }
        self.list_mini_apps(account_id)
    }

    pub fn delete_mini_app_for_account(&self, account_id: &str, instance_id: &str) -> Result<MiniAppDeleteResponse, BrokerError> {
        // Cleanup remains available after unsubscribing; ownership is always required.
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        let app_id: String = transaction.query_row(
            "SELECT app_id FROM mini_app_instances WHERE instance_id = ?1 AND recipient_account_id = ?2",
            params![instance_id, account_id], |row| row.get(0),
        ).optional().map_err(storage_error)?.ok_or(BrokerError::MiniAppNotFound)?;
        transaction.execute("DELETE FROM mini_app_instances WHERE instance_id = ?1", [instance_id]).map_err(storage_error)?;
        transaction.execute("DELETE FROM mini_apps WHERE app_id = ?1 AND NOT EXISTS (SELECT 1 FROM mini_app_instances WHERE app_id = ?1)", [&app_id]).map_err(storage_error)?;
        transaction.commit().map_err(storage_error)?;
        Ok(MiniAppDeleteResponse { deleted_instance_id: instance_id.to_string() })
    }

    pub fn pin_mini_app(&self, account_id: &str, instance_id: &str, pinned: bool) -> Result<MiniAppSummary, BrokerError> {
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        let row: Option<(MiniAppSummary, String)> = transaction.query_row(
            "SELECT i.instance_id, a.title, a.bot_account_id, i.created_at, i.pinned_at, i.recipient_account_id, a.icon_sha256, i.position \
             FROM mini_app_instances i JOIN mini_apps a ON a.app_id = i.app_id WHERE i.instance_id = ?1",
            [instance_id], |row| Ok((MiniAppSummary {
                instance_id: row.get(0)?, title: row.get(1)?, bot_account_id: row.get(2)?,
                created_at: row.get(3)?, pinned_at: row.get(4)?, icon_sha256: row.get(6)?, position: row.get(7)?,
            }, row.get(5)?)),
        ).optional().map_err(storage_error)?;
        let (mut app, recipient) = row.ok_or(BrokerError::MiniAppNotFound)?;
        if recipient != account_id || !has_accepted_subscription(&transaction, account_id, &app.bot_account_id)? {
            return Err(BrokerError::MiniAppNotFound);
        }
        if pinned && app.pinned_at.is_none() {
            app.position = transaction.query_row(
                "SELECT COALESCE(MAX(position), -1) + 1 FROM mini_app_instances WHERE recipient_account_id = ?1",
                [account_id], |row| row.get(0),
            ).map_err(storage_error)?;
        }
        app.pinned_at = if pinned { Some(app.pinned_at.unwrap_or_else(crate::clock::unix_millis)) } else { None };
        transaction.execute("UPDATE mini_app_instances SET pinned_at = ?1, position = ?2 WHERE instance_id = ?3",
            params![app.pinned_at, app.position, instance_id]).map_err(storage_error)?;
        transaction.commit().map_err(storage_error)?;
        Ok(app)
    }

    pub fn mini_app_icon(&self, account_id: &str, instance_id: &str) -> Result<(String, Vec<u8>), BrokerError> {
        let connection = self.connection();
        let row: Option<(Option<String>, Option<Vec<u8>>, String, String)> = connection.query_row(
            "SELECT a.icon_mime_type, a.icon_data, a.bot_account_id, i.recipient_account_id \
             FROM mini_app_instances i JOIN mini_apps a ON a.app_id = i.app_id WHERE i.instance_id = ?1",
            [instance_id], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?)),
        ).optional().map_err(storage_error)?;
        let (mime, data, bot, recipient) = row.ok_or(BrokerError::MiniAppNotFound)?;
        if recipient != account_id || !has_accepted_subscription(&connection, account_id, &bot)? {
            return Err(BrokerError::MiniAppNotFound);
        }
        Ok((mime.ok_or(BrokerError::MiniAppNotFound)?, data.ok_or(BrokerError::MiniAppNotFound)?))
    }

    pub fn bot_update_mini_app(&self, bot_account_id: &str, instance_id: &str, request: MiniAppUpdateRequest) -> Result<MiniAppSummary, BrokerError> {
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        let (app_id, mut summary): (String, MiniAppSummary) = transaction.query_row(
            "SELECT i.app_id, a.title, i.created_at, i.pinned_at, a.icon_sha256, i.position \
             FROM mini_app_instances i JOIN mini_apps a ON a.app_id = i.app_id \
             WHERE i.instance_id = ?1 AND a.bot_account_id = ?2",
            params![instance_id, bot_account_id], |row| Ok((row.get(0)?, MiniAppSummary {
                instance_id: instance_id.to_string(), bot_account_id: bot_account_id.to_string(),
                title: row.get(1)?, created_at: row.get(2)?, pinned_at: row.get(3)?, icon_sha256: row.get(4)?, position: row.get(5)?,
            })),
        ).optional().map_err(storage_error)?.ok_or(BrokerError::MiniAppNotFound)?;
        if let Some(title) = request.title {
            let raw_title = title.unwrap_or_default();
            let title = raw_title.trim().to_string();
            if title.is_empty() || raw_title.chars().count() > 120 {
                return Err(BrokerError::InvalidInput("mini-app title must be 1..120 characters".to_string()));
            }
            transaction.execute("UPDATE mini_apps SET title = ?1 WHERE app_id = ?2", params![title, app_id]).map_err(storage_error)?;
            summary.title = title;
        }
        if let Some(icon) = request.icon {
            let (mime, data, hash) = validate_mini_app_icon(icon.as_ref())?;
            transaction.execute("UPDATE mini_apps SET icon_mime_type = ?1, icon_data = ?2, icon_sha256 = ?3 WHERE app_id = ?4", params![mime, data, hash, app_id]).map_err(storage_error)?;
            summary.icon_sha256 = hash;
        }
        if let Some(html) = request.html {
            let html = html.unwrap_or_default();
            validate_mini_app_html(&html)?;
            transaction.execute(
                "UPDATE mini_apps SET html = ?1 WHERE app_id = ?2", params![html, app_id],
            ).map_err(storage_error)?;
        }
        transaction.commit().map_err(storage_error)?;
        Ok(summary)
    }

    pub fn bot_delete_mini_app(&self, bot_account_id: &str, instance_id: &str) -> Result<MiniAppDeleteResponse, BrokerError> {
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        let app_id: String = transaction.query_row(
            "SELECT i.app_id FROM mini_app_instances i JOIN mini_apps a ON a.app_id = i.app_id \
             WHERE i.instance_id = ?1 AND a.bot_account_id = ?2", params![instance_id, bot_account_id], |row| row.get(0),
        ).optional().map_err(storage_error)?.ok_or(BrokerError::MiniAppNotFound)?;
        transaction.execute("DELETE FROM mini_app_instances WHERE instance_id = ?1", [instance_id]).map_err(storage_error)?;
        transaction.execute("DELETE FROM mini_apps WHERE app_id = ?1 AND NOT EXISTS (SELECT 1 FROM mini_app_instances WHERE app_id = ?1)", [&app_id]).map_err(storage_error)?;
        transaction.commit().map_err(storage_error)?;
        Ok(MiniAppDeleteResponse { deleted_instance_id: instance_id.to_string() })
    }

    pub fn bot_mini_app_state(
        &self,
        bot_account_id: &str,
        instance_id: &str,
    ) -> Result<MiniAppStateResponse, BrokerError> {
        let connection = self.connection();
        let (state_json, version): (String, i64) = connection
            .query_row(
                "SELECT i.state_json, i.state_version FROM mini_app_instances i \
             JOIN mini_apps a ON a.app_id = i.app_id \
             WHERE i.instance_id = ?1 AND a.bot_account_id = ?2",
                params![instance_id, bot_account_id],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .optional()
            .map_err(storage_error)?
            .ok_or(BrokerError::MiniAppNotFound)?;
        let state = serde_json::from_str(&state_json)
            .map_err(|error| BrokerError::Storage(error.to_string()))?;
        Ok(MiniAppStateResponse {
            instance_id: instance_id.to_string(),
            state,
            version,
        })
    }

    pub fn bot_set_mini_app_state(
        &self,
        bot_account_id: &str,
        instance_id: &str,
        update: MiniAppStateUpdateRequest,
    ) -> Result<MiniAppStateResponse, BrokerError> {
        const MAX_STATE_BYTES: usize = 64 * 1024;
        if !update.state.is_object() {
            return Err(BrokerError::InvalidInput(
                "mini-app state must be a JSON object".to_string(),
            ));
        }
        let state_json = serde_json::to_string(&update.state)
            .map_err(|error| BrokerError::InvalidInput(error.to_string()))?;
        if state_json.len() > MAX_STATE_BYTES {
            return Err(BrokerError::InvalidInput(
                "mini-app state exceeds 64 KiB".to_string(),
            ));
        }
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        let (version, recipient): (i64, String) = transaction
            .query_row(
                "SELECT i.state_version, i.recipient_account_id FROM mini_app_instances i \
             JOIN mini_apps a ON a.app_id = i.app_id \
             WHERE i.instance_id = ?1 AND a.bot_account_id = ?2",
                params![instance_id, bot_account_id],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .optional()
            .map_err(storage_error)?
            .ok_or(BrokerError::MiniAppNotFound)?;
        blocks::ensure_reachable(&transaction, &recipient, bot_account_id)?;
        if version != update.expected_version {
            return Err(BrokerError::MiniAppStateConflict);
        }
        transaction
            .execute(
                "UPDATE mini_app_instances SET state_json = ?1, state_version = state_version + 1 \
             WHERE instance_id = ?2 AND state_version = ?3",
                params![state_json, instance_id, version],
            )
            .map_err(storage_error)?;
        transaction.commit().map_err(storage_error)?;
        Ok(MiniAppStateResponse {
            instance_id: instance_id.to_string(),
            state: update.state,
            version: version + 1,
        })
    }

    pub fn mini_app_state_for_account(
        &self,
        account_id: &str,
        instance_id: &str,
    ) -> Result<MiniAppStateResponse, BrokerError> {
        let bot_account_id = self.mini_app_bot_for_account(account_id, instance_id)?;
        self.bot_mini_app_state(&bot_account_id, instance_id)
    }

    pub fn set_mini_app_state_for_account(
        &self,
        account_id: &str,
        instance_id: &str,
        update: MiniAppStateUpdateRequest,
    ) -> Result<MiniAppStateResponse, BrokerError> {
        let bot_account_id = self.mini_app_bot_for_account(account_id, instance_id)?;
        self.bot_set_mini_app_state(&bot_account_id, instance_id, update)
    }

    fn mini_app_bot_for_account(
        &self,
        account_id: &str,
        instance_id: &str,
    ) -> Result<String, BrokerError> {
        let connection = self.connection();
        let row: Option<(String, String)> = connection
            .query_row(
                "SELECT a.bot_account_id, i.recipient_account_id \
                 FROM mini_app_instances i JOIN mini_apps a ON a.app_id = i.app_id \
                 WHERE i.instance_id = ?1",
                [instance_id],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .optional()
            .map_err(storage_error)?;
        let Some((bot_account_id, recipient_account_id)) = row else {
            return Err(BrokerError::InvalidInput(
                "mini-app instance not found".to_string(),
            ));
        };
        if recipient_account_id != account_id
            || !has_accepted_subscription(&connection, account_id, &bot_account_id)?
        {
            return Err(BrokerError::InvalidInput(
                "mini-app instance not found".to_string(),
            ));
        }
        Ok(bot_account_id)
    }

    pub fn authorize_mini_app_launch(
        &self,
        account_id: &str,
        instance_id: &str,
    ) -> Result<bool, BrokerError> {
        let connection = self.connection();
        let row: Option<(String, String)> = connection
            .query_row(
                "SELECT a.bot_account_id, i.recipient_account_id \
             FROM mini_app_instances i JOIN mini_apps a ON a.app_id = i.app_id \
             WHERE i.instance_id = ?1",
                [instance_id],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .optional()
            .map_err(storage_error)?;
        let Some((bot_account_id, recipient_account_id)) = row else {
            return Ok(false);
        };
        if recipient_account_id != account_id {
            return Ok(false);
        }
        has_accepted_subscription(&connection, account_id, &bot_account_id)
    }

    /// Stores a recipient's event; returns it with the bot it is for, whose waiting
    /// `GET /v1/bot-api/mini-apps/events` the caller wakes.
    pub fn send_mini_app_event(
        &self,
        account_id: &str,
        instance_id: &str,
        request: MiniAppEventSendRequest,
    ) -> Result<(MiniAppEvent, String), BrokerError> {
        const MAX_EVENT_BYTES: usize = 16 * 1024;
        if request.event_id.is_empty() || request.event_id.len() > 128 || !request.event.is_object()
        {
            return Err(BrokerError::InvalidInput(
                "mini-app event id or payload is invalid".to_string(),
            ));
        }
        let event_json = serde_json::to_string(&request.event)
            .map_err(|error| BrokerError::InvalidInput(error.to_string()))?;
        if event_json.len() > MAX_EVENT_BYTES {
            return Err(BrokerError::InvalidInput(
                "mini-app event exceeds 16 KiB".to_string(),
            ));
        }
        let bot_account_id = self.mini_app_bot_for_account(account_id, instance_id)?;
        let connection = self.connection();
        // docs/protocol.md "Frozen accounts": nothing reaches a bot the admin froze.
        freeze::ensure_not_frozen(&connection, &bot_account_id)?;
        let now = crate::clock::unix_millis();
        let previous: Option<(String, String, String, i64)> = connection
            .query_row(
                "SELECT instance_id, sender_account_id, event_json, created_at \
                 FROM mini_app_events WHERE event_id = ?1",
                [&request.event_id],
                |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?)),
            )
            .optional()
            .map_err(storage_error)?;
        if let Some((old_instance, old_sender, old_event, created_at)) = previous {
            if old_instance != instance_id || old_sender != account_id || old_event != event_json {
                return Err(BrokerError::MiniAppEventConflict);
            }
            let event = MiniAppEvent {
                event_id: request.event_id,
                instance_id: instance_id.to_string(),
                sender_account_id: account_id.to_string(),
                event: request.event,
                created_at,
            };
            return Ok((event, bot_account_id));
        }
        connection
            .execute(
                "INSERT INTO mini_app_events(event_id, instance_id, bot_account_id, \
             sender_account_id, event_json, created_at) VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
                params![
                    request.event_id,
                    instance_id,
                    bot_account_id,
                    account_id,
                    event_json,
                    now
                ],
            )
            .map_err(storage_error)?;
        let event = MiniAppEvent {
            event_id: request.event_id,
            instance_id: instance_id.to_string(),
            sender_account_id: account_id.to_string(),
            event: request.event,
            created_at: now,
        };
        Ok((event, bot_account_id))
    }

    pub fn bot_mini_app_events(
        &self,
        bot_account_id: &str,
        instance_id: &str,
    ) -> Result<MiniAppEventsResponse, BrokerError> {
        let connection = self.connection();
        bot_record_on(&connection, bot_account_id)?;
        ensure_bot_mini_app_on(&connection, bot_account_id, instance_id)?;
        let mut statement = connection
            .prepare(
                "SELECT event_id, instance_id, sender_account_id, event_json, created_at \
             FROM mini_app_events WHERE bot_account_id = ?1 AND instance_id = ?2 \
             AND acked_at IS NULL ORDER BY created_at, event_id LIMIT 100",
            )
            .map_err(storage_error)?;
        let events = statement
            .query_map(params![bot_account_id, instance_id], mini_app_event_from_row)
            .map_err(storage_error)?
            .collect::<Result<Vec<_>, _>>()
            .map_err(storage_error)?;
        Ok(MiniAppEventsResponse { events })
    }

    pub fn bot_ack_mini_app_events(
        &self,
        bot_account_id: &str,
        instance_id: &str,
        request: MiniAppEventAckRequest,
    ) -> Result<MiniAppEventAckResponse, BrokerError> {
        if request.event_ids.len() > 100 {
            return Err(BrokerError::InvalidInput(
                "at most 100 mini-app events may be acknowledged".to_string(),
            ));
        }
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        bot_record_on(&transaction, bot_account_id)?;
        ensure_bot_mini_app_on(&transaction, bot_account_id, instance_id)?;
        let now = crate::clock::unix_millis();
        let mut acked_event_ids = Vec::new();
        for event_id in request.event_ids {
            let changed = transaction
                .execute(
                    "UPDATE mini_app_events SET acked_at = ?1 WHERE event_id = ?2 \
                 AND bot_account_id = ?3 AND instance_id = ?4 AND acked_at IS NULL",
                    params![now, event_id, bot_account_id, instance_id],
                )
                .map_err(storage_error)?;
            if changed > 0 {
                acked_event_ids.push(event_id);
            }
        }
        transaction.commit().map_err(storage_error)?;
        Ok(MiniAppEventAckResponse { acked_event_ids })
    }

    /// The pending events of every instance the bot owns, oldest first.
    pub fn bot_mini_app_event_stream(
        &self,
        bot_account_id: &str,
        limit: usize,
    ) -> Result<MiniAppEventsResponse, BrokerError> {
        let connection = self.connection();
        bot_record_on(&connection, bot_account_id)?;
        let mut statement = connection
            .prepare(include_str!("../../sql/queries/bots/pending_mini_app_events.sql"))
            .map_err(storage_error)?;
        let events = statement
            .query_map(params![bot_account_id, limit as i64], mini_app_event_from_row)
            .map_err(storage_error)?
            .collect::<Result<Vec<_>, _>>()
            .map_err(storage_error)?;
        Ok(MiniAppEventsResponse { events })
    }

    /// Acknowledges (instance, event) pairs across instances. A pair of an instance the bot does
    /// not own, an unknown or an already acknowledged event is skipped, not an error: the answer
    /// lists exactly the pairs this call acknowledged, in request order.
    pub fn bot_ack_mini_app_event_stream(
        &self,
        bot_account_id: &str,
        request: MiniAppEventStreamAckRequest,
    ) -> Result<MiniAppEventStreamAckResponse, BrokerError> {
        if request.acks.len() > MINI_APP_EVENT_STREAM_MAX {
            return Err(BrokerError::InvalidInput(
                "at most 100 mini-app events may be acknowledged".to_string(),
            ));
        }
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        bot_record_on(&transaction, bot_account_id)?;
        let now = crate::clock::unix_millis();
        let mut acked = Vec::new();
        for key in request.acks {
            let changed = transaction
                .execute(
                    include_str!("../../sql/queries/bots/ack_mini_app_event.sql"),
                    params![now, bot_account_id, key.instance_id, key.event_id],
                )
                .map_err(storage_error)?;
            if changed > 0 {
                acked.push(key);
            }
        }
        transaction.commit().map_err(storage_error)?;
        Ok(MiniAppEventStreamAckResponse { acked })
    }

    pub fn mini_app_document(&self, instance_id: &str) -> Result<String, BrokerError> {
        let connection = self.connection();
        connection
            .query_row(
                "SELECT a.html FROM mini_app_instances i \
             JOIN mini_apps a ON a.app_id = i.app_id WHERE i.instance_id = ?1",
                [instance_id],
                |row| row.get(0),
            )
            .optional()
            .map_err(storage_error)?
            .ok_or_else(|| BrokerError::InvalidInput("mini-app instance not found".to_string()))
    }

    pub fn bot_send_message(
        &self,
        bot_account_id: &str,
        request: BotSendRequest,
    ) -> Result<(SendMessageResponse, MessageEnvelope), BrokerError> {
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        let sent = self.bot_send_on(&transaction, bot_account_id, request)?;
        transaction.commit().map_err(storage_error)?;
        Ok(sent)
    }

    /// Seals, signs and stores a server-trusted bot's message within the caller's transaction,
    /// which the caller commits.
    fn bot_send_on(
        &self,
        connection: &Connection,
        bot_account_id: &str,
        request: BotSendRequest,
    ) -> Result<(SendMessageResponse, MessageEnvelope), BrokerError> {
        let plaintext = decode_b64(&request.plaintext_b64)?;
        let envelope = Self::bot_seal_on(
            connection,
            bot_account_id,
            &request.recipient_account_id,
            &plaintext,
            request.push_behavior,
            request.push_image_url,
        )?;
        let response =
            self.store_verified_message_on(connection, envelope.clone(), None, false, None)?;
        Ok((response, envelope))
    }

    /// An envelope of `plaintext` from the bot to an account that added it, sealed and signed but
    /// not stored.
    fn bot_seal_on(
        connection: &Connection,
        bot_account_id: &str,
        recipient_account_id: &str,
        plaintext: &[u8],
        push_behavior: Option<PushBehavior>,
        push_image_url: Option<String>,
    ) -> Result<MessageEnvelope, BrokerError> {
        let master_key = bot_crypto::master_key_from_env()?;
        let rng = SystemRandom::new();
        let bot = bot_record_on(connection, bot_account_id)?;
        let recipient = account_on(connection, recipient_account_id)?;
        blocks::ensure_reachable(connection, recipient_account_id, bot_account_id)?;
        if !has_accepted_subscription(connection, bot_account_id, recipient_account_id)? {
            return Err(BrokerError::SubscriptionRequired);
        }
        let mut ed_seed_bytes = bot_crypto::open_secret(
            &master_key,
            &bot.ed_seed_ciphertext,
            &bot.ed_seed_nonce,
            bot_account_id.as_bytes(),
        )?;
        let mut ed_seed: [u8; 32] = ed_seed_bytes
            .as_slice()
            .try_into()
            .map_err(|_| BrokerError::Storage("corrupt bot signing key".to_string()))?;
        ed_seed_bytes.zeroize();
        // The broker holds a server-trusted bot's plaintext, so it sets the deletion keys itself.
        let keys = deletion::deletion_keys_from_plaintext(plaintext);
        // docs/protocol.md "Envelope v2": the header first, since the ciphertext is bound to it.
        let mut envelope = MessageEnvelope {
            version: Some(crate::protocol::ENVELOPE_VERSION.to_string()),
            message_id: encode_b64(&random_bytes(&rng, 16)?),
            sender_account_id: bot_account_id.to_string(),
            sender_device_id: bot.bot_device_id,
            recipient_account_id: recipient_account_id.to_string(),
            sent_at: crate::clock::unix_millis(),
            accepted_at_ms: None,
            chat_id: None,
            nonce: encode_b64(&random_bytes(&rng, 12)?),
            ciphertext: String::new(),
            envelope_signature: String::new(),
            push_behavior,
            push_preview: None,
            push_image_url,
            server_sequence: None,
            delegated_by: None,
            client_message_id: keys.client_message_id,
            target_client_message_id: keys.target_client_message_id,
            thread_root_id: keys.thread_root_id,
            file_ids: keys.file_ids,
            supersede: keys.supersede,
        };
        envelope.ciphertext = bot_crypto::seal_envelope_ciphertext(
            &envelope,
            &recipient.encryption_public_key,
            plaintext,
            &rng,
        )?;
        envelope.envelope_signature =
            bot_crypto::sign_ed25519(&ed_seed, canonical_message(&envelope).as_bytes())?;
        ed_seed.zeroize();
        Ok(envelope)
    }

    /// The invite of a call the bot places (docs/protocol.md "Calls"), and its key.
    pub fn bot_call_invite(
        &self,
        bot_account_id: &str,
        recipient_account_id: &str,
        call_id: &str,
        media: &str,
    ) -> Result<(MessageEnvelope, String), BrokerError> {
        let key = encode_b64(&random_bytes(&SystemRandom::new(), 32)?);
        let plaintext = serde_json::to_vec(&CallInvitePayload {
            version: PROTOCOL_VERSION,
            kind: CALL_INVITE_KIND,
            call_id,
            media,
            key: &key,
        })
        .map_err(|error| BrokerError::Storage(error.to_string()))?;
        let envelope = Self::bot_seal_on(
            &self.connection(),
            bot_account_id,
            recipient_account_id,
            &plaintext,
            None,
            None,
        )?;
        Ok((envelope, key))
    }

    /// Whether the account is a server-trusted bot, whose keys the server holds.
    pub fn holds_keys(&self, account_id: &str) -> bool {
        bot_record_on(&self.connection(), account_id).is_ok()
    }

    /// The key of a call to the bot, opened from its invite: it must name this call.
    pub fn bot_call_key(
        &self,
        bot_account_id: &str,
        call_id: &str,
        invite: &MessageEnvelope,
    ) -> Result<String, BrokerError> {
        let master_key = bot_crypto::master_key_from_env()?;
        let bot = bot_record_on(&self.connection(), bot_account_id)?;
        let mut x_secret_bytes = bot_crypto::open_secret(
            &master_key,
            &bot.x_secret_ciphertext,
            &bot.x_secret_nonce,
            bot_account_id.as_bytes(),
        )?;
        let mut x_secret: [u8; 32] = x_secret_bytes
            .as_slice()
            .try_into()
            .map_err(|_| BrokerError::Storage("corrupt bot encryption key".to_string()))?;
        x_secret_bytes.zeroize();
        let plaintext = bot_crypto::decrypt_envelope(&x_secret, invite);
        x_secret.zeroize();
        // An invite that does not open is a bad signature.
        let plaintext = plaintext.map_err(|_| BrokerError::Crypto(CryptoError::InvalidSignature))?;
        let payload: serde_json::Value = serde_json::from_slice(&plaintext)
            .map_err(|_| BrokerError::InvalidInput("the call invite is not a call".to_string()))?;
        match (
            payload.get("kind").and_then(|kind| kind.as_str()),
            payload.get("call_id").and_then(|id| id.as_str()),
            payload.get("key").and_then(|key| key.as_str()),
        ) {
            (Some(CALL_INVITE_KIND), Some(id), Some(key)) if id == call_id => Ok(key.to_string()),
            _ => Err(BrokerError::InvalidInput(
                "the call invite is not for this call".to_string(),
            )),
        }
    }

    pub fn bot_pending_updates(
        &self,
        bot_account_id: &str,
    ) -> Result<BotUpdatesResponse, BrokerError> {
        let master_key = bot_crypto::master_key_from_env()?;
        let connection = self.connection();
        let bot = bot_record_on(&connection, bot_account_id)?;
        let mut x_secret_bytes = bot_crypto::open_secret(
            &master_key,
            &bot.x_secret_ciphertext,
            &bot.x_secret_nonce,
            bot_account_id.as_bytes(),
        )?;
        let mut x_secret: [u8; 32] = x_secret_bytes
            .as_slice()
            .try_into()
            .map_err(|_| BrokerError::Storage("corrupt bot encryption key".to_string()))?;
        x_secret_bytes.zeroize();
        let mut statement = connection
            .prepare(queries::BOT_UPDATES)
            .map_err(storage_error)?;
        let rows = statement
            .query_map(params![bot_account_id, bot.bot_device_id], |row| {
                Ok((
                    row.get::<_, String>(0)?,
                    row.get::<_, String>(1)?,
                    row.get::<_, String>(2)?,
                    row.get::<_, Option<String>>(3)?,
                    row.get::<_, i64>(4)?,
                    row.get::<_, String>(5)?,
                    row.get::<_, String>(6)?,
                    push_behavior_from_db(row.get::<_, Option<String>>(7)?),
                    row.get::<_, Option<String>>(8)?,
                    row.get::<_, Option<String>>(9)?,
                    row.get::<_, i64>(10)?,
                    row.get::<_, Option<String>>(11)?,
                    row.get::<_, Option<String>>(12)?,
                ))
            })
            .map_err(storage_error)?;
        let mut updates = Vec::new();
        for row in rows {
            let (
                message_id,
                sender_account_id,
                sender_device_id,
                sender_display_name,
                sent_at,
                nonce,
                ciphertext,
                push_behavior,
                push_preview,
                push_image_url,
                accepted_at_ms,
                version,
                chat_id,
            ) = row.map_err(storage_error)?;
            // docs/protocol.md "Envelope v2": the header is part of what opens it, the bot being
            // its recipient.
            let sealed = MessageEnvelope {
                version,
                message_id: message_id.clone(),
                sender_account_id: sender_account_id.clone(),
                sender_device_id: sender_device_id.clone(),
                recipient_account_id: bot_account_id.to_string(),
                sent_at,
                nonce,
                ciphertext,
                envelope_signature: String::new(),
                push_behavior: None,
                push_preview: None,
                push_image_url: None,
                server_sequence: None,
                delegated_by: None,
                accepted_at_ms: None,
                chat_id,
                client_message_id: None,
                target_client_message_id: None,
                thread_root_id: None,
                file_ids: None,
                supersede: None,
            };
            let Ok(plaintext) = bot_crypto::decrypt_envelope(&x_secret, &sealed) else {
                continue;
            };
            updates.push(BotUpdate {
                message_id,
                sender_account_id,
                sender_device_id,
                sender_display_name,
                sent_at: epoch_ms(sent_at),
                accepted_at_ms,
                plaintext_b64: encode_b64(&plaintext),
                push_behavior,
                push_preview,
                push_image_url,
            });
        }
        x_secret.zeroize();
        let cursor = updates.last().map(|update| update.message_id.clone());
        Ok(BotUpdatesResponse { updates, cursor })
    }

    pub fn bot_ack(
        &self,
        bot_account_id: &str,
        message_ids: Vec<String>,
    ) -> Result<AckResponse, BrokerError> {
        let device_id = bot_record_on(&self.connection(), bot_account_id)?.bot_device_id;
        self.ack_inbox(bot_account_id, &device_id, message_ids)
    }

    pub fn bot_broadcast(
        &self,
        bot_account_id: &str,
        request: BotBroadcastRequest,
    ) -> Result<
        (Vec<(SendMessageResponse, MessageEnvelope)>, Vec<String>, Vec<String>),
        BrokerError,
    > {
        let subscribers = {
            let connection = self.connection();
            bot_record_on(&connection, bot_account_id)?;
            let mut statement = connection
                .prepare(
                    "SELECT CASE WHEN account_a = ?1 THEN account_b ELSE account_a END
                     FROM subscriptions
                     WHERE state = 'accepted' AND (account_a = ?1 OR account_b = ?1)
                     ORDER BY 1",
                )
                .map_err(storage_error)?;
            statement
                .query_map([bot_account_id], |row| row.get::<_, String>(0))
                .map_err(storage_error)?
                .collect::<Result<Vec<_>, _>>()
                .map_err(storage_error)?
        };
        if subscribers.len() > BOT_BROADCAST_MAX_RECIPIENTS {
            return Err(BrokerError::InvalidInput(format!(
                "broadcast audience {} exceeds the {} recipient limit for fan-out",
                subscribers.len(),
                BOT_BROADCAST_MAX_RECIPIENTS
            )));
        }
        let mut sent = Vec::with_capacity(subscribers.len());
        let mut blocked = Vec::new();
        let mut frozen = Vec::new();
        for recipient_account_id in subscribers {
            match self.bot_send_message(
                bot_account_id,
                BotSendRequest {
                    recipient_account_id: recipient_account_id.clone(),
                    plaintext_b64: request.plaintext_b64.clone(),
                    push_behavior: request.push_behavior.clone(),
                    push_preview: request.push_preview.clone(),
                    push_image_url: request.push_image_url.clone(),
                },
            ) {
                Ok(result) => sent.push(result),
                Err(BrokerError::SubscriptionRequired | BrokerError::AccountNotFound) => {}
                // docs/protocol.md "Blocking": the broadcast skips whoever blocks the bot and says so.
                Err(BrokerError::Blocked) => blocked.push(recipient_account_id),
                // docs/protocol.md "Frozen accounts": and whoever the admin froze.
                Err(BrokerError::AccountFrozen(_)) => frozen.push(recipient_account_id),
                Err(error) => return Err(error),
            }
        }
        Ok((sent, blocked, frozen))
    }

    pub fn admin_delete_message(
        &self,
        message_id: &str,
    ) -> Result<AdminDeleteMessageResponse, BrokerError> {
        let removed = self
            .connection()
            .execute(
                "DELETE FROM encrypted_messages WHERE message_id = ?1",
                [message_id],
            )
            .map_err(storage_error)?
            > 0;
        Ok(AdminDeleteMessageResponse {
            message_id: message_id.to_string(),
            removed,
        })
    }

    pub fn admin_delete_chat_messages(
        &self,
        account_a: &str,
        account_b: &str,
    ) -> Result<AdminDeleteChatMessagesResponse, BrokerError> {
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        ensure_account_exists(&transaction, account_a)?;
        ensure_account_exists(&transaction, account_b)?;
        let mut statement = transaction
            .prepare(
                "SELECT message_id FROM encrypted_messages
                 WHERE (?1 = ?2 AND sender_account_id = ?1 AND recipient_account_id = ?1)
                    OR (?1 <> ?2 AND (
                        (sender_account_id = ?1 AND recipient_account_id = ?2)
                        OR (sender_account_id = ?2 AND recipient_account_id = ?1)
                    ))
                 ORDER BY server_sequence",
            )
            .map_err(storage_error)?;
        let removed_message_ids = statement
            .query_map(params![account_a, account_b], |row| row.get::<_, String>(0))
            .map_err(storage_error)?
            .collect::<Result<Vec<_>, _>>()
            .map_err(storage_error)?;
        drop(statement);
        transaction
            .execute(
                "DELETE FROM encrypted_messages
                 WHERE (?1 = ?2 AND sender_account_id = ?1 AND recipient_account_id = ?1)
                    OR (?1 <> ?2 AND (
                        (sender_account_id = ?1 AND recipient_account_id = ?2)
                        OR (sender_account_id = ?2 AND recipient_account_id = ?1)
                    ))",
                params![account_a, account_b],
            )
            .map_err(storage_error)?;
        transaction.commit().map_err(storage_error)?;
        Ok(AdminDeleteChatMessagesResponse {
            account_a: account_a.to_string(),
            account_b: account_b.to_string(),
            removed_message_ids,
        })
    }

    fn store_verified_message(
        &self,
        transaction: Transaction<'_>,
        envelope: MessageEnvelope,
        delegated_by: Option<&str>,
        is_saved: bool,
    ) -> Result<SendMessageResponse, BrokerError> {
        let response =
            self.store_verified_message_on(&transaction, envelope, delegated_by, is_saved, None)?;
        transaction.commit().map_err(storage_error)?;
        Ok(response)
    }

    /// Stores a verified envelope within the caller's transaction, which the caller commits.
    /// `chat_id` is the broker's: "we" for a copy of a We message, `None` for a direct message.
    fn store_verified_message_on(
        &self,
        transaction: &Connection,
        mut envelope: MessageEnvelope,
        delegated_by: Option<&str>,
        is_saved: bool,
        chat_id: Option<&str>,
    ) -> Result<SendMessageResponse, BrokerError> {
        // Transport order and delegation are attested by the broker and never accepted from a
        // sender; the chat is the one the route checked against the sender's signed `chat_id`.
        envelope.server_sequence = None;
        envelope.accepted_at_ms = None;
        envelope.delegated_by = delegated_by.map(str::to_string);
        envelope.chat_id = chat_id.map(str::to_string);
        // docs/protocol.md "Messages": push_preview is retired. An older sender's is discarded: it
        // is neither stored nor pushed nor handed out.
        envelope.push_preview = None;
        validate_envelope(&envelope)?;
        // docs/protocol.md "What a push carries": the recipient's phone fetches a push picture by
        // itself, so the broker keeps one only from a server-trusted bot, whose sending it runs.
        if envelope.push_image_url.is_some()
            && !wipes::is_server_trusted(transaction, &envelope.sender_account_id)?
        {
            envelope.push_image_url = None;
        }
        if let Some(existing) = message_on(transaction, &envelope.message_id)? {
            let existing_saved: bool = transaction
                .query_row(
                    "SELECT is_saved FROM encrypted_messages WHERE message_id = ?1",
                    [&envelope.message_id],
                    |row| row.get(0),
                )
                .map_err(storage_error)?;
            // The deletion keys only help find the copies and threads: a retry that adds or changes
            // them is the same message, and the stored keys stay. The signature too (docs/protocol.md
            // "Retired keys"): a device that took new keys signs its outbox again, and the new
            // signature was checked before this; the stored envelope stays as it was.
            let retried = MessageEnvelope {
                client_message_id: None,
                target_client_message_id: None,
                thread_root_id: None,
                file_ids: None,
                supersede: None,
                envelope_signature: existing.envelope.envelope_signature.clone(),
                ..envelope.clone()
            };
            if existing.envelope != retried || existing_saved != is_saved {
                return Err(BrokerError::MessageConflict);
            }
            return Ok(SendMessageResponse {
                message_id: envelope.message_id.clone(),
                delivered_device_ids: delivery_device_ids(transaction, &envelope.message_id)?,
                server_sequence: existing.server_sequence,
                accepted_at_ms: existing.accepted_at_ms,
            });
        }

        let server_sequence = transaction
            .query_row(
                "SELECT COALESCE(MAX(server_sequence), 0) + 1 FROM encrypted_messages",
                [],
                |row| row.get::<_, i64>(0),
            )
            .map_err(storage_error)?;
        let accepted_at = crate::clock::unix_millis();
        transaction
            .execute(
                "INSERT INTO encrypted_messages (
                    message_id, sender_account_id, sender_device_id, recipient_account_id,
                    sent_at, server_sequence, nonce, ciphertext, envelope_signature,
                    push_behavior, push_preview, push_image_url, accepted_at, delegated_by, is_saved,
                    chat_id, client_message_id, target_client_message_id, thread_root_id,
                    envelope_version, supersede
                 ) VALUES (
                    ?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18,
                    ?19, ?20, ?21
                 )",
                params![
                    envelope.message_id,
                    envelope.sender_account_id,
                    envelope.sender_device_id,
                    envelope.recipient_account_id,
                    envelope.sent_at,
                    server_sequence,
                    envelope.nonce,
                    envelope.ciphertext,
                    envelope.envelope_signature,
                    push_behavior_to_db(envelope.push_behavior.as_ref()),
                    envelope.push_preview,
                    envelope.push_image_url,
                    accepted_at,
                    envelope.delegated_by,
                    is_saved,
                    envelope.chat_id,
                    envelope.client_message_id,
                    envelope.target_client_message_id,
                    envelope.thread_root_id,
                    envelope.version,
                    envelope.supersede,
                ],
            )
            .map_err(storage_error)?;

        // docs/protocol.md "Messages", `supersede`: the earlier envelopes this one replaces go, with
        // their pending deliveries (device_deliveries cascades). An envelope of the same message
        // without the hint — a reaction, an edit, a live location's stop — is never taken.
        if let (Some(supersede), Some(target)) =
            (&envelope.supersede, &envelope.target_client_message_id)
        {
            transaction
                .execute(
                    queries::DELETE_SUPERSEDED,
                    params![
                        envelope.sender_account_id,
                        envelope.recipient_account_id,
                        envelope.chat_id,
                        target,
                        supersede,
                        envelope.message_id,
                        is_saved,
                    ],
                )
                .map_err(storage_error)?;
        }

        // docs/protocol.md "Orphan files": which files this envelope points at, for the ids the
        // broker holds a file for; unknown ids are skipped.
        for file_id in envelope.file_ids.iter().flatten() {
            transaction
                .execute(queries::RECORD_FILE_REF, params![file_id, envelope.message_id])
                .map_err(storage_error)?;
        }

        // A self-sync copy skips the device that wrote it. A delegated copy was written by a device
        // of another account, so every device of the granting account receives it.
        let skips_sender_device = envelope.is_self_sync() && envelope.delegated_by.is_none();
        let mut statement = transaction
            .prepare(
                "SELECT device_id FROM devices
                 WHERE account_id = ?1 AND active = 1 AND dormant_since IS NULL
                   AND (?2 = 0 OR device_id <> ?3)
                 ORDER BY device_id",
            )
            .map_err(storage_error)?;
        let delivered_device_ids = statement
            .query_map(
                params![
                    envelope.recipient_account_id,
                    if skips_sender_device { 1 } else { 0 },
                    envelope.sender_device_id,
                ],
                |row| row.get::<_, String>(0),
            )
            .map_err(storage_error)?
            .collect::<Result<Vec<_>, _>>()
            .map_err(storage_error)?;
        drop(statement);
        for device_id in &delivered_device_ids {
            transaction
                .execute(
                    "INSERT INTO device_deliveries (
                        delivery_id, message_id, account_id, device_id, state, created_at, acked_at
                     ) VALUES (?1, ?2, ?3, ?4, 'pending', ?5, NULL)",
                    params![
                        format!("{}:{device_id}", envelope.message_id),
                        envelope.message_id,
                        envelope.recipient_account_id,
                        device_id,
                        accepted_at,
                    ],
                )
                .map_err(storage_error)?;
        }
        prune_history(transaction, &envelope.recipient_account_id, self.history_limit)?;
        Ok(SendMessageResponse {
            message_id: envelope.message_id,
            delivered_device_ids,
            server_sequence,
            accepted_at_ms: accepted_at,
        })
    }

    fn connection(&self) -> MutexGuard<'_, Connection> {
        self.db
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    #[cfg(test)]
    pub(crate) fn first_contact_bundle_code(&self) -> Option<String> {
        self.connection()
            .query_row(
                "SELECT code FROM contact_bundles ORDER BY created_at, code LIMIT 1",
                [],
                |row| row.get(0),
            )
            .optional()
            .ok()
            .flatten()
    }

    #[cfg(test)]
    pub(crate) fn set_history_limit(&mut self, limit: usize) {
        self.history_limit = limit;
    }

    #[cfg(test)]
    pub(crate) fn foreign_keys_enabled(&self) -> bool {
        self.connection()
            .query_row("PRAGMA foreign_keys", [], |row| row.get::<_, bool>(0))
            .unwrap_or(false)
    }
}

impl Default for Broker {
    fn default() -> Self {
        Self::new()
    }
}

/// `PRAGMA user_version = N`: the schema this broker brings a database to.
const SET_USER_VERSION: &str = include_str!("../../sql/runtime/set_user_version.sql");

/// The migrations only go forward. An older broker would run on a newer database and then write its
/// own, lower number into it, and the next update would repeat migrations that were already done.
fn refuse_newer_database(connection: &Connection) -> Result<(), BrokerError> {
    let known: i64 = SET_USER_VERSION
        .rsplit('=')
        .next()
        .and_then(|value| value.trim().trim_end_matches(';').parse().ok())
        .expect("set_user_version.sql sets a number");
    let found: i64 = connection
        .query_row("PRAGMA user_version", [], |row| row.get(0))
        .map_err(storage_error)?;
    if found > known {
        return Err(BrokerError::Storage(format!(
            "the database has schema {found} and this broker knows only {known}: run the broker that \
             made it, or restore a backup from before the update"
        )));
    }
    Ok(())
}

fn configure_connection(connection: &Connection, persistent: bool) -> Result<(), BrokerError> {
    refuse_newer_database(connection)?;
    connection
        .busy_timeout(Duration::from_secs(5))
        .map_err(storage_error)?;
    connection
        .execute_batch("PRAGMA foreign_keys = ON; PRAGMA synchronous = NORMAL;")
        .map_err(storage_error)?;
    if persistent {
        connection
            .execute_batch("PRAGMA journal_mode = WAL;")
            .map_err(storage_error)?;
    }
    connection
        .execute_batch(queries::SCHEMA)
        .map_err(storage_error)?;
    ensure_account_profile_columns(connection)?;
    ensure_message_sequence_column(connection)?;
    ensure_column(
        connection,
        "encrypted_messages",
        "push_behavior",
        queries::ADD_PUSH_BEHAVIOR,
    )?;
    ensure_column(
        connection,
        "encrypted_messages",
        "push_preview",
        queries::ADD_PUSH_PREVIEW,
    )?;
    ensure_column(
        connection,
        "encrypted_messages",
        "push_image_url",
        queries::ADD_PUSH_IMAGE_URL,
    )?;
    ensure_column(
        connection,
        "encrypted_messages",
        "accepted_at",
        queries::ADD_ACCEPTED_AT,
    )?;
    ensure_column(
        connection,
        "encrypted_messages",
        "delegated_by",
        queries::ADD_DELEGATED_BY,
    )?;
    ensure_column(connection, "accounts", "kind", queries::ADD_ACCOUNT_KIND)?;
    ensure_column(
        connection,
        "devices",
        "last_seen_at",
        queries::ADD_DEVICE_LAST_SEEN,
    )?;
    ensure_column(
        connection,
        "devices",
        "dormant_since",
        queries::ADD_DEVICE_DORMANT_SINCE,
    )?;
    ensure_column(
        connection,
        "roster_entries",
        "deleted_at",
        queries::ADD_ROSTER_DELETED_AT,
    )?;
    ensure_column(connection, "mini_app_instances", "pinned_at", include_str!("../../sql/migrations/0012_add_mini_app_pinned_at.sql"))?;
    ensure_column(connection, "mini_apps", "icon_mime_type", include_str!("../../sql/migrations/0013_add_mini_app_icon_mime_type.sql"))?;
    ensure_column(connection, "mini_apps", "icon_data", include_str!("../../sql/migrations/0013_add_mini_app_icon_data.sql"))?;
    ensure_column(connection, "mini_apps", "icon_sha256", include_str!("../../sql/migrations/0013_add_mini_app_icon_sha256.sql"))?;
    ensure_column(connection, "mini_app_instances", "position", include_str!("../../sql/migrations/0014_add_mini_app_position.sql"))?;
    connection
        .execute_batch(queries::INDEXES)
        .map_err(storage_error)?;
    let version: i64 = connection.query_row("PRAGMA user_version", [], |row| row.get(0)).map_err(storage_error)?;
    if version < 15 {
        connection.execute_batch(include_str!("../../sql/migrations/0015_message_timestamps_ms.sql")).map_err(storage_error)?;
    }
    ensure_column(
        connection,
        "encrypted_messages",
        "is_saved",
        include_str!("../../sql/migrations/0016_saved_messages_and_files.sql"),
    )?;
    if version < 17 {
        connection
            .execute_batch(include_str!(
                "../../sql/migrations/0017_fcm_push_tokens.sql"
            ))
            .map_err(storage_error)?;
    }
    if version < 18 {
        connection
            .execute_batch(queries::ADD_WE_MEMBERS)
            .map_err(storage_error)?;
    }
    if version < 19 {
        connection
            .execute_batch(queries::ADD_AVATAR_VIDEOS)
            .map_err(storage_error)?;
    }
    if version < 20 {
        connection
            .execute_batch(queries::ADD_DELETED_ACCOUNTS)
            .map_err(storage_error)?;
    }
    ensure_column(
        connection,
        "encrypted_messages",
        "chat_id",
        queries::ADD_MESSAGE_CHAT_ID,
    )?;
    ensure_column(
        connection,
        "encrypted_messages",
        "client_message_id",
        queries::ADD_MESSAGE_DELETE_KEYS,
    )?;
    ensure_column(
        connection,
        "encrypted_messages",
        "thread_root_id",
        queries::ADD_MESSAGE_THREAD_KEY,
    )?;
    ensure_column(
        connection,
        "encrypted_files",
        "chat_id",
        queries::ADD_WE_FILES,
    )?;
    // Also for a database made from schema.sql, which has the columns and skips the migration.
    connection
        .execute_batch(queries::MESSAGE_DELETE_INDEXES)
        .map_err(storage_error)?;
    if version < 23 {
        connection
            .execute_batch(queries::ADD_VOIP_TOKENS)
            .map_err(storage_error)?;
    }
    if version < 24 {
        connection
            .execute_batch(queries::ADD_CHAT_READ_STATE)
            .map_err(storage_error)?;
    }
    if version < 25 {
        connection
            .execute_batch(queries::ADD_INVITES_AND_CIRCLES)
            .map_err(storage_error)?;
    }
    // After every `version < N` step: this migration writes user_version itself, and read before them it
    // would make all of them look done on an older database. A database made from schema.sql has the
    // columns and skips it.
    ensure_column(
        connection,
        "accounts",
        "key_bundle_version",
        queries::ADD_KEY_BUNDLE_V2,
    )?;
    // Schema 27, after 26 for the same reason.
    ensure_column(
        connection,
        "encrypted_files",
        "refs_tracked",
        queries::ADD_SECURITY,
    )?;
    // Schema 28: like 0026 and 0027, it writes user_version itself, so it comes after them.
    ensure_column(
        connection,
        "accounts",
        "accepts_calls",
        queries::ADD_ACCEPTS_CALLS,
    )?;
    // Schema 29 (docs/protocol.md "Frozen accounts"), after 28 for the same reason.
    ensure_column(
        connection,
        "accounts",
        "frozen_at",
        queries::ADD_ACCOUNT_FREEZE,
    )?;
    ensure_column(
        connection,
        "reports",
        "resolution_action",
        queries::ADD_REPORT_RESOLUTION_ACTION,
    )?;
    // Schema 30 (docs/protocol.md "Envelope v2"), after 29 for the same reason.
    ensure_column(
        connection,
        "encrypted_messages",
        "envelope_version",
        queries::ADD_ENVELOPE_V2,
    )?;
    ensure_column(
        connection,
        "chat_banners",
        "envelope_version",
        queries::ADD_BANNER_ENVELOPE_VERSION,
    )?;
    // Schema 31 (docs/protocol.md "Messages", `supersede`), after 30 for the same reason.
    ensure_column(
        connection,
        "encrypted_messages",
        "supersede",
        queries::ADD_SUPERSEDE,
    )?;
    // Schema 32 (docs/protocol.md "Key rotation and device keys"): guarded by its column, not by the
    // version, so a database that reached 33 (groups) before it still gets it.
    ensure_column(
        connection,
        "accounts",
        "key_generation",
        queries::ADD_KEY_ROTATION,
    )?;
    // Schema 33 (docs/protocol.md "Groups"): new tables and a view, every statement `IF NOT
    // EXISTS`, so it runs on every start and needs no guard.
    connection
        .execute_batch(queries::ADD_GROUPS)
        .map_err(storage_error)?;
    // Schema 34 (docs/protocol.md "We's signed member list"): the same, new tables and a view.
    connection
        .execute_batch(queries::ADD_WE_DOCUMENTS)
        .map_err(storage_error)?;
    // Schema 35 (docs/protocol.md "Notification sounds"): guarded by its column, as 32 is.
    ensure_column(
        connection,
        "accounts",
        "notification_sound",
        queries::ADD_NOTIFICATION_SOUND,
    )?;
    // Schema 36 (docs/protocol.md "Technical accounts"): guarded by its column, as 35 is.
    ensure_column(
        connection,
        "accounts",
        "technical_at",
        queries::ADD_TECHNICAL_ACCOUNTS,
    )?;
    // Schema 37 (docs/protocol.md "System messages"): new tables, every statement `IF NOT EXISTS`.
    connection
        .execute_batch(queries::ADD_SYSTEM_MESSAGES)
        .map_err(storage_error)?;
    // Schema 40 (docs/protocol.md "App lock interval", the per-device exemption): guarded by its
    // column, as 36 is.
    ensure_column(
        connection,
        "devices",
        "app_lock_exempt",
        queries::ADD_APP_LOCK_EXEMPT,
    )?;
    // Schema 44 (docs/protocol.md "Device request keys"): guarded by its column, as 40 is.
    ensure_column(
        connection,
        "devices",
        "request_public_key",
        queries::ADD_DEVICE_REQUEST_KEYS,
    )?;
    // Schema 41 (docs/protocol.md "Request canon floor"): a new table, `IF NOT EXISTS`.
    connection
        .execute_batch(queries::ADD_REQUEST_CANONS)
        .map_err(storage_error)?;
    // Schema 46 (docs/protocol.md "Account transfer v2"): a new table, `IF NOT EXISTS`.
    connection
        .execute_batch(queries::ADD_ACCOUNT_TRANSFERS)
        .map_err(storage_error)?;
    // Schema 43 (docs/protocol.md "Signed orders"): each table guarded by its own column, as 40 is
    // (either may have come from schema.sql with the column already).
    ensure_column(
        connection,
        "device_wipes",
        "signed_order",
        queries::ADD_SIGNED_ORDERS,
    )?;
    ensure_column(
        connection,
        "deleted_accounts",
        "statement",
        queries::ADD_DELETED_ACCOUNT_STATEMENTS,
    )?;
    // Schema 47 (docs/protocol.md "Invites": the invitation's creator): guarded by its column, as
    // 44 is.
    ensure_column(
        connection,
        "invites",
        "created_by",
        queries::ADD_INVITE_CREATORS,
    )?;
    // Schema 48 (docs/protocol.md "Muted chats"): new tables, `IF NOT EXISTS`; "Push tags and extra
    // pushes": guarded by its column in each token table.
    connection
        .execute_batch(queries::ADD_CHAT_MUTES)
        .map_err(storage_error)?;
    ensure_column(connection, "device_push_tokens", "push_tag", queries::ADD_PUSH_TAGS)?;
    ensure_column(connection, "device_voip_tokens", "push_tag", queries::ADD_VOIP_PUSH_TAGS)?;
    // Schema 49 (docs/protocol.md "Signing out"): a new table, `IF NOT EXISTS`.
    connection
        .execute_batch(queries::ADD_DEVICE_SIGN_OUTS)
        .map_err(storage_error)?;
    connection
        .execute_batch(SET_USER_VERSION)
        .map_err(storage_error)?;
    let violations = connection
        .query_row("SELECT COUNT(*) FROM pragma_foreign_key_check", [], |row| {
            row.get::<_, i64>(0)
        })
        .map_err(storage_error)?;
    if violations > 0 {
        return Err(BrokerError::Storage(format!(
            "database has {violations} foreign-key violations"
        )));
    }
    Ok(())
}

fn ensure_account_profile_columns(connection: &Connection) -> Result<(), BrokerError> {
    for (column, definition) in [
        ("avatar_kind", "TEXT"),
        ("avatar_filename", "TEXT"),
        ("avatar_mime_type", "TEXT"),
        ("avatar_data", "TEXT"),
    ] {
        if !table_has_column(connection, "accounts", column)? {
            connection
                .execute(
                    &format!("ALTER TABLE accounts ADD COLUMN {column} {definition}"),
                    [],
                )
                .map_err(storage_error)?;
        }
    }
    Ok(())
}

pub(crate) fn ensure_message_sequence_column(connection: &Connection) -> Result<(), BrokerError> {
    if !table_has_column(connection, "encrypted_messages", "server_sequence")? {
        connection
            .execute_batch(queries::ADD_SERVER_SEQUENCE)
            .map_err(storage_error)?;
    }
    Ok(())
}

fn ensure_column(
    connection: &Connection,
    table: &str,
    column: &str,
    migration: &str,
) -> Result<(), BrokerError> {
    if !table_has_column(connection, table, column)? {
        connection.execute_batch(migration).map_err(storage_error)?;
    }
    Ok(())
}

fn table_has_column(
    connection: &Connection,
    table: &str,
    column: &str,
) -> Result<bool, BrokerError> {
    let mut statement = connection
        .prepare(&format!("PRAGMA table_info({table})"))
        .map_err(storage_error)?;
    let columns = statement
        .query_map([], |row| row.get::<_, String>(1))
        .map_err(storage_error)?;
    for existing in columns {
        if existing.map_err(storage_error)? == column {
            return Ok(true);
        }
    }
    Ok(false)
}

/// The account id of a registration whose keys and key-bundle signature check out.
/// An APNs device token (alert or VoIP) is hex: 64 digits today, at most 200 (Apple's 100 bytes).
/// It goes into the APNs request path, so nothing else is taken.
fn validate_apns_token(token: &str) -> Result<(), BrokerError> {
    if (64..=200).contains(&token.len()) && token.bytes().all(|byte| byte.is_ascii_hexdigit()) {
        Ok(())
    } else {
        Err(BrokerError::InvalidInput(
            "an APNs token must be 64 to 200 hex digits".to_string(),
        ))
    }
}

/// The extra pushes a device may say it understands (docs/protocol.md "Push tags and extra pushes");
/// a name the broker does not know is left out.
const PUSH_ACCEPTS: [&str; 2] = ["call", "muted"];
const PUSH_TAG_MAX_LENGTH: usize = 64;

/// A push tag is 1 to 64 characters of `[A-Za-z0-9_-]`: it goes into push payloads as it is.
fn validated_push_tag(tag: Option<String>) -> Result<Option<String>, BrokerError> {
    match tag {
        Some(tag)
            if !(1..=PUSH_TAG_MAX_LENGTH).contains(&tag.len())
                || !tag.bytes().all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'_' | b'-')) =>
        {
            Err(BrokerError::InvalidInput(
                "push_tag must be 1 to 64 characters of [A-Za-z0-9_-]".to_string(),
            ))
        }
        tag => Ok(tag),
    }
}

fn verified_registration(registration: &AccountRegistration) -> Result<String, BrokerError> {
    if registration.signing_public_key.is_empty() || registration.encryption_public_key.is_empty()
    {
        return Err(BrokerError::InvalidInput(
            "public keys must not be empty".to_string(),
        ));
    }
    // An X25519 public key is 32 bytes; anything else seals nothing anybody can open.
    if decode_b64(&registration.encryption_public_key)
        .map(|bytes| bytes.len())
        .ok()
        != Some(32)
    {
        return Err(BrokerError::InvalidInput(
            "encryption_public_key must be 32 bytes".to_string(),
        ));
    }
    let account_id = account_id_from_signing_key(&registration.signing_public_key)?;
    verify_ed25519(
        &registration.signing_public_key,
        canonical_key_bundle(registration).as_bytes(),
        &registration.key_bundle_signature,
    )?;
    if let Some(bundle) = &registration.key_bundle {
        verify_key_bundle_v2(
            &registration.signing_public_key,
            &registration.encryption_public_key,
            bundle,
        )?;
    }
    Ok(account_id)
}

const KEY_BUNDLE_SHAPE: &str =
    "key_bundle must have version 2, a positive issued_at and a signature";

/// A v2 key bundle (docs/protocol.md "Key bundle v2") that is well formed and signed by the signing
/// key over these two keys: `InvalidInput` for the shape, `Crypto` for the signature.
fn verify_key_bundle_v2(
    signing_public_key: &str,
    encryption_public_key: &str,
    bundle: &KeyBundle,
) -> Result<(), BrokerError> {
    if bundle.version != KEY_BUNDLE_V2_VERSION
        || bundle.issued_at <= 0
        || bundle.signature.is_empty()
    {
        return Err(BrokerError::InvalidInput(KEY_BUNDLE_SHAPE.to_string()));
    }
    verify_ed25519(
        signing_public_key,
        canonical_key_bundle_v2(signing_public_key, encryption_public_key, bundle.issued_at)
            .as_bytes(),
        &bundle.signature,
    )?;
    Ok(())
}

fn store_key_bundle_on(
    connection: &Connection,
    account_id: &str,
    bundle: &KeyBundle,
) -> Result<(), BrokerError> {
    connection
        .execute(
            queries::UPDATE_KEY_BUNDLE,
            params![account_id, bundle.version, bundle.issued_at, bundle.signature],
        )
        .map_err(storage_error)?;
    Ok(())
}

/// The three `key_bundle_*` columns as one bundle; None while the account has none.
pub(super) fn key_bundle_from_columns(
    version: Option<i64>,
    issued_at: Option<i64>,
    signature: Option<String>,
) -> Option<KeyBundle> {
    match (version, issued_at, signature) {
        (Some(version), Some(issued_at), Some(signature)) => Some(KeyBundle {
            version: u32::try_from(version).ok()?,
            issued_at,
            signature,
        }),
        _ => None,
    }
}

/// The issuer of a contact bundle that stands at `now` (docs/protocol.md "Contact Bundle Invites");
/// None for an unknown or expired code, or one a frozen account issued.
fn bundle_issuer_on(
    connection: &Connection,
    code: &str,
    now: i64,
) -> Result<Option<String>, BrokerError> {
    let bundle: Option<(String, Option<i64>)> = connection
        .query_row(queries::CONTACT_BUNDLE_ISSUER, [code], |row| {
            Ok((row.get(0)?, row.get(1)?))
        })
        .optional()
        .map_err(storage_error)?;
    let Some(issuer) = bundle.and_then(|(issuer, expires_at)| {
        (!expires_at.is_some_and(|value| value <= now)).then_some(issuer)
    }) else {
        return Ok(None);
    };
    // docs/protocol.md "Frozen accounts": a frozen issuer's bundles stand for nothing.
    Ok(freeze::frozen_at_on(connection, &issuer)?.is_none().then_some(issuer))
}

/// 410 for the keys of a deleted account, 409 for an existing one.
fn registration_conflict_on(connection: &Connection, account_id: &str) -> Result<(), BrokerError> {
    if let Some(statement) = orders::deletion_on(connection, account_id)? {
        return Err(BrokerError::AccountDeleted(statement.map(Box::new)));
    }
    if account_exists(connection, account_id)? {
        return Err(BrokerError::AccountExists);
    }
    Ok(())
}

fn account_on(connection: &Connection, account_id: &str) -> Result<Account, BrokerError> {
    connection
        .query_row(queries::ACCOUNT_PUBLIC, [account_id], |row| {
            Ok(Account {
                account_id: row.get(0)?,
                display_name: row.get(1)?,
                avatar: avatar_from_columns(row.get(2)?, row.get(3)?, row.get(4)?, row.get(5)?),
                avatar_video: avatar_video_from_columns(row.get(10)?, row.get(11)?, row.get(12)?),
                signing_public_key: row.get(6)?,
                encryption_public_key: row.get(7)?,
                key_bundle: key_bundle_from_columns(row.get(13)?, row.get(14)?, row.get(15)?),
                declared_kind: row.get(8)?,
                kind: row.get(9)?,
                accepts_calls: row.get(16)?,
                trust: row.get(17)?,
                frozen_at: row.get(18)?,
                chosen_notification_sound: row.get(19)?,
                notification_sound: row.get(20)?,
                technical: row.get(21)?,
            })
        })
        .optional()
        .map_err(storage_error)?
        .ok_or(BrokerError::AccountNotFound)
}

fn account_public_on(
    connection: &Connection,
    account_id: &str,
) -> Result<AccountPublicResponse, BrokerError> {
    let account = account_on(connection, account_id)?;
    let mut statement = connection
        .prepare(queries::ACTIVE_DEVICE_IDS)
        .map_err(storage_error)?;
    let active_device_ids = statement
        .query_map([account_id], |row| row.get::<_, String>(0))
        .map_err(storage_error)?
        .collect::<Result<Vec<_>, _>>()
        .map_err(storage_error)?;
    Ok(AccountPublicResponse {
        account_id: account.account_id,
        display_name: account.display_name,
        avatar: account.avatar,
        avatar_video: account.avatar_video,
        signing_public_key: account.signing_public_key,
        encryption_public_key: account.encryption_public_key,
        key_bundle: account.key_bundle,
        key_chain: rotation::key_chain_on(connection, account_id)?,
        active_device_ids,
        kind: account.kind,
        trust: account.trust,
        accepts_calls: account.accepts_calls,
        frozen: account.frozen_at.is_some(),
        notification_sound: account.notification_sound,
        technical: account.technical,
    })
}

fn account_exists(connection: &Connection, account_id: &str) -> Result<bool, BrokerError> {
    connection
        .query_row(
            "SELECT 1 FROM accounts WHERE account_id = ?1",
            [account_id],
            |_| Ok(()),
        )
        .optional()
        .map(|value| value.is_some())
        .map_err(storage_error)
}

fn ensure_account_exists(connection: &Connection, account_id: &str) -> Result<(), BrokerError> {
    account_exists(connection, account_id)?
        .then_some(())
        .ok_or(BrokerError::AccountNotFound)
}

fn device_exists(
    connection: &Connection,
    account_id: &str,
    device_id: &str,
) -> Result<bool, BrokerError> {
    connection
        .query_row(
            "SELECT 1 FROM devices WHERE account_id = ?1 AND device_id = ?2",
            params![account_id, device_id],
            |_| Ok(()),
        )
        .optional()
        .map(|value| value.is_some())
        .map_err(storage_error)
}

/// A device's `last_seen_at` moves at most this often: one write per device per minute, not per poll.
const SEEN_RESOLUTION_SECONDS: i64 = 60;

/// A signed request from a device: it is alive. A sleeping one wakes up and gets, as pending, every
/// kept message addressed to its account since it was last seen.
fn seen_on(
    connection: &Connection,
    account_id: &str,
    device_id: &str,
    now: i64,
) -> Result<(), BrokerError> {
    let row = connection
        .query_row(
            queries::DEVICE_SEEN,
            params![account_id, device_id],
            |row| {
                Ok((
                    row.get::<_, Option<i64>>(0)?,
                    row.get::<_, Option<i64>>(1)?,
                    row.get::<_, i64>(2)?,
                ))
            },
        )
        .optional()
        .map_err(storage_error)?;
    let Some((last_seen_at, dormant_since, created_at)) = row else {
        return Ok(());
    };
    let last_seen = last_seen_at.unwrap_or(created_at);
    if dormant_since.is_some() {
        connection
            .execute(
                queries::REQUEUE_SINCE,
                params![account_id, device_id, last_seen, now],
            )
            .map_err(storage_error)?;
    } else if now - last_seen < SEEN_RESOLUTION_SECONDS * 1000 {
        return Ok(());
    }
    connection
        .execute(queries::TOUCH_DEVICE, params![account_id, device_id, now])
        .map_err(storage_error)?;
    Ok(())
}

fn ensure_active_device(
    connection: &Connection,
    account_id: &str,
    device_id: &str,
) -> Result<(), BrokerError> {
    let active = connection
        .query_row(
            "SELECT active FROM devices WHERE account_id = ?1 AND device_id = ?2",
            params![account_id, device_id],
            |row| row.get::<_, bool>(0),
        )
        .optional()
        .map_err(storage_error)?
        .unwrap_or(false);
    active.then_some(()).ok_or(BrokerError::DeviceNotFound)
}

fn ensure_envelope_sender(
    connection: &Connection,
    envelope: &MessageEnvelope,
) -> Result<(), BrokerError> {
    ensure_active_device(
        connection,
        &envelope.sender_account_id,
        &envelope.sender_device_id,
    )
}

fn subscription_on(
    connection: &Connection,
    account_a: &str,
    account_b: &str,
) -> Result<Option<(String, SubscriptionState)>, BrokerError> {
    connection
        .query_row(
            "SELECT requested_by, state FROM subscriptions WHERE account_a = ?1 AND account_b = ?2",
            params![account_a, account_b],
            |row| {
                Ok((
                    row.get(0)?,
                    subscription_state_from_db(&row.get::<_, String>(1)?),
                ))
            },
        )
        .optional()
        .map_err(storage_error)
}

/// `Broker::sees_devices_of` on a connection the caller holds.
fn sees_devices_on(
    connection: &Connection,
    viewer: &str,
    account_id: &str,
) -> Result<bool, BrokerError> {
    if has_accepted_subscription(connection, viewer, account_id)? {
        return Ok(true);
    }
    connection
        .query_row(
            "SELECT EXISTS (SELECT 1 FROM we_participants AS a, we_participants AS b
                            WHERE a.account_id = ?1 AND b.account_id = ?2)
                 OR EXISTS (SELECT 1 FROM group_participants AS a
                            JOIN group_participants AS b ON b.group_id = a.group_id
                            WHERE a.account_id = ?1 AND b.account_id = ?2)",
            params![viewer, account_id],
            |row| row.get(0),
        )
        .map_err(storage_error)
}

/// Roster contacts as their owner sees them: no device ids of an account the owner may not see
/// (`sees_devices_on`) — a roster entry alone is no relationship.
fn hide_unseen_devices_on(
    connection: &Connection,
    owner_account_id: &str,
    contacts: &mut [RosterContact],
) -> Result<(), BrokerError> {
    for contact in contacts {
        if !contact.active_device_ids.is_empty()
            && !sees_devices_on(connection, owner_account_id, &contact.account_id)?
        {
            contact.active_device_ids.clear();
        }
    }
    Ok(())
}

fn has_accepted_subscription(
    connection: &Connection,
    left: &str,
    right: &str,
) -> Result<bool, BrokerError> {
    if left == right {
        return Ok(true);
    }
    let (account_a, account_b) = subscription_key(left, right);
    Ok(subscription_on(connection, &account_a, &account_b)?
        .is_some_and(|(_, state)| state == SubscriptionState::Accepted))
}

fn delegation_from_row(row: &Row<'_>) -> rusqlite::Result<Delegation> {
    Ok(Delegation {
        delegate_account_id: row.get(0)?,
        scope: row.get(1)?,
        created_at: row.get(2)?,
    })
}

fn delegation_on(
    connection: &Connection,
    owner_account_id: &str,
    delegate_account_id: &str,
) -> Result<Option<Delegation>, BrokerError> {
    connection
        .query_row(
            queries::DELEGATION,
            params![owner_account_id, delegate_account_id],
            delegation_from_row,
        )
        .optional()
        .map_err(storage_error)
}

/// A grant counts only while the owner and the delegate still have an accepted subscription.
fn ensure_delegation(
    connection: &Connection,
    owner_account_id: &str,
    delegate_account_id: &str,
) -> Result<(), BrokerError> {
    let granted = delegation_on(connection, owner_account_id, delegate_account_id)?
        .is_some_and(|delegation| delegation.scope == DELEGATION_SCOPE_SELF_SYNC);
    if !granted {
        return Err(BrokerError::DelegationRequired);
    }
    if !has_accepted_subscription(connection, owner_account_id, delegate_account_id)? {
        return Err(BrokerError::SubscriptionRequired);
    }
    Ok(())
}

fn ensure_active_chat_access(
    connection: &Connection,
    account_id: &str,
    device_id: &str,
    peer_account_id: &str,
) -> Result<(), BrokerError> {
    ensure_active_device(connection, account_id, device_id)?;
    ensure_account_exists(connection, peer_account_id)?;
    if !has_accepted_subscription(connection, account_id, peer_account_id)? {
        return Err(BrokerError::SubscriptionRequired);
    }
    Ok(())
}

fn pinned_message_from_row(row: &Row<'_>) -> rusqlite::Result<PinnedMessage> {
    Ok(PinnedMessage {
        pin_id: row.get(0)?,
        owner_account_id: row.get(1)?,
        peer_account_id: row.get(2)?,
        message_ref: ChatMessageRef {
            client_message_id: row.get(3)?,
            transport_message_id: row.get(4)?,
        },
        pinned_by_device_id: row.get(5)?,
        pinned_at: row.get(6)?,
    })
}

fn chat_banner_on(
    connection: &Connection,
    bot_account_id: &str,
    viewer_account_id: &str,
) -> Result<Option<ChatBanner>, BrokerError> {
    connection
        .query_row(
            "SELECT bot_account_id, viewer_account_id, message_id, sender_device_id, sent_at,
                    nonce, ciphertext, envelope_signature, updated_at, envelope_version
             FROM chat_banners
             WHERE bot_account_id = ?1 AND viewer_account_id = ?2",
            params![bot_account_id, viewer_account_id],
            |row| {
                let bot_account_id: String = row.get(0)?;
                let viewer_account_id: String = row.get(1)?;
                Ok(ChatBanner {
                    envelope: MessageEnvelope {
                        version: row.get(9)?,
                        message_id: row.get(2)?,
                        sender_account_id: bot_account_id.clone(),
                        sender_device_id: row.get(3)?,
                        recipient_account_id: viewer_account_id.clone(),
                        sent_at: row.get(4)?,
                        nonce: row.get(5)?,
                        ciphertext: row.get(6)?,
                        envelope_signature: row.get(7)?,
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
                    },
                    bot_account_id,
                    viewer_account_id,
                    updated_at: row.get(8)?,
                })
            },
        )
        .optional()
        .map_err(storage_error)
}

fn normalize_message_ref(message_ref: ChatMessageRef) -> Result<ChatMessageRef, BrokerError> {
    let client_message_id = normalize_optional_id(message_ref.client_message_id)?;
    let transport_message_id = normalize_optional_id(message_ref.transport_message_id)?;
    if client_message_id.is_none() && transport_message_id.is_none() {
        return Err(BrokerError::InvalidInput(
            "pin requires client_message_id or transport_message_id".to_string(),
        ));
    }
    Ok(ChatMessageRef {
        client_message_id,
        transport_message_id,
    })
}

fn normalize_optional_id(value: Option<String>) -> Result<Option<String>, BrokerError> {
    let Some(value) = value else {
        return Ok(None);
    };
    let value = value.trim().to_string();
    if value.is_empty() {
        return Ok(None);
    }
    if value.len() > MESSAGE_REF_ID_MAX_LENGTH {
        return Err(BrokerError::InvalidInput(format!(
            "message id must be at most {MESSAGE_REF_ID_MAX_LENGTH} characters"
        )));
    }
    Ok(Some(value))
}

fn pin_id_for_ref(message_ref: &ChatMessageRef) -> String {
    sha256_hex(
        format!(
            "client:{}\ntransport:{}",
            message_ref.client_message_id.as_deref().unwrap_or(""),
            message_ref.transport_message_id.as_deref().unwrap_or("")
        )
        .as_bytes(),
    )
}

/// A direct envelope: no chat of its own (docs/protocol.md "Envelope v2").
fn verify_envelope(connection: &Connection, envelope: &MessageEnvelope) -> Result<(), BrokerError> {
    verify_envelope_in_chat(connection, envelope, &envelope.sender_account_id, None)
}

fn verify_envelope_signed_by(
    connection: &Connection,
    envelope: &MessageEnvelope,
    signer_account_id: &str,
) -> Result<(), BrokerError> {
    verify_envelope_in_chat(connection, envelope, signer_account_id, None)
}

/// docs/protocol.md "Envelope v2": v2 only, the chat the sender signed must be the route's (`chat`:
/// `None` on a direct route, `Some("we")` for a copy in We), and the signature must hold.
pub(super) fn verify_envelope_in_chat(
    connection: &Connection,
    envelope: &MessageEnvelope,
    signer_account_id: &str,
    chat: Option<&str>,
) -> Result<(), BrokerError> {
    check_envelope_chat(envelope, chat)?;
    let signing_key = account_on(connection, signer_account_id)?.signing_public_key;
    let retired = rotation::envelope_retired_keys_on(connection, signer_account_id, crate::clock::unix_millis())?;
    verify_signed_envelope(envelope, &signing_key, &retired)
}

/// `verify_envelope_in_chat` with the signer's key in hand: what a send checks with the database
/// unlocked (`Broker::verify_copies_unlocked`).
pub(super) fn verify_envelope_with_key(
    envelope: &MessageEnvelope,
    signing_key: &str,
    retired: &[(String, i64)],
    chat: Option<&str>,
) -> Result<(), BrokerError> {
    check_envelope_chat(envelope, chat)?;
    verify_signed_envelope(envelope, signing_key, retired)
}

fn check_envelope_chat(envelope: &MessageEnvelope, chat: Option<&str>) -> Result<(), BrokerError> {
    validate_envelope(envelope)?;
    if envelope.chat_id.as_deref().filter(|chat_id| !chat_id.is_empty()) != chat {
        return Err(BrokerError::ChatIdMismatch);
    }
    Ok(())
}

/// docs/protocol.md "Key rotation": the signature holds under the signer's current key, or under a
/// retired key (`retired`: each with when it was retired) for what was sent before it was retired —
/// `retired` holds only the keys whose rotation is less than a day old ("Retired keys").
fn verify_signed_envelope(
    envelope: &MessageEnvelope,
    signing_key: &str,
    retired: &[(String, i64)],
) -> Result<(), BrokerError> {
    if !rotation::envelope_signed_by(
        signing_key,
        retired,
        &canonical_message(envelope),
        &envelope.envelope_signature,
        envelope.sent_at,
    ) {
        return Err(BrokerError::Crypto(CryptoError::InvalidSignature));
    }
    Ok(())
}

fn validate_envelope(envelope: &MessageEnvelope) -> Result<(), BrokerError> {
    // docs/protocol.md "Envelope v2": since the flag day (schema 30) nothing but v2 is accepted,
    // before the signature is looked at.
    if envelope.version.as_deref() != Some(crate::protocol::ENVELOPE_VERSION) {
        return Err(BrokerError::EnvelopeV2Required);
    }
    for (name, value) in [
        ("message_id", envelope.message_id.as_str()),
        ("sender_account_id", envelope.sender_account_id.as_str()),
        ("sender_device_id", envelope.sender_device_id.as_str()),
        (
            "recipient_account_id",
            envelope.recipient_account_id.as_str(),
        ),
    ] {
        if value.trim().is_empty() || value.len() > MESSAGE_ID_MAX_LENGTH {
            return Err(BrokerError::InvalidInput(format!(
                "{name} must be 1-{MESSAGE_ID_MAX_LENGTH} characters"
            )));
        }
    }
    if envelope
        .push_image_url
        .as_ref()
        .is_some_and(|value| value.len() > PUSH_IMAGE_URL_MAX_LENGTH)
    {
        return Err(BrokerError::InvalidInput(format!(
            "push image URL must be at most {PUSH_IMAGE_URL_MAX_LENGTH} characters"
        )));
    }
    if envelope
        .push_image_url
        .as_ref()
        .is_some_and(|value| !is_push_image_url(value))
    {
        return Err(BrokerError::InvalidInput(
            "push image URL must be an https:// URL".to_string(),
        ));
    }
    for (name, value) in [
        ("client_message_id", envelope.client_message_id.as_deref()),
        (
            "target_client_message_id",
            envelope.target_client_message_id.as_deref(),
        ),
        ("thread_root_id", envelope.thread_root_id.as_deref()),
    ] {
        if let Some(value) = value {
            deletion::validate_deletion_key(name, value)?;
        }
    }
    // docs/protocol.md "Messages", `supersede`: one value, and only with the message it is about.
    if let Some(supersede) = &envelope.supersede {
        if supersede != crate::protocol::SUPERSEDE_LOCATION {
            return Err(BrokerError::InvalidInput(format!(
                "supersede must be \"{}\"",
                crate::protocol::SUPERSEDE_LOCATION
            )));
        }
        if envelope.target_client_message_id.is_none() {
            return Err(BrokerError::InvalidInput(
                "supersede needs a target_client_message_id".to_string(),
            ));
        }
    }
    if let Some(file_ids) = &envelope.file_ids
        && (file_ids.is_empty()
            || file_ids.len() > files::FILE_IDS_MAX
            || !file_ids.iter().all(|id| files::is_file_id(id)))
        {
            return Err(BrokerError::InvalidInput(format!(
                "file_ids must be 1 to {} file ids of 32 lowercase hex digits",
                files::FILE_IDS_MAX
            )));
        }
    Ok(())
}

fn message_on(
    connection: &Connection,
    message_id: &str,
) -> Result<Option<StoredMessage>, BrokerError> {
    connection
        .query_row(
            "SELECT message_id, sender_account_id, sender_device_id, recipient_account_id,
                    sent_at, nonce, ciphertext, envelope_signature, push_behavior, push_preview,
                    push_image_url, server_sequence, delegated_by, accepted_at, chat_id,
                    envelope_version
             FROM encrypted_messages WHERE message_id = ?1",
            [message_id],
            stored_message_from_row,
        )
        .optional()
        .map_err(storage_error)
}

fn delivery_device_ids(
    connection: &Connection,
    message_id: &str,
) -> Result<Vec<String>, BrokerError> {
    let mut statement = connection
        .prepare("SELECT device_id FROM device_deliveries WHERE message_id = ?1 ORDER BY device_id")
        .map_err(storage_error)?;
    statement
        .query_map([message_id], |row| row.get::<_, String>(0))
        .map_err(storage_error)?
        .collect::<Result<Vec<_>, _>>()
        .map_err(storage_error)
}

fn stored_message_from_row(row: &Row<'_>) -> rusqlite::Result<StoredMessage> {
    Ok(StoredMessage {
        envelope: envelope_from_row(row, 0)?,
        server_sequence: row.get(11)?,
        accepted_at_ms: row.get(13)?,
    })
}

fn envelope_from_row(row: &Row<'_>, offset: usize) -> rusqlite::Result<MessageEnvelope> {
    Ok(MessageEnvelope {
        version: row.get(offset + 15)?,
        message_id: row.get(offset)?,
        sender_account_id: row.get(offset + 1)?,
        sender_device_id: row.get(offset + 2)?,
        recipient_account_id: row.get(offset + 3)?,
        sent_at: row.get(offset + 4)?,
        nonce: row.get(offset + 5)?,
        ciphertext: row.get(offset + 6)?,
        envelope_signature: row.get(offset + 7)?,
        push_behavior: push_behavior_from_db(row.get::<_, Option<String>>(offset + 8)?),
        push_preview: row.get(offset + 9)?,
        push_image_url: row.get(offset + 10)?,
        server_sequence: None,
        // Follows `server_sequence` (offset + 11), which callers read themselves.
        delegated_by: row.get(offset + 12)?,
        accepted_at_ms: None,
        chat_id: row.get(offset + 14)?,
        // Stored for deletion only; no read hands them out.
        client_message_id: None,
        target_client_message_id: None,
        thread_root_id: None,
        file_ids: None,
        supersede: None,
    })
}

fn envelope_with_server_sequence(message: &StoredMessage) -> MessageEnvelope {
    let mut envelope = message.envelope.clone();
    envelope.server_sequence = Some(message.server_sequence);
    envelope.accepted_at_ms = Some(message.accepted_at_ms);
    envelope
}

fn epoch_ms(value: i64) -> i64 {
    if value < 100_000_000_000 { value.saturating_mul(1000) } else { value }
}

fn history_response(mut stored: Vec<StoredMessage>, has_more: bool) -> HistoryResponse {
    let next_before_sequence = stored.iter().map(|message| message.server_sequence).min();
    stored.sort_by(|left, right| {
        epoch_ms(right.envelope.sent_at)
            .cmp(&epoch_ms(left.envelope.sent_at))
            .then_with(|| right.server_sequence.cmp(&left.server_sequence))
            .then_with(|| left.envelope.message_id.cmp(&right.envelope.message_id))
    });
    let server_sequences = stored
        .iter()
        .map(|message| (message.envelope.message_id.clone(), message.server_sequence))
        .collect::<BTreeMap<_, _>>();
    HistoryResponse {
        messages: stored.iter().map(envelope_with_server_sequence).collect(),
        has_more,
        server_sequences,
        next_before_sequence,
    }
}

fn prune_history(
    transaction: &Connection,
    recipient_account_id: &str,
    limit: usize,
) -> Result<(), BrokerError> {
    if limit == 0 {
        return Ok(());
    }
    let total = transaction
        .query_row(
            "SELECT COUNT(*) FROM encrypted_messages WHERE recipient_account_id = ?1 AND is_saved = 0",
            [recipient_account_id],
            |row| row.get::<_, usize>(0),
        )
        .map_err(storage_error)?;
    let overage = total.saturating_sub(limit);
    if overage == 0 {
        return Ok(());
    }
    let mut statement = transaction
        .prepare(
            "SELECT message.message_id
             FROM encrypted_messages AS message
             WHERE message.recipient_account_id = ?1 AND message.is_saved = 0
               AND NOT EXISTS (
                   SELECT 1 FROM device_deliveries AS delivery
                   WHERE delivery.message_id = message.message_id AND delivery.state = 'pending'
               )
             ORDER BY message.server_sequence
             LIMIT ?2",
        )
        .map_err(storage_error)?;
    let removable = statement
        .query_map(params![recipient_account_id, overage as i64], |row| {
            row.get::<_, String>(0)
        })
        .map_err(storage_error)?
        .collect::<Result<Vec<_>, _>>()
        .map_err(storage_error)?;
    drop(statement);
    for message_id in removable {
        transaction
            .execute(
                "DELETE FROM encrypted_messages WHERE message_id = ?1",
                [message_id],
            )
            .map_err(storage_error)?;
    }
    Ok(())
}

fn roster_on(connection: &Connection, account_id: &str) -> Result<RosterResponse, BrokerError> {
    let mut statement = connection.prepare(queries::ROSTER).map_err(storage_error)?;
    let mut contacts = statement
        .query_map([account_id], |row| roster_contact_from_row(connection, row))
        .map_err(storage_error)?
        .collect::<Result<Vec<_>, _>>()
        .map_err(storage_error)?;
    hide_unseen_devices_on(connection, account_id, &mut contacts)?;
    let mut statement = connection
        .prepare(queries::ROSTER_DELETIONS)
        .map_err(storage_error)?;
    let removed = statement
        .query_map([account_id], |row| {
            Ok(RosterRemoval {
                account_id: row.get(0)?,
                removed_at: row.get(1)?,
            })
        })
        .map_err(storage_error)?
        .collect::<Result<Vec<_>, _>>()
        .map_err(storage_error)?;
    Ok(RosterResponse { contacts, removed })
}

fn roster_contact_on(
    connection: &Connection,
    owner_account_id: &str,
    contact_account_id: &str,
) -> Result<RosterContact, BrokerError> {
    let mut statement = connection.prepare(queries::ROSTER).map_err(storage_error)?;
    let rows = statement
        .query_map([owner_account_id], |row| {
            roster_contact_from_row(connection, row)
        })
        .map_err(storage_error)?;
    for contact in rows {
        let contact = contact.map_err(storage_error)?;
        if contact.account_id == contact_account_id {
            let mut contacts = [contact];
            hide_unseen_devices_on(connection, owner_account_id, &mut contacts)?;
            let [contact] = contacts;
            return Ok(contact);
        }
    }
    Err(BrokerError::AccountNotFound)
}

fn roster_contact_from_row(
    connection: &Connection,
    row: &Row<'_>,
) -> rusqlite::Result<RosterContact> {
    let account_id: String = row.get(1)?;
    let mut device_statement = connection.prepare(queries::ACTIVE_DEVICE_IDS)?;
    let active_device_ids = device_statement
        .query_map([&account_id], |device_row| device_row.get::<_, String>(0))?
        .collect::<Result<Vec<_>, _>>()?;
    let roster_display_name: Option<String> = row.get(2)?;
    let profile_display_name: Option<String> = row.get(6)?;
    let key_chain = rotation::key_chain_rows(connection, &account_id)?;
    Ok(RosterContact {
        account_id,
        display_name: roster_display_name
            .clone()
            .or_else(|| profile_display_name.clone()),
        profile_display_name,
        roster_display_name,
        avatar: avatar_from_columns(row.get(7)?, row.get(8)?, row.get(9)?, row.get(10)?),
        avatar_video: avatar_video_from_columns(row.get(13)?, row.get(14)?, row.get(15)?),
        signing_public_key: row.get(11)?,
        encryption_public_key: row.get(12)?,
        key_bundle: key_bundle_from_columns(row.get(16)?, row.get(17)?, row.get(18)?),
        key_chain,
        active_device_ids,
        kind: row.get(3)?,
        trust: row.get(20)?,
        accepts_calls: row.get(19)?,
        frozen: row.get(21)?,
        notification_sound: row.get(22)?,
        technical: row.get(23)?,
        created_at: row.get(4)?,
        updated_at: row.get(5)?,
    })
}

fn contact_bundle_on(
    connection: &Connection,
    code: &str,
    now: i64,
) -> Result<ContactBundleResponse, BrokerError> {
    let mut statement = connection
        .prepare(queries::CONTACT_BUNDLE)
        .map_err(storage_error)?;
    let rows = statement
        .query_map([code], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, Option<String>>(1)?,
                row.get::<_, String>(2)?,
                row.get::<_, i64>(3)?,
                row.get::<_, Option<i64>>(4)?,
                ContactBundleAccount {
                    account_id: row.get(6)?,
                    display_name: row.get(7)?,
                    avatar: avatar_from_columns(
                        row.get(8)?,
                        row.get(9)?,
                        row.get(10)?,
                        row.get(11)?,
                    ),
                    avatar_video: avatar_video_from_columns(
                        row.get(14)?,
                        row.get(15)?,
                        row.get(16)?,
                    ),
                    signing_public_key: row.get(12)?,
                    encryption_public_key: row.get(13)?,
                    key_bundle: key_bundle_from_columns(row.get(17)?, row.get(18)?, row.get(19)?),
                    key_chain: rotation::key_chain_rows(connection, &row.get::<_, String>(6)?)?,
                },
            ))
        })
        .map_err(storage_error)?;
    let mut metadata = None;
    let mut contacts = Vec::new();
    for row in rows {
        let (row_code, title, issuer_account_id, created_at, expires_at, contact) =
            row.map_err(storage_error)?;
        metadata.get_or_insert((row_code, title, issuer_account_id, created_at, expires_at));
        contacts.push(contact);
    }
    let Some((code, title, issuer_account_id, created_at, expires_at)) = metadata else {
        return Err(BrokerError::ContactBundleNotFound);
    };
    if expires_at.is_some_and(|value| value <= now)
        || freeze::frozen_at_on(connection, &issuer_account_id)?.is_some()
    {
        return Err(BrokerError::ContactBundleNotFound);
    }
    let short_path = format!("/v1/contact-bundles/{code}");
    Ok(ContactBundleResponse {
        code: code.clone(),
        title,
        issuer_account_id,
        created_at,
        expires_at,
        contacts,
        short_path: short_path.clone(),
        bundle_url: short_path,
        qr_payload: format!("taos://contact-bundle/{code}"),
    })
}

fn stats_on(connection: &Connection) -> Result<ServerStats, BrokerError> {
    Ok(ServerStats {
        account_count: scalar_count(connection, "SELECT COUNT(*) FROM accounts")?,
        device_count: scalar_count(connection, "SELECT COUNT(*) FROM devices")?,
        active_device_count: scalar_count(
            connection,
            "SELECT COUNT(*) FROM devices WHERE active = 1",
        )?,
        dormant_device_count: scalar_count(
            connection,
            "SELECT COUNT(*) FROM devices WHERE active = 1 AND dormant_since IS NOT NULL",
        )?,
        push_token_count: scalar_count(connection, "SELECT COUNT(*) FROM device_push_tokens")?,
        subscription_count: scalar_count(connection, "SELECT COUNT(*) FROM subscriptions")?,
        requested_subscription_count: scalar_count(
            connection,
            "SELECT COUNT(*) FROM subscriptions WHERE state = 'requested'",
        )?,
        accepted_subscription_count: scalar_count(
            connection,
            "SELECT COUNT(*) FROM subscriptions WHERE state = 'accepted'",
        )?,
        revoked_subscription_count: scalar_count(
            connection,
            "SELECT COUNT(*) FROM subscriptions WHERE state = 'revoked'",
        )?,
        message_count: scalar_count(connection, "SELECT COUNT(*) FROM encrypted_messages")?,
        pending_delivery_count: scalar_count(
            connection,
            "SELECT COUNT(*) FROM device_deliveries WHERE state = 'pending'",
        )?,
        contact_bundle_count: scalar_count(connection, "SELECT COUNT(*) FROM contact_bundles")?,
        ..ServerStats::default()
    })
}

fn admin_accounts_on(connection: &Connection) -> Result<AdminAccountsResponse, BrokerError> {
    let mut statement = connection
        .prepare(
            "SELECT account_id, display_name, signing_public_key, encryption_public_key,
                    key_bundle_version, key_bundle_issued_at, key_bundle_signature
             FROM accounts
             ORDER BY lower(COALESCE(display_name, account_id)), account_id",
        )
        .map_err(storage_error)?;
    let rows = statement
        .query_map([], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, Option<String>>(1)?,
                row.get::<_, String>(2)?,
                row.get::<_, String>(3)?,
                key_bundle_from_columns(row.get(4)?, row.get(5)?, row.get(6)?),
            ))
        })
        .map_err(storage_error)?;
    let mut accounts = Vec::new();
    for row in rows {
        let (account_id, display_name, signing_public_key, encryption_public_key, key_bundle) =
            row.map_err(storage_error)?;
        let mut device_statement = connection
            .prepare(
                "SELECT device.device_id, device.label, device.active, device.created_at,
                        token.platform, token.environment, token.bundle_id, token.updated_at
                 FROM devices AS device
                 LEFT JOIN device_push_tokens AS token
                   ON token.account_id = device.account_id AND token.device_id = device.device_id
                 WHERE device.account_id = ?1
                 ORDER BY device.created_at, device.device_id",
            )
            .map_err(storage_error)?;
        let devices = device_statement
            .query_map([&account_id], |row| {
                let platform: Option<String> = row.get(4)?;
                let push_token = match platform {
                    Some(platform) => Some(AdminPushTokenSummary {
                        platform,
                        environment: row.get(5)?,
                        bundle_id: row.get(6)?,
                        updated_at: row.get(7)?,
                    }),
                    None => None,
                };
                Ok(AdminDeviceSummary {
                    device_id: row.get(0)?,
                    label: row.get(1)?,
                    active: row.get(2)?,
                    created_at: row.get(3)?,
                    push_token,
                })
            })
            .map_err(storage_error)?
            .collect::<Result<Vec<_>, _>>()
            .map_err(storage_error)?;
        let sent_message_count = connection
            .query_row(
                "SELECT COUNT(*) FROM encrypted_messages WHERE sender_account_id = ?1",
                [&account_id],
                |row| row.get(0),
            )
            .map_err(storage_error)?;
        let received_message_count = connection
            .query_row(
                "SELECT COUNT(*) FROM encrypted_messages WHERE recipient_account_id = ?1",
                [&account_id],
                |row| row.get(0),
            )
            .map_err(storage_error)?;
        let pending_delivery_count = connection
            .query_row(
                "SELECT COUNT(*) FROM device_deliveries
                 WHERE account_id = ?1 AND state = 'pending'",
                [&account_id],
                |row| row.get(0),
            )
            .map_err(storage_error)?;
        let key_chain = rotation::key_chain_on(connection, &account_id)?;
        accounts.push(AdminAccountSummary {
            account_id,
            display_name,
            signing_public_key,
            encryption_public_key,
            key_chain,
            key_bundle,
            devices,
            sent_message_count,
            received_message_count,
            pending_delivery_count,
        });
    }
    Ok(AdminAccountsResponse { accounts })
}

fn admin_deliveries_on(
    connection: &Connection,
    message_id: &str,
) -> Result<Vec<AdminDeliverySummary>, BrokerError> {
    let mut statement = connection
        .prepare(
            "SELECT delivery_id, device_id, state
             FROM device_deliveries WHERE message_id = ?1 ORDER BY device_id",
        )
        .map_err(storage_error)?;
    statement
        .query_map([message_id], |row| {
            Ok(AdminDeliverySummary {
                delivery_id: row.get(0)?,
                device_id: row.get(1)?,
                state: row.get(2)?,
            })
        })
        .map_err(storage_error)?
        .collect::<Result<Vec<_>, _>>()
        .map_err(storage_error)
}

fn bot_record_on(connection: &Connection, account_id: &str) -> Result<BotRecord, BrokerError> {
    connection
        .query_row(
            "SELECT bot_device_id, ed_seed_ciphertext, ed_seed_nonce,
                    x_secret_ciphertext, x_secret_nonce
             FROM bots WHERE account_id = ?1",
            [account_id],
            |row| {
                Ok(BotRecord {
                    bot_device_id: row.get(0)?,
                    ed_seed_ciphertext: row.get(1)?,
                    ed_seed_nonce: row.get(2)?,
                    x_secret_ciphertext: row.get(3)?,
                    x_secret_nonce: row.get(4)?,
                })
            },
        )
        .optional()
        .map_err(storage_error)?
        .ok_or(BrokerError::AccountNotFound)
}

/// The kind of a call invite's payload (docs/protocol.md "Calls").
const CALL_INVITE_KIND: &str = "tao-silence-call";

/// The payload of a call invite, its keys in wire order.
#[derive(serde::Serialize)]
struct CallInvitePayload<'a> {
    version: &'a str,
    kind: &'a str,
    call_id: &'a str,
    media: &'a str,
    key: &'a str,
}

fn scalar_count(connection: &Connection, sql: &str) -> Result<usize, BrokerError> {
    connection
        .query_row(sql, [], |row| row.get(0))
        .map_err(storage_error)
}

fn avatar_from_columns(
    kind: Option<String>,
    filename: Option<String>,
    mime_type: Option<String>,
    data: Option<String>,
) -> Option<AccountAvatar> {
    Some(AccountAvatar {
        kind: kind?,
        filename: filename?,
        mime_type: mime_type?,
        data: data?,
    })
}

fn avatar_video_from_columns(
    mime_type: Option<String>,
    sha256: Option<String>,
    size_bytes: Option<i64>,
) -> Option<AccountAvatarVideo> {
    Some(AccountAvatarVideo {
        mime_type: mime_type?,
        sha256: sha256?,
        size_bytes: size_bytes?,
    })
}

fn normalize_display_name(display_name: Option<String>) -> Result<Option<String>, BrokerError> {
    normalize_optional_text(
        display_name,
        PROFILE_DISPLAY_NAME_MAX_LENGTH,
        "display name",
    )
}

fn normalize_roster_display_name(
    display_name: Option<String>,
) -> Result<Option<String>, BrokerError> {
    normalize_optional_text(
        display_name,
        ROSTER_DISPLAY_NAME_MAX_LENGTH,
        "roster display name",
    )
}

fn normalize_optional_text(
    value: Option<String>,
    max_length: usize,
    field: &str,
) -> Result<Option<String>, BrokerError> {
    let Some(value) = value else {
        return Ok(None);
    };
    let value = value.trim().to_string();
    if value.is_empty() {
        return Ok(None);
    }
    if value.len() > max_length {
        return Err(BrokerError::InvalidInput(format!(
            "{field} must be at most {max_length} characters"
        )));
    }
    Ok(Some(value))
}

/// A `mini_app_events` row read as `event_id, instance_id, sender_account_id, event_json, created_at`.
fn mini_app_event_from_row(row: &Row<'_>) -> rusqlite::Result<MiniAppEvent> {
    let event_json: String = row.get(3)?;
    let event = serde_json::from_str(&event_json).map_err(|error| {
        rusqlite::Error::FromSqlConversionFailure(3, rusqlite::types::Type::Text, Box::new(error))
    })?;
    Ok(MiniAppEvent {
        event_id: row.get(0)?,
        instance_id: row.get(1)?,
        sender_account_id: row.get(2)?,
        event,
        created_at: row.get(4)?,
    })
}

fn ensure_bot_mini_app_on(connection: &Connection, bot: &str, instance_id: &str) -> Result<(), BrokerError> {
    connection.query_row(
        "SELECT 1 FROM mini_app_instances i JOIN mini_apps a ON a.app_id = i.app_id WHERE i.instance_id = ?1 AND a.bot_account_id = ?2",
        params![instance_id, bot], |_| Ok(()),
    ).optional().map_err(storage_error)?.ok_or(BrokerError::MiniAppNotFound)
}

fn validate_mini_app_html(html: &str) -> Result<(), BrokerError> {
    if html.len() > 256 * 1024 {
        return Err(BrokerError::InvalidInput("mini-app HTML exceeds 256 KiB".to_string()));
    }
    let lowered = html.to_ascii_lowercase();
    if !lowered.contains("<html") && !lowered.contains("<!doctype") {
        return Err(BrokerError::InvalidInput(
            "mini-app HTML must be a complete HTML document".to_string(),
        ));
    }
    Ok(())
}

fn validate_mini_app_icon(icon: Option<&MiniAppIcon>) -> Result<(Option<String>, Option<Vec<u8>>, Option<String>), BrokerError> {
    let Some(icon) = icon else { return Ok((None, None, None)); };
    let invalid = || BrokerError::InvalidInput("mini-app icon must be a valid square PNG/JPEG/WebP matching MIME, at most 64 KiB and 1024x1024".to_string());
    if icon.data_b64.len() > 87384 { return Err(invalid()); }
    let data = decode_b64(&icon.data_b64).map_err(|_| invalid())?;
    let format = match icon.mime_type.as_str() {
        "image/png" if data.starts_with(b"\x89PNG\r\n\x1a\n") => image::ImageFormat::Png,
        "image/jpeg" if data.starts_with(b"\xff\xd8\xff") => image::ImageFormat::Jpeg,
        "image/webp" if data.starts_with(b"RIFF") && data.get(8..12) == Some(b"WEBP") => image::ImageFormat::WebP,
        _ => return Err(invalid()),
    };
    if data.is_empty() || data.len() > 65536 { return Err(invalid()); }
    let reader = || image::ImageReader::with_format(std::io::Cursor::new(&data), format);
    let (width, height) = reader().into_dimensions().map_err(|_| invalid())?;
    if width == 0 || width != height || width > 1024 { return Err(invalid()); }
    let mut bounded = reader();
    let mut limits = image::Limits::default();
    limits.max_image_width = Some(1024);
    limits.max_image_height = Some(1024);
    limits.max_alloc = Some(16 * 1024 * 1024);
    bounded.limits(limits);
    bounded.decode().map_err(|_| invalid())?;
    Ok((Some(icon.mime_type.clone()), Some(data.clone()), Some(sha256_hex(&data))))
}

fn normalize_avatar(avatar: AccountAvatar) -> Result<AccountAvatar, BrokerError> {
    let kind = avatar.kind.trim().to_string();
    if kind != "image" {
        return Err(BrokerError::InvalidInput(
            "profile avatar kind must be image".to_string(),
        ));
    }
    let filename = avatar.filename.trim().to_string();
    if filename.is_empty() || filename.len() > PROFILE_AVATAR_FILENAME_MAX_LENGTH {
        return Err(BrokerError::InvalidInput(format!(
            "profile avatar filename must be 1-{PROFILE_AVATAR_FILENAME_MAX_LENGTH} characters"
        )));
    }
    let mime_type = avatar.mime_type.trim().to_ascii_lowercase();
    if !matches!(
        mime_type.as_str(),
        "image/png" | "image/jpeg" | "image/gif" | "image/webp" | "image/heic" | "image/heif"
    ) || mime_type.len() > PROFILE_AVATAR_MIME_TYPE_MAX_LENGTH
    {
        return Err(BrokerError::InvalidInput(
            "profile avatar must use a supported raster image type".to_string(),
        ));
    }
    let data = avatar.data.trim().to_string();
    let decoded = decode_b64(&data).map_err(|_| {
        BrokerError::InvalidInput("profile avatar data must be base64url".to_string())
    })?;
    if decoded.is_empty() || decoded.len() > PROFILE_AVATAR_MAX_BYTES {
        return Err(BrokerError::InvalidInput(format!(
            "profile avatar must be 1-{PROFILE_AVATAR_MAX_BYTES} bytes"
        )));
    }
    Ok(AccountAvatar {
        kind,
        filename,
        mime_type,
        data,
    })
}

/// The MP4 bytes of a video avatar upload. The broker checks only the type, the size and that the
/// file opens with an ISO BMFF `ftyp` box; what is inside is the client's business.
fn decode_avatar_video(mime_type: &str, data: &str) -> Result<Vec<u8>, BrokerError> {
    if mime_type != "video/mp4" {
        return Err(BrokerError::InvalidInput(
            "avatar video must be video/mp4".to_string(),
        ));
    }
    let decoded = decode_b64(data.trim()).map_err(|_| {
        BrokerError::InvalidInput("avatar video data must be base64url".to_string())
    })?;
    if decoded.is_empty() || decoded.len() > PROFILE_AVATAR_VIDEO_MAX_BYTES {
        return Err(BrokerError::InvalidInput(format!(
            "avatar video must be 1-{PROFILE_AVATAR_VIDEO_MAX_BYTES} bytes"
        )));
    }
    if decoded.get(4..8) != Some(b"ftyp".as_slice()) {
        return Err(BrokerError::InvalidInput(
            "avatar video must be an MP4 file starting with an ftyp box".to_string(),
        ));
    }
    Ok(decoded)
}

fn normalize_roster_kind(kind: Option<String>) -> Result<Option<String>, BrokerError> {
    let Some(kind) = kind else {
        return Ok(None);
    };
    let kind = kind.trim().to_ascii_lowercase();
    if !matches!(kind.as_str(), "person" | "bot") {
        return Err(BrokerError::InvalidInput(
            "roster kind must be person or bot".to_string(),
        ));
    }
    Ok(Some(kind))
}

fn normalize_account_kind(kind: Option<String>) -> Result<Option<String>, BrokerError> {
    let Some(kind) = kind else {
        return Ok(None);
    };
    let kind = kind.trim().to_ascii_lowercase();
    if !matches!(kind.as_str(), "person" | "bot") {
        return Err(BrokerError::InvalidInput(
            "account kind must be person or bot".to_string(),
        ));
    }
    Ok(Some(kind))
}

/// A bot's chosen sound: one of the catalog's bot sounds, or none for "" (docs/protocol.md "Notification
/// sounds"). A people sound, or anything else, is refused.
fn normalize_notification_sound(chosen: Option<String>) -> Result<Option<String>, BrokerError> {
    let Some(chosen) = chosen.map(|value| value.trim().to_string()).filter(|value| !value.is_empty())
    else {
        return Ok(None);
    };
    if !BOT_NOTIFICATION_SOUNDS.contains(&chosen.as_str()) {
        return Err(BrokerError::InvalidInput(
            "unknown notification sound".to_string(),
        ));
    }
    Ok(Some(chosen))
}

pub(crate) fn subscription_key(account_a: &str, account_b: &str) -> (String, String) {
    if account_a <= account_b {
        (account_a.to_string(), account_b.to_string())
    } else {
        (account_b.to_string(), account_a.to_string())
    }
}

fn subscription_state_to_db(state: &SubscriptionState) -> &'static str {
    match state {
        SubscriptionState::Requested => "requested",
        SubscriptionState::Accepted => "accepted",
        SubscriptionState::Revoked => "revoked",
    }
}

fn subscription_state_from_db(value: &str) -> SubscriptionState {
    match value {
        "accepted" => SubscriptionState::Accepted,
        "revoked" => SubscriptionState::Revoked,
        _ => SubscriptionState::Requested,
    }
}

fn push_behavior_to_db(value: Option<&PushBehavior>) -> Option<&'static str> {
    value.map(|behavior| match behavior {
        PushBehavior::Notify => "notify",
        PushBehavior::Suppress => "suppress",
    })
}

fn push_behavior_from_db(value: Option<String>) -> Option<PushBehavior> {
    match value.as_deref() {
        Some("notify") => Some(PushBehavior::Notify),
        Some("suppress") => Some(PushBehavior::Suppress),
        _ => None,
    }
}

fn random_contact_bundle_code() -> Result<String, BrokerError> {
    let mut bytes = [0_u8; 12];
    SystemRandom::new()
        .fill(&mut bytes)
        .map_err(|_| BrokerError::Storage("failed to generate contact bundle code".to_string()))?;
    Ok(encode_b64(&bytes))
}

fn random_bytes(rng: &SystemRandom, len: usize) -> Result<Vec<u8>, BrokerError> {
    let mut bytes = vec![0_u8; len];
    rng.fill(&mut bytes)
        .map_err(|_| BrokerError::Storage("random generation failed".to_string()))?;
    Ok(bytes)
}

fn history_limit_from_env() -> usize {
    std::env::var("TAO_HISTORY_LIMIT")
        .ok()
        .and_then(|value| value.parse::<usize>().ok())
        .filter(|value| *value > 0)
        .unwrap_or(HISTORY_DEFAULT_LIMIT)
}

fn storage_error(error: rusqlite::Error) -> BrokerError {
    BrokerError::Storage(error.to_string())
}
