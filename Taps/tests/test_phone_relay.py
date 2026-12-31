"""The daemon's logic against a fake phone and fake rules and webhooks: what is forwarded, once, in order."""

from __future__ import annotations

import asyncio
from datetime import UTC, datetime
from typing import Any

import pytest

from taps.phone import relay as relay_module
from taps.phone.device import parse_bmessage, parse_timestamp
from taps.common import Outcome
from taps.phone.relay import Relay, State
from taps.phone.rules import Call, Listed, Rule, Sms, same_number

T0 = 1_800_000_000  # the moment the first rule is made


def rule(rule_id: str, source: str = "sms", sender: str = "ACMEBANK", words: tuple[str, ...] = (),
         pattern: str = "", created: int = T0) -> dict[str, Any]:
    return {"id": rule_id, "source": source, "sender": sender, "words": list(words), "pattern": pattern,
            "to": ["alice"], "created_at": datetime.fromtimestamp(created, UTC).isoformat()}


class FakePhone:
    def __init__(self) -> None:
        self.name = "Old iPhone"
        self.calls_connected = True
        self.messages_connected = True
        self.messages: list[Sms] = []
        self.fetched: list[str] = []

    def receive(self, text: str, date: int, sender: str = "ACMEBANK", name: str = "") -> Sms:
        sms = Sms(id=f"message{len(self.messages) + 1}", date=date, sender=sender, name=name, text=text)
        self.messages.append(sms)
        return sms

    async def inbox(self) -> list[Listed]:
        return [Listed(m.id, m.date, m.sender, m.name) for m in reversed(self.messages)]

    async def message(self, listed: Listed) -> Sms:
        self.fetched.append(listed.id)
        return next(m for m in self.messages if m.id == listed.id)


class FakeBackend:
    def __init__(self) -> None:
        self.rule_list: list[dict[str, Any]] = []
        self.polled: list[tuple[str, bool, bool]] = []
        self.forwarded: list[tuple[str, str]] = []
        self.outcomes: list[Outcome] = []

    async def rules(self, phone: Any) -> tuple[list[Rule], int]:
        self.polled.append((phone.name, phone.calls_connected, phone.messages_connected))
        return [Rule.from_json(raw) for raw in self.rule_list], 30

    async def forward(self, rule: Rule, event: Sms | Call) -> Outcome:
        outcome = self.outcomes.pop(0) if self.outcomes else "done"
        if outcome == "done":
            self.forwarded.append((rule.id, event.id))
        return outcome


class Clock:
    def __init__(self) -> None:
        self.now = float(T0)

    def __call__(self) -> float:
        return self.now


@pytest.fixture
def world(tmp_path):
    phone, backend, clock = FakePhone(), FakeBackend(), Clock()
    made = Relay(phone, backend, State(tmp_path / "state.json"), clock=clock)
    return phone, backend, clock, made


def test_a_rule_wants_its_sender_its_words_and_its_pattern():
    otp = Rule.from_json(rule("r1", words=("OTP", "5678"), pattern=r"\b\d{6}\b"))
    assert otp.wants_sender("ACMEBANK", "") and otp.wants_sender("acmebank", "")
    assert not otp.wants_sender("operator", "")
    assert otp.matches("Your OTP for card *5678: 123456")
    assert not otp.matches("Your OTP for card *1111: 123456") and not otp.matches("OTP *5678: 12345")

    mom = Rule.from_json(rule("r2", sender="Мама"))
    assert mom.wants_sender("+447700900123", "Мама") and not mom.wants_sender("+447700900123", "")
    number = Rule.from_json(rule("r3", source="call", sender="+447700900123"))
    assert number.wants_sender("07700900123", "") and number.wants_sender("+44 7700 900123", "Мама")
    assert not number.wants_sender("+447700900124", "") and not number.wants_sender("", "")
    assert Rule.from_json(rule("r4", source="call", sender="")).wants_sender("", "")
    assert same_number("5555", "5555") and not same_number("5555", "15555")

    with pytest.raises(ValueError, match="unknown source"):
        Rule.from_json(rule("r5", source="telegram"))
    with pytest.raises(ValueError, match="bad pattern"):
        Rule.from_json(rule("r6", pattern="(oops"))


