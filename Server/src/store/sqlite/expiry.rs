//! docs/protocol.md "Registration": the broker forgets the devices an account stopped using long ago.

use std::collections::{BTreeMap, HashSet};

use rusqlite::params;

use super::system_messages::{self, Severity};
use super::{Broker, BrokerError, queries, storage_error};

/// How many different labels the system message names; the rest are counted.
const LABELS_NAMED: usize = 10;

impl Broker {
    /// Forgets every sleeping device unseen for `idle_seconds` of an account that used another one
    /// since; `connected` ones stay. An account nobody has used for that long keeps all it has, and
    /// so do bots. Unlike a removal by the admin it locks nobody out and the account's keys stay: a
    /// device that is used again registers anew at its next start.
    ///
    /// A device ordered to erase itself goes too, without a word, once no push can reach it: its order
    /// stays (`device_wipes`), so it is still told to erase itself if it ever connects.
    pub fn forget_idle_devices(
        &self,
        idle_seconds: i64,
        connected: &HashSet<(String, String)>,
    ) -> Result<Vec<(String, String)>, BrokerError> {
        let seen_before = crate::clock::unix_millis() - idle_seconds * 1000;
        let mut connection = self.connection();
        let transaction = connection.transaction().map_err(storage_error)?;
        let idle: Vec<(String, String, String, bool)> = {
            let mut statement = transaction
                .prepare(queries::FORGOTTEN_DEVICES)
                .map_err(storage_error)?;
            statement
                .query_map([seen_before], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?)))
                .map_err(storage_error)?
                .collect::<Result<Vec<_>, _>>()
                .map_err(storage_error)?
        };
        let mut forgotten = Vec::new();
        let mut labels: BTreeMap<String, Vec<String>> = BTreeMap::new();
        for (account_id, device_id, label, active) in idle {
            let key = (account_id, device_id);
            if connected.contains(&key) {
                continue;
            }
            for statement in [
                queries::DELETE_DEVICE_DELIVERIES,
                queries::DELETE_DEVICE_NONCES,
                queries::DELETE_DEVICE,
            ] {
                transaction
                    .execute(statement, params![key.0, key.1])
                    .map_err(storage_error)?;
            }
            if active {
                labels.entry(key.0.clone()).or_default().push(label);
            }
            forgotten.push(key);
        }
        for (account_id, labels) in labels {
            system_messages::post_system_on(
                &transaction,
                &account_id,
                "devices.forgotten",
                Severity::Info,
                serde_json::json!({ "count": labels.len(), "devices": named(&labels) }),
                None,
            )?;
        }
        transaction.commit().map_err(storage_error)?;
        Ok(forgotten)
    }
}

/// `iPhone ×3, Mac`: each label once, in order, with how many devices have it.
fn named(labels: &[String]) -> String {
    let mut counts: BTreeMap<&str, usize> = BTreeMap::new();
    for label in labels {
        *counts.entry(label.trim()).or_default() += 1;
    }
    let mut names: Vec<String> = counts
        .iter()
        .take(LABELS_NAMED)
        .map(|(label, count)| match count {
            1 => label.to_string(),
            count => format!("{label} ×{count}"),
        })
        .collect();
    let unnamed: usize = counts.values().skip(LABELS_NAMED).sum();
    if unnamed > 0 {
        names.push(format!("+{unnamed}"));
    }
    names.join(", ")
}

#[cfg(test)]
mod tests {
    use super::named;

    #[test]
    fn labels_are_named_once_and_the_rest_counted() {
        let labels = |names: &[&str]| names.iter().map(|name| name.to_string()).collect::<Vec<_>>();
        assert_eq!(named(&labels(&["Mac", "iPhone", "Mac "])), "Mac ×2, iPhone");
        let many: Vec<String> = (10..23).map(|n| format!("d{n}")).collect();
        assert_eq!(named(&many), "d10, d11, d12, d13, d14, d15, d16, d17, d18, d19, +3");
    }
}
