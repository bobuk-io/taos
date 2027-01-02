"""Key rotation and device keys (docs/protocol.md "Key rotation and device keys (schema 32)").

An account may reissue its keys: a record signed by the signing key it replaces and by the new
one, the account id staying the hash of the first signing key. The records in generation order
are the account's ``key_chain``. A chain *holds* for an account id and a pair of keys when it
starts at the key the id names, every link is signed by both its keys, and it ends at the pair.
Signing keys of the chain other than the last are *retired*: an envelope still verifies under one
when its ``sent_at`` is not later than the ``issued_at`` of the record that retired it — and, from the
inbox, only for 7 days after the device learned of that record (docs/protocol.md "Retired keys",
``envelope_key_verdict``).

The new keys reach the account's other devices in *packages*, each sealed to one device's own
X25519 key, which the account certified with its signing key. Everything here is pure: the shared
vectors (``tests/envelope_vectors.json``, ``key_rotation``) are made and checked with it, by this
library, tao-core, Swift and the broker alike.
"""

from __future__ import annotations

import json
import os
import time
from dataclasses import dataclass
from typing import Any, Iterable, Mapping, Sequence

from cryptography.exceptions import InvalidSignature, InvalidTag
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ed25519, x25519
from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

from .protocol import (
    MessageEnvelope,
    account_id_from_signing_public_key,
    b64decode,
    b64encode,
    canonical_key_bundle_v2,
    canonical_message,
    json_bytes,
)

KEY_ROTATION_CANON = "tao-silence:key-rotation:v1"
DEVICE_KEY_CANON = "tao-silence:device-key:v1"
KEY_PACKAGE_INFO = b"tao-silence:key-package:v1"
KEY_PACKAGE_VERSION = 1
# docs/protocol.md "Key rotation": the broker refuses a package larger than this.
KEY_PACKAGE_MAX_BYTES = 16 * 1024
# docs/protocol.md "Late devices": a package names at most this many of the devices packaged with it.
PACKAGED_DEVICES_MAX = 40


@dataclass(frozen=True)
class KeyRotation:
    """One record of an account's ``key_chain``."""

    generation: int
    previous_signing_public_key: str
    signing_public_key: str
    encryption_public_key: str
    issued_at: int
    previous_signature: str
    signature: str

    @classmethod
    def from_json(cls, value: Any) -> KeyRotation | None:
        """The record ``value`` names, or None when a field is missing or of the wrong type."""
        if not isinstance(value, dict):
            return None
        generation = value.get("generation")
        issued_at = value.get("issued_at")
        strings = [
            value.get(name)
            for name in (
                "previous_signing_public_key",
                "signing_public_key",
                "encryption_public_key",
                "previous_signature",
                "signature",
            )
        ]
        if type(generation) is not int or type(issued_at) is not int:
            return None
        if not all(isinstance(item, str) and item for item in strings):
            return None
        return cls(generation, strings[0], strings[1], strings[2], issued_at, strings[3], strings[4])

    def as_json(self) -> dict[str, Any]:
        return {
            "generation": self.generation,
            "previous_signing_public_key": self.previous_signing_public_key,
            "signing_public_key": self.signing_public_key,
            "encryption_public_key": self.encryption_public_key,
            "issued_at": self.issued_at,
            "previous_signature": self.previous_signature,
            "signature": self.signature,
        }


def key_chain_from_json(value: Any) -> list[KeyRotation] | None:
    """A payload's ``key_chain``: ``[]`` when absent (a broker without ``key-rotation``), None when
    it is there and malformed."""
    if value is None:
        return []
    if not isinstance(value, list):
        return None
    chain = [KeyRotation.from_json(item) for item in value]
    if any(item is None for item in chain):
        return None
    return [item for item in chain if item is not None]


def canonical_key_rotation(
    account_id: str,
    *,
    generation: int,
    previous_signing_public_key: str,
    signing_public_key: str,
    encryption_public_key: str,
    issued_at: int,
) -> str:
    """The canon both signatures of a rotation record cover."""
    return (
        f"{KEY_ROTATION_CANON}\n"
        f"account-id:{account_id}\n"
        f"generation:{generation}\n"
        f"previous-signing-public-key:{previous_signing_public_key}\n"
        f"signing-public-key:{signing_public_key}\n"
        f"encryption-public-key:{encryption_public_key}\n"
        f"issued-at:{issued_at}"
    )


