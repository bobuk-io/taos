"""The daemon's logic against a fake account and fake rules and webhooks: what is forwarded, once, in order."""

from __future__ import annotations

import asyncio
from collections.abc import AsyncIterator
from datetime import UTC, datetime
from typing import Any

import pytest

from taps.telegram import relay as relay_module
from taps.common import Outcome
from taps.telegram.relay import Relay, State
from taps.telegram.rules import Message, Rule

T0 = 1_800_000_000  # the moment the first rule is made
BOT = 5550001


def rule(rule_id: str, sender: str = "@acme_bank_bot", words: tuple[str, ...] = ("1234",), created: int = T0) -> dict[str, Any]:
    return {"id": rule_id, "sender": sender, "words": list(words), "to": ["alice"],
            "created_at": datetime.fromtimestamp(created, UTC).isoformat()}


class FakeTelegram:
    def __init__(self) -> None:
        self.chats: dict[int, list[Message]] = {BOT: []}
        self.usernames = {"@acme_bank_bot": (BOT, "ACME Bank")}
        self.lookups: list[str] = []

    def say(self, chat_id: int, text: str, date: int, outgoing: bool = False, kind: str = "text") -> Message:
        listed = self.chats.setdefault(chat_id, [])
        message = Message(id=(len(listed) + 1) << 20, chat_id=chat_id, date=date, outgoing=outgoing, text=text, kind=kind)
        listed.append(message)
        return message

    async def resolve(self, sender: str) -> tuple[int, str]:
        self.lookups.append(sender)
        if sender not in self.usernames:
            raise LookupError("USERNAME_NOT_OCCUPIED")
        return self.usernames[sender]

    async def history(self, chat_id: int) -> AsyncIterator[Message]:
        for message in reversed(self.chats.get(chat_id, [])):
            yield message


class FakeBackend:
    def __init__(self) -> None:
        self.rule_list: list[dict[str, Any]] = []
        self.reports: list[dict[str, Any]] = []
        self.forwarded: list[tuple[str, str, int]] = []
        self.outcomes: list[Outcome] = []

    async def rules(self) -> tuple[list[Rule], int]:
        return [Rule.from_json(raw) for raw in self.rule_list], 30

    async def report(self, senders: dict[str, dict[str, Any]]) -> None:
        self.reports.append(senders)

    async def forward(self, rule: Rule, title: str, message: Message) -> Outcome:
        outcome = self.outcomes.pop(0) if self.outcomes else "done"
        if outcome == "done":
            self.forwarded.append((rule.id, title, message.id))
        return outcome


class Clock:
    def __init__(self) -> None:
        self.now = float(T0)

    def __call__(self) -> float:
        return self.now


@pytest.fixture
def world(tmp_path):
    telegram, backend, clock = FakeTelegram(), FakeBackend(), Clock()
    made = Relay(telegram, backend, State(tmp_path / "state.json"), clock=clock)
    return telegram, backend, clock, made


def test_a_rule_needs_all_its_words_and_its_pattern():
    otp = Rule.from_json(rule("r1", words=("Your OTP for card", "5678")))
    assert otp.matches("YOUR OTP for card *5678 is 123456")
    assert not otp.matches("Your OTP for card *1111 is 123456") and not otp.matches("Payment, card *5678")
    either = Rule.from_json({**rule("r2", words=("*1234",)), "pattern": r"списание|оплата"})
    assert either.matches("Карта *1234\nОПЛАТА 250 ₴") and not either.matches("Карта *1234: зачисление")
    across = Rule.from_json({**rule("r3", words=()), "pattern": r"card.*\d{6}"})
    assert across.matches("Card *5678\ncode 123456")
    assert Rule.from_json(rule("r4", words=())).matches("")
    assert Rule.from_json(rule("r5")).created == T0
    with pytest.raises(ValueError, match="bad pattern"):
        Rule.from_json({**rule("r6"), "pattern": "(oops"})


def test_a_message_is_its_text_or_its_caption():
    text = Message.from_td({"id": 1, "chat_id": 2, "date": 3, "content": {"@type": "messageText", "text": {"text": "hi"}}})
    photo = Message.from_td({"id": 1, "chat_id": 2, "date": 3, "is_outgoing": True,
                             "content": {"@type": "messagePhoto", "caption": {"text": "чек"}}})
    sticker = Message.from_td({"id": 1, "chat_id": 2, "date": 3, "content": {"@type": "messageSticker"}})
    assert (text.text, text.kind, text.outgoing) == ("hi", "text", False)
    assert (photo.text, photo.kind, photo.outgoing) == ("чек", "photo", True)
    assert (sticker.text, sticker.kind) == ("", "sticker")


