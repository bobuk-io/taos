-- Every bot account: one that declared itself a bot, or one of the broker's own server-trusted bots.
SELECT
    account.account_id,
    account.display_name,
    account.created_at,
    EXISTS (SELECT 1 FROM bots WHERE bots.account_id = account.account_id) AS server_trusted,
    (SELECT COUNT(*) FROM devices AS device
     WHERE device.account_id = account.account_id AND device.active = 1) AS device_count,
    (SELECT MAX(COALESCE(device.last_seen_at, device.created_at)) FROM devices AS device
     WHERE device.account_id = account.account_id) AS last_seen_at,
    COALESCE((SELECT circle FROM account_circles WHERE account_id = account.account_id),
             'member') AS circle,
    account.frozen_at,
    account.technical_at IS NOT NULL AS technical
FROM accounts AS account
WHERE account.kind = 'bot'
   OR EXISTS (SELECT 1 FROM bots WHERE bots.account_id = account.account_id)
ORDER BY lower(COALESCE(account.display_name, account.account_id)), account.account_id;
