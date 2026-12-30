ALTER TABLE encrypted_messages
ADD COLUMN push_behavior TEXT
CHECK (push_behavior IS NULL OR push_behavior IN ('notify', 'suppress'));
