#ifndef TAO_CORE_H
#define TAO_CORE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct TaoIdentityHandle TaoIdentityHandle;

uint32_t tao_core_abi_version(void);
void tao_core_string_free(char *value);

int32_t tao_identity_generate(TaoIdentityHandle **identity_out, char **error_out);
int32_t tao_identity_import_raw(const char *raw_export_json, TaoIdentityHandle **identity_out, char **error_out);
int32_t tao_identity_import_transfer(const char *payload, TaoIdentityHandle **identity_out, char **error_out);
void tao_identity_destroy(TaoIdentityHandle *identity);

int32_t tao_identity_export_raw_json(const TaoIdentityHandle *identity, char **output_json, char **error_out);
int32_t tao_identity_public_json(const TaoIdentityHandle *identity, char **output_json, char **error_out);
int32_t tao_identity_registration_json(const TaoIdentityHandle *identity, const char *display_name, char **output_json, char **error_out);
int32_t tao_identity_sign_request_json(const TaoIdentityHandle *identity, const char *input_json, char **output_json, char **error_out);
int32_t tao_identity_sign_request_v2_json(const TaoIdentityHandle *identity, const char *input_json, char **output_json, char **error_out);
int32_t tao_identity_message_envelope_json(const TaoIdentityHandle *identity, const char *input_json, char **output_json, char **error_out);
int32_t tao_identity_decrypt_json(const TaoIdentityHandle *identity, const char *input_json, char **output_json, char **error_out);

/* docs/client.md "Message authenticity": whether an envelope was signed by the given key (result_out: 1 or 0), and the account id a signing key names. */
int32_t tao_envelope_signature_verify_json(const char *input_json, int32_t *result_out, char **error_out);
int32_t tao_account_id_for_signing_key(const char *signing_public_key, char **output, char **error_out);

/* docs/client.md "Key pinning and the safety code": whether an account's keys and key bundle v2 are its own (result_out: 1 or 0), the 60-digit safety code of two accounts, and this identity's own bundle (issued_at in ms, 0 = now). */
int32_t tao_key_bundle_verify_json(const char *input_json, int32_t *result_out, char **error_out);
int32_t tao_safety_code(const char *a_signing_public_key, const char *a_encryption_public_key, const char *b_signing_public_key, const char *b_encryption_public_key, char **output, char **error_out);
int32_t tao_identity_key_bundle_json(const TaoIdentityHandle *identity, int64_t issued_at, char **output_json, char **error_out);

/* docs/protocol.md "Account Transfer QR": what a transfer link moves — {"account_id","server_url","created_at","device_id","label"}, no keys; refused when expired or without server_url ("this transfer QR has no server address"). */
int32_t tao_transfer_payload_info_json(const char *payload, char **output_json, char **error_out);
/* docs/protocol.md "The broker's public address": a server origin, normalized (https, or http on this machine). */
int32_t tao_normalize_server_origin(const char *value, char **output, char **error_out);
/* docs/protocol.md "Reports": base64url of the key that opens one envelope ({"nonce","ciphertext"}) addressed to this identity. */
int32_t tao_identity_message_key_for_envelope(const TaoIdentityHandle *identity, const char *input_json, char **output, char **error_out);

