//! docs/protocol.md "Signing out" (schema 49): a device takes itself off its account. Its row and
//! everything that hangs on it go; the `device_sign_outs` row stays for good, so the device id stays
//! refused (`403 device_signed_out`), a replayed request finds nothing to do, and the device can send
//! the sign-out again when the answer was lost.

use rusqlite::{Connection, OptionalExtension, params};

use super::request_keys::{DeviceBinding, device_binding_on};
use super::{Broker, BrokerError, Removal, queries, storage_error};

/// The binding of a device that signed itself out; `None` for any other. Its key is the one the
/// sign-out sent again verifies under; its generation is of no use any more.
pub(super) fn signed_out_binding_on(
    connection: &Connection,
    account_id: &str,
    device_id: &str,
) -> Result<Option<DeviceBinding>, BrokerError> {
    connection
        .query_row(
            "SELECT request_public_key FROM device_sign_outs WHERE account_id = ?1 AND device_id = ?2",
            params![account_id, device_id],
            |row| {
                Ok(DeviceBinding {
                    request_public_key: row.get(0)?,
                    key_generation: 0,
                })
            },
        )
        .optional()
        .map_err(storage_error)
}

/// The body of a sign-out: `{}`, or `{"last_device": true}` from a client that warned its person.
pub fn says_last_device(body: &[u8]) -> Result<bool, BrokerError> {
    if body.iter().all(u8::is_ascii_whitespace) {
        return Ok(false);
    }
    let body: serde_json::Map<String, serde_json::Value> = serde_json::from_slice(body)
        .map_err(|error| BrokerError::InvalidInput(error.to_string()))?;
    match body.get("last_device") {
        None => Ok(false),
        Some(serde_json::Value::Bool(says)) => Ok(*says),
        Some(_) => Err(BrokerError::InvalidInput(
            "last_device must be true or false".to_string(),
        )),
    }
}

impl Broker {
    /// `POST /v1/devices/{device_id}/sign-out`, for a request the device signed with its own request
    /// key. `Ok(Some(removal))`: this call signed it out, and its sockets and calls are to end;
    /// `Ok(None)`: it had signed out before.
    pub fn sign_out_device(
        &self,
        account_id: &str,
        device_id: &str,
        says_last_device: bool,
    ) -> Result<Option<Removal>, BrokerError> {
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        if signed_out_binding_on(&transaction, account_id, device_id)?.is_some() {
            return Ok(None);
        }
        if super::wipes::is_server_trusted(&transaction, account_id)? {
            return Err(BrokerError::InvalidInput(
                "the device of a server-trusted bot cannot sign out".to_string(),
            ));
        }
        // Ordered between the signature's check and this transaction: the order goes first.
        if let Some((by, order)) =
            super::wipes::wipe_refusal_on(&transaction, account_id, device_id)?
        {
            return Err(BrokerError::DeviceWiped(by, order.map(Box::new)));
        }
        // Without a key of its own, any device of the account could have signed this.
        let binding = device_binding_on(&transaction, account_id, device_id)?
            .ok_or(BrokerError::DeviceKeyRequired)?;
        let others_left: bool = transaction
            .query_row(
                "SELECT EXISTS (SELECT 1 FROM devices
                                WHERE account_id = ?1 AND device_id <> ?2 AND active = 1)",
                params![account_id, device_id],
                |row| row.get(0),
            )
            .map_err(storage_error)?;
        if !others_left {
            if let Some(name) = self.configured_name(account_id) {
                return Err(BrokerError::InvalidInput(format!(
                    "this account is {name} and this is its only device"
                )));
            }
            if !says_last_device {
                return Err(BrokerError::LastDevice);
            }
        }
        let now = crate::clock::unix_millis();
        // docs/protocol.md "Key rotation": as after a removal, the keys are due when another active
        // device is left, so whoever copied them from this one cannot come back with them.
        super::rotation::mark_rotation_due_on(&transaction, account_id, device_id, now)?;
        if others_left {
            let label =
                super::system_messages::device_label_on(&transaction, account_id, device_id)?;
            super::system_messages::post_system_on(
                &transaction,
                account_id,
                "device.signed_out",
                super::system_messages::Severity::Security,
                super::system_messages::device_params(device_id, label),
                None,
            )?;
        }
        transaction
            .execute(
                "INSERT INTO device_sign_outs (account_id, device_id, request_public_key, signed_out_at)
                 VALUES (?1, ?2, ?3, ?4)",
                params![account_id, device_id, binding.request_public_key, now],
            )
            .map_err(storage_error)?;
        // The push and VoIP tokens, the key package and an open transfer go with the row.
        for statement in [
            queries::DELETE_DEVICE_DELIVERIES,
            queries::DELETE_DEVICE_NONCES,
            queries::DELETE_DEVICE,
        ] {
            transaction
                .execute(statement, params![account_id, device_id])
                .map_err(storage_error)?;
        }
        transaction.commit().map_err(storage_error)?;
        Ok(Some(Removal {
            account_id: account_id.to_string(),
            device_id: Some(device_id.to_string()),
        }))
    }
}
