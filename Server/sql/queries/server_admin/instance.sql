SELECT instance_id, state_version
FROM mini_app_instances
WHERE app_id = ?1 AND recipient_account_id = ?2;
