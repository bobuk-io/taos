SELECT
    CASE WHEN sender_account_id <= recipient_account_id THEN sender_account_id ELSE recipient_account_id END AS account_a,
    CASE WHEN sender_account_id <= recipient_account_id THEN recipient_account_id ELSE sender_account_id END AS account_b,
    COUNT(DISTINCT message.message_id) AS message_count,
    COUNT(DISTINCT CASE WHEN delivery.state = 'pending' THEN delivery.delivery_id END) AS pending_delivery_count,
    MIN(CASE WHEN message.sent_at < 100000000000 THEN message.sent_at * 1000 ELSE message.sent_at END) AS first_sent_at,
    MAX(CASE WHEN message.sent_at < 100000000000 THEN message.sent_at * 1000 ELSE message.sent_at END) AS last_sent_at
FROM encrypted_messages AS message
LEFT JOIN device_deliveries AS delivery ON delivery.message_id = message.message_id
GROUP BY account_a, account_b
ORDER BY last_sent_at DESC, account_a, account_b;
