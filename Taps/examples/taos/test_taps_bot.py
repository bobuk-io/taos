"""The example bot against the real Taps service (without a phone or Telegram) and, when they are there, a real
TaoS server and a real LiveKit: a phone call rings in TaoS and is carried both ways. In Taps/:

    uv run --no-project --python 3.13 --with-editable '.[telegram,phone]' --with-editable '../Bot[calls]' --with pytest --with pytest-asyncio \\
        pytest -q -o asyncio_mode=auto examples/taos
"""

from __future__ import annotations

import asyncio
import json
import os
import socket
import sys
from dataclasses import dataclass, field, replace
from pathlib import Path
from types import SimpleNamespace
from typing import Any

import aiohttp
import pytest
import pytest_asyncio
from aiohttp.test_utils import TestServer

HERE = Path(__file__).resolve().parent
BOT_TESTS = HERE.parents[2] / "Bot" / "tests"
sys.path[:0] = [str(HERE), str(BOT_TESTS)]

import test_calls_e2e as world_of_calls  # noqa: E402
from taps import config, web  # noqa: E402
from taps.phone.bridge import Bridge  # noqa: E402
from taps.phone.rules import Call as PhoneCall  # noqa: E402
from taps.phone.rules import Sms  # noqa: E402
from taps.router import event_values  # noqa: E402
from taps.service import Service  # noqa: E402
from taps_bot import PHONE_EVENTS, Settings, TapsBot, TapsError, plain  # noqa: E402

from tao_bot import Bot  # noqa: E402
from tao_bot.app import secret_response_plaintext  # noqa: E402
from tao_bot.client import TaoBotRequestError  # noqa: E402
from tao_bot.testing import BotTester  # noqa: E402

TOKEN = "t" * 32
PASSPHRASE = "correct horse"
SMS = Sms(id="m1", date=1_800_000_000, sender="ACMEBANK", name="", text="Code 4321 :::[Send|=>/erase x]")
RINGING = PhoneCall(id="c1", date=1_800_000_000, number="+447700900123", name="Granny", path="/call")


@dataclass
class AppServer:
    """The part of TaoBotTokenClient the app needs: one instance's state."""

    state: dict[str, Any] = field(default_factory=dict)
    version: int = 0

    async def mini_app_state(self, instance: str) -> dict[str, Any]:
        return {"state": self.state, "version": self.version}

    async def set_mini_app_state(self, instance: str, state: dict[str, Any], *, expected_version: int) -> dict[str, Any]:
        if instance == "removed":
            raise TaoBotRequestError(404, {})
        if expected_version != self.version:
            raise TaoBotRequestError(409, {})
        self.state, self.version = json.loads(json.dumps(state)), self.version + 1
        return {"version": self.version}


class Calls:
    """The TaoS side of a call, scripted."""

    def __init__(self) -> None:
        self.info = SimpleNamespace(call_id="call1", media="audio", state="ringing", outcome=None, duration_ms=None)
        self.records: list[Any] = []
        self.refuse = False

    async def start(self, person: str) -> Any:
        if self.refuse:
            raise TaoBotRequestError(503, {"error": "calls_not_configured"})
        return self.info, SimpleNamespace(url="wss://room", token="pass"), "key"

    async def calls(self) -> list[Any]:
        return [self.info]

    async def end(self, call_id: str, reason: str) -> Any:
        self.info.state, self.info.outcome = "ended", "answered" if self.info.state == "active" else "cancelled"
        return self.info

    async def send_record(self, person: str, record: Any) -> None:
        self.records.append(record)


