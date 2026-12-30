-- Awake devices not seen since ?1: the ones to put to sleep.
SELECT account_id, device_id
FROM devices
WHERE active = 1
  AND dormant_since IS NULL
  AND COALESCE(last_seen_at, created_at) < ?1;
