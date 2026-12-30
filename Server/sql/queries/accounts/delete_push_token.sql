DELETE FROM device_push_tokens
WHERE account_id = ?1 AND device_id = ?2 AND token = ?3;
