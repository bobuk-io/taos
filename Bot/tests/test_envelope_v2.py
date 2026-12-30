"""Envelope v2 (docs/protocol.md "Envelope v2") on the shared vectors (`tests/envelope_vectors.json`
`envelope_v2`, also run by tao-core, Swift and the broker): the canon, the AAD, the key bound to both
public keys, the padding, the sealed bytes byte for byte; the envelopes that must not open although
their signature holds; the signature forgeries; and the stored v1 envelope that still opens."""

from __future__ import annotations

import json
from dataclasses import replace
from pathlib import Path

import pytest
from cryptography.hazmat.primitives.asymmetric import x25519

from tao_bot.app import envelope_signature_problem
from tao_bot.client import message_envelope_from_payload
from tao_bot.crypto import (
    AccountKeys,
    open_with_message_key,
    pad_plaintext,
    padded_length,
    seal_envelope_ciphertext,
    unpad_plaintext,
)
from tao_bot.protocol import (
    ENVELOPE_VERSION,
    MessageEnvelope,
    b64decode,
    b64encode,
    canonical_message,
    envelope_header,
)

VECTORS = json.loads((Path(__file__).parent / "envelope_vectors.json").read_text())
V2 = VECTORS["envelope_v2"]
ALICE_SIGNING = VECTORS["alice"]["signing_public_key"]


def _bob() -> AccountKeys:
    bob = AccountKeys.from_private_key_bytes(
        signing_private_key=bytes((3 + i) % 256 for i in range(32)),
        encryption_private_key=b64decode(V2["recipient_encryption_private_key"]),
    )
    assert bob.encryption_public_key == V2["recipient_encryption_public_key"]
    assert bob.encryption_public_key == VECTORS["bob"]["encryption_public_key"]
    assert bob.account_id == VECTORS["bob"]["account_id"]
    return bob


def _envelope(raw: dict) -> MessageEnvelope:
    # Read the way the library reads the broker's JSON, so the version is carried as it came.
    return message_envelope_from_payload(raw)


def test_the_canon_starts_with_the_version() -> None:
    first = _envelope(V2["cases"][0]["envelope"])
    assert first.version == ENVELOPE_VERSION == "v2"
    assert canonical_message(first) == V2["canonical_of_first"]
    assert V2["canonical_of_first"].startswith("tao-silence:message:v2\n")


@pytest.mark.parametrize(("length", "padded"), V2["padding"])
def test_the_padding_table(length: int, padded: int) -> None:
    assert padded_length(length) == padded
    plaintext = bytes([0x41]) * length
    assert len(pad_plaintext(plaintext)) == padded
    assert unpad_plaintext(pad_plaintext(plaintext)) == plaintext


def test_unpadding_needs_the_marker() -> None:
    for bad in (b"", bytes(256), b"abc" + bytes(253), b"abc\x81" + bytes(252)):
        with pytest.raises(ValueError, match="marker"):
            unpad_plaintext(bad)
    # Zeros of the plaintext itself stay: only what follows the last 0x80 is padding.
    assert unpad_plaintext(b"a\x00\x80" + bytes(5)) == b"a\x00"


@pytest.mark.parametrize("case", V2["cases"], ids=[c["name"] for c in V2["cases"]])
def test_each_case_verifies_derives_opens_and_seals_byte_for_byte(case: dict) -> None:
    bob = _bob()
    envelope = _envelope(case["envelope"])
    plaintext = b64decode(case["plaintext"])
    assert envelope_signature_problem(envelope, ALICE_SIGNING) is None
    assert envelope_header(envelope) == case["aad"]
    assert canonical_message(envelope) == f"{case['aad']}\nciphertext:{envelope.ciphertext}"

    key = bob.message_key(envelope)
    assert b64encode(key) == case["message_key"]
    assert bob.decrypt_from_payload(envelope) == plaintext
    assert open_with_message_key(key, envelope) == plaintext
    assert padded_length(len(plaintext)) == case["padded_length"]

    ephemeral = x25519.X25519PrivateKey.from_private_bytes(b64decode(case["ephemeral_private_key"]))
    sealed = seal_envelope_ciphertext(
        replace(envelope, ciphertext="", envelope_signature=""),
        bob.encryption_public_key,
        plaintext,
        ephemeral_private_key=ephemeral,
    )
    wrapper = json.loads(b64decode(sealed))
    assert wrapper == {"ephemeral_public_key": case["ephemeral_public_key"], "ciphertext": case["sealed"]}
    assert sealed == envelope.ciphertext


@pytest.mark.parametrize("case", V2["must_not_open"], ids=[c["why"] for c in V2["must_not_open"]])
def test_a_signed_envelope_that_must_not_open(case: dict) -> None:
    envelope = _envelope(case["envelope"])
    assert envelope_signature_problem(envelope, ALICE_SIGNING) is None
    with pytest.raises(Exception):
        _bob().decrypt_from_payload(envelope)


@pytest.mark.parametrize("case", V2["invalid"], ids=[c["why"] for c in V2["invalid"]])
def test_a_forged_signature_never_verifies(case: dict) -> None:
    assert envelope_signature_problem(_envelope(case["envelope"]), ALICE_SIGNING) is not None


def test_what_the_library_seals_is_v2_and_opens() -> None:
    alice, bob = AccountKeys.generate(), AccountKeys.generate()
    envelope = alice.message_envelope(
        sender_device_id="alice-mac",
        recipient_account_id=bob.account_id,
        recipient_encryption_public_key=bob.encryption_public_key,
        plaintext=b"hello",
    )
    assert envelope.version == "v2"
    assert json.loads(envelope.as_json())["version"] == "v2"
    assert canonical_message(envelope).startswith("tao-silence:message:v2\n")
    assert envelope_signature_problem(envelope, alice.signing_public_key) is None
    assert bob.decrypt_from_payload(envelope) == b"hello"
    # The broker sees a bucket, not the length.
    sealed = b64decode(json.loads(b64decode(envelope.ciphertext))["ciphertext"])
    assert len(sealed) == 256 + 16
    # Moved into another envelope (here: another id, signed again), the ciphertext does not open.
    moved = replace(envelope, message_id="another-id")
    moved = replace(moved, envelope_signature=alice.sign(canonical_message(moved).encode("utf-8")))
    assert envelope_signature_problem(moved, alice.signing_public_key) is None
    with pytest.raises(Exception):
        bob.decrypt_from_payload(moved)
    # Without its version it is not a v1 envelope: the signature no longer holds.
    assert envelope_signature_problem(replace(envelope, version=None), alice.signing_public_key)


def test_a_stored_v1_envelope_still_opens() -> None:
    """docs/protocol.md "Envelope v1, read only": the `message_key` vector is a v1 envelope."""
    vector = VECTORS["message_key"]
    raw = vector["envelope"]
    assert "version" not in raw
    envelope = _envelope(raw)
    assert envelope.version is None
    assert envelope_signature_problem(envelope, ALICE_SIGNING) is None
    bob = AccountKeys.from_private_key_bytes(
        signing_private_key=bytes(32),
        encryption_private_key=b64decode(vector["recipient_encryption_private_key"]),
    )
    assert b64encode(bob.message_key(envelope)) == vector["message_key"]
    assert bob.decrypt_from_payload(envelope).decode("utf-8") == vector["plaintext"]
    assert "version" not in json.loads(envelope.as_json())
