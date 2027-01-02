//! docs/protocol.md "Remote wipe" (schema 27): the account (from another device) or the server admin
//! orders a device to erase everything TaoS keeps on it. From the order on the device is out of the
//! fan-out (`devices.active = 0`, which every delivery, push, VoIP and call query reads), every
//! request it signs answers `403 device_wiped` but its acknowledgement, and the order row stays for
//! good, so the device id stays refused.

use std::collections::{HashMap, HashSet};

use rusqlite::{Connection, OptionalExtension, params};

use super::{Broker, BrokerError, ensure_account_exists, queries, storage_error};
use crate::protocol::{
    AccountDevice, AccountDevicesResponse, DeviceWipeOrder, DeviceWipeState, WipedDevice,
};

const DAY_MS: i64 = 24 * 60 * 60 * 1000;
/// The signal is sent again once a day until the device acknowledges, for this long; then its push
/// tokens go.
pub const WIPE_SIGNAL_DAYS: i64 = 30;
/// `wiped` lists the wipes acknowledged this recently.
const WIPED_SHOWN_DAYS: i64 = 30;

/// Who ordered a wipe.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WipeBy {
    /// Another device of the same account.
    Account,
    /// The server admin, or the operator's token.
    Admin,
}

impl WipeBy {
    pub fn name(self) -> &'static str {
        match self {
            Self::Account => "account",
            Self::Admin => "admin",
        }
    }
}

/// A wipe whose signal is due: the device to signal, who ordered it, and the signed order with its
/// signer once there is one (docs/protocol.md "Signed orders").
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WipeSignal {
    pub account_id: String,
    pub device_id: String,
    pub by: String,
    pub signed: Option<serde_json::Value>,
}

/// Who ordered the wipe of a device and the signed order, acknowledged or not: such a device stays
/// refused for good (`403 device_wiped`, with the order once signed).
pub(super) fn wipe_refusal_on(
    connection: &Connection,
    account_id: &str,
    device_id: &str,
) -> Result<Option<(String, Option<serde_json::Value>)>, BrokerError> {
    let Some(by) = wipe_by_on(connection, account_id, device_id)? else {
        return Ok(None);
    };
    Ok(Some((by, super::orders::stored_order_on(connection, account_id, device_id)?)))
}

/// Who ordered the wipe of a device, acknowledged or not: such a device stays refused for good.
pub(super) fn wipe_by_on(
    connection: &Connection,
    account_id: &str,
    device_id: &str,
) -> Result<Option<String>, BrokerError> {
    connection
        .query_row(
            "SELECT ordered_by FROM device_wipes
             WHERE account_id = ?1 AND device_id = ?2",
            params![account_id, device_id],
            |row| row.get(0),
        )
        .optional()
        .map_err(storage_error)
}

pub(super) fn order_on(
    connection: &Connection,
    account_id: &str,
    device_id: &str,
) -> Result<Option<DeviceWipeOrder>, BrokerError> {
    connection
        .query_row(
            "SELECT ordered_at, ordered_by, signed_order IS NOT NULL FROM device_wipes
             WHERE account_id = ?1 AND device_id = ?2",
            params![account_id, device_id],
            |row| {
                Ok(DeviceWipeOrder {
                    account_id: account_id.to_string(),
                    device_id: device_id.to_string(),
                    wipe: DeviceWipeState {
                        state: "ordered".to_string(),
                        ordered_at: row.get(0)?,
                        by: row.get(1)?,
                        signed: row.get(2)?,
                    },
                })
            },
        )
        .optional()
        .map_err(storage_error)
}

/// Whether `account_id` is a server-trusted bot: one the broker holds the keys of (`bots`).
pub(super) fn is_server_trusted(
    connection: &Connection,
    account_id: &str,
) -> Result<bool, BrokerError> {
    Ok(connection
        .query_row("SELECT 1 FROM bots WHERE account_id = ?1", [account_id], |_| Ok(()))
        .optional()
        .map_err(storage_error)?
        .is_some())
}

impl Broker {
    /// Whether `account_id` is a server-trusted bot (docs/protocol.md "What a push carries": only
    /// one sends a push picture).
    pub fn is_server_trusted_bot(&self, account_id: &str) -> bool {
        is_server_trusted(&self.connection(), account_id).unwrap_or(false)
    }
}

