-- Every person account (bots are listed by bots.sql), with what the admin needs to choose who is
-- in We: how many devices it has, when one of them was last seen, and whether it is a member.
SELECT
    account.account_id,
    account.display_name,
    account.created_at,
    (SELECT COUNT(*) FROM devices AS device
     WHERE device.account_id = account.account_id AND device.active = 1) AS device_count,
    (SELECT MAX(COALESCE(device.last_seen_at, device.created_at)) FROM devices AS device
     WHERE device.account_id = account.account_id) AS last_seen_at,
    member.added_at AS we_added_at,
    COALESCE((SELECT circle FROM account_circles WHERE account_id = account.account_id),
             'member') AS circle,
    account.frozen_at,
    -- docs/protocol.md "We's signed member list": whether the latest list the admin signed names it.
    EXISTS (SELECT 1 FROM we_signed_members AS signed WHERE signed.account_id = account.account_id) AS we_signed,
    account.technical_at IS NOT NULL AS technical
FROM accounts AS account
LEFT JOIN we_members AS member ON member.account_id = account.account_id
WHERE COALESCE(account.kind, 'person') = 'person'
  AND NOT EXISTS (SELECT 1 FROM bots WHERE bots.account_id = account.account_id)
ORDER BY lower(COALESCE(account.display_name, account.account_id)), account.account_id;
