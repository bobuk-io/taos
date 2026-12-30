-- One more verified request of a device with a canon (docs/protocol.md "Request canon floor"):
-- ?1 account, ?2 device, ?3 canon, ?4 now (Unix ms). Only for a device the broker knows.
INSERT INTO request_canons (account_id, device_id, canon, request_count, first_at, last_at)
SELECT ?1, ?2, ?3, 1, ?4, ?4
WHERE EXISTS (SELECT 1 FROM devices WHERE account_id = ?1 AND device_id = ?2)
ON CONFLICT (account_id, device_id, canon) DO UPDATE SET
    request_count = request_count + 1,
    last_at = MAX(last_at, excluded.last_at);
