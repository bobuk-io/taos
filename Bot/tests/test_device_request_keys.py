"""docs/protocol.md "Device request keys (schema 44)" and "Request canon v3" in the bot library: the
shared vectors (`tests/envelope_vectors.json` `device_key_v2` and `request_v3`, also run by the broker,
tao-core and Swift), the transport (v3 only with a broker that lists `request-v3`, the device signer
once bound, one more try with the other signer), the startup claim, the state file and rotations."""

from __future__ import annotations

import asyncio
import json
from pathlib import Path
from typing import Any
from unittest.mock import patch

import pytest
from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives.asymmetric import ed25519, x25519
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey

from tao_bot import client as client_module
from tao_bot import rotation
from tao_bot.app import claim_device_key, keys_from_state, read_state, register_with_reconnect, write_state
from tao_bot.client import DeviceKeyBound, TaoBotClient, TaoBotRequestError, WrongHost
from tao_bot.crypto import AccountKeys
from tao_bot.protocol import b64decode, b64encode, canonical_request_v3, request_origin

VECTORS = json.loads((Path(__file__).parent / "envelope_vectors.json").read_text())
CERTS = VECTORS["device_key_v2"]
REQUESTS = VECTORS["request_v3"]


def _seed(s: int) -> bytes:
    return bytes((s + i) % 256 for i in range(32))


def _alice(device: str = "alice-mac") -> AccountKeys:
    keys = AccountKeys.from_private_key_bytes(signing_private_key=_seed(1), encryption_private_key=_seed(101))
    keys.device_private_key = x25519.X25519PrivateKey.from_private_bytes(_seed(50 if device == "alice-mac" else 60))
    keys.request_private_key = ed25519.Ed25519PrivateKey.from_private_bytes(_seed(70 if device == "alice-mac" else 80))
    return keys


def _verifies(public_key: str, canonical: str, signature: str) -> bool:
    try:
        Ed25519PublicKey.from_public_bytes(b64decode(public_key)).verify(b64decode(signature), canonical.encode())
    except InvalidSignature:
        return False
    return True


# ---- the vectors ---------------------------------------------------------------------------------


def test_the_valid_certificates_are_taken_and_reproduced() -> None:
    for case in CERTS["valid"]:
        assert rotation.device_key_v2_problem(
            CERTS["account_id"], case["device_id"], case["device_key"],
            CERTS["account_signing_public_key"], CERTS["account_key_generation"],
        ) is None, case["why"]
        cert = case["device_key"]
        assert rotation.canonical_device_key_v2(
            CERTS["account_id"], case["device_id"], request_public_key=cert["request_public_key"],
            package_public_key=cert["package_public_key"], key_generation=cert["key_generation"],
            issued_at=cert["issued_at"],
        ) == case["canonical"]
        made = _alice(case["device_id"]).device_key_certificate_v2(case["device_id"], issued_at=cert["issued_at"])
        assert made == cert, case["why"]


def test_the_forged_certificates_are_refused() -> None:
    for case in CERTS["invalid"]:
        assert rotation.device_key_v2_problem(
            CERTS["account_id"], case["device_id"], case["device_key"],
            CERTS["account_signing_public_key"], CERTS["account_key_generation"],
        ) is not None, case["why"]


def test_the_valid_requests_reproduce_their_canon_and_verify() -> None:
    keys = {"device": REQUESTS["device_request_public_key"], "account": REQUESTS["account_signing_public_key"]}
    for case in REQUESTS["valid"]:
        canonical = canonical_request_v3(
            case["host"], case["signer"], case["method"], case["path"], case["query"], case["timestamp"],
            case["nonce"], case["body"].encode(), REQUESTS["account_id"], case["device_id"],
        )
        assert canonical == case["canonical"], case["name"]
        assert _verifies(keys[case["signer"]], canonical, case["signature"]), case["name"]


def test_the_forged_requests_do_not_verify() -> None:
    keys = {"device": REQUESTS["device_request_public_key"], "account": REQUESTS["account_signing_public_key"]}
    for case in REQUESTS["invalid"]:
        canonical = canonical_request_v3(
            case["host"], case["signer"], case["method"], case["path"], case["query"], case["timestamp"],
            case["nonce"], case["body"].encode(), REQUESTS["account_id"], case["device_id"],
        )
        assert not _verifies(keys[case["signer"]], canonical, case["signature"]), case["name"]


