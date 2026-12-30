-- Schema 46: the rendezvous of an account transfer v2 (docs/protocol.md "Account transfer v2"). The
-- device that has the account (A) opens one; a new device (N) joins it with a one-time key, and A
-- leaves the account's payload sealed to that key for N to fetch once. The broker never sees the
-- secret both share, so nothing here opens the payload. A row answers for ten minutes, keeps no key,
-- proof, token hash or ciphertext once delivered or cancelled, and is deleted an hour after its end.
-- It goes with A's device. Every statement `IF NOT EXISTS`, so it runs on every start.
CREATE TABLE IF NOT EXISTS account_transfers (
    transfer_id TEXT PRIMARY KEY,
    account_id TEXT NOT NULL,
    device_id TEXT NOT NULL,
    -- Unix ms.
    created_at INTEGER NOT NULL,
    expires_at INTEGER NOT NULL,
    -- 'waiting' | 'joined' | 'sealed' | 'delivered' | 'cancelled'
    state TEXT NOT NULL,
    -- N's one-time X25519 key, its label and A's proof that N holds the secret (base64url).
    joiner_public_key TEXT,
    joiner_label TEXT,
    joiner_proof TEXT,
    -- Lowercase hex SHA-256 of the token N fetches the payload with.
    fetch_token_hash TEXT,
    joined_at INTEGER,
    -- The payload A sealed to N's key (base64url), until N fetches it.
    sealed TEXT,
    wrong_tokens INTEGER NOT NULL DEFAULT 0,
    FOREIGN KEY (account_id, device_id) REFERENCES devices(account_id, device_id) ON DELETE CASCADE
);
CREATE INDEX IF NOT EXISTS account_transfers_device ON account_transfers (account_id, device_id);
CREATE INDEX IF NOT EXISTS account_transfers_expiry ON account_transfers (expires_at);
