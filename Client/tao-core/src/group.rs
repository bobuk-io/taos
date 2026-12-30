//! Groups, the shared code (docs/group-chats.md §4.1, §5.4, §6.1, §7.1): the same functions as the bot
//! library's `tao_bot/groups.py` and `TaoGroups` in `TaoCore.swift`, pinned by the shared vectors
//! (`tests/vectors/group_vectors.json`, a copy of `Bot/tests/group_vectors.json`).
//!
//! - The canon of a group document and of a leave statement, their signatures and the checks.
//! - What a device does with a document it is handed (`group_document_decision`, rules 1–4), and a
//!   hand-over to a new admin, signed by the previous one (`verify_group_hand_over`).
//! - The effective membership of a revision; the route of a copy (direct, We, a group, drop);
//!   whether the author of a copy was a member when the broker stored it (`we_member_at` for We,
//!   where the broker's word stands before the first signed list).
//! - Who a copy is sealed for (the bot only by `group_seals_for_bot`), whom a message is addressed
//!   to, and which messages the bot's history package carries.
//!
//! A signer that reissued its keys (docs/protocol.md "Key rotation and device keys") is checked with
//! its `key_chain`, as an envelope is (`rotation::verify_envelope_for_account`): the chain must hold
//! for the account and its current key, and the signature verify under the current key, or under a
//! retired one when the document's or statement's `issued_at` is not later than that key's
//! retirement. With no chain the key must hash to the account id. The shape rules are the broker's
//! (`check_document_shape`), so a client never refuses what the broker took.
//!
//! Android reaches them through UniFFI (records and functions below, `TaoIdentity.sign_group_*`),
//! Windows through the C ABI (`tao_group_*_json`, `include/tao_core.h`). Leaves and revisions handed
//! to `effective_group_membership` and `group_member_at` must already be checked
//! (`verify_group_leave`, `verify_group_document`): those run per message and do no crypto.

use std::{collections::BTreeSet, ffi::c_char};

use serde::{Deserialize, Deserializer, Serialize, Serializer};
use thiserror::Error;

use crate::{
    Identity, IdentityError,
    crypto::{self, decode_b64, sha256_hex},
    ffi::{TaoIdentityHandle, ffi_call, read_c_string, write_c_string},
    mobile::{CoreError, TaoIdentity},
    rotation::{KeyRotation, key_chain_from_json, key_chain_from_str, key_chain_problem, signing_keys},
};

pub const GROUP_DOCUMENT_TAG: &str = "tao-silence:group:v1";
pub const GROUP_LEAVE_TAG: &str = "tao-silence:group-leave:v1";
pub const GROUP_ID_PREFIX: &str = "grp_";
pub const GROUP_ID_RANDOM_LENGTH: usize = 22;
pub const WE_CHAT_ID: &str = "we";
/// The We document (docs/protocol.md "We's signed member list") is a group document with the id
/// `we` and this title, never archived and without a bot.
pub const WE_TITLE: &str = "We";
pub const GROUP_TITLE_MAX_LENGTH: usize = 120;
/// An account id is the base62 SHA-256 of a signing key (42 or 43 characters); as the broker, any
/// 1–200 base62 characters pass.
const ACCOUNT_ID_MAX_LENGTH: usize = 200;

const MESSAGE_KIND: &str = "tao-silence-message";
const REACTION_KIND: &str = "tao-silence-reaction";
const EDIT_KIND: &str = "tao-silence-edit";
const DELETE_KIND: &str = "tao-silence-delete";
const BASE62: &[u8; 62] = b"0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";

#[derive(Debug, Error)]
pub enum GroupError {
    #[error(transparent)]
    Identity(#[from] IdentityError),
    #[error("only the group's admin signs its documents")]
    NotTheAdmin,
    #[error("the group document breaks a rule of docs/group-chats.md §4.1")]
    BrokenRule,
    #[error("a leave names a group id, a revision and issued_at")]
    InvalidLeave,
    #[error("only the group's admin hands it over")]
    NotThePreviousAdmin,
    #[error("the hand-over breaks a rule of docs/group-chats.md §4.1")]
    BrokenHandOver,
}

impl From<GroupError> for CoreError {
    fn from(error: GroupError) -> Self {
        Self::Operation(error.to_string())
    }
}

/// `null` reads as the empty string (`previous` of revision 1, a leave listed under its group).
fn null_as_empty<'de, D: Deserializer<'de>>(deserializer: D) -> Result<String, D::Error> {
    Ok(Option::<String>::deserialize(deserializer)?.unwrap_or_default())
}

/// The empty string reads as none (`bot_account_id`, `thread_root_id`).
fn empty_as_none<'de, D: Deserializer<'de>>(deserializer: D) -> Result<Option<String>, D::Error> {
    Ok(Option::<String>::deserialize(deserializer)?.filter(|value| !value.is_empty()))
}

/// One revision of a group as its admin signed it (docs/group-chats.md §4.1), in its JSON form.
/// `members` are the people, sorted by bytes; the bot is apart in `bot_account_id`. `previous` is
/// the hex SHA-256 of the previous revision's canon, empty for revision 1.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct GroupDocument {
    pub group_id: String,
    pub revision: i64,
    #[serde(default, deserialize_with = "null_as_empty")]
    pub previous: String,
    pub admin_account_id: String,
    pub title: String,
    #[serde(default)]
    pub archived: bool,
    #[serde(default)]
    pub members: Vec<String>,
    #[serde(default, deserialize_with = "empty_as_none")]
    pub bot_account_id: Option<String>,
    pub issued_at: i64,
    #[serde(default, deserialize_with = "null_as_empty")]
    pub signature: String,
}

impl GroupDocument {
    fn bot(&self) -> Option<&str> {
        self.bot_account_id.as_deref().filter(|bot| !bot.is_empty())
    }
}

/// A member's signed statement that it leaves, against the revision it names. `group_id` is empty
/// when the statement is listed under its group (`Group.leaves`), which then supplies it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct GroupLeave {
    #[serde(default, deserialize_with = "null_as_empty", skip_serializing_if = "String::is_empty")]
    pub group_id: String,
    pub account_id: String,
    pub revision: i64,
    pub issued_at: i64,
    #[serde(default, deserialize_with = "null_as_empty")]
    pub signature: String,
}

/// What a device does with a document it is handed (docs/group-chats.md §4.1, rules 1–4).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, uniffi::Enum)]
#[serde(rename_all = "snake_case")]
pub enum GroupDocumentDecision {
    /// The next revision of a known group, or a new group (whose admin becomes the server admin pin
    /// when the device has none yet).
    Apply,
    /// Rule 3: a new group from an admin other than the pinned server admin — shown with the "another
    /// admin manages this group" banner, sending paused until the user checks the code and accepts.
    ForeignAdmin,
    /// The revision already applied, unchanged: nothing to do.
    Same,
    /// Rule 1: malformed, or not signed by the key its admin's id names. Activity log.
    Invalid,
    /// Rule 2: the group is pinned to another admin.
    OtherGroupAdmin,
    /// Rule 4: a revision at or below the applied one.
    Rollback,
    /// Rule 4: exactly the next revision, but its `previous` is not the applied one's hash.
    PreviousMismatch,
    /// The applied revision's admin handed the group over to the admin this one names (rule 2 lets
    /// it through): apply it, pin the group to the new admin, and move the server admin pin to it
    /// when the previous admin held that pin.
    HandOver,
}

impl GroupDocumentDecision {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Apply => "apply",
            Self::ForeignAdmin => "foreign_admin",
            Self::Same => "same",
            Self::Invalid => "invalid",
            Self::OtherGroupAdmin => "other_group_admin",
            Self::Rollback => "rollback",
            Self::PreviousMismatch => "previous_mismatch",
            Self::HandOver => "hand_over",
        }
    }
}

/// The effective membership of one revision: the people a copy goes to, and the bot.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct GroupMembership {
    pub members: Vec<String>,
    #[serde(default, deserialize_with = "empty_as_none")]
    pub bot_account_id: Option<String>,
}

/// Where a received copy belongs; `Drop` is acknowledge and drop. On the C ABI:
/// `{"route": "direct" | "we" | "group" | "drop", "group_id": "grp_…"}`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Enum)]
#[serde(tag = "route", rename_all = "snake_case")]
pub enum ChatRoute {
    Direct,
    We,
    Group { group_id: String },
    Drop,
}

/// A revision with the broker's `after_sequence` (`GET /v1/groups/{id}/revisions`; on the wire the
/// document's fields and `after_sequence` side by side).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct GroupRevisionRecord {
    #[serde(flatten)]
    pub document: GroupDocument,
    pub after_sequence: i64,
}

/// A leave statement with the broker's `after_sequence`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct GroupLeaveRecord {
    #[serde(flatten)]
    pub statement: GroupLeave,
    pub after_sequence: i64,
}

/// What a sender knows of a message another one refers to (the target of a reaction or edit, the
/// root of a thread): its author and whom it was addressed to.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct GroupMessageRef {
    pub author_account_id: String,
    #[serde(default)]
    pub addressed_to: Vec<String>,
}

/// One message of the history package (`history`, docs/group-chats.md §5.4) in its current form:
/// edits applied. `attachments_json` is the message's `attachments` array as JSON text, as its
/// payload carries it (lazy group files with their keys); on the C ABI it is `attachments`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct GroupHistoryEntry {
    pub client_message_id: String,
    pub author_account_id: String,
    pub sent_at: i64,
    #[serde(default)]
    pub text: String,
    #[serde(default, deserialize_with = "empty_as_none", skip_serializing_if = "Option::is_none")]
    pub thread_root_id: Option<String>,
    #[serde(
        rename = "attachments",
        default,
        with = "json_text",
        skip_serializing_if = "Option::is_none"
    )]
    pub attachments_json: Option<String>,
}

/// `attachments` as a JSON value on the wire and as JSON text in the record.
mod json_text {
    use super::*;

    pub fn serialize<S: Serializer>(value: &Option<String>, serializer: S) -> Result<S::Ok, S::Error> {
        match value {
            None => serializer.serialize_none(),
            Some(text) => serde_json::from_str::<serde_json::Value>(text)
                .map_err(serde::ser::Error::custom)?
                .serialize(serializer),
        }
    }

    pub fn deserialize<'de, D: Deserializer<'de>>(deserializer: D) -> Result<Option<String>, D::Error> {
        Ok(Option::<serde_json::Value>::deserialize(deserializer)?
            .filter(|value| !value.is_null())
            .map(|value| value.to_string()))
    }
}

/// A message of the group as the sender's device holds it, in order: the entry it would put in a
/// history package, whom it was addressed to, and whether it was deleted.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct GroupTimelineItem {
    #[serde(flatten)]
    pub entry: GroupHistoryEntry,
    #[serde(default)]
    pub addressed_to: Vec<String>,
    #[serde(default)]
    pub deleted: bool,
}