def test_the_library_signs_like_the_vectors() -> None:
    keys = _alice("alice-phone")
    for case in REQUESTS["valid"]:
        parts = keys.sign_request(
            method=case["method"], path=case["path"], body=case["body"].encode(), device_id=case["device_id"],
            nonce=case["nonce"], timestamp=case["timestamp"], query=case["query"], host=case["host"],
            signer=case["signer"],
        )
        assert parts.signature == case["signature"], case["name"]
        headers = parts.headers()
        assert headers["x-tao-signature-version"] == "v3"
        assert headers["x-tao-signer"] == case["signer"]
        assert headers["x-tao-host"] == case["host"]


def test_a_device_without_a_request_key_cannot_sign_as_the_device() -> None:
    with pytest.raises(ValueError):
        AccountKeys.generate().sign_request(
            method="GET", path="/v1/roster", body=b"", device_id="d", query="", host="https://x.org", signer="device"
        )


def test_the_origin_is_normalized() -> None:
    assert request_origin("https://Chat.Example.org/") == "https://chat.example.org"
    assert request_origin("https://chat.example.org:443") == "https://chat.example.org"
    assert request_origin("http://127.0.0.1:80/") == "http://127.0.0.1"
    assert request_origin("http://127.0.0.1:1033") == "http://127.0.0.1:1033"
    assert request_origin("http://tao-silence:1033") == "http://tao-silence:1033"
    assert request_origin("https://[::1]:8443") == "https://[::1]:8443"
    assert request_origin("not a url") is None


# ---- the transport -------------------------------------------------------------------------------


class _Broker:
    """What the client sends, and the answers it gets: ``answers`` are popped per signed request (an
    exception is raised, a dict returned); after them, ``{}``."""

    def __init__(self, capabilities: list[str], answers: list[Any] | None = None) -> None:
        self.capabilities = capabilities
        self.answers = list(answers or [])
        self.sent: list[tuple[str, str, bytes, dict[str, str]]] = []

    def __call__(self, url: str, method: str, body: bytes, headers: dict[str, str], *_: Any) -> dict:
        if url.endswith("/v1/server-info"):
            return {"capabilities": self.capabilities, "server_time": 0}
        self.sent.append((url, method, body, dict(headers)))
        if self.answers:
            answer = self.answers.pop(0)
            if isinstance(answer, BaseException):
                raise answer
            return answer
        return {}


V3 = ["request-v2", "request-v3", "device-keys-v2", "key-rotation"]


def _client(base_url: str = "https://Chat.Example.org:443/") -> TaoBotClient:
    return TaoBotClient(base_url, AccountKeys.generate(), "bot-device")


def _run(client: TaoBotClient, broker: _Broker, call) -> Any:
    async def go() -> Any:
        await client.server_info()
        return await call()

    with patch.object(client_module, "_blocking_request", broker):
        return asyncio.run(go())


def _signer_error(name: str) -> TaoBotRequestError:
    return TaoBotRequestError(401, {"error": name})


def test_v3_only_with_a_broker_that_lists_it() -> None:
    for capabilities, version in [(V3, "v3"), (["request-v2"], "v2"), ([], None)]:
        broker = _Broker(capabilities)
        client = _client()
        _run(client, broker, lambda: client.history(limit=5))
        (_, _, _, headers), = broker.sent
        assert headers.get("x-tao-signature-version") == version
        if version == "v3":
            assert headers["x-tao-host"] == "https://chat.example.org"
            assert headers["x-tao-signer"] == "account"
        else:
            assert "x-tao-signer" not in headers and "x-tao-host" not in headers


def test_the_device_signs_once_bound_and_the_account_signs_post_devices() -> None:
    broker = _Broker(V3)
    client = _client()
    client.keys.ensure_device_keys()
    client.request_key_bound = True

    async def calls() -> None:
        await client.history(limit=5)
        await client.register_device("Bot")

    _run(client, broker, calls)
    (url1, _, _, history), (url2, _, body, devices) = broker.sent
    assert history["x-tao-signer"] == "device"
    canonical = canonical_request_v3(
        "https://chat.example.org", "device", "GET", "/v1/history/bot-device", "limit=5",
        int(history["x-tao-timestamp"]), history["x-tao-nonce"], b"", client.keys.account_id, "bot-device",
    )
    assert _verifies(client.keys.request_public_key, canonical, history["x-tao-signature"])
    assert devices["x-tao-signer"] == "account"
    sent = json.loads(body)
    assert rotation.device_key_v2_problem(
        client.keys.account_id, "bot-device", sent["device_key"], client.keys.signing_public_key, 0
    ) is None


