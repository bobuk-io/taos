-- The one retained envelope `history/around` is centred on (docs/protocol.md "History").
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
WHERE recipient_account_id = ?1 AND message_id = ?2;
