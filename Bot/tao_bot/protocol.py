from __future__ import annotations

import base64
import hashlib
import json
import re
import time
import urllib.parse
from collections.abc import Sequence
from dataclasses import asdict, dataclass
from typing import Any, NamedTuple

from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey

PROTOCOL_VERSION = "v1"

# docs/protocol.md "Request canon v2": the header that names the canon a request is signed with.
SIGNATURE_VERSION_HEADER = "x-tao-signature-version"
REQUEST_V2_CAPABILITY = "request-v2"
# docs/protocol.md "Request canon v3" and "Device request keys": the canon that names its broker and
# its signer, the two headers that go with it, and the capabilities that turn them on.
REQUEST_V3_CAPABILITY = "request-v3"
DEVICE_KEYS_V2_CAPABILITY = "device-keys-v2"
SIGNER_HEADER = "x-tao-signer"
HOST_HEADER = "x-tao-host"
SIGNER_DEVICE = "device"
SIGNER_ACCOUNT = "account"
# docs/protocol.md "The device's clock": an offset this small is no offset.
CLOCK_OFFSET_IGNORED_SECONDS = 30


class _BrokerClock:
    """How far this machine's clock is from the broker's (docs/protocol.md "The device's clock"):
    every request signature, envelope ``sent_at`` and transfer payload uses ``now()``. One per process —
    a bot talks to one broker."""

    def __init__(self) -> None:
        self.offset_seconds = 0

    def now(self) -> float:
        return time.time() + self.offset_seconds

    def set_from_server_time(self, server_time: int, *, local: float | None = None) -> int:
        """Takes the broker's ``server_time`` (Unix seconds); returns the offset in effect."""
        offset = int(round(server_time - (time.time() if local is None else local)))
        self.offset_seconds = 0 if abs(offset) < CLOCK_OFFSET_IGNORED_SECONDS else offset
        return self.offset_seconds


BROKER_CLOCK = _BrokerClock()
# docs/protocol.md "Envelope v2": the version of every envelope anyone sends. An envelope without
# ``version`` is a stored v1 one from before the flag day, read and never sent.
ENVELOPE_VERSION = "v2"
# docs/protocol.md "Envelope v1, read only": 2026-11-11T00:00Z in Unix ms. A v1 envelope is taken from
# history alone, and only when its signed ``sent_at`` is before it.
ENVELOPE_V1_CUTOFF_MS = 1_794_355_200_000
BASE62_ALPHABET = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
# A deletion key (docs/protocol.md "Messages"); the broker answers any other value with 400.
DELETION_KEY_RE = re.compile(r"[A-Za-z0-9._:-]{1,128}")
# A tombstone names, and each list of POST /v1/messages/delete holds, at most this many ids.
MAX_DELETE_IDS = 500


