"""docs/protocol.md "Retired keys (December 2026)" in the bot library: the shared vectors
(``envelope_vectors.json`` ``retired_keys``; tao-core and Swift run them too), the window the inbox
check applies with the marks the pins keep, a chain replaced only by its continuation, v1 device
certificates only under the current key, and an envelope signed again under the current key."""

from __future__ import annotations

import asyncio
import json
import logging
from dataclasses import replace
from pathlib import Path
from typing import Any

import pytest
from cryptography.hazmat.primitives.asymmetric import x25519

from tao_bot import TaoBotClient, rotation
from tao_bot.app import envelope_signature_problem
from tao_bot.crypto import AccountKeys
from tao_bot.orders import chain_replacement
from tao_bot.pins import KeyPins
from tao_bot.protocol import MessageEnvelope, canonical_message

VECTORS = json.loads((Path(__file__).parent / "envelope_vectors.json").read_text())
RETIRED = VECTORS["retired_keys"]
ROTATION = VECTORS["key_rotation"]
DAY = 86_400_000


def _chain(value: list) -> list[rotation.KeyRotation]:
    chain = rotation.key_chain_from_json(value)
    assert chain is not None
    return chain


def _envelope(value: dict) -> MessageEnvelope:
    fields = {name: value.get(name) for name in MessageEnvelope.__dataclass_fields__ if name in value}
    return MessageEnvelope(**fields)


def _record(**extra: Any) -> dict[str, Any]:
    return {
        "signing_public_key": ROTATION["signing_public_key"],
        "encryption_public_key": ROTATION["encryption_public_key"],
        "key_chain": ROTATION["key_chain"],
        **extra,
    }


def test_the_window_constants() -> None:
    assert rotation.RETIRED_KEY_CLIENT_WINDOW_MS == RETIRED["client_window_ms"] == 7 * DAY


@pytest.mark.parametrize("case", RETIRED["envelopes"], ids=lambda case: case["name"])
def test_envelope_key_verdict(case: dict) -> None:
    verdict = rotation.envelope_key_verdict(
        _envelope(case["envelope"]),
        RETIRED["account_id"],
        RETIRED["signing_public_key"],
        _chain(RETIRED["key_chain"]),
        from_history=case["from_history"],
        learned_at={int(generation): at for generation, at in case["learned_at"].items()},
        now_ms=case["now"],
    )
    assert verdict == case["verdict"]
    assert (verdict in ("current", "retired")) is case["accept"]


@pytest.mark.parametrize("case", RETIRED["chain_replacement"], ids=lambda case: case["name"])
def test_chain_replacement(case: dict) -> None:
    assert chain_replacement(_chain(case["held"]), _chain(case["offered"])) == case["replacement"]


def test_the_inbox_check_closes_the_window_and_history_does_not() -> None:
    envelope = _envelope(ROTATION["envelopes"][0]["envelope"])  # the first key, before its retirement
    chain = _chain(ROTATION["key_chain"])
    key = ROTATION["signing_public_key"]
    learned = {1: 1_795_000_000_000, 2: 1_795_000_000_000}
    open_now = 1_795_000_000_000 + DAY
    closed_now = 1_795_000_000_000 + 8 * DAY
    assert envelope_signature_problem(envelope, key, chain, learned_at=learned, now_ms=open_now) is None
    problem = envelope_signature_problem(envelope, key, chain, learned_at=learned, now_ms=closed_now)
    assert problem == "a retired key, learned of more than 7 days ago"
    assert envelope_signature_problem(
        envelope, key, chain, from_history=True, learned_at=learned, now_ms=closed_now
    ) is None


