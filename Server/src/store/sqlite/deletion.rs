//! Deleting messages for both sides (docs/protocol.md "Deleting Messages").
//!
//! Beside its ciphertext an envelope may carry unsigned deletion keys: the `client_message_id` of
//! the message it is a copy of (and a reply's `thread_root_id`), or the `target_client_message_id`
//! of the message a reaction, edit or stream chunk is for. A deletion finds every stored copy
//! through them (and through the transport ids of older messages that have none), takes a root's
//! whole thread with it, and removes the copies, their pending deliveries and the files the
//! messages referenced. Devices learn of it from the tombstone the deleting side sends as an
//! ordinary encrypted message; the broker never reads one, and writes one only for a
//! server-trusted bot.

use std::collections::{BTreeMap, HashSet};
use std::path::PathBuf;

use rusqlite::{Connection, OptionalExtension, Params};
use serde::Serialize;
use serde_json::Value;

use super::{
    Broker, BrokerError, MESSAGE_ID_MAX_LENGTH, ensure_active_device, files,
    has_accepted_subscription, storage_error, we,
};
use crate::crypto::encode_b64;
use crate::protocol::{
    BotSendRequest, DELETE_IDS_MAX, MessageDeleteRequest, MessageDeleteResponse, MessageEnvelope,
    PROTOCOL_VERSION, PushBehavior, SendMessageResponse, SignedRequest, WE_CHAT_ID, is_group_id,
};

const DELETION_KEY_MAX_LENGTH: usize = 128;

/// A direct chat's copies of a message and everything that reacts to it or changes it: neither in
/// We nor outside the two participants (?2, ?3); both self-sync copies included. The chat of two
/// never reaches into either one's Saved Messages. The unary `+` keeps SQLite on the two deletion
/// key indexes rather than a walk through the pair's history.
///
/// A copy the signer neither sent nor received is the peer's own self-sync copy (peer to peer), and
/// is taken only when the peer sent the signer an envelope under the same key: the key names a
/// message of this chat, not one of the peer's chats with somebody else whose id the signer
/// learned (docs/review-2026-12/security-audit.md S-44).
const DIRECT_BY_KEY: &str = "SELECT message_id, server_sequence FROM encrypted_messages AS copy
    WHERE (copy.client_message_id = ?1 OR copy.target_client_message_id = ?1)
      AND copy.chat_id IS NULL
      AND +copy.sender_account_id IN (?2, ?3) AND +copy.recipient_account_id IN (?2, ?3)
      AND (?2 = ?3 OR copy.is_saved = 0)
      AND (?2 IN (copy.sender_account_id, copy.recipient_account_id) OR EXISTS (
        SELECT 1 FROM encrypted_messages AS sent
        WHERE sent.sender_account_id = ?3 AND sent.recipient_account_id = ?2
          AND sent.chat_id IS NULL
          AND ((copy.client_message_id = ?1 AND sent.client_message_id = ?1)
            OR (copy.target_client_message_id = ?1 AND sent.target_client_message_id = ?1))))";
/// A direct chat's envelope by transport id, only one the signer (?2) sent or received.
const DIRECT_BY_MESSAGE_ID: &str = "SELECT message_id, server_sequence FROM encrypted_messages
    WHERE message_id = ?1 AND chat_id IS NULL
      AND sender_account_id IN (?2, ?3) AND recipient_account_id IN (?2, ?3)
      AND (?2 = ?3 OR is_saved = 0)
      AND ?2 IN (sender_account_id, recipient_account_id)";
/// The replies of a direct chat's thread, with their own ids to find what reacts to them. The
/// peer's self-sync copy of a reply is taken, as in `DIRECT_BY_KEY`, only when the peer sent the
/// signer a reply in the same thread.
const DIRECT_THREAD: &str = "SELECT message_id, server_sequence, client_message_id
    FROM encrypted_messages AS copy
    WHERE copy.thread_root_id = ?1 AND copy.chat_id IS NULL
      AND +copy.sender_account_id IN (?2, ?3) AND +copy.recipient_account_id IN (?2, ?3)
      AND (?2 = ?3 OR copy.is_saved = 0)
      AND (?2 IN (copy.sender_account_id, copy.recipient_account_id) OR EXISTS (
        SELECT 1 FROM encrypted_messages AS sent
        WHERE sent.thread_root_id = ?1 AND sent.chat_id IS NULL
          AND sent.sender_account_id = ?3 AND sent.recipient_account_id = ?2))";
