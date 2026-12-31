"""Carrying a ringing call into a room: against a fake room, a fake phone line, a socket pair for the phone's
audio link and a fake controller that says how the other call stands."""

from __future__ import annotations

import asyncio
import json
import os
import socket
from collections.abc import AsyncIterator
from typing import Any

import httpx
import pytest

from taps.phone import bridge as bridge_module
from taps.phone.bridge import FRAME_BYTES, Bridge
from taps.phone.rules import Call

OFFER = {"livekit": {"url": "wss://lk.example", "token": "jwt"}, "key": "k" * 43,
         "status_url": "https://controller.example/api/taps/bridges/c1", "end_url": "https://controller.example/api/taps/bridges/c1/end"}
CALL = Call(id="call-1", date=1_800_000_000, number="+447700900123", name="", path="/hfp/dev/voicecall01")


class Room:
    def __init__(self) -> None:
        self.present = asyncio.Event()
        self.gone = asyncio.Event()
        self.joined: tuple[str, str, str] | None = None
        self.sent: list[bytes] = []
        self.voice: asyncio.Queue[bytes] = asyncio.Queue()
        self.left = False

    async def join(self, url: str, token: str, key: str) -> None:
        self.joined = (url, token, key)

    async def send(self, pcm: bytes) -> None:
        self.sent.append(pcm)

    async def received(self) -> AsyncIterator[bytes]:
        while True:
            yield await self.voice.get()

    async def leave(self) -> None:
        self.left = True


class Line:
    def __init__(self) -> None:
        self.over = asyncio.Event()
        self.picked_up = asyncio.Event()  # whoever the phone called answered
        self.answered: list[str] = []
        self.dialled: list[str] = []
        self.refuse: Exception | None = None
        self.hung_up: list[str] = []
        self.ours, self.phone = socket.socketpair(socket.AF_UNIX, socket.SOCK_DGRAM)

    def ended(self, path: str) -> asyncio.Event:
        return self.over

    def active(self, path: str) -> asyncio.Event:
        return self.picked_up

    async def answer(self, path: str) -> None:
        self.answered.append(path)

    async def dial(self, number: str) -> str:
        if self.refuse is not None:
            raise self.refuse
        self.dialled.append(number)
        return "/hfp/dev/voicecall02"

    async def hangup(self, path: str) -> None:
        self.hung_up.append(path)
        self.over.set()

    async def take_sco(self, timeout: float) -> int:
        fd = os.dup(self.ours.fileno())
        os.set_blocking(fd, False)
        return fd


class Controller:
    """How the other call stands, and what ended it."""

    def __init__(self) -> None:
        self.state = "ringing"
        self.ended: list[dict[str, Any]] = []

    def __call__(self, request: httpx.Request) -> httpx.Response:
        assert request.headers["authorization"] == "Bearer tok"
        if request.url.path.endswith("/end"):
            self.ended.append(json.loads(request.content))
            self.state = "ended"
            return httpx.Response(200, json={"state": "ended"})
        return httpx.Response(200, json={"state": self.state, "outcome": None})


@pytest.fixture
def world(monkeypatch):
    monkeypatch.setattr(bridge_module, "STATUS_SECONDS", 0.01)
    monkeypatch.setattr(bridge_module, "GONE_GRACE_SECONDS", 0.05)
    room, line, controller = Room(), Line(), Controller()
    http = httpx.AsyncClient(transport=httpx.MockTransport(controller))
    yield room, line, controller, Bridge(line, CALL, OFFER, http, "tok", media=room)
    line.ours.close()
    line.phone.close()


async def until(check: Any) -> None:
    for _ in range(300):
        if check():
            return
        await asyncio.sleep(0.01)
    raise AssertionError("never happened")


async def test_an_answered_call_is_carried_both_ways_until_the_caller_hangs_up(world):
    room, line, controller, bridge = world
    running = asyncio.create_task(bridge.run())
    await until(lambda: room.sent)
    assert room.joined == ("wss://lk.example", "jwt", "k" * 43) and room.sent[0] == bytes(FRAME_BYTES)  # silence first
    assert not line.answered  # nobody has answered there yet: the phone rings on

    room.present.set()
    await until(lambda: line.answered)
    assert line.answered == [CALL.path]
    for n in range(6):
        line.phone.send(bytes([n + 1]) * 60)  # the caller's voice, in the link's own packets
    await until(lambda: len([f for f in room.sent if f != bytes(FRAME_BYTES)]) == 2)
    voiced = [frame for frame in room.sent if frame != bytes(FRAME_BYTES)]
    assert [len(f) for f in voiced] == [FRAME_BYTES, FRAME_BYTES] and voiced[0][:60] == bytes([1]) * 60

    room.voice.put_nowait(bytes([9]) * FRAME_BYTES)  # the other side's voice goes back in the same packet size
    line.phone.setblocking(False)
    got: list[bytes] = []

    def heard() -> bool:
        try:
            while True:
                got.append(line.phone.recv(1024))
        except BlockingIOError:
            return len(got) >= 2

    await until(heard)
    assert got == [bytes([9]) * 60, bytes([9]) * 60]  # 160 bytes: two packets of 60, 40 wait for more

    line.over.set()  # the caller hung up
    outcome = await asyncio.wait_for(running, 5)
    assert outcome.startswith("carried, 0:0") and not line.hung_up and room.left
    assert controller.ended == [{"reason": "hangup"}]


