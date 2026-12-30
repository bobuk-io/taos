SELECT
    accounts.account_id,
    accounts.display_name,
    accounts.avatar_kind,
    accounts.avatar_filename,
    accounts.avatar_mime_type,
    accounts.avatar_data,
    accounts.signing_public_key,
    accounts.encryption_public_key,
    -- What the account declared about itself (NULL: nothing yet), and what everyone else is told: a
    -- bot when it declared itself one or is one of the broker's own server-trusted bots.
    accounts.kind AS declared_kind,
    CASE
        WHEN accounts.kind = 'bot'
            OR EXISTS (SELECT 1 FROM bots WHERE bots.account_id = accounts.account_id)
            THEN 'bot'
        ELSE 'person'
    END AS public_kind,
    -- The video avatar's metadata only: its bytes are read by avatar_video.sql alone.
    video.mime_type AS avatar_video_mime_type,
    video.sha256 AS avatar_video_sha256,
    video.size_bytes AS avatar_video_size_bytes,
    accounts.key_bundle_version,
    accounts.key_bundle_issued_at,
    accounts.key_bundle_signature,
    accounts.accepts_calls,
    -- How far the account's messages are its own (docs/protocol.md "Account trust"): one of the broker's
    -- server-trusted bots holds no keys on a device, so the server operator reads what is sent to it.
    CASE WHEN EXISTS (SELECT 1 FROM bots WHERE bots.account_id = accounts.account_id) THEN 'server' ELSE 'e2e' END AS trust,
    -- Set while the server admin has switched the account off (docs/protocol.md "Frozen accounts").
    accounts.frozen_at,
    -- The sound the account chose itself (19), and the one it knocks with (20).
    accounts.notification_sound AS chosen_notification_sound,
    -- docs/protocol.md "Notification sounds": what the account's messages knock with — a bot's own
    -- sound (or rise), a person's by circle (no row in account_circles is a member).
    CASE
        WHEN accounts.kind = 'bot' OR EXISTS (SELECT 1 FROM bots WHERE bots.account_id = accounts.account_id)
            THEN COALESCE(NULLIF(accounts.notification_sound, ''), 'rise')
        WHEN EXISTS (
            SELECT 1 FROM account_circles AS circle
            WHERE circle.account_id = accounts.account_id AND circle.circle = 'outer'
        ) THEN 'friends'
        ELSE 'family'
    END AS notification_sound,
    -- docs/protocol.md "Technical accounts": clients do not list it as a contact.
    accounts.technical_at IS NOT NULL AS technical
FROM accounts
LEFT JOIN account_avatar_videos AS video ON video.account_id = accounts.account_id
WHERE accounts.account_id = ?1;
