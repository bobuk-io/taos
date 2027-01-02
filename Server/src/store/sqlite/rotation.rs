//! docs/protocol.md "Key rotation and device keys" (schema 32): an account reissues its keys with a
//! record signed by the key it replaces and by the new one; its records are its key chain. Each
//! device registers a key of its own, certified by the account; a rotation leaves one package per
//! other device, sealed to that device's key, which the device fetches with the key it still holds.
//! From a rotation on, a request signed with a retired key is `401 key_rotated` (but the package
//! fetch), and an envelope verifies under a retired key only when it was sent before that key was
//! retired and the broker stored the rotation less than a day ago ("Retired keys"). A wipe order or the admin's removal of a device makes the account's keys due, and until
//! they are reissued no new device joins the account.

use rusqlite::{Connection, OptionalExtension, params};

use super::{
    Broker, BrokerError, account_on, account_public_on, device_exists, ensure_active_device,
    storage_error,
};
use crate::crypto::{account_id_from_signing_key, decode_b64, verify_ed25519};
use crate::protocol::{
    AccountPublicResponse, DeviceKey, DeviceKeyResponse, KEY_BUNDLE_V2_VERSION, KeyPackageResponse,
    KeyRotation, KeyRotationRequest, canonical_key_bundle_v2, canonical_key_rotation,
};
use super::request_keys::{device_binding_on, store_device_key_on};

/// The broker refuses a package larger than this (docs/protocol.md "Key rotation").
pub const KEY_PACKAGE_MAX_BYTES: usize = 16 * 1024;
/// The one request a device signed with a retired key may still make.
pub const KEY_PACKAGE_PATH_SUFFIX: &str = "/key-package";

fn verifies(public_key: &str, message: &str, signature: &str) -> bool {
    decode_b64(public_key).is_ok_and(|key| key.len() == 32)
        && verify_ed25519(public_key, message.as_bytes(), signature).is_ok()
}

/// The account's key chain, oldest record first; `[]` for an account that never reissued its keys.
pub(super) fn key_chain_on(connection: &Connection, account_id: &str) -> Result<Vec<KeyRotation>, BrokerError> {
    key_chain_rows(connection, account_id).map_err(storage_error)
}

/// [`key_chain_on`] for a row mapper.
pub(super) fn key_chain_rows(connection: &Connection, account_id: &str) -> rusqlite::Result<Vec<KeyRotation>> {
    let mut statement = connection
        .prepare_cached(
            "SELECT generation, previous_signing_public_key, signing_public_key, encryption_public_key,
                    issued_at, previous_signature, signature
             FROM account_key_rotations WHERE account_id = ?1 ORDER BY generation",
        )?;
    statement
        .query_map([account_id], |row| {
            Ok(KeyRotation {
                generation: row.get(0)?,
                previous_signing_public_key: row.get(1)?,
                signing_public_key: row.get(2)?,
                encryption_public_key: row.get(3)?,
                issued_at: row.get(4)?,
                previous_signature: row.get(5)?,
                signature: row.get(6)?,
            })
        })?
        .collect()
}

/// The account's retired signing keys, each with when it was retired: the key every record
/// replaced, and the `issued_at` of that record.
pub(super) fn retired_signing_keys_on(
    connection: &Connection,
    account_id: &str,
) -> Result<Vec<(String, i64)>, BrokerError> {
    Ok(key_chain_on(connection, account_id)?
        .into_iter()
        .map(|record| (record.previous_signing_public_key, record.issued_at))
        .collect())
}

/// docs/protocol.md "Retired keys": the broker takes an envelope under a retired key for this long
/// after it stored the rotation that retired it, by its own clock.
pub const RETIRED_KEY_SEND_WINDOW_MS: i64 = 24 * 60 * 60 * 1000;

/// The retired signing keys an envelope may still be signed with at `now` (ms): those whose
/// retiring record the broker stored less than [`RETIRED_KEY_SEND_WINDOW_MS`] ago, each with the
/// record's `issued_at` (docs/protocol.md "Retired keys": `created_at` is the broker's clock, not the
/// signer's word).
pub(super) fn envelope_retired_keys_on(
    connection: &Connection,
    account_id: &str,
    now: i64,
) -> Result<Vec<(String, i64)>, BrokerError> {
    let mut statement = connection
        .prepare_cached(
            "SELECT previous_signing_public_key, issued_at FROM account_key_rotations
             WHERE account_id = ?1 AND created_at > ?2 ORDER BY generation",
        )
        .map_err(storage_error)?;
    statement
        .query_map(params![account_id, now - RETIRED_KEY_SEND_WINDOW_MS], |row| Ok((row.get(0)?, row.get(1)?)))
        .map_err(storage_error)?
        .collect::<Result<_, _>>()
        .map_err(storage_error)
}