def test_device_key_required_is_tried_once_more_as_the_device() -> None:
    bound: list[bool] = []
    broker = _Broker(V3, [_signer_error("device_key_required")])
    client = _client()
    client.keys.ensure_device_keys()
    client.on_binding_change = lambda: bound.append(client.request_key_bound)
    _run(client, broker, lambda: client.history(limit=5))
    assert [headers["x-tao-signer"] for *_, headers in broker.sent] == ["account", "device"]
    assert client.request_key_bound and bound == [True]


def test_a_client_that_never_read_server_info_signs_again_as_the_device() -> None:
    """A client made from a bot's state file for one request signs v1 at first; once refused, it
    learns the broker's canon and signs as the device."""
    broker = _Broker(V3, [_signer_error("device_key_required")])
    client = _client()
    client.keys.ensure_device_keys()
    with patch.object(client_module, "_blocking_request", broker):
        asyncio.run(client.history(limit=5))
    first, second = (headers for *_, headers in broker.sent)
    assert "x-tao-signer" not in first
    assert (second["x-tao-signer"], second["x-tao-signature-version"]) == ("device", "v3")
    assert client.request_key_bound


def test_device_key_unknown_is_tried_once_more_as_the_account() -> None:
    broker = _Broker(V3, [_signer_error("device_key_unknown")])
    client = _client()
    client.keys.ensure_device_keys()
    client.request_key_bound = True
    _run(client, broker, lambda: client.history(limit=5))
    assert [headers["x-tao-signer"] for *_, headers in broker.sent] == ["device", "account"]
    assert not client.request_key_bound


def test_a_second_signer_error_is_an_ordinary_one() -> None:
    broker = _Broker(V3, [_signer_error("device_key_unknown"), _signer_error("device_key_required")])
    client = _client()
    client.keys.ensure_device_keys()
    client.request_key_bound = True
    with pytest.raises(TaoBotRequestError) as raised:
        _run(client, broker, lambda: client.history(limit=5))
    assert raised.value.payload == {"error": "device_key_required"}
    assert len(broker.sent) == 2


def test_without_a_request_key_device_key_required_is_not_retried() -> None:
    broker = _Broker(V3, [_signer_error("device_key_required")])
    client = _client()
    with pytest.raises(TaoBotRequestError):
        _run(client, broker, lambda: client.history(limit=5))
    assert len(broker.sent) == 1


def test_an_id_another_installation_bound_stops_the_bot() -> None:
    broker = _Broker(V3, [_signer_error("device_key_required"), _signer_error("invalid signature")])
    client = _client()
    client.keys.ensure_device_keys()
    with pytest.raises(DeviceKeyBound):
        _run(client, broker, client.register_device_key)
    # 409 device_key_bound from POST /v1/devices is the same.
    assert isinstance(client_module.request_error(409, {"error": "device_key_bound"}), DeviceKeyBound)


def test_wrong_host_names_the_origin_and_the_public_url() -> None:
    error = client_module.request_error(
        401, {"error": "wrong_host", "public_url": "https://chat.example.org"}, "acc", "http://127.0.0.1:1033"
    )
    assert isinstance(error, WrongHost)
    message = str(error)
    assert "http://127.0.0.1:1033" in message and "https://chat.example.org" in message
    assert "TAO_REQUEST_HOST_ALIASES" in message


def test_wrong_host_is_not_signed_again() -> None:
    broker = _Broker(V3, [TaoBotRequestError(401, {"error": "wrong_host"})])
    client = _client()
    with pytest.raises(TaoBotRequestError):
        _run(client, broker, lambda: client.history(limit=5))
    assert len(broker.sent) == 1


def test_the_claim_binds_the_request_key() -> None:
    broker = _Broker(V3)
    client = _client()
    client.keys.ensure_device_keys()
    _run(client, broker, lambda: claim_device_key(client))
    (url, method, body, headers), = broker.sent
    assert url.endswith("/v1/devices/bot-device/key") and method == "PUT"
    assert headers["x-tao-signer"] == "account"
    cert = json.loads(body)["device_key"]
    assert cert["request_public_key"] == client.keys.request_public_key
    assert client.request_key_bound
    # The next start signs the claim with the request key.
    _run(client, broker, lambda: claim_device_key(client))
    assert broker.sent[-1][3]["x-tao-signer"] == "device"


