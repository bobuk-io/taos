//! System messages (docs/protocol.md "System messages"): what the server itself says to an account —
//! a new device joined it, its keys were reissued, a device was erased or removed, someone joined
//! the server, the admin's announcement. Not envelopes: the server is their author and keeps them, so
//! they are neither sealed nor signed, and they never carry anyone's words but the admin's
//! announcement. Each event writes its message in its own transaction (`post_system_on`).

use std::sync::LazyLock;

use rusqlite::{Connection, OptionalExtension, params};
use serde_json::{Value, json};
use tokio::sync::watch;

use super::{Broker, BrokerError, account_on, storage_error};
use crate::protocol::{
    SystemAnnouncementResponse, SystemMessage, SystemMessagesReadResponse, SystemMessagesResponse,
};

/// An account keeps at most this many; the oldest go when a new one is written.
pub(super) const SYSTEM_MESSAGES_KEPT: i64 = 200;
/// `GET /v1/system-messages` pages.
const PAGE_DEFAULT: usize = 100;
const PAGE_MAX: usize = 200;
/// The admin's announcement, after `trim`.
pub(super) const ANNOUNCEMENT_MAX_CHARS: usize = 2000;

/// Moves on every message written, whichever broker wrote it: the HTTP side waits on it to tell the
/// account's devices (`Broker::system_messages_after`). A move whose transaction rolled back finds
/// nothing new; one for another broker of the same process (tests) finds nothing either.
static POSTED: LazyLock<watch::Sender<u64>> = LazyLock::new(|| watch::channel(0).0);

pub fn system_posted() -> watch::Receiver<u64> {
    POSTED.subscribe()
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Severity {
    Security,
    Info,
}

impl Severity {
    fn name(self) -> &'static str {
        match self {
            Self::Security => "security",
            Self::Info => "info",
        }
    }
}

/// A message just written, as the HTTP side needs it to tell the account's devices.
#[derive(Debug, Clone, PartialEq)]
pub struct SystemPosted {
    pub id: i64,
    pub account_id: String,
    pub code: String,
    pub security: bool,
    /// The device the message is about (`params.device_id`): it gets no push of it.
    pub about_device_id: Option<String>,
}

/// The English text a client shows when it does not know `code`.
fn english_text(code: &str, params: &Value) -> String {
    let text = |name: &str| params.get(name).and_then(Value::as_str).unwrap_or("").to_string();
    let device = || {
        let label = text("label");
        if label.is_empty() { text("device_id") } else { label }
    };
    let by = || if text("by") == "admin" { "the server admin" } else { "your account" };
    match code {
        "device.added" => format!("A new device was connected to your account: {}.", device()),
        "keys.rotated" => format!("Your account's keys were reissued from {}.", device()),
        "device.wiped" => format!("{} was ordered to erase itself by {}.", device(), by()),
        "device.removed" => format!("{} was removed from your account by {}.", device(), by()),
        "device.signed_out" => format!("{} signed out of your account.", device()),
        "devices.forgotten" => format!(
            "Not used for a long time, so no longer among your devices: {}. A device comes back by itself when TaoS opens on it.",
            text("devices")
        ),
        "device.app_lock_off" => format!("The server admin turned off the app lock on {}.", device()),
        "device.app_lock_on" => format!("The server admin turned the app lock back on for {}.", device()),
        "chat.muted" | "chat.unmuted" => {
            let chat = match (text("chat_id").as_str(), text("name")) {
                (crate::protocol::WE_CHAT_ID, _) => "We".to_string(),
                (chat_id, name) if name.is_empty() => chat_id.to_string(),
                (_, name) => format!("“{name}”"),
            };
            let until = params
                .get("until_ms")
                .and_then(Value::as_i64)
                .and_then(crate::clock::utc_minute)
                .map(|until| format!(" until {until} UTC"))
                .unwrap_or_default();
            if code == "chat.muted" {
                format!("The server admin muted {chat}{until}.")
            } else {
                format!("The server admin unmuted {chat}.")
            }
        }
        "account.joined" => {
            let name = text("display_name");
            let name = if name.is_empty() { text("account_id") } else { name };
            format!("{name} joined the server by invitation.")
        }
        "admin_token.failures" => format!(
            "The operator token was tried and refused {} times in a minute; the admin API waits a minute.",
            params.get("count").and_then(Value::as_i64).unwrap_or(0)
        ),
        "announcement" => text("text"),
        other => other.to_string(),
    }
}

