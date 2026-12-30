-- Everything else the server keeps for the account cascades from its row (sql/schema.sql).
DELETE FROM accounts WHERE account_id = ?1;
