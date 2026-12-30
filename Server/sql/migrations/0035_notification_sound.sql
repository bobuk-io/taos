-- Notification sounds (docs/protocol.md "Notification sounds"): the sound a bot chose from the catalog
-- (docs/notification-sounds.json), NULL until it chooses one. People knock by their circle.
ALTER TABLE accounts ADD COLUMN notification_sound TEXT;

PRAGMA user_version = 35;