/// Writes one system message to `account_id` inside the caller's transaction. People only: a bot,
/// a technical account or an unknown one gets nothing (false). With a `dedupe_key` the account gets
/// the message once (false the next times).
pub(super) fn post_system_on(
    connection: &Connection,
    account_id: &str,
    code: &str,
    severity: Severity,
    params: Value,
    dedupe_key: Option<&str>,
) -> Result<bool, BrokerError> {
    match account_on(connection, account_id) {
        Ok(account) if account.kind == "person" && !account.technical => {}
        Ok(_) | Err(BrokerError::AccountNotFound) => return Ok(false),
        Err(error) => return Err(error),
    }
    let text = match code {
        // The admin's own words; params stay empty.
        "announcement" => params.get("text").and_then(Value::as_str).unwrap_or("").to_string(),
        _ => english_text(code, &params),
    };
    let params = if code == "announcement" { json!({}) } else { params };
    let written = connection
        .execute(
            "INSERT OR IGNORE INTO system_messages
                (account_id, code, severity, params, text, dedupe_key, created_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
            params![
                account_id,
                code,
                severity.name(),
                params.to_string(),
                text,
                dedupe_key,
                crate::clock::unix_millis(),
            ],
        )
        .map_err(storage_error)?;
    if written == 0 {
        return Ok(false);
    }
    connection
        .execute(
            "DELETE FROM system_messages WHERE account_id = ?1 AND id <= (
                SELECT id FROM system_messages WHERE account_id = ?1
                ORDER BY id DESC LIMIT 1 OFFSET ?2)",
            params![account_id, SYSTEM_MESSAGES_KEPT],
        )
        .map_err(storage_error)?;
    POSTED.send_modify(|count| *count = count.wrapping_add(1));
    Ok(true)
}

/// The account's newest system message id, 0 before its first.
pub(super) fn system_revision_on(connection: &Connection, account_id: &str) -> Result<i64, BrokerError> {
    connection
        .query_row(
            "SELECT COALESCE(MAX(id), 0) FROM system_messages WHERE account_id = ?1",
            [account_id],
            |row| row.get(0),
        )
        .map_err(storage_error)
}

fn read_up_to_on(connection: &Connection, account_id: &str) -> Result<i64, BrokerError> {
    Ok(connection
        .query_row(
            "SELECT up_to_id FROM system_message_reads WHERE account_id = ?1",
            [account_id],
            |row| row.get(0),
        )
        .optional()
        .map_err(storage_error)?
        .unwrap_or(0))
}

/// A device's label, when the account has the device.
pub(super) fn device_label_on(
    connection: &Connection,
    account_id: &str,
    device_id: &str,
) -> Result<Option<String>, BrokerError> {
    connection
        .query_row(
            "SELECT label FROM devices WHERE account_id = ?1 AND device_id = ?2",
            params![account_id, device_id],
            |row| row.get(0),
        )
        .optional()
        .map_err(storage_error)
}

/// `{"device_id", "label"}` for an event about one device (`label` only when it has one).
pub(super) fn device_params(device_id: &str, label: Option<String>) -> Value {
    let mut params = json!({ "device_id": device_id });
    if let Some(label) = label.filter(|label| !label.trim().is_empty()) {
        params["label"] = Value::String(label);
    }
    params
}

impl Broker {
    /// `GET /v1/system-messages`: the account's messages after `after`, oldest first.
    pub fn system_messages(
        &self,
        account_id: &str,
        after: Option<i64>,
        limit: Option<usize>,
    ) -> Result<SystemMessagesResponse, BrokerError> {
        let limit = limit.unwrap_or(PAGE_DEFAULT).clamp(1, PAGE_MAX);
        let connection = self.connection();
        let mut statement = connection
            .prepare(
                "SELECT id, code, severity, params, text, created_at FROM system_messages
                 WHERE account_id = ?1 AND id > ?2 ORDER BY id LIMIT ?3",
            )
            .map_err(storage_error)?;
        let mut messages = statement
            .query_map(params![account_id, after.unwrap_or(0).max(0), limit as i64 + 1], |row| {
                let params: String = row.get(3)?;
                Ok(SystemMessage {
                    id: row.get(0)?,
                    code: row.get(1)?,
                    severity: row.get(2)?,
                    params: serde_json::from_str(&params).unwrap_or_else(|_| json!({})),
                    text: row.get(4)?,
                    created_at_ms: row.get(5)?,
                })
            })
            .map_err(storage_error)?
            .collect::<Result<Vec<_>, _>>()
            .map_err(storage_error)?;
        let has_more = messages.len() > limit;
        messages.truncate(limit);
        Ok(SystemMessagesResponse {
            messages,
            has_more,
            read_up_to_id: read_up_to_on(&connection, account_id)?,
        })
    }

