//! docs/protocol.md "Reports" (schema 27): anyone reports an account (or a bot's Mini App) to the
//! server admin, with the messages it chooses. A message the broker still holds must be from the
//! reported account to the reporter; with its own message key the broker keeps what it decrypts,
//! and marks it verified. The admin reads and settles the queue.

use rusqlite::{Connection, OptionalExtension, params};
use serde_json::Value;

use super::{Broker, BrokerError, ensure_account_exists, message_on, storage_error};
use crate::bot_crypto;
use crate::crypto::{decode_b64, sha256_hex};
use crate::protocol::{
    Report, ReportAccount, ReportAttachment, ReportCreated, ReportMessage, ReportMessageCreated,
    ReportMiniApp, ReportRequest, ReportedAccount, ReportsResponse,
};

const REPORT_REASONS: [&str; 4] = ["spam", "abuse", "illegal", "other"];
const REPORT_COMMENT_MAX_CHARS: usize = 2000;
const REPORT_TEXT_MAX_CHARS: usize = 4000;
const REPORT_MESSAGES_MAX: usize = 20;
const REPORT_ATTACHMENTS_MAX: usize = 20;
const REPORT_FIELD_MAX_CHARS: usize = 255;
/// A reporter files at most this many reports in `REPORT_WINDOW_MS`.
pub(super) const REPORTS_PER_WINDOW: i64 = 20;
const REPORT_WINDOW_MS: i64 = 24 * 60 * 60 * 1000;
/// The snapshot carries this many of the newest open reports.
pub(super) const SNAPSHOT_REPORTS: usize = 50;
const QUEUE_DEFAULT_LIMIT: usize = 100;
const QUEUE_MAX_LIMIT: usize = 500;

fn is_lowercase_uuid(value: &str) -> bool {
    let bytes = value.as_bytes();
    bytes.len() == 36
        && bytes.iter().enumerate().all(|(index, byte)| match index {
            8 | 13 | 18 | 23 => *byte == b'-',
            _ => byte.is_ascii_digit() || (b'a'..=b'f').contains(byte),
        })
}

fn truncated(text: &str, max: usize) -> String {
    text.chars().take(max).collect()
}

fn invalid(message: &str) -> BrokerError {
    BrokerError::InvalidInput(message.to_string())
}

/// What a report keeps of an attachment: kind, file name and type, never bytes, ids or keys.
fn attachment_of(value: &Value) -> Option<ReportAttachment> {
    let text = |name: &str| {
        value
            .get(name)
            .and_then(Value::as_str)
            .map(|text| truncated(text, REPORT_FIELD_MAX_CHARS))
    };
    Some(ReportAttachment {
        kind: text("kind")?,
        filename: text("filename"),
        mime_type: text("mime_type"),
    })
}

/// The text and attachments of an opened envelope: a `tao-silence-message`'s `text` and its
/// attachments' kind, file name and type; any other JSON payload its `text` if it has one; a
/// legacy body its UTF-8.
fn decrypted_content(plaintext: &[u8]) -> (Option<String>, Vec<ReportAttachment>) {
    match serde_json::from_slice::<Value>(plaintext) {
        Ok(payload) if payload.is_object() => {
            let text = payload
                .get("text")
                .and_then(Value::as_str)
                .map(|text| truncated(text, REPORT_TEXT_MAX_CHARS));
            let attachments = payload
                .get("attachments")
                .and_then(Value::as_array)
                .map(|items| {
                    items
                        .iter()
                        .filter_map(attachment_of)
                        .take(REPORT_ATTACHMENTS_MAX)
                        .collect()
                })
                .unwrap_or_default();
            (text, attachments)
        }
        _ => (
            Some(truncated(
                &String::from_utf8_lossy(plaintext),
                REPORT_TEXT_MAX_CHARS,
            )),
            Vec::new(),
        ),
    }
}

/// One message of a report as it will be stored.
struct CheckedMessage {
    message_id: String,
    sender_account_id: Option<String>,
    sent_at: Option<i64>,
    verified: bool,
    text: Option<String>,
    attachments: Vec<ReportAttachment>,
}

