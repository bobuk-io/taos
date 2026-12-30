//! Devices the server admin exempts from the phones' app lock (docs/protocol.md "App lock interval",
//! schema 40) — a child's phone, where Face ID at every return is more trouble than protection. Only
//! the admin sets or clears it (the Server Admin command `device.app_lock`); the device reads its own
//! flag from `GET /v1/devices`, and the account hears of every change as a system message.

use rusqlite::{Connection, OptionalExtension, params};
use serde_json::Value;

use super::{BrokerError, account_on, storage_error, system_messages};

/// `exempt` of the command: required, a boolean.
pub(super) fn parse_exempt(value: Option<&Value>) -> Result<bool, BrokerError> {
    value
        .and_then(Value::as_bool)
        .ok_or_else(|| BrokerError::InvalidInput("exempt must be true or false".to_string()))
}

/// Sets or clears the flag of an active device of a person; `Ok(true)` when it changed, which the
/// account then hears of. A device ordered to erase itself is not active, so it is not found.
pub(super) fn set_app_lock_exempt_on(
    connection: &Connection,
    account_id: &str,
    device_id: &str,
    exempt: bool,
) -> Result<bool, BrokerError> {
    if account_on(connection, account_id)?.kind != "person" {
        return Err(BrokerError::InvalidInput(
            "only a person's device has an app lock".to_string(),
        ));
    }
    let current: Option<(bool, String)> = connection
        .query_row(
            "SELECT app_lock_exempt, label FROM devices
             WHERE account_id = ?1 AND device_id = ?2 AND active = 1",
            params![account_id, device_id],
            |row| Ok((row.get::<_, i64>(0)? != 0, row.get(1)?)),
        )
        .optional()
        .map_err(storage_error)?;
    let Some((was, label)) = current else {
        return Err(BrokerError::DeviceNotFound);
    };
    if was == exempt {
        return Ok(false);
    }
    connection
        .execute(
            "UPDATE devices SET app_lock_exempt = ?3 WHERE account_id = ?1 AND device_id = ?2",
            params![account_id, device_id, exempt],
        )
        .map_err(storage_error)?;
    // docs/protocol.md "System messages": turning the lock off is a security matter for the whole
    // account; turning it back on is news.
    let mut params = system_messages::device_params(device_id, Some(label));
    params["by"] = Value::String("admin".to_string());
    let (code, severity) = if exempt {
        ("device.app_lock_off", system_messages::Severity::Security)
    } else {
        ("device.app_lock_on", system_messages::Severity::Info)
    };
    system_messages::post_system_on(connection, account_id, code, severity, params, None)?;
    Ok(true)
}
