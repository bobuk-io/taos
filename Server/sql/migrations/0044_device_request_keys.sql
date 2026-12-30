-- Schema 44: device request keys (docs/protocol.md "Device request keys"). A device with a
-- certificate v2 is bound: its Ed25519 request key signs its requests, and the account's key no longer
-- signs anything in its name. device_public_key keeps the package key and device_key_signature the
-- account's signature, for both versions; the columns here stay NULL for a device with a v1
-- certificate or none. sql/schema.sql has them, so a database made from it skips this file.
ALTER TABLE devices ADD COLUMN request_public_key TEXT;
ALTER TABLE devices ADD COLUMN device_key_version INTEGER;
ALTER TABLE devices ADD COLUMN device_key_generation INTEGER;
ALTER TABLE devices ADD COLUMN device_key_issued_at INTEGER;
ALTER TABLE devices ADD COLUMN request_signature TEXT;

PRAGMA user_version = 44;
