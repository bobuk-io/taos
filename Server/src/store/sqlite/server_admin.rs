//! The server's one admin: the built-in Server Admin Mini App, the list of who is in We, and the
//! accounts and devices the admin may delete.
//!
//! docs/protocol.md "Server Admin" is the contract. The app belongs to the admin account itself, so
//! it needs no bot and no subscription; its state is computed on every read and its events are
//! commands the broker applies when they arrive.

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

use ring::rand::SystemRandom;
use rusqlite::{Connection, OptionalExtension, params};
use serde_json::Value;

use super::invites::{self, InviteCreate};
use super::{
    Account, Broker, BrokerError, account_on, device_exists, ensure_account_exists, files, queries,
    random_bytes, storage_error, validate_mini_app_html, validate_mini_app_icon,
};
use crate::crypto::encode_b64;
use crate::protocol::{
    DeviceRequestCanon, MiniAppEvent, MiniAppEventSendRequest, MiniAppIcon, RequestCanonTotal,
    ServerAdminAccount, ServerAdminBot, ServerAdminDevice, ServerAdminGroupChat,
    ServerAdminMute, ServerAdminPerson, WeMember,
};

pub const SERVER_ADMIN_APP_ID: &str = "tao-server-admin";
const SERVER_ADMIN_APP_TITLE: &str = "Server Admin";
const SERVER_ADMIN_HTML: &str = include_str!("../../../web/server-admin.html");
const SERVER_ADMIN_ICON: &[u8] = include_bytes!("../../../web/server-admin-icon.png");
const ACCOUNT_ID_MAX_LENGTH: usize = 200;
const MINI_APP_EVENT_MAX_BYTES: usize = 16 * 1024;
const WE_MEMBERS_MAX: usize = 10_000;

/// What a deletion leaves for the broker once it commits: the live sockets to close (every device of
/// the account when `device_id` is `None`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Removal {
    pub account_id: String,
    pub device_id: Option<String>,
}

/// What the server keeps for an account, which deleting it takes with it (usage.sql).
#[derive(Debug, Default, Clone, Copy)]
struct Usage {
    contact_count: usize,
    contact_of_count: usize,
    message_count: usize,
    file_count: usize,
    file_bytes: i64,
}

pub(super) fn admin_account_id_from_env() -> Option<String> {
    std::env::var("TAO_ADMIN_ACCOUNT_ID")
        .ok()
        .map(|value| value.trim().to_string())
        .filter(|value| !value.is_empty())
}

/// The broker's own copy of the app: `web/server-admin.html` and its icon, checked once.
struct ServerAdminPage {
    html: &'static str,
    icon_mime_type: String,
    icon_data: Vec<u8>,
    icon_sha256: String,
}

fn server_admin_page() -> Result<&'static ServerAdminPage, BrokerError> {
    static PAGE: OnceLock<Result<ServerAdminPage, String>> = OnceLock::new();
    PAGE.get_or_init(|| {
        validate_mini_app_html(SERVER_ADMIN_HTML)
            .map_err(|error| format!("web/server-admin.html: {error:?}"))?;
        let icon = MiniAppIcon {
            mime_type: "image/png".to_string(),
            data_b64: encode_b64(SERVER_ADMIN_ICON),
        };
        match validate_mini_app_icon(Some(&icon)) {
            Ok((Some(icon_mime_type), Some(icon_data), Some(icon_sha256))) => Ok(ServerAdminPage {
                html: SERVER_ADMIN_HTML,
                icon_mime_type,
                icon_data,
                icon_sha256,
            }),
            other => Err(format!("web/server-admin-icon.png: {other:?}")),
        }
    })
    .as_ref()
    .map_err(|error| {
        BrokerError::Storage(format!("the built-in Server Admin app is invalid: {error}"))
    })
}

impl Broker {
    /// TAO_ADMIN_ACCOUNT_ID as configured, whether or not it names an account.
    pub fn admin_account_id(&self) -> Option<&str> {
        self.admin_account_id.as_deref()
    }

    #[cfg(test)]
    pub(crate) fn with_admin_account_id(mut self, account_id: Option<&str>) -> Self {
        self.admin_account_id = account_id.map(str::to_string);
        self
    }

    #[cfg(test)]
    pub(crate) fn with_file_vault_account_id(mut self, account_id: Option<&str>) -> Self {
        self.file_vault_account_id = account_id.map(str::to_string);
        self
    }

    /// The admin, while TAO_ADMIN_ACCOUNT_ID names an existing person account.
    pub fn server_admin(&self) -> Result<Option<ServerAdminAccount>, BrokerError> {
        let connection = self.connection();
        Ok(self.admin_on(&connection)?.map(|admin| ServerAdminAccount {
            account_id: admin.account_id,
            display_name: admin.display_name,
        }))
    }

