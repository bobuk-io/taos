-- An account's circle; no row is `member` (docs/protocol.md "Account circles").
SELECT circle FROM account_circles WHERE account_id = ?1;
