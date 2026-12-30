SELECT device_id
FROM devices
WHERE account_id = ?1 AND active = 1
ORDER BY device_id;
