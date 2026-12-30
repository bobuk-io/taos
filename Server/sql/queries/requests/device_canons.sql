-- Every device's counters, for the Server Admin app's device rows: the latest canon used first.
SELECT account_id, device_id, canon, request_count, last_at
FROM request_canons
ORDER BY account_id, device_id, last_at DESC, canon DESC;
