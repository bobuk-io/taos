"""Two bots call each other through a real broker and a real LiveKit server, with frame
encryption on: a bot that signs its own requests and a server-trusted one, each placing a call and
answering one. Each side must hear the tone the other plays, and a third participant that joins
the room without the key must not.

Then a bot calls a call agent (tao_bot/call_agent.py) that runs on fakes (scripted STT, tones for
speech, the energy VAD), once for an agent that signs its own requests and once for a
server-trusted one: the caller hears the greeting, opens the agent's data packets, gets its
artifact as an ``in_call`` message, talks over its long sentence and hears it stop, and after
hanging up gets the summary that names the artifact. A participant without the call key opens
none of the packets.

Skipped unless the ``livekit`` package (``uv sync --extra calls``), a ``livekit-server`` binary and
a build of the broker beside this library (``cd ../Server && cargo build --release``) are all
there."""

from __future__ import annotations

import asyncio
import base64
import hashlib
import hmac
import json
import os
import shutil
import socket
import subprocess
import tempfile
import time
import unittest
import urllib.request
from collections.abc import AsyncIterator
from contextlib import suppress
from pathlib import Path
from typing import Any

from tao_bot import Bot, Call, CallEnded, CallRecord, Chat
from tao_bot.app import Attachment, message_plaintext
from tao_bot.call_agent import (
    Artifact,
    CallAgent,
    CallAgentSettings,
    CallTranscript,
    CallTurn,
    EnergyVAD,
    ScriptedSTT,
    ToneTTS,
)
from tao_bot.calls import CallDataError, new_call_key, open_call_data

try:
    import numpy as np
    from livekit import rtc
except ImportError:  # pragma: no cover - the calls extra is optional
    rtc = None

SERVER_DIR = Path(__file__).resolve().parents[2] / "Server"
LIVEKIT_SERVER = shutil.which("livekit-server") or "/opt/homebrew/bin/livekit-server"
# Ports other work on this machine uses.
RESERVED_PORTS = {1033, 1053, 7880, 7881, 7882}
AVATAR = Path(__file__).resolve().parents[1] / "assets" / "echo-ear-avatar.png"
LIVEKIT_KEY = "devkey"
LIVEKIT_SECRET = "a-livekit-secret-of-at-least-32-bytes"
ADMIN_TOKEN = "calls-e2e-admin-token-0123456789abcdef"


BROKER_MISSING = "needs a build of the broker (cd ../Server && cargo build --release)"


def broker_command() -> list[str] | None:
    """The broker's binary as ``cargo build`` left it in ``../Server/target`` — the newer of the
    release and debug builds — or the one ``TAO_BROKER_BINARY`` names; None when there is none. The
    tests never build it themselves."""
    named = os.environ.get("TAO_BROKER_BINARY")
    candidates = (
        [Path(named)]
        if named
        else [SERVER_DIR / "target" / profile / "tao-silence-server" for profile in ("release", "debug")]
    )
    built = [path for path in candidates if path.is_file() and os.access(path, os.X_OK)]
    if not built:
        return None
    return [str(max(built, key=lambda path: path.stat().st_mtime))]


def missing() -> str | None:
    if rtc is None:
        return "needs the livekit package (uv sync --extra calls)"
    if not os.access(LIVEKIT_SERVER, os.X_OK):
        return "needs a livekit-server binary"
    if broker_command() is None:
        return BROKER_MISSING
    return None


def free_ports(count: int) -> list[int]:
    """``count`` distinct local ports that are free for both TCP and UDP right now."""
    held: list[socket.socket] = []
    ports: list[int] = []
    try:
        while len(ports) < count:
            tcp = socket.socket()
            tcp.bind(("127.0.0.1", 0))
            held.append(tcp)
            port = int(tcp.getsockname()[1])
            udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            try:
                udp.bind(("127.0.0.1", port))
            except OSError:
                udp.close()
                continue
            held.append(udp)
            if port not in RESERVED_PORTS:
                ports.append(port)
    finally:
        for listener in held:
            listener.close()
    return ports


def wait_for_port(port: int, process: subprocess.Popen[bytes], seconds: float = 30.0) -> None:
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if process.poll() is not None:
            raise RuntimeError(f"process exited with {process.returncode}")
        with suppress(OSError):
            socket.create_connection(("127.0.0.1", port), 0.2).close()
            return
        time.sleep(0.1)
    raise TimeoutError(f"nothing listens on {port}")


