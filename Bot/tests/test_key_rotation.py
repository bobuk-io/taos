"""docs/protocol.md "Key rotation and device keys (schema 32)" on the shared vectors
(`tests/envelope_vectors.json`, ``key_rotation``; tao-core, Swift and the broker run them too): the
chain that holds and the ones that must not, the retired keys and their envelopes, device key
certificates, the package byte for byte, and a whole rotation between two of an account's devices."""

from __future__ import annotations

import asyncio
import json
import logging
from dataclasses import replace
from pathlib import Path
from typing import Any
from unittest import mock

import pytest
from websockets.datastructures import Headers
from websockets.exceptions import InvalidStatus
from websockets.http11 import Response
from cryptography.hazmat.primitives.asymmetric import x25519

import tao_bot.app as app_module
from tao_bot import KeysReissued, TaoBotClient, rotation
from tao_bot.app import TaoBotApp
from tao_bot.client import request_error
from tao_bot.crypto import AccountKeys, read_transfer_payload
from tao_bot.pins import KeyPins
from tao_bot.protocol import MessageEnvelope, b64decode, b64encode

VECTORS = json.loads((Path(__file__).parent / "envelope_vectors.json").read_text())
ROTATION = VECTORS["key_rotation"]


def _chain(value: list) -> list[rotation.KeyRotation]:
    chain = rotation.key_chain_from_json(value)
    assert chain is not None
    return chain


def _keys(name: str) -> AccountKeys:
    item = ROTATION["keys"][name]
    return AccountKeys.from_private_key_bytes(
        signing_private_key=b64decode(item["signing_private_key"]),
        encryption_private_key=b64decode(item["encryption_private_key"]),
    )


def _envelope(value: dict) -> MessageEnvelope:
    fields = {name: value.get(name) for name in MessageEnvelope.__dataclass_fields__ if name in value}
    return MessageEnvelope(**fields)


def test_the_chain_holds_and_its_canon_matches() -> None:
    chain = _chain(ROTATION["key_chain"])
    assert rotation.canonical_of(ROTATION["account_id"], chain[0]) == ROTATION["canonical_of_first"]
    assert (
        rotation.key_chain_problem(
            ROTATION["account_id"], chain, ROTATION["signing_public_key"], ROTATION["encryption_public_key"]
        )
        is None
    )
    assert [
        {"key": key, "retired_at": retired}
        for key, retired in rotation.signing_keys(chain, ROTATION["signing_public_key"])
    ] == ROTATION["signing_keys"]


def test_the_broken_chains_do_not_hold() -> None:
    for case in ROTATION["invalid_chains"]:
        problem = rotation.key_chain_problem(
            case["account_id"],
            _chain(case["key_chain"]),
            case["signing_public_key"],
            case["encryption_public_key"],
        )
        assert problem == case["problem"], case["why"]


def test_retired_keys_verify_only_what_they_signed_before_they_were_retired() -> None:
    chain = _chain(ROTATION["key_chain"])
    for case in ROTATION["envelopes"]:
        problem = rotation.envelope_chain_problem(
            _envelope(case["envelope"]), ROTATION["account_id"], ROTATION["signing_public_key"], chain
        )
        assert (problem is None) == case["valid"], case["why"]


def test_device_key_certificates() -> None:
    keys = [item["key"] for item in ROTATION["signing_keys"]]
    account = ROTATION["account_id"]
    assert rotation.canonical_device_key(
        account, "alice-mac", ROTATION["device_key"]["valid"][0]["public_key"]
    ) == ROTATION["device_key"]["canonical_of_first"]
    for case in ROTATION["device_key"]["valid"]:
        assert rotation.device_key_verifies(account, case["device_id"], case["public_key"], case["signature"], keys)
    for case in ROTATION["device_key"]["invalid"]:
        assert not rotation.device_key_verifies(
            account, case["device_id"], case["public_key"], case["signature"], keys
        ), case["why"]