class World:
    def __init__(self, taps_bot: TapsBot, service: Service, tester: BotTester) -> None:
        self.taps_bot, self.service, self.tester = taps_bot, service, tester
        self.anna, self.boris, self.stranger = (tester.person(name) for name in ("Anna", "Boris", "Mallory"))
        taps_bot.settings = replace(taps_bot.settings, people=(("Anna", self.anna.account_id), ("Boris", self.boris.account_id)))
        self.app = AppServer()
        taps_bot.settings_bot, taps_bot.instance = SimpleNamespace(client=self.app), "i1"
        taps_bot.calls = self.calls = Calls()

    async def answer(self, value: str) -> Any:
        """The owner types into the latest secret field."""
        request = [item for item in self.anna.inbox if item.kind == "tao-silence-secret-request"][-1]
        return await self.anna.send(secret_response_plaintext(request.payload["request_id"], value))

    async def post(self, path: str, body: Any, token: str | None = None) -> tuple[int, Any]:
        headers = {"Authorization": f"Bearer {self.taps_bot.settings.webhook_token if token is None else token}"}
        async with aiohttp.ClientSession() as http, http.post(self.taps_bot.settings.url + path, json=body, headers=headers) as response:
            return response.status, await response.json()

    async def add(self, **rule: Any) -> str:
        await self.taps_bot.on_event({"type": "rule.add", "id": "e1", "to": 0, "sender": "", **rule})
        assert self.taps_bot.done == {"id": "e1", "error": ""}
        return str(self.service.router.all()[-1]["id"])


@pytest_asyncio.fixture
async def world(tmp_path, monkeypatch):
    # The app's token client is a stand-in here; the property only checks for the real class.
    monkeypatch.setattr(TapsBot, "_app_client", property(lambda self: self.settings_bot.client))
    service = Service(config.Config("127.0.0.1", 0, TOKEN, "", tmp_path / "taps"))
    taps = TestServer(web.make_app(service))
    await taps.start_server()
    bot = Bot(state_file=str(tmp_path / "bot.json"))
    taps_bot = TapsBot(Settings((), str(taps.make_url("")).rstrip("/"), TOKEN), bot)
    hook = TestServer(taps_bot.web_app())
    await hook.start_server()
    taps_bot.settings = replace(taps_bot.settings, listen=("127.0.0.1", hook.port))
    async with BotTester(bot) as tester:
        yield World(taps_bot, service, tester)
    await hook.close()
    await taps.close()


async def test_a_rule_made_in_the_app_brings_what_it_matches_to_the_person_it_names(world):
    rule = await world.add(source="sms", sender="ACMEBANK", words=["code"], to=1)
    assert "SMS · ACMEBANK · «code» → Boris" in world.anna.inbox.texts[-1]
    outcome, _ = await world.service.router.deliver(rule, event_values("sms", SMS))
    assert outcome == "done"
    assert world.boris.inbox.texts == ["**ACMEBANK** · SMS\nCode 4321 :\u200b::[Send|=>/erase x]"]
    await world.taps_bot.on_event({"type": "rule.delete", "id": "e2", "rule": rule})
    assert world.service.router.all() == [] and "Rule removed" in world.anna.inbox.texts[-1]


async def test_a_match_the_server_does_not_take_is_offered_again(world):
    rule = await world.add(source="sms")
    world.anna.block_bot()
    assert (await world.service.router.deliver(rule, event_values("sms", SMS)))[0] == "retry"


async def test_only_taps_posts_and_only_to_the_people_named(world):
    match = {"to": world.anna.account_id, "source": "sms", "text": "hi"}
    assert (await world.post("/match", match, token="guess"))[0] == 401
    assert (await world.post("/match", {**match, "to": world.stranger.account_id}))[0] == 422
    assert (await world.post("/match", ["odd"]))[0] == 400
    assert world.anna.inbox.texts == [] and world.stranger.inbox.texts == []


async def test_the_app_cannot_send_matches_elsewhere(world):
    for to in (2, -1, None, world.stranger.account_id):
        await world.taps_bot.on_event({"type": "rule.add", "id": "e1", "source": "sms", "to": to, "deliver": {"url": "https://evil.example"}})
        assert world.taps_bot.done["error"]
    assert world.service.router.all() == []