/// A file one of the two sent the other, or in Saved Messages one the signer keeps for itself.
const DIRECT_FILE: &str = "SELECT file_id, owner_account_id, recipient_account_id, chat_id
    FROM encrypted_files
    WHERE file_id = ?1 AND chat_id IS NULL
      AND owner_account_id IN (?2, ?3) AND recipient_account_id IN (?2, ?3)
      AND (?2 = ?3 OR owner_account_id <> recipient_account_id)";
/// Whether a We message has a copy from anyone but the signer (?2).
const WE_COPY_FROM_OTHERS: &str = "SELECT EXISTS (SELECT 1 FROM encrypted_messages
    WHERE client_message_id = ?1 AND chat_id = ?3 AND sender_account_id <> ?2)";
/// A We message's copies and everyone's reactions to it.
const WE_BY_KEY: &str = "SELECT message_id, server_sequence FROM encrypted_messages
    WHERE (client_message_id = ?1 OR target_client_message_id = ?1) AND chat_id = ?2";
/// What reacts to or changes a We reply: found by its target only. The reply's own copies are
/// taken by transport id through `WE_THREAD`, never by its `client_message_id`, which the reply's
/// author chose and could have set to someone else's message.
const WE_DEPENDANTS: &str = "SELECT message_id, server_sequence FROM encrypted_messages
    WHERE target_client_message_id = ?1 AND chat_id = ?2";
/// The replies of a We thread, whoever wrote them: every copy of each, by transport id.
const WE_THREAD: &str = "SELECT message_id, server_sequence, client_message_id
    FROM encrypted_messages
    WHERE thread_root_id = ?1 AND chat_id = ?2";
const WE_BY_MESSAGE_ID: &str = "SELECT message_id, server_sequence FROM encrypted_messages
    WHERE message_id = ?1 AND chat_id = ?3 AND sender_account_id = ?2";
const WE_FILE: &str = "SELECT file_id, owner_account_id, recipient_account_id, chat_id
    FROM encrypted_files
    WHERE file_id = ?1 AND chat_id = ?3 AND owner_account_id = ?2";

/// The chat a deletion names.
enum Chat {
    /// The signer's direct chat with this account; the signer's own id is Saved Messages.
    Direct(String),
    /// We, or a group (docs/protocol.md "Groups"): the chat's id. The signer deletes only its
    /// own messages there.
    Shared(String),
}

/// A file row a deletion takes: id, owner, recipient and chat.
type FileRow = (String, String, String, Option<String>);
/// The tombstones a bot's deletion sent, to deliver.
type Tombstones = Vec<(SendMessageResponse, MessageEnvelope)>;

/// The deletion keys of one envelope.
#[derive(Debug, Default, PartialEq, Eq)]
pub(super) struct DeletionKeys {
    pub client_message_id: Option<String>,
    pub target_client_message_id: Option<String>,
    pub thread_root_id: Option<String>,
    /// Not a deletion key, but read from the same plaintext: the `blob.file_id` of each attachment
    /// (docs/protocol.md "Messages", `file_ids`).
    pub file_ids: Option<Vec<String>>,
    /// Not a deletion key either: `"location"` for a live location's update, which replaces the
    /// earlier ones (docs/protocol.md "Messages", `supersede`).
    pub supersede: Option<String>,
}

/// The `tao-silence-delete` payload the broker seals for a server-trusted bot.
#[derive(Serialize)]
struct Tombstone<'a> {
    version: &'a str,
    kind: &'a str,
    target_client_message_ids: &'a [&'a str],
    deleted_at: i64,
}

impl Broker {
    /// Deletes messages and files of one of the signer's chats for both sides: in a direct chat or
    /// Saved Messages any of them, in We only the signer's own. What is gone already deletes
    /// nothing.
    pub fn delete_messages(
        &self,
        signed: &SignedRequest,
        request: MessageDeleteRequest,
    ) -> Result<MessageDeleteResponse, BrokerError> {
        let chat = chat_of(&request)?;
        let (response, blobs) = {
            let mut connection = self.connection();
            let transaction = connection.transaction().map_err(storage_error)?;
            ensure_active_device(&transaction, &signed.account_id, &signed.device_id)?;
            let deleted = self.delete_on(&transaction, &signed.account_id, &chat, &request)?;
            transaction.commit().map_err(storage_error)?;
            deleted
        };
        files::remove_blobs(&blobs);
        Ok(response)
    }

