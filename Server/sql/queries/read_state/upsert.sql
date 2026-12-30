-- Written only when the row changes; the caller has already worked out the new values and the next
-- revision.
INSERT INTO chat_read_state (
    owner_account_id,
    peer_account_id,
    server_sequence,
    unread,
    updated_at,
    updated_by_device_id,
    revision
) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
ON CONFLICT(owner_account_id, peer_account_id) DO UPDATE SET
    server_sequence = excluded.server_sequence,
    unread = excluded.unread,
    updated_at = excluded.updated_at,
    updated_by_device_id = excluded.updated_by_device_id,
    revision = excluded.revision;
