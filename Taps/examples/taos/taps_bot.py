# /// script
# requires-python = ">=3.12"
# dependencies = ["aiohttp>=3.9", "tao-silence-bot"]
#
# [tool.uv.sources]
# tao-silence-bot = { path = "../../../Bot" }
# ///
"""A TaoS bot for Taps: it brings what the rules match — Telegram messages, SMS, phone calls — into
TaoS, and has a Mini App that sets Taps up. How to run it: Taps/docs/taos.md.

There are two accounts, because they are trusted with different things:

* the **bot** holds its own keys, so its chats and calls are end-to-end encrypted. One-time codes, calls
  and everything secret (the passphrase, Telegram's code and password) go only here;
* the **settings bot** publishes the Mini App. A Mini App is kept by the TaoS server, which can read it and
  could make up what it sends, so it only gets to see how things stand and the rules, and can only send
  matches to the people named in TAPS_BOT_PEOPLE. Every change it makes is told in the encrypted chat.
"""

from __future__ import annotations

import asyncio
import contextlib
import hashlib
import hmac
import json
import logging
import os
import sys
import time
import tomllib
import uuid
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any
from urllib.parse import urlparse

import aiohttp
from aiohttp import web

from tao_bot import Bot, Chat, SecretResponse, secret_request_plaintext
from tao_bot.app import message_plaintext
from tao_bot.calls import CallInfo, CallRecord, SignedCallTransport
from tao_bot.client import TaoBotRequestError
from tao_bot.token_client import TaoBotTokenClient

log = logging.getLogger("taps_bot")

HERE = Path(__file__).parent
WATCH_SECONDS = 300.0  # how long after something was done in the app Taps is looked at closely
CLOSE_LOOK_SECONDS = 1.5
IDLE_LOOK_SECONDS = 60.0
MAX_BODY = 256 * 1024
SOURCES = ("telegram", "sms", "call")
# What a rule made in the app posts here. The strings are Taps' placeholders (docs/api.md "Webhooks").
FIELDS = {name: "{{%s}}" % name for name in ("source", "id", "sender", "name", "title", "text", "kind")}

