//! docs/protocol.md "Device request keys" (schema 44) and "Request canon v3": every device has an
//! Ed25519 request key of its own, published with its package key in a certificate v2 the account
//! and the request key both sign. A device whose certificate v2 the broker holds is bound: only its
//! request key signs for it from then on, and only that key replaces its certificate. A v3 request
//! names the origin it was signed for and whose key signed it.

use rusqlite::{Connection, OptionalExtension, params};

use super::invites::normalize_origin;
use super::{Broker, BrokerError, storage_error};
use crate::crypto::{decode_b64, verify_ed25519};
use crate::protocol::{DeviceKey, DEVICE_KEY_V2_VERSION, RequestV3, canonical_device_key, canonical_device_key_v2};

/// TAO_REQUEST_HOST_ALIASES, normalized; an entry that is not an origin is logged and skipped.
pub(super) fn request_host_aliases_from_env() -> Vec<String> {
    parse_host_aliases(std::env::var("TAO_REQUEST_HOST_ALIASES").ok().as_deref())
}

/// Comma-separated origins, each normalized as `public_url` is but with `http://` for any host.
pub(super) fn parse_host_aliases(value: Option<&str>) -> Vec<String> {
    value
        .unwrap_or("")
        .split(',')
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .filter_map(|value| {
            let origin = normalize_origin(value, true);
            if origin.is_none() {
                eprintln!("TAO_REQUEST_HOST_ALIASES: not an origin, skipped: {value}");
            }
            origin
        })
        .collect()
}

/// A bound device: its request key and the account generation its certificate v2 names.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct DeviceBinding {
    pub(super) request_public_key: String,
    pub(super) key_generation: u32,
}

/// The binding of `(account_id, device_id)`; `None` when the device is not bound or not there.
pub(super) fn device_binding_on(
    connection: &Connection,
    account_id: &str,
    device_id: &str,
) -> Result<Option<DeviceBinding>, BrokerError> {
    connection
        .query_row(
            "SELECT request_public_key, COALESCE(device_key_generation, 0) FROM devices
             WHERE account_id = ?1 AND device_id = ?2 AND request_public_key IS NOT NULL",
            params![account_id, device_id],
            |row| {
                Ok(DeviceBinding {
                    request_public_key: row.get(0)?,
                    key_generation: row.get(1)?,
                })
            },
        )
        .optional()
        .map_err(storage_error)
}

fn is_32_bytes(key: &str) -> bool {
    decode_b64(key).map(|bytes| bytes.len()).ok() == Some(32)
}

/// Checks `key` for `(account_id, device_id)` under the account's current `signing_public_key`,
/// whose generation is `generation`: a v1 certificate under the key; a v2 one with both keys 32
/// bytes, a positive `issued_at`, `key_generation` the current one (`401 key_rotated` otherwise) and
/// both signatures over its canon.
pub(super) fn check_device_key(
    account_id: &str,
    device_id: &str,
    signing_public_key: &str,
    generation: u32,
    key: &DeviceKey,
) -> Result<(), BrokerError> {
    match key.version {
        None | Some(1) => {
            if !is_32_bytes(&key.public_key) || key.signature.is_empty() {
                return Err(BrokerError::InvalidInput(
                    "device_key must have a 32-byte public_key and a signature".to_string(),
                ));
            }
            verify_ed25519(
                signing_public_key,
                canonical_device_key(account_id, device_id, &key.public_key).as_bytes(),
                &key.signature,
            )?;
            Ok(())
        }
        Some(DEVICE_KEY_V2_VERSION) => {
            let (Some(request_key), Some(package_key), Some(key_generation), Some(issued_at), Some(request_signature)) = (
                key.request_public_key.as_deref(),
                key.package_public_key.as_deref(),
                key.key_generation,
                key.issued_at,
                key.request_signature.as_deref(),
            ) else {
                return Err(BrokerError::InvalidInput(
                    "a version 2 device_key needs request_public_key, package_public_key, key_generation, \
                     issued_at, signature and request_signature"
                        .to_string(),
                ));
            };
            if !is_32_bytes(request_key)
                || !is_32_bytes(package_key)
                || issued_at <= 0
                || key.signature.is_empty()
                || (!key.public_key.is_empty() && key.public_key != package_key)
            {
                return Err(BrokerError::InvalidInput(
                    "a version 2 device_key needs two 32-byte keys, a positive issued_at and its signatures"
                        .to_string(),
                ));
            }
            if key_generation != generation {
                // The key that certified it is not the account's current one. The chain is filled
                // in by `store_device_key_on`, which has the connection.
                return Err(BrokerError::KeyRotated(generation, Box::new(serde_json::Value::Null)));
            }
            let canon = canonical_device_key_v2(
                account_id,
                device_id,
                request_key,
                package_key,
                key_generation,
                issued_at,
            );
            verify_ed25519(signing_public_key, canon.as_bytes(), &key.signature)?;
            verify_ed25519(request_key, canon.as_bytes(), request_signature)?;
            Ok(())
        }
        Some(_) => Err(BrokerError::InvalidInput("unknown device_key version".to_string())),
    }
}

