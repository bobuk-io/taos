# We, the server's common chat

> **Status:** built on all four clients (macOS, iOS, Android and Windows). The server admin keeps
> the list of We's people in the Server Admin Mini App or through the API (schema 18,
> [protocol.md, "Server Admin"](protocol.md#server-admin)). The broker delivers We's messages (schema
> 21, [protocol.md, "We, the server's shared chat"](protocol.md#we)): `GET /v1/we`,
> `POST /v1/we/messages`, the marker `chat_id: "we"` on the copies, push. The clients have text,
> history, an offline queue, authors, unread counts and notifications, and also attachments, threads,
> reactions, edits and deletes of one's own messages, contact cards and forwarding into We. The
> behaviour is in [client.md](client.md) ("We"), the interface in [client-ui.md](client-ui.md)
> (§4.17.1). Windows keeps exact copies of the queue in SQLite and checks who owns an edited or
> deleted message; with the window closed, notifications come through the client running in the tray.
>
> **Signed members:** the server admin signs who is in We, with the same code as groups: the We
> document is a group document with the id `we` (schema 34, [protocol.md, "We's signed member
> list"](protocol.md#wes-signed-member-list-schema-34)). Clients seal We copies only to the people of
> the checked document, so the broker can no longer add a reader unnoticed. The details are in §4.6.
>
> **Scope:** one common chat for the people of one TaoS server whom the admin put in it. Other chats
> of several people are groups: [group-chats.md](group-chats.md).

## 1. Goal

TaoS has one place where the people of a server (friends, a family or a small community) talk
together. Nobody has to create a chat, look for members or accept an invitation: whoever the server
admin put in We finds We in their list, on every client of their account.

We should feel like an ordinary chat, not like a separate section, a channel or a bot. The interface
is minimal on purpose: the fixed name **We**, one common icon with the word `we`, the timeline and the
message field.

## 2. Product rules

1. A server has exactly one We chat.
2. A server has one admin, the account named in `TAO_ADMIN_ACCOUNT_ID`. We holds exactly the people
   the admin put on the list and signed (§4.6); nobody else is in it. A new account gets into We only
   when the admin adds it.
3. Bots are not in We: the server does not accept a bot on the list. Outside accounts (the `outer`
   circle, schema 25, [protocol.md, "Account circles"](protocol.md#account-circles)) are never in We:
   the server refuses them (`400` `"outer accounts cannot join We"`) in `we.add`, `we.set` and
   `PUT /v1/server-admin/we/members…`, and making a member of We `outer` takes them off the list in
   the same transaction. The circle is set by the invitation the account registered with, or by the
   admin (`circle.set`, `PUT /v1/server-admin/accounts/{id}/circle`); the `kind` an account declares
   about itself does not affect its circle.
4. A user has no "create a group", "invite", "add a member", "leave the group" or "delete the group"
   for We: only the server admin changes who is in it.
5. The name and the icon are common and fixed: `We` and a picture or glyph with the word `we`. Users
   do not edit them.
6. The timeline shows the author of a message. The user's own messages follow the usual rules of
   outgoing messages and of sync between their devices.
7. A new member starts to receive messages once in We. **Old messages are not given to them**: a copy
   is sealed only to those who are in We when it is sent.
8. Who is in We is not private from the server: it has to know which people's accounts are in We in
   order to deliver. The texts and attachments stay end-to-end encrypted.

## 3. Scope of the first version

### In scope

- We appears by itself in the chat list of a client that supports it.
- One look of the chat on iOS, Android, macOS and Windows.
- Sending text messages and delivering them to all members.
- The author's name and the right order of messages.
- An offline queue, history, deduplication and sync of one's own messages between devices.
- Notifications that open We.
- End-to-end encryption of the content: the server gets no plaintext.
- Reactions, replies, edits and media came after the basic delivery and the clients, each once it was
  checked to work with several recipients. They are built.

### Out of scope

- Several groups, and creating or renaming groups in We (groups are a feature of their own,
  [group-chats.md](group-chats.md)).
- Roles inside We, invitations, and leaving We at a member's wish. Only the server admin decides who
  is in it (§4.5).
- Bots in We.
- Channels, topics, public links and separate member pages.
- Calls, polls, events and lists.

## 4. Technical model

### 4.1 The chat's identity

We is a system chat with a constant identifier reserved by the protocol: `we`. It is neither an
account nor an ordinary user's key. Clients know the chat's fixed local metadata: the display name
`We` and the common icon.

The server keeps the admin's list as an explicit list in the table `we_members` (schema 18): only
accounts of the kind `person`, each with the time it was added. Only the server admin changes it
(§4.5); there is no user API for it. An account deleted from the server leaves the list together with
its row.

### 4.2 End-to-end delivery

A direct chat encrypts an envelope for one account and needs an accepted subscription between the two.
That limit does not apply to We: being in it automatically must not create subscriptions between
every pair or fill people's rosters.

The client makes one logical send but encrypts it separately for each recipient, with that
recipient's public key. The server takes the batch of copies through a route of We's own, checks the
sender's signatures, stores the copies and routes them to the current members. It does not decrypt
the content. The copy for the sender's own account is how the sender's other devices and history get
the message; it is never pushed.

Who is in We may change between fetching the keys and sending. The server does not silently accept
recipients outside the current members: it checks each copy against the members at that moment and
answers per copy (`accepted`, `rejected`), and it names members without a copy in
`missing_account_ids`. The client reads We again and seals the missing copies under the same
`client_message_id`, so nothing is lost and nothing is shown twice.

### 4.3 Scale and limits

A batch grows with the number of members. A request carries 1 to 1,000 copies; a bigger We takes
several requests for the same message. What to measure before a maximum audience is fixed:

- the size of a batch for text and for typical attachments;
- the time of the cryptographic work on a weak mobile device;
- the size and duration of a request within the lifetime of its signature;
- the load on SQLite, fanout, push and the offline delivery queue.

One large file is not sent N times in the body of the batch. Media use the store of encrypted files:
the file is uploaded once, as a We file, and each copy carries its encrypted descriptor. If the number
of members outgrows what batches can safely carry, the next step is a fanout queue on the server with
idempotency, without a change in how the chat behaves for clients.

### 4.4 Subscriptions, blocks and security

- Access to We is checked by membership in the system chat, not by an accepted subscription between
  each pair of members.
- Blocking or revoking a contact is not leaving We. The broker does not apply a block to We
  ([protocol.md, "Blocking"](protocol.md#blocking)); the blocker's client collapses the blocked
  member's messages in We, and a member can report another one.
- The signature of each copy is checked, and so is that the sender is the device that signed the
  request and that the recipient may be in We.
- The routing fields, We's identifier and the server's marker must not let a We copy be taken for an
  ordinary private message. A copy belongs to We only when both the envelope's signed `chat_id` and
  the decrypted `chat` say `we`; otherwise it is acknowledged and dropped.
- A push carries no text of a message: it is neutral, and the device writes the notification from the
  copy it decrypts ([protocol.md, "What a push carries"](protocol.md#what-a-push-carries)). A push's
  metadata is not end-to-end encrypted.
- End-to-end encryption does not protect against a recipient who saves or forwards a decrypted
  message.

### 4.5 The admin and the list

A server has one admin: `TAO_ADMIN_ACCOUNT_ID` names an existing person account; an unknown id or a
bot means there is no admin. The server itself publishes the **Server Admin** Mini App to that
account (without a bot: the app belongs to the admin). It appears pinned in the admin's list of Mini
Apps (Apps) on any client. In the app:

- the **We** tab has everyone on the server with an "in We" switch, a search and the filter "All / In
  We / Not in We". The switch is a command to the server (`we.add` / `we.remove`), which the server
  applies before it answers. Outside accounts (`circle: "outer"` in the snapshot) have no switch; the
  server would refuse anyway;
- the **Server** tab has the version, the capabilities, statistics, all environment settings (secrets
  only as "set") and the bots.

The same is available through the API `/v1/server-admin/we/members`, with a request signed by the
admin's device or with the operator's token `x-tao-admin-token`. The contract is
[protocol.md, "Server Admin"](protocol.md#server-admin).

Changing the admin means changing `TAO_ADMIN_ACCOUNT_ID` and restarting: the app moves to the new
admin, and We's list stays. The signed list then waits for a hand-over (§4.6).

### 4.6 Signed members

The list in Server Admin is the admin's intention. In We are those whom **both** lists name: the
Server Admin list and the latest signed document.

- **The We document** is a group document (`tao-silence:group:v1`) with `group-id:we`, the title `We`,
  never archived and without a bot, with the people of We sorted by bytes (there may be none). The
  server admin's account key signs it; revisions grow by 1, `previous` is the hash of the previous
  one; there are no leave statements. The shared code of groups (Python, Rust, Swift) checks it on the
  same vectors (`group_vectors.json`).
- **Who signs.** The admin's client: `GET /v1/we` tells it `manager: true` and gives `list`, the
  Server Admin list. When there are only removals (someone taken off in Server Admin, an account
  deleted or made `outer`), the client signs at once and silently. Additions are signed after the
  question "Sign who is in We?" with the names and short ids of those added (a name is the broker's
  word). "Not Now" puts the question off until the list changes again. The broker takes the admin's
  `groups_revision` up at every change of the list, and the client also reads We again after its own
  Server Admin command, so the question appears at once.
- **How members apply it.** The document is checked by rules 1–4 of groups
  ([group-chats.md](group-chats.md) §4.1: the admin's key, the server admin's pin, shared with groups,
  revisions that only grow, a `previous` that matches). Copies go only to those people of the applied
  document whom the broker names. An applied document is never rolled back: if the broker names no
  document or one that fails the checks, the applied one stays. With none applied, a document that
  fails the checks stops sending to We.
- **The broker** (`PUT /v1/we/document`) checks the same signature and shape. A person added in Server
  Admin is not in We until the admin's client signs the list (they get no copies and cannot write);
  one taken off is out at once. Server Admin marks those waiting: "waits for your signature in TaoS".
- **Before the first signed list** We is the admin's list alone. The admin's client signs revision 1
  from the current list, after the question. On a broker with the capability `we-signed`, a device
  that has applied no document seals nothing to We: its messages wait in the outbox until a signed
  list comes. Only on a broker without `we-signed` does it seal to the broker's list. A device that
  has seen a document never goes back to the broker's word.
- **The chain and the authors** ([group-chats.md](group-chats.md) §9.2). `GET /v1/we/revisions` is the
  chain of signed lists. We's timeline draws "Now in We: …", "No longer in We: …" and "… now manages
  We" where the broker accepted a list (the first list draws no lines). A We copy names the signed
  list it was sealed under (`chat_revision`, [protocol.md, "The chat's revision in a
  payload"](protocol.md#the-chats-revision-in-a-payload)), and its author is judged by that list. A
  copy that names none and was signed before 2026-12-28 counts only if its author was in We by the
  lists at its `server_sequence` (before the first list, by the broker's word).
- **A new admin.** After `TAO_ADMIN_ACCOUNT_ID` changes, who is in We is frozen (the line "Frozen: …"
  at the end of the timeline) until the previous admin's client, after the question "Hand over to the
  new admin?", signs a hand-over: the next revision, with the new admin and without new people
  ([protocol.md, "Handing over to a new admin"](protocol.md#handing-over-to-a-new-admin)).

## 5. Client UX

### Chat list

- A separate row **We** with the common icon `we`.
- The last message, the time and the unread mark work as in other chats.
- We is not shown as a person's contact or a bot, and is not in the People/Bots filters.
- If the client or the server does not support We, no fictitious ordinary chat is created and no
  messages are sent without explicit support of the protocol.

### Chat screen

- The header is the fixed icon and the name `We`: no member count, status, group management or
  members' avatars.
- Incoming messages show the author's name; the runs of bubbles break where the author changes.
- The user's own messages differ from incoming ones as in private chats.
- A tap on an author's name creates no contact and no subscription; it opens nothing.
- Drafts, scrolling, the unread position and local search are kept separately for We.
- A notification opens We and does not create a private chat.

### Message features

We has text, offline sending, history and notifications, and also attachments, reactions, thread
replies, edits and deletes of one's own messages, contact cards and forwarding. We has no read
receipts, streaming, live locations, buttons, secret requests or pins ([protocol.md, "Message features
in We"](protocol.md#message-features-in-we-schema-22)). Before a feature is added, it has to be
decided what the action means in a common chat and which encrypted copies it needs. Service updates
(reactions, edits, deletes) are not sent as visible pushes.

## 6. Server contract

The contract is [protocol.md, "We, the server's shared chat"](protocol.md#we). It covers:

1. **The state of We:** `GET /v1/we` gives the `chat_id`, the signed document with its revision, and
   the public keys of the current members. Only a member and the server admin see them.
2. **Sending a batch:** one signed request with an encrypted copy per recipient; the copies share the
   message's logical id inside the ciphertext. The answer has the accepted and the rejected recipients
   and the sequence number of each stored copy.
3. **Delivery and history:** every ordinary path of delivery (live, inbox, history) carries the
   marker `chat_id`, so that a client puts the envelope in We without guessing.
4. **Profile updates:** a change of a member's name or avatar changes how the author is shown, not the
   identity of the messages.
5. **Capabilities:** the server lists `we-chat` (and `we-signed`); clients hide We when it is not
   there.
6. **Protection against repeats:** copies are idempotent by transport id, and a device shows one
   `client_message_id` once, so a repeated request makes no second message.
7. **Deletion and retention:** the common policy of history and deletion applies, with nothing special
   for We.

## 7. What each stage delivered

- **Stage 0, decisions:** who is a member (the server admin's explicit list, people only), no history
  for new members, a neutral push.
- **Stage 1, protocol and server:** the chat id `we` and the capability `we-chat`; `we_members`, the
  Server Admin Mini App and `/v1/server-admin/we/members`; `GET /v1/we` for members only, without
  entries in personal rosters and without subscriptions between pairs; `POST /v1/we/messages` with up
  to 1000 copies per request, an answer per copy and `missing_account_ids`; `chat_id` in inbox, live,
  history and admin reads (schema 21); fanout and push with a limit per device and author, counted
  apart from private messages; migrations, SQL queries and API tests in the broker (`Server/src`).
- **Stage 2, shared cryptography and the clients' data model:** the protocol types and the route check
  of We in `TaoCore` and the Rust core; keys fetched and cached with a check that the members are
  fresh; building a batch of copies, checking the answer, retries, deduplication and changes of the
  members; We in the local chat model, the snapshot or database, history, inbox and self-sync.
- **Stage 3, client interfaces:** the We row, the chat screen, authors, unread, notifications and
  opening from a push, on macOS and iOS, Windows (WinUI) and Android (Compose), all behind the
  capability.
- **Stage 4, message features:** images, files and video through the encrypted file transport; replies
  with a preview of the original; reactions and edits with a check of the author; voice messages. Read
  receipts were left out.
- **Later:** the signed members, the chain of lists and the hand-over (§4.6).

To run We on a server: switch the list on first for a few real accounts and check every platform, then
add the rest. Watch for signature and limit errors, fanout delay, queue sizes, missed pushes and
duplicates, and check that a backup restores We's history and metadata.

## 8. Test matrix and acceptance criteria

- An account the admin added to the list and signed gets We; one not added does not; one taken off the
  list stops getting new We messages.
- A bot and its API are not members of We and cannot write there.
- People's accounts do not appear in each other's rosters only because of We.
- Every recipient decrypts the message, but the server cannot get the plaintext.
- A member's message is delivered to every active account; inactive devices get it after they sync,
  within the retention policy.
- Sending offline, a retry after a timeout and receiving by one account on several devices make no
  visible duplicates.
- A changed name of an author updates what is shown and does not change the authorship of old messages.
- A change of the members between fetching the keys and sending does not leak to a non-member and does
  not lose a message silently.
- The server test confirms delivery to current members only, the refusal of a forged recipient, no
  duplicates on a retry, and no plaintext on the server.
- A push opens We, and carries no text of the message.
- All supported platforms handle text, order, unread and repeated delivery the same way. Each starts
  with an old local state, does not show We among contacts, and keeps We's drafts and message order.
- Encryption for several recipients, a route marker that does not match and repeated delivery have
  tests.
- The upper bounds of the batch size, the signing time, the number of members and the server load are
  checked.

## 9. Open decisions

| Question | Where it stands |
|---|---|
| How many members to support? | To be decided by measurements (§4.3). The protocol sets no limit on members, only 1000 copies per request |

What is decided: new members do not see the history from before they joined; a member is a person the
server admin put on the list, and never a bot; nobody leaves We by themselves; someone taken off gets
no new copies and keeps their history read-only, with the note "You are not in We."; a block does not
change who is in We (§4.4); a push carries no text.

## 10. Related documents

- [protocol.md](protocol.md): the signed protocol, messages, inbox, live delivery, history and push.
- [client.md](client.md): how the native clients sync the roster, the history and the inbox.
- [group-chats.md](group-chats.md): groups the admin creates, on We's transport, with the member list
  the admin signs and a bot in the group.
