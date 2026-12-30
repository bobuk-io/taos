-- Schema 48: the push tag of an iPhone's PushKit token, as in 0048_push_tags.sql.
ALTER TABLE device_voip_tokens ADD COLUMN push_tag TEXT;
