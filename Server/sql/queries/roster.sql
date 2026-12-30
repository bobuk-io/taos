SELECT
    roster.owner_account_id,
    roster.contact_account_id,
    roster.display_name AS roster_display_name,
    -- An account that declares itself a bot is one in every roster, whatever was stored for it.
    CASE WHEN account.kind = 'bot' THEN 'bot' ELSE roster.kind END AS kind,
    roster.created_at,
    roster.updated_at,
    account.display_name AS profile_display_name,
    account.avatar_kind,
    account.avatar_filename,
    account.avatar_mime_type,
    account.avatar_data,
    account.signing_public_key,
    account.encryption_public_key,
    video.mime_type AS avatar_video_mime_type,
    video.sha256 AS avatar_video_sha256,
    video.size_bytes AS avatar_video_size_bytes,
    account.key_bundle_version,
    account.key_bundle_issued_at,
    account.key_bundle_signature,
    account.accepts_calls,
    -- How far the account's messages are its own (docs/protocol.md "Account trust"): one of the broker's
    -- server-trusted bots holds no keys on a device, so the server operator reads what is sent to it.
    CASE WHEN EXISTS (SELECT 1 FROM bots WHERE bots.account_id = account.account_id) THEN 'server' ELSE 'e2e' END AS trust,
    -- docs/protocol.md "Frozen accounts": clients mark a frozen contact.
    account.frozen_at IS NOT NULL AS frozen,
    -- docs/protocol.md "Notification sounds": what the account's messages knock with — a bot's own
    -- sound (or rise), a person's by circle (no row in account_circles is a member).
    CASE
        WHEN account.kind = 'bot' OR EXISTS (SELECT 1 FROM bots WHERE bots.account_id = account.account_id)
            THEN COALESCE(NULLIF(account.notification_sound, ''), 'rise')
        WHEN EXISTS (
            SELECT 1 FROM account_circles AS circle
            WHERE circle.account_id = account.account_id AND circle.circle = 'outer'
        ) THEN 'friends'
        ELSE 'family'
    END AS notification_sound,
    -- docs/protocol.md "Technical accounts": clients do not list it as a contact.
    account.technical_at IS NOT NULL AS technical
FROM roster_entries AS roster
JOIN accounts AS account ON account.account_id = roster.contact_account_id
LEFT JOIN account_avatar_videos AS video ON video.account_id = account.account_id
WHERE roster.owner_account_id = ?1
  AND roster.deleted_at IS NULL
ORDER BY
    lower(COALESCE(roster.display_name, account.display_name, roster.contact_account_id)),
    roster.contact_account_id;
