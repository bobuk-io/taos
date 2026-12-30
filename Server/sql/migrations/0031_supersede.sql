-- Schema 31 (docs/protocol.md "Messages", `supersede`; "Live locations"): the sender's unsigned hint
-- that an envelope replaces the earlier ones of its kind for the same message. Every row already here
-- has none. sql/schema.sql has the column, so a database made from it skips this file.
ALTER TABLE encrypted_messages ADD COLUMN supersede TEXT;

PRAGMA user_version = 31;