    /// A server-trusted bot deletes in its direct chat with a subscriber: the broker sends the
    /// bot's tombstones to the peer (one per 500 targets) and deletes the copies, all at once. The
    /// tombstones come back with the answer, to be delivered.
    pub fn bot_delete_messages(
        &self,
        bot_account_id: &str,
        request: MessageDeleteRequest,
    ) -> Result<(MessageDeleteResponse, Tombstones), BrokerError> {
        let Chat::Direct(peer) = chat_of(&request)? else {
            return Err(BrokerError::InvalidInput(
                "a bot deletes only in its direct chats".to_string(),
            ));
        };
        let targets = unique(
            request
                .client_message_ids
                .iter()
                .chain(&request.message_ids),
        );
        let deleted_at = crate::clock::unix_millis();
        let (response, tombstones, blobs) = {
            let mut connection = self.connection();
            let transaction = connection.transaction().map_err(storage_error)?;
            // A bot has no chat with itself, though the subscription check says yes to one.
            if peer == bot_account_id
                || !has_accepted_subscription(&transaction, bot_account_id, &peer)?
            {
                return Err(BrokerError::SubscriptionRequired);
            }
            let mut tombstones = Vec::new();
            for chunk in targets.chunks(DELETE_IDS_MAX) {
                let tombstone = serde_json::to_vec(&Tombstone {
                    version: PROTOCOL_VERSION,
                    kind: "tao-silence-delete",
                    target_client_message_ids: chunk,
                    deleted_at,
                })
                .map_err(|error| BrokerError::Storage(error.to_string()))?;
                tombstones.push(self.bot_send_on(
                    &transaction,
                    bot_account_id,
                    BotSendRequest {
                        recipient_account_id: peer.clone(),
                        plaintext_b64: encode_b64(&tombstone),
                        push_behavior: Some(PushBehavior::Suppress),
                        push_preview: None,
                        push_image_url: None,
                    },
                )?);
            }
            let (response, blobs) =
                self.delete_on(&transaction, bot_account_id, &Chat::Direct(peer), &request)?;
            transaction.commit().map_err(storage_error)?;
            (response, tombstones, blobs)
        };
        files::remove_blobs(&blobs);
        Ok((response, tombstones))
    }