impl Broker {
    /// `POST /v1/reports`. The same `report_id` with the same body answers the same; with another
    /// body (or from another reporter) it is a conflict.
    pub fn create_report(
        &self,
        reporter: &str,
        request: ReportRequest,
        request_value: &Value,
    ) -> Result<ReportCreated, BrokerError> {
        if !is_lowercase_uuid(&request.report_id) {
            return Err(invalid("report_id must be a lowercase UUID"));
        }
        let request_sha256 = sha256_hex(request_value.to_string().as_bytes());
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        if let Some((owner, sha)) = transaction
            .query_row(
                "SELECT reporter_account_id, request_sha256 FROM reports WHERE report_id = ?1",
                [&request.report_id],
                |row| Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?)),
            )
            .optional()
            .map_err(storage_error)?
        {
            if owner != reporter || sha != request_sha256 {
                return Err(BrokerError::ReportConflict);
            }
            return created_on(&transaction, &request.report_id);
        }

        if !REPORT_REASONS.contains(&request.reason.as_str()) {
            return Err(invalid("reason must be spam, abuse, illegal or other"));
        }
        let comment = request
            .comment
            .as_deref()
            .map(str::trim)
            .filter(|comment| !comment.is_empty());
        if comment.is_some_and(|comment| comment.chars().count() > REPORT_COMMENT_MAX_CHARS) {
            return Err(invalid("comment must be at most 2000 characters"));
        }
        if request.reported_account_id == reporter {
            return Err(invalid("an account cannot report itself"));
        }
        ensure_account_exists(&transaction, &request.reported_account_id)?;
        if request.messages.len() > REPORT_MESSAGES_MAX {
            return Err(invalid("a report holds at most 20 messages"));
        }
        let mini_app = match request.mini_app_instance_id.as_deref() {
            None => None,
            Some(instance_id) => Some(
                transaction
                    .query_row(
                        "SELECT a.app_id, a.title FROM mini_app_instances i
                         JOIN mini_apps a ON a.app_id = i.app_id
                         WHERE i.instance_id = ?1 AND i.recipient_account_id = ?2
                           AND a.bot_account_id = ?3",
                        params![instance_id, reporter, request.reported_account_id],
                        |row| Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?)),
                    )
                    .optional()
                    .map_err(storage_error)?
                    .ok_or_else(|| {
                        invalid("mini_app_instance_id must be an app of the reported bot you see")
                    })?,
            ),
        };

        let mut messages: Vec<CheckedMessage> = Vec::with_capacity(request.messages.len());
        for item in &request.messages {
            if item.message_id.is_empty() || item.message_id.len() > 200 {
                return Err(invalid("message_id must be 1 to 200 characters"));
            }
            if messages.iter().any(|seen| seen.message_id == item.message_id) {
                return Err(invalid("a report names each message once"));
            }
            if item
                .text
                .as_deref()
                .is_some_and(|text| text.chars().count() > REPORT_TEXT_MAX_CHARS)
            {
                return Err(invalid("a message's text must be at most 4000 characters"));
            }
            if item.attachments.len() > REPORT_ATTACHMENTS_MAX {
                return Err(invalid("a message holds at most 20 attachments"));
            }
            let described = item
                .attachments
                .iter()
                .map(|attachment| ReportAttachment {
                    kind: truncated(&attachment.kind, REPORT_FIELD_MAX_CHARS),
                    filename: attachment
                        .filename
                        .as_deref()
                        .map(|name| truncated(name, REPORT_FIELD_MAX_CHARS)),
                    mime_type: attachment
                        .mime_type
                        .as_deref()
                        .map(|mime| truncated(mime, REPORT_FIELD_MAX_CHARS)),
                })
                .collect::<Vec<_>>();
            // Only an envelope from the reported account to the reporter is checked. Anything else —
            // deleted, pruned, never there, or somebody else's — is kept as the reporter describes
            // it, unverified, and answered alike: a report tells nobody which ids the broker holds.
            let envelope = message_on(&transaction, &item.message_id)?
                .map(|stored| stored.envelope)
                .filter(|envelope| {
                    envelope.recipient_account_id == reporter
                        && (envelope.sender_account_id == request.reported_account_id
                            || envelope.delegated_by.as_deref()
                                == Some(request.reported_account_id.as_str()))
                });
            let Some(envelope) = envelope else {
                messages.push(CheckedMessage {
                    message_id: item.message_id.clone(),
                    sender_account_id: None,
                    sent_at: None,
                    verified: false,
                    text: item.text.clone(),
                    attachments: described,
                });
                continue;
            };
            let checked = match item.message_key.as_deref() {
                None => CheckedMessage {
                    message_id: item.message_id.clone(),
                    sender_account_id: Some(envelope.sender_account_id.clone()),
                    sent_at: Some(envelope.sent_at),
                    verified: false,
                    text: item.text.clone(),
                    attachments: described,
                },
                Some(key) => {
                    let key: [u8; 32] = decode_b64(key)
                        .ok()
                        .and_then(|bytes| bytes.try_into().ok())
                        .ok_or(BrokerError::ReportKeyInvalid)?;
                    let plaintext =
                        bot_crypto::open_with_message_key(&key, &envelope)
                            .map_err(|_| BrokerError::ReportKeyInvalid)?;
                    let (text, attachments) = decrypted_content(&plaintext);
                    CheckedMessage {
                        message_id: item.message_id.clone(),
                        sender_account_id: Some(envelope.sender_account_id.clone()),
                        sent_at: Some(envelope.sent_at),
                        verified: true,
                        text,
                        attachments,
                    }
                }
            };
            messages.push(checked);
        }

        let now = crate::clock::unix_millis();
        let recent: i64 = transaction
            .query_row(
                "SELECT COUNT(*) FROM reports WHERE reporter_account_id = ?1 AND created_at > ?2",
                params![reporter, now - REPORT_WINDOW_MS],
                |row| row.get(0),
            )
            .map_err(storage_error)?;
        if recent >= REPORTS_PER_WINDOW {
            return Err(BrokerError::TooManyReports);
        }
        transaction
            .execute(
                "INSERT INTO reports (
                    report_id, reporter_account_id, reported_account_id, reason, comment,
                    mini_app_instance_id, mini_app_id, mini_app_title, request_sha256, created_at,
                    status
                 ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, 'open')",
                params![
                    request.report_id,
                    reporter,
                    request.reported_account_id,
                    request.reason,
                    comment,
                    request.mini_app_instance_id,
                    mini_app.as_ref().map(|(app_id, _)| app_id),
                    mini_app.as_ref().map(|(_, title)| title),
                    request_sha256,
                    now,
                ],
            )
            .map_err(storage_error)?;
        for (position, message) in messages.iter().enumerate() {
            transaction
                .execute(
                    "INSERT INTO report_messages (
                        report_id, position, message_id, sender_account_id, sent_at, verified,
                        text, attachments_json
                     ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
                    params![
                        request.report_id,
                        position as i64,
                        message.message_id,
                        message.sender_account_id,
                        message.sent_at,
                        message.verified,
                        message.text,
                        serde_json::to_string(&message.attachments)
                            .map_err(|error| BrokerError::Storage(error.to_string()))?,
                    ],
                )
                .map_err(storage_error)?;
        }
        let created = created_on(&transaction, &request.report_id)?;
        transaction.commit().map_err(storage_error)?;
        Ok(created)
    }

    /// `GET /v1/server-admin/reports`: newest first; `status` is `open`, `resolved` or `all`.
    pub fn reports(
        &self,
        status: Option<&str>,
        limit: Option<usize>,
        before: Option<i64>,
    ) -> Result<ReportsResponse, BrokerError> {
        let status = match status.unwrap_or("open") {
            "open" => Some("open"),
            "resolved" => Some("resolved"),
            "all" => None,
            _ => return Err(invalid("status must be open, resolved or all")),
        };
        let limit = limit.unwrap_or(QUEUE_DEFAULT_LIMIT);
        if !(1..=QUEUE_MAX_LIMIT).contains(&limit) {
            return Err(invalid("limit must be an integer from 1 to 500"));
        }
        let connection = self.connection();
        let reports = reports_on(&connection, status, limit, before)?;
        Ok(ReportsResponse {
            reports,
            open_count: open_count_on(&connection)?,
        })
    }

    /// The snapshot's part: how many are open, and the newest open ones.
    pub fn open_reports(&self) -> Result<(usize, Vec<Report>), BrokerError> {
        let connection = self.connection();
        Ok((
            open_count_on(&connection)?,
            reports_on(&connection, Some("open"), SNAPSHOT_REPORTS, None)?,
        ))
    }

    /// `POST /v1/server-admin/reports/{id}/resolve`: resolving a resolved report changes nothing
    /// but an `action`. `by` is the admin's account, `None` for the operator's token. Also the
    /// account a new freeze switched off (docs/protocol.md "Frozen accounts").
    pub fn resolve_report(
        &self,
        report_id: &str,
        note: Option<&str>,
        action: Option<&str>,
        by: Option<&str>,
    ) -> Result<(Report, Option<String>), BrokerError> {
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        let frozen = self.resolve_report_on(
            &transaction,
            report_id,
            note,
            action,
            by,
            crate::clock::unix_millis(),
        )?;
        let report = report_on(&transaction, report_id)?.ok_or(BrokerError::ReportNotFound)?;
        transaction.commit().map_err(storage_error)?;
        Ok((report, frozen))
    }

    /// Resolves the report if it is open. `action: "frozen"` freezes the reported account as
    /// `account.freeze` does (refused as it is: the report then stays as it was) and records the
    /// action, on a resolved report too. Returns the account when this call froze it.
    pub(super) fn resolve_report_on(
        &self,
        connection: &Connection,
        report_id: &str,
        note: Option<&str>,
        action: Option<&str>,
        by: Option<&str>,
        now: i64,
    ) -> Result<Option<String>, BrokerError> {
        let note = note.map(str::trim).filter(|note| !note.is_empty());
        if note.is_some_and(|note| note.chars().count() > REPORT_COMMENT_MAX_CHARS) {
            return Err(invalid("note must be at most 2000 characters"));
        }
        if action.is_some_and(|action| action != RESOLUTION_FROZEN) {
            return Err(invalid("action must be frozen or null"));
        }
        let reported: Option<String> = connection
            .query_row(
                "SELECT reported_account_id FROM reports WHERE report_id = ?1",
                [report_id],
                |row| row.get(0),
            )
            .optional()
            .map_err(storage_error)?;
        let Some(reported) = reported else {
            return Err(BrokerError::ReportNotFound);
        };
        let mut frozen = None;
        if action.is_some() {
            let (_, new) = self.freeze_account_on(connection, &reported, by, now)?;
            if new {
                frozen = Some(reported);
            }
            connection
                .execute(
                    "UPDATE reports SET resolution_action = ?2 WHERE report_id = ?1",
                    params![report_id, RESOLUTION_FROZEN],
                )
                .map_err(storage_error)?;
        }
        connection
            .execute(
                "UPDATE reports SET status = 'resolved', resolved_at = ?2, resolution_note = ?3
                 WHERE report_id = ?1 AND status = 'open'",
                params![report_id, now, note],
            )
            .map_err(storage_error)?;
        Ok(frozen)
    }
}