    /// Make the Server Admin app match the configuration: one pinned instance for the admin, the
    /// broker's current page and icon, nothing for anybody else. Returns the admin's instance.
    pub fn ensure_server_admin_app(&self) -> Result<Option<String>, BrokerError> {
        let page = server_admin_page()?;
        let now = crate::clock::unix_millis();
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        let Some(admin) = self.admin_on(&transaction)? else {
            transaction
                .execute(queries::SERVER_ADMIN_DELETE_APP, [SERVER_ADMIN_APP_ID])
                .map_err(storage_error)?;
            transaction.commit().map_err(storage_error)?;
            return Ok(None);
        };
        transaction
            .execute(
                queries::SERVER_ADMIN_UPSERT_APP,
                params![
                    SERVER_ADMIN_APP_ID,
                    admin.account_id,
                    SERVER_ADMIN_APP_TITLE,
                    page.html,
                    now,
                    page.icon_mime_type,
                    page.icon_data,
                    page.icon_sha256
                ],
            )
            .map_err(storage_error)?;
        transaction
            .execute(
                queries::SERVER_ADMIN_DELETE_OTHER_INSTANCES,
                params![SERVER_ADMIN_APP_ID, admin.account_id],
            )
            .map_err(storage_error)?;
        let existing: Option<String> = transaction
            .query_row(
                queries::SERVER_ADMIN_INSTANCE,
                params![SERVER_ADMIN_APP_ID, admin.account_id],
                |row| row.get(0),
            )
            .optional()
            .map_err(storage_error)?;
        let instance_id = match existing {
            Some(instance_id) => instance_id,
            None => {
                let instance_id = encode_b64(&random_bytes(&SystemRandom::new(), 24)?);
                transaction
                    .execute(
                        queries::SERVER_ADMIN_INSERT_INSTANCE,
                        params![instance_id, SERVER_ADMIN_APP_ID, admin.account_id, now],
                    )
                    .map_err(storage_error)?;
                instance_id
            }
        };
        transaction.commit().map_err(storage_error)?;
        Ok(Some(instance_id))
    }

    /// The state version of `instance_id` when it is the Server Admin app of `account_id`, the
    /// admin; `None` for any other instance.
    pub fn server_admin_instance_version(
        &self,
        account_id: &str,
        instance_id: &str,
    ) -> Result<Option<i64>, BrokerError> {
        let connection = self.connection();
        let Some((app_id, recipient, version)) = instance_app_on(&connection, instance_id)? else {
            return Ok(None);
        };
        if app_id != SERVER_ADMIN_APP_ID || recipient != account_id {
            return Ok(None);
        }
        Ok(self
            .admin_on(&connection)?
            .filter(|admin| admin.account_id == account_id)
            .map(|_| version))
    }

    /// docs/protocol.md "Request canon floor": per canon, the requests the broker verified, the
    /// devices that signed with it, and those that did since `recent_since` (Unix ms).
    pub fn request_canon_totals(&self, recent_since: i64) -> Result<Vec<RequestCanonTotal>, BrokerError> {
        let connection = self.connection();
        let mut statement = connection
            .prepare(queries::REQUEST_CANON_TOTALS)
            .map_err(storage_error)?;
        statement
            .query_map([recent_since], |row| {
                Ok(RequestCanonTotal {
                    canon: row.get(0)?,
                    request_count: row.get(1)?,
                    device_count: row.get(2)?,
                    recent_device_count: row.get(3)?,
                    first_at: row.get(4)?,
                    last_at: row.get(5)?,
                })
            })
            .map_err(storage_error)?
            .collect::<Result<_, _>>()
            .map_err(storage_error)
    }

