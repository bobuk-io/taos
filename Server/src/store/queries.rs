pub const ACCOUNT_PUBLIC: &str = include_str!("../../sql/queries/account_public.sql");
pub const ACTIVE_DEVICE_IDS: &str = include_str!("../../sql/queries/active_device_ids.sql");
pub const ROSTER: &str = include_str!("../../sql/queries/roster.sql");
pub const UPSERT_ROSTER_ENTRY: &str = include_str!("../../sql/queries/social/upsert_roster_entry.sql");
pub const DELETE_ROSTER_ENTRY: &str = include_str!("../../sql/queries/social/delete_roster_entry.sql");
pub const LIVE_ROSTER_ENTRY: &str = include_str!("../../sql/queries/social/live_roster_entry.sql");
pub const ROSTER_DELETIONS: &str = include_str!("../../sql/queries/social/roster_deletions.sql");
pub const DELETE_CHAT_PINS: &str = include_str!("../../sql/queries/social/delete_chat_pins.sql");
pub const DELETE_CHAT_BANNER: &str = include_str!("../../sql/queries/social/delete_chat_banner.sql");
pub const ADD_ROSTER_DELETED_AT: &str =
    include_str!("../../sql/migrations/0008_add_roster_deleted_at.sql");
pub const CONTACT_BUNDLE: &str = include_str!("../../sql/queries/contact_bundle.sql");
pub const HISTORY: &str = include_str!("../../sql/queries/history.sql");
pub const HISTORY_AROUND: &str = include_str!("../../sql/queries/history_around.sql");
pub const HISTORY_AROUND_BEFORE: &str =
    include_str!("../../sql/queries/history_around_before.sql");
pub const HISTORY_AROUND_AFTER: &str =
    include_str!("../../sql/queries/history_around_after.sql");
pub const INBOX: &str = include_str!("../../sql/queries/inbox.sql");
pub const ADMIN_CHATS: &str = include_str!("../../sql/queries/admin_chats.sql");
pub const ADMIN_MESSAGES: &str = include_str!("../../sql/queries/admin_messages.sql");
pub const BOT_UPDATES: &str = include_str!("../../sql/queries/bot_updates.sql");

pub const SCHEMA: &str = include_str!("../../sql/schema.sql");
pub const ADD_SERVER_SEQUENCE: &str =
    include_str!("../../sql/migrations/0002_add_server_sequence.sql");
pub const ADD_PUSH_BEHAVIOR: &str = include_str!("../../sql/migrations/0003_add_push_behavior.sql");
pub const ADD_PUSH_PREVIEW: &str = include_str!("../../sql/migrations/0004_add_push_preview.sql");
pub const ADD_PUSH_IMAGE_URL: &str =
    include_str!("../../sql/migrations/0005_add_push_image_url.sql");
pub const ADD_ACCEPTED_AT: &str = include_str!("../../sql/migrations/0006_add_accepted_at.sql");
pub const INDEXES: &str = include_str!("../../sql/migrations/0007_indexes.sql");
pub const ADD_DELEGATED_BY: &str = include_str!("../../sql/migrations/0009_add_delegated_by.sql");
pub const ADD_ACCOUNT_KIND: &str = include_str!("../../sql/migrations/0010_add_account_kind.sql");
pub const ADD_DEVICE_LAST_SEEN: &str =
    include_str!("../../sql/migrations/0011_add_device_last_seen.sql");
pub const ADD_DEVICE_DORMANT_SINCE: &str =
    include_str!("../../sql/migrations/0011_add_device_dormant_since.sql");
pub const DEVICE_SEEN: &str = include_str!("../../sql/queries/accounts/device_seen.sql");
pub const TOUCH_DEVICE: &str = include_str!("../../sql/queries/accounts/touch_device.sql");
pub const IDLE_DEVICES: &str = include_str!("../../sql/queries/accounts/idle_devices.sql");
pub const FORGOTTEN_DEVICES: &str =
    include_str!("../../sql/queries/accounts/forgotten_devices.sql");
pub const PUT_DEVICE_TO_SLEEP: &str =
    include_str!("../../sql/queries/accounts/put_device_to_sleep.sql");
pub const DELETE_PUSH_TOKEN: &str =
    include_str!("../../sql/queries/accounts/delete_push_token.sql");
