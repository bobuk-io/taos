"""The rules and where what they match goes.

A rule names where something arrives (Telegram, SMS, calls), its sender, words and a pattern
(taps/rulebook.py), and a webhook: ``deliver = {"url", "payload", "token"}``. ``payload`` is a template
— JSON whose strings may hold ``{{text}}``, ``{{sender}}``, ``{{name}}``, ``{{title}}``, ``{{source}}``,
``{{kind}}``, ``{{date}}``, ``{{time}}``, ``{{id}}`` and ``{{rule}}`` (a string that is nothing but one
placeholder becomes the value itself, so ``"{{date}}"`` is a number); anything that is not JSON is sent as
plain text. ``token``, when set, goes as ``Authorization: Bearer``. Rules live in ``rules.json``.

A webhook's 2xx takes a match; a 4xx other than 408 and 429 refuses it for good; anything else, or no
answer, has it offered again later. Which (match, rule) pairs were delivered is kept, so a retry never
posts twice. What was forwarded lately — when, from where, by which rule, never the text — is kept in
memory for the page.
"""

from __future__ import annotations

import asyncio
import json
import logging
import re
import time
from collections import deque
from datetime import datetime
from pathlib import Path
from typing import Any
from urllib.parse import urlparse

import httpx

from taps import rulebook
from taps.common import Outcome, save_json
from taps.phone.rules import Call, Sms
from taps.phone.rules import Rule as PhoneRule
from taps.telegram.rules import Message
from taps.telegram.rules import Rule as TelegramRule

log = logging.getLogger(__name__)

DELIVERED_KEPT = 2000
ACTIVITY_KEPT = 50
MAX_PAYLOAD = 4000
PLACEHOLDER = re.compile(r"\{\{\s*(\w+)\s*\}\}")
DEFAULT_PAYLOAD = json.dumps({"source": "{{source}}", "sender": "{{sender}}", "name": "{{name}}", "chat": "{{title}}",
                              "text": "{{text}}", "date": "{{date}}", "id": "{{id}}"}, indent=1)


def event_values(source: str, event: Sms | Call | Message, title: str = "") -> dict[str, Any]:
    if isinstance(event, Message):
        values: dict[str, Any] = {"id": f"{event.chat_id}:{event.id}", "date": event.date, "sender": "", "name": "",
                                  "title": title, "text": event.text, "kind": event.kind}
    elif isinstance(event, Sms):
        values = {"id": event.id, "date": event.date, "sender": event.sender, "name": event.name, "title": "",
                  "text": event.text, "kind": "sms"}
    else:
        values = {"id": event.id, "date": event.date, "sender": event.number, "name": event.name, "title": "",
                  "text": "", "kind": "call"}
    values["source"] = source
    values["time"] = datetime.fromtimestamp(values["date"]).astimezone().isoformat(timespec="seconds")
    return values


def render(template: str, values: dict[str, Any]) -> tuple[bytes, str]:
    """The body to post and its content type."""
    def fill(text: str) -> str:
        return PLACEHOLDER.sub(lambda m: str(values.get(m.group(1), m.group(0))), text)

    def walk(node: Any) -> Any:
        if isinstance(node, str):
            whole = PLACEHOLDER.fullmatch(node.strip())
            if whole and whole.group(1) in values:
                return values[whole.group(1)]
            return fill(node)
        if isinstance(node, list):
            return [walk(item) for item in node]
        if isinstance(node, dict):
            return {key: walk(item) for key, item in node.items()}
        return node

    try:
        parsed = json.loads(template)
    except ValueError:
        return fill(template).encode(), "text/plain; charset=utf-8"
    return json.dumps(walk(parsed), ensure_ascii=False).encode(), "application/json"


def check_deliver(raw: Any) -> dict[str, str]:
    """ValueError saying what is wrong with a rule's webhook."""
    if not isinstance(raw, dict):
        raise ValueError("a rule needs somewhere to go: deliver = {url, payload, token}")
    url = str(raw.get("url") or "").strip()
    if urlparse(url).scheme not in ("http", "https") or not urlparse(url).netloc:
        raise ValueError(f"{url!r} is not an http(s) URL")
    payload = str(raw.get("payload") or DEFAULT_PAYLOAD)
    if len(payload) > MAX_PAYLOAD:
        raise ValueError(f"the payload template is longer than {MAX_PAYLOAD} characters")
    return {"url": url, "payload": payload, "token": str(raw.get("token") or "")}


def public(rule: dict[str, Any]) -> dict[str, Any]:
    """A rule as the page and the API show it: the webhook's token is only said to be there."""
    deliver = dict(rule.get("deliver") or {})
    deliver["token"] = bool(deliver.get("token"))
    return {**rule, "deliver": deliver}


class Activity:
    """What was forwarded lately, newest first: no text, only when, where from and what became of it."""

    def __init__(self) -> None:
        self.entries: deque[dict[str, Any]] = deque(maxlen=ACTIVITY_KEPT)

    def add(self, source: str, rule_id: str, sender: str, outcome: Outcome) -> None:
        self.entries.appendleft({"at": int(time.time()), "source": source, "rule": rule_id, "sender": sender,
                                 "outcome": outcome})


