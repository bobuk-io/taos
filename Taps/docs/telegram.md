# The Telegram tap

The Telegram tap is signed into a Telegram account with [TDLib](https://core.telegram.org/tdlib) (the
`tdjson` package ships it). It finds the chat of every rule's sender, reads the chats the rules watch —
back to where each rule stopped, so what came while it was down is not lost — and hands on every new
incoming message a rule matches. It reacts to new messages at once and reads every watched chat through
again every ten minutes in case an update was missed.

- It stays offline and never opens a chat, so the phone keeps its notifications and unread marks.
- Outgoing messages are never forwarded; a photo's or a document's caption counts as its text.
- `state.json` keeps only the last message id each rule has seen and where each sender turned out to be.

## Setting it up

1. On the page (unlocked), give the `api_id` and `api_hash` of an application from <https://my.telegram.org>
   → API development tools.
2. **Sign in to Telegram**, then answer what Telegram asks: the phone number, the code it sends (the page
   says where it went, and can ask for it again), and the account's password if it has one. Each answer
   goes straight to TDLib; none is stored.
3. Make rules; **Chats** lists the account's chats with their ids, for a rule about a chat without a
   username (**use** puts one into the rule form).

The session TDLib keeps on disk is encrypted with a key made from the service's passphrase, so after every
start of the service Telegram waits until the passphrase is typed on the page. **Sign out of Telegram** ends
the session; **Remove** forgets the application and the session here.

## Troubleshooting

- **"The session was made with another passphrase"**: the service's passphrase changed since the session was
  made. Remove Telegram on the page and sign in again.
- **The code does not come.** Telegram sends it to the app where the account is signed in first; read
  where the page says it went, or ask for it again.
- **A rule's sender is "not found".** The @username does not exist or the account cannot see it; use the
  numeric chat id from **Chats** instead.
- **"…unlock to sign in again."** Telegram ended the session (from another device, say); unlocking asks
  for the phone number and the code again.
