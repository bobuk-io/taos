-- Schema 49: devices that signed themselves out (docs/protocol.md "Signing out"). The row outlives the
-- device, so its id stays refused for good and the sign-out can be repeated after a lost answer. A new
-- table only, so the file runs on every start.
CREATE TABLE IF NOT EXISTS device_sign_outs (
    account_id TEXT NOT NULL REFERENCES accounts(account_id) ON DELETE CASCADE,
    device_id TEXT NOT NULL,
    -- The device's Ed25519 request key (base64url): the sign-out sent again verifies under it.
    request_public_key TEXT NOT NULL,
    -- Unix ms.
    signed_out_at INTEGER NOT NULL,
    PRIMARY KEY (account_id, device_id)
);
