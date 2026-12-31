# Security of Taps

The service sits next to some of the most sensitive things a household has: a signed-in Telegram account
and a phone that receives one-time codes. What it holds, what is sealed, and what leaves the machine:

- **The passphrase** is chosen on the page and typed there after every start; it is kept nowhere. It opens
  the vault (`vault.json`: an X25519 key pair whose private half is encrypted, AES-GCM, under a key made
  from the passphrase with scrypt) and makes the Telegram session's key. Lock forgets both keys.
- **The log** of calls and SMS — numbers, senders, texts, one-time codes among them — is sealed entry by
  entry to the vault's public key (an ephemeral X25519 key, HKDF-SHA256, AES-GCM): the service writes it
  while locked and cannot read it back until unlocked. Only the time of each entry is in the clear, so old
  ones are dropped after 90 days without the passphrase. It is read only through the API, while unlocked,
  and never written to the service's own logs.
- **The Telegram account.** Signing in happens on the page (or through a controller): the phone number, the
  code and the account's password pass through the service to TDLib and are stored nowhere — but, typed into
  a running process, they pass through its memory. TDLib's database is encrypted under the passphrase's
  key. The tap stays offline and never opens a chat, so the phone keeps its notifications and unread marks.
  TDLib logs only fatal errors: above that it writes whole messages it could not process to the journal.
- **The phone.** The machine is a paired, trusted Bluetooth device for it; the pairing keys live in BlueZ's
  storage (`/var/lib/bluetooth`, root only). The service answers a call only to carry it into a room a
  webhook offered for it, and dials only when the API asks; the audio leaves encrypted with the room's key. So the
  webhook of a call rule can have a call answered, heard and recorded: give call rules only webhooks you trust with that. Each message is fetched,
  sealed into the log and handed to the rules; obexd's copy of it is deleted at once. The phone's address
  book is read to name callers and senders: obexd's copy is deleted at once, the names are kept in memory
  only.
- **Recordings** of the calls it carries — the caller's track and the answerer's, and who called — are
  sealed like the log. Only a recording's id, time, length and state are in the clear; hearing one needs
  the service unlocked. A recording is kept only when someone says so through the API, and erased when they
  say so or a day after the call when nobody does.
- **The page and its API** answer only the config's `[web] token` (or the session cookie it buys: HttpOnly,
  SameSite=Strict, and a changing request must carry a header no other site can send). The service listens
  on the machine itself by default; reach it through something that adds HTTPS and keeps strangers out, such
  as `tailscale serve`, never plain HTTP across a network.
- **A controller** linked on the page can use the whole API, the passphrase and the log included: link only
  one you trust as much as the page's token. It can also have the phone call any number, at your cost. The link is a
  WebSocket the service opens; nothing listens for it.
- **Files.** The config (the page's token) and everything in the data directory are readable by their owner
  only; the service refuses a config that others can read. Rules keep their webhooks' tokens; the API never
  shows them back. State files keep ids and dates, never a message's text.
- **Backups.** `GET /api/backup` (for a controller) and `taps backup` (on the machine) hand out the config
  and the data directory as they are on disk: the vault and the log sealed; the page's token, the webhooks'
  tokens, the Telegram application and the controller's token in the clear. The Telegram session and the
  recordings are never in a backup. Keep one as you keep the page's token; `taps backup` writes it readable
  by its owner only.
- **What leaves the machine** is what a rule matched, posted to that rule's webhook (use HTTPS); the audio of a
  call carried into a room, and how that call stands, to the addresses its webhook or the controller named; what
  the API answers the page or the controller — a backup among it; and what TDLib says to Telegram.
- **The service's own logs** (the journal) name rules, the Telegram senders they watch, webhooks' hosts, the controller's
  address, the phone's name and Bluetooth address, the Telegram account's id and the ids of messages and calls: no
  text, no caller, no token.

Report a vulnerability as [the repository's SECURITY.md](../SECURITY.md) says.
