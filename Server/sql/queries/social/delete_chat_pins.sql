DELETE FROM chat_pins
WHERE owner_account_id = ?1 AND peer_account_id = ?2;
