# SQLite contract

The broker's persistence, kept as plain SQL. The Rust code compiles every file here into the
binary with `include_str!` (most through `src/store/queries.rs`), so a file nothing includes is
dead and goes.

- `schema.sql` creates a new database at the current schema.
- `migrations/` contains idempotency-guarded incremental changes. The server
  applies them by checking columns, then sets `PRAGMA user_version`.
- `queries/` contains reusable read and write statements. Positional parameters use
  SQLite's `?1` form; cursor/filter queries use named parameters such as
  `:account_id` and `:before_sequence`.
- `runtime/set_user_version.sql` sets the schema version and must stay aligned with
  the schema.

The broker enables `PRAGMA foreign_keys = ON`, uses a busy
timeout, executes message insertion plus delivery fan-out in one transaction,
and preserves the exact-retry rule for `message_id`: the same envelope is
idempotent, while a different envelope with the same ID is a conflict.

Sequence cursors are server acceptance cursors. Fetch `limit + 1` rows ordered
by `server_sequence DESC`, return at most `limit`, and expose the minimum
returned sequence as `next_before_sequence` when more rows exist.
