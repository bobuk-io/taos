# TaoS for iPhone, iPad and Mac

Two SwiftUI apps in one Xcode project, `TaoS.xcodeproj`: the scheme **TaoS** is the Mac app, **TaoSiOS** the
iPhone and iPad app with its notification and Share extensions. Most of the code is shared, in `TaoS/`.
[docs/client.md](../../docs/client.md) says how the apps behave,
[docs/client-ui.md](../../docs/client-ui.md) how they look, and
[docs/client-ui-implementation.md](../../docs/client-ui-implementation.md) where things are in the code.

## Building

You need Xcode 26. The iPhone app runs on iOS 18 and later, the Mac app on macOS 26. Without an Apple account:

```bash
xcodebuild -project Client/TaoS/TaoS.xcodeproj -scheme TaoSiOS \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
xcodebuild -project Client/TaoS/TaoS.xcodeproj -scheme TaoS \
  -destination platform=macOS CODE_SIGNING_ALLOWED=NO -only-testing:TaoSTests test
```

An unsigned app is good for tests and for the demo mode (`-TaoSDemoMode YES`). A real account needs a signed
one: its keys are in the Keychain, which an unsigned app cannot use.

## Your own build

Copy these lines into `Config/Local.xcconfig`, a file Git ignores, with your own values:

```
TAO_BUNDLE_ID = com.example.TaoS
TAO_TEAM_ID = ABCDE12345
```

Every other identifier follows from the first: `com.example.TaoS` is the Mac app, `com.example.TaoS.iOS` the
iPhone app, and `.NotificationService`, `.Share`, the App Group and the Keychain group are named after that.
`Config/TaoS.xcconfig` lists them all.

- **On an iPhone** the first build from Xcode, with automatic signing, registers the ids and the App Group
  `group.com.example.TaoS.iOS` under your team. The apps use push notifications and an App Group; a free
  personal team does not have the first.
- **Your build is another app.** It does not see the account of the published TaoS on the same device. Move the
  account with Settings › Account › Transfer to Another Device, or make a new one.
- **Push** needs your own key on your own server: [docs/push.md](../../docs/push.md).
- **Updates of the Mac app** come through Sparkle, and are off until a build has a feed (`TAO_UPDATE_FEED_URL`),
  the token that reads it (`TAO_UPDATE_TOKEN`) and your public key (`TAO_SPARKLE_PUBLIC_KEY`).

## Tests

The Mac's unit tests are `TaoSTests`, as above. The iPhone app has a self-test instead, which runs in a
simulator and prints `SELFTEST PASS`:

```bash
xcrun simctl launch --console-pty booted org.example.TaoS.iOS -TaoSSelfTest YES
```

`scripts/apple-strings-check.py` fails when a text on the screen has no Russian or Ukrainian
([docs/client.md](../../docs/client.md) "Validation Commands").

`Vendor/textual` is a changed copy of Textual under its own licence (MIT); its `README-TaoS.md` lists the changes.
