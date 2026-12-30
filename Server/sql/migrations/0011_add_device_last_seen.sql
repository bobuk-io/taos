-- When each device was last heard from; until then, its last acknowledged delivery (or registration).
ALTER TABLE devices ADD COLUMN last_seen_at INTEGER;
UPDATE devices SET last_seen_at = COALESCE(
    (SELECT MAX(delivery.acked_at) FROM device_deliveries AS delivery
      WHERE delivery.account_id = devices.account_id AND delivery.device_id = devices.device_id),
    created_at
);