def test_the_package_seals_byte_for_byte_and_opens() -> None:
    case = ROTATION["package"]
    account = ROTATION["account_id"]
    assert rotation.key_package_aad(account, case["device_id"], case["key_generation"]).decode() == case["aad"]
    package = rotation.seal_key_package(
        case["device_public_key"],
        account_id=account,
        device_id=case["device_id"],
        key_generation=case["key_generation"],
        plaintext=case["plaintext"].encode(),
        ephemeral_private_key=x25519.X25519PrivateKey.from_private_bytes(b64decode(case["ephemeral_private_key"])),
        nonce=b64decode(case["nonce"]),
    )
    assert json.loads(b64decode(package))["ciphertext"] == case["sealed"]
    device = x25519.X25519PrivateKey.from_private_bytes(b64decode(case["device_private_key"]))
    opened = rotation.open_key_package(
        device, case["response"]["package"], account_id=account, device_id=case["device_id"], key_generation=2
    )
    assert opened == json.loads(case["plaintext"])
    wrong = x25519.X25519PrivateKey.from_private_bytes(b64decode(case["wrong_device_private_key"]))
    with pytest.raises(ValueError):
        rotation.open_key_package(
            wrong, case["response"]["package"], account_id=account, device_id=case["device_id"], key_generation=2
        )
    with pytest.raises(ValueError):
        rotation.open_key_package(
            device, case["response"]["package"], account_id=account, device_id="alice-phone", key_generation=2
        )


def _holder() -> AccountKeys:
    case = ROTATION["package"]
    holder = case["holder"]
    return AccountKeys(
        signing_private_key=AccountKeys.from_private_key_bytes(
            signing_private_key=b64decode(holder["signing_private_key"]),
            encryption_private_key=b64decode(holder["encryption_private_key"]),
        ).signing_private_key,
        encryption_private_key=x25519.X25519PrivateKey.from_private_bytes(b64decode(holder["encryption_private_key"])),
        account_id_override=ROTATION["account_id"],
        key_generation=holder["key_generation"],
        previous_encryption_private_keys=tuple(
            x25519.X25519PrivateKey.from_private_bytes(b64decode(item))
            for item in holder["previous_encryption_private_keys"]
        ),
        device_private_key=x25519.X25519PrivateKey.from_private_bytes(b64decode(case["device_private_key"])),
    )


def test_installing_the_package_moves_the_device_to_the_new_keys() -> None:
    case = ROTATION["package"]
    installed = _holder().install_key_package(case["response"], case["device_id"])
    assert installed.account_id == ROTATION["account_id"]
    assert installed.key_generation == 2
    assert installed.signing_public_key == ROTATION["signing_public_key"]
    assert installed.encryption_public_key == ROTATION["encryption_public_key"]
    assert [
        b64encode(rotation.private_bytes(key)) for key in installed.previous_encryption_private_keys
    ] == case["installed_previous_encryption_private_keys"]
    # Another device's key does not open it; a chain without the device's own key is refused.
    with pytest.raises(ValueError):
        replace(
            _holder(),
            device_private_key=x25519.X25519PrivateKey.from_private_bytes(b64decode(case["wrong_device_private_key"])),
        ).install_key_package(case["response"], case["device_id"])
    stranger = replace(_holder(), signing_private_key=_keys("first").signing_private_key, key_generation=0)
    installed_by_first = stranger.install_key_package(case["response"], case["device_id"])
    assert installed_by_first.key_generation == 2
    mallory = AccountKeys.generate()
    with pytest.raises(ValueError, match="does not contain"):
        replace(_holder(), signing_private_key=mallory.signing_private_key).install_key_package(
            case["response"], case["device_id"]
        )