/// Orders one device's wipe; `Ok((order, true))` when this call made it. `signer` is the device
/// whose request ordered it (`None` for the operator's token), which cannot wipe itself.
fn order_wipe_on(
    connection: &Connection,
    account_id: &str,
    device_id: &str,
    by: WipeBy,
    ordered_by_account_id: Option<&str>,
    signer: Option<(&str, &str)>,
    now: i64,
) -> Result<(DeviceWipeOrder, bool), BrokerError> {
    if signer == Some((account_id, device_id)) {
        return Err(BrokerError::InvalidInput(
            "a device cannot wipe itself".to_string(),
        ));
    }
    if let Some(order) = order_on(connection, account_id, device_id)? {
        return Ok((order, false));
    }
    let label: Option<String> = connection
        .query_row(
            "SELECT label FROM devices WHERE account_id = ?1 AND device_id = ?2",
            params![account_id, device_id],
            |row| row.get(0),
        )
        .optional()
        .map_err(storage_error)?;
    let Some(label) = label else {
        return Err(BrokerError::DeviceNotFound);
    };
    connection
        .execute(
            "INSERT INTO device_wipes (account_id, device_id, label, ordered_at, ordered_by,
                ordered_by_account_id, last_signal_at, acknowledged_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?4, NULL)",
            params![account_id, device_id, label, now, by.name(), ordered_by_account_id],
        )
        .map_err(storage_error)?;
    // Out of the fan-out: no new copies, no pushes, no VoIP, no calls. Its push token stays, to
    // carry the signal.
    connection
        .execute(
            "UPDATE devices SET active = 0, app_lock_exempt = 0 WHERE account_id = ?1 AND device_id = ?2",
            params![account_id, device_id],
        )
        .map_err(storage_error)?;
    connection
        .execute(queries::DROP_PENDING_FOR_DEVICE, params![account_id, device_id])
        .map_err(storage_error)?;
    connection
        .execute(
            "DELETE FROM device_voip_tokens WHERE account_id = ?1 AND device_id = ?2",
            params![account_id, device_id],
        )
        .map_err(storage_error)?;
    // docs/protocol.md "Key rotation": the account's keys are due, so the device is left without them.
    super::rotation::mark_rotation_due_on(connection, account_id, device_id, now)?;
    // docs/protocol.md "System messages": the account hears which device is being erased, and by whom.
    let mut params = super::system_messages::device_params(device_id, Some(label));
    params["by"] = serde_json::Value::String(by.name().to_string());
    super::system_messages::post_system_on(
        connection,
        account_id,
        "device.wiped",
        super::system_messages::Severity::Security,
        params,
        None,
    )?;
    let order = order_on(connection, account_id, device_id)?.ok_or(BrokerError::DeviceNotFound)?;
    Ok((order, true))
}

/// What a device list shows of each device's pending wipe, and the wipes acknowledged lately, per
/// account.
pub(super) fn wipe_states_on(
    connection: &Connection,
    now: i64,
) -> Result<
    (
        HashMap<(String, String), DeviceWipeState>,
        HashMap<String, Vec<WipedDevice>>,
    ),
    BrokerError,
> {
    let mut pending = HashMap::new();
    let mut wiped: HashMap<String, Vec<WipedDevice>> = HashMap::new();
    let mut statement = connection
        .prepare(
            "SELECT account_id, device_id, label, ordered_at, ordered_by, acknowledged_at,
                    signed_order IS NOT NULL
             FROM device_wipes
             WHERE acknowledged_at IS NULL OR acknowledged_at > ?1
             ORDER BY COALESCE(acknowledged_at, ordered_at) DESC, device_id",
        )
        .map_err(storage_error)?;
    let rows = statement
        .query_map([now - WIPED_SHOWN_DAYS * DAY_MS], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, Option<String>>(2)?,
                row.get::<_, i64>(3)?,
                row.get::<_, String>(4)?,
                row.get::<_, Option<i64>>(5)?,
                row.get::<_, bool>(6)?,
            ))
        })
        .map_err(storage_error)?;
    for row in rows {
        let (account_id, device_id, label, ordered_at, by, acknowledged_at, signed) =
            row.map_err(storage_error)?;
        match acknowledged_at {
            None => {
                pending.insert(
                    (account_id, device_id),
                    DeviceWipeState {
                        state: "ordered".to_string(),
                        ordered_at,
                        by,
                        signed,
                    },
                );
            }
            Some(acknowledged_at) => wiped.entry(account_id).or_default().push(WipedDevice {
                device_id,
                label,
                ordered_at,
                acknowledged_at,
                by,
            }),
        }
    }
    Ok((pending, wiped))
}