def canonical_of(account_id: str, record: KeyRotation) -> str:
    return canonical_key_rotation(
        account_id,
        generation=record.generation,
        previous_signing_public_key=record.previous_signing_public_key,
        signing_public_key=record.signing_public_key,
        encryption_public_key=record.encryption_public_key,
        issued_at=record.issued_at,
    )


def _verifies(public_key: str, message: bytes, signature: str) -> bool:
    try:
        key = b64decode(public_key)
        if len(key) != 32:
            return False
        ed25519.Ed25519PublicKey.from_public_bytes(key).verify(b64decode(signature), message)
    except (InvalidSignature, ValueError, TypeError):
        return False
    return True


def _names_account(signing_public_key: str, account_id: str) -> bool:
    try:
        return len(b64decode(signing_public_key)) == 32 and (
            account_id_from_signing_public_key(signing_public_key) == account_id
        )
    except (ValueError, TypeError):
        return False


def key_chain_problem(
    account_id: str,
    chain: Sequence[KeyRotation],
    signing_public_key: str,
    encryption_public_key: str | None = None,
) -> str | None:
    """Why ``chain`` does not hold for ``account_id`` and these keys, or None when it does. An
    empty chain holds when the signing key hashes to the id; ``encryption_public_key`` None skips
    the comparison of the last record's encryption key (an envelope check has no use for it)."""
    if not chain:
        if _names_account(signing_public_key, account_id):
            return None
        return "the signing key is not the one the account id names"
    if not _names_account(chain[0].previous_signing_public_key, account_id):
        return "the key chain does not start at the key the account id names"
    previous_key = chain[0].previous_signing_public_key
    previous_issued_at = 0
    for index, record in enumerate(chain, start=1):
        if record.generation != index:
            return "the key chain's generations are out of order"
        if record.previous_signing_public_key != previous_key:
            return "a record of the key chain does not follow the one before it"
        if record.issued_at <= previous_issued_at:
            return "the key chain's records are not in time order"
        canon = canonical_of(account_id, record).encode("utf-8")
        if not _verifies(record.previous_signing_public_key, canon, record.previous_signature):
            return "a record of the key chain is not signed by the key it replaces"
        if not _verifies(record.signing_public_key, canon, record.signature):
            return "a record of the key chain is not signed by its new key"
        previous_key = record.signing_public_key
        previous_issued_at = record.issued_at
    last = chain[-1]
    if last.signing_public_key != signing_public_key:
        return "the key chain does not end at the signing key offered"
    if encryption_public_key is not None and last.encryption_public_key != encryption_public_key:
        return "the key chain does not end at the encryption key offered"
    return None


def key_bundle_verifies(signing_public_key: str, encryption_public_key: str, bundle: Any) -> bool:
    """Whether a key bundle v2 (``KeyBundle``) verifies under ``signing_public_key`` over the two
    keys — the bundle check of docs/protocol.md "Key bundle v2" without the id comparison, which
    the chain makes for an account that reissued its keys."""
    if getattr(bundle, "version", None) != 2 or getattr(bundle, "issued_at", 0) <= 0:
        return False
    canon = canonical_key_bundle_v2(signing_public_key, encryption_public_key, bundle.issued_at)
    return _verifies(signing_public_key, canon.encode("utf-8"), getattr(bundle, "signature", ""))


def signing_keys(chain: Sequence[KeyRotation], signing_public_key: str) -> list[tuple[str, int | None]]:
    """Every signing key of a chain that holds, oldest first, each with when it was retired (the
    ``issued_at`` of the record that replaced it); the current key's is None."""
    if not chain:
        return [(signing_public_key, None)]
    keys: list[tuple[str, int | None]] = [(chain[0].previous_signing_public_key, chain[0].issued_at)]
    for index, record in enumerate(chain):
        retired = chain[index + 1].issued_at if index + 1 < len(chain) else None
        keys.append((record.signing_public_key, retired))
    return keys