fn is_base62(value: &str) -> bool {
    value.bytes().all(|byte| byte.is_ascii_alphanumeric())
}

fn is_account_id(value: &str) -> bool {
    (1..=ACCOUNT_ID_MAX_LENGTH).contains(&value.len()) && is_base62(value)
}

/// `grp_` and 22 base62 characters: never an account id (no `_` in base62) nor `we`.
#[uniffi::export]
pub fn is_group_id(value: String) -> bool {
    group_id_ok(&value)
}

fn group_id_ok(value: &str) -> bool {
    value.len() == GROUP_ID_PREFIX.len() + GROUP_ID_RANDOM_LENGTH
        && value.starts_with(GROUP_ID_PREFIX)
        && is_base62(&value[GROUP_ID_PREFIX.len()..])
}

/// A fresh group id from the CSPRNG; the admin's client picks it before the first signature.
#[uniffi::export]
pub fn new_group_id() -> Result<String, CoreError> {
    let mut id = String::from(GROUP_ID_PREFIX);
    while id.len() < GROUP_ID_PREFIX.len() + GROUP_ID_RANDOM_LENGTH {
        let bytes = crypto::random_bytes::<32>().map_err(|error| CoreError::Operation(error.to_string()))?;
        // 248 = 4 × 62: a byte below it maps to base62 without bias.
        for byte in bytes.into_iter().filter(|byte| *byte < 248) {
            if id.len() == GROUP_ID_PREFIX.len() + GROUP_ID_RANDOM_LENGTH {
                break;
            }
            id.push(char::from(BASE62[usize::from(byte % 62)]));
        }
    }
    Ok(id)
}

/// 1–120 Unicode scalars once trimmed of white space, no control characters (Cc, line feeds among
/// them) anywhere: docs/group-chats.md §4.1 as the broker checks it. Emoji, joiners and other format
/// characters are fine. The admin's client signs the title trimmed.
#[uniffi::export]
pub fn is_valid_group_title(title: String) -> bool {
    title_ok(&title)
}

fn title_ok(title: &str) -> bool {
    !title.chars().any(char::is_control) && (1..=GROUP_TITLE_MAX_LENGTH).contains(&title.trim().chars().count())
}

/// What the admin signs: ten lines joined by `\n`, no trailing newline.
#[uniffi::export]
pub fn canonical_group_document(document: GroupDocument) -> String {
    document_canon(&document)
}

fn document_canon(document: &GroupDocument) -> String {
    format!(
        "{GROUP_DOCUMENT_TAG}\ngroup-id:{}\nrevision:{}\nprevious:{}\nadmin-account-id:{}\ntitle:{}\narchived:{}\nmembers:{}\nbot-account-id:{}\nissued-at:{}",
        document.group_id,
        document.revision,
        document.previous,
        document.admin_account_id,
        document.title,
        document.archived,
        document.members.join(","),
        document.bot().unwrap_or(""),
        document.issued_at,
    )
}

/// The lowercase hex SHA-256 of the canon: the next revision's `previous`.
#[uniffi::export]
pub fn group_document_hash(document: GroupDocument) -> String {
    document_hash(&document)
}

fn document_hash(document: &GroupDocument) -> String {
    sha256_hex(document_canon(document).as_bytes())
}

#[uniffi::export]
pub fn canonical_group_leave(group_id: String, leave: GroupLeave) -> String {
    leave_canon(&group_id, &leave)
}

fn leave_canon(group_id: &str, leave: &GroupLeave) -> String {
    format!(
        "{GROUP_LEAVE_TAG}\ngroup-id:{group_id}\naccount-id:{}\nrevision:{}\nissued-at:{}",
        leave.account_id, leave.revision, leave.issued_at
    )
}

/// The rules of docs/group-chats.md §4.1 a signature cannot vouch for: the id, a revision from 1
/// with `previous` empty exactly on revision 1, the title, people sorted by bytes without repeats
/// (empty only in an archived group), the bot apart from them, a positive `issued_at`.
///
/// The We document (`group_id` `we`) is titled `We`, never archived, has no bot, and may list
/// nobody: We is there whether or not anyone is in it.
#[uniffi::export]
pub fn is_well_formed_group_document(document: GroupDocument) -> bool {
    well_formed(&document)
}

/// Whether the document is We's member list: the group id `we`.
pub fn is_we_document(document: &GroupDocument) -> bool {
    document.group_id == WE_CHAT_ID
}

fn well_formed(document: &GroupDocument) -> bool {
    let we = is_we_document(document);
    if we {
        if document.title != WE_TITLE || document.archived || document.bot().is_some() {
            return false;
        }
    } else if !group_id_ok(&document.group_id) {
        return false;
    }
    if document.revision < 1 || document.issued_at < 1 {
        return false;
    }
    let previous_ok = if document.revision == 1 {
        document.previous.is_empty()
    } else {
        document.previous.len() == 64
            && document.previous.bytes().all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
    };
    if !previous_ok || !is_account_id(&document.admin_account_id) || !title_ok(&document.title) {
        return false;
    }
    let members = &document.members;
    if members.is_empty() && !document.archived && !we {
        return false;
    }
    if !members.iter().all(|member| is_account_id(member))
        || members.windows(2).any(|pair| pair[0] >= pair[1])
    {
        return false;
    }
    match document.bot() {
        Some(bot) => is_account_id(bot) && !members.iter().any(|member| member == bot),
        None => true,
    }
}

fn signature_verifies(signing_public_key: &str, message: &str, signature: &str) -> bool {
    let (Ok(key), Ok(signature)) = (decode_b64(signing_public_key), decode_b64(signature)) else {
        return false;
    };
    crypto::verify(&key, message.as_bytes(), &signature).is_ok()
}

/// `signature` over `message` is `account_id`'s: its chain holds for the account and its current key,
/// and the signature verifies under the current key or under a retired key of the chain when
/// `issued_at` is not later than that key's retirement.
fn signed_by_account(
    account_id: &str,
    signing_public_key: &str,
    chain: &[KeyRotation],
    message: &str,
    signature: &str,
    issued_at: i64,
) -> bool {
    key_chain_problem(account_id, chain, signing_public_key, None).is_none()
        && signing_keys(chain, signing_public_key).iter().rev().any(|(key, retired_at)| {
            retired_at.is_none_or(|retired_at| issued_at <= retired_at) && signature_verifies(key, message, signature)
        })
}

/// docs/protocol.md "Retired keys": `signature` over `message` is `account_id`'s current key — its
/// chain holds for the account and `signing_public_key`, and that key, not a retired one, signed.
/// What a device applies as the latest state (a new latest revision, a hand-over, a leave statement
/// it has not applied) must pass this.
fn signed_by_current_key(
    account_id: &str,
    signing_public_key: &str,
    chain: &[KeyRotation],
    message: &str,
    signature: &str,
) -> bool {
    key_chain_problem(account_id, chain, signing_public_key, None).is_none()
        && signature_verifies(signing_public_key, message, signature)
}

/// Rule 1: the document is well formed and its admin signed it — the key is the one
/// `admin_account_id` names, or `key_chain_json` (the admin's `key_chain`; `""` or `null` for none)
/// leads there — over the canon. A chain that does not parse never verifies.
#[uniffi::export]
pub fn verify_group_document(document: GroupDocument, admin_signing_public_key: String, key_chain_json: String) -> bool {
    key_chain_from_str(&key_chain_json)
        .is_some_and(|chain| document_verifies(&document, &admin_signing_public_key, &chain))
}

/// [`document_verifies`] under the admin's current key only: a revision applied as the latest.
fn document_verifies_current(document: &GroupDocument, admin_signing_public_key: &str, chain: &[KeyRotation]) -> bool {
    !document.signature.is_empty()
        && well_formed(document)
        && signed_by_current_key(
            &document.admin_account_id,
            admin_signing_public_key,
            chain,
            &document_canon(document),
            &document.signature,
        )
}

fn document_verifies(document: &GroupDocument, admin_signing_public_key: &str, chain: &[KeyRotation]) -> bool {
    !document.signature.is_empty()
        && well_formed(document)
        && signed_by_account(
            &document.admin_account_id,
            admin_signing_public_key,
            chain,
            &document_canon(document),
            &document.signature,
            document.issued_at,
        )
}

/// Rule 5: the statement is the leaver's own — its key (or `key_chain_json`, as for a document) is
/// `account_id`'s and signs the canon — and belongs to `group_id`.
#[uniffi::export]
pub fn verify_group_leave(group_id: String, leave: GroupLeave, signing_public_key: String, key_chain_json: String) -> bool {
    key_chain_from_str(&key_chain_json).is_some_and(|chain| leave_verifies(&group_id, &leave, &signing_public_key, &chain))
}

/// docs/protocol.md "Retired keys": [`verify_group_leave`] for a statement the device has not applied
/// yet — only under the leaver's current key (the last of `key_chain_json`, or the key its id names).
#[uniffi::export]
pub fn verify_group_leave_current(
    group_id: String,
    leave: GroupLeave,
    signing_public_key: String,
    key_chain_json: String,
) -> bool {
    key_chain_from_str(&key_chain_json).is_some_and(|chain| {
        leave_shape_ok(&group_id, &leave)
            && signed_by_current_key(
                &leave.account_id,
                &signing_public_key,
                &chain,
                &leave_canon(&group_id, &leave),
                &leave.signature,
            )
    })
}

fn leave_shape_ok(group_id: &str, leave: &GroupLeave) -> bool {
    group_id_ok(group_id)
        && (leave.group_id.is_empty() || leave.group_id == group_id)
        && !leave.signature.is_empty()
        && is_account_id(&leave.account_id)
        && leave.revision >= 1
        && leave.issued_at >= 1
}

fn leave_verifies(group_id: &str, leave: &GroupLeave, signing_public_key: &str, chain: &[KeyRotation]) -> bool {
    leave_shape_ok(group_id, leave)
        && signed_by_account(
            &leave.account_id,
            signing_public_key,
            chain,
            &leave_canon(group_id, leave),
            &leave.signature,
            leave.issued_at,
        )
}

/// Whether `document` hands `previous` over to a new admin (docs/group-chats.md §4.1, "Handing
/// a group over"): exactly the next revision, chained to `previous`'s hash, of the same group or We, naming
/// another admin, with the same title, archive and bot (or the bot dropped) and none but `previous`'s
/// people. No crypto: see `verify_group_hand_over`.
#[uniffi::export]
pub fn is_group_hand_over(document: GroupDocument, previous: GroupDocument) -> bool {
    hands_over(&document, &previous)
}

