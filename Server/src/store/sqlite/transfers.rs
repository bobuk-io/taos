//! docs/protocol.md "Account transfer v2" (schema 46): the rendezvous through which a device that has
//! the account (A) hands it to a new device (N). A opens it (signed), N joins it unsigned with a
//! one-time key, A leaves the account's payload sealed to that key, and N fetches it once with the
//! token whose hash it gave at the join. The broker never sees the secret the two share: it checks
//! shapes, who reads and writes, the order of the steps and the ten minutes, and forgets every key,
//! proof, hash and ciphertext once the rendezvous is delivered or cancelled.

use rusqlite::{Connection, OptionalExtension, params};
use serde::{Deserialize, Serialize};

use super::{Broker, BrokerError, encode_b64, random_bytes, storage_error};
use crate::crypto::{decode_b64, sha256_hex};

/// How long a rendezvous answers: the ten minutes of a transfer payload.
pub const TRANSFER_LIFETIME_MS: i64 = 600_000;
/// How long an ended rendezvous is still known (as expired) before it is deleted.
const TRANSFER_KEPT_AFTER_END_MS: i64 = 3_600_000;
/// Wrong fetch tokens after which the rendezvous is cancelled.
const TRANSFER_WRONG_TOKENS: i64 = 5;
/// The largest sealed payload, decoded.
const TRANSFER_SEALED_MAX_BYTES: usize = 256 * 1024;
/// A nonce and a tag: anything shorter cannot be a sealed payload.
const TRANSFER_SEALED_MIN_BYTES: usize = 12 + 16;
const TRANSFER_LABEL_MAX_CHARS: usize = 64;

/// What the routes refuse, each with its fixed machine-readable string.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TransferError {
    NotFound,
    Expired,
    Cancelled,
    Delivered,
    Taken,
    NotJoined,
    Sealed,
    TokenInvalid,
}

impl TransferError {
    pub fn code(self) -> &'static str {
        match self {
            Self::NotFound => "transfer_not_found",
            Self::Expired => "transfer_expired",
            Self::Cancelled => "transfer_cancelled",
            Self::Delivered => "transfer_delivered",
            Self::Taken => "transfer_taken",
            Self::NotJoined => "transfer_not_joined",
            Self::Sealed => "transfer_sealed",
            Self::TokenInvalid => "transfer_token_invalid",
        }
    }
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct TransferOpened {
    pub transfer_id: String,
    pub expires_at: i64,
}

#[derive(Debug, Clone, Deserialize)]
pub struct TransferJoin {
    pub public_key: String,
    pub label: String,
    pub fetch_token_hash: String,
    pub proof: String,
}

#[derive(Debug, Clone, Deserialize)]
pub struct TransferSeal {
    pub sealed: String,
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct TransferJoiner {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub public_key: Option<String>,
    pub label: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub proof: Option<String>,
    pub joined_at: i64,
}

/// `GET /v1/transfers/{id}`, for the device that opened it.
#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct TransferStatus {
    pub transfer_id: String,
    pub expires_at: i64,
    pub state: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub joiner: Option<TransferJoiner>,
}

/// `GET /v1/transfers/{id}/payload`: `joined` while A has not sealed, then `sealed` with it, once.
#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct TransferPayload {
    pub state: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub sealed: Option<String>,
}

struct Row {
    account_id: String,
    device_id: String,
    expires_at: i64,
    state: String,
    joiner_public_key: Option<String>,
    joiner_label: Option<String>,
    joiner_proof: Option<String>,
    fetch_token_hash: Option<String>,
    joined_at: Option<i64>,
    sealed: Option<String>,
    wrong_tokens: i64,
}

fn row_on(connection: &Connection, transfer_id: &str) -> Result<Option<Row>, BrokerError> {
    connection
        .query_row(
            "SELECT account_id, device_id, expires_at, state, joiner_public_key, joiner_label,
                    joiner_proof, fetch_token_hash, joined_at, sealed, wrong_tokens
             FROM account_transfers WHERE transfer_id = ?1",
            params![transfer_id],
            |row| {
                Ok(Row {
                    account_id: row.get(0)?,
                    device_id: row.get(1)?,
                    expires_at: row.get(2)?,
                    state: row.get(3)?,
                    joiner_public_key: row.get(4)?,
                    joiner_label: row.get(5)?,
                    joiner_proof: row.get(6)?,
                    fetch_token_hash: row.get(7)?,
                    joined_at: row.get(8)?,
                    sealed: row.get(9)?,
                    wrong_tokens: row.get(10)?,
                })
            },
        )
        .optional()
        .map_err(storage_error)
}