def envelope_chain_problem(
    envelope: MessageEnvelope,
    signer_account_id: str,
    signing_public_key: str,
    chain: Sequence[KeyRotation],
) -> str | None:
    """Why ``envelope`` is not what ``signer_account_id`` signed, or None when it is
    (docs/client.md "Message authenticity"): the chain must hold for the signer and its current
    ``signing_public_key``, and the signature must verify under the current key, or under a
    retired key of the chain when ``sent_at`` is not later than that key's retirement."""
    problem = key_chain_problem(signer_account_id, chain, signing_public_key)
    if problem is not None:
        return problem
    try:
        canon = canonical_message(envelope).encode("utf-8")
    except ValueError:
        return "the envelope's version is unknown"
    for key, retired_at in reversed(signing_keys(chain, signing_public_key)):
        if retired_at is not None and envelope.sent_at > retired_at:
            continue
        if _verifies(key, canon, envelope.envelope_signature):
            return None
    return "its signature does not verify under its sender's key"


# docs/protocol.md "Retired keys": a client takes an envelope from the inbox or the live socket under
# a retired key only this long after it learned of the record that retired the key.
RETIRED_KEY_CLIENT_WINDOW_MS = 7 * 24 * 60 * 60 * 1000
# The broker's own window, by its clock from storing the record (for reference: the broker applies it).
RETIRED_KEY_BROKER_WINDOW_MS = 24 * 60 * 60 * 1000


def envelope_key_verdict(
    envelope: MessageEnvelope,
    signer_account_id: str,
    signing_public_key: str,
    chain: Sequence[KeyRotation],
    *,
    from_history: bool,
    learned_at: Mapping[int, int],
    now_ms: int,
) -> str:
    """docs/protocol.md "Retired keys": ``"current"`` when the signer's current key signed
    ``envelope``; ``"retired"`` when a retired key of ``chain`` signed it no later than the
    ``issued_at`` of the record that retired it, and it comes from history (``from_history``) or the
    device learned of that record (``learned_at``, by generation; a record without a mark is learned
    now) less than ``RETIRED_KEY_CLIENT_WINDOW_MS`` before ``now_ms``; ``"retired_window_closed"``
    for the same from the inbox learned of longer ago; ``"invalid"`` for anything else — the chain
    does not hold, or no key of it signed in its time."""
    if key_chain_problem(signer_account_id, chain, signing_public_key) is not None:
        return "invalid"
    try:
        canon = canonical_message(envelope).encode("utf-8")
    except ValueError:
        return "invalid"
    if _verifies(signing_public_key, canon, envelope.envelope_signature):
        return "current"
    for record in chain:
        if envelope.sent_at > record.issued_at:
            continue
        if not _verifies(record.previous_signing_public_key, canon, envelope.envelope_signature):
            continue
        if from_history:
            return "retired"
        learned = learned_at.get(record.generation, now_ms)
        return "retired" if now_ms - learned < RETIRED_KEY_CLIENT_WINDOW_MS else "retired_window_closed"
    return "invalid"


def learned_mark(record: KeyRotation | Mapping[str, Any]) -> str:
    """The key a record's ``learned_at`` mark is kept under (with its account): its generation and
    the signing key it brought, so another record of that generation (a fork) is not taken for it."""
    if isinstance(record, KeyRotation):
        return f"{record.generation}:{record.signing_public_key}"
    return f"{record.get('generation')}:{record.get('signing_public_key')}"


# ---- device keys ---------------------------------------------------------------------------------


def canonical_device_key(account_id: str, device_id: str, public_key: str) -> str:
    return (
        f"{DEVICE_KEY_CANON}\n"
        f"account-id:{account_id}\n"
        f"device-id:{device_id}\n"
        f"public-key:{public_key}"
    )


def device_key_verifies(
    account_id: str,
    device_id: str,
    public_key: str,
    signature: str,
    account_signing_keys: Iterable[str],
) -> bool:
    """Whether a device key certificate was signed by one of ``account_signing_keys`` (the
    account's chain: a device registered before a rotation was certified by a retired key)."""
    try:
        if len(b64decode(public_key)) != 32:
            return False
    except (ValueError, TypeError):
        return False
    canon = canonical_device_key(account_id, device_id, public_key).encode("utf-8")
    return any(_verifies(key, canon, signature) for key in account_signing_keys)


DEVICE_KEY_V2_CANON = "tao-silence:device-key:v2"
DEVICE_KEY_V2_VERSION = 2


def canonical_device_key_v2(
    account_id: str,
    device_id: str,
    *,
    request_public_key: str,
    package_public_key: str,
    key_generation: int,
    issued_at: int,
) -> str:
    """docs/protocol.md "Device request keys": the canon of a device certificate v2, which the
    account's key of ``key_generation`` and the device's request key both sign."""
    return (
        f"{DEVICE_KEY_V2_CANON}\n"
        f"account-id:{account_id}\n"
        f"device-id:{device_id}\n"
        f"request-public-key:{request_public_key}\n"
        f"package-public-key:{package_public_key}\n"
        f"key-generation:{key_generation}\n"
        f"issued-at:{issued_at}"
    )