    /// Every person and every bot, each with its devices (`online`: the account and device pairs
    /// holding a live socket now) and what the server keeps for it.
    pub fn server_admin_listing(
        &self,
        online: &HashSet<(String, String)>,
    ) -> Result<(Vec<ServerAdminPerson>, Vec<ServerAdminBot>), BrokerError> {
        let connection = self.connection();
        let (mut wipes, wiped) =
            super::wipes::wipe_states_on(&connection, crate::clock::unix_millis())?;
        let mut devices: HashMap<String, Vec<ServerAdminDevice>> = HashMap::new();
        // docs/protocol.md "Request canon floor": each device's counters, the latest canon first.
        let mut canons: HashMap<(String, String), Vec<DeviceRequestCanon>> = HashMap::new();
        {
            let mut statement = connection
                .prepare(queries::REQUEST_CANONS_BY_DEVICE)
                .map_err(storage_error)?;
            let rows = statement
                .query_map([], |row| {
                    Ok((
                        (row.get::<_, String>(0)?, row.get::<_, String>(1)?),
                        DeviceRequestCanon {
                            canon: row.get(2)?,
                            request_count: row.get(3)?,
                            last_at: row.get(4)?,
                        },
                    ))
                })
                .map_err(storage_error)?;
            for row in rows {
                let (device, canon) = row.map_err(storage_error)?;
                canons.entry(device).or_default().push(canon);
            }
        }
        {
            let mut statement = connection
                .prepare(queries::SERVER_ADMIN_DEVICES)
                .map_err(storage_error)?;
            let rows = statement
                .query_map([], |row| {
                    let account_id: String = row.get(0)?;
                    let device_id: String = row.get(1)?;
                    let online = online.contains(&(account_id.clone(), device_id.clone()));
                    let wipe = wipes.remove(&(account_id.clone(), device_id.clone()));
                    let request_canons =
                        canons.remove(&(account_id.clone(), device_id.clone())).unwrap_or_default();
                    Ok((
                        account_id,
                        ServerAdminDevice {
                            request_canon: request_canons.first().map(|row| row.canon.clone()),
                            request_canons,
                            wipe,
                            device_id,
                            label: row.get(2)?,
                            created_at: row.get(3)?,
                            last_seen_at: row.get(4)?,
                            dormant: row.get::<_, Option<i64>>(5)?.is_some(),
                            online,
                            push: row.get(6)?,
                            app_lock_exempt: row.get::<_, i64>(7)? != 0,
                        },
                    ))
                })
                .map_err(storage_error)?;
            for row in rows {
                let (account_id, device) = row.map_err(storage_error)?;
                devices.entry(account_id).or_default().push(device);
            }
        }
        let usage: HashMap<String, Usage> = {
            let mut statement = connection
                .prepare(queries::SERVER_ADMIN_USAGE)
                .map_err(storage_error)?;
            statement
                .query_map([], |row| {
                    Ok((
                        row.get::<_, String>(0)?,
                        Usage {
                            contact_count: row.get::<_, i64>(1)? as usize,
                            contact_of_count: row.get::<_, i64>(2)? as usize,
                            message_count: row.get::<_, i64>(3)? as usize,
                            file_count: row.get::<_, i64>(4)? as usize,
                            file_bytes: row.get(5)?,
                        },
                    ))
                })
                .map_err(storage_error)?
                .collect::<Result<_, _>>()
                .map_err(storage_error)?
        };
        let mut mutes: HashMap<String, Vec<ServerAdminMute>> = HashMap::new();
        for (account_id, mute) in super::mutes::all_on(&connection, crate::clock::unix_millis())? {
            mutes.entry(account_id).or_default().push(mute);
        }
        let mut group_chats: HashMap<String, Vec<ServerAdminGroupChat>> = HashMap::new();
        for (account_id, chat) in super::groups::chats_by_member_on(&connection)? {
            group_chats.entry(account_id).or_default().push(chat);
        }
        let kept = |account_id: &str| usage.get(account_id).copied().unwrap_or_default();
        let devices_of = |account_id: &str| devices.get(account_id).cloned().unwrap_or_default();

        let mut statement = connection
            .prepare(queries::SERVER_ADMIN_PEOPLE)
            .map_err(storage_error)?;
        let people = statement
            .query_map([], |row| {
                let account_id: String = row.get(0)?;
                let we_added_at: Option<i64> = row.get(5)?;
                let kept = kept(&account_id);
                Ok(ServerAdminPerson {
                    devices: devices_of(&account_id),
                    wiped_devices: wiped.get(&account_id).cloned().unwrap_or_default(),
                    display_name: row.get(1)?,
                    created_at: row.get(2)?,
                    device_count: row.get::<_, i64>(3)? as usize,
                    last_seen_at: row.get(4)?,
                    contact_count: kept.contact_count,
                    contact_of_count: kept.contact_of_count,
                    message_count: kept.message_count,
                    file_count: kept.file_count,
                    file_bytes: kept.file_bytes,
                    circle: row.get(6)?,
                    we_member: we_added_at.is_some(),
                    we_added_at,
                    frozen_at: row.get(7)?,
                    we_signed: row.get(8)?,
                    technical: row.get(9)?,
                    mutes: mutes.remove(&account_id).unwrap_or_default(),
                    group_chats: group_chats.remove(&account_id).unwrap_or_default(),
                    account_id,
                })
            })
            .map_err(storage_error)?
            .collect::<Result<Vec<_>, _>>()
            .map_err(storage_error)?;

        let mut statement = connection
            .prepare(queries::SERVER_ADMIN_BOTS)
            .map_err(storage_error)?;
        let bots = statement
            .query_map([], |row| {
                let account_id: String = row.get(0)?;
                let kept = kept(&account_id);
                Ok(ServerAdminBot {
                    devices: devices_of(&account_id),
                    wiped_devices: wiped.get(&account_id).cloned().unwrap_or_default(),
                    display_name: row.get(1)?,
                    created_at: row.get(2)?,
                    server_trusted: row.get(3)?,
                    device_count: row.get::<_, i64>(4)? as usize,
                    last_seen_at: row.get(5)?,
                    contact_count: kept.contact_count,
                    contact_of_count: kept.contact_of_count,
                    message_count: kept.message_count,
                    file_count: kept.file_count,
                    file_bytes: kept.file_bytes,
                    circle: row.get(6)?,
                    frozen_at: row.get(7)?,
                    technical: row.get(8)?,
                    account_id,
                })
            })
            .map_err(storage_error)?
            .collect::<Result<Vec<_>, _>>()
            .map_err(storage_error)?;
        Ok((people, bots))
    }

    pub fn we_members(&self) -> Result<Vec<WeMember>, BrokerError> {
        members_on(&self.connection())
    }

    pub fn we_member_count(&self) -> Result<usize, BrokerError> {
        self.connection()
            .query_row(queries::WE_MEMBER_COUNT, [], |row| row.get::<_, i64>(0))
            .map(|count| count as usize)
            .map_err(storage_error)
    }

