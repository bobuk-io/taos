-- Adding a member twice keeps the first added_at.
INSERT INTO we_members (account_id, added_at) VALUES (?1, ?2)
ON CONFLICT (account_id) DO NOTHING;
