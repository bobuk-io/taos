-- Pinned, and last in the admin's pinned group like any newly pinned app.
INSERT INTO mini_app_instances (
    instance_id, app_id, recipient_account_id, created_at, pinned_at, position
) VALUES (
    ?1, ?2, ?3, ?4, ?4,
    (SELECT COALESCE(MAX(position), -1) + 1 FROM mini_app_instances WHERE recipient_account_id = ?3)
);