    pub fn add_we_member(&self, account_id: &str) -> Result<WeMember, BrokerError> {
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        add_member_on(&transaction, account_id, crate::clock::unix_millis())?;
        let member = transaction
            .query_row(queries::WE_MEMBER, [account_id], member_from_row)
            .map_err(storage_error)?;
        transaction.commit().map_err(storage_error)?;
        Ok(member)
    }

    pub fn remove_we_member(&self, account_id: &str) -> Result<bool, BrokerError> {
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        let removed = remove_member_on(&transaction, account_id)?;
        transaction.commit().map_err(storage_error)?;
        Ok(removed)
    }

    /// Replaces the whole list in one transaction: one unknown account or bot refuses it all.
    pub fn set_we_members(&self, account_ids: Vec<String>) -> Result<Vec<WeMember>, BrokerError> {
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        replace_members_on(&transaction, account_ids, crate::clock::unix_millis())?;
        let members = members_on(&transaction)?;
        transaction.commit().map_err(storage_error)?;
        Ok(members)
    }

    /// Delete an account and everything the server keeps for it, for the admin or for the account
    /// itself (`DELETE /v1/accounts/me`); its id stays deleted. The accounts the configuration names
    /// (the admin, the file vault) cannot be deleted.
    /// `by` says who deletes it; `statement`, the account's own signed statement (docs/protocol.md
    /// "Signed orders"), is checked before anything goes and kept.
    pub fn delete_account(
        &self,
        account_id: &str,
        by: super::wipes::WipeBy,
        statement: Option<&serde_json::Value>,
    ) -> Result<Removal, BrokerError> {
        let blobs = {
            let mut connection = self.connection();
            let transaction = connection.transaction().map_err(storage_error)?;
            let blobs = self.delete_account_on(&transaction, account_id, by, statement)?;
            transaction.commit().map_err(storage_error)?;
            blobs
        };
        self.delete_blobs(account_id, &blobs);
        Ok(Removal {
            account_id: account_id.to_string(),
            device_id: None,
        })
    }

    /// Forget one device of an account; `requester`, the device asking, cannot remove itself.
    /// Removing a device the account does not have changes nothing.
    pub fn remove_device(
        &self,
        account_id: &str,
        device_id: &str,
        requester: Option<(&str, &str)>,
    ) -> Result<(bool, Removal), BrokerError> {
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        let removed = remove_device_on(&transaction, account_id, device_id, requester)?;
        transaction.commit().map_err(storage_error)?;
        Ok((
            removed,
            Removal {
                account_id: account_id.to_string(),
                device_id: Some(device_id.to_string()),
            },
        ))
    }

