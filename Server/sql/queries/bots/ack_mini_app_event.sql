-- One (instance, event) pair of POST /v1/bot-api/mini-apps/events/ack. Only a pending event of an
-- instance this bot owns changes; anything else is left alone and not reported as acknowledged.
UPDATE mini_app_events SET acked_at = ?1
WHERE bot_account_id = ?2 AND instance_id = ?3 AND event_id = ?4 AND acked_at IS NULL;
