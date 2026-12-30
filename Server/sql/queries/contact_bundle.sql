SELECT
    bundle.code,
    bundle.title,
    bundle.issuer_account_id,
    bundle.created_at,
    bundle.expires_at,
    item.position,
    account.account_id,
    account.display_name,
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
    account.key_bundle_signature
FROM contact_bundles AS bundle
JOIN contact_bundle_accounts AS item ON item.code = bundle.code
JOIN accounts AS account ON account.account_id = item.account_id
LEFT JOIN account_avatar_videos AS video ON video.account_id = account.account_id
WHERE bundle.code = ?1
ORDER BY item.position;