TEXTS = {
    "en": {
        "stranger": "Your account id is `{id}`. Whoever runs this bot has to add it to TAPS_BOT_PEOPLE.",
        "state": "Taps: {service}. Telegram: {telegram}. Phone: {phone}.", "settings_hint": "/settings opens the settings.",
        "unlocked": "unlocked", "locked": "locked", "new": "no passphrase yet", "no_phone": "none", "phone_off": "{name}, not connected",
        "phone_on": "{name}, connected", "tg_running": "working", "tg_other": "not working",
        "down": "Taps does not answer. Is the service running?", "settings": "Taps settings", "open": "Open",
        "add_settings": "Add this bot first: the settings open from it. Then write /settings here again.",
        "no_settings": "The settings app is not set up on this bot: see TAPS_SETTINGS_BOT_TOKEN in its guide.",
        "call": "📞 {who} is calling the phone", "recorded": "The call with {who} was recorded ({length}). Nobody deciding within a day erases it.",
        "keep": "Keep", "erase": "Erase", "kept": "Kept.", "erased": "Erased.", "gone": "That did not work: {error}",
        "ask_unlock": "Taps is locked. Its passphrase, please", "ask_setup": "Choose a passphrase for Taps, 8 characters or more. It is kept nowhere: do not lose it",
        "ask_api_id": "Telegram api_id, from my.telegram.org", "ask_api_hash": "Telegram api_hash, from my.telegram.org",
        "ask_telegram": "Telegram asks: {prompt}", "is_unlocked": "Taps is unlocked.", "taken": "Taken.",
        "rule_added": "New rule: {rule}", "rule_removed": "Rule removed: {rule}", "changed": "In the settings: {what}",
        "anyone": "anyone", "telegram": "Telegram", "sms": "SMS", "calls": "calls",
        "pair": "a phone is being paired", "confirm": "the phone's code was accepted", "forget": "the phone was forgotten", "lock": "Taps was locked",
    },
    "ru": {
        "stranger": "Номер вашего аккаунта: `{id}`. Тот, кто запустил этого бота, должен добавить его в TAPS_BOT_PEOPLE.",
        "state": "Taps: {service}. Telegram: {telegram}. Телефон: {phone}.", "settings_hint": "/settings открывает настройки.",
        "unlocked": "открыт", "locked": "заперт", "new": "пароль ещё не выбран", "no_phone": "нет", "phone_off": "{name}, не подключён",
        "phone_on": "{name}, подключён", "tg_running": "работает", "tg_other": "не работает",
        "down": "Taps не отвечает. Служба запущена?", "settings": "Настройки Taps", "open": "Открыть",
        "add_settings": "Сначала добавьте этого бота: настройки открываются из него. Потом снова напишите сюда /settings.",
        "no_settings": "У этого бота не включены настройки: см. TAPS_SETTINGS_BOT_TOKEN в его руководстве.",
        "call": "📞 На телефон звонит {who}", "recorded": "Разговор с {who} записан ({length}). Если за сутки никто не решит, запись сотрётся.",
        "keep": "Сохранить", "erase": "Стереть", "kept": "Запись сохранена.", "erased": "Запись стёрта.", "gone": "Не получилось: {error}",
        "ask_unlock": "Taps заперт. Введите его пароль", "ask_setup": "Придумайте пароль для Taps, от 8 символов. Он нигде не хранится: не потеряйте его",
        "ask_api_id": "Telegram api_id с my.telegram.org", "ask_api_hash": "Telegram api_hash с my.telegram.org",
        "ask_telegram": "Telegram спрашивает: {prompt}", "is_unlocked": "Taps открыт.", "taken": "Принято.",
        "rule_added": "Новое правило: {rule}", "rule_removed": "Правило удалено: {rule}", "changed": "В настройках: {what}",
        "anyone": "кто угодно", "telegram": "Telegram", "sms": "SMS", "calls": "звонки",
        "pair": "подключается новый телефон", "confirm": "код телефона подтверждён", "forget": "телефон забыт", "lock": "Taps заперт",
    },
    "uk": {
        "stranger": "Номер вашого акаунта: `{id}`. Той, хто запустив цього бота, має додати його до TAPS_BOT_PEOPLE.",
        "state": "Taps: {service}. Telegram: {telegram}. Телефон: {phone}.", "settings_hint": "/settings відкриває налаштування.",
        "unlocked": "відкритий", "locked": "замкнений", "new": "пароль ще не вибрано", "no_phone": "немає", "phone_off": "{name}, не підключений",
        "phone_on": "{name}, підключений", "tg_running": "працює", "tg_other": "не працює",
        "down": "Taps не відповідає. Службу запущено?", "settings": "Налаштування Taps", "open": "Відкрити",
        "add_settings": "Спершу додайте цього бота: налаштування відкриваються з нього. Потім знову напишіть сюди /settings.",
        "no_settings": "У цього бота не ввімкнено налаштування: див. TAPS_SETTINGS_BOT_TOKEN у його посібнику.",
        "call": "📞 На телефон дзвонить {who}", "recorded": "Розмову з {who} записано ({length}). Якщо за добу ніхто не вирішить, запис зітреться.",
        "keep": "Зберегти", "erase": "Стерти", "kept": "Запис збережено.", "erased": "Запис стерто.", "gone": "Не вийшло: {error}",
        "ask_unlock": "Taps замкнений. Введіть його пароль", "ask_setup": "Придумайте пароль для Taps, від 8 символів. Він ніде не зберігається: не загубіть його",
        "ask_api_id": "Telegram api_id з my.telegram.org", "ask_api_hash": "Telegram api_hash з my.telegram.org",
        "ask_telegram": "Telegram запитує: {prompt}", "is_unlocked": "Taps відкритий.", "taken": "Прийнято.",
        "rule_added": "Нове правило: {rule}", "rule_removed": "Правило видалено: {rule}", "changed": "У налаштуваннях: {what}",
        "anyone": "будь-хто", "telegram": "Telegram", "sms": "SMS", "calls": "дзвінки",
        "pair": "підключається новий телефон", "confirm": "код телефону підтверджено", "forget": "телефон забуто", "lock": "Taps замкнено",
    },
}