    /// A command from the admin's Server Admin app, sent from `device_id`, applied before the
    /// answer. The event is kept, already acked, as the record of the change; the same event again
    /// changes nothing. A deletion also says which live sockets to close, a new wipe which device to
    /// signal and a new freeze which account to tell.
    pub fn apply_server_admin_event(
        &self,
        account_id: &str,
        device_id: &str,
        instance_id: &str,
        request: MiniAppEventSendRequest,
    ) -> Result<ServerAdminApplied, BrokerError> {
        if request.event_id.is_empty() || request.event_id.len() > 128 || !request.event.is_object()
        {
            return Err(BrokerError::InvalidInput(
                "mini-app event id or payload is invalid".to_string(),
            ));
        }
        let event_json = serde_json::to_string(&request.event)
            .map_err(|error| BrokerError::InvalidInput(error.to_string()))?;
        if event_json.len() > MINI_APP_EVENT_MAX_BYTES {
            return Err(BrokerError::InvalidInput(
                "mini-app event exceeds 16 KiB".to_string(),
            ));
        }
        let now = crate::clock::unix_millis();
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        let admin = self.admin_on(&transaction)?;
        let owned =
            instance_app_on(&transaction, instance_id)?.is_some_and(|(app_id, recipient, _)| {
                app_id == SERVER_ADMIN_APP_ID && recipient == account_id
            });
        let is_admin = admin.is_some_and(|admin| admin.account_id == account_id);
        if !owned || !is_admin {
            return Err(BrokerError::InvalidInput(
                "mini-app instance not found".to_string(),
            ));
        }
        let previous: Option<(String, String, String, i64)> = transaction
            .query_row(queries::SERVER_ADMIN_EVENT, [&request.event_id], |row| {
                Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?))
            })
            .optional()
            .map_err(storage_error)?;
        if let Some((old_instance, old_sender, old_event, created_at)) = previous {
            if old_instance != instance_id || old_sender != account_id || old_event != event_json {
                return Err(BrokerError::MiniAppEventConflict);
            }
            return Ok(ServerAdminApplied {
                event: MiniAppEvent {
                    event_id: request.event_id,
                    instance_id: instance_id.to_string(),
                    sender_account_id: account_id.to_string(),
                    event: request.event,
                    created_at,
                },
                removal: None,
                wipes: Vec::new(),
                frozen: None,
                mutes_changed: None,
            });
        }
        let effect =
            self.apply_command_on(&transaction, &request.event, now, (account_id, device_id))?;
        let (removal, blobs, wipes, frozen, mutes_changed) =
            (effect.removal, effect.blobs, effect.wipes, effect.frozen, effect.mutes_changed);
        transaction
            .execute(
                queries::SERVER_ADMIN_INSERT_EVENT,
                params![request.event_id, instance_id, account_id, event_json, now],
            )
            .map_err(storage_error)?;
        transaction.commit().map_err(storage_error)?;
        drop(connection);
        if let Some(Removal {
            account_id: deleted,
            device_id: None,
        }) = &removal
        {
            self.delete_blobs(deleted, &blobs);
        }
        Ok(ServerAdminApplied {
            event: MiniAppEvent {
                event_id: request.event_id,
                instance_id: instance_id.to_string(),
                sender_account_id: account_id.to_string(),
                event: request.event,
                created_at: now,
            },
            removal,
            wipes,
            frozen,
            mutes_changed,
        })
    }

    /// Whether no Server Admin command was recorded under `event_id` yet (a repeated event changes
    /// nothing again).
    pub fn server_admin_event_is_new(&self, event_id: &str) -> Result<bool, BrokerError> {
        Ok(self
            .connection()
            .query_row(queries::SERVER_ADMIN_EVENT, [event_id], |_| Ok(()))
            .optional()
            .map_err(storage_error)?
            .is_none())
    }

    // What the Server Admin app shows of the configuration; see `crate::http`.

    pub fn database_path(&self) -> Option<&Path> {
        self.database_path.as_deref()
    }

    pub fn history_limit(&self) -> usize {
        self.history_limit
    }

    pub fn file_root(&self) -> &PathBuf {
        &self.file_root
    }

    pub fn file_max_bytes(&self) -> usize {
        self.file_max_bytes
    }

    pub fn file_owner_quota_bytes(&self) -> u64 {
        self.file_owner_quota_bytes
    }

    pub fn file_vault_account_id(&self) -> Option<&str> {
        self.file_vault_account_id.as_deref()
    }

    pub fn file_vault_label(&self) -> &str {
        &self.file_vault_label
    }

    fn apply_command_on(
        &self,
        connection: &Connection,
        event: &Value,
        now: i64,
        requester: (&str, &str),
    ) -> Result<CommandEffect, BrokerError> {
        match event.get("type").and_then(Value::as_str) {
            Some("we.add") => {
                add_member_on(connection, &command_account_id(event.get("account_id"))?, now)?
            }
            Some("we.remove") => {
                remove_member_on(connection, &command_account_id(event.get("account_id"))?)?;
            }
            Some("we.set") => {
                let Some(account_ids) = event.get("account_ids").and_then(Value::as_array) else {
                    return Err(BrokerError::InvalidInput(
                        "we.set needs account_ids, a list of account ids".to_string(),
                    ));
                };
                let account_ids = account_ids
                    .iter()
                    .map(|value| command_account_id(Some(value)))
                    .collect::<Result<Vec<_>, _>>()?;
                replace_members_on(connection, account_ids, now)?
            }
            Some("account.delete") => {
                let account_id = command_account_id(event.get("account_id"))?;
                let blobs = self.delete_account_on(connection, &account_id, super::wipes::WipeBy::Admin, None)?;
                return Ok(CommandEffect {
                    removal: Some(Removal {
                        account_id,
                        device_id: None,
                    }),
                    blobs,
                    ..CommandEffect::default()
                });
            }
            Some("device.remove") => {
                let account_id = command_account_id(event.get("account_id"))?;
                let device_id = command_device_id(event.get("device_id"))?;
                remove_device_on(connection, &account_id, &device_id, Some(requester))?;
                return Ok(CommandEffect {
                    removal: Some(Removal {
                        account_id,
                        device_id: Some(device_id),
                    }),
                    ..CommandEffect::default()
                });
            }
            // docs/protocol.md "Remote wipe": one device, or every device of the account but the
            // admin's signing one. The HTTP layer sends the signal of each new order.
            Some("device.wipe") => {
                let account_id = command_account_id(event.get("account_id"))?;
                let all_devices = match event.get("all_devices") {
                    None | Some(Value::Null) => false,
                    Some(Value::Bool(all)) => *all,
                    Some(_) => {
                        return Err(BrokerError::InvalidInput(
                            "all_devices must be true or false".to_string(),
                        ));
                    }
                };
                let orders = if all_devices {
                    self.order_account_wipe_on(connection, &account_id, Some(requester.0), Some(requester))?
                } else {
                    let device_id = command_device_id(event.get("device_id"))?;
                    vec![self.order_device_wipe_on(
                        connection,
                        &account_id,
                        &device_id,
                        Some(requester.0),
                        Some(requester),
                    )?]
                };
                return Ok(CommandEffect {
                    wipes: orders
                        .into_iter()
                        .filter(|(_, new)| *new)
                        .map(|(order, _)| super::wipes::WipeSignal {
                            account_id: order.account_id,
                            device_id: order.device_id,
                            by: order.wipe.by,
                            signed: None,
                        })
                        .collect(),
                    ..CommandEffect::default()
                });
            }
            // docs/protocol.md "App lock interval": a device that does not lock, or locks again.
            Some("device.app_lock") => {
                let account_id = command_account_id(event.get("account_id"))?;
                let device_id = command_device_id(event.get("device_id"))?;
                let exempt = super::app_lock::parse_exempt(event.get("exempt"))?;
                super::app_lock::set_app_lock_exempt_on(connection, &account_id, &device_id, exempt)?;
            }
            // docs/protocol.md "Muted chats": the admin mutes or unmutes a chat for a person. The HTTP
            // layer tells the account's open sockets.
            Some(kind @ ("chat.mute" | "chat.unmute")) => {
                let account_id = command_account_id(event.get("account_id"))?;
                let Some(chat_id) = event.get("chat_id").and_then(Value::as_str).filter(|id| !id.is_empty()) else {
                    return Err(BrokerError::InvalidInput("chat_id must be a chat id".to_string()));
                };
                let by = super::mutes::MutedBy::Admin;
                let changed = if kind == "chat.mute" {
                    let mute = super::mutes::MuteFor::from_json(event, now)?;
                    super::mutes::mute_on(connection, &account_id, chat_id, mute, by, now)?.1
                } else {
                    super::mutes::unmute_on(connection, &account_id, chat_id, by, now)?
                };
                return Ok(CommandEffect {
                    mutes_changed: changed.then_some(account_id),
                    ..CommandEffect::default()
                });
            }
            // docs/protocol.md "Frozen accounts". The HTTP layer tells the account's open sockets of
            // a new freeze and closes them.
            Some("account.freeze") => {
                let account_id = command_account_id(event.get("account_id"))?;
                let (_, new) =
                    self.freeze_account_on(connection, &account_id, Some(requester.0), now)?;
                return Ok(CommandEffect {
                    frozen: new.then_some(account_id),
                    ..CommandEffect::default()
                });
            }
            Some("account.unfreeze") => {
                let account_id = command_account_id(event.get("account_id"))?;
                super::freeze::unfreeze_account_on(connection, &account_id)?;
            }
            // docs/protocol.md "Invites and circles". The page finds a new invitation's code in the
            // next snapshot: the bridge's sendEvent() resolves without the command's result.
            Some("invite.create") => {
                // The admin who signs the command is the invitation's creator (docs/protocol.md "Invites").
                self.create_invite_on(connection, &InviteCreate::from_json(event)?, now, Some(requester.0))?;
            }
            Some("invite.revoke") => {
                let Some(code) = event.get("code").and_then(Value::as_str) else {
                    return Err(BrokerError::InvalidInput(
                        "code must be an invitation code".to_string(),
                    ));
                };
                invites::revoke_invite_on(connection, code, now)?;
            }
            // The list is the snapshot's `invites`; the command changes nothing.
            Some("invite.list") => {}
            // docs/protocol.md "Orphan files": the HTTP layer runs the scan before the command is
            // recorded; here it changes nothing.
            Some("files.scan") => {}
            // docs/protocol.md "Reports"; `action: "frozen"` freezes the reported account too
            // ("Frozen accounts").
            Some("report.resolve") => {
                let Some(report_id) = event.get("report_id").and_then(Value::as_str) else {
                    return Err(BrokerError::InvalidInput(
                        "report_id must be a report id".to_string(),
                    ));
                };
                let note = match event.get("note") {
                    None | Some(Value::Null) => None,
                    Some(Value::String(note)) => Some(note.as_str()),
                    Some(_) => {
                        return Err(BrokerError::InvalidInput("note must be text".to_string()));
                    }
                };
                let action = match event.get("action") {
                    None | Some(Value::Null) => None,
                    Some(Value::String(action)) => Some(action.as_str()),
                    Some(_) => {
                        return Err(BrokerError::InvalidInput(
                            "action must be frozen or null".to_string(),
                        ));
                    }
                };
                let frozen = self.resolve_report_on(
                    connection,
                    report_id,
                    note,
                    action,
                    Some(requester.0),
                    now,
                )?;
                return Ok(CommandEffect {
                    frozen,
                    ..CommandEffect::default()
                });
            }
            Some("circle.set") => {
                let account_id = command_account_id(event.get("account_id"))?;
                let circle = invites::parse_circle(event.get("circle"))?;
                self.set_circle_on(connection, &account_id, &circle, now)?;
            }
            Some("technical.set") => {
                let account_id = command_account_id(event.get("account_id"))?;
                let technical = super::technical::parse_technical(event.get("technical"))?;
                super::technical::set_technical_on(connection, &account_id, technical, now)?;
            }
            // docs/protocol.md "System messages": the admin's announcement to everyone.
            Some("system.announce") => {
                let text = event.get("text").and_then(serde_json::Value::as_str).ok_or_else(|| {
                    BrokerError::InvalidInput("system.announce needs a text".to_string())
                })?;
                super::system_messages::announce_on(connection, text)?;
            }
            _ => {
                return Err(BrokerError::InvalidInput(
                    "unknown Server Admin event type".to_string(),
                ));
            }
        }
        Ok(CommandEffect::default())
    }

    /// How an account the configuration names is called; `None` for any other. Such an account is
    /// neither deleted nor left without a device by itself.
    pub(super) fn configured_name(&self, account_id: &str) -> Option<&'static str> {
        [
            (
                "the server admin (TAO_ADMIN_ACCOUNT_ID)",
                self.admin_account_id.as_deref(),
            ),
            (
                "the file vault (TAO_FILE_VAULT_ACCOUNT_ID)",
                self.file_vault_account_id.as_deref(),
            ),
        ]
        .into_iter()
        .find(|(_, configured)| *configured == Some(account_id))
        .map(|(name, _)| name)
    }

    /// Deletes the account's rows and returns the blobs of the files that went with them.
    fn delete_account_on(
        &self,
        connection: &Connection,
        account_id: &str,
        by: super::wipes::WipeBy,
        statement: Option<&serde_json::Value>,
    ) -> Result<Vec<PathBuf>, BrokerError> {
        ensure_account_exists(connection, account_id)?;
        if let Some(name) = self.configured_name(account_id) {
            return Err(BrokerError::InvalidInput(format!(
                "this account is {name} and cannot be deleted"
            )));
        }
        // docs/protocol.md "Signed orders": the account's own statement, checked under its key while
        // the key is still there; its name, for the admin's question.
        let signed = match statement {
            Some(statement) => Some(super::orders::checked_statement_on(
                connection, statement, account_id, by, account_id,
            )?),
            None => None,
        };
        let display_name = super::account_on(connection, account_id)?.display_name;
        super::groups::account_deleted_on(connection, account_id, self.admin_account_id.as_deref())?;
        let files: Vec<(String, String, String, Option<String>)> = {
            let mut statement = connection
                .prepare(queries::ACCOUNT_FILES)
                .map_err(storage_error)?;
            statement
                .query_map([account_id], |row| {
                    Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?))
                })
                .map_err(storage_error)?
                .collect::<Result<_, _>>()
                .map_err(storage_error)?
        };
        for statement in [
            queries::DELETE_ACCOUNT_FILES,
            queries::DELETE_ACCOUNT_NONCES,
            queries::DELETE_ACCOUNT,
        ] {
            connection
                .execute(statement, [account_id])
                .map_err(storage_error)?;
        }
        super::mutes::forget_chat_on(connection, account_id)?;
        super::orders::remember_deletion_on(connection, account_id, by, display_name.as_deref(), signed.as_ref())?;
        Ok(files
            .into_iter()
            .map(|(file_id, owner, recipient, chat_id)| {
                self.file_path(&owner, &recipient, chat_id.as_deref(), &file_id)
            })
            .collect())
    }

    /// After the rows: a blob left behind is unreachable, so a failure is only logged.
    fn delete_blobs(&self, account_id: &str, blobs: &[PathBuf]) {
        files::remove_blobs(blobs);
        let folder = self.file_root.join(account_id);
        for empty in [
            folder.join("saved"),
            folder.join("chat"),
            folder.join("we"),
            folder.join("group"),
            folder,
        ] {
            let _ = std::fs::remove_dir(empty);
        }
    }

    pub(super) fn admin_on(&self, connection: &Connection) -> Result<Option<Account>, BrokerError> {
        let Some(admin_account_id) = &self.admin_account_id else {
            return Ok(None);
        };
        match account_on(connection, admin_account_id) {
            Ok(account) => Ok((account.kind == "person").then_some(account)),
            Err(BrokerError::AccountNotFound) => Ok(None),
            Err(error) => Err(error),
        }
    }
}

