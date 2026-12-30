-- The account's file vault switch as it counts: off for an `outer` account, whatever it stored
-- before it became one (docs/protocol.md "Account circles").
SELECT setting.enabled
FROM account_file_vault_settings AS setting
WHERE setting.account_id = ?1
  AND NOT EXISTS (SELECT 1 FROM account_circles AS circle
                  WHERE circle.account_id = setting.account_id AND circle.circle = 'outer');
