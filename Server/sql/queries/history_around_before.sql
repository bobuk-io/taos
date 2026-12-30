-- The envelopes accepted before a sequence, nearest first: `history/around` asks for one more than
-- it shows, to know whether there are more. Bounded, so a window never reads the whole history.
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
WHERE recipient_account_id = ?1 AND server_sequence < ?2
ORDER BY server_sequence DESC
LIMIT ?3;
