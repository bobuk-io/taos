SELECT instance_id FROM mini_app_instances
WHERE recipient_account_id = ?1
ORDER BY pinned_at IS NULL, position, pinned_at DESC, created_at DESC, rowid DESC
