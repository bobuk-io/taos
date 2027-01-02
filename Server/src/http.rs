use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use axum::body::Bytes;
use axum::extract::ws::{Message, WebSocket, WebSocketUpgrade};
use axum::extract::{DefaultBodyLimit, OriginalUri, Path, Query, State};
use axum::http::{HeaderMap, HeaderName, HeaderValue, Method, StatusCode, header};
use axum::response::{Html, IntoResponse, Response};
use axum::routing::{delete, get, post, put};
use axum::{Json, Router};
use ring::rand::{SecureRandom, SystemRandom};
use serde::{Deserialize, Serialize};
use tokio::sync::broadcast;
use tower_http::cors::CorsLayer;

use crate::access_log::{self, AccessLog};
use crate::ai::{AiError, AiGateway};
use crate::apns::{ApnsClient, PushNotificationContext, VoipPushError};
use crate::backup::{self, BackupGate};
use crate::calls::{CALL_SWEEP_INTERVAL, Call, CallRegistry, CallTerms, LiveKitConfig};
use crate::crypto::{decode_b64, encode_b64};
use crate::fcm::{FcmClient, FcmError};
use crate::protocol::{
    AccountAvatarVideoUpload, AccountDeleted, AccountProfileUpdate, AccountPublicResponse,
    AccountRegistration, AccountResponse, AckRequest, KeyBundleUpdate,
    AckResponse, AdminAccountsResponse, AdminChatsResponse, AdminDeleteChatMessagesResponse,
    AdminDeleteMessageResponse, AdminMessagesResponse, BotBroadcastRequest, BotBroadcastResponse,
    BotCallStartRequest, BotIssueTokenRequest, BotSendRequest, BotTokenResponse, BotTokensResponse,
    BotUpdatesResponse, CallAnswerRequest, CallEndRequest, CallJoinResponse, CallResponse, CallStartRequest, CallState,
    CallView, CallsResponse, LiveCallFrame,
    BotWhoamiResponse, ContactBundleCreateRequest, ContactBundleResponse, CreateBotRequest,
    CreateBotResponse, Delegation, DelegationGrant, DelegationsResponse, DeviceRegistration,
    DeviceRemoved, DeviceResponse, HistoryAroundResponse, HistoryResponse, InboxResponse, LiveTicketResponse,
    MapConfigResponse,
    MessageDeleteRequest, MessageDeleteResponse, MessageEnvelope, MiniAppEventAckRequest, MiniAppEventAckResponse, MiniAppEventSendRequest,
    MINI_APP_EVENT_STREAM_MAX, MiniAppEventStreamAckRequest, MiniAppEventStreamAckResponse,
    MiniAppEventsResponse, MiniAppLaunchResponse, MiniAppPublishRequest, MiniAppPublishResponse,
    MiniAppListResponse, MiniAppSummary, MiniAppPinRequest, MiniAppOrderRequest, MiniAppDeleteResponse, MiniAppUpdateRequest,
    MiniAppStateResponse, MiniAppStateUpdateRequest, PROTOCOL_VERSION,
    PendingSubscriptionsResponse, PinMessageRequest, PinnedMessage, PinnedMessagesResponse,
    PresenceResponse, PushTokenRegistration, PushTokenResponse, RosterContact,
    RosterDeleteResponse, RosterEntryUpsert, RosterResponse, ServerAdminConfigRow,
    ServerAdminRequests, ServerAdminServer, ServerAdminSnapshot, ServerAdminWe, ServerInfoResponse, SignedRequest,
    SubscriptionAccept, SubscriptionRequest, SubscriptionResponse, SubscriptionRevoke,
    VoipTokenRegistration, WeMember,
    WeMemberRemoved, WeMembersResponse, WeMembersUpdate,
};
use crate::protocol::{AiCompleteRequest, AiCompleteResponse, AiModelsResponse};
use crate::protocol::{ChatBanner, ChatBannerResponse};
use crate::protocol::{ChatMuteResponse, ChatMutesResponse, ChatReadState, ReadStateResponse};
use crate::protocol::{
    ServerStats, SystemAnnouncementRequest, SystemAnnouncementResponse, SystemMessagesReadRequest,
    SystemMessagesReadResponse, SystemMessagesResponse,
};
use crate::protocol::{
    AccountCircle, AccountCircleUpdate, Invite, InviteLookup, InviteRevoked, InvitesResponse,
};
use crate::store::{
    Broker, BrokerError, DevicePushToken, DeviceVoipToken, InviteCreate, ReadReport, Removal,
};

mod guard;
mod transfers;

const LIVE_TICKET_TTL_SECONDS: i64 = 30;
const HISTORY_DEFAULT_PAGE: usize = 200;
const ADMIN_MESSAGES_DEFAULT_PAGE: usize = 200;
const ADMIN_TOKEN_HEADER: &str = "x-tao-admin-token";
const PUSH_NOTIFICATION_MIN_INTERVAL_SECONDS: u64 = 3;
const LIVE_DELIVERY_CHANNEL_CAPACITY: usize = 128;
const MINI_APP_EVENT_STREAM_MAX_WAIT_SECONDS: f64 = 30.0;
/// A waiting event-stream read is woken by `MiniAppEventSignals`; it also looks again this often,
/// in case a wake-up was ever missed.
const MINI_APP_EVENT_RECHECK: Duration = Duration::from_secs(5);
/// `GET /v1/bot-api/calls` long-polls at most this long (docs/protocol.md "Calls").
const CALL_POLL_MAX_WAIT_SECONDS: f64 = 25.0;
/// A live socket is pinged this often, and closed when a ping goes unanswered this long: a socket
/// whose peer vanished (a phone that lost its network) must not stay "online", and an idle one must
/// not be cut by the proxy's idle timeout. The native clients do not ping on their own.
#[derive(Debug, Clone, Copy)]
struct LiveKeepalive {
    interval: Duration,
    pong_timeout: Duration,
}

const LIVE_KEEPALIVE: LiveKeepalive = LiveKeepalive {
    interval: Duration::from_secs(20),
    pong_timeout: Duration::from_secs(20),
};

/// The browser-only reference client, served as a single self-contained page.
const WEB_APP_HTML: &str = include_str!("../web/app.html");
/// The browser-only moderation panel for admin-token authenticated operators.
const ADMIN_APP_HTML: &str = include_str!("../web/admin.html");
/// The root landing page served at `/`.
const LANDING_HTML: &str = include_str!("../web/index.html");
/// Public legal, support, and bot-developer pages served at `/privacy`, `/terms`, `/support`, and `/bots`.
const PRIVACY_HTML: &str = include_str!("../web/privacy.html");
const TERMS_HTML: &str = include_str!("../web/terms.html");
const SUPPORT_HTML: &str = include_str!("../web/support.html");
const BOTS_HTML: &str = include_str!("../web/bots.html");
/// Native client screenshots embedded into the binary for the root landing page.
const SHOT_CHATS_LIST: &[u8] = include_bytes!("../web/screenshots/chats-list.webp");
const SHOT_CHAT_MEDIA_VOICE: &[u8] = include_bytes!("../web/screenshots/chat-media-voice.webp");
const SHOT_BOT_BUTTONS: &[u8] = include_bytes!("../web/screenshots/bot-buttons.webp");
const SHOT_QR_IDENTITY: &[u8] = include_bytes!("../web/screenshots/qr-identity.webp");
const SHOT_WORKSPACE_GROUP_DARK: &[u8] =
    include_bytes!("../web/screenshots/workspace-group-dark.webp");
/// The Baukode encoder of the landing page: Baukode/src/{codec,content,draw}.js in one file, which
/// Server/web/test/baukode.test.js checks.
const BAUKODE_JS: &str = include_str!("../web/baukode.js");
/// The pages' fonts (Server/web/fonts), so that they ask no other server for anything.
const FONT_FILES: &[(&str, &[u8])] = &[
    ("rubik-cyrillic.woff2", include_bytes!("../web/fonts/rubik-cyrillic.woff2")),
    ("rubik-latin.woff2", include_bytes!("../web/fonts/rubik-latin.woff2")),
    ("ibm-plex-mono-regular-cyrillic.woff2", include_bytes!("../web/fonts/ibm-plex-mono-regular-cyrillic.woff2")),
    ("ibm-plex-mono-regular-latin.woff2", include_bytes!("../web/fonts/ibm-plex-mono-regular-latin.woff2")),
    ("ibm-plex-mono-medium-cyrillic.woff2", include_bytes!("../web/fonts/ibm-plex-mono-medium-cyrillic.woff2")),
    ("ibm-plex-mono-medium-latin.woff2", include_bytes!("../web/fonts/ibm-plex-mono-medium-latin.woff2")),
    ("ibm-plex-mono-semibold-cyrillic.woff2", include_bytes!("../web/fonts/ibm-plex-mono-semibold-cyrillic.woff2")),
    ("ibm-plex-mono-semibold-latin.woff2", include_bytes!("../web/fonts/ibm-plex-mono-semibold-latin.woff2")),
    ("fonts.css", include_bytes!("../web/fonts/fonts.css")),
];
/// The server stats page template served at `/info/stats`. Values are HTML-escaped before
/// placeholder substitution.
const SERVER_INFO_HTML: &str = include_str!("../web/server-info.html");
/// The landing page of an invitation link, `/invite/<code>` (docs/protocol.md "Invites"). It reads
/// the code from its own URL and looks it up itself.
const INVITE_HTML: &str = include_str!("../web/invite.html");
/// `GET /v1/invites/{code}` answers at most this many lookups per window, all callers together.
const INVITE_LOOKUPS_PER_WINDOW: u32 = 60;
const INVITE_LOOKUP_WINDOW: Duration = Duration::from_secs(60);
/// docs/protocol.md "Downloads": the builds an invitation's page serves, counted like its lookups but
/// apart from them, so downloads never crowd out the page.
const INVITE_DOWNLOADS_PER_WINDOW: u32 = 30;

#[derive(Clone)]
pub struct AppState {
    broker: Arc<Broker>,
    live_deliveries: Arc<LiveDeliveryHub>,
    mini_app_events: Arc<MiniAppEventSignals>,
    presence: Arc<PresenceTracker>,
    apns: Option<Arc<ApnsClient>>,
    fcm: Option<Arc<FcmClient>>,
    /// The map styles from TAO_MAP_STYLE_URL; `None` without one (see `map_config`).
    maps: Option<Arc<MapConfigResponse>>,
    /// Calls (docs/protocol.md "Calls"): `None` when LiveKit is not configured.
    livekit: Option<Arc<LiveKitConfig>>,
    /// The client a request waits for LiveKit's server API with.
    livekit_client: reqwest::Client,
    /// The AI gateway (docs/protocol.md "AI Gateway"): `None` unless TAO_AI_PROVIDER is set.
    ai: Option<Arc<AiGateway>>,
    calls: Arc<CallRegistry>,
    live_tickets: Arc<LiveTicketStore>,
    mini_app_tickets: Arc<Mutex<HashMap<String, MiniAppTicket>>>,
    push_limiter: Arc<PushNotificationLimiter<(MessageEnvelope, PushNotificationContext)>>,
    live_keepalive: LiveKeepalive,
    invite_lookups: Arc<LookupLimiter>,
    /// `GET /invite/{code}/download/{platform}`, in the same window as the lookups.
    invite_downloads: Arc<LookupLimiter>,
    /// `GET /v1/admin/backup` runs one at a time.
    backups: Arc<BackupGate>,
    /// Refused operator tokens (docs/protocol.md "Admin token").
    admin_tokens: Arc<AdminTokenGuard>,
    /// Refusals on the unsigned transfer routes (docs/protocol.md "Account transfer v2").
    transfer_attempts: Arc<transfers::TransferAttempts>,
}

/// A fixed window of lookups for the whole broker: the public invitation lookup has no caller to
/// count by (it is unsigned and usually behind a proxy). The code's length is what keeps codes from
/// being guessed; this only keeps the route from being a free oracle.
struct LookupLimiter {
    limit: u32,
    window: Duration,
    state: Mutex<(Instant, u32)>,
}

impl LookupLimiter {
    fn new(limit: u32, window: Duration) -> Self {
        Self {
            limit,
            window,
            state: Mutex::new((Instant::now(), 0)),
        }
    }

    fn admit(&self) -> bool {
        let mut state = self.state.lock().expect("lookup limiter lock");
        let now = Instant::now();
        if now.duration_since(state.0) >= self.window {
            *state = (now, 0);
        }
        if state.1 >= self.limit {
            return false;
        }
        state.1 += 1;
        true
    }
}

/// Every route takes bodies up to this, except the ones below and the file uploads, which have
/// their own bounds.
pub(crate) const DEFAULT_BODY_LIMIT: usize = 6 * 1024 * 1024;
/// The envelope routes (`/v1/messages`, `/v1/saved-messages`, `/v1/delegated-messages`,
/// `/v1/bot-api/messages`): a legacy inline attachment rides inside the ciphertext, so these take
/// more than the default — but not any amount, since the broker reads the whole body into memory
/// and stores it as one row. Lazy encrypted files carry anything bigger (docs/protocol.md
/// "Messages").
pub(crate) const MESSAGE_BODY_LIMIT: usize = 32 * 1024 * 1024;

pub fn router() -> Router {
    router_with_broker(Arc::new(Broker::new()))
}

pub fn router_with_broker(broker: Arc<Broker>) -> Router {
    let apns = match ApnsClient::from_env() {
        Ok(client) => client.map(Arc::new),
        Err(error) => {
            eprintln!("APNs disabled: {error}");
            None
        }
    };
    let fcm = match FcmClient::from_env() {
        Ok(client) => client.map(Arc::new),
        Err(error) => {
            eprintln!("FCM disabled: {error}");
            None
        }
    };
    let maps = map_config(
        std::env::var("TAO_MAP_STYLE_URL").ok(),
        std::env::var("TAO_MAP_DARK_STYLE_URL").ok(),
    );
    let livekit = match LiveKitConfig::from_env() {
        Ok(config) => config.map(Arc::new),
        Err(error) => {
            eprintln!("calls disabled: {error}");
            None
        }
    };
    let ai = match AiGateway::from_env() {
        Ok(gateway) => gateway.map(Arc::new),
        Err(error) => {
            eprintln!("AI gateway disabled: {error}");
            None
        }
    };
    router_with_services(broker, apns, fcm, maps.map(Arc::new), livekit, ai)
}

/// The MapLibre styles clients draw maps with (docs/protocol.md "Maps"): TAO_MAP_STYLE_URL and the
/// optional TAO_MAP_DARK_STYLE_URL, which defaults to it. `None` without a style: clients draw no
/// map. They may carry the map provider's key, so they are never logged.
fn map_config(
    style_url: Option<String>,
    dark_style_url: Option<String>,
) -> Option<MapConfigResponse> {
    let present = |value: Option<String>| {
        value
            .map(|value| value.trim().to_string())
            .filter(|value| !value.is_empty())
    };
    let style_url = present(style_url)?;
    let dark_style_url = present(dark_style_url).unwrap_or_else(|| style_url.clone());
    Some(MapConfigResponse {
        style_url,
        dark_style_url,
    })
}

fn router_with_services(
    broker: Arc<Broker>,
    apns: Option<Arc<ApnsClient>>,
    fcm: Option<Arc<FcmClient>>,
    maps: Option<Arc<MapConfigResponse>>,
    livekit: Option<Arc<LiveKitConfig>>,
    ai: Option<Arc<AiGateway>>,
) -> Router {
    router_with_keepalive(broker, apns, fcm, maps, livekit, ai, LIVE_KEEPALIVE)
}

fn router_with_keepalive(
    broker: Arc<Broker>,
    apns: Option<Arc<ApnsClient>>,
    fcm: Option<Arc<FcmClient>>,
    maps: Option<Arc<MapConfigResponse>>,
    livekit: Option<Arc<LiveKitConfig>>,
    ai: Option<Arc<AiGateway>>,
    live_keepalive: LiveKeepalive,
) -> Router {
    let live_deliveries = Arc::new(LiveDeliveryHub::default());
    let calls = {
        let live_deliveries = live_deliveries.clone();
        let rooms = livekit.clone().map(crate::calls::LiveKitRooms::new);
        Arc::new(CallRegistry::new(move |call| {
            publish_call(&live_deliveries, call);
            // docs/protocol.md "Calls": an ended call's room goes, with whoever is still in it.
            if let Some(rooms) = &rooms {
                rooms.close(call);
            }
        }))
    };
    match broker.ensure_server_admin_app() {
        Ok(None) if broker.admin_account_id().is_some() => eprintln!(
            "TAO_ADMIN_ACCOUNT_ID names no person account yet; the Server Admin app appears once \
             that account exists and lists its Mini Apps"
        ),
        Ok(_) => {}
        Err(error) => eprintln!("the Server Admin app could not be set up: {error:?}"),
    }
    // docs/protocol.md "Handing over to a new admin": after TAO_ADMIN_ACCOUNT_ID changed, the
    // previous admins read their groups again and hand them over.
    if let Err(error) = broker.note_pending_hand_overs() {
        eprintln!("pending hand-overs could not be announced: {error:?}");
    }
    // The broker's housekeeping: devices nobody uses go to sleep (TAO_DEVICE_DORMANT_DAYS) and are
    // forgotten in the end (TAO_DEVICE_FORGET_DAYS).
    if tokio::runtime::Handle::try_current().is_ok() {
        tokio::spawn(sleep_idle_devices_forever(
            broker.clone(),
            live_deliveries.clone(),
        ));
        tokio::spawn(sweep_mini_app_events_forever(broker.clone()));
        if livekit.is_some() {
            tokio::spawn(sweep_calls_forever(calls.clone()));
        }
    }

    let file_body_limit = broker.file_body_limit();
    let raw_file_body_limit = broker.raw_file_body_limit();
    let state = AppState {
        broker,
        live_deliveries,
        mini_app_events: Arc::new(MiniAppEventSignals::default()),
        presence: Arc::new(PresenceTracker::default()),
        apns,
        fcm,
        maps,
        livekit,
        livekit_client: crate::calls::livekit_client(crate::calls::LIVEKIT_INTERACTIVE_TIMEOUT),
        ai,
        calls,
        live_tickets: Arc::new(LiveTicketStore::default()),
        mini_app_tickets: Arc::new(Mutex::new(HashMap::new())),
        push_limiter: Arc::new(PushNotificationLimiter::new(
            push_notification_min_interval(),
        )),
        live_keepalive,
        invite_lookups: Arc::new(LookupLimiter::new(
            INVITE_LOOKUPS_PER_WINDOW,
            INVITE_LOOKUP_WINDOW,
        )),
        invite_downloads: Arc::new(LookupLimiter::new(
            INVITE_DOWNLOADS_PER_WINDOW,
            INVITE_LOOKUP_WINDOW,
        )),
        backups: Arc::new(BackupGate::default()),
        admin_tokens: Arc::new(AdminTokenGuard::new()),
        transfer_attempts: Arc::new(transfers::TransferAttempts::new()),
    };
    if let Err(problem @ (AdminTokenProblem::TooShort | AdminTokenProblem::Placeholder)) =
        admin_token()
    {
        eprintln!("TAO_ADMIN_TOKEN is {}: the admin API is off", problem.describe());
    }
    if tokio::runtime::Handle::try_current().is_ok() {
        tokio::spawn(resend_wipe_signals_forever(state.clone()));
        // Subscribed and measured now, before any request can write one: none goes untold.
        let posted = crate::store::system_posted();
        let told = state.broker.system_messages_watermark().unwrap_or(0);
        tokio::spawn(tell_system_messages_forever(state.clone(), posted, told));
    }
    Router::new()
        .route("/", get(landing_page))
        .route("/privacy", get(privacy_page))
        .route("/privacy-policy", get(privacy_page))
        .route("/terms", get(terms_page))
        .route("/eula", get(terms_page))
        .route("/support", get(support_page))
        .route("/account-deletion", get(support_page))
        .route("/bots", get(bots_page))
        .route("/docs/bots", get(bots_page))
        .route("/assets/screenshots/{name}", get(screenshot_asset))
        .route("/assets/fonts/{name}", get(font_asset))
        .route("/assets/baukode.js", get(baukode_script))
        .route("/health", get(health))
        .route("/info/stats", get(server_info_page))
        .route("/app", get(web_app))
        .route("/admin", get(admin_app))
        .route("/v1/server-info", get(server_info_json))
        .route("/v1/server-info/stats", get(server_stats_json))
        .route("/v1/system-messages", get(read_system_messages))
        .route("/v1/system-messages/read", put(mark_system_messages_read))
        .route("/v1/server-admin/system-messages", post(server_admin_announce))
        .route("/v1/accounts", post(register_account))
        .route("/v1/invites/{code}", get(lookup_invite))
        .route("/invite/{code}", get(invite_page))
        .route("/invite/{code}/download/{platform}", get(invite_download))
        .route("/v1/accounts/me", delete(delete_own_account))
        .route("/v1/accounts/me/profile", put(update_account_profile))
        .route("/v1/accounts/me/keys", put(update_account_keys))
        .route("/v1/accounts/me/keys/rotate", post(rotate_account_keys))
        .route("/v1/accounts/me/freeze", get(read_own_freeze))
        .route("/v1/accounts/{account_id}", get(read_account))
        .route("/v1/accounts/{account_id}/avatar", get(read_account_avatar))
        .route(
            "/v1/accounts/me/avatar-video",
            put(set_avatar_video).delete(delete_avatar_video),
        )
        .route(
            "/v1/accounts/{account_id}/avatar-video",
            get(read_avatar_video),
        )
        .route("/v1/devices", post(register_device).get(list_devices))
        .route("/v1/devices/{device_id}/wipe", post(wipe_sibling_device))
        .route("/v1/devices/{device_id}/wiped", post(acknowledge_wipe))
        .route("/v1/devices/{device_id}/sign-out", post(sign_out_device))
        .route("/v1/devices/{device_id}/key", put(set_device_key))
        .route("/v1/devices/{device_id}/key-package", get(read_key_package))
        // docs/protocol.md "Account transfer v2".
        .route("/v1/transfers", post(transfers::open_transfer))
        .route(
            "/v1/transfers/{transfer_id}",
            get(transfers::read_transfer).delete(transfers::cancel_transfer),
        )
        .route("/v1/transfers/{transfer_id}/join", post(transfers::join_transfer))
        .route(
            "/v1/transfers/{transfer_id}/payload",
            put(transfers::seal_transfer).get(transfers::fetch_transfer_payload),
        )
        .route(
            "/v1/devices/{device_id}/push-token",
            post(register_push_token),
        )
        .route(
            "/v1/devices/{device_id}/voip-token",
            post(register_voip_token),
        )
        .route("/v1/blocks", get(read_blocks))
        .route("/v1/blocks/{account_id}", put(block_account).delete(unblock_account))
        .route("/v1/subscriptions/request", post(request_subscription))
        .route("/v1/subscriptions/pending", get(pending_subscriptions))
        .route("/v1/subscriptions/accept", post(accept_subscription))
        .route("/v1/subscriptions/revoke", post(revoke_subscription))
        .route("/v1/roster", get(read_roster))
        .route(
            "/v1/roster/{contact_account_id}",
            put(upsert_roster_entry).delete(remove_roster_entry),
        )
        .route("/v1/presence/{account_id}", get(read_presence))
        .route("/v1/contact-bundles", post(create_contact_bundle))
        .route("/v1/contact-bundles/{code}", get(read_contact_bundle))
        // Message sends carry their attachments inline in the encrypted envelope, so they take
        // bodies of any size; every other route keeps the router-wide limit below.
        .route(
            "/v1/messages",
            post(send_message).layer(DefaultBodyLimit::max(MESSAGE_BODY_LIMIT)),
        )
        .route(
            "/v1/delegated-messages",
            post(send_delegated_message).layer(DefaultBodyLimit::max(MESSAGE_BODY_LIMIT)),
        )
        .route("/v1/messages/delete", post(delete_messages))
        .route("/v1/we", get(read_we_chat))
        .route("/v1/we/messages", post(send_we_message))
        .route("/v1/we/document", put(put_we_document))
        .route("/v1/we/revisions", get(read_we_revisions))
        .route("/v1/groups", get(read_groups))
        .route("/v1/groups/{group_id}", get(read_group).put(put_group))
        .route("/v1/groups/{group_id}/revisions", get(read_group_revisions))
        .route("/v1/groups/{group_id}/leave", post(leave_group))
        .route(
            "/v1/groups/{group_id}/messages",
            post(send_group_message).layer(DefaultBodyLimit::max(MESSAGE_BODY_LIMIT)),
        )
        .route(
            "/v1/saved-messages",
            post(send_saved_message).layer(DefaultBodyLimit::max(MESSAGE_BODY_LIMIT)),
        )
        .route("/v1/files", post(upload_file).layer(DefaultBodyLimit::max(file_body_limit)))
        .route(
            "/v1/files/raw/{recipient}",
            post(upload_raw_file).layer(DefaultBodyLimit::max(raw_file_body_limit)),
        )
        .route("/v1/files/{file_id}", get(download_file))
        .route("/v1/files/{file_id}/readers", post(add_file_reader))
        .route("/v1/accounts/me/file-vault", get(get_file_vault).put(set_file_vault))
        .route("/v1/bot-api/files", post(bot_upload_file).layer(DefaultBodyLimit::max(file_body_limit)))
        .route(
            "/v1/bot-api/files/raw/{recipient}",
            post(bot_upload_raw_file).layer(DefaultBodyLimit::max(raw_file_body_limit)),
        )
        .route("/v1/bot-api/files/{file_id}", get(bot_download_file))
        .route("/v1/delegations", get(read_delegations))
        .route(
            "/v1/delegations/{delegate_account_id}",
            put(grant_delegation).delete(revoke_delegation),
        )
        .route(
            "/v1/chats/{peer_account_id}/pins",
            get(read_chat_pins).post(pin_chat_message),
        )
        .route(
            "/v1/chats/{peer_account_id}/pins/{pin_id}",
            delete(unpin_chat_message),
        )
        .route("/v1/chats/{peer_account_id}/read", put(report_chat_read))
        .route("/v1/read-state", get(read_read_state))
        .route("/v1/chats/{peer_account_id}/mute", put(mute_chat).delete(unmute_chat))
        .route("/v1/mutes", get(read_mutes))
        .route("/v1/chats/{bot_account_id}/banner", get(read_chat_banner))
        .route(
            "/v1/bot/chats/{viewer_account_id}/banner",
            get(read_bot_chat_banner)
                .put(set_bot_chat_banner)
                .delete(clear_bot_chat_banner),
        )
        .route("/v1/admin/accounts", get(admin_accounts))
        .route("/v1/admin/backup", get(admin_backup))
        .route("/v1/admin/chats", get(admin_chats))
        .route(
            "/v1/admin/chats/{account_a}/{account_b}/messages",
            delete(admin_delete_chat_messages),
        )
        .route("/v1/server-admin", get(server_admin_snapshot))
        .route(
            "/v1/server-admin/invites",
            get(server_admin_invites).post(server_admin_create_invite),
        )
        .route(
            "/v1/server-admin/invites/{code}",
            delete(server_admin_revoke_invite),
        )
        .route(
            "/v1/server-admin/accounts/{account_id}/circle",
            put(server_admin_set_circle),
        )
        .route(
            "/v1/server-admin/accounts/{account_id}/default-contacts",
            put(server_admin_default_contacts),
        )
        .route(
            "/v1/server-admin/accounts/{account_id}/technical",
            put(server_admin_set_technical),
        )
        .route(
            "/v1/server-admin/we/members",
            get(read_we_members).put(set_we_members),
        )
        .route(
            "/v1/server-admin/we/members/{account_id}",
            put(add_we_member).delete(remove_we_member),
        )
        .route(
            "/v1/server-admin/accounts/{account_id}",
            delete(server_admin_delete_account),
        )
        .route(
            "/v1/server-admin/accounts/{account_id}/devices/{device_id}",
            delete(server_admin_remove_device),
        )
        .route(
            "/v1/server-admin/accounts/{account_id}/devices/{device_id}/wipe",
            post(server_admin_wipe_device),
        )
        .route(
            "/v1/server-admin/accounts/{account_id}/wipe",
            post(server_admin_wipe_account),
        )
        // docs/protocol.md "Signed orders": what waits for the admin's signature, and the signatures.
        .route("/v1/server-admin/wipe-orders", get(server_admin_wipe_orders))
        .route(
            "/v1/server-admin/accounts/{account_id}/devices/{device_id}/wipe/order",
            put(server_admin_sign_wipe_order),
        )
        .route(
            "/v1/server-admin/accounts/{account_id}/statement",
            put(server_admin_sign_deletion),
        )
        .route(
            "/v1/server-admin/accounts/{account_id}/freeze",
            post(server_admin_freeze_account),
        )
        .route(
            "/v1/server-admin/accounts/{account_id}/unfreeze",
            post(server_admin_unfreeze_account),
        )
        .route("/v1/server-admin/files/scan", post(server_admin_scan_files))
        .route("/v1/server-admin/reports", get(server_admin_reports))
        .route(
            "/v1/server-admin/reports/{report_id}/resolve",
            post(server_admin_resolve_report),
        )
        .route("/v1/reports", post(create_report))
        .route("/v1/server-admin/files/report", get(server_admin_files_report))
        .route("/v1/bot-api/bots", post(bot_create))
        .route(
            "/v1/bot-api/bots/{account_id}/tokens",
            get(bot_list_tokens).post(bot_issue_token),
        )
        .route(
            "/v1/bot-api/bots/{account_id}/tokens/{token_id}",
            delete(bot_revoke_token),
        )
        .route("/v1/bot-api/whoami", get(bot_whoami))
        .route("/v1/mini-apps", get(list_mini_apps))
        .route("/v1/mini-apps/order", put(order_mini_apps))
        .route("/v1/mini-apps/{instance_id}", delete(delete_mini_app))
        .route("/v1/mini-apps/{instance_id}/pin", put(pin_mini_app))
        .route("/v1/bot-api/mini-apps/{instance_id}", delete(bot_delete_mini_app).patch(bot_update_mini_app))
        .route("/v1/mini-apps/{instance_id}/icon", get(mini_app_icon))
        .route("/v1/bot-api/mini-apps", post(bot_publish_mini_app))
        .route(
            "/v1/bot-api/mini-apps/{instance_id}/state",
            get(bot_read_mini_app_state).put(bot_write_mini_app_state),
        )
        .route(
            "/v1/bot-api/mini-apps/events",
            get(bot_read_mini_app_event_stream),
        )
        .route(
            "/v1/bot-api/mini-apps/events/ack",
            post(bot_ack_mini_app_event_stream),
        )
        .route(
            "/v1/bot-api/mini-apps/{instance_id}/events",
            get(bot_read_mini_app_events),
        )
        .route(
            "/v1/bot-api/mini-apps/{instance_id}/events/ack",
            post(bot_ack_mini_app_events),
        )
        .route(
            "/v1/mini-apps/{instance_id}/state",
            get(read_mini_app_state).put(write_mini_app_state),
        )
        .route(
            "/v1/mini-apps/{instance_id}/events",
            post(send_mini_app_event),
        )
        .route("/v1/mini-apps/{instance_id}/launch", post(launch_mini_app))
        .route("/mini-apps/{instance_id}", get(mini_app_document))
        .route("/v1/bot-api/profile", put(bot_update_profile))
        .route(
            "/v1/bot-api/messages",
            post(bot_send).layer(DefaultBodyLimit::max(MESSAGE_BODY_LIMIT)),
        )
        .route("/v1/bot-api/messages/delete", post(bot_delete_messages))
        .route("/v1/bot-api/updates", get(bot_read_updates))
        .route("/v1/bot-api/updates/ack", post(bot_ack_updates))
        .route("/v1/bot-api/broadcast", post(bot_broadcast))
        .route(
            "/v1/bot-api/calls",
            get(bot_read_calls).post(bot_start_call),
        )
        .route("/v1/bot-api/calls/{call_id}/answer", post(bot_answer_call))
        .route("/v1/bot-api/calls/{call_id}/end", post(bot_end_call))
        .route("/v1/admin/messages", get(admin_messages))
        .route("/v1/admin/messages/send", post(admin_send_message))
        .route(
            "/v1/admin/messages/{message_id}",
            delete(admin_delete_message),
        )
        .route("/v1/maps/config", get(read_map_config))
        .route("/v1/ai/models", get(ai_models))
        .route("/v1/ai/complete", post(ai_complete))
        .route("/v1/calls", get(list_calls).post(start_call))
        .route("/v1/calls/{call_id}/answer", post(answer_call))
        .route("/v1/calls/{call_id}/video", post(start_call_video))
        .route("/v1/calls/{call_id}/end", post(end_call))
        .route("/v1/live-tickets", post(create_live_ticket))
        .route("/v1/live/{device_id}", get(live_delivery))
        .route("/v1/inbox/{device_id}", get(read_inbox))
        .route("/v1/inbox/{device_id}/ack", post(ack_inbox))
        .route(
            "/v1/history/{device_id}/around/{message_id}",
            get(read_history_around),
        )
        .route("/v1/history/{device_id}", get(read_history))
        // Browsers cannot attach x-tao-* headers to a WebSocket and call the API cross-origin, so
        // a permissive CORS policy is safe here: every route is individually signed (or single-use
        // ticketed), so there is no ambient authority for CORS to protect.
        .layer(DefaultBodyLimit::max(DEFAULT_BODY_LIMIT))
        // docs/protocol.md "Limits": the credential checked before the body is read, a
        // deadline for each request and a turn for each big body. A layer added later runs
        // earlier, so a request is authenticated before it waits for a turn.
        .layer(axum::middleware::from_fn_with_state(
            Arc::new(guard::RouteLimits::from_env()),
            guard::limit_route,
        ))
        .layer(axum::middleware::from_fn_with_state(
            state.clone(),
            guard::authenticate_before_body,
        ))
        .layer(axum::middleware::from_fn(stamp_arrival))
        .layer(axum::middleware::map_response(json_errors))
        .layer(CorsLayer::permissive())
        .layer(axum::middleware::from_fn(no_cors_for_admin))
        .layer(axum::middleware::from_fn_with_state(
            Arc::new(AccessLog::from_env()),
            access_log::middleware,
        ))
        .with_state(state)
}

/// The operator's and the server admin's routes answer no other origin: the CORS headers the
/// permissive layer added (preflights included) are taken off again, so a page elsewhere cannot
/// drive them from a browser that holds the token. The broker's own pages are same-origin.
async fn no_cors_for_admin(
    request: axum::extract::Request,
    next: axum::middleware::Next,
) -> Response {
    let admin = {
        let path = request.uri().path();
        path.starts_with("/v1/admin/") || path.starts_with("/v1/server-admin/")
    };
    let mut response = next.run(request).await;
    if admin {
        let headers = response.headers_mut();
        let cors: Vec<HeaderName> = headers
            .keys()
            .filter(|name| name.as_str().starts_with("access-control-"))
            .cloned()
            .collect();
        for name in cors {
            headers.remove(name);
        }
    }
    response
}

/// Every error answer is `{"error": "..."}`, as the protocol promises — also the ones the router and
/// its extractors produce on their own: an unknown route or method (empty bodies), a body over the
/// limit or a query that does not parse (plain text). Their own text becomes the message when it is
/// short; an extractor's 422 becomes the protocol's 400.
async fn json_errors(response: Response) -> Response {
    let status = response.status();
    if !(status.is_client_error() || status.is_server_error()) {
        return response;
    }
    let is_json = response
        .headers()
        .get(header::CONTENT_TYPE)
        .and_then(|value| value.to_str().ok())
        .is_some_and(|value| value.starts_with("application/json"));
    if is_json {
        return response;
    }
    let (parts, body) = response.into_parts();
    let text = axum::body::to_bytes(body, 1024)
        .await
        .ok()
        .and_then(|bytes| String::from_utf8(bytes.to_vec()).ok())
        .map(|text| text.trim().to_string())
        .filter(|text| !text.is_empty() && text.len() <= 300);
    let status = if status == StatusCode::UNPROCESSABLE_ENTITY {
        StatusCode::BAD_REQUEST
    } else {
        status
    };
    let message = text.unwrap_or_else(|| {
        status
            .canonical_reason()
            .unwrap_or("request failed")
            .to_lowercase()
    });
    let mut answer = (status, Json(ErrorBody { error: message })).into_response();
    // Keep what the original said about itself, such as `Allow` on a 405.
    for (name, value) in parts.headers.iter() {
        if name != header::CONTENT_TYPE && name != header::CONTENT_LENGTH {
            answer.headers_mut().insert(name.clone(), value.clone());
        }
    }
    answer
}

#[derive(Serialize)]
struct ErrorBody {
    error: String,
}

async fn landing_page(State(state): State<AppState>) -> Html<String> {
    let install_block = state
        .broker
        .install_url()
        .filter(|url| url.starts_with("https://") || url.starts_with("http://"))
        .map(|url| {
            format!(
                "<a class=\"btn\" href=\"{}\" data-i18n=\"download\">Download TaoS</a>",
                escape_html(url)
            )
        })
        .unwrap_or_default();
    Html(LANDING_HTML.replace("{{install_block}}", &install_block))
}

fn render_support_page(template: &str, support_email: Option<&str>) -> String {
    let (en, ru, uk) = match support_email {
        Some(email) => {
            let escaped = escape_html(email);
            (
                format!(
                    "<p>For support, privacy, or abuse inquiries, contact <a href=\"mailto:{escaped}\">{escaped}</a>.</p>"
                ),
                format!(
                    "<p>По вопросам поддержки, конфиденциальности или жалоб пишите на <a href=\"mailto:{escaped}\">{escaped}</a>.</p>"
                ),
                format!(
                    "<p>З питань підтримки, конфіденційності або скарг пишіть на <a href=\"mailto:{escaped}\">{escaped}</a>.</p>"
                ),
            )
        }
        None => (
            "<p class=\"muted\">Please contact the administrator of the TaoS server that issued your invitation.</p>".to_string(),
            "<p class=\"muted\">По всем вопросам обращайтесь к администратору сервера TaoS, который выдал вам приглашение.</p>".to_string(),
            "<p class=\"muted\">З усіх питань звертайтеся до адміністратора сервера TaoS, який видав вам запрошення.</p>".to_string(),
        ),
    };
    template
        .replace("{{support_block_en}}", &en)
        .replace("{{support_block_ru}}", &ru)
        .replace("{{support_block_uk}}", &uk)
}

async fn privacy_page(State(state): State<AppState>) -> Html<String> {
    Html(render_support_page(
        PRIVACY_HTML,
        state.broker.support_email(),
    ))
}

async fn terms_page(State(state): State<AppState>) -> Html<String> {
    Html(render_support_page(TERMS_HTML, state.broker.support_email()))
}

async fn support_page(State(state): State<AppState>) -> Html<String> {
    Html(render_support_page(
        SUPPORT_HTML,
        state.broker.support_email(),
    ))
}

async fn bots_page() -> Html<&'static str> {
    Html(BOTS_HTML)
}

async fn font_asset(Path(name): Path<String>) -> Result<Response, ApiError> {
    let Some((name, bytes)) = FONT_FILES.iter().find(|(file, _)| *file == name) else {
        return Err(ApiError {
            status: StatusCode::NOT_FOUND,
            message: "not found".to_string(),
            extra: None,
        });
    };
    let kind = if name.ends_with(".css") { "text/css; charset=utf-8" } else { "font/woff2" };
    Ok(page_asset(kind, bytes))
}

async fn baukode_script() -> Response {
    page_asset("text/javascript; charset=utf-8", BAUKODE_JS.as_bytes())
}

fn page_asset(kind: &'static str, bytes: &'static [u8]) -> Response {
    (
        [
            (header::CONTENT_TYPE, kind),
            (header::CACHE_CONTROL, "public, max-age=86400"),
            (HeaderName::from_static("x-content-type-options"), "nosniff"),
        ],
        bytes,
    )
        .into_response()
}

async fn screenshot_asset(Path(name): Path<String>) -> Result<Response, ApiError> {
    let bytes: &'static [u8] = match name.as_str() {
        "chats-list.webp" => SHOT_CHATS_LIST,
        "chat-media-voice.webp" => SHOT_CHAT_MEDIA_VOICE,
        "bot-buttons.webp" => SHOT_BOT_BUTTONS,
        "qr-identity.webp" => SHOT_QR_IDENTITY,
        "workspace-group-dark.webp" => SHOT_WORKSPACE_GROUP_DARK,
        _ => {
            return Err(ApiError {
                status: StatusCode::NOT_FOUND,
                message: "not found".to_string(),
                extra: None,
            })
        }
    };
    Ok((
        [
            (header::CONTENT_TYPE, "image/webp"),
            (header::CACHE_CONTROL, "public, max-age=86400"),
            (HeaderName::from_static("x-content-type-options"), "nosniff"),
        ],
        bytes,
    )
        .into_response())
}

async fn web_app() -> impl IntoResponse {
    static CSP: std::sync::OnceLock<String> = std::sync::OnceLock::new();
    (
        page_security_headers(CSP.get_or_init(|| page_csp(WEB_APP_HTML))),
        Html(WEB_APP_HTML),
    )
}

async fn admin_app() -> impl IntoResponse {
    static CSP: std::sync::OnceLock<String> = std::sync::OnceLock::new();
    (
        page_security_headers(CSP.get_or_init(|| page_csp(ADMIN_APP_HTML))),
        Html(ADMIN_APP_HTML),
    )
}

/// The headers `/app` and `/admin` go out with: their policy, no framing, no sniffing, no referrer.
fn page_security_headers(csp: &str) -> [(HeaderName, HeaderValue); 4] {
    [
        (
            header::CONTENT_SECURITY_POLICY,
            HeaderValue::from_str(csp).expect("a CSP is a valid header value"),
        ),
        (header::X_FRAME_OPTIONS, HeaderValue::from_static("DENY")),
        (header::X_CONTENT_TYPE_OPTIONS, HeaderValue::from_static("nosniff")),
        (header::REFERRER_POLICY, HeaderValue::from_static("no-referrer")),
    ]
}

/// The Content-Security-Policy of a page with inline scripts: only those scripts run (by their
/// SHA-256), with the modules they import from esm.sh; the page talks to whichever broker the
/// person enters (https, or http on a test machine), shows its avatars, and is never framed.
fn page_csp(html: &str) -> String {
    use base64::Engine as _;
    use sha2::Digest as _;
    let hashes: Vec<String> = inline_scripts(html)
        .map(|script| {
            let digest = sha2::Sha256::digest(script.as_bytes());
            format!("'sha256-{}'", base64::engine::general_purpose::STANDARD.encode(digest))
        })
        .collect();
    format!(
        "default-src 'none'; script-src {} https://esm.sh; style-src 'unsafe-inline'; \
         img-src 'self' https: http: data: blob:; connect-src 'self' https: wss: http: ws:; \
         base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
        hashes.join(" ")
    )
}

/// The text of each inline `<script>` element, as the browser hashes it.
fn inline_scripts(html: &str) -> impl Iterator<Item = &str> {
    html.split("<script").skip(1).filter_map(|rest| {
        let (attributes, body) = rest.split_once('>')?;
        if attributes.contains("src=") {
            return None;
        }
        body.split_once("</script>").map(|(script, _)| script)
    })
}

async fn health() -> Json<HealthResponse> {
    Json(HealthResponse {
        status: "ok".to_string(),
    })
}

/// docs/protocol.md "Server stats": unsigned, so its `stats` are all 0 — older Apple clients need the
/// field — and the counts are at `GET /v1/server-info/stats`.
async fn server_info_json(State(state): State<AppState>) -> Json<ServerInfoResponse> {
    let mut info = server_info(&state);
    info.stats = ServerStats::default();
    Json(info)
}

/// `GET /v1/server-info/stats`: the counts, for any active device's signed request or the
/// operator's token.
async fn server_stats_json(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<ServerStats>, ApiError> {
    if headers.contains_key(ADMIN_TOKEN_HEADER) {
        verify_admin_request(&state, &headers)?;
    } else {
        verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    }
    Ok(Json(server_stats(&state)))
}

async fn server_info_page(State(state): State<AppState>) -> Html<String> {
    let info = server_info(&state);
    Html(render_server_info_page(&info))
}

fn server_stats(state: &AppState) -> ServerStats {
    let mut stats = state.broker.stats();
    let presence = state.presence.stats();
    stats.online_account_count = presence.online_account_count;
    stats.online_device_count = presence.online_device_count;
    stats
}

/// Everything the broker says about itself, its counts included: the public routes leave the counts
/// out, the Server Admin snapshot keeps them.
fn server_info(state: &AppState) -> ServerInfoResponse {
    let stats = server_stats(state);

    let file_vault = state.broker.file_vault_info().ok().flatten();
    let mut capabilities = vec![
        "server-trusted-bots".to_string(),
        "mini-apps".to_string(),
        "mini-apps-launchpad".to_string(),
        "mini-apps-icons".to_string(),
        "mini-apps-order".to_string(),
        "mini-apps-events".to_string(),
        "saved-messages".to_string(),
        "encrypted-files".to_string(),
        "avatar-video".to_string(),
        "we-chat".to_string(),
        "message-delete".to_string(),
        "we-files".to_string(),
        "read-state".to_string(),
        "raw-file-upload".to_string(),
        "invites".to_string(),
        "key-bundle-v2".to_string(),
        "blocks".to_string(),
        "reports".to_string(),
        "device-wipe".to_string(),
        "account-freeze".to_string(),
        "envelope-v2".to_string(),
        "supersede".to_string(),
        "groups".to_string(),
        "key-rotation".to_string(),
        "we-signed".to_string(),
        "technical-accounts".to_string(),
        "system-messages".to_string(),
        "request-v2".to_string(),
        "signed-stats".to_string(),
        "clock-skew".to_string(),
        "app-lock-exempt".to_string(),
        "signed-orders".to_string(),
        // docs/protocol.md "Device request keys", "Request canon v3".
        "device-keys-v2".to_string(),
        "request-v3".to_string(),
        // docs/protocol.md "Account transfer v2".
        "transfer-v2".to_string(),
        // docs/protocol.md "Muted chats", "Push tags and extra pushes".
        "chat-mute".to_string(),
        "push-tags".to_string(),
        // docs/protocol.md "Signing out".
        "device-sign-out".to_string(),
    ];
    if file_vault.is_some() {
        capabilities.push("file-vault".into());
    }
    if state.fcm.is_some() {
        capabilities.push("fcm-push".into());
    }
    if state.broker.server_admin().ok().flatten().is_some() {
        capabilities.push("server-admin".into());
    }
    if state.maps.is_some() {
        capabilities.push("maps".into());
    }
    if state.livekit.is_some() {
        capabilities.push("calls".into());
        capabilities.push("calls-video".into());
    }
    if state.ai.is_some() {
        capabilities.push("ai-gateway".into());
    }
    ServerInfoResponse {
        name: "TaoS".to_string(),
        version: env!("CARGO_PKG_VERSION").to_string(),
        protocol_version: PROTOCOL_VERSION.to_string(),
        server_time: crate::clock::unix_seconds(),
        stats,
        capabilities,
        file_vault,
        registration: state.broker.registration_mode().name().to_string(),
        install_url: state.broker.install_url().map(str::to_string),
        public_url: state.broker.public_url().map(str::to_string),
        app_lock: crate::protocol::AppLockInfo {
            min_interval_seconds: app_lock_min_interval_seconds(),
        },
        group_bot: state.broker.group_bot(),
    }
}

/// docs/protocol.md "App lock interval": the default is an hour, the most a day.
const APP_LOCK_DEFAULT_MIN_INTERVAL_SECONDS: u64 = 3600;
const APP_LOCK_MAX_MIN_INTERVAL_SECONDS: u64 = 86_400;

/// TAO_APP_LOCK_MIN_INTERVAL_SECONDS in effect: a whole number of seconds, at most a day; anything
/// else (unset, empty, not a number, negative) is the hour.
fn app_lock_min_interval_seconds() -> u64 {
    app_lock_min_interval_from(std::env::var("TAO_APP_LOCK_MIN_INTERVAL_SECONDS").ok().as_deref())
}

fn app_lock_min_interval_from(value: Option<&str>) -> u64 {
    value
        .and_then(|value| value.trim().parse::<u64>().ok())
        .map(|seconds| seconds.min(APP_LOCK_MAX_MIN_INTERVAL_SECONDS))
        .unwrap_or(APP_LOCK_DEFAULT_MIN_INTERVAL_SECONDS)
}

/// `/info/stats`: what the server is and can do, never its counts (docs/protocol.md "Server stats").
fn render_server_info_page(info: &ServerInfoResponse) -> String {
    let capability_items = info
        .capabilities
        .iter()
        .map(|capability| format!("<li><code>{}</code></li>", escape_html(capability)))
        .collect::<String>();

    [
        ("{{name}}", escape_html(&info.name)),
        ("{{version}}", escape_html(&info.version)),
        ("{{protocol}}", escape_html(&info.protocol_version)),
        ("{{server_time}}", info.server_time.to_string()),
        ("{{capability_items}}", capability_items),
    ]
    .into_iter()
    .fold(
        SERVER_INFO_HTML.to_string(),
        |page, (placeholder, value)| page.replace(placeholder, &value),
    )
}
fn escape_html(value: &str) -> String {
    value
        .replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
        .replace('\'', "&#39;")
}

/// `POST /v1/accounts` (docs/protocol.md "Registration", "Invites"). The operator's token waives
/// the invitation; a wrong token is refused, but only after the account's own conflicts (410, 409),
/// which always come first.
async fn register_account(
    State(state): State<AppState>,
    headers: HeaderMap,
    body: Bytes,
) -> Result<Json<AccountResponse>, ApiError> {
    let request: AccountRegistration = serde_json::from_slice(&body)?;
    let operator = match headers
        .contains_key(ADMIN_TOKEN_HEADER)
        .then(|| verify_admin_request(&state, &headers))
    {
        None => false,
        Some(Ok(())) => true,
        Some(Err(error)) => {
            state.broker.registration_conflict(&request)?;
            return Err(error);
        }
    };
    Ok(Json(state.broker.register_account_as(request, operator)?))
}

/// `GET /v1/invites/{code}`: public, rate-limited, and says only whether the code works now.
async fn lookup_invite(
    State(state): State<AppState>,
    Path(code): Path<String>,
) -> Result<Response, ApiError> {
    if !state.invite_lookups.admit() {
        return Err(ApiError {
            status: StatusCode::TOO_MANY_REQUESTS,
            message: "too many invite lookups".to_string(),
            extra: None,
        });
    }
    let lookup: InviteLookup = state.broker.invite_lookup(&code)?;
    let mut response = Json(lookup).into_response();
    response
        .headers_mut()
        .insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    Ok(response)
}

/// The landing page of `https_link`, for any code: the page looks the code up itself. Its policy
/// lets only its own inline script run and only its own broker be fetched from.
async fn invite_page(Path(_code): Path<String>) -> Response {
    static CSP: std::sync::OnceLock<String> = std::sync::OnceLock::new();
    let mut response = Html(INVITE_HTML).into_response();
    let headers = response.headers_mut();
    headers.insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    headers.insert(
        HeaderName::from_static("referrer-policy"),
        HeaderValue::from_static("no-referrer"),
    );
    headers.insert(
        HeaderName::from_static("x-content-type-options"),
        HeaderValue::from_static("nosniff"),
    );
    headers.insert(header::X_FRAME_OPTIONS, HeaderValue::from_static("DENY"));
    headers.insert(
        header::CONTENT_SECURITY_POLICY,
        HeaderValue::from_str(CSP.get_or_init(|| invite_page_csp(INVITE_HTML)))
            .expect("a CSP is a valid header value"),
    );
    response
}

/// The invitation page's Content-Security-Policy: its inline scripts by their SHA-256, inline
/// styles, its `data:` logo, and requests to its own origin only.
fn invite_page_csp(html: &str) -> String {
    use base64::Engine as _;
    use sha2::Digest as _;
    let hashes: Vec<String> = inline_scripts(html)
        .map(|script| {
            let digest = sha2::Sha256::digest(script.as_bytes());
            format!("'sha256-{}'", base64::engine::general_purpose::STANDARD.encode(digest))
        })
        .collect();
    format!(
        "default-src 'none'; script-src {}; style-src 'unsafe-inline'; img-src data:; \
         connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
        hashes.join(" ")
    )
}

/// `GET /invite/{code}/download/{platform}` (docs/protocol.md "Downloads"): the build of one platform
/// from TAO_DOWNLOADS_DIR, while the invitation may still be installed with. Anything else — no such
/// invitation, expired, revoked, an unknown platform, no build, no directory — is the same `404`.
async fn invite_download(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path((code, platform)): Path<(String, String)>,
) -> Result<Response, ApiError> {
    if !state.invite_downloads.admit() {
        return Err(ApiError {
            status: StatusCode::TOO_MANY_REQUESTS,
            message: "too many invite downloads".to_string(),
            extra: None,
        });
    }
    let broker = state.broker.clone();
    let found = tokio::task::spawn_blocking(move || broker.invite_download(&code, &platform))
        .await
        .map_err(|_| {
            ApiError::broker(BrokerError::Storage("download lookup failed".to_string()))
        })??;
    let Some(download) = found else {
        return Err(ApiError {
            status: StatusCode::NOT_FOUND,
            message: "not found".to_string(),
            extra: None,
        });
    };
    Ok(crate::downloads::response(&download, &headers).await)
}

/// The signed account deletes itself (docs/protocol.md "Deleting an account").
async fn delete_own_account(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<AccountDeleted>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    // docs/protocol.md "Signed orders": `{"statement": …}`, or `{}` from a client from before.
    let request = crate::store::SignedOrderRequest::parse(&body)?;
    let removal = state.broker.delete_account(
        &signed.account_id,
        crate::store::WipeBy::Account,
        request.statement.as_ref(),
    )?;
    end_live_sockets(&state, Some(&removal));
    Ok(Json(AccountDeleted {
        account_id: signed.account_id,
        deleted: true,
    }))
}

async fn read_account(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(account_id): Path<String>,
    body: Bytes,
) -> Result<Json<AccountPublicResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    // docs/protocol.md "Who sees an account's devices": device ids only for those close to it.
    Ok(Json(state.broker.account_public_for(&signed.account_id, &account_id)?))
}

async fn read_account_avatar(
    State(state): State<AppState>,
    Path(account_id): Path<String>,
) -> Result<Response, ApiError> {
    let account = state.broker.account_public(&account_id)?;
    let Some(avatar) = account.avatar else {
        return Err(ApiError {
            status: StatusCode::NOT_FOUND,
            message: "avatar not found".to_string(),
            extra: None,
        });
    };
    let bytes = decode_b64(&avatar.data).map_err(|_| ApiError {
        status: StatusCode::INTERNAL_SERVER_ERROR,
        message: "stored avatar is invalid".to_string(),
        extra: None,
    })?;
    let mut response = bytes.into_response();
    if let Ok(content_type) = HeaderValue::from_str(&avatar.mime_type) {
        response
            .headers_mut()
            .insert(header::CONTENT_TYPE, content_type);
    }
    response.headers_mut().insert(
        header::CACHE_CONTROL,
        HeaderValue::from_static("public, max-age=300"),
    );
    response.headers_mut().insert(
        HeaderName::from_static("x-content-type-options"),
        HeaderValue::from_static("nosniff"),
    );
    response.headers_mut().insert(
        HeaderName::from_static("content-security-policy"),
        HeaderValue::from_static("sandbox; default-src 'none'"),
    );
    Ok(response)
}

async fn set_avatar_video(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<AccountPublicResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    let upload: AccountAvatarVideoUpload = serde_json::from_slice(&body)?;
    Ok(Json(
        state.broker.set_avatar_video(&signed.account_id, upload)?,
    ))
}

async fn delete_avatar_video(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<AccountPublicResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    Ok(Json(state.broker.delete_avatar_video(&signed.account_id)?))
}

async fn read_avatar_video(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path(account_id): Path<String>,
) -> Result<Response, ApiError> {
    let Some(video) = state.broker.avatar_video(&account_id)? else {
        return Err(ApiError {
            status: StatusCode::NOT_FOUND,
            message: "avatar video not found".to_string(),
            extra: None,
        });
    };
    let etag = format!("\"{}\"", video.sha256);
    let not_modified = headers
        .get(header::IF_NONE_MATCH)
        .and_then(|value| value.to_str().ok())
        .is_some_and(|value| etag_matches(value, &etag));
    let mut response = if not_modified {
        StatusCode::NOT_MODIFIED.into_response()
    } else {
        let mut response = video.data.into_response();
        if let Ok(content_type) = HeaderValue::from_str(&video.mime_type) {
            response
                .headers_mut()
                .insert(header::CONTENT_TYPE, content_type);
        }
        response
    };
    if let Ok(etag) = HeaderValue::from_str(&etag) {
        response.headers_mut().insert(header::ETAG, etag);
    }
    response.headers_mut().insert(
        header::CACHE_CONTROL,
        HeaderValue::from_static("public, max-age=300"),
    );
    response.headers_mut().insert(
        HeaderName::from_static("x-content-type-options"),
        HeaderValue::from_static("nosniff"),
    );
    response.headers_mut().insert(
        HeaderName::from_static("content-security-policy"),
        HeaderValue::from_static("sandbox; default-src 'none'"),
    );
    Ok(response)
}

/// Whether an If-None-Match header names `etag`, weakly or not, or is `*`.
fn etag_matches(if_none_match: &str, etag: &str) -> bool {
    if_none_match.split(',').any(|candidate| {
        let tag = candidate.trim();
        let tag = tag.strip_prefix("W/").unwrap_or(tag);
        tag == "*" || tag == etag
    })
}

async fn update_account_profile(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<AccountPublicResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    let request: AccountProfileUpdate = serde_json::from_slice(&body)?;
    Ok(Json(
        state
            .broker
            .update_account_profile(&signed.account_id, request)?,
    ))
}

/// docs/protocol.md "Key bundle v2": an account adds the checkable signature over its own keys.
async fn update_account_keys(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<AccountPublicResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    let request: KeyBundleUpdate = serde_json::from_slice(&body)?;
    Ok(Json(state.broker.update_account_keys(&signed.account_id, request)?))
}

// ---- Key rotation (docs/protocol.md "Key rotation and device keys") ----

/// `POST /v1/accounts/me/keys/rotate`: the account reissues its keys. The live sockets of its other
/// devices close, so they reconnect, are told `key_rotated` and fetch their package.
async fn rotate_account_keys(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<AccountPublicResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    let request: crate::protocol::KeyRotationRequest = serde_json::from_slice(&body)?;
    let (account, others) = state
        .broker
        .rotate_keys(&signed.account_id, &signed.device_id, request)?;
    for device_id in others {
        state.live_deliveries.close(&signed.account_id, Some(&device_id));
    }
    Ok(Json(account))
}

/// `PUT /v1/devices/{device_id}/key`, signed by that device: its own key, certified by the account.
async fn set_device_key(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(device_id): Path<String>,
    body: Bytes,
) -> Result<Json<crate::protocol::DeviceKeyResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    // docs/protocol.md "Device request keys": another device's id is 403.
    if signed.device_id != device_id {
        return Err(ApiError {
            status: StatusCode::FORBIDDEN,
            message: "a device registers only its own key".to_string(),
            extra: None,
        });
    }
    let request: crate::protocol::DeviceKeyUpdate = serde_json::from_slice(&body)?;
    Ok(Json(state.broker.set_device_key(
        &signed.account_id,
        &device_id,
        request.device_key,
    )?))
}

/// `GET /v1/devices/{device_id}/key-package`, signed by that device with the current key or a retired
/// one: the package the last rotation left for it.
async fn read_key_package(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(device_id): Path<String>,
    body: Bytes,
) -> Result<Json<crate::protocol::KeyPackageResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    if signed.device_id != device_id {
        return Err(ApiError::broker(BrokerError::InvalidInput(
            "a device fetches only its own package".to_string(),
        )));
    }
    Ok(Json(state.broker.key_package(&signed.account_id, &device_id)?))
}

// ---- System messages (docs/protocol.md "System messages") ----

async fn read_system_messages(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Query(query): Query<SystemMessagesQuery>,
    body: Bytes,
) -> Result<Json<SystemMessagesResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    Ok(Json(state.broker.system_messages(&signed.account_id, query.after, query.limit)?))
}

async fn mark_system_messages_read(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<SystemMessagesReadResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    let request: SystemMessagesReadRequest = serde_json::from_slice(&body)?;
    Ok(Json(state.broker.mark_system_messages_read(&signed.account_id, request.up_to_id)?))
}

/// `POST /v1/server-admin/system-messages`: the admin's announcement to every person.
async fn server_admin_announce(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<SystemAnnouncementResponse>, ApiError> {
    verify_server_admin(&state, &headers, &method, uri.path(), &body)?;
    let request: SystemAnnouncementRequest = serde_json::from_slice(&body)?;
    Ok(Json(state.broker.announce(&request.text)?))
}

/// Tells devices about every system message as it is written, whoever wrote it: the `system` frame
/// to the account's sockets that asked for it, and for a `security` one a push to its devices — but
/// the one the message is about (a new or erased device, the one that reissued the keys).
async fn tell_system_messages_forever(
    state: AppState,
    mut posted: tokio::sync::watch::Receiver<u64>,
    mut told: i64,
) {
    loop {
        if posted.changed().await.is_err() {
            return;
        }
        let broker = state.broker.clone();
        // The writer's transaction holds the database until it ends, so this sees it committed or
        // not at all.
        let fresh = match tokio::task::spawn_blocking(move || broker.system_messages_after(told)).await {
            Ok(Ok(fresh)) => fresh,
            Ok(Err(error)) => {
                eprintln!("reading new system messages failed: {error:?}");
                continue;
            }
            Err(_) => continue,
        };
        for message in fresh {
            told = told.max(message.id);
            tell_system_message(&state, &message);
        }
    }
}

fn tell_system_message(state: &AppState, message: &crate::store::SystemPosted) {
    state.live_deliveries.send_system(&message.account_id, message.id);
    if !message.security || (state.apns.is_none() && state.fcm.is_none()) {
        return;
    }
    let tokens = match state.broker.push_tokens(&message.account_id) {
        Ok(tokens) => tokens,
        Err(error) => {
            eprintln!("push tokens for a system message failed: {error:?}");
            return;
        }
    };
    for token in tokens {
        if message.about_device_id.as_deref() == Some(token.device_id.as_str()) {
            continue;
        }
        tokio::spawn(send_system_push(
            state.apns.clone(),
            state.fcm.clone(),
            token,
            message.id,
            message.code.clone(),
        ));
    }
}

async fn send_system_push(
    apns: Option<Arc<ApnsClient>>,
    fcm: Option<Arc<FcmClient>>,
    token: DevicePushToken,
    system_id: i64,
    code: String,
) {
    let result = if token.platform == "fcm" {
        match fcm {
            Some(fcm) => fcm
                .send_system(&token, system_id, &code)
                .await
                .map_err(|error| error.to_string()),
            None => return,
        }
    } else {
        match apns {
            Some(apns) => apns.send_system(&token, system_id, &code).await,
            None => return,
        }
    };
    if let Err(error) = result {
        eprintln!(
            "the system message push to {}/{} failed: {error}",
            token.account_id, token.device_id
        );
    }
}

// ---- Remote wipe (docs/protocol.md "Remote wipe") ----

/// Sends a new order's signal: the wipe frame to the device's open sockets, which close, and the
/// wipe push to its push token.
fn signal_wipe(state: &AppState, wipe: &crate::store::WipeSignal) {
    // A device being erased leaves the calls it placed or answered (docs/protocol.md "Calls").
    state
        .calls
        .end_for(&wipe.account_id, Some(&wipe.device_id), now_ms());
    state.live_deliveries.send_wipe(
        &wipe.account_id,
        &wipe.device_id,
        &wipe.by,
        wipe.signed.as_ref(),
    );
    push_wipe(state, wipe);
}

/// The wipe push alone (the daily resend: the device has no socket any more).
fn push_wipe(state: &AppState, wipe: &crate::store::WipeSignal) {
    let Some(token) = state
        .broker
        .wipe_push_token_for_device(&wipe.account_id, &wipe.device_id)
    else {
        return;
    };
    tokio::spawn(send_wipe_push(
        state.apns.clone(),
        state.fcm.clone(),
        token,
        wipe.by.clone(),
        wipe.signed.clone(),
    ));
}

async fn send_wipe_push(
    apns: Option<Arc<ApnsClient>>,
    fcm: Option<Arc<FcmClient>>,
    token: DevicePushToken,
    by: String,
    signed: Option<serde_json::Value>,
) {
    let result = if token.platform == "fcm" {
        match fcm {
            Some(fcm) => fcm
                .send_wipe(&token, &token.device_id, &by, signed.as_ref())
                .await
                .map_err(|error| error.to_string()),
            None => return,
        }
    } else {
        match apns {
            Some(apns) => apns.send_wipe(&token, &token.device_id, &by, signed.as_ref()).await,
            None => return,
        }
    };
    if let Err(error) = result {
        eprintln!(
            "the wipe push to {}/{} failed: {error}",
            token.account_id, token.device_id
        );
    }
}

/// How often the broker looks for wipe signals that are due again.
const WIPE_RESIGNAL_INTERVAL: Duration = Duration::from_secs(3600);

/// Sends the wipe push again once a day until the device acknowledges, for 30 days; then its push
/// tokens go (docs/protocol.md "Remote wipe").
async fn resend_wipe_signals_forever(state: AppState) {
    loop {
        resend_wipe_signals(&state, crate::clock::unix_millis());
        tokio::time::sleep(WIPE_RESIGNAL_INTERVAL).await;
    }
}

fn resend_wipe_signals(state: &AppState, now: i64) {
    match state.broker.due_wipe_signals(now) {
        Ok((due, dropped)) => {
            for wipe in &due {
                push_wipe(state, wipe);
            }
            if dropped > 0 {
                println!("push tokens of {dropped} unacknowledged wipes older than 30 days dropped");
            }
        }
        Err(error) => eprintln!("resending wipe signals failed: {error:?}"),
    }
}

/// `GET /v1/devices`: the signed account's devices for its Settings.
async fn list_devices(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<crate::protocol::AccountDevicesResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    Ok(Json(state.broker.account_devices(
        &signed.account_id,
        &signed.device_id,
        &state.live_deliveries.connected(),
    )?))
}

/// `POST /v1/devices/{device_id}/wipe`, signed by another device of the same account.
async fn wipe_sibling_device(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(device_id): Path<String>,
    body: Bytes,
) -> Result<Json<crate::protocol::DeviceWipeOrder>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    // docs/protocol.md "Signed orders": `{"order": …}`, or `{}` from a client from before.
    let request = crate::store::SignedOrderRequest::parse(&body)?;
    let (order, signal) = state.broker.order_device_wipe(
        &signed.account_id,
        &device_id,
        crate::store::WipeBy::Account,
        Some(&signed.account_id),
        Some((&signed.account_id, &signed.device_id)),
        request.order.as_ref(),
    )?;
    if signal {
        signal_wipe_now(&state, &order);
    }
    Ok(Json(order))
}

/// The signal of `order` as the broker keeps it now, the signed order included once there is one.
fn signal_wipe_now(state: &AppState, order: &crate::protocol::DeviceWipeOrder) {
    let wipe = state
        .broker
        .wipe_signal(&order.account_id, &order.device_id)
        .ok()
        .flatten()
        .unwrap_or_else(|| crate::store::WipeSignal {
            account_id: order.account_id.clone(),
            device_id: order.device_id.clone(),
            by: order.wipe.by.clone(),
            signed: None,
        });
    signal_wipe(state, &wipe);
}

/// docs/protocol.md "Signed orders": an admin order or deletion waits for the admin's signature, so
/// the admin's client hears of it (its groups revision) and asks. A failure here is only a missed
/// hint: the client also reads the list when it starts.
fn tell_admin_client(state: &AppState) {
    match state.broker.note_we_list_changed() {
        Ok(changed) => announce_groups(state, &changed),
        Err(error) => eprintln!("an order waits for the admin's signature, but the admin was not told: {error:?}"),
    }
}

/// `GET /v1/server-admin/wipe-orders` (docs/protocol.md "Signed orders").
async fn server_admin_wipe_orders(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<crate::protocol::WipeOrdersResponse>, ApiError> {
    verify_server_admin(&state, &headers, &method, uri.path(), &body)?;
    Ok(Json(state.broker.unsigned_orders()?))
}

/// Only the server admin's own device signs an order: the operator's token has no key.
fn admin_signer(signed: Option<SignedRequest>) -> Result<SignedRequest, ApiError> {
    signed.ok_or_else(|| ApiError {
        status: StatusCode::FORBIDDEN,
        message: "only the server admin signs orders".to_string(),
        extra: None,
    })
}

/// `PUT /v1/server-admin/accounts/{account_id}/devices/{device_id}/wipe/order`: the admin's signature
/// on an order it made; a new one is signalled again.
async fn server_admin_sign_wipe_order(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path((account_id, device_id)): Path<(String, String)>,
    body: Bytes,
) -> Result<Json<crate::protocol::DeviceWipeOrder>, ApiError> {
    let signed = admin_signer(verify_server_admin(&state, &headers, &method, uri.path(), &body)?)?;
    let request = crate::store::SignedOrderRequest::parse(&body)?;
    let order = request.order.ok_or_else(|| {
        ApiError::broker(BrokerError::InvalidInput("the body needs an order".to_string()))
    })?;
    let (answer, newly) = state
        .broker
        .sign_admin_wipe_order(&signed.account_id, &account_id, &device_id, &order)?;
    if newly {
        signal_wipe_now(&state, &answer);
    }
    Ok(Json(answer))
}

/// `PUT /v1/server-admin/accounts/{account_id}/statement`: the admin's signature on a deletion it made.
async fn server_admin_sign_deletion(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(account_id): Path<String>,
    body: Bytes,
) -> Result<Json<crate::protocol::AccountDeletionSigned>, ApiError> {
    let signed = admin_signer(verify_server_admin(&state, &headers, &method, uri.path(), &body)?)?;
    let request = crate::store::SignedOrderRequest::parse(&body)?;
    let statement = request.statement.ok_or_else(|| {
        ApiError::broker(BrokerError::InvalidInput("the body needs a statement".to_string()))
    })?;
    state
        .broker
        .sign_admin_deletion(&signed.account_id, &account_id, &statement)?;
    Ok(Json(crate::protocol::AccountDeletionSigned {
        account_id,
        deleted: true,
        signed: true,
    }))
}

/// `POST /v1/devices/{device_id}/wiped`: the wiped device says it has erased itself.
async fn acknowledge_wipe(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(device_id): Path<String>,
    body: Bytes,
) -> Result<Json<crate::protocol::DeviceWipeAck>, ApiError> {
    let signed = parse_signed_headers(&headers)?;
    state.broker.verify_signed_request_received(
        &signed,
        method.as_str(),
        uri.path(),
        &body,
        true,
        received_at(&headers),
    )?;
    if signed.device_id != device_id {
        return Err(ApiError::broker(BrokerError::InvalidInput(
            "a device acknowledges only its own wipe".to_string(),
        )));
    }
    match state.broker.acknowledge_wipe(&signed.account_id, &device_id)? {
        None => Err(ApiError::broker(BrokerError::InvalidInput(
            "no wipe was ordered for this device".to_string(),
        ))),
        Some(first) => {
            if first {
                state
                    .live_deliveries
                    .close(&signed.account_id, Some(&device_id));
            }
            Ok(Json(crate::protocol::DeviceWipeAck {
                device_id,
                wiped: true,
            }))
        }
    }
}

/// `POST /v1/devices/{device_id}/sign-out` (docs/protocol.md "Signing out"): the device leaves its
/// account. Only its own request key signs it, never the key the account's devices share.
async fn sign_out_device(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(device_id): Path<String>,
    body: Bytes,
) -> Result<Json<crate::protocol::DeviceSignedOut>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    if !signed.signed_by_device() {
        return Err(ApiError::broker(BrokerError::DeviceKeyRequired));
    }
    if signed.device_id != device_id {
        return Err(ApiError::broker(BrokerError::InvalidInput(
            "a device signs out only itself".to_string(),
        )));
    }
    let says_last_device = crate::store::says_last_device(&body)?;
    let removal = state
        .broker
        .sign_out_device(&signed.account_id, &device_id, says_last_device)?;
    end_live_sockets(&state, removal.as_ref());
    Ok(Json(crate::protocol::DeviceSignedOut {
        device_id,
        signed_out: true,
    }))
}

/// `POST /v1/server-admin/accounts/{account_id}/devices/{device_id}/wipe`.
async fn server_admin_wipe_device(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path((account_id, device_id)): Path<(String, String)>,
    body: Bytes,
) -> Result<Json<crate::protocol::DeviceWipeOrder>, ApiError> {
    let signed = verify_server_admin(&state, &headers, &method, uri.path(), &body)?;
    let (order, new) = state.broker.order_device_wipe(
        &account_id,
        &device_id,
        crate::store::WipeBy::Admin,
        signed.as_ref().map(|signed| signed.account_id.as_str()),
        signed
            .as_ref()
            .map(|signed| (signed.account_id.as_str(), signed.device_id.as_str())),
        None,
    )?;
    if new {
        signal_wipe_now(&state, &order);
        tell_admin_client(&state);
    }
    Ok(Json(order))
}

/// `POST /v1/server-admin/accounts/{account_id}/wipe`: every device but the admin's signing one.
async fn server_admin_wipe_account(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(account_id): Path<String>,
    body: Bytes,
) -> Result<Json<crate::protocol::DeviceWipeOrders>, ApiError> {
    let signed = verify_server_admin(&state, &headers, &method, uri.path(), &body)?;
    let orders = state.broker.order_account_wipe(
        &account_id,
        signed.as_ref().map(|signed| signed.account_id.as_str()),
        signed
            .as_ref()
            .map(|signed| (signed.account_id.as_str(), signed.device_id.as_str())),
    )?;
    let mut devices = Vec::with_capacity(orders.len());
    let any_new = orders.iter().any(|(_, new)| *new);
    for (order, new) in orders {
        if new {
            signal_wipe_now(&state, &order);
        }
        devices.push(order);
    }
    if any_new {
        tell_admin_client(&state);
    }
    Ok(Json(crate::protocol::DeviceWipeOrders {
        account_id,
        devices,
    }))
}

// ---- Blocking (docs/protocol.md "Blocking") ----

async fn read_blocks(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<crate::protocol::BlocksResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    Ok(Json(crate::protocol::BlocksResponse {
        blocks: state.broker.blocks(&signed.account_id)?,
    }))
}

async fn block_account(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(account_id): Path<String>,
    body: Bytes,
) -> Result<Json<crate::protocol::AccountBlock>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    Ok(Json(state.broker.block_account(&signed.account_id, &account_id)?))
}

async fn unblock_account(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(account_id): Path<String>,
    body: Bytes,
) -> Result<Json<crate::protocol::AccountUnblocked>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    Ok(Json(state.broker.unblock_account(&signed.account_id, &account_id)?))
}

async fn register_device(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<DeviceResponse>, ApiError> {
    let signed = parse_signed_headers(&headers)?;
    state.broker.verify_signed_request_received(
        &signed,
        method.as_str(),
        uri.path(),
        &body,
        false,
        received_at(&headers),
    )?;
    let request: DeviceRegistration = serde_json::from_slice(&body)?;

    Ok(Json(state.broker.add_device_signed(
        &signed.account_id,
        request,
        signed.signed_by_device(),
    )?))
}

async fn register_push_token(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(device_id): Path<String>,
    body: Bytes,
) -> Result<Json<PushTokenResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    if signed.device_id != device_id {
        return Err(ApiError::broker(BrokerError::InvalidInput(
            "signed device and push-token device must match".to_string(),
        )));
    }
    let request: PushTokenRegistration = serde_json::from_slice(&body)?;
    Ok(Json(state.broker.register_push_token(
        &signed.account_id,
        &signed.device_id,
        request,
    )?))
}

async fn register_voip_token(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(device_id): Path<String>,
    body: Bytes,
) -> Result<Json<PushTokenResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    if signed.device_id != device_id {
        return Err(ApiError::broker(BrokerError::InvalidInput(
            "signed device and voip-token device must match".to_string(),
        )));
    }
    let request: VoipTokenRegistration = serde_json::from_slice(&body)?;
    Ok(Json(state.broker.register_voip_token(
        &signed.account_id,
        &signed.device_id,
        request,
    )?))
}

async fn request_subscription(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<SubscriptionResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    let request: SubscriptionRequest = serde_json::from_slice(&body)?;

    Ok(Json(
        state
            .broker
            .request_subscription(&signed.account_id, request)?,
    ))
}

async fn pending_subscriptions(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<PendingSubscriptionsResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    Ok(Json(
        state.broker.pending_subscriptions(&signed.account_id)?,
    ))
}

async fn read_roster(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<RosterResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    Ok(Json(
        state.broker.roster(&signed.account_id, &signed.device_id)?,
    ))
}

async fn upsert_roster_entry(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(contact_account_id): Path<String>,
    body: Bytes,
) -> Result<Json<RosterContact>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    let request: RosterEntryUpsert = serde_json::from_slice(&body)?;
    Ok(Json(state.broker.upsert_roster_entry(
        &signed.account_id,
        &signed.device_id,
        &contact_account_id,
        request,
    )?))
}

async fn remove_roster_entry(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(contact_account_id): Path<String>,
    body: Bytes,
) -> Result<Json<RosterDeleteResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    Ok(Json(state.broker.remove_roster_entry(
        &signed.account_id,
        &signed.device_id,
        &contact_account_id,
    )?))
}

async fn accept_subscription(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<SubscriptionResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    let request: SubscriptionAccept = serde_json::from_slice(&body)?;

    Ok(Json(
        state
            .broker
            .accept_subscription(&signed.account_id, request)?,
    ))
}

async fn revoke_subscription(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<SubscriptionResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    let request: SubscriptionRevoke = serde_json::from_slice(&body)?;

    Ok(Json(
        state
            .broker
            .revoke_subscription(&signed.account_id, request)?,
    ))
}

async fn read_presence(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(account_id): Path<String>,
    body: Bytes,
) -> Result<Json<PresenceResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    state.broker.account_public(&account_id)?;
    // docs/protocol.md "Who sees an account's devices": anybody else learns nothing of it.
    if !state.broker.sees_devices_of(&signed.account_id, &account_id)? {
        return Ok(Json(PresenceResponse {
            account_id,
            online: false,
            online_device_ids: Vec::new(),
        }));
    }
    Ok(Json(state.presence.response(&account_id)))
}

async fn create_contact_bundle(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<ContactBundleResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    let request: ContactBundleCreateRequest = serde_json::from_slice(&body)?;
    Ok(Json(
        state
            .broker
            .create_contact_bundle(&signed.account_id, request)?,
    ))
}

async fn read_contact_bundle(
    State(state): State<AppState>,
    Path(code): Path<String>,
) -> Result<Json<ContactBundleResponse>, ApiError> {
    Ok(Json(state.broker.contact_bundle(&code)?))
}

async fn send_message(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<crate::protocol::SendMessageResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    let mut envelope: MessageEnvelope = serde_json::from_slice(&body)?;
    // Only the broker attests delegation, so a sender's claim is dropped. The chat is the sender's
    // and signed (docs/protocol.md "Envelope v2"): a direct message must name none.
    envelope.delegated_by = None;
    let recipient_account_id = envelope.recipient_account_id.clone();
    let should_send_push = envelope.should_send_push_notification();

    let response = state.broker.send_message(&signed, envelope.clone())?;
    fanout_sent_message(
        &state,
        &envelope,
        &response,
        &recipient_account_id,
        should_send_push,
        None,
    );

    Ok(Json(response))
}

/// Deletes messages of one of the signer's chats for both sides (docs/protocol.md "Deleting
/// Messages"). The tombstone the devices apply is the client's own message, sent beside this.
async fn delete_messages(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<MessageDeleteResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    let request: MessageDeleteRequest = serde_json::from_slice(&body)?;
    Ok(Json(state.broker.delete_messages(&signed, request)?))
}

async fn read_we_chat(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<crate::protocol::WeChatResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    Ok(Json(state.broker.we_chat(&signed.account_id)?))
}

/// Every signed list of We the signer may see (docs/protocol.md "We's signed member list").
async fn read_we_revisions(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<crate::protocol::WeRevisionsResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    Ok(Json(state.broker.we_revisions(&signed)?))
}

/// The server admin's next signed list of We (docs/protocol.md "We's signed member list"), or an
/// earlier admin's hand-over of it; everyone whose We changed hears of it on the groups signal.
async fn put_we_document(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<crate::protocol::WeChatResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    let request: crate::protocol::WeDocumentPutRequest = serde_json::from_slice(&body)?;
    let (we, changed) = state.broker.put_we_document(&signed, request)?;
    announce_groups(&state, &changed);
    Ok(Json(we))
}

async fn send_we_message(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<crate::protocol::WeSendResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    let request: crate::protocol::WeSendRequest = serde_json::from_slice(&body)?;
    let (response, deliveries) = state.broker.send_we(&signed, request)?;
    for delivery in &deliveries {
        fanout_sent_message(
            &state,
            &delivery.envelope,
            &delivery.response,
            &delivery.envelope.recipient_account_id,
            delivery.envelope.should_send_push_notification(),
            Some(crate::protocol::WE_CHAT_ID),
        );
    }
    Ok(Json(response))
}

/// `GET /v1/groups` (docs/protocol.md "Groups").
async fn read_groups(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<crate::protocol::GroupsResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    Ok(Json(state.broker.groups(&signed)?))
}

async fn read_group(
    State(state): State<AppState>,
    Path(group_id): Path<String>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<crate::protocol::GroupView>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    Ok(Json(state.broker.group(&signed, &group_id)?))
}

async fn read_group_revisions(
    State(state): State<AppState>,
    Path(group_id): Path<String>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<crate::protocol::GroupRevisionsResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    Ok(Json(state.broker.group_revisions(&signed, &group_id)?))
}

/// The server admin's next revision of a group; everyone whose groups changed hears of it.
async fn put_group(
    State(state): State<AppState>,
    Path(group_id): Path<String>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<crate::protocol::GroupView>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    let request: crate::protocol::GroupPutRequest = serde_json::from_slice(&body)?;
    let (group, changed) = state.broker.put_group(&signed, &group_id, request)?;
    announce_groups(&state, &changed);
    Ok(Json(group))
}

async fn leave_group(
    State(state): State<AppState>,
    Path(group_id): Path<String>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<crate::protocol::GroupView>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    let request: crate::protocol::GroupLeaveRequest = serde_json::from_slice(&body)?;
    let (group, changed) = state.broker.leave_group(&signed, &group_id, request)?;
    announce_groups(&state, &changed);
    Ok(Json(group))
}

/// docs/protocol.md "Groups": `{"type": "groups", "revision": n}` to the sockets that asked.
fn announce_groups(state: &AppState, changed: &crate::store::GroupsChanged) {
    for (account_id, revision) in changed {
        state.live_deliveries.send_groups(account_id, *revision);
    }
}

/// One group message's copies, as We takes them. A thousand signatures take a while to check, so
/// the work runs off the async workers.
async fn send_group_message(
    State(state): State<AppState>,
    Path(group_id): Path<String>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<crate::protocol::WeSendResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    let request: crate::protocol::WeSendRequest = serde_json::from_slice(&body)?;
    let broker = state.broker.clone();
    let chat_id = group_id.clone();
    let (response, deliveries) =
        blocking(move || Ok(broker.send_group(&signed, &chat_id, request)?)).await?;
    for delivery in &deliveries {
        fanout_sent_message(
            &state,
            &delivery.envelope,
            &delivery.response,
            &delivery.envelope.recipient_account_id,
            delivery.envelope.should_send_push_notification(),
            Some(&group_id),
        );
    }
    Ok(Json(response))
}

async fn send_saved_message(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<crate::protocol::SendMessageResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    let mut envelope: MessageEnvelope = serde_json::from_slice(&body)?;
    envelope.delegated_by = None;
    let response = state.broker.send_saved_message(&signed, envelope.clone())?;
    fanout_sent_message(
        &state,
        &envelope,
        &response,
        &envelope.recipient_account_id,
        false,
        None,
    );
    Ok(Json(response))
}

async fn get_file_vault(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<crate::protocol::FileVaultSwitch>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    Ok(Json(state.broker.file_vault_switch(&signed, None)?))
}

async fn set_file_vault(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<crate::protocol::FileVaultSwitch>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    let request: crate::protocol::FileVaultSwitch = serde_json::from_slice(&body)?;
    Ok(Json(state.broker.file_vault_switch(&signed, Some(request.enabled))?))
}

async fn add_file_reader(
    State(state): State<AppState>,
    Path(file_id): Path<String>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<crate::protocol::FileReadersResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    let request: crate::protocol::FileReaderRequest = serde_json::from_slice(&body)?;
    Ok(Json(state.broker.add_file_reader(
        &signed,
        &file_id,
        &request.account_id,
    )?))
}

/// File work (base64, hashing, disk and fsync) runs off the async workers.
async fn blocking<T: Send + 'static>(
    work: impl FnOnce() -> Result<T, ApiError> + Send + 'static,
) -> Result<T, ApiError> {
    tokio::task::spawn_blocking(work).await.map_err(|error| {
        ApiError::broker(BrokerError::Storage(format!("file worker failed: {error}")))
    })?
}

/// An error response from the file routes outside a handler's `Result`.
pub(crate) fn file_error(error: BrokerError) -> Response {
    ApiError::broker(error).into_response()
}

async fn upload_file(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<crate::protocol::FileUploadResponse>, ApiError> {
    blocking(move || {
        let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
        Ok(Json(
            state
                .broker
                .upload_file(&signed, serde_json::from_slice(&body)?)?,
        ))
    })
    .await
}

/// `POST /v1/files/raw/{recipient}`: the ciphertext as the body (docs/protocol.md "Opaque file
/// transport"); the signed path names the recipient, an account id or `we`. The body streams to
/// disk, hashed on the way; the signature over that hash is checked once it is all in, and a
/// refused upload leaves nothing behind.
async fn upload_raw_file(
    State(state): State<AppState>,
    Path(recipient): Path<String>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: axum::body::Body,
) -> Result<Json<crate::protocol::FileUploadResponse>, ApiError> {
    let signed = parse_signed_headers(&headers)?;
    let staged = guard::stage_body(&state.broker, &headers, body).await?;
    blocking(move || {
        state.broker.verify_signed_request_hashed(
            &signed,
            method.as_str(),
            uri.path(),
            staged.sha256(),
            true,
            received_at(&headers),
        )?;
        Ok(Json(state.broker.upload_raw_file(&signed, &recipient, staged.ciphertext())?))
    })
    .await
}

async fn bot_upload_file(
    State(state): State<AppState>,
    headers: HeaderMap,
    body: Bytes,
) -> Result<Json<crate::protocol::FileUploadResponse>, ApiError> {
    blocking(move || {
        let account_id = verify_bot_token(&state, &headers)?;
        Ok(Json(state.broker.upload_bot_file(
            &account_id,
            serde_json::from_slice(&body)?,
        )?))
    })
    .await
}

async fn bot_upload_raw_file(
    State(state): State<AppState>,
    Path(recipient): Path<String>,
    headers: HeaderMap,
    body: axum::body::Body,
) -> Result<Json<crate::protocol::FileUploadResponse>, ApiError> {
    let account_id = verify_bot_token(&state, &headers)?;
    let staged = guard::stage_body(&state.broker, &headers, body).await?;
    blocking(move || {
        Ok(Json(state.broker.upload_raw_bot_file(&account_id, &recipient, staged.ciphertext())?))
    })
    .await
}

async fn bot_download_file(
    State(state): State<AppState>,
    Path(file_id): Path<String>,
    headers: HeaderMap,
) -> Result<Response, ApiError> {
    let file = {
        let headers = headers.clone();
        blocking(move || {
            let account_id = verify_bot_token(&state, &headers)?;
            Ok(state.broker.open_bot_file(&account_id, &file_id)?)
        })
        .await?
    };
    Ok(crate::file_response::file_response(file, &headers).await)
}

/// The bytes stream from disk once the database has said who may read them; a `Range` header
/// resumes a download (docs/protocol.md "Opaque file transport").
async fn download_file(
    State(state): State<AppState>,
    Path(file_id): Path<String>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Response, ApiError> {
    let file = {
        let headers = headers.clone();
        blocking(move || {
            let signed =
                verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
            Ok(state.broker.open_file(&signed, &file_id)?)
        })
        .await?
    };
    Ok(crate::file_response::file_response(file, &headers).await)
}

async fn send_delegated_message(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<crate::protocol::SendMessageResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    let mut envelope: MessageEnvelope = serde_json::from_slice(&body)?;
    let response = state
        .broker
        .send_delegated_message(&signed, envelope.clone())?;
    envelope.delegated_by = Some(signed.account_id);
    let recipient_account_id = envelope.recipient_account_id.clone();
    // A delegated copy is the account's own outgoing message: delivered, never announced.
    fanout_sent_message(&state, &envelope, &response, &recipient_account_id, false, None);

    Ok(Json(response))
}

async fn read_delegations(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<DelegationsResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    Ok(Json(state.broker.delegations(&signed.account_id)?))
}

async fn grant_delegation(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(delegate_account_id): Path<String>,
    body: Bytes,
) -> Result<Json<Delegation>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    let request: DelegationGrant = serde_json::from_slice(&body)?;
    Ok(Json(state.broker.grant_delegation(
        &signed.account_id,
        &delegate_account_id,
        request,
    )?))
}

async fn revoke_delegation(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(delegate_account_id): Path<String>,
    body: Bytes,
) -> Result<StatusCode, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    state
        .broker
        .revoke_delegation(&signed.account_id, &delegate_account_id)?;
    Ok(StatusCode::NO_CONTENT)
}

async fn read_chat_pins(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(peer_account_id): Path<String>,
    body: Bytes,
) -> Result<Json<PinnedMessagesResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    Ok(Json(state.broker.chat_pins(
        &signed.account_id,
        &signed.device_id,
        &peer_account_id,
    )?))
}

async fn pin_chat_message(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(peer_account_id): Path<String>,
    body: Bytes,
) -> Result<Json<PinnedMessage>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    let request: PinMessageRequest = serde_json::from_slice(&body)?;
    Ok(Json(state.broker.pin_message(
        &signed,
        &peer_account_id,
        request,
    )?))
}

async fn unpin_chat_message(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path((peer_account_id, pin_id)): Path<(String, String)>,
    body: Bytes,
) -> Result<Json<PinnedMessage>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    Ok(Json(state.broker.unpin_message(
        &signed.account_id,
        &signed.device_id,
        &peer_account_id,
        &pin_id,
    )?))
}

async fn report_chat_read(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(peer_account_id): Path<String>,
    body: Bytes,
) -> Result<Json<ChatReadState>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    let report = ReadReport::from_json(&serde_json::from_slice(&body)?)?;
    Ok(Json(state.broker.report_read(&signed, &peer_account_id, report)?))
}

async fn read_read_state(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<ReadStateResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    Ok(Json(
        state
            .broker
            .read_state(&signed.account_id, &signed.device_id)?,
    ))
}

/// `PUT /v1/chats/{chat_id}/mute` (docs/protocol.md "Muted chats").
async fn mute_chat(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(chat_id): Path<String>,
    body: Bytes,
) -> Result<Json<ChatMuteResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    let request: serde_json::Value = serde_json::from_slice(&body)?;
    let (answer, changed) = state.broker.mute_chat(&signed, &chat_id, &request)?;
    if changed {
        tell_mutes_changed(&state, &signed.account_id);
    }
    Ok(Json(answer))
}

async fn unmute_chat(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(chat_id): Path<String>,
    body: Bytes,
) -> Result<Json<ChatMuteResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    let (answer, changed) = state.broker.unmute_chat(&signed, &chat_id)?;
    if changed {
        tell_mutes_changed(&state, &signed.account_id);
    }
    Ok(Json(answer))
}

async fn read_mutes(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<ChatMutesResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    Ok(Json(state.broker.mutes(&signed)?))
}

/// The `mutes` frame to the account's sockets that asked for it. The revision is read here, so two
/// changes at once both end on the newest.
fn tell_mutes_changed(state: &AppState, account_id: &str) {
    match state.broker.mutes_revision(account_id) {
        Ok(revision) => state.live_deliveries.send_mutes(account_id, revision),
        Err(error) => eprintln!("telling devices of changed mutes failed: {error:?}"),
    }
}

/// Whether the message push goes unannounced: the recipient muted the chat it is in. A failed read
/// announces it, as before mutes.
fn is_muted(broker: &Broker, recipient_account_id: &str, sender_account_id: &str, chat_id: Option<&str>) -> bool {
    broker
        .is_chat_muted(recipient_account_id, chat_id.unwrap_or(sender_account_id), now_ms())
        .unwrap_or_else(|error| {
            eprintln!("reading a mute failed: {error:?}");
            false
        })
}

async fn read_chat_banner(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(bot_account_id): Path<String>,
    body: Bytes,
) -> Result<Json<ChatBannerResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    Ok(Json(state.broker.chat_banner(
        &signed.account_id,
        &signed.device_id,
        &bot_account_id,
    )?))
}

async fn read_bot_chat_banner(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(viewer_account_id): Path<String>,
    body: Bytes,
) -> Result<Json<ChatBannerResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    Ok(Json(state.broker.bot_chat_banner(
        &signed.account_id,
        &signed.device_id,
        &viewer_account_id,
    )?))
}

async fn set_bot_chat_banner(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(viewer_account_id): Path<String>,
    body: Bytes,
) -> Result<Json<ChatBanner>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    let envelope: MessageEnvelope = serde_json::from_slice(&body)?;
    Ok(Json(state.broker.set_chat_banner(
        &signed,
        &viewer_account_id,
        envelope,
    )?))
}

async fn clear_bot_chat_banner(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(viewer_account_id): Path<String>,
    body: Bytes,
) -> Result<Json<ChatBannerResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    Ok(Json(state.broker.clear_chat_banner(
        &signed.account_id,
        &signed.device_id,
        &viewer_account_id,
    )?))
}

async fn admin_accounts(
    State(state): State<AppState>,
    headers: HeaderMap,
) -> Result<Json<AdminAccountsResponse>, ApiError> {
    verify_admin_request(&state, &headers)?;
    Ok(Json(state.broker.admin_accounts()))
}

async fn admin_chats(
    State(state): State<AppState>,
    headers: HeaderMap,
) -> Result<Json<AdminChatsResponse>, ApiError> {
    verify_admin_request(&state, &headers)?;
    Ok(Json(state.broker.admin_chats()))
}

/// `GET /v1/admin/backup` (docs/protocol.md "Backup"): the broker's state as a tar stream — a
/// manifest, a snapshot of the database and the file store — while it keeps serving. The snapshot
/// is made on the blocking pool before the answer starts, so a failure is still an error status.
async fn admin_backup(
    State(state): State<AppState>,
    headers: HeaderMap,
) -> Result<Response, ApiError> {
    verify_admin_request(&state, &headers)?;
    if state.broker.database_path().is_none() {
        return Err(ApiError {
            status: StatusCode::SERVICE_UNAVAILABLE,
            message: "this broker keeps no database file to back up".to_string(),
            extra: None,
        });
    }
    let running = state.backups.try_start().ok_or_else(|| ApiError {
        status: StatusCode::CONFLICT,
        message: "a backup is already running".to_string(),
        extra: None,
    })?;
    let broker = Arc::clone(&state.broker);
    // `running` goes along, so a request cancelled mid-snapshot still holds the gate until the
    // snapshot is made and deleted again.
    let (prepared, running) = blocking(move || Ok((backup::prepare(&broker)?, running))).await?;
    Ok(backup::response(prepared, running))
}

async fn admin_messages(
    State(state): State<AppState>,
    headers: HeaderMap,
    Query(query): Query<AdminMessagesQuery>,
) -> Result<Json<AdminMessagesResponse>, ApiError> {
    verify_admin_request(&state, &headers)?;
    Ok(Json(state.broker.admin_messages_page(
        query.sender_account_id.as_deref(),
        query.recipient_account_id.as_deref(),
        query.account_a.as_deref(),
        query.account_b.as_deref(),
        query.limit.unwrap_or(ADMIN_MESSAGES_DEFAULT_PAGE),
        query.before,
        query.before_sequence,
    )?))
}

async fn admin_send_message(
    State(state): State<AppState>,
    headers: HeaderMap,
    body: Bytes,
) -> Result<Json<crate::protocol::SendMessageResponse>, ApiError> {
    verify_admin_request(&state, &headers)?;
    let mut envelope: MessageEnvelope = serde_json::from_slice(&body)?;
    envelope.delegated_by = None;
    let recipient_account_id = envelope.recipient_account_id.clone();
    let should_send_push = envelope.should_send_push_notification();
    let response = state.broker.admin_send_message(envelope.clone())?;
    fanout_sent_message(
        &state,
        &envelope,
        &response,
        &recipient_account_id,
        should_send_push,
        None,
    );
    Ok(Json(response))
}

async fn admin_delete_message(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path(message_id): Path<String>,
) -> Result<Json<AdminDeleteMessageResponse>, ApiError> {
    verify_admin_request(&state, &headers)?;
    Ok(Json(state.broker.admin_delete_message(&message_id)?))
}

async fn admin_delete_chat_messages(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path((account_a, account_b)): Path<(String, String)>,
) -> Result<Json<AdminDeleteChatMessagesResponse>, ApiError> {
    verify_admin_request(&state, &headers)?;
    Ok(Json(
        state
            .broker
            .admin_delete_chat_messages(&account_a, &account_b)?,
    ))
}

/// Delivers a stored envelope live and announces it. `chat_id` is the broker's ("we" for a copy of
/// a We message), never what the sender put in the envelope.
fn fanout_sent_message(
    state: &AppState,
    envelope: &MessageEnvelope,
    response: &crate::protocol::SendMessageResponse,
    recipient_account_id: &str,
    should_send_push: bool,
    chat_id: Option<&str>,
) {
    let sender_profile = state
        .broker
        .account_public(&envelope.sender_account_id)
        .ok();
    let has_avatar = sender_profile
        .as_ref()
        .is_some_and(|profile| profile.avatar.is_some());
    let should_send_push = should_send_push && (state.apns.is_some() || state.fcm.is_some());
    let push_context = PushNotificationContext {
        sender_avatar_url: push_avatar_url(
            state.broker.public_url(),
            has_avatar,
            &envelope.sender_account_id,
        ),
        chat_id: chat_id.map(str::to_string),
        quiet: false,
        // docs/protocol.md "Notification sounds": the sender's, family when the sender is not found.
        sound: sender_profile
            .as_ref()
            .map(|profile| profile.notification_sound.clone())
            .unwrap_or_default(),
        // Only members get a copy of a We or group message, and every member may write.
        can_answer: should_send_push
            && (chat_id.is_some()
                || state
                    .broker
                    .may_write_to(recipient_account_id, &envelope.sender_account_id)),
    };
    let mut live_envelope = envelope.clone();
    // docs/protocol.md "Messages": an older sender's push_preview is discarded, here too.
    live_envelope.push_preview = None;
    // docs/protocol.md "What a push carries": a push picture only from a server-trusted bot.
    if live_envelope.push_image_url.is_some()
        && !state.broker.is_server_trusted_bot(&envelope.sender_account_id)
    {
        live_envelope.push_image_url = None;
    }
    live_envelope.server_sequence = Some(response.server_sequence);
    live_envelope.accepted_at_ms = Some(response.accepted_at_ms);
    live_envelope.chat_id = chat_id.map(str::to_string);
    // docs/protocol.md "Muted chats". Muted messages have a push window of their own, so one never
    // makes the first message after the mute a quiet one.
    let muted = should_send_push
        && is_muted(&state.broker, recipient_account_id, &envelope.sender_account_id, chat_id);
    let mut push_sender = push_limit_key(&envelope.sender_account_id, chat_id);
    if muted {
        push_sender.insert_str(0, "muted/");
    }
    for device_id in &response.delivered_device_ids {
        state
            .live_deliveries
            .send(recipient_account_id, device_id, live_envelope.clone());
        if !should_send_push {
            continue;
        }
        match state.push_limiter.offer(
            recipient_account_id,
            device_id,
            &push_sender,
            (live_envelope.clone(), push_context.clone()),
            Instant::now(),
        ) {
            PushAdmission::Send((envelope, context)) => {
                if let Some(push_token) = state
                    .broker
                    .push_token_for_device(recipient_account_id, device_id)
                {
                    tokio::spawn(send_push(
                        state.broker.clone(),
                        state.apns.clone(),
                        state.fcm.clone(),
                        push_token,
                        envelope,
                        context,
                        muted,
                    ));
                }
            }
            PushAdmission::Hold {
                release_after: Some(delay),
            } => {
                tokio::spawn(release_push(
                    state.clone(),
                    recipient_account_id.to_string(),
                    device_id.clone(),
                    push_sender.clone(),
                    delay,
                ));
            }
            PushAdmission::Hold {
                release_after: None,
            } => {}
        }
    }
}

/// What the push limiter counts a message's alerts by, per recipient device. A sender's We messages
/// and direct messages are counted apart, so neither silences the other's alert; a group's are
/// counted by the group, whoever wrote: ten people talking must not wake a phone ten times
/// (docs/protocol.md "Groups").
fn push_limit_key(sender_account_id: &str, chat_id: Option<&str>) -> String {
    match chat_id {
        Some(chat_id) if crate::protocol::is_group_id(chat_id) => chat_id.to_string(),
        Some(chat_id) => format!("{chat_id}/{sender_account_id}"),
        None => sender_account_id.to_string(),
    }
}

/// docs/protocol.md "What a push carries": `<public_url>/v1/accounts/{sender}/avatar`, only when the
/// sender has an avatar and the broker a public address.
fn push_avatar_url(public_url: Option<&str>, has_avatar: bool, sender_account_id: &str) -> Option<String> {
    public_url
        .filter(|_| has_avatar)
        .map(|base| format!("{base}/v1/accounts/{sender_account_id}/avatar"))
}

/// The newest message held inside a push window, announced when the window ends: quietly, as the
/// update of the alert that opened it.
async fn release_push(
    state: AppState,
    recipient_account_id: String,
    device_id: String,
    push_sender: String,
    delay: Duration,
) {
    tokio::time::sleep(delay).await;
    let Some((envelope, mut context)) = state.push_limiter.release(
        &recipient_account_id,
        &device_id,
        &push_sender,
        Instant::now(),
    ) else {
        return;
    };
    let Some(push_token) = state
        .broker
        .push_token_for_device(&recipient_account_id, &device_id)
    else {
        return;
    };
    context.quiet = true;
    // The chat may have been muted, or unmuted, while the message was held.
    let muted = is_muted(
        &state.broker,
        &recipient_account_id,
        &envelope.sender_account_id,
        context.chat_id.as_deref(),
    );
    send_push(
        state.broker.clone(),
        state.apns.clone(),
        state.fcm.clone(),
        push_token,
        envelope,
        context,
        muted,
    )
    .await;
}

/// One device's push, through the service its token belongs to. A token FCM disowns is dropped;
/// any other failure is only logged. A `muted` one goes only to an FCM device that said it takes
/// them (`accepts: ["muted"]`), as a wake-up without a notification: an APNs message push is an
/// alert, and an app that does not know the word would announce it.
async fn send_push(
    broker: Arc<Broker>,
    apns: Option<Arc<ApnsClient>>,
    fcm: Option<Arc<FcmClient>>,
    push_token: DevicePushToken,
    envelope: MessageEnvelope,
    push_context: PushNotificationContext,
    muted: bool,
) {
    if muted && !(push_token.platform == "fcm" && push_token.accepts("muted")) {
        return;
    }
    if push_token.platform == "fcm" {
        let Some(fcm) = fcm else {
            return;
        };
        match fcm.send_new_message(&push_token, &envelope, push_context.sound(), muted).await {
            Ok(()) => {}
            Err(FcmError::DeadToken(reason)) => drop_dead_fcm_token(&broker, &push_token, &reason),
            Err(FcmError::Failed(error)) => eprintln!("FCM send failed: {error}"),
        }
    } else if let Some(apns) = apns
        && let Err(error) = apns
            .send_new_message(&push_token, &envelope, push_context)
            .await
    {
        eprintln!("APNs send failed: {error}");
    }
}

fn drop_dead_fcm_token(broker: &Broker, token: &DevicePushToken, reason: &str) {
    eprintln!("dropping the dead FCM token of {}/{}: {reason}", token.account_id, token.device_id);
    if let Err(error) = broker.delete_push_token(&token.account_id, &token.device_id, &token.token) {
        eprintln!("dropping a dead FCM token failed: {error:?}");
    }
}

async fn read_map_config(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<MapConfigResponse>, ApiError> {
    verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    let maps = state.maps.as_ref().ok_or_else(|| ApiError {
        status: StatusCode::NOT_FOUND,
        message: "maps are not configured".to_string(),
        extra: None,
    })?;
    Ok(Json(maps.as_ref().clone()))
}

// ---- AI gateway (docs/protocol.md "AI Gateway") ----

fn require_ai(state: &AppState) -> Result<Arc<AiGateway>, ApiError> {
    state.ai.clone().ok_or_else(|| ApiError {
        status: StatusCode::SERVICE_UNAVAILABLE,
        message: "AI is not configured on this server".to_string(),
        extra: None,
    })
}

async fn ai_models(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<AiModelsResponse>, ApiError> {
    verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    let ai = require_ai(&state)?;
    Ok(Json(ai.models().await.map_err(ApiError::ai)?))
}

async fn ai_complete(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<AiCompleteResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    let ai = require_ai(&state)?;
    let request: AiCompleteRequest = serde_json::from_slice(&body)?;
    if request.prompt.trim().is_empty() || request.text.trim().is_empty() {
        return Err(ApiError {
            status: StatusCode::BAD_REQUEST,
            message: "prompt and text must not be empty".to_string(),
            extra: None,
        });
    }
    let outer = state.broker.is_outer(&signed.account_id)?;
    let answer = ai
        .complete_for(&signed.account_id, outer, &request.prompt, &request.text)
        .await
        .map_err(ApiError::ai)?;
    Ok(Json(answer))
}

// ---- Calls (docs/protocol.md "Calls") ----

fn require_livekit(state: &AppState) -> Result<Arc<LiveKitConfig>, ApiError> {
    state
        .livekit
        .clone()
        .ok_or_else(|| ApiError::broker(BrokerError::CallsNotConfigured))
}

fn now_ms() -> i64 {
    crate::clock::unix_millis()
}

async fn start_call(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<CallJoinResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    let livekit = require_livekit(&state)?;
    let request: CallStartRequest = serde_json::from_slice(&body)?;
    crate::calls::validate_call_id(&request.call_id)?;
    state.broker.verify_call_invite(&signed, &request.invite)?;
    // A server-trusted bot opens its invites on the broker: one that does not open is refused here
    // rather than left ringing.
    let callee_account_id = &request.invite.recipient_account_id;
    if state.broker.holds_keys(callee_account_id)
        && state
            .broker
            .bot_call_key(callee_account_id, &request.call_id, &request.invite)
            .is_err()
    {
        return Err(ApiError::broker(BrokerError::InvalidInput(
            "the call invite does not open for the bot".to_string(),
        )));
    }
    // docs/protocol.md "Video": with a bot on either side a call has no video, whatever is asked.
    let voice_only = [&signed.account_id, callee_account_id].into_iter().any(|account_id| {
        state.broker.account_public(account_id).is_ok_and(|account| account.kind == "bot")
    });
    let terms = CallTerms { media: &request.media, video: request.video, voice_only };
    let call = state
        .calls
        .start(&request.call_id, terms, request.invite, now_ms())
        .map_err(|error| already_ringing(&state, error, &signed.account_id))?;
    ring(&state, &call);
    Ok(Json(CallJoinResponse {
        call: call.view(&signed.account_id),
        livekit: livekit.join(
            &call.call_id,
            &signed.account_id,
            &signed.device_id,
            call.has_camera(&signed.account_id),
        ),
        key: None,
        camera_granted: None,
    }))
}

/// `409 call_already_ringing` with the ringing call as `account_id` sees it (docs/protocol.md
/// "Calls"); any other error as it is.
fn already_ringing(state: &AppState, error: BrokerError, account_id: &str) -> ApiError {
    let BrokerError::CallAlreadyRinging(call_id) = &error else {
        return ApiError::broker(error);
    };
    let call = state
        .calls
        .get(call_id, account_id, now_ms())
        .ok()
        .and_then(|call| serde_json::to_value(call.view(account_id)).ok());
    let api = ApiError::broker(error);
    match call {
        Some(call) => api.with("call", call),
        None => api,
    }
}

async fn answer_call(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(call_id): Path<String>,
    body: Bytes,
) -> Result<Json<CallJoinResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    let livekit = require_livekit(&state)?;
    // An answer used to need no body at all.
    let request: CallAnswerRequest = if body.is_empty() {
        CallAnswerRequest::default()
    } else {
        serde_json::from_slice(&body)?
    };
    let (call, _) = state.calls.answer(
        &call_id,
        &signed.account_id,
        &signed.device_id,
        request.video,
        now_ms(),
    )?;
    let camera = call.has_camera(&signed.account_id);
    Ok(Json(CallJoinResponse {
        call: call.view(&signed.account_id),
        livekit: livekit.join(&call_id, &signed.account_id, &signed.device_id, camera),
        key: None,
        camera_granted: None,
    }))
}

/// `POST /v1/calls/{call_id}/video` (docs/protocol.md "Video"): this party's device may publish its
/// camera from now on. The room is told at once, so the connected device need not join again; the
/// answer also carries a token that allows it, for when LiveKit could not be told.
async fn start_call_video(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(call_id): Path<String>,
    body: Bytes,
) -> Result<Json<CallJoinResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    let livekit = require_livekit(&state)?;
    let (call, _) =
        state
            .calls
            .allow_camera(&call_id, &signed.account_id, &signed.device_id, now_ms())?;
    let join = livekit.join(&call_id, &signed.account_id, &signed.device_id, true);
    let granted = match livekit.allow_camera(&state.livekit_client, &join.room, &join.identity).await {
        Ok(granted) => granted,
        Err(error) => {
            eprintln!("LiveKit UpdateParticipant for {} failed: {error}", join.room);
            false
        }
    };
    Ok(Json(CallJoinResponse {
        call: call.view(&signed.account_id),
        livekit: join,
        key: None,
        camera_granted: Some(granted),
    }))
}

async fn end_call(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(call_id): Path<String>,
    body: Bytes,
) -> Result<Json<CallResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    require_livekit(&state)?;
    let request: CallEndRequest = serde_json::from_slice(&body)?;
    let (call, _) =
        state
            .calls
            .end(&call_id, &signed.account_id, &request.reason, now_ms())?;
    Ok(Json(CallResponse {
        call: call.view(&signed.account_id),
    }))
}

async fn list_calls(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<CallsResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    require_livekit(&state)?;
    Ok(Json(CallsResponse {
        calls: call_views(&state, &signed.account_id),
        cursor: None,
    }))
}

/// The account's calls as it sees them.
fn call_views(state: &AppState, account_id: &str) -> Vec<CallView> {
    state
        .calls
        .calls_for(account_id, now_ms())
        .iter()
        .map(|call| call.view(account_id))
        .collect()
}

/// A change of a call to the live sockets of both parties that asked for calls: the registry's
/// `on_change`, so every change goes out, each party's view as the call is at that moment.
fn publish_call(live_deliveries: &LiveDeliveryHub, call: &Call) {
    for account_id in call.accounts() {
        live_deliveries.send_call(account_id, LiveCallFrame::new(call.view(account_id)));
    }
}

/// Ends calls nobody answered in time; the registry publishes what it ends.
async fn sweep_calls_forever(calls: Arc<CallRegistry>) {
    loop {
        calls.sweep(now_ms());
        tokio::time::sleep(CALL_SWEEP_INTERVAL).await;
    }
}

/// How a call reaches one of the callee's devices.
#[derive(Debug, Clone)]
enum CallRing {
    /// PushKit, for a device that registered a VoIP token.
    Voip(DeviceVoipToken),
    /// An "Incoming call" alert, for an Apple device without one.
    Alert(DevicePushToken),
    /// A data message, for an Android device whose app takes calls (`accepts: ["call"]`).
    Data(DevicePushToken),
}

/// Every active device of the callee, once: PushKit where the device registered a VoIP token,
/// otherwise an alert where it has an APNs token, or a data message where it has an FCM token and
/// said it takes calls. An FCM device that did not say so gets nothing.
fn call_rings(broker: &Broker, callee_account_id: &str) -> Result<Vec<CallRing>, BrokerError> {
    let voip_tokens = broker.voip_tokens(callee_account_id)?;
    let rung: HashSet<String> = voip_tokens
        .iter()
        .map(|token| token.device_id.clone())
        .collect();
    let alerts = broker
        .push_tokens(callee_account_id)?
        .into_iter()
        .filter(|token| !rung.contains(&token.device_id))
        .filter_map(|token| match token.platform.as_str() {
            "apns" => Some(CallRing::Alert(token)),
            "fcm" if token.accepts("call") => Some(CallRing::Data(token)),
            _ => None,
        });
    Ok(voip_tokens
        .into_iter()
        .map(CallRing::Voip)
        .chain(alerts)
        .collect())
}

/// Pushes the callee's devices about a call that just started. The call has started whatever
/// happens here: a failure is logged, never answered to the caller.
fn ring(state: &AppState, call: &Call) {
    if state.apns.is_none() && state.fcm.is_none() {
        return;
    }
    let caller = state.broker.account_public(&call.caller_account_id).ok();
    let caller_sound = caller
        .as_ref()
        .map(|caller| caller.notification_sound.clone())
        .unwrap_or_else(|| "family".to_string());
    let caller_display_name = caller.and_then(|caller| caller.display_name);
    let rings = match call_rings(&state.broker, &call.callee_account_id) {
        Ok(rings) => rings,
        Err(error) => {
            eprintln!("ringing call {} failed: {error:?}", call.call_id);
            return;
        }
    };
    let view = call.view(&call.callee_account_id);
    for ring in rings {
        tokio::spawn(send_call_push(
            state.broker.clone(),
            state.apns.clone(),
            state.fcm.clone(),
            ring,
            view.clone(),
            caller_display_name.clone(),
            caller_sound.clone(),
        ));
    }
}

/// One device's ring. A token its push service disowns is dropped; any other failure is only logged.
async fn send_call_push(
    broker: Arc<Broker>,
    apns: Option<Arc<ApnsClient>>,
    fcm: Option<Arc<FcmClient>>,
    ring: CallRing,
    call: CallView,
    caller_display_name: Option<String>,
    caller_sound: String,
) {
    match (ring, apns, fcm) {
        (CallRing::Voip(token), Some(apns), _) => match apns
            .send_call_voip(&token, &call, caller_display_name.as_deref())
            .await
        {
            Ok(()) => {}
            Err(VoipPushError::DeadToken(reason)) => {
                eprintln!(
                    "dropping the dead VoIP token of {}/{}: {reason}",
                    token.account_id, token.device_id
                );
                if let Err(error) =
                    broker.delete_voip_token(&token.account_id, &token.device_id, &token.token)
                {
                    eprintln!("dropping a dead VoIP token failed: {error:?}");
                }
            }
            Err(VoipPushError::Failed(error)) => eprintln!("APNs VoIP send failed: {error}"),
        },
        (CallRing::Data(token), _, Some(fcm)) => {
            match fcm.send_call(&token, &call, caller_display_name.as_deref(), now_ms()).await {
                Ok(()) => {}
                Err(FcmError::DeadToken(reason)) => drop_dead_fcm_token(&broker, &token, &reason),
                Err(FcmError::Failed(error)) => eprintln!("FCM call send failed: {error}"),
            }
        }
        (CallRing::Alert(token), Some(apns), _) => {
            if let Err(error) = apns
                .send_call_alert(&token, &call, caller_display_name.as_deref(), &caller_sound)
                .await
            {
                eprintln!("APNs call alert failed: {error}");
            }
        }
        // The push service this token belongs to is not configured.
        _ => {}
    }
}

async fn create_live_ticket(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<LiveTicketResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    let signing_key = state.broker.account_public(&signed.account_id)?.signing_public_key;
    let (ticket, expires_at) = state
        .live_tickets
        .issue(&signed.account_id, &signed.device_id, &signing_key);
    Ok(Json(LiveTicketResponse {
        ticket,
        account_id: signed.account_id,
        device_id: signed.device_id,
        expires_at,
    }))
}

async fn live_delivery(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(device_id): Path<String>,
    Query(query): Query<LiveQuery>,
    websocket: WebSocketUpgrade,
) -> Result<Response, ApiError> {
    // Header-signed clients (native apps, bots) and ticketed clients (browsers, which cannot set
    // WebSocket headers) both authenticate the same device-scoped live stream.
    let mut ticket_key = None;
    let account_id = match query.ticket.as_deref().filter(|ticket| !ticket.is_empty()) {
        Some(ticket) => {
            let (account_id, signing_key) = state
                .live_tickets
                .consume(ticket, &device_id)
                .ok_or_else(|| {
                    ApiError::broker(BrokerError::InvalidInput(
                        "invalid or expired live ticket".to_string(),
                    ))
                })?;
            ticket_key = Some(signing_key);
            account_id
        }
        None => {
            let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), b"")?;
            if signed.device_id != device_id {
                return Err(ApiError::broker(BrokerError::InvalidInput(
                    "signed device and live device must match".to_string(),
                )));
            }
            signed.account_id
        }
    };

    // A ticket made before the wipe was ordered (or the freeze) does not open a socket after it.
    if let Some((by, signed)) = state.broker.device_wipe(&account_id, &device_id)? {
        return Err(ApiError::broker(BrokerError::DeviceWiped(by, signed.map(Box::new))));
    }
    if state.broker.is_frozen(&account_id)? {
        return Err(ApiError::broker(BrokerError::AccountFrozen(account_id)));
    }
    // Nor after the device was removed, or the account's keys were reissued since the ticket.
    if let Some(signing_key) = ticket_key {
        state.broker.check_active_device(&account_id, &device_id)?;
        let account = state.broker.account_public(&account_id)?;
        if account.signing_public_key != signing_key {
            return Err(ApiError::broker(BrokerError::KeyRotated(
                u32::try_from(account.key_chain.len()).unwrap_or(u32::MAX),
                Box::new(serde_json::json!(account.key_chain)),
            )));
        }
    }
    let receiver = state.live_deliveries.subscribe(&account_id, &device_id);
    // A device that signed out, or was removed or erased, between the checks above and here is gone
    // already; one that goes from here on closes this socket.
    state.broker.check_active_device(&account_id, &device_id)?;
    // docs/protocol.md "Calls": call frames only for a socket that asks for them, and first the
    // calls the account has right now.
    let calls = (query.calls.as_deref() == Some("1") && state.livekit.is_some()).then(|| {
        let receiver = state.live_deliveries.subscribe_calls(&account_id);
        let current = call_views(&state, &account_id)
            .into_iter()
            .map(LiveCallFrame::new)
            .collect();
        LiveCalls { receiver, current }
    });
    // docs/protocol.md "Groups": groups frames only for a socket that asks for them, and first the
    // account's revision, once it has one.
    let groups = if query.groups.as_deref() == Some("1") {
        let receiver = state.live_deliveries.subscribe_groups(&account_id);
        let current = state.broker.groups_revision(&account_id)?;
        Some(LiveGroups { receiver, current })
    } else {
        None
    };
    // docs/protocol.md "System messages": the same, for system message revisions.
    let system = if query.system.as_deref() == Some("1") {
        let receiver = state.live_deliveries.subscribe_system(&account_id);
        let current = state.broker.system_revision(&account_id)?;
        Some(LiveGroups { receiver, current })
    } else {
        None
    };
    // docs/protocol.md "Muted chats": the same, for the account's mutes.
    let mutes = if query.mutes.as_deref() == Some("1") {
        let receiver = state.live_deliveries.subscribe_mutes(&account_id);
        let current = state.broker.mutes_revision(&account_id)?;
        Some(LiveGroups { receiver, current })
    } else {
        None
    };
    let presence = state.presence.clone();
    let keepalive = state.live_keepalive;
    Ok(websocket
        .on_upgrade(move |socket| {
            live_socket(
                socket, receiver, calls, groups, system, mutes, presence, keepalive, account_id, device_id,
            )
        })
        .into_response())
}

async fn read_history(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(device_id): Path<String>,
    Query(query): Query<HistoryQuery>,
    body: Bytes,
) -> Result<Json<HistoryResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    if signed.device_id != device_id {
        return Err(ApiError::broker(BrokerError::InvalidInput(
            "signed device and history device must match".to_string(),
        )));
    }

    let limit = query.limit.unwrap_or(HISTORY_DEFAULT_PAGE);
    Ok(Json(state.broker.history_page(
        &signed.account_id,
        &signed.device_id,
        limit,
        query.before,
        query.before_sequence,
    )?))
}

async fn read_history_around(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path((device_id, message_id)): Path<(String, String)>,
    Query(query): Query<HistoryAroundQuery>,
    body: Bytes,
) -> Result<Json<HistoryAroundResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    if signed.device_id != device_id {
        return Err(ApiError::broker(BrokerError::InvalidInput(
            "signed device and history device must match".to_string(),
        )));
    }

    Ok(Json(state.broker.history_around(
        &signed.account_id,
        &signed.device_id,
        &message_id,
        query.limit.unwrap_or(HISTORY_DEFAULT_PAGE),
    )?))
}

async fn read_inbox(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(device_id): Path<String>,
    body: Bytes,
) -> Result<Json<InboxResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    if signed.device_id != device_id {
        return Err(ApiError::broker(BrokerError::InvalidInput(
            "signed device and inbox device must match".to_string(),
        )));
    }

    let mut inbox = state
        .broker
        .pending_inbox(&signed.account_id, &signed.device_id)?;
    if state.livekit.is_some() {
        let calls = call_views(&state, &signed.account_id);
        inbox.calls = (!calls.is_empty()).then_some(calls);
    }
    Ok(Json(inbox))
}

async fn ack_inbox(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(device_id): Path<String>,
    body: Bytes,
) -> Result<Json<AckResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    if signed.device_id != device_id {
        return Err(ApiError::broker(BrokerError::InvalidInput(
            "signed device and inbox device must match".to_string(),
        )));
    }

    let request: AckRequest = serde_json::from_slice(&body)?;
    Ok(Json(state.broker.ack_inbox(
        &signed.account_id,
        &signed.device_id,
        request.message_ids,
    )?))
}

/// Set by the broker on every request, never taken from a client: when the request's head arrived,
/// in Unix seconds. The signature's skew window is measured from it, so an upload whose body takes
/// longer than the window is still accepted (docs/protocol.md "Signed Requests").
const RECEIVED_AT_HEADER: &str = "x-tao-broker-received-at";

/// Runs as the head arrives, before any handler reads the body. `insert` replaces whatever value a
/// client sent under the same name.
async fn stamp_arrival(
    mut request: axum::extract::Request,
    next: axum::middleware::Next,
) -> Response {
    request.headers_mut().insert(
        RECEIVED_AT_HEADER,
        HeaderValue::from(crate::clock::unix_seconds()),
    );
    // docs/protocol.md "Request canon v2": the query as it arrived, byte for byte (a URI is ASCII,
    // so it is always a header value); never one a client sent under the same name.
    let query = request
        .uri()
        .query()
        .and_then(|query| HeaderValue::from_str(query).ok());
    match query {
        Some(query) => {
            request.headers_mut().insert(RAW_QUERY_HEADER, query);
        }
        None => {
            request.headers_mut().remove(RAW_QUERY_HEADER);
        }
    }
    next.run(request).await
}

/// Set by the broker on every request, never taken from a client: the request's raw query string,
/// absent when its URL has none. A v2 signature covers it (docs/protocol.md "Request canon v2").
const RAW_QUERY_HEADER: &str = "x-tao-broker-raw-query";
/// The request canon a client signed with: `v2` or `v3`, or absent for v1.
const SIGNATURE_VERSION_HEADER: &str = "x-tao-signature-version";
/// docs/protocol.md "Request canon v3": `device` or `account`.
const SIGNER_HEADER: &str = "x-tao-signer";
/// docs/protocol.md "Request canon v3": the origin the client signed.
const HOST_HEADER: &str = "x-tao-host";

/// The request canons, oldest first (docs/protocol.md "Request canon floor").
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum RequestCanon {
    V1,
    V2,
    V3,
}

impl RequestCanon {
    fn name(self) -> &'static str {
        match self {
            Self::V1 => "v1",
            Self::V2 => "v2",
            Self::V3 => "v3",
        }
    }

    /// `v1`, `v2` or `v3` (`1`, `2`, `3` too), any case, trimmed.
    fn parse(value: &str) -> Option<Self> {
        let value = value.trim().to_ascii_lowercase();
        match value.strip_prefix('v').unwrap_or(&value) {
            "1" => Some(Self::V1),
            "2" => Some(Self::V2),
            "3" => Some(Self::V3),
            _ => None,
        }
    }
}

/// TAO_REQUEST_MIN_VERSION, read per request (docs/protocol.md "Request canon floor").
fn request_min_version() -> RequestCanon {
    request_min_version_from(
        std::env::var("TAO_REQUEST_MIN_VERSION").ok().as_deref(),
        std::env::var("TAO_REQUEST_V1").ok().as_deref(),
    )
    .0
}

/// The oldest request canon taken: TAO_REQUEST_MIN_VERSION (`min`) when it names one; else
/// `TAO_REQUEST_V1=off` (`v1`, the old switch) as `v2`; else `v1`, every canon taken. An unknown
/// `min` is as if unset, and the second value says what is wrong with it (the Server Admin
/// configuration shows it). Never raised by itself: an operator sets it.
fn request_min_version_from(min: Option<&str>, v1: Option<&str>) -> (RequestCanon, Option<String>) {
    let min = min.map(str::trim).filter(|value| !value.is_empty());
    if let Some(canon) = min.and_then(RequestCanon::parse) {
        return (canon, None);
    }
    let problem = min.map(|value| format!("unknown value {value:?} (v1, v2 or v3): ignored"));
    let alias = v1.is_some_and(|value| value.trim().eq_ignore_ascii_case("off"));
    (if alias { RequestCanon::V2 } else { RequestCanon::V1 }, problem)
}

fn received_at(headers: &HeaderMap) -> i64 {
    headers
        .get(RECEIVED_AT_HEADER)
        .and_then(|value| value.to_str().ok())
        .and_then(|value| value.parse().ok())
        .unwrap_or_else(crate::clock::unix_seconds)
}

fn verify_active_signed_request(
    state: &AppState,
    headers: &HeaderMap,
    method: &Method,
    path: &str,
    body: &[u8],
) -> Result<SignedRequest, ApiError> {
    let signed = parse_signed_headers(headers)?;
    state.broker.verify_signed_request_received(
        &signed,
        method.as_str(),
        path,
        body,
        true,
        received_at(headers),
    )?;
    Ok(signed)
}

fn parse_signed_headers(headers: &HeaderMap) -> Result<SignedRequest, ApiError> {
    parse_signed_headers_under(headers, request_min_version())
}

/// `parse_signed_headers` with the floor `min_version`: a request signed with an older canon is
/// `400 {"error": "request_v<N>_required"}` (docs/protocol.md "Request canon floor").
fn parse_signed_headers_under(headers: &HeaderMap, min_version: RequestCanon) -> Result<SignedRequest, ApiError> {
    let account_id = required_header(headers, "x-tao-account-id")?;
    let device_id = required_header(headers, "x-tao-device-id")?;
    let nonce = required_header(headers, "x-tao-nonce")?;
    let signature = required_header(headers, "x-tao-signature")?;
    let timestamp = required_header(headers, "x-tao-timestamp")?
        .parse::<i64>()
        .map_err(|_| {
            ApiError::broker(BrokerError::InvalidInput("invalid timestamp".to_string()))
        })?;
    let raw_query = || {
        headers
            .get(RAW_QUERY_HEADER)
            .and_then(|value| value.to_str().ok())
            .unwrap_or("")
            .to_string()
    };
    // docs/protocol.md "Request canon v2": the header names the canon; without it, v1.
    let canon = match headers.get(SIGNATURE_VERSION_HEADER).map(HeaderValue::to_str) {
        None => RequestCanon::V1,
        Some(Ok("v2")) => RequestCanon::V2,
        Some(Ok("v3")) => RequestCanon::V3,
        Some(_) => {
            return Err(ApiError::broker(BrokerError::InvalidInput(
                "unknown x-tao-signature-version".to_string(),
            )));
        }
    };
    if canon < min_version {
        return Err(ApiError {
            status: StatusCode::BAD_REQUEST,
            message: format!("request_{}_required", min_version.name()),
            extra: None,
        });
    }
    // v2 and v3 both sign the raw query.
    let v2_query = (canon >= RequestCanon::V2).then(raw_query);
    // docs/protocol.md "Request canon v3": the host and the signer come in headers of their own.
    let v3 = if canon == RequestCanon::V3 {
        let signer = required_header(headers, SIGNER_HEADER)?;
        let signer = crate::protocol::RequestSigner::parse(&signer).ok_or_else(|| {
            ApiError::broker(BrokerError::InvalidInput("unknown x-tao-signer".to_string()))
        })?;
        let host = required_header(headers, HOST_HEADER)?;
        let arrived_host = headers
            .get(axum::http::header::HOST)
            .and_then(|value| value.to_str().ok())
            .map(str::to_string);
        Some(crate::protocol::RequestV3 { host, signer, arrived_host })
    } else {
        None
    };

    Ok(SignedRequest {
        account_id,
        device_id,
        timestamp,
        nonce,
        signature,
        v2_query,
        v3,
    })
}

fn required_header(headers: &HeaderMap, name: &str) -> Result<String, ApiError> {
    headers
        .get(name)
        .ok_or_else(|| ApiError::broker(BrokerError::SignatureRequired))?
        .to_str()
        .map(str::to_string)
        .map_err(|_| ApiError::broker(BrokerError::SignatureRequired))
}

/// docs/protocol.md "Admin token": a shorter TAO_ADMIN_TOKEN is as if it were unset.
const ADMIN_TOKEN_MIN_CHARS: usize = 32;
/// The examples' placeholders start with it (`.env.demo.example`): one left in place is no token.
const ADMIN_TOKEN_PLACEHOLDER_PREFIX: &str = "replace-";
/// More refused tokens than this in one window, and every token request waits for the window's end.
const ADMIN_TOKEN_FAILURES_ALLOWED: u32 = 10;
const ADMIN_TOKEN_FAILURE_WINDOW: Duration = Duration::from_secs(60);

/// TAO_ADMIN_TOKEN as the admin API uses it: trimmed, and only when it is long enough.
fn admin_token() -> Result<String, AdminTokenProblem> {
    admin_token_from(std::env::var("TAO_ADMIN_TOKEN").ok().as_deref())
}

fn admin_token_from(value: Option<&str>) -> Result<String, AdminTokenProblem> {
    let token = value.unwrap_or_default().trim().to_string();
    if token.is_empty() {
        Err(AdminTokenProblem::Unset)
    } else if token.chars().count() < ADMIN_TOKEN_MIN_CHARS {
        Err(AdminTokenProblem::TooShort)
    } else if token.starts_with(ADMIN_TOKEN_PLACEHOLDER_PREFIX) {
        Err(AdminTokenProblem::Placeholder)
    } else {
        Ok(token)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum AdminTokenProblem {
    Unset,
    TooShort,
    /// Still an example's placeholder (`replace-...`).
    Placeholder,
}

impl AdminTokenProblem {
    /// What is wrong with a token that is set, as the start-up line and the snapshot say it.
    fn describe(self) -> String {
        match self {
            Self::Unset => "unset".to_string(),
            Self::TooShort => format!("shorter than {ADMIN_TOKEN_MIN_CHARS} characters"),
            Self::Placeholder => {
                format!("an example's placeholder ({ADMIN_TOKEN_PLACEHOLDER_PREFIX}...)")
            }
        }
    }
}

/// Counts refused operator tokens (docs/protocol.md "Admin token"). Process-wide, in memory: a
/// restart starts over.
#[derive(Debug)]
struct AdminTokenGuard {
    state: Mutex<AdminTokenWindow>,
}

#[derive(Debug)]
struct AdminTokenWindow {
    started: Instant,
    failures: u32,
    /// Set once the failures went past the allowance: until then nothing is checked.
    locked_until: Option<Instant>,
}

/// What a refused token did to the window.
enum AdminTokenVerdict {
    /// Refused (401).
    Refused,
    /// Refused, and this one went past the allowance: the admin hears of it.
    LockedNow { failures: u32, retry_after: Duration },
}

impl AdminTokenGuard {
    fn new() -> Self {
        Self {
            state: Mutex::new(AdminTokenWindow {
                started: Instant::now(),
                failures: 0,
                locked_until: None,
            }),
        }
    }

    /// The right token came: the count starts over and any lock is lifted.
    fn passed(&self, now: Instant) {
        let mut state = self.state.lock().expect("admin token guard lock");
        *state = AdminTokenWindow { started: now, failures: 0, locked_until: None };
    }

    /// How long to wait, while the window is locked.
    fn locked(&self, now: Instant) -> Option<Duration> {
        let mut state = self.state.lock().expect("admin token guard lock");
        match state.locked_until {
            Some(until) if now < until => Some(until - now),
            Some(_) => {
                *state = AdminTokenWindow { started: now, failures: 0, locked_until: None };
                None
            }
            None => None,
        }
    }

    fn refused(&self, now: Instant) -> AdminTokenVerdict {
        let mut state = self.state.lock().expect("admin token guard lock");
        if now.duration_since(state.started) >= ADMIN_TOKEN_FAILURE_WINDOW {
            *state = AdminTokenWindow { started: now, failures: 0, locked_until: None };
        }
        state.failures += 1;
        if state.failures > ADMIN_TOKEN_FAILURES_ALLOWED {
            let until = state.started + ADMIN_TOKEN_FAILURE_WINDOW;
            state.locked_until = Some(until);
            return AdminTokenVerdict::LockedNow {
                failures: state.failures,
                retry_after: until.saturating_duration_since(now),
            };
        }
        AdminTokenVerdict::Refused
    }
}

fn too_many_admin_attempts(retry_after: Duration) -> ApiError {
    ApiError {
        status: StatusCode::TOO_MANY_REQUESTS,
        message: "too many admin token attempts".to_string(),
        extra: None,
    }
    // `IntoResponse` also puts it in a Retry-After header.
    .with("retry_after", serde_json::Value::from(retry_after.as_secs().max(1)))
}

fn verify_admin_request(state: &AppState, headers: &HeaderMap) -> Result<(), ApiError> {
    let expected = admin_token().map_err(|_| ApiError {
        status: StatusCode::SERVICE_UNAVAILABLE,
        message: "admin API disabled".to_string(),
        extra: None,
    })?;
    let now = Instant::now();
    let provided = headers
        .get(ADMIN_TOKEN_HEADER)
        .and_then(|value| value.to_str().ok())
        .unwrap_or("");

    // The comparison comes first: the right token always passes and starts the count over, so
    // wrong tokens from anybody cannot lock the operator out. Only wrong ones wait.
    if constant_time_eq(provided.as_bytes(), expected.as_bytes()) {
        state.admin_tokens.passed(now);
        return Ok(());
    }
    if let Some(wait) = state.admin_tokens.locked(now) {
        return Err(too_many_admin_attempts(wait));
    }
    Err(match state.admin_tokens.refused(now) {
        AdminTokenVerdict::Refused => ApiError {
            status: StatusCode::UNAUTHORIZED,
            message: "invalid admin token".to_string(),
            extra: None,
        },
        AdminTokenVerdict::LockedNow { failures, retry_after } => {
            eprintln!("the operator token was refused {failures} times in a minute; wrong tokens wait");
            // docs/protocol.md "System messages": the admin hears of it, once an hour.
            let hour = crate::clock::unix_seconds() / 3600;
            if let Err(error) = state.broker.post_admin_token_failures(failures, hour) {
                eprintln!("telling the admin about refused tokens failed: {error:?}");
            }
            too_many_admin_attempts(retry_after)
        }
    })
}

/// Authenticate a Bot API request by bearer token, returning the bot's account id. Reads
/// `Authorization: Bearer <token>` (or the `x-tao-bot-token` fallback). This is a fourth auth tier
/// parallel to signed requests, the admin token, and live tickets — scoped to exactly one bot.
fn verify_bot_token(state: &AppState, headers: &HeaderMap) -> Result<String, ApiError> {
    let token = bearer_token(headers)?;
    state
        .broker
        .bot_account_for_token(&token)
        .ok_or_else(|| ApiError {
            status: StatusCode::UNAUTHORIZED,
            message: "invalid bot token".to_string(),
            extra: None,
        })
}

fn bearer_token(headers: &HeaderMap) -> Result<String, ApiError> {
    if let Some(value) = headers
        .get("authorization")
        .and_then(|value| value.to_str().ok())
    {
        let trimmed = value.trim();
        if let Some(rest) = trimmed
            .strip_prefix("Bearer ")
            .or_else(|| trimmed.strip_prefix("bearer "))
        {
            let token = rest.trim();
            if !token.is_empty() {
                return Ok(token.to_string());
            }
        }
    }
    if let Some(value) = headers
        .get("x-tao-bot-token")
        .and_then(|value| value.to_str().ok())
    {
        let token = value.trim();
        if !token.is_empty() {
            return Ok(token.to_string());
        }
    }
    Err(ApiError {
        status: StatusCode::UNAUTHORIZED,
        message: "missing bot token".to_string(),
        extra: None,
    })
}

// ---- Server Admin (docs/protocol.md "Server Admin") ----

async fn server_admin_snapshot(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<ServerAdminSnapshot>, ApiError> {
    let signed = verify_server_admin(&state, &headers, &method, uri.path(), &body)?;
    Ok(Json(server_admin_snapshot_of(
        &state,
        signed.map(|signed| signed.device_id),
    )?))
}

async fn read_we_members(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<WeMembersResponse>, ApiError> {
    verify_server_admin(&state, &headers, &method, uri.path(), &body)?;
    Ok(Json(WeMembersResponse {
        members: state.broker.we_members()?,
    }))
}

async fn set_we_members(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<WeMembersResponse>, ApiError> {
    verify_server_admin(&state, &headers, &method, uri.path(), &body)?;
    let update: WeMembersUpdate = serde_json::from_slice(&body)?;
    let members = state.broker.set_we_members(update.account_ids)?;
    note_we_list_changed(&state);
    Ok(Json(WeMembersResponse { members }))
}

/// docs/protocol.md "We's signed member list": the admin's list changed, so the admin's client
/// hears it (its groups revision) and signs the change. A failure here is only a missed hint: the
/// client also reads We when it starts.
fn note_we_list_changed(state: &AppState) {
    match state.broker.note_we_list_changed() {
        Ok(changed) => announce_groups(state, &changed),
        Err(error) => eprintln!("We's list changed, but the admin was not told: {error:?}"),
    }
}

async fn add_we_member(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(account_id): Path<String>,
    body: Bytes,
) -> Result<Json<WeMember>, ApiError> {
    verify_server_admin(&state, &headers, &method, uri.path(), &body)?;
    let member = state.broker.add_we_member(&account_id)?;
    note_we_list_changed(&state);
    Ok(Json(member))
}

async fn remove_we_member(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(account_id): Path<String>,
    body: Bytes,
) -> Result<Json<WeMemberRemoved>, ApiError> {
    verify_server_admin(&state, &headers, &method, uri.path(), &body)?;
    let removed = state.broker.remove_we_member(&account_id)?;
    if removed {
        note_we_list_changed(&state);
    }
    Ok(Json(WeMemberRemoved {
        account_id,
        removed,
    }))
}

async fn server_admin_invites(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<InvitesResponse>, ApiError> {
    verify_server_admin(&state, &headers, &method, uri.path(), &body)?;
    Ok(Json(InvitesResponse {
        invites: state.broker.invites()?,
    }))
}

async fn server_admin_create_invite(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<Invite>, ApiError> {
    let signed = verify_server_admin(&state, &headers, &method, uri.path(), &body)?;
    let request = InviteCreate::from_json(&serde_json::from_slice(&body)?)?;
    // docs/protocol.md "Invites": the signing admin is its creator; with the operator's token, the
    // server admin when there is one.
    Ok(Json(state.broker.create_invite(
        &request,
        signed.as_ref().map(|signed| signed.account_id.as_str()),
    )?))
}

async fn server_admin_revoke_invite(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(code): Path<String>,
    body: Bytes,
) -> Result<Json<InviteRevoked>, ApiError> {
    verify_server_admin(&state, &headers, &method, uri.path(), &body)?;
    let revoked = state.broker.revoke_invite(&code)?;
    Ok(Json(InviteRevoked { code, revoked }))
}

async fn server_admin_set_circle(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(account_id): Path<String>,
    body: Bytes,
) -> Result<Json<AccountCircle>, ApiError> {
    verify_server_admin(&state, &headers, &method, uri.path(), &body)?;
    let value: serde_json::Value = serde_json::from_slice(&body)?;
    let update = AccountCircleUpdate {
        circle: crate::store::parse_circle(value.get("circle"))?,
    };
    Ok(Json(
        state
            .broker
            .set_account_circle(&account_id, &update.circle)?,
    ))
}

/// docs/protocol.md "Technical accounts": the admin marks or clears an account.
async fn server_admin_set_technical(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(account_id): Path<String>,
    body: Bytes,
) -> Result<Json<crate::protocol::AccountTechnical>, ApiError> {
    verify_server_admin(&state, &headers, &method, uri.path(), &body)?;
    let value: serde_json::Value = serde_json::from_slice(&body)?;
    let technical = value
        .get("technical")
        .and_then(serde_json::Value::as_bool)
        .ok_or_else(|| ApiError::from(crate::store::BrokerError::InvalidInput(
            "technical must be true or false".to_string(),
        )))?;
    Ok(Json(state.broker.set_account_technical(&account_id, technical)?))
}

/// docs/protocol.md "Default contacts": the operator's list for one account, applied at once.
async fn server_admin_default_contacts(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(account_id): Path<String>,
    body: Bytes,
) -> Result<Json<crate::protocol::DefaultContactsApplied>, ApiError> {
    verify_server_admin(&state, &headers, &method, uri.path(), &body)?;
    let update: crate::protocol::DefaultContactsUpdate = serde_json::from_slice(&body)?;
    Ok(Json(
        state
            .broker
            .apply_default_contacts(&account_id, &update.account_ids)?,
    ))
}

async fn server_admin_delete_account(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(account_id): Path<String>,
    body: Bytes,
) -> Result<Json<AccountDeleted>, ApiError> {
    verify_server_admin(&state, &headers, &method, uri.path(), &body)?;
    let removal = state
        .broker
        .delete_account(&account_id, crate::store::WipeBy::Admin, None)?;
    // docs/protocol.md "Signed orders": the deletion waits for the admin's signature.
    tell_admin_client(&state);
    end_live_sockets(&state, Some(&removal));
    Ok(Json(AccountDeleted {
        account_id,
        deleted: true,
    }))
}

async fn server_admin_remove_device(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path((account_id, device_id)): Path<(String, String)>,
    body: Bytes,
) -> Result<Json<DeviceRemoved>, ApiError> {
    let signed = verify_server_admin(&state, &headers, &method, uri.path(), &body)?;
    let requester = signed
        .as_ref()
        .map(|signed| (signed.account_id.as_str(), signed.device_id.as_str()));
    let (removed, removal) = state
        .broker
        .remove_device(&account_id, &device_id, requester)?;
    end_live_sockets(&state, Some(&removal));
    Ok(Json(DeviceRemoved {
        account_id,
        device_id,
        removed,
    }))
}

/// A deleted account or device keeps no live socket open, nor a call (docs/protocol.md "Calls").
fn end_live_sockets(state: &AppState, removal: Option<&Removal>) {
    if let Some(removal) = removal {
        state
            .live_deliveries
            .close(&removal.account_id, removal.device_id.as_deref());
        state
            .calls
            .end_for(&removal.account_id, removal.device_id.as_deref(), now_ms());
    }
}

/// The operator's admin token (`None`), or a request signed by the server admin's active device
/// (that request).
fn verify_server_admin(
    state: &AppState,
    headers: &HeaderMap,
    method: &Method,
    path: &str,
    body: &[u8],
) -> Result<Option<SignedRequest>, ApiError> {
    if headers.contains_key(ADMIN_TOKEN_HEADER) {
        return verify_admin_request(state, headers).map(|()| None);
    }
    let signed = verify_active_signed_request(state, headers, method, path, body)?;
    match state.broker.server_admin()? {
        None => Err(ApiError {
            status: StatusCode::SERVICE_UNAVAILABLE,
            message: "server admin is not configured".to_string(),
            extra: None,
        }),
        Some(admin) if admin.account_id != signed.account_id => Err(ApiError {
            status: StatusCode::FORBIDDEN,
            message: "only the server admin may do this".to_string(),
            extra: None,
        }),
        Some(_) => Ok(Some(signed)),
    }
}

fn owns_server_admin_app(
    state: &AppState,
    signed: &SignedRequest,
    instance_id: &str,
) -> Result<bool, ApiError> {
    Ok(state
        .broker
        .server_admin_instance_version(&signed.account_id, instance_id)?
        .is_some())
}

/// `viewer_device_id`: the admin's device reading it, `None` with the operator's token.
fn server_admin_snapshot_of(
    state: &AppState,
    viewer_device_id: Option<String>,
) -> Result<ServerAdminSnapshot, ApiError> {
    let info = server_info(state);
    let (people, bots) = state
        .broker
        .server_admin_listing(&state.live_deliveries.connected())?;
    let (reports_open, reports) = state.broker.open_reports()?;
    Ok(ServerAdminSnapshot {
        kind: "tao-server-admin".to_string(),
        admin: state.broker.server_admin()?,
        viewer_device_id,
        server: ServerAdminServer {
            name: info.name,
            implementation: "rust".to_string(),
            version: info.version,
            protocol_version: info.protocol_version,
            server_time: info.server_time,
            capabilities: info.capabilities,
            public_url: info.public_url,
        },
        stats: info.stats,
        config: server_admin_config(&state.broker, state.ai.as_deref()),
        we: ServerAdminWe {
            member_count: state.broker.we_member_count()?,
        },
        registration: state.broker.registration_mode().name().to_string(),
        invites: state.broker.invites()?,
        people,
        bots,
        files_report: state.broker.files_report(),
        reports_open,
        reports,
        hand_over: state.broker.pending_hand_overs()?,
        requests: ServerAdminRequests {
            min_version: request_min_version().name().to_string(),
            recent_days: REQUEST_CANON_RECENT_DAYS,
            canons: state.broker.request_canon_totals(
                crate::clock::unix_millis() - REQUEST_CANON_RECENT_DAYS * 24 * 60 * 60 * 1000,
            )?,
        },
    })
}

/// The window of `requests.canons[].recent_device_count` in the Server Admin snapshot: the floor is
/// raised after a week in which no device used the older canon (docs/protocol.md "Request canon
/// floor").
const REQUEST_CANON_RECENT_DAYS: i64 = 7;

/// docs/protocol.md "Reports": `POST /v1/reports`.
async fn create_report(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<crate::protocol::ReportCreated>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    let value: serde_json::Value = serde_json::from_slice(&body)?;
    let request: crate::protocol::ReportRequest = serde_json::from_value(value.clone())?;
    Ok(Json(state.broker.create_report(&signed.account_id, request, &value)?))
}

/// `GET /v1/server-admin/reports?status=open|resolved|all&limit=100&before=<created_at>`.
async fn server_admin_reports(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Query(query): Query<HashMap<String, String>>,
    body: Bytes,
) -> Result<Json<crate::protocol::ReportsResponse>, ApiError> {
    verify_server_admin(&state, &headers, &method, uri.path(), &body)?;
    let limit = match query.get("limit") {
        None => None,
        Some(_) => Some(ranged_query(&query, "limit", 100.0, 1.0, 500.0, true)? as usize),
    };
    let before = match query.get("before") {
        None => None,
        Some(value) => Some(value.parse::<i64>().map_err(|_| {
            ApiError::broker(BrokerError::InvalidInput(
                "before must be a created_at in Unix ms".to_string(),
            ))
        })?),
    };
    Ok(Json(state.broker.reports(
        query.get("status").map(String::as_str),
        limit,
        before,
    )?))
}

/// `POST /v1/server-admin/reports/{report_id}/resolve` `{"note": "…", "action": "frozen"}`.
async fn server_admin_resolve_report(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(report_id): Path<String>,
    body: Bytes,
) -> Result<Json<crate::protocol::Report>, ApiError> {
    let signed = verify_server_admin(&state, &headers, &method, uri.path(), &body)?;
    let request: crate::protocol::ReportResolve = if body.is_empty() {
        Default::default()
    } else {
        serde_json::from_slice(&body)?
    };
    let (report, frozen) = state.broker.resolve_report(
        &report_id,
        request.note.as_deref(),
        request.action.as_deref(),
        signed.as_ref().map(|signed| signed.account_id.as_str()),
    )?;
    if let Some(account_id) = frozen {
        state.live_deliveries.send_frozen(&account_id);
    }
    Ok(Json(report))
}

// ---- Frozen accounts (docs/protocol.md "Frozen accounts") ----

/// `GET /v1/accounts/me/freeze`: the one request a frozen account may still sign.
async fn read_own_freeze(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<crate::protocol::AccountFreeze>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    Ok(Json(state.broker.account_freeze(&signed.account_id)?))
}

/// `POST /v1/server-admin/accounts/{account_id}/freeze`: a new freeze tells the account's open
/// sockets and closes them.
async fn server_admin_freeze_account(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(account_id): Path<String>,
    body: Bytes,
) -> Result<Json<crate::protocol::AccountFreeze>, ApiError> {
    let signed = verify_server_admin(&state, &headers, &method, uri.path(), &body)?;
    let (freeze, new) = state.broker.freeze_account(
        &account_id,
        signed.as_ref().map(|signed| signed.account_id.as_str()),
    )?;
    if new {
        state.live_deliveries.send_frozen(&account_id);
        // A frozen account talks to nobody: its calls end and their rooms close.
        state.calls.end_for(&account_id, None, now_ms());
    }
    Ok(Json(freeze))
}

/// `POST /v1/server-admin/accounts/{account_id}/unfreeze`.
async fn server_admin_unfreeze_account(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(account_id): Path<String>,
    body: Bytes,
) -> Result<Json<crate::protocol::AccountFreeze>, ApiError> {
    verify_server_admin(&state, &headers, &method, uri.path(), &body)?;
    Ok(Json(state.broker.unfreeze_account(&account_id)?.0))
}

/// Runs an orphan-file scan off the async workers (it walks the file store).
async fn scan_files(state: &AppState) -> Result<crate::protocol::FilesReport, ApiError> {
    let broker = state.broker.clone();
    tokio::task::spawn_blocking(move || broker.scan_files())
        .await
        .map_err(|error| ApiError::broker(BrokerError::Storage(error.to_string())))?
        .map_err(ApiError::broker)
}

/// docs/protocol.md "Orphan files": `POST /v1/server-admin/files/scan`.
async fn server_admin_scan_files(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<crate::protocol::FilesReport>, ApiError> {
    verify_server_admin(&state, &headers, &method, uri.path(), &body)?;
    Ok(Json(scan_files(&state).await?))
}

/// `GET /v1/server-admin/files/report`: the latest scan, `null` before the first.
async fn server_admin_files_report(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    body: Bytes,
) -> Result<Json<Option<crate::protocol::FilesReport>>, ApiError> {
    verify_server_admin(&state, &headers, &method, uri.path(), &body)?;
    Ok(Json(state.broker.files_report()))
}

/// What the Server Admin app shows of the configuration: each variable this broker reads, with the
/// value in effect. Secrets only say whether they are set.
fn server_admin_config(broker: &Broker, ai: Option<&AiGateway>) -> Vec<ServerAdminConfigRow> {
    fn env(name: &str) -> Option<String> {
        std::env::var(name)
            .ok()
            .map(|value| value.trim().to_string())
            .filter(|value| !value.is_empty())
    }
    let row = |group: &str, name: &str, value: Option<String>| ServerAdminConfigRow {
        problem: None,
        group: group.to_string(),
        name: name.to_string(),
        value,
        is_set: env(name).is_some(),
        secret: false,
    };
    let secret = |group: &str, name: &str| ServerAdminConfigRow {
        group: group.to_string(),
        name: name.to_string(),
        value: None,
        is_set: env(name).is_some(),
        secret: true,
        // docs/protocol.md "Admin token": one too short is as good as none.
        problem: match (name, admin_token()) {
            (
                "TAO_ADMIN_TOKEN",
                Err(problem @ (AdminTokenProblem::TooShort | AdminTokenProblem::Placeholder)),
            ) => Some(format!("{}: the admin API is off", problem.describe())),
            _ => None,
        },
    };
    vec![
        // main.rs binds and opens these, with the same defaults.
        row(
            "general",
            "TAO_BIND",
            Some(std::env::var("TAO_BIND").unwrap_or_else(|_| "127.0.0.1:1033".to_string())),
        ),
        row(
            "general",
            "TAO_DB",
            broker.database_path().map(|path| path.display().to_string()),
        ),
        row(
            "general",
            "TAO_HISTORY_LIMIT",
            Some(broker.history_limit().to_string()),
        ),
        row(
            "general",
            "TAO_DEVICE_DORMANT_DAYS",
            Some(device_dormant_days().to_string()),
        ),
        row(
            "general",
            "TAO_DEVICE_FORGET_DAYS",
            Some(device_forget_days().to_string()),
        ),
        row(
            "general",
            "TAO_PUSH_NOTIFICATION_MIN_INTERVAL_SECONDS",
            Some(push_notification_min_interval().as_secs().to_string()),
        ),
        row(
            "general",
            "TAO_ACCESS_SUMMARY_SECONDS",
            Some(env("TAO_ACCESS_SUMMARY_SECONDS").unwrap_or_else(|| "300".to_string())),
        ),
        // docs/protocol.md "Limits", the values in effect.
        row(
            "general",
            "TAO_HEADER_TIMEOUT_SECONDS",
            Some(crate::serve::ServeLimits::from_env().header_timeout.as_secs().to_string()),
        ),
        row(
            "general",
            "TAO_REQUEST_TIMEOUT_SECONDS",
            Some(guard::request_timeout_from_env().as_secs().to_string()),
        ),
        row(
            "general",
            "TAO_LARGE_BODY_CONCURRENCY",
            Some(guard::large_body_concurrency_from_env().to_string()),
        ),
        row(
            "files",
            "TAO_FILE_DIRECTORY",
            Some(broker.file_root().display().to_string()),
        ),
        row(
            "files",
            "TAO_FILE_MAX_BYTES",
            Some(broker.file_max_bytes().to_string()),
        ),
        row(
            "files",
            "TAO_FILE_OWNER_QUOTA_BYTES",
            Some(broker.file_owner_quota_bytes().to_string()),
        ),
        row(
            "files",
            "TAO_FILE_VAULT_ACCOUNT_ID",
            broker.file_vault_account_id().map(str::to_string),
        ),
        row(
            "files",
            "TAO_FILE_VAULT_LABEL",
            Some(broker.file_vault_label().to_string()),
        ),
        row(
            "access",
            "TAO_ADMIN_ACCOUNT_ID",
            broker.admin_account_id().map(str::to_string),
        ),
        // docs/protocol.md "Groups": the one bot a group may have.
        row(
            "access",
            "TAO_GROUP_BOT_ACCOUNT_ID",
            broker.group_bot_account_id().map(str::to_string),
        ),
        row(
            "access",
            "TAO_REGISTRATION",
            Some(broker.registration_mode().name().to_string()),
        ),
        row(
            "access",
            "TAO_INSTALL_URL",
            broker.install_url().map(str::to_string),
        ),
        // docs/protocol.md "Downloads": what the invitation page offers.
        row(
            "access",
            "TAO_INSTALL_URL_IOS",
            broker.install_url_ios().map(str::to_string),
        ),
        row(
            "access",
            "TAO_DOWNLOADS_DIR",
            broker.downloads_dir().map(|dir| dir.display().to_string()),
        ),
        row(
            "access",
            "TAO_SUPPORT_EMAIL",
            broker.support_email().map(str::to_string),
        ),
        // The address in effect (docs/protocol.md "The broker's public address"): `null` when the
        // variable is unset or not an https origin.
        row(
            "access",
            "TAO_PUBLIC_BASE_URL",
            broker.public_url().map(str::to_string),
        ),
        // docs/protocol.md "Request canon floor": the floor in effect, TAO_REQUEST_V1=off counting
        // as v2 when the new variable is not set.
        {
            let (floor, problem) = request_min_version_from(
                std::env::var("TAO_REQUEST_MIN_VERSION").ok().as_deref(),
                std::env::var("TAO_REQUEST_V1").ok().as_deref(),
            );
            ServerAdminConfigRow {
                problem,
                is_set: env("TAO_REQUEST_MIN_VERSION").is_some() || env("TAO_REQUEST_V1").is_some(),
                ..row("access", "TAO_REQUEST_MIN_VERSION", Some(floor.name().to_string()))
            }
        },
        secret("access", "TAO_ADMIN_TOKEN"),
        secret("access", "TAO_BOT_MASTER_KEY"),
        row("push", "APNS_KEY_ID", env("APNS_KEY_ID")),
        row("push", "APNS_TEAM_ID", env("APNS_TEAM_ID")),
        secret("push", "APNS_PRIVATE_KEY"),
        row("push", "APNS_PRIVATE_KEY_PATH", env("APNS_PRIVATE_KEY_PATH")),
        row("push", "APNS_TOPIC", env("APNS_TOPIC")),

        row(
            "push",
            "TAO_FCM_SERVICE_ACCOUNT_FILE",
            env("TAO_FCM_SERVICE_ACCOUNT_FILE"),
        ),
        row("ai", "TAO_AI_PROVIDER", ai.map(|ai| ai.provider().name().to_string())),
        row("ai", "TAO_AI_MODEL", ai.map(|ai| ai.model().to_string())),
        secret("ai", "TAO_AI_API_KEY"),
        row(
            "ai",
            "TAO_AI_DAILY_LIMIT",
            ai.map(|ai| ai.daily_limit().to_string()),
        ),
        row(
            "ai",
            "TAO_AI_DAILY_LIMIT_OUTER",
            ai.map(|ai| ai.outer_daily_limit().to_string()),
        ),
        row("ai", "TAO_AI_MAX_TOKENS", ai.map(|ai| ai.max_tokens().to_string())),
        secret("maps", "TAO_MAP_STYLE_URL"),
        secret("maps", "TAO_MAP_DARK_STYLE_URL"),
        row("calls", "TAO_LIVEKIT_URL", env("TAO_LIVEKIT_URL")),
        row("calls", "TAO_LIVEKIT_API_KEY", env("TAO_LIVEKIT_API_KEY")),
        secret("calls", "TAO_LIVEKIT_API_SECRET"),
        // docs/protocol.md "App lock interval": the value server-info gives the phones.
        row(
            "app_lock",
            "TAO_APP_LOCK_MIN_INTERVAL_SECONDS",
            Some(app_lock_min_interval_seconds().to_string()),
        ),
    ]
}

// ---- Bot API handlers ----

async fn bot_create(
    State(state): State<AppState>,
    headers: HeaderMap,
    body: Bytes,
) -> Result<Json<CreateBotResponse>, ApiError> {
    verify_admin_request(&state, &headers)?;
    let request: CreateBotRequest = if body.is_empty() {
        CreateBotRequest { display_name: None }
    } else {
        serde_json::from_slice(&body)?
    };
    Ok(Json(state.broker.create_bot(request.display_name)?))
}

async fn bot_issue_token(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path(account_id): Path<String>,
    body: Bytes,
) -> Result<Json<BotTokenResponse>, ApiError> {
    verify_admin_request(&state, &headers)?;
    let request: BotIssueTokenRequest = if body.is_empty() {
        BotIssueTokenRequest { label: None }
    } else {
        serde_json::from_slice(&body)?
    };
    Ok(Json(
        state.broker.issue_bot_token(&account_id, request.label)?,
    ))
}

async fn bot_list_tokens(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path(account_id): Path<String>,
) -> Result<Json<BotTokensResponse>, ApiError> {
    verify_admin_request(&state, &headers)?;
    Ok(Json(state.broker.list_bot_tokens(&account_id)?))
}

async fn bot_revoke_token(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path((account_id, token_id)): Path<(String, String)>,
) -> Result<StatusCode, ApiError> {
    verify_admin_request(&state, &headers)?;
    state.broker.revoke_bot_token(&account_id, &token_id)?;
    Ok(StatusCode::NO_CONTENT)
}

async fn bot_whoami(
    State(state): State<AppState>,
    headers: HeaderMap,
) -> Result<Json<BotWhoamiResponse>, ApiError> {
    let bot_account_id = verify_bot_token(&state, &headers)?;
    Ok(Json(state.broker.bot_whoami(&bot_account_id)?))
}

async fn bot_publish_mini_app(
    State(state): State<AppState>,
    headers: HeaderMap,
    body: Bytes,
) -> Result<Json<MiniAppPublishResponse>, ApiError> {
    let bot_account_id = verify_bot_token(&state, &headers)?;
    let request: MiniAppPublishRequest = serde_json::from_slice(&body)?;
    Ok(Json(
        state
            .broker
            .bot_publish_mini_app(&bot_account_id, request)?,
    ))
}

async fn list_mini_apps(
    State(state): State<AppState>, headers: HeaderMap, method: Method,
    OriginalUri(uri): OriginalUri, body: Bytes,
) -> Result<Json<MiniAppListResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    if state.broker.admin_account_id() == Some(signed.account_id.as_str()) {
        // The admin may have registered after start-up; the app follows it here.
        state.broker.ensure_server_admin_app()?;
    }
    Ok(Json(state.broker.list_mini_apps(&signed.account_id)?))
}

async fn order_mini_apps(
    State(state): State<AppState>, headers: HeaderMap, method: Method,
    OriginalUri(uri): OriginalUri, body: Bytes,
) -> Result<Json<MiniAppListResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    let request: MiniAppOrderRequest = serde_json::from_slice(&body)?;
    Ok(Json(state.broker.order_mini_apps(&signed.account_id, request.instance_ids)?))
}

async fn delete_mini_app(
    State(state): State<AppState>, headers: HeaderMap, method: Method,
    OriginalUri(uri): OriginalUri, Path(instance_id): Path<String>, body: Bytes,
) -> Result<Json<MiniAppDeleteResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    if owns_server_admin_app(&state, &signed, &instance_id)? {
        return Err(ApiError {
            status: StatusCode::FORBIDDEN,
            message: "Server Admin is part of this server and cannot be removed".to_string(),
            extra: None,
        });
    }
    Ok(Json(state.broker.delete_mini_app_for_account(&signed.account_id, &instance_id)?))
}

async fn pin_mini_app(
    State(state): State<AppState>, headers: HeaderMap, method: Method,
    OriginalUri(uri): OriginalUri, Path(instance_id): Path<String>, body: Bytes,
) -> Result<Json<MiniAppSummary>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    let request: MiniAppPinRequest = serde_json::from_slice(&body)?;
    Ok(Json(state.broker.pin_mini_app(&signed.account_id, &instance_id, request.pinned)?))
}

async fn mini_app_icon(
    State(state): State<AppState>, headers: HeaderMap, method: Method,
    OriginalUri(uri): OriginalUri, Path(instance_id): Path<String>, body: Bytes,
) -> Result<Response, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    let (mime, data) = state.broker.mini_app_icon(&signed.account_id, &instance_id)?;
    Ok(([
        (header::CONTENT_TYPE, mime),
        (header::CACHE_CONTROL, "private, no-store".to_string()),
        (HeaderName::from_static("x-content-type-options"), "nosniff".to_string()),
        (header::CONTENT_SECURITY_POLICY, "sandbox; default-src 'none'".to_string()),
    ], data).into_response())
}

async fn bot_update_mini_app(
    State(state): State<AppState>, headers: HeaderMap, Path(instance_id): Path<String>, body: Bytes,
) -> Result<Json<MiniAppSummary>, ApiError> {
    let bot = verify_bot_token(&state, &headers)?;
    let request: MiniAppUpdateRequest = serde_json::from_slice(&body)?;
    Ok(Json(state.broker.bot_update_mini_app(&bot, &instance_id, request)?))
}

async fn bot_delete_mini_app(
    State(state): State<AppState>, headers: HeaderMap, Path(instance_id): Path<String>,
) -> Result<Json<MiniAppDeleteResponse>, ApiError> {
    let bot_account_id = verify_bot_token(&state, &headers)?;
    Ok(Json(state.broker.bot_delete_mini_app(&bot_account_id, &instance_id)?))
}

async fn bot_read_mini_app_state(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path(instance_id): Path<String>,
) -> Result<Json<MiniAppStateResponse>, ApiError> {
    let bot_account_id = verify_bot_token(&state, &headers)?;
    Ok(Json(
        state
            .broker
            .bot_mini_app_state(&bot_account_id, &instance_id)?,
    ))
}

async fn bot_write_mini_app_state(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path(instance_id): Path<String>,
    body: Bytes,
) -> Result<Json<MiniAppStateResponse>, ApiError> {
    let bot_account_id = verify_bot_token(&state, &headers)?;
    let update: MiniAppStateUpdateRequest = serde_json::from_slice(&body)?;
    Ok(Json(state.broker.bot_set_mini_app_state(
        &bot_account_id,
        &instance_id,
        update,
    )?))
}

async fn read_mini_app_state(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(instance_id): Path<String>,
    body: Bytes,
) -> Result<Json<MiniAppStateResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    if let Some(version) = state
        .broker
        .server_admin_instance_version(&signed.account_id, &instance_id)?
    {
        // The Server Admin app shows the server as it is now, never a stored copy.
        return Ok(Json(MiniAppStateResponse {
            instance_id,
            state: serde_json::to_value(server_admin_snapshot_of(
                &state,
                Some(signed.device_id.clone()),
            )?)?,
            version,
        }));
    }
    Ok(Json(state.broker.mini_app_state_for_account(
        &signed.account_id,
        &instance_id,
    )?))
}

async fn write_mini_app_state(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(instance_id): Path<String>,
    body: Bytes,
) -> Result<Json<MiniAppStateResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    let update: MiniAppStateUpdateRequest = serde_json::from_slice(&body)?;
    if owns_server_admin_app(&state, &signed, &instance_id)? {
        return Err(ApiError {
            status: StatusCode::FORBIDDEN,
            message: "the Server Admin state is read-only; it changes through events".to_string(),
            extra: None,
        });
    }
    Ok(Json(state.broker.set_mini_app_state_for_account(
        &signed.account_id,
        &instance_id,
        update,
    )?))
}

async fn send_mini_app_event(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(instance_id): Path<String>,
    body: Bytes,
) -> Result<Json<crate::protocol::MiniAppEvent>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    let request: MiniAppEventSendRequest = serde_json::from_slice(&body)?;
    if owns_server_admin_app(&state, &signed, &instance_id)? {
        // `files.scan` runs before the command is recorded, so a scan that cannot run (one already
        // does) is not kept as done, and the next snapshot has its result.
        if request.event.get("type").and_then(serde_json::Value::as_str) == Some("files.scan")
            && state
                .broker
                .server_admin_event_is_new(&request.event_id)?
        {
            scan_files(&state).await?;
        }
        let changes_we = matches!(
            request.event.get("type").and_then(serde_json::Value::as_str),
            Some("we.add" | "we.remove" | "we.set" | "circle.set" | "account.delete")
        );
        let applied = state.broker.apply_server_admin_event(
            &signed.account_id,
            &signed.device_id,
            &instance_id,
            request,
        )?;
        // An account deletion also waits for the admin's signature, as a new wipe does
        // (docs/protocol.md "Signed orders"): both take the admin's groups revision up.
        if changes_we {
            note_we_list_changed(&state);
        } else if !applied.wipes.is_empty() {
            tell_admin_client(&state);
        }
        end_live_sockets(&state, applied.removal.as_ref());
        for wipe in &applied.wipes {
            signal_wipe(&state, wipe);
        }
        if let Some(account_id) = &applied.frozen {
            state.live_deliveries.send_frozen(account_id);
        }
        if let Some(account_id) = &applied.mutes_changed {
            tell_mutes_changed(&state, account_id);
        }
        return Ok(Json(applied.event));
    }
    let (event, bot_account_id) =
        state
            .broker
            .send_mini_app_event(&signed.account_id, &instance_id, request)?;
    state.mini_app_events.notify(&bot_account_id);
    Ok(Json(event))
}

/// The pending events of every instance the bot owns, in one read (`GET /v1/bot-api/mini-apps/events`):
/// with `wait`, an empty read is held until an event for one of them arrives or the wait runs out.
async fn bot_read_mini_app_event_stream(
    State(state): State<AppState>,
    headers: HeaderMap,
    Query(query): Query<HashMap<String, String>>,
) -> Result<Json<MiniAppEventsResponse>, ApiError> {
    let bot_account_id = verify_bot_token(&state, &headers)?;
    let max = MINI_APP_EVENT_STREAM_MAX as f64;
    let limit = ranged_query(&query, "limit", max, 1.0, max, true)? as usize;
    let wait = ranged_query(&query, "wait", 0.0, 0.0, MINI_APP_EVENT_STREAM_MAX_WAIT_SECONDS, false)?;
    let deadline = Instant::now() + Duration::from_secs_f64(wait);
    // Subscribed before the first read, so an event stored while a read runs still wakes the wait
    // that follows it.
    let mut arrived = state.mini_app_events.subscribe(&bot_account_id);
    loop {
        let events = state
            .broker
            .bot_mini_app_event_stream(&bot_account_id, limit)?;
        let now = Instant::now();
        if !events.events.is_empty() || now >= deadline {
            return Ok(Json(events));
        }
        let pause = (deadline - now).min(MINI_APP_EVENT_RECHECK);
        let _ = tokio::time::timeout(pause, arrived.recv()).await;
    }
}

async fn bot_ack_mini_app_event_stream(
    State(state): State<AppState>,
    headers: HeaderMap,
    body: Bytes,
) -> Result<Json<MiniAppEventStreamAckResponse>, ApiError> {
    let bot_account_id = verify_bot_token(&state, &headers)?;
    let request: MiniAppEventStreamAckRequest = serde_json::from_slice(&body)?;
    Ok(Json(
        state
            .broker
            .bot_ack_mini_app_event_stream(&bot_account_id, request)?,
    ))
}

/// A query value of plain ASCII digits (and, unless `integer`, a decimal fraction) from `low` to
/// `high`; anything else is a 400 that names the field and its range.
fn ranged_query(
    query: &HashMap<String, String>,
    name: &str,
    default: f64,
    low: f64,
    high: f64,
    integer: bool,
) -> Result<f64, ApiError> {
    let Some(raw) = query.get(name) else {
        return Ok(default);
    };
    let digits = |part: &str| !part.is_empty() && part.bytes().all(|byte| byte.is_ascii_digit());
    let well_formed = match raw.split_once('.') {
        None => digits(raw),
        Some((whole, fraction)) => !integer && digits(whole) && digits(fraction),
    };
    match raw.parse::<f64>() {
        Ok(value) if well_formed && (low..=high).contains(&value) => Ok(value),
        _ => Err(ApiError {
            status: StatusCode::BAD_REQUEST,
            message: format!(
                "{name} must be {} from {} to {}",
                if integer { "an integer" } else { "a number of seconds" },
                format_g(low),
                format_g(high),
            ),
            extra: None,
        }),
    }
}

/// A number in `%g` style: six significant digits, in exponent form beyond them (2**62 is
/// `4.61169e+18`), so a bound reads the same as it always has on the wire.
fn format_g(value: f64) -> String {
    let trim = |number: &str| {
        if number.contains('.') {
            number.trim_end_matches('0').trim_end_matches('.').to_string()
        } else {
            number.to_string()
        }
    };
    if value == 0.0 {
        return "0".to_string();
    }
    let scientific = format!("{value:.5e}");
    let (mantissa, exponent) = scientific.split_once('e').expect("an exponent");
    let exponent: i32 = exponent.parse().expect("an integer exponent");
    if (-4..6).contains(&exponent) {
        trim(&format!("{value:.*}", (5 - exponent) as usize))
    } else {
        let sign = if exponent < 0 { '-' } else { '+' };
        format!("{}e{sign}{:02}", trim(mantissa), exponent.abs())
    }
}

async fn bot_read_mini_app_events(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path(instance_id): Path<String>,
) -> Result<Json<MiniAppEventsResponse>, ApiError> {
    let bot_account_id = verify_bot_token(&state, &headers)?;
    Ok(Json(
        state
            .broker
            .bot_mini_app_events(&bot_account_id, &instance_id)?,
    ))
}

async fn bot_ack_mini_app_events(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path(instance_id): Path<String>,
    body: Bytes,
) -> Result<Json<MiniAppEventAckResponse>, ApiError> {
    let bot_account_id = verify_bot_token(&state, &headers)?;
    let request: MiniAppEventAckRequest = serde_json::from_slice(&body)?;
    Ok(Json(state.broker.bot_ack_mini_app_events(
        &bot_account_id,
        &instance_id,
        request,
    )?))
}

async fn launch_mini_app(
    State(state): State<AppState>,
    headers: HeaderMap,
    method: Method,
    OriginalUri(uri): OriginalUri,
    Path(instance_id): Path<String>,
    body: Bytes,
) -> Result<Json<MiniAppLaunchResponse>, ApiError> {
    let signed = verify_active_signed_request(&state, &headers, &method, uri.path(), &body)?;
    if !state
        .broker
        .authorize_mini_app_launch(&signed.account_id, &instance_id)?
    {
        return Err(ApiError {
            status: StatusCode::FORBIDDEN,
            message: "mini-app is not available to this account".to_string(),
            extra: None,
        });
    }
    let mut ticket_bytes = [0_u8; 24];
    SystemRandom::new()
        .fill(&mut ticket_bytes)
        .expect("system rng must produce mini-app ticket bytes");
    let ticket = encode_b64(&ticket_bytes);
    let now = crate::clock::unix_seconds();
    let expires_at = now + LIVE_TICKET_TTL_SECONDS;
    {
        let mut tickets = state.mini_app_tickets.lock().map_err(|_| {
            ApiError::broker(BrokerError::Storage("ticket lock poisoned".to_string()))
        })?;
        // Expired tickets go when one is issued, as live tickets do: a launch that is never
        // opened must not keep its ticket in memory for good.
        tickets.retain(|_, value| value.expires_at > now);
        tickets.insert(
            ticket.clone(),
            MiniAppTicket {
                account_id: signed.account_id,
                device_id: signed.device_id,
                instance_id: instance_id.clone(),
                expires_at,
            },
        );
    }
    Ok(Json(MiniAppLaunchResponse {
        instance_id: instance_id.clone(),
        ticket: ticket.clone(),
        expires_at,
        url: format!("/mini-apps/{instance_id}?ticket={ticket}"),
    }))
}

#[derive(Debug, Deserialize)]
struct MiniAppQuery {
    ticket: Option<String>,
}

#[derive(Debug, Clone)]
struct MiniAppTicket {
    account_id: String,
    device_id: String,
    instance_id: String,
    expires_at: i64,
}

async fn mini_app_document(
    State(state): State<AppState>,
    Path(instance_id): Path<String>,
    Query(query): Query<MiniAppQuery>,
) -> Result<Response, ApiError> {
    let now = crate::clock::unix_seconds();
    let ticket = query.ticket.unwrap_or_default();
    let grant = {
        let mut tickets = state.mini_app_tickets.lock().map_err(|_| {
            ApiError::broker(BrokerError::Storage("ticket lock poisoned".to_string()))
        })?;
        tickets.retain(|_, value| value.expires_at > now);
        tickets.remove(&ticket)
    };
    if !grant.is_some_and(|value| {
        value.instance_id == instance_id
            && !value.account_id.is_empty()
            && !value.device_id.is_empty()
    }) {
        return Err(ApiError {
            status: StatusCode::FORBIDDEN,
            message: "missing, expired, or consumed mini-app launch ticket".to_string(),
            extra: None,
        });
    }
    let html = state.broker.mini_app_document(&instance_id)?;
    let mut response = Html(html).into_response();
    response
        .headers_mut()
        .insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    response.headers_mut().insert(
        HeaderName::from_static("content-security-policy"),
        HeaderValue::from_static(
            "sandbox allow-scripts; default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data:; connect-src 'none'; form-action 'none'; base-uri 'none'; frame-ancestors 'none'",
        ),
    );
    response.headers_mut().insert(
        HeaderName::from_static("x-content-type-options"),
        HeaderValue::from_static("nosniff"),
    );
    response.headers_mut().insert(
        HeaderName::from_static("referrer-policy"),
        HeaderValue::from_static("no-referrer"),
    );
    Ok(response)
}

async fn bot_update_profile(
    State(state): State<AppState>,
    headers: HeaderMap,
    body: Bytes,
) -> Result<Json<AccountPublicResponse>, ApiError> {
    let bot_account_id = verify_bot_token(&state, &headers)?;
    let update: AccountProfileUpdate = serde_json::from_slice(&body)?;
    Ok(Json(
        state
            .broker
            .update_account_profile(&bot_account_id, update)?,
    ))
}

async fn bot_send(
    State(state): State<AppState>,
    headers: HeaderMap,
    body: Bytes,
) -> Result<Json<crate::protocol::SendMessageResponse>, ApiError> {
    let bot_account_id = verify_bot_token(&state, &headers)?;
    let request: BotSendRequest = serde_json::from_slice(&body)?;
    let (response, envelope) = state.broker.bot_send_message(&bot_account_id, request)?;
    let recipient_account_id = envelope.recipient_account_id.clone();
    let should_send_push = envelope.should_send_push_notification();
    fanout_sent_message(
        &state,
        &envelope,
        &response,
        &recipient_account_id,
        should_send_push,
        None,
    );
    Ok(Json(response))
}

/// A server-trusted bot deletes in a chat with one of its subscribers; the broker writes and
/// delivers the bot's tombstone itself.
async fn bot_delete_messages(
    State(state): State<AppState>,
    headers: HeaderMap,
    body: Bytes,
) -> Result<Json<MessageDeleteResponse>, ApiError> {
    let bot_account_id = verify_bot_token(&state, &headers)?;
    let request: MessageDeleteRequest = serde_json::from_slice(&body)?;
    let (response, tombstones) = state.broker.bot_delete_messages(&bot_account_id, request)?;
    for (sent, envelope) in &tombstones {
        fanout_sent_message(
            &state,
            envelope,
            sent,
            &envelope.recipient_account_id,
            envelope.should_send_push_notification(),
            None,
        );
    }
    Ok(Json(response))
}

async fn bot_read_updates(
    State(state): State<AppState>,
    headers: HeaderMap,
    Query(query): Query<BotUpdatesQuery>,
) -> Result<Json<BotUpdatesResponse>, ApiError> {
    let bot_account_id = verify_bot_token(&state, &headers)?;
    let wait = query.wait.unwrap_or(25.0).clamp(0.0, 60.0);

    // Subscribe before the first scan so a message that arrives during the scan still wakes us.
    let bot_device_id = state.broker.bot_whoami(&bot_account_id)?.device_id;
    let mut receiver = state
        .live_deliveries
        .subscribe(&bot_account_id, &bot_device_id);
    let mut updates = state.broker.bot_pending_updates(&bot_account_id)?;
    if updates.updates.is_empty() && wait > 0.0 {
        let deadline = Duration::from_secs_f64(wait);
        let _ = tokio::time::timeout(deadline, receiver.recv()).await;
        updates = state.broker.bot_pending_updates(&bot_account_id)?;
    }
    Ok(Json(updates))
}

async fn bot_ack_updates(
    State(state): State<AppState>,
    headers: HeaderMap,
    body: Bytes,
) -> Result<Json<AckResponse>, ApiError> {
    let bot_account_id = verify_bot_token(&state, &headers)?;
    let request: AckRequest = serde_json::from_slice(&body)?;
    Ok(Json(
        state.broker.bot_ack(&bot_account_id, request.message_ids)?,
    ))
}

async fn bot_broadcast(
    State(state): State<AppState>,
    headers: HeaderMap,
    body: Bytes,
) -> Result<Json<BotBroadcastResponse>, ApiError> {
    let bot_account_id = verify_bot_token(&state, &headers)?;
    let request: BotBroadcastRequest = serde_json::from_slice(&body)?;
    let (sent, blocked, frozen) = state.broker.bot_broadcast(&bot_account_id, request)?;
    let mut message_ids = Vec::with_capacity(sent.len());
    for (response, envelope) in &sent {
        let should_send_push = envelope.should_send_push_notification();
        fanout_sent_message(
            &state,
            envelope,
            response,
            &envelope.recipient_account_id,
            should_send_push,
            None,
        );
        message_ids.push(response.message_id.clone());
    }
    Ok(Json(BotBroadcastResponse {
        recipient_count: message_ids.len(),
        message_ids,
        blocked,
        frozen,
    }))
}

/// A server-trusted bot places a call: the broker makes the invite and its key for it.
async fn bot_start_call(
    State(state): State<AppState>,
    headers: HeaderMap,
    body: Bytes,
) -> Result<Json<CallJoinResponse>, ApiError> {
    let bot_account_id = verify_bot_token(&state, &headers)?;
    let request: BotCallStartRequest = serde_json::from_slice(&body)?;
    let livekit = require_livekit(&state)?;
    let call_id = crate::calls::new_call_id();
    let (invite, key) = state.broker.bot_call_invite(
        &bot_account_id,
        &request.recipient_account_id,
        &call_id,
        &request.media,
    )?;
    let bot_device_id = invite.sender_device_id.clone();
    let call = state
        .calls
        .start(&call_id, CallTerms { media: &request.media, video: false, voice_only: true }, invite, now_ms())
        .map_err(|error| already_ringing(&state, error, &bot_account_id))?;
    ring(&state, &call);
    Ok(Json(CallJoinResponse {
        call: call.view(&bot_account_id),
        livekit: livekit.join(&call_id, &bot_account_id, &bot_device_id, false),
        key: Some(key),
        camera_granted: None,
    }))
}

/// The bot's calls changed after revision `after`: with `wait`, an empty read is held until one
/// changes or the wait runs out. A call that rings for the bot carries its key instead of its
/// invite.
async fn bot_read_calls(
    State(state): State<AppState>,
    headers: HeaderMap,
    Query(query): Query<HashMap<String, String>>,
) -> Result<Json<CallsResponse>, ApiError> {
    let bot_account_id = verify_bot_token(&state, &headers)?;
    require_livekit(&state)?;
    let after = ranged_query(&query, "after", 0.0, 0.0, 2_f64.powi(62), true)? as u64;
    let wait = ranged_query(&query, "wait", 0.0, 0.0, CALL_POLL_MAX_WAIT_SECONDS, false)?;
    let deadline = Instant::now() + Duration::from_secs_f64(wait);
    // Subscribed before the first read, so a change made while a read runs still wakes the wait
    // that follows it.
    let mut changed = state.calls.watch(&bot_account_id);
    let (cursor, calls) = loop {
        let cursor = state.calls.revision();
        let calls: Vec<Call> = state
            .calls
            .calls_for(&bot_account_id, now_ms())
            .into_iter()
            .filter(|call| call.revision > after)
            .collect();
        let now = Instant::now();
        if !calls.is_empty() || now >= deadline {
            break (cursor, calls);
        }
        let _ = tokio::time::timeout(deadline - now, changed.recv()).await;
    };
    let mut views = Vec::with_capacity(calls.len());
    for call in &calls {
        let mut view = call.view(&bot_account_id);
        if view.invite.is_some() {
            let Some(key) = open_bot_call_key(&state.broker, &state.calls, &bot_account_id, call)?
            else {
                continue;
            };
            view.key = Some(key);
            view.invite = None;
        }
        views.push(view);
    }
    Ok(Json(CallsResponse {
        calls: views,
        cursor: Some(cursor.max(after)),
    }))
}

async fn bot_answer_call(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path(call_id): Path<String>,
) -> Result<Json<CallJoinResponse>, ApiError> {
    let bot_account_id = verify_bot_token(&state, &headers)?;
    let livekit = require_livekit(&state)?;
    let device_id = state.broker.bot_whoami(&bot_account_id)?.device_id;
    let call = state.calls.get(&call_id, &bot_account_id, now_ms())?;
    if call.callee_account_id != bot_account_id {
        return Err(ApiError::broker(BrokerError::InvalidInput(
            "only the callee answers a call".to_string(),
        )));
    }
    // The key first: a call the bot cannot open is ended, never answered.
    let Some(key) = open_bot_call_key(&state.broker, &state.calls, &bot_account_id, &call)? else {
        return Err(ApiError::broker(BrokerError::InvalidInput(
            "the call invite does not open".to_string(),
        )));
    };
    let (call, _) = state
        .calls
        .answer(&call_id, &bot_account_id, &device_id, false, now_ms())?;
    Ok(Json(CallJoinResponse {
        call: call.view(&bot_account_id),
        livekit: livekit.join(&call_id, &bot_account_id, &device_id, false),
        key: Some(key),
        camera_granted: None,
    }))
}

async fn bot_end_call(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path(call_id): Path<String>,
    body: Bytes,
) -> Result<Json<CallResponse>, ApiError> {
    let bot_account_id = verify_bot_token(&state, &headers)?;
    let request: CallEndRequest = serde_json::from_slice(&body)?;
    require_livekit(&state)?;
    let (call, _) = state
        .calls
        .end(&call_id, &bot_account_id, &request.reason, now_ms())?;
    Ok(Json(CallResponse {
        call: call.view(&bot_account_id),
    }))
}

/// The key of a call to a server-trusted bot. An invite that does not open ends the call as
/// `failed`, so one bad invite cannot jam the bot's calls.
fn open_bot_call_key(
    broker: &Broker,
    calls: &CallRegistry,
    bot_account_id: &str,
    call: &Call,
) -> Result<Option<String>, BrokerError> {
    if call.callee_account_id != bot_account_id {
        return Ok(None);
    }
    match broker.bot_call_key(bot_account_id, &call.call_id, &call.invite) {
        Ok(key) => Ok(Some(key)),
        Err(_) => {
            if call.state != CallState::Ended {
                calls.end(&call.call_id, bot_account_id, "failed", now_ms())?;
            }
            Ok(None)
        }
    }
}

fn constant_time_eq(left: &[u8], right: &[u8]) -> bool {
    if left.len() != right.len() {
        return false;
    }

    let mut diff = 0_u8;
    for (left, right) in left.iter().zip(right.iter()) {
        diff |= left ^ right;
    }
    diff == 0
}

#[derive(Debug, Serialize)]
struct HealthResponse {
    status: String,
}

#[derive(Debug, Default, Deserialize)]
struct LiveQuery {
    #[serde(default)]
    ticket: Option<String>,
    /// `1` for call frames too (docs/protocol.md "Calls"). Not part of the request signature.
    #[serde(default)]
    calls: Option<String>,
    /// `1` for `groups` frames too (docs/protocol.md "Groups"). Signed only by the v2 canon.
    #[serde(default)]
    groups: Option<String>,
    /// `1` for `system` frames too (docs/protocol.md "System messages").
    #[serde(default)]
    system: Option<String>,
    /// `1` for `mutes` frames too (docs/protocol.md "Muted chats").
    #[serde(default)]
    mutes: Option<String>,
}

#[derive(Debug, Default, Deserialize)]
struct SystemMessagesQuery {
    #[serde(default)]
    after: Option<i64>,
    #[serde(default)]
    limit: Option<usize>,
}

#[derive(Debug, Default, Deserialize)]
struct BotUpdatesQuery {
    /// Long-poll wait in seconds (0 returns immediately).
    #[serde(default)]
    wait: Option<f64>,
    /// Opaque resume hint echoed by the client; delivery durability is via ack, not the cursor.
    #[serde(default)]
    #[allow(dead_code)]
    cursor: Option<String>,
}

#[derive(Debug, Default, Deserialize)]
struct HistoryQuery {
    #[serde(default)]
    limit: Option<usize>,
    #[serde(default)]
    before: Option<i64>,
    #[serde(default)]
    before_sequence: Option<i64>,
}

#[derive(Debug, Default, Deserialize)]
struct HistoryAroundQuery {
    #[serde(default)]
    limit: Option<usize>,
}

#[derive(Debug, Default, Deserialize)]
struct AdminMessagesQuery {
    #[serde(default)]
    sender_account_id: Option<String>,
    #[serde(default)]
    recipient_account_id: Option<String>,
    #[serde(default)]
    account_a: Option<String>,
    #[serde(default)]
    account_b: Option<String>,
    #[serde(default)]
    limit: Option<usize>,
    #[serde(default)]
    before: Option<i64>,
    #[serde(default)]
    before_sequence: Option<i64>,
}

#[derive(Debug, Default)]
struct LiveDeliveryHub {
    channels: Mutex<HashMap<(String, String), broadcast::Sender<LiveItem>>>,
    /// Call changes, one channel per account, for its sockets opened with `?calls=1`
    /// (docs/protocol.md "Calls").
    calls: Mutex<HashMap<String, broadcast::Sender<LiveCallFrame>>>,
    /// Groups revisions, one channel per account, for its sockets opened with `?groups=1`
    /// (docs/protocol.md "Groups").
    groups: Mutex<HashMap<String, broadcast::Sender<i64>>>,
    /// System message revisions, one channel per account, for its sockets opened with `?system=1`
    /// (docs/protocol.md "System messages").
    system: Mutex<HashMap<String, broadcast::Sender<i64>>>,
    /// Mutes revisions, one channel per account, for its sockets opened with `?mutes=1`
    /// (docs/protocol.md "Muted chats").
    mutes: Mutex<HashMap<String, broadcast::Sender<i64>>>,
}

/// What a device's live channel carries: its envelopes, or the order to wipe itself
/// (docs/protocol.md "Remote wipe"), after which the socket closes.
#[derive(Clone, Debug, PartialEq)]
#[allow(clippy::large_enum_variant)] // Nearly every item is an envelope.
enum LiveItem {
    Envelope(MessageEnvelope),
    /// The wipe frame: who ordered it, `account` or `admin`, and the signed order with its signer
    /// once there is one (docs/protocol.md "Signed orders").
    Wipe(serde_json::Value),
    /// The server admin froze the account (docs/protocol.md "Frozen accounts").
    Frozen,
}

/// What a live socket opened with `?calls=1` gets besides envelopes: the account's calls when it
/// connects, then every change of them.
struct LiveCalls {
    receiver: broadcast::Receiver<LiveCallFrame>,
    current: Vec<LiveCallFrame>,
}

/// What a live socket opened with `?groups=1` gets besides envelopes: the account's groups
/// revision when it connects (when above 0), then each new one.
struct LiveGroups {
    receiver: broadcast::Receiver<i64>,
    current: i64,
}

/// The frame that tells a device its account's groups changed (docs/protocol.md "Groups").
fn groups_frame(revision: i64) -> serde_json::Value {
    serde_json::json!({ "type": "groups", "revision": revision })
}

/// The frame that tells a device its account has a new system message (docs/protocol.md "System
/// messages").
fn system_frame(revision: i64) -> serde_json::Value {
    serde_json::json!({ "type": "system", "revision": revision })
}

/// The frame that tells a device its account's mutes changed (docs/protocol.md "Muted chats").
fn mutes_frame(revision: i64) -> serde_json::Value {
    serde_json::json!({ "type": "mutes", "revision": revision })
}

const DEVICE_SLEEPER_INTERVAL: Duration = Duration::from_secs(600);

fn device_dormant_days() -> i64 {
    std::env::var("TAO_DEVICE_DORMANT_DAYS")
        .ok()
        .and_then(|value| value.trim().parse::<i64>().ok())
        .filter(|days| *days > 0)
        .unwrap_or(7)
}

/// 0: devices are never forgotten.
fn device_forget_days() -> i64 {
    forget_days(std::env::var("TAO_DEVICE_FORGET_DAYS").ok().as_deref())
}

fn forget_days(value: Option<&str>) -> i64 {
    value
        .and_then(|value| value.trim().parse::<i64>().ok())
        .filter(|days| (0..=36_500).contains(days))
        .unwrap_or(60)
}

/// docs/protocol.md "One event stream per bot": events do not pile up. Swept at start and every
/// hour.
const MINI_APP_EVENT_SWEEP_INTERVAL: Duration = Duration::from_secs(3600);

async fn sweep_mini_app_events_forever(broker: Arc<Broker>) {
    loop {
        match broker.sweep_mini_app_events(crate::clock::unix_millis()) {
            Ok(0) => {}
            Ok(removed) => println!("mini-app events expired: {removed}"),
            Err(error) => eprintln!("expiring mini-app events failed: {error:?}"),
        }
        tokio::time::sleep(MINI_APP_EVENT_SWEEP_INTERVAL).await;
    }
}

async fn sleep_idle_devices_forever(broker: Arc<Broker>, live_deliveries: Arc<LiveDeliveryHub>) {
    let days = device_dormant_days();
    let forget_days = device_forget_days();
    loop {
        match broker.sleep_idle_devices(days * 24 * 3600, &live_deliveries.connected()) {
            Ok(slept) if !slept.is_empty() => {
                println!("devices asleep after {days} idle days: {slept:?}")
            }
            Ok(_) => {}
            Err(error) => eprintln!("putting idle devices to sleep failed: {error:?}"),
        }
        if forget_days > 0 {
            match broker.forget_idle_devices(forget_days * 24 * 3600, &live_deliveries.connected()) {
                Ok(forgotten) if !forgotten.is_empty() => {
                    println!("devices forgotten after {forget_days} idle days: {forgotten:?}")
                }
                Ok(_) => {}
                Err(error) => eprintln!("forgetting idle devices failed: {error:?}"),
            }
        }
        tokio::time::sleep(DEVICE_SLEEPER_INTERVAL).await;
    }
}

impl LiveDeliveryHub {
    /// The (account, device) pairs holding a live socket right now.
    fn connected(&self) -> HashSet<(String, String)> {
        self.channels
            .lock()
            .expect("live delivery lock poisoned")
            .iter()
            .filter(|(_, sender)| sender.receiver_count() > 0)
            .map(|(key, _)| key.clone())
            .collect()
    }

    fn subscribe(&self, account_id: &str, device_id: &str) -> broadcast::Receiver<LiveItem> {
        let mut channels = self.channels.lock().expect("live delivery lock poisoned");
        channels.retain(|_, sender| sender.receiver_count() > 0);
        channels
            .entry((account_id.to_string(), device_id.to_string()))
            .or_insert_with(|| broadcast::channel(LIVE_DELIVERY_CHANNEL_CAPACITY).0)
            .subscribe()
    }

    /// Ends the live sockets of a device, or of every device of the account when `device_id` is
    /// `None`: it was deleted, by itself or by the server admin. Dropping the channel's sender ends
    /// its receivers.
    fn close(&self, account_id: &str, device_id: Option<&str>) {
        self.channels
            .lock()
            .expect("live delivery lock poisoned")
            .retain(|(owner, device), _| {
                owner != account_id || device_id.is_some_and(|device_id| device_id != device)
            });
    }

    fn send(&self, account_id: &str, device_id: &str, envelope: MessageEnvelope) {
        self.send_item(account_id, device_id, LiveItem::Envelope(envelope));
    }

    /// docs/protocol.md "Remote wipe": `{"type": "wipe", "by": …}` to each open socket of the
    /// device, which then closes; the channel goes, so nothing else reaches it.
    fn send_wipe(&self, account_id: &str, device_id: &str, by: &str, signed: Option<&serde_json::Value>) {
        let mut frame = serde_json::json!({ "type": "wipe", "by": by });
        for field in ["order", "signer"] {
            if let Some(value) = signed.and_then(|signed| signed.get(field)) {
                frame[field] = value.clone();
            }
        }
        self.send_item(account_id, device_id, LiveItem::Wipe(frame));
        self.close(account_id, Some(device_id));
    }

    /// docs/protocol.md "Frozen accounts": `{"type": "account_frozen"}` to each open socket of every
    /// device of the account, which then close; the channels go with them.
    fn send_frozen(&self, account_id: &str) {
        let senders: Vec<broadcast::Sender<LiveItem>> = self
            .channels
            .lock()
            .expect("live delivery lock poisoned")
            .iter()
            .filter(|((owner, _), _)| owner == account_id)
            .map(|(_, sender)| sender.clone())
            .collect();
        for sender in senders {
            let _ = sender.send(LiveItem::Frozen);
        }
        self.close(account_id, None);
    }

    fn send_item(&self, account_id: &str, device_id: &str, item: LiveItem) {
        let sender = self
            .channels
            .lock()
            .expect("live delivery lock poisoned")
            .get(&(account_id.to_string(), device_id.to_string()))
            .cloned();
        if let Some(sender) = sender {
            let _ = sender.send(item);
        }
    }

    /// Receives every call change of the account from now on.
    fn subscribe_calls(&self, account_id: &str) -> broadcast::Receiver<LiveCallFrame> {
        let mut calls = self.calls.lock().expect("live delivery lock poisoned");
        calls.retain(|_, sender| sender.receiver_count() > 0);
        calls
            .entry(account_id.to_string())
            .or_insert_with(|| broadcast::channel(LIVE_DELIVERY_CHANNEL_CAPACITY).0)
            .subscribe()
    }

    /// Receives every new groups revision of the account from now on.
    fn subscribe_groups(&self, account_id: &str) -> broadcast::Receiver<i64> {
        let mut groups = self.groups.lock().expect("live delivery lock poisoned");
        groups.retain(|_, sender| sender.receiver_count() > 0);
        groups
            .entry(account_id.to_string())
            .or_insert_with(|| broadcast::channel(LIVE_DELIVERY_CHANNEL_CAPACITY).0)
            .subscribe()
    }

    /// Receives every new system message revision of the account from now on.
    fn subscribe_system(&self, account_id: &str) -> broadcast::Receiver<i64> {
        let mut system = self.system.lock().expect("live delivery lock poisoned");
        system.retain(|_, sender| sender.receiver_count() > 0);
        system
            .entry(account_id.to_string())
            .or_insert_with(|| broadcast::channel(LIVE_DELIVERY_CHANNEL_CAPACITY).0)
            .subscribe()
    }

    /// Receives every new mutes revision of the account from now on.
    fn subscribe_mutes(&self, account_id: &str) -> broadcast::Receiver<i64> {
        let mut mutes = self.mutes.lock().expect("live delivery lock poisoned");
        mutes.retain(|_, sender| sender.receiver_count() > 0);
        mutes
            .entry(account_id.to_string())
            .or_insert_with(|| broadcast::channel(LIVE_DELIVERY_CHANNEL_CAPACITY).0)
            .subscribe()
    }

    /// The account's new mutes revision to every socket of it that asked for them.
    fn send_mutes(&self, account_id: &str, revision: i64) {
        let sender = self
            .mutes
            .lock()
            .expect("live delivery lock poisoned")
            .get(account_id)
            .cloned();
        if let Some(sender) = sender {
            let _ = sender.send(revision);
        }
    }

    /// The account's new system message revision to every socket of it that asked for them.
    fn send_system(&self, account_id: &str, revision: i64) {
        let sender = self
            .system
            .lock()
            .expect("live delivery lock poisoned")
            .get(account_id)
            .cloned();
        if let Some(sender) = sender {
            let _ = sender.send(revision);
        }
    }

    /// The account's new groups revision to every socket of it that asked for groups.
    fn send_groups(&self, account_id: &str, revision: i64) {
        let sender = self
            .groups
            .lock()
            .expect("live delivery lock poisoned")
            .get(account_id)
            .cloned();
        if let Some(sender) = sender {
            let _ = sender.send(revision);
        }
    }

    /// A call change to every socket of the account that asked for calls.
    fn send_call(&self, account_id: &str, frame: LiveCallFrame) {
        let sender = self
            .calls
            .lock()
            .expect("live delivery lock poisoned")
            .get(account_id)
            .cloned();
        if let Some(sender) = sender {
            let _ = sender.send(frame);
        }
    }
}

/// Wakes a bot's waiting `GET /v1/bot-api/mini-apps/events` when an event for one of its instances
/// is stored. In-process, like live delivery: one channel per bot with someone waiting on it.
#[derive(Debug, Default)]
struct MiniAppEventSignals {
    channels: Mutex<HashMap<String, broadcast::Sender<()>>>,
}

impl MiniAppEventSignals {
    /// Receives a signal for every event for the bot from now on.
    fn subscribe(&self, bot_account_id: &str) -> broadcast::Receiver<()> {
        let mut channels = self.channels.lock().expect("mini-app event lock poisoned");
        channels.retain(|_, sender| sender.receiver_count() > 0);
        channels
            .entry(bot_account_id.to_string())
            .or_insert_with(|| broadcast::channel(16).0)
            .subscribe()
    }

    fn notify(&self, bot_account_id: &str) {
        let channels = self.channels.lock().expect("mini-app event lock poisoned");
        if let Some(sender) = channels.get(bot_account_id) {
            let _ = sender.send(());
        }
    }
}

/// Short-lived, single-use tickets that let a browser open the live WebSocket without setting the
/// `x-tao-*` signing headers (which the browser WebSocket API forbids). A ticket is minted by a
/// normal signed `POST /v1/live-tickets`, then consumed exactly once by `GET /v1/live/{device}`.
#[derive(Debug, Default)]
struct LiveTicketStore {
    tickets: Mutex<HashMap<String, LiveTicket>>,
}

#[derive(Debug, Clone)]
struct LiveTicket {
    account_id: String,
    device_id: String,
    /// The account's signing key when the ticket was made: a rotation since then voids it.
    signing_key: String,
    expires_at: i64,
}

impl LiveTicketStore {
    /// A ticket for this device, under the account's signing key of the moment.
    fn issue(&self, account_id: &str, device_id: &str, signing_key: &str) -> (String, i64) {
        let mut bytes = [0_u8; 24];
        SystemRandom::new()
            .fill(&mut bytes)
            .expect("system rng must produce live ticket bytes");
        let ticket = encode_b64(&bytes);
        let now = crate::clock::unix_seconds();
        let expires_at = now + LIVE_TICKET_TTL_SECONDS;

        let mut tickets = self.tickets.lock().expect("live ticket lock poisoned");
        tickets.retain(|_, entry| entry.expires_at > now);
        tickets.insert(
            ticket.clone(),
            LiveTicket {
                account_id: account_id.to_string(),
                device_id: device_id.to_string(),
                signing_key: signing_key.to_string(),
                expires_at,
            },
        );
        (ticket, expires_at)
    }

    /// The account and the signing key of a valid ticket for this device, used up.
    fn consume(&self, ticket: &str, device_id: &str) -> Option<(String, String)> {
        let now = crate::clock::unix_seconds();
        let mut tickets = self.tickets.lock().expect("live ticket lock poisoned");
        tickets.retain(|_, entry| entry.expires_at > now);
        // Only a correct, unexpired, device-matched ticket is consumed; a mismatch leaves a valid
        // ticket intact so a stray attempt cannot grief a legitimate browser handshake.
        match tickets.get(ticket) {
            Some(entry) if entry.device_id == device_id && entry.expires_at > now => {
                let found = (entry.account_id.clone(), entry.signing_key.clone());
                tickets.remove(ticket);
                Some(found)
            }
            _ => None,
        }
    }
}

#[allow(clippy::too_many_arguments)]
async fn live_socket(
    mut socket: WebSocket,
    mut receiver: broadcast::Receiver<LiveItem>,
    calls: Option<LiveCalls>,
    groups: Option<LiveGroups>,
    system: Option<LiveGroups>,
    mutes: Option<LiveGroups>,
    presence: Arc<PresenceTracker>,
    keepalive: LiveKeepalive,
    account_id: String,
    device_id: String,
) {
    presence.connect(&account_id, &device_id);
    let (mut call_receiver, current_calls) = match calls {
        Some(LiveCalls { receiver, current }) => (Some(receiver), current),
        None => (None, Vec::new()),
    };
    let (mut groups_receiver, current_groups) = match groups {
        Some(LiveGroups { receiver, current }) => (Some(receiver), current),
        None => (None, 0),
    };
    let (mut system_receiver, mut current_system) = match system {
        Some(LiveGroups { receiver, current }) => (Some(receiver), current),
        None => (None, 0),
    };
    let (mut mutes_receiver, current_mutes) = match mutes {
        Some(LiveGroups { receiver, current }) => (Some(receiver), current),
        None => (None, 0),
    };
    'live: {
        for frame in &current_calls {
            if !send_json(&mut socket, frame).await {
                break 'live;
            }
        }
        if current_groups > 0 && !send_json(&mut socket, &groups_frame(current_groups)).await {
            break 'live;
        }
        if current_system > 0 && !send_json(&mut socket, &system_frame(current_system)).await {
            break 'live;
        }
        if current_mutes > 0 && !send_json(&mut socket, &mutes_frame(current_mutes)).await {
            break 'live;
        }
        let mut pings = tokio::time::interval_at(
            tokio::time::Instant::now() + keepalive.interval,
            keepalive.interval,
        );
        pings.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        let mut unanswered_ping: Option<Instant> = None;
        loop {
            tokio::select! {
                Some(incoming) = socket.recv() => {
                    match incoming {
                        Ok(Message::Close(_)) | Err(_) => break,
                        Ok(Message::Pong(_)) => unanswered_ping = None,
                        Ok(_) => {}
                    }
                }
                _ = pings.tick() => {
                    if unanswered_ping.is_some_and(|sent| sent.elapsed() >= keepalive.pong_timeout) {
                        let _ = socket.send(Message::Close(None)).await;
                        break;
                    }
                    if socket.send(Message::Ping(Bytes::new())).await.is_err() {
                        break;
                    }
                    unanswered_ping.get_or_insert_with(Instant::now);
                }
                item = receiver.recv() => {
                    let Ok(item) = item else {
                        // The broker ended the session: the socket lagged, or its account or device
                        // was deleted. Say so with a close frame rather than just going away.
                        let _ = socket.send(Message::Close(None)).await;
                        break;
                    };
                    match item {
                        LiveItem::Envelope(envelope) => {
                            if !send_json(&mut socket, &envelope).await {
                                break;
                            }
                        }
                        LiveItem::Wipe(frame) => {
                            let _ = send_json(&mut socket, &frame).await;
                            let _ = socket.send(Message::Close(None)).await;
                            break;
                        }
                        LiveItem::Frozen => {
                            let _ = send_json(&mut socket, &serde_json::json!({ "type": "account_frozen" })).await;
                            let _ = socket.send(Message::Close(None)).await;
                            break;
                        }
                    }
                }
                frame = next_call_frame(&mut call_receiver) => {
                    let Ok(frame) = frame else {
                        // Lagged behind the account's call changes, like a lagging envelope stream.
                        let _ = socket.send(Message::Close(None)).await;
                        break;
                    };
                    if !send_json(&mut socket, &frame).await {
                        break;
                    }
                }
                revision = next_groups_revision(&mut groups_receiver) => {
                    match revision {
                        Ok(revision) => {
                            if !send_json(&mut socket, &groups_frame(revision)).await {
                                break;
                            }
                        }
                        // Only the newest revision matters; a later one follows.
                        Err(broadcast::error::RecvError::Lagged(_)) => {}
                        Err(broadcast::error::RecvError::Closed) => groups_receiver = None,
                    }
                }
                revision = next_groups_revision(&mut system_receiver) => {
                    match revision {
                        // Announced after this socket read it as the current one.
                        Ok(revision) if revision <= current_system => {}
                        Ok(revision) => {
                            current_system = revision;
                            if !send_json(&mut socket, &system_frame(revision)).await {
                                break;
                            }
                        }
                        Err(broadcast::error::RecvError::Lagged(_)) => {}
                        Err(broadcast::error::RecvError::Closed) => system_receiver = None,
                    }
                }
                revision = next_groups_revision(&mut mutes_receiver) => {
                    match revision {
                        Ok(revision) => {
                            if !send_json(&mut socket, &mutes_frame(revision)).await {
                                break;
                            }
                        }
                        Err(broadcast::error::RecvError::Lagged(_)) => {}
                        Err(broadcast::error::RecvError::Closed) => mutes_receiver = None,
                    }
                }
                else => break,
            }
        }
    }
    presence.disconnect(&account_id, &device_id);
}

/// Sends one frame as JSON text; false when the socket is gone.
async fn send_json(socket: &mut WebSocket, frame: &impl Serialize) -> bool {
    let Ok(payload) = serde_json::to_string(frame) else {
        return false;
    };
    socket.send(Message::Text(payload.into())).await.is_ok()
}

/// The next groups revision for a socket that asked for groups; never, for one that did not.
async fn next_groups_revision(
    receiver: &mut Option<broadcast::Receiver<i64>>,
) -> Result<i64, broadcast::error::RecvError> {
    match receiver {
        Some(receiver) => receiver.recv().await,
        None => std::future::pending().await,
    }
}

/// The next call change for a socket that asked for calls; never, for one that did not.
async fn next_call_frame(
    receiver: &mut Option<broadcast::Receiver<LiveCallFrame>>,
) -> Result<LiveCallFrame, broadcast::error::RecvError> {
    match receiver {
        Some(receiver) => receiver.recv().await,
        None => std::future::pending().await,
    }
}

#[derive(Debug, Default)]
struct PresenceTracker {
    sessions: Mutex<HashMap<(String, String), usize>>,
}

impl PresenceTracker {
    fn connect(&self, account_id: &str, device_id: &str) {
        let mut sessions = self.sessions.lock().expect("presence lock poisoned");
        *sessions
            .entry((account_id.to_string(), device_id.to_string()))
            .or_insert(0) += 1;
    }

    fn disconnect(&self, account_id: &str, device_id: &str) {
        let mut sessions = self.sessions.lock().expect("presence lock poisoned");
        let key = (account_id.to_string(), device_id.to_string());
        let Some(count) = sessions.get_mut(&key) else {
            return;
        };
        *count = count.saturating_sub(1);
        if *count == 0 {
            sessions.remove(&key);
        }
    }

    fn response(&self, account_id: &str) -> PresenceResponse {
        let sessions = self.sessions.lock().expect("presence lock poisoned");
        let mut online_device_ids: Vec<String> = sessions
            .iter()
            .filter(|((session_account_id, _), count)| {
                session_account_id == account_id && **count > 0
            })
            .map(|((_, device_id), _)| device_id.clone())
            .collect();
        online_device_ids.sort();

        PresenceResponse {
            account_id: account_id.to_string(),
            online: !online_device_ids.is_empty(),
            online_device_ids,
        }
    }

    fn stats(&self) -> PresenceStats {
        let sessions = self.sessions.lock().expect("presence lock poisoned");
        let mut account_ids = std::collections::HashSet::new();
        let mut online_device_count = 0;

        for ((account_id, _), count) in sessions.iter() {
            if *count > 0 {
                account_ids.insert(account_id.clone());
                online_device_count += 1;
            }
        }

        PresenceStats {
            online_account_count: account_ids.len(),
            online_device_count,
        }
    }
}

struct PresenceStats {
    online_account_count: usize,
    online_device_count: usize,
}

/// At most one push per recipient device and sender every `min_interval` (docs/protocol.md
/// "push_behavior"). A message inside that window is never dropped: the newest one is held and
/// released when the window ends, as a quiet update of the alert before it, so the last message of
/// a burst is always announced.
#[derive(Debug)]
struct PushNotificationLimiter<T> {
    min_interval: Duration,
    windows: Mutex<HashMap<PushNotificationKey, PushWindow<T>>>,
}

#[derive(Debug)]
struct PushWindow<T> {
    last_sent: Instant,
    held: Option<T>,
}

/// What to do with an offered push: send it now, or hold it. The first push held in a window says
/// how long until `PushNotificationLimiter::release` is due.
#[derive(Debug, PartialEq, Eq)]
enum PushAdmission<T> {
    Send(T),
    Hold { release_after: Option<Duration> },
}

impl<T> PushNotificationLimiter<T> {
    fn new(min_interval: Duration) -> Self {
        Self {
            min_interval,
            windows: Mutex::new(HashMap::new()),
        }
    }

    fn offer(
        &self,
        recipient_account_id: &str,
        device_id: &str,
        sender_account_id: &str,
        push: T,
        now: Instant,
    ) -> PushAdmission<T> {
        if self.min_interval.is_zero() {
            return PushAdmission::Send(push);
        }

        let key = PushNotificationKey::new(recipient_account_id, device_id, sender_account_id);
        let mut windows = self
            .windows
            .lock()
            .expect("push notification limiter lock poisoned");

        match windows.get_mut(&key) {
            Some(window) if now.saturating_duration_since(window.last_sent) < self.min_interval => {
                let first = window.held.replace(push).is_none();
                PushAdmission::Hold {
                    release_after: first.then(|| {
                        (window.last_sent + self.min_interval).saturating_duration_since(now)
                    }),
                }
            }
            _ => {
                // A push still held from the window before is older than this one: it goes unsent.
                windows.insert(
                    key,
                    PushWindow {
                        last_sent: now,
                        held: None,
                    },
                );
                PushAdmission::Send(push)
            }
        }
    }

    /// The push held in the window that just ended, if there still is one; sending it opens the
    /// next window.
    fn release(
        &self,
        recipient_account_id: &str,
        device_id: &str,
        sender_account_id: &str,
        now: Instant,
    ) -> Option<T> {
        let key = PushNotificationKey::new(recipient_account_id, device_id, sender_account_id);
        let mut windows = self
            .windows
            .lock()
            .expect("push notification limiter lock poisoned");
        let window = windows.get_mut(&key)?;
        let held = window.held.take()?;
        window.last_sent = now;
        Some(held)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
struct PushNotificationKey {
    recipient_account_id: String,
    device_id: String,
    sender_account_id: String,
}

impl PushNotificationKey {
    fn new(recipient_account_id: &str, device_id: &str, sender_account_id: &str) -> Self {
        Self {
            recipient_account_id: recipient_account_id.to_string(),
            device_id: device_id.to_string(),
            sender_account_id: sender_account_id.to_string(),
        }
    }
}

fn push_notification_min_interval() -> Duration {
    std::env::var("TAO_PUSH_NOTIFICATION_MIN_INTERVAL_SECONDS")
        .ok()
        .and_then(|value| value.trim().parse::<u64>().ok())
        .map(Duration::from_secs)
        .unwrap_or(Duration::from_secs(PUSH_NOTIFICATION_MIN_INTERVAL_SECONDS))
}

#[derive(Debug, Serialize)]
struct ErrorResponse {
    error: String,
}

#[derive(Debug)]
pub struct ApiError {
    status: StatusCode,
    message: String,
    /// More fields of the error's JSON beside `error`, e.g. `by` of `device_wiped` or the `call` of
    /// `call_already_ringing`.
    extra: Option<serde_json::Map<String, serde_json::Value>>,
}

impl ApiError {
    fn ai(error: AiError) -> Self {
        let (status, message) = match error {
            AiError::DailyLimit => (StatusCode::TOO_MANY_REQUESTS, "daily AI limit reached"),
            AiError::InputTooLarge => (StatusCode::PAYLOAD_TOO_LARGE, "AI input too large"),
            AiError::RateLimited => (StatusCode::TOO_MANY_REQUESTS, "AI provider rate limit exceeded"),
            AiError::TimedOut => (StatusCode::GATEWAY_TIMEOUT, "AI provider timed out"),
            AiError::ProviderFailed => (StatusCode::BAD_GATEWAY, "AI provider request failed"),
            AiError::Unavailable => (StatusCode::BAD_GATEWAY, "AI provider unavailable"),
            AiError::InvalidResponse => (StatusCode::BAD_GATEWAY, "invalid AI provider response"),
        };
        Self {
            status,
            message: message.to_string(),
            extra: None,
        }
    }

    /// This error with `name: value` beside `error` in its JSON.
    fn with(mut self, name: &str, value: serde_json::Value) -> Self {
        self.extra
            .get_or_insert_with(serde_json::Map::new)
            .insert(name.to_string(), value);
        self
    }

    fn broker(error: BrokerError) -> Self {
        // docs/protocol.md "Remote wipe": `{"error": "device_wiped", "by": "admin"}`; "Frozen
        // accounts": `{"error": "account_frozen", "account_id": …}`, the signer's own or the one the
        // request reaches.
        // docs/protocol.md "Signed orders": the order or statement and its signer, once signed.
        fn signed_fields(signed: &Option<Box<serde_json::Value>>, name: &'static str) -> Vec<(&'static str, serde_json::Value)> {
            signed
                .as_deref()
                .map(|signed| {
                    [name, "signer"]
                        .into_iter()
                        .filter_map(|field| signed.get(field).map(|value| (field, value.clone())))
                        .collect()
                })
                .unwrap_or_default()
        }
        let extra: Vec<(&str, serde_json::Value)> = match &error {
            BrokerError::DeviceWiped(by, signed) => {
                let mut fields = vec![("by", serde_json::Value::String(by.clone()))];
                fields.extend(signed_fields(signed, "order"));
                fields
            }
            BrokerError::AccountDeleted(signed) => signed_fields(signed, "statement"),
            BrokerError::AccountFrozen(account_id) => {
                vec![("account_id", serde_json::Value::String(account_id.clone()))]
            }
            // docs/protocol.md "Key rotation": `{"error": "key_rotated", "key_generation": N,
            // "key_chain": […]}`.
            BrokerError::KeyRotated(generation, chain) => vec![
                ("key_generation", serde_json::Value::from(*generation)),
                ("key_chain", chain.as_ref().clone()),
            ],
            // docs/protocol.md "The device's clock": `{"error": "clock_skew", "server_time": …}`.
            BrokerError::ClockSkew(server_time) => vec![("server_time", serde_json::Value::from(*server_time))],
            // `{"error": "key_rotation_devices_unlisted", "device_ids": […]}`.
            BrokerError::KeyRotationDevicesUnlisted(device_ids) => {
                vec![("device_ids", serde_json::Value::from(device_ids.clone()))]
            }
            // docs/protocol.md "Request canon v3": `{"error": "wrong_host", "public_url": …}`.
            BrokerError::WrongHost(Some(public_url)) => {
                vec![("public_url", serde_json::Value::String(public_url.clone()))]
            }
            _ => Vec::new(),
        };
        let (status, message) = match error {
            BrokerError::DeviceWiped(..) => (StatusCode::FORBIDDEN, "device_wiped".to_string()),
            // Fixed machine-readable strings (docs/protocol.md "Signing out").
            BrokerError::DeviceSignedOut => (StatusCode::FORBIDDEN, "device_signed_out".to_string()),
            BrokerError::LastDevice => (StatusCode::CONFLICT, "last_device".to_string()),
            // Fixed machine-readable strings (docs/protocol.md "Key rotation and device keys").
            BrokerError::KeyRotated(..) => (StatusCode::UNAUTHORIZED, "key_rotated".to_string()),
            BrokerError::KeyRotationStale => (StatusCode::CONFLICT, "key_rotation_stale".to_string()),
            BrokerError::KeyInUse => (StatusCode::CONFLICT, "key_in_use".to_string()),
            BrokerError::KeyRotationDue => (StatusCode::CONFLICT, "key_rotation_due".to_string()),
            BrokerError::KeyPackageNotFound => (StatusCode::NOT_FOUND, "key_package_not_found".to_string()),
            BrokerError::KeyRotationDevicesUnlisted(_) => {
                (StatusCode::BAD_REQUEST, "key_rotation_devices_unlisted".to_string())
            }
            // Fixed machine-readable strings (docs/protocol.md "Device request keys").
            BrokerError::DeviceKeyUnknown => (StatusCode::UNAUTHORIZED, "device_key_unknown".to_string()),
            BrokerError::DeviceKeyRequired => (StatusCode::UNAUTHORIZED, "device_key_required".to_string()),
            BrokerError::DeviceKeyBound => (StatusCode::CONFLICT, "device_key_bound".to_string()),
            // Fixed machine-readable strings (docs/protocol.md "Account transfer v2").
            BrokerError::Transfer(transfer) => {
                use crate::store::TransferError;
                let status = match transfer {
                    TransferError::NotFound => StatusCode::NOT_FOUND,
                    TransferError::Expired | TransferError::Cancelled | TransferError::Delivered => StatusCode::GONE,
                    TransferError::Taken | TransferError::NotJoined | TransferError::Sealed => StatusCode::CONFLICT,
                    TransferError::TokenInvalid => StatusCode::FORBIDDEN,
                };
                (status, transfer.code().to_string())
            }
            BrokerError::WrongHost(_) => (StatusCode::UNAUTHORIZED, "wrong_host".to_string()),
            BrokerError::AccountFrozen(_) => (StatusCode::FORBIDDEN, "account_frozen".to_string()),
            BrokerError::AccountExists => {
                (StatusCode::CONFLICT, "account already exists".to_string())
            }
            BrokerError::AccountNotFound => {
                (StatusCode::NOT_FOUND, "account not found".to_string())
            }
            BrokerError::AccountDeleted(_) => (StatusCode::GONE, "account deleted".to_string()),
            BrokerError::DeviceExists => {
                (StatusCode::CONFLICT, "device already exists".to_string())
            }
            BrokerError::DeviceNotFound => (StatusCode::NOT_FOUND, "device not found".to_string()),
            BrokerError::ContactBundleNotFound => (
                StatusCode::NOT_FOUND,
                "contact bundle not found".to_string(),
            ),
            BrokerError::FileNotFound => (StatusCode::NOT_FOUND, "file not found".into()),
            BrokerError::FileTooLarge => (StatusCode::PAYLOAD_TOO_LARGE, "encrypted file too large".into()),
            BrokerError::FileQuotaExceeded => (StatusCode::PAYLOAD_TOO_LARGE, "file owner quota exceeded".into()),
            BrokerError::FilesScanRunning => (StatusCode::CONFLICT, "a file scan is already running".into()),
            // A fixed machine-readable string (docs/protocol.md "Blocking").
            BrokerError::Blocked => (StatusCode::FORBIDDEN, "blocked".into()),
            // docs/protocol.md "Reports".
            BrokerError::ReportConflict => (
                StatusCode::CONFLICT,
                "report id already exists with a different report".into(),
            ),
            BrokerError::ReportKeyInvalid => (StatusCode::BAD_REQUEST, "report_key_invalid".into()),
            BrokerError::EnvelopeV2Required => {
                (StatusCode::BAD_REQUEST, "envelope_v2_required".into())
            }
            BrokerError::ChatIdMismatch => (StatusCode::BAD_REQUEST, "chat_id_mismatch".into()),
            BrokerError::TooManyReports => (StatusCode::TOO_MANY_REQUESTS, "too many reports".into()),
            BrokerError::ReportNotFound => (StatusCode::NOT_FOUND, "report not found".into()),
            BrokerError::MessageNotFound => {
                (StatusCode::NOT_FOUND, "message not found".to_string())
            }
            BrokerError::MessageConflict => (
                StatusCode::CONFLICT,
                "message id already exists with a different envelope".to_string(),
            ),
            BrokerError::MiniAppStateConflict => (
                StatusCode::CONFLICT,
                "mini-app state version conflict".to_string(),
            ),
            BrokerError::MiniAppEventConflict => (
                StatusCode::CONFLICT,
                "mini-app event id conflict".to_string(),
            ),
            BrokerError::SubscriptionNotFound => {
                (StatusCode::NOT_FOUND, "subscription not found".to_string())
            }
            BrokerError::SubscriptionRequired => (
                StatusCode::FORBIDDEN,
                "accepted subscription required".to_string(),
            ),
            BrokerError::WeMembershipRequired => (
                StatusCode::FORBIDDEN,
                "only members of We can write to it".to_string(),
            ),
            // docs/protocol.md "Groups": one answer for "no such group" and "you never were in it".
            BrokerError::GroupNotFound => (StatusCode::NOT_FOUND, "group not found".to_string()),
            BrokerError::GroupConflict(message) => (StatusCode::CONFLICT, message),
            // A fixed machine-readable string (docs/protocol.md "Key bundle v2").
            BrokerError::KeyBundleStale => (StatusCode::CONFLICT, "key_bundle_stale".to_string()),
            // Fixed machine-readable strings: clients show them (docs/protocol.md "Invites").
            BrokerError::InviteRequired => (StatusCode::FORBIDDEN, "invite_required".to_string()),
            BrokerError::InviteInvalid => (StatusCode::FORBIDDEN, "invite_invalid".to_string()),
            BrokerError::InviteNotFound => (StatusCode::NOT_FOUND, "invite not found".to_string()),
            BrokerError::Forbidden(message) => (StatusCode::FORBIDDEN, message),
            BrokerError::DelegationRequired => {
                (StatusCode::FORBIDDEN, "delegation required".to_string())
            }
            BrokerError::InvalidSubscriptionTransition => (
                StatusCode::CONFLICT,
                "invalid subscription transition".to_string(),
            ),
            BrokerError::ReplayDetected => (StatusCode::CONFLICT, "replay detected".to_string()),
            BrokerError::ClockSkew(_) => (StatusCode::BAD_REQUEST, "clock_skew".to_string()),
            BrokerError::SignatureRequired => (
                StatusCode::UNAUTHORIZED,
                "request signature required".to_string(),
            ),
            BrokerError::MiniAppNotFound => (StatusCode::NOT_FOUND, "mini-app instance not found".to_string()),
            BrokerError::CallsNotConfigured => {
                (StatusCode::NOT_FOUND, "calls are not configured".to_string())
            }
            BrokerError::CallNotFound => (StatusCode::NOT_FOUND, "call not found".to_string()),
            BrokerError::CallExists => (StatusCode::CONFLICT, "call id already exists".to_string()),
            BrokerError::CallAnswered => (StatusCode::CONFLICT, "call_answered".to_string()),
            // The handlers add the ringing call itself (`already_ringing`).
            BrokerError::CallAlreadyRinging(_) => {
                (StatusCode::CONFLICT, "call_already_ringing".to_string())
            }
            // Not 410: that status only ever means the signing account was deleted (clients leave
            // it).
            // Fixed machine-readable strings (docs/protocol.md "Video").
            BrokerError::CallNotActive => (StatusCode::CONFLICT, "call_not_active".to_string()),
            BrokerError::VideoUnsupported => (StatusCode::CONFLICT, "video_unsupported".to_string()),
            BrokerError::CallEnded => (StatusCode::CONFLICT, "call_ended".to_string()),
            BrokerError::InvalidInput(message) => (StatusCode::BAD_REQUEST, message),
            BrokerError::Crypto(_) => (StatusCode::UNAUTHORIZED, "invalid signature".to_string()),
            BrokerError::Storage(message) => {
                // The library's text (an SQL fragment, a path) is for the log, not the client.
                eprintln!("storage error: {message}");
                (StatusCode::INTERNAL_SERVER_ERROR, "storage error".to_string())
            }
        };
        extra.into_iter().fold(
            Self {
                status,
                message,
                extra: None,
            },
            |api, (name, value)| api.with(name, value),
        )
    }
}

impl From<BrokerError> for ApiError {
    fn from(value: BrokerError) -> Self {
        Self::broker(value)
    }
}

impl From<serde_json::Error> for ApiError {
    fn from(value: serde_json::Error) -> Self {
        Self {
            status: StatusCode::BAD_REQUEST,
            message: format!("invalid json: {value}"),
            extra: None,
        }
    }
}

impl IntoResponse for ApiError {
    fn into_response(self) -> Response {
        let Some(mut extra) = self.extra else {
            return (
                self.status,
                Json(ErrorResponse {
                    error: self.message,
                }),
            )
                .into_response();
        };
        extra.insert("error".to_string(), serde_json::Value::String(self.message));
        let retry_after = extra.get("retry_after").and_then(serde_json::Value::as_u64);
        let mut response = (self.status, Json(serde_json::Value::Object(extra))).into_response();
        if let Some(seconds) = retry_after {
            response.headers_mut().insert(header::RETRY_AFTER, HeaderValue::from(seconds));
        }
        response
    }
}

#[cfg(test)]
mod tests {
    use std::time::{Duration, Instant};

    use axum::Router;
    use axum::body::Body;
    use axum::http::{Request, StatusCode};
    use ring::rand::{SecureRandom, SystemRandom};
    use ring::signature::{Ed25519KeyPair, KeyPair};
    use serde_json::{Value, json};
    use tower::ServiceExt;

    use super::{
        ADMIN_APP_HTML, LiveDeliveryHub, LiveTicketStore, PresenceTracker, PushAdmission,
        PushNotificationLimiter,
    };
    use crate::crypto::{account_id_from_signing_key, encode_b64};
    use crate::protocol::{
        AccountRegistration, KeyBundle, MessageEnvelope, PushBehavior, canonical_key_bundle,
        canonical_key_bundle_v2, canonical_message, canonical_request,
    };
    use crate::store::Broker;

    struct HttpIdentity {
        pkcs8: Vec<u8>,
        pair: Ed25519KeyPair,
        account_id: String,
        device_id: String,
    }

    impl HttpIdentity {
        fn new(device_id: &str) -> Self {
            let pkcs8 = Ed25519KeyPair::generate_pkcs8(&SystemRandom::new()).expect("pkcs8");
            let pair = Ed25519KeyPair::from_pkcs8(pkcs8.as_ref()).expect("key pair");
            let account_id = account_id_from_signing_key(&encode_b64(pair.public_key().as_ref()))
                .expect("account id");
            Self {
                pkcs8: pkcs8.as_ref().to_vec(),
                pair,
                account_id,
                device_id: device_id.to_string(),
            }
        }

        /// The same account, signing as another of its devices.
        fn on_device(&self, device_id: &str) -> Self {
            Self {
                pkcs8: self.pkcs8.clone(),
                pair: Ed25519KeyPair::from_pkcs8(&self.pkcs8).expect("key pair"),
                account_id: self.account_id.clone(),
                device_id: device_id.to_string(),
            }
        }

        fn message(
            &self,
            recipient_account_id: &str,
            message_id: &str,
            push_behavior: Option<PushBehavior>,
            push_preview: Option<&str>,
        ) -> String {
            let mut envelope = MessageEnvelope {
                version: Some(crate::protocol::ENVELOPE_VERSION.to_string()),
                message_id: message_id.to_string(),
                sender_account_id: self.account_id.clone(),
                sender_device_id: self.device_id.clone(),
                recipient_account_id: recipient_account_id.to_string(),
                sent_at: 1_000,
                nonce: format!("nonce-{message_id}"),
                ciphertext: format!("ciphertext-{message_id}"),
                envelope_signature: String::new(),
                push_behavior,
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
            };
            envelope.envelope_signature = self.sign(&canonical_message(&envelope));
            serde_json::to_string(&envelope).expect("envelope json")
        }

        fn sign(&self, message: &str) -> String {
            encode_b64(self.pair.sign(message.as_bytes()).as_ref())
        }

        /// The signing key, which `registration()` also uses as the encryption key.
        fn public_key(&self) -> String {
            encode_b64(self.pair.public_key().as_ref())
        }

        /// docs/protocol.md "Key bundle v2" over the keys `registration()` sends.
        fn key_bundle(&self, issued_at: i64) -> KeyBundle {
            KeyBundle {
                version: 2,
                issued_at,
                signature: self.sign(&canonical_key_bundle_v2(
                    &self.public_key(),
                    &self.public_key(),
                    issued_at,
                )),
            }
        }

        fn registration(&self) -> String {
            let public_key = encode_b64(self.pair.public_key().as_ref());
            let mut registration = AccountRegistration {
                display_name: None,
                signing_public_key: public_key.clone(),
                encryption_public_key: public_key,
                key_bundle_signature: String::new(),
                key_bundle: None,
                invite_code: None,
            };
            registration.key_bundle_signature = self.sign(&canonical_key_bundle(&registration));
            serde_json::to_string(&registration).expect("registration json")
        }

        fn request(&self, method: &str, path: &str, body: &str) -> Request<Body> {
            let timestamp = crate::clock::unix_seconds();
            let mut nonce = [0_u8; 12];
            SystemRandom::new().fill(&mut nonce).expect("nonce");
            let nonce = encode_b64(&nonce);
            let signature = self.sign(&canonical_request(
                method,
                path,
                timestamp,
                &nonce,
                body.as_bytes(),
                &self.account_id,
                &self.device_id,
            ));
            Request::builder()
                .method(method)
                .uri(path)
                .header("content-type", "application/json")
                .header("x-tao-account-id", &self.account_id)
                .header("x-tao-device-id", &self.device_id)
                .header("x-tao-timestamp", timestamp.to_string())
                .header("x-tao-nonce", nonce)
                .header("x-tao-signature", signature)
                .body(Body::from(body.to_string()))
                .expect("request")
        }

        /// The owner's own self-sync copy, written and signed by this identity as the delegate.
        fn delegated_envelope(
            &self,
            owner_account_id: &str,
            recipient_account_id: &str,
            message_id: &str,
        ) -> String {
            let mut envelope = MessageEnvelope {
                version: Some(crate::protocol::ENVELOPE_VERSION.to_string()),
                message_id: message_id.to_string(),
                sender_account_id: owner_account_id.to_string(),
                sender_device_id: self.device_id.clone(),
                recipient_account_id: recipient_account_id.to_string(),
                sent_at: 1_000,
                nonce: format!("nonce-{message_id}"),
                ciphertext: format!("ciphertext-{message_id}"),
                envelope_signature: String::new(),
                push_behavior: None,
                push_preview: None,
                push_image_url: None,
                server_sequence: None,
                // A sender's claim is ignored; the broker attests the real delegate.
                delegated_by: Some(owner_account_id.to_string()),
                accepted_at_ms: None,
                chat_id: None,
                client_message_id: None,
                target_client_message_id: None,
                thread_root_id: None,
                file_ids: None,
                supersede: None,
            };
            envelope.envelope_signature = self.sign(&canonical_message(&envelope));
            serde_json::to_string(&envelope).expect("envelope json")
        }
    }

    async fn call(router: &Router, request: Request<Body>) -> (StatusCode, Value) {
        let response = router.clone().oneshot(request).await.expect("response");
        let status = response.status();
        let bytes = axum::body::to_bytes(response.into_body(), usize::MAX)
            .await
            .expect("body");
        let body = if bytes.is_empty() {
            Value::Null
        } else {
            serde_json::from_slice(&bytes).expect("json body")
        };
        (status, body)
    }

    #[tokio::test]
    async fn encrypted_files_and_saved_routes_authentication_wire_and_acl() {
        let root = std::env::temp_dir().join(format!(
            "tao-http-files-{}",
            crate::clock::unix_nanos()
        ));
        let broker = std::sync::Arc::new(Broker::new_persistent(root.join("broker.sqlite3")).unwrap());
        let router = super::router_with_broker(broker);
        let alice = HttpIdentity::new("writer");
        let bob = HttpIdentity::new("outsider");
        for identity in [&alice, &bob] {
            assert_eq!(
                call(
                    &router,
                    Request::post("/v1/accounts")
                        .header("content-type", "application/json")
                        .body(Body::from(identity.registration()))
                        .unwrap()
                )
                .await
                .0,
                StatusCode::OK
            );
            let body = json!({"device_id": identity.device_id, "label": "Device"}).to_string();
            assert_eq!(
                call(&router, identity.request("POST", "/v1/devices", &body))
                    .await
                    .0,
                StatusCode::OK
            );
        }
        let (_, info) = call(
            &router,
            Request::get("/v1/server-info").body(Body::empty()).unwrap(),
        )
        .await;
        assert!(
            info["capabilities"]
                .as_array()
                .unwrap()
                .contains(&json!("saved-messages"))
        );
        assert!(
            info["capabilities"]
                .as_array()
                .unwrap()
                .contains(&json!("encrypted-files"))
        );
        let body =
            json!({"recipient_account_id": alice.account_id, "ciphertext": encode_b64(&[9; 32])})
                .to_string();
        let mut tampered = alice.request("POST", "/v1/files", &body);
        *tampered.body_mut() = Body::from(body.replace(&encode_b64(&[9; 32]), &encode_b64(&[8; 32])));
        assert_eq!(call(&router, tampered).await.0, StatusCode::UNAUTHORIZED);
        let (status, stored) = call(&router, alice.request("POST", "/v1/files", &body)).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(stored["size_bytes"], 32);
        assert_eq!(stored["sha256"], crate::crypto::sha256_hex(&[9; 32]));
        let path = format!("/v1/files/{}", stored["file_id"].as_str().unwrap());
        let response = router
            .clone()
            .oneshot(alice.request("GET", &path, ""))
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::OK);
        assert_eq!(
            response.headers()["content-type"],
            "application/octet-stream"
        );
        assert_eq!(response.headers()["cache-control"], "private, no-store");
        assert_eq!(response.headers()["x-content-type-options"], "nosniff");
        assert_eq!(
            axum::body::to_bytes(response.into_body(), 64)
                .await
                .unwrap()
                .as_ref(),
            &[9; 32]
        );
        assert_eq!(
            call(&router, bob.request("GET", &path, "")).await.0,
            StatusCode::NOT_FOUND
        );
        assert_eq!(
            call(&router, Request::get(&path).body(Body::empty()).unwrap())
                .await
                .0,
            StatusCode::UNAUTHORIZED
        );
        let saved = alice.delegated_envelope(&alice.account_id, &alice.account_id, "saved-http");
        assert_eq!(
            call(&router, alice.request("POST", "/v1/saved-messages", &saved))
                .await
                .0,
            StatusCode::OK
        );
        assert_eq!(
            call(&router, bob.request("POST", "/v1/saved-messages", &saved))
                .await
                .0,
            StatusCode::BAD_REQUEST
        );
        let (_, history) = call(&router, alice.request("GET", "/v1/history/writer", "")).await;
        assert_eq!(history["messages"][0]["message_id"], "saved-http");
        std::fs::remove_dir_all(root).unwrap();
    }

    /// The arrival stamp the skew window is measured from is the broker's own: a client that sends
    /// it with an old time to pass an old timestamp off as fresh is overwritten.
    #[tokio::test]
    async fn a_client_cannot_supply_its_own_arrival_time() {
        let router = super::router_with_broker(std::sync::Arc::new(Broker::new()));
        let alice = HttpIdentity::new("writer");
        let register = Request::post("/v1/accounts")
            .header("content-type", "application/json")
            .body(Body::from(alice.registration()))
            .unwrap();
        assert_eq!(call(&router, register).await.0, StatusCode::OK);
        let device = json!({"device_id": alice.device_id, "label": "Device"}).to_string();
        assert_eq!(
            call(&router, alice.request("POST", "/v1/devices", &device)).await.0,
            StatusCode::OK
        );
        let old = crate::clock::unix_seconds() - 1_000;
        let canonical = canonical_request(
            "GET",
            "/v1/roster",
            old,
            "old-nonce",
            b"",
            &alice.account_id,
            &alice.device_id,
        );
        let request = Request::get("/v1/roster")
            .header("x-tao-account-id", &alice.account_id)
            .header("x-tao-device-id", &alice.device_id)
            .header("x-tao-timestamp", old.to_string())
            .header("x-tao-nonce", "old-nonce")
            .header("x-tao-signature", alice.sign(&canonical))
            .header(super::RECEIVED_AT_HEADER, old.to_string())
            .body(Body::empty())
            .unwrap();
        let (status, body) = call(&router, request).await;
        assert_eq!(status, StatusCode::BAD_REQUEST);
        // docs/protocol.md "The device's clock": the broker says what time it is.
        assert_eq!(body["error"], "clock_skew");
        assert!(body["server_time"].as_i64().unwrap() >= crate::clock::unix_seconds() - 5, "{body}");
        assert_eq!(
            call(&router, alice.request("GET", "/v1/roster", "")).await.0,
            StatusCode::OK
        );
    }

    #[tokio::test]
    async fn delegation_routes_grant_send_list_and_revoke() {
        let router = super::router_with_broker(std::sync::Arc::new(Broker::new()));
        let alice = HttpIdentity::new("alice-mac");
        let bot = HttpIdentity::new("bot-device");
        for identity in [&alice, &bot] {
            let register = Request::post("/v1/accounts")
                .header("content-type", "application/json")
                .body(Body::from(identity.registration()))
                .unwrap();
            assert_eq!(call(&router, register).await.0, StatusCode::OK);
            let device = json!({ "device_id": identity.device_id, "label": "device" }).to_string();
            let (status, _) = call(&router, identity.request("POST", "/v1/devices", &device)).await;
            assert_eq!(status, StatusCode::OK);
        }
        let grant_path = format!("/v1/delegations/{}", bot.account_id);
        let grant = r#"{"scope":"self-sync"}"#;

        let (status, body) = call(&router, alice.request("PUT", &grant_path, grant)).await;
        assert_eq!(status, StatusCode::FORBIDDEN);
        assert_eq!(body, json!({ "error": "accepted subscription required" }));

        let request = json!({ "target_account_id": alice.account_id }).to_string();
        let (status, _) = call(
            &router,
            bot.request("POST", "/v1/subscriptions/request", &request),
        )
        .await;
        assert_eq!(status, StatusCode::OK);
        let accept = json!({ "requester_account_id": bot.account_id }).to_string();
        let (status, _) = call(
            &router,
            alice.request("POST", "/v1/subscriptions/accept", &accept),
        )
        .await;
        assert_eq!(status, StatusCode::OK);

        let (status, _) = call(
            &router,
            alice.request("PUT", &grant_path, r#"{"scope":"everything"}"#),
        )
        .await;
        assert_eq!(status, StatusCode::BAD_REQUEST);

        let (status, granted) = call(&router, alice.request("PUT", &grant_path, grant)).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(granted["delegate_account_id"], bot.account_id.as_str());
        assert_eq!(granted["scope"], "self-sync");
        assert!(granted["created_at"].is_i64());
        let (status, regranted) = call(&router, alice.request("PUT", &grant_path, grant)).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(regranted, granted);

        let (status, listed) = call(&router, alice.request("GET", "/v1/delegations", "")).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(listed, json!({ "delegations": [granted] }));

        let envelope = bot.delegated_envelope(&alice.account_id, &alice.account_id, "delegated-1");
        let (status, sent) = call(
            &router,
            bot.request("POST", "/v1/delegated-messages", &envelope),
        )
        .await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(sent["message_id"], "delegated-1");
        assert_eq!(sent["delivered_device_ids"], json!(["alice-mac"]));

        let (status, inbox) = call(&router, alice.request("GET", "/v1/inbox/alice-mac", "")).await;
        assert_eq!(status, StatusCode::OK);
        let delivered = &inbox["messages"][0]["envelope"];
        assert_eq!(delivered["message_id"], "delegated-1");
        assert_eq!(delivered["delegated_by"], bot.account_id.as_str());
        assert_eq!(delivered["server_sequence"], sent["server_sequence"]);

        let to_bot = bot.delegated_envelope(&alice.account_id, &bot.account_id, "to-the-bot");
        let (status, body) = call(
            &router,
            bot.request("POST", "/v1/delegated-messages", &to_bot),
        )
        .await;
        assert_eq!(status, StatusCode::BAD_REQUEST);
        assert_eq!(
            body,
            json!({ "error": "delegated envelope must be a self-sync of the granting account" })
        );

        let (status, body) = call(&router, alice.request("DELETE", &grant_path, "")).await;
        assert_eq!(status, StatusCode::NO_CONTENT);
        assert_eq!(body, Value::Null);
        let after_revoke =
            bot.delegated_envelope(&alice.account_id, &alice.account_id, "delegated-2");
        let (status, body) = call(
            &router,
            bot.request("POST", "/v1/delegated-messages", &after_revoke),
        )
        .await;
        assert_eq!(status, StatusCode::FORBIDDEN);
        assert_eq!(body, json!({ "error": "delegation required" }));
        let (_, listed) = call(&router, alice.request("GET", "/v1/delegations", "")).await;
        assert_eq!(listed, json!({ "delegations": [] }));
    }

    #[tokio::test]
    async fn both_profile_routes_set_accepts_calls_and_it_is_shown_only_when_true() {
        unsafe { std::env::set_var("TAO_BOT_MASTER_KEY", encode_b64(&[7u8; 32])) };
        let broker = std::sync::Arc::new(Broker::new());
        let token_bot = broker.create_bot(Some("Token".to_string())).expect("create bot");
        let router = super::router_with_broker(broker);
        let alice = HttpIdentity::new("alice-calls");
        let robot = HttpIdentity::new("robot-calls");
        register_named(&router, &alice, "Alice").await;
        register_named(&router, &robot, "Robot").await;
        let read = |account_id: &str| alice.request("GET", &format!("/v1/accounts/{account_id}"), "");

        let (status, account) = call(&router, read(&robot.account_id)).await;
        assert_eq!(status, StatusCode::OK);
        assert!(account.get("accepts_calls").is_none(), "{account}");

        // A signed bot: PUT /v1/accounts/me/profile.
        let takes = json!({ "kind": "bot", "accepts_calls": true }).to_string();
        let (status, updated) = call(&router, robot.request("PUT", "/v1/accounts/me/profile", &takes)).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(updated["accepts_calls"], true);
        assert_eq!(call(&router, read(&robot.account_id)).await.1["accepts_calls"], true);
        let plain = json!({ "display_name": "Robot" }).to_string();
        call(&router, robot.request("PUT", "/v1/accounts/me/profile", &plain)).await;
        assert_eq!(call(&router, read(&robot.account_id)).await.1["accepts_calls"], true);
        let refused = json!({ "accepts_calls": "yes" }).to_string();
        let (status, _) = call(&router, robot.request("PUT", "/v1/accounts/me/profile", &refused)).await;
        assert_eq!(status, StatusCode::BAD_REQUEST);

        // A server-trusted bot: PUT /v1/bot-api/profile.
        let profile = |body: Value| {
            Request::put("/v1/bot-api/profile")
                .header("authorization", format!("Bearer {}", token_bot.token))
                .header("content-type", "application/json")
                .body(Body::from(body.to_string()))
                .unwrap()
        };
        let (status, updated) =
            call(&router, profile(json!({ "display_name": "Token", "accepts_calls": true }))).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(updated["accepts_calls"], true);
        assert_eq!(call(&router, read(&token_bot.account_id)).await.1["accepts_calls"], true);
        let (_, withdrawn) =
            call(&router, profile(json!({ "display_name": "Token", "accepts_calls": false }))).await;
        assert!(withdrawn.get("accepts_calls").is_none(), "{withdrawn}");
        assert!(call(&router, read(&token_bot.account_id)).await.1.get("accepts_calls").is_none());
    }

    #[tokio::test]
    async fn mini_app_routes_publish_launch_state_and_deliver_events() {
        unsafe { std::env::set_var("TAO_BOT_MASTER_KEY", encode_b64(&[7u8; 32])) };
        let broker = std::sync::Arc::new(Broker::new());
        let bot = broker.create_bot(Some("Mini Apps".to_string())).expect("create bot");
        let other_bot = broker.create_bot(Some("Other".to_string())).expect("create other bot");
        let router = super::router_with_broker(broker);
        let alice = HttpIdentity::new("alice-mini-app");
        let register = Request::post("/v1/accounts")
            .header("content-type", "application/json")
            .body(Body::from(alice.registration()))
            .unwrap();
        assert_eq!(call(&router, register).await.0, StatusCode::OK);
        let device = json!({ "device_id": alice.device_id, "label": "device" }).to_string();
        assert_eq!(
            call(&router, alice.request("POST", "/v1/devices", &device)).await.0,
            StatusCode::OK
        );
        let subscription = json!({ "target_account_id": bot.account_id }).to_string();
        assert_eq!(
            call(
                &router,
                alice.request("POST", "/v1/subscriptions/request", &subscription),
            )
            .await
            .0,
            StatusCode::OK
        );

        let publish_body = json!({
            "recipient_account_id": alice.account_id,
            "title": "Tasks",
            "pinned": true,
            "html": "<!doctype html><html><body><h1>Tasks</h1></body></html>"
        })
        .to_string();
        let publish = Request::post("/v1/bot-api/mini-apps")
            .header("authorization", format!("Bearer {}", bot.token))
            .header("content-type", "application/json")
            .body(Body::from(publish_body))
            .unwrap();
        let (status, app) = call(&router, publish).await;
        assert_eq!(status, StatusCode::OK);
        let instance_id = app["instance_id"].as_str().expect("instance id");

        let icons: Value = serde_json::from_str(include_str!("../tests/fixtures/mini_app_icons.json")).unwrap();
        let patch = Request::patch(format!("/v1/bot-api/mini-apps/{instance_id}"))
            .header("authorization", format!("Bearer {}", bot.token))
            .header("content-type", "application/json")
            .body(Body::from(json!({"icon": icons["PNG"]}).to_string())).unwrap();
        let (status, summary) = call(&router, patch).await;
        assert_eq!(status, StatusCode::OK);
        assert!(summary["icon_sha256"].is_string());
        let icon_path = format!("/v1/mini-apps/{instance_id}/icon");
        let icon = router.clone().oneshot(alice.request("GET", &icon_path, "")).await.unwrap();
        assert_eq!(icon.status(), StatusCode::OK);
        assert_eq!(icon.headers()["content-type"], "image/png");
        assert_eq!(icon.headers()["cache-control"], "private, no-store");
        assert_eq!(axum::body::to_bytes(icon.into_body(), 65536).await.unwrap().as_ref(), crate::crypto::decode_b64(icons["PNG"]["data_b64"].as_str().unwrap()).unwrap());

        let outsider = HttpIdentity::new("outsider-icon");
        let register = Request::post("/v1/accounts").header("content-type", "application/json")
            .body(Body::from(outsider.registration())).unwrap();
        assert_eq!(call(&router, register).await.0, StatusCode::OK);
        let device = json!({"device_id": outsider.device_id, "label": "device"}).to_string();
        assert_eq!(call(&router, outsider.request("POST", "/v1/devices", &device)).await.0, StatusCode::OK);
        assert_eq!(call(&router, outsider.request("GET", &icon_path, "")).await.0, StatusCode::NOT_FOUND);

        let launch_path = format!("/v1/mini-apps/{instance_id}/launch");
        let (status, launch) = call(&router, alice.request("POST", &launch_path, "")).await;
        assert_eq!(status, StatusCode::OK);
        let page_request = Request::get(launch["url"].as_str().expect("ticket URL"))
            .body(Body::empty())
            .unwrap();
        let page = router.clone().oneshot(page_request).await.unwrap();
        assert_eq!(page.status(), StatusCode::OK);
        assert!(page.headers()["content-security-policy"].to_str().unwrap().contains("sandbox allow-scripts"));
        let page_body = axum::body::to_bytes(page.into_body(), usize::MAX).await.unwrap();
        assert!(String::from_utf8_lossy(&page_body).contains("Tasks"));
        let replay = Request::get(launch["url"].as_str().expect("ticket URL"))
            .body(Body::empty())
            .unwrap();
        assert_eq!(router.clone().oneshot(replay).await.unwrap().status(), StatusCode::FORBIDDEN);

        let state_path = format!("/v1/mini-apps/{instance_id}/state");
        let update = json!({ "expected_version": 0, "state": { "tasks": ["Milk"] } }).to_string();
        let (status, state) = call(&router, alice.request("PUT", &state_path, &update)).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(state["version"], 1);

        let event_path = format!("/v1/mini-apps/{instance_id}/events");
        let event = json!({ "event_id": "event-1", "event": { "type": "todo.added" } }).to_string();
        assert_eq!(call(&router, alice.request("POST", &event_path, &event)).await.0, StatusCode::OK);
        let poll = Request::get(format!("/v1/bot-api/mini-apps/{instance_id}/events"))
            .header("authorization", format!("Bearer {}", bot.token))
            .body(Body::empty())
            .unwrap();
        let (status, events) = call(&router, poll).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(events["events"][0]["event"]["type"], "todo.added");
        let (status, listed) = call(&router, alice.request("GET", "/v1/mini-apps", "")).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(listed["instances"][0]["instance_id"], instance_id);
        assert!(listed["instances"][0]["pinned_at"].is_number());

        let html_update = |payload: Value, token: &str| Request::patch(format!("/v1/bot-api/mini-apps/{instance_id}"))
            .header("authorization", format!("Bearer {token}"))
            .header("content-type", "application/json")
            .body(Body::from(payload.to_string())).unwrap();
        let new_html = "<!doctype html><html><body style='color:blue'>Новая панель</body></html>";
        assert_eq!(call(&router, html_update(json!({"html":new_html}), &other_bot.token)).await.0, StatusCode::NOT_FOUND);
        for invalid in [Value::Null, json!(3), json!(false), json!(""), json!("<div>fragment</div>"),
            json!(format!("<html>{}", "x".repeat(262144))),
            json!(format!("<html>{}", "я".repeat(131072))),
        ] {
            assert_eq!(call(&router, html_update(json!({"title":"Rollback", "icon":null, "html":invalid}), &bot.token)).await.0, StatusCode::BAD_REQUEST);
            assert_eq!(call(&router, alice.request("GET", "/v1/mini-apps", "")).await.1, listed);
        }
        let boundary = format!("<HTML>{}</HTML>", "x".repeat(262144 - "<HTML></HTML>".len()));
        assert_eq!(call(&router, html_update(json!({"html":boundary}), &bot.token)).await.0, StatusCode::OK);
        let (status, unchanged) = call(&router, html_update(json!({"html":new_html}), &bot.token)).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(unchanged, summary); // Same instance id, pin, title, icon, and creation time.
        assert_eq!(call(&router, html_update(json!({}), &bot.token)).await.1, summary);
        let (status, fresh_launch) = call(&router, alice.request("POST", &launch_path, "")).await;
        assert_eq!(status, StatusCode::OK);
        assert_ne!(fresh_launch["url"], launch["url"]);
        let page = router.clone().oneshot(Request::get(fresh_launch["url"].as_str().unwrap()).body(Body::empty()).unwrap()).await.unwrap();
        assert_eq!(page.status(), StatusCode::OK);
        assert_eq!(page.headers()["cache-control"], "no-store");
        assert_eq!(axum::body::to_bytes(page.into_body(), 262144).await.unwrap().as_ref(), new_html.as_bytes());
        assert_eq!(call(&router, alice.request("GET", &state_path, "")).await.1, state);
        let poll = Request::get(format!("/v1/bot-api/mini-apps/{instance_id}/events"))
            .header("authorization", format!("Bearer {}", bot.token)).body(Body::empty()).unwrap();
        assert_eq!(call(&router, poll).await.1, events);

        let order_body = json!({"instance_ids":[instance_id]}).to_string();
        let (status, ordered) = call(&router, alice.request("PUT", "/v1/mini-apps/order", &order_body)).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(ordered["instances"][0]["position"], 0);
        assert_eq!(call(&router, outsider.request("PUT", "/v1/mini-apps/order", &order_body)).await.0, StatusCode::NOT_FOUND);
        let duplicate = json!({"instance_ids":[instance_id, instance_id]}).to_string();
        assert_eq!(call(&router, alice.request("PUT", "/v1/mini-apps/order", &duplicate)).await.0, StatusCode::BAD_REQUEST);
        assert_eq!(call(&router, Request::put("/v1/mini-apps/order").body(Body::from(order_body)).unwrap()).await.0, StatusCode::UNAUTHORIZED);
        let remove_path = format!("/v1/mini-apps/{instance_id}");
        assert_eq!(call(&router, outsider.request("DELETE", &remove_path, "")).await.0, StatusCode::NOT_FOUND);

        let pin_path = format!("/v1/mini-apps/{instance_id}/pin");
        let (status, unpinned) = call(&router, alice.request("PUT", &pin_path, r#"{"pinned":false}"#)).await;
        assert_eq!(status, StatusCode::OK);
        assert!(unpinned["pinned_at"].is_null());
        assert_eq!(unpinned["icon_sha256"], summary["icon_sha256"]);
        let revoke = json!({"other_account_id": bot.account_id}).to_string();
        assert_eq!(call(&router, alice.request("POST", "/v1/subscriptions/revoke", &revoke)).await.0, StatusCode::OK);
        assert_eq!(call(&router, alice.request("GET", &icon_path, "")).await.0, StatusCode::NOT_FOUND);
        let delete = alice.request("DELETE", &remove_path, "");
        let (status, deleted) = call(&router, delete).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(deleted["deleted_instance_id"], instance_id);
        assert_eq!(call(&router, alice.request("GET", "/v1/mini-apps", "")).await.1, json!({"instances": []}));
        assert_eq!(call(&router, alice.request("DELETE", &remove_path, "")).await.0, StatusCode::NOT_FOUND);
        for (method, suffix, body) in [("GET", "/state", ""), ("PUT", "/state", r#"{"expected_version":1,"state":{}}"#),
            ("GET", "/events", ""), ("POST", "/events/ack", r#"{"event_ids":["event-1"]}"#), ("PATCH", "", "{}"), ("DELETE", "", "")] {
            let request = Request::builder().method(method).uri(format!("/v1/bot-api/mini-apps/{instance_id}{suffix}"))
                .header("authorization", format!("Bearer {}", bot.token)).header("content-type", "application/json")
                .body(Body::from(body)).unwrap();
            assert_eq!(call(&router, request).await.0, StatusCode::NOT_FOUND, "{method} {suffix}");
        }
        assert_eq!(call(&router, alice.request("PUT", &pin_path, r#"{"pinned":true}"#)).await.0, StatusCode::NOT_FOUND);
        assert_eq!(call(&router, alice.request("POST", &launch_path, "")).await.0, StatusCode::FORBIDDEN);
    }

    #[tokio::test]
    async fn mini_app_event_stream_reads_waits_and_acks_across_instances() {
        unsafe { std::env::set_var("TAO_BOT_MASTER_KEY", encode_b64(&[7u8; 32])) };
        let broker = std::sync::Arc::new(Broker::new());
        let bot = broker.create_bot(Some("Apps".to_string())).expect("create bot");
        let other = broker.create_bot(Some("Other".to_string())).expect("create other bot");
        let router = super::router_with_broker(broker);
        assert!(server_info_capabilities(&router).await.contains(&json!("mini-apps-events")));
        let alice = HttpIdentity::new("alice-stream");
        let bob = HttpIdentity::new("bob-stream");
        for person in [&alice, &bob] {
            let register = Request::post("/v1/accounts").header("content-type", "application/json")
                .body(Body::from(person.registration())).unwrap();
            assert_eq!(call(&router, register).await.0, StatusCode::OK);
            let device = json!({"device_id": person.device_id, "label": "device"}).to_string();
            assert_eq!(call(&router, person.request("POST", "/v1/devices", &device)).await.0, StatusCode::OK);
            for owner in [&bot, &other] {
                let subscription = json!({"target_account_id": owner.account_id}).to_string();
                assert_eq!(call(&router, person.request("POST", "/v1/subscriptions/request", &subscription)).await.0, StatusCode::OK);
            }
        }
        let bot_request = |method: &str, path: &str, token: &str, body: String| Request::builder().method(method).uri(path)
            .header("authorization", format!("Bearer {token}")).header("content-type", "application/json")
            .body(Body::from(body)).unwrap();
        let publish = async |token: &str, person: &HttpIdentity| {
            let body = json!({"recipient_account_id": person.account_id, "title": "App", "html": "<html>App</html>"}).to_string();
            let (status, app) = call(&router, bot_request("POST", "/v1/bot-api/mini-apps", token, body)).await;
            assert_eq!(status, StatusCode::OK);
            app["instance_id"].as_str().unwrap().to_string()
        };
        let post = async |person: &HttpIdentity, instance_id: &str, event_id: &str| {
            let body = json!({"event_id": event_id, "event": {"type": event_id}}).to_string();
            let (status, event) = call(&router, person.request("POST", &format!("/v1/mini-apps/{instance_id}/events"), &body)).await;
            assert_eq!(status, StatusCode::OK);
            event
        };
        let read = async |token: &str, query: &str| call(&router, bot_request("GET", &format!("/v1/bot-api/mini-apps/events{query}"), token, String::new())).await;
        let ids = |events: &Value| events["events"].as_array().unwrap().iter()
            .map(|event| (event["instance_id"].as_str().unwrap().to_string(), event["event_id"].as_str().unwrap().to_string()))
            .collect::<Vec<_>>();
        let pair = |instance_id: &str, event_id: &str| (instance_id.to_string(), event_id.to_string());

        let alice_app = publish(&bot.token, &alice).await;
        let bob_app = publish(&bot.token, &bob).await;
        let foreign_app = publish(&other.token, &alice).await;
        assert_eq!(read(&bot.token, "").await, (StatusCode::OK, json!({"events": []})));
        let first = post(&alice, &alice_app, "a1").await;
        post(&bob, &bob_app, "b1").await;
        post(&alice, &foreign_app, "o1").await;
        post(&alice, &alice_app, "a2").await;

        // Every instance of the bot in one read, oldest first; never another bot's.
        let (status, events) = read(&bot.token, "").await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(ids(&events), vec![pair(&alice_app, "a1"), pair(&bob_app, "b1"), pair(&alice_app, "a2")]);
        assert_eq!(events["events"][0], first);
        assert_eq!(events["events"][1]["sender_account_id"], bob.account_id);
        let (_, per_instance) = call(&router, bot_request("GET", &format!("/v1/bot-api/mini-apps/{alice_app}/events"), &bot.token, String::new())).await;
        assert_eq!(per_instance, json!({"events": [events["events"][0], events["events"][2]]}));
        assert_eq!(ids(&read(&other.token, "").await.1), vec![pair(&foreign_app, "o1")]);
        assert_eq!(ids(&read(&bot.token, "?limit=2").await.1), vec![pair(&alice_app, "a1"), pair(&bob_app, "b1")]);
        let unauthenticated = Request::get("/v1/bot-api/mini-apps/events").body(Body::empty()).unwrap();
        assert_eq!(call(&router, unauthenticated).await.0, StatusCode::UNAUTHORIZED);
        assert_eq!(read("invalid", "").await.0, StatusCode::UNAUTHORIZED);

        // Bounds.
        for query in ["?limit=1", "?limit=100", "?wait=0", "?wait=30", "?wait=0.5", "?limit=2&wait=1"] {
            assert_eq!(read(&bot.token, query).await.0, StatusCode::OK, "{query}");
        }
        assert_eq!(ids(&read(&bot.token, "?limit=1").await.1).len(), 1);
        for value in ["0", "101", "-1", "1.5", "abc", "", "%205", "1e1"] {
            let (status, body) = read(&bot.token, &format!("?limit={value}")).await;
            assert_eq!(status, StatusCode::BAD_REQUEST, "{value}");
            assert_eq!(body, json!({"error": "limit must be an integer from 1 to 100"}));
        }
        for value in ["31", "30.5", "-1", "abc", "", "1e1", "nan", "inf", ".5"] {
            let (status, body) = read(&bot.token, &format!("?wait={value}")).await;
            assert_eq!(status, StatusCode::BAD_REQUEST, "{value}");
            assert_eq!(body, json!({"error": "wait must be a number of seconds from 0 to 30"}));
        }

        // Acknowledgements by pair remove exactly those events.
        let ack = async |token: &str, pairs: &[(&str, &str)]| {
            let acks: Vec<Value> = pairs.iter().map(|(instance_id, event_id)| json!({"instance_id": instance_id, "event_id": event_id})).collect();
            call(&router, bot_request("POST", "/v1/bot-api/mini-apps/events/ack", token, json!({"acks": acks}).to_string())).await
        };
        let (status, acked) = ack(&bot.token, &[(&alice_app, "a1"), (&bob_app, "b1"), (&foreign_app, "o1"),
            (&alice_app, "missing"), (&bob_app, "a2"), ("missing", "a1"), (&alice_app, "a1")]).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(acked, json!({"acked": [{"instance_id": alice_app, "event_id": "a1"}, {"instance_id": bob_app, "event_id": "b1"}]}));
        assert_eq!(ids(&read(&bot.token, "").await.1), vec![pair(&alice_app, "a2")]);
        assert_eq!(ids(&read(&other.token, "").await.1), vec![pair(&foreign_app, "o1")]);
        assert_eq!(ack(&bot.token, &[(&alice_app, "a1")]).await.1, json!({"acked": []}));
        assert_eq!(ack(&bot.token, &[]).await.1, json!({"acked": []}));
        let (status, body) = ack(&bot.token, &[(alice_app.as_str(), "a2"); 101]).await;
        assert_eq!(status, StatusCode::BAD_REQUEST);
        assert_eq!(body, json!({"error": "at most 100 mini-app events may be acknowledged"}));
        assert_eq!(ack(&bot.token, &[(alice_app.as_str(), "a2"); 100]).await.1, json!({"acked": [{"instance_id": alice_app, "event_id": "a2"}]}));
        let missing_instance = json!({"acks": [{"event_id": "a2"}]}).to_string();
        assert_eq!(call(&router, bot_request("POST", "/v1/bot-api/mini-apps/events/ack", &bot.token, missing_instance)).await.0, StatusCode::BAD_REQUEST);
        assert_eq!(ack("invalid", &[]).await.0, StatusCode::UNAUTHORIZED);

        // An empty wait answers `{"events": []}` once it runs out; another bot's event neither wakes
        // nor reaches it.
        let started = Instant::now();
        assert_eq!(read(&bot.token, "?wait=0.3").await, (StatusCode::OK, json!({"events": []})));
        assert!(started.elapsed() >= Duration::from_millis(300));
        let waiting = tokio::spawn(router.clone().oneshot(bot_request("GET", "/v1/bot-api/mini-apps/events?wait=1", &bot.token, String::new())));
        tokio::time::sleep(Duration::from_millis(200)).await;
        post(&alice, &foreign_app, "foreign").await;
        let started = Instant::now();
        let response = waiting.await.unwrap().unwrap();
        assert!(started.elapsed() >= Duration::from_millis(500));
        let body = axum::body::to_bytes(response.into_body(), usize::MAX).await.unwrap();
        assert_eq!(serde_json::from_slice::<Value>(&body).unwrap(), json!({"events": []}));

        // A waiting read returns as soon as an event for one of the bot's instances arrives.
        let waiting = tokio::spawn(router.clone().oneshot(bot_request("GET", "/v1/bot-api/mini-apps/events?wait=20", &bot.token, String::new())));
        tokio::time::sleep(Duration::from_millis(300)).await;
        assert!(!waiting.is_finished());
        let started = Instant::now();
        let event = post(&alice, &alice_app, "arrived").await;
        let response = tokio::time::timeout(Duration::from_secs(10), waiting).await.unwrap().unwrap().unwrap();
        assert!(started.elapsed() < Duration::from_secs(2));
        assert_eq!(response.status(), StatusCode::OK);
        let body = axum::body::to_bytes(response.into_body(), usize::MAX).await.unwrap();
        assert_eq!(serde_json::from_slice::<Value>(&body).unwrap(), json!({"events": [event]}));
    }

    #[tokio::test]
    async fn message_sends_take_bigger_bodies_than_other_routes_but_not_any_size() {
        // The bodies come with credentials: without one only 64 KiB is read (docs/protocol.md
        // "Limits").
        unsafe { std::env::set_var("TAO_BOT_MASTER_KEY", encode_b64(&[7u8; 32])) };
        let broker = std::sync::Arc::new(Broker::new());
        let bot = broker.create_bot(Some("Echo".to_string())).unwrap();
        let router = super::router_with_broker(broker);
        let alice = HttpIdentity::new("alice-phone");
        register(&router, &alice).await;
        let request = |path: &str, size: usize| {
            let body = " ".repeat(size);
            if path.starts_with("/v1/bot-api/") {
                Request::post(path)
                    .header("authorization", format!("Bearer {}", bot.token))
                    .header("content-type", "application/json")
                    .body(Body::from(body))
                    .unwrap()
            } else if path == "/v1/accounts" {
                Request::post(path)
                    .header("content-type", "application/json")
                    .body(Body::from(body))
                    .unwrap()
            } else {
                alice.request("POST", path, &body)
            }
        };
        for (path, limit) in [
            ("/v1/messages", super::MESSAGE_BODY_LIMIT),
            ("/v1/saved-messages", super::MESSAGE_BODY_LIMIT),
            ("/v1/delegated-messages", super::MESSAGE_BODY_LIMIT),
            ("/v1/bot-api/messages", super::MESSAGE_BODY_LIMIT),
            ("/v1/accounts", super::DEFAULT_BODY_LIMIT),
        ] {
            // One byte over the default is fine on the envelope routes and refused elsewhere.
            let status = router
                .clone()
                .oneshot(request(path, super::DEFAULT_BODY_LIMIT + 1))
                .await
                .unwrap()
                .status();
            assert_eq!(
                status == StatusCode::PAYLOAD_TOO_LARGE,
                limit == super::DEFAULT_BODY_LIMIT,
                "{path} answered {status} to a body just over the default"
            );
            // One byte over the route's own limit is refused everywhere.
            let status = router
                .clone()
                .oneshot(request(path, limit + 1))
                .await
                .unwrap()
                .status();
            assert_eq!(
                status,
                StatusCode::PAYLOAD_TOO_LARGE,
                "{path} answered {status} to a body over its limit"
            );
        }
    }

    #[tokio::test]
    async fn video_avatar_routes_store_serve_with_an_etag_and_remove() {
        let router = super::router();
        assert!(
            server_info_capabilities(&router)
                .await
                .contains(&json!("avatar-video"))
        );
        let bob = HttpIdentity::new("bob-phone");
        register(&router, &bob).await;
        let mut video = b"\x00\x00\x00\x18ftypisom\x00\x00\x02\x00isomiso2".to_vec();
        video.resize(4 * 1024 * 1024, 7);
        let digest = crate::crypto::sha256_hex(&video);
        let upload = json!({"mime_type": "video/mp4", "data": encode_b64(&video)}).to_string();
        // Unsigned: a small body is refused for its missing signature, a big one is not even read
        // past the first 64 KiB (docs/protocol.md "Limits").
        let unsigned = |body: String| {
            Request::put("/v1/accounts/me/avatar-video")
                .header("content-type", "application/json")
                .body(Body::from(body))
                .unwrap()
        };
        assert_eq!(call(&router, unsigned("{}".to_string())).await.0, StatusCode::UNAUTHORIZED);
        assert_eq!(
            call(&router, unsigned(upload.clone())).await.0,
            StatusCode::PAYLOAD_TOO_LARGE
        );
        // The largest video fits the body limit once base64-encoded in JSON.
        let (status, account) = call(
            &router,
            bob.request("PUT", "/v1/accounts/me/avatar-video", &upload),
        )
        .await;
        assert_eq!(status, StatusCode::OK, "{account}");
        assert_eq!(
            account["avatar_video"],
            json!({"mime_type": "video/mp4", "sha256": digest, "size_bytes": video.len()})
        );
        let (_, public) = call(
            &router,
            bob.request("GET", &format!("/v1/accounts/{}", bob.account_id), ""),
        )
        .await;
        assert_eq!(public["avatar_video"], account["avatar_video"]);
        // The route keeps the body limit: it is not one of the unlimited message sends.
        let oversized = Request::put("/v1/accounts/me/avatar-video")
            .header("content-type", "application/json")
            .body(Body::from(vec![b' '; 6 * 1024 * 1024 + 1]))
            .unwrap();
        assert_eq!(
            router.clone().oneshot(oversized).await.unwrap().status(),
            StatusCode::PAYLOAD_TOO_LARGE
        );

        let path = format!("/v1/accounts/{}/avatar-video", bob.account_id);
        let response = router
            .clone()
            .oneshot(Request::get(&path).body(Body::empty()).unwrap())
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::OK);
        let etag = format!("\"{digest}\"");
        for (name, value) in [
            ("content-type", "video/mp4"),
            ("etag", etag.as_str()),
            ("cache-control", "public, max-age=300"),
            ("x-content-type-options", "nosniff"),
            ("content-security-policy", "sandbox; default-src 'none'"),
        ] {
            assert_eq!(response.headers()[name], value, "{name}");
        }
        let served = axum::body::to_bytes(response.into_body(), usize::MAX)
            .await
            .unwrap();
        assert_eq!(served.as_ref(), video.as_slice());
        for tag in [
            etag.clone(),
            format!("W/{etag}"),
            format!("\"other\", {etag}"),
            "*".into(),
        ] {
            let response = router
                .clone()
                .oneshot(
                    Request::get(&path)
                        .header("if-none-match", &tag)
                        .body(Body::empty())
                        .unwrap(),
                )
                .await
                .unwrap();
            assert_eq!(response.status(), StatusCode::NOT_MODIFIED, "{tag}");
            assert_eq!(response.headers()["etag"], etag.as_str());
            assert!(
                axum::body::to_bytes(response.into_body(), 16)
                    .await
                    .unwrap()
                    .is_empty()
            );
        }
        let stale = Request::get(&path)
            .header("if-none-match", "\"stale\"")
            .body(Body::empty());
        assert_eq!(
            router
                .clone()
                .oneshot(stale.unwrap())
                .await
                .unwrap()
                .status(),
            StatusCode::OK
        );

        let bad = json!({"mime_type": "video/mp4", "data": encode_b64(b"no ftyp box here")});
        let (status, error) = call(
            &router,
            bob.request("PUT", "/v1/accounts/me/avatar-video", &bad.to_string()),
        )
        .await;
        assert_eq!(
            (status, error),
            (
                StatusCode::BAD_REQUEST,
                json!({"error": "avatar video must be an MP4 file starting with an ftyp box"})
            )
        );
        for _ in 0..2 {
            let (status, account) = call(
                &router,
                bob.request("DELETE", "/v1/accounts/me/avatar-video", ""),
            )
            .await;
            assert_eq!(status, StatusCode::OK);
            assert!(account.get("avatar_video").is_none());
        }
        let request = Request::get(&path).body(Body::empty()).unwrap();
        assert_eq!(call(&router, request).await.0, StatusCode::NOT_FOUND);
    }

    async fn register(router: &Router, identity: &HttpIdentity) {
        let register = Request::post("/v1/accounts")
            .header("content-type", "application/json")
            .body(Body::from(identity.registration()))
            .unwrap();
        assert_eq!(call(router, register).await.0, StatusCode::OK);
        add_device(router, identity).await;
    }

    async fn add_device(router: &Router, identity: &HttpIdentity) {
        let device = json!({ "device_id": identity.device_id, "label": "device" }).to_string();
        let (status, _) = call(router, identity.request("POST", "/v1/devices", &device)).await;
        assert_eq!(status, StatusCode::OK);
    }

    async fn accept_each_other(router: &Router, a: &HttpIdentity, b: &HttpIdentity) {
        let request = json!({ "target_account_id": b.account_id }).to_string();
        let (status, _) = call(
            router,
            a.request("POST", "/v1/subscriptions/request", &request),
        )
        .await;
        assert_eq!(status, StatusCode::OK);
        let accept = json!({ "requester_account_id": a.account_id }).to_string();
        let (status, _) = call(
            router,
            b.request("POST", "/v1/subscriptions/accept", &accept),
        )
        .await;
        assert_eq!(status, StatusCode::OK);
    }

    async fn send(router: &Router, sender: &HttpIdentity, envelope: String) -> Value {
        let (status, body) = call(router, sender.request("POST", "/v1/messages", &envelope)).await;
        assert_eq!(status, StatusCode::OK, "{body}");
        body
    }

    #[tokio::test]
    async fn fcm_pushes_pass_the_same_gate_as_apns() {
        // Suppressed and self-sync envelopes never push, and the per device+sender rate limit
        // holds — with FCM alone configured.
        let (google, fcm, mut sent) = crate::fcm::fake::start(3599).await;
        let router = super::router_with_services(
            std::sync::Arc::new(Broker::new()),
            None,
            Some(std::sync::Arc::new(fcm)),
            None,
            None,
            None,
        );
        let (_, info) = call(
            &router,
            Request::get("/v1/server-info").body(Body::empty()).unwrap(),
        )
        .await;
        assert!(
            info["capabilities"]
                .as_array()
                .unwrap()
                .contains(&json!("fcm-push"))
        );
        let (_, info) = call(
            &super::router(),
            Request::get("/v1/server-info").body(Body::empty()).unwrap(),
        )
        .await;
        assert!(
            !info["capabilities"]
                .as_array()
                .unwrap()
                .contains(&json!("fcm-push"))
        );

        let alice = HttpIdentity::new("alice-mac");
        let alice_phone = alice.on_device("alice-phone");
        let bob = HttpIdentity::new("bob-phone");
        let carol = HttpIdentity::new("carol-phone");
        for identity in [&alice, &bob, &carol] {
            register(&router, identity).await;
        }
        add_device(&router, &alice_phone).await;
        accept_each_other(&router, &alice, &bob).await;
        accept_each_other(&router, &carol, &bob).await;
        // Carol is a bot with a sound of her own: her pushes name it (docs/protocol.md "Notification sounds").
        let profile = json!({ "kind": "bot", "notification_sound": "swing" }).to_string();
        let (status, body) =
            call(&router, carol.request("PUT", "/v1/accounts/me/profile", &profile)).await;
        assert_eq!(status, StatusCode::OK, "{body}");
        for identity in [&alice_phone, &bob] {
            let path = format!("/v1/devices/{}/push-token", identity.device_id);
            let token =
                json!({ "platform": "fcm", "token": format!("token-{}", identity.device_id) });
            let (status, body) =
                call(&router, identity.request("POST", &path, &token.to_string())).await;
            assert_eq!(status, StatusCode::OK, "{body}");
            assert_eq!(body["environment"], "production");
        }

        let suppressed = alice.message(
            &bob.account_id,
            "suppressed",
            Some(PushBehavior::Suppress),
            None,
        );
        send(&router, &alice, suppressed).await;
        let self_sync = send(
            &router,
            &alice,
            alice.message(&alice.account_id, "self-sync", None, None),
        )
        .await;
        // The phone does get the copy (and holds an FCM token); it just is not woken for it.
        assert_eq!(self_sync["delivered_device_ids"], json!(["alice-phone"]));
        let first = alice.message(&bob.account_id, "first", None, Some("hello"));
        send(&router, &alice, first).await;
        let too_soon = alice.message(&bob.account_id, "too-soon", None, None);
        send(&router, &alice, too_soon).await;
        let from_carol = carol.message(&bob.account_id, "from-carol", None, None);
        send(&router, &carol, from_carol).await;

        let mut pushed = Vec::new();
        for _ in 0..2 {
            let body = tokio::time::timeout(Duration::from_secs(10), sent.recv())
                .await
                .expect("a push within 10 s")
                .expect("push");
            pushed.push(body["message"].clone());
        }
        pushed.sort_by_key(|message| message["data"]["message_id"].as_str().unwrap().to_string());
        assert_eq!(
            pushed,
            vec![
                json!({
                    "token": "token-bob-phone",
                    // An older sender's preview is discarded: no text in the push.
                    "data": {
                        "kind": "message",
                        "notification_sound": "family",
                        "sender_account_id": alice.account_id,
                        "message_id": "first"
                    },
                    "android": {
                        "priority": "HIGH",
                        "ttl": "14400s",
                        "collapse_key": format!("taos-{}", alice.account_id)
                    }
                }),
                json!({
                    "token": "token-bob-phone",
                    "data": {
                        "kind": "message",
                        "notification_sound": "swing",
                        "sender_account_id": carol.account_id,
                        "message_id": "from-carol"
                    },
                    "android": {
                        "priority": "HIGH",
                        "ttl": "14400s",
                        "collapse_key": format!("taos-{}", carol.account_id)
                    }
                }),
            ]
        );
        assert!(
            tokio::time::timeout(Duration::from_millis(300), sent.recv())
                .await
                .is_err(),
            "nothing else is pushed"
        );
        assert_eq!(google.token_requests.lock().unwrap().len(), 1);
    }

    #[tokio::test]
    async fn a_token_fcm_disowns_is_dropped_and_others_are_kept() {
        let (google, fcm, _) = crate::fcm::fake::start(3599).await;
        let fcm = std::sync::Arc::new(fcm);
        let broker = std::sync::Arc::new(Broker::new());
        let router =
            super::router_with_services(broker.clone(), None, Some(fcm.clone()), None, None, None);
        let bob = HttpIdentity::new("bob-phone");
        register(&router, &bob).await;
        let token = json!({ "platform": "fcm", "token": "token-bob-phone" }).to_string();
        let (status, _) = call(
            &router,
            bob.request("POST", "/v1/devices/bob-phone/push-token", &token),
        )
        .await;
        assert_eq!(status, StatusCode::OK);
        let envelope: MessageEnvelope =
            serde_json::from_str(&bob.message("alice", "m", None, None)).unwrap();
        let push = |push_token| {
            super::send_push(
                broker.clone(),
                None,
                Some(fcm.clone()),
                push_token,
                envelope.clone(),
                crate::apns::PushNotificationContext::default(),
                false,
            )
        };

        let stored = || broker.push_token_for_device(&bob.account_id, "bob-phone");

        // A failure that says nothing about the token is only logged.
        *google.send_answer.lock().unwrap() = (503, json!({"error": {"status": "UNAVAILABLE"}}));
        push(stored().unwrap()).await;
        assert!(stored().is_some());

        *google.send_answer.lock().unwrap() = (404, crate::fcm::fake::unregistered_error());
        push(stored().unwrap()).await;
        assert!(stored().is_none());
        assert_eq!(google.sends.lock().unwrap().len(), 2);
    }

    #[test]
    fn live_ticket_is_single_use_and_device_scoped() {
        let store = LiveTicketStore::default();
        let (ticket, expires_at) = store.issue("account-a", "device-a", "key-a");
        assert!(expires_at > 0);

        // A ticket bound to one device cannot open another device's stream, and the failed attempt
        // does not invalidate the ticket.
        assert!(store.consume(&ticket, "device-b").is_none());
        assert_eq!(
            store.consume(&ticket, "device-a"),
            Some(("account-a".to_string(), "key-a".to_string()))
        );
        // Single-use: a second consume of the same ticket fails.
        assert!(store.consume(&ticket, "device-a").is_none());
        // Unknown tickets are rejected.
        assert!(store.consume("not-a-ticket", "device-a").is_none());
    }

    #[test]
    fn presence_tracks_online_devices_and_session_counts() {
        let presence = PresenceTracker::default();

        assert!(!presence.response("bot").online);

        presence.connect("bot", "device-a");
        presence.connect("bot", "device-a");
        presence.connect("bot", "device-b");
        presence.connect("other", "device-c");

        let response = presence.response("bot");
        assert!(response.online);
        assert_eq!(
            response.online_device_ids,
            vec!["device-a".to_string(), "device-b".to_string()]
        );

        presence.disconnect("bot", "device-a");
        assert_eq!(
            presence.response("bot").online_device_ids,
            vec!["device-a".to_string(), "device-b".to_string()]
        );

        presence.disconnect("bot", "device-a");
        assert_eq!(
            presence.response("bot").online_device_ids,
            vec!["device-b".to_string()]
        );

        presence.disconnect("bot", "device-b");
        assert!(!presence.response("bot").online);
        assert!(presence.response("other").online);
    }

    #[test]
    fn push_notification_limiter_scopes_sender_and_device() {
        let limiter = PushNotificationLimiter::new(Duration::from_secs(3));
        let now = Instant::now();
        let later = now + Duration::from_secs(1);

        assert_eq!(
            limiter.offer("alice", "alice-phone", "bob", "m1", now),
            PushAdmission::Send("m1")
        );
        assert!(matches!(
            limiter.offer("alice", "alice-phone", "bob", "m2", later),
            PushAdmission::Hold { .. }
        ));
        assert_eq!(
            limiter.offer("alice", "alice-phone", "carol", "c1", later),
            PushAdmission::Send("c1")
        );
        assert_eq!(
            limiter.offer("alice", "alice-mac", "bob", "m2", later),
            PushAdmission::Send("m2")
        );
    }

    #[test]
    fn push_notification_limiter_holds_the_newest_message_until_the_window_ends() {
        let limiter = PushNotificationLimiter::new(Duration::from_secs(3));
        let start = Instant::now();
        let at = |millis: u64| start + Duration::from_millis(millis);

        assert_eq!(
            limiter.offer("alice", "phone", "bob", "m1", at(0)),
            PushAdmission::Send("m1")
        );
        // The first message held in a window schedules its release; a newer one only replaces it.
        assert_eq!(
            limiter.offer("alice", "phone", "bob", "m2", at(1_000)),
            PushAdmission::Hold {
                release_after: Some(Duration::from_millis(2_000))
            }
        );
        assert_eq!(
            limiter.offer("alice", "phone", "bob", "m3", at(2_500)),
            PushAdmission::Hold {
                release_after: None
            }
        );
        assert_eq!(
            limiter.release("alice", "phone", "bob", at(3_000)),
            Some("m3")
        );
        assert_eq!(limiter.release("alice", "phone", "bob", at(3_000)), None);
        // The release opened the next window.
        assert_eq!(
            limiter.offer("alice", "phone", "bob", "m4", at(4_000)),
            PushAdmission::Hold {
                release_after: Some(Duration::from_millis(2_000))
            }
        );
        // A message after a window whose release has not run yet goes at once; the stale one never.
        assert_eq!(
            limiter.offer("alice", "phone", "bob", "m5", at(6_500)),
            PushAdmission::Send("m5")
        );
        assert_eq!(limiter.release("alice", "phone", "bob", at(6_600)), None);
    }

    #[test]
    fn push_notification_limiter_without_an_interval_sends_everything() {
        let limiter = PushNotificationLimiter::new(Duration::ZERO);
        let now = Instant::now();

        assert_eq!(
            limiter.offer("alice", "phone", "bob", "m1", now),
            PushAdmission::Send("m1")
        );
        assert_eq!(
            limiter.offer("alice", "phone", "bob", "m2", now),
            PushAdmission::Send("m2")
        );
    }

    #[test]
    fn live_delivery_hub_targets_only_the_selected_device() {
        let hub = LiveDeliveryHub::default();
        let mut selected = hub.subscribe("alice", "phone");
        let mut unrelated = hub.subscribe("alice", "mac");
        let envelope = MessageEnvelope {
            version: Some(crate::protocol::ENVELOPE_VERSION.to_string()),
            message_id: "message-1".to_string(),
            sender_account_id: "bob".to_string(),
            sender_device_id: "bot".to_string(),
            recipient_account_id: "alice".to_string(),
            sent_at: 1_000,
            nonce: "nonce".to_string(),
            ciphertext: "ciphertext".to_string(),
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
        };

        hub.send("alice", "phone", envelope.clone());

        assert_eq!(
            selected.try_recv().expect("selected delivery"),
            super::LiveItem::Envelope(envelope)
        );
        assert!(unrelated.try_recv().is_err());
    }

    #[test]
    fn query_bounds_are_written_in_g_style() {
        for (value, written) in [
            (0.0, "0"),
            (1.0, "1"),
            (25.0, "25"),
            (100.0, "100"),
            (2_f64.powi(62), "4.61169e+18"),
            (0.5, "0.5"),
            (999_999.5, "1e+06"),
            (123_456.0, "123456"),
            (1_234_567.0, "1.23457e+06"),
            (0.0001, "0.0001"),
            (0.00001, "1e-05"),
            (12.5, "12.5"),
        ] {
            assert_eq!(super::format_g(value), written);
        }
    }

    #[test]
    fn admin_message_fields_are_not_interpolated_as_html() {
        assert!(!ADMIN_APP_HTML.contains("row.children[3].innerHTML"));
        assert!(ADMIN_APP_HTML.contains("ciphertext.textContent"));
    }

    // ---- Server Admin (docs/protocol.md "Server Admin"; tests/test_server_admin.py) ----

    /// Every test that sets the operator token sets this same value, so they never race.
    const SERVER_ADMIN_TOKEN: &str = "operator-token-0123456789abcdefghij";
    const SERVER_ADMIN_HTML: &str = include_str!("../web/server-admin.html");
    const SERVER_ADMIN_ICON: &[u8] = include_bytes!("../web/server-admin-icon.png");
    const MEMBERS: &str = "/v1/server-admin/we/members";

    fn server_admin_db(name: &str) -> std::path::PathBuf {
        std::env::temp_dir().join(format!(
            "tao-server-admin-{name}-{}.sqlite3",
            crate::clock::unix_nanos()
        ))
    }

    async fn register_named(router: &Router, identity: &HttpIdentity, name: &str) {
        register(router, identity).await;
        let profile = json!({ "display_name": name }).to_string();
        let (status, body) = call(
            router,
            identity.request("PUT", "/v1/accounts/me/profile", &profile),
        )
        .await;
        assert_eq!(status, StatusCode::OK, "{body}");
    }

    async fn mini_apps(router: &Router, identity: &HttpIdentity) -> Vec<Value> {
        let (status, body) = call(router, identity.request("GET", "/v1/mini-apps", "")).await;
        assert_eq!(status, StatusCode::OK, "{body}");
        body["instances"].as_array().unwrap().clone()
    }

    async fn server_admin_app(router: &Router, admin: &HttpIdentity) -> Value {
        let apps: Vec<Value> = mini_apps(router, admin)
            .await
            .into_iter()
            .filter(|app| app["title"] == "Server Admin")
            .collect();
        assert_eq!(apps.len(), 1, "{apps:?}");
        apps[0].clone()
    }

    async fn admin_state(router: &Router, identity: &HttpIdentity, instance: &str) -> Value {
        let path = format!("/v1/mini-apps/{instance}/state");
        let (status, body) = call(router, identity.request("GET", &path, "")).await;
        assert_eq!(status, StatusCode::OK, "{body}");
        assert_eq!(body["instance_id"], instance);
        body["state"].clone()
    }

    async fn admin_event(
        router: &Router,
        identity: &HttpIdentity,
        instance: &str,
        event_id: &str,
        event: Value,
    ) -> (StatusCode, Value) {
        let path = format!("/v1/mini-apps/{instance}/events");
        let body = json!({ "event_id": event_id, "event": event }).to_string();
        call(router, identity.request("POST", &path, &body)).await
    }

    fn with_token(method: &str, path: &str, token: &str, body: &str) -> Request<Body> {
        Request::builder()
            .method(method)
            .uri(path)
            .header("content-type", "application/json")
            .header("x-tao-admin-token", token)
            .body(Body::from(body.to_string()))
            .unwrap()
    }

    fn names(rows: &Value) -> Vec<String> {
        rows.as_array()
            .unwrap()
            .iter()
            .map(|row| row["display_name"].as_str().unwrap().to_string())
            .collect()
    }

    /// docs/protocol.md "Key bundle v2": registered with the bundle it is returned wherever the keys
    /// are; registered without, it is null until PUT /v1/accounts/me/keys; what the route refuses.
    #[tokio::test]
    async fn key_bundle_v2_is_registered_returned_and_updated() {
        let router = super::router();
        let issued_at = 1_790_000_000_000_i64;
        let alice = HttpIdentity::new("alice-mac");
        let mut registration: AccountRegistration =
            serde_json::from_str(&alice.registration()).unwrap();
        registration.key_bundle = Some(alice.key_bundle(issued_at));
        let request = Request::post("/v1/accounts")
            .header("content-type", "application/json")
            .body(Body::from(serde_json::to_string(&registration).unwrap()))
            .unwrap();
        assert_eq!(call(&router, request).await.0, StatusCode::OK);
        add_device(&router, &alice).await;
        let (status, account) = call(
            &router,
            alice.request("GET", &format!("/v1/accounts/{}", alice.account_id), ""),
        )
        .await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(
            account["key_bundle"],
            json!({
                "version": 2,
                "issued_at": issued_at,
                "signature": registration.key_bundle.as_ref().unwrap().signature,
            })
        );

        // Bob registered without one: null — in his account and in Alice's roster — until he sends it.
        let bob = HttpIdentity::new("bob-phone");
        register(&router, &bob).await;
        let (_, account) = call(
            &router,
            bob.request("GET", &format!("/v1/accounts/{}", bob.account_id), ""),
        )
        .await;
        assert_eq!(account["key_bundle"], Value::Null);
        let (status, _) = call(
            &router,
            alice.request("PUT", &format!("/v1/roster/{}", bob.account_id), "{}"),
        )
        .await;
        assert_eq!(status, StatusCode::OK);
        let (_, roster) = call(&router, alice.request("GET", "/v1/roster", "")).await;
        assert_eq!(roster["contacts"][0]["key_bundle"], Value::Null);

        let body = json!({ "key_bundle": bob.key_bundle(issued_at + 5) }).to_string();
        let (status, account) = call(&router, bob.request("PUT", "/v1/accounts/me/keys", &body)).await;
        assert_eq!(status, StatusCode::OK, "{account}");
        assert_eq!(account["key_bundle"]["issued_at"], issued_at + 5);
        let (_, roster) = call(&router, alice.request("GET", "/v1/roster", "")).await;
        assert_eq!(roster["contacts"][0]["key_bundle"]["issued_at"], issued_at + 5);

        // The same bundle again is fine; an older one is stale; another signer, a malformed one and
        // an unsigned request are refused.
        assert_eq!(
            call(&router, bob.request("PUT", "/v1/accounts/me/keys", &body)).await.0,
            StatusCode::OK
        );
        let older = json!({ "key_bundle": bob.key_bundle(issued_at) }).to_string();
        assert_eq!(
            call(&router, bob.request("PUT", "/v1/accounts/me/keys", &older)).await,
            (StatusCode::CONFLICT, json!({ "error": "key_bundle_stale" }))
        );
        let forged = json!({
            "key_bundle": {
                "version": 2,
                "issued_at": issued_at + 9,
                "signature": alice.sign(&canonical_key_bundle_v2(
                    &bob.public_key(),
                    &bob.public_key(),
                    issued_at + 9,
                )),
            }
        })
        .to_string();
        assert_eq!(
            call(&router, bob.request("PUT", "/v1/accounts/me/keys", &forged)).await.0,
            StatusCode::UNAUTHORIZED
        );
        let malformed =
            json!({ "key_bundle": { "version": 1, "issued_at": issued_at, "signature": "x" } })
                .to_string();
        assert_eq!(
            call(&router, bob.request("PUT", "/v1/accounts/me/keys", &malformed)).await,
            (
                StatusCode::BAD_REQUEST,
                json!({ "error": "key_bundle must have version 2, a positive issued_at and a signature" })
            )
        );
        let unsigned = Request::put("/v1/accounts/me/keys")
            .header("content-type", "application/json")
            .body(Body::from(body))
            .unwrap();
        assert_eq!(call(&router, unsigned).await.0, StatusCode::UNAUTHORIZED);

        // A registration whose v2 signature is somebody else's is refused like a bad v1 one.
        let carol = HttpIdentity::new("carol");
        let mut registration: AccountRegistration =
            serde_json::from_str(&carol.registration()).unwrap();
        registration.key_bundle = Some(KeyBundle {
            version: 2,
            issued_at,
            signature: alice.sign(&canonical_key_bundle_v2(
                &registration.signing_public_key,
                &registration.encryption_public_key,
                issued_at,
            )),
        });
        let request = Request::post("/v1/accounts")
            .header("content-type", "application/json")
            .body(Body::from(serde_json::to_string(&registration).unwrap()))
            .unwrap();
        assert_eq!(call(&router, request).await.0, StatusCode::UNAUTHORIZED);

        assert!(server_info_capabilities(&router).await.contains(&json!("key-bundle-v2")));
    }

    /// docs/protocol.md "Contact Bundle Invites": a request that names the code of the target's own
    /// live bundle is accepted at once, so one scan is enough; another issuer's code, an expired one
    /// or an unknown one leaves the request pending as before.
    #[tokio::test]
    async fn scanning_the_targets_own_bundle_accepts_the_subscription_at_once() {
        let router = super::router();
        let (alice, bob, carol) =
            (HttpIdentity::new("alice"), HttpIdentity::new("bob"), HttpIdentity::new("carol"));
        for who in [&alice, &bob, &carol] {
            register(&router, who).await;
        }
        let (status, bobs) = call(
            &router,
            bob.request("POST", "/v1/contact-bundles", &json!({ "account_ids": [bob.account_id] }).to_string()),
        )
        .await;
        assert_eq!(status, StatusCode::OK, "{bobs}");
        let bobs_code = bobs["code"].as_str().unwrap();
        let (_, carols) = call(
            &router,
            carol.request("POST", "/v1/contact-bundles", &json!({ "account_ids": [carol.account_id] }).to_string()),
        )
        .await;
        let carols_code = carols["code"].as_str().unwrap();

        // Carol's code, an unknown code: Alice's request to Bob waits for Bob as before.
        for code in [carols_code, "no-such-bundle"] {
            let body = json!({ "target_account_id": bob.account_id, "bundle_code": code }).to_string();
            let (status, response) = call(&router, alice.request("POST", "/v1/subscriptions/request", &body)).await;
            assert_eq!((status, response["state"].as_str()), (StatusCode::OK, Some("requested")), "{response}");
        }
        // Bob's own code: accepted at once, in both directions, and the pending list stays empty.
        let body = json!({ "target_account_id": bob.account_id, "bundle_code": bobs_code }).to_string();
        let (status, response) = call(&router, alice.request("POST", "/v1/subscriptions/request", &body)).await;
        assert_eq!((status, response["state"].as_str()), (StatusCode::OK, Some("accepted")), "{response}");
        let (_, pending) = call(&router, bob.request("GET", "/v1/subscriptions/pending", "")).await;
        assert_eq!(pending["requests"], json!([]));
        let to_bob = alice.message(&bob.account_id, "qr-hello", None, None);
        assert_eq!(call(&router, alice.request("POST", "/v1/messages", &to_bob)).await.0, StatusCode::OK);
        let to_alice = bob.message(&alice.account_id, "qr-hello-back", None, None);
        assert_eq!(call(&router, bob.request("POST", "/v1/messages", &to_alice)).await.0, StatusCode::OK);
        // (An expired bundle: `an_expired_own_bundle_does_not_accept_a_subscription` in store_tests.rs.)
    }

    async fn server_info_capabilities(router: &Router) -> Vec<Value> {
        let request = Request::get("/v1/server-info").body(Body::empty()).unwrap();
        call(router, request).await.1["capabilities"]
            .as_array()
            .unwrap()
            .clone()
    }

    fn ai_router(gateway: Option<crate::ai::AiGateway>) -> Router {
        super::router_with_services(
            std::sync::Arc::new(Broker::new()),
            None,
            None,
            None,
            None,
            gateway.map(std::sync::Arc::new),
        )
    }

    #[tokio::test]
    async fn the_ai_gateway_answers_signed_devices_with_the_operators_model() {
        let (provider, gateway) =
            crate::ai::fake::start(crate::ai::AiProvider::OpenAi, "gpt-4o-mini", 0).await;
        let router = ai_router(Some(gateway));
        let alice = HttpIdentity::new("alice-phone");
        register(&router, &alice).await;
        assert!(server_info_capabilities(&router).await.contains(&json!("ai-gateway")));

        // A client still naming an OpenRouter model gets the operator's model instead.
        let body = json!({
            "model": "openai/gpt-4o-mini",
            "prompt": "Translate the supplied text into English. Return only the translation.",
            "text": "Привет, мир!",
        })
        .to_string();
        let (status, answer) = call(&router, alice.request("POST", "/v1/ai/complete", &body)).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(answer, json!({"model": "gpt-4o-mini", "text": "Hello, world!"}));
        let requests = provider.requests();
        assert_eq!(requests.len(), 1);
        assert_eq!(requests[0].3["model"], json!("gpt-4o-mini"));
        assert_eq!(requests[0].3["messages"][1]["content"], json!("Привет, мир!"));

        provider.answer_with(200, json!({"data": [{"id": "gpt-4o-mini"}]}));
        let (status, catalog) = call(&router, alice.request("GET", "/v1/ai/models", "")).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(
            catalog,
            json!({"models": [{"id": "gpt-4o-mini", "name": "gpt-4o-mini", "context_length": null}]})
        );
    }

    #[tokio::test]
    async fn the_ai_gateway_refuses_unsigned_empty_and_unconfigured_requests() {
        let (provider, gateway) =
            crate::ai::fake::start(crate::ai::AiProvider::OpenRouter, "openai/gpt-4o-mini", 1).await;
        let router = ai_router(Some(gateway));
        let alice = HttpIdentity::new("alice-phone");
        register(&router, &alice).await;

        let unsigned = Request::post("/v1/ai/complete")
            .header("content-type", "application/json")
            .body(Body::from(json!({"prompt": "p", "text": "t"}).to_string()))
            .unwrap();
        assert_eq!(call(&router, unsigned).await.0, StatusCode::UNAUTHORIZED);
        let blank = json!({"prompt": "  ", "text": "t"}).to_string();
        assert_eq!(
            call(&router, alice.request("POST", "/v1/ai/complete", &blank)).await.0,
            StatusCode::BAD_REQUEST
        );
        let missing = json!({"prompt": "p"}).to_string();
        assert_eq!(
            call(&router, alice.request("POST", "/v1/ai/complete", &missing)).await.0,
            StatusCode::BAD_REQUEST
        );
        assert!(provider.requests().is_empty());

        let body = json!({"prompt": "p", "text": "t"}).to_string();
        assert_eq!(
            call(&router, alice.request("POST", "/v1/ai/complete", &body)).await.0,
            StatusCode::OK
        );
        let (status, error) = call(&router, alice.request("POST", "/v1/ai/complete", &body)).await;
        assert_eq!(status, StatusCode::TOO_MANY_REQUESTS);
        assert_eq!(error, json!({"error": "daily AI limit reached"}));
        provider.answer_with(502, json!({"error": "upstream said sk-secret"}));
        let (status, error) = call(&router, alice.request("GET", "/v1/ai/models", "")).await;
        assert_eq!(status, StatusCode::BAD_GATEWAY);
        assert_eq!(error, json!({"error": "AI provider request failed"}));

        let off = ai_router(None);
        register(&off, &alice).await;
        assert!(!server_info_capabilities(&off).await.contains(&json!("ai-gateway")));
        let (status, error) = call(&off, alice.request("POST", "/v1/ai/complete", &body)).await;
        assert_eq!(status, StatusCode::SERVICE_UNAVAILABLE);
        assert_eq!(error, json!({"error": "AI is not configured on this server"}));
    }

    #[tokio::test]
    async fn every_error_answer_is_json() {
        let router = super::router();
        let request = |method: &str, path: &str, body: Body| {
            Request::builder()
                .method(method)
                .uri(path)
                .header("content-type", "application/json")
                .body(body)
                .unwrap()
        };
        let (status, body) = call(&router, request("GET", "/v1/nowhere", Body::empty())).await;
        assert_eq!(status, StatusCode::NOT_FOUND);
        assert_eq!(body, json!({"error": "not found"}));
        let (status, body) = call(&router, request("PATCH", "/v1/accounts", Body::empty())).await;
        assert_eq!(status, StatusCode::METHOD_NOT_ALLOWED);
        assert_eq!(body, json!({"error": "method not allowed"}));
        let (status, body) = call(&router, request("POST", "/v1/accounts", Body::from("{"))).await;
        assert_eq!(status, StatusCode::BAD_REQUEST);
        assert!(body["error"].as_str().unwrap().starts_with("invalid json"), "{body}");
        let (status, body) =
            call(&router, request("POST", "/v1/accounts", Body::from(r#"{"display_name": "x"}"#))).await;
        assert_eq!(status, StatusCode::BAD_REQUEST);
        assert!(body["error"].is_string(), "{body}");
        let oversized = vec![b'x'; 7 * 1024 * 1024];
        let (status, body) =
            call(&router, request("POST", "/v1/contact-bundles", Body::from(oversized))).await;
        assert_eq!(status, StatusCode::PAYLOAD_TOO_LARGE);
        assert!(body["error"].is_string(), "{body}");
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_live_socket_is_pinged_and_closed_once_its_pings_go_unanswered() {
        use std::io::Write;
        let router = super::router_with_keepalive(
            std::sync::Arc::new(Broker::new()),
            None,
            None,
            None,
            None,
            None,
            super::LiveKeepalive {
                interval: Duration::from_millis(100),
                pong_timeout: Duration::from_millis(150),
            },
        );
        let alice = HttpIdentity::new("alice-phone");
        register(&router, &alice).await;
        let address = serve(&router).await;
        const PING: [u8; 2] = [0x89, 0x00];
        const CLOSE: [u8; 2] = [0x88, 0x00];

        // A peer that answers keeps its socket: ping after ping, never a close.
        let answering = open_live_socket(&router, address, &alice).await;
        for _ in 0..4 {
            assert_eq!(next_frame_header(answering.try_clone().unwrap()).await, PING);
            // A client's frames are masked: an empty pong with a zero mask.
            (&answering).write_all(&[0x8A, 0x80, 0, 0, 0, 0]).unwrap();
        }

        // A peer that went silent is closed, after a ping or two.
        let silent = open_live_socket(&router, address, &alice).await;
        let started = Instant::now();
        let mut pings = 0;
        loop {
            let header = next_frame_header(silent.try_clone().unwrap()).await;
            if header == CLOSE {
                break;
            }
            assert_eq!(header, PING);
            pings += 1;
            assert!(pings <= 3, "never closed");
        }
        assert!(pings >= 1);
        assert!(started.elapsed() < Duration::from_secs(2));
    }

    #[tokio::test]
    async fn map_styles_go_to_signed_devices_and_only_when_set() {
        const STYLE: &str = "https://tiles.example/styles/smooth.json?api_key=map-secret";
        const DARK_STYLE: &str = "https://tiles.example/styles/smooth_dark.json?api_key=map-secret";
        let styled = |style: &str, dark: Option<&str>| {
            super::router_with_services(
                std::sync::Arc::new(Broker::new()),
                None,
                None,
                super::map_config(Some(style.to_string()), dark.map(str::to_string))
                    .map(std::sync::Arc::new),
                None,
                None,
            )
        };
        let alice = HttpIdentity::new("alice-phone");

        let router = styled(&format!(" {STYLE} "), Some(DARK_STYLE));
        register(&router, &alice).await;
        assert!(server_info_capabilities(&router).await.contains(&json!("maps")));
        let (status, config) = call(&router, alice.request("GET", "/v1/maps/config", "")).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(config, json!({"style_url": STYLE, "dark_style_url": DARK_STYLE}));
        let unsigned = Request::get("/v1/maps/config").body(Body::empty()).unwrap();
        let (status, body) = call(&router, unsigned).await;
        assert_eq!(status, StatusCode::UNAUTHORIZED);
        assert!(!body.to_string().contains("map-secret"));
        let stranger = alice.on_device("unknown-device");
        let (status, body) = call(&router, stranger.request("GET", "/v1/maps/config", "")).await;
        assert_eq!(status, StatusCode::NOT_FOUND);
        assert_eq!(body, json!({"error": "device not found"}));

        // The dark style defaults to the light one.
        for dark in [None, Some(" ")] {
            let router = styled(STYLE, dark);
            register(&router, &alice).await;
            let (status, config) =
                call(&router, alice.request("GET", "/v1/maps/config", "")).await;
            assert_eq!(status, StatusCode::OK);
            assert_eq!(config, json!({"style_url": STYLE, "dark_style_url": STYLE}));
        }

        // Without a style there are no maps, whatever the dark one says.
        let router = styled("  ", Some(DARK_STYLE));
        register(&router, &alice).await;
        assert!(!server_info_capabilities(&router).await.contains(&json!("maps")));
        let (status, body) = call(&router, alice.request("GET", "/v1/maps/config", "")).await;
        assert_eq!(status, StatusCode::NOT_FOUND);
        assert_eq!(body, json!({"error": "maps are not configured"}));
        assert!(super::map_config(None, Some(DARK_STYLE.to_string())).is_none());
    }

    #[tokio::test]
    async fn the_server_admin_app_is_the_admins_alone() {
        unsafe { std::env::set_var("TAO_BOT_MASTER_KEY", encode_b64(&[7u8; 32])) };
        unsafe { std::env::set_var("TAO_ADMIN_TOKEN", SERVER_ADMIN_TOKEN) };
        let alice = HttpIdentity::new("alice");
        let bob = HttpIdentity::new("bob");
        let path = server_admin_db("alone");
        let broker = Broker::new_persistent(&path)
            .unwrap()
            .with_admin_account_id(Some(&alice.account_id));
        let bot = broker.create_bot(Some("Echo".to_string())).unwrap();
        // The admin registers after start-up: the app follows it when it lists its Mini Apps.
        let router = super::router_with_broker(std::sync::Arc::new(broker));
        register_named(&router, &alice, "Alice").await;
        register_named(&router, &bob, "Bob").await;

        assert!(server_info_capabilities(&router).await.contains(&json!("server-admin")));
        let app = server_admin_app(&router, &alice).await;
        assert_eq!(app["bot_account_id"], alice.account_id);
        assert!(app["pinned_at"].is_number());
        assert_eq!(app["icon_sha256"], crate::crypto::sha256_hex(SERVER_ADMIN_ICON));
        assert!(mini_apps(&router, &bob).await.is_empty());
        let instance = app["instance_id"].as_str().unwrap().to_string();

        let launch_path = format!("/v1/mini-apps/{instance}/launch");
        let (status, launch) = call(&router, alice.request("POST", &launch_path, "")).await;
        assert_eq!(status, StatusCode::OK, "{launch}");
        let document = Request::get(launch["url"].as_str().unwrap())
            .body(Body::empty())
            .unwrap();
        let document = router.clone().oneshot(document).await.unwrap();
        assert_eq!(document.status(), StatusCode::OK);
        assert!(
            document.headers()["content-security-policy"]
                .to_str()
                .unwrap()
                .contains("sandbox allow-scripts")
        );
        let page = axum::body::to_bytes(document.into_body(), usize::MAX).await.unwrap();
        assert!(!page.is_empty());
        assert_eq!(page.as_ref(), SERVER_ADMIN_HTML.as_bytes());
        let (status, _) = call(&router, bob.request("POST", &launch_path, "")).await;
        assert_eq!(status, StatusCode::FORBIDDEN);
        let icon_path = format!("/v1/mini-apps/{instance}/icon");
        let icon = router
            .clone()
            .oneshot(alice.request("GET", &icon_path, ""))
            .await
            .unwrap();
        assert_eq!(icon.status(), StatusCode::OK);
        let icon = axum::body::to_bytes(icon.into_body(), usize::MAX).await.unwrap();
        assert_eq!(icon.as_ref(), SERVER_ADMIN_ICON);

        let snapshot = admin_state(&router, &alice, &instance).await;
        assert_eq!(snapshot["kind"], "tao-server-admin");
        assert_eq!(
            snapshot["admin"],
            json!({ "account_id": alice.account_id, "display_name": "Alice" })
        );
        assert_eq!(snapshot["server"]["implementation"], "rust");
        assert!(
            snapshot["server"]["capabilities"]
                .as_array()
                .unwrap()
                .contains(&json!("server-admin"))
        );
        assert_eq!(snapshot["stats"]["account_count"], 3);
        assert_eq!(names(&snapshot["people"]), ["Alice", "Bob"]);
        assert!(
            snapshot["people"]
                .as_array()
                .unwrap()
                .iter()
                .all(|person| person["we_member"] == false && person["device_count"] == 1)
        );
        assert_eq!(snapshot["bots"].as_array().unwrap().len(), 1);
        assert_eq!(snapshot["bots"][0]["account_id"], bot.account_id);
        assert_eq!(snapshot["bots"][0]["server_trusted"], true);
        let config = |name: &str| {
            snapshot["config"]
                .as_array()
                .unwrap()
                .iter()
                .find(|row| row["name"] == name)
                .unwrap_or_else(|| panic!("no {name} row"))
                .clone()
        };
        assert_eq!(config("TAO_ADMIN_ACCOUNT_ID")["value"], alice.account_id);
        assert_eq!(
            config("TAO_ADMIN_TOKEN"),
            json!({ "group": "access", "name": "TAO_ADMIN_TOKEN", "value": null,
                    "is_set": true, "secret": true })
        );
        assert_eq!(config("TAO_HISTORY_LIMIT")["group"], "general");
        assert_eq!(config("TAO_DB")["value"], path.display().to_string());
        let text = snapshot.to_string();
        assert!(!text.contains(SERVER_ADMIN_TOKEN));
        assert!(!text.contains(&encode_b64(&[7u8; 32])));
        let state_path = format!("/v1/mini-apps/{instance}/state");
        assert_eq!(
            call(&router, bob.request("GET", &state_path, "")).await.0,
            StatusCode::BAD_REQUEST
        );

        // Events are commands, applied before the answer.
        let add_bob = json!({ "type": "we.add", "account_id": bob.account_id });
        let (status, added) = admin_event(&router, &alice, &instance, "add-bob", add_bob.clone()).await;
        assert_eq!(status, StatusCode::OK, "{added}");
        assert_eq!(added["event"], add_bob);
        assert_eq!(added["sender_account_id"], alice.account_id);
        let people = admin_state(&router, &alice, &instance).await["people"].clone();
        assert_eq!(people[0]["we_member"], false);
        assert_eq!(people[1]["we_member"], true);
        assert!(people[1]["we_added_at"].is_number());
        let (status, again) = admin_event(&router, &alice, &instance, "add-bob", add_bob).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(again["created_at"], added["created_at"]);
        let remove_bob = json!({ "type": "we.remove", "account_id": bob.account_id });
        let (status, _) = admin_event(&router, &alice, &instance, "add-bob", remove_bob.clone()).await;
        assert_eq!(status, StatusCode::CONFLICT);
        let (status, refused) = admin_event(
            &router, &alice, &instance, "bot", json!({ "type": "we.add", "account_id": bot.account_id }),
        )
        .await;
        assert_eq!((status, refused), (StatusCode::BAD_REQUEST, json!({ "error": "bots cannot join We" })));
        let (status, _) = admin_event(
            &router, &alice, &instance, "nobody", json!({ "type": "we.add", "account_id": "nobody" }),
        )
        .await;
        assert_eq!(status, StatusCode::NOT_FOUND);
        let (status, _) = admin_event(&router, &alice, &instance, "invite", json!({ "type": "we.invite" })).await;
        assert_eq!(status, StatusCode::BAD_REQUEST);
        let both = json!({ "type": "we.set",
                           "account_ids": [alice.account_id, bob.account_id, alice.account_id] });
        let (status, body) = admin_event(&router, &alice, &instance, "set-both", both).await;
        assert_eq!(status, StatusCode::OK, "{body}");
        assert_eq!(admin_state(&router, &alice, &instance).await["we"], json!({ "member_count": 2 }));
        let (status, _) = admin_event(&router, &alice, &instance, "remove-bob", remove_bob).await;
        assert_eq!(status, StatusCode::OK);
        let (status, members) = call(&router, alice.request("GET", MEMBERS, "")).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(members["members"].as_array().unwrap().len(), 1);
        assert_eq!(members["members"][0]["account_id"], alice.account_id);
        let (status, _) = admin_event(
            &router, &bob, &instance, "intruder", json!({ "type": "we.add", "account_id": bob.account_id }),
        )
        .await;
        assert_eq!(status, StatusCode::BAD_REQUEST);

        // The state is the server's, and the app is part of the server.
        let write = json!({ "expected_version": 0, "state": { "we": [] } }).to_string();
        assert_eq!(
            call(&router, alice.request("PUT", &state_path, &write)).await.0,
            StatusCode::FORBIDDEN
        );
        let app_path = format!("/v1/mini-apps/{instance}");
        assert_eq!(
            call(&router, alice.request("DELETE", &app_path, "")).await.0,
            StatusCode::FORBIDDEN
        );
        let pin_path = format!("/v1/mini-apps/{instance}/pin");
        let (status, unpinned) =
            call(&router, alice.request("PUT", &pin_path, r#"{"pinned":false}"#)).await;
        assert_eq!(status, StatusCode::OK);
        assert!(unpinned["pinned_at"].is_null());

        let db = rusqlite::Connection::open(&path).unwrap();
        let count = |sql: &str| db.query_row(sql, [&instance], |row| row.get::<_, i64>(0)).unwrap();
        assert_eq!(
            count("SELECT COUNT(*) FROM mini_app_events WHERE instance_id = ?1 AND acked_at IS NOT NULL"),
            3
        );
        assert_eq!(
            count("SELECT COUNT(*) FROM mini_app_events WHERE instance_id = ?1 AND acked_at IS NULL"),
            0
        );
    }

    #[tokio::test]
    async fn we_members_api() {
        unsafe { std::env::set_var("TAO_BOT_MASTER_KEY", encode_b64(&[7u8; 32])) };
        unsafe { std::env::set_var("TAO_ADMIN_TOKEN", SERVER_ADMIN_TOKEN) };
        let alice = HttpIdentity::new("alice");
        let bob = HttpIdentity::new("bob");
        let carol = HttpIdentity::new("carol");
        let broker = Broker::new().with_admin_account_id(Some(&alice.account_id));
        let bot = broker.create_bot(Some("Echo".to_string())).unwrap();
        let router = super::router_with_broker(std::sync::Arc::new(broker));
        for (identity, name) in [(&alice, "Alice"), (&bob, "Bob"), (&carol, "Carol")] {
            register_named(&router, identity, name).await;
        }

        let unsigned = Request::get(MEMBERS).body(Body::empty()).unwrap();
        assert_eq!(call(&router, unsigned).await.0, StatusCode::UNAUTHORIZED);
        let (status, refused) = call(&router, bob.request("GET", MEMBERS, "")).await;
        assert_eq!(
            (status, refused),
            (StatusCode::FORBIDDEN, json!({ "error": "only the server admin may do this" }))
        );
        assert_eq!(
            call(&router, with_token("GET", MEMBERS, "wrong", "")).await.0,
            StatusCode::UNAUTHORIZED
        );
        assert_eq!(
            call(&router, with_token("GET", MEMBERS, SERVER_ADMIN_TOKEN, "")).await,
            (StatusCode::OK, json!({ "members": [] }))
        );

        let bob_path = format!("{MEMBERS}/{}", bob.account_id);
        let (status, added) = call(&router, alice.request("PUT", &bob_path, "")).await;
        assert_eq!(status, StatusCode::OK, "{added}");
        assert_eq!(added["account_id"], bob.account_id);
        assert_eq!(added["display_name"], "Bob");
        assert!(added["added_at"].is_number());
        let (_, again) = call(&router, alice.request("PUT", &bob_path, "")).await;
        assert_eq!(again["added_at"], added["added_at"]);
        let bot_path = format!("{MEMBERS}/{}", bot.account_id);
        assert_eq!(
            call(&router, alice.request("PUT", &bot_path, "")).await.0,
            StatusCode::BAD_REQUEST
        );
        assert_eq!(
            call(&router, alice.request("PUT", &format!("{MEMBERS}/nobody"), "")).await.0,
            StatusCode::NOT_FOUND
        );

        let list = json!({ "account_ids": [carol.account_id, bob.account_id, carol.account_id] });
        let (status, replaced) =
            call(&router, with_token("PUT", MEMBERS, SERVER_ADMIN_TOKEN, &list.to_string())).await;
        assert_eq!(status, StatusCode::OK, "{replaced}");
        assert_eq!(names(&replaced["members"]), ["Bob", "Carol"]);
        assert_eq!(replaced["members"][0]["account_id"], bob.account_id);
        assert_eq!(replaced["members"][0]["added_at"], added["added_at"]);
        let mixed = json!({ "account_ids": [bob.account_id, bot.account_id] }).to_string();
        assert_eq!(
            call(&router, alice.request("PUT", MEMBERS, &mixed)).await.0,
            StatusCode::BAD_REQUEST
        );
        let (_, unchanged) = call(&router, alice.request("GET", MEMBERS, "")).await;
        assert_eq!(unchanged, replaced);

        let (_, removed) = call(&router, alice.request("DELETE", &bob_path, "")).await;
        assert_eq!(removed, json!({ "account_id": bob.account_id, "removed": true }));
        let (_, gone) = call(&router, alice.request("DELETE", &bob_path, "")).await;
        assert_eq!(gone, json!({ "account_id": bob.account_id, "removed": false }));

        let (status, snapshot) = call(&router, alice.request("GET", "/v1/server-admin", "")).await;
        assert_eq!(status, StatusCode::OK, "{snapshot}");
        assert_eq!(snapshot["we"], json!({ "member_count": 1 }));
        let flags: Vec<Value> = snapshot["people"]
            .as_array()
            .unwrap()
            .iter()
            .map(|person| person["we_member"].clone())
            .collect();
        assert_eq!(flags, [json!(false), json!(false), json!(true)]);
        let (status, by_token) =
            call(&router, with_token("GET", "/v1/server-admin", SERVER_ADMIN_TOKEN, "")).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(by_token["admin"]["account_id"], alice.account_id);
    }

    #[tokio::test]
    async fn without_an_admin_there_is_no_app() {
        let alice = HttpIdentity::new("alice");
        let router = super::router_with_broker(std::sync::Arc::new(
            Broker::new().with_admin_account_id(None),
        ));
        register_named(&router, &alice, "Alice").await;
        assert!(!server_info_capabilities(&router).await.contains(&json!("server-admin")));
        assert!(mini_apps(&router, &alice).await.is_empty());
        assert_eq!(
            call(&router, alice.request("GET", MEMBERS, "")).await,
            (
                StatusCode::SERVICE_UNAVAILABLE,
                json!({ "error": "server admin is not configured" })
            )
        );
    }

    #[tokio::test]
    async fn the_server_admin_app_follows_the_configured_admin() {
        let alice = HttpIdentity::new("alice");
        let bob = HttpIdentity::new("bob");
        let robot = HttpIdentity::new("robot");
        let path = server_admin_db("follow");
        let open = |admin: Option<&HttpIdentity>| {
            let broker = Broker::new_persistent(&path)
                .unwrap()
                .with_admin_account_id(admin.map(|identity| identity.account_id.as_str()));
            super::router_with_broker(std::sync::Arc::new(broker))
        };

        let router = open(Some(&alice));
        register_named(&router, &alice, "Alice").await;
        register_named(&router, &bob, "Bob").await;
        register_named(&router, &robot, "Robot").await;
        let declared = json!({ "kind": "bot" }).to_string();
        let (status, _) = call(&router, robot.request("PUT", "/v1/accounts/me/profile", &declared)).await;
        assert_eq!(status, StatusCode::OK);
        let first = server_admin_app(&router, &alice).await["instance_id"].clone();
        let bob_path = format!("{MEMBERS}/{}", bob.account_id);
        assert_eq!(call(&router, alice.request("PUT", &bob_path, "")).await.0, StatusCode::OK);

        // Restarted with another admin: the app moves, the member list stays.
        let router = open(Some(&bob));
        assert!(mini_apps(&router, &alice).await.is_empty());
        let second = server_admin_app(&router, &bob).await["instance_id"].clone();
        assert_ne!(second, first);
        let old_state = format!("/v1/mini-apps/{}/state", first.as_str().unwrap());
        assert_eq!(
            call(&router, alice.request("GET", &old_state, "")).await.0,
            StatusCode::BAD_REQUEST
        );
        let (_, members) = call(&router, bob.request("GET", MEMBERS, "")).await;
        assert_eq!(members["members"].as_array().unwrap().len(), 1);
        assert_eq!(members["members"][0]["account_id"], bob.account_id);

        // A bot is never the admin, and no admin means no app.
        for admin in [Some(&robot), None] {
            let router = open(admin);
            assert!(mini_apps(&router, &bob).await.is_empty());
            assert!(mini_apps(&router, &robot).await.is_empty());
            assert!(!server_info_capabilities(&router).await.contains(&json!("server-admin")));
        }
        let db = rusqlite::Connection::open(&path).unwrap();
        let apps: i64 = db
            .query_row(
                "SELECT COUNT(*) FROM mini_apps WHERE app_id = 'tao-server-admin'",
                [],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(apps, 0);
    }


    // ---- Accounts and devices (docs/protocol.md "Deleting an account", "Server Admin";
    // tests/test_server_admin.py) ----

    fn accounts_dir(name: &str) -> std::path::PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "tao-accounts-{name}-{}",
            crate::clock::unix_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    /// Another device of `identity`'s account, registered with `label`.
    async fn add_named_device(
        router: &Router,
        identity: &HttpIdentity,
        device_id: &str,
        label: &str,
    ) -> HttpIdentity {
        let device = identity.on_device(device_id);
        let body = json!({ "device_id": device_id, "label": label }).to_string();
        let (status, body) = call(router, device.request("POST", "/v1/devices", &body)).await;
        assert_eq!(status, StatusCode::OK, "{body}");
        device
    }

    async fn fcm_token(router: &Router, device: &HttpIdentity) {
        let path = format!("/v1/devices/{}/push-token", device.device_id);
        let body = json!({ "platform": "fcm", "token": "fcm-registration-token" }).to_string();
        let (status, body) = call(router, device.request("POST", &path, &body)).await;
        assert_eq!(status, StatusCode::OK, "{body}");
    }

    /// An accepted subscription, and each keeps the other as a contact.
    async fn befriend(router: &Router, a: &HttpIdentity, b: &HttpIdentity) {
        accept_each_other(router, a, b).await;
        for (owner, contact) in [(a, b), (b, a)] {
            let path = format!("/v1/roster/{}", contact.account_id);
            let (status, body) =
                call(router, owner.request("PUT", &path, r#"{"kind":"person"}"#)).await;
            assert_eq!(status, StatusCode::OK, "{body}");
        }
    }

    async fn upload(
        router: &Router,
        owner: &HttpIdentity,
        recipient: &HttpIdentity,
        data: &[u8],
    ) -> String {
        let body = json!({ "recipient_account_id": recipient.account_id,
                           "ciphertext": encode_b64(data) })
        .to_string();
        let (status, stored) = call(router, owner.request("POST", "/v1/files", &body)).await;
        assert_eq!(status, StatusCode::OK, "{stored}");
        stored["file_id"].as_str().unwrap().to_string()
    }

    fn listed(snapshot: &Value, account_id: &str) -> Option<Value> {
        snapshot["people"]
            .as_array()
            .unwrap()
            .iter()
            .chain(snapshot["bots"].as_array().unwrap())
            .find(|entry| entry["account_id"] == account_id)
            .cloned()
    }

    fn device_ids(entry: &Value) -> Vec<String> {
        entry["devices"]
            .as_array()
            .unwrap()
            .iter()
            .map(|device| device["device_id"].as_str().unwrap().to_string())
            .collect()
    }

    fn count(path: &std::path::Path, sql: &str, parameters: &[&str]) -> i64 {
        rusqlite::Connection::open(path)
            .unwrap()
            .query_row(sql, rusqlite::params_from_iter(parameters), |row| row.get(0))
            .unwrap()
    }

    /// Serves `router` on a local port, for what `oneshot` cannot do: a live socket.
    async fn serve(router: &Router) -> std::net::SocketAddr {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let app = router.clone();
        tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
        address
    }

    /// A live socket over plain TCP: the WebSocket handshake by hand, then the frames as they come.
    async fn open_live_socket(
        router: &Router,
        address: std::net::SocketAddr,
        device: &HttpIdentity,
    ) -> std::net::TcpStream {
        open_live_socket_with(router, address, device, "").await
    }

    /// A live socket whose URL also carries `query` (`name=value&`), before the ticket.
    async fn open_live_socket_with(
        router: &Router,
        address: std::net::SocketAddr,
        device: &HttpIdentity,
        query: &str,
    ) -> std::net::TcpStream {
        use std::io::{Read, Write};
        let (status, ticket) = call(router, device.request("POST", "/v1/live-tickets", "")).await;
        assert_eq!(status, StatusCode::OK, "{ticket}");
        let ticket = ticket["ticket"].as_str().unwrap().to_string();
        let device_id = device.device_id.clone();
        let query = query.to_string();
        tokio::task::spawn_blocking(move || {
            let mut stream = std::net::TcpStream::connect(address).unwrap();
            stream.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
            write!(
                stream,
                "GET /v1/live/{device_id}?{query}ticket={ticket} HTTP/1.1\r\nHost: {address}\r\n\
                 Upgrade: websocket\r\nConnection: Upgrade\r\n\
                 Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
            )
            .unwrap();
            let mut response = Vec::new();
            let mut byte = [0_u8; 1];
            while !response.ends_with(b"\r\n\r\n") {
                stream.read_exact(&mut byte).unwrap();
                response.push(byte[0]);
            }
            assert!(
                response.starts_with(b"HTTP/1.1 101"),
                "{}",
                String::from_utf8_lossy(&response)
            );
            stream
        })
        .await
        .unwrap()
    }

    /// The next frame's first two bytes: a server's close frame without a reason is `88 00`.
    async fn next_frame_header(stream: std::net::TcpStream) -> [u8; 2] {
        tokio::task::spawn_blocking(move || {
            use std::io::Read;
            let mut stream = stream;
            let mut header = [0_u8; 2];
            stream.read_exact(&mut header).unwrap();
            header
        })
        .await
        .unwrap()
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn the_admin_sees_each_account_with_its_devices() {
        unsafe { std::env::set_var("TAO_BOT_MASTER_KEY", encode_b64(&[7u8; 32])) };
        unsafe { std::env::set_var("TAO_ADMIN_TOKEN", SERVER_ADMIN_TOKEN) };
        let alice = HttpIdentity::new("alice");
        let bob = HttpIdentity::new("bob-phone");
        let carol = HttpIdentity::new("carol");
        let broker = Broker::new().with_admin_account_id(Some(&alice.account_id));
        let bot = broker.create_bot(Some("Echo".to_string())).unwrap();
        let router = super::router_with_broker(std::sync::Arc::new(broker));
        register_named(&router, &alice, "Alice").await;
        register_named(&router, &bob, "Bob").await;
        let bob_mac = add_named_device(&router, &bob, "bob-mac", "Bob's Mac").await;
        register_named(&router, &carol, "Carol").await;
        fcm_token(&router, &bob).await;
        befriend(&router, &alice, &bob).await;
        send(&router, &bob, bob.message(&alice.account_id, "bob-1", None, None)).await;
        send(&router, &bob_mac, bob_mac.message(&alice.account_id, "bob-2", None, None)).await;
        send(&router, &alice, alice.message(&bob.account_id, "alice-1", None, None)).await;
        upload(&router, &bob, &alice, &[b'b'; 32]).await;
        let instance = server_admin_app(&router, &alice).await["instance_id"]
            .as_str()
            .unwrap()
            .to_string();

        let address = serve(&router).await;
        let _live = open_live_socket(&router, address, &bob_mac).await;
        let snapshot = admin_state(&router, &alice, &instance).await;
        assert_eq!(snapshot["viewer_device_id"], "alice");
        let (status, by_token) =
            call(&router, with_token("GET", "/v1/server-admin", SERVER_ADMIN_TOKEN, "")).await;
        assert_eq!(status, StatusCode::OK);
        assert!(by_token["viewer_device_id"].is_null());

        let entry = listed(&snapshot, &bob.account_id).unwrap();
        assert_eq!(entry["device_count"], 2);
        let device = |id: &str| {
            entry["devices"]
                .as_array()
                .unwrap()
                .iter()
                .find(|device| device["device_id"] == id)
                .unwrap_or_else(|| panic!("no device {id}"))
                .clone()
        };
        let (phone, mac) = (device("bob-phone"), device("bob-mac"));
        assert_eq!((phone["push"].clone(), mac["push"].clone()), (json!("fcm"), Value::Null));
        assert_eq!(mac["label"], "Bob's Mac");
        assert_eq!((phone["online"].clone(), mac["online"].clone()), (json!(false), json!(true)));
        for device in [&phone, &mac] {
            assert_eq!(device["dormant"], false);
            assert!(device["created_at"].as_i64().unwrap() > 100_000_000_000);
            // A device's last_seen_at moves once a minute at most, so a new one has none yet.
            assert!(device["last_seen_at"].is_null());
        }
        assert_eq!(
            [&entry["contact_count"], &entry["contact_of_count"], &entry["message_count"]],
            [&json!(1), &json!(1), &json!(3)]
        );
        assert_eq!((entry["file_count"].clone(), entry["file_bytes"].clone()), (json!(1), json!(32)));
        let first = listed(&snapshot, &alice.account_id).unwrap();
        assert_eq!(
            [&first["message_count"], &first["file_count"], &first["file_bytes"]],
            [&json!(3), &json!(0), &json!(0)]
        );
        let third = listed(&snapshot, &carol.account_id).unwrap();
        assert_eq!(device_ids(&third), ["carol"]);
        assert_eq!(
            [&third["contact_count"], &third["contact_of_count"], &third["message_count"]],
            [&json!(0), &json!(0), &json!(0)]
        );
        let echo = listed(&snapshot, &bot.account_id).unwrap();
        assert_eq!(echo["server_trusted"], true);
        assert_eq!(echo["device_count"], 1);
        assert_eq!(echo["devices"][0]["label"], "server");
        // The wire keeps its key order (clients and the admin page read it as written).
        let response = router
            .clone()
            .oneshot(with_token("GET", "/v1/server-admin", SERVER_ADMIN_TOKEN, ""))
            .await
            .unwrap();
        let body = axum::body::to_bytes(response.into_body(), usize::MAX).await.unwrap();
        let body = String::from_utf8(body.to_vec()).unwrap();
        let in_order = |text: &str, keys: &[&str]| {
            let positions: Vec<usize> = keys
                .iter()
                .map(|key| text.find(&format!("\"{key}\":")).unwrap_or_else(|| panic!("{key}")))
                .collect();
            assert!(positions.windows(2).all(|pair| pair[0] < pair[1]), "{keys:?} in {text}");
        };
        in_order(
            &body,
            &["kind", "admin", "viewer_device_id", "server", "stats", "config", "we", "people", "bots"],
        );
        let people = &body[body.find("\"people\":").unwrap()..body.find("\"bots\":").unwrap()];
        in_order(
            people,
            &[
                "account_id", "display_name", "created_at", "last_seen_at", "device_count", "devices",
                "contact_count", "contact_of_count", "message_count", "file_count", "file_bytes",
                "we_member", "we_added_at",
            ],
        );
        in_order(
            &people[people.find("\"devices\":").unwrap()..],
            &["device_id", "label", "created_at", "last_seen_at", "dormant", "online", "push"],
        );
        let bots = &body[body.find("\"bots\":").unwrap()..];
        in_order(bots, &["account_id", "devices", "file_bytes", "server_trusted"]);
    }

    #[tokio::test]
    async fn the_admin_deletes_an_account() {
        unsafe { std::env::set_var("TAO_ADMIN_TOKEN", SERVER_ADMIN_TOKEN) };
        let alice = HttpIdentity::new("alice");
        let bob = HttpIdentity::new("bob-phone");
        let carol = HttpIdentity::new("carol");
        let dave = HttpIdentity::new("dave");
        let dir = accounts_dir("delete");
        let path = dir.join("broker.sqlite3");
        let broker = Broker::new_persistent(&path)
            .unwrap()
            .with_admin_account_id(Some(&alice.account_id))
            .with_file_vault_account_id(Some(&carol.account_id));
        let router = super::router_with_broker(std::sync::Arc::new(broker));
        register_named(&router, &alice, "Alice").await;
        register_named(&router, &bob, "Bob").await;
        let bob_mac = add_named_device(&router, &bob, "bob-mac", "Bob's Mac").await;
        register_named(&router, &carol, "Vault").await;
        register_named(&router, &dave, "Dave").await;
        fcm_token(&router, &bob).await;
        befriend(&router, &alice, &bob).await;
        send(&router, &bob, bob.message(&alice.account_id, "bob-1", None, None)).await;
        send(&router, &alice, alice.message(&bob.account_id, "alice-1", None, None)).await;
        let bobs_file = upload(&router, &bob, &alice, &[b'b'; 32]).await;
        let alices_file = upload(&router, &alice, &bob, &[b'a'; 32]).await;
        let files = dir.join("files");
        let bobs_blob = files.join(&bob.account_id).join("chat").join(format!("{bobs_file}.enc"));
        let alices_blob = files
            .join(&alice.account_id)
            .join("chat")
            .join(format!("{alices_file}.enc"));
        assert!(bobs_blob.exists() && alices_blob.exists());
        let bob_member = format!("{MEMBERS}/{}", bob.account_id);
        assert_eq!(call(&router, alice.request("PUT", &bob_member, "")).await.0, StatusCode::OK);
        let instance = server_admin_app(&router, &alice).await["instance_id"]
            .as_str()
            .unwrap()
            .to_string();

        let delete_bob = json!({ "type": "account.delete", "account_id": bob.account_id });
        let (status, deleted) =
            admin_event(&router, &alice, &instance, "delete-bob", delete_bob.clone()).await;
        assert_eq!(status, StatusCode::OK, "{deleted}");
        let snapshot = admin_state(&router, &alice, &instance).await;
        assert!(listed(&snapshot, &bob.account_id).is_none());
        let first = listed(&snapshot, &alice.account_id).unwrap();
        assert_eq!(
            [&first["contact_count"], &first["contact_of_count"]],
            [&json!(0), &json!(0)]
        );
        assert_eq!([&first["message_count"], &first["file_count"]], [&json!(0), &json!(0)]);
        assert_eq!(snapshot["we"], json!({ "member_count": 0 }));
        assert!(!bobs_blob.exists() && !alices_blob.exists());
        assert!(!files.join(&bob.account_id).exists());
        for (table, column) in [
            ("accounts", "account_id"),
            ("devices", "account_id"),
            ("device_push_tokens", "account_id"),
            ("request_nonces", "account_id"),
            ("roster_entries", "contact_account_id"),
            ("encrypted_messages", "sender_account_id"),
            ("encrypted_messages", "recipient_account_id"),
            ("encrypted_files", "recipient_account_id"),
            ("we_members", "account_id"),
        ] {
            let sql = format!("SELECT COUNT(*) FROM {table} WHERE {column} = ?1");
            assert_eq!(count(&path, &sql, &[&bob.account_id]), 0, "{table}.{column}");
        }
        assert_eq!(
            count(
                &path,
                "SELECT COUNT(*) FROM deleted_accounts WHERE account_id = ?1",
                &[&bob.account_id]
            ),
            1
        );

        // The same event again changes nothing; what Bob signs and his keys are refused for good.
        let (status, again) = admin_event(&router, &alice, &instance, "delete-bob", delete_bob).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(again["created_at"], deleted["created_at"]);
        assert_eq!(
            call(&router, bob_mac.request("GET", "/v1/roster", "")).await,
            (StatusCode::GONE, json!({ "error": "account deleted" }))
        );
        let reregister = Request::post("/v1/accounts")
            .header("content-type", "application/json")
            .body(Body::from(bob.registration()))
            .unwrap();
        assert_eq!(call(&router, reregister).await.0, StatusCode::GONE);

        for (target, error) in [
            (
                &alice,
                "this account is the server admin (TAO_ADMIN_ACCOUNT_ID) and cannot be deleted",
            ),
            (
                &carol,
                "this account is the file vault (TAO_FILE_VAULT_ACCOUNT_ID) and cannot be deleted",
            ),
        ] {
            let command = json!({ "type": "account.delete", "account_id": target.account_id });
            let event_id = format!("refused-{}", target.device_id);
            assert_eq!(
                admin_event(&router, &alice, &instance, &event_id, command).await,
                (StatusCode::BAD_REQUEST, json!({ "error": error }))
            );
        }
        let nobody = json!({ "type": "account.delete", "account_id": "nobody" });
        assert_eq!(
            admin_event(&router, &alice, &instance, "nobody", nobody).await.0,
            StatusCode::NOT_FOUND
        );

        // The same through the API.
        let route = format!("/v1/server-admin/accounts/{}", dave.account_id);
        assert_eq!(
            call(&router, dave.request("DELETE", &route, "")).await.0,
            StatusCode::FORBIDDEN
        );
        assert_eq!(
            call(&router, with_token("DELETE", &route, SERVER_ADMIN_TOKEN, "")).await,
            (
                StatusCode::OK,
                json!({ "account_id": dave.account_id, "deleted": true })
            )
        );
        assert_eq!(
            call(&router, with_token("DELETE", &route, SERVER_ADMIN_TOKEN, "")).await.0,
            StatusCode::NOT_FOUND
        );
        let own = format!("/v1/server-admin/accounts/{}", alice.account_id);
        assert_eq!(
            call(&router, alice.request("DELETE", &own, "")).await.0,
            StatusCode::BAD_REQUEST
        );
        let _ = std::fs::remove_dir_all(dir);
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn an_account_deletes_itself() {
        let alice = HttpIdentity::new("alice");
        let bob = HttpIdentity::new("bob-phone");
        let newcomer = HttpIdentity::new("bob-phone");
        let router = super::router_with_broker(std::sync::Arc::new(
            Broker::new().with_admin_account_id(Some(&alice.account_id)),
        ));
        register_named(&router, &alice, "Alice").await;
        register_named(&router, &bob, "Bob").await;
        let bob_mac = add_named_device(&router, &bob, "bob-mac", "Bob's Mac").await;
        befriend(&router, &alice, &bob).await;
        send(&router, &alice, alice.message(&bob.account_id, "alice-1", None, None)).await;

        let address = serve(&router).await;
        let live = open_live_socket(&router, address, &bob_mac).await;
        assert_eq!(
            call(&router, bob.request("DELETE", "/v1/accounts/me", "")).await,
            (
                StatusCode::OK,
                json!({ "account_id": bob.account_id, "deleted": true })
            )
        );
        // Bob's other device loses its live socket at once, with a close frame.
        assert_eq!(next_frame_header(live).await, [0x88, 0x00]);

        assert_eq!(
            call(&router, bob_mac.request("GET", "/v1/roster", "")).await.0,
            StatusCode::GONE
        );
        assert_eq!(
            call(&router, bob.request("DELETE", "/v1/accounts/me", "")).await.0,
            StatusCode::GONE
        );
        let reregister = Request::post("/v1/accounts")
            .header("content-type", "application/json")
            .body(Body::from(bob.registration()))
            .unwrap();
        assert_eq!(call(&router, reregister).await.0, StatusCode::GONE);
        let (status, roster) = call(&router, alice.request("GET", "/v1/roster", "")).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(roster["contacts"], json!([]));
        // DELETE /v1/accounts/me lives next to GET /v1/accounts/{account_id}.
        let own = format!("/v1/accounts/{}", alice.account_id);
        assert_eq!(call(&router, alice.request("GET", &own, "")).await.0, StatusCode::OK);
        // New keys are a new account.
        register(&router, &newcomer).await;
        // The admin's own account is part of the configuration.
        let (status, refused) = call(&router, alice.request("DELETE", "/v1/accounts/me", "")).await;
        assert_eq!(status, StatusCode::BAD_REQUEST, "{refused}");
    }

    #[tokio::test]
    async fn the_admin_removes_a_device() {
        unsafe { std::env::set_var("TAO_BOT_MASTER_KEY", encode_b64(&[7u8; 32])) };
        unsafe { std::env::set_var("TAO_ADMIN_TOKEN", SERVER_ADMIN_TOKEN) };
        let alice = HttpIdentity::new("alice");
        let bob = HttpIdentity::new("bob-phone");
        let dir = accounts_dir("devices");
        let path = dir.join("broker.sqlite3");
        let broker = Broker::new_persistent(&path)
            .unwrap()
            .with_admin_account_id(Some(&alice.account_id));
        let bot = broker.create_bot(Some("Echo".to_string())).unwrap();
        let router = super::router_with_broker(std::sync::Arc::new(broker));
        register_named(&router, &alice, "Alice").await;
        add_named_device(&router, &alice, "alice-old", "Old iPad").await;
        register_named(&router, &bob, "Bob").await;
        add_named_device(&router, &bob, "bob-mac", "Bob's Mac").await;
        fcm_token(&router, &bob).await;
        befriend(&router, &alice, &bob).await;
        send(&router, &alice, alice.message(&bob.account_id, "alice-1", None, None)).await;
        let per_device = |table: &str| {
            let sql = format!("SELECT COUNT(*) FROM {table} WHERE account_id = ?1 AND device_id = ?2");
            count(&path, &sql, &[&bob.account_id, "bob-phone"])
        };
        assert_eq!(per_device("device_deliveries"), 1);
        let instance = server_admin_app(&router, &alice).await["instance_id"]
            .as_str()
            .unwrap()
            .to_string();

        let remove = |account_id: &str, device_id: &str| {
            json!({ "type": "device.remove", "account_id": account_id, "device_id": device_id })
        };
        let (status, removed) = admin_event(
            &router,
            &alice,
            &instance,
            "remove-phone",
            remove(&bob.account_id, "bob-phone"),
        )
        .await;
        assert_eq!(status, StatusCode::OK, "{removed}");
        let snapshot = admin_state(&router, &alice, &instance).await;
        assert_eq!(device_ids(&listed(&snapshot, &bob.account_id).unwrap()), ["bob-mac"]);
        for table in ["devices", "device_push_tokens", "device_deliveries", "request_nonces"] {
            assert_eq!(per_device(table), 0, "{table}");
        }
        // The phone is no longer the account's. Bob's Mac is left, so the keys are due
        // (docs/protocol.md "Key rotation"): the phone cannot register again until Bob's account
        // reissues them, and then the old key is refused.
        assert_eq!(
            call(&router, bob.request("GET", "/v1/inbox/bob-phone", "")).await.0,
            StatusCode::NOT_FOUND
        );
        let again = json!({ "device_id": "bob-phone", "label": "Bob's Phone" }).to_string();
        assert_eq!(
            call(&router, bob.request("POST", "/v1/devices", &again)).await,
            (StatusCode::CONFLICT, json!({ "error": "key_rotation_due" }))
        );

        assert_eq!(
            admin_event(&router, &alice, &instance, "mine", remove(&alice.account_id, "alice")).await,
            (
                StatusCode::BAD_REQUEST,
                json!({ "error": "a device cannot remove itself" })
            )
        );
        let (status, old) =
            admin_event(&router, &alice, &instance, "old", remove(&alice.account_id, "alice-old"))
                .await;
        assert_eq!(status, StatusCode::OK, "{old}");
        let echo = listed(&admin_state(&router, &alice, &instance).await, &bot.account_id).unwrap();
        let bot_device = echo["devices"][0]["device_id"].as_str().unwrap().to_string();
        let (status, trusted) = admin_event(
            &router,
            &alice,
            &instance,
            "trusted",
            remove(&bot.account_id, &bot_device),
        )
        .await;
        assert_eq!(status, StatusCode::BAD_REQUEST, "{trusted}");
        let nonsense = json!({ "type": "device.remove", "account_id": bot.account_id });
        assert_eq!(
            admin_event(&router, &alice, &instance, "nonsense", nonsense).await.0,
            StatusCode::BAD_REQUEST
        );

        let route = format!("/v1/server-admin/accounts/{}/devices", bob.account_id);
        assert_eq!(
            call(&router, alice.request("DELETE", &format!("{route}/nothing"), "")).await,
            (
                StatusCode::OK,
                json!({ "account_id": bob.account_id, "device_id": "nothing", "removed": false })
            )
        );
        assert_eq!(
            call(
                &router,
                with_token("DELETE", &format!("{route}/bob-mac"), SERVER_ADMIN_TOKEN, "")
            )
            .await,
            (
                StatusCode::OK,
                json!({ "account_id": bob.account_id, "device_id": "bob-mac", "removed": true })
            )
        );
        assert_eq!(
            call(
                &router,
                with_token(
                    "DELETE",
                    "/v1/server-admin/accounts/nobody/devices/x",
                    SERVER_ADMIN_TOKEN,
                    ""
                )
            )
            .await
            .0,
            StatusCode::NOT_FOUND
        );
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn closing_live_sockets_ends_only_the_removed_ones() {
        use tokio::sync::broadcast::error::TryRecvError;
        let hub = LiveDeliveryHub::default();
        let mut phone = hub.subscribe("bob", "phone");
        let mut mac = hub.subscribe("bob", "mac");
        let mut other = hub.subscribe("carol", "phone");
        hub.close("bob", Some("phone"));
        assert_eq!(phone.try_recv(), Err(TryRecvError::Closed));
        assert_eq!(mac.try_recv(), Err(TryRecvError::Empty));
        assert_eq!(other.try_recv(), Err(TryRecvError::Empty));
        hub.close("bob", None);
        assert_eq!(mac.try_recv(), Err(TryRecvError::Closed));
        assert_eq!(other.try_recv(), Err(TryRecvError::Empty));
    }

    // ---- We, the server's shared chat (docs/protocol.md "We"; tests/test_we.py) ----

    fn join_we(broker: &Broker, people: &[&HttpIdentity]) {
        for person in people {
            broker.add_we_member(&person.account_id).unwrap();
        }
    }

    /// One sealed copy of a We message, as a client sends it: an ordinary signed envelope.
    /// A copy for We: `chat_id` "we" is the sender's and signed (docs/protocol.md "Envelope v2").
    fn we_copy(sender: &HttpIdentity, recipient: &HttpIdentity, message_id: &str) -> Value {
        let mut envelope: MessageEnvelope =
            serde_json::from_str(&sender.message(&recipient.account_id, message_id, None, None))
                .unwrap();
        envelope.chat_id = Some("we".to_string());
        envelope.envelope_signature = sender.sign(&canonical_message(&envelope));
        serde_json::to_value(envelope).unwrap()
    }

    /// Another copy under the same transport id: different bytes, still signed by the sender.
    fn we_copy_changed(sender: &HttpIdentity, recipient: &HttpIdentity, message_id: &str) -> Value {
        let mut envelope: MessageEnvelope =
            serde_json::from_value(we_copy(sender, recipient, message_id)).unwrap();
        envelope.ciphertext = format!("other-{message_id}");
        envelope.envelope_signature = sender.sign(&canonical_message(&envelope));
        serde_json::to_value(envelope).unwrap()
    }

    async fn send_we(
        router: &Router,
        sender: &HttpIdentity,
        copies: Vec<Value>,
    ) -> (StatusCode, Value) {
        let body = json!({ "copies": copies }).to_string();
        call(router, sender.request("POST", "/v1/we/messages", &body)).await
    }

    async fn inbox_of(router: &Router, device: &HttpIdentity) -> Vec<Value> {
        let path = format!("/v1/inbox/{}", device.device_id);
        let (status, body) = call(router, device.request("GET", &path, "")).await;
        assert_eq!(status, StatusCode::OK, "{body}");
        body["messages"]
            .as_array()
            .unwrap()
            .iter()
            .map(|message| message["envelope"].clone())
            .collect()
    }

    fn message_ids(envelopes: &[Value]) -> Vec<String> {
        envelopes
            .iter()
            .map(|envelope| envelope["message_id"].as_str().unwrap().to_string())
            .collect()
    }

    /// The next frame of a live socket, a text frame from the server: unmasked, with a 7-bit,
    /// 16-bit or 64-bit length.
    async fn next_json_frame(stream: std::net::TcpStream) -> Value {
        tokio::task::spawn_blocking(move || {
            use std::io::Read;
            let mut stream = stream;
            let mut header = [0_u8; 2];
            stream.read_exact(&mut header).unwrap();
            assert_eq!(header[0], 0x81, "a text frame");
            let length = match header[1] & 0x7f {
                126 => {
                    let mut length = [0_u8; 2];
                    stream.read_exact(&mut length).unwrap();
                    u16::from_be_bytes(length) as usize
                }
                127 => {
                    let mut length = [0_u8; 8];
                    stream.read_exact(&mut length).unwrap();
                    u64::from_be_bytes(length) as usize
                }
                short => short as usize,
            };
            let mut payload = vec![0_u8; length];
            stream.read_exact(&mut payload).unwrap();
            serde_json::from_slice(&payload).unwrap()
        })
        .await
        .unwrap()
    }

    #[tokio::test]
    async fn only_members_see_who_is_in_we() {
        let alice = HttpIdentity::new("alice");
        let bob = HttpIdentity::new("bob");
        let carol = HttpIdentity::new("carol");
        let broker = std::sync::Arc::new(Broker::new());
        let router = super::router_with_broker(broker.clone());
        register_named(&router, &alice, "Alice").await;
        register_named(&router, &bob, "Bob").await;
        register_named(&router, &carol, "Carol").await;
        join_we(&broker, &[&alice, &bob]);
        assert!(server_info_capabilities(&router).await.contains(&json!("we-chat")));

        let (status, body) = call(&router, bob.request("GET", "/v1/we", "")).await;
        assert_eq!(status, StatusCode::OK, "{body}");
        assert_eq!((&body["chat_id"], &body["member"]), (&json!("we"), &json!(true)));
        assert_eq!(names(&body["members"]), ["Alice", "Bob"]);
        let first = &body["members"][0];
        let alice_key = encode_b64(alice.pair.public_key().as_ref());
        assert_eq!(first["account_id"], alice.account_id);
        assert_eq!(first["signing_public_key"], alice_key);
        assert_eq!(first["encryption_public_key"], alice_key);
        assert!(first["added_at"].as_i64().unwrap() > 100_000_000_000);
        let (_, outsider) = call(&router, carol.request("GET", "/v1/we", "")).await;
        assert_eq!(
            outsider,
            json!({ "chat_id": "we", "member": false, "members": [], "document": null, "admin": null,
                    "manager": false })
        );
        let unsigned = Request::get("/v1/we").body(Body::empty()).unwrap();
        assert_eq!(call(&router, unsigned).await.0, StatusCode::UNAUTHORIZED);
        // The wire keeps its key order (clients and the admin page read it as written).
        let response = router
            .clone()
            .oneshot(bob.request("GET", "/v1/we", ""))
            .await
            .unwrap();
        let raw = axum::body::to_bytes(response.into_body(), usize::MAX).await.unwrap();
        let raw = String::from_utf8(raw.to_vec()).unwrap();
        let positions: Vec<usize> = [
            "chat_id", "member", "members", "account_id", "display_name", "signing_public_key",
            "encryption_public_key", "added_at", "key_bundle",
        ]
        .iter()
        .map(|key| raw.find(&format!("\"{key}\":")).unwrap())
        .collect();
        assert!(positions.windows(2).all(|pair| pair[0] < pair[1]), "{raw}");
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_member_writes_to_everybody_in_we() {
        let alice = HttpIdentity::new("alice");
        let bob = HttpIdentity::new("bob-phone");
        let carol = HttpIdentity::new("carol");
        let path = accounts_dir("we-write").join("broker.sqlite3");
        let broker = std::sync::Arc::new(Broker::new_persistent(&path).unwrap());
        let router = super::router_with_broker(broker.clone());
        register_named(&router, &alice, "Alice").await;
        register_named(&router, &bob, "Bob").await;
        let bob_mac = add_named_device(&router, &bob, "bob-mac", "Bob's Mac").await;
        register_named(&router, &carol, "Carol").await;
        join_we(&broker, &[&alice, &bob]);
        let address = serve(&router).await;
        let live = open_live_socket(&router, address, &alice).await;

        // No subscription between Alice and Bob: being in We is what lets them write.
        let copies = vec![
            we_copy(&bob, &alice, "to-alice"),
            we_copy(&bob, &bob, "to-bob"),
            we_copy(&bob, &carol, "to-carol"),
        ];
        let (status, body) = send_we(&router, &bob, copies.clone()).await;
        assert_eq!(status, StatusCode::OK, "{body}");
        let accepted: Vec<(Value, Value)> = body["accepted"]
            .as_array()
            .unwrap()
            .iter()
            .map(|copy| (copy["message_id"].clone(), copy["recipient_account_id"].clone()))
            .collect();
        assert_eq!(
            accepted,
            [
                (json!("to-alice"), json!(alice.account_id)),
                (json!("to-bob"), json!(bob.account_id)),
            ]
        );
        assert!(
            body["accepted"]
                .as_array()
                .unwrap()
                .iter()
                .all(|copy| copy["server_sequence"].as_i64().unwrap() > 0)
        );
        assert_eq!(
            body["rejected"],
            json!([{
                "message_id": "to-carol",
                "recipient_account_id": carol.account_id,
                "error": "not a member of We"
            }])
        );
        assert_eq!(body["missing_account_ids"], json!([]));

        // Every copy carries the chat it belongs to: live, inbox, history, and the sender's other
        // device.
        let delivered = next_json_frame(live).await;
        assert_eq!(
            (&delivered["message_id"], &delivered["chat_id"]),
            (&json!("to-alice"), &json!("we"))
        );
        let received = inbox_of(&router, &alice).await;
        assert_eq!(message_ids(&received), ["to-alice"]);
        assert_eq!(received[0]["chat_id"], "we");
        let (_, history) = call(&router, alice.request("GET", "/v1/history/alice", "")).await;
        assert_eq!(history["messages"][0]["chat_id"], "we");
        assert_eq!(history["messages"].as_array().unwrap().len(), 1);
        assert_eq!(message_ids(&inbox_of(&router, &bob_mac).await), ["to-bob"]);
        assert!(inbox_of(&router, &bob).await.is_empty());
        assert!(inbox_of(&router, &carol).await.is_empty());

        // The same copies again are stored once; another envelope under a stored id is refused.
        let (_, again) = send_we(&router, &bob, copies[..2].to_vec()).await;
        assert_eq!(again["accepted"], body["accepted"]);
        let (_, conflict) =
            send_we(&router, &bob, vec![we_copy_changed(&bob, &alice, "to-alice")]).await;
        assert_eq!(
            conflict["rejected"],
            json!([{
                "message_id": "to-alice",
                "recipient_account_id": alice.account_id,
                "error": "message id already exists with a different envelope"
            }])
        );
        assert_eq!(conflict["missing_account_ids"], json!([bob.account_id]));
        let stored: Vec<(String, Option<String>)> = rusqlite::Connection::open(&path)
            .unwrap()
            .prepare("SELECT message_id, chat_id FROM encrypted_messages ORDER BY message_id")
            .unwrap()
            .query_map([], |row| Ok((row.get(0)?, row.get(1)?)))
            .unwrap()
            .collect::<Result<_, _>>()
            .unwrap();
        assert_eq!(
            stored,
            [
                ("to-alice".to_string(), Some("we".to_string())),
                ("to-bob".to_string(), Some("we".to_string())),
            ]
        );
    }

    #[tokio::test]
    async fn we_refuses_what_is_not_a_members_message() {
        let alice = HttpIdentity::new("alice");
        let bob = HttpIdentity::new("bob");
        let carol = HttpIdentity::new("carol");
        let broker = std::sync::Arc::new(Broker::new());
        let router = super::router_with_broker(broker.clone());
        register_named(&router, &alice, "Alice").await;
        register_named(&router, &bob, "Bob").await;
        register_named(&router, &carol, "Carol").await;
        join_we(&broker, &[&alice, &bob]);

        assert_eq!(
            send_we(&router, &carol, vec![we_copy(&carol, &alice, "outsider")]).await,
            (
                StatusCode::FORBIDDEN,
                json!({ "error": "only members of We can write to it" })
            )
        );
        assert_eq!(send_we(&router, &bob, vec![]).await.0, StatusCode::BAD_REQUEST);
        let forged = send_we(&router, &bob, vec![we_copy(&alice, &bob, "forged")]).await;
        assert_eq!(forged.0, StatusCode::BAD_REQUEST);
        let twice = vec![we_copy(&bob, &alice, "one"), we_copy(&bob, &alice, "two")];
        assert_eq!(send_we(&router, &bob, twice).await.0, StatusCode::BAD_REQUEST);
        let mut tampered = we_copy(&bob, &alice, "tampered");
        tampered["ciphertext"] = json!("something else entirely");
        assert_eq!(
            send_we(&router, &bob, vec![tampered]).await.0,
            StatusCode::UNAUTHORIZED
        );

        // Leaving We takes effect at once: no more copies for Bob, and he cannot write to it.
        broker.remove_we_member(&bob.account_id).unwrap();
        let (status, refused) = send_we(&router, &alice, vec![we_copy(&alice, &bob, "late")]).await;
        assert_eq!(status, StatusCode::OK, "{refused}");
        assert_eq!(refused["accepted"], json!([]));
        assert_eq!(refused["rejected"][0]["error"], "not a member of We");
        assert_eq!(
            send_we(&router, &bob, vec![we_copy(&bob, &alice, "from-bob")]).await.0,
            StatusCode::FORBIDDEN
        );
        let (_, seen) = call(&router, bob.request("GET", "/v1/we", "")).await;
        assert_eq!(seen["member"], false);
    }

    #[tokio::test]
    async fn a_direct_message_never_claims_to_be_in_we() {
        let alice = HttpIdentity::new("alice");
        let bob = HttpIdentity::new("bob");
        let broker = std::sync::Arc::new(Broker::new());
        let router = super::router_with_broker(broker.clone());
        register_named(&router, &alice, "Alice").await;
        register_named(&router, &bob, "Bob").await;
        accept_each_other(&router, &alice, &bob).await;
        // docs/protocol.md "Envelope v2": the chat is signed, so a direct route refuses a copy that
        // names We, and the copy has no other route than We.
        let direct = we_copy(&alice, &bob, "direct");
        let (status, error) =
            call(&router, alice.request("POST", "/v1/messages", &direct.to_string())).await;
        assert_eq!(
            (status, error),
            (StatusCode::BAD_REQUEST, json!({ "error": "chat_id_mismatch" }))
        );
        // Stripping the chat breaks the signature.
        let mut stripped = direct.clone();
        stripped.as_object_mut().unwrap().remove("chat_id");
        let (status, _) =
            call(&router, alice.request("POST", "/v1/messages", &stripped.to_string())).await;
        assert_eq!(status, StatusCode::UNAUTHORIZED);
        let direct: Value =
            serde_json::from_str(&alice.message(&bob.account_id, "direct", None, None)).unwrap();
        send(&router, &alice, direct.to_string()).await;
        let received = inbox_of(&router, &bob).await;
        assert_eq!(message_ids(&received), ["direct"]);
        assert!(received[0].get("chat_id").is_none(), "{}", received[0]);
        // Nor can a We copy be sent again as a direct message, nor a direct one go to We.
        join_we(&broker, &[&alice, &bob]);
        let copy = we_copy(&alice, &bob, "copy");
        assert_eq!(send_we(&router, &alice, vec![copy.clone()]).await.0, StatusCode::OK);
        let replay = call(&router, alice.request("POST", "/v1/messages", &copy.to_string())).await;
        assert_eq!(replay.0, StatusCode::BAD_REQUEST);
        let plain: Value =
            serde_json::from_str(&alice.message(&bob.account_id, "plain", None, None)).unwrap();
        let (status, error) = send_we(&router, &alice, vec![plain]).await;
        assert_eq!(
            (status, error),
            (StatusCode::BAD_REQUEST, json!({ "error": "chat_id_mismatch" }))
        );
    }

    #[tokio::test]
    async fn we_copies_are_announced_as_we() {
        let (_google, fcm, mut sent) = crate::fcm::fake::start(3599).await;
        let broker = std::sync::Arc::new(Broker::new());
        let router =
            super::router_with_services(
                broker.clone(),
                None,
                Some(std::sync::Arc::new(fcm)),
                None,
                None,
                None,
            );
        let alice = HttpIdentity::new("alice");
        let bob = HttpIdentity::new("bob");
        register(&router, &alice).await;
        register(&router, &bob).await;
        join_we(&broker, &[&alice, &bob]);
        fcm_token(&router, &bob).await;
        let (status, body) = send_we(
            &router,
            &alice,
            vec![we_copy(&alice, &bob, "hello"), we_copy(&alice, &alice, "mine")],
        )
        .await;
        assert_eq!(status, StatusCode::OK, "{body}");

        // Bob's copy wakes his phone as a We message; Alice's own copy wakes nobody.
        let pushed = tokio::time::timeout(Duration::from_secs(10), sent.recv())
            .await
            .expect("a push within 10 s")
            .expect("push");
        assert_eq!(
            pushed["message"],
            json!({
                "token": "fcm-registration-token",
                "data": {
                    "kind": "message",
                    "notification_sound": "family",
                    "sender_account_id": alice.account_id,
                    "message_id": "hello",
                    "chat_id": "we"
                },
                "android": {"priority": "HIGH", "ttl": "14400s", "collapse_key": "taos-we"}
            })
        );
        assert!(
            tokio::time::timeout(Duration::from_millis(300), sent.recv())
                .await
                .is_err(),
            "nothing else is pushed"
        );
    }

    // ---- Deleting messages (docs/protocol.md "Deleting Messages") ----

    /// An envelope as `message` writes it, with the unsigned deletion keys beside it.
    fn keyed(envelope: String, client_message_id: Option<&str>, target: Option<&str>) -> String {
        let mut envelope: Value = serde_json::from_str(&envelope).unwrap();
        if let Some(id) = client_message_id {
            envelope["client_message_id"] = json!(id);
        }
        if let Some(id) = target {
            envelope["target_client_message_id"] = json!(id);
        }
        envelope.to_string()
    }

    async fn delete_messages(
        router: &Router,
        signer: &HttpIdentity,
        body: Value,
    ) -> (StatusCode, Value) {
        let body = body.to_string();
        call(router, signer.request("POST", "/v1/messages/delete", &body)).await
    }

    fn deleted(messages: &[&str], files: &[&str], refused: &[&str]) -> Value {
        json!({
            "deleted_message_ids": messages,
            "deleted_file_ids": files,
            "refused_client_message_ids": refused
        })
    }

    /// A reply's envelope: the `thread_root_id` deletion key beside the others.
    fn in_thread(envelope: String, thread_root_id: &str) -> String {
        let mut envelope: Value = serde_json::from_str(&envelope).unwrap();
        envelope["thread_root_id"] = json!(thread_root_id);
        envelope.to_string()
    }

    fn stored_thread_root(path: &std::path::Path, message_id: &str) -> Option<String> {
        rusqlite::Connection::open(path)
            .unwrap()
            .query_row(
                "SELECT thread_root_id FROM encrypted_messages WHERE message_id = ?1",
                [message_id],
                |row| row.get(0),
            )
            .unwrap()
    }

    /// The deletion keys stored with an envelope.
    fn stored_keys(path: &std::path::Path, message_id: &str) -> (Option<String>, Option<String>) {
        rusqlite::Connection::open(path)
            .unwrap()
            .query_row(
                "SELECT client_message_id, target_client_message_id FROM encrypted_messages
                 WHERE message_id = ?1",
                [message_id],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .unwrap()
    }

    fn file_blob(
        path: &std::path::Path,
        owner: &HttpIdentity,
        folder: &str,
        file_id: &str,
    ) -> std::path::PathBuf {
        path.parent()
            .unwrap()
            .join("files")
            .join(&owner.account_id)
            .join(folder)
            .join(format!("{file_id}.enc"))
    }

    async fn read_file(router: &Router, reader: &HttpIdentity, file_id: &str) -> StatusCode {
        let path = format!("/v1/files/{file_id}");
        call_raw(router, reader.request("GET", &path, "")).await
    }

    async fn call_raw(router: &Router, request: Request<Body>) -> StatusCode {
        router
            .clone()
            .oneshot(request)
            .await
            .expect("response")
            .status()
    }

    /// A live location's update as `message` writes it: the target and the `supersede` hint.
    fn superseding(envelope: String, target: &str, supersede: Option<&str>) -> String {
        let mut envelope: Value = serde_json::from_str(&keyed(envelope, None, Some(target))).unwrap();
        if let Some(supersede) = supersede {
            envelope["supersede"] = json!(supersede);
        }
        envelope.to_string()
    }

    fn stored_ids(path: &std::path::Path) -> Vec<String> {
        let db = rusqlite::Connection::open(path).unwrap();
        let mut statement = db
            .prepare("SELECT message_id FROM encrypted_messages ORDER BY server_sequence")
            .unwrap();
        statement
            .query_map([], |row| row.get(0))
            .unwrap()
            .map(Result::unwrap)
            .collect()
    }

    #[tokio::test]
    async fn a_live_location_update_supersedes_the_earlier_ones_of_its_share() {
        // docs/protocol.md "Messages", `supersede`, and "Live locations".
        let path = accounts_dir("supersede").join("broker.sqlite3");
        let router =
            super::router_with_broker(std::sync::Arc::new(Broker::new_persistent(&path).unwrap()));
        let alice = HttpIdentity::new("alice");
        let bob = HttpIdentity::new("bob");
        let carol = HttpIdentity::new("carol");
        for identity in [&alice, &bob, &carol] {
            register(&router, identity).await;
        }
        befriend(&router, &alice, &bob).await;
        befriend(&router, &alice, &carol).await;
        assert!(server_info_capabilities(&router).await.contains(&json!("supersede")));

        // Only "location", and only with the message it is about.
        let quiet = Some(PushBehavior::Suppress);
        for (supersede, target, error) in [
            ("other", Some("live-1"), "supersede must be \"location\""),
            ("location", None, "supersede needs a target_client_message_id"),
        ] {
            let mut envelope: Value = serde_json::from_str(&keyed(
                alice.message(&bob.account_id, "bad", quiet.clone(), None),
                None,
                target,
            ))
            .unwrap();
            envelope["supersede"] = json!(supersede);
            let body = envelope.to_string();
            let (status, body) = call(&router, alice.request("POST", "/v1/messages", &body)).await;
            assert_eq!(status, StatusCode::BAD_REQUEST);
            assert_eq!(body, json!({ "error": error }));
        }

        let start = keyed(alice.message(&bob.account_id, "start", None, None), Some("live-1"), None);
        send(&router, &alice, start).await;
        let update = |id: &str, to: &HttpIdentity, target: &str| {
            superseding(alice.message(&to.account_id, id, quiet.clone(), None), target, Some("location"))
        };
        send(&router, &alice, update("u1", &bob, "live-1")).await;
        // A reaction to the live message and another share's update stay.
        let reaction = superseding(alice.message(&bob.account_id, "react", quiet.clone(), None), "live-1", None);
        send(&router, &alice, reaction).await;
        send(&router, &alice, update("other-1", &bob, "live-2")).await;
        // The same share's updates to someone else are another chat's.
        send(&router, &alice, update("carol-1", &carol, "live-1")).await;
        send(&router, &alice, update("u2", &bob, "live-1")).await;
        // Bob cannot take Alice's updates by naming her message.
        send(&router, &bob, superseding(bob.message(&alice.account_id, "bob-1", quiet.clone(), None), "live-1", Some("location"))).await;
        send(&router, &alice, update("u3", &bob, "live-1")).await;
        assert_eq!(
            stored_ids(&path),
            ["start", "react", "other-1", "carol-1", "bob-1", "u3"],
            "u1 and u2 went"
        );
        // A retry of the newest one is the same envelope, and takes nothing more.
        send(&router, &alice, update("u3", &bob, "live-1")).await;
        // The stop carries no hint: the last update stays beside it.
        let stop = superseding(alice.message(&bob.account_id, "stop", quiet.clone(), None), "live-1", None);
        send(&router, &alice, stop).await;
        assert_eq!(
            stored_ids(&path),
            ["start", "react", "other-1", "carol-1", "bob-1", "u3", "stop"]
        );

        // Bob was offline: his inbox holds the newest update only, its deliveries went with the rest.
        let inbox: Vec<String> = inbox_of(&router, &bob)
            .await
            .iter()
            .map(|envelope| envelope["message_id"].as_str().unwrap().to_string())
            .collect();
        assert_eq!(inbox, ["start", "react", "other-1", "u3", "stop"]);
        // The hint is never handed out.
        assert!(inbox_of(&router, &bob).await.iter().all(|envelope| envelope.get("supersede").is_none()));

        // Deleting the live message takes its last update and its stop with it.
        let (status, body) = delete_messages(
            &router,
            &alice,
            json!({ "peer_account_id": bob.account_id, "client_message_ids": ["live-1"] }),
        )
        .await;
        assert_eq!(status, StatusCode::OK, "{body}");
        assert_eq!(body, deleted(&["start", "react", "bob-1", "u3", "stop"], &[], &[]));
    }

    #[tokio::test]
    async fn deletion_keys_are_checked_stored_and_never_handed_out() {
        // SAFETY: every test that sets it sets the same value.
        unsafe { std::env::set_var("TAO_ADMIN_TOKEN", SERVER_ADMIN_TOKEN) };
        let path = accounts_dir("deletion-keys").join("broker.sqlite3");
        let router =
            super::router_with_broker(std::sync::Arc::new(Broker::new_persistent(&path).unwrap()));
        let alice = HttpIdentity::new("alice");
        let bob = HttpIdentity::new("bob");
        register(&router, &alice).await;
        register(&router, &bob).await;
        befriend(&router, &alice, &bob).await;

        let longest = "A-z.0_9:".repeat(16);
        for bad in ["", "with space", "a/b", "é", &format!("{longest}x")] {
            for key in [
                "client_message_id",
                "target_client_message_id",
                "thread_root_id",
            ] {
                let mut envelope: Value =
                    serde_json::from_str(&alice.message(&bob.account_id, "bad", None, None))
                        .unwrap();
                envelope[key] = json!(bad);
                let body = envelope.to_string();
                let (status, body) =
                    call(&router, alice.request("POST", "/v1/messages", &body)).await;
                assert_eq!(status, StatusCode::BAD_REQUEST, "{bad:?}");
                assert_eq!(
                    body,
                    json!({ "error": format!("{key} must be 1 to 128 characters of [A-Za-z0-9._:-]") })
                );
            }
        }

        // Every envelope route takes them: direct, Saved Messages, delegated, admin send.
        let message = alice.message(&bob.account_id, "m1", None, None);
        send(&router, &alice, keyed(message, Some(&longest), None)).await;
        let reaction = bob.message(&alice.account_id, "r1", Some(PushBehavior::Suppress), None);
        send(&router, &bob, keyed(reaction, None, Some(&longest))).await;
        let saved = alice.delegated_envelope(&alice.account_id, &alice.account_id, "saved");
        let saved = keyed(saved, Some("saved-1"), None);
        let (status, body) =
            call(&router, alice.request("POST", "/v1/saved-messages", &saved)).await;
        assert_eq!(status, StatusCode::OK, "{body}");
        let grant = json!({ "scope": "self-sync" }).to_string();
        let grant_path = format!("/v1/delegations/{}", bob.account_id);
        let (status, body) = call(&router, alice.request("PUT", &grant_path, &grant)).await;
        assert_eq!(status, StatusCode::OK, "{body}");
        let delegated = bob.delegated_envelope(&alice.account_id, &alice.account_id, "delegated");
        let delegated = keyed(delegated, Some("delegated-1"), None);
        let (status, body) = call(
            &router,
            bob.request("POST", "/v1/delegated-messages", &delegated),
        )
        .await;
        assert_eq!(status, StatusCode::OK, "{body}");
        let admin = keyed(
            alice.message(&bob.account_id, "admin", None, None),
            Some("admin-1"),
            None,
        );
        let request = with_token(
            "POST",
            "/v1/admin/messages/send",
            SERVER_ADMIN_TOKEN,
            &admin,
        );
        let (status, body) = call(&router, request).await;
        assert_eq!(status, StatusCode::OK, "{body}");
        // A retry that adds or changes the keys is the same message; the first keys stay.
        let retry = keyed(
            alice.message(&bob.account_id, "m1", None, None),
            Some("other"),
            None,
        );
        send(&router, &alice, retry).await;
        send(
            &router,
            &alice,
            alice.message(&bob.account_id, "m1", None, None),
        )
        .await;
        assert_eq!(stored_keys(&path, "m1"), (Some(longest.clone()), None));
        assert_eq!(stored_keys(&path, "r1"), (None, Some(longest.clone())));
        assert_eq!(
            stored_keys(&path, "saved"),
            (Some("saved-1".to_string()), None)
        );
        assert_eq!(
            stored_keys(&path, "delegated"),
            (Some("delegated-1".to_string()), None)
        );
        assert_eq!(
            stored_keys(&path, "admin"),
            (Some("admin-1".to_string()), None)
        );
        // A thread reply also names its root.
        let reply = keyed(
            bob.message(&alice.account_id, "reply", None, None),
            Some("reply-1"),
            None,
        );
        send(&router, &bob, in_thread(reply, &longest)).await;
        assert_eq!(stored_thread_root(&path, "reply"), Some(longest.clone()));
        assert_eq!(stored_thread_root(&path, "m1"), None);

        // No read hands them out.
        let mut envelopes = inbox_of(&router, &bob).await;
        envelopes.extend(inbox_of(&router, &alice).await);
        let (_, history) = call(&router, alice.request("GET", "/v1/history/alice", "")).await;
        envelopes.extend(history["messages"].as_array().unwrap().iter().cloned());
        let admin_path = format!(
            "/v1/admin/messages?account_a={}&account_b={}",
            alice.account_id, bob.account_id
        );
        let request = with_token("GET", &admin_path, SERVER_ADMIN_TOKEN, "");
        let (status, listed) = call(&router, request).await;
        assert_eq!(status, StatusCode::OK, "{listed}");
        envelopes.extend(
            listed["messages"]
                .as_array()
                .unwrap()
                .iter()
                .map(|message| message["envelope"].clone()),
        );
        let mut seen = message_ids(&envelopes);
        seen.sort();
        seen.dedup();
        assert_eq!(seen, ["admin", "delegated", "m1", "r1", "reply", "saved"]);
        for envelope in &envelopes {
            assert!(envelope.get("client_message_id").is_none(), "{envelope}");
            assert!(
                envelope.get("target_client_message_id").is_none(),
                "{envelope}"
            );
            assert!(envelope.get("thread_root_id").is_none(), "{envelope}");
        }
    }

    #[tokio::test]
    async fn either_side_deletes_a_direct_message_for_both() {
        let path = accounts_dir("delete-direct").join("broker.sqlite3");
        let router =
            super::router_with_broker(std::sync::Arc::new(Broker::new_persistent(&path).unwrap()));
        let alice = HttpIdentity::new("alice-mac");
        let bob = HttpIdentity::new("bob-phone");
        let carol = HttpIdentity::new("carol");
        for identity in [&alice, &bob, &carol] {
            register(&router, identity).await;
        }
        let bob_mac = add_named_device(&router, &bob, "bob-mac", "Bob's Mac").await;
        befriend(&router, &alice, &bob).await;
        befriend(&router, &alice, &carol).await;
        assert!(
            server_info_capabilities(&router)
                .await
                .contains(&json!("message-delete"))
        );

        // Alice's message, her self-sync copy, Bob's reaction and his self-sync copy all name c-1.
        let to_bob = alice.message(&bob.account_id, "m1", None, None);
        send(&router, &alice, keyed(to_bob, Some("c-1"), None)).await;
        let own = alice.message(&alice.account_id, "m1-sync", None, None);
        send(&router, &alice, keyed(own, Some("c-1"), None)).await;
        let reaction = bob.message(&alice.account_id, "r1", Some(PushBehavior::Suppress), None);
        send(&router, &bob, keyed(reaction, None, Some("c-1"))).await;
        let own = bob_mac.message(
            &bob.account_id,
            "r1-sync",
            Some(PushBehavior::Suppress),
            None,
        );
        send(&router, &bob_mac, keyed(own, None, Some("c-1"))).await;
        let reply = bob.message(&alice.account_id, "m2", None, None);
        send(&router, &bob, keyed(reply, Some("c-2"), None)).await;
        // Another chat, even under the same id, and a message from before schema 22.
        let to_carol = alice.message(&carol.account_id, "to-carol", None, None);
        send(&router, &alice, keyed(to_carol, Some("c-1"), None)).await;
        send(
            &router,
            &alice,
            alice.message(&bob.account_id, "legacy", None, None),
        )
        .await;
        send(
            &router,
            &alice,
            alice.message(&alice.account_id, "legacy-sync", None, None),
        )
        .await;
        let file = upload(&router, &alice, &bob, &[1; 32]).await;
        let carols_file = upload(&router, &alice, &carol, &[2; 32]).await;
        assert!(file_blob(&path, &alice, "chat", &file).exists());

        // Bob deletes Alice's message: every copy and the reaction go, on both sides.
        let request = json!({
            "peer_account_id": alice.account_id,
            "client_message_ids": ["c-1", "c-1"],
            "message_ids": ["legacy", "legacy-sync", "to-carol"],
            "file_ids": [file, carols_file]
        });
        let (status, body) = delete_messages(&router, &bob, request.clone()).await;
        assert_eq!(status, StatusCode::OK, "{body}");
        assert_eq!(
            body,
            deleted(&["m1", "m1-sync", "r1", "r1-sync", "legacy"], &[&file], &[])
        );
        // Alice's own copy of the old message is not Bob's to reach; the chat with Carol is not his.
        let mut kept: Vec<String> = ["m2", "to-carol", "legacy-sync"].map(String::from).to_vec();
        kept.sort();
        let mut left = rusqlite::Connection::open(&path)
            .unwrap()
            .prepare("SELECT message_id FROM encrypted_messages ORDER BY message_id")
            .unwrap()
            .query_map([], |row| row.get::<_, String>(0))
            .unwrap()
            .collect::<Result<Vec<_>, _>>()
            .unwrap();
        left.sort();
        assert_eq!(left, kept);
        assert_eq!(
            count(
                &path,
                "SELECT COUNT(*) FROM device_deliveries WHERE message_id IN ('m1', 'r1', 'r1-sync', 'legacy')",
                &[]
            ),
            0
        );
        assert!(inbox_of(&router, &bob).await.is_empty());
        assert!(inbox_of(&router, &bob_mac).await.is_empty());
        assert_eq!(message_ids(&inbox_of(&router, &alice).await), ["m2"]);
        assert_eq!(
            read_file(&router, &alice, &file).await,
            StatusCode::NOT_FOUND
        );
        assert_eq!(read_file(&router, &bob, &file).await, StatusCode::NOT_FOUND);
        assert!(!file_blob(&path, &alice, "chat", &file).exists());
        assert_eq!(
            read_file(&router, &alice, &carols_file).await,
            StatusCode::OK
        );
        assert_eq!(
            count(
                &path,
                "SELECT COUNT(*) FROM encrypted_files WHERE file_id = ?1",
                &[&file]
            ),
            0
        );

        // What is gone deletes nothing; Alice deletes Bob's message just as well.
        let (status, body) = delete_messages(&router, &bob, request).await;
        assert_eq!((status, body), (StatusCode::OK, deleted(&[], &[], &[])));
        let request = json!({ "peer_account_id": bob.account_id, "client_message_ids": ["c-2"] });
        let (status, body) = delete_messages(&router, &alice, request).await;
        assert_eq!((status, body), (StatusCode::OK, deleted(&["m2"], &[], &[])));

        // Saved Messages: the owner's own chat.
        let saved = alice.delegated_envelope(&alice.account_id, &alice.account_id, "saved");
        let saved = keyed(saved, Some("s-1"), None);
        let (status, body) =
            call(&router, alice.request("POST", "/v1/saved-messages", &saved)).await;
        assert_eq!(status, StatusCode::OK, "{body}");
        let kept_file = upload(&router, &alice, &alice, &[3; 32]).await;
        assert!(file_blob(&path, &alice, "saved", &kept_file).exists());
        let request = json!({
            "peer_account_id": alice.account_id,
            "client_message_ids": ["s-1"],
            "file_ids": [kept_file]
        });
        let (status, body) = delete_messages(&router, &bob, request.clone()).await;
        assert_eq!(
            (status, body),
            (StatusCode::OK, deleted(&[], &[], &[])),
            "not Bob's"
        );
        let (status, body) = delete_messages(&router, &alice, request).await;
        assert_eq!(
            (status, body),
            (StatusCode::OK, deleted(&["saved"], &[&kept_file], &[]))
        );
        assert!(!file_blob(&path, &alice, "saved", &kept_file).exists());

        // A malformed request.
        let peer = alice.account_id.as_str();
        let too_many: Vec<String> = (0..501).map(|n| format!("id-{n}")).collect();
        for (request, error) in [
            (
                json!({ "client_message_ids": ["c-1"] }),
                "name the chat with either peer_account_id or chat_id \"we\"",
            ),
            (
                json!({ "peer_account_id": peer, "chat_id": "we", "client_message_ids": ["c-1"] }),
                "name the chat with either peer_account_id or chat_id \"we\"",
            ),
            (
                json!({ "chat_id": "others", "client_message_ids": ["c-1"] }),
                "chat_id must be \"we\" or a group's id",
            ),
            (
                json!({ "peer_account_id": peer }),
                "name at least one message or file to delete",
            ),
            (
                json!({ "peer_account_id": peer, "message_ids": too_many }),
                "message_ids takes at most 500 ids",
            ),
            (
                json!({ "peer_account_id": peer, "client_message_ids": ["not a key"] }),
                "client_message_ids must be 1 to 128 characters of [A-Za-z0-9._:-]",
            ),
            (
                json!({ "peer_account_id": peer, "message_ids": [""] }),
                "message_ids must be 1-200 characters",
            ),
            (
                json!({ "peer_account_id": peer, "file_ids": ["ABCDEF"] }),
                "file_ids must be 32 lowercase hex digits",
            ),
        ] {
            let (status, body) = delete_messages(&router, &bob, request.clone()).await;
            assert_eq!(status, StatusCode::BAD_REQUEST, "{request}");
            assert_eq!(body, json!({ "error": error }), "{request}");
        }
        let (status, _) = call(&router, bob.request("POST", "/v1/messages/delete", "[]")).await;
        assert_eq!(status, StatusCode::BAD_REQUEST);
        let unsigned = Request::post("/v1/messages/delete")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({ "peer_account_id": peer, "message_ids": ["m"] }).to_string(),
            ))
            .unwrap();
        assert_eq!(call(&router, unsigned).await.0, StatusCode::UNAUTHORIZED);
    }

    #[tokio::test]
    async fn in_we_a_member_deletes_only_what_they_wrote() {
        let path = accounts_dir("delete-we").join("broker.sqlite3");
        let broker = std::sync::Arc::new(Broker::new_persistent(&path).unwrap());
        let router = super::router_with_broker(broker.clone());
        let alice = HttpIdentity::new("alice");
        let bob = HttpIdentity::new("bob");
        let carol = HttpIdentity::new("carol");
        let dave = HttpIdentity::new("dave");
        for (identity, name) in [
            (&alice, "Alice"),
            (&bob, "Bob"),
            (&carol, "Carol"),
            (&dave, "Dave"),
        ] {
            register_named(&router, identity, name).await;
        }
        join_we(&broker, &[&alice, &bob, &carol]);
        assert!(
            server_info_capabilities(&router)
                .await
                .contains(&json!("we-files"))
        );

        // A We file is uploaded once, for the chat; any member reads it.
        let we_file =
            |data: &[u8]| json!({ "chat_id": "we", "ciphertext": encode_b64(data) }).to_string();
        let (status, stored) = call(
            &router,
            alice.request("POST", "/v1/files", &we_file(&[4; 32])),
        )
        .await;
        assert_eq!(status, StatusCode::OK, "{stored}");
        let file = stored["file_id"].as_str().unwrap().to_string();
        assert!(file_blob(&path, &alice, "we", &file).exists());
        assert_eq!(
            count(
                &path,
                "SELECT COUNT(*) FROM encrypted_files WHERE file_id = ?1 AND recipient_account_id = ?2 AND chat_id = 'we'",
                &[&file, &alice.account_id]
            ),
            1
        );
        assert_eq!(read_file(&router, &bob, &file).await, StatusCode::OK);
        assert_eq!(
            read_file(&router, &dave, &file).await,
            StatusCode::NOT_FOUND
        );
        let (status, body) = call(
            &router,
            dave.request("POST", "/v1/files", &we_file(&[4; 32])),
        )
        .await;
        assert_eq!(status, StatusCode::FORBIDDEN);
        assert_eq!(
            body,
            json!({ "error": "only members of We can write to it" })
        );
        for body in [
            json!({ "chat_id": "we", "recipient_account_id": bob.account_id, "ciphertext": encode_b64(&[4; 32]) }),
            json!({ "chat_id": "others", "ciphertext": encode_b64(&[4; 32]) }),
            json!({ "ciphertext": encode_b64(&[4; 32]) }),
        ] {
            let (status, body) = call(
                &router,
                alice.request("POST", "/v1/files", &body.to_string()),
            )
            .await;
            assert_eq!(status, StatusCode::BAD_REQUEST);
            assert_eq!(
                body,
                json!({ "error": "name the file's recipient_account_id, chat_id \"we\" or a group's id" })
            );
        }

        // Alice's message (a copy each), Bob's reaction to it, and Bob's own message.
        let copies =
            |sender: &HttpIdentity, prefix: &str, client: Option<&str>, target: Option<&str>| {
                [&alice, &bob, &carol]
                    .map(|recipient| {
                        let id = format!("{prefix}-{}", recipient.device_id);
                        let envelope = we_copy(sender, recipient, &id).to_string();
                        serde_json::from_str::<Value>(&keyed(envelope, client, target)).unwrap()
                    })
                    .to_vec()
            };
        for (sender, batch) in [
            (&alice, copies(&alice, "w1", Some("w-1"), None)),
            (&bob, copies(&bob, "r1", None, Some("w-1"))),
            (&bob, copies(&bob, "w2", Some("w-2"), None)),
        ] {
            let (status, body) = send_we(&router, sender, batch).await;
            assert_eq!(status, StatusCode::OK, "{body}");
            assert_eq!(body["accepted"].as_array().unwrap().len(), 3, "{body}");
        }
        assert_eq!(
            count(
                &path,
                "SELECT COUNT(*) FROM encrypted_messages WHERE client_message_id = 'w-1' AND chat_id = 'we'",
                &[]
            ),
            3
        );

        // Bob may not delete Alice's message, nor reach a We copy through a direct chat.
        let request =
            json!({ "chat_id": "we", "client_message_ids": ["w-1"], "message_ids": ["w1-bob"] });
        let (status, body) = delete_messages(&router, &bob, request).await;
        assert_eq!(
            (status, body),
            (StatusCode::OK, deleted(&[], &[], &["w-1"]))
        );
        let request = json!({ "peer_account_id": bob.account_id, "client_message_ids": ["w-1", "w-2"], "message_ids": ["w2-alice"], "file_ids": [file] });
        let (status, body) = delete_messages(&router, &alice, request).await;
        assert_eq!((status, body), (StatusCode::OK, deleted(&[], &[], &[])));
        let request = json!({ "chat_id": "we", "client_message_ids": ["w-1"] });
        let (status, body) = delete_messages(&router, &dave, request).await;
        assert_eq!(status, StatusCode::FORBIDDEN);
        assert_eq!(
            body,
            json!({ "error": "only members of We can write to it" })
        );

        // Alice deletes hers with everyone's reactions to it; Bob's message stays his.
        let request = json!({
            "chat_id": "we",
            "client_message_ids": ["w-1", "w-2"],
            "message_ids": ["w2-alice"],
            "file_ids": [file]
        });
        let (status, body) = delete_messages(&router, &alice, request.clone()).await;
        assert_eq!(status, StatusCode::OK, "{body}");
        assert_eq!(
            body,
            deleted(
                &[
                    "w1-alice", "w1-bob", "w1-carol", "r1-alice", "r1-bob", "r1-carol"
                ],
                &[&file],
                &["w-2"]
            )
        );
        assert_eq!(message_ids(&inbox_of(&router, &carol).await), ["w2-carol"]);
        assert_eq!(read_file(&router, &bob, &file).await, StatusCode::NOT_FOUND);
        assert!(!file_blob(&path, &alice, "we", &file).exists());
        let (status, body) = delete_messages(&router, &alice, request).await;
        assert_eq!(
            (status, body),
            (StatusCode::OK, deleted(&[], &[], &["w-2"]))
        );
        let request = json!({ "chat_id": "we", "client_message_ids": ["w-2"] });
        let (status, body) = delete_messages(&router, &bob, request).await;
        assert_eq!(
            (status, body),
            (
                StatusCode::OK,
                deleted(&["w2-alice", "w2-bob", "w2-carol"], &[], &[])
            )
        );

        // A member the admin removes no longer reads We files; the uploader always does.
        let (_, stored) = call(
            &router,
            alice.request("POST", "/v1/files", &we_file(&[5; 32])),
        )
        .await;
        let file = stored["file_id"].as_str().unwrap().to_string();
        assert_eq!(read_file(&router, &carol, &file).await, StatusCode::OK);
        broker.remove_we_member(&carol.account_id).unwrap();
        broker.remove_we_member(&alice.account_id).unwrap();
        assert_eq!(
            read_file(&router, &carol, &file).await,
            StatusCode::NOT_FOUND
        );
        assert_eq!(read_file(&router, &alice, &file).await, StatusCode::OK);
        assert_eq!(read_file(&router, &bob, &file).await, StatusCode::OK);
        // Deleting the uploader's account takes its We files along.
        broker.delete_account(&alice.account_id, crate::store::WipeBy::Admin, None).unwrap();
        assert_eq!(read_file(&router, &bob, &file).await, StatusCode::NOT_FOUND);
        assert!(
            !file_blob(&path, &alice, "we", &file)
                .parent()
                .unwrap()
                .exists()
        );
    }

    #[tokio::test]
    async fn a_bot_deletes_in_its_chats_and_sends_the_tombstone_itself() {
        // SAFETY: every test that sets it sets the same value.
        unsafe { std::env::set_var("TAO_BOT_MASTER_KEY", encode_b64(&[7u8; 32])) };
        let path = accounts_dir("delete-bot").join("broker.sqlite3");
        let broker = std::sync::Arc::new(Broker::new_persistent(&path).unwrap());
        let bot = broker.create_bot(Some("Deleter".to_string())).unwrap();
        let router = super::router_with_broker(broker);
        // Alice's encryption key is one this test opens, to read what the bot sends her.
        let alice = HttpIdentity::new("alice");
        let x_secret = [5_u8; 32];
        let x_public = x25519_dalek::PublicKey::from(&x25519_dalek::StaticSecret::from(x_secret));
        let mut registration = AccountRegistration {
            display_name: None,
            signing_public_key: encode_b64(alice.pair.public_key().as_ref()),
            encryption_public_key: encode_b64(x_public.as_bytes()),
            key_bundle_signature: String::new(),
            key_bundle: None,
            invite_code: None,
        };
        registration.key_bundle_signature = alice.sign(&canonical_key_bundle(&registration));
        let request = Request::post("/v1/accounts")
            .header("content-type", "application/json")
            .body(Body::from(serde_json::to_string(&registration).unwrap()))
            .unwrap();
        assert_eq!(call(&router, request).await.0, StatusCode::OK);
        add_device(&router, &alice).await;
        let carol = HttpIdentity::new("carol");
        register(&router, &carol).await;
        let subscribe = json!({ "target_account_id": bot.account_id }).to_string();
        let (status, _) = call(
            &router,
            alice.request("POST", "/v1/subscriptions/request", &subscribe),
        )
        .await;
        assert_eq!(status, StatusCode::OK);
        let as_bot = |path: &str, body: String| {
            Request::post(path)
                .header("authorization", format!("Bearer {}", bot.token))
                .header("content-type", "application/json")
                .body(Body::from(body))
                .unwrap()
        };

        // The broker sets the keys of a bot's sends from the plaintext it seals.
        let mut sent = Vec::new();
        for plaintext in [
            json!({ "version": "v1", "kind": "tao-silence-message", "client_message_id": "b-1", "text": "hi" }).to_string(),
            json!({ "version": "v1", "kind": "tao-silence-reaction", "target_client_message_id": "a-1", "emoji": "+1" }).to_string(),
            json!({ "version": "v1", "kind": "tao-silence-read", "message_ids": ["a1"] }).to_string(),
            json!({ "version": "v1", "kind": "tao-silence-message", "client_message_id": "not a key" }).to_string(),
            "plain text".to_string(),
            json!({ "version": "v1", "kind": "tao-silence-message", "client_message_id": "b-2", "thread_root_id": "b-1" }).to_string(),
        ] {
            let body = json!({
                "recipient_account_id": alice.account_id,
                "plaintext_b64": encode_b64(plaintext.as_bytes())
            });
            let (status, body) = call(&router, as_bot("/v1/bot-api/messages", body.to_string())).await;
            assert_eq!(status, StatusCode::OK, "{body}");
            sent.push(body["message_id"].as_str().unwrap().to_string());
        }
        assert_eq!(
            stored_keys(&path, &sent[0]),
            (Some("b-1".to_string()), None)
        );
        assert_eq!(
            stored_keys(&path, &sent[1]),
            (None, Some("a-1".to_string()))
        );
        for message_id in &sent[2..5] {
            assert_eq!(stored_keys(&path, message_id), (None, None));
            assert_eq!(stored_thread_root(&path, message_id), None);
        }
        assert_eq!(
            stored_keys(&path, &sent[5]),
            (Some("b-2".to_string()), None)
        );
        assert_eq!(stored_thread_root(&path, &sent[5]).as_deref(), Some("b-1"));
        let to_bot = alice.message(&bot.account_id, "a1", None, None);
        send(&router, &alice, keyed(to_bot, Some("a-1"), None)).await;

        // Only direct chats with its own subscribers, and only with its token.
        let request = json!({ "chat_id": "we", "client_message_ids": ["b-1"] }).to_string();
        let (status, body) = call(&router, as_bot("/v1/bot-api/messages/delete", request)).await;
        assert_eq!(status, StatusCode::BAD_REQUEST);
        assert_eq!(
            body,
            json!({ "error": "a bot deletes only in its direct chats" })
        );
        let request = json!({ "peer_account_id": carol.account_id, "client_message_ids": ["b-1"] })
            .to_string();
        let (status, _) = call(&router, as_bot("/v1/bot-api/messages/delete", request)).await;
        assert_eq!(status, StatusCode::FORBIDDEN);
        let request =
            json!({ "peer_account_id": bot.account_id, "client_message_ids": ["b-1"] }).to_string();
        let (status, body) = call(&router, as_bot("/v1/bot-api/messages/delete", request)).await;
        assert_eq!(status, StatusCode::FORBIDDEN);
        assert_eq!(body, json!({ "error": "accepted subscription required" }));
        assert_eq!(
            count(
                &path,
                "SELECT COUNT(*) FROM encrypted_messages
                 WHERE sender_account_id = ?1 AND recipient_account_id = ?1",
                &[&bot.account_id]
            ),
            0,
            "no tombstone to itself"
        );
        let request = json!({ "peer_account_id": alice.account_id, "client_message_ids": ["b-1"] });
        let anonymous = Request::post("/v1/bot-api/messages/delete")
            .header("content-type", "application/json")
            .body(Body::from(request.to_string()))
            .unwrap();
        assert_eq!(call(&router, anonymous).await.0, StatusCode::UNAUTHORIZED);

        // The bot's message, its reaction to Alice's, the read receipt by transport id, and
        // Alice's message go; Alice gets the bot's tombstone.
        let request = json!({
            "peer_account_id": alice.account_id,
            "client_message_ids": ["b-1", "a-1"],
            "message_ids": [sent[2]]
        });
        let (status, body) = call(
            &router,
            as_bot("/v1/bot-api/messages/delete", request.to_string()),
        )
        .await;
        assert_eq!(status, StatusCode::OK, "{body}");
        // The bot's reply in the thread of b-1 goes with it.
        assert_eq!(
            body,
            deleted(&[&sent[0], &sent[1], &sent[2], &sent[5], "a1"], &[], &[])
        );
        let inbox = inbox_of(&router, &alice).await;
        assert_eq!(message_ids(&inbox[..2]), sent[3..5]);
        let tombstone = &inbox[2];
        assert_eq!(inbox.len(), 3);
        assert_eq!(tombstone["sender_account_id"], bot.account_id);
        assert_eq!(tombstone["push_behavior"], "suppress");
        let tombstone_id = tombstone["message_id"].as_str().unwrap();
        assert_eq!(stored_keys(&path, tombstone_id), (None, None));
        let plaintext = crate::bot_crypto::decrypt_envelope(
            &x_secret,
            &serde_json::from_value(tombstone.clone()).unwrap(),
        )
        .unwrap();
        let plaintext: Value = serde_json::from_slice(&plaintext).unwrap();
        assert!(plaintext["deleted_at"].as_i64().unwrap() > 100_000_000_000);
        assert_eq!(
            plaintext,
            json!({
                "version": "v1",
                "kind": "tao-silence-delete",
                "target_client_message_ids": ["b-1", "a-1", sent[2]],
                "deleted_at": plaintext["deleted_at"]
            })
        );

        // Only files: nothing to tell Alice. A bot's files are never We files.
        let upload_body =
            json!({ "recipient_account_id": alice.account_id, "ciphertext": encode_b64(&[6; 32]) });
        let (status, stored) = call(
            &router,
            as_bot("/v1/bot-api/files", upload_body.to_string()),
        )
        .await;
        assert_eq!(status, StatusCode::OK, "{stored}");
        let file = stored["file_id"].as_str().unwrap();
        let we_body = json!({ "chat_id": "we", "ciphertext": encode_b64(&[6; 32]) });
        let (status, body) = call(&router, as_bot("/v1/bot-api/files", we_body.to_string())).await;
        assert_eq!(status, StatusCode::BAD_REQUEST);
        assert_eq!(
            body,
            json!({ "error": "name the file's recipient_account_id" })
        );
        let request = json!({ "peer_account_id": alice.account_id, "file_ids": [file] });
        let (status, body) = call(
            &router,
            as_bot("/v1/bot-api/messages/delete", request.to_string()),
        )
        .await;
        assert_eq!((status, body), (StatusCode::OK, deleted(&[], &[file], &[])));
        assert_eq!(inbox_of(&router, &alice).await.len(), 3);
    }

    #[tokio::test]
    async fn deleting_a_root_takes_its_whole_thread() {
        let path = accounts_dir("delete-thread").join("broker.sqlite3");
        let router =
            super::router_with_broker(std::sync::Arc::new(Broker::new_persistent(&path).unwrap()));
        let alice = HttpIdentity::new("alice");
        let bob = HttpIdentity::new("bob");
        let carol = HttpIdentity::new("carol");
        for identity in [&alice, &bob, &carol] {
            register(&router, identity).await;
        }
        befriend(&router, &alice, &bob).await;
        befriend(&router, &alice, &carol).await;
        let message = |sender: &HttpIdentity, to: &HttpIdentity, id: &str, client: &str| {
            keyed(
                sender.message(&to.account_id, id, None, None),
                Some(client),
                None,
            )
        };
        let reaction = |sender: &HttpIdentity, to: &HttpIdentity, id: &str, target: &str| {
            let envelope = sender.message(&to.account_id, id, Some(PushBehavior::Suppress), None);
            keyed(envelope, None, Some(target))
        };

        // Alice's root with its self-sync copy; replies from both, whoever wrote them.
        send(&router, &alice, message(&alice, &bob, "root", "c-root")).await;
        send(
            &router,
            &alice,
            message(&alice, &alice, "root-sync", "c-root"),
        )
        .await;
        let reply = message(&bob, &alice, "reply-bob", "c-reply-bob");
        send(&router, &bob, in_thread(reply, "c-root")).await;
        let reply = message(&bob, &bob, "reply-bob-sync", "c-reply-bob");
        send(&router, &bob, in_thread(reply, "c-root")).await;
        let reply = message(&alice, &bob, "reply-alice", "c-reply-alice");
        send(&router, &alice, in_thread(reply, "c-root")).await;
        // What reacts to a reply goes too, and a copy of it that does not name the root.
        let to_reply = reaction(&alice, &bob, "react-reply", "c-reply-bob");
        send(&router, &alice, to_reply).await;
        send(
            &router,
            &bob,
            message(&bob, &bob, "reply-bob-old", "c-reply-bob"),
        )
        .await;
        // An old root without keys: its replies name it by transport id.
        send(
            &router,
            &alice,
            alice.message(&bob.account_id, "old-root", None, None),
        )
        .await;
        let reply = message(&bob, &alice, "old-reply", "c-old-reply");
        send(&router, &bob, in_thread(reply, "old-root")).await;
        // Not this thread: another message, another chat, and Alice's Saved Messages.
        send(&router, &bob, message(&bob, &alice, "other", "c-other")).await;
        let elsewhere = message(&alice, &carol, "to-carol", "c-carol");
        send(&router, &alice, in_thread(elsewhere, "c-root")).await;
        let saved = alice.delegated_envelope(&alice.account_id, &alice.account_id, "saved");
        let saved = in_thread(keyed(saved, Some("c-saved"), None), "c-root");
        let (status, body) =
            call(&router, alice.request("POST", "/v1/saved-messages", &saved)).await;
        assert_eq!(status, StatusCode::OK, "{body}");

        // Bob deletes Alice's roots: the root, every reply and what reacts to the replies.
        let request = json!({
            "peer_account_id": alice.account_id,
            "client_message_ids": ["c-root"],
            "message_ids": ["old-root"]
        });
        let (status, body) = delete_messages(&router, &bob, request.clone()).await;
        assert_eq!(status, StatusCode::OK, "{body}");
        assert_eq!(
            body,
            deleted(
                &[
                    "root",
                    "root-sync",
                    "reply-bob",
                    "reply-bob-sync",
                    "reply-alice",
                    "react-reply",
                    "reply-bob-old",
                    "old-root",
                    "old-reply"
                ],
                &[],
                &[]
            )
        );
        let mut left = rusqlite::Connection::open(&path)
            .unwrap()
            .prepare("SELECT message_id FROM encrypted_messages ORDER BY message_id")
            .unwrap()
            .query_map([], |row| row.get::<_, String>(0))
            .unwrap()
            .collect::<Result<Vec<_>, _>>()
            .unwrap();
        left.sort();
        assert_eq!(left, ["other", "saved", "to-carol"]);

        // A reply that arrives late goes with the same request again.
        let late = message(&bob, &alice, "late", "c-late");
        send(&router, &bob, in_thread(late, "c-root")).await;
        let (status, body) = delete_messages(&router, &bob, request).await;
        assert_eq!(
            (status, body),
            (StatusCode::OK, deleted(&["late"], &[], &[]))
        );

        // Deleting a reply deletes that reply only.
        send(&router, &alice, message(&alice, &bob, "root-2", "c-root-2")).await;
        let reply = message(&bob, &alice, "reply-2", "c-reply-2");
        send(&router, &bob, in_thread(reply, "c-root-2")).await;
        let request =
            json!({ "peer_account_id": bob.account_id, "client_message_ids": ["c-reply-2"] });
        let (status, body) = delete_messages(&router, &alice, request).await;
        assert_eq!(
            (status, body),
            (StatusCode::OK, deleted(&["reply-2"], &[], &[]))
        );
        assert_eq!(
            count(
                &path,
                "SELECT COUNT(*) FROM encrypted_messages WHERE message_id = 'root-2'",
                &[]
            ),
            1
        );
    }

    #[tokio::test]
    async fn in_we_a_roots_author_takes_everyones_replies() {
        let path = accounts_dir("delete-we-thread").join("broker.sqlite3");
        let broker = std::sync::Arc::new(Broker::new_persistent(&path).unwrap());
        let router = super::router_with_broker(broker.clone());
        let alice = HttpIdentity::new("alice");
        let bob = HttpIdentity::new("bob");
        let carol = HttpIdentity::new("carol");
        for (identity, name) in [(&alice, "Alice"), (&bob, "Bob"), (&carol, "Carol")] {
            register_named(&router, identity, name).await;
        }
        join_we(&broker, &[&alice, &bob, &carol]);
        let members = [&alice, &bob, &carol];
        // One copy per member, the deletion keys beside each.
        let copies = |sender: &HttpIdentity,
                      prefix: &str,
                      client: Option<&str>,
                      target: Option<&str>,
                      root: Option<&str>| {
            members
                .map(|recipient| {
                    let id = format!("{prefix}-{}", recipient.device_id);
                    let mut envelope = keyed(
                        we_copy(sender, recipient, &id).to_string(),
                        client,
                        target,
                    );
                    if let Some(root) = root {
                        envelope = in_thread(envelope, root);
                    }
                    serde_json::from_str::<Value>(&envelope).unwrap()
                })
                .to_vec()
        };
        for (sender, batch) in [
            (&alice, copies(&alice, "root", Some("w-root"), None, None)),
            (
                &bob,
                copies(&bob, "reply", Some("w-reply"), None, Some("w-root")),
            ),
            (&carol, copies(&carol, "react", None, Some("w-reply"), None)),
            (&bob, copies(&bob, "own", Some("w-own"), None, None)),
            (
                &carol,
                copies(
                    &carol,
                    "own-reply",
                    Some("w-own-reply"),
                    None,
                    Some("w-own"),
                ),
            ),
        ] {
            let (status, body) = send_we(&router, sender, batch).await;
            assert_eq!(status, StatusCode::OK, "{body}");
        }

        // Bob may not take Alice's thread; his reply stays his to delete.
        let request = json!({ "chat_id": "we", "client_message_ids": ["w-root"] });
        let (status, body) = delete_messages(&router, &bob, request.clone()).await;
        assert_eq!(
            (status, body),
            (StatusCode::OK, deleted(&[], &[], &["w-root"]))
        );
        assert_eq!(
            count(
                &path,
                "SELECT COUNT(*) FROM encrypted_messages WHERE thread_root_id = 'w-root'",
                &[]
            ),
            3
        );

        // Alice deletes her root: Bob's reply and Carol's reaction to it go with it.
        let (status, body) = delete_messages(&router, &alice, request).await;
        assert_eq!(status, StatusCode::OK, "{body}");
        let mut expected = Vec::new();
        for prefix in ["root", "reply", "react"] {
            for member in members {
                expected.push(format!("{prefix}-{}", member.device_id));
            }
        }
        let expected: Vec<&str> = expected.iter().map(String::as_str).collect();
        assert_eq!(body, deleted(&expected, &[], &[]));
        // Bob's own thread is untouched.
        let left = rusqlite::Connection::open(&path)
            .unwrap()
            .prepare("SELECT message_id FROM encrypted_messages ORDER BY message_id")
            .unwrap()
            .query_map([], |row| row.get::<_, String>(0))
            .unwrap()
            .collect::<Result<Vec<_>, _>>()
            .unwrap();
        assert_eq!(
            left,
            [
                "own-alice",
                "own-bob",
                "own-carol",
                "own-reply-alice",
                "own-reply-bob",
                "own-reply-carol"
            ]
        );
        assert_eq!(
            message_ids(&inbox_of(&router, &bob).await),
            ["own-reply-bob"]
        );
    }

    // ---- Calls (docs/protocol.md "Calls"; tests/test_calls.py) ----

    const LIVEKIT_URL: &str = "ws://127.0.0.1:7880";
    const LIVEKIT_KEY: &str = "devkey";
    const LIVEKIT_SECRET: &str = "a-livekit-secret-of-at-least-32-bytes";

    const VOICE_CALL: super::CallTerms<'static> =
        super::CallTerms { media: "audio", video: false, voice_only: false };

    fn calls_router(broker: std::sync::Arc<Broker>) -> Router {
        calls_router_with_apns(broker, None)
    }

    fn calls_router_with_apns(
        broker: std::sync::Arc<Broker>,
        apns: Option<std::sync::Arc<crate::apns::ApnsClient>>,
    ) -> Router {
        let livekit = crate::calls::LiveKitConfig::from_values(
            Some(LIVEKIT_URL.to_string()),
            Some(LIVEKIT_KEY.to_string()),
            Some(LIVEKIT_SECRET.to_string()),
        )
        .unwrap()
        .map(std::sync::Arc::new);
        super::router_with_services(broker, apns, None, None, livekit, None)
    }

    /// Alice with her phone; Bob with his phone and his Mac. They added each other.
    async fn call_pair(router: &Router) -> (HttpIdentity, HttpIdentity, HttpIdentity) {
        let alice = HttpIdentity::new("alice-phone");
        let bob = HttpIdentity::new("bob-phone");
        register_named(router, &alice, "Alice").await;
        register_named(router, &bob, "Bob").await;
        let bob_mac = add_named_device(router, &bob, "bob-mac", "Mac").await;
        accept_each_other(router, &alice, &bob).await;
        (alice, bob, bob_mac)
    }

    /// The invite of a call: an ordinary envelope, signed by the caller's device.
    fn call_invite(caller: &HttpIdentity, callee_account_id: &str) -> Value {
        let message_id = crate::calls::new_call_id();
        serde_json::from_str(&caller.message(callee_account_id, &message_id, None, None)).unwrap()
    }

    async fn place_call(
        router: &Router,
        caller: &HttpIdentity,
        callee_account_id: &str,
        call_id: Option<&str>,
    ) -> (StatusCode, Value) {
        let call_id = call_id.map_or_else(crate::calls::new_call_id, str::to_string);
        let body = json!({
            "call_id": call_id,
            "media": "audio",
            "invite": call_invite(caller, callee_account_id),
        });
        call(router, caller.request("POST", "/v1/calls", &body.to_string())).await
    }

    async fn call_action(
        router: &Router,
        party: &HttpIdentity,
        call_id: &str,
        action: &str,
        body: Value,
    ) -> (StatusCode, Value) {
        let path = format!("/v1/calls/{call_id}/{action}");
        call(router, party.request("POST", &path, &body.to_string())).await
    }

    fn call_ids(calls: &Value) -> Vec<String> {
        calls
            .as_array()
            .unwrap()
            .iter()
            .map(|call| call["call_id"].as_str().unwrap().to_string())
            .collect()
    }

    /// A person's invite to a server-trusted bot, sealed for the bot as a client seals it.
    fn invite_for_bot(
        caller: &HttpIdentity,
        bot: &crate::protocol::CreateBotResponse,
        call_id: &str,
        key: &str,
    ) -> MessageEnvelope {
        let plaintext = json!({
            "version": "v1",
            "kind": "tao-silence-call",
            "call_id": call_id,
            "media": "audio",
            "key": key,
        });
        let mut envelope: MessageEnvelope =
            serde_json::from_value(call_invite(caller, &bot.account_id)).unwrap();
        envelope.version = Some(crate::protocol::ENVELOPE_VERSION.to_string());
        envelope.nonce = encode_b64(&[4u8; 12]);
        envelope.ciphertext = crate::bot_crypto::seal_envelope_ciphertext(
            &envelope,
            &bot.encryption_public_key,
            plaintext.to_string().as_bytes(),
            &SystemRandom::new(),
        )
        .unwrap();
        envelope.envelope_signature = caller.sign(&canonical_message(&envelope));
        envelope
    }

    async fn inbox_body(router: &Router, device: &HttpIdentity) -> Value {
        let path = format!("/v1/inbox/{}", device.device_id);
        let (status, body) = call(router, device.request("GET", &path, "")).await;
        assert_eq!(status, StatusCode::OK, "{body}");
        body
    }

    #[tokio::test]
    async fn calls_are_a_capability_only_with_livekit() {
        let router = super::router_with_broker(std::sync::Arc::new(Broker::new()));
        assert!(!server_info_capabilities(&router).await.contains(&json!("calls")));
        let alice = HttpIdentity::new("alice-phone");
        register_named(&router, &alice, "Alice").await;
        let (status, body) = call(&router, alice.request("GET", "/v1/calls", "")).await;
        assert_eq!(status, StatusCode::NOT_FOUND);
        assert_eq!(body, json!({"error": "calls are not configured"}));
        assert!(inbox_body(&router, &alice).await.get("calls").is_none());

        let router = calls_router(std::sync::Arc::new(Broker::new()));
        assert!(server_info_capabilities(&router).await.contains(&json!("calls")));
        register_named(&router, &alice, "Alice").await;
        // No call, no `calls` in the inbox.
        assert!(inbox_body(&router, &alice).await.get("calls").is_none());
    }

    #[tokio::test]
    async fn a_call_rings_answers_and_hangs_up() {
        let router = calls_router(std::sync::Arc::new(Broker::new()));
        let (alice, bob, bob_mac) = call_pair(&router).await;
        let call_id = crate::calls::new_call_id();
        let (status, started) = place_call(&router, &alice, &bob.account_id, Some(&call_id)).await;
        assert_eq!(status, StatusCode::OK, "{started}");
        let ringing = &started["call"];
        assert_eq!(ringing["state"], "ringing");
        assert_eq!(ringing["media"], "audio");
        assert_eq!(ringing["caller_account_id"], alice.account_id);
        assert_eq!(ringing["caller_device_id"], "alice-phone");
        assert_eq!(ringing["callee_account_id"], bob.account_id);
        assert_eq!(
            ringing["ring_expires_at_ms"].as_i64().unwrap(),
            ringing["created_at_ms"].as_i64().unwrap() + crate::calls::RING_TIMEOUT_MS
        );
        // The caller does not see its own invite.
        assert!(ringing.get("invite").is_none());
        let livekit = &started["livekit"];
        assert_eq!(livekit["url"], LIVEKIT_URL);
        assert_eq!(livekit["room"], format!("call-{call_id}"));
        assert_eq!(
            livekit["identity"],
            format!("{}:alice-phone", alice.account_id)
        );
        let claims = jsonwebtoken::decode::<Value>(
            livekit["token"].as_str().unwrap(),
            &jsonwebtoken::DecodingKey::from_secret(LIVEKIT_SECRET.as_bytes()).unwrap(),
            &jsonwebtoken::Validation::new(jsonwebtoken::Algorithm::HS256),
        )
        .unwrap()
        .claims;
        assert_eq!(claims["iss"], LIVEKIT_KEY);
        assert_eq!(claims["sub"], livekit["identity"]);
        assert_eq!(claims["exp"], livekit["expires_at"]);
        assert_eq!(claims["video"]["room"], format!("call-{call_id}"));
        assert_eq!(claims["video"]["roomJoin"], true);
        assert_eq!(claims["video"]["canPublishSources"], json!(["microphone"]));

        // Every callee device sees the call and its invite on its next inbox poll.
        for device in [&bob, &bob_mac] {
            let calls = inbox_body(&router, device).await["calls"].clone();
            assert_eq!(call_ids(&calls), [call_id.as_str()]);
            assert_eq!(calls[0]["invite"]["sender_account_id"], alice.account_id);
        }
        let (status, caller_view) = call(&router, alice.request("GET", "/v1/calls", "")).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(call_ids(&caller_view["calls"]), [call_id.as_str()]);
        assert!(caller_view["calls"][0].get("invite").is_none());
        assert!(caller_view.get("cursor").is_none());

        let (status, answered) = call_action(&router, &bob_mac, &call_id, "answer", json!({})).await;
        assert_eq!(status, StatusCode::OK, "{answered}");
        assert_eq!(answered["call"]["state"], "active");
        assert_eq!(answered["call"]["answered_device_id"], "bob-mac");
        assert!(answered["call"].get("ring_expires_at_ms").is_none());
        assert_eq!(
            answered["livekit"]["identity"],
            format!("{}:bob-mac", bob.account_id)
        );
        let (status, again) = call_action(&router, &bob_mac, &call_id, "answer", json!({})).await;
        assert_eq!(status, StatusCode::OK, "{again}");
        assert_eq!(again["call"]["revision"], answered["call"]["revision"]);
        let (status, elsewhere) = call_action(&router, &bob, &call_id, "answer", json!({})).await;
        assert_eq!(status, StatusCode::CONFLICT);
        assert_eq!(elsewhere, json!({"error": "call_answered"}));

        let hangup = json!({"reason": "hangup"});
        let (status, ended) = call_action(&router, &alice, &call_id, "end", hangup.clone()).await;
        assert_eq!(status, StatusCode::OK, "{ended}");
        assert_eq!(ended["call"]["state"], "ended");
        assert_eq!(ended["call"]["end_reason"], "hangup");
        assert_eq!(ended["call"]["ended_by_account_id"], alice.account_id);
        let (_, repeated) = call_action(&router, &bob_mac, &call_id, "end", hangup).await;
        assert_eq!(repeated["call"]["ended_by_account_id"], alice.account_id);
        assert_eq!(repeated["call"]["revision"], ended["call"]["revision"]);
        let (status, late) = call_action(&router, &bob, &call_id, "answer", json!({})).await;
        assert_eq!(status, StatusCode::CONFLICT);
        assert_eq!(late, json!({"error": "call_ended"}));
        // An ended call stays readable for a while, without its invite.
        let inbox = inbox_body(&router, &bob).await;
        assert_eq!(inbox["calls"][0]["state"], "ended");
        assert!(inbox["calls"][0].get("invite").is_none());
    }

    #[tokio::test]
    async fn end_reasons_are_read_by_the_call_state() {
        let router = calls_router(std::sync::Arc::new(Broker::new()));
        let (alice, bob, _) = call_pair(&router).await;
        // One ringing call per pair: each is ended before the next is placed.
        let mut placed = Vec::new();
        for (party, reason, read) in [
            (&alice, "hangup", "cancelled"),
            (&bob, "hangup", "declined"),
            (&bob, "busy", "busy"),
        ] {
            let (status, started) = place_call(&router, &alice, &bob.account_id, None).await;
            assert_eq!(status, StatusCode::OK, "{started}");
            let call_id = started["call"]["call_id"].as_str().unwrap().to_string();
            let (status, ended) =
                call_action(&router, party, &call_id, "end", json!({"reason": reason})).await;
            assert_eq!(status, StatusCode::OK, "{ended}");
            assert_eq!(ended["call"]["end_reason"], read);
            placed.push(call_id);
        }
        let (status, missed) =
            call_action(&router, &bob, &placed[2], "end", json!({"reason": "missed"})).await;
        assert_eq!(status, StatusCode::BAD_REQUEST);
        assert_eq!(
            missed,
            json!({"error": "reason must be declined, busy, cancelled, hangup or failed"})
        );
    }

    #[tokio::test]
    async fn who_may_call_and_answer() {
        let router = calls_router(std::sync::Arc::new(Broker::new()));
        let (alice, bob, _) = call_pair(&router).await;
        let stranger = HttpIdentity::new("eve-phone");
        register_named(&router, &stranger, "Eve").await;
        let (status, refused) = place_call(&router, &stranger, &bob.account_id, None).await;
        assert_eq!(status, StatusCode::FORBIDDEN);
        assert_eq!(refused, json!({"error": "accepted subscription required"}));

        let (status, bad_id) =
            place_call(&router, &alice, &bob.account_id, Some("not a call id")).await;
        assert_eq!(status, StatusCode::BAD_REQUEST);
        assert_eq!(
            bad_id,
            json!({"error": "call_id must be 1 to 128 characters of [A-Za-z0-9._:-]"})
        );
        let (status, itself) = place_call(&router, &alice, &alice.account_id, None).await;
        assert_eq!(status, StatusCode::BAD_REQUEST);
        assert_eq!(itself, json!({"error": "an account cannot call itself"}));

        // The invite must come from the signed device.
        let forged = json!({
            "call_id": crate::calls::new_call_id(),
            "invite": call_invite(&bob, &alice.account_id),
        });
        let (status, body) =
            call(&router, alice.request("POST", "/v1/calls", &forged.to_string())).await;
        assert_eq!(status, StatusCode::BAD_REQUEST);
        assert_eq!(body, json!({"error": "signed caller and invite sender must match"}));
        let mut unsigned = call_invite(&alice, &bob.account_id);
        unsigned["envelope_signature"] = json!(encode_b64(&[b'x'; 64]));
        let body = json!({"call_id": crate::calls::new_call_id(), "invite": unsigned});
        let (status, _) =
            call(&router, alice.request("POST", "/v1/calls", &body.to_string())).await;
        assert_eq!(status, StatusCode::UNAUTHORIZED);
        let video = json!({
            "call_id": crate::calls::new_call_id(),
            "media": "screen",
            "invite": call_invite(&alice, &bob.account_id),
        });
        let (status, body) =
            call(&router, alice.request("POST", "/v1/calls", &video.to_string())).await;
        assert_eq!(status, StatusCode::BAD_REQUEST);
        assert_eq!(body, json!({"error": "media must be audio or video"}));

        let (_, started) = place_call(&router, &alice, &bob.account_id, None).await;
        let call_id = started["call"]["call_id"].as_str().unwrap().to_string();
        let (status, taken) = place_call(&router, &alice, &bob.account_id, Some(&call_id)).await;
        assert_eq!(status, StatusCode::CONFLICT);
        assert_eq!(taken, json!({"error": "call id already exists"}));
        let (status, caller_answers) =
            call_action(&router, &alice, &call_id, "answer", json!({})).await;
        assert_eq!(status, StatusCode::BAD_REQUEST);
        assert_eq!(caller_answers, json!({"error": "only the callee answers a call"}));
        let (status, outsider) =
            call_action(&router, &stranger, &call_id, "answer", json!({})).await;
        assert_eq!(status, StatusCode::NOT_FOUND);
        assert_eq!(outsider, json!({"error": "call not found"}));
        let unknown = crate::calls::new_call_id();
        let (status, _) =
            call_action(&router, &bob, &unknown, "end", json!({"reason": "hangup"})).await;
        assert_eq!(status, StatusCode::NOT_FOUND);
        let unsigned = Request::get("/v1/calls").body(Body::empty()).unwrap();
        assert_eq!(call(&router, unsigned).await.0, StatusCode::UNAUTHORIZED);
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn live_sockets_get_call_frames_only_when_they_ask() {
        let router = calls_router(std::sync::Arc::new(Broker::new()));
        let (alice, bob, bob_mac) = call_pair(&router).await;
        let (_, early) = place_call(&router, &alice, &bob.account_id, None).await;
        let early = early["call"]["call_id"].as_str().unwrap().to_string();
        let address = serve(&router).await;
        let calls = open_live_socket_with(&router, address, &bob, "calls=1&").await;
        let plain = open_live_socket(&router, address, &bob_mac).await;
        let next = |stream: &std::net::TcpStream| next_json_frame(stream.try_clone().unwrap());

        // The call that already rings comes first.
        let snapshot = next(&calls).await;
        assert_eq!(snapshot["type"], "call");
        assert_eq!(snapshot["call"]["call_id"], early);
        // One ringing call per pair: the early one is answered (on the Mac) before the second rings.
        let (status, _) = call_action(&router, &bob_mac, &early, "answer", json!({})).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(next(&calls).await["call"]["state"], "active");
        let (_, second) = place_call(&router, &alice, &bob.account_id, None).await;
        let second = second["call"]["call_id"].as_str().unwrap().to_string();
        let frame = next(&calls).await;
        assert_eq!(frame["type"], "call");
        assert_eq!(frame["call"]["call_id"], second);
        assert_eq!(frame["call"]["state"], "ringing");
        assert_eq!(frame["call"]["invite"]["sender_account_id"], alice.account_id);
        let (status, _) =
            call_action(&router, &alice, &second, "end", json!({"reason": "cancelled"})).await;
        assert_eq!(status, StatusCode::OK);
        let ended = next(&calls).await;
        assert_eq!(ended["call"]["state"], "ended");
        assert_eq!(ended["call"]["end_reason"], "cancelled");
        assert!(ended["call"].get("invite").is_none());
        // The plain socket still gets envelopes, and nothing else came before them.
        send(
            &router,
            &alice,
            alice.message(&bob.account_id, "a-message", None, None),
        )
        .await;
        assert_eq!(next(&plain).await["message_id"], "a-message");
        assert_eq!(next(&calls).await["message_id"], "a-message");
    }

    #[tokio::test]
    async fn ringing_prefers_pushkit_over_an_alert() {
        let broker = std::sync::Arc::new(Broker::new());
        let router = calls_router(broker.clone());
        let (alice, bob, bob_mac) = call_pair(&router).await;
        for device in [&bob, &bob_mac] {
            let path = format!("/v1/devices/{}/push-token", device.device_id);
            let token = json!({
                "platform": "apns",
                "environment": "development",
                "token": crate::crypto::sha256_hex(format!("alert-{}", device.device_id).as_bytes()),
                "bundle_id": "org.example.TaoS",
            });
            let (status, body) = call(&router, device.request("POST", &path, &token.to_string())).await;
            assert_eq!(status, StatusCode::OK, "{body}");
        }
        // An Android device that did not say it takes calls is not rung.
        let bob_android = add_named_device(&router, &bob, "bob-android", "Pixel").await;
        fcm_token(&router, &bob_android).await;
        let voip = |token: &str, environment: &str, bundle_id: &str| {
            json!({"token": token, "environment": environment, "bundle_id": bundle_id})
                .to_string()
        };
        let path = "/v1/devices/bob-phone/voip-token";
        let (status, body) = call(
            &router,
            bob.request("POST", path, &voip(&crate::crypto::sha256_hex(b"voip-bob-phone"), "production", " org.example.TaoS.iOS ")),
        )
        .await;
        assert_eq!(status, StatusCode::OK, "{body}");
        assert_eq!(
            body,
            json!({
                "account_id": bob.account_id,
                "device_id": "bob-phone",
                "platform": "voip",
                "environment": "production",
            })
        );
        for (body, error) in [
            (
                voip("x", "staging", "org.example.TaoS.iOS"),
                "push environment must be development or production",
            ),
            (
                voip(" ", "production", "org.example.TaoS.iOS"),
                "push token and bundle_id must not be empty",
            ),
            (
                voip("x", "production", "  "),
                "push token and bundle_id must not be empty",
            ),
        ] {
            let (status, body) = call(&router, bob.request("POST", path, &body)).await;
            assert_eq!(status, StatusCode::BAD_REQUEST);
            assert_eq!(body, json!({ "error": error }));
        }
        let (status, body) = call(
            &router,
            bob.request(
                "POST",
                "/v1/devices/bob-mac/voip-token",
                &voip("x", "production", "org.example.TaoS.iOS"),
            ),
        )
        .await;
        assert_eq!(status, StatusCode::BAD_REQUEST);
        assert_eq!(body, json!({"error": "signed device and voip-token device must match"}));

        let (status, _) = place_call(&router, &alice, &bob.account_id, None).await;
        assert_eq!(status, StatusCode::OK);
        let mut rung: Vec<(&str, String, String)> = super::call_rings(&broker, &bob.account_id)
            .unwrap()
            .into_iter()
            .map(|ring| match ring {
                super::CallRing::Voip(token) => ("voip", token.device_id, token.bundle_id),
                super::CallRing::Alert(token) => ("alert", token.device_id, token.bundle_id),
                super::CallRing::Data(token) => ("data", token.device_id, token.bundle_id),
            })
            .collect();
        rung.sort();
        assert_eq!(
            rung,
            [
                ("alert", "bob-mac".to_string(), "org.example.TaoS".to_string()),
                ("voip", "bob-phone".to_string(), "org.example.TaoS.iOS".to_string()),
            ]
        );
    }

    #[tokio::test]
    async fn a_server_trusted_bot_calls_and_answers() {
        unsafe { std::env::set_var("TAO_BOT_MASTER_KEY", encode_b64(&[7u8; 32])) };
        let broker = std::sync::Arc::new(Broker::new());
        let bot = broker.create_bot(Some("Bot".to_string())).unwrap();
        let router = calls_router(broker.clone());
        let human = HttpIdentity::new("alice-phone");
        register_named(&router, &human, "Alice").await;
        let request = json!({"target_account_id": bot.account_id}).to_string();
        let (status, subscribed) = call(
            &router,
            human.request("POST", "/v1/subscriptions/request", &request),
        )
        .await;
        assert_eq!(status, StatusCode::OK, "{subscribed}");
        assert_eq!(subscribed["state"], "accepted");
        let as_bot = |method: &str, path: &str, body: Value| {
            Request::builder()
                .method(method)
                .uri(path)
                .header("authorization", format!("Bearer {}", bot.token))
                .header("content-type", "application/json")
                .body(if body.is_null() {
                    Body::empty()
                } else {
                    Body::from(body.to_string())
                })
                .unwrap()
        };

        let place = json!({"recipient_account_id": human.account_id});
        let (status, placed) = call(&router, as_bot("POST", "/v1/bot-api/calls", place)).await;
        assert_eq!(status, StatusCode::OK, "{placed}");
        let call_id = placed["call"]["call_id"].as_str().unwrap().to_string();
        assert!(crate::calls::validate_call_id(&call_id).is_ok());
        assert_eq!(placed["key"].as_str().unwrap().len(), 43);
        assert_eq!(
            placed["livekit"]["identity"],
            format!("{}:{}", bot.account_id, bot.device_id)
        );
        assert!(placed["call"].get("invite").is_none());
        let (_, seen) = call(&router, human.request("GET", "/v1/calls", "")).await;
        assert_eq!(seen["calls"][0]["invite"]["sender_account_id"], bot.account_id);
        let path = format!("/v1/bot-api/calls/{call_id}/answer");
        let (status, own) = call(&router, as_bot("POST", &path, json!({}))).await;
        assert_eq!(status, StatusCode::BAD_REQUEST);
        assert_eq!(own, json!({"error": "only the callee answers a call"}));
        let path = format!("/v1/bot-api/calls/{call_id}/end");
        let (status, ended) =
            call(&router, as_bot("POST", &path, json!({"reason": "hangup"}))).await;
        assert_eq!(status, StatusCode::OK, "{ended}");
        assert_eq!(ended["call"]["end_reason"], "cancelled");

        // A human calls the bot: the bot reads the key the server opened from the invite.
        let (status, polled) =
            call(&router, as_bot("GET", "/v1/bot-api/calls?after=0&wait=0", Value::Null)).await;
        assert_eq!(status, StatusCode::OK, "{polled}");
        assert_eq!(call_ids(&polled["calls"]), [call_id.as_str()]);
        let cursor = polled["cursor"].as_u64().unwrap();
        let incoming_id = crate::calls::new_call_id();
        let key = encode_b64(&[5u8; 32]);
        let envelope = invite_for_bot(&human, &bot, &incoming_id, &key);
        let body = json!({"call_id": incoming_id, "media": "audio", "invite": envelope});
        let (status, started) =
            call(&router, human.request("POST", "/v1/calls", &body.to_string())).await;
        assert_eq!(status, StatusCode::OK, "{started}");
        let path = format!("/v1/bot-api/calls?after={cursor}&wait=1");
        let (status, polled) = call(&router, as_bot("GET", &path, Value::Null)).await;
        assert_eq!(status, StatusCode::OK, "{polled}");
        assert_eq!(call_ids(&polled["calls"]), [incoming_id.as_str()]);
        assert_eq!(polled["calls"][0]["key"], key);
        assert!(polled["calls"][0].get("invite").is_none());
        assert!(polled["cursor"].as_u64().unwrap() > cursor);
        let path = format!("/v1/bot-api/calls/{incoming_id}/answer");
        let (status, answered) = call(&router, as_bot("POST", &path, json!({}))).await;
        assert_eq!(status, StatusCode::OK, "{answered}");
        assert_eq!(answered["key"], key);
        assert_eq!(answered["call"]["answered_device_id"], bot.device_id);
        let revision = answered["call"]["revision"].as_u64().unwrap();
        let path = format!("/v1/bot-api/calls?after={revision}&wait=0");
        let (_, nothing) = call(&router, as_bot("GET", &path, Value::Null)).await;
        assert_eq!(nothing["calls"], json!([]));
        assert_eq!(nothing["cursor"], revision);

        // A waiting read wakes when one of the bot's calls changes.
        let waiting = {
            let router = router.clone();
            let request = as_bot(
                "GET",
                &format!("/v1/bot-api/calls?after={revision}&wait=20"),
                Value::Null,
            );
            tokio::spawn(async move { call(&router, request).await })
        };
        tokio::time::sleep(Duration::from_millis(100)).await;
        let started = Instant::now();
        let (status, _) = call_action(
            &router,
            &human,
            &incoming_id,
            "end",
            json!({"reason": "hangup"}),
        )
        .await;
        assert_eq!(status, StatusCode::OK);
        let (status, woken) = waiting.await.unwrap();
        assert_eq!(status, StatusCode::OK, "{woken}");
        assert!(started.elapsed() < Duration::from_secs(5));
        assert_eq!(woken["calls"][0]["end_reason"], "hangup");
        assert!(woken["calls"][0].get("key").is_none());

        for (path, error) in [
            ("/v1/bot-api/calls?wait=26", "wait must be a number of seconds from 0 to 25"),
            (
                "/v1/bot-api/calls?after=-1",
                "after must be an integer from 0 to 4.61169e+18",
            ),
        ] {
            let (status, body) = call(&router, as_bot("GET", path, Value::Null)).await;
            assert_eq!(status, StatusCode::BAD_REQUEST);
            assert_eq!(body, json!({ "error": error }));
        }
    }

    #[test]
    fn a_lazily_ended_call_reaches_the_sockets_that_asked_for_calls() {
        use crate::protocol::CallState;
        let hub = std::sync::Arc::new(LiveDeliveryHub::default());
        let mut callee = hub.subscribe_calls("callee");
        let mut caller = hub.subscribe_calls("caller");
        let registry = {
            let hub = hub.clone();
            crate::calls::CallRegistry::new(move |call| super::publish_call(&hub, call))
        };
        let invite: MessageEnvelope = serde_json::from_value(json!({
            "message_id": "invite",
            "sender_account_id": "caller",
            "sender_device_id": "phone",
            "recipient_account_id": "callee",
            "sent_at": 1,
            "nonce": "nonce",
            "ciphertext": "sealed call invite",
            "envelope_signature": "signature",
        }))
        .unwrap();
        registry.start("lazy", VOICE_CALL, invite, 0).unwrap();
        // A read in the second after the ring window, before the sweeper runs, ends the call.
        registry.calls_for("caller", crate::calls::RING_TIMEOUT_MS);
        // Each frame is the call as it was when it changed: the ringing one still has its invite.
        let ringing = callee.try_recv().unwrap();
        assert_eq!(ringing.frame_type, "call");
        assert_eq!(ringing.call.state, CallState::Ringing);
        assert!(ringing.call.invite.is_some());
        let missed = callee.try_recv().unwrap();
        assert_eq!(missed.call.state, CallState::Ended);
        assert_eq!(missed.call.end_reason.as_deref(), Some("missed"));
        assert!(missed.call.invite.is_none());
        assert!(callee.try_recv().is_err());
        assert!(caller.try_recv().unwrap().call.invite.is_none());
        assert_eq!(
            caller.try_recv().unwrap().call.end_reason.as_deref(),
            Some("missed")
        );
    }

    #[tokio::test]
    async fn an_invite_keeps_no_field_only_the_broker_attests() {
        let router = calls_router(std::sync::Arc::new(Broker::new()));
        let (alice, bob, _) = call_pair(&router).await;
        let mut invite = call_invite(&alice, &bob.account_id);
        let signature = invite["envelope_signature"].clone();
        let attested = [
            ("server_sequence", json!(7)),
            ("delegated_by", json!(alice.account_id)),
            ("accepted_at_ms", json!(1)),
            ("push_behavior", json!("notify")),
            ("push_preview", json!("Pick up")),
        ];
        for (field, value) in &attested {
            invite[*field] = value.clone();
        }
        let body = json!({
            "call_id": crate::calls::new_call_id(),
            "media": "audio",
            "invite": invite,
        });
        let (status, started) =
            call(&router, alice.request("POST", "/v1/calls", &body.to_string())).await;
        assert_eq!(status, StatusCode::OK, "{started}");
        let (_, calls) = call(&router, bob.request("GET", "/v1/calls", "")).await;
        let seen = &calls["calls"][0]["invite"];
        assert_eq!(seen["envelope_signature"], signature);
        for (field, _) in attested {
            assert!(seen.get(field).is_none(), "{field}: {seen}");
        }
    }

    #[tokio::test]
    async fn ringing_that_fails_does_not_fail_the_call() {
        let dir = accounts_dir("ringing-fails");
        let path = dir.join("broker.sqlite3");
        let broker = std::sync::Arc::new(Broker::new_persistent(&path).unwrap());
        let apns = std::sync::Arc::new(crate::apns::ApnsClient::for_tests());
        let router = calls_router_with_apns(broker, Some(apns));
        let (alice, bob, _) = call_pair(&router).await;
        // What ringing reads is gone; nothing is ever sent to APNs.
        rusqlite::Connection::open(&path)
            .unwrap()
            .execute_batch("DROP TABLE device_voip_tokens")
            .unwrap();
        let (status, started) = place_call(&router, &alice, &bob.account_id, None).await;
        assert_eq!(status, StatusCode::OK, "{started}");
        let (_, calls) = call(&router, bob.request("GET", "/v1/calls", "")).await;
        assert_eq!(
            call_ids(&calls["calls"]),
            [started["call"]["call_id"].as_str().unwrap()]
        );
        let _ = std::fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn a_bot_never_answers_a_call_whose_invite_does_not_open() {
        use crate::protocol::CallState;
        unsafe { std::env::set_var("TAO_BOT_MASTER_KEY", encode_b64(&[7u8; 32])) };
        let broker = std::sync::Arc::new(Broker::new());
        let bot = broker.create_bot(Some("Bot".to_string())).unwrap();
        let router = calls_router(broker.clone());
        let human = HttpIdentity::new("alice-phone");
        register_named(&router, &human, "Alice").await;
        let request = json!({"target_account_id": bot.account_id}).to_string();
        let (status, _) = call(
            &router,
            human.request("POST", "/v1/subscriptions/request", &request),
        )
        .await;
        assert_eq!(status, StatusCode::OK);
        let as_bot = |method: &str, path: &str, body: &str| {
            Request::builder()
                .method(method)
                .uri(path)
                .header("authorization", format!("Bearer {}", bot.token))
                .header("content-type", "application/json")
                .body(Body::from(body.to_string()))
                .unwrap()
        };

        // A signed invite whose sealed part is garbage is refused at once for a bot callee.
        let (status, refused) = place_call(&router, &human, &bot.account_id, None).await;
        assert_eq!(status, StatusCode::BAD_REQUEST);
        assert_eq!(
            refused,
            json!({"error": "the call invite does not open for the bot"})
        );
        let (_, polled) = call(&router, as_bot("GET", "/v1/bot-api/calls?wait=0", "")).await;
        assert_eq!(polled["calls"], json!([]));

        // A bot does not call itself.
        let itself = json!({"recipient_account_id": bot.account_id}).to_string();
        let (status, body) = call(&router, as_bot("POST", "/v1/bot-api/calls", &itself)).await;
        assert_eq!(status, StatusCode::BAD_REQUEST);
        assert_eq!(body, json!({"error": "an account cannot call itself"}));

        // An invite that stops opening after the call started (the bot's keys changed, say) ends
        // the call as failed the moment the bot reads it, and it is never answered.
        let registry = crate::calls::CallRegistry::default();
        let now = crate::clock::unix_millis();
        let garbage: MessageEnvelope =
            serde_json::from_value(call_invite(&human, &bot.account_id)).unwrap();
        let ringing = registry.start("garbage", VOICE_CALL, garbage, now).unwrap();
        assert_eq!(
            super::open_bot_call_key(&broker, &registry, &bot.account_id, &ringing).unwrap(),
            None
        );
        let ended = registry.get("garbage", &bot.account_id, now).unwrap();
        assert_eq!(ended.state, CallState::Ended);
        assert_eq!(ended.end_reason.as_deref(), Some("failed"));
        assert_eq!(ended.ended_by_account_id, Some(bot.account_id.clone()));
        assert_eq!(
            super::open_bot_call_key(&broker, &registry, &bot.account_id, &ended).unwrap(),
            None
        );
        assert_eq!(registry.get("garbage", &bot.account_id, now).unwrap(), ended);
        // The bot's own call is not one it opens; one sealed for it opens.
        let (outgoing, _) = broker
            .bot_call_invite(&bot.account_id, &human.account_id, "outgoing", "audio")
            .unwrap();
        let outgoing = registry.start("outgoing", VOICE_CALL, outgoing, now).unwrap();
        assert_eq!(
            super::open_bot_call_key(&broker, &registry, &bot.account_id, &outgoing).unwrap(),
            None
        );
        assert_eq!(
            registry.get("outgoing", &bot.account_id, now).unwrap().state,
            CallState::Ringing
        );
        // One ringing call per pair: the bot's own call ends before the person calls.
        registry
            .end("outgoing", &bot.account_id, "cancelled", now)
            .unwrap();
        let key = encode_b64(&[9u8; 32]);
        let sealed = invite_for_bot(&human, &bot, "sealed", &key);
        let sealed = registry.start("sealed", VOICE_CALL, sealed, now).unwrap();
        assert_eq!(
            super::open_bot_call_key(&broker, &registry, &bot.account_id, &sealed).unwrap(),
            Some(key)
        );
    }

    // Read state (docs/protocol.md "Read State").

    fn read_path(peer: &str) -> String {
        format!("/v1/chats/{peer}/read")
    }

    async fn reported(router: &Router, device: &HttpIdentity, peer: &str, body: Value) -> Value {
        let (status, row) =
            call(router, device.request("PUT", &read_path(peer), &body.to_string())).await;
        assert_eq!(status, StatusCode::OK, "{row}");
        row
    }

    async fn read_state_of(router: &Router, device: &HttpIdentity) -> Value {
        let (status, state) = call(router, device.request("GET", "/v1/read-state", "")).await;
        assert_eq!(status, StatusCode::OK, "{state}");
        state
    }

    fn position(row: &Value) -> (i64, bool, i64) {
        (
            row["server_sequence"].as_i64().unwrap(),
            row["unread"].as_bool().unwrap(),
            row["revision"].as_i64().unwrap(),
        )
    }

    #[tokio::test]
    async fn a_read_position_only_moves_forward() {
        let router = super::router();
        let alice = HttpIdentity::new("alice-phone");
        let bob = HttpIdentity::new("bob");
        register(&router, &alice).await;
        let alice_mac = add_named_device(&router, &alice, "alice-mac", "Alice's Mac").await;
        register(&router, &bob).await;

        let first = reported(&router, &alice, &bob.account_id, json!({ "server_sequence": 10 })).await;
        assert_eq!(
            first.as_object().unwrap().keys().collect::<Vec<_>>(),
            [
                "peer_account_id",
                "revision",
                "server_sequence",
                "unread",
                "updated_at",
                "updated_by_device_id"
            ]
        );
        assert_eq!(first["peer_account_id"], json!(bob.account_id));
        assert_eq!(position(&first), (10, false, 1));
        assert_eq!(first["updated_by_device_id"], json!("alice-phone"));
        assert!(first["updated_at"].as_i64().unwrap() > 100_000_000_000);

        // A device behind the others reports less: the stored, higher row answers, untouched.
        let stale =
            reported(&router, &alice_mac, &bob.account_id, json!({ "server_sequence": 5 })).await;
        assert_eq!(stale, first);
        let again =
            reported(&router, &alice_mac, &bob.account_id, json!({ "server_sequence": 10 })).await;
        assert_eq!(again, first);
        assert_eq!(
            read_state_of(&router, &alice_mac).await,
            json!({ "revision": 1, "chats": [first] })
        );

        let ahead =
            reported(&router, &alice_mac, &bob.account_id, json!({ "server_sequence": 12 })).await;
        assert_eq!(position(&ahead), (12, false, 2));
        assert_eq!(ahead["updated_by_device_id"], json!("alice-mac"));
        assert!(ahead["updated_at"].as_i64() >= first["updated_at"].as_i64());
        assert_eq!(
            read_state_of(&router, &alice).await,
            json!({ "revision": 2, "chats": [ahead] })
        );
    }

    #[tokio::test]
    async fn mark_as_unread_and_what_clears_it() {
        let router = super::router();
        let alice = HttpIdentity::new("alice-phone");
        let bob = HttpIdentity::new("bob");
        let carol = HttpIdentity::new("carol");
        register(&router, &alice).await;
        let alice_mac = add_named_device(&router, &alice, "alice-mac", "Alice's Mac").await;
        register(&router, &bob).await;
        register(&router, &carol).await;
        let peer = bob.account_id.as_str();

        // Marked unread before any position: the row starts at 0.
        let marked = reported(&router, &alice_mac, peer, json!({ "unread": true })).await;
        assert_eq!(position(&marked), (0, true, 1));
        assert_eq!(reported(&router, &alice, peer, json!({ "unread": true })).await, marked);

        // Any position clears it, also one that does not move the row's.
        let cleared = reported(&router, &alice, peer, json!({ "server_sequence": 0 })).await;
        assert_eq!(position(&cleared), (0, false, 2));
        assert_eq!(cleared["updated_by_device_id"], json!("alice-phone"));

        let moved = reported(&router, &alice, peer, json!({ "server_sequence": 30 })).await;
        assert_eq!(position(&moved), (30, false, 3));
        // Marking unread keeps the position.
        let marked = reported(&router, &alice_mac, peer, json!({ "unread": true })).await;
        assert_eq!(position(&marked), (30, true, 4));
        // A lower position does not move the row back, but the chat was opened: no longer unread.
        let opened = reported(&router, &alice, peer, json!({ "server_sequence": 7 })).await;
        assert_eq!(position(&opened), (30, false, 5));
        // Both at once: the position moves and the chat stays marked.
        let both = json!({ "server_sequence": 40, "unread": true });
        let marked_at = reported(&router, &alice_mac, peer, both.clone()).await;
        assert_eq!(position(&marked_at), (40, true, 6));
        assert_eq!(reported(&router, &alice, peer, both).await, marked_at);

        // Both on a new row; unknown fields are ignored and null is the same as leaving a field out.
        let fresh = reported(
            &router,
            &alice_mac,
            &carol.account_id,
            json!({ "server_sequence": 3, "unread": true, "extra": "ignored" }),
        )
        .await;
        assert_eq!(position(&fresh), (3, true, 7));
        let nulls = reported(
            &router,
            &alice_mac,
            &carol.account_id,
            json!({ "server_sequence": 3, "unread": null }),
        )
        .await;
        assert_eq!(position(&nulls), (3, false, 8));
    }

    #[tokio::test]
    async fn read_reports_the_broker_refuses() {
        let router = super::router();
        let alice = HttpIdentity::new("alice");
        let bob = HttpIdentity::new("bob");
        register(&router, &alice).await;
        register(&router, &bob).await;
        let path = read_path(&bob.account_id);
        let needs = "read report needs server_sequence or unread";
        let not_a_position = "server_sequence must be a non-negative integer";
        for (body, error) in [
            (r#"{}"#, needs),
            (r#"{"server_sequence":null,"unread":null}"#, needs),
            (r#"{"other":1}"#, needs),
            (r#"{"server_sequence":-1}"#, not_a_position),
            (r#"{"server_sequence":1.5}"#, not_a_position),
            (r#"{"server_sequence":2.0}"#, not_a_position),
            (r#"{"server_sequence":"5"}"#, not_a_position),
            (r#"{"server_sequence":true}"#, not_a_position),
            (r#"{"server_sequence":9223372036854775808}"#, not_a_position),
            (r#"{"server_sequence":[1]}"#, not_a_position),
            (r#"{"unread":false}"#, "unread must be true"),
            (r#"{"unread":"true"}"#, "unread must be true"),
            (r#"{"unread":1}"#, "unread must be true"),
            (r#"{"server_sequence":4,"unread":false}"#, "unread must be true"),
            ("[1]", "read report must be a JSON object"),
            (r#""read""#, "read report must be a JSON object"),
            ("7", "read report must be a JSON object"),
        ] {
            assert_eq!(
                call(&router, alice.request("PUT", &path, body)).await,
                (StatusCode::BAD_REQUEST, json!({ "error": error })),
                "{body}"
            );
        }
        for body in ["", "{"] {
            let (status, answer) = call(&router, alice.request("PUT", &path, body)).await;
            assert_eq!(status, StatusCode::BAD_REQUEST, "{body}");
            assert!(answer["error"].as_str().unwrap().starts_with("invalid json: "), "{answer}");
        }

        // A chat with an account the broker does not know: the pins route's answer.
        let unknown_account = "x".repeat(300);
        for unknown in ["nobody", unknown_account.as_str()] {
            let body = json!({ "server_sequence": 1 }).to_string();
            assert_eq!(
                call(&router, alice.request("PUT", &read_path(unknown), &body)).await,
                (StatusCode::NOT_FOUND, json!({ "error": "account not found" }))
            );
            let pins = format!("/v1/chats/{unknown}/pins");
            assert_eq!(
                call(&router, alice.request("GET", &pins, "")).await,
                (StatusCode::NOT_FOUND, json!({ "error": "account not found" }))
            );
        }

        // Signed, like every account API.
        let unsigned = Request::put(path.as_str())
            .header("content-type", "application/json")
            .body(Body::from(r#"{"server_sequence":1}"#))
            .unwrap();
        assert_eq!(call(&router, unsigned).await.0, StatusCode::UNAUTHORIZED);
        let unsigned = Request::get("/v1/read-state").body(Body::empty()).unwrap();
        assert_eq!(call(&router, unsigned).await.0, StatusCode::UNAUTHORIZED);
        assert_eq!(
            read_state_of(&router, &alice).await,
            json!({ "revision": 0, "chats": [] })
        );
    }

    #[tokio::test]
    async fn we_saved_messages_and_strangers_need_no_roster() {
        let router = super::router();
        let alice = HttpIdentity::new("alice");
        let bob = HttpIdentity::new("bob");
        register(&router, &alice).await;
        register(&router, &bob).await;
        // No subscription, no roster entry, no membership in We: a position is kept for any chat.
        let we = reported(&router, &alice, "we", json!({ "server_sequence": 4 })).await;
        let saved =
            reported(&router, &alice, &alice.account_id, json!({ "server_sequence": 9 })).await;
        let stranger = reported(&router, &alice, &bob.account_id, json!({ "unread": true })).await;
        assert_eq!(we["peer_account_id"], json!("we"));
        assert_eq!(saved["peer_account_id"], json!(alice.account_id));
        assert_eq!(
            [&we, &saved, &stranger].map(|row| row["revision"].as_i64().unwrap()),
            [1, 2, 3]
        );

        let state = read_state_of(&router, &alice).await;
        assert_eq!(state["revision"], json!(3));
        let mut by_chat = vec![we, saved, stranger];
        by_chat.sort_by_key(|row| row["peer_account_id"].as_str().unwrap().to_string());
        assert_eq!(state["chats"], json!(by_chat));

        // The rows are the account's own: Bob sees none of them.
        assert_eq!(
            read_state_of(&router, &bob).await,
            json!({ "revision": 0, "chats": [] })
        );
        let theirs =
            reported(&router, &bob, &alice.account_id, json!({ "server_sequence": 2 })).await;
        assert_eq!(theirs["revision"], json!(1));
        assert_eq!(
            read_state_of(&router, &bob).await,
            json!({ "revision": 1, "chats": [theirs] })
        );
        assert_eq!(read_state_of(&router, &alice).await["revision"], json!(3));
    }

    #[tokio::test]
    async fn the_inbox_shows_the_read_state_revision_once_there_is_one() {
        let router = super::router();
        let alice = HttpIdentity::new("alice-phone");
        let bob = HttpIdentity::new("bob");
        register(&router, &alice).await;
        let alice_mac = add_named_device(&router, &alice, "alice-mac", "Alice's Mac").await;
        register(&router, &bob).await;
        assert!(server_info_capabilities(&router).await.contains(&json!("read-state")));

        // The second device is news to the account (docs/protocol.md "System messages").
        let system = inbox_body(&router, &alice_mac).await["system_revision"].clone();
        assert!(system.as_i64().is_some_and(|revision| revision > 0), "{system}");
        assert_eq!(
            inbox_body(&router, &alice_mac).await,
            json!({ "messages": [], "system_revision": system })
        );
        reported(&router, &alice, &bob.account_id, json!({ "server_sequence": 3 })).await;
        assert_eq!(
            inbox_body(&router, &alice_mac).await,
            json!({ "messages": [], "read_state_revision": 1, "system_revision": system })
        );
        reported(&router, &alice, "we", json!({ "unread": true })).await;
        assert_eq!(inbox_body(&router, &alice_mac).await["read_state_revision"], json!(2));
        // Nothing changed, nothing to fetch.
        reported(&router, &alice, "we", json!({ "unread": true })).await;
        assert_eq!(inbox_body(&router, &alice_mac).await["read_state_revision"], json!(2));
        assert!(inbox_body(&router, &bob).await.get("read_state_revision").is_none());
    }

    #[tokio::test]
    async fn read_state_rows_go_with_their_account() {
        let path = accounts_dir("read-state").join("broker.sqlite3");
        let router =
            super::router_with_broker(std::sync::Arc::new(Broker::new_persistent(&path).unwrap()));
        let alice = HttpIdentity::new("alice");
        let bob = HttpIdentity::new("bob");
        register(&router, &alice).await;
        register(&router, &bob).await;
        reported(&router, &alice, &bob.account_id, json!({ "server_sequence": 5 })).await;
        reported(&router, &alice, "we", json!({ "server_sequence": 6 })).await;
        let kept =
            reported(&router, &bob, &alice.account_id, json!({ "server_sequence": 7 })).await;

        let (status, body) = call(&router, alice.request("DELETE", "/v1/accounts/me", "")).await;
        assert_eq!(status, StatusCode::OK, "{body}");
        // Alice's rows are gone. Bob's row about the chat with her is his and stays, so his
        // revision never falls; Alice's id can never come back to that chat.
        let owners = "SELECT COUNT(*) FROM chat_read_state WHERE owner_account_id = ?1";
        assert_eq!(count(&path, owners, &[&alice.account_id]), 0);
        assert_eq!(count(&path, owners, &[&bob.account_id]), 1);
        assert_eq!(
            read_state_of(&router, &bob).await,
            json!({ "revision": 1, "chats": [kept] })
        );
        // A chat with a deleted account takes no new reports.
        let body = json!({ "server_sequence": 9 }).to_string();
        assert_eq!(
            call(&router, bob.request("PUT", &read_path(&alice.account_id), &body)).await,
            (StatusCode::NOT_FOUND, json!({ "error": "account not found" }))
        );
    }

    // ---- Invites and circles (docs/protocol.md "Invites", "Account circles"; tests/test_invites.py) ----

    fn invite_router(mode: crate::store::RegistrationMode, admin: Option<&str>) -> (std::sync::Arc<Broker>, Router) {
        unsafe { std::env::set_var("TAO_ADMIN_TOKEN", SERVER_ADMIN_TOKEN) };
        let broker = std::sync::Arc::new(
            Broker::new()
                .with_registration_mode(mode)
                .with_admin_account_id(admin)
                .with_public_base_url("https://taos.example"),
        );
        (broker.clone(), super::router_with_broker(broker))
    }

    /// `identity`'s registration with an `invite_code` (outside the signature), optionally with a
    /// token header.
    fn registration_request(identity: &HttpIdentity, code: Option<&str>, token: Option<&str>) -> Request<Body> {
        let mut body: Value = serde_json::from_str(&identity.registration()).unwrap();
        if let Some(code) = code {
            body["invite_code"] = json!(code);
        }
        let mut request = Request::post("/v1/accounts").header("content-type", "application/json");
        if let Some(token) = token {
            request = request.header("x-tao-admin-token", token);
        }
        request.body(Body::from(body.to_string())).unwrap()
    }

    async fn create_invite(router: &Router, body: Value) -> Value {
        let (status, invite) = call(
            router,
            with_token("POST", "/v1/server-admin/invites", SERVER_ADMIN_TOKEN, &body.to_string()),
        )
        .await;
        assert_eq!(status, StatusCode::OK, "{invite}");
        invite
    }

    async fn invites_by_token(router: &Router) -> Vec<Value> {
        let (status, body) =
            call(router, with_token("GET", "/v1/server-admin/invites", SERVER_ADMIN_TOKEN, "")).await;
        assert_eq!(status, StatusCode::OK, "{body}");
        body["invites"].as_array().unwrap().clone()
    }

    async fn snapshot_by_token(router: &Router) -> Value {
        let (status, body) =
            call(router, with_token("GET", "/v1/server-admin", SERVER_ADMIN_TOKEN, "")).await;
        assert_eq!(status, StatusCode::OK, "{body}");
        body
    }

    fn circle_of(snapshot: &Value, account_id: &str) -> Value {
        for list in ["people", "bots"] {
            for row in snapshot[list].as_array().unwrap() {
                if row["account_id"] == account_id {
                    return row["circle"].clone();
                }
            }
        }
        panic!("{account_id} is not in the snapshot")
    }

    #[tokio::test]
    async fn invite_mode_answers_409_and_410_before_any_invitation_rule() {
        let (_, router) = invite_router(crate::store::RegistrationMode::Invite, None);
        let alice = HttpIdentity::new("alice-phone");
        // The operator's token registers without an invitation.
        let (status, body) = call(&router, registration_request(&alice, None, Some(SERVER_ADMIN_TOKEN))).await;
        assert_eq!(status, StatusCode::OK, "{body}");
        assert_eq!(body, json!({"account_id": alice.account_id}));
        add_device(&router, &alice).await;

        // Clients send POST /v1/accounts again on every sync, with no code: still 409.
        for request in [
            registration_request(&alice, None, None),
            registration_request(&alice, Some("NoSuchInvite0000000000"), None),
            registration_request(&alice, None, Some("wrong-token")),
        ] {
            assert_eq!(
                call(&router, request).await,
                (StatusCode::CONFLICT, json!({"error": "account already exists"}))
            );
        }

        let (status, _) = call(&router, alice.request("DELETE", "/v1/accounts/me", "")).await;
        assert_eq!(status, StatusCode::OK);
        for request in [
            registration_request(&alice, None, None),
            registration_request(&alice, None, Some(SERVER_ADMIN_TOKEN)),
            registration_request(&alice, Some("NoSuchInvite0000000000"), Some("wrong-token")),
        ] {
            assert_eq!(
                call(&router, request).await,
                (StatusCode::GONE, json!({"error": "account deleted"}))
            );
        }

        // A new account: a wrong token is refused, nothing at all needs an invitation.
        let bob = HttpIdentity::new("bob-phone");
        assert_eq!(
            call(&router, registration_request(&bob, None, Some("wrong-token"))).await,
            (StatusCode::UNAUTHORIZED, json!({"error": "invalid admin token"}))
        );
        assert_eq!(
            call(&router, registration_request(&bob, None, None)).await,
            (StatusCode::FORBIDDEN, json!({"error": "invite_required"}))
        );
        assert_eq!(
            call(&router, registration_request(&bob, Some(""), None)).await,
            (StatusCode::FORBIDDEN, json!({"error": "invite_required"})),
            "an empty code is no code"
        );
    }

    #[tokio::test]
    async fn invitations_register_once_and_carry_their_circle() {
        let (broker, router) = invite_router(crate::store::RegistrationMode::Invite, None);
        let info = call(&router, Request::get("/v1/server-info").body(Body::empty()).unwrap()).await.1;
        assert_eq!(info["registration"], "invite");
        assert!(info["capabilities"].as_array().unwrap().contains(&json!("invites")));

        let invite = create_invite(&router, json!({"circle": "outer", "label": " Carol "})).await;
        let code = invite["code"].as_str().unwrap().to_string();
        assert_eq!(code.len(), 20);
        assert!(code.bytes().all(|byte| byte.is_ascii_alphanumeric()));
        assert_eq!(invite["label"], "Carol");
        assert_eq!(invite["circle"], "outer");
        assert_eq!(invite["max_uses"], 1);
        assert_eq!(invite["use_count"], 0);
        assert_eq!(invite["status"], "active");
        assert_eq!(invite["revoked_at"], Value::Null);
        assert_eq!(invite["uses"], json!([]));
        assert_eq!(
            invite["expires_at"].as_i64().unwrap() - invite["created_at"].as_i64().unwrap(),
            168 * 3_600_000
        );
        assert_eq!(
            invite["link"],
            format!("taos://invite?server=https%3A%2F%2Ftaos.example&code={code}")
        );
        assert_eq!(invite["https_link"], format!("https://taos.example/invite/{code}"));

        // Unknown and malformed codes are invalid alike.
        let carol = HttpIdentity::new("carol-phone");
        for bad in ["NoSuchInvite0000000000", "short", "has spaces in it 0000", "ünïcödé0000000000000"] {
            assert_eq!(
                call(&router, registration_request(&carol, Some(bad), None)).await,
                (StatusCode::FORBIDDEN, json!({"error": "invite_invalid"})),
                "{bad}"
            );
        }
        let (status, body) = call(&router, registration_request(&carol, Some(&format!(" {code} ")), None)).await;
        assert_eq!(status, StatusCode::OK, "{body}");
        add_device(&router, &carol).await;
        assert!(broker.is_outer(&carol.account_id).unwrap());

        // Used up: the next one is refused, and the list says who used it.
        let dave = HttpIdentity::new("dave-phone");
        assert_eq!(
            call(&router, registration_request(&dave, Some(&code), None)).await,
            (StatusCode::FORBIDDEN, json!({"error": "invite_invalid"}))
        );
        let profile = json!({"display_name": "Carol"}).to_string();
        assert_eq!(call(&router, carol.request("PUT", "/v1/accounts/me/profile", &profile)).await.0, StatusCode::OK);
        let listed = invites_by_token(&router).await;
        assert_eq!(listed.len(), 1);
        assert_eq!(listed[0]["status"], "used");
        assert_eq!(listed[0]["use_count"], 1);
        assert_eq!(listed[0]["uses"].as_array().unwrap().len(), 1);
        assert_eq!(listed[0]["uses"][0]["account_id"], carol.account_id);
        assert_eq!(listed[0]["uses"][0]["display_name"], "Carol");
        assert!(listed[0]["uses"][0]["used_at"].is_i64());

        let snapshot = snapshot_by_token(&router).await;
        assert_eq!(snapshot["registration"], "invite");
        assert_eq!(snapshot["invites"], json!(listed));
        assert_eq!(circle_of(&snapshot, &carol.account_id), "outer");
        let config = snapshot["config"].as_array().unwrap();
        assert!(config.contains(&json!({"group": "access", "name": "TAO_REGISTRATION",
            "value": "invite", "is_set": false, "secret": false})));

        // Expired.
        let expired = create_invite(&router, json!({"circle": "member", "max_uses": 3})).await;
        let expired_code = expired["code"].as_str().unwrap();
        broker.execute_for_test(&format!("UPDATE invites SET expires_at = 1 WHERE code = '{expired_code}'"));
        assert_eq!(
            call(&router, registration_request(&dave, Some(expired_code), None)).await,
            (StatusCode::FORBIDDEN, json!({"error": "invite_invalid"}))
        );
        let listed = invites_by_token(&router).await;
        assert_eq!(listed[0]["code"], expired_code, "newest first");
        assert_eq!(listed[0]["status"], "expired");

        // A member invitation for several people: each gets a member circle row.
        let shared = create_invite(&router, json!({"circle": "member", "max_uses": 2, "expires_in_hours": 1})).await;
        let shared_code = shared["code"].as_str().unwrap();
        assert_eq!(call(&router, registration_request(&dave, Some(shared_code), None)).await.0, StatusCode::OK);
        assert!(!broker.is_outer(&dave.account_id).unwrap());
    }

    #[tokio::test]
    async fn revoked_invitations_stop_working_at_once() {
        let (_, router) = invite_router(crate::store::RegistrationMode::Invite, None);
        let invite = create_invite(&router, json!({"circle": "member", "max_uses": 5})).await;
        let code = invite["code"].as_str().unwrap().to_string();
        let lookup = |code: String| Request::get(format!("/v1/invites/{code}")).body(Body::empty()).unwrap();
        assert_eq!(call(&router, lookup(code.clone())).await.1["valid"], true);

        let revoke = |code: &str| with_token("DELETE", &format!("/v1/server-admin/invites/{code}"), SERVER_ADMIN_TOKEN, "");
        assert_eq!(call(&router, revoke(&code)).await, (StatusCode::OK, json!({"code": code, "revoked": true})));
        assert_eq!(call(&router, revoke(&code)).await, (StatusCode::OK, json!({"code": code, "revoked": false})));
        assert_eq!(
            call(&router, revoke("NoSuchInvite0000000000")).await,
            (StatusCode::NOT_FOUND, json!({"error": "invite not found"}))
        );
        let erin = HttpIdentity::new("erin-phone");
        assert_eq!(
            call(&router, registration_request(&erin, Some(&code), None)).await,
            (StatusCode::FORBIDDEN, json!({"error": "invite_invalid"}))
        );
        assert_eq!(
            call(&router, lookup(code.clone())).await.1,
            json!({"valid": false, "server_name": "taos.example", "server": "https://taos.example", "expires_at": null})
        );
        let listed = invites_by_token(&router).await;
        assert_eq!(listed[0]["status"], "revoked");
        assert!(listed[0]["revoked_at"].is_i64());
    }

    #[tokio::test]
    async fn open_registration_takes_an_invitation_but_refuses_a_bad_one() {
        let (broker, router) = invite_router(crate::store::RegistrationMode::Open, None);
        let info = call(&router, Request::get("/v1/server-info").body(Body::empty()).unwrap()).await.1;
        assert_eq!(info["registration"], "open");
        assert!(info["capabilities"].as_array().unwrap().contains(&json!("invites")));
        let anna = HttpIdentity::new("anna");
        register(&router, &anna).await;
        assert!(!broker.is_outer(&anna.account_id).unwrap());

        let boris = HttpIdentity::new("boris");
        assert_eq!(
            call(&router, registration_request(&boris, Some("NoSuchInvite0000000000"), None)).await,
            (StatusCode::FORBIDDEN, json!({"error": "invite_invalid"}))
        );
        let invite = create_invite(&router, json!({"circle": "outer"})).await;
        assert_eq!(
            call(&router, registration_request(&boris, invite["code"].as_str(), None)).await.0,
            StatusCode::OK
        );
        assert!(broker.is_outer(&boris.account_id).unwrap());
        assert_eq!(circle_of(&snapshot_by_token(&router).await, &anna.account_id), "member");
    }

    #[tokio::test]
    async fn the_operator_registers_without_an_invitation_and_may_still_use_one() {
        let (broker, router) = invite_router(crate::store::RegistrationMode::Invite, None);
        let bot = HttpIdentity::new("bot");
        assert_eq!(call(&router, registration_request(&bot, None, Some(SERVER_ADMIN_TOKEN))).await.0, StatusCode::OK);
        assert!(!broker.is_outer(&bot.account_id).unwrap());
        let guest = HttpIdentity::new("guest");
        assert_eq!(
            call(&router, registration_request(&guest, Some("NoSuchInvite0000000000"), Some(SERVER_ADMIN_TOKEN))).await,
            (StatusCode::FORBIDDEN, json!({"error": "invite_invalid"}))
        );
        let invite = create_invite(&router, json!({"circle": "outer"})).await;
        assert_eq!(
            call(&router, registration_request(&guest, invite["code"].as_str(), Some(SERVER_ADMIN_TOKEN))).await.0,
            StatusCode::OK
        );
        assert!(broker.is_outer(&guest.account_id).unwrap());
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 4)]
    async fn racing_registrations_get_only_the_uses_an_invitation_has() {
        let (broker, router) = invite_router(crate::store::RegistrationMode::Invite, None);
        let invite = create_invite(&router, json!({"circle": "outer", "max_uses": 3})).await;
        let code = invite["code"].as_str().unwrap().to_string();
        let mut tasks = Vec::new();
        for index in 0..12 {
            let router = router.clone();
            let identity = HttpIdentity::new(&format!("racer-{index}"));
            let request = registration_request(&identity, Some(&code), None);
            tasks.push(tokio::spawn(async move { call(&router, request).await }));
        }
        let mut accepted = 0;
        for task in tasks {
            match task.await.unwrap() {
                (StatusCode::OK, _) => accepted += 1,
                answer => assert_eq!(answer, (StatusCode::FORBIDDEN, json!({"error": "invite_invalid"}))),
            }
        }
        assert_eq!(accepted, 3);
        let listed = broker.invites().unwrap();
        assert_eq!(listed[0].use_count, 3);
        assert_eq!(listed[0].uses.len(), 3);
        assert_eq!(listed[0].status, "used");
    }

    #[tokio::test]
    async fn the_public_lookup_says_little_and_is_rate_limited() {
        let (_, router) = invite_router(crate::store::RegistrationMode::Invite, None);
        let invite = create_invite(&router, json!({"circle": "outer", "label": "secret label"})).await;
        let code = invite["code"].as_str().unwrap();
        let lookup = |code: &str| Request::get(format!("/v1/invites/{code}")).body(Body::empty()).unwrap();
        let response = router.clone().oneshot(lookup(code)).await.unwrap();
        assert_eq!(response.status(), StatusCode::OK);
        assert_eq!(response.headers()["cache-control"], "no-store");
        let body: Value = serde_json::from_slice(&axum::body::to_bytes(response.into_body(), usize::MAX).await.unwrap()).unwrap();
        assert_eq!(
            body,
            json!({"valid": true, "server_name": "taos.example", "server": "https://taos.example",
                   "expires_at": invite["expires_at"], "token": invite["token"]})
        );
        for bad in ["NoSuchInvite0000000000", "x"] {
            assert_eq!(call(&router, lookup(bad)).await.1["valid"], false);
        }
        // 3 lookups so far; the window holds 60.
        for _ in 3..60 {
            assert_eq!(call(&router, lookup(code)).await.0, StatusCode::OK);
        }
        assert_eq!(
            call(&router, lookup(code)).await,
            (StatusCode::TOO_MANY_REQUESTS, json!({"error": "too many invite lookups"}))
        );
    }

    /// docs/protocol.md "App lock interval": server-info always names it — an hour by default — and
    /// the Server Admin configuration shows the value in effect in its own group.
    #[tokio::test]
    async fn server_info_names_the_app_lock_interval() {
        unsafe { std::env::set_var("TAO_ADMIN_TOKEN", SERVER_ADMIN_TOKEN) };
        let router = super::router_with_broker(std::sync::Arc::new(Broker::new()));
        let info = call(&router, Request::get("/v1/server-info").body(Body::empty()).unwrap()).await.1;
        let expected = super::app_lock_min_interval_seconds();
        assert_eq!(info["app_lock"], json!({"min_interval_seconds": expected}));
        if std::env::var("TAO_APP_LOCK_MIN_INTERVAL_SECONDS").is_err() {
            assert_eq!(expected, 3600);
        }
        let config = snapshot_by_token(&router).await["config"].as_array().unwrap().clone();
        let row = config
            .iter()
            .find(|row| row["name"] == "TAO_APP_LOCK_MIN_INTERVAL_SECONDS")
            .unwrap()
            .clone();
        assert_eq!(row["group"], "app_lock");
        assert_eq!(row["value"], expected.to_string());
        assert_eq!(row["secret"], false);
    }

    #[test]
    fn the_app_lock_interval_is_an_hour_unless_set_and_a_day_at_most() {
        use super::app_lock_min_interval_from as interval;
        assert_eq!(interval(None), 3600);
        assert_eq!(interval(Some("")), 3600);
        assert_eq!(interval(Some("soon")), 3600);
        assert_eq!(interval(Some("-5")), 3600);
        assert_eq!(interval(Some("1.5")), 3600);
        assert_eq!(interval(Some("0")), 0);
        assert_eq!(interval(Some(" 900 ")), 900);
        assert_eq!(interval(Some("86400")), 86_400);
        assert_eq!(interval(Some("999999999")), 86_400);
    }

    #[tokio::test]
    async fn the_install_url_is_named_only_when_set() {
        unsafe { std::env::set_var("TAO_ADMIN_TOKEN", SERVER_ADMIN_TOKEN) };
        for install_url in [Some("https://get.taos.example/download"), None] {
            let broker = std::sync::Arc::new(
                Broker::new()
                    .with_registration_mode(crate::store::RegistrationMode::Invite)
                    .with_public_base_url("https://taos.example")
                    .with_install_url(install_url),
            );
            let router = super::router_with_broker(broker.clone());
            let invite = create_invite(&router, json!({"circle": "member"})).await;
            let code = invite["code"].as_str().unwrap();
            let lookup = call(&router, Request::get(format!("/v1/invites/{code}")).body(Body::empty()).unwrap()).await.1;
            let info = call(&router, Request::get("/v1/server-info").body(Body::empty()).unwrap()).await.1;
            for answer in [&lookup, &info] {
                match install_url {
                    Some(url) => assert_eq!(answer["install_url"], url),
                    None => assert!(answer.get("install_url").is_none(), "omitted when unset: {answer}"),
                }
            }
            assert_eq!(lookup["valid"], true);
            let config = snapshot_by_token(&router).await["config"].as_array().unwrap().clone();
            let row = config.iter().find(|row| row["name"] == "TAO_INSTALL_URL").unwrap().clone();
            assert_eq!(row["value"], install_url.map_or(Value::Null, |url| json!(url)));
        }
    }

    #[tokio::test]
    async fn the_invite_landing_page_is_served_for_any_code() {
        let (_, router) = invite_router(crate::store::RegistrationMode::Invite, None);
        for code in ["7Gx2kQ9mPz4LwT1vRb8N", "anything"] {
            let response = router
                .clone()
                .oneshot(Request::get(format!("/invite/{code}")).body(Body::empty()).unwrap())
                .await
                .unwrap();
            assert_eq!(response.status(), StatusCode::OK);
            assert_eq!(response.headers()["referrer-policy"], "no-referrer");
            assert_eq!(response.headers()["cache-control"], "no-store");
            assert!(response.headers()["content-type"].to_str().unwrap().starts_with("text/html"));
            let page = axum::body::to_bytes(response.into_body(), usize::MAX).await.unwrap();
            assert_eq!(page.as_ref(), super::INVITE_HTML.as_bytes());
        }
        assert!(super::INVITE_HTML.contains("/v1/invites/"));
        assert!(super::INVITE_HTML.contains("taos://invite?server="));
    }

    #[tokio::test]
    async fn outer_accounts_never_join_we_and_leave_it_when_made_outer() {
        let admin = HttpIdentity::new("admin-phone");
        let (_, router) = invite_router(crate::store::RegistrationMode::Open, Some(&admin.account_id));
        let alice = HttpIdentity::new("alice");
        let bob = HttpIdentity::new("bob");
        let robo = HttpIdentity::new("robo");
        register_named(&router, &admin, "Admin").await;
        register_named(&router, &alice, "Alice").await;
        register_named(&router, &bob, "Bob").await;
        register_named(&router, &robo, "Robo").await;
        let declare_bot = json!({"kind": "bot"}).to_string();
        assert_eq!(call(&router, robo.request("PUT", "/v1/accounts/me/profile", &declare_bot)).await.0, StatusCode::OK);
        let members = json!({"account_ids": [alice.account_id, bob.account_id]}).to_string();
        assert_eq!(call(&router, admin.request("PUT", MEMBERS, &members)).await.0, StatusCode::OK);

        let circle_path = |id: &str| format!("/v1/server-admin/accounts/{id}/circle");
        let outer = json!({"circle": "outer"}).to_string();
        let (status, body) = call(&router, admin.request("PUT", &circle_path(&alice.account_id), &outer)).await;
        assert_eq!(status, StatusCode::OK, "{body}");
        assert_eq!(body["account_id"], alice.account_id);
        assert_eq!(body["circle"], "outer");
        assert_eq!(body["we_removed"], true);
        assert!(body["set_at"].is_i64());
        // Again: still outer, nothing left to remove.
        let (_, body) = call(&router, admin.request("PUT", &circle_path(&alice.account_id), &outer)).await;
        assert_eq!(body["we_removed"], false);

        let refused = (StatusCode::BAD_REQUEST, json!({"error": "outer accounts cannot join We"}));
        assert_eq!(
            call(&router, admin.request("PUT", &format!("{MEMBERS}/{}", alice.account_id), "")).await,
            refused
        );
        let both = json!({"account_ids": [bob.account_id, alice.account_id]}).to_string();
        assert_eq!(call(&router, admin.request("PUT", MEMBERS, &both)).await, refused);
        let (_, listed) = call(&router, admin.request("GET", MEMBERS, "")).await;
        assert_eq!(names(&listed["members"]), ["Bob"], "a refused list changes nothing");

        // The app's commands.
        let app = server_admin_app(&router, &admin).await;
        let instance = app["instance_id"].as_str().unwrap().to_string();
        assert_eq!(
            admin_event(&router, &admin, &instance, "e1", json!({"type": "we.add", "account_id": alice.account_id})).await,
            refused
        );
        assert_eq!(
            admin_event(&router, &admin, &instance, "e2", json!({"type": "we.set", "account_ids": [alice.account_id]})).await,
            refused
        );
        let (status, _) = admin_event(&router, &admin, &instance, "e3",
            json!({"type": "circle.set", "account_id": bob.account_id, "circle": "outer"})).await;
        assert_eq!(status, StatusCode::OK);
        let (status, _) = admin_event(&router, &admin, &instance, "e4",
            json!({"type": "circle.set", "account_id": robo.account_id, "circle": "outer"})).await;
        assert_eq!(status, StatusCode::OK, "a declared bot has a circle too");
        let snapshot = admin_state(&router, &admin, &instance).await;
        assert_eq!(snapshot["we"]["member_count"], 0);
        assert_eq!(circle_of(&snapshot, &alice.account_id), "outer");
        assert_eq!(circle_of(&snapshot, &bob.account_id), "outer");
        assert_eq!(circle_of(&snapshot, &robo.account_id), "outer");
        assert_eq!(circle_of(&snapshot, &admin.account_id), "member");
        assert_eq!(snapshot["registration"], "open");

        // Back to member: We takes them again.
        let member = json!({"circle": "member"}).to_string();
        assert_eq!(call(&router, admin.request("PUT", &circle_path(&alice.account_id), &member)).await.1["we_removed"], false);
        assert_eq!(
            admin_event(&router, &admin, &instance, "e5", json!({"type": "we.add", "account_id": alice.account_id})).await.0,
            StatusCode::OK
        );

        // Refusals.
        assert_eq!(
            call(&router, admin.request("PUT", &circle_path(&admin.account_id), &outer)).await,
            (StatusCode::BAD_REQUEST, json!({"error": "the server admin (TAO_ADMIN_ACCOUNT_ID) cannot be outer"}))
        );
        assert_eq!(
            call(&router, admin.request("PUT", &circle_path("NoSuchAccount"), &outer)).await,
            (StatusCode::NOT_FOUND, json!({"error": "account not found"}))
        );
        for body in [json!({"circle": "guest"}), json!({}), json!({"circle": 1})] {
            assert_eq!(
                call(&router, admin.request("PUT", &circle_path(&bob.account_id), &body.to_string())).await,
                (StatusCode::BAD_REQUEST, json!({"error": "circle must be member or outer"}))
            );
        }
        assert_eq!(
            admin_event(&router, &admin, &instance, "e6",
                json!({"type": "circle.set", "account_id": bob.account_id, "circle": "guest"})).await,
            (StatusCode::BAD_REQUEST, json!({"error": "circle must be member or outer"}))
        );
        // Only the admin.
        assert_eq!(
            call(&router, alice.request("PUT", &circle_path(&alice.account_id), &member)).await.0,
            StatusCode::FORBIDDEN
        );
        assert_eq!(call(&router, alice.request("GET", "/v1/server-admin/invites", "")).await.0, StatusCode::FORBIDDEN);
    }

    #[tokio::test]
    async fn technical_accounts_are_marked_and_shown_as_such() {
        let admin = HttpIdentity::new("admin-phone");
        let (_, router) = invite_router(crate::store::RegistrationMode::Open, Some(&admin.account_id));
        let alice = HttpIdentity::new("alice");
        let apps = HttpIdentity::new("apps");
        register_named(&router, &admin, "Admin").await;
        register_named(&router, &alice, "Alice").await;
        register_named(&router, &apps, "Helper apps").await;
        let declare_bot = json!({"kind": "bot"}).to_string();
        assert_eq!(call(&router, apps.request("PUT", "/v1/accounts/me/profile", &declare_bot)).await.0, StatusCode::OK);
        let entry = json!({}).to_string();
        assert_eq!(call(&router, alice.request("PUT", &format!("/v1/roster/{}", apps.account_id), &entry)).await.0, StatusCode::OK);
        let info = call(&router, Request::get("/v1/server-info").body(Body::empty()).unwrap()).await.1;
        assert!(info["capabilities"].as_array().unwrap().contains(&json!("technical-accounts")));

        // Not technical: the field is absent everywhere.
        let lookup = format!("/v1/accounts/{}", apps.account_id);
        let (_, account) = call(&router, alice.request("GET", &lookup, "")).await;
        assert!(account.get("technical").is_none(), "{account}");

        let path = format!("/v1/server-admin/accounts/{}/technical", apps.account_id);
        let (status, body) = call(&router, admin.request("PUT", &path, &json!({"technical": true}).to_string())).await;
        assert_eq!(status, StatusCode::OK, "{body}");
        assert_eq!(body["account_id"], apps.account_id);
        assert_eq!(body["technical"], true);
        let marked_at = body["technical_at"].as_i64().unwrap();
        // Again: the same moment stays.
        let (_, again) = call(&router, admin.request("PUT", &path, &json!({"technical": true}).to_string())).await;
        assert_eq!(again["technical_at"].as_i64(), Some(marked_at));

        let (_, account) = call(&router, alice.request("GET", &lookup, "")).await;
        assert_eq!(account["technical"], true);
        let (_, roster) = call(&router, alice.request("GET", "/v1/roster", "")).await;
        let contact = roster["contacts"].as_array().unwrap().iter().find(|c| c["account_id"] == apps.account_id).unwrap();
        assert_eq!(contact["technical"], true);
        assert_eq!(contact["kind"], "bot");

        // The Server Admin app shows and clears it.
        let app = server_admin_app(&router, &admin).await;
        let instance = app["instance_id"].as_str().unwrap().to_string();
        let snapshot = admin_state(&router, &admin, &instance).await;
        let row = snapshot["bots"].as_array().unwrap().iter().find(|b| b["account_id"] == apps.account_id).unwrap();
        assert_eq!(row["technical"], true);
        let person = snapshot["people"].as_array().unwrap().iter().find(|p| p["account_id"] == alice.account_id).unwrap();
        assert_eq!(person["technical"], false);
        let (status, _) = admin_event(&router, &admin, &instance, "t1",
            json!({"type": "technical.set", "account_id": apps.account_id, "technical": false})).await;
        assert_eq!(status, StatusCode::OK);
        let (_, account) = call(&router, alice.request("GET", &lookup, "")).await;
        assert!(account.get("technical").is_none());
        let (status, _) = admin_event(&router, &admin, &instance, "t2",
            json!({"type": "technical.set", "account_id": apps.account_id, "technical": "yes"})).await;
        assert_eq!(status, StatusCode::BAD_REQUEST);

        // Refusals.
        assert_eq!(call(&router, admin.request("PUT", &path, &json!({"technical": 1}).to_string())).await.0, StatusCode::BAD_REQUEST);
        assert_eq!(call(&router, admin.request("PUT", &path, "{}")).await.0, StatusCode::BAD_REQUEST);
        let missing = "/v1/server-admin/accounts/nobody/technical";
        assert_eq!(call(&router, admin.request("PUT", missing, &json!({"technical": true}).to_string())).await.0, StatusCode::NOT_FOUND);
        assert_eq!(call(&router, alice.request("PUT", &path, &json!({"technical": true}).to_string())).await.0, StatusCode::FORBIDDEN);
    }

    #[tokio::test]
    async fn default_contacts_add_quietly_and_never_take_back() {
        use crate::protocol::SubscriptionState;
        let admin = HttpIdentity::new("admin-phone");
        let (broker, router) = invite_router(crate::store::RegistrationMode::Open, Some(&admin.account_id));
        let alice = HttpIdentity::new("alice");
        let robo = HttpIdentity::new("robo");
        let bob = HttpIdentity::new("bob");
        let iced = HttpIdentity::new("iced");
        let rude = HttpIdentity::new("rude");
        register_named(&router, &admin, "Admin").await;
        for (who, name) in [(&alice, "Alice"), (&robo, "Robo"), (&bob, "Bob"), (&iced, "Iced"), (&rude, "Rude")] {
            register_named(&router, who, name).await;
        }
        let declare_bot = json!({"kind": "bot"}).to_string();
        assert_eq!(call(&router, robo.request("PUT", "/v1/accounts/me/profile", &declare_bot)).await.0, StatusCode::OK);
        broker.execute_for_test(&format!("UPDATE accounts SET frozen_at = 1 WHERE account_id = '{}'", iced.account_id));
        assert_eq!(call(&router, rude.request("PUT", &format!("/v1/blocks/{}", alice.account_id), "")).await.0, StatusCode::OK);

        let path = format!("/v1/server-admin/accounts/{}/default-contacts", alice.account_id);
        let apply = |ids: Vec<&str>| json!({"account_ids": ids}).to_string();
        let outcomes = |body: &Value| -> Vec<(String, String)> {
            body["contacts"].as_array().unwrap().iter()
                .map(|c| (c["account_id"].as_str().unwrap().to_string(), c["outcome"].as_str().unwrap().to_string()))
                .collect()
        };
        let list = apply(vec![&robo.account_id, &bob.account_id, &robo.account_id, "nobody", &alice.account_id,
            &iced.account_id, &rude.account_id]);
        let (status, body) = call(&router, admin.request("PUT", &path, &list)).await;
        assert_eq!(status, StatusCode::OK, "{body}");
        assert_eq!(body["account_id"], alice.account_id);
        let pair = |id: &str, outcome: &str| (id.to_string(), outcome.to_string());
        assert_eq!(outcomes(&body), vec![
            pair(&robo.account_id, "added"), pair(&bob.account_id, "added"), pair("nobody", "unknown"),
            pair(&alice.account_id, "unknown"), pair(&iced.account_id, "frozen"), pair(&rude.account_id, "blocked"),
        ]);
        assert_eq!(broker.subscription_state_for_test(&alice.account_id, &robo.account_id), Some(SubscriptionState::Accepted));
        assert_eq!(broker.subscription_state_for_test(&alice.account_id, &bob.account_id), Some(SubscriptionState::Accepted));
        assert_eq!(broker.subscription_state_for_test(&alice.account_id, &iced.account_id), None);

        // The roster shows them as the contacts are now: a declared bot is a bot, and nothing is pending.
        let (_, roster) = call(&router, alice.request("GET", "/v1/roster", "")).await;
        let contacts = roster["contacts"].as_array().unwrap();
        let robo_entry = contacts.iter().find(|c| c["account_id"] == robo.account_id).unwrap();
        assert_eq!(robo_entry["kind"], "bot");
        assert_eq!(robo_entry["display_name"], "Robo");
        assert!(contacts.iter().any(|c| c["account_id"] == bob.account_id && c["kind"] == "person"));
        let (_, pending) = call(&router, alice.request("GET", "/v1/subscriptions/pending", "")).await;
        assert_eq!(pending.as_array().map_or(0, Vec::len) + pending["requests"].as_array().map_or(0, Vec::len), 0);

        // Again: present, and the owner's own name for a contact stays.
        let renamed = json!({"display_name": "My Robo"}).to_string();
        assert_eq!(call(&router, alice.request("PUT", &format!("/v1/roster/{}", robo.account_id), &renamed)).await.0, StatusCode::OK);
        let (_, body) = call(&router, admin.request("PUT", &path, &apply(vec![&robo.account_id]))).await;
        assert_eq!(outcomes(&body), vec![pair(&robo.account_id, "present")]);
        let (_, roster) = call(&router, alice.request("GET", "/v1/roster", "")).await;
        assert!(roster["contacts"].as_array().unwrap().iter().any(|c| c["account_id"] == robo.account_id && c["display_name"] == "My Robo"));

        // What the person removed or revoked is not brought back.
        assert_eq!(call(&router, alice.request("DELETE", &format!("/v1/roster/{}", bob.account_id), "")).await.0, StatusCode::OK);
        let revoke = json!({"other_account_id": robo.account_id}).to_string();
        assert_eq!(call(&router, alice.request("POST", "/v1/subscriptions/revoke", &revoke)).await.0, StatusCode::OK);
        let (_, body) = call(&router, admin.request("PUT", &path, &apply(vec![&bob.account_id, &robo.account_id]))).await;
        assert_eq!(outcomes(&body), vec![pair(&bob.account_id, "removed"), pair(&robo.account_id, "revoked")]);
        assert_eq!(broker.subscription_state_for_test(&alice.account_id, &robo.account_id), Some(SubscriptionState::Revoked));
        let (_, roster) = call(&router, alice.request("GET", "/v1/roster", "")).await;
        assert!(roster["removed"].as_array().unwrap().iter().any(|c| c["account_id"] == bob.account_id));

        // A request waiting for an answer is accepted.
        broker.execute_for_test(&format!("UPDATE accounts SET frozen_at = NULL WHERE account_id = '{}'", iced.account_id));
        let request = json!({"target_account_id": alice.account_id}).to_string();
        assert_eq!(call(&router, iced.request("POST", "/v1/subscriptions/request", &request)).await.0, StatusCode::OK);
        assert_eq!(broker.subscription_state_for_test(&alice.account_id, &iced.account_id), Some(SubscriptionState::Requested));
        let (_, body) = call(&router, admin.request("PUT", &path, &apply(vec![&iced.account_id]))).await;
        assert_eq!(outcomes(&body), vec![pair(&iced.account_id, "added")]);
        assert_eq!(broker.subscription_state_for_test(&alice.account_id, &iced.account_id), Some(SubscriptionState::Accepted));

        // Limits and refusals.
        let many: Vec<String> = (0..101).map(|n| format!("id{n}")).collect();
        let too_many = json!({"account_ids": many}).to_string();
        assert_eq!(call(&router, admin.request("PUT", &path, &too_many)).await.0, StatusCode::BAD_REQUEST);
        let missing = "/v1/server-admin/accounts/nobody/default-contacts";
        assert_eq!(call(&router, admin.request("PUT", missing, &apply(vec![]))).await.0, StatusCode::NOT_FOUND);
        assert_eq!(call(&router, alice.request("PUT", &path, &apply(vec![]))).await.0, StatusCode::FORBIDDEN);
    }

    #[tokio::test]
    async fn the_server_admin_app_makes_and_revokes_invitations() {
        let admin = HttpIdentity::new("admin-phone");
        let (_, router) = invite_router(crate::store::RegistrationMode::Invite, Some(&admin.account_id));
        let (status, _) = call(&router, registration_request(&admin, None, Some(SERVER_ADMIN_TOKEN))).await;
        assert_eq!(status, StatusCode::OK);
        add_device(&router, &admin).await;
        let app = server_admin_app(&router, &admin).await;
        let instance = app["instance_id"].as_str().unwrap().to_string();

        let create = json!({"type": "invite.create", "label": "Petya", "circle": "outer", "max_uses": 2});
        let (status, event) = admin_event(&router, &admin, &instance, "i1", create.clone()).await;
        assert_eq!(status, StatusCode::OK, "{event}");
        // The same event again makes nothing new.
        assert_eq!(admin_event(&router, &admin, &instance, "i1", create).await.0, StatusCode::OK);
        let snapshot = admin_state(&router, &admin, &instance).await;
        let invites = snapshot["invites"].as_array().unwrap();
        assert_eq!(invites.len(), 1);
        assert_eq!(invites[0]["label"], "Petya");
        assert_eq!(invites[0]["max_uses"], 2);
        let code = invites[0]["code"].as_str().unwrap().to_string();

        assert_eq!(admin_event(&router, &admin, &instance, "i2", json!({"type": "invite.list"})).await.0, StatusCode::OK);
        assert_eq!(
            admin_event(&router, &admin, &instance, "i3", json!({"type": "invite.create", "circle": "nobody"})).await,
            (StatusCode::BAD_REQUEST, json!({"error": "circle must be member or outer"}))
        );
        assert_eq!(
            admin_event(&router, &admin, &instance, "i4", json!({"type": "invite.revoke", "code": "NoSuchInvite0000000000"})).await,
            (StatusCode::NOT_FOUND, json!({"error": "invite not found"}))
        );
        assert_eq!(
            admin_event(&router, &admin, &instance, "i5", json!({"type": "invite.revoke", "code": code})).await.0,
            StatusCode::OK
        );
        let snapshot = admin_state(&router, &admin, &instance).await;
        assert_eq!(snapshot["invites"].as_array().unwrap().len(), 1, "a refused command makes nothing");
        assert_eq!(snapshot["invites"][0]["status"], "revoked");

        // The signed admin API answers the same.
        let (status, made) = call(&router, admin.request("POST", "/v1/server-admin/invites",
            &json!({"circle": "member"}).to_string())).await;
        assert_eq!(status, StatusCode::OK, "{made}");
        for body in [
            json!({"circle": "member", "expires_in_hours": 721}),
            json!({"circle": "member", "max_uses": 0}),
            json!({"label": "no circle"}),
        ] {
            assert_eq!(
                call(&router, admin.request("POST", "/v1/server-admin/invites", &body.to_string())).await.0,
                StatusCode::BAD_REQUEST,
                "{body}"
            );
        }
        let (status, listed) = call(&router, admin.request("GET", "/v1/server-admin/invites", "")).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(listed["invites"][0]["code"], made["code"]);
        let revoke = format!("/v1/server-admin/invites/{}", made["code"].as_str().unwrap());
        assert_eq!(
            call(&router, admin.request("DELETE", &revoke, "")).await,
            (StatusCode::OK, json!({"code": made["code"], "revoked": true}))
        );
    }

    #[tokio::test]
    async fn outer_accounts_get_the_ai_gateway_only_up_to_their_own_limit() {
        let (provider, gateway) =
            crate::ai::fake::start(crate::ai::AiProvider::OpenAi, "gpt-4o-mini", 0).await;
        let broker = std::sync::Arc::new(Broker::new());
        let router = super::router_with_services(broker.clone(), None, None, None, None, Some(std::sync::Arc::new(gateway)));
        let member = HttpIdentity::new("member");
        let guest = HttpIdentity::new("guest");
        register(&router, &member).await;
        register(&router, &guest).await;
        broker.set_account_circle(&guest.account_id, "outer").unwrap();
        let body = json!({"prompt": "p", "text": "t"}).to_string();
        assert_eq!(
            call(&router, guest.request("POST", "/v1/ai/complete", &body)).await,
            (StatusCode::TOO_MANY_REQUESTS, json!({"error": "daily AI limit reached"}))
        );
        assert_eq!(call(&router, member.request("POST", "/v1/ai/complete", &body)).await.0, StatusCode::OK);
        assert_eq!(provider.requests().len(), 1, "the refused completion never reached the provider");
    }

    // ---- Backup (docs/protocol.md "Backup") ----

    const BACKUP: &str = "/v1/admin/backup";

    /// What `path`'s database holds: its tables, by name, and its `user_version`.
    fn tables_and_schema(path: &std::path::Path) -> (Vec<String>, i64) {
        let db = rusqlite::Connection::open(path).unwrap();
        let mut statement = db
            .prepare("SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name")
            .unwrap();
        let tables = statement
            .query_map([], |row| row.get(0))
            .unwrap()
            .collect::<Result<Vec<String>, _>>()
            .unwrap();
        let schema = db.query_row("PRAGMA user_version", [], |row| row.get(0)).unwrap();
        (tables, schema)
    }

    /// The backup snapshots left in `folder`.
    fn snapshots_in(folder: &std::path::Path) -> Vec<String> {
        std::fs::read_dir(folder)
            .unwrap()
            .filter_map(|entry| entry.ok()?.file_name().into_string().ok())
            .filter(|name| name.contains(".backup-"))
            .collect()
    }

    #[tokio::test]
    async fn the_backup_needs_the_operators_token_and_a_database_file() {
        // SAFETY: every test that sets it sets the same value.
        unsafe { std::env::set_var("TAO_ADMIN_TOKEN", SERVER_ADMIN_TOKEN) };
        let root = accounts_dir("backup-token");
        let router = super::router_with_broker(std::sync::Arc::new(
            Broker::new_persistent(root.join("broker.sqlite3")).unwrap(),
        ));
        let unauthorized = (
            StatusCode::UNAUTHORIZED,
            json!({ "error": "invalid admin token" }),
        );
        let bare = Request::get(BACKUP).body(Body::empty()).unwrap();
        assert_eq!(call(&router, bare).await, unauthorized);
        assert_eq!(
            call(&router, with_token("GET", BACKUP, "not-the-token", "")).await,
            unauthorized
        );
        assert!(snapshots_in(&root).is_empty());
        // TAO_ADMIN_TOKEN unset (503) is tests/admin_backup.rs: the variable is process-wide.

        let in_memory = super::router();
        assert_eq!(
            call(&in_memory, with_token("GET", BACKUP, SERVER_ADMIN_TOKEN, "")).await,
            (
                StatusCode::SERVICE_UNAVAILABLE,
                json!({ "error": "this broker keeps no database file to back up" })
            )
        );
        std::fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test]
    async fn the_backup_holds_a_manifest_a_database_snapshot_and_every_stored_file() {
        // SAFETY: every test that sets it sets the same value.
        unsafe { std::env::set_var("TAO_ADMIN_TOKEN", SERVER_ADMIN_TOKEN) };
        let root = accounts_dir("backup-contents");
        let database = root.join("broker.sqlite3");
        let broker = std::sync::Arc::new(Broker::new_persistent(&database).unwrap());
        let router = super::router_with_broker(broker.clone());
        let alice = HttpIdentity::new("alice");
        let bob = HttpIdentity::new("bob");
        register(&router, &alice).await;
        register(&router, &bob).await;
        befriend(&router, &alice, &bob).await;
        let sent = send(
            &router,
            &alice,
            alice.message(&bob.account_id, "backed-up", None, None),
        )
        .await;
        let to_bob = upload(&router, &alice, &bob, &[5; 40]).await;
        let saved = upload(&router, &alice, &alice, &[6; 700]).await;
        let files = broker.file_root().clone();
        let expected_files = [
            format!("files/{}/chat/{to_bob}.enc", alice.account_id),
            format!("files/{}/saved/{saved}.enc", alice.account_id),
        ];
        // An upload still being written is not part of the store yet.
        std::fs::write(
            files.join(&alice.account_id).join("chat").join("next.0123.tmp"),
            [1; 10],
        )
        .unwrap();

        let before = crate::clock::unix_millis();
        let response = router
            .clone()
            .oneshot(with_token("GET", BACKUP, SERVER_ADMIN_TOKEN, ""))
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::OK);
        assert_eq!(response.headers()["content-type"], "application/x-tar");
        assert_eq!(response.headers()["cache-control"], "no-store");
        let archive = axum::body::to_bytes(response.into_body(), usize::MAX)
            .await
            .unwrap();
        let after = crate::clock::unix_millis();
        let entries = crate::backup::read_tar(&archive);
        let names: Vec<&str> = entries.iter().map(|(name, _)| name.as_str()).collect();
        assert_eq!(names[..2], ["manifest.json", "tao-silence.sqlite3"]);
        let mut stored: Vec<&str> = names[2..].to_vec();
        stored.sort();
        assert_eq!(stored, expected_files);

        let manifest: Value = serde_json::from_slice(&entries[0].1).unwrap();
        let (live_tables, live_schema) = tables_and_schema(&database);
        let created_at = manifest["created_at_ms"].as_i64().unwrap();
        assert!((before..=after).contains(&created_at), "{manifest}");
        assert_eq!(
            manifest,
            json!({
                "format": 1,
                "created_at_ms": created_at,
                "schema": live_schema,
                "db_bytes": entries[1].1.len(),
                "files": 2,
                "files_bytes": 740,
            })
        );

        let restored = root.join("restored.sqlite3");
        std::fs::write(&restored, &entries[1].1).unwrap();
        assert_eq!(tables_and_schema(&restored), (live_tables, live_schema));
        let db = rusqlite::Connection::open(&restored).unwrap();
        let check: String = db.query_row("PRAGMA integrity_check", [], |row| row.get(0)).unwrap();
        assert_eq!(check, "ok");
        let count = |sql: &str| -> i64 { db.query_row(sql, [], |row| row.get(0)).unwrap() };
        assert_eq!(count("SELECT COUNT(*) FROM accounts"), 2);
        assert_eq!(count("SELECT COUNT(*) FROM encrypted_files"), 2);
        let message_id: String = db
            .query_row("SELECT message_id FROM encrypted_messages", [], |row| row.get(0))
            .unwrap();
        assert_eq!(message_id, sent["message_id"].as_str().unwrap());

        for (name, content) in &entries[2..] {
            let on_disk = std::fs::read(files.join(name.strip_prefix("files/").unwrap())).unwrap();
            assert_eq!(content, &on_disk, "{name}");
        }
        assert!(snapshots_in(&root).is_empty(), "the snapshot is deleted once streamed");
        std::fs::remove_dir_all(root).unwrap();
        let _ = std::fs::remove_dir_all(files);
    }

    #[tokio::test]
    async fn one_backup_runs_at_a_time() {
        // SAFETY: every test that sets it sets the same value.
        unsafe { std::env::set_var("TAO_ADMIN_TOKEN", SERVER_ADMIN_TOKEN) };
        let root = accounts_dir("backup-once");
        let router = super::router_with_broker(std::sync::Arc::new(
            Broker::new_persistent(root.join("broker.sqlite3")).unwrap(),
        ));
        let backup = || {
            router
                .clone()
                .oneshot(with_token("GET", BACKUP, SERVER_ADMIN_TOKEN, ""))
        };
        let first = backup().await.unwrap();
        assert_eq!(first.status(), StatusCode::OK);
        assert_eq!(
            call(&router, with_token("GET", BACKUP, SERVER_ADMIN_TOKEN, "")).await,
            (
                StatusCode::CONFLICT,
                json!({ "error": "a backup is already running" })
            )
        );

        // A client that goes away ends its backup: the next one starts (once the thread writing
        // the first has noticed) and leaves no snapshot behind either.
        drop(first);
        let mut next = backup().await.unwrap();
        for _ in 0..200 {
            if next.status() != StatusCode::CONFLICT {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
            next = backup().await.unwrap();
        }
        assert_eq!(next.status(), StatusCode::OK);
        let archive = axum::body::to_bytes(next.into_body(), usize::MAX)
            .await
            .unwrap();
        assert_eq!(crate::backup::read_tar(&archive).len(), 2, "manifest and database");
        assert!(snapshots_in(&root).is_empty());
        std::fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test]
    async fn stats_page_lives_at_info_stats_and_server_brand_is_taos() {
        let router = super::router();

        let root = router
            .clone()
            .oneshot(Request::get("/").body(Body::empty()).unwrap())
            .await
            .unwrap();
        assert_eq!(root.status(), StatusCode::OK);
        let root_html = String::from_utf8(
            axum::body::to_bytes(root.into_body(), usize::MAX)
                .await
                .unwrap()
                .to_vec(),
        )
        .unwrap();
        assert!(root_html.contains("TaoS"));
        assert!(!root_html.contains("Stored messages"));
        assert!(!root_html.contains("Pending deliveries"));

        let legacy = router
            .clone()
            .oneshot(Request::get("/server-info").body(Body::empty()).unwrap())
            .await
            .unwrap();
        assert_eq!(legacy.status(), StatusCode::NOT_FOUND);

        let stats = router
            .clone()
            .oneshot(Request::get("/info/stats").body(Body::empty()).unwrap())
            .await
            .unwrap();
        assert_eq!(stats.status(), StatusCode::OK);
        let stats_html = String::from_utf8(
            axum::body::to_bytes(stats.into_body(), usize::MAX)
                .await
                .unwrap()
                .to_vec(),
        )
        .unwrap();
        assert!(stats_html.contains("TaoS Server"));
        assert!(stats_html.contains("<div class=\"value\">TaoS</div>"));
        // docs/protocol.md "Server stats": what it can do, never its counts.
        assert!(!stats_html.contains("Stored messages"));
        assert!(stats_html.contains("<code>system-messages</code>"));
        assert!(!stats_html.to_lowercase().contains("tao silence"));
        assert!(!stats_html.to_lowercase().contains("tao-silence"));

        let (status, info) = call(
            &router,
            Request::get("/v1/server-info").body(Body::empty()).unwrap(),
        )
        .await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(info["name"], "TaoS");
    }

    #[tokio::test]
    async fn public_legal_and_support_pages_render_support_email_and_install_url() {
        let broker = std::sync::Arc::new(
            Broker::new()
                .with_install_url(Some("https://testflight.apple.com/join/example"))
                .with_support_email(Some("support@example.org")),
        );
        let router = super::router_with_broker(broker);

        for (path, needle) in [
            ("/", "https://testflight.apple.com/join/example"),
            ("/privacy", "mailto:support@example.org"),
            ("/privacy-policy", "mailto:support@example.org"),
            ("/terms", "mailto:support@example.org"),
            ("/eula", "mailto:support@example.org"),
            ("/support", "mailto:support@example.org"),
            ("/account-deletion", "mailto:support@example.org"),
            ("/bots", "/v1/bot-api/updates"),
            ("/docs/bots", "tao_bot"),
        ] {
            let response = router
                .clone()
                .oneshot(Request::get(path).body(Body::empty()).unwrap())
                .await
                .unwrap();
            assert_eq!(response.status(), StatusCode::OK, "{path}");
            let html = String::from_utf8(
                axum::body::to_bytes(response.into_body(), usize::MAX)
                    .await
                    .unwrap()
                    .to_vec(),
            )
            .unwrap();
            assert!(html.contains(needle), "{path} missing {needle}");
            assert!(!html.contains("{{support_block_"));
            assert!(!html.contains("{{install_block}}"));
        }

        // The pages load nothing from another server, and what they load from here is there.
        let mut assets = std::collections::BTreeSet::new();
        let quoted = |text: &str, before: &str| -> Vec<String> {
            text.split(before).skip(1).filter_map(|rest| rest.split(['"', '\'']).next()).map(str::to_string).collect()
        };
        for html in [super::LANDING_HTML, super::PRIVACY_HTML, super::TERMS_HTML, super::SUPPORT_HTML, super::BOTS_HTML] {
            for tag in html.split('<').filter(|tag| ["link ", "script ", "img "].iter().any(|name| tag.starts_with(name))) {
                for url in quoted(tag, "href=\"").into_iter().chain(quoted(tag, "src=\"")).filter(|url| !url.is_empty()) {
                    assert!(url.starts_with("/assets/"), "{url}");
                    assets.insert(url);
                }
            }
        }
        let css = include_str!("../web/fonts/fonts.css");
        assets.extend(quoted(css, "url('"));
        assert!(assets.len() > super::FONT_FILES.len());
        for path in assets {
            let response = router
                .clone()
                .oneshot(Request::get(&path).body(Body::empty()).unwrap())
                .await
                .unwrap();
            assert_eq!(response.status(), StatusCode::OK, "{path}");
            let kind = match path.rsplit('.').next().unwrap() {
                "css" => "text/css; charset=utf-8",
                "js" => "text/javascript; charset=utf-8",
                "woff2" => "font/woff2",
                _ => "image/webp",
            };
            assert_eq!(response.headers()[axum::http::header::CONTENT_TYPE], kind, "{path}");
        }

        // Embedded screenshots are served as WebP; unknown names answer 404 JSON.
        for shot in [
            "chats-list.webp",
            "chat-media-voice.webp",
            "bot-buttons.webp",
            "qr-identity.webp",
            "workspace-group-dark.webp",
        ] {
            let path = format!("/assets/screenshots/{shot}");
            let response = router
                .clone()
                .oneshot(Request::get(&path).body(Body::empty()).unwrap())
                .await
                .unwrap();
            assert_eq!(response.status(), StatusCode::OK, "{path}");
            assert_eq!(
                response
                    .headers()
                    .get(axum::http::header::CONTENT_TYPE)
                    .unwrap(),
                "image/webp"
            );
            let bytes = axum::body::to_bytes(response.into_body(), usize::MAX)
                .await
                .unwrap();
            assert!(bytes.starts_with(b"RIFF"), "{path} is not WebP");
        }
        let missing = router
            .clone()
            .oneshot(
                Request::get("/assets/screenshots/nope.webp")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(missing.status(), StatusCode::NOT_FOUND);

        // Without TAO_SUPPORT_EMAIL, fallback copy is shown cleanly.
        let plain = super::router();
        let response = plain
            .oneshot(Request::get("/privacy").body(Body::empty()).unwrap())
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::OK);
        let html = String::from_utf8(
            axum::body::to_bytes(response.into_body(), usize::MAX)
                .await
                .unwrap()
                .to_vec(),
        )
        .unwrap();
        assert!(!html.contains("mailto:"));
        assert!(!html.contains("{{support_block_"));
    }

    #[tokio::test]
    async fn invites_carry_sealed_token_and_server_is_always_invite_only() {
        unsafe { std::env::set_var("TAO_ADMIN_TOKEN", SERVER_ADMIN_TOKEN) };
        let parsed = crate::store::RegistrationMode::parse(Some("open"));
        assert_eq!(parsed, crate::store::RegistrationMode::Invite);
        let root = accounts_dir("always-invite-only");
        let persistent = Broker::new_persistent(root.join("broker.sqlite3"))
            .unwrap()
            .with_registration_mode(parsed)
            .with_public_base_url("https://demo.taos.example");
        let router = super::router_with_broker(std::sync::Arc::new(persistent));

        // Uninvited account registration is refused even without setting TAO_REGISTRATION.
        let stranger = HttpIdentity::new("stranger-phone");
        assert_eq!(
            call(&router, registration_request(&stranger, None, None)).await,
            (StatusCode::FORBIDDEN, json!({ "error": "invite_required" }))
        );

        let invite = create_invite(&router, json!({"circle": "member", "max_uses": 5})).await;
        let code = invite["code"].as_str().unwrap();
        let token = invite["token"].as_str().expect("sealed invite token");
        assert!(token.starts_with("taos1:"));
        assert!(!token.contains("demo.taos.example"));
        assert_eq!(
            crate::store::open_invite_token(token),
            Some(("https://demo.taos.example".to_string(), code.to_string()))
        );

        let lookup = call(
            &router,
            Request::get(format!("/v1/invites/{code}"))
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .1;
        assert_eq!(lookup["valid"], true);
        let lookup_token = lookup["token"].as_str().expect("lookup token");
        assert_eq!(
            crate::store::open_invite_token(lookup_token),
            Some(("https://demo.taos.example".to_string(), code.to_string()))
        );

        std::fs::remove_dir_all(root).unwrap();
    }

    include!("http_security_tests.rs");
    include!("http_freeze_tests.rs");
    include!("http_rotation_tests.rs");
    include!("http_retired_keys_tests.rs");
    include!("http_groups_tests.rs");
    include!("http_we_signed_tests.rs");
    include!("http_hand_over_tests.rs");
    include!("http_system_tests.rs");
    include!("http_app_lock_exempt_tests.rs");
    include!("http_guard_tests.rs");
    include!("http_device_keys_tests.rs");
    include!("http_request_canon_tests.rs");
    include!("http_signed_orders_tests.rs");
    include!("http_transfer_tests.rs");
    include!("http_invite_flow_tests.rs");
    include!("http_mute_tests.rs");
    include!("http_video_call_tests.rs");
    include!("http_sign_out_tests.rs");
    include!("http_forget_tests.rs");
}
