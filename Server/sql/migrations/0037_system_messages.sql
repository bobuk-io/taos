-- Schema 37: system messages (docs/protocol.md "System messages"), what the server itself says to an
-- account. Every statement `IF NOT EXISTS`, so it runs on every start and needs no guard.
CREATE TABLE IF NOT EXISTS system_messages (
    -- One counter for the whole server; it is also the cursor and an account's revision.
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    account_id TEXT NOT NULL REFERENCES accounts(account_id) ON DELETE CASCADE,
    code TEXT NOT NULL,
    -- 'security' | 'info'
    severity TEXT NOT NULL,
    -- A JSON object, may be {}.
    params TEXT NOT NULL,
    -- English, for a client that does not know the code.
    text TEXT NOT NULL,
    -- NULL, or a key under which the account gets the message once.
    dedupe_key TEXT,
    -- Unix ms.
    created_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS system_messages_account ON system_messages (account_id, id);
CREATE UNIQUE INDEX IF NOT EXISTS system_messages_dedupe ON system_messages (account_id, dedupe_key)
    WHERE dedupe_key IS NOT NULL;

-- How far the account has read them, shared by its devices.
CREATE TABLE IF NOT EXISTS system_message_reads (
    account_id TEXT PRIMARY KEY REFERENCES accounts(account_id) ON DELETE CASCADE,
    up_to_id INTEGER NOT NULL
);
