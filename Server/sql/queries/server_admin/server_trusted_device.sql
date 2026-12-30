-- The device a server-trusted bot's messages are signed for: the broker's own, never removed.
SELECT 1 FROM bots WHERE account_id = ?1 AND bot_device_id = ?2;
