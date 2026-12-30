SELECT
    peer_account_id,
    server_sequence,
    unread,
    updated_at,
    updated_by_device_id,
    revision
FROM chat_read_state
WHERE owner_account_id = ?1 AND peer_account_id = ?2;
