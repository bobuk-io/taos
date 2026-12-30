-- We's signed member list (docs/protocol.md "We's signed member list", schema 34). The server admin's
-- client signs who is in We with the group code: a group document with the id 'we'. New tables and
-- a view only; sql/schema.sql has the same, so on a database made from it every statement here is a
-- no-op, and the migration runs on every start.

-- Every revision of the We document as the admin signed it (its JSON form, signature included).
CREATE TABLE IF NOT EXISTS we_documents (
    revision INTEGER PRIMARY KEY,
    admin_account_id TEXT NOT NULL,
    document_json TEXT NOT NULL,
    accepted_at INTEGER NOT NULL,
    after_sequence INTEGER NOT NULL
);

-- The people the latest revision lists. No foreign key to accounts: a deleted account stays in the
-- signed document.
CREATE TABLE IF NOT EXISTS we_signed_members (
    account_id TEXT PRIMARY KEY
);

-- Who is in We now: on the admin's list (we_members, which Server Admin edits) and, once the admin
-- signed a list, also on the latest one. Before the first signed list, the list alone.
CREATE VIEW IF NOT EXISTS we_participants AS
SELECT member.account_id, member.added_at
FROM we_members AS member
WHERE NOT EXISTS (SELECT 1 FROM we_documents)
   OR EXISTS (SELECT 1 FROM we_signed_members AS signed WHERE signed.account_id = member.account_id);
