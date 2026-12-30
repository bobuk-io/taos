//! docs/protocol.md "Blocking" (schema 27): the accounts an account blocks. While A blocks B, every
//! request by which B reaches A is refused with `403 blocked` before anything is stored; what
//! already happened stays.

use rusqlite::{Connection, OptionalExtension, params};

use super::{Broker, BrokerError, ensure_account_exists, storage_error, subscription_key};
use crate::protocol::{AccountBlock, AccountUnblocked};

/// Whether `blocker` blocks `blocked`.
pub(super) fn blocks_on(
    connection: &Connection,
    blocker: &str,
    blocked: &str,
) -> Result<bool, BrokerError> {
    if blocker == blocked {
        return Ok(false);
    }
    Ok(connection
        .query_row(
            "SELECT 1 FROM account_blocks WHERE blocker_account_id = ?1 AND blocked_account_id = ?2",
            params![blocker, blocked],
            |_| Ok(()),
        )
        .optional()
        .map_err(storage_error)?
        .is_some())
}

/// `403 blocked` when `recipient` blocks `sender`: the check every route of "Blocking" makes, after
/// the signature and before the subscription check. An account never blocks itself.
pub(super) fn ensure_not_blocked(
    connection: &Connection,
    recipient: &str,
    sender: &str,
) -> Result<(), BrokerError> {
    if blocks_on(connection, recipient, sender)? {
        return Err(BrokerError::Blocked);
    }
    Ok(())
}

/// What every route by which `sender` reaches `recipient` checks after the signature: `403
/// account_frozen` when the server admin froze the recipient (docs/protocol.md "Frozen accounts"),
/// then `403 blocked` when it blocks the sender.
pub(super) fn ensure_reachable(
    connection: &Connection,
    recipient: &str,
    sender: &str,
) -> Result<(), BrokerError> {
    if recipient != sender {
        super::freeze::ensure_not_frozen(connection, recipient)?;
    }
    ensure_not_blocked(connection, recipient, sender)
}

impl Broker {
    /// Whether `sender` could write to `recipient` in their direct chat right now, for the actions of a
    /// push (docs/protocol.md "What a push carries"): an accepted subscription and no block. A read
    /// that fails is a no.
    pub fn may_write_to(&self, sender: &str, recipient: &str) -> bool {
        let connection = self.connection();
        super::has_accepted_subscription(&connection, sender, recipient).unwrap_or(false)
            && ensure_reachable(&connection, recipient, sender).is_ok()
    }

    /// `GET /v1/blocks`: the account's list, newest first.
    pub fn blocks(&self, account_id: &str) -> Result<Vec<AccountBlock>, BrokerError> {
        let connection = self.connection();
        let mut statement = connection
            .prepare(
                "SELECT blocked_account_id, blocked_at FROM account_blocks
                 WHERE blocker_account_id = ?1
                 ORDER BY blocked_at DESC, blocked_account_id",
            )
            .map_err(storage_error)?;
        statement
            .query_map([account_id], |row| {
                Ok(AccountBlock {
                    account_id: row.get(0)?,
                    blocked_at: row.get(1)?,
                })
            })
            .map_err(storage_error)?
            .collect::<Result<Vec<_>, _>>()
            .map_err(storage_error)
    }

    /// `PUT /v1/blocks/{account_id}`: idempotent, keeps the first `blocked_at`. A contact request
    /// from the blocked account still pending for the blocker goes with it.
    pub fn block_account(&self, blocker: &str, blocked: &str) -> Result<AccountBlock, BrokerError> {
        if blocker == blocked {
            return Err(BrokerError::InvalidInput(
                "an account cannot block itself".to_string(),
            ));
        }
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        ensure_account_exists(&transaction, blocked)?;
        let now = crate::clock::unix_millis();
        transaction
            .execute(
                "INSERT INTO account_blocks (blocker_account_id, blocked_account_id, blocked_at)
                 VALUES (?1, ?2, ?3)
                 ON CONFLICT (blocker_account_id, blocked_account_id) DO NOTHING",
                params![blocker, blocked, now],
            )
            .map_err(storage_error)?;
        let (account_a, account_b) = subscription_key(blocker, blocked);
        transaction
            .execute(
                "DELETE FROM subscriptions
                 WHERE account_a = ?1 AND account_b = ?2 AND state = 'requested'
                   AND requested_by = ?3",
                params![account_a, account_b, blocked],
            )
            .map_err(storage_error)?;
        let blocked_at: i64 = transaction
            .query_row(
                "SELECT blocked_at FROM account_blocks
                 WHERE blocker_account_id = ?1 AND blocked_account_id = ?2",
                params![blocker, blocked],
                |row| row.get(0),
            )
            .map_err(storage_error)?;
        transaction.commit().map_err(storage_error)?;
        Ok(AccountBlock {
            account_id: blocked.to_string(),
            blocked_at,
        })
    }

    /// `DELETE /v1/blocks/{account_id}`: `unblocked` is false when it was not blocked.
    pub fn unblock_account(
        &self,
        blocker: &str,
        blocked: &str,
    ) -> Result<AccountUnblocked, BrokerError> {
        let removed = self
            .connection()
            .execute(
                "DELETE FROM account_blocks WHERE blocker_account_id = ?1 AND blocked_account_id = ?2",
                params![blocker, blocked],
            )
            .map_err(storage_error)?;
        Ok(AccountUnblocked {
            account_id: blocked.to_string(),
            unblocked: removed > 0,
        })
    }

    /// Whether `blocker` blocks `blocked`, for checks the HTTP layer makes itself.
    pub fn is_blocked(&self, blocker: &str, blocked: &str) -> Result<bool, BrokerError> {
        blocks_on(&self.connection(), blocker, blocked)
    }
}
