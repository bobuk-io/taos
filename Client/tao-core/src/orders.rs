//! docs/protocol.md "Signed orders (schema 43)": a device erases itself, or leaves a deleted account,
//! only on a wipe order or a deletion statement signed by its own account or by the server admin it
//! pinned. Beside an order the broker hands out its `signer` — the key that signed and that account's
//! key chain — so a device that is cut off checks it without asking anyone.
//!
//! `chain_extends` is the one rule for replacing a key chain a device holds (the held chain with
//! records added at the end); `key_rotated` uses it, and so do the orders. The shared vectors
//! (`tests/vectors/envelope_vectors.json`, `signed_orders`) run against all of it.

use serde::{Deserialize, Serialize};

use crate::{
    crypto::{self, decode_b64},
    rotation::{KeyRotation, key_chain_from_json, key_chain_problem},
};

pub const DEVICE_WIPE_CANON: &str = "tao-silence:device-wipe:v1";
pub const ACCOUNT_DELETE_CANON: &str = "tao-silence:account-delete:v1";

/// `ordered_by` / `deleted_by`: the account itself or the server admin.
const ORDERED_BY: [&str; 2] = ["account", "admin"];

/// A wipe order, as `{"order": …}` carries it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WipeOrder {
    pub account_id: String,
    pub device_id: String,
    pub ordered_by: String,
    pub signer_account_id: String,
    pub ordered_at: i64,
    pub signature: String,
}

/// A deletion statement, as `{"statement": …}` carries it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DeletionStatement {
    pub account_id: String,
    pub deleted_by: String,
    pub signer_account_id: String,
    pub issued_at: i64,
    pub signature: String,
}

/// What the device holds that an order is checked against: its own account, device and key
/// (`key_generation` and `held_chain`, its own chain up to that generation, `[]` when it does not
/// know it), and the server admin it pinned with the admin's chain as far as it knows it.
#[derive(Debug, Clone, Default)]
pub struct Holder {
    pub account_id: String,
    pub device_id: String,
    pub signing_public_key: String,
    pub key_generation: u32,
    pub held_chain: Vec<KeyRotation>,
    pub pinned_admin: Option<String>,
    pub admin_held_chain: Vec<KeyRotation>,
}

/// Whether `offered` is `held` or `held` with records added at the end: at least as long, and its
/// first `held.len()` records equal to `held`'s, field for field.
pub fn chain_extends(held: &[KeyRotation], offered: &[KeyRotation]) -> bool {
    offered.len() >= held.len() && held.iter().zip(offered).all(|(a, b)| a == b)
}

/// Whether `chain` goes past `key_generation` and its key at that generation is
/// `signing_public_key`: the device's own key, from which the newer ones follow.
pub fn passes_through(chain: &[KeyRotation], key_generation: u32, signing_public_key: &str) -> bool {
    let generation = key_generation as usize;
    if chain.len() <= generation {
        return false;
    }
    if generation == 0 {
        chain[0].previous_signing_public_key == signing_public_key
    } else {
        chain[generation - 1].signing_public_key == signing_public_key
    }
}

pub fn canonical_device_wipe(order: &WipeOrder) -> String {
    format!(
        "{DEVICE_WIPE_CANON}\naccount-id:{}\ndevice-id:{}\nordered-by:{}\nsigner-account-id:{}\nordered-at:{}",
        order.account_id, order.device_id, order.ordered_by, order.signer_account_id, order.ordered_at
    )
}

pub fn canonical_account_delete(statement: &DeletionStatement) -> String {
    format!(
        "{ACCOUNT_DELETE_CANON}\naccount-id:{}\ndeleted-by:{}\nsigner-account-id:{}\nissued-at:{}",
        statement.account_id, statement.deleted_by, statement.signer_account_id, statement.issued_at
    )
}

