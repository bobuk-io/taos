SELECT member.account_id, account.display_name, member.added_at
FROM we_members AS member
JOIN accounts AS account ON account.account_id = member.account_id
WHERE member.account_id = ?1;
