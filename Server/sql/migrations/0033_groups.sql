-- Groups (docs/protocol.md "Groups", schema 33): chats whose members the server admin signs. New
-- tables only; copies and files of a group are ordinary rows of encrypted_messages and
-- encrypted_files with chat_id 'grp_…' (schemas 21 and 22). sql/schema.sql has the same tables,
-- so on a database made from it every statement here is a no-op.

-- The latest revision of each group, for quick checks on delivery.
CREATE TABLE IF NOT EXISTS groups (
    group_id TEXT PRIMARY KEY,
    admin_account_id TEXT NOT NULL,
    revision INTEGER NOT NULL,
    title TEXT NOT NULL,
    archived INTEGER NOT NULL DEFAULT 0 CHECK (archived IN (0, 1)),
    bot_account_id TEXT,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL
);

-- Every revision as the admin signed it (its JSON form, signature included).
CREATE TABLE IF NOT EXISTS group_revisions (
    group_id TEXT NOT NULL REFERENCES groups(group_id) ON DELETE CASCADE,
    revision INTEGER NOT NULL,
    document_json TEXT NOT NULL,
    accepted_at INTEGER NOT NULL,
    after_sequence INTEGER NOT NULL,
    PRIMARY KEY (group_id, revision)
);

-- Everyone a revision of the group listed, people and the bot. `removed_revision` is NULL while
-- the latest revision lists the account, else the revision that stopped listing it: what a former
-- member still sees. No foreign key to accounts: a deleted account stays in the signed documents,
-- the broker leaves it out of the group's members.
CREATE TABLE IF NOT EXISTS group_members (
    group_id TEXT NOT NULL REFERENCES groups(group_id) ON DELETE CASCADE,
    account_id TEXT NOT NULL,
    is_bot INTEGER NOT NULL DEFAULT 0 CHECK (is_bot IN (0, 1)),
    removed_revision INTEGER,
    PRIMARY KEY (group_id, account_id)
);
CREATE INDEX IF NOT EXISTS idx_group_members_account ON group_members (account_id);

-- Leave statements, each signed by the account that left, against the revision it names.
CREATE TABLE IF NOT EXISTS group_leaves (
    group_id TEXT NOT NULL REFERENCES groups(group_id) ON DELETE CASCADE,
    account_id TEXT NOT NULL,
    revision INTEGER NOT NULL,
    statement_json TEXT NOT NULL,
    accepted_at INTEGER NOT NULL,
    after_sequence INTEGER NOT NULL,
    PRIMARY KEY (group_id, account_id, revision)
);

-- How many times an account's groups changed, like the revision of its read state; the inbox
-- shows it as `groups_revision`.
CREATE TABLE IF NOT EXISTS account_group_state (
    account_id TEXT PRIMARY KEY REFERENCES accounts(account_id) ON DELETE CASCADE,
    revision INTEGER NOT NULL
);

-- Who is in each group now: listed by its latest revision, without a leave statement against that
-- revision, and not deleted. People and the bot (is_bot).
CREATE VIEW IF NOT EXISTS group_participants AS
SELECT member.group_id, member.account_id, member.is_bot
FROM group_members AS member
JOIN groups AS chat ON chat.group_id = member.group_id
JOIN accounts AS account ON account.account_id = member.account_id
WHERE member.removed_revision IS NULL
  AND NOT EXISTS (
      SELECT 1 FROM group_leaves AS leave
      WHERE leave.group_id = member.group_id
        AND leave.account_id = member.account_id
        AND leave.revision = chat.revision
  );
