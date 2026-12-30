-- Calls to bots (docs/protocol.md "Registration", docs/design-proposals/bot-calls.md §5.1): a bot says
-- it takes calls, so clients show the call button only for the bots that do. 0 for every existing
-- account until it says otherwise.
ALTER TABLE accounts ADD COLUMN accepts_calls INTEGER NOT NULL DEFAULT 0;

PRAGMA user_version = 28;