/// What a Server Admin command did beyond the database: a deletion's live sockets and blobs, the
/// wipe signals of new orders, the account a new freeze switched off.
#[derive(Default)]
struct CommandEffect {
    removal: Option<Removal>,
    blobs: Vec<PathBuf>,
    wipes: Vec<super::wipes::WipeSignal>,
    frozen: Option<String>,
    mutes_changed: Option<String>,
}

/// What `apply_server_admin_event` leaves for the HTTP layer: the event as recorded, the live sockets
/// a deletion closes, the wipe signals of new orders, and the account a new freeze switched off,
/// whose sockets are told and closed (docs/protocol.md "Frozen accounts").
pub struct ServerAdminApplied {
    pub event: MiniAppEvent,
    pub removal: Option<Removal>,
    pub wipes: Vec<super::wipes::WipeSignal>,
    pub frozen: Option<String>,
    /// The account whose mutes the command changed (docs/protocol.md "Muted chats").
    pub mutes_changed: Option<String>,
}

fn instance_app_on(
    connection: &Connection,
    instance_id: &str,
) -> Result<Option<(String, String, i64)>, BrokerError> {
    connection
        .query_row(queries::SERVER_ADMIN_INSTANCE_APP, [instance_id], |row| {
            Ok((row.get(0)?, row.get(1)?, row.get(2)?))
        })
        .optional()
        .map_err(storage_error)
}

