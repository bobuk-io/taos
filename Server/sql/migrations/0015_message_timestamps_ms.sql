-- One-time, atomic conversion of broker-owned clocks. Never rewrite signed sent_at
-- (encrypted_messages or chat_banners), request nonce timestamps, or ordering sequences.
BEGIN IMMEDIATE;
UPDATE accounts SET created_at = created_at * 1000 WHERE created_at < 100000000000;
UPDATE devices SET created_at = created_at * 1000 WHERE created_at < 100000000000;
UPDATE devices SET last_seen_at = last_seen_at * 1000 WHERE last_seen_at < 100000000000;
UPDATE devices SET dormant_since = dormant_since * 1000 WHERE dormant_since < 100000000000;
UPDATE device_push_tokens SET updated_at = updated_at * 1000 WHERE updated_at < 100000000000;
UPDATE subscriptions SET updated_at = updated_at * 1000 WHERE updated_at < 100000000000;
UPDATE roster_entries SET created_at = created_at * 1000 WHERE created_at < 100000000000;
UPDATE roster_entries SET updated_at = updated_at * 1000 WHERE updated_at < 100000000000;
UPDATE roster_entries SET deleted_at = deleted_at * 1000 WHERE deleted_at < 100000000000;
UPDATE delegations SET created_at = created_at * 1000 WHERE created_at < 100000000000;
UPDATE encrypted_messages SET accepted_at = accepted_at * 1000 WHERE accepted_at < 100000000000;
UPDATE device_deliveries SET created_at = created_at * 1000 WHERE created_at < 100000000000;
UPDATE device_deliveries SET acked_at = acked_at * 1000 WHERE acked_at < 100000000000;
UPDATE mini_apps SET created_at = created_at * 1000 WHERE created_at < 100000000000;
UPDATE mini_app_instances SET created_at = created_at * 1000 WHERE created_at < 100000000000;
UPDATE mini_app_instances SET pinned_at = pinned_at * 1000 WHERE pinned_at < 100000000000;
UPDATE mini_app_events SET created_at = created_at * 1000 WHERE created_at < 100000000000;
UPDATE mini_app_events SET acked_at = acked_at * 1000 WHERE acked_at < 100000000000;
UPDATE contact_bundles SET created_at = created_at * 1000 WHERE created_at < 100000000000;
UPDATE contact_bundles SET expires_at = expires_at * 1000 WHERE expires_at < 100000000000;
UPDATE chat_pins SET pinned_at = pinned_at * 1000 WHERE pinned_at < 100000000000;
UPDATE chat_banners SET updated_at = updated_at * 1000 WHERE updated_at < 100000000000;
-- thread_summaries.updated_at was converted here too, until schema 30 dropped the table.
UPDATE bots SET created_at = created_at * 1000 WHERE created_at < 100000000000;
UPDATE bot_tokens SET created_at = created_at * 1000 WHERE created_at < 100000000000;
UPDATE bot_tokens SET revoked_at = revoked_at * 1000 WHERE revoked_at < 100000000000;
-- Keep legacy timestamp cursors indexed without changing signed raw values.
CREATE INDEX IF NOT EXISTS idx_messages_recipient_sent_ms
ON encrypted_messages(recipient_account_id,
    (CASE WHEN sent_at < 100000000000 THEN sent_at * 1000 ELSE sent_at END) DESC,
    server_sequence DESC);
PRAGMA user_version = 15;
COMMIT;
