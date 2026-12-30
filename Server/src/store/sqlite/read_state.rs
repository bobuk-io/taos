//! Read state (docs/protocol.md "Read State"): how far an account has read each of its chats.
//!
//! One row per account and chat, so every device of the account counts the same unread messages. A
//! row's position is a `server_sequence` that only grows; `unread` is the manual Mark as Unread.
//! Every change of one of the account's rows takes the account's next revision, which the inbox
//! shows so that devices know to read the rows again. The broker learns when someone read, never
//! what.

use rusqlite::{Connection, OptionalExtension, Row, params};
use serde_json::Value;

use super::{
    Broker, BrokerError, ensure_account_exists, ensure_active_device, queries, storage_error,
};
use crate::protocol::{ChatReadState, ReadStateResponse, SignedRequest, WE_CHAT_ID, is_group_id};

/// A `PUT /v1/chats/{peer_account_id}/read` body: a read position, the Mark as Unread, or both.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ReadReport {
    pub server_sequence: Option<i64>,
    pub unread: bool,
}

impl ReadReport {
    /// The report in a decoded JSON body; the errors name the field at fault. A field that is
    /// absent or `null` is not reported.
    pub fn from_json(value: &Value) -> Result<Self, BrokerError> {
        let invalid = |message: &str| BrokerError::InvalidInput(message.to_string());
        let object = value
            .as_object()
            .ok_or_else(|| invalid("read report must be a JSON object"))?;
        let server_sequence = match object.get("server_sequence") {
            None | Some(Value::Null) => None,
            Some(Value::Number(number)) => match number.as_i64() {
                Some(position) if position >= 0 => Some(position),
                _ => return Err(invalid("server_sequence must be a non-negative integer")),
            },
            Some(_) => return Err(invalid("server_sequence must be a non-negative integer")),
        };
        let unread = match object.get("unread") {
            None | Some(Value::Null) => None,
            Some(Value::Bool(true)) => Some(true),
            Some(_) => return Err(invalid("unread must be true")),
        };
        if server_sequence.is_none() && unread.is_none() {
            return Err(invalid("read report needs server_sequence or unread"));
        }
        Ok(Self {
            server_sequence,
            unread: unread.unwrap_or(false),
        })
    }
}

impl Broker {
    /// Applies a device's report to the chat's row and answers the stored row. The position never
    /// moves back; a reported position clears Mark as Unread unless the report sets it too. A
    /// report that changes nothing leaves the row and the revision as they are.
    pub fn report_read(
        &self,
        signed: &SignedRequest,
        peer_account_id: &str,
        report: ReadReport,
    ) -> Result<ChatReadState, BrokerError> {
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        ensure_active_device(&transaction, &signed.account_id, &signed.device_id)?;
        // Any account the broker knows (the signer's own for Saved Messages) or We; no roster or
        // subscription check, so a removed contact's chat keeps its position. A group: a member of
        // it now or before (docs/protocol.md "Groups").
        if is_group_id(peer_account_id) {
            if !super::groups::was_member_on(&transaction, peer_account_id, &signed.account_id)? {
                return Err(BrokerError::GroupNotFound);
            }
        } else if peer_account_id != WE_CHAT_ID {
            ensure_account_exists(&transaction, peer_account_id)?;
        }
        let stored = transaction
            .query_row(
                queries::READ_STATE_ROW,
                params![signed.account_id, peer_account_id],
                row_from,
            )
            .optional()
            .map_err(storage_error)?;
        let (server_sequence, unread) = match stored {
            None => (report.server_sequence.unwrap_or(0), report.unread),
            Some(stored) => {
                let server_sequence = stored
                    .server_sequence
                    .max(report.server_sequence.unwrap_or(0));
                let unread = report.unread || (report.server_sequence.is_none() && stored.unread);
                if server_sequence == stored.server_sequence && unread == stored.unread {
                    // Nothing changes: no write, and the revision stays.
                    return Ok(stored);
                }
                (server_sequence, unread)
            }
        };
        let row = ChatReadState {
            peer_account_id: peer_account_id.to_string(),
            server_sequence,
            unread,
            updated_at: crate::clock::unix_millis(),
            updated_by_device_id: signed.device_id.clone(),
            revision: revision_on(&transaction, &signed.account_id)? + 1,
        };
        transaction
            .execute(
                queries::UPSERT_READ_STATE,
                params![
                    signed.account_id,
                    row.peer_account_id,
                    row.server_sequence,
                    row.unread,
                    row.updated_at,
                    row.updated_by_device_id,
                    row.revision,
                ],
            )
            .map_err(storage_error)?;
        transaction.commit().map_err(storage_error)?;
        Ok(row)
    }

    /// Every row of the account, by chat, and its revision.
    pub fn read_state(
        &self,
        account_id: &str,
        device_id: &str,
    ) -> Result<ReadStateResponse, BrokerError> {
        let connection = self.connection();
        ensure_active_device(&connection, account_id, device_id)?;
        let chats = connection
            .prepare(queries::READ_STATE_ROWS)
            .map_err(storage_error)?
            .query_map(params![account_id], row_from)
            .map_err(storage_error)?
            .collect::<Result<Vec<_>, _>>()
            .map_err(storage_error)?;
        Ok(ReadStateResponse {
            revision: revision_on(&connection, account_id)?,
            chats,
        })
    }
}

/// The account's revision: that of its latest change, 0 before its first.
pub(super) fn revision_on(connection: &Connection, account_id: &str) -> Result<i64, BrokerError> {
    connection
        .query_row(queries::READ_STATE_REVISION, params![account_id], |row| {
            row.get(0)
        })
        .map_err(storage_error)
}

fn row_from(row: &Row<'_>) -> rusqlite::Result<ChatReadState> {
    Ok(ChatReadState {
        peer_account_id: row.get(0)?,
        server_sequence: row.get(1)?,
        unread: row.get(2)?,
        updated_at: row.get(3)?,
        updated_by_device_id: row.get(4)?,
        revision: row.get(5)?,
    })
}
