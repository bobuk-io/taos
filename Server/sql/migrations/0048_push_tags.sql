-- Schema 48: what a device said of its push token (docs/protocol.md "Push tags and extra pushes").
-- `push_tag` is the device's own opaque name for the account the token is registered for, sent back in
-- every push; `accepts` the extra pushes it understands ('call', 'muted'), separated by spaces.
ALTER TABLE device_push_tokens ADD COLUMN push_tag TEXT;
ALTER TABLE device_push_tokens ADD COLUMN accepts TEXT NOT NULL DEFAULT '';
