"""Rules and their webhooks: a rule's checks, the payload template, and each match posted once."""

from __future__ import annotations

import asyncio
import json
from typing import Any

import httpx
import pytest

from taps import rulebook
from taps.phone.rules import Call, Sms
from taps.router import DEFAULT_PAYLOAD, Activity, Router, check_deliver, event_values, public, render
from taps.telegram.rules import Message

HOOK = {"url": "https://hooks.example/in", "payload": DEFAULT_PAYLOAD, "token": "s3cret"}


class Server:
    """A fake webhook: records what it got, answers from a list (or 200 {} once it runs out)."""

    def __init__(self) -> None:
        self.requests: list[tuple[str, dict[str, str], bytes]] = []
        self.answers: list[httpx.Response] = []

    def __call__(self, request: httpx.Request) -> httpx.Response:
        self.requests.append((request.url.path, dict(request.headers), request.content))
        return self.answers.pop(0) if self.answers else httpx.Response(200, json={})


@pytest.fixture
def world(tmp_path):
    server = Server()
    router = Router(tmp_path, Activity())
    router.http = httpx.AsyncClient(transport=httpx.MockTransport(server))
    return router, server


def test_a_rule_is_checked_before_it_is_kept():
    made = rulebook.make_rule({"source": "sms", "sender": " +44 (7700) 900-123 ", "words": [" OTP ", "OTP", ""]})
    assert (made["sender"], made["words"]) == ("+447700900123", ["OTP"])
    assert rulebook.make_rule({"source": "telegram", "sender": "https://t.me/Acme_Bank_Bot"})["sender"] == "@acme_bank_bot"
    for spec, error in [({"source": "fax"}, "source must be one of"), ({"source": "call", "words": ["x"]}, "a call has no text"),
                        ({"source": "sms", "pattern": "(oops"}, "not a valid regular expression"),
                        ({"source": "telegram", "sender": "Acme Bank"}, "not a Telegram @username")]:
        with pytest.raises(ValueError, match=error):
            rulebook.make_rule(spec)
    for deliver, error in [(None, "somewhere to go"), ({"url": "ftp://x"}, "not an http"), ({"url": "https://"}, "not an http"),
                           ({"url": "https://x.example", "payload": "x" * 5000}, "longer than")]:
        with pytest.raises(ValueError, match=error):
            check_deliver(deliver)
    assert check_deliver({"url": " https://x.example/h "})["payload"] == DEFAULT_PAYLOAD


def test_the_payload_template_fills_strings_and_keeps_numbers():
    values = {"text": 'say "hi"\n', "sender": "ACMEBANK", "date": 1_800_000_000, "source": "sms"}
    body, kind = render('{"to": ["alice"], "msg": "{{sender}}: {{text}}", "at": "{{date}}", "keep": "{{nothing}}"}', values)
    assert kind == "application/json"
    assert json.loads(body) == {"to": ["alice"], "msg": 'ACMEBANK: say "hi"\n', "at": 1_800_000_000, "keep": "{{nothing}}"}
    assert render("From {{sender}}: {{text}}", values) == (b'From ACMEBANK: say "hi"\n', "text/plain; charset=utf-8")


async def test_a_match_goes_to_its_rules_webhook_once(world):
    router, server = world
    rule = await router.add({"source": "sms", "sender": "ACMEBANK", "words": ["OTP"], "deliver": HOOK})
    assert public(rule)["deliver"]["token"] is True and router.all()[0]["deliver"]["token"] == "s3cret"
    side = router.phone()
    [parsed], _ = await side.rules()
    sms = Sms(id="message7", date=1_800_000_000, sender="ACMEBANK", name="", text="OTP 123456")

    server.answers = [httpx.Response(503)]
    assert await side.forward(parsed, sms) == "retry"
    server.answers = [httpx.Response(200, json={"bridge": {"room": "r"}})]
    assert await side.forward(parsed, sms) == "done"
    assert await side.forward(parsed, sms) == "done"  # once more: not posted again
    assert len(server.requests) == 2 and side.answers == {"message7": (rule["id"], {"bridge": {"room": "r"}})}
    path, headers, body = server.requests[-1]
    assert path == "/in" and headers["authorization"] == "Bearer s3cret" and headers["content-type"] == "application/json"
    assert json.loads(body) == {"source": "sms", "sender": "ACMEBANK", "name": "", "chat": "", "text": "OTP 123456",
                                "date": 1_800_000_000, "id": "message7"}
    assert [e["outcome"] for e in router.activity.entries] == ["done", "done", "retry"]

    server.answers = [httpx.Response(410)]
    call_rule = await router.add({"source": "call", "deliver": {"url": "https://hooks.example/calls", "payload": "{{sender}} calls"}})
    rules, _ = await side.rules()
    call = Call(id="call-1", date=1_800_000_000, number="+447700900123", name="")
    assert await side.forward(next(r for r in rules if r.id == call_rule["id"]), call) == "drop"
    assert server.requests[-1][2] == b"+447700900123 calls"

    await router.remove(rule["id"])
    with pytest.raises(LookupError):
        await router.remove(rule["id"])
    assert await side.forward(parsed, Sms("m8", 1, "ACMEBANK", "", "OTP")) == "done"  # removed: nothing to deliver
    assert len(server.requests) == 3


async def test_a_telegram_match_carries_its_chat(world):
    router, server = world
    await router.add({"source": "telegram", "sender": "@acme_bank_bot", "deliver": HOOK})
    side = router.telegram()
    [rule], _ = await side.rules()
    message = Message(id=5, chat_id=42, date=1_800_000_000, outgoing=False, text="Card *1234", kind="text")
    assert await side.forward(rule, "ACME Bank", message) == "done"
    sent: dict[str, Any] = json.loads(server.requests[-1][2])
    assert (sent["chat"], sent["id"], sent["source"]) == ("ACME Bank", "42:5", "telegram")
    await side.report({rule.id: {"chat_id": 42, "title": "ACME Bank"}})
    assert router.senders == {rule.id: {"chat_id": 42, "title": "ACME Bank"}}


async def test_matches_posted_at_the_same_time_are_all_remembered(world):
    router, server = world
    rule = await router.add({"source": "sms", "deliver": HOOK})
    both_in = asyncio.Barrier(2)

    async def slow(request: httpx.Request) -> httpx.Response:
        await both_in.wait()
        return httpx.Response(200, json={})

    router.http = httpx.AsyncClient(transport=httpx.MockTransport(slow))
    values = [event_values("sms", Sms(f"m{n}", 1_800_000_000, "ACMEBANK", "", "OTP")) for n in (1, 2)]
    await asyncio.wait_for(asyncio.gather(*(router.deliver(rule["id"], each) for each in values)), 5)
    assert set(json.loads(router.delivered_path.read_text())) == {f"sms:m{n}:{rule['id']}" for n in (1, 2)}


async def test_the_log_does_not_say_a_webhooks_whole_url(world, caplog):
    router, server = world
    rule = await router.add({"source": "sms", "deliver": {"url": "https://user:pass@hooks.example/services/T0/s3cret"}})
    values = event_values("sms", Sms("m1", 1_800_000_000, "ACMEBANK", "", "OTP"))
    for status, outcome in ((503, "retry"), (410, "drop")):
        server.answers = [httpx.Response(status)]
        assert await router.deliver(rule["id"], values) == (outcome, None)
    assert "hooks.example" in caplog.text and "s3cret" not in caplog.text and "pass" not in caplog.text
