# A notification sound of TaoS's own

Research of 2026-10-29: a short, recognisable sound tied to ancient China for message notifications
on the phones (and possibly on Mac and Windows). Nothing here is implemented yet.

## How each platform takes a custom sound

- **iOS.** The Notification Service Extension (`Client/TaoS/TaoSiOSNotificationService`) already
  rewrites every push (the broker sends `mutable-content: 1`), so it can set
  `content.sound = UNNotificationSound(named: …)` without a broker change. The broker sends
  `"sound": "default"` today (`Server/src/apns.rs`). The file ships in
  the app bundle as `.caf`, `.aiff` or `.wav`, 30 s at most. Set it first in the extension, on
  `bestAttemptContent`, so a timed-out extension still plays it.
- **Android.** A sound belongs to the notification channel, fixed when the channel is created; the
  app cannot change it later (the person can, in the system settings). Existing installs keep the
  `messages` channel with the default sound, so a new sound needs a new channel id, and the old one
  deleted — losing any setting a person made on it. The file goes to `res/raw` (`.ogg`). It reaches
  phones by the self-update (`Client/TaoAndroid/README.md` "Updates").
- **Separate sounds for people and bots:** on iOS the extension knows the sender; on Android two
  channels ("People", "Assistants"), each of which the person may still change. Per-chat sounds are
  Android's own feature for conversation notifications; iOS has none.

## Five ideas

