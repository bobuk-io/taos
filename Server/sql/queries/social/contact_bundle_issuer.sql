-- Who published a contact bundle and until when it stands (docs/protocol.md "Contact Bundle Invites"):
-- a subscription request that names the code of a live bundle its target issued is accepted at once.
SELECT issuer_account_id, expires_at
FROM contact_bundles
WHERE code = ?1;
