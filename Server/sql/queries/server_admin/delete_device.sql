-- Its push token cascades; its deliveries and nonces are deleted first (they do not).
DELETE FROM devices WHERE account_id = ?1 AND device_id = ?2;