fn hands_over(document: &GroupDocument, previous: &GroupDocument) -> bool {
    let earlier: BTreeSet<&str> = previous.members.iter().map(String::as_str).collect();
    document.group_id == previous.group_id
        && document.admin_account_id != previous.admin_account_id
        && previous.revision.checked_add(1) == Some(document.revision)
        && document.previous == document_hash(previous)
        && document.title == previous.title
        && document.archived == previous.archived
        && (document.bot().is_none() || document.bot() == previous.bot())
        && document.members.iter().all(|member| earlier.contains(member.as_str()))
}

/// A hand-over holds: `document` is well formed, hands `previous` over, and `previous`'s admin signed
/// it — the key is the one `previous.admin_account_id` names, or `key_chain_json` leads there.
#[uniffi::export]
pub fn verify_group_hand_over(
    document: GroupDocument,
    previous: GroupDocument,
    previous_admin_signing_public_key: String,
    key_chain_json: String,
) -> bool {
    key_chain_from_str(&key_chain_json)
        .is_some_and(|chain| hand_over_verifies(&document, &previous, &previous_admin_signing_public_key, &chain))
}

/// [`hand_over_verifies`] under the previous admin's current key only: a hand-over applied as the
/// latest revision (docs/protocol.md "Retired keys").
fn hand_over_verifies_current(
    document: &GroupDocument,
    previous: &GroupDocument,
    previous_admin_signing_public_key: &str,
    chain: &[KeyRotation],
) -> bool {
    !document.signature.is_empty()
        && well_formed(document)
        && hands_over(document, previous)
        && signed_by_current_key(
            &previous.admin_account_id,
            previous_admin_signing_public_key,
            chain,
            &document_canon(document),
            &document.signature,
        )
}

fn hand_over_verifies(
    document: &GroupDocument,
    previous: &GroupDocument,
    previous_admin_signing_public_key: &str,
    chain: &[KeyRotation],
) -> bool {
    !document.signature.is_empty()
        && well_formed(document)
        && hands_over(document, previous)
        && signed_by_account(
            &previous.admin_account_id,
            previous_admin_signing_public_key,
            chain,
            &document_canon(document),
            &document.signature,
            document.issued_at,
        )
}

/// The unsigned hand-over of `previous` to `new_admin_account_id`: the next revision with the same
/// title, archive and bot, and `members` (`previous`'s when none are given; fewer only).
pub fn next_group_hand_over(
    previous: &GroupDocument,
    new_admin_account_id: &str,
    issued_at: i64,
    members: Option<Vec<String>>,
) -> GroupDocument {
    let members = members.unwrap_or_else(|| previous.members.clone());
    GroupDocument {
        revision: previous.revision.saturating_add(1),
        previous: document_hash(previous),
        admin_account_id: new_admin_account_id.to_string(),
        members: members.into_iter().collect::<BTreeSet<_>>().into_iter().collect(),
        issued_at: issued_at.max(previous.issued_at.saturating_add(1)),
        signature: String::new(),
        ..previous.clone()
    }
}

/// `applied` is the revision of this group the device holds (none for a group it has not seen);
/// `server_admin_account_id` the admin of the first group it saw on this server;
/// `admin_key_chain_json` the admin's `key_chain` (`""` for none).
///
/// A document naming another admin than `applied`'s is a hand-over only when `applied`'s admin signed
/// it: `previous_admin_signing_public_key` (and `previous_admin_key_chain_json`) are that admin's keys.
/// Without them, or when it does not hold, it is `OtherGroupAdmin`. The revision already applied is
/// `Same` before any signature is checked: a hand-over, once applied, is not signed by the admin it
/// names. Anything else is the new latest revision and must be signed by its signer's **current** key
/// (docs/protocol.md "Retired keys"): a retired key, whatever `issued_at` says, is `Invalid` (a
/// hand-over: `OtherGroupAdmin`).
#[uniffi::export]
pub fn group_document_decision(
    document: GroupDocument,
    admin_signing_public_key: String,
    admin_key_chain_json: String,
    applied: Option<GroupDocument>,
    server_admin_account_id: Option<String>,
    previous_admin_signing_public_key: Option<String>,
    previous_admin_key_chain_json: String,
) -> GroupDocumentDecision {
    match (key_chain_from_str(&admin_key_chain_json), key_chain_from_str(&previous_admin_key_chain_json)) {
        (Some(chain), Some(previous_chain)) => decide(
            document,
            &admin_signing_public_key,
            &chain,
            applied,
            server_admin_account_id,
            previous_admin_signing_public_key.as_deref().map(|key| (key, previous_chain.as_slice())),
        ),
        _ => GroupDocumentDecision::Invalid,
    }
}

fn decide(
    document: GroupDocument,
    admin_signing_public_key: &str,
    chain: &[KeyRotation],
    applied: Option<GroupDocument>,
    server_admin_account_id: Option<String>,
    previous_admin: Option<(&str, &[KeyRotation])>,
) -> GroupDocumentDecision {
    if let Some(applied) = applied.as_ref().filter(|applied| applied.group_id == document.group_id) {
        if applied.revision == document.revision && document_hash(applied) == document_hash(&document) {
            return GroupDocumentDecision::Same;
        }
        if applied.admin_account_id != document.admin_account_id {
            return match previous_admin {
                Some((key, previous_chain))
                    if !key.is_empty() && hand_over_verifies_current(&document, applied, key, previous_chain) =>
                {
                    GroupDocumentDecision::HandOver
                }
                _ => GroupDocumentDecision::OtherGroupAdmin,
            };
        }
    }
    if !document_verifies_current(&document, admin_signing_public_key, chain) {
        return GroupDocumentDecision::Invalid;
    }
    let Some(applied) = applied else {
        return match server_admin_account_id.as_deref() {
            Some(admin) if !admin.is_empty() && admin != document.admin_account_id => {
                GroupDocumentDecision::ForeignAdmin
            }
            _ => GroupDocumentDecision::Apply,
        };
    };
    if applied.group_id != document.group_id {
        return GroupDocumentDecision::Invalid;
    }
    if applied.admin_account_id != document.admin_account_id {
        return GroupDocumentDecision::OtherGroupAdmin;
    }
    let applied_hash = document_hash(&applied);
    if document.revision <= applied.revision {
        return GroupDocumentDecision::Rollback;
    }
    if applied.revision.checked_add(1) == Some(document.revision) && document.previous != applied_hash {
        return GroupDocumentDecision::PreviousMismatch;
    }
    GroupDocumentDecision::Apply
}

/// `members` of the revision minus the accounts with a (checked) leave against that very revision
/// and minus deleted accounts; the bot likewise.
#[uniffi::export]
pub fn effective_group_membership(
    document: GroupDocument,
    leaves: Vec<GroupLeave>,
    deleted: Vec<String>,
) -> GroupMembership {
    let mut gone: BTreeSet<&str> = deleted.iter().map(String::as_str).collect();
    gone.extend(
        leaves
            .iter()
            .filter(|leave| {
                leave.revision == document.revision
                    && (leave.group_id.is_empty() || leave.group_id == document.group_id)
            })
            .map(|leave| leave.account_id.as_str()),
    );
    GroupMembership {
        members: document
            .members
            .iter()
            .filter(|member| !gone.contains(member.as_str()))
            .cloned()
            .collect(),
        bot_account_id: document.bot().filter(|bot| !gone.contains(bot)).map(str::to_string),
    }
}

/// The generalization of `TaoWe.route`: the envelope's `chat_id` (on v2 the sender's, signed) and
/// the payload's `chat` must agree. Neither set (or empty) is a direct message; both `we` is We;
/// both the same well-formed group id is that group; anything else is dropped. Whether the group is
/// known is the caller's to check.
#[uniffi::export]
pub fn chat_route(envelope_chat_id: Option<String>, payload_chat: Option<String>) -> ChatRoute {
    let envelope = envelope_chat_id.filter(|value| !value.is_empty());
    let payload = payload_chat.filter(|value| !value.is_empty());
    match (envelope, payload) {
        (None, None) => ChatRoute::Direct,
        (Some(envelope), Some(payload)) if envelope == payload => {
            if envelope == WE_CHAT_ID {
                ChatRoute::We
            } else if group_id_ok(&envelope) {
                ChatRoute::Group { group_id: envelope }
            } else {
                ChatRoute::Drop
            }
        }
        _ => ChatRoute::Drop,
    }
}

/// Whether `account_id` was in the effective membership when the broker stored a copy at
/// `server_sequence` (docs/group-chats.md §4.3). A revision or leave the broker accepted with
/// `after_sequence` A is in force for the copies after it (sequence > A). The revision in force is the
/// highest one accepted before the copy; a copy older than every known revision is judged by the
/// oldest known one, unless that is revision 1 — before it there was no group.
#[uniffi::export]
pub fn group_member_at(
    account_id: String,
    server_sequence: i64,
    revisions: Vec<GroupRevisionRecord>,
    leaves: Vec<GroupLeaveRecord>,
) -> bool {
    let mut ordered: Vec<&GroupRevisionRecord> = revisions.iter().collect();
    ordered.sort_by_key(|record| record.document.revision);
    let Some(oldest) = ordered.first() else {
        return false;
    };
    let in_force = match ordered
        .iter()
        .rev()
        .find(|record| record.after_sequence < server_sequence)
    {
        Some(record) => *record,
        None if oldest.document.revision == 1 => return false,
        None => *oldest,
    };
    let document = &in_force.document;
    if !document.members.contains(&account_id) && document.bot() != Some(account_id.as_str()) {
        return false;
    }
    !leaves.iter().any(|record| {
        record.statement.account_id == account_id
            && record.statement.revision == document.revision
            && record.after_sequence < server_sequence
    })
}

/// `group_member_at` for We (docs/protocol.md "We's signed member list"): whether the author of a We
/// copy stored at `server_sequence` was in We by the signed lists. We was there before its first
/// signed list, and so was the broker's word: with no list known, or for a copy older than revision
/// 1, the author counts. A copy older than every known revision but a later one is judged by the
/// oldest known, as a group's; We has no leave statements.
#[uniffi::export]
pub fn we_member_at(account_id: String, server_sequence: i64, revisions: Vec<GroupRevisionRecord>) -> bool {
    let Some(oldest) = revisions.iter().min_by_key(|record| record.document.revision) else {
        return true;
    };
    if oldest.document.revision == 1 && revisions.iter().all(|record| record.after_sequence >= server_sequence) {
        return true;
    }
    group_member_at(account_id, server_sequence, revisions, Vec::new())
}

/// When a group or We payload without `chat_revision` stops counting (docs/protocol.md "The
/// chat's revision in a payload"): 2026-12-28T00:00:00Z, two weeks after the clients that send it.
/// A copy its author signed (`sent_at`) before then is judged by `group_member_at` / `we_member_at`
/// as before; one signed later is dropped with a line asking its author to update TaoS.
pub const CHAT_REVISION_REQUIRED_FROM_MS: i64 = 1_798_416_000_000;

