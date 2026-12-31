"""The service through its API: who may use it, the passphrase, the sealed log, the rules, Telegram set up
and signed in as Telegram asks (against a fake TDLib that keeps one account across sessions, as the real
one keeps its database), and the link a controller manages it through."""

from __future__ import annotations

import asyncio
from pathlib import Path
from typing import Any

import pytest
import pytest_asyncio
from aiohttp import web as aioweb
from aiohttp.test_utils import TestClient, TestServer

from taps import config, web
from taps import service as service_module
from taps.telegram import tap as tap_module
from taps.telegram.td import TdError

TOKEN = "t" * 32
PASSPHRASE = "correct horse"
BEARER = {"Authorization": f"Bearer {TOKEN}"}
CHANGE = {"X-Taps": "1"}
API_HASH = "0123456789abcdef0123456789abcdef"


class Account:
    """What Telegram's servers know between sessions."""

    def __init__(self) -> None:
        self.signed_in = False
        self.logged_out = False


class FakeTd:
    def __init__(self, account: Account) -> None:
        self.account = account
        self.updates: asyncio.Queue[dict[str, Any]] = asyncio.Queue()
        self.key: str | None = None

    def _state(self, kind: str, **fields: Any) -> None:
        self.updates.put_nowait({"@type": "updateAuthorizationState", "authorization_state": {"@type": kind, **fields}})

    def start(self) -> None:
        self._state("authorizationStateWaitTdlibParameters")

    async def stop(self) -> None:
        return None

    async def close(self) -> None:
        return None

    async def call(self, query: dict[str, Any]) -> dict[str, Any]:
        kind = query["@type"]
        if kind == "setTdlibParameters":
            database = Path(query["database_directory"])
            stored = database / "key"
            if stored.exists() and stored.read_text() != query["database_encryption_key"]:
                raise TdError(401, "Wrong database encryption key")
            database.mkdir(parents=True, exist_ok=True)
            stored.write_text(query["database_encryption_key"])
            self._state("authorizationStateReady" if self.account.signed_in else "authorizationStateWaitPhoneNumber")
        elif kind == "setAuthenticationPhoneNumber":
            self._state("authorizationStateWaitCode", code_info={
                "phone_number": query["phone_number"], "type": {"@type": "authenticationCodeTypeTelegramMessage"},
                "next_type": {"@type": "authenticationCodeTypeSms"}, "timeout": 0})
        elif kind == "checkAuthenticationCode":
            if query["code"] != "12345":
                raise TdError(400, "PHONE_CODE_INVALID")
            self._state("authorizationStateWaitPassword", password_hint="cat")
        elif kind == "checkAuthenticationPassword":
            self.account.signed_in = True
            self._state("authorizationStateReady")
        elif kind == "getMe":
            return {"id": 7, "first_name": "Ann", "last_name": "Example"}
        elif kind == "getChats":
            return {"chat_ids": [42]}
        elif kind == "getChat":
            return {"id": 42, "title": "ACME Bank", "type": {"@type": "chatTypePrivate", "user_id": 42}}
        elif kind == "getUser":
            return {"usernames": {"active_usernames": ["acme_bank_bot"]}}
        elif kind == "logOut":
            self.account.signed_in, self.account.logged_out = False, True
        return {"@type": "ok"}


@pytest_asyncio.fixture
async def page(tmp_path, monkeypatch):
    monkeypatch.setattr(web, "WRONG_TOKEN_PAUSE", 0)
    monkeypatch.setattr(tap_module, "derive_key", lambda passphrase, salt: passphrase.encode().ljust(32, b"."))
    monkeypatch.setattr(service_module, "derive_key", lambda passphrase, salt: passphrase.encode().ljust(32, b"."))
    found = config.parse({"web": {"token": TOKEN}}, tmp_path)
    service = service_module.Service(found)
    account = Account()
    service.telegram._make_td = lambda: FakeTd(account)  # type: ignore[assignment, return-value]
    async with TestClient(TestServer(web.make_app(service))) as client:
        client.service = service  # type: ignore[attr-defined]
        client.account = account  # type: ignore[attr-defined]
        yield client
        await service.stop()