def b64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def eavesdropper_token(room: str) -> str:
    """A LiveKit token for the call's room that nobody in the call gave out: what an operator of
    the media server could mint."""
    now = int(time.time())
    header = b64url(json.dumps({"alg": "HS256", "typ": "JWT"}).encode())
    claims = b64url(
        json.dumps(
            {
                "iss": LIVEKIT_KEY,
                "sub": "eavesdropper",
                "nbf": now - 5,
                "exp": now + 600,
                "video": {"room": room, "roomJoin": True, "canSubscribe": True},
            }
        ).encode()
    )
    signature = hmac.new(
        LIVEKIT_SECRET.encode(), f"{header}.{claims}".encode(), hashlib.sha256
    ).digest()
    return f"{header}.{claims}.{b64url(signature)}"


def tone_share(samples: Any, frequency: float) -> float:
    """The share of the signal's power within 15 Hz of ``frequency``."""
    signal = samples.astype(np.float64)
    signal -= signal.mean()
    spectrum = np.abs(np.fft.rfft(signal * np.hanning(len(signal)))) ** 2
    frequencies = np.fft.rfftfreq(len(signal), 1 / 48_000)
    band = (frequencies > frequency - 15) & (frequencies < frequency + 15)
    return float(spectrum[band].sum() / max(spectrum.sum(), 1e-9))


def rms(samples: Any) -> float:
    return float(np.sqrt(np.mean(samples.astype(np.float64) ** 2)))


async def heard(frames: AsyncIterator[Any], seconds: float = 1.0) -> Any:
    """``seconds`` of audio from ``frames``, from the first frame that is not silence."""
    collected: list[Any] = []
    wanted = int(48_000 * seconds)
    async for frame in frames:
        samples = np.frombuffer(bytes(frame.data), dtype=np.int16)
        if not collected and rms(samples) < 300:
            continue
        collected.append(samples)
        if sum(len(chunk) for chunk in collected) >= wanted:
            break
    return np.concatenate(collected) if collected else np.zeros(0, dtype=np.int16)


async def tone(call: Call, frequency: float, seconds: float) -> None:
    with suppress(CallEnded):
        await call.play_tone(frequency, seconds)


async def eavesdrop(url: str, room_name: str, seconds: float = 1.0) -> Any:
    room = rtc.Room()
    tracks: asyncio.Queue[Any] = asyncio.Queue()
    room.on(
        "track_subscribed",
        lambda track, publication, participant: tracks.put_nowait(track)
        if track.kind == rtc.TrackKind.KIND_AUDIO
        else None,
    )
    await room.connect(url, eavesdropper_token(room_name), rtc.RoomOptions(auto_subscribe=True))
    try:
        track = await asyncio.wait_for(tracks.get(), 10)
        stream = rtc.AudioStream.from_track(track=track, sample_rate=48_000, num_channels=1)

        async def frames() -> AsyncIterator[Any]:
            async for event in stream:
                yield event.frame

        try:
            return await asyncio.wait_for(heard(frames(), seconds), 10)
        finally:
            await stream.aclose()
    finally:
        await room.disconnect()


async def eavesdrop_data(url: str, room_name: str, packets: list[bytes], stop: asyncio.Event) -> None:
    """Sit in the call's room, without the key, and keep every data packet that reaches it."""
    room = rtc.Room()
    room.on("data_received", lambda packet: packets.append(bytes(packet.data)))
    await room.connect(url, eavesdropper_token(room_name), rtc.RoomOptions(auto_subscribe=True))
    try:
        await stop.wait()
    finally:
        await room.disconnect()


def call_agent() -> CallAgent:
    """The agent the e2e test calls: it greets with 523 Hz, shows an image and speaks a long
    660 Hz sentence on the first turn, a short 440 Hz one after, and sums the call up."""

    async def greeting(call: Call) -> str:
        return "Hello at 523 Hz for 0.6 s."

    async def reply(turn: CallTurn) -> AsyncIterator[Any]:
        if turn.text == "show me":
            yield Artifact(
                "**Route**",
                (Attachment(kind="image", filename="route.png", mime_type="image/png",
                            data=AVATAR.read_bytes()),),
            )
            yield "A long one at 660 Hz for 8 s."
        else:
            yield "Bye at 440 Hz for 0.5 s."

    async def summarize(transcript: CallTranscript) -> str:
        return f"**Call summary**\n- {len(transcript.lines)} lines, {len(transcript.artifacts)} shown"

    return CallAgent(
        stt=ScriptedSTT(["show me", "thanks"], sample_rate=16_000),
        reply=reply,
        tts=ToneTTS(sample_rate=24_000),
        vad=EnergyVAD,
        greeting=greeting,
        summarize=summarize,
        settings=CallAgentSettings(),
    )