/// `chat_revision` of a group or We payload: the revision of the member list the sender had applied
/// when it sealed the copy, and the hex SHA-256 of that revision's canon. It is inside the
/// ciphertext, so the broker neither sees nor changes it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct ChatRevision {
    pub revision: i64,
    pub hash: String,
}

/// What a receiver does with a group or We copy by its `chat_revision` (docs/group-chats.md §4.3).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, uniffi::Enum)]
#[serde(rename_all = "snake_case")]
pub enum ChatRevisionVerdict {
    /// The author is in the named revision and, when that is older than the applied one, in the
    /// applied one too: show it.
    Accept,
    /// No `chat_revision` from a sender that had none to give (We before its first signed list, or
    /// a copy signed before `CHAT_REVISION_REQUIRED_FROM_MS`): judge it by `server_sequence` as
    /// before.
    Legacy,
    /// The copy names a revision newer than the applied one: read the group (or We) again and keep
    /// the copy aside, unseen, until that revision is applied; drop it after seven days.
    Hold,
    /// The named revision is one this device holds, but its hash is another: a forked member list.
    /// Acknowledge and drop.
    Mismatch,
    /// The author is not in the revision it names. Acknowledge and drop.
    NotMember,
    /// The author is no longer in the group (or We): removed, or left, after the revision it names.
    /// Drop it, with a line in the chat (docs/protocol.md "The chat's revision in a payload").
    Removed,
    /// No `chat_revision` on a copy signed after `CHAT_REVISION_REQUIRED_FROM_MS`: drop it, with a
    /// line that its author's TaoS needs an update.
    Outdated,
}

#[cfg(test)] // The names the shared vectors use.
impl ChatRevisionVerdict {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Accept => "accept",
            Self::Legacy => "legacy",
            Self::Hold => "hold",
            Self::Mismatch => "mismatch",
            Self::NotMember => "not_member",
            Self::Removed => "removed",
            Self::Outdated => "outdated",
        }
    }
}

fn is_lower_hex_64(value: &str) -> bool {
    value.len() == 64 && value.bytes().all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
}

/// Whether the author of a group or We copy counts, by the `chat_revision` its payload names
/// (docs/group-chats.md §4.3, docs/protocol.md "The chat's revision in a payload"), not by the
/// broker's `server_sequence`. `revisions` is the checked chain this device holds, the applied
/// revision (`a`) the highest; `leaves` its checked leave statements (none for We).
///
/// - No `chat_revision`: `Legacy` when this device holds no list (We before its first) or the
///   author signed the copy (`sent_at`) before `required_from`; `Outdated` after it.
/// - A revision `r` this device holds: `Mismatch` when the hash is not `r`'s; `NotMember` when `r`
///   does not list the author (people or bot); `Removed` when the author left against `r`, or `r`
///   is older than `a` and the author is not in `a`'s effective membership; `Accept` otherwise.
/// - A revision it does not hold: `Hold` above `a`; below it (older than the chain it holds, or a
///   gap) `Accept` when the author is in `a`'s effective membership, `Removed` when not.
#[uniffi::export]
pub fn chat_revision_verdict(
    author_account_id: String,
    chat_revision: Option<ChatRevision>,
    revisions: Vec<GroupRevisionRecord>,
    leaves: Vec<GroupLeaveRecord>,
    sent_at: i64,
    required_from: i64,
) -> ChatRevisionVerdict {
    let Some(applied) = revisions.iter().max_by_key(|record| record.document.revision) else {
        return if chat_revision.is_some() { ChatRevisionVerdict::Hold } else { ChatRevisionVerdict::Legacy };
    };
    let Some(named) = chat_revision else {
        return if sent_at < required_from { ChatRevisionVerdict::Legacy } else { ChatRevisionVerdict::Outdated };
    };
    if named.revision < 1 || !is_lower_hex_64(&named.hash) {
        return ChatRevisionVerdict::Mismatch;
    }
    let applied = &applied.document;
    let statements: Vec<GroupLeave> = leaves.iter().map(|record| record.statement.clone()).collect();
    let in_applied = {
        let membership = effective_group_membership(applied.clone(), statements.clone(), Vec::new());
        membership.members.contains(&author_account_id)
            || membership.bot_account_id.as_deref() == Some(author_account_id.as_str())
    };
    let Some(held) = revisions.iter().find(|record| record.document.revision == named.revision) else {
        if named.revision > applied.revision {
            return ChatRevisionVerdict::Hold;
        }
        return if in_applied { ChatRevisionVerdict::Accept } else { ChatRevisionVerdict::Removed };
    };
    let document = &held.document;
    if document_hash(document) != named.hash {
        return ChatRevisionVerdict::Mismatch;
    }
    if !document.members.contains(&author_account_id) && document.bot() != Some(author_account_id.as_str()) {
        return ChatRevisionVerdict::NotMember;
    }
    let left_against_named = statements.iter().any(|leave| {
        leave.account_id == author_account_id
            && leave.revision == document.revision
            && (leave.group_id.is_empty() || leave.group_id == document.group_id)
    });
    if left_against_named || !in_applied {
        return ChatRevisionVerdict::Removed;
    }
    ChatRevisionVerdict::Accept
}

/// docs/group-chats.md §7.1: whether the group's bot gets a copy. A message only when addressed to
/// it; a reaction when its target is the bot's or was addressed to the bot; an edit when its target
/// was addressed to the bot; a delete always; anything else never.
#[uniffi::export]
pub fn group_seals_for_bot(
    kind: String,
    addressed_to: Vec<String>,
    bot_account_id: Option<String>,
    target: Option<GroupMessageRef>,
) -> bool {
    let Some(bot) = bot_account_id.filter(|bot| !bot.is_empty()) else {
        return false;
    };
    match kind.as_str() {
        MESSAGE_KIND => addressed_to.contains(&bot),
        REACTION_KIND => target.is_some_and(|target| {
            target.author_account_id == bot || target.addressed_to.contains(&bot)
        }),
        EDIT_KIND => target.is_some_and(|target| target.addressed_to.contains(&bot)),
        DELETE_KIND => true,
        _ => false,
    }
}

/// The accounts a copy is sealed for, sorted: every person of the effective membership (the sender's
/// own account among them, for its other devices) and the bot when `seal_for_bot`. The bot sending
/// seals for the people only. Empty when the sender is not a member.
#[uniffi::export]
pub fn group_recipients(membership: GroupMembership, own_account_id: String, seal_for_bot: bool) -> Vec<String> {
    let bot = membership.bot_account_id.filter(|bot| !bot.is_empty());
    if !membership.members.contains(&own_account_id) && bot.as_ref() != Some(&own_account_id) {
        return Vec::new();
    }
    let mut recipients: BTreeSet<String> = membership.members.into_iter().collect();
    if let Some(bot) = bot.filter(|bot| seal_for_bot && *bot != own_account_id) {
        recipients.insert(bot);
    }
    recipients.into_iter().collect()
}

/// `addressed_to` of a message (docs/group-chats.md §5.4), sorted: the members picked in the `@`
/// suggestion, plus the bot when the message replies in a thread whose root the bot wrote or was
/// addressed to the bot. Never the sender itself.
#[uniffi::export]
pub fn group_addressed_to(
    sender_account_id: String,
    mentioned: Vec<String>,
    bot_account_id: Option<String>,
    thread_root: Option<GroupMessageRef>,
) -> Vec<String> {
    let mut addressed: BTreeSet<String> = mentioned.into_iter().filter(|account| !account.is_empty()).collect();
    if let (Some(bot), Some(root)) = (bot_account_id.filter(|bot| !bot.is_empty()), thread_root)
        && (root.author_account_id == bot || root.addressed_to.contains(&bot)) {
            addressed.insert(bot);
        }
    addressed.remove(&sender_account_id);
    addressed.into_iter().collect()
}

/// The history package of a message addressed to the bot (docs/group-chats.md §7.1): `timeline` is
/// the group as the sender's device holds it, in order, up to but not including that message. The
/// package is every message after the last one somebody (not the bot itself) addressed to the bot,
/// deleted ones left out; the whole timeline when there is no such message.
#[uniffi::export]
pub fn group_bot_history(timeline: Vec<GroupTimelineItem>, bot_account_id: Option<String>) -> Vec<GroupHistoryEntry> {
    let Some(bot) = bot_account_id.filter(|bot| !bot.is_empty()) else {
        return Vec::new();
    };
    let start = timeline
        .iter()
        .rposition(|item| item.addressed_to.contains(&bot) && item.entry.author_account_id != bot)
        .map_or(0, |index| index + 1);
    timeline
        .into_iter()
        .skip(start)
        .filter(|item| !item.deleted)
        .map(|item| item.entry)
        .collect()
}

impl Identity {
    /// The admin's client: `document` with its title trimmed and its people sorted and deduplicated,
    /// signed. Refused when
    /// this identity is not the document's admin or the document breaks a rule.
    pub fn sign_group_document(&self, document: &GroupDocument) -> Result<GroupDocument, GroupError> {
        let mut unsigned = document.clone();
        unsigned.title = unsigned.title.trim().to_string();
        unsigned.members = unsigned.members.into_iter().collect::<BTreeSet<_>>().into_iter().collect();
        unsigned.bot_account_id = unsigned.bot_account_id.filter(|bot| !bot.is_empty());
        unsigned.signature = String::new();
        if unsigned.admin_account_id != self.account_id()? {
            return Err(GroupError::NotTheAdmin);
        }
        if !well_formed(&unsigned) {
            return Err(GroupError::BrokenRule);
        }
        let signature = self.sign(document_canon(&unsigned).as_bytes())?;
        Ok(GroupDocument { signature, ..unsigned })
    }

    /// The previous admin's client: `previous` handed over to `new_admin_account_id`
    /// (`next_group_hand_over`), signed by this identity, which must be `previous`'s admin.
    pub fn sign_group_hand_over(
        &self,
        previous: &GroupDocument,
        new_admin_account_id: &str,
        issued_at: i64,
        members: Option<Vec<String>>,
    ) -> Result<GroupDocument, GroupError> {
        if previous.admin_account_id != self.account_id()? {
            return Err(GroupError::NotThePreviousAdmin);
        }
        let unsigned = next_group_hand_over(previous, new_admin_account_id, issued_at, members);
        if !well_formed(&unsigned) || !hands_over(&unsigned, previous) {
            return Err(GroupError::BrokenHandOver);
        }
        let signature = self.sign(document_canon(&unsigned).as_bytes())?;
        Ok(GroupDocument { signature, ..unsigned })
    }