def test_a_bmessage_gives_its_sender_and_text():
    raw = (
        "BEGIN:BMSG\r\nVERSION:1.0\r\nSTATUS:UNREAD\r\nTYPE:SMS_GSM\r\nFOLDER:TELECOM/MSG/INBOX\r\n"
        "BEGIN:VCARD\r\nVERSION:2.1\r\nN;CHARSET=UTF-8:Петренко;Мама\r\nTEL:+447700900123\r\nEND:VCARD\r\n"
        "BEGIN:BENV\r\nBEGIN:BBODY\r\nCHARSET:UTF-8\r\nLENGTH:60\r\nBEGIN:MSG\r\nКод 123456\r\nне сообщайте\r\nEND:MSG\r\n"
        "END:BBODY\r\nEND:BENV\r\nEND:BMSG\r\n"
    )
    assert parse_bmessage(raw) == ("+447700900123", "Мама Петренко", "Код 123456\nне сообщайте")
    assert parse_bmessage("BEGIN:MSG\nhi\nEND:MSG\n") == ("", "", "hi")


def test_a_map_timestamp_is_the_phones_local_time_unless_it_says_otherwise():
    assert parse_timestamp("20261030T172432Z") == int(datetime(2026, 10, 30, 17, 24, 32, tzinfo=UTC).timestamp())
    assert parse_timestamp("20261030T192432+0200") == parse_timestamp("20261030T172432Z")
    assert parse_timestamp("20261030T172432") == int(datetime(2026, 10, 30, 17, 24, 32).timestamp())
    with pytest.raises(ValueError):
        parse_timestamp("yesterday")


async def test_only_new_matching_sms_are_forwarded_once_and_only_they_are_fetched(world):
    phone, backend, clock, made = world
    phone.receive("Your OTP for card *5678: 111111 (before the rule)", T0 - 60)
    backend.rule_list = [rule("r1", words=("OTP", "5678"))]
    clock.now = T0 + 10
    await made.refresh()
    assert backend.polled == [("Old iPhone", True, True)]

    match = phone.receive("Your OTP for card *5678: 123456", T0 + 5)
    phone.receive("Your OTP for card *1111: 654321", T0 + 6)
    phone.receive("4 ГБ за 1 грн!", T0 + 7, sender="operator")
    await made.sync()
    await made.sync()
    assert backend.forwarded == [("r1", match.id)]
    assert phone.fetched == ["message2", "message3"]  # never the one before the rule, nor operator's

    # Started again, it remembers what it has weighed.
    later = phone.receive("Your OTP for card *5678: 777777", T0 + 100)
    again = Relay(phone, backend, State(made.state.path), clock=clock)
    await again.refresh()
    await again.sync()
    assert backend.forwarded == [("r1", match.id), ("r1", later.id)]
    assert phone.fetched.count("message2") == 1


async def test_a_new_rule_weighs_what_came_since_it_was_made(world):
    phone, backend, clock, made = world
    backend.rule_list = [rule("r1", words=("OTP",))]
    await made.refresh()
    sms = phone.receive("Зачисление 500 ₴", T0 + 5)
    await made.sync()  # r1 has weighed it and let it go
    assert backend.forwarded == []

    backend.rule_list.append(rule("r2", words=("Зачисление",), created=T0 + 1))
    clock.now = T0 + 40
    assert await made.refresh()  # a new SMS rule: the inbox is read again
    await made.sync()
    assert backend.forwarded == [("r2", sms.id)]


async def test_an_sms_is_offered_again_until_it_is_taken(world, monkeypatch):
    phone, backend, clock, made = world
    slept: list[float] = []

    async def sleep(seconds: float) -> None:
        slept.append(seconds)

    monkeypatch.setattr(relay_module.asyncio, "sleep", sleep)
    backend.rule_list = [rule("r1", sender="")]
    await made.refresh()
    first = phone.receive("раз", T0 + 1)
    phone.receive("два", T0 + 2, sender="operator")
    backend.outcomes = ["retry", "retry", "done", "drop"]
    await made.sync()
    assert slept == [5.0, 10.0]
    assert backend.forwarded == [("r1", first.id)]
    await made.sync()  # a dropped message is not offered again
    assert backend.forwarded == [("r1", first.id)]


async def test_after_a_long_absence_only_the_last_days_are_forwarded(world):
    phone, backend, clock, made = world
    backend.rule_list = [rule("r1", sender="")]
    await made.refresh()
    phone.receive("давно", T0 + 10)
    recent = phone.receive("недавно", T0 + 9 * 24 * 3600)
    clock.now = T0 + 10 * 24 * 3600
    await made.sync()
    assert [event for _, event in backend.forwarded] == [recent.id]