async def test_a_call_not_answered_there_leaves_the_phone_ringing(world):
    room, line, controller, bridge = world
    controller.state = "ended"
    assert await asyncio.wait_for(bridge.run(), 5) == "not answered there"
    assert not line.answered and not line.hung_up and not controller.ended and room.left


async def test_a_caller_who_hangs_up_first_ends_the_other_call(world):
    room, line, controller, bridge = world
    line.over.set()
    assert await asyncio.wait_for(bridge.run(), 5) == "the caller hung up before it was answered"
    assert controller.ended == [{"reason": "hangup"}] and not line.answered


async def test_the_other_side_leaving_hangs_up_the_phone(world):
    room, line, controller, bridge = world
    running = asyncio.create_task(bridge.run())
    room.present.set()
    await until(lambda: line.answered)
    room.present.clear()
    room.gone.set()
    outcome = await asyncio.wait_for(running, 5)
    assert outcome.startswith("carried") and line.hung_up == [CALL.path] and controller.ended == [{"reason": "hangup"}]


async def test_a_phone_that_gives_no_audio_is_hung_up(world, monkeypatch):
    room, line, controller, bridge = world

    async def no_audio(timeout: float) -> int:
        raise TimeoutError

    monkeypatch.setattr(line, "take_sco", no_audio)
    room.present.set()
    assert await asyncio.wait_for(bridge.run(), 5) == "answered, but the phone gave no audio"
    assert line.hung_up == [CALL.path] and controller.ended == [{"reason": "failed"}]


# ── a call the phone makes ───────────────────────────────────────────────────

OUT = Call(id="dial-1", date=1_800_000_000, number="+447700900123", name="Ann")


class Recordings:
    def __init__(self) -> None:
        self.saved: list[tuple[bytes, bytes, int]] = []

    def save(self, number: str, name: str, caller: bytes, answerer: bytes, seconds: int) -> dict[str, Any]:
        self.saved.append((caller, answerer, seconds))
        return {"id": "r1", "seconds": seconds, "expires_at": 1}


@pytest.fixture
def out(world):
    room, line, controller, _ = world
    recordings = Recordings()
    http = httpx.AsyncClient(transport=httpx.MockTransport(controller))
    bridge = Bridge(line, OUT, OFFER, http, "tok", media=room, recordings=recordings, outgoing=True)  # type: ignore[arg-type]
    return room, line, controller, recordings, bridge


async def test_a_number_is_dialled_once_answered_in_the_room_and_recorded_from_its_answer(out):
    room, line, controller, recordings, bridge = out
    running = asyncio.create_task(bridge.run())
    await until(lambda: room.sent)
    await asyncio.sleep(0.05)
    assert not line.dialled  # nobody in the room yet

    room.present.set()
    await until(lambda: line.dialled)
    assert line.dialled == ["+447700900123"] and not line.answered
    line.phone.send(bytes([5]) * FRAME_BYTES)  # the ringing there is heard in the room, not recorded
    await until(lambda: bytes([5]) * FRAME_BYTES in room.sent)

    line.picked_up.set()
    await asyncio.sleep(0.05)
    line.phone.send(bytes([6]) * FRAME_BYTES)
    await until(lambda: bytes([6]) * FRAME_BYTES in room.sent)
    line.over.set()  # whoever was called hung up
    outcome = await asyncio.wait_for(running, 5)
    assert outcome.startswith("carried, 0:0") and not line.hung_up and room.left
    caller, _, _ = recordings.saved[0]
    assert caller == bytes([6]) * FRAME_BYTES
    assert controller.ended == [{"reason": "hangup", "recording": {"id": "r1", "seconds": 0, "expires_at": 1}}]


async def test_nobody_answering_in_the_room_dials_nothing(out):
    room, line, controller, recordings, bridge = out
    controller.state = "ended"
    assert await asyncio.wait_for(bridge.run(), 5) == "not answered there, so not dialled"
    assert not line.dialled and not controller.ended and room.left


async def test_a_number_that_does_not_answer_ends_the_other_call_unanswered(out):
    room, line, controller, recordings, bridge = out
    room.present.set()
    running = asyncio.create_task(bridge.run())
    await until(lambda: line.dialled)
    await asyncio.sleep(0.05)
    line.over.set()  # busy, or rang out
    assert await asyncio.wait_for(running, 5) == "the number did not answer"
    assert controller.ended == [{"reason": "unanswered"}] and not recordings.saved and not line.hung_up