    /// A prepared hand-over of `previous` (its people and bot as the previous admin's client left
    /// them) signed by this identity, `previous`'s admin, once it holds as one.
    pub fn sign_prepared_hand_over(&self, document: &GroupDocument, previous: &GroupDocument) -> Result<GroupDocument, GroupError> {
        if previous.admin_account_id != self.account_id()? {
            return Err(GroupError::NotThePreviousAdmin);
        }
        let unsigned = GroupDocument { signature: String::new(), ..document.clone() };
        if !well_formed(&unsigned) || !hands_over(&unsigned, previous) {
            return Err(GroupError::BrokenHandOver);
        }
        let signature = self.sign(document_canon(&unsigned).as_bytes())?;
        Ok(GroupDocument { signature, ..unsigned })
    }

    /// docs/protocol.md "Retired keys": `previous`, this identity's group or We, signed again under the
    /// current key — the next revision with the same title, archive and bot, and `members`
    /// (`previous`'s when none are given: those who left against it and deleted accounts may go).
    pub fn sign_group_again(
        &self,
        previous: &GroupDocument,
        issued_at: i64,
        members: Option<Vec<String>>,
    ) -> Result<GroupDocument, GroupError> {
        if previous.admin_account_id != self.account_id()? {
            return Err(GroupError::NotTheAdmin);
        }
        let next = next_group_hand_over(previous, &previous.admin_account_id, issued_at, members);
        let earlier: BTreeSet<&str> = previous.members.iter().map(String::as_str).collect();
        if !next.members.iter().all(|member| earlier.contains(member.as_str())) {
            return Err(GroupError::BrokenRule);
        }
        self.sign_group_document(&next)
    }

    /// The leaving member's statement against `revision`, signed by this identity.
    pub fn sign_group_leave(&self, group_id: &str, revision: i64, issued_at: i64) -> Result<GroupLeave, GroupError> {
        if !group_id_ok(group_id) || revision < 1 || issued_at < 1 {
            return Err(GroupError::InvalidLeave);
        }
        let unsigned = GroupLeave {
            group_id: group_id.to_string(),
            account_id: self.account_id()?,
            revision,
            issued_at,
            signature: String::new(),
        };
        let signature = self.sign(leave_canon(group_id, &unsigned).as_bytes())?;
        Ok(GroupLeave { signature, ..unsigned })
    }
}

#[uniffi::export]
impl TaoIdentity {
    /// docs/group-chats.md §4.1: this account, the group's admin, signs a revision (its people sorted
    /// and deduplicated first).
    pub fn sign_group_document(&self, document: GroupDocument) -> Result<GroupDocument, CoreError> {
        Ok(self.identity.sign_group_document(&document)?)
    }

    /// docs/group-chats.md §4.1, "Handing a group over": this account, `previous`'s admin, hands the group
    /// (or We) over to `new_admin_account_id`; `members` are `previous`'s or fewer (none: the same).
    pub fn sign_group_hand_over(
        &self,
        previous: GroupDocument,
        new_admin_account_id: String,
        issued_at: i64,
        members: Option<Vec<String>>,
    ) -> Result<GroupDocument, CoreError> {
        Ok(self.identity.sign_group_hand_over(&previous, &new_admin_account_id, issued_at, members)?)
    }

    /// docs/protocol.md "Retired keys": this account, `previous`'s admin, signs its group (or We) again
    /// under its current key after its keys changed — the next revision with the same content;
    /// `members` are `previous`'s or fewer (none: the same).
    pub fn sign_group_again(
        &self,
        previous: GroupDocument,
        issued_at: i64,
        members: Option<Vec<String>>,
    ) -> Result<GroupDocument, CoreError> {
        Ok(self.identity.sign_group_again(&previous, issued_at, members)?)
    }

    /// docs/group-chats.md §4.1, "Handing a group over": a hand-over this device prepared (`document`, the
    /// next revision of `previous` naming the new admin) signed by this account, `previous`'s admin.
    pub fn sign_hand_over(&self, document: GroupDocument, previous: GroupDocument) -> Result<GroupDocument, CoreError> {
        Ok(self.identity.sign_prepared_hand_over(&document, &previous)?)
    }

    /// docs/group-chats.md §4.1: this account's statement that it leaves `group_id` at `revision`.
    pub fn sign_group_leave(&self, group_id: String, revision: i64, issued_at: i64) -> Result<GroupLeave, CoreError> {
        Ok(self.identity.sign_group_leave(&group_id, revision, issued_at)?)
    }
}

// The C ABI (Windows): each function takes one JSON object and writes JSON, a plain string, or 1/0.

#[derive(Deserialize)]
struct DocumentKeyInput {
    document: GroupDocument,
    signing_public_key: String,
    #[serde(default)]
    key_chain: Option<serde_json::Value>,
}

#[derive(Deserialize)]
struct LeaveKeyInput {
    group_id: String,
    statement: GroupLeave,
    signing_public_key: String,
    #[serde(default)]
    key_chain: Option<serde_json::Value>,
}

#[derive(Deserialize)]
struct DecisionInput {
    document: GroupDocument,
    signing_public_key: String,
    #[serde(default)]
    admin_key_chain: Option<serde_json::Value>,
    #[serde(default)]
    applied: Option<GroupDocument>,
    #[serde(default)]
    server_admin_account_id: Option<String>,
    #[serde(default)]
    previous_admin_signing_public_key: Option<String>,
    #[serde(default)]
    previous_admin_key_chain: Option<serde_json::Value>,
}

#[derive(Deserialize)]
struct HandOverInput {
    document: GroupDocument,
    previous: GroupDocument,
    signing_public_key: String,
    #[serde(default)]
    key_chain: Option<serde_json::Value>,
}

#[derive(Deserialize)]
struct WeMemberAtInput {
    account_id: String,
    server_sequence: i64,
    #[serde(default)]
    revisions: Vec<GroupRevisionRecord>,
}

#[derive(Deserialize)]
struct ChatRevisionInput {
    author_account_id: String,
    #[serde(default)]
    chat_revision: Option<ChatRevision>,
    #[serde(default)]
    revisions: Vec<GroupRevisionRecord>,
    #[serde(default)]
    leaves: Vec<GroupLeaveRecord>,
    sent_at: i64,
    #[serde(default = "chat_revision_required_from")]
    required_from: i64,
}

fn chat_revision_required_from() -> i64 {
    CHAT_REVISION_REQUIRED_FROM_MS
}

#[derive(Deserialize)]
struct EffectiveInput {
    document: GroupDocument,
    #[serde(default)]
    leaves: Vec<GroupLeave>,
    #[serde(default)]
    deleted: Vec<String>,
}

#[derive(Deserialize)]
struct RouteInput {
    #[serde(default)]
    envelope_chat_id: Option<String>,
    #[serde(default)]
    payload_chat: Option<String>,
}

#[derive(Deserialize)]
struct MemberAtInput {
    account_id: String,
    server_sequence: i64,
    #[serde(default)]
    revisions: Vec<GroupRevisionRecord>,
    #[serde(default)]
    leaves: Vec<GroupLeaveRecord>,
}

#[derive(Deserialize)]
struct SealsForBotInput {
    kind: String,
    #[serde(default)]
    addressed_to: Vec<String>,
    #[serde(default)]
    bot_account_id: Option<String>,
    #[serde(default)]
    target: Option<GroupMessageRef>,
}

#[derive(Deserialize)]
struct RecipientsInput {
    membership: GroupMembership,
    own_account_id: String,
    seal_for_bot: bool,
}

#[derive(Deserialize)]
struct AddressedToInput {
    sender_account_id: String,
    #[serde(default)]
    mentioned: Vec<String>,
    #[serde(default)]
    bot_account_id: Option<String>,
    #[serde(default)]
    thread_root: Option<GroupMessageRef>,
}

#[derive(Deserialize)]
struct BotHistoryInput {
    #[serde(default)]
    timeline: Vec<GroupTimelineItem>,
    #[serde(default)]
    bot_account_id: Option<String>,
}

#[derive(Deserialize)]
struct SignLeaveInput {
    group_id: String,
    revision: i64,
    issued_at: i64,
}

#[derive(Deserialize)]
struct HandOverPairInput {
    document: GroupDocument,
    previous: GroupDocument,
}

unsafe fn read_json<T: for<'de> Deserialize<'de>>(input: *const c_char) -> Result<T, String> {
    let text = unsafe { read_c_string(input)? };
    serde_json::from_str(&text).map_err(|error| error.to_string())
}

unsafe fn write_json(output: *mut *mut c_char, value: &impl Serialize) -> Result<(), String> {
    let text = serde_json::to_string(value).map_err(|error| error.to_string())?;
    unsafe { write_c_string(output, text) }
}

unsafe fn write_flag(result_out: *mut i32, value: bool) -> Result<(), String> {
    if result_out.is_null() {
        return Err("result pointer is null".to_string());
    }
    unsafe { *result_out = i32::from(value) };
    Ok(())
}

/// A fresh group id (`grp_` and 22 base62 characters).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_group_new_id(output: *mut *mut c_char, error_out: *mut *mut c_char) -> i32 {
    ffi_call(error_out, || {
        let id = new_group_id().map_err(|error| error.to_string())?;
        unsafe { write_c_string(output, id) }
    })
}

/// Whether `title` (a C string) is a group title: 1–120 scalars, trimmed, no control characters.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_group_title_valid(
    title: *const c_char,
    result_out: *mut i32,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let title = unsafe { read_c_string(title)? };
        unsafe { write_flag(result_out, title_ok(&title)) }
    })
}

/// The canon of a document (its JSON form) as a C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_group_document_canonical_json(
    document_json: *const c_char,
    output: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let document: GroupDocument = unsafe { read_json(document_json)? };
        unsafe { write_c_string(output, document_canon(&document)) }
    })
}

/// The hex SHA-256 of a document's canon: the next revision's `previous`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_group_document_hash_json(
    document_json: *const c_char,
    output: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let document: GroupDocument = unsafe { read_json(document_json)? };
        unsafe { write_c_string(output, document_hash(&document)) }
    })
}

/// `{"document", "signing_public_key", "key_chain"}`: whether the admin signed this well-formed
/// document (`key_chain` absent or `null` for an admin that never reissued its keys).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_group_document_verify_json(
    input_json: *const c_char,
    result_out: *mut i32,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let input: DocumentKeyInput = unsafe { read_json(input_json)? };
        let verified = key_chain_from_json(input.key_chain.as_ref())
            .is_some_and(|chain| document_verifies(&input.document, &input.signing_public_key, &chain));
        unsafe { write_flag(result_out, verified) }
    })
}

/// `{"group_id", "statement", "signing_public_key", "key_chain"}`: whether the leaver itself signed
/// the statement.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_group_leave_verify_json(
    input_json: *const c_char,
    result_out: *mut i32,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let input: LeaveKeyInput = unsafe { read_json(input_json)? };
        let verified = key_chain_from_json(input.key_chain.as_ref()).is_some_and(|chain| {
            leave_verifies(&input.group_id, &input.statement, &input.signing_public_key, &chain)
        });
        unsafe { write_flag(result_out, verified) }
    })
}

