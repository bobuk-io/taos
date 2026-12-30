-- Every encrypted file for the orphan report (docs/protocol.md "Orphan files"): whether its
-- references are tracked (uploaded from schema 27 on) and whether any stored envelope points at it.
SELECT
    file.file_id,
    file.owner_account_id,
    file.recipient_account_id,
    file.chat_id,
    file.size_bytes,
    file.created_at,
    file.refs_tracked,
    EXISTS (SELECT 1 FROM encrypted_file_refs AS ref WHERE ref.file_id = file.file_id) AS referenced
FROM encrypted_files AS file
ORDER BY file.created_at, file.file_id;