@dataclass(frozen=True)
class Settings:
    """``people`` are (name, account id); the first is the owner, the only one who gets the Mini App."""

    people: tuple[tuple[str, str], ...]
    taps_url: str
    taps_token: str
    listen: tuple[str, int] = ("127.0.0.1", 8471)
    language: str = "en"

    @property
    def owner(self) -> str:
        return self.people[0][1] if self.people else ""

    @property
    def url(self) -> str:
        return f"http://{self.listen[0]}:{self.listen[1]}"

    @property
    def webhook_token(self) -> str:
        """What Taps shows this bot. Made from Taps' own token, so there is nothing more to configure or lose."""
        return hmac.new(self.taps_token.encode(), b"taos-bot-webhook", hashlib.sha256).hexdigest()

    @classmethod
    def from_env(cls) -> Settings:
        url, token = os.environ.get("TAPS_URL", ""), os.environ.get("TAPS_TOKEN", "")
        if not (url and token):  # on Taps' own machine its config says both
            path = Path(os.environ.get("TAPS_CONFIG", "~/.config/taps/config.toml")).expanduser()
            try:
                served = tomllib.loads(path.read_text()).get("web") or {}
            except OSError as exc:
                sys.exit(f"Set TAPS_URL and TAPS_TOKEN, or run this where Taps' config is ({path}: {exc.strerror}).")
            url = url or f"http://{served.get('listen') or '127.0.0.1:8470'}"
            token = token or str(served.get("token") or "")
        people = []
        for entry in filter(None, (part.strip() for part in os.environ.get("TAPS_BOT_PEOPLE", "").split(","))):
            name, _, account = (part.strip() for part in entry.partition("="))
            if not (name and account):
                sys.exit(f"TAPS_BOT_PEOPLE is Name=account id, comma-separated; {entry!r} is not.")
            people.append((name, account))
        host, _, port = os.environ.get("TAPS_BOT_LISTEN", "127.0.0.1:8471").rpartition(":")
        language = os.environ.get("TAPS_BOT_LANGUAGE", "en")
        return cls(tuple(people), url.rstrip("/"), token, (host or "127.0.0.1", int(port)), language if language in TEXTS else "en")


class TapsError(Exception):
    """Taps said no, or did not answer (``status`` 0)."""

    def __init__(self, status: int, message: str) -> None:
        super().__init__(message)
        self.status = status


class Taps:
    """Taps' API (docs/api.md)."""

    def __init__(self, url: str, token: str) -> None:
        self.url, self.headers = url, {"Authorization": f"Bearer {token}"}

    async def __call__(self, method: str, path: str, body: Any = None, *, raw: bool = False) -> Any:
        try:
            async with (
                aiohttp.ClientSession(timeout=aiohttp.ClientTimeout(total=30)) as http,
                http.request(method, self.url + path, json=body, headers=self.headers) as response,
            ):
                if raw and response.ok:
                    return await response.read()
                answer = await response.json()
                if not response.ok:
                    raise TapsError(response.status, str(answer.get("error") or response.status))
                return answer
        except (aiohttp.ClientError, TimeoutError, ValueError) as exc:
            raise TapsError(0, f"{type(exc).__name__}: {exc}") from exc


@dataclass
class Carried:
    """A TaoS call this bot rings for a phone call; Taps talks in its room (docs/api.md "Calls")."""

    person: str
    who: str
    ended: bool = False