pub const AVATAR_VIDEO: &str = include_str!("../../sql/queries/accounts/avatar_video.sql");
pub const UPSERT_AVATAR_VIDEO: &str =
    include_str!("../../sql/queries/accounts/upsert_avatar_video.sql");
pub const DELETE_AVATAR_VIDEO: &str =
    include_str!("../../sql/queries/accounts/delete_avatar_video.sql");
pub const DROP_PENDING_FOR_DEVICE: &str =
    include_str!("../../sql/queries/messages/drop_pending_for_device.sql");
pub const REQUEUE_SINCE: &str = include_str!("../../sql/queries/messages/requeue_since.sql");

pub const DELEGATION: &str = include_str!("../../sql/queries/delegations/delegation.sql");
pub const DELEGATIONS: &str = include_str!("../../sql/queries/delegations/list.sql");
pub const UPSERT_DELEGATION: &str = include_str!("../../sql/queries/delegations/upsert.sql");
pub const DELETE_DELEGATION: &str = include_str!("../../sql/queries/delegations/delete.sql");

pub const ADD_WE_MEMBERS: &str = include_str!("../../sql/migrations/0018_we_members.sql");
pub const SERVER_ADMIN_PEOPLE: &str = include_str!("../../sql/queries/server_admin/people.sql");
pub const SERVER_ADMIN_BOTS: &str = include_str!("../../sql/queries/server_admin/bots.sql");
pub const WE_MEMBERS: &str = include_str!("../../sql/queries/server_admin/we_members.sql");
pub const WE_MEMBER: &str = include_str!("../../sql/queries/server_admin/we_member.sql");
pub const WE_MEMBER_COUNT: &str =
    include_str!("../../sql/queries/server_admin/we_member_count.sql");
pub const ADD_WE_MEMBER: &str = include_str!("../../sql/queries/server_admin/add_we_member.sql");
pub const REMOVE_WE_MEMBER: &str =
    include_str!("../../sql/queries/server_admin/remove_we_member.sql");
pub const SERVER_ADMIN_UPSERT_APP: &str =
    include_str!("../../sql/queries/server_admin/upsert_app.sql");
pub const SERVER_ADMIN_DELETE_APP: &str =
    include_str!("../../sql/queries/server_admin/delete_app.sql");
pub const SERVER_ADMIN_DELETE_OTHER_INSTANCES: &str =
    include_str!("../../sql/queries/server_admin/delete_other_instances.sql");
pub const SERVER_ADMIN_INSTANCE: &str = include_str!("../../sql/queries/server_admin/instance.sql");
pub const SERVER_ADMIN_INSERT_INSTANCE: &str =
    include_str!("../../sql/queries/server_admin/insert_instance.sql");
pub const SERVER_ADMIN_INSTANCE_APP: &str =
    include_str!("../../sql/queries/server_admin/instance_app.sql");
pub const SERVER_ADMIN_INSERT_EVENT: &str =
    include_str!("../../sql/queries/server_admin/insert_event.sql");
pub const SERVER_ADMIN_EVENT: &str = include_str!("../../sql/queries/server_admin/event.sql");

pub const ADD_AVATAR_VIDEOS: &str = include_str!("../../sql/migrations/0019_avatar_videos.sql");

pub const ADD_DELETED_ACCOUNTS: &str =
    include_str!("../../sql/migrations/0020_deleted_accounts.sql");
pub const SERVER_ADMIN_DEVICES: &str = include_str!("../../sql/queries/server_admin/devices.sql");
pub const SERVER_ADMIN_USAGE: &str = include_str!("../../sql/queries/server_admin/usage.sql");
pub const ACCOUNT_FILES: &str = include_str!("../../sql/queries/server_admin/account_files.sql");
pub const DELETE_ACCOUNT_FILES: &str =
    include_str!("../../sql/queries/server_admin/delete_account_files.sql");
pub const DELETE_ACCOUNT_NONCES: &str =
    include_str!("../../sql/queries/server_admin/delete_account_nonces.sql");
pub const DELETE_ACCOUNT: &str = include_str!("../../sql/queries/server_admin/delete_account.sql");
pub const SERVER_TRUSTED_DEVICE: &str =
    include_str!("../../sql/queries/server_admin/server_trusted_device.sql");
