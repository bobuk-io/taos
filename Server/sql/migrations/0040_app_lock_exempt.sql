-- Schema 40: devices the server admin exempts from the phones' app lock (docs/protocol.md "App lock
-- interval", "Server Admin"): 1 while the admin says this device does not lock, 0 otherwise. Removing
-- the device takes the row; ordering its wipe clears it.
ALTER TABLE devices ADD COLUMN app_lock_exempt INTEGER NOT NULL DEFAULT 0;

PRAGMA user_version = 40;