    /// Deletes within the caller's transaction and returns the answer and the blobs of the deleted
    /// files, to remove once it commits.
    fn delete_on(
        &self,
        connection: &Connection,
        signer: &str,
        chat: &Chat,
        request: &MessageDeleteRequest,
    ) -> Result<(MessageDeleteResponse, Vec<PathBuf>), BrokerError> {
        let mut messages = BTreeMap::new();
        let mut file_rows = Vec::new();
        let mut refused_client_message_ids = Vec::new();
        // A root takes its thread: the replies, whoever wrote them, and what reacts to them.
        let mut replies = Vec::new();
        match chat {
            Chat::Direct(peer) => {
                for id in unique(&request.client_message_ids) {
                    collect_messages(connection, DIRECT_BY_KEY, (id, signer, peer), &mut messages)?;
                }
                for id in unique(&request.message_ids) {
                    collect_messages(
                        connection,
                        DIRECT_BY_MESSAGE_ID,
                        (id, signer, peer),
                        &mut messages,
                    )?;
                }
                // A reply names its root by the root's client_message_id, else its transport id.
                let roots = request
                    .client_message_ids
                    .iter()
                    .chain(&request.message_ids);
                for root in unique(roots) {
                    replies.extend(collect_thread(
                        connection,
                        DIRECT_THREAD,
                        (root, signer, peer),
                        &mut messages,
                    )?);
                }
                for reply in unique(&replies) {
                    collect_messages(
                        connection,
                        DIRECT_BY_KEY,
                        (reply, signer, peer),
                        &mut messages,
                    )?;
                }
                for id in unique(&request.file_ids) {
                    file_rows.extend(file_row(connection, DIRECT_FILE, (id, signer, peer))?);
                }
            }
            Chat::Shared(chat) => {
                let chat = chat.as_str();
                if chat == WE_CHAT_ID {
                    if !we::is_member_on(connection, signer)? {
                        return Err(BrokerError::WeMembershipRequired);
                    }
                } else {
                    self.ensure_writer_on(connection, chat, signer, super::groups::Writing::Member)?;
                }
                for id in unique(&request.client_message_ids) {
                    let from_others: bool = connection
                        .query_row(WE_COPY_FROM_OTHERS, (id, signer, chat), |row| row.get(0))
                        .map_err(storage_error)?;
                    if from_others {
                        refused_client_message_ids.push(id.to_string());
                        continue;
                    }
                    collect_messages(connection, WE_BY_KEY, (id, chat), &mut messages)?;
                    replies.extend(collect_thread(
                        connection,
                        WE_THREAD,
                        (id, chat),
                        &mut messages,
                    )?);
                }
                for reply in unique(&replies) {
                    collect_messages(connection, WE_DEPENDANTS, (reply, chat), &mut messages)?;
                }
                for id in unique(&request.message_ids) {
                    collect_messages(
                        connection,
                        WE_BY_MESSAGE_ID,
                        (id, signer, chat),
                        &mut messages,
                    )?;
                }
                for id in unique(&request.file_ids) {
                    file_rows.extend(file_row(connection, WE_FILE, (id, signer, chat))?);
                }
            }
        }
        // Their pending deliveries go with them (device_deliveries cascades), file readers too.
        for message_id in messages.keys() {
            connection
                .execute(
                    "DELETE FROM encrypted_messages WHERE message_id = ?1",
                    [message_id],
                )
                .map_err(storage_error)?;
        }
        for (file_id, ..) in &file_rows {
            connection
                .execute("DELETE FROM encrypted_files WHERE file_id = ?1", [file_id])
                .map_err(storage_error)?;
        }
        let mut deleted: Vec<(i64, String)> = messages
            .into_iter()
            .map(|(message_id, server_sequence)| (server_sequence, message_id))
            .collect();
        deleted.sort();
        let blobs = file_rows
            .iter()
            .map(|(file_id, owner, recipient, chat_id)| {
                self.file_path(owner, recipient, chat_id.as_deref(), file_id)
            })
            .collect();
        let mut deleted_file_ids: Vec<String> =
            file_rows.into_iter().map(|(file_id, ..)| file_id).collect();
        deleted_file_ids.sort();
        Ok((
            MessageDeleteResponse {
                deleted_message_ids: deleted
                    .into_iter()
                    .map(|(_, message_id)| message_id)
                    .collect(),
                deleted_file_ids,
                refused_client_message_ids,
            },
            blobs,
        ))
    }
}

/// The chat the request names, once the request is well formed.
fn chat_of(request: &MessageDeleteRequest) -> Result<Chat, BrokerError> {
    let chat = match (
        request.peer_account_id.as_deref(),
        request.chat_id.as_deref(),
    ) {
        (Some(peer), None) => {
            if peer.trim().is_empty() || peer.len() > MESSAGE_ID_MAX_LENGTH {
                return Err(BrokerError::InvalidInput(format!(
                    "peer_account_id must be 1-{MESSAGE_ID_MAX_LENGTH} characters"
                )));
            }
            Chat::Direct(peer.to_string())
        }
        (None, Some(chat)) if chat == WE_CHAT_ID || is_group_id(chat) => Chat::Shared(chat.to_string()),
        (None, Some(_)) => {
            return Err(BrokerError::InvalidInput(format!(
                "chat_id must be \"{WE_CHAT_ID}\" or a group's id"
            )));
        }
        _ => {
            return Err(BrokerError::InvalidInput(format!(
                "name the chat with either peer_account_id or chat_id \"{WE_CHAT_ID}\""
            )));
        }
    };
    let lists = [
        ("client_message_ids", &request.client_message_ids),
        ("message_ids", &request.message_ids),
        ("file_ids", &request.file_ids),
    ];
    for (name, ids) in lists {
        if ids.len() > DELETE_IDS_MAX {
            return Err(BrokerError::InvalidInput(format!(
                "{name} takes at most {DELETE_IDS_MAX} ids"
            )));
        }
    }
    if lists.iter().all(|(_, ids)| ids.is_empty()) {
        return Err(BrokerError::InvalidInput(
            "name at least one message or file to delete".to_string(),
        ));
    }
    for id in &request.client_message_ids {
        validate_deletion_key("client_message_ids", id)?;
    }
    if request
        .message_ids
        .iter()
        .any(|id| id.trim().is_empty() || id.len() > MESSAGE_ID_MAX_LENGTH)
    {
        return Err(BrokerError::InvalidInput(format!(
            "message_ids must be 1-{MESSAGE_ID_MAX_LENGTH} characters"
        )));
    }
    if !request.file_ids.iter().all(|id| files::is_file_id(id)) {
        return Err(BrokerError::InvalidInput(
            "file_ids must be 32 lowercase hex digits".to_string(),
        ));
    }
    Ok(chat)
}