/// Whether `signing_public_key` is any account's current or retired key past its first: such a key
/// registers nothing (docs/protocol.md "Key rotation", Registration).
pub(super) fn signing_key_in_a_chain_on(connection: &Connection, signing_public_key: &str) -> Result<bool, BrokerError> {
    Ok(connection
        .query_row(
            "SELECT 1 FROM account_key_rotations WHERE signing_public_key = ?1 LIMIT 1",
            [signing_public_key],
            |_| Ok(()),
        )
        .optional()
        .map_err(storage_error)?
        .is_some())
}

pub(super) fn rotation_due_on(connection: &Connection, account_id: &str) -> Result<bool, BrokerError> {
    Ok(connection
        .query_row(
            "SELECT key_rotation_due_at FROM accounts WHERE account_id = ?1",
            [account_id],
            |row| row.get::<_, Option<i64>>(0),
        )
        .optional()
        .map_err(storage_error)?
        .flatten()
        .is_some())
}

/// At most this many ids in a rotation's `leave_out`.
const LEAVE_OUT_MAX: usize = 100;

/// Every other active device of the account (not erased, no wipe order) gets a package or is named
/// in `leave_out`: a rotation never leaves a device behind by silence (docs/protocol.md "Key
/// rotation and device keys"). An id in `leave_out` the account has no active device under is
/// ignored; one that names the signer, a device with a package, or comes twice is refused.
fn ensure_every_device_listed_on(
    connection: &Connection,
    account_id: &str,
    signer_device_id: &str,
    request: &KeyRotationRequest,
) -> Result<(), BrokerError> {
    if request.leave_out.len() > LEAVE_OUT_MAX {
        return Err(BrokerError::InvalidInput(format!(
            "leave_out takes at most {LEAVE_OUT_MAX} device ids"
        )));
    }
    let packaged: std::collections::HashSet<&str> =
        request.packages.iter().map(|package| package.device_id.as_str()).collect();
    let mut left_out = std::collections::HashSet::new();
    for device_id in &request.leave_out {
        if device_id == signer_device_id
            || packaged.contains(device_id.as_str())
            || !left_out.insert(device_id.as_str())
        {
            return Err(BrokerError::InvalidInput(
                "leave_out names the signing device, a device with a package, or a device twice"
                    .to_string(),
            ));
        }
    }
    let mut statement = connection
        .prepare(
            "SELECT device_id FROM devices
             WHERE account_id = ?1 AND device_id <> ?2 AND active = 1
               AND NOT EXISTS (SELECT 1 FROM device_wipes
                               WHERE device_wipes.account_id = devices.account_id
                                 AND device_wipes.device_id = devices.device_id)
             ORDER BY device_id",
        )
        .map_err(storage_error)?;
    let unlisted = statement
        .query_map(params![account_id, signer_device_id], |row| row.get::<_, String>(0))
        .map_err(storage_error)?
        .collect::<Result<Vec<_>, _>>()
        .map_err(storage_error)?
        .into_iter()
        .filter(|device_id| {
            !packaged.contains(device_id.as_str()) && !left_out.contains(device_id.as_str())
        })
        .collect::<Vec<_>>();
    if unlisted.is_empty() {
        Ok(())
    } else {
        Err(BrokerError::KeyRotationDevicesUnlisted(unlisted))
    }
}

/// A wipe order or the admin's removal of `device_id` makes the account's keys due — when another
/// active device of the account is left to reissue them.
pub(super) fn mark_rotation_due_on(
    connection: &Connection,
    account_id: &str,
    device_id: &str,
    now: i64,
) -> Result<(), BrokerError> {
    connection
        .execute(
            "UPDATE accounts SET key_rotation_due_at = COALESCE(key_rotation_due_at, ?3)
             WHERE account_id = ?1
               AND NOT EXISTS (SELECT 1 FROM bots WHERE bots.account_id = ?1)
               AND EXISTS (SELECT 1 FROM devices
                           WHERE devices.account_id = ?1 AND devices.device_id <> ?2 AND devices.active = 1)",
            params![account_id, device_id, now],
        )
        .map_err(storage_error)?;
    Ok(())
}

