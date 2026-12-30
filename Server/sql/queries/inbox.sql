SELECT
    delivery.delivery_id,
    delivery.device_id,
    message.message_id,
    message.sender_account_id,
    message.sender_device_id,
    message.recipient_account_id,
    message.sent_at,
    message.nonce,
    message.ciphertext,
    message.envelope_signature,
    message.push_behavior,
    message.push_preview,
    message.push_image_url,
    message.server_sequence,
    message.delegated_by,
    message.accepted_at,
    message.chat_id,
    message.envelope_version
FROM device_deliveries AS delivery
JOIN encrypted_messages AS message ON message.message_id = delivery.message_id
WHERE delivery.account_id = ?1
  AND delivery.device_id = ?2
  AND delivery.state = 'pending'
ORDER BY message.server_sequence;
