"""The security block's shared vectors (`tests/envelope_vectors.json`, also run by Swift, tao-core,
Kotlin, C# and the broker): `transfer_payload` (docs/protocol.md "Account Transfer QR", `server_url`),
`message_key` (docs/protocol.md "Reports") and `local_store` (docs/client.md "Local store
encryption"). The bot library reads and writes the first two; the third has no use in a bot and is
checked here with the format's own primitives, so the vector itself is pinned."""

from __future__ import annotations

import json
from pathlib import Path

import pytest
from cryptography.exceptions import InvalidTag
from cryptography.hazmat.primitives.ciphers.aead import AESGCM

from tao_bot.crypto import (
    ACCOUNT_TRANSFER_NO_SERVER,
    AccountKeys,
    normalize_server_url,
    open_with_message_key,
    read_transfer_payload,
)
from tao_bot.protocol import MessageEnvelope, b64decode, b64encode, canonical_message

VECTORS = json.loads((Path(__file__).parent / "envelope_vectors.json").read_text())


def test_the_good_transfer_payload_names_its_account_and_server() -> None:
    vector = VECTORS["transfer_payload"]
    for case in vector["valid"]:
        for form in (case["url"], case["payload"]):
            read = read_transfer_payload(form, now=vector["check_at"])
            assert read.account_id == case["account_id"] == VECTORS["alice"]["account_id"]
            assert read.server_url == case["server_url"]
            assert read.device_id == case["device_id"]
            assert read.label == case["label"]
            assert read.created_at == case["created_at"]
            assert read.keys.signing_public_key == VECTORS["alice"]["signing_public_key"]


def test_a_transfer_payload_without_a_server_origin_is_refused() -> None:
    vector = VECTORS["transfer_payload"]
    for case in vector["invalid"]:
        with pytest.raises(ValueError, match="older TaoS"):
            read_transfer_payload(case["payload"], now=vector["check_at"])
        with pytest.raises(ValueError, match="older TaoS"):
            AccountKeys.import_transfer_payload(case["payload"], now=vector["check_at"])
    assert "Update TaoS on the other device" in ACCOUNT_TRANSFER_NO_SERVER


def test_export_writes_the_normalized_server_and_refuses_a_non_origin() -> None:
    keys = AccountKeys.generate()
    exported = keys.export_for_transfer(
        device_id="d", label="L", server_url="HTTPS://Chat.Example.org:443/", created_at=1_800_000_000
    )
    assert exported.server_url == "https://chat.example.org"
    assert read_transfer_payload(exported.qr_payload, now=1_800_000_000).server_url == (
        "https://chat.example.org"
    )
    with pytest.raises(ValueError, match="origin"):
        keys.export_for_transfer(device_id="d", label="L", server_url="https://chat.example.org/x")


@pytest.mark.parametrize(
    ("value", "normalized"),
    [
        ("https://chat.example.org", "https://chat.example.org"),
        ("https://chat.example.org/", "https://chat.example.org"),
        ("HTTPS://CHAT.example.ORG:443", "https://chat.example.org"),
        ("https://chat.example.org:8443", "https://chat.example.org:8443"),
        ("http://localhost:1033", "http://localhost:1033"),
        ("http://127.0.0.1", "http://127.0.0.1"),
        ("http://[::1]:1033/", "http://[::1]:1033"),
        ("http://chat.example.org", None),
        ("https://chat.example.org/taos", None),
        ("https://chat.example.org?x=1", None),
        ("https://chat.example.org/#top", None),
        ("https://user:pw@chat.example.org", None),
        ("ftp://chat.example.org", None),
        ("https://", None),
        (" https://chat.example.org", None),
        ("", None),
        (None, None),
    ],
)
def test_server_addresses_normalize_as_the_broker_does(value: object, normalized: str | None) -> None:
    assert normalize_server_url(value) == normalized


def _envelope(raw: dict) -> MessageEnvelope:
    return MessageEnvelope(**raw)


def test_the_message_key_is_derived_and_opens_only_its_envelope() -> None:
    vector = VECTORS["message_key"]
    bob = AccountKeys.from_private_key_bytes(
        signing_private_key=bytes(32),
        encryption_private_key=b64decode(vector["recipient_encryption_private_key"]),
    )
    assert bob.encryption_public_key == VECTORS["bob"]["encryption_public_key"]
    envelope = _envelope(vector["envelope"])
    # The envelope is a real one, signed by alice: the same bytes a report sends.
    alice_signing = VECTORS["alice"]["signing_public_key"]
    from cryptography.hazmat.primitives.asymmetric import ed25519

    ed25519.Ed25519PublicKey.from_public_bytes(b64decode(alice_signing)).verify(
        b64decode(envelope.envelope_signature), canonical_message(envelope).encode("utf-8")
    )

    key = bob.message_key(envelope)
    assert b64encode(key) == vector["message_key"]
    plaintext = open_with_message_key(key, envelope)
    assert plaintext.decode("utf-8") == vector["plaintext"]
    assert bob.decrypt_from_payload(envelope) == plaintext
    payload = json.loads(plaintext)
    assert payload["text"] == vector["text"]
    assert [
        {k: a[k] for k in ("kind", "filename", "mime_type")} for a in payload["attachments"]
    ] == vector["attachments"]

    wrong = bytes([key[0] ^ 1]) + key[1:]
    with pytest.raises(InvalidTag):
        open_with_message_key(wrong, envelope)


def _aad(purpose: str) -> bytes:
    return f"taos-local:v1:{purpose}".encode("utf-8")


def test_the_local_store_vector_opens_and_seals_byte_for_byte() -> None:
    vector = VECTORS["local_store"]
    key = AESGCM(b64decode(vector["key"]))
    for case in vector["cases"]:
        sealed = b64decode(case["sealed"])
        assert sealed[:4] == b"TSL1"
        nonce = sealed[4:16]
        assert nonce == b64decode(case["nonce"])
        assert len(sealed) == 4 + 12 + len(case["plaintext"].encode("utf-8")) + 16
        assert key.decrypt(nonce, sealed[16:], _aad(case["purpose"])).decode("utf-8") == case["plaintext"]
        # The same key, nonce and purpose seal to the same bytes on every platform.
        assert key.encrypt(nonce, case["plaintext"].encode("utf-8"), _aad(case["purpose"])) == sealed[16:]
        # The column form is the same nonce, ciphertext and tag behind "TSL1.".
        assert case["column"].startswith("TSL1.")
        assert b64decode(case["column"][len("TSL1."):]) == sealed[4:]
        # Under any other purpose the value does not open.
        with pytest.raises(InvalidTag):
            key.decrypt(nonce, sealed[16:], _aad(case["purpose"] + "x"))
    purposes = [case["purpose"] for case in vector["cases"]]
    assert len(set(purposes)) == len(purposes)