async def status(client: TestClient) -> dict[str, Any]:
    return dict(await (await client.get("/api/status", headers=BEARER)).json())


async def until(client: TestClient, check: Any) -> dict[str, Any]:
    for _ in range(200):
        found = await status(client)
        if check(found):
            return found
        await asyncio.sleep(0.01)
    raise AssertionError(f"never happened: {found}")


async def test_only_the_token_opens_the_api_and_a_cookie_needs_the_header_to_change_anything(page):
    assert (await page.get("/")).status == 200
    assert (await page.get("/api/status")).status == 401
    assert (await page.post("/api/session", json={"token": "nope"})).status == 401
    signed = await page.post("/api/session", json={"token": TOKEN})
    assert "HttpOnly" in signed.headers["Set-Cookie"] and "SameSite=Strict" in signed.headers["Set-Cookie"]
    assert (await page.get("/api/status")).headers["Cache-Control"] == "no-store"
    assert (await page.post("/api/setup", json={"passphrase": PASSPHRASE})).status == 403
    assert (await page.post("/api/setup", json={"passphrase": PASSPHRASE}, headers=CHANGE)).status == 200
    await page.delete("/api/session", headers=CHANGE)
    page.session.cookie_jar.clear()
    assert (await page.get("/api/status")).status == 401


async def test_the_passphrase_locks_the_log_but_not_its_writing(page):
    assert (await status(page))["service"]["state"] == "new"
    short = await page.post("/api/setup", headers=BEARER, json={"passphrase": "short"})
    assert short.status == 409 and "at least 8" in (await short.json())["error"]
    assert (await (await page.post("/api/setup", headers=BEARER, json={"passphrase": PASSPHRASE})).json())["service"]["state"] == "unlocked"
    assert (await page.post("/api/setup", headers=BEARER, json={"passphrase": PASSPHRASE})).status == 409

    await page.post("/api/lock", headers=BEARER)
    page.service.journal.add({"kind": "sms", "sender": "ACMEBANK", "text": "Your OTP: 123456"}, now=1_800_000_000)
    page.service.journal.add({"kind": "call", "number": "+447700900123", "name": ""}, now=1_800_000_060)
    assert (await page.get("/api/log", headers=BEARER)).status == 423
    wrong = await page.post("/api/unlock", headers=BEARER, json={"passphrase": "wrong horse"})
    assert wrong.status == 403 and (await wrong.json())["error"] == "Wrong passphrase."
    assert (await (await page.post("/api/unlock", headers=BEARER, json={"passphrase": PASSPHRASE})).json())["service"]["state"] == "unlocked"
    entries = (await (await page.get("/api/log", headers=BEARER)).json())["entries"]
    assert [e["kind"] for e in entries] == ["call", "sms"] and entries[1]["text"] == "Your OTP: 123456"
    assert (await (await page.get("/api/log?limit=1&skip=1", headers=BEARER)).json())["entries"][0]["kind"] == "sms"


async def test_rules_are_made_listed_and_removed_with_their_token_hidden(page):
    made = await page.post("/api/rules", headers=BEARER, json={
        "source": "sms", "sender": "ACMEBANK", "words": ["OTP"],
        "deliver": {"url": "https://hooks.example/in", "payload": '{"text": "{{text}}"}', "token": "s3cret"}})
    rule = (await made.json())["rule"]
    assert made.status == 201 and rule["deliver"] == {"url": "https://hooks.example/in", "payload": '{"text": "{{text}}"}', "token": True}
    wrong = await page.post("/api/rules", headers=BEARER, json={"source": "sms", "deliver": {"url": "nope"}})
    assert wrong.status == 400 and "not an http" in (await wrong.json())["error"]
    listed = await (await page.get("/api/rules", headers=BEARER)).json()
    assert [r["id"] for r in listed["rules"]] == [rule["id"]] and "{{text}}" in listed["default_payload"]
    assert "s3cret" not in str(listed)
    assert (await page.delete(f"/api/rules/{rule['id']}", headers=BEARER)).status == 200
    assert (await page.delete(f"/api/rules/{rule['id']}", headers=BEARER)).status == 404


async def answer(page: TestClient, value: str) -> None:
    await page.post("/api/telegram/answer", headers=BEARER, json={"value": value})