async def test_leaving_the_room_before_the_number_answers_hangs_up_the_phone(out):
    room, line, controller, recordings, bridge = out
    room.present.set()
    running = asyncio.create_task(bridge.run())
    await until(lambda: line.dialled)
    room.present.clear()
    room.gone.set()
    assert await asyncio.wait_for(running, 5) == "given up there before the number answered"
    assert line.hung_up == ["/hfp/dev/voicecall02"] and controller.ended == [{"reason": "unanswered"}]


async def test_a_phone_that_will_not_dial_ends_the_other_call_failed(out):
    room, line, controller, recordings, bridge = out
    line.refuse = ValueError("the phone is not connected for calls")
    room.present.set()
    outcome = await asyncio.wait_for(bridge.run(), 5)
    assert outcome == "the phone would not dial: the phone is not connected for calls"
    assert controller.ended == [{"reason": "failed"}] and room.left


async def test_audio_the_phone_refuses_while_the_call_is_set_up_does_not_stop_the_room_reaching_it(out, monkeypatch):
    room, line, controller, recordings, bridge = out
    import errno

    real = os.write
    refused = 3

    def write(fd: int, data: bytes) -> int:
        nonlocal refused
        if refused:
            refused -= 1
            raise OSError(errno.EIO, "Input/output error")
        return real(fd, data)

    monkeypatch.setattr(bridge_module.os, "write", write)
    room.present.set()
    running = asyncio.create_task(bridge.run())
    await until(lambda: line.dialled)
    line.phone.send(bytes([5]) * 60)  # the link's own packets: 60 bytes
    await until(lambda: bridge._packet == 60)
    for _ in range(3):
        room.voice.put_nowait(bytes([7]) * 60)  # refused, all three
    await until(lambda: bridge.stats["refused"] == 3)
    line.picked_up.set()
    await asyncio.sleep(0.05)
    room.voice.put_nowait(bytes([8]) * 60)
    line.phone.setblocking(False)

    def heard() -> bool:
        try:
            return line.phone.recv(1024) == bytes([8]) * 60
        except BlockingIOError:
            return False

    await until(heard)
    line.over.set()
    await asyncio.wait_for(running, 5)
    _, answerer, _ = recordings.saved[0]
    assert answerer == bytes([8]) * 60 and bridge.stats | {"behind": 0} == {"frames": 4, "written": 1, "behind": 0, "refused": 3}


# ── what comes from a LiveKit room ───────────────────────────────────────────


class Publication:
    def __init__(self, media: Any) -> None:
        self.media, self.asked = media, []

    def set_subscribed(self, subscribed: bool) -> None:
        self.asked.append(subscribed)


async def test_the_rooms_audio_follows_a_track_replaced_and_one_that_brings_nothing_is_subscribed_to_again(monkeypatch):
    from livekit import rtc

    streams: dict[Any, asyncio.Queue[Any]] = {}

    class Stream:
        def __init__(self, track: Any) -> None:
            self.queue = streams.setdefault(track, asyncio.Queue())

        @classmethod
        def from_track(cls, *, track: Any, **_: Any) -> Stream:
            return cls(track)

        async def __anext__(self) -> Any:
            item = await self.queue.get()
            if item is None:
                raise StopAsyncIteration
            return type("Event", (), {"frame": type("Frame", (), {"data": memoryview(item)})()})()

        async def aclose(self) -> None:
            return None

    class Track:
        kind = rtc.TrackKind.KIND_AUDIO

    monkeypatch.setattr(rtc, "AudioStream", Stream)
    monkeypatch.setattr(bridge_module, "NO_AUDIO_SECONDS", 0.05)
    media = bridge_module.LiveKitMedia()
    frames = media.received()
    first, second, third = Track(), Track(), Track()
    publication = Publication(media)
    media._on_track(first, publication)
    streams.setdefault(first, asyncio.Queue()).put_nowait(b"a1")
    assert await asyncio.wait_for(anext(frames), 1) == b"a1"

    pending = asyncio.ensure_future(anext(frames))
    await asyncio.sleep(0.01)
    media._on_track(second, publication)  # published again: the old track brings nothing more
    streams.setdefault(second, asyncio.Queue()).put_nowait(b"b1")
    assert await asyncio.wait_for(pending, 1) == b"b1"

    media._off_track(second)
    pending = asyncio.ensure_future(anext(frames))
    await asyncio.sleep(0.01)
    media._on_track(third, publication)  # nothing comes from it: subscribed to again
    await until(lambda: publication.asked == [False, True])
    streams[third].put_nowait(b"c1")
    assert await asyncio.wait_for(pending, 5) == b"c1"  # up to a second passes before the same track is read again
    await frames.aclose()