def test_pins_mark_each_record_once_and_keep_the_marks_in_the_state() -> None:
    pins = KeyPins()
    pin, _ = pins.apply(ROTATION["account_id"], _record(), now=1.0, now_ms=1_000)
    assert pin.learned_at() == {1: 1_000, 2: 1_000}
    # Seen again later: the marks do not move.
    pin, _ = pins.apply(ROTATION["account_id"], _record(), now=2.0, now_ms=5_000)
    assert pin.learned_at() == {1: 1_000, 2: 1_000}
    restored = KeyPins.from_state(json.loads(json.dumps(pins.as_state())), now_ms=9_000)
    restored_pin = restored.get(ROTATION["account_id"])
    assert restored_pin is not None and restored_pin.learned_at() == {1: 1_000, 2: 1_000}


def test_a_chain_from_an_older_state_is_learned_at_the_update() -> None:
    pins = KeyPins()
    pins.apply(ROTATION["account_id"], _record(), now=1.0, now_ms=1_000)
    state = pins.as_state()
    for item in state.values():
        item.pop("chain_learned_at", None)
    restored = KeyPins.from_state(state, now_ms=7_000)
    pin = restored.get(ROTATION["account_id"])
    assert pin is not None and pin.learned_at() == {1: 7_000, 2: 7_000}


def test_a_pin_takes_only_a_continuation_of_its_chain(caplog: pytest.LogCaptureFixture) -> None:
    account_id = ROTATION["account_id"]
    forks = {case["name"]: case for case in RETIRED["chain_replacement"]}
    fork_last = forks["a fork at the last record, the same length"]["offered"]
    pins = KeyPins()
    held, _ = pins.apply(account_id, _record(), now=1.0, now_ms=1_000)
    # A fork at the last record ends at another key: the pinned one is not in it, the pin stays.
    gen2_fork_key = fork_last[-1]["signing_public_key"]
    fork_record = {
        "signing_public_key": gen2_fork_key,
        "encryption_public_key": fork_last[-1]["encryption_public_key"],
        "key_chain": fork_last,
    }
    with caplog.at_level(logging.WARNING, logger="tao_bot.pins"):
        pin, change = pins.apply(account_id, fork_record, now=2.0, now_ms=2_000)
    assert change is None
    assert pin.signing_public_key == held.signing_public_key and pin.key_chain == held.key_chain
    assert "two chains for one account" in caplog.text
    # A pin that holds only the first record takes the continuation, and marks the new record then.
    one = KeyPins()
    gen1 = ROTATION["keys"]["gen1"]
    one.apply(
        account_id,
        {
            "signing_public_key": gen1["signing_public_key"],
            "encryption_public_key": gen1["encryption_public_key"],
            "key_chain": ROTATION["key_chain"][:1],
        },
        now=1.0,
        now_ms=1_000,
    )
    pin, change = one.apply(account_id, _record(), now=2.0, now_ms=3_000)
    assert change is not None and change.signed
    assert pin.key_chain == ROTATION["key_chain"]
    assert pin.learned_at() == {1: 1_000, 2: 3_000}


def test_a_stale_shorter_chain_changes_nothing(caplog: pytest.LogCaptureFixture) -> None:
    account_id = ROTATION["account_id"]
    pins = KeyPins()
    held, _ = pins.apply(account_id, _record(), now=1.0, now_ms=1_000)
    # A shorter answer the pinned chain continues (a stale broker) is no replacement, and no conflict.
    gen1 = ROTATION["keys"]["gen1"]
    stale = {
        "signing_public_key": gen1["signing_public_key"],
        "encryption_public_key": gen1["encryption_public_key"],
        "key_chain": ROTATION["key_chain"][:1],
    }
    with caplog.at_level(logging.WARNING, logger="tao_bot.pins"):
        pin, change = pins.apply(account_id, stale, now=2.0, now_ms=2_000)
    assert change is None
    assert pin.signing_public_key == held.signing_public_key
    assert pin.key_chain == held.key_chain and pin.learned_at() == {1: 1_000, 2: 1_000}
    assert "two chains" not in caplog.text