    /// `PUT /v1/system-messages/read`: the account has read up to `up_to_id`. It only grows, and
    /// never past the account's newest message.
    pub fn mark_system_messages_read(
        &self,
        account_id: &str,
        up_to_id: i64,
    ) -> Result<SystemMessagesReadResponse, BrokerError> {
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        let current = read_up_to_on(&transaction, account_id)?;
        let wanted = up_to_id.min(system_revision_on(&transaction, account_id)?);
        if wanted > current {
            transaction
                .execute(
                    "INSERT INTO system_message_reads (account_id, up_to_id) VALUES (?1, ?2)
                     ON CONFLICT(account_id) DO UPDATE SET up_to_id = excluded.up_to_id",
                    params![account_id, wanted],
                )
                .map_err(storage_error)?;
            transaction.commit().map_err(storage_error)?;
        }
        Ok(SystemMessagesReadResponse { read_up_to_id: wanted.max(current) })
    }

    pub fn system_revision(&self, account_id: &str) -> Result<i64, BrokerError> {
        system_revision_on(&self.connection(), account_id)
    }

    /// The newest system message id of the whole server, where the HTTP side starts telling.
    pub fn system_messages_watermark(&self) -> Result<i64, BrokerError> {
        self.connection()
            .query_row("SELECT COALESCE(MAX(id), 0) FROM system_messages", [], |row| row.get(0))
            .map_err(storage_error)
    }

    /// Every message written after `after`, oldest first: what the HTTP side tells devices about.
    pub fn system_messages_after(&self, after: i64) -> Result<Vec<SystemPosted>, BrokerError> {
        let connection = self.connection();
        let mut statement = connection
            .prepare(
                "SELECT id, account_id, code, severity, params FROM system_messages
                 WHERE id > ?1 ORDER BY id",
            )
            .map_err(storage_error)?;
        statement
            .query_map([after], |row| {
                let params: String = row.get(4)?;
                let params: Value = serde_json::from_str(&params).unwrap_or(Value::Null);
                Ok(SystemPosted {
                    id: row.get(0)?,
                    account_id: row.get(1)?,
                    code: row.get(2)?,
                    security: row.get::<_, String>(3)? == "security",
                    about_device_id: params
                        .get("device_id")
                        .and_then(Value::as_str)
                        .map(str::to_string),
                })
            })
            .map_err(storage_error)?
            .collect::<Result<Vec<_>, _>>()
            .map_err(storage_error)
    }

    /// A message to the server admin (TAO_ADMIN_ACCOUNT_ID); nothing when there is none.
    pub(super) fn post_to_admin_on(
        &self,
        connection: &Connection,
        code: &str,
        severity: Severity,
        params: Value,
        dedupe_key: Option<&str>,
    ) -> Result<bool, BrokerError> {
        match self.admin_on(connection)? {
            Some(admin) => post_system_on(connection, &admin.account_id, code, severity, params, dedupe_key),
            None => Ok(false),
        }
    }

    /// docs/protocol.md "Admin token": the operator token was refused too often; the admin hears of
    /// it once per `hour` (Unix hours).
    pub fn post_admin_token_failures(&self, count: u32, hour: i64) -> Result<bool, BrokerError> {
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        let key = format!("admin-token-{hour}");
        let posted = self.post_to_admin_on(
            &transaction,
            "admin_token.failures",
            Severity::Security,
            json!({ "count": count }),
            Some(&key),
        )?;
        transaction.commit().map_err(storage_error)?;
        Ok(posted)
    }

    /// `POST /v1/server-admin/system-messages`: the admin's words to every person on the server.
    pub fn announce(&self, text: &str) -> Result<SystemAnnouncementResponse, BrokerError> {
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        let sent = announce_on(&transaction, text)?;
        transaction.commit().map_err(storage_error)?;
        Ok(SystemAnnouncementResponse { sent })
    }
}

/// The announcement inside a transaction (the route and the Server Admin app's `system.announce`).
pub(super) fn announce_on(connection: &Connection, text: &str) -> Result<usize, BrokerError> {
    let text = text.trim();
    if text.is_empty() || text.chars().count() > ANNOUNCEMENT_MAX_CHARS {
        return Err(BrokerError::InvalidInput(format!(
            "an announcement is 1 to {ANNOUNCEMENT_MAX_CHARS} characters"
        )));
    }
    let account_ids: Vec<String> = {
        let mut statement = connection
            .prepare(
                "SELECT account_id FROM accounts
                 WHERE frozen_at IS NULL AND technical_at IS NULL ORDER BY account_id",
            )
            .map_err(storage_error)?;
        statement
            .query_map([], |row| row.get(0))
            .map_err(storage_error)?
            .collect::<Result<_, _>>()
            .map_err(storage_error)?
    };
    let mut sent = 0;
    for account_id in account_ids {
        // post_system_on leaves out the bots.
        if post_system_on(connection, &account_id, "announcement", Severity::Info, json!({ "text": text }), None)? {
            sent += 1;
        }
    }
    Ok(sent)
}