async def test_telegram_is_set_up_signed_in_locked_unlocked_and_signed_out(page):
    assert (await status(page))["telegram"]["state"] == "unconfigured"
    bad = await page.put("/api/telegram", headers=BEARER, json={"api_id": "x", "api_hash": API_HASH})
    assert bad.status == 409 and "api_id is a number" in (await bad.json())["error"]
    assert (await page.put("/api/telegram", headers=BEARER, json={"api_id": "1", "api_hash": "short"})).status == 409
    assert (await page.put("/api/telegram", headers=BEARER, json={"api_id": "123", "api_hash": API_HASH})).status == 200
    assert (await status(page))["telegram"] | {} == {"state": "locked", "error": "", "account": "", "prompt": None, "api_id": 123}
    assert (await page.post("/api/telegram/sign-in", headers=BEARER)).status == 409  # the service is locked

    await page.post("/api/setup", headers=BEARER, json={"passphrase": PASSPHRASE})
    assert (await status(page))["telegram"]["state"] == "signed_out"
    await page.post("/api/telegram/sign-in", headers=BEARER)
    found = await until(page, lambda s: s["telegram"]["state"] == "asking")
    assert found["telegram"]["prompt"]["text"] == "Phone number (+…)"
    await answer(page, "+15550000000")
    found = await until(page, lambda s: (s["telegram"]["prompt"] or {}).get("text") == "Code")
    assert found["telegram"]["prompt"]["resend"] and "in the Telegram app" in found["telegram"]["prompt"]["notes"][0]
    await answer(page, "00000")
    await until(page, lambda s: "Telegram: PHONE_CODE_INVALID" in ((s["telegram"]["prompt"] or {}).get("notes") or []))
    await answer(page, "12345")
    found = await until(page, lambda s: (s["telegram"]["prompt"] or {}).get("secret"))
    assert found["telegram"]["prompt"]["text"] == "Telegram password (hint: cat)"
    await answer(page, "the password")
    found = await until(page, lambda s: s["telegram"]["state"] == "running")
    assert found["telegram"]["account"] == "Ann Example (id 7)"
    chats = await (await page.get("/api/telegram/chats", headers=BEARER)).json()
    assert chats == {"chats": [{"id": 42, "title": "ACME Bank", "username": "@acme_bank_bot"}]}

    await page.post("/api/lock", headers=BEARER)
    assert (await status(page))["telegram"]["state"] == "locked"
    await page.post("/api/unlock", headers=BEARER, json={"passphrase": PASSPHRASE})
    found = await until(page, lambda s: s["telegram"]["state"] == "running")
    assert found["telegram"]["prompt"] is None  # signed in already: nothing to ask

    await page.post("/api/telegram/logout", headers=BEARER)
    assert (await status(page))["telegram"]["state"] == "signed_out" and page.account.logged_out
    await page.delete("/api/telegram", headers=BEARER)
    assert (await status(page))["telegram"]["state"] == "unconfigured"


async def test_the_phone_is_reconnected_on_request_and_a_refusal_says_why(page):
    class Device:
        name = "Old iPhone"
        calls_connected = messages_connected = True
        battery = None
        reconnecting = False
        in_call = False
        refusal = ""

        def reconnect(self) -> None:
            if self.refusal:
                raise ValueError(self.refusal)
            self.reconnecting = True

    url = "/api/phone/reconnect"
    none = await page.post(url, headers=BEARER)
    assert none.status == 409 and (await none.json())["error"] == "no phone is paired"
    assert (await status(page))["phone"]["reconnecting"] is False

    device = Device()
    page.service.phone.device = device
    done = await page.post(url, headers=BEARER)
    assert done.status == 200 and (await done.json())["phone"]["reconnecting"] is True

    device.refusal = "a call is on the phone"
    refused = await page.post(url, headers=BEARER)
    assert refused.status == 409 and (await refused.json())["error"] == "a call is on the phone"