class Listener:
    """Everything the caller hears, frame by frame, with the time it arrived."""

    def __init__(self, call: Call) -> None:
        self.frames: list[tuple[float, Any]] = []
        self.task = asyncio.create_task(self._run(call))

    async def _run(self, call: Call) -> None:
        async for frame in call.audio():
            self.frames.append((time.monotonic(), np.frombuffer(bytes(frame.data), dtype=np.int16)))

    def since(self, moment: float) -> list[tuple[float, Any]]:
        return [(at, samples) for at, samples in self.frames if at >= moment]

    def loud_since(self, moment: float, frequency: float) -> Any:
        """The audio after ``moment`` from its first loud frame, joined."""
        frames = [samples for _, samples in self.since(moment)]
        start = next((i for i, samples in enumerate(frames) if rms(samples) > 1000), None)
        return np.concatenate(frames[start : start + 30]) if start is not None else np.zeros(0)

    def silent_after(self, moment: float, frames: int = 5) -> float | None:
        """When the sound went quiet for good after ``moment``: the first of ``frames`` quiet frames
        in a row."""
        run_start, run = None, 0
        for at, samples in self.since(moment):
            if rms(samples) < 300:
                run_start = at if run == 0 else run_start
                run += 1
                if run >= frames:
                    return run_start
            else:
                run = 0
        return None


