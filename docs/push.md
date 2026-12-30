# Push notifications on your own server

## The short answer

A push reaches an app only when it is sent with the keys of **whoever published that app**. Apple and
Google bind them together; no setting on the server gets around it. So with the TaoS apps published by
the project, a server of your own **cannot send pushes**. There are two ways to have them: publish your
own builds of the apps with your own keys (below), or a [relay](#a-relay), which does not exist yet.
With the published apps, the table below is what your people will have.

Everything else works without push: messages wait on the server and arrive when the app is opened.

| App | On a server without push |
| --- | --- |
| iPhone, iPad | Live while the app is open. Closed or in the background: no notifications, and calls do not ring. |
| Android | Live while the app is open. Otherwise it checks about every 15 minutes, when the system lets it, and notifies then. Calls do not ring. |
| Mac | Live while TaoS runs, also behind other windows. |
| Windows | Live while TaoS runs. It never uses push. |

Tell people this before they rely on the server.

## What a push contains

Never the text of a message. It wakes the app, which gets the encrypted message from your server and
writes the notification itself. Apple or Google see that a certain device got something at a certain
time, and the sender's account id. See
[protocol.md](protocol.md#what-a-push-carries).

## With your own builds: Apple

You need a paid Apple Developer account.

1. Under *Certificates, Identifiers & Profiles › Identifiers*, register your own bundle ids for the
   apps, with the **Push Notifications** capability, and build the apps with them: two lines in a
   settings file ([Client/TaoS/README.md](../Client/TaoS/README.md#your-own-build)).
2. Under *Keys*, make a key with **Apple Push Notifications service (APNs)**, for both the sandbox and
   production. Download the `.p8` file; Apple gives it only once. Note the Key ID, and your Team ID
   from *Membership*.
3. Put the file where the broker can read it. `docker-compose.yaml` mounts `./secrets` as `/secrets`,
   and the broker runs as user 1000:

   ```bash
   mkdir -p secrets
   cp ~/Downloads/AuthKey_ABCDE12345.p8 secrets/apns.p8
   sudo chown -R 1000:1000 secrets && sudo chmod 500 secrets && sudo chmod 400 secrets/apns.p8
   ```

4. In `.env`:

   ```bash
   APNS_KEY_ID=ABCDE12345
   APNS_TEAM_ID=FGHIJ67890
   APNS_PRIVATE_KEY_PATH=/secrets/apns.p8
   ```

5. Restart. `APNs disabled: ...` in the log means one of the three is missing or the key cannot be
   read; no such line means the key was loaded.

Leave `APNS_TOPIC` unset. Each device registers with its app's bundle id, and the broker uses that. The
variable replaces it for every device, which breaks one of the two when the Mac and the iPhone apps have
different ids. Calls always use the device's own id with `.voip` added.

A build run from Xcode gets a **sandbox** token, a TestFlight or App Store build a **production** one.
The app tells the broker which, and the broker sends each to the right place.

## With your own builds: Android

1. Create a project in the [Firebase console](https://console.firebase.google.com) and add an Android
   app with the application id `team.oranges.tao`, or with your own if you change `applicationId` in
   `Client/TaoAndroid/app/build.gradle.kts`. Download `google-services.json` and build the app with it
   ([Client/TaoAndroid/README.md](../Client/TaoAndroid/README.md#push)).
2. *Project settings › Service accounts › Generate new private key* gives a JSON file for the server.
3. Put it beside the Apple key, with the same owner and mode, and name it in `.env`:

   ```bash
   TAO_FCM_SERVICE_ACCOUNT_FILE=/secrets/firebase.json
   ```

4. Restart. `GET /v1/server-info` now lists `fcm-push`. The app registers for push only when it sees
   that. `FCM disabled: ...` in the log says what is wrong with the file.

Phones without Google Play services have no push whatever you do; they check every 15 minutes.

## Checking

Open the app once, so it registers, then close it and write to that account from another one. Then look
at the log:

- `APNs rejected push with 403`: wrong Key ID or Team ID, or a key that is not for APNs.
- `400 BadDeviceToken`: the token belongs to the other environment, or to an app of another team. This
  is also what a published TaoS app gives when you use your own key.
- `400 TopicDisallowed` or `DeviceTokenNotForTopic`: `APNS_TOPIC` is set and does not match the app.
- `FCM send failed: ...`: Google's reason follows. A dead token is dropped by itself.
- Nothing at all: the app is still connected, the chat is muted, or the device never registered. The
  operator's `GET /v1/admin/accounts` lists each device with its push registration.

Messages from one sender to one device push at most once every 3 seconds
(`TAO_PUSH_NOTIFICATION_MIN_INTERVAL_SECONDS`).

## A relay

Other messengers with self-hosted servers solve this with a relay: a small service run by the publisher
of the apps, which holds the keys and passes on wake-ups from other people's servers. For TaoS it would
see the address of your server, the device's push token, the sender's account id and the time, and
never the text, which is not in a push. It is not written, and nobody has promised it; if it comes, this
page will say how to turn it on.