/// The row, if it still answers: unknown — `404`, past its ten minutes — `410 transfer_expired`.
fn live_row_on(connection: &Connection, transfer_id: &str, now: i64) -> Result<Row, BrokerError> {
    let row = row_on(connection, transfer_id)?.ok_or(BrokerError::Transfer(TransferError::NotFound))?;
    if now >= row.expires_at {
        return Err(BrokerError::Transfer(TransferError::Expired));
    }
    Ok(row)
}

/// The row of the device that opened it; anyone else's request is told it is not there.
fn own_row_on(
    connection: &Connection,
    transfer_id: &str,
    account_id: &str,
    device_id: &str,
    now: i64,
) -> Result<Row, BrokerError> {
    match row_on(connection, transfer_id)? {
        Some(row) if row.account_id == account_id && row.device_id == device_id => {
            if now >= row.expires_at {
                return Err(BrokerError::Transfer(TransferError::Expired));
            }
            Ok(row)
        }
        _ => Err(BrokerError::Transfer(TransferError::NotFound)),
    }
}

/// The ended states every route but the status answers with `410`.
fn ended(state: &str) -> Option<TransferError> {
    match state {
        "cancelled" => Some(TransferError::Cancelled),
        "delivered" => Some(TransferError::Delivered),
        _ => None,
    }
}

/// Cancels the rendezvous and drops everything N or A sent to it.
fn cancel_on(connection: &Connection, transfer_id: &str) -> Result<(), BrokerError> {
    connection
        .execute(
            "UPDATE account_transfers SET state = 'cancelled', joiner_public_key = NULL, joiner_proof = NULL,
                fetch_token_hash = NULL, sealed = NULL
             WHERE transfer_id = ?1",
            params![transfer_id],
        )
        .map_err(storage_error)?;
    Ok(())
}

fn sweep_on(connection: &Connection, now: i64) -> Result<(), BrokerError> {
    connection
        .execute(
            "DELETE FROM account_transfers WHERE expires_at < ?1",
            params![now - TRANSFER_KEPT_AFTER_END_MS],
        )
        .map_err(storage_error)?;
    Ok(())
}

fn is_32_bytes(value: &str) -> bool {
    decode_b64(value).map(|bytes| bytes.len()).ok() == Some(32)
}

fn check_join(join: &TransferJoin) -> Result<(), BrokerError> {
    let invalid = |what: &str| Err(BrokerError::InvalidInput(what.to_string()));
    if !is_32_bytes(&join.public_key) {
        return invalid("public_key must be 32 bytes, base64url");
    }
    let characters = join.label.chars().count();
    if characters == 0 || characters > TRANSFER_LABEL_MAX_CHARS || join.label.chars().any(char::is_control) {
        return invalid("label must be 1-64 characters, none of them a control character");
    }
    if join.fetch_token_hash.len() != 64
        || !join.fetch_token_hash.bytes().all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
    {
        return invalid("fetch_token_hash must be a lowercase hex SHA-256");
    }
    if !is_32_bytes(&join.proof) {
        return invalid("proof must be 32 bytes, base64url");
    }
    Ok(())
}

fn constant_time_eq(left: &[u8], right: &[u8]) -> bool {
    left.len() == right.len() && left.iter().zip(right).fold(0_u8, |acc, (a, b)| acc | (a ^ b)) == 0
}