def test_a_v1_certificate_counts_only_under_the_current_key() -> None:
    first = AccountKeys.generate()
    mac = replace(first, device_private_key=x25519.X25519PrivateKey.generate())
    phone = replace(first, device_private_key=x25519.X25519PrivateKey.generate())
    old_phone_cert = phone.device_key_certificate("phone")
    mac_cert = mac.device_key_certificate("mac")
    devices = [
        rotation.RotationDevice("mac", mac_cert["public_key"], mac_cert["signature"]),
        rotation.RotationDevice("phone", old_phone_cert["public_key"], old_phone_cert["signature"]),
    ]
    rotated, body, _ = mac.rotate(devices=devices, key_chain=[], own_device_id="mac")
    record = rotation.KeyRotation.from_json(body["rotation"])
    assert record is not None
    # The phone took no new certificate since: its v1 certificate is under the retired first key.
    _, body2, left_out = rotated.rotate(devices=devices, key_chain=[record], own_device_id="mac")
    assert left_out == ["phone"] and body2["packages"] == []
    # Certified again under the current key, it gets its package.
    recertified = replace(rotated, device_private_key=phone.device_private_key).device_key_certificate("phone")
    devices[1] = rotation.RotationDevice("phone", recertified["public_key"], recertified["signature"])
    _, body3, left_out = rotated.rotate(devices=devices, key_chain=[record], own_device_id="mac")
    assert left_out == [] and [item["device_id"] for item in body3["packages"]] == ["phone"]


def test_an_envelope_is_signed_again_under_the_current_key() -> None:
    first = AccountKeys.generate()
    bob = AccountKeys.generate()
    envelope = first.message_envelope(
        sender_device_id="bot", recipient_account_id=bob.account_id,
        recipient_encryption_public_key=bob.encryption_public_key, plaintext=b'{"text":"hi"}',
    )
    rotated, _, _ = first.rotate(devices=[], key_chain=[], own_device_id="bot")
    again = rotated.signed_by_current_key(envelope)
    assert again.envelope_signature != envelope.envelope_signature
    assert replace(again, envelope_signature="") == replace(envelope, envelope_signature="")
    rotation_verifies = rotation._verifies(  # noqa: SLF001
        rotated.signing_public_key, canonical_message(again).encode(), again.envelope_signature
    )
    assert rotation_verifies
    # Already under the current key: unchanged.
    assert rotated.signed_by_current_key(again) is again
    # Still opens for its recipient: nothing was sealed again.
    assert bob.decrypt_from_payload(again) == b'{"text":"hi"}'


def test_the_client_signs_queued_envelopes_again_before_they_go() -> None:
    first = AccountKeys.generate()
    bob = AccountKeys.generate()
    envelope = first.message_envelope(
        sender_device_id="bot", recipient_account_id=bob.account_id,
        recipient_encryption_public_key=bob.encryption_public_key, plaintext=b'{"text":"queued"}',
    )
    rotated, _, _ = first.rotate(devices=[], key_chain=[], own_device_id="bot")
    client = TaoBotClient("http://127.0.0.1:1", rotated, "bot")
    sent: list[bytes] = []

    async def fake_request(**kwargs: Any) -> dict[str, Any]:
        sent.append(kwargs["body"])
        return {}

    client._request = fake_request  # type: ignore[method-assign]  # noqa: SLF001
    asyncio.run(client.send_message(envelope))
    asyncio.run(client.send_group_message("grp_" + "a" * 22, [envelope]))
    body = json.loads(sent[0])
    assert body["message_id"] == envelope.message_id
    assert rotation._verifies(  # noqa: SLF001
        rotated.signing_public_key, canonical_message(envelope).encode(), body["envelope_signature"]
    )
    copy = json.loads(sent[1])["copies"][0]
    assert copy["message_id"] == envelope.message_id
    assert rotation._verifies(  # noqa: SLF001
        rotated.signing_public_key, canonical_message(envelope).encode(), copy["envelope_signature"]
    )