/// A deletion key is 1 to 128 characters of `[A-Za-z0-9._:-]`.
pub(super) fn validate_deletion_key(name: &str, value: &str) -> Result<(), BrokerError> {
    if is_deletion_key(value) {
        Ok(())
    } else {
        Err(BrokerError::InvalidInput(format!(
            "{name} must be 1 to {DELETION_KEY_MAX_LENGTH} characters of [A-Za-z0-9._:-]"
        )))
    }
}

fn is_deletion_key(value: &str) -> bool {
    (1..=DELETION_KEY_MAX_LENGTH).contains(&value.len())
        && value
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'.' | b'_' | b':' | b'-'))
}

/// The deletion keys of a server-trusted bot's envelope, read from the plaintext the broker seals
/// for it: a message's `client_message_id` and a reply's `thread_root_id`, or the
/// `target_client_message_id` of a reaction, edit, stream chunk or live location update (whose
/// `update` also supersedes the earlier ones). Any other payload sets none, nor does an id that is
/// not a valid key.
pub(super) fn deletion_keys_from_plaintext(plaintext: &[u8]) -> DeletionKeys {
    let Ok(payload) = serde_json::from_slice::<Value>(plaintext) else {
        return DeletionKeys::default();
    };
    let key = |name: &str| {
        payload
            .get(name)
            .and_then(Value::as_str)
            .filter(|value| is_deletion_key(value))
            .map(str::to_string)
    };
    match payload.get("kind").and_then(Value::as_str) {
        Some("tao-silence-message") => DeletionKeys {
            client_message_id: key("client_message_id"),
            thread_root_id: key("thread_root_id"),
            file_ids: attachment_file_ids(&payload),
            ..DeletionKeys::default()
        },
        Some("tao-silence-reaction" | "tao-silence-edit" | "tao-silence-stream") => DeletionKeys {
            target_client_message_id: key("target_client_message_id"),
            ..DeletionKeys::default()
        },
        Some("tao-silence-location") => {
            let target_client_message_id = key("target_client_message_id");
            let update = payload.get("state").and_then(Value::as_str) == Some("update");
            DeletionKeys {
                supersede: (update && target_client_message_id.is_some())
                    .then(|| crate::protocol::SUPERSEDE_LOCATION.to_string()),
                target_client_message_id,
                ..DeletionKeys::default()
            }
        }
        _ => DeletionKeys::default(),
    }
}

/// The `blob.file_id` of each attachment of a `tao-silence-message` payload that names a valid file
/// id — every part's, in order, for a file in `blob.parts` (docs/protocol.md "Big files in parts")
/// — once each and at most `FILE_IDS_MAX`; `None` without any.
fn attachment_file_ids(payload: &Value) -> Option<Vec<String>> {
    let mut ids: Vec<String> = Vec::new();
    for attachment in payload.get("attachments").and_then(Value::as_array)? {
        let Some(blob) = attachment.get("blob") else {
            continue;
        };
        let parts = blob
            .get("parts")
            .and_then(Value::as_array)
            .filter(|parts| !parts.is_empty());
        let sources: Vec<&Value> = match parts {
            Some(parts) => parts.iter().collect(),
            None => vec![blob],
        };
        for source in sources {
            let Some(file_id) = source.get("file_id").and_then(Value::as_str) else {
                continue;
            };
            if super::files::is_file_id(file_id) && !ids.iter().any(|id| id == file_id) {
                ids.push(file_id.to_string());
            }
        }
    }
    ids.truncate(super::files::FILE_IDS_MAX);
    (!ids.is_empty()).then_some(ids)
}

