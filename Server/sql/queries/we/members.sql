-- The members of We now (we_participants: the admin's list, and the signed list once there is one)
-- with the public keys a sender seals and checks its copies with.
SELECT
    member.account_id,
    account.display_name,
    account.signing_public_key,
    account.encryption_public_key,
    member.added_at,
    account.key_bundle_version,
    account.key_bundle_issued_at,
    account.key_bundle_signature,
    account.frozen_at IS NOT NULL AS frozen
FROM we_participants AS member
JOIN accounts AS account ON account.account_id = member.account_id
ORDER BY lower(COALESCE(account.display_name, member.account_id)), member.account_id;