pub const DELETE_DEVICE_DELIVERIES: &str =
    include_str!("../../sql/queries/server_admin/delete_device_deliveries.sql");
pub const DELETE_DEVICE_NONCES: &str =
    include_str!("../../sql/queries/server_admin/delete_device_nonces.sql");
pub const DELETE_DEVICE: &str = include_str!("../../sql/queries/server_admin/delete_device.sql");

pub const ADD_MESSAGE_CHAT_ID: &str =
    include_str!("../../sql/migrations/0021_message_chat_id.sql");
pub const WE_CHAT_MEMBERS: &str = include_str!("../../sql/queries/we/members.sql");
pub const WE_CHAT_MEMBER: &str = include_str!("../../sql/queries/we/member.sql");

pub const ADD_MESSAGE_DELETE_KEYS: &str =
    include_str!("../../sql/migrations/0022_message_delete_keys.sql");
pub const ADD_MESSAGE_THREAD_KEY: &str =
    include_str!("../../sql/migrations/0022_message_thread_key.sql");
pub const ADD_WE_FILES: &str = include_str!("../../sql/migrations/0022_we_files.sql");
pub const MESSAGE_DELETE_INDEXES: &str =
    include_str!("../../sql/migrations/0022_message_delete_indexes.sql");

pub const ADD_VOIP_TOKENS: &str = include_str!("../../sql/migrations/0023_voip_tokens.sql");
pub const UPSERT_VOIP_TOKEN: &str =
    include_str!("../../sql/queries/accounts/upsert_voip_token.sql");
pub const VOIP_TOKENS: &str = include_str!("../../sql/queries/accounts/voip_tokens.sql");
pub const DELETE_VOIP_TOKEN: &str =
    include_str!("../../sql/queries/accounts/delete_voip_token.sql");
pub const PUSH_TOKENS: &str = include_str!("../../sql/queries/accounts/push_tokens.sql");

pub const ADD_CHAT_READ_STATE: &str =
    include_str!("../../sql/migrations/0024_chat_read_state.sql");
pub const READ_STATE_REVISION: &str = include_str!("../../sql/queries/read_state/revision.sql");
pub const READ_STATE_ROW: &str = include_str!("../../sql/queries/read_state/row.sql");
pub const READ_STATE_ROWS: &str = include_str!("../../sql/queries/read_state/rows.sql");
pub const UPSERT_READ_STATE: &str = include_str!("../../sql/queries/read_state/upsert.sql");

pub const ADD_KEY_BUNDLE_V2: &str = include_str!("../../sql/migrations/0026_key_bundle_v2.sql");
pub const ADD_SECURITY: &str = include_str!("../../sql/migrations/0027_security.sql");
pub const RECORD_FILE_REF: &str = include_str!("../../sql/queries/files/record_ref.sql");
pub const FILES_SCAN_ROWS: &str = include_str!("../../sql/queries/files/scan_rows.sql");
pub const ADD_ACCEPTS_CALLS: &str = include_str!("../../sql/migrations/0028_accepts_calls.sql");
pub const ADD_ACCOUNT_FREEZE: &str = include_str!("../../sql/migrations/0029_account_freeze.sql");
pub const ADD_ENVELOPE_V2: &str = include_str!("../../sql/migrations/0030_envelope_v2.sql");
pub const ADD_GROUPS: &str = include_str!("../../sql/migrations/0033_groups.sql");
pub const ADD_WE_DOCUMENTS: &str = include_str!("../../sql/migrations/0034_we_documents.sql");
pub const ADD_SYSTEM_MESSAGES: &str = include_str!("../../sql/migrations/0037_system_messages.sql");
pub const ADD_APP_LOCK_EXEMPT: &str = include_str!("../../sql/migrations/0040_app_lock_exempt.sql");
/// Schema 44 (docs/protocol.md "Device request keys").
pub const ADD_DEVICE_REQUEST_KEYS: &str = include_str!("../../sql/migrations/0044_device_request_keys.sql");
/// Schema 46 (docs/protocol.md "Account transfer v2").
pub const ADD_ACCOUNT_TRANSFERS: &str = include_str!("../../sql/migrations/0046_account_transfers.sql");
pub const ADD_REQUEST_CANONS: &str = include_str!("../../sql/migrations/0041_request_canons.sql");
pub const NOTE_REQUEST_CANON: &str = include_str!("../../sql/queries/requests/note_canon.sql");
pub const REQUEST_CANONS_BY_DEVICE: &str = include_str!("../../sql/queries/requests/device_canons.sql");
pub const REQUEST_CANON_TOTALS: &str = include_str!("../../sql/queries/requests/canon_totals.sql");
pub const ADD_SIGNED_ORDERS: &str = include_str!("../../sql/migrations/0043_signed_orders.sql");
pub const ADD_DELETED_ACCOUNT_STATEMENTS: &str =
    include_str!("../../sql/migrations/0043_deleted_account_statements.sql");