@dataclass
class TapsBot:
    settings: Settings
    bot: Bot
    settings_bot: Bot | None = None
    taps: Any = None
    calls: Any = None  # the TaoS side of calls: SignedCallTransport, once the bot runs
    carried: dict[str, Carried] = field(default_factory=dict)
    asked: dict[str, str] = field(default_factory=dict)  # secret request id → what it is for
    api_id: str = ""
    signing_in: bool = False  # Telegram's questions go to the owner's chat only when the owner began it
    prompted: bool = False
    said_locked: bool = False
    instance: str = ""
    shown: tuple[int, str] = (-1, "")  # the app state's version and what it says
    done: dict[str, Any] = field(default_factory=dict)
    watch_until: float = 0.0
    look: asyncio.Event = field(default_factory=asyncio.Event)

    def __post_init__(self) -> None:
        self.taps = self.taps or Taps(self.settings.taps_url, self.settings.taps_token)
        self.bot.message(self.on_message)
        self.bot.secret(self.on_secret)
        self.bot.call_record(lambda chat, record: None)
        self.bot.startup(self._remember)
        self.bot.persist(lambda: {"instance": self.instance})

    def _remember(self, state: dict[str, Any]) -> None:
        self.instance = str(state.get("instance") or "")

    def say(self, key: str, **values: Any) -> str:
        return TEXTS[self.settings.language][key].format(**values)

    # ── what Taps posts ─────────────────────────────────────────────────────

    def web_app(self) -> web.Application:
        app = web.Application(client_max_size=MAX_BODY, middlewares=[self._guard])
        app.add_routes([
            web.post("/match", self.match), web.get("/calls/{call}", self.call_status), web.post("/calls/{call}/end", self.call_end),
        ])
        return app

    @web.middleware
    async def _guard(self, request: web.Request, handler: Any) -> web.StreamResponse:
        sent = request.headers.get("Authorization", "").removeprefix("Bearer ").strip()
        if not hmac.compare_digest(sent.encode(), self.settings.webhook_token.encode()):
            return web.json_response({"error": "wrong token"}, status=401)
        return await handler(request)

    async def match(self, request: web.Request) -> web.Response:
        """One match. 2xx only once the server has taken the message: anything else, and Taps offers it again."""
        try:
            match = await request.json()
            person = str(match["to"])
        except (ValueError, KeyError, TypeError):
            return web.json_response({"error": "expected a match"}, status=400)
        if person not in (account for _, account in self.settings.people):
            return web.json_response({"error": "nobody by that id"}, status=422)
        calling = match.get("source") == "call"
        text = self.say("call", who=caller(match)) if calling else message_text(match)
        try:
            await asyncio.wait_for(self.bot.send(person, text), 20)
        except Exception as exc:  # noqa: BLE001 — whatever it was, the message is not there yet
            log.warning("a match did not get through: %s", exc)
            return web.json_response({"error": "TaoS did not take it"}, status=503)
        if calling and match.get("ring"):
            return web.json_response(await self.ring(person, caller(match)))
        return web.json_response({})

    async def ring(self, person: str, who: str) -> dict[str, Any]:
        """Rings the person in TaoS and hands Taps this bot's place in the call's room: once they answer there, Taps
        answers the phone. ``{}`` when it cannot be done: the phone just rings on."""
        try:
            info, join, key = await self.calls.start(person)
        except Exception as exc:  # noqa: BLE001 — no calls on this server, the person is busy, …
            log.warning("could not ring in TaoS: %s", exc)
            return {}
        self.carried[info.call_id] = Carried(person, who)
        url = f"{self.settings.url}/calls/{info.call_id}"
        return {"bridge": {"livekit": {"url": join.url, "token": join.token}, "key": key, "status_url": url, "end_url": f"{url}/end"}}

    async def call_status(self, request: web.Request) -> web.Response:
        call_id = request.match_info["call"]
        carried = self.carried.get(call_id)
        if carried is None or carried.ended:
            return web.json_response({"state": "ended"})
        info = next((call for call in await self.calls.calls() if call.call_id == call_id), None)
        if info is None or info.state == "ended":
            await self.finish(carried, info)
            return web.json_response({"state": "ended"})
        return web.json_response({"state": info.state})

    async def call_end(self, request: web.Request) -> web.Response:
        call_id, body = request.match_info["call"], await request.json()
        carried = self.carried.get(call_id)
        if carried is None:
            return web.json_response({})
        if not carried.ended:
            info = None
            with contextlib.suppress(TaoBotRequestError):  # it has ended by itself meanwhile
                info = await self.calls.end(call_id, "failed" if body.get("reason") == "failed" else "hangup")
            await self.finish(carried, info)
        recording = body.get("recording")
        if isinstance(recording, dict):
            found = str(recording["id"])
            buttons = f":::[{self.say('keep')}|{self.say('keep')}=>/keep {found}] [{self.say('erase')}|{self.say('erase')}=>/erase {found}]"
            length = f"{int(recording.get('seconds') or 0) // 60}:{int(recording.get('seconds') or 0) % 60:02}"
            await self.bot.send(carried.person, f"{self.say('recorded', who=carried.who, length=length)}\n{buttons}")
        return web.json_response({})

    async def finish(self, carried: Carried, info: CallInfo | None) -> None:
        """The caller writes the call into the chat, and the caller is this bot."""
        if carried.ended:
            return
        carried.ended = True
        if info is not None and info.outcome is not None:
            await self.calls.send_record(carried.person, CallRecord(info.call_id, info.media, info.outcome, info.duration_ms))

    # ── the encrypted chat ──────────────────────────────────────────────────

    async def on_message(self, chat: Chat) -> Any:
        if chat.is_group:
            return None
        if chat.account_id not in (account for _, account in self.settings.people):
            return self.say("stranger", id=chat.account_id)
        command, _, argument = chat.text.strip().partition(" ")
        try:
            if command == "/keep" and argument.isalnum():
                await self.taps("POST", f"/api/recordings/{argument}/keep")
                sound = await self.taps("GET", f"/api/recordings/{argument}/audio?channel=both", raw=True)
                return chat.reply_file(sound, filename="call.wav", mime_type="audio/wav", text=self.say("kept"))
            if command == "/erase" and argument.isalnum():
                await self.taps("DELETE", f"/api/recordings/{argument}")
                return self.say("erased")
            if command == "/settings" and chat.account_id == self.settings.owner:
                return await self.open_settings(chat)
            status = await self.taps("GET", "/api/status")
        except TapsError as exc:
            return self.say("gone", error=exc) if exc.status else self.say("down")
        phone = status["phone"]
        text = self.say(
            "state", service=self.say(status["service"]["state"]),
            telegram=self.say("tg_running" if status["telegram"]["state"] == "running" else "tg_other"),
            phone=self.say("phone_on" if phone["calls"] or phone["messages"] else "phone_off", name=phone["name"]) if phone["address"] else self.say("no_phone"))
        return f"{text}\n{self.say('settings_hint')}" if chat.account_id == self.settings.owner else text

    async def ask(self, what: str, prompt: str) -> None:
        """A secret field in the owner's encrypted chat: what is typed there never shows, and the server cannot read it."""
        plaintext = secret_request_plaintext(prompt)
        self.asked[json.loads(plaintext)["request_id"]] = what
        await self.bot.send(self.settings.owner, plaintext)

    async def on_secret(self, chat: Chat, answer: SecretResponse) -> Any:
        if chat.account_id != self.settings.owner:
            return None
        what, value = self.asked.pop(answer.request_id, ""), answer.text.strip()
        self.watch()
        try:
            if what in ("unlock", "setup"):
                await self.taps("POST", f"/api/{what}", {"passphrase": answer.text})
                return self.say("is_unlocked")
            if what == "api_id":
                self.api_id = value
                await self.ask("api_hash", self.say("ask_api_hash"))
            elif what == "api_hash":
                await self.taps("PUT", "/api/telegram", {"api_id": self.api_id, "api_hash": value})
                await self.sign_in()
            elif what == "telegram":
                await self.taps("POST", "/api/telegram/answer", {"value": value})
                self.prompted = False
                return self.say("taken")
        except TapsError as exc:
            if what in ("unlock", "setup") and exc.status:
                await self.ask(what, f"{exc}. {self.say(f'ask_{what}')}")
                return None
            return self.say("gone", error=exc)
        return None

    async def sign_in(self) -> None:
        self.signing_in, self.prompted = True, False
        await self.taps("POST", "/api/telegram/sign-in")

    # ── the settings app ────────────────────────────────────────────────────

    def watch(self) -> None:
        self.watch_until = time.monotonic() + WATCH_SECONDS
        self.look.set()

    async def open_settings(self, chat: Chat) -> Any:
        if self.settings_bot is None:
            return self.say("no_settings")
        await self.settings_bot.wait_ready()
        try:
            await self.publish()
            action = {"type": "mini_app", "title": self.say("open"), "instance_id": self.instance}
            await self.settings_bot.send(chat.account_id, message_plaintext(
                self.say("settings"), client_message_id=str(uuid.uuid4()), mini_app_action=action))
        except TaoBotRequestError as exc:
            log.info("the settings app was not published: %s", exc)
            account = str((await self._app_client.whoami())["account_id"])
            card = await self.bot.client.account_contact_card(account, display_name=self.say("settings"), kind="bot")
            return chat.reply_contact(card, text=self.say("add_settings"))
        return None

    @property
    def _app_client(self) -> TaoBotTokenClient:
        client = self.settings_bot.client if self.settings_bot else None
        assert isinstance(client, TaoBotTokenClient)
        return client

    async def publish(self) -> None:
        """The app's page: put anew into the one the owner has, or published when there is none."""
        page = (HERE / "app.html").read_text(encoding="utf-8")
        self.shown = (-1, "")
        if self.instance:
            try:
                await self._app_client.update_mini_app(self.instance, title=self.say("settings"), html=page)
                return
            except TaoBotRequestError as exc:
                if exc.status != 404:
                    raise
        made = await self._app_client.publish_mini_app(self.settings.owner, self.say("settings"), page, pinned=True)
        self.instance = str(made["instance_id"])

    async def on_event(self, event: dict[str, Any]) -> None:
        """Something the owner did in the app — or the server says so: nothing here may do more than the app can."""
        kind, error = str(event.get("type")), ""
        try:
            if kind == "rule.add":
                await self.add_rule(event)
            elif kind == "rule.delete":
                rules = (await self.taps("GET", "/api/rules"))["rules"]
                rule = next((rule for rule in rules if rule["id"] == event.get("rule")), None)
                if rule is not None:
                    await self.taps("DELETE", f"/api/rules/{rule['id']}")
                    await self.tell(self.say("rule_removed", rule=self.describe(rule)))
            elif kind in ("unlock", "setup"):
                await self.ask(kind, self.say(f"ask_{kind}"))
            elif kind == "telegram.setup":
                await self.ask("api_id", self.say("ask_api_id"))
            elif kind == "telegram.sign-in":
                await self.sign_in()
            elif kind in PHONE_EVENTS:
                method, path, body = PHONE_EVENTS[kind]
                await self.taps(method, path, body)
                if (what := kind.removeprefix("phone.")) in TEXTS["en"]:
                    self.said_locked = self.said_locked or what == "lock"  # no need to ask for the passphrase at once
                    await self.tell(self.say("changed", what=self.say(what)))
        except TapsError as exc:
            error = str(exc) if exc.status else self.say("down")
        except Exception as exc:  # noqa: BLE001 — not raised on: the event would come again and be done twice
            error = type(exc).__name__
            log.warning("%s from the app: %r", kind, exc)
        if event.get("id"):
            self.done = {"id": str(event["id"])[:64], "error": error}

    async def add_rule(self, event: dict[str, Any]) -> None:
        index = event["to"] if isinstance(event.get("to"), int) and event["to"] >= 0 else len(self.settings.people)
        name, account = self.settings.people[index]
        payload = {"to": account, **FIELDS, **({"ring": True} if event.get("ring") else {})}
        made = await self.taps("POST", "/api/rules", {
            "source": event.get("source"), "sender": event.get("sender"), "words": list(event.get("words") or []),
            "pattern": event.get("pattern"),
            "deliver": {"url": f"{self.settings.url}/match", "token": self.settings.webhook_token, "payload": json.dumps(payload)},
        })
        await self.tell(self.say("rule_added", rule=self.describe(made["rule"])))

    async def tell(self, text: str) -> None:
        await self.bot.send(self.settings.owner, text, push_behavior="suppress")

    def target(self, rule: dict[str, Any]) -> tuple[int | None, bool]:
        """Whom one of this bot's rules goes to, and whether it rings; (None, False) for a rule that posts elsewhere."""
        with contextlib.suppress(ValueError, KeyError, TypeError):
            if rule["deliver"]["url"] == f"{self.settings.url}/match":
                payload = json.loads(rule["deliver"]["payload"])
                accounts = [account for _, account in self.settings.people]
                return accounts.index(payload["to"]), bool(payload.get("ring"))
        return None, False

    def describe(self, rule: dict[str, Any]) -> str:
        to, _ = self.target(rule)
        parts = [self.say("calls" if rule["source"] == "call" else rule["source"]), plain(rule["sender"]) or self.say("anyone")]
        parts += [f"«{plain(word)}»" for word in rule["words"]] + ([f"/{plain(rule['pattern'])}/"] if rule["pattern"] else [])
        goes = self.settings.people[to][0] if to is not None else urlparse(rule["deliver"]["url"]).hostname
        return f"{' · '.join(parts)} → {goes}"

    async def view(self) -> dict[str, Any]:
        """What the app shows, and so what the server can read: no message, no number of a caller, no Telegram account."""
        view: dict[str, Any] = {"people": [name for name, _ in self.settings.people], "done": self.done}
        try:
            status, rules = await self.taps("GET", "/api/status"), await self.taps("GET", "/api/rules")
        except TapsError:
            return {**view, "online": False}
        await self.follow(status)
        phone, pairing = status["phone"], status["phone"]["pairing"]
        shown = []
        for rule in rules["rules"]:
            to, ring = self.target(rule)
            shown.append({**{key: rule[key] for key in ("id", "source", "sender", "words", "pattern")}, "to": to, "ring": ring,
                          "host": None if to is not None else urlparse(rule["deliver"]["url"]).hostname})
        return {
            **view, "online": True, "service": status["service"]["state"],
            "telegram": {"state": status["telegram"]["state"], "error": status["telegram"]["error"]},
            "phone": {"paired": bool(phone["address"]), **{key: phone[key] for key in ("name", "calls", "messages", "battery", "reconnecting", "error")},
                      "pairing": {key: pairing[key] for key in ("state", "machine", "passkey", "error")}},
            "rules": shown,
        }

    async def follow(self, status: dict[str, Any]) -> None:
        """What Taps waits for from the owner is asked in the chat: the passphrase after a start, Telegram's questions."""
        state = status["service"]["state"]
        if state == "locked" and not self.said_locked:
            self.said_locked = True
            await self.ask("unlock", self.say("ask_unlock"))
        elif state == "unlocked":
            self.said_locked = False
        telegram = status["telegram"]
        if self.signing_in and telegram["state"] == "asking" and not self.prompted:
            self.prompted = True
            prompt = telegram["prompt"]
            await self.ask("telegram", self.say("ask_telegram", prompt=". ".join([prompt["text"], *prompt["notes"]])))
        elif telegram["state"] == "running":
            self.signing_in = False

    async def show(self) -> None:
        view = await self.view()
        said = json.dumps(view, sort_keys=True)
        if not self.instance or self.settings_bot is None or said == self.shown[1]:
            return
        version = self.shown[0]
        try:
            for _ in range(2):
                if version < 0:
                    version = int((await self._app_client.mini_app_state(self.instance))["version"])
                try:
                    saved = await self._app_client.set_mini_app_state(self.instance, view, expected_version=version)
                    self.shown = (int(saved["version"]), said)
                    return
                except TaoBotRequestError as exc:
                    if exc.status != 409:
                        raise
                    version = -1
        except TaoBotRequestError as exc:
            if exc.status != 404:
                raise
            self.instance = ""  # the owner removed the app; /settings brings it back

    async def look_after(self) -> None:
        await self.bot.wait_ready()
        while self.settings.owner:
            try:
                await self.show()
            except Exception as exc:  # noqa: BLE001 — the server or the owner is out of reach for now
                log.warning("looking at Taps: %s", exc)
            self.look.clear()
            close = time.monotonic() < self.watch_until
            with contextlib.suppress(TimeoutError):
                await asyncio.wait_for(self.look.wait(), CLOSE_LOOK_SECONDS if close else IDLE_LOOK_SECONDS)

    async def take_events(self) -> None:
        assert self.settings_bot is not None
        await self.settings_bot.wait_ready()
        if self.instance:
            with contextlib.suppress(TaoBotRequestError):
                await self.publish()
        while True:
            try:
                events = (await self._app_client.mini_app_event_stream(wait=25))["events"]
                for event in events:
                    if event["instance_id"] == self.instance and event["sender_account_id"] == self.settings.owner and isinstance(event["event"], dict):
                        await self.on_event(event["event"])
                        self.watch()
                if events:
                    await self._app_client.ack_mini_app_event_stream(
                        [{"instance_id": event["instance_id"], "event_id": event["event_id"]} for event in events])
            except Exception as exc:  # noqa: BLE001 — tried again: the events stay until they are acknowledged
                log.warning("the settings app: %s", exc)
                await asyncio.sleep(5)

    # ── running ─────────────────────────────────────────────────────────────

    async def run(self) -> None:
        self.bot.parse_args()
        if self.bot.token:
            sys.exit("TAPS_BOT_TOKEN or TAO_BOT_TOKEN is set: this bot has to hold its own keys, or the server could read what it brings.")
        runner = web.AppRunner(self.web_app(), access_log=None)
        await runner.setup()
        async with asyncio.TaskGroup() as tasks:
            tasks.create_task(self.bot.run_async())
            await self.bot.wait_ready()
            self.calls = SignedCallTransport(self.bot.client, self.bot.client.keys)
            await web.TCPSite(runner, *self.settings.listen).start()
            log.info("taking matches on %s; people: %s", self.settings.url, ", ".join(name for name, _ in self.settings.people) or "nobody yet")
            tasks.create_task(self.look_after())
            if self.settings_bot is not None and self.settings.owner:
                self.settings_bot.message(lambda chat: self.say("settings_hint") if chat.account_id == self.settings.owner else None)
                tasks.create_task(self.settings_bot.run_async())
                tasks.create_task(self.take_events())