def test_a_rotation_between_two_devices_of_one_account() -> None:
    first = AccountKeys.generate()
    mac = replace(first, device_private_key=x25519.X25519PrivateKey.generate())
    phone = replace(first, device_private_key=x25519.X25519PrivateKey.generate())
    stolen = replace(first, device_private_key=x25519.X25519PrivateKey.generate())
    devices = []
    for device_id, holder in (("mac", mac), ("phone", phone)):
        certificate = holder.device_key_certificate(device_id)
        devices.append(rotation.RotationDevice(device_id, certificate["public_key"], certificate["signature"]))
    # The stolen device registered no key the account certified: it is left out.
    devices.append(rotation.RotationDevice("stolen", b64encode(rotation.x25519_public(stolen.device_private_key)), "AAAA"))
    rotated, body, left_out = mac.rotate(devices=devices, key_chain=[], own_device_id="mac")
    assert left_out == ["stolen"]
    assert body["leave_out"] == ["stolen"]
    assert [package["device_id"] for package in body["packages"]] == ["phone"]
    # The broker refuses a rotation that skips an active device silently: it is named.
    assert body["leave_out"] == ["stolen"]
    assert rotated.account_id == first.account_id and rotated.key_generation == 1
    record = rotation.KeyRotation.from_json(body["rotation"])
    assert record is not None
    assert rotation.key_chain_problem(
        first.account_id, [record], rotated.signing_public_key, rotated.encryption_public_key
    ) is None
    response = {"key_generation": 1, "package": body["packages"][0]["package"], "key_chain": [body["rotation"]]}
    phone_now = phone.install_key_package(response, "phone")
    assert phone_now.signing_public_key == rotated.signing_public_key
    # Old mail still opens on both: sealed to the first encryption key, kept as an earlier key.
    sender = AccountKeys.generate()
    old = sender.message_envelope(
        sender_device_id="s", recipient_account_id=first.account_id,
        recipient_encryption_public_key=first.encryption_public_key, plaintext=b'{"text":"before"}',
    )
    new = sender.message_envelope(
        sender_device_id="s", recipient_account_id=first.account_id,
        recipient_encryption_public_key=rotated.encryption_public_key, plaintext=b'{"text":"after"}',
    )
    for device in (rotated, phone_now):
        assert device.decrypt_from_payload(old) == b'{"text":"before"}'
        assert device.decrypt_from_payload(new) == b'{"text":"after"}'
        assert device.message_key(old) != device.message_key(new)
    # The stolen device holds only the first keys: the new mail does not open for it.
    with pytest.raises(Exception):
        stolen.decrypt_from_payload(new)
    with pytest.raises(ValueError):
        stolen.install_key_package(response, "phone")
    # A second rotation from the phone carries both earlier encryption keys onward. The mac certified
    # its key again under the new keys (docs/protocol.md "Retired keys": a certificate counts only
    # under the current key; the one from before the first rotation would leave it out).
    mac_again = rotated.device_key_certificate("mac")
    again, body2, _ = phone_now.rotate(
        devices=[rotation.RotationDevice("mac", mac_again["public_key"], mac_again["signature"])],
        key_chain=[record],
        own_device_id="phone",
    )
    record2 = rotation.KeyRotation.from_json(body2["rotation"])
    assert record2 is not None and record2.generation == 2
    mac_now = rotated.install_key_package(
        {"key_generation": 2, "package": body2["packages"][0]["package"], "key_chain": [body["rotation"], body2["rotation"]]},
        "mac",
    )
    assert mac_now.signing_public_key == again.signing_public_key
    assert mac_now.decrypt_from_payload(old) == b'{"text":"before"}'


def test_a_transfer_carries_the_generation_and_the_earlier_keys() -> None:
    holder = _holder()
    first_record = _chain(ROTATION["key_chain"])[:1]
    # A reissued account's payload needs the chain that ends at its keys (docs/protocol.md "Account Transfer QR").
    with pytest.raises(ValueError):
        holder.export_for_transfer(device_id="new", label="New", server_url="https://chat.example.org")
    with pytest.raises(ValueError):
        holder.export_for_transfer(
            device_id="new", label="New", server_url="https://chat.example.org", key_chain=_chain(ROTATION["key_chain"])
        )
    exported = holder.export_for_transfer(
        device_id="new", label="New", server_url="https://chat.example.org", created_at=1_800_000_000, key_chain=first_record
    )
    assert json.loads(b64decode(exported.qr_payload.split("payload=")[1]))["key_chain"] == [ROTATION["key_chain"][0]]
    read = read_transfer_payload(exported.qr_payload, now=1_800_000_000)
    assert read.account_id == ROTATION["account_id"]
    assert read.keys.account_id == ROTATION["account_id"]
    assert read.keys.key_generation == 1
    assert read.keys.device_private_key is None
    assert [b64encode(rotation.private_bytes(k)) for k in read.keys.previous_encryption_private_keys] == [
        ROTATION["package"]["holder"]["previous_encryption_private_keys"][0]
    ]
    assert "device_private_key" not in json.loads(b64decode(exported.qr_payload.split("payload=")[1]))["account"]