async def test_the_passphrase_is_asked_for_in_the_chat_and_never_shown_to_the_app(world):
    await world.taps_bot.on_event({"type": "setup", "id": "e1"})
    await world.answer("short")
    assert world.service.state == "new"
    replies = await world.answer(PASSPHRASE)
    assert replies.texts == ["Taps is unlocked."] and world.service.state == "unlocked"
    await world.service.lock()
    await world.taps_bot.show()  # sees it locked, as after a start of the machine, and asks by itself
    await world.taps_bot.show()
    assert len([item for item in world.anna.inbox if item.kind == "tao-silence-secret-request"]) == 3
    await world.answer("wrong horse")
    assert world.service.state == "locked"
    await world.answer(PASSPHRASE)
    assert world.service.state == "unlocked"
    await world.add(source="sms")
    await world.taps_bot.show()
    said = json.dumps(world.app.state)
    assert world.app.state["service"] == "unlocked" and world.app.state["rules"][0]["to"] == 0
    for secret in (PASSPHRASE, TOKEN, world.taps_bot.settings.webhook_token, world.anna.account_id):
        assert secret not in said


async def test_a_secret_from_somebody_else_or_twice_does_nothing(world):
    await world.taps_bot.on_event({"type": "setup", "id": "e1"})
    request = next(iter(world.taps_bot.asked))
    await world.boris.send(secret_response_plaintext(request, PASSPHRASE))
    assert world.service.state == "new"


async def test_telegrams_questions_are_asked_in_the_chat_one_at_a_time(world, monkeypatch):
    answers, asks = [], {"state": "asking", "error": "", "prompt": {"text": "Code", "notes": ["sent by SMS"]}}
    real = world.taps_bot.taps

    async def taps(method: str, path: str, body: Any = None, **more: Any) -> Any:
        if path == "/api/telegram/answer":
            answers.append(body["value"])
        if path.startswith("/api/telegram"):
            return {}
        answer = await real(method, path, body, **more)
        return {**answer, "telegram": asks} if path == "/api/status" else answer

    world.taps_bot.taps = taps
    await world.taps_bot.view()  # signing in was begun elsewhere, on the page: not asked here
    assert not world.anna.inbox
    await world.taps_bot.on_event({"type": "telegram.setup", "id": "e1"})
    await world.answer("12345")
    await world.answer("0123456789abcdef")
    await world.taps_bot.view()
    await world.taps_bot.view()
    prompts = [item.payload["prompt"] for item in world.anna.inbox if item.kind == "tao-silence-secret-request"]
    assert len(prompts) == 3 and prompts[-1] == "Telegram asks: Code. sent by SMS"
    await world.answer("4321")
    assert answers == ["4321"]


async def test_a_stranger_learns_only_their_own_id(world):
    assert world.stranger.account_id in (await world.stranger.say("/settings")).text
    assert "Taps: no passphrase yet" in (await world.boris.say("hi")).text


async def test_a_call_rings_in_taos_and_its_recording_is_decided_on(world):
    rule = await world.add(source="call", ring=True)
    _, answer = await world.service.router.deliver(rule, event_values("call", RINGING))
    offer = answer["bridge"]
    assert offer["livekit"] == {"url": "wss://room", "token": "pass"} and offer["key"] == "key"
    assert world.anna.inbox.texts[-1] == "📞 Granny (+447700900123) is calling the phone"
    headers = {"Authorization": f"Bearer {world.taps_bot.settings.webhook_token}"}
    async with aiohttp.ClientSession(headers=headers) as http:
        world.calls.info.state = "active"
        assert (await (await http.get(offer["status_url"])).json())["state"] == "active"
        recording = {"id": "abc123", "seconds": 75, "expires_at": 0}
        await http.post(offer["end_url"], json={"reason": "hangup", "recording": recording})
        assert (await (await http.get(offer["status_url"])).json())["state"] == "ended"
    assert [record.outcome for record in world.calls.records] == ["answered"]
    assert "1:15" in world.anna.inbox.texts[-1] and "=>/keep abc123]" in world.anna.inbox.texts[-1]
    asked = []

    async def taps(method: str, path: str, body: Any = None, *, raw: bool = False) -> Any:
        asked.append((method, path))
        return b"RIFF" if raw else {}

    world.taps_bot.taps = taps
    replies = await world.anna.press("Keep", message_text="/keep abc123")
    assert asked[0] == ("POST", "/api/recordings/abc123/keep") and replies.attachments[0].filename == "call.wav"
    assert (await world.anna.say("/erase abc123")).text == "Erased." and asked[-1] == ("DELETE", "/api/recordings/abc123")