/// `resolution_action` of a report whose resolving froze the reported account.
const RESOLUTION_FROZEN: &str = "frozen";

fn open_count_on(connection: &Connection) -> Result<usize, BrokerError> {
    connection
        .query_row("SELECT COUNT(*) FROM reports WHERE status = 'open'", [], |row| {
            row.get::<_, i64>(0)
        })
        .map(|count| count as usize)
        .map_err(storage_error)
}

fn created_on(connection: &Connection, report_id: &str) -> Result<ReportCreated, BrokerError> {
    let report = report_on(connection, report_id)?.ok_or(BrokerError::ReportNotFound)?;
    Ok(ReportCreated {
        report_id: report.report_id,
        created_at: report.created_at,
        messages: report
            .messages
            .into_iter()
            .map(|message| ReportMessageCreated {
                message_id: message.message_id,
                verified: message.verified,
            })
            .collect(),
    })
}

fn reports_on(
    connection: &Connection,
    status: Option<&str>,
    limit: usize,
    before: Option<i64>,
) -> Result<Vec<Report>, BrokerError> {
    let ids: Vec<String> = {
        let mut statement = connection
            .prepare(
                "SELECT report_id FROM reports
                 WHERE (?1 IS NULL OR status = ?1) AND (?2 IS NULL OR created_at < ?2)
                 ORDER BY created_at DESC, report_id DESC
                 LIMIT ?3",
            )
            .map_err(storage_error)?;
        statement
            .query_map(params![status, before, limit as i64], |row| row.get(0))
            .map_err(storage_error)?
            .collect::<Result<_, _>>()
            .map_err(storage_error)?
    };
    let mut reports = Vec::with_capacity(ids.len());
    for id in ids {
        if let Some(report) = report_on(connection, &id)? {
            reports.push(report);
        }
    }
    Ok(reports)
}

