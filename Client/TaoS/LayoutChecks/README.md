# Native layout regression checks

These tools link the **real Debug TaoS module** (including `ContentView`, list, timeline, thread and composer), not mocked/reimplemented views. They never launch, quit, or connect the user's TaoS. `TAOS_HERMETIC=1` keeps model data in memory, avoids Keychain/persistence and blocks networking. Windows belong only to the short-lived helper process; screenshot windows are offscreen and captured by their own window ID.

Build without launching:

```sh
./run_macos.sh --build-only
bash Client/TaoS/LayoutChecks/run.sh
bash Client/TaoS/LayoutChecks/test.sh
```

Requires macOS 26.1+, Xcode, and Screen Recording permission for the screenshot command. The test runner needs no screen capture permission or XCTest application host. The renderer does not need Accessibility permission. Output defaults to `/private/tmp/taos-layout`; override `OUTPUT` and/or `PRODUCTS` (the Debug products directory) as needed.

`run.sh` captures a scrollable 22-chat sidebar, a pinned date passing over a bot keyboard, and an 18-reply thread with long markdown, both author directions and a jump button:

- 1490×720 dark and light, plus an unscrolled chat view with all keyboard buttons visible;
- 900×720 and 1800×720 dark;
- 900×720 with a sidebar drag to 380 pt;
- an actual resize from 1800 to 900 with the wide sidebar and thread open.

Every after capture asserts the exact viewport size, horizontal containment of scroll views and text editors, and the list ending above the profile footer. Changing root-width policy also has a parameterized test in `TaoUIHelpersTests`.

For a before/after comparison, build the baseline commit in a **separate** source/DerivedData directory, then pass `PRODUCTS=<baseline Debug products> PREFIX=before ASSERT_LAYOUT=0` to `run.sh`. This uses the identical fixture against the old app without changing the working tree. `test.sh` compiles the existing `TaoSTests` Swift Testing suites into a standalone hermetic runner; it includes the hosted reading-position tests, but does not run XCUITest or open the main application.

## Saved Messages, file cache and local search

```sh
bash Client/TaoS/LayoutChecks/run-saved.sh
uv run --project Bot python Client/TaoS/LayoutChecks/saved_transport_smoke.py
```

`run-saved.sh` captures real Saved/chat, message-search and cache-settings views under `/private/tmp/taos-saved-ui`. It uses a separate helper window, a temporary home/TMPDIR, in-memory fake messages and no network or user identity.

`saved_transport_smoke.py` is a **different**, network-enabled integration fixture: it builds the broker (`Server`, `cargo build`) and starts its own on a dynamically assigned loopback port, with a fresh temporary database and ordinary-history limit of one. It uses the real Swift `TaoServerClient` and generated disposable keys, never the application model or Keychain. It checks registration, two-device Saved delivery/history/ack, Saved surviving ordinary pruning, explicit encrypted file download, empty files and airplane pinning beyond a one-byte automatic budget. It also decrypts native CryptoKit output with the Python SDK, stops the broker and confirms the native pinned file still opens offline. For transfer speed (docs/client.md "File transfer") it sends a 24 MiB file as a raw upload, requires the chunked download to beat 8 MiB/s on loopback (the old byte-at-a-time loop on the main actor managed about 0.1 MB/s), and downloads it once more through a loopback proxy that cuts the first response after 1 MiB, so the client must resume it with `Range`. Set `PRODUCTS` to the Debug products of the macOS build you want to test; the script passes the app's generated Swift-package module maps and its `Frameworks` folder to `swiftc`.

`group_transport_smoke.py` (run with `python3`, `PRODUCTS` defaulting to `build/macos/DerivedData`) is the same kind of fixture for groups (docs/group-chats.md §6): it makes a disposable server admin key, starts the broker with `TAO_ADMIN_ACCOUNT_ID` set to it, and drives the shared group code of `TaoGroupChats.swift` through `TaoServerClient` — the admin signs revision 1, a member reads `GET /v1/groups` and checks every document (`TaoGroupSync`), seals copies by the checked document and sends them with a group file uploaded once through the raw route, the other member receives a copy that routes to the group, checks and opens, and reads the file, then leaves; the leave is seen and checked, and the admin's clean-up revision without the leaver is accepted and applied with its system lines.

`accounts_smoke.py` (run with `python3`) is the fixture for several accounts (docs/client.md "Several accounts"): two brokers with a disposable admin each, and the app's own `TaoAccountsHost`, models and sessions with folders under a temporary home, a settings suite of its own and keys in memory. Two accounts join by invitation, receive and answer; a real sign-out of an ordinary device, of an only device (`409 last_device` first) and of the last account; after each the other account goes on and nothing of the one that left is here. It asks this Mac for no notification permission and no owner check, and the part of an erase that is the whole installed app's (`TaoAccountPlaces.isSystem`) does not run.

`video_call_smoke.py` needs `livekit-server` too: two call engines with drawn cameras through a disposable broker and media server.

`SERVER=<Server folder>` with a `CARGO_TARGET_DIR` runs either fixture against another worktree's broker.

Transport output defaults to `/private/tmp/taos-saved-live`; logs/DBs/cache homes are disposable fixtures. Temporary exported signing keys are private and removed on exit. The script verifies an isolated home before deleting any test cache, and always stops its own child broker. It needs `uv`, cached project dependencies, Rust, Xcode and macOS `lsof`, but no app UI/screenshot permission or production credentials.