/// `{"group_id", "statement", "signing_public_key", "key_chain"}`: whether the leaver signed a
/// statement the device has not applied yet with its **current** key (docs/protocol.md "Retired keys").
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_group_leave_verify_current_json(
    input_json: *const c_char,
    result_out: *mut i32,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let input: LeaveKeyInput = unsafe { read_json(input_json)? };
        let verified = key_chain_from_json(input.key_chain.as_ref()).is_some_and(|chain| {
            leave_shape_ok(&input.group_id, &input.statement)
                && signed_by_current_key(
                    &input.statement.account_id,
                    &input.signing_public_key,
                    &chain,
                    &leave_canon(&input.group_id, &input.statement),
                    &input.statement.signature,
                )
        });
        unsafe { write_flag(result_out, verified) }
    })
}

/// `{"document", "signing_public_key", "admin_key_chain", "applied", "server_admin_account_id",
/// "previous_admin_signing_public_key", "previous_admin_key_chain"}` → `apply`, `foreign_admin`, `same`,
/// `invalid`, `other_group_admin`, `rollback`, `previous_mismatch` or `hand_over`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_group_document_decision_json(
    input_json: *const c_char,
    output: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let input: DecisionInput = unsafe { read_json(input_json)? };
        let decision = match (
            key_chain_from_json(input.admin_key_chain.as_ref()),
            key_chain_from_json(input.previous_admin_key_chain.as_ref()),
        ) {
            (Some(chain), Some(previous_chain)) => decide(
                input.document,
                &input.signing_public_key,
                &chain,
                input.applied,
                input.server_admin_account_id,
                input
                    .previous_admin_signing_public_key
                    .as_deref()
                    .map(|key| (key, previous_chain.as_slice())),
            ),
            _ => GroupDocumentDecision::Invalid,
        };
        unsafe { write_c_string(output, decision.as_str()) }
    })
}

/// `{"document", "leaves", "deleted"}` → `{"members", "bot_account_id"}`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_group_effective_membership_json(
    input_json: *const c_char,
    output_json: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let input: EffectiveInput = unsafe { read_json(input_json)? };
        let membership = effective_group_membership(input.document, input.leaves, input.deleted);
        unsafe { write_json(output_json, &membership) }
    })
}

/// `{"envelope_chat_id", "payload_chat"}` → `{"route": "direct" | "we" | "group" | "drop", "group_id"}`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_chat_route_json(
    input_json: *const c_char,
    output_json: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let input: RouteInput = unsafe { read_json(input_json)? };
        let route = chat_route(input.envelope_chat_id, input.payload_chat);
        unsafe { write_json(output_json, &route) }
    })
}

/// `{"account_id", "server_sequence", "revisions", "leaves"}` (each record a document or statement
/// with `after_sequence`): whether the account was a member when the copy was stored.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_group_member_at_json(
    input_json: *const c_char,
    result_out: *mut i32,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let input: MemberAtInput = unsafe { read_json(input_json)? };
        let member = group_member_at(input.account_id, input.server_sequence, input.revisions, input.leaves);
        unsafe { write_flag(result_out, member) }
    })
}

/// `{"account_id", "server_sequence", "revisions"}` (each record a We document with
/// `after_sequence`): whether the account was in We when the copy was stored.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_we_member_at_json(
    input_json: *const c_char,
    result_out: *mut i32,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let input: WeMemberAtInput = unsafe { read_json(input_json)? };
        let member = we_member_at(input.account_id, input.server_sequence, input.revisions);
        unsafe { write_flag(result_out, member) }
    })
}

/// `{"author_account_id", "chat_revision", "revisions", "leaves", "sent_at", "required_from"}`
/// (`required_from` defaults to `CHAT_REVISION_REQUIRED_FROM_MS`): the verdict on a group or We copy
/// by its `chat_revision`, as a JSON string (`"accept"`, `"legacy"`, `"hold"`, `"mismatch"`,
/// `"not_member"`, `"removed"`, `"outdated"`).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_chat_revision_verdict_json(
    input_json: *const c_char,
    output_json: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let input: ChatRevisionInput = unsafe { read_json(input_json)? };
        let verdict = chat_revision_verdict(
            input.author_account_id,
            input.chat_revision,
            input.revisions,
            input.leaves,
            input.sent_at,
            input.required_from,
        );
        unsafe { write_json(output_json, &verdict) }
    })
}

/// `{"document", "previous", "signing_public_key", "key_chain"}` (the previous admin's key): whether
/// the document hands `previous` over to a new admin.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_group_hand_over_verify_json(
    input_json: *const c_char,
    result_out: *mut i32,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let input: HandOverInput = unsafe { read_json(input_json)? };
        let verified = key_chain_from_json(input.key_chain.as_ref()).is_some_and(|chain| {
            hand_over_verifies(&input.document, &input.previous, &input.signing_public_key, &chain)
        });
        unsafe { write_flag(result_out, verified) }
    })
}

/// `{"document", "previous"}`: whether `document` structurally hands `previous` over to a new admin.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_group_is_hand_over_json(
    input_json: *const c_char,
    result_out: *mut i32,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let input: HandOverPairInput = unsafe { read_json(input_json)? };
        unsafe { write_flag(result_out, hands_over(&input.document, &input.previous)) }
    })
}

/// `{"kind", "addressed_to", "bot_account_id", "target": {"author_account_id", "addressed_to"}}`:
/// whether the group's bot gets a copy.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_group_seals_for_bot_json(
    input_json: *const c_char,
    result_out: *mut i32,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let input: SealsForBotInput = unsafe { read_json(input_json)? };
        let seals = group_seals_for_bot(input.kind, input.addressed_to, input.bot_account_id, input.target);
        unsafe { write_flag(result_out, seals) }
    })
}

/// `{"membership", "own_account_id", "seal_for_bot"}` → the sorted account ids to seal for.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_group_recipients_json(
    input_json: *const c_char,
    output_json: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let input: RecipientsInput = unsafe { read_json(input_json)? };
        let recipients = group_recipients(input.membership, input.own_account_id, input.seal_for_bot);
        unsafe { write_json(output_json, &recipients) }
    })
}

/// `{"sender_account_id", "mentioned", "bot_account_id", "thread_root"}` → the sorted `addressed_to`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_group_addressed_to_json(
    input_json: *const c_char,
    output_json: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let input: AddressedToInput = unsafe { read_json(input_json)? };
        let addressed = group_addressed_to(
            input.sender_account_id,
            input.mentioned,
            input.bot_account_id,
            input.thread_root,
        );
        unsafe { write_json(output_json, &addressed) }
    })
}

/// `{"timeline", "bot_account_id"}` → the `history` array the bot's copy carries.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_group_bot_history_json(
    input_json: *const c_char,
    output_json: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let input: BotHistoryInput = unsafe { read_json(input_json)? };
        let history = group_bot_history(input.timeline, input.bot_account_id);
        unsafe { write_json(output_json, &history) }
    })
}

/// The admin's identity signs a document (its JSON form, people sorted and deduplicated first).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_identity_sign_group_document_json(
    identity: *const TaoIdentityHandle,
    document_json: *const c_char,
    output_json: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let identity = unsafe { identity.as_ref() }.ok_or_else(|| "identity handle is null".to_string())?;
        let document: GroupDocument = unsafe { read_json(document_json)? };
        let signed = identity
            .identity
            .sign_group_document(&document)
            .map_err(|error| error.to_string())?;
        unsafe { write_json(output_json, &signed) }
    })
}

/// `{"group_id", "revision", "issued_at"}` → this identity's signed leave statement.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_identity_sign_group_leave_json(
    identity: *const TaoIdentityHandle,
    input_json: *const c_char,
    output_json: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let identity = unsafe { identity.as_ref() }.ok_or_else(|| "identity handle is null".to_string())?;
        let input: SignLeaveInput = unsafe { read_json(input_json)? };
        let leave = identity
            .identity
            .sign_group_leave(&input.group_id, input.revision, input.issued_at)
            .map_err(|error| error.to_string())?;
        unsafe { write_json(output_json, &leave) }
    })
}

#[derive(Deserialize)]
struct SignAgainInput {
    previous: GroupDocument,
    issued_at: i64,
    #[serde(default)]
    members: Option<Vec<String>>,
}

/// `{"previous", "issued_at", "members"?}` → this identity, `previous`'s admin, signs its group (or We)
/// again under its current key after its keys changed: the next revision with the same content,
/// `members` `previous`'s or fewer (docs/protocol.md "Retired keys").
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_identity_sign_group_again_json(
    identity: *const TaoIdentityHandle,
    input_json: *const c_char,
    output_json: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let identity = unsafe { identity.as_ref() }.ok_or_else(|| "identity handle is null".to_string())?;
        let input: SignAgainInput = unsafe { read_json(input_json)? };
        let signed = identity
            .identity
            .sign_group_again(&input.previous, input.issued_at, input.members)
            .map_err(|error| error.to_string())?;
        unsafe { write_json(output_json, &signed) }
    })
}

/// `{"document", "previous"}` → the previous admin's identity signs the prepared hand-over document.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_identity_sign_group_hand_over_json(
    identity: *const TaoIdentityHandle,
    input_json: *const c_char,
    output_json: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let identity = unsafe { identity.as_ref() }.ok_or_else(|| "identity handle is null".to_string())?;
        let input: HandOverPairInput = unsafe { read_json(input_json)? };
        let signed = identity
            .identity
            .sign_prepared_hand_over(&input.document, &input.previous)
            .map_err(|error| error.to_string())?;
        unsafe { write_json(output_json, &signed) }
    })
}

#[cfg(test)]
mod tests {
    use std::{ffi::CString, ptr};

    use serde_json::{Value, json};

    use super::*;
    use crate::{RawKeyExport, ffi::tao_core_string_free};

    const VECTORS: &str = include_str!("../tests/vectors/group_vectors.json");

    fn vectors() -> Value {
        serde_json::from_str(VECTORS).expect("vectors parse")
    }

    fn of<T: for<'de> Deserialize<'de>>(value: &Value) -> T {
        serde_json::from_value(value.clone()).expect("vector case parses")
    }

    fn strings(value: &Value) -> Vec<String> {
        of(value)
    }

    fn optional(value: &Value) -> Option<String> {
        value.as_str().map(str::to_string)
    }

