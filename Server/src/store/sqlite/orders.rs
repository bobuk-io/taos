//! docs/protocol.md "Signed orders" (schema 43): the wipe orders and deletion statements the account
//! or the server admin signed. The broker checks each against the request and the signer's current
//! key, keeps it with that signer (`{"order"|"statement": …, "signer": {account_id,
//! signing_public_key, key_chain}}`) and hands both out wherever it tells a device of its wipe or its
//! account's deletion. Admin orders are made unsigned (the Mini App page is the broker's own) and
//! wait for the admin's native client: `GET /v1/server-admin/wipe-orders` lists them.

use rusqlite::{Connection, OptionalExtension, params};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use super::{Broker, BrokerError, account_on, storage_error};
use crate::crypto::{CryptoError, verify_ed25519};
use crate::protocol::{DeviceWipeOrder, UnsignedDeletion, UnsignedWipeOrder, WipeOrdersResponse};

use super::wipes::WipeBy;

pub const DEVICE_WIPE_CANON: &str = "tao-silence:device-wipe:v1";
pub const ACCOUNT_DELETE_CANON: &str = "tao-silence:account-delete:v1";
const DAY_MS: i64 = 24 * 60 * 60 * 1000;
/// The admin is asked about orders and deletions this recent: the wipe signal stops after as long.
const UNSIGNED_SHOWN_DAYS: i64 = super::wipes::WIPE_SIGNAL_DAYS;

/// A wipe order as `{"order": …}` carries it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WipeOrderBody {
    pub account_id: String,
    pub device_id: String,
    pub ordered_by: String,
    pub signer_account_id: String,
    pub ordered_at: i64,
    pub signature: String,
}

/// A deletion statement as `{"statement": …}` carries it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DeletionStatementBody {
    pub account_id: String,
    pub deleted_by: String,
    pub signer_account_id: String,
    pub issued_at: i64,
    pub signature: String,
}

pub fn canonical_device_wipe(order: &WipeOrderBody) -> String {
    format!(
        "{DEVICE_WIPE_CANON}\naccount-id:{}\ndevice-id:{}\nordered-by:{}\nsigner-account-id:{}\nordered-at:{}",
        order.account_id, order.device_id, order.ordered_by, order.signer_account_id, order.ordered_at
    )
}

pub fn canonical_account_delete(statement: &DeletionStatementBody) -> String {
    format!(
        "{ACCOUNT_DELETE_CANON}\naccount-id:{}\ndeleted-by:{}\nsigner-account-id:{}\nissued-at:{}",
        statement.account_id, statement.deleted_by, statement.signer_account_id, statement.issued_at
    )
}

/// The body of an ordering request: `{}` (unsigned, a client from before) or `{"order": …}`, and of
/// a deletion: `{}` or `{"statement": …}`. An empty body is `{}`.
#[derive(Debug, Default, Deserialize)]
pub struct SignedOrderRequest {
    #[serde(default)]
    pub order: Option<Value>,
    #[serde(default)]
    pub statement: Option<Value>,
}

impl SignedOrderRequest {
    pub fn parse(body: &[u8]) -> Result<Self, BrokerError> {
        if body.iter().all(u8::is_ascii_whitespace) {
            return Ok(Self::default());
        }
        serde_json::from_slice(body).map_err(|error| BrokerError::InvalidInput(error.to_string()))
    }
}

fn mismatch() -> BrokerError {
    BrokerError::InvalidInput("the order does not match the request".to_string())
}

/// The signer as kept beside an order: the account, its current signing key and its key chain.
fn signer_on(connection: &Connection, account_id: &str) -> Result<(String, Value), BrokerError> {
    let account = account_on(connection, account_id)?;
    let chain = super::rotation::key_chain_on(connection, account_id)?;
    let signer = json!({
        "account_id": account_id,
        "signing_public_key": account.signing_public_key,
        "key_chain": chain,
    });
    Ok((account.signing_public_key, signer))
}

