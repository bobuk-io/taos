-- An envelope's `file_ids` (docs/protocol.md "Orphan files"): one row per id the broker holds a
-- file for; an unknown id inserts nothing.
INSERT OR IGNORE INTO encrypted_file_refs (file_id, message_id)
SELECT file_id, ?2 FROM encrypted_files WHERE file_id = ?1;
