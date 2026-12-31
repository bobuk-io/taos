# Calls on Windows: the media layer

Status, 24 December 2026: **written, compiled, its tests pass, never used for a real call, switched off** (`TaoCallMedia.IsSwitchedOn` in `Client/TaoWindows/TaoCallRoom.cs`).
Windows has no calls until they are turned on, after "The first calls" below.
What a call does is in [client.md "Calls"](client.md) and [protocol.md "Calls"](protocol.md); this is about LiveKit, sound and pictures on Windows only.

**[run]** marks what the sources cannot settle and only a run can.

## The library

LiveKit has no .NET SDK. Its Python, Node and Unity SDKs stand on **`livekit-ffi`**, a C library of
[livekit/rust-sdks](https://github.com/livekit/rust-sdks). Windows gets a thin C# layer of our own over the same library; no third-party wrapper.

| | |
|---|---|
| Release | [`livekit-ffi/v0.20.0`](https://github.com/livekit/rust-sdks/releases/tag/livekit-ffi/v0.20.0), 21 December 2026, not a prerelease |
| File | `ffi-windows-x86_64.zip`, 10 844 400 bytes |
| SHA-256 | `e204a03170d5697ccf76b16a69db035ed83295af11be5c56c47f83501953d3dc`, as GitHub's release data states it |
| Built as | `x86_64-pc-windows-msvc`, `+crt-static` (`.github/workflows/ffi-builds.yml`) |
| Inside | `livekit_ffi.dll`, `livekit_ffi.h`, `LICENSE.md` by the same workflow; **[run]** the list, and the DLL's own hash |
| Licence | Apache-2.0 for LiveKit, then WebRTC's own notices, both in that `LICENSE.md`; it goes into our ZIP as `livekit_ffi.LICENSE.md` |

The release is not marked immutable, so its files can be replaced: the hash is the pin, not the version.

### Four functions

`livekit-ffi/src/room_apis/cabi.rs`:

```rust
pub type FfiCallbackFn = unsafe extern "C" fn(*const u8, usize);
pub unsafe extern "C" fn livekit_ffi_initialize(cb: FfiCallbackFn, capture_logs: bool, sdk: *const c_char, sdk_version: *const c_char)
pub unsafe extern "C" fn livekit_ffi_request(data: *const u8, len: usize, res_ptr: *mut *const u8, res_len: *mut usize) -> FfiHandleId
pub extern "C" fn livekit_ffi_drop_handle(handle_id: FfiHandleId) -> bool
pub extern "C" fn livekit_ffi_dispose()
```

- The shipped header lists only `request` and `drop_handle`; the Python SDK uses all four. The client checks that all four are exported before it starts.
- **Requests** are protobuf (`FfiRequest` in, `FfiResponse` out). The answer's bytes belong to the returned handle: copy, then drop. Handle 0 is an error.
- **The callback** gets an `FfiEvent`. "The 'C' callback must be threadsafe and not block". Its bytes are valid only during the call. It comes on the library's threads,
  so the client copies the bytes, returns, and reads them on a thread of its own.
- **Handles**: every `Owned…` object in an answer or event is this side's from then on and is given back once with `drop_handle`: rooms, participants, publications,
  tracks, sources, streams, **each audio and video frame** and each data packet. `TaoLiveKitHandle` does it once; an event of a room or stream that is gone is still given back.
- **Asynchronous requests** take `request_async_id`; the client chooses it and waits before it asks, so no answer is missed.
- **`capture_logs` is false**: the library's log could name rooms and people. Nothing of it is written by TaoS.
- **`Panic`** (event 20): the library is broken for the rest of the process. The call ends, and the next one says "Start TaoS again".

### The wire

A hand-written codec of 150 lines (`TaoLiveKitWire.cs`) instead of Google.Protobuf: the project restores in locked mode, and only some twenty small messages are needed.
Field numbers are from `livekit-ffi/protocol/*.proto` of the tag. **`FfiRequest` and `FfiResponse` number the same thing differently** from 47 on
(`new_apm` is 50 in, 49 out). A new release means reading the numbers again.

Used: `connect`, `ready_for_room_event` (within 15 seconds after the connect callback, else the library closes the room), `disconnect`, `set_subscribed`, `publish_track`, `unpublish_track`,
`local_track_mute`, `publish_data`, `get_stats`, audio and video sources, tracks and streams, `capture_audio_frame`, `capture_video_frame`, and the four `apm` requests.

## Encryption

`RoomOptions.encryption` (field 7) sets it. The older field 4, `e2ee`, leaves data packets open.

| | Windows | Android (SDK 2.28.2) | Bots (Python 1.1.21) | Mac, iPhone (Swift 2.19.0) |
|---|---|---|---|---|
| Cipher | AES-GCM | AES-GCM | AES-GCM | AES-GCM |
| Shared key | UTF-8 bytes of the invite's `key` | same | same | same |
| Derivation | PBKDF2 | PBKDF2 | PBKDF2 | PBKDF2 |
| Salt | `LKFrameEncryptionKey` | same | same | same |
| Failure tolerance | −1 | −1 | −1 | −1 |
| Key ring | 16 | 16 | 16 | 16 |
| Ratchet window | 16 | 16 | 16 | **0** |

- **The window differs on Apple only, and is no mismatch**: it is how many next keys a receiver tries by itself when a frame does not open. Nobody ratchets a key in TaoS.
- **Key length**: the library has no setting for it. WebRTC's cryptor derives 128 bits by default, with SHA-256 and 100 000 rounds. That was read on the main branch of `webrtc-sdk/webrtc`,
  not at the build that LiveKit pins (`webrtc-a6e4448`): **[run]**, the first call shows it.
- **A mismatch is silent in every client's settings.** With tolerance −1 the cryptor drops a frame that does not open and reports nothing (`DecryptionFailure()` returns false).
  Windows therefore looks itself: a taken track that is not muted, brought at least 20 packets and never one frame that opened within ten seconds **ends the call** with
  "Call encryption: …". **[run]** that the `OK` state comes when the first frame opens, or good calls would end.
- **Nothing falls back.** Without a key there is no room. A track that is not AES-GCM is never taken. A published track that comes back as not encrypted is unpublished before one frame was sent, and the call ends.
- **When frames may go out**: the library puts the cryptor on the sender after the negotiation and before it answers `publish_track`. Sources are given nothing until that answer, and
  nothing from `reconnecting` to `reconnected`, because a full reconnect publishes the same tracks again.

## Sound

**Not LiveKit's `PlatformAudio`.** It plays through WebRTC's own device module, which mixes in every remote track as soon as it arrives, before the client hears of it. An audio track the
call has not accepted would be heard. Without it the library's device module is a silent one.

- **Hearing.** Automatic subscription is off. When the engine takes a track, the client subscribes; when it arrives, the client opens an `AudioStream` (48 kHz, mono, 10 ms) and lets that one voice into
  `TaoCallMixer`. Everything else is given back unopened. The mixer keeps 30 ms in reserve and never more than 150.
- **Devices**: Windows' `AudioGraph`, which needs no package identity ([Microsoft](https://learn.microsoft.com/en-us/windows/uwp/audio-video-camera/audio-graphs)); one graph for the speaker, one for the microphone. Device ids are the ones Settings lists.
  Muting closes the microphone. An unplugged device is replaced by Windows' own, once.
- **Echo cancellation is WebRTC's audio processing inside `livekit_ffi.dll`** (`new_apm`: echo, gain, high-pass, noise), not Windows'. What the speaker plays goes in as the reverse stream, the microphone
  is cleaned in place, then sent. The microphone opens as `MediaCategory.Media`, so that Windows does not cancel as well.
- **[run]** that a graph works at 48 kHz mono on common devices; its latency; the quality of the echo cancellation with loudspeakers, and with a microphone and a speaker whose clocks differ;
  that `AudioGraph` opens a microphone for a program without a package; that Bluetooth headsets change over.

## Pictures

- **Own**: `MediaCapture` with a `MediaFrameReader`, as the code scanner has it, at most 1280 × 720, Bgra8. VP8, 1.7 Mbit/s, 30 frames, one layer. The camera's track is made once; off and on only mutes it, so there is one sender.
- **The peer's**: `VideoStream` in the library's `BGRA`, one frame in the queue. The library hands that type to libyuv's `ARGB`, which is B, G, R, A in memory, as Bgra8. **[run]** the colours. Phones send pictures lying on their side; the client turns them.
- **On the screen**: a `SoftwareBitmapSource` for each view; a frame that comes while the last one is drawn is left out. **[run]** the processor's load at 720p.

## Reconnects

A full reconnect reports everybody as gone and then as back. The engine ends a voice call when the peer leaves, so the layer holds that word back until five seconds after `reconnected`.
The peer's tracks come back as new publications, not subscribed, and the engine takes them again. **[run]** a short loss, a full reconnect, and a server that restarts.

## The end of a call

`Dispose` closes microphone and speaker, empties the mixer and stops the camera's frames before it returns; only then is the room left, in the background, for at most five seconds. The engine calls it before it tells the broker.

## Packaging

`fetch-livekit.ps1`, run by `build.ps1` **on the build host**, downloads the ZIP into `%USERPROFILE%\taos-toolchains\livekit-ffi\0.20.0`, compares the SHA-256, and takes `livekit_ffi.dll` and `LICENSE.md` out of it into `Native`. Git ignores both.
A different file stops the build. The portable check loads the DLL and looks for the four functions, without starting it. If a client has no such DLL, or it does not load, there are no call buttons.

**A build handed out to others goes without the DLL** (`build.ps1 -WithoutCalls`). FFmpeg and libsoxr (LGPL-2.1) and OpenH264 are linked into it statically. Before calls are switched on in such a build, choose one:

- our own build of `livekit-ffi`, with WebRTC built without H.264 (`rtc_use_h264=false`) and without `soxr-sys`; calls send VP8, so nothing is lost;
- or LiveKit's file, with the source of FFmpeg, libsoxr and `livekit-ffi` at exactly these versions beside every release, as section 6 of the LGPL asks. The patents on H.264 stay an open question then.

## The first calls

In this order, with `IsSwitchedOn = true` in a build that is **not** published:

1. **A local LiveKit server** (its `--dev` mode) and a broker for tests, two Windows clients: join, sound both ways, mute, hang up. Then a second participant that publishes without encryption, and one with another key: the first is never heard, the second ends the call with words.
2. **The devices**: loudspeaker echo, a change of microphone, speaker and camera in the call, unplugging, the locked PC, no microphone permission. Windows' microphone and camera signs go out with mute, camera off and the end, also when the server is gone.
3. **The network**: Wi-Fi off for five seconds and for a minute; the server restarted.
4. **A Mac on the demo server**, voice then video, each side calling; voice that becomes video.
5. **Android**, the same; its pictures upright in both directions.
6. **A bot that calls**: its captions and the interrupt button (data packets).

Only after 4 and 5 can the switch be turned on.