PHONE_EVENTS: dict[str, tuple[str, str, Any]] = {
    "lock": ("POST", "/api/lock", None),
    "phone.pair": ("POST", "/api/phone/pair", None),
    "phone.confirm": ("POST", "/api/phone/pair/confirm", {"accept": True}),
    "phone.refuse": ("POST", "/api/phone/pair/confirm", {"accept": False}),
    "phone.cancel": ("POST", "/api/phone/pair/cancel", None),
    "phone.reconnect": ("POST", "/api/phone/reconnect", None),
    "phone.forget": ("DELETE", "/api/phone", None),
}


def plain(text: Any) -> str:
    """Somebody else's words: they may not bring buttons of their own (``:::[…]``) into the chat."""
    return str(text or "").replace(":::", ":\u200b::").strip()


def caller(match: dict[str, Any]) -> str:
    name, number = plain(match.get("name")), plain(match.get("sender"))
    return f"{name} ({number})" if name and number and name != number else name or number or "?"


def message_text(match: dict[str, Any]) -> str:
    source = "SMS" if match.get("source") == "sms" else "Telegram"
    kind = plain(match.get("kind"))
    return f"**{plain(match.get('title')) or caller(match)}** · {source}\n{plain(match.get('text')) or f'[{kind}]'}"


def main() -> None:
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
    state = Path(os.environ.get("TAPS_BOT_STATE", "~/.local/share/taps-bot")).expanduser()
    state.mkdir(mode=0o700, parents=True, exist_ok=True)
    server = os.environ.get("TAO_SERVER") or sys.exit("Set TAO_SERVER to your TaoS server, https://chat.example.org")
    settings = Settings.from_env()
    bot = Bot(label=os.environ.get("TAPS_BOT_NAME", "Taps"), base_url=server, device_id="taps-bot",
              state_file=str(state / "bot.json"), env_prefix="TAPS_BOT")
    settings_bot = None
    if token := os.environ.get("TAPS_SETTINGS_BOT_TOKEN"):
        settings_bot = Bot(label=TEXTS[settings.language]["settings"], base_url=server, device_id="taps-settings-bot", token=token,
                           state_file=str(state / "settings.json"), env_prefix="TAPS_SETTINGS_BOT")
    with contextlib.suppress(KeyboardInterrupt):
        asyncio.run(TapsBot(settings, bot, settings_bot).run())


if __name__ == "__main__":
    main()
