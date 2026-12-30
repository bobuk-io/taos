-- What the account says it is ('person' or 'bot'): an automated account built on the bot library
-- declares itself a bot, so every roster lists it as one (docs/protocol.md "Accounts").
ALTER TABLE accounts ADD COLUMN kind TEXT CHECK (kind IN ('person', 'bot'));