def _forged_transfer(keys: AccountKeys, generation: int, chain: list | None, now: int = 1_800_000_000) -> str:
    """A transfer payload of the vectors' reissued account, as anyone could write one (S-01)."""
    account: dict[str, Any] = {
        "version": "v1",
        "signing_private_key": keys.signing_private_key_b64,
        "encryption_private_key": keys.encryption_private_key_b64,
    }
    if generation > 0:
        account["key_generation"] = generation
    wrapper: dict[str, Any] = {
        "version": "v1",
        "kind": "tao-account-transfer",
        "created_at": now,
        "device_id": "d",
        "label": "L",
        "account_id": ROTATION["account_id"],
        "server_url": "https://evil.example.net",
        "account": account,
    }
    if chain is not None:
        wrapper["key_chain"] = chain
    return b64encode(json.dumps(wrapper).encode("utf-8"))


def test_a_transfer_with_someone_elses_id_and_own_keys_is_refused() -> None:
    attacker = AccountKeys.generate()
    first_record = [ROTATION["key_chain"][0]]
    with pytest.raises(ValueError, match="older TaoS"):
        read_transfer_payload(_forged_transfer(attacker, 1, None), now=1_800_000_000)
    with pytest.raises(ValueError):
        read_transfer_payload(_forged_transfer(attacker, 1, first_record), now=1_800_000_000)
    # The right keys at a generation the chain does not have; a chain on an account that never reissued.
    with pytest.raises(ValueError):
        read_transfer_payload(_forged_transfer(_keys("gen1"), 2, first_record), now=1_800_000_000)
    with pytest.raises(ValueError):
        read_transfer_payload(_forged_transfer(_keys("first"), 0, first_record), now=1_800_000_000)
    # The chain that holds moves the account, at either generation.
    assert read_transfer_payload(_forged_transfer(_keys("gen1"), 1, first_record), now=1_800_000_000).account_id == ROTATION["account_id"]
    latest = read_transfer_payload(_forged_transfer(_keys("gen2"), 2, ROTATION["key_chain"]), now=1_800_000_000)
    assert latest.keys.key_generation == 2 and latest.account_id == ROTATION["account_id"]


def _record(signing: str, encryption: str, chain: list | None = None) -> dict:
    return {
        "account_id": ROTATION["account_id"],
        "signing_public_key": signing,
        "encryption_public_key": encryption,
        "key_chain": chain or [],
        "display_name": "Alice",
    }


def test_a_pin_follows_a_chain_the_account_signed_silently() -> None:
    first = ROTATION["keys"]["first"]
    pins = KeyPins()
    pins.apply(ROTATION["account_id"], _record(first["signing_public_key"], first["encryption_public_key"]))
    pin, change = pins.apply(
        ROTATION["account_id"],
        _record(ROTATION["signing_public_key"], ROTATION["encryption_public_key"], ROTATION["key_chain"]),
    )
    assert pin.signing_public_key == ROTATION["signing_public_key"]
    assert pin.encryption_public_key == ROTATION["encryption_public_key"]
    assert change is not None and change.signed
    assert pin.key_chain == ROTATION["key_chain"]
    # The pins survive the state file with their chain, and a broken chain changes nothing.
    restored = KeyPins.from_state(pins.as_state())
    assert restored.get(ROTATION["account_id"]).key_chain == ROTATION["key_chain"]
    broken = ROTATION["invalid_chains"][0]
    pin, change = pins.apply(
        ROTATION["account_id"],
        _record(broken["signing_public_key"], broken["encryption_public_key"], broken["key_chain"]),
    )
    assert change is None and pin.signing_public_key == ROTATION["signing_public_key"]


def test_a_new_pin_starts_at_a_rotated_account() -> None:
    pins = KeyPins()
    pin, change = pins.apply(
        ROTATION["account_id"],
        _record(ROTATION["signing_public_key"], ROTATION["encryption_public_key"], ROTATION["key_chain"]),
    )
    assert change is None
    assert pin.signing_public_key == ROTATION["signing_public_key"]


# ---- the bot's own account (docs/python-bot-library.md "Reissued keys") -------------------------


