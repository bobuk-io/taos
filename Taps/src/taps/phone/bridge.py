"""Carrying a ringing phone call into a call elsewhere (docs/api.md, "Calls").

A call rule's webhook may answer a ringing call with a room to carry it into — a LiveKit room, as TaoS
calls have —: ``{"bridge": {"livekit": {"url", "token"}, "key", "status_url", "end_url"}}``. The service then:

1. joins the room at once (the pass is good for its first ten minutes), with frame encryption under ``key``,
   and sends silence, so whoever is called hears the room is alive;
2. waits for someone else to come into the room — the person answering —, while the phone keeps ringing;
   ``status_url`` says when the other call ended without an answer (then the phone simply rings on), and a
   caller who hangs up first ends the other call too (``end_url``);
3. answers the phone, takes its audio link (CVSD, 8 kHz) and carries the audio both ways in 10 ms frames;
4. ends the other side when the phone call ends, and the phone call when the other side is gone.

The other way round, a controller may have the phone call a number for someone it is calling in that room
(``POST /api/phone/dial``): the service joins the room the same way and sends silence; once someone else
comes into it, the phone dials, and what the phone's audio link brings — the ringing, then the voice — goes
into the room. Nobody answering there, or nobody answering the number (no answer, busy, refused), ends it
with ``end_url`` getting ``{"reason": "unanswered"}``; once the number answers, it is carried as above.

The call is recorded from the moment it is answered — the phone's side (``caller``: whoever called, or was
called) and the room's (``answerer``), as two tracks — and the recording is sealed and kept pending
(taps/recordings.py): ``end_url`` gets ``"recording": {"id", "seconds", "expires_at"}``, so whoever offered
the room can have it kept or deleted through the API.
"""

from __future__ import annotations

import asyncio
import contextlib
import errno
import logging
import os
import time
from collections.abc import AsyncIterator
from typing import Any, Protocol

import httpx

from taps.phone.rules import Call
from taps.recordings import Recordings

log = logging.getLogger(__name__)

RATE = 8000  # the phone's audio link carries CVSD at 8 kHz
FRAME_BYTES = RATE // 100 * 2  # 10 ms of 16-bit mono
SCO_PACKET = 48  # what is written to the link at a time, until its own packets say otherwise
STATUS_SECONDS = 2.0
ANSWER_WAIT_SECONDS = 75.0  # a little longer than a TaoS call rings
SCO_WAIT_SECONDS = 10.0
DIAL_SCO_WAIT_SECONDS = 30.0  # a call being made gets its audio link as it starts ringing there
DIAL_RING_SECONDS = 90.0  # a number that has not answered in this long will not; the network ends it sooner
GONE_GRACE_SECONDS = 5.0  # someone who drops out of the room for less than this is waited for
NO_AUDIO_SECONDS = 3.0  # a track of the room's that brings nothing this long is subscribed to again
RESUBSCRIBE_TIMES = 2  # that many times a call, at most


class Media(Protocol):
    """The room: joined with a pass and a key. ``present`` is set while someone else is in it, ``gone`` once
    they have left (until somebody comes in again)."""

    present: asyncio.Event
    gone: asyncio.Event

    async def join(self, url: str, token: str, key: str) -> None: ...
    async def send(self, pcm: bytes) -> None: ...
    def received(self) -> AsyncIterator[bytes]: ...
    async def leave(self) -> None: ...


class Line(Protocol):
    """The phone's side of the call (taps/phone/device.py)."""

    def ended(self, path: str) -> asyncio.Event: ...
    def active(self, path: str) -> asyncio.Event: ...
    async def answer(self, path: str) -> None: ...
    async def dial(self, number: str) -> str: ...
    async def hangup(self, path: str) -> None: ...
    async def take_sco(self, timeout: float) -> int: ...