    /// Calls a C ABI function that writes a string and hands back that string.
    fn c_string(call: impl FnOnce(*const c_char, *mut *mut c_char, *mut *mut c_char) -> i32, input: &Value) -> String {
        let input = CString::new(input.to_string()).unwrap();
        let (mut output, mut error) = (ptr::null_mut(), ptr::null_mut());
        assert_eq!(call(input.as_ptr(), &mut output, &mut error), 0, "the call failed");
        let text = unsafe { std::ffi::CStr::from_ptr(output) }.to_str().unwrap().to_string();
        unsafe { tao_core_string_free(output) };
        text
    }

    fn c_flag(call: impl FnOnce(*const c_char, *mut i32, *mut *mut c_char) -> i32, input: &Value) -> bool {
        let input = CString::new(input.to_string()).unwrap();
        let (mut result, mut error) = (-1, ptr::null_mut());
        assert_eq!(call(input.as_ptr(), &mut result, &mut error), 0, "the call failed");
        result == 1
    }

    #[test]
    fn this_copy_of_the_vectors_is_the_bot_librarys() {
        let original = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../Bot/tests/group_vectors.json");
        // The crate builds alone too; the copy is checked wherever the repository is whole.
        if let Ok(text) = std::fs::read_to_string(original) {
            assert_eq!(text, VECTORS, "run Bot/tests/make_group_vectors.py");
        }
    }

    #[test]
    fn canon_hash_and_signing_match_the_vectors() {
        let vectors = vectors();
        for case in vectors["canon"].as_array().unwrap() {
            let document: GroupDocument = of(&case["document"]);
            assert_eq!(canonical_group_document(document.clone()), case["canonical"].as_str().unwrap());
            assert_eq!(group_document_hash(document.clone()), case["hash"].as_str().unwrap());
            assert_eq!(serde_json::to_value(&document).unwrap(), case["document"]);
            assert_eq!(
                c_string(|i, o, e| unsafe { tao_group_document_canonical_json(i, o, e) }, &case["document"]),
                case["canonical"].as_str().unwrap()
            );
            assert_eq!(
                c_string(|i, o, e| unsafe { tao_group_document_hash_json(i, o, e) }, &case["document"]),
                case["hash"].as_str().unwrap()
            );
        }
        for case in vectors["leave_canon"].as_array().unwrap() {
            let leave: GroupLeave = of(&case["statement"]);
            assert_eq!(
                canonical_group_leave(case["group_id"].as_str().unwrap().to_string(), leave),
                case["canonical"].as_str().unwrap()
            );
        }

        let sign = &vectors["sign"];
        let export: RawKeyExport = of(&json!({
            "version": "v1",
            "signing_private_key": sign["signing_private_key"],
            "encryption_private_key": sign["encryption_private_key"],
        }));
        let identity = Identity::import_raw(&export).unwrap();
        let signed = identity.sign_group_document(&of(&sign["document"])).unwrap();
        assert_eq!(serde_json::to_value(&signed).unwrap(), sign["signed"]);
        let leave = identity
            .sign_group_leave(
                sign["leave"]["group_id"].as_str().unwrap(),
                sign["leave"]["revision"].as_i64().unwrap(),
                sign["leave"]["issued_at"].as_i64().unwrap(),
            )
            .unwrap();
        assert_eq!(serde_json::to_value(&leave).unwrap(), sign["signed_leave"]);
        assert!(matches!(
            Identity::generate().unwrap().sign_group_document(&of(&sign["document"])),
            Err(GroupError::NotTheAdmin)
        ));
        let mut broken: GroupDocument = of(&sign["document"]);
        broken.title = String::new();
        assert!(matches!(identity.sign_group_document(&broken), Err(GroupError::BrokenRule)));

        // The same through the C ABI, from a handle.
        let raw = CString::new(identity.export_raw_json().unwrap()).unwrap();
        let (mut handle, mut error) = (ptr::null_mut(), ptr::null_mut());
        assert_eq!(unsafe { crate::ffi::tao_identity_import_raw(raw.as_ptr(), &mut handle, &mut error) }, 0);
        let signed = c_string(
            |i, o, e| unsafe { tao_identity_sign_group_document_json(handle, i, o, e) },
            &sign["document"],
        );
        assert_eq!(serde_json::from_str::<Value>(&signed).unwrap(), sign["signed"]);
        let leave = c_string(|i, o, e| unsafe { tao_identity_sign_group_leave_json(handle, i, o, e) }, &sign["leave"]);
        assert_eq!(serde_json::from_str::<Value>(&leave).unwrap(), sign["signed_leave"]);
        unsafe { crate::ffi::tao_identity_destroy(handle) };
    }

    #[test]
    fn documents_and_leaves_verify_as_the_vectors_say() {
        let vectors = vectors();
        let chain = |value: &Value| if value.is_null() { String::new() } else { value.to_string() };
        for case in vectors["documents"].as_array().unwrap() {
            let verified = verify_group_document(
                of(&case["document"]),
                case["signing_public_key"].as_str().unwrap().to_string(),
                chain(&case["key_chain"]),
            );
            assert_eq!(verified, case["valid"].as_bool().unwrap(), "{}", case["name"]);
            let through_c = c_flag(|i, r, e| unsafe { tao_group_document_verify_json(i, r, e) }, case);
            assert_eq!(through_c, verified, "C ABI: {}", case["name"]);
        }
        for case in vectors["leaves"].as_array().unwrap() {
            let verified = verify_group_leave(
                case["group_id"].as_str().unwrap().to_string(),
                of(&case["statement"]),
                case["signing_public_key"].as_str().unwrap().to_string(),
                chain(&case["key_chain"]),
            );
            assert_eq!(verified, case["valid"].as_bool().unwrap(), "{}", case["name"]);
            let through_c = c_flag(|i, r, e| unsafe { tao_group_leave_verify_json(i, r, e) }, case);
            assert_eq!(through_c, verified, "C ABI: {}", case["name"]);
            // docs/protocol.md "Retired keys": a statement not applied yet, only under the current key.
            let current = verify_group_leave_current(
                case["group_id"].as_str().unwrap().to_string(),
                of(&case["statement"]),
                case["signing_public_key"].as_str().unwrap().to_string(),
                chain(&case["key_chain"]),
            );
            assert_eq!(current, case["current"].as_bool().unwrap(), "current: {}", case["name"]);
            let current_through_c = c_flag(|i, r, e| unsafe { tao_group_leave_verify_current_json(i, r, e) }, case);
            assert_eq!(current_through_c, current, "C ABI current: {}", case["name"]);
        }
    }

    #[test]
    fn decisions_follow_the_rules() {
        for case in vectors()["decisions"].as_array().unwrap() {
            let chain = &case["admin_key_chain"];
            let decision = group_document_decision(
                of(&case["document"]),
                case["signing_public_key"].as_str().unwrap().to_string(),
                if chain.is_null() { String::new() } else { chain.to_string() },
                of(&case["applied"]),
                optional(&case["server_admin_account_id"]),
                optional(&case["previous_admin_signing_public_key"]),
                {
                    let previous_chain = &case["previous_admin_key_chain"];
                    if previous_chain.is_null() { String::new() } else { previous_chain.to_string() }
                },
            );
            assert_eq!(decision.as_str(), case["decision"].as_str().unwrap(), "{}", case["name"]);
            assert_eq!(serde_json::to_value(decision).unwrap(), case["decision"]);
            let through_c = c_string(|i, o, e| unsafe { tao_group_document_decision_json(i, o, e) }, case);
            assert_eq!(through_c, decision.as_str(), "C ABI: {}", case["name"]);
        }
    }

    #[test]
    fn hand_overs_hold_only_from_the_previous_admin() {
        let vectors = vectors();
        for case in vectors["hand_overs"].as_array().unwrap() {
            let chain = &case["key_chain"];
            let verified = verify_group_hand_over(
                of(&case["document"]),
                of(&case["previous"]),
                case["signing_public_key"].as_str().unwrap().to_string(),
                if chain.is_null() { String::new() } else { chain.to_string() },
            );
            assert_eq!(verified, case["valid"].as_bool().unwrap(), "{}", case["name"]);
            let through_c = c_flag(|i, r, e| unsafe { tao_group_hand_over_verify_json(i, r, e) }, case);
            assert_eq!(through_c, verified, "C ABI: {}", case["name"]);
        }
        let sign = &vectors["sign"];
        let export: RawKeyExport = of(&json!({
            "version": "v1",
            "signing_private_key": sign["signing_private_key"],
            "encryption_private_key": sign["encryption_private_key"],
        }));
        let identity = Identity::import_raw(&export).unwrap();
        let previous: GroupDocument = of(&sign["hand_over"]["previous"]);
        let new_admin = sign["hand_over"]["new_admin_account_id"].as_str().unwrap();
        let issued_at = sign["hand_over"]["issued_at"].as_i64().unwrap();
        let handed = identity.sign_group_hand_over(&previous, new_admin, issued_at, None).unwrap();
        assert_eq!(serde_json::to_value(&handed).unwrap(), sign["signed_hand_over"]);
        assert!(is_group_hand_over(handed, previous.clone()));
        assert!(matches!(
            Identity::generate().unwrap().sign_group_hand_over(&previous, new_admin, issued_at, None),
            Err(GroupError::NotThePreviousAdmin)
        ));
        assert!(matches!(
            identity.sign_group_hand_over(&previous, &previous.admin_account_id, issued_at, None),
            Err(GroupError::BrokenHandOver)
        ));
        assert!(matches!(
            identity.sign_group_hand_over(&previous, new_admin, issued_at, Some(vec!["somebody".to_string()])),
            Err(GroupError::BrokenHandOver)
        ));
        let prepared = next_group_hand_over(&previous, new_admin, issued_at, None);
        let signed = identity.sign_prepared_hand_over(&GroupDocument { bot_account_id: None, ..prepared.clone() }, &previous).unwrap();
        assert!(hand_over_verifies(&signed, &previous, &identity.signing_public_key().unwrap(), &[]));
        assert!(matches!(
            identity.sign_prepared_hand_over(&GroupDocument { title: "Other".to_string(), ..prepared }, &previous),
            Err(GroupError::BrokenHandOver)
        ));
        // docs/protocol.md "Retired keys": the admin signs its group again, the same content one
        // revision up, which its members apply as the next revision.
        let again = identity.sign_group_again(&previous, issued_at, None).unwrap();
        assert_eq!(again.revision, previous.revision + 1);
        assert_eq!(again.previous, document_hash(&previous));
        assert_eq!(
            (&again.admin_account_id, &again.title, again.archived, &again.members, again.bot()),
            (&previous.admin_account_id, &previous.title, previous.archived, &previous.members, previous.bot())
        );
        assert_eq!(
            group_document_decision(
                again.clone(),
                identity.signing_public_key().unwrap(),
                String::new(),
                Some(previous.clone()),
                Some(previous.admin_account_id.clone()),
                None,
                String::new(),
            ),
            GroupDocumentDecision::Apply
        );
        let export: RawKeyExport = serde_json::from_str(&identity.export_raw_json().unwrap()).unwrap();
        let handle = crate::ffi::TaoIdentityHandle { identity: Identity::import_raw(&export).unwrap() };
        let input = CString::new(json!({"previous": previous, "issued_at": issued_at}).to_string()).unwrap();
        let (mut output, mut error) = (ptr::null_mut(), ptr::null_mut());
        assert_eq!(unsafe { tao_identity_sign_group_again_json(&handle, input.as_ptr(), &mut output, &mut error) }, 0);
        let through_c: GroupDocument =
            serde_json::from_str(unsafe { std::ffi::CStr::from_ptr(output) }.to_str().unwrap()).unwrap();
        unsafe { tao_core_string_free(output) };
        assert_eq!((through_c.revision, &through_c.members), (again.revision, &again.members));
        assert!(document_verifies_current(&through_c, &identity.signing_public_key().unwrap(), &[]));
        let fewer = previous.members[1..].to_vec();
        assert_eq!(identity.sign_group_again(&previous, issued_at, Some(fewer.clone())).unwrap().members, fewer);
        assert!(matches!(
            identity.sign_group_again(&previous, issued_at, Some(vec!["somebody".to_string()])),
            Err(GroupError::BrokenRule)
        ));
        assert!(matches!(
            Identity::generate().unwrap().sign_group_again(&previous, issued_at, None),
            Err(GroupError::NotTheAdmin)
        ));
    }

