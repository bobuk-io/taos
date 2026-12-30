-- A Server Admin event is applied by the broker when it arrives, so it is stored as already acked:
-- no bot polls for it, and the row stays as the record of what the admin changed.
INSERT INTO mini_app_events (
    event_id, instance_id, bot_account_id, sender_account_id, event_json, created_at, acked_at
) VALUES (?1, ?2, ?3, ?3, ?4, ?5, ?5);