fn verifies(public_key: &str, message: &[u8], signature: &str) -> bool {
    let (Ok(key), Ok(signature)) = (decode_b64(public_key), decode_b64(signature)) else {
        return false;
    };
    key.len() == 32 && crypto::verify(&key, message, &signature).is_ok()
}

fn signer_problem(
    by: &str,
    signer: &serde_json::Value,
    signer_account_id: &str,
    canon: &str,
    signature: &str,
    holder: &Holder,
) -> Option<&'static str> {
    let (Some(account_id), Some(key)) = (
        signer.get("account_id").and_then(serde_json::Value::as_str),
        signer.get("signing_public_key").and_then(serde_json::Value::as_str),
    ) else {
        return Some("the order's signer is malformed");
    };
    let Some(chain) = key_chain_from_json(signer.get("key_chain")) else {
        return Some("the order's signer is malformed");
    };
    if account_id != signer_account_id {
        return Some("the signer is not the one the order names");
    }
    if key_chain_problem(account_id, &chain, key, None).is_some() {
        return Some("the signer's key chain does not hold");
    }
    if !verifies(key, canon.as_bytes(), signature) {
        return Some("the order's signature does not verify");
    }
    if by == "account" {
        if account_id != holder.account_id {
            return Some("an account order signed by another account");
        }
        if key == holder.signing_public_key {
            return None;
        }
        if !passes_through(&chain, holder.key_generation, &holder.signing_public_key) {
            return Some("the signer's key chain does not go on from this device's key");
        }
        if !chain_extends(&holder.held_chain, &chain) {
            return Some("the signer's key chain does not extend the one this device holds");
        }
        return None;
    }
    let Some(pinned) = holder.pinned_admin.as_deref() else {
        return Some("this device has no pinned server admin");
    };
    if account_id != pinned {
        return Some("an admin order not signed by the pinned server admin");
    }
    if !chain_extends(&holder.admin_held_chain, &chain) {
        return Some("the admin's key chain does not extend the one this device holds");
    }
    None
}

/// Why the wipe order (with its `signer`, the JSON object the broker puts beside it) does not let
/// this device erase itself, or `None` when it does.
pub fn wipe_order_problem(order: &WipeOrder, signer: &serde_json::Value, holder: &Holder) -> Option<&'static str> {
    if order.account_id != holder.account_id {
        return Some("the order names another account");
    }
    if order.device_id != holder.device_id {
        return Some("the order names another device");
    }
    if !ORDERED_BY.contains(&order.ordered_by.as_str()) {
        return Some("the order's ordered_by is unknown");
    }
    signer_problem(
        &order.ordered_by,
        signer,
        &order.signer_account_id,
        &canonical_device_wipe(order),
        &order.signature,
        holder,
    )
}

/// Why the deletion statement does not let this device leave the account, or `None` when it does.
pub fn deletion_statement_problem(
    statement: &DeletionStatement,
    signer: &serde_json::Value,
    holder: &Holder,
) -> Option<&'static str> {
    if statement.account_id != holder.account_id {
        return Some("the statement names another account");
    }
    if !ORDERED_BY.contains(&statement.deleted_by.as_str()) {
        return Some("the statement's deleted_by is unknown");
    }
    signer_problem(
        &statement.deleted_by,
        signer,
        &statement.signer_account_id,
        &canonical_account_delete(statement),
        &statement.signature,
        holder,
    )
}

/// Whether a `401 key_rotated`'s `key_chain` proves a rotation past what the device holds: it holds
/// for the account (ending at its own last key), goes on from the device's own key past its
/// generation, and extends the held chain.
pub fn key_rotated_proven(
    account_id: &str,
    signing_public_key: &str,
    key_generation: u32,
    held_chain: &[KeyRotation],
    key_chain: &[KeyRotation],
) -> bool {
    let Some(last) = key_chain.last() else {
        return false;
    };
    passes_through(key_chain, key_generation, signing_public_key)
        && key_chain_problem(account_id, key_chain, &last.signing_public_key, None).is_none()
        && chain_extends(held_chain, key_chain)
}

