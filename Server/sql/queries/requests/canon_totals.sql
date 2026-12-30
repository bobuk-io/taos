-- Per canon: requests, devices that ever used it, devices that used it since ?1 (Unix ms), and
-- the first and the latest use. A removed device is not counted: its rows went with it.
SELECT canon,
       SUM(request_count),
       COUNT(*),
       SUM(CASE WHEN last_at >= ?1 THEN 1 ELSE 0 END),
       MIN(first_at),
       MAX(last_at)
FROM request_canons
GROUP BY canon
ORDER BY canon;
