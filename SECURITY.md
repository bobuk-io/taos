# Security

## Reporting a problem

Please do not open a public issue. Use **Security › Report a vulnerability** on this repository's GitHub
page; only the maintainers see it. Say what an attacker can do and how to reproduce it. We aim to answer
within a week and will tell you when a fix is out.

Only the latest version on `main` gets fixes.

## What TaoS protects, and what it does not

- The server, and anybody who copies its disk, cannot read messages, files or calls between people. It
  does see who talks to whom, when, how much, and public names and avatars.
- A server could try to give a client a wrong key for a contact. Clients check key chains and signed
  member lists; people can compare key fingerprints.
- **There is no forward secrecy.** Whoever gets an account's keys and a copy of the encrypted history can
  read that history. This is a decision, explained in
  [docs/protocol.md](docs/protocol.md#key-rotation-and-device-keys-schema-32).
- Chats with token bots (`/v1/bot-api`) are readable by the server. So are texts sent to the AI gateway.
- Taps holds a Telegram session and one-time codes; what it keeps and sends is in [Taps/SECURITY.md](Taps/SECURITY.md).
- TaoS has not had an outside audit.