    #[test]
    fn we_members_at_the_time_of_the_copy() {
        for chain in vectors()["we_member_at"].as_array().unwrap() {
            let revisions: Vec<GroupRevisionRecord> = of(&chain["revisions"]);
            for case in chain["cases"].as_array().unwrap() {
                let member = we_member_at(
                    case["account_id"].as_str().unwrap().to_string(),
                    case["server_sequence"].as_i64().unwrap(),
                    revisions.clone(),
                );
                assert_eq!(member, case["member"].as_bool().unwrap(), "{}: {}", chain["name"], case["name"]);
                let input = json!({
                    "account_id": case["account_id"], "server_sequence": case["server_sequence"],
                    "revisions": chain["revisions"],
                });
                let through_c = c_flag(|i, r, e| unsafe { tao_we_member_at_json(i, r, e) }, &input);
                assert_eq!(through_c, member, "C ABI: {}: {}", chain["name"], case["name"]);
            }
        }
    }

    #[test]
    fn effective_membership_and_recipients() {
        let vectors = vectors();
        for case in vectors["effective"].as_array().unwrap() {
            let membership = effective_group_membership(of(&case["document"]), of(&case["leaves"]), strings(&case["deleted"]));
            assert_eq!(membership.members, strings(&case["members"]), "{}", case["name"]);
            assert_eq!(membership.bot_account_id, optional(&case["bot_account_id"]), "{}", case["name"]);
            let through_c = c_string(|i, o, e| unsafe { tao_group_effective_membership_json(i, o, e) }, case);
            assert_eq!(serde_json::from_str::<GroupMembership>(&through_c).unwrap(), membership);
        }
        for case in vectors["recipients"].as_array().unwrap() {
            let recipients = group_recipients(
                of(&case["membership"]),
                case["own_account_id"].as_str().unwrap().to_string(),
                case["seal_for_bot"].as_bool().unwrap(),
            );
            assert_eq!(recipients, strings(&case["recipients"]), "{}", case["name"]);
            let through_c = c_string(|i, o, e| unsafe { tao_group_recipients_json(i, o, e) }, case);
            assert_eq!(serde_json::from_str::<Vec<String>>(&through_c).unwrap(), recipients);
        }
    }

    #[test]
    fn routes() {
        for case in vectors()["routes"].as_array().unwrap() {
            let route = chat_route(optional(&case["envelope_chat_id"]), optional(&case["payload_chat"]));
            let expected = match (case["route"].as_str().unwrap(), optional(&case["group_id"])) {
                ("direct", None) => ChatRoute::Direct,
                ("we", None) => ChatRoute::We,
                ("group", Some(group_id)) => ChatRoute::Group { group_id },
                ("drop", None) => ChatRoute::Drop,
                other => panic!("unknown route {other:?}"),
            };
            assert_eq!(route, expected, "{case}");
            let through_c = c_string(|i, o, e| unsafe { tao_chat_route_json(i, o, e) }, case);
            let through_c: Value = serde_json::from_str(&through_c).unwrap();
            assert_eq!(through_c["route"], case["route"]);
            assert_eq!(through_c.get("group_id").cloned().unwrap_or(Value::Null), case["group_id"]);
        }
    }

    #[test]
    fn members_at_the_time_of_the_copy() {
        for chain in vectors()["member_at"].as_array().unwrap() {
            let revisions: Vec<GroupRevisionRecord> = of(&chain["revisions"]);
            let leaves: Vec<GroupLeaveRecord> = of(&chain["leaves"]);
            for case in chain["cases"].as_array().unwrap() {
                let member = group_member_at(
                    case["account_id"].as_str().unwrap().to_string(),
                    case["server_sequence"].as_i64().unwrap(),
                    revisions.clone(),
                    leaves.clone(),
                );
                assert_eq!(member, case["member"].as_bool().unwrap(), "{}: {}", chain["name"], case["name"]);
                let input = json!({
                    "account_id": case["account_id"], "server_sequence": case["server_sequence"],
                    "revisions": chain["revisions"], "leaves": chain["leaves"],
                });
                let through_c = c_flag(|i, r, e| unsafe { tao_group_member_at_json(i, r, e) }, &input);
                assert_eq!(through_c, member, "C ABI: {}: {}", chain["name"], case["name"]);
            }
        }
    }

    #[test]
    fn verdicts_by_the_named_chat_revision() {
        let chains = vectors()["chat_revision"].as_array().cloned().expect("chat_revision vectors");
        assert!(!chains.is_empty());
        for chain in chains {
            let revisions: Vec<GroupRevisionRecord> = of(&chain["revisions"]);
            let leaves: Vec<GroupLeaveRecord> = of(&chain["leaves"]);
            for case in chain["cases"].as_array().unwrap() {
                let verdict = chat_revision_verdict(
                    case["author_account_id"].as_str().unwrap().to_string(),
                    of(&case["chat_revision"]),
                    revisions.clone(),
                    leaves.clone(),
                    case["sent_at"].as_i64().unwrap(),
                    case["required_from"].as_i64().unwrap(),
                );
                assert_eq!(verdict.as_str(), case["verdict"].as_str().unwrap(), "{}: {}", chain["name"], case["name"]);
                let input = json!({
                    "author_account_id": case["author_account_id"], "chat_revision": case["chat_revision"],
                    "revisions": chain["revisions"], "leaves": chain["leaves"], "sent_at": case["sent_at"],
                    "required_from": case["required_from"],
                });
                let through_c = c_string(|i, o, e| unsafe { tao_chat_revision_verdict_json(i, o, e) }, &input);
                assert_eq!(through_c, format!("\"{}\"", verdict.as_str()), "C ABI: {}: {}", chain["name"], case["name"]);
            }
        }
    }

    #[test]
    fn what_the_bot_gets() {
        let vectors = vectors();
        for case in vectors["seals_for_bot"].as_array().unwrap() {
            let seals = group_seals_for_bot(
                case["kind"].as_str().unwrap().to_string(),
                strings(&case["addressed_to"]),
                optional(&case["bot_account_id"]),
                of(&case["target"]),
            );
            assert_eq!(seals, case["seals"].as_bool().unwrap(), "{}", case["name"]);
            let through_c = c_flag(|i, r, e| unsafe { tao_group_seals_for_bot_json(i, r, e) }, case);
            assert_eq!(through_c, seals, "C ABI: {}", case["name"]);
        }
        for case in vectors["addressed_to"].as_array().unwrap() {
            let addressed = group_addressed_to(
                case["sender_account_id"].as_str().unwrap().to_string(),
                strings(&case["mentioned"]),
                optional(&case["bot_account_id"]),
                of(&case["thread_root"]),
            );
            assert_eq!(addressed, strings(&case["addressed_to"]), "{}", case["name"]);
            let through_c = c_string(|i, o, e| unsafe { tao_group_addressed_to_json(i, o, e) }, case);
            assert_eq!(serde_json::from_str::<Vec<String>>(&through_c).unwrap(), addressed);
        }
        for case in vectors["bot_history"].as_array().unwrap() {
            let history = group_bot_history(of(&case["timeline"]), optional(&case["bot_account_id"]));
            assert_eq!(serde_json::to_value(&history).unwrap(), case["history"], "{}", case["name"]);
            let through_c = c_string(|i, o, e| unsafe { tao_group_bot_history_json(i, o, e) }, case);
            assert_eq!(serde_json::from_str::<Value>(&through_c).unwrap(), case["history"], "C ABI: {}", case["name"]);
        }
    }

    #[test]
    fn titles_and_group_ids() {
        let vectors = vectors();
        let title_valid_through_c = |title: &str| -> Option<bool> {
            // The C ABI takes the bare title; one with a NUL never reaches it as one string.
            let raw = CString::new(title).ok()?;
            let (mut result, mut error) = (-1, ptr::null_mut());
            assert_eq!(unsafe { tao_group_title_valid(raw.as_ptr(), &mut result, &mut error) }, 0);
            Some(result == 1)
        };
        for title in vectors["titles"]["valid"].as_array().unwrap() {
            let title = title.as_str().unwrap();
            assert!(is_valid_group_title(title.to_string()), "{title:?}");
            assert_eq!(title_valid_through_c(title), Some(true), "{title:?}");
        }
        for title in vectors["titles"]["invalid"].as_array().unwrap() {
            let title = title.as_str().unwrap();
            assert!(!is_valid_group_title(title.to_string()), "{title:?}");
            assert_ne!(title_valid_through_c(title), Some(true), "{title:?}");
        }
        for value in vectors["group_ids"]["valid"].as_array().unwrap() {
            assert!(is_group_id(value.as_str().unwrap().to_string()), "{value}");
        }
        for value in vectors["group_ids"]["invalid"].as_array().unwrap() {
            assert!(!is_group_id(value.as_str().unwrap().to_string()), "{value}");
        }
        let fresh: BTreeSet<String> = (0..64).map(|_| new_group_id().unwrap()).collect();
        assert_eq!(fresh.len(), 64);
        assert!(fresh.iter().all(|id| group_id_ok(id)));
        let (mut output, mut error) = (ptr::null_mut(), ptr::null_mut());
        assert_eq!(unsafe { tao_group_new_id(&mut output, &mut error) }, 0);
        assert!(group_id_ok(unsafe { std::ffi::CStr::from_ptr(output) }.to_str().unwrap()));
        unsafe { tao_core_string_free(output) };
    }
}
