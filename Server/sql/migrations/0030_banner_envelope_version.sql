-- Schema 30 (docs/protocol.md "Envelope v2"): the version of a bot's stored banner envelope, NULL for
-- a v1 one set before the flag day. Its own file, guarded by its own column, like the other
-- per-table steps of a schema.
ALTER TABLE chat_banners ADD COLUMN envelope_version TEXT;
