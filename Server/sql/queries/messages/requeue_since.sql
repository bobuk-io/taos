-- A device waking up gets, as pending, every message addressed to its account since it was last
-- seen that is still kept — what it would have had if it had never slept. Its own self-sync copies
-- are skipped (it wrote them); one already delivered keeps its delivery (same id). A v1 envelope
-- (`envelope_version` NULL) is never queued: it is handed out by history alone (docs/protocol.md
-- "Envelope v1, read only").
INSERT OR IGNORE INTO device_deliveries (
    delivery_id, message_id, account_id, device_id, state, created_at, acked_at
)
SELECT message.message_id || ':' || ?2, message.message_id, ?1, ?2, 'pending', ?4, NULL
FROM encrypted_messages AS message
WHERE message.recipient_account_id = ?1
  AND message.accepted_at >= ?3  -- the broker's own clock (sent_at is the sender's, in its own unit)
  AND message.envelope_version IS NOT NULL
  AND NOT (
      message.sender_account_id = ?1
      AND message.sender_device_id = ?2
      AND message.delegated_by IS NULL
  );