def test_a_failed_claim_is_logged_and_the_bot_goes_on() -> None:
    broker = _Broker(V3, [TaoBotRequestError(400, {"error": "bad"})])
    client = _client()
    client.keys.ensure_device_keys()
    _run(client, broker, lambda: claim_device_key(client))
    assert not client.request_key_bound


def test_no_claim_without_device_keys_v2() -> None:
    broker = _Broker(["request-v2", "key-rotation"])
    client = _client()
    _run(client, broker, lambda: claim_device_key(client))
    assert broker.sent == []


def test_registration_sends_the_certificate_and_claims(tmp_path: Path) -> None:
    broker = _Broker(V3, [{"account_id": "x"}, TaoBotRequestError(409, {"error": "device already exists"})])
    client = _client()
    client.keys.ensure_device_keys()

    async def go() -> None:
        await register_with_reconnect(client, "Bot", None)

    _run(client, broker, go)
    paths = [(method, url.split(":443")[-1]) for url, method, *_ in broker.sent]
    assert paths[:3] == [("POST", "/v1/accounts"), ("POST", "/v1/devices"), ("PUT", "/v1/devices/bot-device/key")]
    assert "device_key" in json.loads(broker.sent[1][2])
    assert client.request_key_bound


# ---- the state file and the transfer -------------------------------------------------------------


def test_the_state_file_keeps_the_device_keys_and_the_binding(tmp_path: Path) -> None:
    keys = AccountKeys.generate()
    keys.ensure_device_keys()
    client = TaoBotClient("https://chat.example.org", keys, "dev")
    client.request_key_bound = True
    path = str(tmp_path / "state.json")
    write_state(path, keys, "dev", "Bot", None, set(), request_key_bound=client.binding())
    state = read_state(path)
    assert state["request_key_bound"] == {
        "origin": "https://chat.example.org", "account_id": keys.account_id, "device_id": "dev"
    }
    restored = keys_from_state(state)
    assert restored is not None and restored.request_public_key == keys.request_public_key
    assert restored.device_key_certificate_v2("dev", 1)["package_public_key"] == keys.device_key_certificate_v2("dev", 1)["package_public_key"]
    again = TaoBotClient("https://chat.example.org", restored, "dev")
    again.restore_binding(state["request_key_bound"])
    assert again.request_key_bound
    # A binding for another broker or device is not this one.
    elsewhere = TaoBotClient("https://other.example.org", restored, "dev")
    elsewhere.restore_binding(state["request_key_bound"])
    assert not elsewhere.request_key_bound
    # A state file from before has neither key.
    plain = AccountKeys.generate()
    write_state(path, plain, "dev", "Bot", None, set())
    state = read_state(path)
    assert "request_private_key" not in state and "request_key_bound" not in state
    assert keys_from_state(state).request_private_key is None


def test_the_request_key_never_travels_in_a_transfer() -> None:
    keys = AccountKeys.generate()
    keys.ensure_device_keys()
    exported = keys.export_for_transfer(device_id="d", label="L", server_url="https://chat.example.org")
    payload = json.loads(b64decode(exported.qr_payload.split("payload=", 1)[1]))
    flat = json.dumps(payload)
    assert keys.request_public_key not in flat
    assert b64encode(rotation.private_bytes(keys.request_private_key)) not in flat
    assert "request" not in json.dumps(payload["account"])


# ---- rotations -----------------------------------------------------------------------------------


def _devices_entry(device_id: str, cert: dict[str, Any]) -> dict[str, Any]:
    return {"device_id": device_id, "device_key": cert}