/// The current name, kind and circle of an account a report names; `deleted` once it is gone.
fn named_account(
    connection: &Connection,
    account_id: &str,
) -> Result<(Option<String>, Option<String>, Option<String>, bool), BrokerError> {
    let row: Option<(Option<String>, Option<String>, bool, Option<String>)> = connection
        .query_row(
            "SELECT account.display_name, account.kind,
                    EXISTS (SELECT 1 FROM bots WHERE bots.account_id = account.account_id),
                    COALESCE((SELECT circle FROM account_circles
                              WHERE account_id = account.account_id), 'member')
             FROM accounts AS account WHERE account.account_id = ?1",
            [account_id],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?)),
        )
        .optional()
        .map_err(storage_error)?;
    Ok(match row {
        None => (None, None, None, true),
        Some((name, kind, server_trusted, circle)) => {
            let kind = if server_trusted || kind.as_deref() == Some("bot") {
                "bot"
            } else {
                "person"
            };
            (name, Some(kind.to_string()), circle, false)
        }
    })
}

fn report_on(connection: &Connection, report_id: &str) -> Result<Option<Report>, BrokerError> {
    type Row = (
        String,
        String,
        String,
        Option<String>,
        Option<String>,
        Option<String>,
        Option<String>,
        i64,
        String,
        Option<i64>,
        Option<String>,
        Option<String>,
    );
    let row: Option<Row> = connection
        .query_row(
            "SELECT reporter_account_id, reported_account_id, reason, comment,
                    mini_app_instance_id, mini_app_id, mini_app_title, created_at, status,
                    resolved_at, resolution_note, resolution_action
             FROM reports WHERE report_id = ?1",
            [report_id],
            |row| {
                Ok((
                    row.get(0)?,
                    row.get(1)?,
                    row.get(2)?,
                    row.get(3)?,
                    row.get(4)?,
                    row.get(5)?,
                    row.get(6)?,
                    row.get(7)?,
                    row.get(8)?,
                    row.get(9)?,
                    row.get(10)?,
                    row.get(11)?,
                ))
            },
        )
        .optional()
        .map_err(storage_error)?;
    let Some((
        reporter_id,
        reported_id,
        reason,
        comment,
        instance_id,
        app_id,
        title,
        created_at,
        status,
        resolved_at,
        resolution_note,
        resolution_action,
    )) = row
    else {
        return Ok(None);
    };
    let messages = {
        let mut statement = connection
            .prepare(
                "SELECT message_id, sent_at, verified, text, attachments_json
                 FROM report_messages WHERE report_id = ?1 ORDER BY position",
            )
            .map_err(storage_error)?;
        statement
            .query_map([report_id], |row| {
                let attachments: String = row.get(4)?;
                Ok(ReportMessage {
                    message_id: row.get(0)?,
                    sent_at: row.get(1)?,
                    verified: row.get(2)?,
                    text: row.get(3)?,
                    attachments: serde_json::from_str(&attachments).unwrap_or_default(),
                })
            })
            .map_err(storage_error)?
            .collect::<Result<Vec<_>, _>>()
            .map_err(storage_error)?
    };
    let (reporter_name, _, _, reporter_deleted) = named_account(connection, &reporter_id)?;
    let (reported_name, kind, circle, reported_deleted) = named_account(connection, &reported_id)?;
    let reported_frozen = super::freeze::frozen_at_on(connection, &reported_id)?.is_some();
    Ok(Some(Report {
        report_id: report_id.to_string(),
        created_at,
        status,
        reason,
        comment,
        reporter: ReportAccount {
            account_id: reporter_id,
            display_name: reporter_name,
            deleted: reporter_deleted,
        },
        reported: ReportedAccount {
            account_id: reported_id,
            display_name: reported_name,
            kind,
            circle,
            deleted: reported_deleted,
            frozen: reported_frozen,
        },
        mini_app: instance_id.map(|instance_id| ReportMiniApp {
            instance_id,
            app_id,
            title,
        }),
        messages,
        resolved_at,
        resolution_note,
        resolution_action,
    }))
}
