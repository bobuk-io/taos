# Settings of the broker

The broker is configured with environment variables, read once at start. An empty value counts as unset.
Server Admin shows the values in effect, secrets only as "set".

A value the broker cannot use is not fatal, except for `TAO_BIND` and `TAO_DB`: it says so in the log,
or falls back to the default.

## Basics

| Variable | Default | Meaning |
| --- | --- | --- |
| `TAO_BIND` | `127.0.0.1:1033` | Address and port to listen on. `0.0.0.0:1033` in the container. |
| `TAO_DB` | `tao-silence.sqlite3` | The database file; its directory is created. `/data/tao-silence.sqlite3` in the container. |
| `TAO_PUBLIC_BASE_URL` | none | The `https://` address people use, without a path. Invitation links are built from it, and signed requests are checked against it. |
| `TAO_REQUEST_HOST_ALIASES` | none | Other addresses requests may be signed for, separated by commas: internal ones bots use, or the old name during a move. |
| `TAO_SUPPORT_EMAIL` | none | Named on `/privacy`, `/terms` and `/support`. |

## Access

| Variable | Default | Meaning |
| --- | --- | --- |
| `TAO_ADMIN_TOKEN` | none | The operator's token, at least 32 characters. Without it the admin API is off and nobody can make the first invitation. |
| `TAO_ADMIN_ACCOUNT_ID` | none | The account of the server's one admin, who gets the Server Admin app. |
| `TAO_BOT_MASTER_KEY` | none | 32 bytes in base64url. Encrypts the keys of token bots; without it there are none. |
| `TAO_GROUP_BOT_ACCOUNT_ID` | none | The one bot, with its own keys, that groups may have. |
| `TAO_REQUEST_MIN_VERSION` | `v1` | The oldest request signature taken: `v1`, `v2` or `v3`. |
| `TAO_APP_LOCK_MIN_INTERVAL_SECONDS` | `3600` | How long after an unlock the phones' app lock does not ask again. `0` to `86400`. |

`TAO_REGISTRATION` is read no more: a server is always invitation-only. `TAO_REQUEST_V1=off` is the old
way to say `TAO_REQUEST_MIN_VERSION=v2`.

## The invitation page

| Variable | Default | Meaning |
| --- | --- | --- |
| `TAO_INSTALL_URL` | none | Where to get the apps, for every platform without a better answer. |
| `TAO_INSTALL_URL_IOS` | `TAO_INSTALL_URL` | The iPhone and iPad link: App Store or TestFlight. |
| `TAO_DOWNLOADS_DIR` | none | A directory of builds this server hands out itself. See [its layout](protocol.md#downloads). |

## Messages, files and devices

| Variable | Default | Meaning |
| --- | --- | --- |
| `TAO_HISTORY_LIMIT` | none | Keep at most this many delivered messages per account. Unset keeps all. Saved Messages do not count. |
| `TAO_FILE_DIRECTORY` | `files` beside the database | Where encrypted files are stored. |
| `TAO_FILE_MAX_BYTES` | 64 MiB, also the most | The largest single upload. The apps send bigger files in parts of 64 MiB, so a lower value breaks those. |
| `TAO_FILE_OWNER_QUOTA_BYTES` | none | The most one account's files may take together. |
| `TAO_DEVICE_DORMANT_DAYS` | `7` | A device not seen for so long stops getting copies. It catches up when it returns. |
| `TAO_DEVICE_FORGET_DAYS` | `60` | A device not seen for so long leaves its account's device list, if the person used another device since. It registers again by itself if TaoS opens on it. A device that waits to be erased leaves the list too, but its order stays. `0` keeps every device. |
| `TAO_FILE_VAULT_ACCOUNT_ID` | none | An account people may let read files from their Saved Messages ([file vault](protocol.md#file-vault-optional-household-server-file-access)). |
| `TAO_FILE_VAULT_LABEL` | `server` | How the apps name it when they ask for consent. |

## Push

See [push.md](push.md). The first three Apple settings go together.

| Variable | Default | Meaning |
| --- | --- | --- |
| `APNS_KEY_ID`, `APNS_TEAM_ID` | none | The APNs key's id and the Apple developer team. |
| `APNS_PRIVATE_KEY_PATH` | none | The `.p8` file. |
| `APNS_PRIVATE_KEY` | none | Its contents instead of a path. |
| `APNS_TOPIC` | each device's own bundle id | Replaces the bundle id for all devices. Rarely right. |
| `TAO_FCM_SERVICE_ACCOUNT_FILE` | none | The Firebase service-account JSON file. |
| `TAO_PUSH_NOTIFICATION_MIN_INTERVAL_SECONDS` | `3` | At most one push per device and sender in this time. |

## Calls

All three, or calls are off.

| Variable | Default | Meaning |
| --- | --- | --- |
| `TAO_LIVEKIT_URL` | none | `wss://` address of the LiveKit server, for the apps and for the broker. |
| `TAO_LIVEKIT_API_KEY`, `TAO_LIVEKIT_API_SECRET` | none | The same pair as in LiveKit's configuration. |

## Maps

| Variable | Default | Meaning |
| --- | --- | --- |
| `TAO_MAP_STYLE_URL` | none | A MapLibre style, `https://` only. It may carry the provider's key; the apps receive it. |
| `TAO_MAP_DARK_STYLE_URL` | the light one | The same for dark appearance. |

## AI

| Variable | Default | Meaning |
| --- | --- | --- |
| `TAO_AI_PROVIDER` | none | `openrouter` or `openai`. |
| `TAO_AI_API_KEY` | none | That provider's key. |
| `TAO_AI_MODEL` | `openai/gpt-4o-mini` or `gpt-4o-mini` | The model for everybody. |
| `TAO_AI_DAILY_LIMIT` | none | Completions per account a day; `0` or unset is no limit. |
| `TAO_AI_DAILY_LIMIT_OUTER` | none allowed | The same for `outer` accounts. |
| `TAO_AI_MAX_TOKENS` | `4096` | The longest answer. |

## Limits and the log

| Variable | Default | Meaning |
| --- | --- | --- |
| `TAO_HEADER_TIMEOUT_SECONDS` | `30` | A connection that sends no request for so long is closed. |
| `TAO_REQUEST_TIMEOUT_SECONDS` | `120` | An ordinary request gets `408` after this. Keep it above 60, the longest long poll. |
| `TAO_LARGE_BODY_CONCURRENCY` | `16` | Uploads at once; more wait their turn. |
| `TAO_ACCESS_SUMMARY_SECONDS` | `300` | How often the log sums up polls. `0` writes each batch at once. |
