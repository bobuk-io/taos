-- Schema 41: how many requests each device signed with each request canon (docs/protocol.md
-- "Request canon floor"), so the operator raises TAO_REQUEST_MIN_VERSION only when nobody still
-- needs the older canon. One row per device and canon; it goes with the device. Every statement
-- `IF NOT EXISTS`, so it runs on every start and needs no guard.
CREATE TABLE IF NOT EXISTS request_canons (
    account_id TEXT NOT NULL,
    device_id TEXT NOT NULL,
    -- 'v1' | 'v2' | 'v3'
    canon TEXT NOT NULL,
    request_count INTEGER NOT NULL,
    -- Unix ms: the first and the latest verified request with this canon.
    first_at INTEGER NOT NULL,
    last_at INTEGER NOT NULL,
    PRIMARY KEY (account_id, device_id, canon),
    FOREIGN KEY (account_id, device_id) REFERENCES devices(account_id, device_id) ON DELETE CASCADE
);