Licences: **CC0** has no conditions. **CC BY 4.0** needs a credit line (About / README). **CC BY-SA**
keeps a cut-down sound under CC BY-SA (the app's code is not affected). NonCommercial (NC) sounds are
left out: TaoS is to become open source.

### 1. Bianzhong (编钟) — a bronze chime bell of the Zhou

The set of the Marquis Yi of Zeng (5th century BC). Each bell gives two tones, a third apart,
depending on where it is struck: a natural two-note signal. No free recording of a bianzhong was
found — only paid libraries (Kong Audio Bian Zhong, Sound Magic BianZhong) — so the plan is to
**synthesise** a two-tone strike (ours, no licence). CC0 bells to start from, if needed:

- [“1ring”](https://freesound.org/people/iluppai/sounds/148849/), a small temple bell, 2.5 s, CC0
- [“Gong or bell vibrant (short)”](https://commons.wikimedia.org/wiki/File:Gong_or_bell_vibrant_(short).ogg), 5.6 s, CC0 (PDSounds)

### 2. Muyu (木鱼) — the “wooden fish” of Buddhist temples

One or two dry knocks: the shortest, cuts through noise, and no messenger sounds like it.

- [“Mokugyo.wav”](https://freesound.org/people/jonopodmore/sounds/607215/) by jonopodmore, 1.8 s, **CC0**, rated 4.9 (mokugyo is the Japanese name)
- [“Temple block – Lunarlander 1969”](https://freesound.org/people/Sadiquecat/sounds/742279/) by Sadiquecat, 1.2 s, **CC0**

### 3. Guqin (古琴) — a harmonic, the instrument of Confucius

One glassy harmonic (泛音); quiet and noble. No short sample exists; a note is cut from a recording:

- [“Guqin-open-strings.wav”](https://freesound.org/people/RafaelCaro/sounds/176266/) by RafaelCaro, 7.1 s, CC BY 4.0
- [“Guqin-1.wav”](https://freesound.org/people/xserra/sounds/161908/) by xserra (CompMusic), 75 s, CC BY 4.0
- Whole pieces by CharlieHuang on Wikimedia Commons, e.g. [Zuiyu Changwan](https://commons.wikimedia.org/wiki/File:Guqin-Zuiyu_Changwan.ogg), CC BY-SA 3.0

### 4. Xiaoluo (小锣) — the small gong of Beijing opera

A rising “tang!”: the most recognisably Chinese of the five, though Qing-era rather than ancient.

- [“xiaoluo_65”](https://freesound.org/people/ajaysm/sounds/222361/) by ajaysm, 1.2 s, CC BY 4.0, rated 5.0 — from the
  Queen Mary University of London Beijing Opera percussion dataset ([CompMusic](https://compmusic.upf.edu/ar/examples-percussion-bo)); played by Ying Wan, recorded by Mi Tian

### 5. Xun (埙) — the clay ocarina, some 7000 years old

The oldest Chinese instrument; one low, breathy note.

- [“Xun Sample.wav”](https://freesound.org/people/franeknflute/sounds/200419/) by franeknflute, 23.5 s, CC BY 4.0 (cut one note)
- [“Recording of Xun.ogg”](https://commons.wikimedia.org/wiki/File:Recording_of_Xun.ogg) by David290, 28 s, CC BY-SA 3.0

### Also seen

- [“guzheng solo”](https://freesound.org/people/neolein/sounds/472707/) by neolein, 85 s, CC0 — a guzheng glissando could be cut from it, but a glissando is long for a notification.
- [“ZEN GUZHENG CHINESE LOGO IDENT”](https://freesound.org/people/CarlosCarty/sounds/518418/) by CarlosCarty, 6.2 s, CC BY 4.0.
- Freesound's short “guzheng” CC0 samples by spt3125 are a Korean kayageum. Pixabay and Mixkit gave nothing usable.

## Recommendation and first trial

Muyu for messages from people (CC0, short, unlike anything else) and a synthesised two-tone
bianzhong for bots. A first trial combines the two into triplets (three notes in one beat), to be
listened to on a phone before anything is built in.

## Chosen: two knocks of a wooden fish (2026-10-29)

After listening on a phone to triplets of muyu and a synthesised bianzhong, then muyu alone in
pentatonic triplets, descending figures resolving to the tonic, and the same six on a guqin
(rejected), the choice is muyu figure 6: **(A)G – (D)C**, 徵 → 宫, two quick knocks a 0.10 s apart,
each entered by a grace note a step above 34 ms earlier. 0.84 s in all.

- Source: [“Mokugyo.wav”](https://freesound.org/people/jonopodmore/sounds/607215/) by jonopodmore,
  CC0; one knock, its resonance measured at 1840 Hz.
- Each note is the knock resampled to its pitch, like a set of fish of different sizes: A6 (grace)
  1760 Hz, G6 1568 Hz, D6 (grace) 1174.7 Hz, C6 1046.5 Hz. Graces at gain 0.42, G6 at 0.8, the tonic
  at 1.0; peak −1 dBFS.
- Master: `docs/notification-sounds/tao-muyu.wav` (48 kHz, 16-bit, mono).
- iOS: `Client/TaoS/TaoSiOS/tao.caf` (linear PCM), in the app and the notification service extension;
  the extension sets it on a message notification whose push asks for a sound, at most once every 3
  seconds per chat (docs/client.md "Notifications").
- Android: `Client/TaoAndroid/app/src/main/res/raw/tao_muyu.wav`, the sound of the new
  `messages_muyu` channel; the old `messages` channel is deleted when the new one is made.

## Ringback: a guqin harmonic (2026-11-02)

What the caller hears while the other side rings (docs/client.md "Calls"). Listened to on a phone
against an open string (散音, G3 → C4, from RafaelCaro's open strings) and a synthesised
G5–A5–C6 with a vibrato (吟); the choice is **A**: two harmonics (泛音), **G5 → C6**, 徵 → 宫,
the second 0.38 s after the first, ringing out over ~3 s of a **4.5 s** cycle that the apps loop.
Unlike the notification, a ringback wants a slow, sustained sound, which is what a guqin
harmonic is.

- Source: [“Guqin-1.wav”](https://freesound.org/people/xserra/sounds/161908/) by xserra
  (CompMusic), **CC BY 4.0** — credited in readme.md "Credits". The note at 51.76 s, a harmonic at
  1042 Hz with a long natural decay; the recording rings with other strings, so only that note's
  partials (1042, 2084, 3126 Hz at 1, 0.5, 0.25, ±28 Hz per partial) are kept, plus the first
  12 ms of the unfiltered pluck (fading out over 20 ms) at 0.35, so the finger is still heard.
- Each note is that harmonic resampled to its pitch: G5 783.99 Hz at gain 0.8, C6 1046.5 Hz at 1.0;
  peak −3 dBFS. The apps play it at volume 0.6.
- Master: `docs/notification-sounds/tao-ringback.wav` (48 kHz, 16-bit, mono, one
  4.5 s cycle); `ringback.py` beside it makes it — and the two variants that were not chosen — from
  Freesound's preview of the recording, decoded to 48 kHz mono float WAV
  (`ffmpeg -i 161908-hq.ogg -ac 1 -ar 48000 -c:a pcm_f32le 161908.wav`).
- Apps: `Client/TaoS/TaoS/tao-ringback.caf` (linear PCM), in the Mac app and — by reference — the
  iPhone app. `TaoRingback` in `TaoCalls.swift` loops it while a call this device placed is
  `calling`.

### Desktop: figure 5

Mac and Windows take muyu figure 5 instead: **C7 – G6 – (D)C6**, 宫 → 徵 → 宫, from the upper tonic
down, the last knock entered by a grace note a step above. 0.93 s; master
`docs/notification-sounds/tao-muyu-desktop.wav`.

- Mac: the app has no notification service extension, so the sound comes from the push itself.
  The broker sends `"sound": "tao.caf"` (docs/protocol.md, push metadata) and each Apple app ships
  its own file under that name: `Client/TaoS/TaoS/tao.caf` is figure 5, the iPhone's is figure 6. An
  app without the file plays the default sound. The broker's push window keeps it to one knock per
  sender every 3 seconds: the newest message of a burst comes as a push without a sound.
- Windows has no system notifications yet. When the inbox poll brings someone else's message sent to
  notify while the window is behind others, it plays `Assets\tao.wav` (`TaoNotificationSound.cs`), at
  most once per sender every 3 seconds, as a chat's notification knocks on the phones.

## People and bots apart (2026-11-12)

People and every bot knock differently. Bots keep the wooden fish
(muyu) rather than a new instrument: sixteen more figures of the same CC0 knock, mostly
rising or ending away from the tonic, so a bot is told from a person, who falls to it.
They were listened to on a phone (a page with all of them next to the people's two).

- **People** knock by circle: figure 6 (until now the iPhone's) is **Family**, for the
  server's members; figure 5 (until now the Mac's) is **Friends**, for outer accounts.
  Every device plays both now; the iPhone and the Mac no longer differ.
- **Bots** choose one of the sixteen (`notification_sound` in their profile); a bot
  that does not knocks with **Rise** (C – G).
- The catalog with names in en/ru/uk: `docs/notification-sounds.json`; the masters:
  `sounds/<id>.wav` here (family and friends are `tao-muyu.wav` and
  `tao-muyu-desktop.wav`); `bot-figures.py` makes the bot figures from Freesound's
  preview of “Mokugyo.wav” (`python bot-figures.py 607215_541139-hq.mp3 sounds`).
- Apps: `Client/TaoS/Sounds/tao-<id>.caf` (both Apple apps and the extension),
  `Client/TaoAndroid/app/src/main/res/raw/tao_<id>.wav` (a channel per sound). The
  broker names the file in the APNs push and the id in the FCM one (docs/protocol.md
  "Notification sounds").