/// `order` checked against the request — its account, device, who ordered it and who signs — and
/// under the signer's current key; the JSON to keep, `{"order": …, "signer": …}`.
pub(super) fn checked_order_on(
    connection: &Connection,
    order: &Value,
    account_id: &str,
    device_id: &str,
    by: WipeBy,
    signer_account_id: &str,
) -> Result<Value, BrokerError> {
    let parsed: WipeOrderBody = serde_json::from_value(order.clone())
        .map_err(|_| BrokerError::InvalidInput("the order is malformed".to_string()))?;
    if parsed.account_id != account_id
        || parsed.device_id != device_id
        || parsed.ordered_by != by.name()
        || parsed.signer_account_id != signer_account_id
    {
        return Err(mismatch());
    }
    let (key, signer) = signer_on(connection, signer_account_id)?;
    verify_ed25519(&key, canonical_device_wipe(&parsed).as_bytes(), &parsed.signature)
        .map_err(|_| BrokerError::Crypto(CryptoError::InvalidSignature))?;
    Ok(json!({ "order": parsed, "signer": signer }))
}

/// The same for a deletion statement.
pub(super) fn checked_statement_on(
    connection: &Connection,
    statement: &Value,
    account_id: &str,
    by: WipeBy,
    signer_account_id: &str,
) -> Result<Value, BrokerError> {
    let parsed: DeletionStatementBody = serde_json::from_value(statement.clone())
        .map_err(|_| BrokerError::InvalidInput("the statement is malformed".to_string()))?;
    if parsed.account_id != account_id || parsed.deleted_by != by.name() || parsed.signer_account_id != signer_account_id {
        return Err(BrokerError::InvalidInput(
            "the statement does not match the request".to_string(),
        ));
    }
    let (key, signer) = signer_on(connection, signer_account_id)?;
    verify_ed25519(&key, canonical_account_delete(&parsed).as_bytes(), &parsed.signature)
        .map_err(|_| BrokerError::Crypto(CryptoError::InvalidSignature))?;
    Ok(json!({ "statement": parsed, "signer": signer }))
}

fn parsed(stored: Option<String>) -> Option<Value> {
    stored.and_then(|text| serde_json::from_str(&text).ok())
}

/// The signed order kept for a device's wipe, if any.
pub(super) fn stored_order_on(
    connection: &Connection,
    account_id: &str,
    device_id: &str,
) -> Result<Option<Value>, BrokerError> {
    let stored: Option<Option<String>> = connection
        .query_row(
            "SELECT signed_order FROM device_wipes WHERE account_id = ?1 AND device_id = ?2",
            params![account_id, device_id],
            |row| row.get(0),
        )
        .optional()
        .map_err(storage_error)?;
    Ok(parsed(stored.flatten()))
}

/// Keeps `signed` for a wipe that has none; whether it did.
pub(super) fn keep_order_on(
    connection: &Connection,
    account_id: &str,
    device_id: &str,
    signed: &Value,
) -> Result<bool, BrokerError> {
    let changed = connection
        .execute(
            "UPDATE device_wipes SET signed_order = ?3
             WHERE account_id = ?1 AND device_id = ?2 AND signed_order IS NULL",
            params![account_id, device_id, signed.to_string()],
        )
        .map_err(storage_error)?;
    Ok(changed > 0)
}

/// Whether the account was deleted, and the statement kept for it: `None` when it was not,
/// `Some(None)` unsigned.
pub(super) fn deletion_on(connection: &Connection, account_id: &str) -> Result<Option<Option<Value>>, BrokerError> {
    let stored: Option<Option<String>> = connection
        .query_row(
            "SELECT statement FROM deleted_accounts WHERE account_id = ?1",
            [account_id],
            |row| row.get(0),
        )
        .optional()
        .map_err(storage_error)?;
    Ok(stored.map(parsed))
}

/// Remembers a deleted account: who deleted it, its name, and the statement when signed.
pub(super) fn remember_deletion_on(
    connection: &Connection,
    account_id: &str,
    by: WipeBy,
    display_name: Option<&str>,
    statement: Option<&Value>,
) -> Result<(), BrokerError> {
    connection
        .execute(
            "INSERT INTO deleted_accounts (account_id, deleted_at, statement, deleted_by, display_name)
             VALUES (?1, ?2, ?3, ?4, ?5)
             ON CONFLICT (account_id) DO NOTHING",
            params![
                account_id,
                crate::clock::unix_millis(),
                statement.map(Value::to_string),
                by.name(),
                display_name,
            ],
        )
        .map_err(storage_error)?;
    Ok(())
}