class Router:
    def __init__(self, data_dir: Path, activity: Activity) -> None:
        self.dir = data_dir
        self.rules_path = data_dir / "rules.json"
        self.delivered_path = data_dir / "delivered.json"
        self.activity = activity
        self.senders: dict[str, dict[str, Any]] = {}  # what the Telegram tap found for each rule's sender
        self.http = httpx.AsyncClient(timeout=30)
        self._lock = asyncio.Lock()

    def _write(self, path: Path, data: Any) -> None:
        self.dir.mkdir(mode=0o700, parents=True, exist_ok=True)
        save_json(path, data)
        path.chmod(0o600)

    def get(self, rule_id: str) -> dict[str, Any] | None:
        return next((rule for rule in self.all() if rule.get("id") == rule_id), None)

    def all(self) -> list[dict[str, Any]]:
        try:
            return list(json.loads(self.rules_path.read_text()).get("rules") or [])
        except FileNotFoundError:
            return []

    async def add(self, spec: dict[str, Any]) -> dict[str, Any]:
        deliver = check_deliver(spec.get("deliver"))
        rule = {**rulebook.make_rule(spec), "deliver": deliver}
        async with self._lock:
            self._write(self.rules_path, {"rules": [*self.all(), rule]})
        return rule

    async def remove(self, rule_id: str) -> None:
        async with self._lock:
            rules = self.all()
            kept = [rule for rule in rules if rule.get("id") != rule_id]
            if len(kept) == len(rules):
                raise LookupError("no such rule")
            self._write(self.rules_path, {"rules": kept})

    def telegram(self) -> _Side:
        return _Side(self, ("telegram",))

    def phone(self) -> _Side:
        return _Side(self, ("sms", "call"))

    def _delivered(self) -> dict[str, int]:
        try:
            return dict(json.loads(self.delivered_path.read_text()))
        except FileNotFoundError:
            return {}

    async def deliver(self, rule_id: str, values: dict[str, Any]) -> tuple[Outcome, Any]:
        """Post one match to its rule's webhook, once; the outcome and what the webhook answered (JSON)."""
        rule = next((r for r in self.all() if r.get("id") == rule_id), None)
        if rule is None:
            return "done", None  # removed meanwhile: nothing to deliver
        key = f"{values['source']}:{values['id']}:{rule_id}"
        if key in self._delivered():
            return "done", None
        deliver = rule["deliver"]
        host = urlparse(deliver["url"]).hostname  # what the log says: a webhook's whole URL is often a secret
        body, kind = render(deliver["payload"], {**values, "rule": rule_id})
        headers = {"Content-Type": kind, **({"Authorization": f"Bearer {deliver['token']}"} if deliver.get("token") else {})}
        try:
            response = await self.http.post(deliver["url"], content=body, headers=headers)
        except httpx.HTTPError as exc:
            log.warning("rule %s: the webhook at %s is unreachable: %s", rule_id, host, exc)
            return "retry", None
        if response.is_success:
            async with self._lock:
                delivered = self._delivered()  # read again: another match may have been taken meanwhile
                delivered[key] = int(time.time())
                for old in list(delivered)[:-DELIVERED_KEPT]:
                    del delivered[old]
                self._write(self.delivered_path, delivered)
            try:
                return "done", response.json()
            except ValueError:
                return "done", None
        if 400 <= response.status_code < 500 and response.status_code not in (408, 429):
            log.error("rule %s: the webhook at %s refused %s: %s", rule_id, host, values["id"], response.status_code)
            return "drop", None
        log.warning("rule %s: the webhook at %s answered %s", rule_id, host, response.status_code)
        return "retry", None


class _Side:
    """The rules of some sources, as a relay takes them."""

    def __init__(self, router: Router, sources: tuple[str, ...]) -> None:
        self.router, self.sources = router, sources
        self.answers: dict[str, tuple[str, Any]] = {}  # (rule, what its webhook answered), by match id: a call's room

    async def rules(self, phone: Any = None) -> tuple[list[Any], int]:
        parse = TelegramRule.from_json if self.sources == ("telegram",) else PhoneRule.from_json
        rules = []
        for raw in self.router.all():
            if raw.get("source") in self.sources:
                try:
                    rules.append(parse(raw))
                except (ValueError, KeyError) as exc:
                    log.error("rule %s: %s", raw.get("id"), exc)
        return rules, 30

    async def report(self, senders: dict[str, dict[str, Any]]) -> None:
        self.router.senders = dict(senders)

    async def forward(self, rule: Any, *event: Any) -> Outcome:
        if isinstance(rule, TelegramRule):
            title, message = event
            values = event_values("telegram", message, title)
        else:
            values = event_values(rule.source, event[0])
        outcome, answer = await self.router.deliver(rule.id, values)
        if answer is not None:
            self.answers[values["id"]] = (rule.id, answer)
        self.router.activity.add(values["source"], rule.id, values["title"] or values["name"] or values["sender"], outcome)
        return outcome
