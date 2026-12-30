SELECT
    message_id,
    sender_account_id,
    sender_device_id,
    recipient_account_id,
    sent_at,
    nonce,
    ciphertext,
    envelope_signature,
    push_behavior,
    push_preview,
    push_image_url,
    server_sequence,
    delegated_by,
    accepted_at,
    chat_id,
    envelope_version
FROM encrypted_messages
WHERE recipient_account_id = :account_id
  AND (:before_sent_at IS NULL OR (CASE WHEN sent_at < 100000000000 THEN sent_at * 1000 ELSE sent_at END) <
       (CASE WHEN :before_sent_at < 100000000000 THEN :before_sent_at * 1000 ELSE :before_sent_at END))
  AND (:before_sequence IS NULL OR server_sequence < :before_sequence)
ORDER BY
    CASE WHEN :before_sequence IS NOT NULL THEN server_sequence END DESC,
    CASE WHEN :before_sequence IS NULL THEN
        CASE WHEN sent_at < 100000000000 THEN sent_at * 1000 ELSE sent_at END END DESC,
    CASE WHEN :before_sequence IS NULL THEN message_id END ASC
LIMIT :limit;
