//! docs/protocol.md "Technical accounts" (schema 36): the admin marks an account as the server's own
//! machinery. To the broker it stays an account like any other; the mark only tells clients not to list
//! it as a contact.

use rusqlite::{Connection, OptionalExtension, params};

use super::{Broker, BrokerError, ensure_account_exists, storage_error};
use crate::protocol::AccountTechnical;

/// `technical` of a request or command: required, a boolean.
pub(super) fn parse_technical(value: Option<&serde_json::Value>) -> Result<bool, BrokerError> {
    value
        .and_then(serde_json::Value::as_bool)
        .ok_or_else(|| BrokerError::InvalidInput("technical must be true or false".to_string()))
}

fn technical_at_on(connection: &Connection, account_id: &str) -> Result<Option<i64>, BrokerError> {
    connection
        .query_row(
            "SELECT technical_at FROM accounts WHERE account_id = ?1",
            [account_id],
            |row| row.get::<_, Option<i64>>(0),
        )
        .optional()
        .map(Option::flatten)
        .map_err(storage_error)
}

/// Marks or clears the account; marking a marked account keeps when it was marked.
pub(super) fn set_technical_on(
    connection: &Connection,
    account_id: &str,
    technical: bool,
    now: i64,
) -> Result<AccountTechnical, BrokerError> {
    ensure_account_exists(connection, account_id)?;
    connection
        .execute(
            "UPDATE accounts SET technical_at = CASE WHEN ?2 THEN COALESCE(technical_at, ?3) END
             WHERE account_id = ?1",
            params![account_id, technical, now],
        )
        .map_err(storage_error)?;
    Ok(AccountTechnical {
        account_id: account_id.to_string(),
        technical,
        technical_at: technical_at_on(connection, account_id)?,
    })
}

impl Broker {
    /// `PUT /v1/server-admin/accounts/{account_id}/technical`.
    pub fn set_account_technical(
        &self,
        account_id: &str,
        technical: bool,
    ) -> Result<AccountTechnical, BrokerError> {
        let now = crate::clock::unix_millis();
        set_technical_on(&self.connection(), account_id, technical, now)
    }
}
