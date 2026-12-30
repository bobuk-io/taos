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
WHERE (:sender IS NULL OR sender_account_id = :sender)
  AND (:recipient IS NULL OR recipient_account_id = :recipient)
  AND (:before_sent_at IS NULL OR (CASE WHEN sent_at < 100000000000 THEN sent_at * 1000 ELSE sent_at END) <
       (CASE WHEN :before_sent_at < 100000000000 THEN :before_sent_at * 1000 ELSE :before_sent_at END))
  AND (:before_sequence IS NULL OR server_sequence < :before_sequence)
  AND (
      :chat_a IS NULL OR
      (:chat_a = :chat_b AND sender_account_id = :chat_a AND recipient_account_id = :chat_a) OR
      (:chat_a <> :chat_b AND (
          (sender_account_id = :chat_a AND recipient_account_id = :chat_b) OR
          (sender_account_id = :chat_b AND recipient_account_id = :chat_a)
      ))
  )
ORDER BY server_sequence DESC
LIMIT :limit;