async def test_nothing_is_read_while_the_messages_are_not_connected(world):
    phone, backend, clock, made = world
    backend.rule_list = [rule("r1", sender="")]
    phone.messages_connected = False
    await made.refresh()
    phone.receive("x", T0 + 1)
    await made.sync()
    assert backend.forwarded == [] and backend.polled == [("Old iPhone", True, False)]


async def test_a_ringing_call_goes_to_the_call_rules_that_want_its_caller(world):
    phone, backend, clock, made = world
    backend.rule_list = [rule("r1", source="call", sender=""), rule("r2", source="call", sender="07700900123"),
                         rule("r3", sender="")]
    await made.refresh()
    await made.ring(Call(id="call-1", date=T0 + 5, number="+447700900123", name=""))
    await made.ring(Call(id="call-2", date=T0 + 6, number="", name=""))
    await made.ring(Call(id="call-0", date=T0 - 5, number="", name=""))  # before the rules were made
    assert backend.forwarded == [("r1", "call-1"), ("r2", "call-1"), ("r1", "call-2")]


async def test_an_outdated_daemon_drops_its_rules(world):
    phone, backend, clock, made = world
    backend.rule_list = [rule("r1", sender="")]
    await made.refresh()

    async def outdated(phone: Any) -> tuple[list[Rule], int]:
        raise relay_module.OutOfDate("the rules are of format 2, this knows 1")

    backend.rules = outdated  # type: ignore[method-assign]
    task = asyncio.create_task(made.poll_forever())
    for _ in range(5):
        await asyncio.sleep(0)
    task.cancel()
    assert made.rules == []


async def test_every_sms_and_call_goes_into_the_log_once_with_what_forwarded_it(tmp_path):
    phone, backend, clock = FakePhone(), FakeBackend(), Clock()
    logged: list[dict[str, Any]] = []

    class Log:
        def add(self, entry: dict[str, Any], now: float | None = None) -> bool:
            logged.append(entry)
            return True

    phone.receive("before the log began", T0 - 600)
    made = Relay(phone, backend, State(tmp_path / "state.json", now=T0), clock=clock, journal=Log())
    backend.rule_list = [rule("r1", words=("OTP",)), rule("r2", source="call", sender="")]
    await made.refresh()
    otp = phone.receive("Your OTP 123456", T0 + 5)
    other = phone.receive("4 ГБ за 1 грн", T0 + 6, sender="operator")
    await made.sync()
    await made.sync()
    await made.ring(Call(id="call-1", date=T0 + 7, number="+447700900123", name=""))
    assert [(e["kind"], e.get("text"), e["forwarded"]) for e in logged] == [
        ("sms", otp.text, ["r1"]), ("sms", other.text, []), ("call", None, ["r2"])]
    assert logged[2]["number"] == "+447700900123"
    assert phone.fetched == ["message2", "message3"]  # not the one from before the log began


def test_the_address_book_names_a_number_however_it_is_written():
    from taps.phone.contacts import Contacts, parse_vcards

    cards = ("BEGIN:VCARD\r\nVERSION:3.0\r\nN:Doe;Jane;;;\r\nFN:Jane Doe\r\nTEL;TYPE=CELL:+44 7700 900123\r\n"
             "TEL;TYPE=HOME:020 7946 0000\r\nEND:VCARD\r\nBEGIN:VCARD\r\nVERSION:3.0\r\nN:Bank;ACME;;;\r\n"
             "TEL:5555\r\nEND:VCARD\r\nBEGIN:VCARD\r\nVERSION:3.0\r\nFN:Nobody\r\nEND:VCARD\r\n"
             "BEGIN:VCARD\r\nVERSION:3.0\r\nFN:Very Long\r\n Name\r\nTEL:+44 7700 900999\r\nEND:VCARD\r\n")
    book = Contacts()
    book.replace(parse_vcards(cards))
    assert book.name("07700900123") == "Jane Doe" and book.name("+447700900123") == "Jane Doe"
    assert book.name("02079460000") == "Jane Doe" and book.name("5555") == "ACME Bank"
    assert book.name("+447700900999") == "Very LongName" and book.name("+15550000000") == "" and book.name("") == ""
    assert len(book) == 4
