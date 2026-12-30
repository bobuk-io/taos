//! docs/protocol.md "Default contacts": the operator puts the server's bots into an account's roster
//! without a request. The broker keeps no list — each call is applied at once and is idempotent;
//! nothing is ever taken away, and a contact the person removed, revoked or blocked stays so.

use std::collections::HashSet;

use rusqlite::{Connection, OptionalExtension, params};

use super::{
    Broker, BrokerError, SubscriptionState, account_exists, blocks::blocks_on,
    ensure_account_exists, freeze::frozen_at_on, storage_error, subscription_key, subscription_on,
};
use crate::protocol::{DefaultContact, DefaultContactOutcome, DefaultContactsApplied};

/// How many contacts one call may name.
pub const MAX_DEFAULT_CONTACTS: usize = 100;

/// The owner's roster row for the contact: `None` without one, `Some(true)` for a removal
/// tombstone, `Some(false)` for a live entry.
fn roster_row_on(
    connection: &Connection,
    owner: &str,
    contact: &str,
) -> Result<Option<bool>, BrokerError> {
    connection
        .query_row(
            "SELECT deleted_at IS NOT NULL FROM roster_entries
             WHERE owner_account_id = ?1 AND contact_account_id = ?2",
            params![owner, contact],
            |row| row.get::<_, bool>(0),
        )
        .optional()
        .map_err(storage_error)
}

/// `bot` for an account that declared itself one or is a server-trusted bot, else `person`.
fn contact_kind_on(connection: &Connection, contact: &str) -> Result<&'static str, BrokerError> {
    let is_bot = connection
        .query_row(
            "SELECT 1 FROM accounts WHERE account_id = ?1
               AND (kind = 'bot' OR EXISTS (SELECT 1 FROM bots WHERE account_id = ?1))",
            [contact],
            |_| Ok(()),
        )
        .optional()
        .map_err(storage_error)?
        .is_some();
    Ok(if is_bot { "bot" } else { "person" })
}

/// Makes the subscription between the two accepted unless it already is; a revoked one is left to
/// the caller, which never gets here with one.
fn accept_subscription_on(
    connection: &Connection,
    owner: &str,
    contact: &str,
    now: i64,
) -> Result<(), BrokerError> {
    let (account_a, account_b) = subscription_key(owner, contact);
    match subscription_on(connection, &account_a, &account_b)? {
        Some((_, SubscriptionState::Accepted)) => Ok(()),
        Some(_) => connection
            .execute(
                "UPDATE subscriptions SET state = 'accepted', updated_at = ?3
                 WHERE account_a = ?1 AND account_b = ?2",
                params![account_a, account_b, now],
            )
            .map(|_| ())
            .map_err(storage_error),
        None => connection
            .execute(
                "INSERT INTO subscriptions (account_a, account_b, requested_by, state, updated_at)
                 VALUES (?1, ?2, ?3, 'accepted', ?4)",
                params![account_a, account_b, contact, now],
            )
            .map(|_| ())
            .map_err(storage_error),
    }
}

/// The contact for `owner`, as the operator's list adds it; also how an invitation's creator and the
/// account that registered with it become each other's contacts (docs/protocol.md "Invites").
pub(super) fn apply_one_on(
    connection: &Connection,
    owner: &str,
    contact: &str,
    now: i64,
) -> Result<DefaultContactOutcome, BrokerError> {
    if contact == owner || !account_exists(connection, contact)? {
        return Ok(DefaultContactOutcome::Unknown);
    }
    if frozen_at_on(connection, contact)?.is_some() {
        return Ok(DefaultContactOutcome::Frozen);
    }
    if blocks_on(connection, owner, contact)? || blocks_on(connection, contact, owner)? {
        return Ok(DefaultContactOutcome::Blocked);
    }
    let roster = roster_row_on(connection, owner, contact)?;
    if roster == Some(true) {
        return Ok(DefaultContactOutcome::Removed);
    }
    let (account_a, account_b) = subscription_key(owner, contact);
    if matches!(
        subscription_on(connection, &account_a, &account_b)?,
        Some((_, SubscriptionState::Revoked))
    ) {
        return Ok(DefaultContactOutcome::Revoked);
    }
    accept_subscription_on(connection, owner, contact, now)?;
    if roster.is_some() {
        return Ok(DefaultContactOutcome::Present);
    }
    connection
        .execute(
            "INSERT INTO roster_entries
                (owner_account_id, contact_account_id, display_name, kind, created_at, updated_at)
             VALUES (?1, ?2, NULL, ?3, ?4, ?4)",
            params![owner, contact, contact_kind_on(connection, contact)?, now],
        )
        .map_err(storage_error)?;
    Ok(DefaultContactOutcome::Added)
}

impl Broker {
    /// `PUT /v1/server-admin/accounts/{account_id}/default-contacts`.
    pub fn apply_default_contacts(
        &self,
        account_id: &str,
        account_ids: &[String],
    ) -> Result<DefaultContactsApplied, BrokerError> {
        let mut seen = HashSet::new();
        let wanted: Vec<String> = account_ids
            .iter()
            .map(|id| id.trim().to_string())
            .filter(|id| !id.is_empty() && seen.insert(id.clone()))
            .collect();
        if wanted.len() > MAX_DEFAULT_CONTACTS {
            return Err(BrokerError::InvalidInput(format!(
                "at most {MAX_DEFAULT_CONTACTS} default contacts"
            )));
        }
        let now = crate::clock::unix_millis();
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        ensure_account_exists(&transaction, account_id)?;
        let mut contacts = Vec::with_capacity(wanted.len());
        for contact in wanted {
            let outcome = apply_one_on(&transaction, account_id, &contact, now)?;
            contacts.push(DefaultContact {
                account_id: contact,
                outcome,
            });
        }
        transaction.commit().map_err(storage_error)?;
        Ok(DefaultContactsApplied {
            account_id: account_id.to_string(),
            contacts,
        })
    }
}

#[cfg(test)]
impl Broker {
    /// The stored state of the subscription between two accounts, for tests.
    pub(crate) fn subscription_state_for_test(
        &self,
        left: &str,
        right: &str,
    ) -> Option<SubscriptionState> {
        let (account_a, account_b) = subscription_key(left, right);
        subscription_on(&self.connection(), &account_a, &account_b)
            .unwrap()
            .map(|(_, state)| state)
    }
}
