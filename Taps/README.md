# Taps

A small service for a home machine that watches where a household's important messages arrive — a Telegram
account, an old phone with its own SIM — and posts what your rules ask for to webhooks. It keeps a sealed
log of the phone's calls and SMS, and is set up entirely on its own page (or through the same API).

It is a program of its own beside TaoS: it needs no TaoS server, and a TaoS server does not need it. To get the messages
and the calls in TaoS, and to set Taps up from there, run the bot in [docs/taos.md](docs/taos.md).

The typical use is a bank that sends one-time codes and card notifications to a Telegram bot or by SMS,
while the people who need them are elsewhere: "if the bank's bot sends something with card 1234, post it
there", "every SMS from ACMEBANK with OTP goes to that webhook", "tell me when someone calls the old phone".

**Before you use it:** recording calls and passing on other people's messages is subject to the law where you live, and
may need everybody's consent; the Telegram application (`api_id`) you register is subject to
[Telegram's terms](https://core.telegram.org/api/terms).

| Tap | Watches | Through |
|---|---|---|
| Telegram | an account | [TDLib](https://core.telegram.org/tdlib), signed in as the account on the page |
| Phone | a phone's SMS and incoming calls | Bluetooth: the machine is the phone's car kit (oFono for calls, BlueZ's obexd for messages); paired on the page |

## How it works

`taps serve` runs the page, its API, both taps and, if you have one, the link to a [controller](#a-controller) in one
process.

- **One passphrase.** Chosen on the page the first time, typed there after every start. It opens the
  Telegram session (encrypted on disk under it) and the log; it is kept nowhere. Until it is typed the
  service is *locked*: Telegram waits, and the log can be written but not read. The phone works either way.
- **Rules.** A rule names where something arrives (Telegram, SMS, calls), its sender, optionally words the
  text must all contain (case-insensitive) and a regular expression it must match as well (Python
  `re.search`, case-insensitive, `.` matches line breaks), and a webhook: a URL, a JSON payload template
  (`{{text}}`, `{{sender}}`, `{{source}}`, …) and an optional bearer token. **Matching happens on the home
  machine**: what no rule wants never leaves it. A rule applies from the moment it is made; what arrived
  while the service was down is posted when it is back, at most three days late; what a webhook cannot take
  at the moment is offered again, in order, until it can, and never twice.
- **The log.** Every call (with its number) and every SMS (with its sender and text) the phone gets, and
  which rules posted it. Each entry is sealed to the service's key: unreadable on disk without the
  passphrase. Kept for 90 days.
- **Calls out.** A controller can have the phone call a number for someone it is calling in a room
  (docs/api.md, "Calls"): the phone dials once that person answers there, and the call is carried the same way.
- **Recordings.** A call the service carries into a room (docs/api.md, "Calls") is recorded — the phone's side
  and the room's, each on a track of their own — and sealed the same way. A recording waits for someone
  to keep it or delete it; nobody deciding within a day deletes it.
- **Names.** With the phone's contacts shared, a caller or a sender the phone knows is named as its address
  book names them — in the log and in what the rules post. The address book is kept in memory only.
- **The link.** Give the page a controller's link address and token, and the service keeps a WebSocket open
  to it, over which the controller uses the whole API: a server out on the internet manages a machine
  behind NAT.
- **Backups.** The config and the state, without the Telegram session and the recordings, as one tar.gz: a
  controller fetches it through the API, `taps backup` writes it on the machine, and `taps restore` puts it
  back while the service is stopped ([docs/install.md](docs/install.md#backing-up)).

The API is in [docs/api.md](docs/api.md); what is sealed, stored and sent is in [SECURITY.md](SECURITY.md).

## Install

What has to be on the machine first, and what the script does: [docs/install.md](docs/install.md). In short:

```sh
git clone https://github.com/bobuk-io/taos.git ~/taos
~/taos/Taps/scripts/install.sh
```

It installs the program, writes `~/.config/taps/config.toml` (only the page's address and a token), sets up
what the phone needs, starts the service with the machine, publishes the page on your Tailscale network if
you have one, and prints the page's address and token. Then, on the page: choose the passphrase, set up
[Telegram](docs/telegram.md) and pair [the phone](docs/phone.md), add rules.

## A controller

You do not need one: the page sets everything up and runs it. Only calls out, and keeping or erasing a call's recording,
are left to the API, which any script can use as well. A controller is a server of your own that manages this
service from elsewhere through that API, for example to show the rules of several homes in one place. There is none in this repository;
[docs/api.md](docs/api.md#the-link-to-a-controller) says what one has to speak. You give the page its address and a
token, and the service opens a connection to it, so nothing has to reach the home machine from outside. It can do all
that the page can, so link only one you trust ([SECURITY.md](SECURITY.md)).

## Development

In `Taps/`:

```sh
uv sync --all-extras
uv run pytest
uv run mypy
```

The bot in `examples/taos` has tests of its own; how to run them is at the top of `test_taps_bot.py`.

The tests run the service against a fake TDLib, a fake phone, fake webhooks and a fake controller; TDLib and
the D-Bus services are only touched on a real machine. The page is plain HTML, CSS and JavaScript in
`src/taps/static`, with no build step. Code comments say why rather than what; keep them so.

## License

[MIT](../LICENSE), as all of TaoS.