def test_a_rotation_seals_only_current_v2_certificates_and_recertifies_itself() -> None:
    mac = AccountKeys.generate()
    mac.ensure_device_keys()
    phone = AccountKeys(mac.signing_private_key, mac.encryption_private_key)
    phone.ensure_device_keys()
    stale = AccountKeys(mac.signing_private_key, mac.encryption_private_key, key_generation=0)
    stale.ensure_device_keys()
    old = AccountKeys(mac.signing_private_key, mac.encryption_private_key)
    old_cert = old.device_key_certificate("old")  # a v1 certificate (the transition)
    foreign = AccountKeys.generate()
    foreign.ensure_device_keys()
    stale_cert = stale.device_key_certificate_v2("stale")
    stale_cert["key_generation"] = 1  # claims a generation the account is not at
    entries = [
        _devices_entry("phone", phone.device_key_certificate_v2("phone")),
        _devices_entry("stale", stale_cert),
        _devices_entry("old", old_cert),
        _devices_entry("foreign", foreign.device_key_certificate_v2("foreign")),
        {"device_id": "nokey", "device_key": None},
    ]
    devices = [device for device in map(rotation.RotationDevice.from_json, entries) if device is not None]
    rotated, body, left_out = mac.rotate(devices=devices, key_chain=[], own_device_id="mac")
    assert sorted(package["device_id"] for package in body["packages"]) == ["old", "phone"]
    assert sorted(left_out) == ["foreign", "stale"]
    own = body["device_key"]
    assert own["key_generation"] == 1 and own["request_public_key"] == mac.request_public_key
    assert rotation.device_key_v2_problem(mac.account_id, "mac", own, rotated.signing_public_key, 1) is None
    assert rotated.request_private_key is mac.request_private_key
    # The phone takes its package, keeps its request key, and recertifies under the new generation.
    phone_package = next(p for p in body["packages"] if p["device_id"] == "phone")["package"]
    response = {"key_generation": 1, "package": phone_package, "key_chain": [body["rotation"]]}
    phone_now = phone.install_key_package(response, "phone")
    assert phone_now.request_private_key is phone.request_private_key
    recert = phone_now.device_key_certificate_v2("phone")
    assert rotation.device_key_v2_problem(mac.account_id, "phone", recert, phone_now.signing_public_key, 1) is None


def test_a_device_without_a_request_key_rotates_as_before() -> None:
    mac = AccountKeys.generate()
    _, body, _ = mac.rotate(devices=[], key_chain=[], own_device_id="mac")
    assert "device_key" not in body


def _twin(keys: AccountKeys) -> AccountKeys:
    """Another device of the same account, with keys of its own."""
    twin = AccountKeys(keys.signing_private_key, keys.encryption_private_key)
    twin.ensure_device_keys()
    return twin


def _listed(*entries: tuple[str, AccountKeys, bool]) -> list[rotation.RotationDevice]:
    devices = []
    for device_id, keys, waiting in entries:
        entry = _devices_entry(device_id, keys.device_key_certificate_v2(device_id))
        if waiting:
            entry["key_package_waiting"] = True
        device = rotation.RotationDevice.from_json(entry)
        assert device is not None
        devices.append(device)
    return devices


def test_a_device_offline_through_two_rotations_keeps_the_account() -> None:
    """docs/protocol.md "Late devices": the phone is offline while the keys are reissued twice."""
    mac = AccountKeys.generate()
    mac.ensure_device_keys()
    phone, tablet = _twin(mac), _twin(mac)
    mac1, one, left_out = mac.rotate(
        devices=_listed(("phone", phone, False), ("tablet", tablet, False)), key_chain=[], own_device_id="mac"
    )
    assert left_out == []
    first = rotation.key_chain_from_json([one["rotation"]])
    assert first is not None
    packages = {item["device_id"]: item["package"] for item in one["packages"]}
    # The tablet learns from inside its own package whom the rotation reached.
    tablet1 = tablet.install_key_package(
        {"key_generation": 1, "package": packages["tablet"], "key_chain": [one["rotation"]]}, "tablet"
    )
    assert "packaged_devices" not in tablet1._raw_export()
    for reissuer, own in ((mac1, "mac"), (tablet1, "tablet")):
        _, two, left_out = reissuer.rotate(devices=_listed(("phone", phone, True)), key_chain=first, own_device_id=own)
        assert (left_out, two["leave_out"]) == ([], [])
        phone2 = phone.install_key_package(
            {
                "key_generation": 2,
                "package": two["packages"][0]["package"],
                "key_chain": [one["rotation"], two["rotation"]],
            },
            "phone",
        )
        assert phone2.key_generation == 2
        assert len(phone2.previous_encryption_private_keys) == 2


def test_a_retired_key_earns_no_package_for_a_late_device() -> None:
    mac = AccountKeys.generate()
    mac.ensure_device_keys()
    phone, thief = _twin(mac), _twin(mac)
    mac1, one, _ = mac.rotate(devices=_listed(("phone", phone, False)), key_chain=[], own_device_id="mac")
    chain = rotation.key_chain_from_json([one["rotation"]])
    assert chain is not None
    for device_id, keys, waiting in (
        ("phone", thief, True),  # the phone's id, another package key
        ("burner", thief, True),  # another id
        ("phone", phone, False),  # an old broker, or no package left
    ):
        _, body, left_out = mac1.rotate(
            devices=_listed((device_id, keys, waiting)), key_chain=chain, own_device_id="mac"
        )
        assert (body["packages"], left_out) == ([], [device_id])
