SELECT
    message.message_id,
    message.sender_account_id,
    message.sender_device_id,
    sender.display_name,
    message.sent_at,
    message.nonce,
    message.ciphertext,
    message.push_behavior,
    message.push_preview,
    message.push_image_url,
    message.accepted_at,
    message.envelope_version,
    message.chat_id
FROM device_deliveries AS delivery
JOIN encrypted_messages AS message ON message.message_id = delivery.message_id
LEFT JOIN accounts AS sender ON sender.account_id = message.sender_account_id
WHERE delivery.account_id = ?1
  AND delivery.device_id = ?2
  AND delivery.state = 'pending'
ORDER BY message.server_sequence;