/// docs/protocol.md "Late devices": the account's devices the last rotation left a package for that
/// have not certified themselves under its keys yet, so the next one may give them a package again.
pub(super) fn late_devices_on(
    connection: &Connection,
    account_id: &str,
) -> Result<std::collections::HashSet<String>, BrokerError> {
    connection
        .prepare(
            "SELECT device.device_id
             FROM device_key_packages AS package
             JOIN accounts AS account ON account.account_id = package.account_id
             JOIN devices AS device
               ON device.account_id = package.account_id AND device.device_id = package.device_id
             WHERE package.account_id = ?1 AND package.key_generation = account.key_generation
               AND device.active = 1 AND COALESCE(device.device_key_generation, -1) <> account.key_generation",
        )
        .map_err(storage_error)?
        .query_map([account_id], |row| row.get(0))
        .map_err(storage_error)?
        .collect::<Result<_, _>>()
        .map_err(storage_error)
}

/// Whether `signature` over `canon` is the account's: under its `current` key, or under a key of
/// `retired` (each with when it was retired) when `sent_at` is not later than that.
pub(super) fn envelope_signed_by(
    current: &str,
    retired: &[(String, i64)],
    canon: &str,
    signature: &str,
    sent_at: i64,
) -> bool {
    verifies(current, canon, signature)
        || retired
            .iter()
            .any(|(key, retired_at)| sent_at <= *retired_at && verifies(key, canon, signature))
}

/// The generation of the account whose retired key signed `canon`, when one did: what makes a
/// request `401 key_rotated` rather than a bad signature.
pub(super) fn signed_by_retired_key_on(
    connection: &Connection,
    account_id: &str,
    canon: &str,
    signature: &str,
) -> Result<bool, BrokerError> {
    Ok(retired_signing_keys_on(connection, account_id)?
        .iter()
        .any(|(key, _)| verifies(key, canon, signature)))
}

pub(super) fn key_generation_on(connection: &Connection, account_id: &str) -> Result<u32, BrokerError> {
    connection
        .query_row("SELECT key_generation FROM accounts WHERE account_id = ?1", [account_id], |row| row.get(0))
        .map_err(storage_error)
}

/// `KeyRotated` with the account's current generation and its chain (docs/protocol.md "Signed
/// orders": a device acts on it only when the chain proves the rotation).
pub(super) fn key_rotated_on(connection: &Connection, account_id: &str) -> BrokerError {
    let chain = match key_chain_on(connection, account_id) {
        Ok(chain) => chain,
        Err(error) => return error,
    };
    match key_generation_on(connection, account_id) {
        Ok(generation) => BrokerError::KeyRotated(generation, Box::new(serde_json::json!(chain))),
        Err(error) => error,
    }
}

fn names_account(signing_public_key: &str, account_id: &str) -> bool {
    account_id_from_signing_key(signing_public_key).is_ok_and(|named| named == account_id)
}

impl Broker {
    /// `PUT /v1/devices/{device_id}/key`, signed by that device.
    pub fn set_device_key(
        &self,
        account_id: &str,
        device_id: &str,
        key: DeviceKey,
    ) -> Result<DeviceKeyResponse, BrokerError> {
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        let account = account_on(&transaction, account_id)?;
        ensure_active_device(&transaction, account_id, device_id)?;
        let generation = key_generation_on(&transaction, account_id)?;
        store_device_key_on(&transaction, account_id, device_id, &account.signing_public_key, generation, &key)?;
        transaction.commit().map_err(storage_error)?;
        Ok(DeviceKeyResponse {
            device_id: device_id.to_string(),
            device_key: key,
        })
    }