@unittest.skipIf(missing() is not None, missing() or "")
class CallsEndToEndTests(unittest.TestCase):
    processes: list[subprocess.Popen[bytes]]
    logs: list[Any]
    base_url: str
    livekit_url: str

    @classmethod
    def setUpClass(cls) -> None:
        cls.workdir = tempfile.TemporaryDirectory(prefix="tao-calls-e2e-")
        workdir = Path(cls.workdir.name)
        cls.processes = []
        cls.logs = []
        livekit_log = (workdir / "livekit.log").open("wb")
        cls.logs.append(livekit_log)
        # A port that was free a moment ago can be taken by the time the server binds it: try
        # fresh ones a few times.
        for attempt in range(3):
            livekit_port, tcp_port, udp_port, broker_port = free_ports(4)
            # Without STUN servers of its own livekit-server hands every client public ones by name,
            # and the client's WebRTC looks the names up again for every room and network
            # interface: hundreds of lookups in one test. When the machine's DNS is slow they pile
            # up in the native library: joins time out, audio comes late, and both crash reports
            # of this test's segfaults show dozens of them stuck. An address needs no lookup.
            config = (
                f"port: {livekit_port}\n"
                f"rtc:\n  tcp_port: {tcp_port}\n  udp_port: {udp_port}\n"
                f"  use_external_ip: false\n"
                f"  stun_servers: ['127.0.0.1:{udp_port}']\n"
                f"keys:\n  {LIVEKIT_KEY}: {LIVEKIT_SECRET}\n"
            )
            livekit = subprocess.Popen(
                [LIVEKIT_SERVER, "--dev", "--bind", "127.0.0.1", "--node-ip", "127.0.0.1",
                 "--config-body", config],
                stdout=livekit_log,
                stderr=subprocess.STDOUT,
            )
            try:
                wait_for_port(livekit_port, livekit)
                break
            except (RuntimeError, TimeoutError):
                livekit.kill()
                livekit.wait(5)
                if attempt == 2:
                    cls.tearDownClass()
                    raise
        cls.processes.append(livekit)
        cls.livekit_url = f"ws://127.0.0.1:{livekit_port}"
        environment = {key: value for key, value in os.environ.items() if not key.startswith("TAO_")}
        environment.update(
            TAO_BIND=f"127.0.0.1:{broker_port}",
            TAO_DB=str(workdir / "broker.sqlite3"),
            TAO_FILE_DIRECTORY=str(workdir / "files"),
            TAO_ADMIN_TOKEN=ADMIN_TOKEN,
            TAO_BOT_MASTER_KEY=b64url(os.urandom(32)),
            TAO_LIVEKIT_URL=cls.livekit_url,
            TAO_LIVEKIT_API_KEY=LIVEKIT_KEY,
            TAO_LIVEKIT_API_SECRET=LIVEKIT_SECRET,
        )
        broker_log = (workdir / "broker.log").open("wb")
        cls.logs.append(broker_log)
        command = broker_command()
        assert command is not None
        broker = subprocess.Popen(
            command, env=environment, cwd=workdir, stdout=broker_log, stderr=subprocess.STDOUT
        )
        cls.processes.append(broker)
        cls.base_url = f"http://127.0.0.1:{broker_port}"
        try:
            wait_for_port(broker_port, broker, seconds=60)
        except Exception:
            cls.tearDownClass()
            raise

    @classmethod
    def tearDownClass(cls) -> None:
        for process in cls.processes:
            process.terminate()
        for process in cls.processes:
            try:
                process.wait(10)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait(5)
        cls.processes = []
        for log in cls.logs:
            log.close()
        cls.workdir.cleanup()

    def admin(self, path: str, payload: dict[str, Any]) -> dict[str, Any]:
        request = urllib.request.Request(
            f"{self.base_url}{path}",
            data=json.dumps(payload).encode(),
            method="POST",
            headers={"content-type": "application/json", "x-tao-admin-token": ADMIN_TOKEN},
        )
        with urllib.request.urlopen(request, timeout=10) as response:
            return json.loads(response.read())

    def test_two_bots_call_each_other_and_hear_each_other(self) -> None:
        info = json.loads(urllib.request.urlopen(f"{self.base_url}/v1/server-info").read())
        self.assertIn("calls", info["capabilities"])
        provisioned = self.admin("/v1/bot-api/bots", {"display_name": "Token Bot"})
        asyncio.run(self.exercise(provisioned))

    async def exercise(self, provisioned: dict[str, Any]) -> None:
        workdir = Path(self.workdir.name)
        signed = Bot(
            base_url=self.base_url,
            device_id="signed-bot-device",
            label="Signed Bot",
            state_file=str(workdir / "signed.json"),
            poll_interval=0.2,
            admin_token=ADMIN_TOKEN,
        )
        trusted = Bot(
            base_url=self.base_url,
            label="Token Bot",
            state_file=str(workdir / "token.json"),
            token=provisioned["token"],
            long_poll_wait=1.0,
        )
        loop = asyncio.get_running_loop()
        records: dict[str, asyncio.Queue[CallRecord]] = {"signed": asyncio.Queue(), "token": asyncio.Queue()}
        for name, bot in (("signed", signed), ("token", trusted)):
            bot._parsed_args = True  # unittest's argv is not the bot's

            def keep_record(chat: Chat, record: CallRecord, queue: Any = records[name]) -> None:
                queue.put_nowait(record)

            bot.call_record(keep_record)
            bot.message(lambda chat: None)
        tasks = [asyncio.create_task(signed.run_async()), asyncio.create_task(trusted.run_async())]
        try:
            for bot in (signed, trusted):
                await asyncio.wait_for(bot.wait_ready(), 30)
            signed_manager, trusted_manager = signed._calls, trusted._calls
            assert signed_manager is not None and trusted_manager is not None
            self.assertTrue(signed_manager.started and trusted_manager.started)
            signed_id = signed_manager.transport.account_id
            trusted_id = trusted_manager.transport.account_id
            self.assertEqual(trusted_id, provisioned["account_id"])
            # Adding a server-trusted bot is accepted at once.
            accepted = await signed_manager.transport.client.request_subscription(trusted_id)  # type: ignore[attr-defined]
            self.assertEqual(accepted["state"], "accepted")

            await self.signed_calls_trusted(signed, trusted, records["token"], loop)
            await self.trusted_calls_signed(signed, trusted, records["signed"], signed_id)
            await self.rings_back_on_call_me(signed, trusted, records["token"], loop)
            await self.rings_back_on_call_me(trusted, signed, records["signed"], loop)
        finally:
            for task in tasks:
                task.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)

    async def signed_calls_trusted(
        self, signed: Bot, trusted: Bot, records: asyncio.Queue[CallRecord], loop: Any
    ) -> None:
        """The signed bot rings the server-trusted one, which answers with a 440 Hz tone and
        listens; the caller plays 660 Hz, listens, and hangs up."""
        heard_by_callee: asyncio.Future[Any] = loop.create_future()

        @trusted.call
        async def answer_with_a_tone(call: Call) -> None:
            await call.answer()
            player = asyncio.create_task(tone(call, 440.0, 6.0))
            try:
                heard_by_callee.set_result(await heard(call.audio()))
                await call.wait_ended()
            finally:
                player.cancel()

        trusted_id = trusted._calls.transport.account_id  # type: ignore[union-attr]
        call = await asyncio.wait_for(signed.place_call(trusted_id), 30)
        self.assertTrue(call.answered, call.outcome)
        assert call.room is not None
        self.assertTrue(call.room.e2ee_manager.enabled)
        player = asyncio.create_task(tone(call, 660.0, 6.0))
        eavesdropper = asyncio.create_task(eavesdrop(self.livekit_url, f"call-{call.call_id}"))
        try:
            by_caller = await asyncio.wait_for(heard(call.audio()), 15)
            by_callee = await asyncio.wait_for(heard_by_callee, 15)
            by_eavesdropper = await eavesdropper
        finally:
            player.cancel()
        await call.hangup()

        # Both sides publish a microphone track: each reads the other's as on.
        self.assertEqual(call.peer_microphone, "on")
        self.assertGreater(rms(by_caller), 1000)
        self.assertGreater(tone_share(by_caller, 440.0), 0.5)
        self.assertGreater(rms(by_callee), 1000)
        self.assertGreater(tone_share(by_callee, 660.0), 0.5)
        # Without the key the frames decode to loud noise whose peaks fall anywhere, never to
        # either tone (the peers above hear over 90% of the power at theirs).
        self.assertLess(tone_share(by_eavesdropper, 440.0), 0.3)
        self.assertLess(tone_share(by_eavesdropper, 660.0), 0.3)
        self.assertEqual(call.outcome, "answered")
        self.assertGreater(call.duration_ms or 0, 0)
        record = await asyncio.wait_for(records.get(), 15)
        self.assertEqual(record.call_id, call.call_id)
        self.assertEqual(record.outcome, "answered")
        self.assertEqual(record.duration_ms, call.duration_ms)

    async def trusted_calls_signed(
        self, signed: Bot, trusted: Bot, records: asyncio.Queue[CallRecord], signed_id: str
    ) -> None:
        """The server-trusted bot rings the signed one, which answers and echoes; the caller hears
        its own 440 Hz tone come back and hangs up."""

        @signed.call
        async def echo(call: Call) -> None:
            await call.answer()
            async for frame in call.audio():
                await call.play_frame(frame)

        call = await asyncio.wait_for(trusted.place_call(signed_id), 30)
        self.assertTrue(call.answered, call.outcome)
        assert call.room is not None
        self.assertTrue(call.room.e2ee_manager.enabled)
        player = asyncio.create_task(tone(call, 440.0, 6.0))
        try:
            echoed = await asyncio.wait_for(heard(call.audio()), 15)
        finally:
            player.cancel()
        await call.hangup()
        self.assertGreater(rms(echoed), 1000)
        self.assertGreater(tone_share(echoed, 440.0), 0.5)
        record = await asyncio.wait_for(records.get(), 15)
        self.assertEqual((record.call_id, record.outcome), (call.call_id, "answered"))
        # The signed bot's call ended with the caller's hangup.
        await asyncio.wait_for(self.until(lambda: not signed.calls), 10)

    async def rings_back_on_call_me(
        self, caller: Bot, callee: Bot, records: asyncio.Queue[CallRecord], loop: Any
    ) -> None:
        """The demo bot's own handlers: ``callee`` writes "call me", ``caller`` rings it back from
        its message handler (``await chat.call()``) and plays a tune; the callee hears its first
        note, then the hangup and the record."""
        from tao_bot.call_echo import ring_back

        heard_by_callee: asyncio.Future[Any] = loop.create_future()

        @callee.call
        async def listen(call: Call) -> None:
            await call.answer()
            heard_by_callee.set_result(await heard(call.audio(), 0.2))
            await call.wait_ended()

        caller.message(ring_back)
        caller_manager, callee_manager = caller._calls, callee._calls
        assert caller_manager is not None and callee_manager is not None
        caller_id = caller_manager.transport.account_id
        transport: Any = callee_manager.transport
        if callee.token:
            await transport.client.send(caller_id, message_plaintext("call me"))
        else:
            account = await transport.client.account_public(caller_id)
            await transport.client.send_message(
                transport.keys.message_envelope(
                    sender_device_id=transport.device_id,
                    recipient_account_id=caller_id,
                    recipient_encryption_public_key=account["encryption_public_key"],
                    plaintext=message_plaintext("call me"),
                )
            )
        first_note = await asyncio.wait_for(heard_by_callee, 30)
        self.assertGreater(tone_share(first_note, 523.25), 0.5)
        record = await asyncio.wait_for(records.get(), 15)
        self.assertEqual(record.outcome, "answered")
        self.assertGreater(record.duration_ms or 0, 0)

    def test_a_bot_talks_to_a_call_agent_and_gets_its_artifacts_and_summary(self) -> None:
        provisioned = [self.admin("/v1/bot-api/bots", {"display_name": f"Token {name}"}) for name in ("agent", "caller")]
        asyncio.run(self.talk_to_agents(*provisioned))

    async def talk_to_agents(self, token_agent: dict[str, Any], token_caller: dict[str, Any]) -> None:
        workdir = Path(self.workdir.name)

        def signed(name: str) -> Bot:
            return Bot(base_url=self.base_url, device_id=f"{name}-device", label=name,
                       state_file=str(workdir / f"{name}.json"), poll_interval=0.2,
                       admin_token=ADMIN_TOKEN)

        def trusted(name: str, provisioned: dict[str, Any]) -> Bot:
            return Bot(base_url=self.base_url, label=name, state_file=str(workdir / f"{name}.json"),
                       token=provisioned["token"], long_poll_wait=1.0)

        bots = {
            "signed agent": signed("signed-agent"),
            "token caller": trusted("token-caller", token_caller),
            "token agent": trusted("token-agent", token_agent),
            "signed caller": signed("signed-caller"),
        }
        inboxes: dict[str, asyncio.Queue[Chat]] = {}
        for name, bot in bots.items():
            bot._parsed_args = True
            if name.endswith("agent"):
                bot.call(call_agent(), max_calls=2)
            inboxes[name] = asyncio.Queue()
            bot.message(lambda chat, inbox=inboxes[name]: inbox.put_nowait(chat))
        tasks = [asyncio.create_task(bot.run_async()) for bot in bots.values()]
        try:
            for bot in bots.values():
                await asyncio.wait_for(bot.wait_ready(), 30)
                assert bot._calls is not None and bot._calls.started
            ids = {name: bot._calls.transport.account_id for name, bot in bots.items()}  # type: ignore[union-attr]
            # Each pair shares an accepted subscription: a signed bot adds the token bot.
            for signed_name, token_name in (("signed agent", "token caller"), ("signed caller", "token agent")):
                client = bots[signed_name]._calls.transport.client  # type: ignore[union-attr]
                self.assertEqual((await client.request_subscription(ids[token_name]))["state"], "accepted")
            # Only the bots with an agent say they take calls.
            reader = bots["signed caller"]._calls.transport.client  # type: ignore[union-attr]
            for name in bots:
                account = await reader.account_public(ids[name])
                self.assertEqual(account.get("accepts_calls"), True if name.endswith("agent") else None, name)

            await self.call_the_agent(bots["token caller"], ids["signed agent"], inboxes["token caller"])
            await self.call_the_agent(bots["signed caller"], ids["token agent"], inboxes["signed caller"])
        finally:
            for task in tasks:
                task.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)

    async def call_the_agent(self, caller: Bot, agent_id: str, inbox: asyncio.Queue[Chat]) -> None:
        call = await asyncio.wait_for(caller.place_call(agent_id), 30)
        self.assertTrue(call.answered, call.outcome)
        assert call.room is not None and call.key is not None
        raw: list[bytes] = []
        call.room.on("data_received", lambda packet: raw.append(bytes(packet.data)))
        overheard: list[bytes] = []
        stop_eavesdropping = asyncio.Event()
        eavesdropper = asyncio.create_task(
            eavesdrop_data(self.livekit_url, f"call-{call.call_id}", overheard, stop_eavesdropping)
        )
        packets: list[dict[str, Any]] = []

        async def read_packets() -> None:
            async for packet in call.data():
                packets.append(packet)

        reader = asyncio.create_task(read_packets())
        listener = Listener(call)
        started = time.monotonic()

        def seen(kind: str, **fields: Any) -> bool:
            return any(p["type"] == kind and all(p.get(k) == v for k, v in fields.items()) for p in packets)

        def now_in(state: str, turn: int) -> bool:
            """The agent's latest state is ``state`` of ``turn``, after it spoke in that turn."""
            states = [(p["state"], p["turn"]) for p in packets if p["type"] == "state"]
            return states[-1:] == [(state, turn)] and ("speaking", turn) in states

        try:
            # The greeting: hello, speaking, its caption, and a 523 Hz tone.
            await asyncio.wait_for(self.until(lambda: now_in("listening", 0)), 15)
            self.assertTrue(seen("caption", role="agent", turn=0, text="Hello at 523 Hz for 0.6 s."))
            self.assertEqual(packets[0]["type"], "hello")
            self.assertIn("interrupt", packets[0]["features"])
            self.assertGreater(tone_share(listener.loud_since(started, 523.25), 523.0), 0.5)

            # The caller says something (a 300 Hz burst, then silence): the agent hears "show me",
            # shows the image and starts its long sentence.
            await tone(call, 300.0, 0.8)
            await call.play_pcm(b"\0" * 96_000)
            await asyncio.wait_for(self.until(lambda: seen("state", state="speaking", turn=1)), 15)
            self.assertTrue(seen("caption", role="user", turn=1, text="show me"))
            self.assertTrue(seen("state", state="thinking", turn=1))
            artifact = await asyncio.wait_for(inbox.get(), 15)
            self.assertEqual(artifact.in_call, call.call_id)
            self.assertEqual(artifact.text, "**Route**")
            self.assertEqual(artifact.attachments[0].filename, "route.png")
            speaking = time.monotonic()
            await asyncio.sleep(1.0)
            self.assertGreater(tone_share(listener.loud_since(speaking, 660.0), 660.0), 0.5)

            # Talking over it: the agent goes quiet within 600 ms and says it was cut off.
            over = time.monotonic()
            talk = asyncio.create_task(tone(call, 300.0, 1.0))
            await asyncio.wait_for(self.until(lambda: seen("caption", role="agent", turn=1, interrupted=True)), 10)
            await talk
            silent = listener.silent_after(over)
            self.assertIsNotNone(silent)
            assert silent is not None
            print(f"cut heard after {silent - over:.3f} s", flush=True)
            self.assertLess(silent - over, 0.6)
            await call.play_pcm(b"\0" * 96_000)
            # What was said over it is the next turn.
            await asyncio.wait_for(self.until(lambda: seen("caption", role="user", turn=2, text="thanks")), 15)
            await asyncio.wait_for(self.until(lambda: now_in("listening", 2)), 15)
        finally:
            await call.hangup()
            listener.task.cancel()
            reader.cancel()
            stop_eavesdropping.set()
            await asyncio.gather(listener.task, reader, eavesdropper, return_exceptions=True)

        # The summary names the artifact.
        summary = await asyncio.wait_for(inbox.get(), 30)
        assert summary.call_summary is not None
        self.assertEqual(summary.call_summary.call_id, call.call_id)
        self.assertEqual(summary.call_summary.artifacts, (artifact.client_message_id,))
        self.assertEqual(summary.call_summary.duration_ms, call.duration_ms)
        self.assertTrue(summary.text.startswith("**Call summary**"))
        # Every packet opens with the call key, and none opens without it: not the ones the
        # caller got, and not any that reached the participant without the key (the SFU passes a
        # packet only to the identity it is addressed to, so usually there are none).
        self.assertGreaterEqual(len(raw), 8)
        agent_identity = call.peer_identity
        assert agent_identity is not None and agent_identity.startswith(f"{agent_id}:")
        wrong_key = new_call_key()
        for packet in raw:
            open_call_data(call.key, call.call_id, agent_identity, packet)
        for packet in raw + overheard:
            self.assertNotIn(b"caption", packet)
            with self.assertRaises(CallDataError):
                open_call_data(wrong_key, call.call_id, agent_identity, packet)

    @staticmethod
    async def until(condition: Any) -> None:
        while not condition():
            await asyncio.sleep(0.05)


if __name__ == "__main__":
    unittest.main()