async def test_the_phone_dials_for_a_room_and_a_refusal_says_why(page, monkeypatch):
    from taps.phone import tap as phone_tap

    carried: list[Any] = []

    class Device:
        name = "Old iPhone"
        calls_connected, messages_connected, battery, reconnecting, in_call = True, True, None, False, False

        class contacts:  # noqa: N801 — the phone's address book
            @staticmethod
            def name(number: str) -> str:
                return "Ann" if number.endswith("900123") else ""

    class Bridge:
        def __init__(self, line: Any, call: Any, offer: Any, http: Any, token: str, **kwargs: Any) -> None:
            carried.append((call, offer, token, kwargs.get("outgoing")))
            self.outgoing, self.recording = True, None

        async def run(self) -> str:
            await asyncio.sleep(3600)
            return ""

    monkeypatch.setattr(phone_tap, "Bridge", Bridge)
    offer = {"livekit": {"url": "wss://lk.example", "token": "jwt"}, "key": "k" * 43,
             "status_url": "https://controller.example/s", "end_url": "https://controller.example/s/end"}
    url = "/api/phone/dial"
    none = await page.post(url, headers=BEARER, json={"number": "+44 7700 900123", "bridge": offer})
    assert none.status == 409 and (await none.json())["error"] == "the phone is not connected for calls"

    page.service.phone.device = Device()
    bad = await page.post(url, headers=BEARER, json={"number": "call Ann", "bridge": offer})
    assert bad.status == 400 and "phone number" in (await bad.json())["error"]
    assert (await page.post(url, headers=BEARER, json={"number": "+447700900123", "bridge": {"key": "k"}})).status == 400

    placed = await page.post(url, headers=BEARER, json={"number": "+44 (7700) 900-123", "bridge": offer, "token": "tok"})
    assert placed.status == 202
    assert (await placed.json())["call"] | {"id": ""} == {"id": "", "number": "+447700900123", "name": "Ann"}
    call, given, token, outgoing = carried[0]
    assert call.number == "+447700900123" and call.path == "" and given == offer and token == "tok" and outgoing
    assert (await status(page))["phone"]["call"] is True
    busy = await page.post(url, headers=BEARER, json={"number": "+447700900456", "bridge": offer})
    assert busy.status == 409 and (await busy.json())["error"] == "a call is on the phone already"
    page.service.phone._bridge.cancel()


async def test_a_controller_manages_the_service_through_the_link(page, unused_tcp_port_factory=None):
    service = page.service
    bad = await page.put("/api/link", headers=BEARER, json={"url": "https://x", "token": "t" * 20})
    assert bad.status == 409 and "wss://" in (await bad.json())["error"]

    answers: asyncio.Queue[dict[str, Any]] = asyncio.Queue()
    hello: asyncio.Queue[dict[str, Any]] = asyncio.Queue()

    async def controller(request: aioweb.Request) -> aioweb.WebSocketResponse:
        assert request.headers["Authorization"] == "Bearer " + "c" * 20
        ws = aioweb.WebSocketResponse()
        await ws.prepare(request)
        await hello.put(await ws.receive_json())
        await ws.send_json({"type": "request", "id": "1", "method": "GET", "path": "/api/status"})
        await ws.send_json({"type": "request", "id": "2", "method": "POST", "path": "/api/session", "body": {"token": TOKEN}})
        await ws.send_json({"type": "request", "id": "3", "method": "POST", "path": "/api/setup", "body": {"passphrase": PASSPHRASE}})
        for _ in range(3):
            await answers.put(await ws.receive_json())
        await ws.close()
        return ws

    app = aioweb.Application()
    app.router.add_get("/link", controller)
    async with TestServer(app) as server:
        service.link.api_base = str(page.server.make_url("")).rstrip("/")
        await page.put("/api/link", headers=BEARER, json={"url": str(server.make_url("/link")).replace("http", "ws"), "token": "c" * 20})
        assert (await asyncio.wait_for(hello.get(), 5))["type"] == "hello"
        replies = {r["id"]: r for r in [await asyncio.wait_for(answers.get(), 5) for _ in range(3)]}
    assert replies["1"]["status"] == 200 and replies["1"]["body"]["service"]["state"] == "new"
    assert replies["2"]["status"] == 400
    assert replies["3"]["status"] == 200 and service.state == "unlocked"
    assert (await status(page))["link"]["url"].endswith("/link")
    await page.delete("/api/link", headers=BEARER)
    assert (await status(page))["link"] is None
