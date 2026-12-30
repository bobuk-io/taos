-- Envelope v2 (docs/protocol.md "Envelope v2", schema 30): the version of each stored envelope, so a
-- reader knows its canon and how it opens. Every envelope accepted from now on is 'v2'; the rows
-- already here stay NULL, v1 envelopes from before the flag day, read and never sent again.
-- Thread summaries (docs/protocol.md "Thread Summaries") go, with the plain text the broker kept.
-- sql/schema.sql has the column and no thread_summaries, so a database made from it skips this file.
ALTER TABLE encrypted_messages ADD COLUMN envelope_version TEXT;
DROP TABLE IF EXISTS thread_summaries;

PRAGMA user_version = 30;
