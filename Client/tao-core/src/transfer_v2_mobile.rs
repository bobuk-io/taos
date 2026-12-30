//! The uniffi face of `transfer_v2` (docs/protocol.md "Account transfer v2") for Android: the
//! private keys and the secret stay inside these objects.

use std::sync::Arc;

use zeroize::Zeroizing;

use crate::crypto::{decode_b64, encode_b64};
use crate::mobile::CoreError;
use crate::transfer_v2::{self, TransferV2Error, TransferV2Join, TransferV2Offer};

impl From<TransferV2Error> for CoreError {
    fn from(error: TransferV2Error) -> Self {
        Self::Operation(error.to_string())
    }
}

/// What a v2 link names, besides its secret and offer key.
#[derive(uniffi::Record)]
pub struct TransferV2LinkData {
    /// The server's normalized origin.
    pub server: String,
    pub transfer_id: String,
}

/// Reads a `taos://link-device` link; an error for anything that is not a valid v2 link.
#[uniffi::export]
pub fn transfer_v2_parse_link(link: String) -> Result<TransferV2LinkData, CoreError> {
    let link = transfer_v2::parse_link(&link)?;
    Ok(TransferV2LinkData { server: link.server.clone(), transfer_id: link.transfer_id.clone() })
}

/// Whether `value` is a `taos://link-device` link at all (valid or not): such a link is read as v2.
#[uniffi::export]
pub fn transfer_v2_is_link(value: String) -> bool {
    value.trim().starts_with("taos://link-device")
}

fn key_32(value: &str) -> Result<[u8; 32], CoreError> {
    decode_b64(value)
        .ok()
        .and_then(|bytes| bytes.try_into().ok())
        .ok_or_else(|| CoreError::Operation("invalid transfer key".to_string()))
}

/// The payload's JSON bytes from a `taos://transfer-account` link (as `TaoIdentity.transfer_link_at`
/// makes it) or its bare base64url body.
fn payload_bytes(transfer_link: &str) -> Result<Zeroizing<Vec<u8>>, CoreError> {
    let body = transfer_link
        .strip_prefix("taos://transfer-account?")
        .map(|query| query.split('&').find_map(|part| part.strip_prefix("payload=")).unwrap_or(""))
        .unwrap_or(transfer_link);
    decode_b64(body)
        .map(Zeroizing::new)
        .map_err(|_| CoreError::Operation("invalid transfer payload".to_string()))
}

/// A's side of one transfer: the offer pair and the secret.
#[derive(uniffi::Object)]
pub struct TaoTransferOffer {
    offer: TransferV2Offer,
}

#[uniffi::export]
impl TaoTransferOffer {
    #[uniffi::constructor]
    pub fn new() -> Result<Arc<Self>, CoreError> {
        Ok(Arc::new(Self { offer: TransferV2Offer::new()? }))
    }

    /// For the shared vectors.
    #[uniffi::constructor]
    pub fn from_keys(offer_private_key: String, secret: String) -> Result<Arc<Self>, CoreError> {
        Ok(Arc::new(Self { offer: TransferV2Offer::from_keys(key_32(&offer_private_key)?, key_32(&secret)?) }))
    }

    pub fn public_key(&self) -> String {
        encode_b64(&self.offer.public_key())
    }

    /// The `taos://link-device` link to show for the broker's `transfer_id`.
    pub fn link(&self, server: String, transfer_id: String) -> String {
        self.offer.link(&server, &transfer_id)
    }

    /// Whether the join the broker reports carries the secret's proof.
    pub fn verify_join(&self, transfer_id: String, public_key: String, label: String, proof: String) -> bool {
        self.offer.verify_join(&transfer_id, &public_key, &label, &proof)
    }

    pub fn code(&self, join_public_key: String) -> Result<String, CoreError> {
        Ok(self.offer.code(&join_public_key)?)
    }

    /// `sealed` for `PUT /v1/transfers/{t}/payload`: the payload of `transfer_link` (a
    /// `taos://transfer-account` link or its body) sealed to the join key.
    pub fn seal_transfer_link(
        &self,
        transfer_id: String,
        join_public_key: String,
        transfer_link: String,
    ) -> Result<String, CoreError> {
        let transfer_link = Zeroizing::new(transfer_link);
        let payload = payload_bytes(&transfer_link)?;
        Ok(self.offer.seal(&transfer_id, &join_public_key, &payload)?)
    }

    /// [`Self::seal_transfer_link`] with a given 12-byte nonce, for the shared vectors.
    pub fn seal_transfer_link_with_nonce(
        &self,
        transfer_id: String,
        join_public_key: String,
        transfer_link: String,
        nonce: String,
    ) -> Result<String, CoreError> {
        let transfer_link = Zeroizing::new(transfer_link);
        let payload = payload_bytes(&transfer_link)?;
        let nonce: [u8; 12] = decode_b64(&nonce)
            .ok()
            .and_then(|bytes| bytes.try_into().ok())
            .ok_or_else(|| CoreError::Operation("invalid nonce".to_string()))?;
        Ok(self.offer.seal_with_nonce(&transfer_id, &join_public_key, &payload, &nonce)?)
    }
}

/// N's side of one transfer: the link, the join pair and the fetch token.
#[derive(uniffi::Object)]
pub struct TaoTransferJoin {
    join: TransferV2Join,
}

#[uniffi::export]
impl TaoTransferJoin {
    #[uniffi::constructor]
    pub fn new(link: String) -> Result<Arc<Self>, CoreError> {
        Ok(Arc::new(Self { join: TransferV2Join::new(transfer_v2::parse_link(&link)?)? }))
    }

    /// For the shared vectors.
    #[uniffi::constructor]
    pub fn from_keys(link: String, join_private_key: String, fetch_token: String) -> Result<Arc<Self>, CoreError> {
        let link = transfer_v2::parse_link(&link)?;
        Ok(Arc::new(Self { join: TransferV2Join::from_keys(link, key_32(&join_private_key)?, fetch_token) }))
    }

    pub fn server(&self) -> String {
        self.join.link().server.clone()
    }

    pub fn transfer_id(&self) -> String {
        self.join.link().transfer_id.clone()
    }

    pub fn public_key(&self) -> String {
        self.join.public_key()
    }

    /// The token of `GET /v1/transfers/{t}/payload?token=`.
    pub fn fetch_token(&self) -> String {
        self.join.fetch_token().to_string()
    }

    pub fn fetch_token_hash(&self) -> String {
        self.join.fetch_token_hash()
    }

    pub fn proof(&self, label: String) -> String {
        self.join.proof(&label)
    }

    /// The body of `POST /v1/transfers/{t}/join`.
    pub fn join_body_json(&self, label: String) -> String {
        self.join.join_body(&label)
    }

    pub fn code(&self) -> Result<String, CoreError> {
        Ok(self.join.code()?)
    }

    /// The payload `sealed` holds, as the base64url body a transfer import reads; an error when it
    /// does not open or names another server than the link.
    pub fn open_payload(&self, sealed: String) -> Result<String, CoreError> {
        Ok(self.join.open_payload(&sealed)?.to_string())
    }
}