    /// `POST /v1/accounts/me/keys/rotate`, signed by `signer_device_id` with the current key: the
    /// account's public data with its new chain, and the account's other devices, whose live sockets
    /// close so they fetch their package.
    pub fn rotate_keys(
        &self,
        account_id: &str,
        signer_device_id: &str,
        request: KeyRotationRequest,
    ) -> Result<(AccountPublicResponse, Vec<String>), BrokerError> {
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        let account = account_on(&transaction, account_id)?;
        let generation = key_generation_on(&transaction, account_id)?;
        let record = &request.rotation;
        if record.generation != generation + 1 || record.previous_signing_public_key != account.signing_public_key {
            return Err(BrokerError::KeyRotationStale);
        }
        let canon = canonical_key_rotation(account_id, record);
        let chain = key_chain_on(&transaction, account_id)?;
        if record.issued_at <= chain.last().map_or(0, |last| last.issued_at)
            || decode_b64(&record.encryption_public_key).map(|bytes| bytes.len()).ok() != Some(32)
        {
            return Err(BrokerError::InvalidInput(
                "the rotation needs a 32-byte encryption key and an issued_at after the last record's".to_string(),
            ));
        }
        verify_ed25519(&record.previous_signing_public_key, canon.as_bytes(), &record.previous_signature)?;
        if !verifies(&record.signing_public_key, &canon, &record.signature) {
            return Err(BrokerError::Crypto(crate::crypto::CryptoError::InvalidSignature));
        }
        let bundle = &request.key_bundle;
        if bundle.version != KEY_BUNDLE_V2_VERSION || bundle.issued_at != record.issued_at {
            return Err(BrokerError::InvalidInput(
                "key_bundle must be version 2 with the rotation's issued_at".to_string(),
            ));
        }
        verify_ed25519(
            &record.signing_public_key,
            canonical_key_bundle_v2(&record.signing_public_key, &record.encryption_public_key, bundle.issued_at)
                .as_bytes(),
            &bundle.signature,
        )?;
        let new_key_id = account_id_from_signing_key(&record.signing_public_key)?;
        let taken = signing_key_in_a_chain_on(&transaction, &record.signing_public_key)?
            || names_account(&record.signing_public_key, account_id)
            || transaction
                .query_row("SELECT 1 FROM accounts WHERE account_id = ?1", [&new_key_id], |_| Ok(()))
                .optional()
                .map_err(storage_error)?
                .is_some()
            || transaction
                .query_row(
                    "SELECT 1 FROM accounts WHERE signing_public_key = ?1",
                    [&record.signing_public_key],
                    |_| Ok(()),
                )
                .optional()
                .map_err(storage_error)?
                .is_some();
        if taken {
            return Err(BrokerError::KeyInUse);
        }
        let mut seen = std::collections::HashSet::new();
        for package in &request.packages {
            if package.device_id == signer_device_id || !seen.insert(package.device_id.as_str()) {
                return Err(BrokerError::InvalidInput(
                    "a package names the signing device or a device twice".to_string(),
                ));
            }
            if package.package.is_empty() || package.package.len() > KEY_PACKAGE_MAX_BYTES {
                return Err(BrokerError::InvalidInput(format!(
                    "a package must be 1 to {KEY_PACKAGE_MAX_BYTES} bytes"
                )));
            }
            // docs/protocol.md "Device request keys": a device with a certificate v2 gets a package
            // only while that certificate is at the current (pre-rotation) generation, or while the
            // package of that generation is still here for it ("Late devices": it was offline and
            // did not take the last keys yet); a v1 one, as before (the transition).
            let active: Option<bool> = transaction
                .query_row(
                    "SELECT active = 1 AND device_public_key IS NOT NULL
                            AND (request_public_key IS NULL OR device_key_generation = ?3
                                 OR EXISTS (SELECT 1 FROM device_key_packages AS waiting
                                            WHERE waiting.account_id = devices.account_id
                                              AND waiting.device_id = devices.device_id
                                              AND waiting.key_generation = ?3))
                     FROM devices WHERE account_id = ?1 AND device_id = ?2",
                    params![account_id, package.device_id, generation],
                    |row| row.get(0),
                )
                .optional()
                .map_err(storage_error)?;
            if active != Some(true) {
                return Err(BrokerError::InvalidInput(format!(
                    "{} is not an active device of the account with a device key at the current key generation",
                    package.device_id
                )));
            }
        }
        ensure_every_device_listed_on(&transaction, account_id, signer_device_id, &request)?;
        // docs/protocol.md "Device request keys": a bound signer recertifies itself under the new keys
        // in the same request, keeping its request key.
        let signer_binding = device_binding_on(&transaction, account_id, signer_device_id)?;
        match (&signer_binding, &request.device_key) {
            (Some(_), None) => {
                return Err(BrokerError::InvalidInput(
                    "a device with a request key sends its device_key under the new keys".to_string(),
                ));
            }
            (Some(binding), Some(key))
                if !key.is_v2() || key.request_public_key.as_deref() != Some(binding.request_public_key.as_str()) =>
            {
                return Err(BrokerError::InvalidInput(
                    "the rotation's device_key keeps the device's request key".to_string(),
                ));
            }
            _ => {}
        }
        let now = crate::clock::unix_millis();
        transaction
            .execute(
                "UPDATE accounts SET signing_public_key = ?2, encryption_public_key = ?3,
                    key_bundle_version = ?4, key_bundle_issued_at = ?5, key_bundle_signature = ?6,
                    key_generation = ?7, key_rotation_due_at = NULL
                 WHERE account_id = ?1",
                params![
                    account_id,
                    record.signing_public_key,
                    record.encryption_public_key,
                    bundle.version,
                    bundle.issued_at,
                    bundle.signature,
                    record.generation,
                ],
            )
            .map_err(storage_error)?;
        transaction
            .execute(
                "INSERT INTO account_key_rotations (account_id, generation, previous_signing_public_key,
                    signing_public_key, encryption_public_key, issued_at, previous_signature, signature, created_at)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
                params![
                    account_id,
                    record.generation,
                    record.previous_signing_public_key,
                    record.signing_public_key,
                    record.encryption_public_key,
                    record.issued_at,
                    record.previous_signature,
                    record.signature,
                    now,
                ],
            )
            .map_err(storage_error)?;
        if let Some(key) = &request.device_key {
            store_device_key_on(
                &transaction,
                account_id,
                signer_device_id,
                &record.signing_public_key,
                record.generation,
                key,
            )?;
        }
        transaction
            .execute("DELETE FROM device_key_packages WHERE account_id = ?1", [account_id])
            .map_err(storage_error)?;
        for package in &request.packages {
            transaction
                .execute(
                    "INSERT INTO device_key_packages (account_id, device_id, key_generation, package, created_at)
                     VALUES (?1, ?2, ?3, ?4, ?5)",
                    params![account_id, package.device_id, record.generation, package.package, now],
                )
                .map_err(storage_error)?;
        }
        let others: Vec<String> = {
            let mut statement = transaction
                .prepare("SELECT device_id FROM devices WHERE account_id = ?1 AND device_id <> ?2")
                .map_err(storage_error)?;
            statement
                .query_map(params![account_id, signer_device_id], |row| row.get(0))
                .map_err(storage_error)?
                .collect::<Result<_, _>>()
                .map_err(storage_error)?
        };
        // docs/protocol.md "System messages": the account's devices hear its keys changed.
        let label = super::system_messages::device_label_on(&transaction, account_id, signer_device_id)?;
        super::system_messages::post_system_on(
            &transaction,
            account_id,
            "keys.rotated",
            super::system_messages::Severity::Security,
            super::system_messages::device_params(signer_device_id, label),
            None,
        )?;
        let account = account_public_on(&transaction, account_id)?;
        transaction.commit().map_err(storage_error)?;
        Ok((account, others))
    }

    /// `GET /v1/devices/{device_id}/key-package`: the package the last rotation left for this
    /// device, `404 key_package_not_found` when it left none.
    pub fn key_package(&self, account_id: &str, device_id: &str) -> Result<KeyPackageResponse, BrokerError> {
        let connection = self.connection();
        if !device_exists(&connection, account_id, device_id)? {
            return Err(BrokerError::DeviceNotFound);
        }
        let generation = key_generation_on(&connection, account_id)?;
        let package: Option<String> = connection
            .query_row(
                "SELECT package FROM device_key_packages
                 WHERE account_id = ?1 AND device_id = ?2 AND key_generation = ?3",
                params![account_id, device_id, generation],
                |row| row.get(0),
            )
            .optional()
            .map_err(storage_error)?;
        let package = package.ok_or(BrokerError::KeyPackageNotFound)?;
        Ok(KeyPackageResponse {
            key_generation: generation,
            package,
            key_chain: key_chain_on(&connection, account_id)?,
        })
    }

    /// Whether the account's keys are due to be reissued.
    pub fn key_rotation_due(&self, account_id: &str) -> Result<bool, BrokerError> {
        rotation_due_on(&self.connection(), account_id)
    }
}