/// Checks a certificate (`check_device_key`) and stores it as the device's. A bound device takes
/// only a version 2 one: a v1 certificate would unbind it.
pub(super) fn store_device_key_on(
    connection: &Connection,
    account_id: &str,
    device_id: &str,
    signing_public_key: &str,
    generation: u32,
    key: &DeviceKey,
) -> Result<(), BrokerError> {
    match check_device_key(account_id, device_id, signing_public_key, generation, key) {
        // The same `401 key_rotated` as everywhere: the generation and the account's key chain
        // (docs/protocol.md "Signed orders").
        Err(BrokerError::KeyRotated(generation, _)) => {
            let chain = super::rotation::key_chain_on(connection, account_id)?;
            return Err(BrokerError::KeyRotated(generation, Box::new(serde_json::json!(chain))));
        }
        result => result?,
    }
    if !key.is_v2() {
        if device_binding_on(connection, account_id, device_id)?.is_some() {
            return Err(BrokerError::InvalidInput(
                "a device with a request key keeps a version 2 device_key".to_string(),
            ));
        }
        connection
            .execute(
                "UPDATE devices SET device_public_key = ?3, device_key_signature = ?4
                 WHERE account_id = ?1 AND device_id = ?2",
                params![account_id, device_id, key.public_key, key.signature],
            )
            .map_err(storage_error)?;
        return Ok(());
    }
    connection
        .execute(
            "UPDATE devices SET device_public_key = ?3, device_key_signature = ?4, request_public_key = ?5,
                device_key_version = ?6, device_key_generation = ?7, device_key_issued_at = ?8,
                request_signature = ?9
             WHERE account_id = ?1 AND device_id = ?2",
            params![
                account_id,
                device_id,
                key.package_public_key,
                key.signature,
                key.request_public_key,
                DEVICE_KEY_V2_VERSION,
                key.key_generation,
                key.issued_at,
                key.request_signature,
            ],
        )
        .map_err(storage_error)?;
    Ok(())
}

/// The certificate a device row holds, as the broker gives it out: v2 (with `public_key`, the package
/// key, for readers from before), v1, or `None`.
#[allow(clippy::too_many_arguments)]
pub(super) fn device_key_from_columns(
    public_key: Option<String>,
    signature: Option<String>,
    version: Option<u32>,
    request_public_key: Option<String>,
    key_generation: Option<u32>,
    issued_at: Option<i64>,
    request_signature: Option<String>,
) -> Option<DeviceKey> {
    let (public_key, signature) = (public_key?, signature?);
    if version == Some(DEVICE_KEY_V2_VERSION) {
        return Some(DeviceKey {
            version,
            public_key: public_key.clone(),
            request_public_key,
            package_public_key: Some(public_key),
            key_generation,
            issued_at,
            signature,
            request_signature,
        });
    }
    Some(DeviceKey::v1(public_key, signature))
}

/// [`check_device_key`] for the shared vectors' tests.
#[cfg(test)]
pub(crate) fn check_device_key_for_test(
    account_id: &str,
    device_id: &str,
    signing_public_key: &str,
    generation: u32,
    key: &DeviceKey,
) -> Result<(), BrokerError> {
    check_device_key(account_id, device_id, signing_public_key, generation, key)
}

impl Broker {
    /// docs/protocol.md "Request canon v3": the signed origin is the broker's `public_url`, one of
    /// `TAO_REQUEST_HOST_ALIASES`, or — for a broker without a `public_url` — `https://` or `http://`
    /// with the request's own `Host`. `401 wrong_host` otherwise.
    pub(super) fn check_request_host(&self, v3: &RequestV3) -> Result<(), BrokerError> {
        let host = v3.host.as_str();
        let accepted = match self.public_url() {
            Some(public_url) => public_url == host,
            None => v3.arrived_host.as_deref().is_some_and(|arrived| {
                ["https", "http"].iter().any(|scheme| {
                    normalize_origin(&format!("{scheme}://{arrived}"), true).as_deref() == Some(host)
                })
            }),
        } || self.request_host_aliases.iter().any(|alias| alias == host);
        if accepted {
            Ok(())
        } else {
            Err(BrokerError::WrongHost(self.public_url().map(str::to_string)))
        }
    }

    #[cfg(test)]
    pub(crate) fn with_request_host_aliases(mut self, aliases: &str) -> Self {
        self.request_host_aliases = parse_host_aliases(Some(aliases));
        self
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn aliases_are_normalized_and_take_http_for_any_host() {
        assert_eq!(
            parse_host_aliases(Some(" HTTP://Tao-Silence:1033 , https://Old.Example.org:443/,nonsense, ")),
            vec!["http://tao-silence:1033".to_string(), "https://old.example.org".to_string()]
        );
        assert!(parse_host_aliases(None).is_empty());
    }
}
