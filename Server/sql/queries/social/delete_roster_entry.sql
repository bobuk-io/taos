-- Roster removal is a tombstone, not a row delete: sibling devices signed into the same account
-- learn about the removal from `queries/social/roster_deletions.sql` and stop re-uploading the
-- contact. Re-adding the contact clears `deleted_at` (see upsert_roster_entry.sql).
INSERT INTO roster_entries (
    owner_account_id,
    contact_account_id,
    display_name,
    kind,
    created_at,
    updated_at,
    deleted_at
) VALUES (?1, ?2, NULL, 'person', ?3, ?3, ?3)
ON CONFLICT(owner_account_id, contact_account_id) DO UPDATE SET
    display_name = NULL,
    updated_at = ?3,
    deleted_at = COALESCE(roster_entries.deleted_at, ?3);