/// A holder from the JSON the vectors and the mobile bridge use: `account_id`, `device_id`,
/// `signing_public_key`, `key_generation`, `held_chain`, `pinned_admin` (or null) and
/// `admin_held_chain`; `None` when a field is malformed.
pub fn holder_from_json(value: &serde_json::Value) -> Option<Holder> {
    let text = |name: &str| value.get(name).and_then(serde_json::Value::as_str).map(str::to_string);
    Some(Holder {
        account_id: text("account_id")?,
        device_id: text("device_id").unwrap_or_default(),
        signing_public_key: text("signing_public_key")?,
        key_generation: u32::try_from(value.get("key_generation").and_then(serde_json::Value::as_u64).unwrap_or(0))
            .ok()?,
        held_chain: key_chain_from_json(value.get("held_chain"))?,
        pinned_admin: text("pinned_admin").filter(|pin| !pin.is_empty()),
        admin_held_chain: key_chain_from_json(value.get("admin_held_chain"))?,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn vectors() -> serde_json::Value {
        let all: serde_json::Value =
            serde_json::from_str(include_str!("../tests/vectors/envelope_vectors.json")).expect("vectors parse");
        all["signed_orders"].clone()
    }

    fn chain(value: &serde_json::Value) -> Vec<KeyRotation> {
        key_chain_from_json(Some(value)).expect("a chain")
    }

    #[test]
    fn canons_match_the_vectors() {
        let vectors = vectors();
        let order: WipeOrder = serde_json::from_value(vectors["wipe_orders"][0]["order"].clone()).unwrap();
        assert_eq!(canonical_device_wipe(&order), vectors["canonical_wipe"].as_str().unwrap());
        let statement: DeletionStatement =
            serde_json::from_value(vectors["deletion_statements"][0]["statement"].clone()).unwrap();
        assert_eq!(canonical_account_delete(&statement), vectors["canonical_delete"].as_str().unwrap());
    }

    #[test]
    fn wipe_orders_and_statements_follow_the_vectors() {
        let vectors = vectors();
        for case in vectors["wipe_orders"].as_array().unwrap() {
            let order: WipeOrder = serde_json::from_value(case["order"].clone()).unwrap();
            let holder = holder_from_json(&case["holder"]).unwrap();
            let problem = wipe_order_problem(&order, &case["signer"], &holder);
            assert_eq!(problem.is_none(), case["valid"].as_bool().unwrap(), "{}: {problem:?}", case["name"]);
        }
        for case in vectors["deletion_statements"].as_array().unwrap() {
            let statement: DeletionStatement = serde_json::from_value(case["statement"].clone()).unwrap();
            let holder = holder_from_json(&case["holder"]).unwrap();
            let problem = deletion_statement_problem(&statement, &case["signer"], &holder);
            assert_eq!(problem.is_none(), case["valid"].as_bool().unwrap(), "{}: {problem:?}", case["name"]);
        }
    }

    #[test]
    fn chain_extends_and_key_rotated_follow_the_vectors() {
        let vectors = vectors();
        for case in vectors["chain_extends"].as_array().unwrap() {
            assert_eq!(
                chain_extends(&chain(&case["held"]), &chain(&case["offered"])),
                case["extends"].as_bool().unwrap(),
                "{}",
                case["name"]
            );
        }
        for case in vectors["key_rotated"].as_array().unwrap() {
            let holder = holder_from_json(&case["holder"]).unwrap();
            assert_eq!(
                key_rotated_proven(
                    &holder.account_id,
                    &holder.signing_public_key,
                    holder.key_generation,
                    &holder.held_chain,
                    &chain(&case["key_chain"]),
                ),
                case["proven"].as_bool().unwrap(),
                "{}",
                case["name"]
            );
        }
    }
}