def _key_32(value: Any) -> bool:
    try:
        return isinstance(value, str) and len(b64decode(value)) == 32
    except (ValueError, TypeError):
        return False


def device_key_v2_problem(
    account_id: str,
    device_id: str,
    certificate: Any,
    account_signing_public_key: str,
    key_generation: int,
) -> str | None:
    """Why ``certificate`` is not a device certificate v2 of ``(account_id, device_id)`` certified
    by ``account_signing_public_key`` at ``key_generation`` — the account's current key and
    generation — or None when it is (docs/protocol.md "Device request keys")."""
    if not isinstance(certificate, dict) or certificate.get("version") != DEVICE_KEY_V2_VERSION:
        return "not a version 2 certificate"
    request_key = certificate.get("request_public_key")
    package_key = certificate.get("package_public_key")
    generation = certificate.get("key_generation")
    issued_at = certificate.get("issued_at")
    if not _key_32(request_key) or not _key_32(package_key):
        return "the certificate's keys are not 32 bytes"
    if type(generation) is not int or type(issued_at) is not int or issued_at <= 0:
        return "the certificate's generation or issued_at is malformed"
    if generation != key_generation:
        return "the certificate is not at the account's current generation"
    canon = canonical_device_key_v2(
        account_id,
        device_id,
        request_public_key=request_key,
        package_public_key=package_key,
        key_generation=generation,
        issued_at=issued_at,
    ).encode("utf-8")
    if not _verifies(account_signing_public_key, canon, str(certificate.get("signature") or "")):
        return "the account's signature does not verify"
    if not _verifies(request_key, canon, str(certificate.get("request_signature") or "")):
        return "the request key's signature does not verify"
    return None


def x25519_public(private_key: x25519.X25519PrivateKey) -> bytes:
    return private_key.public_key().public_bytes(
        encoding=serialization.Encoding.Raw, format=serialization.PublicFormat.Raw
    )


def ed25519_public(private_key: ed25519.Ed25519PrivateKey) -> bytes:
    return private_key.public_key().public_bytes(
        encoding=serialization.Encoding.Raw, format=serialization.PublicFormat.Raw
    )


def private_bytes(private_key: ed25519.Ed25519PrivateKey | x25519.X25519PrivateKey) -> bytes:
    return private_key.private_bytes(
        encoding=serialization.Encoding.Raw,
        format=serialization.PrivateFormat.Raw,
        encryption_algorithm=serialization.NoEncryption(),
    )


# ---- packages ------------------------------------------------------------------------------------


def key_package_aad(account_id: str, device_id: str, key_generation: int) -> bytes:
    return (
        "tao-silence:key-package:v1\n"
        f"account-id:{account_id}\n"
        f"device-id:{device_id}\n"
        f"key-generation:{key_generation}"
    ).encode("utf-8")


def _package_key(shared: bytes, ephemeral_public_key: bytes, device_public_key: bytes) -> bytes:
    return HKDF(
        algorithm=hashes.SHA256(),
        length=32,
        salt=None,
        info=KEY_PACKAGE_INFO + ephemeral_public_key + device_public_key,
    ).derive(shared)


def key_package_plaintext(
    *,
    account_id: str,
    key_generation: int,
    signing_private_key: str,
    encryption_private_key: str,
    previous_encryption_private_keys: Sequence[str],
    packaged_devices: Mapping[str, str] | None = None,
) -> bytes:
    """``packaged_devices``: whom this rotation gives a package, device id to package public key
    (docs/protocol.md "Late devices"); at most ``PACKAGED_DEVICES_MAX`` of them are named."""
    content: dict[str, Any] = {
        "version": KEY_PACKAGE_VERSION,
        "account_id": account_id,
        "key_generation": key_generation,
        "signing_private_key": signing_private_key,
        "encryption_private_key": encryption_private_key,
        "previous_encryption_private_keys": list(previous_encryption_private_keys),
    }
    if packaged_devices is not None:
        content["packaged_devices"] = [
            {"device_id": device_id, "package_public_key": key}
            for device_id, key in list(packaged_devices.items())[:PACKAGED_DEVICES_MAX]
        ]
    return json_bytes(content)