impl Broker {
    /// `POST /v1/devices/{device_id}/wipe` and the admin's single-device route. `order`, the signed
    /// order of the account's request (docs/protocol.md "Signed orders"), is checked first and kept;
    /// it signs an unsigned order made before. `Ok((order, signal))`: `signal` when this call made
    /// the order or signed it, so its signal goes out (again).
    pub fn order_device_wipe(
        &self,
        account_id: &str,
        device_id: &str,
        by: WipeBy,
        ordered_by_account_id: Option<&str>,
        signer: Option<(&str, &str)>,
        order: Option<&serde_json::Value>,
    ) -> Result<(DeviceWipeOrder, bool), BrokerError> {
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        ensure_account_exists(&transaction, account_id)?;
        if is_server_trusted(&transaction, account_id)? {
            return Err(BrokerError::InvalidInput(
                "the device of a server-trusted bot cannot be wiped".to_string(),
            ));
        }
        if signer == Some((account_id, device_id)) {
            return Err(BrokerError::InvalidInput(
                "a device cannot wipe itself".to_string(),
            ));
        }
        let signed = match order {
            Some(order) => Some(super::orders::checked_order_on(
                &transaction,
                order,
                account_id,
                device_id,
                by,
                ordered_by_account_id.unwrap_or(account_id),
            )?),
            None => None,
        };
        let (_, mut signal) = order_wipe_on(
            &transaction,
            account_id,
            device_id,
            by,
            ordered_by_account_id,
            signer,
            crate::clock::unix_millis(),
        )?;
        if let Some(signed) = &signed {
            // An order the admin made stays the admin's to sign.
            if wipe_by_on(&transaction, account_id, device_id)?.as_deref() == Some(by.name()) {
                signal |= super::orders::keep_order_on(&transaction, account_id, device_id, signed)?;
            }
        }
        let answer = order_on(&transaction, account_id, device_id)?.ok_or(BrokerError::DeviceNotFound)?;
        transaction.commit().map_err(storage_error)?;
        Ok((answer, signal))
    }

    /// `POST /v1/server-admin/accounts/{account_id}/wipe`: every device of the account but the
    /// signing one; each with whether this call ordered it.
    pub fn order_account_wipe(
        &self,
        account_id: &str,
        ordered_by_account_id: Option<&str>,
        signer: Option<(&str, &str)>,
    ) -> Result<Vec<(DeviceWipeOrder, bool)>, BrokerError> {
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        let orders = self.order_account_wipe_on(&transaction, account_id, ordered_by_account_id, signer)?;
        transaction.commit().map_err(storage_error)?;
        Ok(orders)
    }

    pub(super) fn order_account_wipe_on(
        &self,
        connection: &Connection,
        account_id: &str,
        ordered_by_account_id: Option<&str>,
        signer: Option<(&str, &str)>,
    ) -> Result<Vec<(DeviceWipeOrder, bool)>, BrokerError> {
        ensure_account_exists(connection, account_id)?;
        if is_server_trusted(connection, account_id)? {
            return Err(BrokerError::InvalidInput(
                "the device of a server-trusted bot cannot be wiped".to_string(),
            ));
        }
        let device_ids: Vec<String> = {
            let mut statement = connection
                .prepare("SELECT device_id FROM devices WHERE account_id = ?1 ORDER BY device_id")
                .map_err(storage_error)?;
            statement
                .query_map([account_id], |row| row.get(0))
                .map_err(storage_error)?
                .collect::<Result<_, _>>()
                .map_err(storage_error)?
        };
        let now = crate::clock::unix_millis();
        let mut orders = Vec::new();
        for device_id in device_ids {
            if signer == Some((account_id, device_id.as_str())) {
                continue;
            }
            orders.push(order_wipe_on(
                connection,
                account_id,
                &device_id,
                WipeBy::Admin,
                ordered_by_account_id,
                signer,
                now,
            )?);
        }
        Ok(orders)
    }

