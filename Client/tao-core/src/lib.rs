#![deny(unsafe_op_in_unsafe_fn)]

pub mod baukode;
mod baukode_mobile;
mod crypto;
mod ffi;
mod ffi_baukode;
mod ffi_security;
mod group;
mod identity;
mod mobile;
pub mod orders;
mod protocol;
pub mod transfer_v2;
mod transfer_v2_mobile;
pub mod rotation;

uniffi::setup_scaffolding!();

pub use baukode_mobile::{
    BaukodeCell, BaukodeFailure, BaukodeFigure, BaukodeKind, BaukodePixels, BaukodePlane, BaukodePoint, BaukodeRaster,
    BaukodeReading, BaukodeShape, BaukodeSize, BaukodeSizing, BaukodeStyle,
};
pub use crypto::{CryptoError, decode_b64, encode_b64, padded_length, sha256_base62, sha256_hex};
pub use group::{
    ChatRoute, GroupDocument, GroupDocumentDecision, GroupError, GroupHistoryEntry, GroupLeave,
    GroupLeaveRecord, GroupMembership, GroupMessageRef, GroupRevisionRecord, GroupTimelineItem,
    canonical_group_document, canonical_group_leave, chat_route, effective_group_membership,
    group_addressed_to, group_bot_history, group_document_decision, group_document_hash,
    group_member_at, group_recipients, group_seals_for_bot, is_group_id, is_valid_group_title,
    is_well_formed_group_document, new_group_id, verify_group_document, verify_group_leave,
};
pub use identity::{
    Identity, IdentityError, KeyRotationOutcome, RawKeyExport, TransferPayloadInfo, account_id_for_signing_public_key,
    normalize_server_origin, request_origin, safety_code, verify_envelope_signature, verify_key_bundle_v2,
};
pub use transfer_v2_mobile::{TaoTransferJoin, TaoTransferOffer, TransferV2LinkData};
pub use mobile::{
    CoreError, KeyBundleData, MessageEnvelopeData, PublicIdentity, SignedRequestData, TaoIdentity,
    TransferPayloadInfoData,
};
pub use protocol::{
    AccountRegistration, ENVELOPE_VERSION, KEY_BUNDLE_V2_VERSION, KeyBundle, MessageEnvelope,
    SignedRequest, canonical_key_bundle, canonical_key_bundle_v2, canonical_message,
    canonical_request, canonical_request_v2, canonical_request_v3, envelope_header,
    REQUEST_SIGNER_ACCOUNT, REQUEST_SIGNER_DEVICE,
};