fn command_account_id(value: Option<&Value>) -> Result<String, BrokerError> {
    match value.and_then(Value::as_str) {
        Some(account_id)
            if !account_id.is_empty() && account_id.chars().count() <= ACCOUNT_ID_MAX_LENGTH =>
        {
            Ok(account_id.to_string())
        }
        _ => Err(BrokerError::InvalidInput(
            "account_id must be an account id".to_string(),
        )),
    }
}

fn command_device_id(value: Option<&Value>) -> Result<String, BrokerError> {
    match value.and_then(Value::as_str) {
        Some(device_id) if !device_id.is_empty() => Ok(device_id.to_string()),
        _ => Err(BrokerError::InvalidInput(
            "device_id must be a device id".to_string(),
        )),
    }
}

fn remove_device_on(
    connection: &Connection,
    account_id: &str,
    device_id: &str,
    requester: Option<(&str, &str)>,
) -> Result<bool, BrokerError> {
    ensure_account_exists(connection, account_id)?;
    if requester == Some((account_id, device_id)) {
        return Err(BrokerError::InvalidInput(
            "a device cannot remove itself".to_string(),
        ));
    }
    let trusted = connection
        .query_row(
            queries::SERVER_TRUSTED_DEVICE,
            params![account_id, device_id],
            |_| Ok(()),
        )
        .optional()
        .map_err(storage_error)?;
    if trusted.is_some() {
        return Err(BrokerError::InvalidInput(
            "the device of a server-trusted bot cannot be removed".to_string(),
        ));
    }
    if !device_exists(connection, account_id, device_id)? {
        return Ok(false);
    }
    // docs/protocol.md "Key rotation": removing locks the device out once the account reissues its
    // keys, which are due from now on (when another active device is left to do it).
    super::rotation::mark_rotation_due_on(connection, account_id, device_id, crate::clock::unix_millis())?;
    // docs/protocol.md "System messages": the account hears which device the admin removed.
    let label = super::system_messages::device_label_on(connection, account_id, device_id)?;
    let mut params = super::system_messages::device_params(device_id, label);
    params["by"] = serde_json::Value::String("admin".to_string());
    super::system_messages::post_system_on(
        connection,
        account_id,
        "device.removed",
        super::system_messages::Severity::Security,
        params,
        None,
    )?;
    for statement in [
        queries::DELETE_DEVICE_DELIVERIES,
        queries::DELETE_DEVICE_NONCES,
        queries::DELETE_DEVICE,
    ] {
        connection
            .execute(statement, params![account_id, device_id])
            .map_err(storage_error)?;
    }
    Ok(true)
}