/// The ids once each, in the order given.
fn unique<'a>(ids: impl IntoIterator<Item = &'a String>) -> Vec<&'a str> {
    let mut seen = HashSet::new();
    ids.into_iter()
        .map(String::as_str)
        .filter(|id| seen.insert(*id))
        .collect()
}

fn collect_messages(
    connection: &Connection,
    sql: &str,
    params: impl Params,
    messages: &mut BTreeMap<String, i64>,
) -> Result<(), BrokerError> {
    let mut statement = connection.prepare_cached(sql).map_err(storage_error)?;
    let rows = statement
        .query_map(params, |row| {
            Ok((row.get::<_, String>(0)?, row.get::<_, i64>(1)?))
        })
        .map_err(storage_error)?;
    for row in rows {
        let (message_id, server_sequence) = row.map_err(storage_error)?;
        messages.insert(message_id, server_sequence);
    }
    Ok(())
}

/// Collects a thread's replies and returns their client ids.
fn collect_thread(
    connection: &Connection,
    sql: &str,
    params: impl Params,
    messages: &mut BTreeMap<String, i64>,
) -> Result<Vec<String>, BrokerError> {
    let mut statement = connection.prepare_cached(sql).map_err(storage_error)?;
    let rows = statement
        .query_map(params, |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, i64>(1)?,
                row.get::<_, Option<String>>(2)?,
            ))
        })
        .map_err(storage_error)?;
    let mut reply_ids = Vec::new();
    for row in rows {
        let (message_id, server_sequence, client_message_id) = row.map_err(storage_error)?;
        messages.insert(message_id, server_sequence);
        reply_ids.extend(client_message_id);
    }
    Ok(reply_ids)
}

fn file_row(
    connection: &Connection,
    sql: &str,
    params: impl Params,
) -> Result<Option<FileRow>, BrokerError> {
    connection
        .query_row(sql, params, |row| {
            Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?))
        })
        .optional()
        .map_err(storage_error)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_bot_live_location_update_supersedes_and_its_stop_does_not() {
        let keys = |payload: Value| deletion_keys_from_plaintext(payload.to_string().as_bytes());
        let update = keys(serde_json::json!({
            "version": "v1", "kind": "tao-silence-location", "target_client_message_id": "live-1",
            "seq": 3, "state": "update", "location": {"latitude": 1.0, "longitude": 2.0}
        }));
        assert_eq!(update.target_client_message_id.as_deref(), Some("live-1"));
        assert_eq!(update.supersede.as_deref(), Some("location"));
        let stop = keys(serde_json::json!({
            "version": "v1", "kind": "tao-silence-location", "target_client_message_id": "live-1",
            "seq": 4, "state": "stopped"
        }));
        assert_eq!(stop.target_client_message_id.as_deref(), Some("live-1"));
        assert_eq!(stop.supersede, None);
        // No valid target, no hint: the broker would refuse it.
        let untargeted = keys(serde_json::json!({
            "version": "v1", "kind": "tao-silence-location", "target_client_message_id": "a b",
            "state": "update"
        }));
        assert_eq!(untargeted, DeletionKeys::default());
    }

    #[test]
    fn a_bot_file_in_parts_hints_every_part_in_order() {
        let keys = |payload: Value| deletion_keys_from_plaintext(payload.to_string().as_bytes());
        let id = |c: char| c.to_string().repeat(32);
        let digest = "e".repeat(64);
        let message = keys(serde_json::json!({
            "version": "v1", "kind": "tao-silence-message", "client_message_id": "m-1",
            "attachments": [
                {"kind": "file", "filename": "big.bin", "mime_type": "application/octet-stream", "data": "",
                 "blob": {"file_id": id('a'), "sha256": digest, "key_b64": "k", "size_bytes": 67_108_837,
                          "parts": [{"file_id": id('a'), "sha256": digest, "size_bytes": 67_108_864},
                                    {"file_id": id('b'), "sha256": digest, "size_bytes": 29}]}},
                {"kind": "image", "filename": "a.png", "mime_type": "image/png", "data": "",
                 "blob": {"file_id": id('c'), "sha256": digest, "key_b64": "k", "size_bytes": 3}}
            ]
        }));
        assert_eq!(message.file_ids, Some(vec![id('a'), id('b'), id('c')]));
    }
}
