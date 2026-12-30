-- ?4 is the kind the client asserts, or NULL when it does not know (a contact discovered through an
-- incoming message or a bundle). An explicit kind is stored as sent. NULL keeps what is stored and
-- defaults a new entry to 'person' — except that the broker *does* know its own server-trusted bots,
-- so for one of those NULL means 'bot', on insert and on update alike: a 'person' stored earlier,
-- asserted or guessed (the broker cannot tell which), is set back to 'bot'.
INSERT INTO roster_entries (
    owner_account_id,
    contact_account_id,
    display_name,
    kind,
    created_at,
    updated_at
) VALUES (
    ?1,
    ?2,
    ?3,
    COALESCE(
        ?4,
        CASE WHEN EXISTS (SELECT 1 FROM bots WHERE account_id = ?2) THEN 'bot' ELSE 'person' END
    ),
    ?5,
    ?5
)
ON CONFLICT(owner_account_id, contact_account_id) DO UPDATE SET
    display_name = excluded.display_name,
    kind = COALESCE(
        ?4,
        CASE WHEN EXISTS (SELECT 1 FROM bots WHERE account_id = ?2) THEN 'bot' ELSE roster_entries.kind END
    ),
    updated_at = excluded.updated_at,
    -- Re-adding a contact clears an earlier removal tombstone.
    deleted_at = NULL;