/// Who may be in We: a person (not a bot, declared or server-trusted) that is not `outer`.
pub(super) fn person_on(connection: &Connection, account_id: &str) -> Result<(), BrokerError> {
    if account_on(connection, account_id)?.kind != "person" {
        return Err(BrokerError::InvalidInput("bots cannot join We".to_string()));
    }
    if invites::is_outer_on(connection, account_id)? {
        return Err(BrokerError::InvalidInput(
            "outer accounts cannot join We".to_string(),
        ));
    }
    Ok(())
}

fn add_member_on(connection: &Connection, account_id: &str, now: i64) -> Result<(), BrokerError> {
    person_on(connection, account_id)?;
    connection
        .execute(queries::ADD_WE_MEMBER, params![account_id, now])
        .map_err(storage_error)?;
    Ok(())
}

fn remove_member_on(connection: &Connection, account_id: &str) -> Result<bool, BrokerError> {
    connection
        .execute(queries::REMOVE_WE_MEMBER, [account_id])
        .map(|removed| removed > 0)
        .map_err(storage_error)
}

fn replace_members_on(
    connection: &Connection,
    account_ids: Vec<String>,
    now: i64,
) -> Result<(), BrokerError> {
    if account_ids.len() > WE_MEMBERS_MAX {
        return Err(BrokerError::InvalidInput(format!(
            "We has at most {WE_MEMBERS_MAX} members"
        )));
    }
    let mut seen = HashSet::new();
    let wanted: Vec<String> = account_ids
        .into_iter()
        .filter(|account_id| seen.insert(account_id.clone()))
        .collect();
    for account_id in &wanted {
        person_on(connection, account_id)?;
    }
    let current: HashSet<String> = members_on(connection)?
        .into_iter()
        .map(|member| member.account_id)
        .collect();
    for account_id in current
        .iter()
        .filter(|account_id| !seen.contains(*account_id))
    {
        remove_member_on(connection, account_id)?;
    }
    for account_id in wanted
        .iter()
        .filter(|account_id| !current.contains(*account_id))
    {
        connection
            .execute(queries::ADD_WE_MEMBER, params![account_id, now])
            .map_err(storage_error)?;
    }
    Ok(())
}

pub(super) fn members_on(connection: &Connection) -> Result<Vec<WeMember>, BrokerError> {
    let mut statement = connection
        .prepare(queries::WE_MEMBERS)
        .map_err(storage_error)?;
    statement
        .query_map([], member_from_row)
        .map_err(storage_error)?
        .collect::<Result<Vec<_>, _>>()
        .map_err(storage_error)
}

fn member_from_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<WeMember> {
    Ok(WeMember {
        account_id: row.get(0)?,
        display_name: row.get(1)?,
        added_at: row.get(2)?,
    })
}
