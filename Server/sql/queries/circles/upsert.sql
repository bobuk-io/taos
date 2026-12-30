INSERT INTO account_circles (account_id, circle, set_at) VALUES (?1, ?2, ?3)
ON CONFLICT(account_id) DO UPDATE SET circle = excluded.circle, set_at = excluded.set_at;