impl Broker {
    /// `GET /v1/server-admin/wipe-orders`: the admin's orders and deletions still unsigned, oldest
    /// first, of the last 30 days; orders only while their device has not acknowledged.
    pub fn unsigned_orders(&self) -> Result<WipeOrdersResponse, BrokerError> {
        let connection = self.connection();
        let since = crate::clock::unix_millis() - UNSIGNED_SHOWN_DAYS * DAY_MS;
        let unsigned = {
            let mut statement = connection
                .prepare(
                    "SELECT wipe.account_id, account.display_name, wipe.device_id, wipe.label, wipe.ordered_at
                     FROM device_wipes AS wipe
                     LEFT JOIN accounts AS account ON account.account_id = wipe.account_id
                     WHERE wipe.ordered_by = 'admin' AND wipe.signed_order IS NULL
                       AND wipe.acknowledged_at IS NULL AND wipe.ordered_at > ?1
                     ORDER BY wipe.ordered_at, wipe.account_id, wipe.device_id",
                )
                .map_err(storage_error)?;
            statement
                .query_map([since], |row| {
                    Ok(UnsignedWipeOrder {
                        account_id: row.get(0)?,
                        display_name: row.get(1)?,
                        device_id: row.get(2)?,
                        label: row.get(3)?,
                        ordered_at: row.get(4)?,
                    })
                })
                .map_err(storage_error)?
                .collect::<Result<Vec<_>, _>>()
                .map_err(storage_error)?
        };
        let unsigned_deletions = {
            let mut statement = connection
                .prepare(
                    "SELECT account_id, display_name, deleted_at FROM deleted_accounts
                     WHERE deleted_by = 'admin' AND statement IS NULL AND deleted_at > ?1
                     ORDER BY deleted_at, account_id",
                )
                .map_err(storage_error)?;
            statement
                .query_map([since], |row| {
                    Ok(UnsignedDeletion {
                        account_id: row.get(0)?,
                        display_name: row.get(1)?,
                        deleted_at: row.get(2)?,
                    })
                })
                .map_err(storage_error)?
                .collect::<Result<Vec<_>, _>>()
                .map_err(storage_error)?
        };
        Ok(WipeOrdersResponse {
            unsigned,
            unsigned_deletions,
        })
    }

    /// `PUT /v1/server-admin/accounts/{a}/devices/{d}/wipe/order`, by the server admin: its signature
    /// on an order it made. `Ok((order, true))` when this call signed it (the signal goes again);
    /// a signed one answers as it is.
    pub fn sign_admin_wipe_order(
        &self,
        admin_account_id: &str,
        account_id: &str,
        device_id: &str,
        order: &Value,
    ) -> Result<(DeviceWipeOrder, bool), BrokerError> {
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        let by: Option<String> = super::wipes::wipe_by_on(&transaction, account_id, device_id)?;
        if by.as_deref() != Some(WipeBy::Admin.name()) {
            return Err(BrokerError::DeviceNotFound);
        }
        let signed = checked_order_on(&transaction, order, account_id, device_id, WipeBy::Admin, admin_account_id)?;
        let newly = keep_order_on(&transaction, account_id, device_id, &signed)?;
        let answer = super::wipes::order_on(&transaction, account_id, device_id)?.ok_or(BrokerError::DeviceNotFound)?;
        transaction.commit().map_err(storage_error)?;
        Ok((answer, newly))
    }

    /// `PUT /v1/server-admin/accounts/{a}/statement`, by the server admin: its signature on a deletion
    /// it made. A signed one stays as it is.
    pub fn sign_admin_deletion(
        &self,
        admin_account_id: &str,
        account_id: &str,
        statement: &Value,
    ) -> Result<(), BrokerError> {
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        let by: Option<Option<String>> = transaction
            .query_row(
                "SELECT deleted_by FROM deleted_accounts WHERE account_id = ?1",
                [account_id],
                |row| row.get(0),
            )
            .optional()
            .map_err(storage_error)?;
        if by.flatten().as_deref() != Some(WipeBy::Admin.name()) {
            return Err(BrokerError::AccountNotFound);
        }
        let signed = checked_statement_on(&transaction, statement, account_id, WipeBy::Admin, admin_account_id)?;
        transaction
            .execute(
                "UPDATE deleted_accounts SET statement = ?2 WHERE account_id = ?1 AND statement IS NULL",
                params![account_id, signed.to_string()],
            )
            .map_err(storage_error)?;
        transaction.commit().map_err(storage_error)?;
        Ok(())
    }
}
