//! Muted chats (docs/protocol.md "Muted chats", schema 48): the chats whose messages the broker does
//! not announce to an account's devices, for an hour, until morning or for good.
//!
//! One row per account and chat — a direct chat by the other account's id, We, or a group — so every
//! device of the account keeps the same silence. The person sets it with a signed request, the server
//! admin with the Server Admin commands `chat.mute` / `chat.unmute`; the last word holds. A row past
//! its `until_ms` is no mute: reads leave it out and the account's next change deletes it. Muting stops
//! the announcement of messages only: delivery, unread counts, calls, system messages and wipes do not
//! ask here.

use rusqlite::{Connection, OptionalExtension, Row, params};
use serde_json::{Value, json};

use super::{
    Broker, BrokerError, account_on, ensure_account_exists, ensure_active_device, storage_error,
    system_messages,
};
use crate::protocol::{
    ChatMute, ChatMuteResponse, ChatMutesResponse, ServerAdminMute, SignedRequest, WE_CHAT_ID,
    is_group_id,
};

/// A mute with an end reaches at most this far ahead; longer is `forever`.
const MUTE_MAX_AHEAD_MS: i64 = 366 * 24 * 3600 * 1000;

/// How long a chat is muted: `{"until_ms": …}` or `{"forever": true}`, exactly one of them.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct MuteFor {
    /// Unix ms; `None` is forever.
    until_ms: Option<i64>,
}

impl MuteFor {
    pub fn from_json(value: &Value, now: i64) -> Result<Self, BrokerError> {
        let invalid = |message: &str| BrokerError::InvalidInput(message.to_string());
        let field = |name: &str| value.get(name).filter(|value| !value.is_null());
        match (field("until_ms"), field("forever")) {
            (Some(until), None) => {
                let until = until
                    .as_i64()
                    .ok_or_else(|| invalid("until_ms must be a time in Unix ms"))?;
                if until <= now {
                    return Err(invalid("until_ms must be in the future"));
                }
                if until > now + MUTE_MAX_AHEAD_MS {
                    return Err(invalid("until_ms must be at most 366 days ahead"));
                }
                Ok(Self { until_ms: Some(until) })
            }
            (None, Some(Value::Bool(true))) => Ok(Self { until_ms: None }),
            _ => Err(invalid("a mute needs until_ms or forever: true")),
        }
    }
}

/// Who changes a mute.
#[derive(Debug, Clone, Copy)]
pub(super) enum MutedBy<'a> {
    /// The account itself, from this device.
    Device(&'a str),
    Admin,
}

/// Mutes `chat_id` for the account; the stored row, and whether that changed it. The same end again
/// changes nothing. The admin's change is told to the account.
pub(super) fn mute_on(
    connection: &Connection,
    account_id: &str,
    chat_id: &str,
    mute: MuteFor,
    by: MutedBy<'_>,
    now: i64,
) -> Result<(ChatMute, bool), BrokerError> {
    ensure_person(connection, account_id)?;
    if chat_id == account_id {
        return Err(BrokerError::InvalidInput("Saved Messages cannot be muted".to_string()));
    }
    // As for the read state: any account the broker knows, We, or a group the account is or was in.
    if is_group_id(chat_id) {
        if !super::groups::was_member_on(connection, chat_id, account_id)? {
            return Err(BrokerError::GroupNotFound);
        }
    } else if chat_id != WE_CHAT_ID {
        ensure_account_exists(connection, chat_id)?;
    }
    if let Some(stored) = mute_row_on(connection, account_id, chat_id, now)?
        && stored.until_ms == mute.until_ms
    {
        return Ok((stored, false));
    }
    forget_ended_on(connection, account_id, now)?;
    let (set_by, device_id) = match by {
        MutedBy::Device(device_id) => ("account", Some(device_id)),
        MutedBy::Admin => ("admin", None),
    };
    connection
        .execute(
            "INSERT INTO chat_mutes (account_id, chat_id, until_ms, set_by, set_by_device_id, set_at_ms)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6)
             ON CONFLICT (account_id, chat_id) DO UPDATE SET
                until_ms = excluded.until_ms, set_by = excluded.set_by,
                set_by_device_id = excluded.set_by_device_id, set_at_ms = excluded.set_at_ms",
            params![account_id, chat_id, mute.until_ms, set_by, device_id, now],
        )
        .map_err(storage_error)?;
    next_revision_on(connection, account_id)?;
    if matches!(by, MutedBy::Admin) {
        let mut params = chat_params_on(connection, chat_id)?;
        match mute.until_ms {
            Some(until) => params["until_ms"] = Value::from(until),
            None => params["forever"] = Value::Bool(true),
        }
        tell_on(connection, account_id, "chat.muted", params)?;
    }
    let row = ChatMute {
        chat_id: chat_id.to_string(),
        until_ms: mute.until_ms,
        forever: mute.until_ms.is_none(),
        set_by: set_by.to_string(),
        set_by_device_id: device_id.map(str::to_string),
        set_at_ms: now,
    };
    Ok((row, true))
}

