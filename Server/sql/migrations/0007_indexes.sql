CREATE INDEX IF NOT EXISTS idx_messages_recipient_sent_sequence
    ON encrypted_messages (recipient_account_id, sent_at DESC, server_sequence DESC);
CREATE INDEX IF NOT EXISTS idx_messages_recipient_sequence
    ON encrypted_messages (recipient_account_id, server_sequence DESC);
CREATE INDEX IF NOT EXISTS idx_messages_sender_recipient_sequence
    ON encrypted_messages (sender_account_id, recipient_account_id, server_sequence DESC);
CREATE INDEX IF NOT EXISTS idx_deliveries_account_device_state
    ON device_deliveries (account_id, device_id, state);
CREATE INDEX IF NOT EXISTS idx_request_nonces_timestamp
    ON request_nonces (timestamp);
CREATE INDEX IF NOT EXISTS idx_roster_owner
    ON roster_entries (owner_account_id, updated_at DESC);
CREATE INDEX IF NOT EXISTS idx_subscriptions_state
    ON subscriptions (state, account_a, account_b);
-- Pruning keeps a message while any device still has it pending (prunable_messages.sql) and
-- deleting a message cascades to its deliveries: both look deliveries up by message. Without this,
-- each check scanned every delivery — 14 s per prune on 5k messages × 83k deliveries, run on every
-- message once an account is over the history limit, starving the broker's only connection.
CREATE INDEX IF NOT EXISTS idx_deliveries_message_state
    ON device_deliveries (message_id, state);