    /// The single-device form inside the Server Admin app's command transaction.
    pub(super) fn order_device_wipe_on(
        &self,
        connection: &Connection,
        account_id: &str,
        device_id: &str,
        ordered_by_account_id: Option<&str>,
        signer: Option<(&str, &str)>,
    ) -> Result<(DeviceWipeOrder, bool), BrokerError> {
        ensure_account_exists(connection, account_id)?;
        if is_server_trusted(connection, account_id)? {
            return Err(BrokerError::InvalidInput(
                "the device of a server-trusted bot cannot be wiped".to_string(),
            ));
        }
        order_wipe_on(
            connection,
            account_id,
            device_id,
            WipeBy::Admin,
            ordered_by_account_id,
            signer,
            crate::clock::unix_millis(),
        )
    }

    /// Who ordered the wipe of this device and the signed order, when one was ordered (acknowledged
    /// or not).
    pub fn device_wipe(
        &self,
        account_id: &str,
        device_id: &str,
    ) -> Result<Option<(String, Option<serde_json::Value>)>, BrokerError> {
        wipe_refusal_on(&self.connection(), account_id, device_id)
    }

    /// The signal of a wipe as it stands now: who ordered it and the signed order, if any.
    pub fn wipe_signal(&self, account_id: &str, device_id: &str) -> Result<Option<WipeSignal>, BrokerError> {
        Ok(self.device_wipe(account_id, device_id)?.map(|(by, signed)| WipeSignal {
            account_id: account_id.to_string(),
            device_id: device_id.to_string(),
            by,
            signed,
        }))
    }

    /// `POST /v1/devices/{device_id}/wiped`: the device says it erased itself. The first one records
    /// `acknowledged_at` and removes the device as `device.remove` does; the order row stays.
    /// `Ok(None)` when no wipe was ordered for it; `Ok(Some(first))` otherwise.
    pub fn acknowledge_wipe(&self, account_id: &str, device_id: &str) -> Result<Option<bool>, BrokerError> {
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        let acknowledged: Option<Option<i64>> = transaction
            .query_row(
                "SELECT acknowledged_at FROM device_wipes WHERE account_id = ?1 AND device_id = ?2",
                params![account_id, device_id],
                |row| row.get(0),
            )
            .optional()
            .map_err(storage_error)?;
        let first = match acknowledged {
            None => return Ok(None),
            Some(Some(_)) => false,
            Some(None) => {
                transaction
                    .execute(
                        "UPDATE device_wipes SET acknowledged_at = ?3
                         WHERE account_id = ?1 AND device_id = ?2",
                        params![account_id, device_id, crate::clock::unix_millis()],
                    )
                    .map_err(storage_error)?;
                for statement in [
                    queries::DELETE_DEVICE_DELIVERIES,
                    queries::DELETE_DEVICE_NONCES,
                    queries::DELETE_DEVICE,
                ] {
                    transaction
                        .execute(statement, params![account_id, device_id])
                        .map_err(storage_error)?;
                }
                true
            }
        };
        transaction.commit().map_err(storage_error)?;
        Ok(Some(first))
    }

