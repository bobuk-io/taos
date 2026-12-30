# Tao Mini Apps

Mini Apps are implemented in the broker, the Python bot library and all native clients; a broker that has them lists `mini-apps`, `mini-apps-launchpad` and `mini-apps-icons` in `GET /v1/server-info`.

Mini Apps are small bot-owned HTML interfaces that open from an explicit action
in a bot message. They are not arbitrary links and do not get direct access to
the Tao account, private keys, or bot bearer token.

## Timestamp units

From broker schema 15, Mini App app/instance `created_at`, `pinned_at` and event
`created_at`/`acked_at` use **Unix milliseconds**, migrated from legacy seconds
by magnitude (below `100000000000` ×1000). Native readers tolerate both units.
Launch ticket `expires_at` remains Unix **seconds** (a security TTL, not a message
clock). See [protocol timestamp contract](protocol.md#timestamp-units-and-legacy-messages).

## Launchpad

The **Apps** button in the macOS sidebar toolbar, iOS Chats toolbar, Android
contact-list toolbar, and Windows profile/sidebar header opens a springboard:
**60-point rounded-square app icons**, two-line titles underneath, and generous
spacing. Pinned apps appear first; other available apps are in a second grid
section, preserving the broker's account-wide order. Columns adapt to available width. Missing
or unavailable icons get a stable colored tile with the title's first letter.
Open invokes the existing single-use ticket and sandboxed WebView flow, not an
arbitrary URL. Bot identity is available in tooltips/accessibility/context menus.

Tap a tile to open. Use its context menu (long press on Android/iOS, right-click
on desktop) for **Open** or **Pin/Unpin**. The open Mini App header and chat launch
button also show a small icon; header pin/unpin and chat pin context menus remain.
Pins are shared across the account's devices. Lists refresh when opened; Apple
clients also refresh on foreground activation, and Android refreshes during sync.
Unsubscribed bots' apps disappear, and deleted instances cannot be reopened.
The Apps entry and pin actions are hidden unless the server advertises
`mini-apps-launchpad`. Labels support English, Russian, and Ukrainian.

### Arrange and delete

On brokers advertising **`mini-apps-order`** (schema 14):

- **macOS:** drag an icon onto another icon in the same group. Context menu →
  **Edit Apps** shows removal badges; **Move earlier/later** also works without a
  pointer drag (and as accessibility actions). **Done** exits editing.
- **iOS:** long-press an icon → **Edit Apps**, or use the toolbar's Edit Apps.
  Icons jiggle (unless Reduce Motion is enabled); drag within a group to reorder,
  tap **−** to remove, and **Done** to leave editing.
- **Android / Windows:** **Edit Apps** reveals earlier/later arrow buttons within
  each group. Long-press/right-click an icon → **Delete Mini App** removes it.
- Deletion always asks confirmation naming the app and explaining that its data
  disappears for this account on **all devices**, irreversibly. Cancel changes
  nothing. **Unpin** only moves it out of the pinned group and retains its data.

Reorder persists with signed `PUT /v1/mini-apps/order`, body
`{"instance_ids":["id-in-first-position","id-in-second-position"]}`, returning the
updated `{ "instances": [...] }` list. Omitted own entries retain relative order;
unknown/foreign IDs are rejected atomically. New published/newly pinned apps go
last in the pinned group. Rank is synchronized through the broker, not just local
view state. `GET /v1/mini-apps` and pin/PATCH summaries include `position`.

Recipient deletion is signed `DELETE /v1/mini-apps/{instance_id}` →
`{"deleted_instance_id":"id"}`. State/events cascade and the app row is removed
when unused. Cleanup remains possible after unsubscribing. A bot's later state,
event/ack, PATCH and DELETE calls return **404**; bot integrations must interpret
that as **the person removed it**, forget the binding and avoid automatic
republishing. No new Bot SDK API is needed. Old clients/brokers continue to work;
reorder/delete UI is hidden without the new capability. The sandbox, tickets,
icon authorization and page bridge are unchanged.

Bots can publish with `pinned=true` and remove their own finished instances using
`DELETE /v1/bot-api/mini-apps/{instance_id}`. The signed list and pin endpoints,
responses, deletion semantics, and schema migrations are documented in
[`protocol.md`](protocol.md#launchpad-and-pins). Pinning does not open content and
is not exposed through the page bridge; the server-readable privacy boundary is
unchanged. Older brokers can still run existing Mini Apps without this launchpad.

## App icons

On brokers advertising `mini-apps-icons`, publish can include a square PNG, JPEG,
or WebP (recommended 256×256; at most 64 KiB and 1024×1024). The broker validates
magic, MIME, dimensions, and decoding; SVG and remote URLs are never accepted.
Schema 13 stores the icon on the app row. `PATCH /v1/bot-api/mini-apps/{instance_id}`
updates the title/icon without republishing; `icon:null` clears it. The same
endpoint accepts `html` to replace the page while keeping the instance ID,
posted button, pin, JSON state/version, and pending events unchanged.

Native clients fetch icons with signed `GET /v1/mini-apps/{instance_id}/icon` and
cache them in bounded account/server-scoped memory by `icon_sha256`; unchanged
hashes do not cause another fetch until cache eviction/restart. Without the
capability, no icon fetch is attempted. A failed/offline fetch keeps the generated
tile; the sandbox and page bridge are unchanged. See the
[wire contract](protocol.md#icons-and-editable-app-metadata) and
[Python SDK example](python-bot-library.md).

## Updating a published page

A bot can replace its own app's document without publishing another instance:

```http
PATCH /v1/bot-api/mini-apps/{instance_id}

{"html":"<!doctype html><html><body>Updated board</body></html>"}
```

Use the bot bearer token. Validation is shared with publish: at most 256 KiB of
UTF-8 HTML, containing the case-insensitive document marker `<html` or `<!doctype`.
Omit `html` to keep the page; explicit wire `null`, fragments, and oversized
content are rejected. The response is the unchanged instance summary. All fields
in a PATCH are atomic; title and icon may be updated alongside the page.

No client update is required: all four native clients get a fresh one-use launch
URL, and the broker serves HTML with `Cache-Control: no-store`. Mac/iOS also
use ephemeral WebViews and bypass the local cache; Android disables page caching;
Windows creates a fresh WebView2 for the fresh ticket URL. HTML is not retained
for reuse across launches. An already-open page keeps running until closed;
reopen the Mini App to see the replacement. The icon cache is unaffected.
Deploy this broker version before relying on HTML PATCH: old versions may ignore
the previously unknown field.

## The built-in Server Admin app

One app has no bot behind it: the broker publishes **Server Admin** itself to the
server's admin (`TAO_ADMIN_ACCOUNT_ID`). It belongs to the admin account, which
needs no subscription, so it opens like any other app on every client and appears
pinned. Its page is `Server/web/server-admin.html`; its state is the server as it
is now, computed on each `getState()`; its events are commands (`we.add`,
`we.remove`, `we.set`, `account.delete`, `device.remove`, `invite.create`,
`invite.revoke`, `invite.list`, `circle.set`) that the broker applies before
`sendEvent()` resolves.
`setState()` and deletion are refused: the app is part of the server, so the native
launchpads (macOS, iOS, Android) offer no Delete for an app the account owns itself
and name no bot for it. The contract is [`protocol.md`](protocol.md#server-admin)
"Server Admin".

## Goals

- Let a bot offer an interactive HTML interface in a conversation (first examples:
  a todo list and a live Pi job panel).
- Reopen the same app instance and see its latest state on every device.
- Let the bot and the app exchange narrowly scoped state updates and events.
- Keep the existing message envelope and human-to-human E2E protocol unchanged.

## Privacy boundary

For the first release, app HTML and app state are server-readable. This is an
explicit trade-off for cross-device state and bot interaction, similar to
server-trusted bot chats. Clients must label this boundary; do not present a
Mini App as an E2E-encrypted chat view. Future E2E app state would need a
separate protocol and is out of scope here.

## Objects

- **App**: a bot-owned published bundle (HTML entry point plus bounded static
  assets), immutable by version after publication.
- **Instance**: an app instance scoped to its bot and one Tao account, with an
  opaque instance id. A message button references this id.
- **State**: bounded JSON associated with an instance, versioned for concurrent
  device writes. The bot API may read/write it; the client bridge gets access
  only to the instance opened by the user.
- **Event**: a bounded JSON event from the app to its bot. Events use a
  dedicated pending queue with bot polling and acknowledgement; they are not
  automatically shown as chat messages. On brokers advertising
  `mini-apps-events`, a bot reads the events of all its instances in one
  long-poll (`GET /v1/bot-api/mini-apps/events`) instead of polling each one.

## Trust and isolation

1. Opening is always a user gesture. Receipt of a message must never auto-open
   app content.
2. A Mini App runs in a sandboxed web context, isolated from the Tao client UI
   origin and without ambient cookies, local account keys, bot credentials, or
   arbitrary native capabilities.
3. The bridge is a small allow-listed API (`getState`, version-checked
   `setState`, `sendEvent`, `close`). It is bound to the specific app instance
   opened by the user; page-provided account, bot, or instance ids are never
   authorization evidence.
4. App network access is denied by default. The bundle cannot navigate the
   containing app or open native schemes. External links require an explicit
   client confirmation.
5. HTML, state, and event payload sizes are bounded. Per-user event-rate and
   app-count quotas remain to be added. HTML is served with restrictive CSP.
6. Server APIs verify the bot token for publishing and bot-side state access.
   Signed client state access is scoped to the recipient account and active
   subscription; signing material remains in the native client.

## Current wire/API slice

The broker exposes bot-authenticated publish/read/write endpoints, signed
recipient read/write state endpoints, a signed launch-ticket endpoint, and a
one-use ticketed HTML route. The complete request/response contract is in
[`protocol.md`](protocol.md#mini-apps-initial-broker-api). App documents are
currently single-file HTML; versioned multi-asset bundles are not implemented.

A bot may add `mini_app_action: {type: "mini_app", title, instance_id}` to a
`tao-silence-message`. Clients validate that typed action and present an explicit
button—never an arbitrary URL—then open the ticketed HTML in an isolated
WebView. macOS and iOS use ephemeral WKWebViews; Android uses WebView with
network/resource blocking and a native bridge; Windows uses WebView2. Each
bridge exposes `getState` / versioned `setState` / `sendEvent` / `close`, without
exposing signing material. Once the page has loaded, macOS, Windows and Android give
the WebView keyboard focus, so a page's focused field takes typing without a click
first; iOS leaves the keyboard down until the person taps a field. The runnable server-trusted todo example is
`Bot/examples/mini_app_todo.py`.

## Deployment smoke checklist

Use this checklist to verify a client, bot or broker release:

1. Confirm `GET /v1/server-info` includes `"mini-apps"`, `"mini-apps-launchpad"`, and `"mini-apps-icons"`.
2. Ensure `TAO_BOT_MASTER_KEY` is configured and persistent; provision a separate server-trusted bot and have the test account subscribe to it.
3. Run `Bot/examples/mini_app_todo.py`, open its structured action in a client, edit a task, reopen it, and confirm state persistence plus bot event delivery.

Native clients check the advertised `mini-apps` capability before requesting a
launch ticket and show an explicit unsupported-server error rather than a raw
404. Clients additionally check `mini-apps-launchpad` for discovery/pins and `mini-apps-icons` before fetching
icons.
