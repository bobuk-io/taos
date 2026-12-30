SELECT i.instance_id, a.title, a.bot_account_id, i.created_at, i.pinned_at, a.icon_sha256, i.position
FROM mini_app_instances i JOIN mini_apps a ON a.app_id = i.app_id
WHERE i.recipient_account_id = ?1
  AND (a.bot_account_id = ?1 OR EXISTS (
    SELECT 1 FROM subscriptions s
    WHERE s.account_a = min(?1, a.bot_account_id)
      AND s.account_b = max(?1, a.bot_account_id)
      AND s.state = 'accepted'
  ))
ORDER BY i.pinned_at IS NULL, i.position, i.pinned_at DESC, i.created_at DESC, i.rowid DESC