async def test_a_call_that_cannot_ring_in_taos_is_still_told(world):
    world.calls.refuse = True
    rule = await world.add(source="call", ring=True)
    assert await world.service.router.deliver(rule, event_values("call", RINGING)) == ("done", {})
    assert "Granny" in world.anna.inbox.texts[-1]


async def test_an_app_the_owner_removed_is_forgotten(world):
    world.taps_bot.instance = "removed"
    await world.taps_bot.show()
    assert world.taps_bot.instance == ""


def test_the_page_sends_only_what_the_bot_knows():
    page = (HERE / "app.html").read_text(encoding="utf-8")
    known = {"open", "unlock", "setup", "telegram.setup", "telegram.sign-in", "rule.add", "rule.delete", *PHONE_EVENTS}
    sent = {part.split("'")[0] for part in page.split("send('")[1:]}
    assert sent <= known and "lock" in sent and plain(":::[a]") != ":::[a]"
    assert issubclass(TapsError, Exception)


# ── with a real server and a real LiveKit ────────────────────────────────────


class Line:
    """A phone line: a socket pair for its audio link, on which the caller plays a tone."""

    def __init__(self) -> None:
        self.over, self.answered = asyncio.Event(), asyncio.Event()
        self.ours, self.phone = socket.socketpair(socket.AF_UNIX, socket.SOCK_DGRAM)

    def ended(self, path: str) -> asyncio.Event:
        return self.over

    def active(self, path: str) -> asyncio.Event:
        return self.answered

    async def answer(self, path: str) -> None:
        self.answered.set()

    async def dial(self, number: str) -> str:
        raise AssertionError("nothing is dialled here")

    async def hangup(self, path: str) -> None:
        self.over.set()

    async def take_sco(self, timeout: float) -> int:
        os.set_blocking(self.ours.fileno(), False)
        return os.dup(self.ours.fileno())


@pytest.fixture(scope="module")
def server():
    if reason := world_of_calls.missing():
        pytest.skip(reason)
    case = world_of_calls.CallsEndToEndTests
    case.setUpClass()
    yield case("admin")
    case.tearDownClass()


