//! docs/protocol.md "Frozen accounts" (schema 29): the server admin switches an account off. While it
//! is frozen the broker refuses whatever its devices sign but the read of the freeze itself, refuses
//! whatever would reach it (`403 account_frozen`, nothing stored), pushes nothing to its devices and
//! lets the contact bundles it issued stand for nothing; its history, files and contacts stay.
//! Unfreezing gives everything back as it was: nothing refused meanwhile is replayed.

use rusqlite::{Connection, OptionalExtension, params};

use super::{Broker, BrokerError, ensure_account_exists, storage_error};
use crate::protocol::AccountFreeze;

/// The one request a frozen account may still sign: reading its own freeze, so its client can say
/// why nothing works.
pub const FREEZE_STATUS_PATH: &str = "/v1/accounts/me/freeze";

/// When `account_id` was frozen; `None` while it is not (or does not exist).
pub(super) fn frozen_at_on(
    connection: &Connection,
    account_id: &str,
) -> Result<Option<i64>, BrokerError> {
    Ok(connection
        .query_row(
            "SELECT frozen_at FROM accounts WHERE account_id = ?1",
            [account_id],
            |row| row.get::<_, Option<i64>>(0),
        )
        .optional()
        .map_err(storage_error)?
        .flatten())
}

/// `403 account_frozen` (naming the account) when the server admin froze `account_id`.
pub(super) fn ensure_not_frozen(connection: &Connection, account_id: &str) -> Result<(), BrokerError> {
    if frozen_at_on(connection, account_id)?.is_some() {
        return Err(BrokerError::AccountFrozen(account_id.to_string()));
    }
    Ok(())
}

fn freeze_of(account_id: &str, frozen_at: Option<i64>) -> AccountFreeze {
    AccountFreeze {
        account_id: account_id.to_string(),
        frozen: frozen_at.is_some(),
        frozen_at,
    }
}

impl Broker {
    /// `GET /v1/accounts/me/freeze`, and what the admin's routes answer.
    pub fn account_freeze(&self, account_id: &str) -> Result<AccountFreeze, BrokerError> {
        let connection = self.connection();
        ensure_account_exists(&connection, account_id)?;
        Ok(freeze_of(account_id, frozen_at_on(&connection, account_id)?))
    }

    /// Whether the server admin froze `account_id`, for checks the HTTP layer makes itself.
    pub fn is_frozen(&self, account_id: &str) -> Result<bool, BrokerError> {
        Ok(frozen_at_on(&self.connection(), account_id)?.is_some())
    }

    /// `account.freeze`: `by` is the admin's account, `None` for the operator's token. Freezing
    /// again keeps the first `frozen_at`; the bool says whether this call froze it.
    pub fn freeze_account(
        &self,
        account_id: &str,
        by: Option<&str>,
    ) -> Result<(AccountFreeze, bool), BrokerError> {
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        let result =
            self.freeze_account_on(&transaction, account_id, by, crate::clock::unix_millis())?;
        transaction.commit().map_err(storage_error)?;
        Ok(result)
    }

    /// `account.unfreeze`; the bool says whether the account was frozen.
    pub fn unfreeze_account(&self, account_id: &str) -> Result<(AccountFreeze, bool), BrokerError> {
        unfreeze_account_on(&self.connection(), account_id)
    }

    pub(super) fn freeze_account_on(
        &self,
        connection: &Connection,
        account_id: &str,
        by: Option<&str>,
        now: i64,
    ) -> Result<(AccountFreeze, bool), BrokerError> {
        ensure_account_exists(connection, account_id)?;
        for (name, configured) in [
            (
                "the server admin (TAO_ADMIN_ACCOUNT_ID)",
                self.admin_account_id.as_deref(),
            ),
            (
                "the file vault (TAO_FILE_VAULT_ACCOUNT_ID)",
                self.file_vault_account_id.as_deref(),
            ),
        ] {
            if configured == Some(account_id) {
                return Err(BrokerError::InvalidInput(format!(
                    "this account is {name} and cannot be frozen"
                )));
            }
        }
        let server_trusted = connection
            .query_row("SELECT 1 FROM bots WHERE account_id = ?1", [account_id], |_| Ok(()))
            .optional()
            .map_err(storage_error)?
            .is_some();
        if server_trusted {
            return Err(BrokerError::InvalidInput(
                "a server-trusted bot cannot be frozen".to_string(),
            ));
        }
        let frozen = connection
            .execute(
                "UPDATE accounts SET frozen_at = ?2, frozen_by = ?3
                 WHERE account_id = ?1 AND frozen_at IS NULL",
                params![account_id, now, by],
            )
            .map_err(storage_error)?
            > 0;
        Ok((freeze_of(account_id, frozen_at_on(connection, account_id)?), frozen))
    }
}

pub(super) fn unfreeze_account_on(
    connection: &Connection,
    account_id: &str,
) -> Result<(AccountFreeze, bool), BrokerError> {
    ensure_account_exists(connection, account_id)?;
    let unfrozen = connection
        .execute(
            "UPDATE accounts SET frozen_at = NULL, frozen_by = NULL
             WHERE account_id = ?1 AND frozen_at IS NOT NULL",
            [account_id],
        )
        .map_err(storage_error)?
        > 0;
    Ok((freeze_of(account_id, None), unfrozen))
}