/* docs/protocol.md "Key rotation and device keys": whether a key chain holds ({"account_id","key_chain","signing_public_key","encryption_public_key"?}), its signing keys ([{"key","retired_at"}]), an envelope under the signer's chain ({"envelope","signer_account_id","signing_public_key","key_chain"}), a bundle under a key without the id comparison; this identity with a device key, its device key certificate, reissuing the keys ({"body","left_out"} and the new identity, from the GET /v1/devices answer) and taking a key package (the GET /v1/devices/{id}/key-package answer). tao_identity_public_json adds "key_generation" and "has_device_key". */
int32_t tao_key_chain_verify_json(const char *input_json, int32_t *result_out, char **error_out);
int32_t tao_key_chain_signing_keys_json(const char *input_json, char **output_json, char **error_out);
int32_t tao_envelope_verify_for_account_json(const char *input_json, int32_t *result_out, char **error_out);
int32_t tao_key_bundle_signature_verify_json(const char *input_json, int32_t *result_out, char **error_out);
int32_t tao_identity_with_device_key(const TaoIdentityHandle *identity, TaoIdentityHandle **identity_out, char **error_out);
int32_t tao_identity_device_key_json(const TaoIdentityHandle *identity, const char *device_id, char **output_json, char **error_out);
int32_t tao_identity_rotate_json(const TaoIdentityHandle *identity, const char *devices_json, const char *own_device_id, TaoIdentityHandle **identity_out, char **output_json, char **error_out);
int32_t tao_identity_rotation_leaves_out_json(const TaoIdentityHandle *identity, const char *devices_json, const char *own_device_id, char **output_json, char **error_out);
int32_t tao_identity_install_key_package_json(const TaoIdentityHandle *identity, const char *response_json, const char *device_id, TaoIdentityHandle **identity_out, char **error_out);

/* docs/group-chats.md §6.1, groups (Rust: src/group.rs): one JSON object in, JSON, a plain string or 1/0 (result_out) out.
   A document is its wire JSON ({"group_id","revision","previous","admin_account_id","title","archived","members","bot_account_id","issued_at","signature"});
   a leave {"group_id"?,"account_id","revision","issued_at","signature"}; a revision or leave record the same plus "after_sequence".
   A signer that reissued its keys is checked with its "key_chain" (absent or null for none), as tao_envelope_verify_for_account_json. */
int32_t tao_group_new_id(char **output, char **error_out);
int32_t tao_group_title_valid(const char *title, int32_t *result_out, char **error_out);
int32_t tao_group_document_canonical_json(const char *document_json, char **output, char **error_out);
int32_t tao_group_document_hash_json(const char *document_json, char **output, char **error_out);
/* {"document","signing_public_key","key_chain"}: well formed and signed by its admin (the key its admin_account_id names, or its chain). */
int32_t tao_group_document_verify_json(const char *input_json, int32_t *result_out, char **error_out);
/* {"group_id","statement","signing_public_key","key_chain"}: signed by the leaver itself. */
int32_t tao_group_leave_verify_json(const char *input_json, int32_t *result_out, char **error_out);
/* {"document","signing_public_key","admin_key_chain","applied","server_admin_account_id","previous_admin_signing_public_key","previous_admin_key_chain"} -> apply | foreign_admin | same | invalid | other_group_admin | rollback | previous_mismatch | hand_over */
int32_t tao_group_document_decision_json(const char *input_json, char **output, char **error_out);
/* {"document","leaves","deleted"} -> {"members","bot_account_id"}; leaves already verified. */
int32_t tao_group_effective_membership_json(const char *input_json, char **output_json, char **error_out);
/* {"envelope_chat_id","payload_chat"} -> {"route":"direct"|"we"|"group"|"drop","group_id"} */
int32_t tao_chat_route_json(const char *input_json, char **output_json, char **error_out);
/* {"account_id","server_sequence","revisions","leaves"}: a member when the broker stored the copy. */
int32_t tao_group_member_at_json(const char *input_json, int32_t *result_out, char **error_out);
/* {"account_id","server_sequence","revisions"}: in We when the broker stored the copy (no list: yes). */
int32_t tao_we_member_at_json(const char *input_json, int32_t *result_out, char **error_out);
/* {"author_account_id","chat_revision","revisions","leaves","sent_at","required_from"} ->
   "accept"|"legacy"|"hold"|"mismatch"|"not_member"|"removed"|"outdated" (docs/group-chats.md §4.3). */