def packaged_devices_of(content: Mapping[str, Any]) -> dict[str, str]:
    """The ``packaged_devices`` an opened package names, device id to package public key; empty from a
    client that did not say."""
    return {
        item["device_id"]: item["package_public_key"]
        for item in content.get("packaged_devices") or []
        if isinstance(item, dict)
        and isinstance(item.get("device_id"), str)
        and isinstance(item.get("package_public_key"), str)
    }


def seal_key_package(
    device_public_key: str,
    *,
    account_id: str,
    device_id: str,
    key_generation: int,
    plaintext: bytes,
    ephemeral_private_key: x25519.X25519PrivateKey | None = None,
    nonce: bytes | None = None,
) -> str:
    """``plaintext`` sealed to one device's key (docs/protocol.md "Key rotation", the package).
    ``ephemeral_private_key`` and ``nonce`` are for the shared vectors; leave them out."""
    device_key = b64decode(device_public_key)
    ephemeral = ephemeral_private_key or x25519.X25519PrivateKey.generate()
    ephemeral_public_key = x25519_public(ephemeral)
    shared = ephemeral.exchange(x25519.X25519PublicKey.from_public_bytes(device_key))
    nonce = nonce if nonce is not None else os.urandom(12)
    sealed = ChaCha20Poly1305(_package_key(shared, ephemeral_public_key, device_key)).encrypt(
        nonce, plaintext, key_package_aad(account_id, device_id, key_generation)
    )
    return b64encode(
        json_bytes(
            {
                "ephemeral_public_key": b64encode(ephemeral_public_key),
                "nonce": b64encode(nonce),
                "ciphertext": b64encode(sealed),
            }
        )
    )


def open_key_package(
    device_private_key: x25519.X25519PrivateKey,
    package: str,
    *,
    account_id: str,
    device_id: str,
    key_generation: int,
) -> dict[str, Any]:
    """The plaintext of a package sealed to this device, as JSON. ``ValueError`` when it does not
    open or is not a version-1 package for this account and generation."""
    try:
        wrapper = json.loads(b64decode(package))
        ephemeral_public_key = b64decode(wrapper["ephemeral_public_key"])
        nonce = b64decode(wrapper["nonce"])
        sealed = b64decode(wrapper["ciphertext"])
        shared = device_private_key.exchange(x25519.X25519PublicKey.from_public_bytes(ephemeral_public_key))
        plaintext = ChaCha20Poly1305(
            _package_key(shared, ephemeral_public_key, x25519_public(device_private_key))
        ).decrypt(nonce, sealed, key_package_aad(account_id, device_id, key_generation))
        content = json.loads(plaintext)
    except (InvalidTag, KeyError, TypeError, ValueError) as error:
        raise ValueError(f"the key package does not open: {error}") from error
    if (
        not isinstance(content, dict)
        or content.get("version") != KEY_PACKAGE_VERSION
        or content.get("account_id") != account_id
        or content.get("key_generation") != key_generation
    ):
        raise ValueError("the key package is not this account's at this generation")
    return content


@dataclass(frozen=True)
class RotationDevice:
    """A device of the account as ``GET /v1/devices`` lists it, with its device key: a v1
    certificate (``public_key``, ``signature``) or, with ``certificate``, the whole v2 one
    (docs/protocol.md "Device request keys"), whose ``public_key`` is its package key.
    ``package_waiting``: the broker still holds the last rotation's package for it ("Late devices")."""

    device_id: str
    public_key: str
    signature: str
    certificate: dict[str, Any] | None = None
    package_waiting: bool = False

    @classmethod
    def from_json(cls, entry: Any) -> RotationDevice | None:
        """A ``GET /v1/devices`` entry, or None when it has no device key."""
        if not isinstance(entry, dict) or not isinstance(entry.get("device_id"), str):
            return None
        key = entry.get("device_key")
        if not isinstance(key, dict):
            return None
        waiting = entry.get("key_package_waiting") is True
        if key.get("version") == DEVICE_KEY_V2_VERSION:
            return cls(entry["device_id"], str(key.get("package_public_key") or ""), str(key.get("signature") or ""), dict(key), waiting)
        if not isinstance(key.get("public_key"), str) or not isinstance(key.get("signature"), str):
            return None
        return cls(entry["device_id"], key["public_key"], key["signature"], package_waiting=waiting)


def now_ms() -> int:
    return int(time.time() * 1000)
