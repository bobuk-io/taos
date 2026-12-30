"""docs/protocol.md "Request canon v2" and "The device's clock" in the bot library: the shared
vectors (`tests/envelope_vectors.json` `request_v2`, also run by the broker, tao-core and Swift), the
v2 canon chosen only when the broker lists `request-v2`, and one more try with the broker's time
after `clock_skew`."""

from __future__ import annotations

import asyncio
import json
from pathlib import Path
from typing import Any
from unittest.mock import patch

from tao_bot import client as client_module
from tao_bot.client import TaoBotClient, TaoBotRequestError
from tao_bot.crypto import AccountKeys
from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey

from tao_bot.protocol import (
    BROKER_CLOCK,
    b64decode,
    canonical_request,
    canonical_request_v2,
)

VECTORS = json.loads((Path(__file__).parent / "envelope_vectors.json").read_text())
SECTION = VECTORS["request_v2"]
ALICE = VECTORS["alice"]["signing_public_key"]


def _verifies(canonical: str, signature: str) -> bool:
    try:
        Ed25519PublicKey.from_public_bytes(b64decode(ALICE)).verify(b64decode(signature), canonical.encode())
    except InvalidSignature:
        return False
    return True


def test_the_valid_requests_reproduce_their_canon_and_verify() -> None:
    for case in SECTION["valid"]:
        canonical = canonical_request_v2(
            case["method"], case["path"], case["query"], case["timestamp"], case["nonce"],
            case["body"].encode(), SECTION["account_id"], SECTION["device_id"],
        )
        assert canonical == case["canonical"], case["name"]
        assert _verifies(canonical, case["signature"]), case["name"]


def test_the_forged_requests_do_not_verify() -> None:
    for case in SECTION["invalid"]:
        if case["signature_version"] == "v2":
            canonical = canonical_request_v2(
                case["method"], case["path"], case["query"], case["timestamp"], case["nonce"],
                case["body"].encode(), SECTION["account_id"], SECTION["device_id"],
            )
        else:
            canonical = canonical_request(
                case["method"], case["path"], case["timestamp"], case["nonce"],
                case["body"].encode(), SECTION["account_id"], SECTION["device_id"],
            )
        assert not _verifies(canonical, case["signature"]), case["name"]


def test_the_library_signs_like_the_vectors() -> None:
    seed = bytes((1 + i) % 256 for i in range(32))
    keys = AccountKeys.from_private_key_bytes(
        signing_private_key=seed, encryption_private_key=bytes((101 + i) % 256 for i in range(32))
    )
    for case in SECTION["valid"]:
        parts = keys.sign_request(
            method=case["method"], path=case["path"], body=case["body"].encode(),
            device_id=SECTION["device_id"], nonce=case["nonce"], timestamp=case["timestamp"],
            query=case["query"],
        )
        assert parts.signature == case["signature"], case["name"]
        assert parts.headers()["x-tao-signature-version"] == "v2"
    v1 = keys.sign_request(method="GET", path="/v1/roster", body=b"", device_id="d")
    assert "x-tao-signature-version" not in v1.headers()


class _Broker:
    """What the client sends, and the answers it gets."""

    def __init__(self, capabilities: list[str], skewed_answers: int = 0) -> None:
        self.capabilities = capabilities
        self.skewed_answers = skewed_answers
        self.sent: list[tuple[str, dict[str, str]]] = []

    def __call__(self, url: str, method: str, body: bytes, headers: dict[str, str], *_: Any) -> dict:
        if url.endswith("/v1/server-info"):
            return {"capabilities": self.capabilities, "server_time": 1_790_000_000}
        self.sent.append((url, dict(headers)))
        if self.skewed_answers:
            self.skewed_answers -= 1
            raise TaoBotRequestError(400, {"error": "clock_skew", "server_time": 1_790_003_600})
        return {"messages": []}


def _client() -> TaoBotClient:
    return TaoBotClient("http://broker.test", AccountKeys.generate(), "bot-device")


def _history(client: TaoBotClient) -> dict:
    async def run() -> dict:
        await client.server_info()  # as the bot does when it starts
        return await client.history(limit=5, before_sequence=9)

    return asyncio.run(run())


def test_v2_only_with_a_broker_that_lists_it() -> None:
    for capabilities, expected in [(["request-v2"], "v2"), ([], None)]:
        broker = _Broker(capabilities)
        with patch.object(client_module, "_blocking_request", broker):
            _history(_client())
        (url, headers), = broker.sent
        assert url.endswith("?limit=5&before_sequence=9")
        assert headers.get("x-tao-signature-version") == expected


def test_clock_skew_is_tried_once_more_with_the_brokers_time() -> None:
    BROKER_CLOCK.offset_seconds = 0
    try:
        broker = _Broker(["request-v2"], skewed_answers=1)
        with patch.object(client_module, "_blocking_request", broker), patch("time.time", return_value=1_790_000_000.0):
            assert _history(_client()) == {"messages": []}
            first, second = broker.sent
            assert first[1]["x-tao-timestamp"] == "1790000000"
            assert second[1]["x-tao-timestamp"] == "1790003600"
            assert first[1]["x-tao-nonce"] != second[1]["x-tao-nonce"]
            assert BROKER_CLOCK.offset_seconds == 3600
        # A second clock_skew in a row is an ordinary error: no loop.
        broker = _Broker(["request-v2"], skewed_answers=5)
        with patch.object(client_module, "_blocking_request", broker):
            try:
                _history(_client())
            except TaoBotRequestError as error:
                assert error.payload["error"] == "clock_skew"
            else:
                raise AssertionError("expected clock_skew")
            assert len(broker.sent) == 2
    finally:
        BROKER_CLOCK.offset_seconds = 0


def test_a_small_offset_is_none() -> None:
    try:
        assert BROKER_CLOCK.set_from_server_time(1_000_020, local=1_000_000) == 0
        assert BROKER_CLOCK.set_from_server_time(1_000_000, local=1_000_100) == -100
    finally:
        BROKER_CLOCK.offset_seconds = 0


def test_b64decode_is_there_for_the_vectors() -> None:
    assert len(b64decode(SECTION["valid"][0]["signature"])) == 64
