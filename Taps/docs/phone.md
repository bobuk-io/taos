# The phone tap

The phone tap turns the home machine into a Bluetooth car kit for a phone that stays at home with its own
SIM — an old iPhone works well. The phone tells a car kit who is calling (the hands-free profile, through
[oFono](https://git.kernel.org/pub/scm/network/ofono/ofono.git)) and lets it read the messages it
receives (the message access profile, through BlueZ's `obexd`). Nothing has to be installed on the phone.

- An SMS (or an iMessage: the phone hands both over) is forwarded as soon as the phone says it came. The
  inbox is also read whenever the messages connect again and every five minutes, so one that came while
  the tap or the phone was away is sent when they are back. Only a message whose sender some rule wants is
  fetched whole; it is read and deleted at once.
- A call is forwarded as it rings, with the caller's number. One that rang while the tap or the phone
  was away is not.
- A caller or a sender in the phone's address book is named as it names them. The address book is read
  (the phonebook access profile, through `obexd`) when the phone connects and every six hours; `obexd`'s
  copy is deleted at once and the names are kept in memory only.
- It starts with the service and needs nothing typed in.
- The page shows how full the phone's battery is, 0 to 5, as the phone tells a car kit, while calls are connected.
- Every call and SMS also goes into the service's sealed log, whether a rule wants it or not.
- A call is made here only for someone a controller is calling in a room, once they answer there
  (`POST /api/phone/dial`); the ringing and the voice there are heard in the room.
- A call is answered here only to carry it into a room a webhook offered (docs/api.md, "Calls"). The
  machine takes the phone's audio link as soon as a call rings, so the ringing is not heard on the phone
  itself; to talk on the phone, answer there and pick the phone as the audio route. A call carried that
  way is recorded and kept, sealed, until someone decides about it (docs/api.md, "Recordings").
- `state.json` keeps, for recent messages, which rules have weighed them; never their text.

## Setting it up

What the machine needs (BlueZ, oFono, obexd, the car-kit class, oFono's permission) is in
[install.md](install.md); `scripts/install.sh` does it. Then, on the page:

1. **Pair a phone.** The machine shows itself for five minutes. On the phone: Settings → Bluetooth → pick
   the machine. The page shows the code to compare: if it is the phone's, confirm on the page and tap Pair
   on the phone.
2. On the phone, under ⓘ next to the machine, switch on **Show Notifications**: that is what lets the
   machine read the messages; and **Sync Contacts**, for callers and senders to be named. The page says
   when calls and SMS are connected.
3. Make rules for SMS and calls.

**Disconnect phone** unpairs it and forgets it here, so another phone can be paired in its place.

## Staying connected

When the link to the phone drops, the tap tries again at once, then after 2, 5 and 10 s, and every 30 s from
then on. A phone that walked out of reach or restarted comes back by itself. A link that held for less than a
minute does not count as back, so a flapping phone is called less and less often rather than at once each time.

A Bluetooth controller can also stop answering: it takes the order to call the phone and never says how that
ended, while Bluetooth LE keeps working on it. No try helps then, because the phone is never called;
`hcitool con` shows its link with `handle 65535 state 5` for good, where a phone out of reach ends one in about
5 s. A link stuck like that for a minute gets the adapter switched off and on (`switching ... off and on` in the
log) and the phone tried at once. If it sticks again, that is repeated after 15 min, 30 min, then hourly, until
the link holds for a minute. Anything else using the adapter loses it for a moment, and a scanner may take
longer to notice: Home Assistant's scanned again about 100 s later, by itself. The adapter is left alone while a
phone is being paired.

## What the phone does (iPhone)

Learnt the hard way; the tap is built around it.

- **Messages are refused** (`OBEX Connect failed with 0x43`) until **Show Notifications** is on for the
  machine.
- **One messages session at a time.** A second program asking for them gets "Unable to find service
  record". Stop the service before trying anything else on the phone's messages.
- **Opening sessions again and again makes the phone drop the whole link** for a few seconds. The tap
  keeps one session and opens a failed one again after a pause that grows from 30 s to 5 min — and at once
  when the phone comes back for calls.
- A message keeps its id across sessions; the phone ignores a listing's date filter and lists the newest
  messages first; a new-message notice carries nothing but the id, so the tap reads the sender from the
  listing or the message itself.
- **A call is answered only once its audio link is up.** Asked to answer while the audio link is still
  being offered, the phone does nothing; so the tap accepts the link as soon as a call rings (holding it
  with silence) and answers afterwards.
- **Contacts are refused** until **Sync Contacts** is on for the machine.

## Troubleshooting

- The page shows which half is connected, and so does `journalctl --user -u taps` (`calls connected`,
  `messages connected`).
- **oFono has no hands-free modem for the phone**: oFono was installed after pairing — restart it
  (`sudo systemctl restart ofono`).
- **"not set up as a car kit"** while pairing: run `scripts/install.sh` again and let it make the
  machine's Bluetooth a car kit.
- **Calls connect, messages never do**: check the Show Notifications switch on the phone.
- **It has hung** — calls or messages stopped although the phone is fine, or the phone refuses its messages
  (`0x43`) and contacts (`0x41`) though Show Notifications and Sync Contacts are on: **Reconnect** on the page
  (`POST /api/phone/reconnect`). A link that is up is dropped and tried again at once; with none up, or one that
  will not drop, the adapter is switched off and on, as for a stuck link above. It is refused during a call or
  pairing. If messages stay refused, look at the phone: after a restart it may be waiting to be unlocked.
- The machine's Bluetooth adapter may be shared with other programs (Home Assistant scans with it, for
  example); that works, but a flaky adapter shows up as `Connection Timeout` in `btmon`, as `Unexpected start
  frame` in the kernel's log, or as the stuck link above — a cheap USB adapter of its own fixes it.