class LiveKitMedia:
    """A LiveKit room, as TaoS calls use it: frame encryption with the shared key (GCM), one audio track each.

    What comes from the room is followed as the bot library follows it (tao_bot/calls.py): the other side's audio
    track may be replaced or unsubscribed while the call is on (a client publishing its microphone again), and the
    stream moves to whichever is the latest. A track that brings nothing at all for a few seconds is subscribed to
    again — once taken before its frame encryption was ready, it is never decrypted."""

    def __init__(self) -> None:
        self.present = asyncio.Event()
        self.gone = asyncio.Event()
        self._room: Any = None
        self._source: Any = None
        self._track: Any = None
        self._publication: Any = None
        self._track_changed = asyncio.Event()
        self._resubscribed = 0

    def _on_track(self, track: Any, publication: Any = None, participant: Any = None) -> None:
        from livekit import rtc

        if track.kind != rtc.TrackKind.KIND_AUDIO or track is self._track:
            return
        self._track, self._publication = track, publication
        self._track_changed.set()
        log.info("bridge: the room's audio track came (%s)", getattr(participant, "identity", "?"))

    def _off_track(self, track: Any, *rest: Any) -> None:
        if track is self._track:
            self._track = None
            self._track_changed.set()
            log.info("bridge: the room's audio track went")

    def _encryption(self, participant: Any, state: Any) -> None:
        from livekit import rtc

        try:
            name = rtc.EncryptionState.Name(state)
        except ValueError:
            name = str(state)
        log.info("bridge: frame encryption of %s: %s", getattr(participant, "identity", "?"), name)

    def _arrived(self, *rest: Any) -> None:
        self.present.set()
        self.gone.clear()

    def _left(self, *rest: Any) -> None:
        if not (self._room is not None and self._room.remote_participants):
            self.present.clear()
            self.gone.set()

    async def join(self, url: str, token: str, key: str) -> None:
        from livekit import rtc

        room = rtc.Room()
        room.on("participant_connected", self._arrived)
        room.on("participant_disconnected", self._left)
        room.on("track_subscribed", self._on_track)
        room.on("track_unsubscribed", self._off_track)
        room.on("e2ee_state_changed", self._encryption)
        options = rtc.RoomOptions(auto_subscribe=True, encryption=rtc.E2EEOptions(
            key_provider_options=rtc.KeyProviderOptions(shared_key=key.encode("utf-8")),
            encryption_type=rtc.EncryptionType.GCM))
        await room.connect(url, token, options)
        self._room = room
        self._source = rtc.AudioSource(RATE, 1)
        track = rtc.LocalAudioTrack.create_audio_track("phone", self._source)
        await room.local_participant.publish_track(track, rtc.TrackPublishOptions(source=rtc.TrackSource.SOURCE_MICROPHONE))
        for participant in room.remote_participants.values():
            self._arrived()
            for publication in participant.track_publications.values():
                if publication.track is not None:
                    self._on_track(publication.track, publication, participant)

    async def send(self, pcm: bytes) -> None:
        from livekit import rtc

        await self._source.capture_frame(rtc.AudioFrame(pcm, RATE, 1, len(pcm) // 2))

    async def received(self) -> AsyncIterator[bytes]:
        """The other side's audio, 10 ms frames of 8 kHz 16-bit mono, from whichever track of theirs is the latest."""
        from livekit import rtc

        while True:
            track = self._track
            self._track_changed.clear()
            if track is None:
                await self._track_changed.wait()
                continue
            stream = rtc.AudioStream.from_track(track=track, sample_rate=RATE, num_channels=1, frame_size_ms=10)
            flowing = False
            try:
                while self._track is track:
                    step = asyncio.ensure_future(stream.__anext__())
                    changed = asyncio.ensure_future(self._track_changed.wait())
                    done, _ = await asyncio.wait({step, changed}, timeout=None if flowing else NO_AUDIO_SECONDS,
                                                 return_when=asyncio.FIRST_COMPLETED)
                    changed.cancel()
                    if step not in done:
                        step.cancel()
                        await asyncio.gather(step, return_exceptions=True)
                        if not done:
                            await self._resubscribe()
                        break
                    try:
                        event = step.result()
                    except StopAsyncIteration:
                        log.info("bridge: the room's audio stream ended")
                        break
                    if not flowing:
                        flowing = True
                        log.info("bridge: the room's audio flows")
                    yield event.frame.data.tobytes()
            finally:
                await stream.aclose()
            if self._track is track:  # the stream ended, the track did not: wait for news rather than spin
                with contextlib.suppress(TimeoutError):
                    await asyncio.wait_for(self._track_changed.wait(), 1.0)

    async def _resubscribe(self) -> None:
        publication = self._publication
        if publication is None or self._resubscribed >= RESUBSCRIBE_TIMES:
            log.warning("bridge: no audio from the room's track in %.0f s", NO_AUDIO_SECONDS)
            return
        self._resubscribed += 1
        log.warning("bridge: no audio from the room's track in %.0f s; subscribing to it again", NO_AUDIO_SECONDS)
        try:
            publication.set_subscribed(False)
            await asyncio.sleep(0.5)
            publication.set_subscribed(True)
        except Exception as exc:  # noqa: BLE001 — the stream is tried again as it is
            log.warning("bridge: subscribing again failed: %s", exc)

    async def leave(self) -> None:
        if self._room is not None:
            await self._room.disconnect()
        if self._source is not None:
            await self._source.aclose()


class Bridge:
    """One call carried between the phone and a room: a ringing one (``outgoing`` False), or one the phone makes
    to ``call.number`` once someone is in the room (``outgoing``; ``call.path`` is filled in as it dials)."""

    def __init__(self, line: Line, call: Call, offer: dict[str, Any], http: httpx.AsyncClient, token: str,
                 media: Media | None = None, recordings: Recordings | None = None, outgoing: bool = False) -> None:
        self.line = line
        self.call = call
        self.offer = offer
        self.http = http
        self.headers = {"Authorization": f"Bearer {token}"} if token else {}
        self.media = media or LiveKitMedia()
        self.outgoing = outgoing
        self._talking = False  # the phone's audio flows into the room
        self._recording = False  # and is recorded, both ways: the call has been answered
        self._packet = SCO_PACKET
        self._ended_by_us = False
        self._fd: int | None = None
        self._jobs: list[asyncio.Task[Any]] = []
        self.recordings = recordings
        self.caller = bytearray()  # what the phone sent, once answered
        self.answerer = bytearray()  # what the room sent, once answered
        self.recording: dict[str, Any] | None = None
        # The room's audio into the phone: frames that came, packets written, dropped while the link was behind,
        # and refused by it.
        self.stats = {"frames": 0, "written": 0, "behind": 0, "refused": 0}

    async def run(self) -> str:
        """Carry the call; what became of it, for the log."""
        room = self.offer.get("livekit") or {}
        await self.media.join(str(room["url"]), str(room["token"]), str(self.offer["key"]))
        silence = asyncio.create_task(self._silence())
        try:
            return await (self._place() if self.outgoing else self._answer())
        except TimeoutError:
            await self.line.hangup(self.call.path)
            await self._end("failed")
            return "answered, but the phone gave no audio"
        finally:
            for job in [silence, *self._jobs]:
                job.cancel()
            await asyncio.gather(silence, *self._jobs, return_exceptions=True)
            if self._fd is not None:
                os.close(self._fd)
            await self.media.leave()

    async def _answer(self) -> str:
        waited = await self._first(self.line.ended(self.call.path).wait(), self.media.present.wait(), self._other_ended())
        if waited == 0:
            await self._end("hangup")
            return "the caller hung up before it was answered"
        if waited == 2:
            return "not answered there"
        if waited is None:
            await self._end("hangup")
            return "not answered there in time"
        await self.line.answer(self.call.path)
        self._recording = True
        self._carry(await self.line.take_sco(SCO_WAIT_SECONDS))
        return await self._talk(time.monotonic())

    async def _place(self) -> str:
        waited = await self._first(self.media.present.wait(), self._other_ended())
        if waited == 1:
            return "not answered there, so not dialled"
        if waited is None:
            await self._end("unanswered")
            return "not answered there in time, so not dialled"
        try:
            path = await self.line.dial(self.call.number)
        except Exception as exc:  # noqa: BLE001 — the phone refused: the other side is told, the log says why
            log.warning("bridge: the phone would not dial: %s", exc)
            await self._end("failed")
            return f"the phone would not dial: {exc}"
        self.call = Call(id=self.call.id, date=self.call.date, number=self.call.number, name=self.call.name, path=path)
        fd = await self._audio_or_end(path)
        if fd is None:
            await self._end("unanswered")
            return "the number did not answer"
        self._carry(fd)  # the ringing there, and whatever the network says, is heard in the room
        answered = await self._first(self.line.active(path).wait(), self.line.ended(path).wait(), self._gone_for_good(),
                                     self._other_ended(), timeout=DIAL_RING_SECONDS)
        if answered != 0:
            if answered != 1:
                await self.line.hangup(path)
            await self._end("unanswered")
            return "the number did not answer" if answered in (1, None) else "given up there before the number answered"
        self._recording = True
        return await self._talk(time.monotonic())

    async def _audio_or_end(self, path: str) -> int | None:
        """The audio link of a call being made, or None when the call is over before it comes."""
        sco = asyncio.ensure_future(self.line.take_sco(DIAL_SCO_WAIT_SECONDS))
        ended = asyncio.ensure_future(self.line.ended(path).wait())
        try:
            await asyncio.wait({sco, ended}, return_when=asyncio.FIRST_COMPLETED)
        finally:
            ended.cancel()
        if sco.done():
            return sco.result()  # TimeoutError: the phone gave no audio
        sco.cancel()
        await asyncio.gather(sco, return_exceptions=True)
        return None

    def _carry(self, fd: int) -> None:
        self._fd = fd
        self._talking = True
        self._jobs = [asyncio.create_task(self._phone_to_room(fd)), asyncio.create_task(self._room_to_phone(fd))]
        for job in self._jobs:
            job.add_done_callback(self._stopped)

    def _stopped(self, job: asyncio.Task[Any]) -> None:
        """A direction that stops before the call is over says why."""
        if job.cancelled():
            return
        way = "phone → room" if job is self._jobs[0] else "room → phone"
        error = job.exception()
        if error is not None:
            log.error("bridge: %s stopped: %s: %s", way, type(error).__name__, error)
        else:
            log.info("bridge: %s ended (the link closed)", way)

    async def _talk(self, started: float) -> str:
        """Until either side is gone; then the recording, and the other call ended."""
        over = await self._first(self.line.ended(self.call.path).wait(), self._gone_for_good(), self._other_ended(),
                                 timeout=None)
        if over != 0:
            await self.line.hangup(self.call.path)
        seconds = int(time.monotonic() - started)
        for job in self._jobs:
            job.cancel()
        log.info("bridge: room → phone: %(frames)d frames, %(written)d packets written, %(behind)d dropped behind, "
                 "%(refused)d refused", self.stats)
        if self.recordings is not None:
            self.recording = await asyncio.to_thread(self.recordings.save, self.call.number, self.call.name,
                                                     bytes(self.caller), bytes(self.answerer), seconds)
        await self._end("hangup")
        return f"carried, {seconds // 60}:{seconds % 60:02d}"

    async def _first(self, *waits: Any, timeout: float | None = ANSWER_WAIT_SECONDS) -> int | None:
        """Which of these happens first (its index); None when none does in time."""
        tasks = [asyncio.ensure_future(wait) for wait in waits]
        try:
            done, _ = await asyncio.wait(tasks, timeout=timeout, return_when=asyncio.FIRST_COMPLETED)
        finally:
            for task in tasks:
                task.cancel()
        return next((i for i, task in enumerate(tasks) if task in done), None)

    async def _other_ended(self) -> None:
        """Until the other call is over, as its ``status_url`` says."""
        url = str(self.offer.get("status_url") or "")
        while True:
            await asyncio.sleep(STATUS_SECONDS)
            if not url:
                continue
            try:
                response = await self.http.get(url, headers=self.headers)
                if response.status_code == 404 or (response.is_success and response.json().get("state") == "ended"):
                    return
            except (httpx.HTTPError, ValueError) as exc:
                log.warning("bridge: asking how the call stands: %s", exc)

    async def _gone_for_good(self) -> None:
        """Until the other side has left the room and not come back within a few seconds."""
        while True:
            await self.media.gone.wait()
            try:
                await asyncio.wait_for(self.media.present.wait(), GONE_GRACE_SECONDS)
            except TimeoutError:
                return

    async def _end(self, reason: str) -> None:
        url = str(self.offer.get("end_url") or "")
        if not url or self._ended_by_us:
            return
        self._ended_by_us = True
        body: dict[str, Any] = {"reason": reason}
        if self.recording is not None:
            body["recording"] = {key: self.recording[key] for key in ("id", "seconds", "expires_at")}
        try:
            await self.http.post(url, json=body, headers=self.headers)
        except httpx.HTTPError as exc:
            log.warning("bridge: ending the other call: %s", exc)

    async def _silence(self) -> None:
        """10 ms of silence every 10 ms until the phone's own audio flows."""
        quiet = bytes(FRAME_BYTES)
        while not self._talking:
            await self.media.send(quiet)
            await asyncio.sleep(0.01)

    async def _phone_to_room(self, fd: int) -> None:
        loop = asyncio.get_running_loop()
        chunks: asyncio.Queue[bytes] = asyncio.Queue()

        def readable() -> None:
            try:
                data = os.read(fd, 1024)
            except BlockingIOError:
                return
            except OSError:
                data = b""
            if data:
                self._packet = len(data)
            chunks.put_nowait(data)

        loop.add_reader(fd, readable)
        pending = b""
        try:
            while True:
                data = await chunks.get()
                if not data:
                    return
                pending += data
                while len(pending) >= FRAME_BYTES:
                    frame, pending = pending[:FRAME_BYTES], pending[FRAME_BYTES:]
                    if self._recording:
                        self.caller += frame
                    await self.media.send(frame)
        finally:
            loop.remove_reader(fd)

    async def _room_to_phone(self, fd: int) -> None:
        """The room's audio into the phone's link. A packet the link will not take is dropped — behind, or refused
        while the call there is still being set up —, never the whole direction: only a closed link ends it."""
        pending = b""
        stats = self.stats
        async for pcm in self.media.received():
            stats["frames"] += 1
            if self._recording:
                self.answerer += pcm
            pending += pcm
            while len(pending) >= self._packet:
                packet, pending = pending[:self._packet], pending[self._packet:]
                try:
                    os.write(fd, packet)
                    stats["written"] += 1
                except BlockingIOError:
                    stats["behind"] += 1  # the link is behind: drop rather than fall further behind
                except OSError as exc:
                    if exc.errno == errno.EBADF:
                        return
                    if not stats["refused"]:
                        log.warning("bridge: the phone's link refused audio: %s", exc)
                    stats["refused"] += 1
