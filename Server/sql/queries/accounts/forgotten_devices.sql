-- Sleeping devices of people not seen since ?1, when the account used another device since then.
SELECT device.account_id, device.device_id, device.label
FROM devices AS device
WHERE device.active = 1
  AND device.dormant_since IS NOT NULL
  AND COALESCE(device.last_seen_at, device.created_at) < ?1
  AND NOT EXISTS (SELECT 1 FROM bots WHERE bots.account_id = device.account_id)
  AND EXISTS (
      SELECT 1 FROM devices AS used
      WHERE used.account_id = device.account_id
        AND used.active = 1
        AND COALESCE(used.last_seen_at, used.created_at) >= ?1
  )
ORDER BY device.account_id, device.device_id;
