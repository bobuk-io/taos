-- docs/protocol.md "Messages", `supersede`: the envelopes a new one replaces — the same sender,
-- recipient, chat, target and hint, stored before it (?6 is the new envelope's own id), and in or out
-- of Saved Messages as it is (?7). Their pending deliveries cascade. The target index finds them.
DELETE FROM encrypted_messages
WHERE target_client_message_id = ?4
  AND supersede = ?5
  AND sender_account_id = ?1
  AND recipient_account_id = ?2
  AND chat_id IS ?3
  AND message_id <> ?6
  AND is_saved = ?7