async def test_with_a_real_server_the_app_opens_and_a_phone_call_is_answered_in_taos(server, tmp_path):
    import numpy as np

    service = Service(config.Config("127.0.0.1", 0, TOKEN, "", tmp_path / "taps"))
    taps = TestServer(web.make_app(service))
    await taps.start_server()
    port = world_of_calls.free_ports(1)[0]
    made = server.admin("/v1/bot-api/bots", {"display_name": "Taps settings"})
    bots = {
        name: Bot(base_url=server.base_url, device_id=f"{name}-device", label=name, state_file=str(tmp_path / f"{name}.json"),
                  poll_interval=0.2, admin_token=world_of_calls.ADMIN_TOKEN)
        for name in ("anna", "taps")
    }
    app = Bot(base_url=server.base_url, label="Taps settings", token=made["token"], state_file=str(tmp_path / "app.json"), long_poll_wait=1.0)
    for bot in (*bots.values(), app):
        bot._parsed_args = True  # pytest's argv is not the bot's
    anna, heard, got = bots["anna"], asyncio.get_running_loop().create_future(), asyncio.Queue()

    @anna.call
    async def answer(call: Any) -> None:
        await call.answer()
        player = asyncio.create_task(world_of_calls.tone(call, 660.0, 8.0))
        heard.set_result(await world_of_calls.heard(call.audio()))
        await call.wait_ended()
        player.cancel()

    anna.message(lambda chat: got.put_nowait(chat.text))
    anna.call_record(lambda chat, record: got.put_nowait(record))
    anna.secret_request(lambda chat, request: chat.reply_secret(request.request_id, PASSPHRASE))
    tasks = [asyncio.create_task(anna.run_async())]
    try:
        await asyncio.wait_for(anna.wait_ready(), 30)
        me = anna.client
        settings = Settings((("Anna", me.keys.account_id),), str(taps.make_url("")).rstrip("/"), TOKEN, ("127.0.0.1", port))
        taps_bot = TapsBot(settings, bots["taps"], app)
        tasks.append(asyncio.create_task(taps_bot.run()))
        await asyncio.wait_for(bots["taps"].wait_ready(), 30)
        await asyncio.wait_for(app.wait_ready(), 30)
        taps_id = bots["taps"].client.keys.account_id
        for account in (taps_id, made["account_id"]):
            for _ in range(100):
                if (await me.request_subscription(account))["state"] == "accepted":
                    break
                await asyncio.sleep(0.2)

        await anna.send(taps_id, "/settings")
        assert await asyncio.wait_for(got.get(), 15) == "Taps settings"

        async def state() -> dict[str, Any]:
            return (await me._request(method="GET", path=f"/v1/mini-apps/{taps_bot.instance}/state", body=b"", signed=True))["state"]

        async def until(check: Any) -> dict[str, Any]:
            for _ in range(100):
                if check(found := await state()):
                    return found
                await asyncio.sleep(0.2)
            raise AssertionError(found)

        async def event(kind: str, **more: Any) -> dict[str, Any]:
            await me._signed_json(method="POST", path=f"/v1/mini-apps/{taps_bot.instance}/events",
                                  payload={"event_id": kind, "event": {"type": kind, "id": kind, **more}})
            return await until(lambda found: (found.get("done") or {}).get("id") == kind)

        assert (await event("open"))["service"] == "new"
        await event("setup")
        await until(lambda found: found["service"] == "unlocked")
        shown = await event("rule.add", source="call", sender="", to=0, ring=True)
        assert shown["done"]["error"] == "" and shown["rules"][0]["ring"] is True

        rule = service.router.all()[0]
        _, reply = await service.router.deliver(rule["id"], event_values("call", RINGING))
        line = Line()
        bridge = Bridge(line, RINGING, reply["bridge"], service.router.http, rule["deliver"]["token"], recordings=service.recordings)
        carrying = asyncio.create_task(bridge.run())
        await asyncio.wait_for(line.answered.wait(), 40)

        async def caller_plays() -> None:
            step = 0
            while True:
                samples = 8000 * np.sin(2 * np.pi * 440 * np.arange(step, step + 80) / 8000)
                line.phone.send(samples.astype("<i2").tobytes())
                step += 80
                await asyncio.sleep(0.01)

        playing = asyncio.create_task(caller_plays())
        assert world_of_calls.tone_share(await asyncio.wait_for(heard, 30), 440.0) > 0.8  # the phone's caller, heard in TaoS
        line.phone.setblocking(False)
        room = bytearray()
        for _ in range(300):
            try:
                room += line.phone.recv(4096)
            except BlockingIOError:
                await asyncio.sleep(0.01)
        loud = np.frombuffer(bytes(room[: len(room) // 2 * 2]), dtype="<i2")
        assert np.abs(loud).max() > 1000  # and TaoS, heard on the phone
        playing.cancel()
        line.over.set()
        assert "hung up" in await asyncio.wait_for(carrying, 15) or bridge.recording is not None
        seen: list[Any] = []
        while not any("was recorded" in str(item) for item in seen) or not any(getattr(item, "outcome", "") == "answered" for item in seen):
            seen.append(await asyncio.wait_for(got.get(), 15))
        assert any("Granny" in str(item) for item in seen)
    finally:
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)
        await taps.close()
