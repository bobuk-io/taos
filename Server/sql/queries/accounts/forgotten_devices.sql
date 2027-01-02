-- Devices of people not seen since ?1, when the account used another device since then: the sleeping
-- ones, and those ordered to erase themselves that no push can reach any more (active = 0).
SELECT device.account_id, device.device_id, device.label, device.active
FROM devices AS device
WHERE (
      (device.active = 1 AND device.dormant_since IS NOT NULL)
      OR (
          device.active = 0
          AND EXISTS (
              SELECT 1 FROM device_wipes AS wipe
              WHERE wipe.account_id = device.account_id AND wipe.device_id = device.device_id
          )
          AND NOT EXISTS (
              SELECT 1 FROM device_push_tokens AS token
              WHERE token.account_id = device.account_id AND token.device_id = device.device_id
          )
      )
  )
  AND COALESCE(device.last_seen_at, device.created_at) < ?1
  AND NOT EXISTS (
      SELECT 1 FROM accounts AS account
      WHERE account.account_id = device.account_id AND account.kind = 'bot'
  )
  AND NOT EXISTS (SELECT 1 FROM bots WHERE bots.account_id = device.account_id)
  AND EXISTS (
      SELECT 1 FROM devices AS used
      WHERE used.account_id = device.account_id
        AND used.active = 1
        AND COALESCE(used.last_seen_at, used.created_at) >= ?1
  )
ORDER BY device.account_id, device.device_id;