def b64encode(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def b64decode(value: str) -> bytes:
    padding = "=" * (-len(value) % 4)
    return base64.urlsafe_b64decode(value + padding)


def json_bytes(value: Any) -> bytes:
    return json.dumps(value, separators=(",", ":"), sort_keys=True).encode("utf-8")


def sha256_hex(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def sha256_base62(data: bytes) -> str:
    return base62_encode(hashlib.sha256(data).digest())


def base62_encode(data: bytes) -> str:
    number = int.from_bytes(data, "big")
    if number == 0:
        return "0"

    encoded: list[str] = []
    while number:
        number, remainder = divmod(number, 62)
        encoded.append(BASE62_ALPHABET[remainder])
    return "".join(reversed(encoded))


def account_id_from_signing_public_key(signing_public_key: str) -> str:
    return sha256_base62(b64decode(signing_public_key))


@dataclass(frozen=True)
class KeyBundle:
    """docs/protocol.md "Key bundle v2": the account's checkable signature over its signing and
    encryption keys and ``issued_at`` (ms), with no display name in the canon."""

    version: int
    issued_at: int
    signature: str


KEY_BUNDLE_V2_VERSION = 2


@dataclass(frozen=True)
class AccountRegistration:
    display_name: str | None
    signing_public_key: str
    encryption_public_key: str
    key_bundle_signature: str
    key_bundle: KeyBundle | None = None

    def as_json(self) -> bytes:
        payload = asdict(self)
        if payload.get("key_bundle") is None:
            payload.pop("key_bundle", None)
        return json_bytes(payload)


@dataclass(frozen=True)
class SignedRequestParts:
    account_id: str
    device_id: str
    timestamp: int
    nonce: str
    signature: str
    # "v2" when the query is signed too (docs/protocol.md "Request canon v2"), "v3" when the host and
    # the signer are too ("Request canon v3"); None for v1.
    signature_version: str | None = None
    # v3 only: who signed ("device" or "account") and the broker's origin the request is meant for.
    signer: str | None = None
    host: str | None = None

    def headers(self) -> dict[str, str]:
        headers = {
            "x-tao-account-id": self.account_id,
            "x-tao-device-id": self.device_id,
            "x-tao-timestamp": str(self.timestamp),
            "x-tao-nonce": self.nonce,
            "x-tao-signature": self.signature,
        }
        if self.signature_version is not None:
            headers[SIGNATURE_VERSION_HEADER] = self.signature_version
        if self.signer is not None:
            headers[SIGNER_HEADER] = self.signer
        if self.host is not None:
            headers[HOST_HEADER] = self.host
        return headers


def timestamp_ms(value: int) -> int:
    """Normalize display/order epochs without rewriting a signed wire envelope."""
    return value * 1000 if value < 100_000_000_000 else value


@dataclass(frozen=True)
class MessageEnvelope:
    message_id: str
    sender_account_id: str
    sender_device_id: str
    recipient_account_id: str
    sent_at: int
    nonce: str
    ciphertext: str
    envelope_signature: str
    push_behavior: str | None = None
    push_preview: str | None = None
    push_image_url: str | None = None
    accepted_at_ms: int | None = None  # Unsigned broker metadata, never message chronology.
    # Unsigned deletion keys (schema 22): let the broker find every stored copy of a message, and
    # the replies of a thread whose root is deleted.
    client_message_id: str | None = None
    target_client_message_id: str | None = None
    thread_root_id: str | None = None
    # Unsigned hint (schema 27): the encrypted files the payload's attachments point at, so the
    # broker can tell a file nobody points at any more (docs/protocol.md "Orphan files").
    file_ids: tuple[str, ...] | None = None
    # docs/protocol.md "Envelope v2": "v2" on every envelope sent; None is a stored v1 envelope,
    # which is read and never sent. Signed through the first line of ``canonical_message``.
    version: str | None = None
    # docs/protocol.md "Envelope v2": the chat this copy belongs to — "we" for We, a group's
    # "grp_…", None for a direct message. The sender's and signed on v2 (the canon's chat-id line);
    # the broker's on a stored v1.
    chat_id: str | None = None
    # Unsigned broker metadata on a delivered copy: its acceptance order (docs/protocol.md
    # "Messages"). A group copy's author is checked against the revision in force at it
    # (docs/group-chats.md §4.3). Never sent.
    server_sequence: int | None = None

    @property
    def sent_at_ms(self) -> int:
        return timestamp_ms(self.sent_at)

    def unsigned_copy(self) -> MessageEnvelope:
        return MessageEnvelope(
            message_id=self.message_id,
            sender_account_id=self.sender_account_id,
            sender_device_id=self.sender_device_id,
            recipient_account_id=self.recipient_account_id,
            sent_at=self.sent_at,
            nonce=self.nonce,
            ciphertext=self.ciphertext,
            envelope_signature="",
            push_behavior=self.push_behavior,
            push_preview=self.push_preview,
            push_image_url=self.push_image_url,
            client_message_id=self.client_message_id,
            target_client_message_id=self.target_client_message_id,
            thread_root_id=self.thread_root_id,
            file_ids=self.file_ids,
            version=self.version,
            chat_id=self.chat_id,
        )

    def as_json(self) -> bytes:
        payload = asdict(self)
        for name in (
            "version",
            "chat_id",
            "push_behavior",
            "push_preview",
            "push_image_url",
            "accepted_at_ms",
            "client_message_id",
            "target_client_message_id",
            "thread_root_id",
            "file_ids",
            "server_sequence",
        ):
            if payload[name] is None:
                payload.pop(name)
        if "file_ids" in payload:
            payload["file_ids"] = list(payload["file_ids"])
        return json_bytes(payload)


class DeletionKeys(NamedTuple):
    client_message_id: str | None = None
    target_client_message_id: str | None = None
    thread_root_id: str | None = None


def deletion_keys(plaintext: bytes) -> DeletionKeys:
    """The deletion keys of an envelope carrying ``plaintext``: a ``tao-silence-message`` carries
    its ``client_message_id`` and, as a thread reply, its ``thread_root_id``; a reaction, edit,
    stream chunk or live location update the message it targets; nothing else carries any (tombstones, read receipts, secret
    requests, legacy text). An id the broker would refuse is left out rather than failing the send."""
    try:
        payload = json.loads(plaintext)
    except (ValueError, UnicodeDecodeError):
        return DeletionKeys()
    if not isinstance(payload, dict) or payload.get("version") != PROTOCOL_VERSION:
        return DeletionKeys()
    match payload.get("kind"):
        case "tao-silence-message":
            return DeletionKeys(
                client_message_id=_deletion_key(payload.get("client_message_id")),
                thread_root_id=_deletion_key(payload.get("thread_root_id")),
            )
        case (
            "tao-silence-reaction"
            | "tao-silence-edit"
            | "tao-silence-stream"
            | "tao-silence-location"
        ):
            return DeletionKeys(
                target_client_message_id=_deletion_key(payload.get("target_client_message_id"))
            )
        case _:
            return DeletionKeys()


FILE_ID_RE = re.compile(r"[0-9a-f]{32}")
FILE_IDS_MAX = 32


def attachment_file_ids(plaintext: bytes) -> tuple[str, ...] | None:
    """The ``file_ids`` hint of an envelope carrying ``plaintext`` (docs/protocol.md "Messages"):
    the ``blob.file_id`` of each attachment of a ``tao-silence-message`` — every part's, in order,
    for a file in ``blob.parts`` — once each, at most 32; ``None`` when it points at no encrypted
    file."""
    try:
        payload = json.loads(plaintext)
    except (ValueError, UnicodeDecodeError):
        return None
    if not isinstance(payload, dict) or payload.get("kind") != "tao-silence-message":
        return None
    attachments = payload.get("attachments")
    ids: list[str] = []
    for attachment in attachments if isinstance(attachments, list) else ():
        blob = attachment.get("blob") if isinstance(attachment, dict) else None
        if not isinstance(blob, dict):
            continue
        parts = blob.get("parts")
        sources = parts if isinstance(parts, list) and parts else [blob]
        for source in sources:
            file_id = source.get("file_id") if isinstance(source, dict) else None
            if isinstance(file_id, str) and FILE_ID_RE.fullmatch(file_id) and file_id not in ids:
                ids.append(file_id)
    return tuple(ids[:FILE_IDS_MAX]) or None


def _deletion_key(value: object) -> str | None:
    return value if isinstance(value, str) and DELETION_KEY_RE.fullmatch(value) else None


def delete_messages_payload(
    *,
    peer_account_id: str | None = None,
    chat_id: str | None = None,
    client_message_ids: Sequence[str] = (),
    message_ids: Sequence[str] = (),
    file_ids: Sequence[str] = (),
) -> dict[str, Any]:
    """The body of ``POST /v1/messages/delete`` (and the bot-API twin): the chat is
    ``peer_account_id`` (your own id for Saved Messages) **or** ``chat_id="we"``. Empty lists are
    left out; at least one id is needed and each list holds at most ``MAX_DELETE_IDS``."""
    if (peer_account_id is None) == (chat_id is None):
        raise ValueError("name the chat with exactly one of peer_account_id or chat_id")
    payload: dict[str, Any] = (
        {"peer_account_id": peer_account_id} if chat_id is None else {"chat_id": chat_id}
    )
    for name, ids in (
        ("client_message_ids", client_message_ids),
        ("message_ids", message_ids),
        ("file_ids", file_ids),
    ):
        if isinstance(ids, str):
            raise TypeError(f"{name} must be a sequence of ids, not a string")
        if len(ids) > MAX_DELETE_IDS:
            raise ValueError(f"{name} holds at most {MAX_DELETE_IDS} ids")
        if ids:
            payload[name] = list(ids)
    if len(payload) == 1:
        raise ValueError("deleting needs at least one id")
    return payload


def canonical_key_bundle(registration: AccountRegistration) -> str:
    display_name = registration.display_name or ""
    return (
        f"tao-silence:key-bundle:{PROTOCOL_VERSION}\n"
        f"signing-public-key:{registration.signing_public_key}\n"
        f"encryption-public-key:{registration.encryption_public_key}\n"
        f"display-name:{display_name}"
    )


def canonical_key_bundle_v2(
    signing_public_key: str, encryption_public_key: str, issued_at: int
) -> str:
    """docs/protocol.md "Key bundle v2"."""
    return (
        "tao-silence:key-bundle:v2\n"
        f"signing-public-key:{signing_public_key}\n"
        f"encryption-public-key:{encryption_public_key}\n"
        f"issued-at:{issued_at}"
    )


def verify_key_bundle_v2(
    account_id: str, signing_public_key: str, encryption_public_key: str, bundle: KeyBundle
) -> bool:
    """Whether ``bundle`` binds ``encryption_public_key`` to the account: the signing key must
    hash to ``account_id`` and the signature must verify under it over the v2 canon."""
    if bundle.version != KEY_BUNDLE_V2_VERSION or bundle.issued_at <= 0 or not bundle.signature:
        return False
    try:
        if account_id_from_signing_public_key(signing_public_key) != account_id:
            return False
        public_key = Ed25519PublicKey.from_public_bytes(b64decode(signing_public_key))
        public_key.verify(
            b64decode(bundle.signature),
            canonical_key_bundle_v2(signing_public_key, encryption_public_key, issued_at=bundle.issued_at).encode("utf-8"),
        )
    except (ValueError, InvalidSignature):
        return False
    return True


def safety_code(
    a_signing_public_key: str,
    a_encryption_public_key: str,
    b_signing_public_key: str,
    b_encryption_public_key: str,
) -> str:
    """docs/protocol.md "Safety code": the 60 digits two people compare, the same from either
    side — SHA-512 of the two accounts' ``signing || encryption`` raw keys in byte order, read as
    12 big-endian 5-byte groups modulo 100000."""
    blobs = sorted(
        [
            b64decode(a_signing_public_key) + b64decode(a_encryption_public_key),
            b64decode(b_signing_public_key) + b64decode(b_encryption_public_key),
        ]
    )
    digest = hashlib.sha512(blobs[0] + blobs[1]).digest()
    return "".join(
        f"{int.from_bytes(digest[5 * i : 5 * i + 5], 'big') % 100000:05d}" for i in range(12)
    )


def canonical_request(
    method: str,
    path: str,
    timestamp: int,
    nonce: str,
    body: bytes,
    account_id: str,
    device_id: str,
) -> str:
    body_hash = sha256_hex(body)
    return (
        f"tao-silence:request:{PROTOCOL_VERSION}\n"
        f"method:{method}\n"
        f"path:{path}\n"
        f"timestamp:{timestamp}\n"
        f"nonce:{nonce}\n"
        f"body-sha256:{body_hash}\n"
        f"account-id:{account_id}\n"
        f"device-id:{device_id}"
    )


def canonical_request_v2(
    method: str,
    path: str,
    query: str,
    timestamp: int,
    nonce: str,
    body: bytes,
    account_id: str,
    device_id: str,
) -> str:
    """docs/protocol.md "Request canon v2": the v1 canon with the raw query (as sent, without ``?``,
    empty when there is none) on a ``query:`` line."""
    body_hash = sha256_hex(body)
    return (
        "tao-silence:request:v2\n"
        f"method:{method}\n"
        f"path:{path}\n"
        f"query:{query}\n"
        f"timestamp:{timestamp}\n"
        f"nonce:{nonce}\n"
        f"body-sha256:{body_hash}\n"
        f"account-id:{account_id}\n"
        f"device-id:{device_id}"
    )


def canonical_request_v3(
    host: str,
    signer: str,
    method: str,
    path: str,
    query: str,
    timestamp: int,
    nonce: str,
    body: bytes,
    account_id: str,
    device_id: str,
) -> str:
    """docs/protocol.md "Request canon v3": the v2 canon after a ``host:`` line (the broker's origin
    the request goes to) and a ``signer:`` line (``device``: the device's request key; ``account``:
    the account's signing key)."""
    body_hash = sha256_hex(body)
    return (
        "tao-silence:request:v3\n"
        f"host:{host}\n"
        f"signer:{signer}\n"
        f"method:{method}\n"
        f"path:{path}\n"
        f"query:{query}\n"
        f"timestamp:{timestamp}\n"
        f"nonce:{nonce}\n"
        f"body-sha256:{body_hash}\n"
        f"account-id:{account_id}\n"
        f"device-id:{device_id}"
    )


def request_origin(url: str) -> str | None:
    """The ``host:`` of canon v3 for a request to ``url`` (docs/protocol.md "Request canon v3"):
    ``scheme://host[:port]`` with the scheme and host lowercased and the default port (443 for
    ``https``, 80 for ``http``) dropped; None when ``url`` names no host."""
    try:
        parts = urllib.parse.urlsplit(url.strip())
        port = parts.port
    except ValueError:
        return None
    scheme = parts.scheme.lower()
    host = (parts.hostname or "").lower()
    if scheme not in ("http", "https") or not host:
        return None
    shown = f"[{host}]" if ":" in host else host
    if port is None or port == (443 if scheme == "https" else 80):
        return f"{scheme}://{shown}"
    return f"{scheme}://{shown}:{port}"


def envelope_header(envelope: MessageEnvelope) -> str:
    """The canon of ``envelope`` up to and including its nonce line: what a v2 envelope's ciphertext
    is bound to as AAD (docs/protocol.md "Envelope v2"). Its first line names the envelope's
    version; an unknown one is ``ValueError``."""
    match envelope.version:
        case None:
            # A stored v1 envelope: no chat-id line, its chat_id was the broker's.
            chat_line = ""
            tag = "v1"
        case "v2":
            chat_line = f"chat-id:{envelope.chat_id or ''}\n"
            tag = ENVELOPE_VERSION
        case other:
            raise ValueError(f"unknown envelope version: {other!r}")
    return (
        f"tao-silence:message:{tag}\n"
        f"message-id:{envelope.message_id}\n"
        f"sender-account-id:{envelope.sender_account_id}\n"
        f"sender-device-id:{envelope.sender_device_id}\n"
        f"recipient-account-id:{envelope.recipient_account_id}\n"
        f"{chat_line}"
        f"sent-at:{envelope.sent_at}\n"
        f"nonce:{envelope.nonce}"
    )


def envelope_v1_problem(envelope: MessageEnvelope, *, from_history: bool) -> str | None:
    """Why a v1 envelope (no ``version``) is not taken here, or None (docs/protocol.md "Envelope v1,
    read only"): it is read from history alone — a history page, ``history/around``, Saved
    Messages — and only with its signed ``sent_at`` before the flag day. The inbox, the live socket
    and a call's invite never take one. A v2 envelope is not this rule's business (None)."""
    if envelope.version is not None:
        return None
    if not from_history:
        return "a v1 envelope is read from history only"
    if envelope.sent_at_ms >= ENVELOPE_V1_CUTOFF_MS:
        return "a v1 envelope sent after the flag day (2026-11-11)"
    return None


def canonical_message(envelope: MessageEnvelope) -> str:
    """What ``envelope_signature`` signs: ``tao-silence:message:v2`` for a v2 envelope, the v1 canon
    for a stored one without ``version`` (docs/protocol.md "Envelope v1, read only"). An unknown
    version is ``ValueError``, so it never verifies."""
    return f"{envelope_header(envelope)}\nciphertext:{envelope.ciphertext}"