int32_t tao_chat_revision_verdict_json(const char *input_json, char **output_json, char **error_out);
/* {"document","previous","signing_public_key","key_chain"} (the previous admin's key): a hand-over that holds. */
int32_t tao_group_hand_over_verify_json(const char *input_json, int32_t *result_out, char **error_out);
/* {"document","previous"}: structurally hands previous over to a new admin. */
int32_t tao_group_is_hand_over_json(const char *input_json, int32_t *result_out, char **error_out);
/* {"kind","addressed_to","bot_account_id","target":{"author_account_id","addressed_to"}}: whether the bot gets a copy. */
int32_t tao_group_seals_for_bot_json(const char *input_json, int32_t *result_out, char **error_out);
/* {"membership":{"members","bot_account_id"},"own_account_id","seal_for_bot"} -> the account ids to seal for. */
int32_t tao_group_recipients_json(const char *input_json, char **output_json, char **error_out);
/* {"sender_account_id","mentioned","bot_account_id","thread_root"} -> addressed_to. */
int32_t tao_group_addressed_to_json(const char *input_json, char **output_json, char **error_out);
/* {"timeline":[entry + "addressed_to","deleted"],"bot_account_id"} -> the history array of the bot's copy. */
int32_t tao_group_bot_history_json(const char *input_json, char **output_json, char **error_out);
/* The admin signs a document (title trimmed, people sorted and deduplicated first); a member signs its leave ({"group_id","revision","issued_at"}). */
int32_t tao_identity_sign_group_document_json(const TaoIdentityHandle *identity, const char *document_json, char **output_json, char **error_out);
int32_t tao_identity_sign_group_leave_json(const TaoIdentityHandle *identity, const char *input_json, char **output_json, char **error_out);
int32_t tao_identity_sign_group_hand_over_json(const TaoIdentityHandle *identity, const char *input_json, char **output_json, char **error_out);

/* Baukode/README.md, the code of shapes and colors shown instead of a QR code (Rust: src/baukode). What is read is untrusted input.
   pixel formats: 0 RGBA, 1 BGRA, four bytes a pixel, the fourth ignored when reading and 255 when drawing.
   A failure of raster and read says "<code>: <message>": bad-picture (sizes, stride and length do not go together, or over 64 million pixels), bad-pixels (not 16 to 4096), or a code of write. */
/* Frees pixels of tao_baukode_raster; length as it was given. */
void tao_core_bytes_free(uint8_t *bytes, size_t length);
/* {"palette":[[r,g,b] of black, blue, yellow, red, cream],"frame","field","line","circle_radius","dot_radius"}, in cells. */
int32_t tao_baukode_style_json(char **output_json, char **error_out);
/* {"text","width"?,"height"?,"aspect"?,"mark"?}: both sides (7 to 24 cells), or width / height, or the smallest square; mark 0 to 255, kept by a contact link only ->
   {"ok":true,"width","height","kind":"contact"|"invite"|"transfer"|"safety"|"text","cells":[{"color":0-4,"shape":"square"|"circle"|"triangle"|"reference","corner":0-3}]} in reading order;
   corner: a triangle's right angle, 0 top left, 1 top right, 2 bottom right, 3 bottom left; or, also with status 0,
   {"ok":false,"code":"empty"|"bad-text"|"bad-size"|"too-small"|"too-long","message","needs":{"width","height"} that would do | null}. */
int32_t tao_baukode_write_json(const char *input_json, char **output_json, char **error_out);
/* The same input as opaque pixels, rows without gaps; pixels: the longer side with the cream field. */
int32_t tao_baukode_raster(const char *input_json, int32_t pixels, int32_t format, uint8_t **bytes_out, size_t *length_out, int32_t *width_out, int32_t *height_out, char **error_out);
/* Finds and reads a figure at any turn. budget_ms: when to give up, 0 for never (a camera frame: 150). output_json: null with status 0 when there is none, else
   {"kind","text","mark":0-255|null,"width","height","corners":[[x,y] of the frame, the figure's top left first, clockwise]}. */
int32_t tao_baukode_read_json(const uint8_t *pixels, size_t length, int32_t width, int32_t height, int32_t row_stride, int32_t format, uint32_t budget_ms, char **output_json, char **error_out);
/* The mark of a contact's server, 0 to 255 (result_out). */
int32_t tao_baukode_server_mark(const char *origin, int32_t *result_out, char **error_out);

#ifdef __cplusplus
}
#endif

#endif
