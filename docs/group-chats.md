# Group chats

This document describes group chats: the decisions behind them, how they are secured, and how the
broker, the clients and the bot library implement them. The wire format is specified in
[protocol.md "Groups"](protocol.md#groups-schema-33), client behaviour in
[client.md "Groups"](client.md#groups). Groups are built in the broker, in all four clients (macOS,
iOS, Android, Windows) and in the Python bot library (`Bot/tao_bot`). Where the broker differs from
the original design, §5.9 says how. Code is referred to by function or file name.

---

## 1. Decisions

| Question | Decision |
|---|---|
| Who manages groups | **Only the server admin** (the account `TAO_ADMIN_ACCOUNT_ID`): it creates groups, chooses and changes their members, renames and archives them. Members add and remove nobody. |
| Leaving | A member can leave by itself. |
| Limits | **None** as a product rule: no ceiling on members and none on the size of a group's files. Only people the admin chose are in a group, and all their files should go through. The transport has limits of its own (§3.2, §5.3, §5.7). |
| Files | A file is encrypted and uploaded **once**; each member gets only a wrap of its key, not a copy of the file. |
| Bots | A group has at most **one** bot, the server's group bot (an assistant bot). It answers only when it is addressed directly: an @mention or a reply in its thread. The client marks the addressing on the wire (§5.4), so the bot needs no heuristics. |
| Renaming | Part of v1, admin only. |
| What the bot sees | **The whole history of the group, but at the moment it is addressed, not in real time.** Until somebody addresses it, nothing goes to it; the message that addresses it brings everything it does not have yet (§7.1). |
| Who can be in a group | The server's own people and guests of the outer circle (`outer`), as the admin chooses. |

---

## 2. How it works, in short

- **A group is We with signed members.** The transport is We's: the client seals a message
  separately for each member (and for its own account) and sends all the copies in one request; the
  broker stores and delivers them without reading anything. A copy is marked with the group's
  `chat_id`, and the decrypted text carries the same `chat`. One thing is added: **the admin signs
  the member list**.
- **Signed members.** The group document (`id`, revision, hash of the previous revision, admin,
  title, archived flag, members, bot) is signed with the admin's Ed25519 key. Clients and the bot
  seal copies only to the accounts in the checked document, so the broker cannot add a reader.
- **Leaving** is a statement signed by the member itself. The broker and the clients apply it at
  once, and the admin's client silently issues a revision without that member the next time it
  starts.
- **Members' keys** are pinned as contacts' keys are, by account id. A member's changed key does not
  block the group: that member's copy is held, everybody else's goes out.
- **Envelope signatures** are checked on every copy (policy `drop`). The author is the envelope's
  signer, and it must be a member under the revision the copy names (§4.3). In envelope v2,
  `chat-id` is part of the signed canon.
- **Files** are uploaded once, as a group file (`POST /v1/files/raw/{group_id}`). The file's key
  travels inside each member's copy, which is what makes the copy that member's wrap of the key.
  Files above 64 MiB go in parts (`blob.parts`).
- **The group bot** is the only bot groups can have (`TAO_GROUP_BOT_ACCOUNT_ID`), an end-to-end
  encrypted bot with keys of its own. Until it is addressed (`addressed_to`), nothing goes to it. A
  message that addresses it brings the question and all of the group's conversation it does not have
  yet (§7.1), so it answers knowing the whole history. It answers with an ordinary group send.
- **UI.** For a member a group is an ordinary chat: a row in the list, authors over the bubbles,
  Group Info with the members and their safety codes, "Leave Group…". The admin also has "New
  Group", editing of the members and the title, archiving, and a list of all groups in Settings.

---

## 3. What groups build on

### 3.1 Existing parts that groups reuse

| Part | What it gives groups |
|---|---|
| **We** (schemas 18, 21, 22): `POST /v1/we/messages`, `chat_id` on copies in every read path, chat files, reactions, edits and deletes with `chat`, pushes by chat | Groups repeat We's route, its answer (`accepted` / `rejected` / `missing_account_ids`), its routing rule and its set of features. The We code in the four clients is the model |
| **Envelope signature checks** in all four clients, policy `drop` | The author of a group copy is proved by a signature; the `chat_id` mark is not the only protection |
| **Key bundle v2**, trust-on-first-use pinning, the safety code | Members' keys are checked and pinned. Groups bring a shared pin store, which We's members use too |
| **Signed members** | Introduced by groups: a document the admin signs. We's member list is signed the same way ([protocol.md "We's signed member list"](protocol.md#wes-signed-member-list-schema-34)) |
| **Encrypted lazy files** and We files uploaded once; raw upload | One group file for everybody; the copies carry only a descriptor with the key |
| **We lives outside the roster** and the contact snapshot | So does a group: a client without groups does not see it and does not break |
| **Unknown chats are dropped**: every client acknowledges and drops a copy with a `chat_id` it does not know (`TaoWe.route` in `TaoCore.swift`, `TaoWe.route` on Android, `TaoWe.IsWe` on Windows) | A client without groups does not file group copies into a direct chat and does not fill its roster with their authors |
| **Bots with their own keys** | The one bot of a group is an end-to-end encrypted bot. A server-trusted bot is not allowed in a group: the broker would read what is addressed to it |

### 3.2 The request signature window and the body hash

A request is signed within a five-minute window, and the signature covers the hash of the body. If
files travelled inside the request, a photo for 30 members could be too big to upload in that time.
This does not limit groups:

- The 300 s window (`REQUEST_MAX_SKEW_SECONDS` in `Server/src/store/sqlite.rs`) is counted **from the
  arrival of the headers** (`stamp_arrival` in `Server/src/http.rs` sets
  `x-tao-broker-received-at` and overwrites any value the client sent). The body may take up to an
  hour more (`REQUEST_MAX_TRANSFER_SECONDS = 3600`), so a slow upload is not refused.
- `body-sha256` is in the signed canon, so the whole body has to arrive before the signature can be
  checked. For groups that does not matter, because files are not in the body. A copy is text and
  descriptors, about 1–2 KB; 1,000 members come to about 2 MB.
- Two ceilings remain, both of the transport and not of the product: a file of at most 64 MiB per
  request (`MAX_FILE_BYTES` in `Server/src/store/sqlite/files.rs`) and an hour for a body. A big
  file therefore goes **in parts** of at most 64 MiB, each a signed request of its own with its own
  window (§5.7). Raw uploads stream to disk and are hashed on the way
  ([protocol.md "Limits"](protocol.md#limits)). There is no per-account file quota by default.

---

## 4. Security

### 4.1 Signed members (P6)

**The group document.** The admin's client builds every revision and signs it with the account's
signing key. The canon (lines joined by `\n`, no trailing newline):

```text
tao-silence:group:v1
group-id:{group_id}
revision:{revision}
previous:{previous}
admin-account-id:{admin_account_id}
title:{title}
archived:{true|false}
members:{account_id,account_id,...}
bot-account-id:{bot_account_id or empty}
issued-at:{issued_at}
```

- `group_id` is `grp_` and 22 base62 characters from a CSPRNG, chosen by the admin's client before
  the first signature. `_` does not occur in base62, so a group id is never an account id, nor `we`.
- `revision` starts at 1 and grows by 1. `previous` is the SHA-256 (lowercase hex) of the previous
  revision's canon; it is empty for revision 1.
- `title` is 1–120 characters after trimming whitespace, with no control characters and no line
  breaks.
- `members` are the people, sorted by bytes, without repeats, separated by commas; the list may be
  empty in an archived group. The admin is a member only when listed: it can manage a group it is
  not in.
- `bot-account-id` is the group's bot (0 or 1), apart from the people. That this participant is a bot
  is signed by the admin, not claimed by the broker or by the account itself. It decides who gets
  everything sealed to it and who gets only what is addressed to it (§7.1).
- `issued_at` is in milliseconds. The signature is `signature` (base64url, Ed25519 over the canon).

The JSON form the document has on the wire:

```json
{"group_id": "grp_…", "revision": 3, "previous": "hex", "admin_account_id": "…",
 "title": "Family", "archived": false, "members": ["…", "…"], "bot_account_id": "…",
 "issued_at": 1792600000000, "signature": "base64url"}
```

**A member leaves.** The member signs with its own key:

```text
tao-silence:group-leave:v1
group-id:{group_id}
account-id:{account_id}
revision:{revision}
issued-at:{issued_at}
```

`revision` is the revision it leaves (the latest its client has seen). The statement holds against
that revision; the admin decides the next one afresh.

**The effective membership** of revision r is the `members` of revision r (and its bot), minus the
accounts with a valid leave statement against r, minus deleted accounts. The broker, the clients and
the bot all count it this way.

**The rules a client and the bot check by** (one function in the shared code, §6.1):

1. The document's signature is checked with the key of `admin_account_id`, and that key by the rules
   of [key bundle v2](protocol.md#key-bundle-v2-schema-26): the id is the hash of the key, or the
   account's key chain holds for it. The latest revision must be signed by the admin's **current**
   key; a retired one does not count
   ([protocol.md "Retired keys"](protocol.md#retired-keys-december-2026)). If the check fails, the
   document is not applied and the Activity log gets a line.
2. **The group's admin is pinned.** The first checked document of a group pins its admin; a document
   of the same group from another admin is not applied, except for a hand-over (below).
3. **The server's admin is pinned.** The client remembers the admin of the first group it saw on this
   server. A new group from another admin is not applied silently: it is shown with the banner
   "Managed by a different admin" (§6.3), and sending to it is paused until the user compares the
   safety code and accepts that admin. For everyone who already has a group, this stops a broker
   that sets up a false admin and makes a group with a reader of its own.
4. **The revision only grows.** A document with a revision lower than or equal to the applied one is
   discarded (a rollback). When the revision is exactly one higher, `previous` must match the hash of
   the applied one. When revisions were skipped, the chain is not required: the admin's signature
   decides.
5. **A leave** is accepted only when the leaving member signed it, and it holds against the revision
   it names: while that one is the latest, the member is not in the effective membership. The admin
   issues the next revision without that member, or brings it back explicitly. The broker cannot
   forge somebody else's leave.

**The broker** checks the same signature when it accepts a revision (§5.3), so the membership it
stores is the one clients check, and it delivers copies only to the effective membership. But trust
does not rest on the broker: even if it names a stranger's account in `missing_account_ids`, the
client seals no copy to it, because the signed document does not list it.

**The server admin changes.** Groups belong to the admin that signed them. After
`TAO_ADMIN_ACCOUNT_ID` changes, the broker takes edits only from the new admin, and clients take
documents only from the earlier one. The old groups are therefore **frozen** (messages go on, the
members do not change), and so is We's member list, until the earlier admin hands them over.

**Handing a group over.** A hand-over is a revision signed by the earlier admin that names the new
one ([protocol.md "Handing over to a new admin"](protocol.md#handing-over-to-a-new-admin)):

- it is exactly the next revision (`previous` is the hash of the latest), with the same `group_id`,
  the same title and archived flag, the same bot or none, and only people of the latest revision.
  Those who left by a statement against it and deleted accounts may drop out; **nobody is added**;
- `admin-account-id` is the new server admin, and the signature is made with the earlier admin's
  account key. The canon is the same and there is no separate document type: what marks a hand-over
  is that the admin changed and the earlier one signed.

Rule 2 lets such a revision through: the check is the signature of the applied revision's admin over
the new revision's canon (the decision `hand_over` of the shared code). A device that did not see the
hand-over come (a new one, or one several revisions behind) checks it through the chain: each
revision is signed by its own admin, and a hand-over by the admin of the revision before it; a
revision of another admin counts only right before its hand-over (never across a gap). The group's
admin pin moves to the new admin, and so does the server admin pin if the earlier admin held it. The
earlier admin stays a known one: its groups are not another admin's under rule 3 while it has not
handed them over. The same goes for the We document.

The hand-over is signed by the earlier admin's client, but only after it asks "Hand over to the new
admin?" with the new admin's name and short id: the name is the broker's word, and the hand-over
gives that account the right to change the members. The broker tells the earlier admin that it waits
for a hand-over (`hand_over` in `GET /v1/groups` and `GET /v1/we`), and the new admin sees it in
Server Admin under "Waiting for hand-over". If the earlier admin's account is deleted, nobody can
hand over: the groups and We stay as they are.

**Remaining risks.**

- The broker can roll the members back **for a device that has not seen the new revision** (a new
  device, a phone that slept for long). It shows that device an old revision which still lists a
  removed member, and that member then gets the device's copies. A device that saw the new revision
  rejects the rollback. The risk is narrowed because the account's other devices usually see a
  revision quickly; full protection (the revision in self-sync) is not built.
- The broker can **withhold** anything from anyone. That is so in direct chats too.
- The broker sees the title, the members, the bot, the time of messages, and that N copies are one
  message (§4.5).

### 4.2 Members' keys

- The keys of everyone a client seals to or whose signatures it checks (We's members, group members,
  the admin) are kept in **one pin store by `account_id`** on the device: the pinned
  `signing_public_key` and `encryption_public_key`, the last checked `key_bundle`, a different key
  that is held aside with its time, and `verified_at`. An account that is a contact keeps the pin it
  has as a contact, under the same rules
  ([client.md "Key pinning and the safety code"](client.md#key-pinning-and-the-safety-code)).
- A member's keys come from the answer to `GET /v1/groups/{id}` (`members[]` with `key_bundle`) and
  are checked as a contact's are: the id is the hash of the signing key, the bundle verifies, the
  keys match the pin.
- **A member's encryption key changed** with no newer bundle signed by the pinned key. (A rotation
  the account itself signed is taken silently, as for a contact.) The new key is held aside; the copy
  for this member is **not sealed** and waits in the outbox; everybody else gets the message. The
  group shows the banner "{name}: the security key has changed…" with the actions "Compare Safety
  Code" and "Accept New Key". Once the key is accepted, the held copies go to that member under the
  same `client_message_id`. The whole group is not blocked because of one phone: that would stop
  everybody's conversation.
- **The safety code** with any member is on the member card (tap the row in Group Info): the same 60
  digits and Baukode as in Contact Info, and the same "verified" mark. It matters most for the admin,
  whose key signs the members.

### 4.3 Envelope signatures (policy `drop`)

A group copy is an ordinary envelope and is checked like any other
([client.md "Message authenticity"](client.md#message-authenticity)): the signer's key comes from the
pins (§4.2), and the check comes before decryption. A failed copy is acknowledged and dropped; one
whose signer's key is unknown stays in the inbox until the next poll. Groups add:

| Check | Where | Otherwise |
|---|---|---|
| The envelope's `chat_id` and the `chat` in the text match and name a known group | client, bot | ack + drop (after one `GET /v1/groups` if the group is unknown) |
| The signer is a member of the revision **the copy names** (`chat_revision` in the text, [protocol.md "The chat's revision in a payload"](protocol.md#the-chats-revision-in-a-payload)): the revision is in the checked chain and its hash matches, it lists the author, and the author did not leave against it and is in the applied revision (§6.1, `chat_revision_verdict`). A revision newer than the applied one: read the groups again, and the copy waits (acknowledged, not shown, up to 7 days). A copy without the field and with `sent_at` before 28 December 2026 goes by the older rule: the author is in the membership of the revision in force at the copy's `server_sequence`, with no leave before it (`member_at`). Without the field and later than that: drop | client, bot | ack + drop. The broker cannot slip in a message from an account that is not in the group, neither with an old `server_sequence` nor by holding a revision back. A message a removed member sent "from the past" is dropped with a line in the chat |
| An own copy (`sender == self`) | client | taken as outgoing, with no membership check |
| An edit or a delete comes from the message's author only | client, bot | ignored (as in We) |
| `tao-silence-read`, a stream, buttons, `mini_app_action`, a secret request in a group envelope | client | ack + drop (groups do not have them, §8) |

### 4.4 Envelope v2

Group copies are [envelope v2](protocol.md#envelope-v2-schema-30) only, and have been from the first
day: v2 (schema 30) came before groups (schema 33), on a flag day when all clients, the bot library
and the broker switched together. In v2 the AAD is the canon without the signature, the HKDF `info`
includes `epk || rpk`, and the plaintext is padded. Two things matter for groups:

- **The v2 canon has the line `chat-id:{chat_id}`** (empty for a direct message, `we` for We, `grp_…`
  for a group). The sender signs the chat mark, and it is part of the AAD, so the broker cannot move a
  copy from one chat to another. The rule "both marks match" thus rests on a signature. The `chat`
  field stays in the text.
- Copies are sealed by the same `create_message_envelope` as every other message; groups have no
  sealing code of their own.

A message is sealed per account, not per device. If that ever changed, the group document would stay
as it is, since it lists accounts, and so would the route, since it takes any list of copies.

### 4.5 What the broker sees

The broker sees the title, the admin, the members, the bot, the time of every message, and that N
copies are one message (the shared `client_message_id` in the deletion keys). It does **not** see who
addressed whom (`addressed_to` is inside the ciphertext), but it does see that a copy went to the bot,
which means the bot was addressed. Group pushes carry no preview, no title and no author's name: the
device writes the title, the author and the text itself (§5.5).

---

## 5. Protocol and broker

The broker is the Rust one in `Server/src`. Groups are schema **33** (`0033_groups.sql`).

### 5.1 Identity, capability, the group bot

- `GET /v1/server-info` lists the capability **`groups`**. There is no rollout flag: only the admin
  makes a group.
- `TAO_GROUP_BOT_ACCOUNT_ID` is the only bot that can be put in `bot-account-id`. It counts only when
  it is an existing account that declared `kind: bot` and is **not server-trusted** (`trust` ≠
  `server`): otherwise the broker would read what is addressed to it. While it counts, `server-info`
  has `"group_bot": {"account_id": "…", "display_name": "Assistant"}` for the admin's client to
  offer; members learn of the bot only from the signed document.

### 5.2 Schema

```sql
-- the latest revision of each group (quick checks on delivery)
CREATE TABLE groups (
    group_id          TEXT PRIMARY KEY,           -- 'grp_' + 22 base62
    admin_account_id  TEXT NOT NULL,
    revision          INTEGER NOT NULL,
    title             TEXT NOT NULL,
    archived          INTEGER NOT NULL DEFAULT 0,
    bot_account_id    TEXT,
    created_at        INTEGER NOT NULL,           -- ms
    updated_at        INTEGER NOT NULL
);
-- every revision, as signed
CREATE TABLE group_revisions (
    group_id        TEXT NOT NULL REFERENCES groups(group_id) ON DELETE CASCADE,
    revision        INTEGER NOT NULL,
    document_json   TEXT NOT NULL,                -- the JSON form of §4.1, with signature
    accepted_at     INTEGER NOT NULL,
    after_sequence  INTEGER NOT NULL,             -- MAX(server_sequence) on acceptance
    PRIMARY KEY (group_id, revision)
);
-- everyone a revision listed (people and the bot), to find an account's groups
CREATE TABLE group_members (
    group_id          TEXT NOT NULL REFERENCES groups(group_id) ON DELETE CASCADE,
    account_id        TEXT NOT NULL,
    is_bot            INTEGER NOT NULL DEFAULT 0,
    removed_revision  INTEGER,                    -- NULL while the latest revision lists it (§5.9)
    PRIMARY KEY (group_id, account_id)
);
CREATE INDEX idx_group_members_account ON group_members(account_id);
-- leave statements
CREATE TABLE group_leaves (
    group_id        TEXT NOT NULL REFERENCES groups(group_id) ON DELETE CASCADE,
    account_id      TEXT NOT NULL,
    revision        INTEGER NOT NULL,
    statement_json  TEXT NOT NULL,                -- the canon's fields + signature
    accepted_at     INTEGER NOT NULL,
    after_sequence  INTEGER NOT NULL,
    PRIMARY KEY (group_id, account_id, revision)
);
-- counts the changes of an account's groups, like the read state's revision
CREATE TABLE account_group_state (
    account_id  TEXT PRIMARY KEY REFERENCES accounts(account_id) ON DELETE CASCADE,
    revision    INTEGER NOT NULL
);
```

Messages and files get no new columns: `encrypted_messages.chat_id` (schema 21) and
`encrypted_files.chat_id` (schema 22) take `grp_…`, and `chat_read_state` takes it as
`peer_account_id` (§5.6). `group_members` has no foreign key to `accounts`: a deleted account stays in
the signed document, and the broker just leaves it out of the effective membership. Every revision
and every leave increases `account_group_state.revision` for everyone who was or became a member, and
for the admin.

### 5.3 Routes

All are signed by an active device. "There is no such group" and "you were never in it" are the same
error: `404 {"error": "group not found"}`.

| Route | Who | Body → answer | Rules |
|---|---|---|---|
| `GET /v1/groups` | anyone | → `{"revision": n, "admin": {…} \| null, "manager": bool, "groups": [Group]}` | The groups whose effective membership has or had the account (when it had: `member: false`, and the last revision it can see is the one that removed it). The admin gets every group of the server (`manager: true`). `admin` is the server admin with its keys and bundle. `hand_over` lists the groups an earlier admin still has to hand over (§4.1) |
| `GET /v1/groups/{id}` | member, former member, admin | → `Group` | One group |
| `GET /v1/groups/{id}/revisions` | the same | → `{"revisions": [document + after_sequence], "leaves": [statement + after_sequence]}` | The whole chain; for a former member, up to and including the revision that removed it. Needed for system lines and for checking the authors in the history on a new device |
| `PUT /v1/groups/{id}` | server admin (an earlier admin for a hand-over, §4.1) | `{"document": {…}, "readd": [account_id]}` → `Group` | A new revision. Revision 1 creates the group (`409 group exists` when the id is taken). Otherwise `revision` = current + 1 and `previous` = the hash of the current one, or `409 {"error": "group revision conflict"}` (the client reads the group again and retries). The signature holds under the key of `admin_account_id` (`401`); `admin_account_id` = the current server admin = the group's admin (`403`). Members are existing people (`404` / `400 "bots go in bot_account_id"`); the bot is only `TAO_GROUP_BOT_ACCOUNT_ID` (`400 "only the group bot can join groups"`). An account with a leave statement against the current revision can be brought back only by naming it in `readd` (`409 "member left; list it in readd to add back"`): this protects against a stale admin client |
| `POST /v1/groups/{id}/leave` | member | `{"statement": {…}}` → `Group` | The leaving member's signature, `account_id` = the signer, `revision` = the current one (otherwise `409`, and the client reads the group again). The admin does not leave by statement: it issues a revision without itself |
| `POST /v1/groups/{id}/messages` | member (people and the bot) | `{"copies": [envelope]}` → as in We | See below |
| `POST /v1/files/raw/{group_id}`, `POST /v1/files` with `"chat_id": "grp_…"` | member | as in We | A group file (§5.7) |
| `PUT /v1/chats/{group_id}/read`, `GET /v1/read-state` | member, former member | as for other chats | §5.6 |
| `POST /v1/messages/delete` | author | as in We | The same deletion keys |

`Group`:

```json
{
  "group_id": "grp_…", "member": true, "archived": false,
  "document": {"…": "the latest revision the caller may see"},
  "leaves": [{"group_id": "grp_…", "account_id": "…", "revision": 3,
              "issued_at": 1792600000000, "signature": "…"}],
  "members": [{"account_id": "…", "display_name": "Anna", "kind": "person",
               "signing_public_key": "…", "encryption_public_key": "…", "key_bundle": {…}}],
  "after_sequence": 4211
}
```

`members` has the keys and names of everyone in `document.members`, of `bot_account_id` and of
`admin_account_id`, so the client needs no separate account requests. It is a hint; who is in the
group is only in `document`.

**Sending: `POST /v1/groups/{id}/messages`.** It follows `send_we`
(`Server/src/store/sqlite/we.rs`):

- 1..1,000 copies per request; with more members, one message takes several requests (this is how the
  transport is cut, not a limit of the group). The body is up to `MESSAGE_BODY_LIMIT` (32 MiB), more
  than the 6 MiB default that We's route has, because a long text × 1,000 copies may not fit in 6 MiB.
- The sender and the device of every copy are the signer's; a repeated recipient is `400`; a signer
  outside the effective membership is `403 "only members can write to this group"`; an archived group
  is `403 "group is archived"`.
- A copy for a recipient outside the effective membership is not stored and comes back in `rejected`
  with `"not a member of this group"`; a person without a copy is named in `missing_account_ids`.
  **The bot is never in `missing_account_ids`**: only what is addressed to it is sealed to it (§7.1).
- Copies are idempotent by transport id, as in We. The sender puts the group's id in each copy's
  `chat_id` and signs it. A copy with another chat's `chat_id`, and a group copy sent to
  `POST /v1/messages`, are `400 chat_id_mismatch`.
- **Signatures are checked before the transaction**: the signer's key is read once, the Ed25519
  signatures of all copies are checked without the database lock, and the transaction holds only the
  membership checks and the inserts.
- Inbox, live, history, `history/around` and admin reads return `chat_id: "grp_…"` the same way as
  `we` (`envelope_from_row`).

**The signal that members changed.** `GET /v1/inbox/{device_id}` adds `groups_revision` (the counter
in `account_group_state`) when it is above 0, and the client calls `GET /v1/groups`, as with
`read_state_revision`. A live socket opened with `?groups=1` gets the frame
`{"type": "groups", "revision": n}`; older clients do not send the parameter and see no frame. A
change of members sends no push.

### 5.4 The text of a copy

A group message is a `tao-silence-message` (a reaction, an edit and a delete have their own kinds)
with `"chat": "grp_…"` and a shared `client_message_id`, exactly as in We. It carries
`chat_revision`, as every payload in a group or We does (§4.3). One field belongs to groups alone:

```json
{"version": "v1", "kind": "tao-silence-message", "chat": "grp_…",
 "client_message_id": "uuid", "text": "@Assistant what's the weather tomorrow?",
 "addressed_to": ["<the bot's account id>"]}
```

**`addressed_to`** lists the accounts the message is addressed to. The sender's client sets it, so the
recipient does not parse the text:

1. the user picked a member in the composer's `@` suggestions (§6.3): that id is in the list while the
   `@Name` token has not been erased from the draft;
2. the message is a reply in a thread whose root the group's bot wrote **or** whose root was addressed
   to the bot: the client adds the bot's id itself;
3. the message is a quoting reply (`reply_to`, [client.md "Replies"](client.md#replies)) to a message
   the group's bot wrote: the client adds the bot's id here too (it passes it to
   `group_addressed_to` among those picked with `@`).

The recipient guesses nothing: it is addressed when `own_account_id ∈ addressed_to`. Only
`tao-silence-message` has the field; reactions, edits and deletes are addressed by their target
(§7.1). In v1, mentioning a person only addresses the message (highlighting it is not required). It
gives no separate notification: the group notifies everyone anyway.

**`history`** is only in the group bot's copy, and only in a message addressed to it (§7.1). It is an
array of the group's messages since the bot was last addressed, in order, each
`{client_message_id, author_account_id, sent_at, text, thread_root_id?, attachments?}` as it stands now
(edits applied, deleted ones left out; `attachments` is the metadata and keys of the group's files).
People's copies do not have the field. The broker does not see it: it is inside the encrypted text.

The features are We's
([protocol.md "Message features in We"](protocol.md#message-features-in-we-schema-22)):
attachments (lazy files only, never inline in a group), thread replies, forwarding, contact cards,
reactions, and edits and deletes of one's own messages. `push_behavior`: messages are `notify`
without `push_preview`; reactions, edits, deletes and the own copy are `suppress`.

### 5.5 Push

As in We, with the group in place of `we`, and neutral like every push
([protocol.md "What a push carries"](protocol.md#what-a-push-carries-schema-27)): it carries neither
the group's title nor the author's name. The device writes the notification from its own copy of the
signed document: the group's title as the title, the author's name as the subtitle.

- APNs: `thread-id` and `apns-collapse-id` are `taos-{group_id}`; the payload has
  `"chat_id": "grp_…"`.
- FCM: `data.chat_id` and the collapse key `taos-{group_id}`.
- The rate limit counts by recipient device and **chat**, not by author: otherwise a group of ten
  would wake a phone ten times.
- The bot needs no push.

### 5.6 History, read state, deletes, accounts

- **History.** Copies are ordinary `encrypted_messages` rows of the recipient: `GET /v1/history`
  returns them with `chat_id`. A new member sees messages only from the moment it started getting
  copies (as in We). The history limit is the common one (`TAO_HISTORY_LIMIT`, no limit by default).
- **Read state.** `PUT /v1/chats/{group_id}/read` and the rows of `GET /v1/read-state` with
  `peer_account_id: "grp_…"` work for current and former members (`404` otherwise). Groups have no
  read receipts (✓✓).
- **Deletes.** An author deletes its own messages (`POST /v1/messages/delete` by the deletion keys),
  as in We. Deleting somebody else's message is not in v1.
- **Deleting an account.** The account drops out of the effective membership at once (on the broker),
  clients stop sealing copies to it (the key lookup answers `404`/`410`), and the admin's client
  issues a revision without it at its next start. The admin cannot delete its own account through
  Server Admin (`400`). If the admin's account does disappear, the groups are frozen, as when the
  admin changes (§4.1).

### 5.7 Files: once for everyone

- **A group file.** A member uploads it with `POST /v1/files/raw/{group_id}` (or the JSON form with
  `"chat_id": "grp_…"`). `encrypted_files.chat_id` is `'grp_…'`, `recipient_account_id` is the
  uploader, and it is stored in `.../<owner account>/group/<file_id>.enc`. The uploader and the
  group's **effective membership** can read it (the bot too, though it does not have the key unless a
  copy was sealed to it). An account that was removed or left cannot download what it had not
  downloaded yet. Server-trusted bots cannot use the route (as with `we`).
- **Each member's wrap of the key.** The file's AES-256-GCM key appears neither in the upload nor in
  the database: it is in the `blob` descriptor inside the text, and the text is sealed with X25519 to
  each member separately. A member's copy is its wrap of the key, while the file is encrypted and
  uploaded once. No new cryptography is needed.
- **Big files in parts: `blob.parts`.** A file whose ciphertext does not fit one 64 MiB upload is
  encrypted in parts. The plaintext is cut into pieces; each is sealed with AES-256-GCM under the same
  file key and a random 12-byte nonce of its **own** (combined nonce + ciphertext + tag), uploaded in
  a request of its own, and gets a `file_id` of its own. The descriptor:

  ```json
  "blob": {"file_id": "first part's file_id", "key_b64": "…", "sha256": "first part's sha256",
           "size_bytes": 3221225472,
           "parts": [{"file_id": "…", "sha256": "…", "size_bytes": 67108864}, "…"]}
  ```

  The top `size_bytes` is the whole plaintext; a part's is its ciphertext (as in the upload's answer).
  The descriptor itself, which is inside the signed copy, fixes the order and the integrity: the
  recipient checks each part's hash and the total size. A file that fits one upload goes as one
  `file_id` without `parts`. To the broker each part is an ordinary file. The mechanism is common to
  all chats, so a video above 64 MiB goes in a direct chat too.

  The full specification is [protocol.md "Big files in parts"](protocol.md#big-files-in-parts). In
  detail:
  - The top of the descriptor keeps the `file_id` and `sha256` **of the first part**. A client that
    does not know parts decodes the message and shows the attachment (it cannot open it) instead of
    losing the whole message over a `blob` without a `file_id`. A reader that knows parts goes by
    `parts` alone.
  - A part is 64 MiB of ciphertext (64 MiB − 28 bytes of plaintext), and the last one is the rest. A
    file has at most 500 parts, about 31.25 GiB; a sender refuses a bigger one. There is no
    capability for parts.
  - A part whose upload broke off (connection, timeout) is sent again automatically, up to three
    times. macOS, iOS and Windows remember the parts already uploaded while the app runs, and sending
    the same file again uploads only the missing ones. A download goes part by part and resumes inside
    a part with `Range`; a part in the cache is not downloaded again.
  - Whatever names a file names every part: the envelope's `file_ids` (at most 32, so a file above
    2 GiB hints only its first 32 parts), deletion, the readers of the file vault, the offline pin.
    One thing changed in the broker: the `file_ids` of a server-trusted bot list every part.
  - No client has a 64 MiB ceiling on video any more (nor does Android squeeze the bitrate to fit it).
  - Android reads the chosen file and writes the opened one part by part through the disk and never
    holds it whole in memory. It sets `largeHeap`: the platform's AES-GCM (Conscrypt) takes about four
    times the memory of a 64 MiB part, and on an emulator with a 192 MB heap even an ordinary file of
    about 64 MiB crashed. The other clients hold the file in memory while they send or show it;
    Windows does not open a file above 2 GiB (a single .NET array).
  - Tests: a 200 MiB file through a real broker with the bot library (`tests/test_file_parts.py`), on
    macOS (`LayoutChecks/SavedTransportSmoke.swift`: a download stopped and resumed, the offline pin)
    and on the Android emulator (`TaoFilePartsAndroidTest`); Windows through an in-memory broker
    (`TaoFilePartsTests`); iOS with the `file-parts` self-test. The bot library opens parts made by
    Swift and Android.
- **Quotas.** There is no file quota by default; `TAO_FILE_OWNER_QUOTA_BYTES` sets one.

### 5.8 Broker tests (acceptance criteria)

- Revision 1 from the admin creates a group; from anyone else it is `403`; with somebody else's
  signature `401`; with a bot that is not `TAO_GROUP_BOT_ACCOUNT_ID`, or is server-trusted, `400`.
- A revision with a wrong `previous` or number is `409`; of two parallel edits one passes and the
  other gets `409`.
- Leaving: a signature by another key is `401`; after the leave, copies for that account are
  `rejected` and `GET /v1/groups` shows the statement; bringing it back without `readd` is `409`, with
  `readd` it passes.
- A message sent to a group whose members have no subscriptions to each other lands in everyone's
  **inbox** with `chat_id` and consecutive `server_sequence`, with no copy for the bot and without the
  bot in `missing_account_ids`.
- An account that is not a member now writes: `403`, or `404` when it was never in the group (§5.9);
  nothing is stored. An archived group: `403`.
- The current members and the uploader read a group file; an account that left gets `404`.
- The copies' signatures are checked outside the database lock (the test: a parallel request does not
  wait).
- `groups_revision` in the inbox grows for everyone affected by a revision or a leave.
- Push: `thread-id` is `taos-grp_…`, with no title, author or preview; reactions create 0 push jobs.
- The migration runs on an old database; the `capabilities` test includes `groups`.

The tests are in `Server/src/http_groups_tests.rs` (and the group case in `apns.rs`).

### 5.9 As built: differences from the original design

The sections above already describe the broker as it is. These are the points where it departs from
the original design or settles what the design left open.

- **Schema 33** (`0033_groups.sql`). `group_members` has `removed_revision`: the row stays after the
  account is removed from the group. It is `NULL` while the latest revision lists the account, and
  otherwise the number of the revision that removed it (the last one a former member can see). The
  effective membership is the view `group_participants` (the latest revision, minus leaves against
  it, minus deleted accounts).
- **Push** carries no group title and no author's name. The design had them in the APNs alert (the
  title as `alert.title`, the author as `subtitle`, `New message` as `body`). Since schema 27 a push
  is neutral, and the device writes the title and the author from its own copy of the document. The
  rest is as in §5.5: `thread-id`/collapse `taos-grp_…`, `chat_id`, the rate limit by device and
  group.
- **Errors when sending:** an account that was never in the group gets `404 group not found` (the one
  error for "no such group or you were never in it"); a former member, and an admin outside the group,
  get `403 only members can write to this group`.
- **A former member** sees the revisions up to the one that removed it, and only the leaves before
  that one: leaves against it happened when the account was no longer there.
- **The same revision again** (the same document) is `200` with no change; another document under a
  taken number is `409`. The same leave again is `200` too.
- **A new revision with a deleted account** is `404 account not found`: the admin's client takes
  deleted accounts out itself (§6.2).
- **Deleting an account** increases `groups_revision` for the other members of its groups and for the
  admin (with no live frame; the inbox shows it).
- **A live socket with `?groups=1`** sends the current revision as soon as it connects (when it is
  above 0), as calls send the current calls.
- **Sending to We** also checks the copies' signatures outside the database lock.

---

## 6. Clients

All four clients (macOS, iOS, Android and Windows) have groups, with the same features. None of
them has calls in groups. The behaviour is specified in [client.md](client.md) ("Groups"), the look
in [client-ui.md](client-ui.md) (§4.17.2 beside We, with the parts of §4.3, §4.4, §4.4.1, §4.14,
§4.15 and §9 that groups touch).

### 6.1 Shared code and vectors

One logic in three implementations, as for the signature checks:

| Function | Python (`Bot/tao_bot`) | Rust (`Client/tao-core`; UniFFI for Android, C ABI for Windows) | Swift (`TaoCore.swift`, both Apple targets) |
|---|---|---|---|
| The canon of a document and of a leave statement, signing, checking | yes | yes | yes |
| The effective membership from a document and its leave statements | yes | yes | yes |
| A copy's route: direct / we / group(id) / drop (generalizes `TaoWe.route`) | yes | yes | yes |
| Whether the author was a member at the time of the copy (`after_sequence`), for copies without `chat_revision` | yes | yes | yes |
| The verdict on a copy's `chat_revision` | yes | yes | yes |
| Whom to seal to: the people of the effective membership, the own account, and the bot if `sealsForBot` (§7.1) | yes | yes | yes |

The vectors are `Bot/tests/group_vectors.json`: documents of revisions 1–3, a leave statement, a
forged signature, another admin, a rollback, a `previous` that does not match; the expected
effective memberships; the `sealsForBot` decisions. They run in `Bot/tests`, in `cargo test` of
`Client/tao-core`, in `TaoCoreTests` on the Mac and in the iOS self-test, as
`envelope_vectors.json` does.

The shared code is pure functions only, without UI, network or storage:

| What | Python (`tao_bot/groups.py`) | Rust (`src/group.rs`; UniFFI / C ABI) | Swift (`TaoCore.swift`) |
|---|---|---|---|
| Document, leave statement, records with `after_sequence` | `GroupDocument`, `GroupLeave`, `GroupRevisionRecord`, `GroupLeaveRecord` | the same records; the C ABI takes the wire's JSON | `TaoGroupDocument`, `TaoGroupLeave`, `TaoGroupRevisionRecord`, `TaoGroupLeaveRecord` |
| Canon, hash (`previous`), id, title | `canonical_group_document`, `group_document_hash`, `canonical_group_leave`, `new_group_id`, `is_group_id`, `is_valid_group_title` | the same; `tao_group_document_canonical_json`, `…_hash_json`, `tao_group_new_id`, `tao_group_title_valid` | `TaoGroups.canonicalDocument`, `documentHash`, `canonicalLeave`, `newGroupID`, `isGroupID`, `isValidTitle` |
| Signing (the admin, the leaver) | `sign_group_document`, `sign_group_leave` | `TaoIdentity.signGroupDocument` / `signGroupLeave`; `tao_identity_sign_group_*_json` | `TaoAccount.signGroupDocument`, `signGroupLeave` |
| Checking | `verify_group_document`, `verify_group_leave` | the same; `tao_group_document_verify_json`, `tao_group_leave_verify_json` | `TaoGroups.verifyDocument`, `verifyLeave` |
| Rules 1–4 (§4.1) | `group_document_decision` | `group_document_decision`; `tao_group_document_decision_json` | `TaoGroups.decision` |
| Effective membership | `effective_membership` | `effective_group_membership`; `…_json` | `TaoGroups.effectiveMembership` |
| A copy's route | `chat_route` | `chat_route`; `tao_chat_route_json` | `TaoChatRoute.of` (`TaoWe.route` goes through it) |
| The author at the time of the copy | `member_at` | `group_member_at`; `…_json` | `TaoGroups.isMember` |
| Whom to seal to, addressing, the history package | `seals_for_bot`, `group_recipients`, `group_addressed_to`, `bot_history` | `group_seals_for_bot`, `group_recipients`, `group_addressed_to`, `group_bot_history`; `…_json` | `TaoGroups.sealsForBot`, `recipients`, `addressedTo`, `botHistory` |

The exact rules, as the vectors pin them:

- **The document.** The shape rules are exactly the broker's (`check_document_shape`), so that a
  client does not reject what the broker accepted. Ids are 1–200 base62 characters; people are
  sorted by bytes without repeats, and the bot is not among them. The title is 1–120 Unicode
  scalars once trimmed of white space (White_Space), with no control characters (Cc, line breaks
  included) anywhere. `previous` is 64 lowercase hex digits, empty for revision 1 only. The member
  list is empty only in an archived group. The admin's signing function trims the title and sorts
  the people itself. In JSON, `bot_account_id` and `previous` may come as `null` or empty: both mean
  "none". Python and Rust sign deterministically and give the vectors' bytes; CryptoKit signs with
  randomness, so Swift compares what was signed and the check, not the signature's bytes.
- **Key rotation** ([protocol.md, "Key rotation and device keys"](protocol.md#key-rotation)). A
  signer who changed keys is checked by its `key_chain`, as an envelope is
  (`verify_envelope_for_account`): the chain leads to the account and its current key. Without a
  chain the key must give the account id. Python takes `key_chain=`, Rust `key_chain_json` (in the
  C ABI `key_chain` / `admin_key_chain`), and Swift's `TaoGroups.verify*` and `decision` take the
  chain too.
- **Retired keys** ([protocol.md, "Retired keys"](protocol.md#retired-keys)). `issued_at` is a time
  the signer picks, so a retired key must not make the latest state. The latest revision (and a
  hand-over) is applied only under the signer's current key: otherwise the decision is `invalid`
  (`other_group_admin` for a hand-over), or `same` when that very revision is already applied. The
  earlier revisions of a chain are history: they hold by `previous` and by the keys of their time,
  the retired ones included when the document's `issued_at` is not later than the key's retirement.
  A leave statement the device has not applied yet is taken only under the leaver's current key
  (`verify_group_leave_current`). After its own keys change, and at start, the admin's client signs
  each of its groups and We again by itself: the next revision with the same content, with no
  question asked.
- **The decision on a document** is one of `apply`, `hand_over` (§9.2), `foreign_admin` (a new group
  that is not from the pinned server admin, rule 3), `same` (the same revision with the same canon:
  nothing to do), `invalid`, `other_group_admin`, `rollback`, `previous_mismatch`. Pinning the
  server admin at the first `apply` without a pin is up to the caller.
- **The route.** An empty marker equals a missing one; markers are compared byte by byte (`grp_` and
  22 base62 characters).
- **The author at the time of the copy.** The revision in force is the one with the highest number
  whose `after_sequence` < the copy's `server_sequence`; a leave statement against it holds for
  copies with `server_sequence` > the statement's `after_sequence`. A copy older than every known
  revision is judged by the oldest known one, unless that is revision 1 (there was no group before
  it: drop). The group's bot is a member until it leaves or is removed.
- **Whom to seal to.** The people of the effective membership (the own account among them) and the
  bot if `sealsForBot`. The bot does not seal to itself; a non-member seals to nobody.
- **`addressed_to`.** Those picked in `@`, plus the bot when the message replies in a thread whose
  root the bot wrote or that was addressed to the bot, or when it is a quoting reply to the bot's
  message (the client puts the bot among those picked in `@`). The sender is left out; the list is
  sorted by bytes.
- **The history package.** The timeline up to the current message, after the last message addressed
  to the bot **by anyone but the bot itself** (a deleted one is a boundary too), without deleted
  messages. The bot's answers are in it; the bot drops duplicates by `client_message_id`. The thread
  field is `thread_root_id`, as in a message's text.
- `Bot/tests/make_group_vectors.py` writes the vectors (the expectations are written by hand). It
  also updates the copy in `Client/tao-core/tests/vectors/` and the one built into
  `Client/TaoS/TaoS/TaoGroupVectors.swift`; the tests of all three check that the copies match.

**The revision in a copy's text.** Every text in a group and in We carries `chat_revision
{revision, hash}`: the revision the sender sealed under ([protocol.md, "The chat's revision in a
payload"](protocol.md#the-chats-revision-in-a-payload)). The receiver's verdict is one pure function:

| What | Python (`tao_bot/groups.py`) | Rust (`src/group.rs`; UniFFI / C ABI) | Swift (`TaoCore.swift`) |
|---|---|---|---|
| The field | `ChatRevision` (`of`, `from_payload`, `as_payload`) | `ChatRevision` | `TaoChatRevision` (`named(in:)`, `stamp(_:with:)`) |
| The verdict | `chat_revision_verdict` → `ChatRevisionVerdict` | `chat_revision_verdict`; `tao_chat_revision_verdict_json` | `TaoGroups.chatRevisionVerdict` → `TaoChatRevisionVerdict` |
| The date from which it is required | `CHAT_REVISION_REQUIRED_FROM_MS` | `CHAT_REVISION_REQUIRED_FROM_MS` | `TaoGroups.chatRevisionRequiredFrom` |

The rules, as the vectors pin them (section `chat_revision`; `a` is the highest revision held):

- no revisions held: `hold` if the field is there, otherwise `legacy`;
- no field: `legacy` if `sent_at` < the date (2026-12-28T00:00:00Z), otherwise `outdated`;
- `revision` < 1, or `hash` not 64 lowercase hex digits: `mismatch`;
- revision `r` is held: its hash is another one: `mismatch`; the author is not among the people and
  bot of `r`: `not_member`; the author left against `r` or is not in the effective membership of
  `a`: `removed`; otherwise `accept`;
- `r` is not held: `r` > `a`: `hold`; otherwise `accept` if the author is in the effective
  membership of `a`, and `removed` if not.

We has no leave statements: its verdict takes the signed lists and no leaves.

What the receiver does with the verdict:

| Verdict | Action |
|---|---|
| `accept` | Show the copy (if the old rule by `server_sequence` disagrees, read the groups again) |
| `legacy` | The old rule (`member_at`, `we_member_at`) |
| `hold` | Read the groups or We again, keep the copy (acknowledged, not shown) and judge it again at each of their changes; drop it after 7 days |
| `mismatch` | Drop silently (to the log), and read the groups or We again |
| `not_member` | Drop silently (to the log) |
| `removed`, `outdated` | Drop with a line in the chat |

The lines (`removed`, `outdated`, "waiting", "never arrived") are only for messages, one per copy,
in the copy's place. Held copies and lines are kept with the groups (on Apple
`TaoGroupsState.held_copies` / `chat_notices`, on Android the `shared_hold` table). A bot holds no
copies: on `hold` it reads the groups again and judges again; still `hold` means drop, with a log
entry.

### 6.2 Model (the same on every platform)

- **Where a group lives.** A chat with the id `grp_…` beside We: outside the roster and outside the
  contact snapshot (an optional key of its own in the snapshot on Apple, separate tables on Android
  and Windows). Kept: the last checked document, the leave statements, the known chain of revisions
  (for the system lines and for checking authors), the members' names and key pins (in the shared
  pin store, §4.2), and the mark "former member".
- **Sync.** `GET /v1/groups` at start, **before** history is hydrated (otherwise the history meets
  unknown `chat_id`s); then at every change of `groups_revision` in the inbox, at a `groups` frame on
  the live socket, on a copy from an unknown group, and when a send is answered with `rejected` or
  `missing_account_ids`. For a group whose revision the client sees for the first time on this
  device it also reads `GET …/revisions`. A transport error in the groups sync is treated as an
  error of `ensureServerReady`: history does not start.
- **Sending.** As in We: a payload with `chat`, `client_message_id` and `chat_revision`; copies to
  the people of the effective membership, to the own account and, by the rule of §7.1, to the bot;
  requests of ≤ 1000 copies; an attachment is a group file (§5.7), uploaded once before the copies; a
  retry sends the same copies. On `missing_account_ids` and `rejected`: read the group again, check
  the document, and seal the missing copies only to those the document lists, under the same
  `client_message_id`. For a member whose key is held aside (§4.2) the copy waits in the outbox. The
  message counts as sent when every person of the effective membership has a copy, except those
  whose key is held aside.
- **Receiving.** The signature check (§4.3), the route, then the author, judged by the revision the
  copy names (§6.1); the author is `sender_account_id`; the own copy is outgoing. A repeated
  `client_message_id` is acknowledged and skipped. The order is `server_sequence`.
- **System lines** do not come as messages. The client draws them itself from the revisions and
  leave statements (the admin and the leaver signed those), at the position `after_sequence`:
  changes of the members, the title, archiving, a hand-over. They do not count as unread and make no
  sound.
- **Leaving.** Sign the statement, `POST …/leave`, remove the chat from all of the account's own
  devices (its other devices see the leave in `GET /v1/groups` and remove the chat themselves), and
  give up whatever was not yet sent to this group.
- **Removed or archived.** The chat stays, read-only, with a note at the bottom (§6.5).
- **The admin's client**, at start and on sync: for each group that has leave statements against the
  current revision, or deleted accounts, it silently issues a revision without them. On a `409`
  conflict it reads again and retries.
- **Notifications.** A `chat_id` of `grp_…` opens the group; an open group clears its own banners;
  the iOS notification service extension treats `grp_…` as it treats `we` (it does not rewrite the
  title and builds no intent).

### 6.3 What a member sees

By the conventions of [client-ui.md](client-ui.md): system components, three ways to reach every
action, the same words and symbols on every platform.

- **Chat list.** An ordinary row: a round avatar in a palette colour picked by `group_id`, with the
  group glyph (`person.2.fill`; Android `Icons.Filled.Group`; Windows Segoe Fluent `People`), the
  title, the time, a preview "Anna: text" / "You: …", unread, pin. Menu and swipes: Pin Chat, Mark
  Unread/Read, Group Info, "Leave Group…" (not for the group's admin; no Talk, no Remove). Groups are neither in the People/Bots
  filters nor in the contacts directory; the forward picker and Share Contact… have a "Groups"
  section.
- **Chat header.** The avatar and the title, without a status line; a tap opens Group Info.
- **Timeline.** The author's name above the first bubble of each run of their messages (as in We);
  runs break where the author changes. The bot's messages have a Bot badge at the name. System lines
  are centred, in caption size.
- **Composer.** As in We: text, attachments, camera, voice; no walkie. `@` opens the member
  suggestions (the bot first, then people by name); a pick inserts `@Name` and addresses the message
  (§5.4). While the message is addressed to the bot, the line "{bot} will read this and the group's
  conversation" stands above the field; in the bot's thread it is there too. This makes the privacy
  visible: people see when the text and the history go to the bot.
- **Message menu.** Reaction, Reply in Thread, Copy, Forward…, Edit and Delete… (own messages); no
  Pin.
- **Group Info** (an inspector on Mac/iPad, a page on iPhone and Android, a dialog on Windows): the
  avatar, the title, "Group · N members"; the buttons Pin Chat and Mark Unread; the row "Managed by
  {admin}"; the section "Members" with avatar, name, short id, the Bot badge and the bot's caption. A
  tap on a row opens the **member card**: name, account id, safety code, "Mark as Verified", the
  banner of a changed key, "Message" if it is a contact. Then Media / Files / Voice (not on Windows) and "Leave
  Group…". The selected chat does not change while the card is open.
- **The admin does not leave its own group**: it has no "Leave Group…" and no "Remove from Group" for
  itself, on every platform. It can archive the group, or make one without itself (§6.4).
- **Banners.** A member's key changed: a banner over the timeline (not instead of the composer), and
  sending to that member is paused. Another admin manages the group (§4.1, rule 3): a banner instead
  of the composer, and sending to the group is paused until "Accept Admin".
- **Read-only.** "You are no longer in this group." / "This group is archived." instead of the
  composer.

### 6.4 The admin's screens

They are visible only when `GET /v1/groups` says `manager: true` and the broker has the capability
`groups`.

- **New Group.** The action row "New Group" (`person.2.badge.plus`) in the contacts directory (New
  Chat), after Add Contact / My Baukode; on Windows a button beside Add contact. A sheet in the
  chrome of Add Contact (Mac 440 × 560, iOS `NavigationStack` + `Form`, Android a full-screen dialog,
  Windows a `ContentDialog`): the field "Group Name"; the sections "People" (everyone on the server
  from `GET /v1/server-admin`, "You" first and checked), "Guests" (accounts of the `outer` circle,
  marked) and "Bot" (a toggle with the group bot, if the server names one); checkmarks; search; the
  footer "N selected". "Create" is enabled with a title and at least one person. Creating means:
  build revision 1, sign it, `PUT` it, and open the chat (if the admin is a member) or Group Info.
- **Group Info when managing.** The admin also gets: "Rename…" at the title (a sheet with a field),
  "Add Members…" in the "Members" section (the same picker, with the present members checked and
  disabled), "Remove from Group" in another member's row menu and swipe, "Archive Group…" / "Unarchive
  Group" at the bottom. Each action is a new revision; the confirmations are in §6.5.
- **Settings › Groups.** The list of all groups of the server (those the admin is not in and the
  archived ones included): title, member count, "archived". A tap opens Group Info for managing. An
  admin outside a group sees who is in it, but not its messages. On iOS and Android it is a row in
  Settings, on the Mac the Settings tab "Groups", on Windows a button in Settings.
- **Errors** are a toast at the place of the action (class A in §4.21 of client-ui.md); a `409` is a
  silent retry after reading again.

### 6.5 Interface strings (en / ru / uk)

Plural forms are variations of the Apple String Catalog and Android `plurals`; the Windows strings
are in `TaoText.cs`. People's names are inserted in the nominative case, so the Russian and
Ukrainian phrases are built without declining a name and without gender.

| Where | en | ru | uk |
|---|---|---|---|
| Preview in the list row | `{author}: {text}` | `{author}: {text}` | `{author}: {text}` |
| Group Info subtitle | `Group · {n} member(s)` (one / other) | `Группа · {n} участник / участника / участников` | `Група · {n} учасник / учасники / учасників` |
| Admin | `Managed by {name}` | `Управляет: {name}` | `Керує: {name}` |
| Section | `Members` | `Участники` | `Учасники` |
| The bot's caption | `Reads and answers only what is addressed to it: an @mention or a reply in its thread.` | `Читает и отвечает только на обращённое к нему: @упоминание или ответ в его треде.` | `Читає і відповідає лише на звернене до нього: @згадку або відповідь у його треді.` |
| Above the composer | `{bot} will read this and the group's conversation` | `{bot} прочитает это и переписку группы` | `{bot} прочитає це й листування групи` |
| Forward picker | `Groups` | `Группы` | `Групи` |
| Action | `Leave Group…` | `Выйти из группы…` | `Вийти з групи…` |
| Leave dialog: title | `Leave “{title}”?` | `Выйти из «{title}»?` | `Вийти з «{title}»?` |
| Leave dialog: text | `The chat is removed from all your devices and its messages stop coming. Only the admin can add you back.` | `Чат удалится со всех ваших устройств, и сообщения группы перестанут приходить. Вернуть вас может только администратор.` | `Чат зникне з усіх ваших пристроїв, і повідомлення групи перестануть надходити. Повернути вас може лише адміністратор.` |
| Button | `Leave` | `Выйти` | `Вийти` |
| Toast | `Left “{title}”.` | `Вы вышли из «{title}».` | `Ви вийшли з «{title}».` |
| Error toast | `Leaving failed: {error}` | `Не удалось выйти из группы: {error}` | `Не вдалося вийти з групи: {error}` |
| Read-only | `You are no longer in this group.` | `Вы больше не в этой группе.` | `Ви більше не в цій групі.` |
| Read-only | `This group is archived.` | `Группа в архиве.` | `Група в архіві.` |
| System line | `Group created` | `Группа создана` | `Групу створено` |
| System line | `Now in the group: {names}` | `В группе теперь: {names}` | `У групі тепер: {names}` |
| System line | `No longer in the group: {names}` | `Больше не в группе: {names}` | `Більше не в групі: {names}` |
| System line | `{name} left the group` | `{name} — выход из группы` | `{name} — вихід із групи` |
| System line | `Group renamed to “{title}”` | `Группа переименована: «{title}»` | `Групу перейменовано: «{title}»` |
| System line | `The group is archived` | `Группа отправлена в архив` | `Групу відправлено в архів` |
| System line | `The group is open again` | `Группа снова открыта` | `Група знову відкрита` |
| Deleting a message | `It will be deleted for everyone in “{title}”.` | `Сообщение удалится у всех в «{title}».` | `Повідомлення видалиться в усіх у «{title}».` |
| Deleting a thread | `This message and its {n} replies will be deleted for everyone in “{title}”.` | `Это сообщение и ответы на него ({n}) удалятся у всех в «{title}».` | `Це повідомлення і відповіді на нього ({n}) видаляться в усіх у «{title}».` |
| Key banner | `{name}: the security key has changed. Your messages are not sent to this member until you compare the safety code or accept the new key.` | `{name}: ключ безопасности изменился. Ваши сообщения этому участнику не отправляются, пока вы не сверите код безопасности или не примете новый ключ.` | `{name}: ключ безпеки змінився. Ваші повідомлення цьому учасникові не надсилаються, доки ви не звірите код безпеки або не приймете новий ключ.` |
| Admin banner | `Managed by a different admin: {name}. Your other groups are managed by {pinned}. Compare safety codes before you write here.` | `Группой управляет другой администратор: {name}. Ваши остальные группы ведёт {pinned}. Сверьте коды безопасности, прежде чем писать сюда.` | `Групою керує інший адміністратор: {name}. Ваші інші групи веде {pinned}. Звірте коди безпеки, перш ніж писати сюди.` |
| Banner buttons | `Compare Safety Code` · `Accept New Key` · `Accept Admin` | `Сверить код безопасности` · `Принять новый ключ` · `Принять администратора` | `Звірити код безпеки` · `Прийняти новий ключ` · `Прийняти адміністратора` |
| Notification | title `{title}`, subtitle `{author}`, body `New message` (when the device cannot show the text) | `{title}`, `{author}`, `Новое сообщение` | `{title}`, `{author}`, `Нове повідомлення` |
| Admin: action | `New Group` | `Новая группа` | `Нова група` |
| Admin: field | `Group Name` | `Название группы` | `Назва групи` |
| Admin: sections | `People` · `Guests` · `Bot` · `You` | `Люди` · `Гости` · `Бот` · `Вы` | `Люди` · `Гості` · `Бот` · `Ви` |
| Admin: footer | `{n} selected` | `Выбрано: {n}` | `Вибрано: {n}` |
| Admin: button | `Create` | `Создать` | `Створити` |
| Admin: actions | `Rename…` · `Add Members…` · `Remove from Group` · `Archive Group…` · `Unarchive Group` | `Переименовать…` · `Добавить участников…` · `Убрать из группы` · `Архивировать группу…` · `Вернуть из архива` | `Перейменувати…` · `Додати учасників…` · `Прибрати з групи` · `Архівувати групу…` · `Повернути з архіву` |
| Admin: sheet | `Rename Group` | `Переименовать группу` | `Перейменувати групу` |
| Admin: remove, title | `Remove {name} from “{title}”?` | `Убрать из «{title}»: {name}?` | `Прибрати з «{title}»: {name}?` |
| Admin: remove, text | `New messages stop going to them; what they already have stays on their devices.` | `Новые сообщения группы больше не будут приходить этому участнику; уже полученное останется на устройствах участника.` | `Нові повідомлення групи більше не надходитимуть цьому учасникові; вже отримане залишиться на пристроях учасника.` |
| Admin: button | `Remove` | `Убрать` | `Прибрати` |
| Admin: archive, title | `Archive “{title}”?` | `Архивировать «{title}»?` | `Архівувати «{title}»?` |
| Admin: archive, text | `Nobody can write to it until you unarchive it. Members keep its history.` | `Писать в группу будет нельзя, пока вы не вернёте её из архива. История останется у участников.` | `Писати в групу буде неможливо, доки ви не повернете її з архіву. Історія залишиться в учасників.` |
| Admin: button | `Archive` | `Архивировать` | `Архівувати` |
| Admin: settings | `Groups` · empty: `No groups yet` | `Группы` · `Групп пока нет` | `Групи` · `Груп поки немає` |
| Admin: toasts | `Couldn't create the group: {error}` · `Couldn't change the group: {error}` | `Не удалось создать группу: {error}` · `Не удалось изменить группу: {error}` | `Не вдалося створити групу: {error}` · `Не вдалося змінити групу: {error}` |

The strings of a hand-over and of the lines about a copy's revision are in [client.md](client.md).

### 6.6 By platform

The starting point on each is the code of We; groups generalize it rather than duplicate it.

| Platform | Where | What |
|---|---|---|
| Apple, shared | `Client/TaoS/TaoS/TaoCore.swift` | `TaoGroups` beside `TaoWe`: canon, checks, effective membership, `sealsForBot`; the route `TaoWe.route` generalized to `TaoChatRoute` (direct / we / group / drop); the types of the `GET /v1/groups` answers; the shared pin store (§4.2) |
| macOS | `TaoClientModel.swift`; UI: `TaoSidebar`, `TaoChatView`, `TaoTimeline`, `TaoBubble`, `TaoComposer` (the `@` suggestions), `TaoContactInfo` (Group Info, the member card), `TaoContactsDirectory` ("New Group"), `TaoSheets` (the picker and rename sheets), `TaoSettingsView` (the Groups tab) | The model and UI of §6.2–6.4; `Localizable.xcstrings` en/ru/uk |
| iOS | `TaoIOSModel.swift`, `TaoIOSState.swift`; the `TaoIOS…` counterparts of the same screens, `TaoIOSSettings`; `TaoSiOSNotificationService/NotificationService.swift` | The same; the notification service extension handles `grp_…` as `we` |
| Android | `TaoWe.kt`, `TaoGroups.kt`; `TaoServerClient.kt`, `TaoLocalStore.kt` (the groups' tables), `TaoRepository.kt`, `TaoChatEngine.kt`, `TaoKeyPinning.kt` (the shared store); UI `TaoGroupUi`, `TaoChatList`, `TaoChatScreen`, `TaoContactInfo`, `TaoContactsDirectory`, `TaoSettings`; `TaoPush.kt`/`TaoNotifications.kt` (`data.chat_id`) | The logic of §6.1 from tao-core through UniFFI; strings in `values`, `values-ru`, `values-uk` |
| Windows | `TaoWe.cs`, `TaoGroups.cs`, `MainPage.We.cs`, `MainPage.Groups.cs`; `TaoServerClient.cs`, `TaoLocalStore`, `TaoKeyPinning`; tray notifications | The logic from tao-core through the C ABI; strings in `TaoText.cs` |
| tao-core | `src/group.rs`, exported in `mobile.rs` (UniFFI) and `ffi.rs` (C ABI) | §6.1, the vectors |

### 6.7 Client tests (acceptance criteria)

On every platform (Apple: `TaoCoreTests`, `TaoClientModelTests`, the iOS self-test; Android: unit
tests of the model; Windows: the interop tests):

- the vectors `group_vectors.json` pass;
- a group copy from a member lands in the group; one from a non-member, with markers that do not
  match, or signed with the wrong key is acknowledged and dropped. A copy from someone who left is
  judged by the revision it names; one without `chat_revision`, by the old rule, is taken if its
  `server_sequence` ≤ the `after_sequence` of their leave statement, and dropped otherwise;
- a document from another admin, a rollback of the revision and a wrong `previous` are not applied;
- a send seals to the people of the document and to the own account, and to the bot only by
  `sealsForBot`; when `missing_account_ids` names an account outside the document, no copy goes to
  it;
- a member's changed key holds back only that member's copy; accepting the key sends it;
- leaving: the chat disappears on this device and on the account's other devices; after a member
  leaves, the admin issues a revision without them;
- the system lines made from revisions stand at `after_sequence` and do not count as unread;
- a snapshot or database without groups is read; one with a group survives a restart together with
  the chat's pin and draft;
- screenshots of the demo mode: the list with a group, the timeline with authors and the bot's line,
  Group Info, the "New Group" sheet, in light and dark themes, en/ru/uk.

### 6.8 As built: macOS and iOS

- **Shared by the two clients**: `TaoGroupChats.swift` (the broker's answers, `TaoGroupsState` and
  `TaoGroupRecord`, the shared pin store `TaoAccountPinStore`, the sync `TaoGroupSync`, the send plan
  `TaoGroupSend`, the system lines `TaoGroupEvents`, `@` mentions, the admin's revisions
  `TaoGroupAdmin`) and `TaoGroupUI.swift` (the avatar, a system line, the banners, the `@`
  suggestions and the bot's line, Group Info with the member card, the member picker, renaming,
  Settings › Groups, through the protocol `TaoGroupHost`, like `TaoSecurityHost`). The models
  (`TaoClientModel`, `TaoIOSModel`) generalize the code of We to a "shared chat" (We or a group):
  receiving, deletes, reactions, edits.
- **Pins.** The shared store is for accounts that are not contacts (members of groups and of We, the
  admin); a contact's pin stays in the contact, and the models ask the contact first. The keys in
  `members` of the `GET /v1/groups` answer are trusted on first use; another key is held aside, the
  copy to that member waits in `group_held_copies` and goes after "Accept New Key".
- **`addressed_to`** is set by the client from the `@Name` tokens in the text (the suggestions insert
  them) and from the bot's thread. It is fixed at the first send: an edit does not add an addressee.
- **System lines** are drawn by the timeline by `after_sequence`, before the first message with a
  greater `server_sequence`; they are not written to the snapshot and are not in the unread count.
- **Rule 3**: another admin's group is visible (in the list too), and sending to it is paused until
  "Accept Admin"; the server admin's pin does not change.
- **Tests**: `TaoGroupModelTests` (Mac, through a debug broker: receiving from a member and refusing
  the rest, another admin / rollback / wrong `previous`, sealing by the document and to the bot, a
  held key, leaving here and on another device, the admin's revision without the leaver, system
  lines, restart, and `aMemberCardHasTheSafetyCodesLinkAndGroupInfoTheChatsSharedItems`),
  `TaoDemoOptionsTests` (the route `newgroup`) and the iOS self-test `groups`.

### 6.9 As built: Android

- **Code.** `TaoGroups.kt` has the wire (`GET /v1/groups`, `…/revisions`, `PUT`, leaving, sending),
  what the device keeps (`TaoGroupRecord`: the last checked document, the leave statements against
  it, the checked chain with `after_sequence`, the names, the deleted and the frozen accounts,
  another admin, "left"), `TaoGroupBook` on the engine's thread with the pins of members who are not
  contacts, the check `taoCheckGroup` (rules 1–5), the system lines, `@` mentions and the admin's
  revisions. The logic of §6.1 comes from tao-core through UniFFI (`TaoGroupCore.Native`); the route
  of a copy in the engine is `TaoWe.route` in Kotlin, and a test compares its cases with the core's
  `chat_route`. The UI is `TaoGroupUi.kt` and parts of the chat, list, directory and settings
  screens.
- **The engine** holds a group as a pseudo-contact `grp_…` beside We. It takes another author's copy
  only when that author is let in by the revision the copy names (§6.1); edits and deletes only from
  the author; `addressed_to` is kept in the message. Store version 17 added the tables `groups`,
  `member_pins`, `group_meta` and the column `addressed_to_json`; all content is sealed with the
  store key.
- **A held copy** for a member with a changed key is an outbox entry `group-held` with a `contactId`
  of its own (`grp_…:account`), so that it does not hold up the group's other messages; after "Accept
  New Key" it is sealed to the accepted key and sent.
- **"Left" is kept** until a new revision names the account again.
- **We's members are in the shared pin store.** `GET /v1/we` puts the signed members and their admin
  into `member_pins` (a contact keeps its own pin). A We copy goes to the pinned key
  (`taoWeSealTargets`); a member whose key is held aside gets none until the key is accepted (as on
  Apple: We has no separate queue of held copies).
- **A second check after a fresh lookup.** A group document that does not verify under the key at
  hand (the broker's hint, or none) is checked once more after `GET /v1/accounts/{admin}`, which also
  brings the key chain: `taoCheckGroupsWithLookup`. The list of We is treated the same way. The own
  account, a rollback and another admin are not looked up.
- **The member card** shows the date of the "Verified" mark.
- **Tests.** `TaoGroupsCoreTest` (in `testDebugCoreUnitTest`, on a host build of tao-core through
  desktop JNA): all vectors of `group_vectors.json`, decisions on documents with real signatures
  (another admin, rollback, wrong `previous`, a wrong key), leaving, receiving from a member and
  refusing the rest, markers that do not match, a forged signature, an author after leaving, whom to
  seal to and `missing_account_ids` outside the document, a held key, We's pins, the second check
  after a lookup, leaving and archiving, system lines, the wire. `TaoGroupScreenTest` runs on the
  JVM. `TaoGroupScreensUiTest` on an emulator takes the screenshots of §6.7 (Android has no demo
  stages): the list with a group, the timeline with authors and the bot's line, Group Info and "New
  Group", en/ru/uk, light and dark.

### 6.10 As built: Windows

- **The shared code** is tao-core through the C ABI (`TaoGroups.cs`: `tao_group_*_json`,
  `tao_chat_route_json`, `tao_identity_sign_group_*_json`). The group id is checked in C# (the C ABI
  has no function for it). The C ABI cannot carry a title with a NUL, so `IsValidTitle` refuses it
  itself (it is a control character).
- **Storage** is the table `group_state` in the account's sealed database (like `we_state`): groups
  (`group:`), the authors of messages with their `addressed_to` (`author:`), deferred controls
  (`control:`), the queues of copies (`message:`, `outbox:`) and the copies waiting for a key to be
  accepted (`held:`); the server admin's pin and the counter are `s:`. **The shared pin store
  (§4.2)** is the one of We (`we_state` `pin:` by `account_id`; for a contact, the roster's pin): a
  key accepted in We is accepted in the group too.
- **The chain** is read for a group seen for the first time or changed. A leave statement that the
  chain did not bring (it could not be read) holds from the last copy already on the device, so that
  messages of the leaver taken earlier are not thrown away; the chain corrects it later.
- **A held key**: no copy is sealed to that member, the message counts as sent, and its plan of
  copies moves to `held:` and is sent with the same `client_message_id` when the key is accepted.
- **Own unsent messages** to a group the account is no longer in, or that is archived, are marked
  "not sent" (as for a block) and leave the queue.
- **UI**: Group Info is a dialog, and the member card opens inside it; "New Group" is a button
  beside "Add contact" for the admin; in the pickers of forwarding and Share Contact the groups come
  after the chats, captioned "Groups · …". The tray notification shows the title, the author and the
  text or `group_notification_body`; a click opens the group.
- **Tests**: `interop-smoke/TaoGroupTests.cs` covers the vectors through the C ABI, the model
  (decisions on documents, the author at the time of the copy, leaving and the own account's leaving,
  sealing with the history package to the bot only, a held key, system lines, the store with the
  chat's pin and draft, deleting and reporting in a group) and the group routes in `TaoServerClient`.
  `TaoGroupBrokerTests` runs against a real broker: the admin's group, a member's copies, the check
  of signature, route and author at another member, a group file, leaving, the refusal of a copy to
  the leaver, and the admin's clean-up revision. Windows has no demo mode, so there are no
  screenshots of §6.7.

### 6.11 As built: Group Info, the member card and the demo group

- **Media / Files / Voice** in Group Info on macOS, iOS and Android work as in the Contact Info of a
  direct chat: segments, the first six, See All. On Apple a segment's grid is drawn by one view
  (`TaoSharedItemsContent` on the Mac, `TaoIOSSharedItemsContent` on iOS); the shared
  `TaoGroupInfoView` takes it through `TaoGroupHost` (`groupSharedItems`, `groupSharedItemsPage`).
  On the Mac, Group Info in a sheet (from the list, from Settings) does not have the detail column's
  Quick Look, so the section brings its own; on iOS it brings its own viewer host. The section is
  there when the group has a chat on this device (an admin outside the group does not see it).
- **The member card** shows a Baukode of `taos://safety-code/{own}/{member}/{digits}` under the 60 digits and
  a caption on how to compare it (`memberSafetyCodeLink`; en/ru/uk).
- **On the Mac the pages of Group Info are drawn in place.** A `NavigationStack` inside the inspector
  (which is in the detail column of a `NavigationSplitView`) hands its pushes to the column on macOS
  26: a click on a member replaced the whole chat with the card. So on the Mac Group Info is a header
  with Back, the page's title and Close, with the page under it (the card, See All), without a nested
  stack and without `navigationTitle`: the window keeps the group's title. iOS uses a stack (its own
  on iPad and in a sheet, the chat's path on iPhone).
- **The order of members** in Group Info is the bot first, then people by name (as in the `@`
  suggestions and on Android).
- **The demo scenario with a group** (`TaoGroupDemo`): "Family" with Anna (the admin), Mom, Dad,
  Masha and the bot Assistant, then the guest Aunt Olga (not a contact; her keys are in the shared
  store); a photo, voice, a file, `@Assistant` and the bot's answer, the system lines "Group created"
  and "Now in the group: Aunt Olga". The route `newgroup` is the "New Group" sheet with the people of
  the cast, the stage `memberCard` the card of Aunt Olga with the Baukode, and `-TaoSDemoComposer typing`
  in the group a draft to the bot with the line "Assistant will read this…".
- **Screenshots of §6.7** come from the demo mode on the Mac and iPhone and from
  `TaoGroupScreensUiTest` on Android; Windows has no demo mode.

---

## 7. The bot library and assistant bots

### 7.1 What the bot receives

The bot of a group sees **the group's whole history, but gets it at the moment it is addressed**, not
in real time. Until somebody addresses it, nothing is sealed to it; a message addressed to it brings
at once everything it does not have yet. The rule `sealsForBot` (shared code, §6.1): the sender seals
a copy to the group's bot when

| What is sent | To the bot if |
|---|---|
| `tao-silence-message` | `bot ∈ addressed_to` (an @mention, a reply in its thread or a quoting reply to its message, §5.4); then its copy holds the message itself **plus the history package** `history` (below) |
| a reaction | its target is the bot's message or a message addressed to the bot |
| an edit | its target is addressed to the bot (so that the bot can answer again); edits of other messages reach it in the next package, already applied |
| a delete | always: it holds only ids, and what was deleted must go from the bot too |
| anything else | never |

**The history package.** The asking member's client finds in its timeline the previous message of the
group addressed to the bot (everyone has it: `addressed_to` is in every member's copy) and puts into
the bot's copy all messages after it and up to the current one, as they stand now (edits applied,
deleted ones left out), with the author, the time, the `client_message_id`, the threads and the
attachments' keys (the bot can read the group's files if asked to). The first message addressed to
the bot in a group brings all the history the asking member has. If the asking member lacks a part of
the history (it joined later, or the device is new), the package starts with what it has; the bot
takes the package as it is. The bot drops messages it already has (two members asked at almost the
same time) by `client_message_id`. The format of `history` is in §5.4 and in the shared vectors.

What follows from this:

- **Privacy.** Until the bot is addressed, its process gets nothing from the group, not even
  ciphertext. The broker does not read the package either: the group bot is an end-to-end encrypted
  bot with keys of its own, and a server-trusted bot is not let into a group (§5.1). The line above
  the composer (§6.3) shows everyone when the text and the history go to the bot.
- **There is context.** "Summarize the conversation above" works: when addressed, the bot gets
  everything since the last time, and it already has what came before.
- **No heuristics.** A copy with `own_account_id ∈ addressed_to` is addressed to the bot: that
  message is the one to answer, and the package is only context. A copy without it (another client's
  mistake) is acknowledged and passed over silently, and nothing is stored.
- An edit cannot add an addressee: addressing is fixed when the message is sent.

### 7.2 How the bot answers

- **Where.** An answer is an ordinary group send (`POST /v1/groups/{id}/messages`) with copies to all
  people of the effective membership of the checked document; the bot sends no copy to itself. Asked
  in a thread, it answers in that thread; asked in the main feed, in the main feed. A reply in the
  bot's thread is then addressed to the bot by itself (§5.4, rule 2), and so a conversation with it
  goes on in the group.
- **While it thinks.** Groups have no streaming (each delta would be N copies in everyone's history).
  A good pattern for an assistant bot: put the reaction 👀 on the question as soon as it is received
  (copies to everyone, `suppress`), send the answer as one message when it is ready, and take the
  reaction off. A bot sends no read receipt in a group (the clients would drop it).
- **Without** banners, buttons, Mini Apps, secret requests or file grants in a group. The
  bot can both read files (when the message with the file is addressed to it) and send them, as group
  files.

### 7.3 Memory and privacy in a group: advice to a bot's author

The library does not decide what a bot remembers. An assistant bot that also talks to people one to
one should keep the two apart:

- **A conversation of its own.** Give the group its own conversation key, for example
  `group:<group_id>`, shared by the whole group. It holds the group's messages as the history
  packages brought them, the messages addressed to the bot and the bot's answers. Do not mix it with
  private conversations in either direction: a turn in the group neither reads nor writes the private
  memory of the person who asked, and a private turn does not see the group.
- **A set of tools for groups.** Only what reveals nobody's private things: search, weather, common
  knowledge and the like. Mail, secrets, file storage, personal tasks, administration and any tool
  that acts for one particular person should not be available in a group. Answer such a request with
  one fixed line, and go on in the private chat, if the person who asked is a contact of the bot:
  en `I only do that in our private chat — write to me there.` /
  ru `Это я делаю только в личном чате — напишите мне туда.` /
  uk `Це я роблю лише в особистому чаті — напишіть мені туди.`
- **Who may ask.** Any member of the group: the admin let them in. In a group, membership replaces
  whatever checks the bot makes of strangers in direct chats. Tell the model who asked (the name from
  `chat.group`) and in which group.
- **What is kept.** Only the turns of the group's own conversation. A leave statement or a removal
  from the group does not erase past turns (people keep their history as well), nor does archiving.
  Take a message its author deleted (`tao-silence-delete`) out of the conversation's history.

### 7.4 As built in the library

The section "Groups" of
[python-bot-library.md](python-bot-library.md#groups) is the guide for a bot's author. The code is
`tao_bot/group_chats.py` (the store and the check of the chain) and the group branches of `TaoBotApp`
and `Chat`:

- **The state file**, key `groups`: the server admin's pin; for each group its admin, all revisions
  with `after_sequence`, the checked leave statements and the members' names; the groups of "another
  admin". Members' keys are in the common `pinned_keys` (trusted on first use from `members` of the
  `GET /v1/groups` answer when the account is first met, then the usual pin update).
- **Sync** at start, before the inbox (if the broker lists `groups`), by `groups_revision` in the
  inbox, by the `groups` frame of the live socket (`?groups=1`), on a copy from an unknown group or
  from an author who is not in the known revisions, and on `missing_account_ids` / `rejected` when
  sending. A group seen for the first time comes with its chain `…/revisions`; the signature of every
  revision and every leave statement is checked.
- **Rule 3 for a bot**: it has nobody to compare safety codes with, so a group from another admin is
  held aside (logged with both admins), and the bot does not answer in it until its operator calls
  `bot.accept_group_admin(group_id)`.
- **Receiving**: the copy's route, the author by the revision the copy names, and `addressed_to` are
  checked first. Only messages with the bot in `addressed_to` (the rest are acknowledged and passed
  over, nothing is stored), reactions, edits and deletes reach the bot; streams, read receipts,
  secrets and location updates are acknowledged and dropped. `chat.history` is the history package as
  `HistoryMessage`s with the authors' names from the document; the authors and times in the package
  are the asking member's word, and the bot does not check them. Reactions and edits do not reach
  `@bot.message` (as in a direct chat); the raw handler of `TaoBotApp` gets everything, with
  `chat_id`, `group`, `addressed_to`, `addressed_to_me` and `history`.
- **Answering**: copies to the people of the effective membership of the checked document, none to
  the bot itself; `missing_account_ids` and `rejected` are handled as a client does. The processing
  queue is per group, not per author. Files are uploaded once as group files, in parts when they are
  large (`blob.parts`, §5.7); inline attachments (voice, images from links) are uploaded as group
  files too. `StreamingReply` in a group collects the deltas and sends the result. `chat.banner`,
  buttons and secret requests in a group are an error with a plain message.
  `bot.send("grp_…", …)` and `TaoBotApp.delete_messages("grp_…", …)` work on a group.
- **Tests**: `tests/test_groups.py` (the vectors), `tests/test_group_bot.py` (on `tao_bot.testing`,
  which has `tester.group`, `person.say_in`, `group.update`, `person.leave`) and
  `tests/test_groups_e2e.py`: a whole `Bot` on a real broker, where the admin signs a group, a member
  addresses the bot with a history package, and the bot answers with copies and a group file.

The broker's operator names the group bot in `TAO_GROUP_BOT_ACCOUNT_ID`
([protocol.md, "The group bot"](protocol.md#the-group-bot)).

---

## 8. Not in v1

| What | Why |
|---|---|
| Message pins and banners in groups | The broker's tables are keyed by a pair of accounts |
| Thread summaries | The same; the protocol has since dropped them for direct chats too |
| Read receipts, streaming, "typing…", presence | N copies for every event; We does not have them either |
| Bot buttons, Mini Apps, secret requests in a group | The bot answers with text; secrets belong in the private chat |
| Calls in groups | Calls are one-to-one only |
| Deleting other people's messages (moderation by the admin) | A separate decision; the rule is "the author deletes", as in We |
| Roles, a second admin, invitation links, requests to join | By design only the server admin decides who is in a group |
| A bot in real time | By design the history goes to the bot only at the moment it is addressed (§7.1) |
| A separate notification of an @mention of a person | The group notifies everyone anyway |
| A preview of the text in the push | As in We, the push itself is neutral; the device writes the notification from the copy it decrypts |
| A group picture | A glyph and a colour by the id; a picture can come later, as a separate field of the revision |
| Rotation and rollback protection for fresh devices through self-sync | §4.1, a remaining risk |

---

## 9. Stages

Groups were built on top of the security work they depend on: envelope signatures that are checked
and dropped on failure (§4.3), and envelope v2 with the `chat-id` line in its canon (§4.4). Then came
the broker, the shared code and big files in parts; then the clients and the bot library; then We on
the same signed member list (§9.1, §9.2).

There is no separate roll-out switch. The capability `groups` comes with the broker, and groups appear
only when the admin makes one. A device with a build from before groups acknowledges and drops group
copies (§3.1), and nothing breaks.

### 9.1 We on the signed member list

The contract is [protocol.md, "We's signed member list"](protocol.md#wes-signed-member-list-schema-34),
the clients are in [client.md](client.md) ("We's signed member list"), and the product side is
[we-chat.md](we-chat.md#46-signed-members) §4.6.

- **The We document is a group document with the id `we`.** The same canon, signature, checks and
  decision (`group_document_decision`). The shape rule for `we`: the title is exactly `We`, never
  archived, no bot, and there may be no people. `is_well_formed_group_document` knows it in Python,
  Rust and Swift, and `group_vectors.json` has vectors of We (documents, decisions, effective
  memberships). Helpers: `next_we_document` (Python), `TaoGroups.nextWeDocument` (Swift),
  `taoWeSigningPlan` (Android), `TaoWe.Plan` (Windows).
- **The broker, schema 34.** `we_documents` (all revisions with `after_sequence`),
  `we_signed_members` (the people of the latest one) and the view `we_participants`, who is in We
  now: the Server Admin list **and** the latest signed one (before the first document, only the
  former). Delivery, `GET /v1/we`, We's files and deletes read it. `PUT /v1/we/document` checks the
  shape, the server admin, the signature under the admin's key, the chain of revisions and the people
  (as `we.add` does). `GET /v1/we` gives members and the admin `document`, `after_sequence` and
  `admin`, and the admin also `manager: true` and `list`. Every change of the Server Admin list takes
  the admin's `groups_revision` up; an accepted revision takes it up for everyone that it or the
  previous one names as well. The capability is `we-signed`. Server Admin marks a person who is on
  the list but not in the signed one: "waits for your signature in TaoS".
- **Why this and not an editor in the client.** Server administration is a Mini App, and the broker
  serves the Mini App's page. So a client must not silently sign on the page's word: the broker
  itself could add readers. That is why the admin's client signs removals (the safe direction) by
  itself, and additions only after a question that shows short ids.
- **The clients (all four).** The document is checked and kept with the state of We; copies go only
  to the people of the applied document; a device never goes back to the broker's word; a document
  that fails the checks, with none applied, stops sending. For the admin: removals at once, additions
  with a question (Sign / Not Now). The server admin's pin is shared with groups.
- **The bot library.** Bots are not in We, so a bot neither seals nor takes We copies; the shared
  code (`tao_bot/groups.py`) checks and signs a We document like a group's.
- **Tests**: the broker's `http_we_signed_tests.rs` (the rules of `PUT`, delivery by both lists,
  signals, files), Python `test_groups.py` (vectors and We's chain), Rust (vectors), Mac
  `TaoWeSignedTests`, the iOS self-test `we-signed`, Android `TaoGroupsCoreTest`, Windows
  interop-smoke `TaoWeTests`.

### 9.2 We's chain and authors, and handing over to a new admin

The contract is [protocol.md, "Handing over to a new admin"](protocol.md#handing-over-to-a-new-admin);
the rules are in §4.1, "Handing a group over". All four clients do this.

- **Shared code.** `we_member_at` (Python, Rust; Swift `TaoGroups.isWeMember`; in the C ABI
  `tao_we_member_at_json`): the author of a We copy is a member by the signed lists at the copy's
  `server_sequence`; before the first list the broker's word stands (We existed before the
  signature). It judges only copies without `chat_revision` (§6.1). The hand-over is
  `is_group_hand_over` / `verify_group_hand_over` / `next_group_hand_over` / `sign_group_hand_over`.
  Rust also has `TaoIdentity.sign_hand_over`, which signs a prepared hand-over from which the client
  itself has taken out those who are gone and a bot that left; in Swift it is
  `TaoAccount.signHandOver`. The decision is `hand_over` when the previous admin's key is given, and
  `other_group_admin` otherwise; a revision already applied is `same` before the signature is checked
  (a hand-over was not signed by the one it names). The vectors are `hand_overs`, `we_member_at` and
  the decisions with `previous_admin_signing_public_key`.
- **The broker.** `GET /v1/we/revisions` is the chain of We: for members, the admin and those the
  latest list names; for someone taken off, up to the revision that did it. `PUT /v1/groups/{id}` and
  `PUT /v1/we/document` take a hand-over from the one who signed the latest revision, when that
  account is no longer the server admin (`400 a hand-over changes only the admin and moves nobody in`
  for anything that is not only a hand-over). `hand_over` is in `GET /v1/groups` and `GET /v1/we`.
  At start, while anything waits, `groups_revision` goes up for the earlier admins and the new one.
  The Server Admin snapshot has `hand_over`, and its page a section "Waiting for hand-over"
  (en/ru/uk). Tests: `http_hand_over_tests.rs`.
- **The clients.** We's chain is read when the applied list is new to the device, and is kept with
  the state of We (Apple, Windows) or in the groups' metadata (Android). A We copy without
  `chat_revision` counts only if its author was in We by the lists at its `server_sequence`; a copy
  older than all lists held, when those do not reach back to the first, is not judged. We's timeline
  draws "Now in We: …", "No longer in We: …" and "{name} now manages We" (the first list draws no
  lines: it signed a We that already existed). Apple remembers the names of those who left
  (`knownNames`); Android looks the account up. A group's hand-over is applied by the decision or by
  the chain. A group or We without the present admin's signature shows at the end of its timeline
  and, for a group, in Group Info "Frozen: the server's admin is now {new}…", and Settings › Groups
  shows "Waiting for hand-over". The previous admin's client asks "Hand over to the new admin?" (Hand
  Over / Not Now) and signs a hand-over of each group and of We.
- **The bot library.** The groups sync takes a hand-over by the chain (`checked_chain` with
  hand-overs, `chain_holds`); the server admin's pin follows the hand-over, and the earlier admins
  are in `former_server_admin_account_ids` of the state file; `tao_bot.testing` has
  `TestGroup.hand_over`. A bot gets no We copies; `we_member_at` is there for tools.
- **Tests**: the broker's `http_hand_over_tests.rs`, Python `test_groups.py` and `test_group_bot.py`,
  Rust (vectors), Mac `TaoHandOverTests`, Android `TaoGroupsCoreTest`, Windows interop-smoke
  `TaoGroupTests` and `TaoWeTests`.

---

## 10. Tasks

The acceptance criteria are in §5.8 (the broker) and §6.7 (the clients), and what is left out is in
§8; this document keeps no task list of its own.