    /// The wipes whose signal is due again (a day after the last one, while the order is younger
    /// than 30 days), marked as signalled now; and the push tokens of older unacknowledged orders,
    /// which go. Returns the signals to send and how many tokens went.
    pub fn due_wipe_signals(&self, now: i64) -> Result<(Vec<WipeSignal>, usize), BrokerError> {
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        let due: Vec<WipeSignal> = {
            let mut statement = transaction
                .prepare(
                    "SELECT account_id, device_id, ordered_by, signed_order FROM device_wipes
                     WHERE acknowledged_at IS NULL AND ordered_at > ?1
                       AND COALESCE(last_signal_at, 0) <= ?2
                     ORDER BY ordered_at",
                )
                .map_err(storage_error)?;
            statement
                .query_map(
                    params![now - WIPE_SIGNAL_DAYS * DAY_MS, now - DAY_MS],
                    |row| {
                        Ok(WipeSignal {
                            account_id: row.get(0)?,
                            device_id: row.get(1)?,
                            by: row.get(2)?,
                            signed: row
                                .get::<_, Option<String>>(3)?
                                .and_then(|text| serde_json::from_str(&text).ok()),
                        })
                    },
                )
                .map_err(storage_error)?
                .collect::<Result<_, _>>()
                .map_err(storage_error)?
        };
        for signal in &due {
            transaction
                .execute(
                    "UPDATE device_wipes SET last_signal_at = ?3 WHERE account_id = ?1 AND device_id = ?2",
                    params![signal.account_id, signal.device_id, now],
                )
                .map_err(storage_error)?;
        }
        let dropped = transaction
            .execute(
                "DELETE FROM device_push_tokens WHERE EXISTS (
                     SELECT 1 FROM device_wipes AS wipe
                     WHERE wipe.account_id = device_push_tokens.account_id
                       AND wipe.device_id = device_push_tokens.device_id
                       AND wipe.acknowledged_at IS NULL AND wipe.ordered_at <= ?1)",
                [now - WIPE_SIGNAL_DAYS * DAY_MS],
            )
            .map_err(storage_error)?;
        transaction.commit().map_err(storage_error)?;
        Ok((due, dropped))
    }

    /// `GET /v1/devices`: the account's devices, most recently seen first, with a wipe still
    /// waiting for one, and the wipes acknowledged in the last 30 days. `online`: the account and
    /// device pairs holding a live socket now.
    pub fn account_devices(
        &self,
        account_id: &str,
        this_device_id: &str,
        online: &HashSet<(String, String)>,
    ) -> Result<AccountDevicesResponse, BrokerError> {
        let connection = self.connection();
        let now = crate::clock::unix_millis();
        let (mut pending, mut wiped) = wipe_states_on(&connection, now)?;
        let late = super::rotation::late_devices_on(&connection, account_id)?;
        let mut statement = connection
            .prepare(
                "SELECT device.device_id, device.label, device.created_at, device.last_seen_at,
                        device.dormant_since, token.platform, device.device_public_key,
                        device.device_key_signature, device.app_lock_exempt, device.device_key_version,
                        device.request_public_key, device.device_key_generation, device.device_key_issued_at,
                        device.request_signature
                 FROM devices AS device
                 LEFT JOIN device_push_tokens AS token
                   ON token.account_id = device.account_id AND token.device_id = device.device_id
                 WHERE device.account_id = ?1
                 ORDER BY COALESCE(device.last_seen_at, device.created_at) DESC, device.device_id",
            )
            .map_err(storage_error)?;
        let devices = statement
            .query_map([account_id], |row| {
                let device_id: String = row.get(0)?;
                Ok(AccountDevice {
                    online: online.contains(&(account_id.to_string(), device_id.clone())),
                    this_device: device_id == this_device_id,
                    wipe: pending.remove(&(account_id.to_string(), device_id.clone())),
                    label: row.get(1)?,
                    created_at: row.get(2)?,
                    last_seen_at: row.get(3)?,
                    dormant: row.get::<_, Option<i64>>(4)?.is_some(),
                    push: row.get(5)?,
                    device_key: super::request_keys::device_key_from_columns(
                        row.get(6)?,
                        row.get(7)?,
                        row.get(9)?,
                        row.get(10)?,
                        row.get(11)?,
                        row.get(12)?,
                        row.get(13)?,
                    ),
                    app_lock_exempt: row.get::<_, i64>(8)? != 0,
                    key_package_waiting: late.contains(&device_id),
                    device_id,
                })
            })
            .map_err(storage_error)?
            .collect::<Result<Vec<_>, _>>()
            .map_err(storage_error)?;
        Ok(AccountDevicesResponse {
            devices,
            wiped: wiped.remove(account_id).unwrap_or_default(),
            key_chain: super::rotation::key_chain_on(&connection, account_id)?,
            key_rotation_due: super::rotation::rotation_due_on(&connection, account_id)?,
        })
    }
}