impl Broker {
    /// `POST /v1/transfers`: a new rendezvous for the signing device, which cancels the device's
    /// earlier one still waiting, joined or sealed. Ended rendezvous an hour past their end go.
    pub fn open_transfer(&self, account_id: &str, device_id: &str) -> Result<TransferOpened, BrokerError> {
        let now = crate::clock::unix_millis();
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        sweep_on(&transaction, now)?;
        let earlier: Vec<String> = {
            let mut statement = transaction
                .prepare(
                    "SELECT transfer_id FROM account_transfers
                     WHERE account_id = ?1 AND device_id = ?2 AND state IN ('waiting', 'joined', 'sealed')",
                )
                .map_err(storage_error)?;
            statement
                .query_map(params![account_id, device_id], |row| row.get(0))
                .map_err(storage_error)?
                .collect::<Result<_, _>>()
                .map_err(storage_error)?
        };
        for transfer_id in earlier {
            cancel_on(&transaction, &transfer_id)?;
        }
        let transfer_id = encode_b64(&random_bytes(&ring::rand::SystemRandom::new(), 16)?);
        let expires_at = now + TRANSFER_LIFETIME_MS;
        transaction
            .execute(
                "INSERT INTO account_transfers (transfer_id, account_id, device_id, created_at, expires_at, state)
                 VALUES (?1, ?2, ?3, ?4, ?5, 'waiting')",
                params![transfer_id, account_id, device_id, now, expires_at],
            )
            .map_err(storage_error)?;
        transaction.commit().map_err(storage_error)?;
        Ok(TransferOpened { transfer_id, expires_at })
    }

    /// `GET /v1/transfers/{id}`, for the device that opened it.
    pub fn transfer_status(&self, account_id: &str, device_id: &str, transfer_id: &str) -> Result<TransferStatus, BrokerError> {
        let now = crate::clock::unix_millis();
        let connection = self.connection();
        let row = own_row_on(&connection, transfer_id, account_id, device_id, now)?;
        let joiner = match (row.joiner_label, row.joined_at) {
            (Some(label), Some(joined_at)) => Some(TransferJoiner {
                public_key: row.joiner_public_key,
                label,
                proof: row.joiner_proof,
                joined_at,
            }),
            _ => None,
        };
        Ok(TransferStatus {
            transfer_id: transfer_id.to_string(),
            expires_at: row.expires_at,
            state: row.state,
            joiner,
        })
    }

    /// `POST /v1/transfers/{id}/join`, unsigned: the first join wins; the same join again is taken
    /// as a retry.
    pub fn join_transfer(&self, transfer_id: &str, join: TransferJoin) -> Result<TransferOpened, BrokerError> {
        check_join(&join)?;
        let now = crate::clock::unix_millis();
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        let row = live_row_on(&transaction, transfer_id, now)?;
        if let Some(error) = ended(&row.state) {
            return Err(BrokerError::Transfer(error));
        }
        if row.state != "waiting" {
            let same = row.joiner_public_key.as_deref() == Some(join.public_key.as_str())
                && row.joiner_label.as_deref() == Some(join.label.as_str())
                && row.joiner_proof.as_deref() == Some(join.proof.as_str())
                && row.fetch_token_hash.as_deref() == Some(join.fetch_token_hash.as_str());
            if !same {
                return Err(BrokerError::Transfer(TransferError::Taken));
            }
        } else {
            transaction
                .execute(
                    "UPDATE account_transfers SET state = 'joined', joiner_public_key = ?2, joiner_label = ?3,
                        joiner_proof = ?4, fetch_token_hash = ?5, joined_at = ?6
                     WHERE transfer_id = ?1",
                    params![transfer_id, join.public_key, join.label, join.proof, join.fetch_token_hash, now],
                )
                .map_err(storage_error)?;
        }
        transaction.commit().map_err(storage_error)?;
        Ok(TransferOpened { transfer_id: transfer_id.to_string(), expires_at: row.expires_at })
    }