pub const ADD_NOTIFICATION_SOUND: &str =
    include_str!("../../sql/migrations/0035_notification_sound.sql");
pub const ADD_TECHNICAL_ACCOUNTS: &str =
    include_str!("../../sql/migrations/0036_technical_accounts.sql");
pub const ADD_BANNER_ENVELOPE_VERSION: &str =
    include_str!("../../sql/migrations/0030_banner_envelope_version.sql");
pub const ADD_SUPERSEDE: &str = include_str!("../../sql/migrations/0031_supersede.sql");
pub const ADD_KEY_ROTATION: &str = include_str!("../../sql/migrations/0032_key_rotation.sql");
pub const DELETE_SUPERSEDED: &str =
    include_str!("../../sql/queries/messages/delete_superseded.sql");
pub const ADD_REPORT_RESOLUTION_ACTION: &str =
    include_str!("../../sql/migrations/0029_report_resolution_action.sql");
pub const UPDATE_KEY_BUNDLE: &str =
    include_str!("../../sql/queries/accounts/update_key_bundle.sql");
pub const ADD_INVITES_AND_CIRCLES: &str =
    include_str!("../../sql/migrations/0025_invites_and_circles.sql");
pub const INSERT_INVITE: &str = include_str!("../../sql/queries/invites/insert.sql");
pub const INVITE: &str = include_str!("../../sql/queries/invites/invite.sql");
pub const INVITES: &str = include_str!("../../sql/queries/invites/list.sql");
pub const INVITE_USES: &str = include_str!("../../sql/queries/invites/uses.sql");
pub const INVITE_INSTALLABLE: &str = include_str!("../../sql/queries/invites/installable.sql");
/// Schema 47 (docs/protocol.md "Invites": the invitation's creator).
pub const ADD_INVITE_CREATORS: &str = include_str!("../../sql/migrations/0047_invite_creators.sql");
/// Schema 49 (docs/protocol.md "Signing out").
pub const ADD_DEVICE_SIGN_OUTS: &str =
    include_str!("../../sql/migrations/0049_device_sign_outs.sql");
/// Schema 48 (docs/protocol.md "Muted chats", "Push tags and extra pushes").
pub const ADD_CHAT_MUTES: &str = include_str!("../../sql/migrations/0048_chat_mutes.sql");
pub const ADD_PUSH_TAGS: &str = include_str!("../../sql/migrations/0048_push_tags.sql");
pub const ADD_VOIP_PUSH_TAGS: &str = include_str!("../../sql/migrations/0048_voip_push_tags.sql");
pub const CONSUME_INVITE: &str = include_str!("../../sql/queries/invites/consume.sql");
pub const RECORD_INVITE_USE: &str = include_str!("../../sql/queries/invites/record_use.sql");
pub const REVOKE_INVITE: &str = include_str!("../../sql/queries/invites/revoke.sql");
pub const ACCOUNT_CIRCLE: &str = include_str!("../../sql/queries/circles/circle.sql");
pub const UPSERT_ACCOUNT_CIRCLE: &str = include_str!("../../sql/queries/circles/upsert.sql");
pub const REGISTER_ACCOUNT: &str = include_str!("../../sql/queries/accounts/register.sql");
pub const CONTACT_BUNDLE_ISSUER: &str =
    include_str!("../../sql/queries/social/contact_bundle_issuer.sql");
pub const FILE_VAULT_ENABLED: &str = include_str!("../../sql/queries/file_vault/enabled.sql");
