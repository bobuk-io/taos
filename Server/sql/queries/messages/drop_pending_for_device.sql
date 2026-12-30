DELETE FROM device_deliveries
WHERE account_id = ?1 AND device_id = ?2 AND state = 'pending';