    /// `PUT /v1/transfers/{id}/payload`, by the device that opened it, after a join; the same
    /// payload again is a retry.
    pub fn seal_transfer(
        &self,
        account_id: &str,
        device_id: &str,
        transfer_id: &str,
        seal: TransferSeal,
    ) -> Result<(), BrokerError> {
        let size = decode_b64(&seal.sealed)
            .map_err(|_| BrokerError::InvalidInput("sealed must be base64url".to_string()))?
            .len();
        if !(TRANSFER_SEALED_MIN_BYTES < size && size <= TRANSFER_SEALED_MAX_BYTES) {
            return Err(BrokerError::InvalidInput(
                "sealed must be a nonce, a ciphertext and its tag, at most 256 KiB".to_string(),
            ));
        }
        let now = crate::clock::unix_millis();
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        let row = own_row_on(&transaction, transfer_id, account_id, device_id, now)?;
        if let Some(error) = ended(&row.state) {
            return Err(BrokerError::Transfer(error));
        }
        match row.state.as_str() {
            "waiting" => return Err(BrokerError::Transfer(TransferError::NotJoined)),
            "sealed" if row.sealed.as_deref() == Some(seal.sealed.as_str()) => {}
            "sealed" => return Err(BrokerError::Transfer(TransferError::Sealed)),
            _ => {
                transaction
                    .execute(
                        "UPDATE account_transfers SET state = 'sealed', sealed = ?2 WHERE transfer_id = ?1",
                        params![transfer_id, seal.sealed],
                    )
                    .map_err(storage_error)?;
            }
        }
        transaction.commit().map_err(storage_error)
    }

    /// `DELETE /v1/transfers/{id}`, by the device that opened it; again — the same answer. A
    /// delivered one has nothing left to cancel.
    pub fn cancel_transfer(&self, account_id: &str, device_id: &str, transfer_id: &str) -> Result<(), BrokerError> {
        let now = crate::clock::unix_millis();
        let connection = self.connection();
        let row = own_row_on(&connection, transfer_id, account_id, device_id, now)?;
        match row.state.as_str() {
            "delivered" => Err(BrokerError::Transfer(TransferError::Delivered)),
            "cancelled" => Ok(()),
            _ => cancel_on(&connection, transfer_id),
        }
    }

    /// `GET /v1/transfers/{id}/payload?token=`, unsigned: the token's SHA-256 must be the join's.
    /// The sealed payload is given once, and the rendezvous forgets it and N's key as it answers;
    /// the fifth wrong token cancels it.
    pub fn fetch_transfer_payload(&self, transfer_id: &str, token: Option<&str>) -> Result<TransferPayload, BrokerError> {
        let now = crate::clock::unix_millis();
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        let row = live_row_on(&transaction, transfer_id, now)?;
        if let Some(error) = ended(&row.state) {
            return Err(BrokerError::Transfer(error));
        }
        let matches = match (token, row.fetch_token_hash.as_deref()) {
            (Some(token), Some(expected)) => constant_time_eq(sha256_hex(token.as_bytes()).as_bytes(), expected.as_bytes()),
            _ => false,
        };
        if !matches {
            let wrong = row.wrong_tokens + 1;
            if wrong >= TRANSFER_WRONG_TOKENS {
                cancel_on(&transaction, transfer_id)?;
            }
            transaction
                .execute(
                    "UPDATE account_transfers SET wrong_tokens = ?2 WHERE transfer_id = ?1",
                    params![transfer_id, wrong],
                )
                .map_err(storage_error)?;
            transaction.commit().map_err(storage_error)?;
            return Err(BrokerError::Transfer(TransferError::TokenInvalid));
        }
        if row.state != "sealed" {
            return Ok(TransferPayload { state: row.state, sealed: None });
        }
        transaction
            .execute(
                "UPDATE account_transfers SET state = 'delivered', joiner_public_key = NULL, joiner_proof = NULL,
                    fetch_token_hash = NULL, sealed = NULL
                 WHERE transfer_id = ?1",
                params![transfer_id],
            )
            .map_err(storage_error)?;
        transaction.commit().map_err(storage_error)?;
        Ok(TransferPayload { state: "sealed".to_string(), sealed: row.sealed })
    }

    /// Moves the rendezvous `by_ms` into the past.
    #[cfg(test)]
    pub(crate) fn age_transfer_for_test(&self, transfer_id: &str, by_ms: i64) {
        self.connection()
            .execute(
                "UPDATE account_transfers SET created_at = created_at - ?2, expires_at = expires_at - ?2
                 WHERE transfer_id = ?1",
                params![transfer_id, by_ms],
            )
            .unwrap();
    }

    #[cfg(test)]
    pub(crate) fn transfer_rows_for_test(&self) -> i64 {
        self.connection()
            .query_row("SELECT COUNT(*) FROM account_transfers", [], |row| row.get(0))
            .unwrap()
    }
}