/// Ends the mute of `chat_id`; whether there was one. Any chat id will do: a chat that is gone can
/// still be unmuted.
pub(super) fn unmute_on(
    connection: &Connection,
    account_id: &str,
    chat_id: &str,
    by: MutedBy<'_>,
    now: i64,
) -> Result<bool, BrokerError> {
    ensure_person(connection, account_id)?;
    forget_ended_on(connection, account_id, now)?;
    let deleted = connection
        .execute(
            "DELETE FROM chat_mutes WHERE account_id = ?1 AND chat_id = ?2",
            params![account_id, chat_id],
        )
        .map_err(storage_error)?;
    if deleted == 0 {
        return Ok(false);
    }
    next_revision_on(connection, account_id)?;
    if matches!(by, MutedBy::Admin) {
        let params = chat_params_on(connection, chat_id)?;
        tell_on(connection, account_id, "chat.unmuted", params)?;
    }
    Ok(true)
}

/// Every mute row of a deleted account's chats: the account's own go by the foreign key, the ones
/// other accounts keep on it here.
pub(super) fn forget_chat_on(connection: &Connection, chat_id: &str) -> Result<(), BrokerError> {
    connection
        .execute("DELETE FROM chat_mutes WHERE chat_id = ?1", [chat_id])
        .map(|_| ())
        .map_err(storage_error)
}

/// How many times the account's mutes changed, 0 before the first.
pub(super) fn revision_on(connection: &Connection, account_id: &str) -> Result<i64, BrokerError> {
    connection
        .query_row(
            "SELECT COALESCE((SELECT revision FROM account_mute_state WHERE account_id = ?1), 0)",
            [account_id],
            |row| row.get(0),
        )
        .map_err(storage_error)
}

/// Every mute in force, with the chat's name on the server, by account: the Server Admin snapshot's.
pub(super) fn all_on(
    connection: &Connection,
    now: i64,
) -> Result<Vec<(String, ServerAdminMute)>, BrokerError> {
    connection
        .prepare(
            "SELECT mute.chat_id, mute.until_ms, mute.set_by, mute.set_by_device_id, mute.set_at_ms,
                    COALESCE(chat.title, peer.display_name), mute.account_id
             FROM chat_mutes AS mute
             LEFT JOIN groups AS chat ON chat.group_id = mute.chat_id
             LEFT JOIN accounts AS peer ON peer.account_id = mute.chat_id
             WHERE mute.until_ms IS NULL OR mute.until_ms > ?1
             ORDER BY mute.account_id, mute.set_at_ms DESC, mute.chat_id",
        )
        .map_err(storage_error)?
        .query_map([now], |row| {
            Ok((row.get(6)?, ServerAdminMute { mute: row_from(row)?, name: row.get(5)? }))
        })
        .map_err(storage_error)?
        .collect::<Result<_, _>>()
        .map_err(storage_error)
}

impl Broker {
    /// `GET /v1/mutes`.
    pub fn mutes(&self, signed: &SignedRequest) -> Result<ChatMutesResponse, BrokerError> {
        let connection = self.connection();
        ensure_active_device(&connection, &signed.account_id, &signed.device_id)?;
        let mutes = connection
            .prepare(
                "SELECT chat_id, until_ms, set_by, set_by_device_id, set_at_ms FROM chat_mutes
                 WHERE account_id = ?1 AND (until_ms IS NULL OR until_ms > ?2) ORDER BY chat_id",
            )
            .map_err(storage_error)?
            .query_map(params![signed.account_id, crate::clock::unix_millis()], row_from)
            .map_err(storage_error)?
            .collect::<Result<Vec<_>, _>>()
            .map_err(storage_error)?;
        Ok(ChatMutesResponse {
            revision: revision_on(&connection, &signed.account_id)?,
            mutes,
        })
    }

    /// `PUT /v1/chats/{chat_id}/mute`; the answer, and whether anything changed.
    pub fn mute_chat(
        &self,
        signed: &SignedRequest,
        chat_id: &str,
        body: &Value,
    ) -> Result<(ChatMuteResponse, bool), BrokerError> {
        let now = crate::clock::unix_millis();
        let mute = MuteFor::from_json(body, now)?;
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        ensure_active_device(&transaction, &signed.account_id, &signed.device_id)?;
        let by = MutedBy::Device(&signed.device_id);
        let (row, changed) = mute_on(&transaction, &signed.account_id, chat_id, mute, by, now)?;
        let revision = revision_on(&transaction, &signed.account_id)?;
        transaction.commit().map_err(storage_error)?;
        Ok((ChatMuteResponse { revision, mute: Some(row) }, changed))
    }

