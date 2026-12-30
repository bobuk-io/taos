DELETE FROM encrypted_files WHERE owner_account_id = ?1 OR recipient_account_id = ?1;
