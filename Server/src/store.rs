mod queries;
mod sqlite;

pub use sqlite::{
    AvatarVideoFile, Broker, BrokerError, CIRCLE_MEMBER, CIRCLE_OUTER, DevicePushToken,
    DeviceVoipToken, GroupsChanged, InviteCreate, ReadReport, RegistrationMode, Removal, ServerAdminApplied,
    Ciphertext, StoredFile, WeDelivery, create_private, TransferError, TransferJoin, TransferSeal,
    REQUEST_MAX_TRANSFER_SECONDS, WipeBy, WipeSignal, SignedOrderRequest, WipeOrderBody, DeletionStatementBody, canonical_device_wipe, canonical_account_delete, says_last_device, SystemPosted, system_posted, normalize_public_url, open_invite_token, parse_circle, seal_invite_token,
};

#[cfg(test)]
use crate::bot_crypto;
#[cfg(test)]
use crate::crypto::{
    CryptoError, account_id_from_signing_key, decode_b64, sha256_hex, verify_ed25519,
};
#[cfg(test)]
use crate::protocol::*;
#[cfg(test)]
#[cfg(test)]
use rusqlite::Connection;
#[cfg(test)]
use sqlite::{ensure_message_sequence_column, subscription_key};

#[cfg(test)]
pub(crate) use sqlite::check_device_key_for_test;

include!("store_tests.rs");