async def test_only_new_incoming_matching_messages_are_forwarded_once(world):
    telegram, backend, clock, made = world
    telegram.say(BOT, "Карта *1234: покупка до правила", T0 - 60)
    backend.rule_list = [rule("r1")]
    clock.now = T0 + 10
    assert await made.refresh() == {BOT}
    assert backend.reports == [{"r1": {"chat_id": BOT, "title": "ACME Bank"}}]

    match = telegram.say(BOT, "Карта *1234: списание 250 ₴", T0 + 5)
    telegram.say(BOT, "Карта *1111: списание", T0 + 6)
    telegram.say(BOT, "1234 — это я написал", T0 + 7, outgoing=True)
    await made.sync(BOT)
    await made.sync(BOT)
    assert backend.forwarded == [("r1", "ACME Bank", match.id)]

    # Started again, it remembers where it stopped and asks nobody about the sender again.
    later = telegram.say(BOT, "*1234 оплата", T0 + 100)
    again = Relay(telegram, backend, State(made.state.path), clock=clock)
    await again.refresh()
    await again.sync(BOT)
    assert backend.forwarded[-1] == ("r1", "ACME Bank", later.id) and len(backend.forwarded) == 2
    assert telegram.lookups == ["@acme_bank_bot"]
    assert len(backend.reports) == 2  # the restarted relay reports once; an unchanged report is not sent again
    await again.refresh()
    assert len(backend.reports) == 2


async def test_a_new_rule_on_a_watched_chat_catches_what_came_since_it_was_made(world):
    telegram, backend, clock, made = world
    backend.rule_list = [rule("r1")]
    await made.refresh()
    telegram.say(BOT, "пополнение", T0 + 5)
    await made.sync(BOT)  # r1 has read past it

    backend.rule_list.append(rule("r2", words=("пополнение",), created=T0 + 1))
    clock.now = T0 + 40
    assert await made.refresh() == {BOT}
    await made.sync(BOT)
    assert [(r, m) for r, _, m in backend.forwarded] == [("r2", 1 << 20)]


async def test_a_message_is_offered_again_until_it_is_taken(world, monkeypatch):
    telegram, backend, clock, made = world
    slept: list[float] = []

    async def sleep(seconds: float) -> None:
        slept.append(seconds)

    monkeypatch.setattr(relay_module.asyncio, "sleep", sleep)
    backend.rule_list = [rule("r1", words=())]
    await made.refresh()
    first = telegram.say(BOT, "раз", T0 + 1)
    second = telegram.say(BOT, "два", T0 + 2)
    backend.outcomes = ["retry", "retry", "done", "drop"]
    await made.sync(BOT)
    assert slept == [5.0, 10.0]
    assert backend.forwarded == [("r1", "ACME Bank", first.id)]
    assert made.state.seen["r1"] == second.id  # a dropped message is not offered again


async def test_after_a_long_absence_only_the_last_days_are_forwarded(world):
    telegram, backend, clock, made = world
    backend.rule_list = [rule("r1", words=())]
    await made.refresh()
    telegram.say(BOT, "давно", T0 + 10)
    recent = telegram.say(BOT, "недавно", T0 + 9 * 24 * 3600)
    clock.now = T0 + 10 * 24 * 3600
    await made.sync(BOT)
    assert [m for _, _, m in backend.forwarded] == [recent.id]


async def test_an_unknown_sender_is_reported_and_looked_up_again_later(world):
    telegram, backend, clock, made = world
    backend.rule_list = [rule("r1", sender="@nobody_here")]
    assert await made.refresh() == set()
    assert backend.reports == [{"r1": {"error": "USERNAME_NOT_OCCUPIED"}}]
    await made.refresh()
    assert telegram.lookups == ["@nobody_here"]
    clock.now += relay_module.RESOLVE_AGAIN_SECONDS
    telegram.usernames["@nobody_here"] = (777, "Somebody")
    await made.refresh()
    assert telegram.lookups == ["@nobody_here", "@nobody_here"]
    assert backend.reports[-1] == {"r1": {"chat_id": 777, "title": "Somebody"}}


async def test_a_removed_rule_is_forgotten(world):
    telegram, backend, clock, made = world
    backend.rule_list = [rule("r1", words=())]
    await made.refresh()
    telegram.say(BOT, "x", T0 + 1)
    await made.sync(BOT)
    backend.rule_list = []
    await made.refresh()
    assert made.state.seen == {} and made.watched() == set()


async def test_an_outdated_daemon_drops_its_rules(world):
    telegram, backend, clock, made = world
    backend.rule_list = [rule("r1", words=())]
    await made.refresh()
    assert made.watched() == {BOT}

    async def outdated() -> tuple[list[Rule], int]:
        raise relay_module.OutOfDate("the rules are of format 3, this knows 2")

    backend.rules = outdated  # type: ignore[method-assign]
    task = asyncio.create_task(made.poll_forever())
    for _ in range(5):
        await asyncio.sleep(0)
    task.cancel()
    assert made.rules == [] and made.watched() == set()