    /// `DELETE /v1/chats/{chat_id}/mute`; the answer, and whether anything changed.
    pub fn unmute_chat(
        &self,
        signed: &SignedRequest,
        chat_id: &str,
    ) -> Result<(ChatMuteResponse, bool), BrokerError> {
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        ensure_active_device(&transaction, &signed.account_id, &signed.device_id)?;
        let by = MutedBy::Device(&signed.device_id);
        let now = crate::clock::unix_millis();
        let changed = unmute_on(&transaction, &signed.account_id, chat_id, by, now)?;
        let revision = revision_on(&transaction, &signed.account_id)?;
        transaction.commit().map_err(storage_error)?;
        Ok((ChatMuteResponse { revision, mute: None }, changed))
    }

    pub fn mutes_revision(&self, account_id: &str) -> Result<i64, BrokerError> {
        revision_on(&self.connection(), account_id)
    }

    /// Whether a message to `account_id` in `chat_id` goes unannounced at `now`.
    pub fn is_chat_muted(&self, account_id: &str, chat_id: &str, now: i64) -> Result<bool, BrokerError> {
        Ok(mute_row_on(&self.connection(), account_id, chat_id, now)?.is_some())
    }
}

/// The mute in force at `now`.
fn mute_row_on(
    connection: &Connection,
    account_id: &str,
    chat_id: &str,
    now: i64,
) -> Result<Option<ChatMute>, BrokerError> {
    connection
        .query_row(
            "SELECT chat_id, until_ms, set_by, set_by_device_id, set_at_ms FROM chat_mutes
             WHERE account_id = ?1 AND chat_id = ?2 AND (until_ms IS NULL OR until_ms > ?3)",
            params![account_id, chat_id, now],
            row_from,
        )
        .optional()
        .map_err(storage_error)
}

fn row_from(row: &Row<'_>) -> rusqlite::Result<ChatMute> {
    let until_ms: Option<i64> = row.get(1)?;
    Ok(ChatMute {
        chat_id: row.get(0)?,
        until_ms,
        forever: until_ms.is_none(),
        set_by: row.get(2)?,
        set_by_device_id: row.get(3)?,
        set_at_ms: row.get(4)?,
    })
}

fn ensure_person(connection: &Connection, account_id: &str) -> Result<(), BrokerError> {
    if account_on(connection, account_id)?.kind == "person" {
        Ok(())
    } else {
        Err(BrokerError::InvalidInput("only a person mutes chats".to_string()))
    }
}

/// Mutes that ended by themselves are no change: every device ends them by its own clock.
fn forget_ended_on(connection: &Connection, account_id: &str, now: i64) -> Result<(), BrokerError> {
    connection
        .execute(
            "DELETE FROM chat_mutes WHERE account_id = ?1 AND until_ms <= ?2",
            params![account_id, now],
        )
        .map(|_| ())
        .map_err(storage_error)
}

fn next_revision_on(connection: &Connection, account_id: &str) -> Result<(), BrokerError> {
    connection
        .execute(
            "INSERT INTO account_mute_state (account_id, revision) VALUES (?1, 1)
             ON CONFLICT (account_id) DO UPDATE SET revision = revision + 1",
            [account_id],
        )
        .map(|_| ())
        .map_err(storage_error)
}

/// `chat_id`, and `name`: the group's title or the other account's own name, when there is one.
fn chat_params_on(connection: &Connection, chat_id: &str) -> Result<Value, BrokerError> {
    let mut params = json!({ "chat_id": chat_id, "by": "admin" });
    let name: Option<String> = connection
        .query_row(
            "SELECT COALESCE((SELECT title FROM groups WHERE group_id = ?1),
                             (SELECT display_name FROM accounts WHERE account_id = ?1))",
            [chat_id],
            |row| row.get(0),
        )
        .map_err(storage_error)?;
    if let Some(name) = name {
        params["name"] = Value::String(name);
    }
    Ok(params)
}

/// The admin changed it, so the account hears; as news, without a push of its own.
fn tell_on(connection: &Connection, account_id: &str, code: &str, params: Value) -> Result<(), BrokerError> {
    system_messages::post_system_on(connection, account_id, code, system_messages::Severity::Info, params, None)
        .map(|_| ())
}
