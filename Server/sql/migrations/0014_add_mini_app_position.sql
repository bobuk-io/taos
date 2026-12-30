ALTER TABLE mini_app_instances ADD COLUMN position INTEGER NOT NULL DEFAULT 0;

-- Preserve the pre-ordering launchpad layout on upgrade, independently per account.
WITH ranked AS (
    SELECT instance_id, row_number() OVER (
        PARTITION BY recipient_account_id
        ORDER BY pinned_at IS NULL, created_at DESC, rowid DESC
    ) - 1 AS rank
    FROM mini_app_instances
)
UPDATE mini_app_instances SET position = (
    SELECT rank FROM ranked WHERE ranked.instance_id = mini_app_instances.instance_id
);