class RotatedBroker(TaoBotClient):
    """A broker on which the bot's account reissues its keys from another device while the bot's
    live socket is open: the broker closes the socket, refuses the handshake after it (401, no body
    a websocket client could read) and answers every signed request 401 key_rotated."""

    def __init__(self, keys: AccountKeys) -> None:
        super().__init__("https://tao.example", keys, "bot-device")
        self.rotated = False
        self.connections = 0
        self.acked: list[str] = []
        self.asked: list[str] = []

    async def _request(self, *, method: str, path: str, body: bytes, signed: bool, **_: Any) -> dict[str, Any]:
        self.asked.append(f"{method} {path}")
        if self.rotated and signed:
            raise request_error(401, {"error": "key_rotated", "key_generation": 1}, self.keys.account_id)
        if path.endswith("/ack"):
            self.acked.append(path)
        if path == "/v1/subscriptions/pending":
            return {"requests": []}
        return {"messages": []}

    def connect(self, url: str, **_: Any) -> Any:
        self.connections += 1
        if self.rotated:
            raise InvalidStatus(Response(401, "Unauthorized", Headers()))
        broker = self

        class Socket:
            async def __aenter__(self) -> "Socket":
                return self

            async def __aexit__(self, *_: Any) -> None:
                return None

            def __aiter__(self) -> Any:
                async def frames() -> Any:
                    broker.rotated = True  # the rotation closes the socket, with no frame
                    return
                    yield  # pragma: no cover - an async generator

                return frames()

        return Socket()


def test_a_handshake_refused_after_a_rotation_raises_keys_reissued() -> None:
    broker = RotatedBroker(AccountKeys.generate())
    broker.rotated = True

    async def collect() -> list[Any]:
        return [item async for item in broker.live_deliveries()]

    with mock.patch("tao_bot.client.websockets.connect", broker.connect):
        with pytest.raises(KeysReissued) as raised:
            asyncio.run(collect())
    assert raised.value.key_generation == 1
    assert broker.asked == ["GET /v1/devices"], "the refused handshake is asked about once, signed"


def test_a_running_bot_stops_when_its_account_reissues_its_keys_elsewhere() -> None:
    keys = AccountKeys.generate()
    broker = RotatedBroker(keys)
    app = TaoBotApp(
        client=broker,
        keys=keys,
        label="Bot",
        avatar_file=None,
        sent_profile_account_ids=set(),
        write_profile_state=lambda _updated: pytest.fail("the state file is not touched"),
    )

    async def handler(message: Any) -> bytes:
        raise AssertionError("nothing is handled")

    async def run() -> None:
        await asyncio.wait_for(app.run(handler, poll_interval=60), timeout=5)

    with mock.patch.object(app_module, "RECONNECT_INITIAL_DELAY", 0.01), mock.patch(
        "tao_bot.client.websockets.connect", broker.connect
    ):
        with pytest.raises(KeysReissued):
            asyncio.run(run())
    # One reconnect, refused: it stops instead of knocking with refused keys forever.
    assert broker.connections == 2
    assert broker.acked == []


def test_the_inbox_says_when_the_keys_are_due(caplog: pytest.LogCaptureFixture) -> None:
    keys = AccountKeys.generate()
    answers = [{"messages": [], "key_rotation_due": True}] * 2 + [{"messages": []}]

    class Broker(TaoBotClient):
        async def inbox(self) -> dict[str, Any]:
            return answers.pop(0)

    app = TaoBotApp(
        client=Broker("https://tao.example", keys, "bot-device"),
        keys=keys,
        label="Bot",
        avatar_file=None,
        sent_profile_account_ids=set(),
        write_profile_state=lambda _updated: None,
    )
    assert app.key_rotation_due is False
    with caplog.at_level(logging.WARNING, logger="tao_bot.app"):
        asyncio.run(app.inbox_envelopes())
        asyncio.run(app.inbox_envelopes())
    assert app.key_rotation_due is True
    assert [r.message for r in caplog.records].count(caplog.records[0].message) == 1
    assert "key_rotation_due" in caplog.records[0].message
    asyncio.run(app.inbox_envelopes())
    assert app.key_rotation_due is False
