-- Every active device, most recently seen first within its account: the device list of the
-- Server Admin app's account card.
SELECT
    device.account_id,
    device.device_id,
    device.label,
    device.created_at,
    device.last_seen_at,
    device.dormant_since,
    token.platform AS push_platform,
    device.app_lock_exempt
FROM devices AS device
LEFT JOIN device_push_tokens AS token
  ON token.account_id = device.account_id AND token.device_id = device.device_id
WHERE device.active = 1
   -- A device ordered to wipe itself is out of the fan-out (active = 0) but listed until it says it
   -- has (docs/protocol.md "Remote wipe").
   OR EXISTS (SELECT 1 FROM device_wipes AS wipe
              WHERE wipe.account_id = device.account_id AND wipe.device_id = device.device_id
                AND wipe.acknowledged_at IS NULL)
ORDER BY device.account_id, COALESCE(device.last_seen_at, device.created_at) DESC, device.device_id;
