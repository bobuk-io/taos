-- The pending events of every Mini App instance a bot owns, oldest first: one read for all of them
-- (GET /v1/bot-api/mini-apps/events). Served by idx_mini_app_events_bot_pending.
SELECT event_id, instance_id, sender_account_id, event_json, created_at
FROM mini_app_events
WHERE bot_account_id = ?1 AND acked_at IS NULL
ORDER BY created_at, instance_id, event_id
LIMIT ?2;
