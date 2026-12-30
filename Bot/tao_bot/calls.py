"""Voice calls (docs/protocol.md "Calls", docs/python-bot-library.md "Calls").

The signalling needs nothing but this library: the invite sealed into an ordinary envelope, the
broker's state of each call, and the call record the caller writes into the chat afterwards. The
media goes through LiveKit with frame encryption on, and needs the optional ``livekit`` package
(``uv sync --extra calls``), imported only when a call connects. Next to the audio, the parties
of a call may exchange small data packets sealed with a key derived from the call's key
(docs/protocol.md "Call data packets"): the turn signals of a call agent (``call_agent.py``)."""

from __future__ import annotations

import asyncio
import inspect
import json
import os
import time
import traceback
import uuid
import wave
from collections.abc import AsyncIterator, Awaitable, Callable, Coroutine, Mapping
from dataclasses import dataclass, replace
from pathlib import Path
from typing import TYPE_CHECKING, Any, Protocol, TypeVar

from cryptography.exceptions import InvalidSignature, InvalidTag
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import ed25519
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

from .client import TaoBotClient, TaoBotRequestError, message_envelope_from_payload
from .crypto import AccountKeys
from .protocol import (
    MessageEnvelope,
    account_id_from_signing_public_key,
    b64decode,
    b64encode,
    canonical_message,
    envelope_v1_problem,
    json_bytes,
)
from .token_client import TaoBotTokenClient

if TYPE_CHECKING:
    from livekit import rtc

    from .app import Attachment

CALL_INVITE_KIND = "tao-silence-call"
MEDIA = "audio"
KEY_BYTES = 32
# The audio a call sends and hands out: 48 kHz mono, 16-bit samples, in 10 ms frames.
SAMPLE_RATE = 48_000
CHANNELS = 1
FRAME_SAMPLES = SAMPLE_RATE // 100
# The broker ends a call nobody answered after 60 seconds; the caller gives up a little later
# should that news never reach it.
RING_SECONDS = 60.0
RING_GRACE_SECONDS = 5.0
# How long an answered peer has to join the room and listen before the call fails.
JOIN_TIMEOUT_SECONDS = 30.0
# How long the peer may be gone from the room (a network change) before the call fails.
PEER_GONE_SECONDS = 15.0
# What a call ends as, from the caller's side: what the call record carries.
OUTCOMES = ("answered", "missed", "cancelled", "declined", "busy", "failed")
RECORD_TEXT = {
    "missed": "📞 Missed call",
    # A cancelled call reads as missed to the callee.
    "cancelled": "📞 Missed call",
    "declined": "📞 Declined call",
    "busy": "📞 Busy",
    "failed": "📞 Call failed",
}
MISSED_CALL_PUSH_PREVIEW = "Missed call"
# Call data packets (docs/protocol.md "Call data packets"): LiveKit data on this topic, sealed with
# AES-256-GCM under a key derived from the call's key, at most this big.
CALL_DATA_TOPIC = "tao.call"
CALL_DATA_LABEL = "tao-silence:call-data:v1"
CALL_DATA_VERSION = 0x01
CALL_DATA_NONCE_BYTES = 12
CALL_DATA_MAX_BYTES = 4096
# Packets from the peer that wait for a reader of ``call.data()``; past it the oldest go.
CALL_DATA_BACKLOG = 256
# An ``in_call`` summary lists at most this many artifacts (docs/protocol.md "The call summary").
MAX_SUMMARY_ARTIFACTS = 50
LIVEKIT_MISSING = (
    "calls need the LiveKit SDK: install the bot library with its calls extra "
    "(`uv sync --extra calls` in Bot/, or `pip install livekit`)"
)

CallHandler = Callable[["Call"], Any]
T = TypeVar("T")


class CallEnded(Exception):
    """The call is over: raised by what needs a live call (``answer``, ``play_*``). The runtime
    swallows it when it leaves a ``@bot.call`` handler, so a handler may simply stop there."""

    def __init__(self, call: Call) -> None:
        super().__init__(f"call {call.call_id} has ended ({call.outcome})")
        self.call = call


class CallInviteError(ValueError):
    """An invite that does not open, or is not the invite of the call it came with."""


class CallDataError(ValueError):
    """A call data packet that does not open: another call's, another sender's, a replay, a
    version this library does not know, or anything forged or damaged."""


@dataclass(frozen=True)
class CallInfo:
    """The call object of the broker (docs/protocol.md "The call object"), as one party sees it.
    ``invite`` is present for the callee of a call that has not ended; a server-trusted bot gets
    the opened ``key`` instead."""

    call_id: str
    media: str
    state: str
    caller_account_id: str
    caller_device_id: str
    callee_account_id: str
    created_at_ms: int
    revision: int
    ring_expires_at_ms: int | None = None
    answered_at_ms: int | None = None
    answered_device_id: str | None = None
    ended_at_ms: int | None = None
    end_reason: str | None = None
    ended_by_account_id: str | None = None
    invite: MessageEnvelope | None = None
    key: str | None = None

    @classmethod
    def from_payload(cls, value: Any) -> CallInfo | None:
        """The call object, or None for anything that is not one."""
        if not isinstance(value, Mapping):
            return None
        try:
            invite = value.get("invite")
            return cls(
                call_id=_string(value, "call_id"),
                media=_string(value, "media"),
                state=_string(value, "state"),
                caller_account_id=_string(value, "caller_account_id"),
                caller_device_id=_string(value, "caller_device_id"),
                callee_account_id=_string(value, "callee_account_id"),
                created_at_ms=_integer(value, "created_at_ms"),
                revision=_integer(value, "revision"),
                ring_expires_at_ms=_optional_integer(value, "ring_expires_at_ms"),
                answered_at_ms=_optional_integer(value, "answered_at_ms"),
                answered_device_id=_optional_string(value, "answered_device_id"),
                ended_at_ms=_optional_integer(value, "ended_at_ms"),
                end_reason=_optional_string(value, "end_reason"),
                ended_by_account_id=_optional_string(value, "ended_by_account_id"),
                invite=message_envelope_from_payload(invite) if isinstance(invite, dict) else None,
                key=_optional_string(value, "key"),
            )
        except (KeyError, TypeError, ValueError):
            return None

    @property
    def outcome(self) -> str | None:
        """``answered``, or the end reason of a call that never got an answer; None until the call
        has ended."""
        if self.state != "ended":
            return None
        if self.answered_at_ms is not None:
            return "answered"
        return self.end_reason if self.end_reason in OUTCOMES else "failed"

    @property
    def duration_ms(self) -> int | None:
        """The talk time of an answered call that has ended, from the answer to the end."""
        if self.answered_at_ms is None or self.ended_at_ms is None:
            return None
        return max(0, self.ended_at_ms - self.answered_at_ms)


@dataclass(frozen=True)
class LiveKitJoin:
    """Where and as whom a party joins the call's room: ``livekit`` of a start or an answer."""

    url: str
    room: str
    identity: str
    token: str
    expires_at: int

    @classmethod
    def from_payload(cls, value: Any) -> LiveKitJoin:
        if not isinstance(value, Mapping):
            raise ValueError("the broker sent no LiveKit room")
        return cls(
            url=_string(value, "url"),
            room=_string(value, "room"),
            identity=_string(value, "identity"),
            token=_string(value, "token"),
            expires_at=_integer(value, "expires_at"),
        )


@dataclass(frozen=True)
class CallRecord:
    """The ``call`` of a ``tao-silence-message``: a call the sender placed, written into the chat
    after it ended. ``duration_ms`` is present only for ``answered``."""

    call_id: str
    media: str
    outcome: str
    duration_ms: int | None = None


@dataclass(frozen=True)
class CallSummary:
    """The ``call_summary`` of a ``tao-silence-message`` (docs/protocol.md "The call summary"): the
    summary a bot that answered a call sends after it. ``artifacts`` are the ``client_message_id``s
    of the ``in_call`` messages of that call, in the order they were sent."""

    call_id: str
    duration_ms: int | None = None
    artifacts: tuple[str, ...] = ()


def call_summary_payload(summary: CallSummary) -> dict[str, Any]:
    if not summary.call_id:
        raise ValueError("a call summary needs the call id")
    payload: dict[str, Any] = {
        "call_id": summary.call_id,
        "artifacts": list(summary.artifacts[:MAX_SUMMARY_ARTIFACTS]),
    }
    if summary.duration_ms is not None:
        payload["duration_ms"] = max(0, int(summary.duration_ms))
    return payload


def call_summary(value: Any) -> CallSummary | None:
    """The ``call_summary`` object of an incoming message, or None."""
    if not isinstance(value, Mapping):
        return None
    call_id = value.get("call_id")
    if not isinstance(call_id, str) or not call_id:
        return None
    duration = value.get("duration_ms")
    artifacts = value.get("artifacts")
    return CallSummary(
        call_id=call_id,
        duration_ms=duration if type(duration) is int and duration >= 0 else None,
        artifacts=tuple(
            item for item in artifacts if isinstance(item, str) and item
        )[:MAX_SUMMARY_ARTIFACTS]
        if isinstance(artifacts, list)
        else (),
    )


def in_call_id(value: Any) -> str | None:
    """The call id of an incoming message's ``in_call``, or None."""
    if not isinstance(value, Mapping):
        return None
    call_id = value.get("call_id")
    return call_id if isinstance(call_id, str) and call_id else None


def call_data_key(key: str, call_id: str) -> bytes:
    """The key that seals a call's data packets: HKDF-SHA256 of the call key, salted with the call
    id (docs/protocol.md "Call data packets")."""
    return HKDF(
        algorithm=hashes.SHA256(),
        length=32,
        salt=call_id.encode("utf-8"),
        info=CALL_DATA_LABEL.encode("utf-8"),
    ).derive(b64decode(key))


def _call_data_aad(call_id: str, sender_identity: str) -> bytes:
    return f"{CALL_DATA_LABEL}\n{call_id}\n{sender_identity}".encode("utf-8")


def seal_call_data(
    key: str,
    call_id: str,
    sender_identity: str,
    payload: Mapping[str, Any],
    seq: int,
    *,
    nonce: bytes | None = None,
) -> bytes:
    """One data packet from ``sender_identity`` (its LiveKit identity): ``{"seq": seq, ...payload}``
    as compact UTF-8 JSON, sealed. ``nonce`` is for test vectors only; a fresh random one
    otherwise."""
    if type(seq) is not int or seq < 1:
        raise ValueError("seq starts at 1")
    if not isinstance(payload.get("type"), str):
        raise ValueError("a call data packet has a type")
    body = {"seq": seq, **{name: value for name, value in payload.items() if name != "seq"}}
    plaintext = json.dumps(body, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    nonce = os.urandom(CALL_DATA_NONCE_BYTES) if nonce is None else nonce
    if len(nonce) != CALL_DATA_NONCE_BYTES:
        raise ValueError("the nonce is 12 bytes")
    packet = (
        bytes([CALL_DATA_VERSION])
        + nonce
        + AESGCM(call_data_key(key, call_id)).encrypt(
            nonce, plaintext, _call_data_aad(call_id, sender_identity)
        )
    )
    if len(packet) > CALL_DATA_MAX_BYTES:
        raise ValueError(f"a call data packet is at most {CALL_DATA_MAX_BYTES} bytes")
    return packet


def open_call_data(
    key: str,
    call_id: str,
    sender_identity: str,
    packet: bytes,
    *,
    after_seq: int = 0,
) -> dict[str, Any]:
    """The JSON object of a data packet from ``sender_identity``, whose ``seq`` must be above
    ``after_seq`` (the last one seen from that sender); otherwise ``CallDataError``."""
    packet = bytes(packet)
    if len(packet) > CALL_DATA_MAX_BYTES or len(packet) < 1 + CALL_DATA_NONCE_BYTES + 16:
        raise CallDataError("not a call data packet")
    if packet[0] != CALL_DATA_VERSION:
        raise CallDataError(f"call data version {packet[0]} is not known")
    nonce = packet[1 : 1 + CALL_DATA_NONCE_BYTES]
    try:
        plaintext = AESGCM(call_data_key(key, call_id)).decrypt(
            nonce, packet[1 + CALL_DATA_NONCE_BYTES :], _call_data_aad(call_id, sender_identity)
        )
        payload = json.loads(plaintext)
    except (InvalidTag, ValueError) as error:
        raise CallDataError("the packet does not open") from error
    if not isinstance(payload, dict) or not isinstance(payload.get("type"), str):
        raise CallDataError("the packet is not a typed object")
    seq = payload.get("seq")
    if type(seq) is not int or seq <= after_seq:
        raise CallDataError("the packet is a replay")
    return payload


def new_call_key() -> str:
    """A call's frame-encryption key: 32 random bytes, base64url without padding."""
    return b64encode(os.urandom(KEY_BYTES))


def is_call_key(value: Any) -> bool:
    if not isinstance(value, str) or len(value) != 43:
        return False
    try:
        return len(b64decode(value)) == KEY_BYTES and b64encode(b64decode(value)) == value
    except ValueError:
        return False


def call_invite_plaintext(call_id: str, key: str, *, media: str = MEDIA) -> bytes:
    """The plaintext of a call's invite envelope (docs/protocol.md "The invite")."""
    return json_bytes(
        {"version": "v1", "kind": CALL_INVITE_KIND, "call_id": call_id, "media": media, "key": key}
    )


def open_call_invite(
    keys: AccountKeys, call: CallInfo, caller_signing_public_key: str
) -> str:
    """The key of an incoming call, from the invite it came with. The invite must be signed by the
    call's caller from the caller's device (``caller_signing_public_key`` must be the key the
    caller's account id names), sealed to this account, and name this very call; otherwise
    ``CallInviteError``. So neither the broker nor anyone else can hand this bot a key of their
    own."""
    invite = call.invite
    if invite is None:
        raise CallInviteError("the call came without an invite")
    if (
        invite.sender_account_id != call.caller_account_id
        or invite.sender_device_id != call.caller_device_id
        or invite.recipient_account_id != keys.account_id
        or call.callee_account_id != keys.account_id
    ):
        raise CallInviteError("the invite is not from the caller to this account")
    # docs/protocol.md "Envelope v1, read only": an invite is live, never v1.
    v1_problem = envelope_v1_problem(invite, from_history=False)
    if v1_problem is not None:
        raise CallInviteError(v1_problem)
    if account_id_from_signing_public_key(caller_signing_public_key) != call.caller_account_id:
        raise CallInviteError("the caller's signing key does not match its account id")
    try:
        ed25519.Ed25519PublicKey.from_public_bytes(b64decode(caller_signing_public_key)).verify(
            b64decode(invite.envelope_signature), canonical_message(invite).encode("utf-8")
        )
    except (InvalidSignature, ValueError) as error:
        raise CallInviteError("the invite's signature does not verify") from error
    try:
        plaintext = keys.decrypt_from_payload(invite)
        payload = json.loads(plaintext)
    except Exception as error:  # noqa: BLE001 — any failure to open is the same refusal
        raise CallInviteError("the invite does not open") from error
    if not (
        isinstance(payload, dict)
        and payload.get("version") == "v1"
        and payload.get("kind") == CALL_INVITE_KIND
        and payload.get("call_id") == call.call_id
        and payload.get("media") == call.media
    ):
        raise CallInviteError("the invite is not for this call")
    key = payload.get("key")
    if not is_call_key(key):
        raise CallInviteError("the invite's key is not 32 bytes of base64url")
    return str(key)


def call_record_text(outcome: str, duration_ms: int | None = None) -> str:
    """The fallback ``text`` of a call record, for clients that do not render calls."""
    if outcome == "answered":
        return f"📞 Call · {_clock(duration_ms or 0)}"
    return RECORD_TEXT.get(outcome, RECORD_TEXT["failed"])


def call_record_plaintext(
    record: CallRecord,
    *,
    client_message_id: str | None = None,
    sync_recipient_account_id: str | None = None,
) -> bytes:
    """The ``tao-silence-message`` that writes a call into the chat (docs/protocol.md "The call in
    the chat"). Mints a ``client_message_id`` when none is given; the self-sync copy carries the
    same one plus ``sync_recipient_account_id``."""
    call: dict[str, Any] = {
        "call_id": record.call_id,
        "media": record.media,
        "outcome": record.outcome,
    }
    if record.outcome == "answered" and record.duration_ms is not None:
        call["duration_ms"] = record.duration_ms
    payload: dict[str, Any] = {
        "version": "v1",
        "kind": "tao-silence-message",
        "client_message_id": client_message_id or str(uuid.uuid4()),
        "text": call_record_text(record.outcome, record.duration_ms),
        "call": call,
    }
    if sync_recipient_account_id is not None:
        payload["sync_recipient_account_id"] = sync_recipient_account_id
    return json_bytes(payload)


def call_record_push(outcome: str) -> tuple[str, str | None]:
    """``(push_behavior, push_preview)`` of the record to the callee: a call the callee did not
    answer is its missed-call notification, any other is silent."""
    if outcome in ("missed", "cancelled"):
        return "notify", MISSED_CALL_PUSH_PREVIEW
    return "suppress", None


def call_record(value: Any) -> CallRecord | None:
    """The ``call`` object of an incoming message, or None."""
    if not isinstance(value, Mapping):
        return None
    call_id = value.get("call_id")
    outcome = value.get("outcome")
    if not isinstance(call_id, str) or not call_id or outcome not in OUTCOMES:
        return None
    media = value.get("media")
    duration = value.get("duration_ms")
    return CallRecord(
        call_id=call_id,
        media=media if isinstance(media, str) and media else MEDIA,
        outcome=str(outcome),
        duration_ms=duration
        if outcome == "answered" and type(duration) is int and duration >= 0
        else None,
    )


class CallTransport(Protocol):
    """What the call runtime needs from a bot's connection to the broker; one per mode."""

    account_id: str
    device_id: str

    async def start(self, peer_account_id: str) -> tuple[CallInfo, LiveKitJoin, str]: ...

    async def answer(self, call_id: str) -> tuple[CallInfo, LiveKitJoin, str | None]: ...

    async def end(self, call_id: str, reason: str) -> CallInfo: ...

    async def calls(self) -> list[CallInfo]: ...

    async def incoming_key(self, call: CallInfo) -> str: ...

    async def send_record(self, peer_account_id: str, record: CallRecord) -> None: ...

    async def send_message(
        self,
        peer_account_id: str,
        plaintext: bytes,
        *,
        push_behavior: str | None = "suppress",
        push_preview: str | None = None,
    ) -> None: ...

    async def publish_attachment(
        self, peer_account_id: str, attachment: Attachment
    ) -> Attachment: ...


def _with_sync_recipient(plaintext: bytes, peer_account_id: str) -> bytes | None:
    """The self-sync copy of a ``tao-silence-message`` with a ``client_message_id``, or None for
    any other plaintext (nothing to place in the bot's own chat)."""
    try:
        payload = json.loads(plaintext)
    except ValueError:
        return None
    if (
        not isinstance(payload, dict)
        or payload.get("kind") != "tao-silence-message"
        or not isinstance(payload.get("client_message_id"), str)
    ):
        return None
    payload["sync_recipient_account_id"] = peer_account_id
    return json_bytes(payload)


async def _publish(client: Any, peer_account_id: str, attachment: Attachment) -> Attachment:
    """``attachment`` with its bytes in the broker's encrypted file store when the broker has one,
    as it is otherwise (``publish_attachment``)."""
    if attachment.blob is not None or attachment.data is None:
        return attachment
    published = await client.publish_attachment(
        peer_account_id,
        attachment.data,
        filename=attachment.filename,
        mime_type=attachment.mime_type,
        kind=attachment.kind,
        document_type=attachment.document_type,
    )
    return replace(published, description=attachment.description)


class SignedCallTransport:
    """Calls of a bot that holds its own keys: it seals invites itself, opens the ones it gets, and
    writes the call record with a self-sync copy."""

    def __init__(self, client: TaoBotClient, keys: AccountKeys) -> None:
        self.client = client
        self.keys = keys
        self.account_id = keys.account_id
        self.device_id = client.device_id

    async def start(self, peer_account_id: str) -> tuple[CallInfo, LiveKitJoin, str]:
        call_id = str(uuid.uuid4())
        key = new_call_key()
        invite = self.keys.message_envelope(
            sender_device_id=self.device_id,
            recipient_account_id=peer_account_id,
            recipient_encryption_public_key=await self._encryption_key(peer_account_id),
            plaintext=call_invite_plaintext(call_id, key),
        )
        response = await self.client.start_call(call_id, invite)
        return _call_info(response), LiveKitJoin.from_payload(response.get("livekit")), key

    async def answer(self, call_id: str) -> tuple[CallInfo, LiveKitJoin, str | None]:
        response = await self.client.answer_call(call_id)
        return _call_info(response), LiveKitJoin.from_payload(response.get("livekit")), None

    async def end(self, call_id: str, reason: str) -> CallInfo:
        return _call_info(await self.client.end_call(call_id, reason))

    async def calls(self) -> list[CallInfo]:
        return call_infos(await self.client.calls())

    async def incoming_key(self, call: CallInfo) -> str:
        account = await self.client.account_public(call.caller_account_id)
        signing_public_key = account.get("signing_public_key")
        if not isinstance(signing_public_key, str):
            raise CallInviteError("the broker returned no signing key for the caller")
        return open_call_invite(self.keys, call, signing_public_key)

    async def send_record(self, peer_account_id: str, record: CallRecord) -> None:
        push_behavior, push_preview = call_record_push(record.outcome)
        await self.send_message(
            peer_account_id,
            call_record_plaintext(record, client_message_id=str(uuid.uuid4())),
            push_behavior=push_behavior,
            push_preview=push_preview,
        )

    async def send_message(
        self,
        peer_account_id: str,
        plaintext: bytes,
        *,
        push_behavior: str | None = "suppress",
        push_preview: str | None = None,
    ) -> None:
        """Seal ``plaintext`` to the peer and send it; a ``tao-silence-message`` with a
        ``client_message_id`` also goes into the bot's own chat as its self-sync copy
        (``sync_recipient_account_id``, ``suppress``)."""
        await self.client.send_message(
            self.keys.message_envelope(
                sender_device_id=self.device_id,
                recipient_account_id=peer_account_id,
                recipient_encryption_public_key=await self._encryption_key(peer_account_id),
                plaintext=plaintext,
                push_behavior=push_behavior,
                push_preview=push_preview,
            )
        )
        own_copy = _with_sync_recipient(plaintext, peer_account_id)
        if own_copy is not None:
            await self.client.send_message(
                self.keys.message_envelope(
                    sender_device_id=self.device_id,
                    recipient_account_id=self.account_id,
                    recipient_encryption_public_key=self.keys.encryption_public_key,
                    plaintext=own_copy,
                    push_behavior="suppress",
                )
            )

    async def publish_attachment(
        self, peer_account_id: str, attachment: Attachment
    ) -> Attachment:
        return await _publish(self.client, peer_account_id, attachment)

    async def _encryption_key(self, account_id: str) -> str:
        account = await self.client.account_public(account_id)
        key = account.get("encryption_public_key")
        if not isinstance(key, str) or not key:
            raise ValueError(f"broker returned no encryption key for {account_id}")
        return key


class TokenCallTransport:
    """Calls of a server-trusted bot: the broker seals and opens its invites, so it knows every
    call's key. It writes the call record with no self-sync copy: the bot has no other device."""

    def __init__(self, client: TaoBotTokenClient, account_id: str, device_id: str) -> None:
        self.client = client
        self.account_id = account_id
        self.device_id = device_id

    async def start(self, peer_account_id: str) -> tuple[CallInfo, LiveKitJoin, str]:
        response = await self.client.start_call(peer_account_id)
        key = response.get("key")
        if not is_call_key(key):
            raise ValueError("the broker returned no key for the call")
        return _call_info(response), LiveKitJoin.from_payload(response.get("livekit")), str(key)

    async def answer(self, call_id: str) -> tuple[CallInfo, LiveKitJoin, str | None]:
        response = await self.client.answer_call(call_id)
        key = response.get("key")
        return (
            _call_info(response),
            LiveKitJoin.from_payload(response.get("livekit")),
            str(key) if is_call_key(key) else None,
        )

    async def end(self, call_id: str, reason: str) -> CallInfo:
        return _call_info(await self.client.end_call(call_id, reason))

    async def calls(self) -> list[CallInfo]:
        return call_infos(await self.client.calls())

    async def incoming_key(self, call: CallInfo) -> str:
        if not is_call_key(call.key):
            raise CallInviteError("the broker sent no key for the call")
        return str(call.key)

    async def send_record(self, peer_account_id: str, record: CallRecord) -> None:
        push_behavior, push_preview = call_record_push(record.outcome)
        await self.send_message(
            peer_account_id,
            call_record_plaintext(record),
            push_behavior=push_behavior,
            push_preview=push_preview,
        )

    async def send_message(
        self,
        peer_account_id: str,
        plaintext: bytes,
        *,
        push_behavior: str | None = "suppress",
        push_preview: str | None = None,
    ) -> None:
        await self.client.send(
            peer_account_id, plaintext, push_behavior=push_behavior, push_preview=push_preview
        )

    async def publish_attachment(
        self, peer_account_id: str, attachment: Attachment
    ) -> Attachment:
        return await _publish(self.client, peer_account_id, attachment)


def call_infos(response: Mapping[str, Any]) -> list[CallInfo]:
    """The calls of a ``GET /v1/calls`` (or Bot API) answer; a malformed one is skipped."""
    calls = response.get("calls")
    if not isinstance(calls, list):
        return []
    return [info for item in calls if (info := CallInfo.from_payload(item)) is not None]


def _is_active(participant: Any) -> bool:
    """Whether a participant's connection is up, so that it hears and takes packets: LiveKit lists it
    a moment earlier, as joined."""
    state = getattr(participant, "state", None)
    return state is None or state == _livekit().ParticipantState.PARTICIPANT_STATE_ACTIVE


class Call:
    """One call of this bot, placed (``chat.call()``, ``bot.place_call()``) or ringing
    (``@bot.call``). Once connected it publishes ``source`` (an ``rtc.AudioSource``, 48 kHz mono)
    as its microphone, and ``audio()`` yields what the other side says. The room is end-to-end
    encrypted with the call's key."""

    def __init__(
        self,
        manager: CallManager,
        *,
        direction: str,
        peer_account_id: str,
        info: CallInfo,
        key: str | None = None,
    ) -> None:
        self._manager = manager
        self.direction = direction
        self.peer_account_id = peer_account_id
        self.info = info
        self.key = key
        self.room: rtc.Room | None = None
        self.source: rtc.AudioSource | None = None
        self._publication: rtc.LocalTrackPublication | None = None
        self._remote_track: rtc.RemoteAudioTrack | None = None
        self._remote_track_changed = asyncio.Event()
        self._answered = asyncio.Event()
        self._ended = asyncio.Event()
        self._closing: asyncio.Task[None] | None = None
        self._peer_gone: asyncio.TimerHandle | None = None
        self._local_reason: str | None = None
        self._answered_at = time.monotonic() if info.state == "active" else None
        self._ended_at: float | None = None
        if info.state == "active":
            self._answered.set()
        # How much audio ``source`` holds before ``capture_frame`` waits, read when the room is
        # joined: a call agent keeps it short, so that cutting its playback is heard at once.
        self.audio_queue_ms = 1000
        # This side's LiveKit identity, once in the room, and the peer's, once seen there.
        self.identity: str | None = None
        self.peer_identity: str | None = None
        self._data_seq = 0
        self._data_seen: dict[str, int] = {}
        self._data: asyncio.Queue[dict[str, Any]] = asyncio.Queue()
        self._data_changed = asyncio.Event()
        self._peer_joined_callbacks: list[Callable[[], Any]] = []
        # Whether anybody took this side's audio, which peer in the room the callbacks were told of,
        # and news of either for ``wait_peer_ready``.
        self._audio_taken = False
        self._announced_sid: str | None = None
        self._peer_changed = asyncio.Event()

    def __repr__(self) -> str:
        return f"<Call {self.call_id} {self.direction} {self.peer_account_id} {self.state}>"

    @property
    def call_id(self) -> str:
        return self.info.call_id

    @property
    def state(self) -> str:
        """``ringing``, ``active`` or ``ended``."""
        return "ended" if self._ended.is_set() else self.info.state

    @property
    def answered(self) -> bool:
        return self.info.answered_at_ms is not None or self._answered_at is not None

    @property
    def ended(self) -> bool:
        return self._ended.is_set()

    @property
    def outcome(self) -> str | None:
        """What the call ended as — ``answered``, ``missed``, ``cancelled``, ``declined``,
        ``busy`` or ``failed`` — or None while it rings or talks."""
        if not self.ended:
            return None
        if self.info.state == "ended":
            return self.info.outcome
        return "answered" if self.answered else self._local_reason or "failed"

    @property
    def end_reason(self) -> str | None:
        """The broker's ``end_reason`` (``hangup`` for an answered call)."""
        return self.info.end_reason

    @property
    def duration_ms(self) -> int | None:
        """The talk time of an answered call that has ended."""
        if not self.ended or not self.answered:
            return None
        if self.info.duration_ms is not None:
            return self.info.duration_ms
        if self._answered_at is not None and self._ended_at is not None:
            return int((self._ended_at - self._answered_at) * 1000)
        return None

    @property
    def duration(self) -> float | None:
        """``duration_ms`` in seconds."""
        return None if self.duration_ms is None else self.duration_ms / 1000

    @property
    def peer_microphone(self) -> str | None:
        """The other side's microphone as the room shows it: ``"on"``, ``"muted"`` (it muted
        itself), ``"off"`` (in the room with no microphone track: its microphone access is off,
        or its device failed), or None while the other side is not in the room. Right after it
        joins, give it a few seconds before reading ``"off"``: a track is published a moment
        after the join."""
        room = self.room
        if room is None:
            return None
        rtc = _livekit()
        for participant in room.remote_participants.values():
            if not self._is_peer(participant):
                continue
            audio = [
                publication
                for publication in participant.track_publications.values()
                if publication.kind == rtc.TrackKind.KIND_AUDIO
            ]
            if not audio:
                return "off"
            return "muted" if all(publication.muted for publication in audio) else "on"
        return None

    async def answer(self) -> Call:
        """Answer a ringing call and join its room; returns once the caller takes this bot's audio.
        LiveKit says so a moment before the caller is in the room (longer on a slow network):
        ``wait_peer_ready`` waits for that. Raises ``CallEnded`` when the call is over (the caller hung up, another device answered)
        or could not connect."""
        if self.direction != "incoming":
            raise RuntimeError("only an incoming call is answered")
        self._require_live()
        if self.room is not None:
            return self
        _livekit()  # before answering a call the bot could not talk in
        try:
            info, join, key = await self._manager.transport.answer(self.call_id)
        except TaoBotRequestError as error:
            # 404: the broker no longer has the call. 409: it ended, or another device of this
            # account answered it. (410 means this bot's own account is gone: not a call matter.)
            if not (
                error.status == 404
                or (error.status == 409 and _error_code(error) in ("call_ended", "call_answered"))
            ):
                raise
            self._end_locally("failed")
            raise CallEnded(self) from error
        if key is not None:
            self.key = key
        self._update(info)
        self._require_live()
        await self._join(join)
        return self

    async def decline(self, *, busy: bool = False) -> None:
        """Refuse a ringing call: ``declined``, or ``busy`` with ``busy=True``. On a call that was
        answered it hangs up."""
        await self._end("busy" if busy else "declined")

    async def hangup(self) -> None:
        """End the call: a ringing call this bot placed ends ``cancelled``, a ringing call to it
        ``declined``, an answered one ``hangup``. Returns once the room is closed and, when this
        bot placed the call, the call record is sent."""
        await self._end("hangup")

    async def wait_ended(self) -> str:
        """Wait for the call to end, whoever ends it; returns its outcome."""
        await self._ended.wait()
        await self._closed()
        return self.outcome or "failed"

    def audio(self) -> AsyncIterator[rtc.AudioFrame]:
        """The other side's voice as ``rtc.AudioFrame`` (48 kHz mono, 16-bit, 10 ms frames),
        decrypted; ends with the call."""
        return self._audio()

    async def play_frame(self, frame: rtc.AudioFrame) -> None:
        """Send one frame of audio; with a 48 kHz mono frame (what ``audio()`` yields) an echo is
        ``async for frame in call.audio(): await call.play_frame(frame)``."""
        source = self._require_media()
        await self._until_ended(source.capture_frame(frame))

    async def play_pcm(
        self, pcm: bytes, *, sample_rate: int = SAMPLE_RATE, channels: int = 1
    ) -> None:
        """Play 16-bit little-endian PCM and return once it has been played; any rate and channel
        count (mixed down to mono, resampled to 48 kHz). Raises ``CallEnded`` if the call ends
        meanwhile."""
        rtc = _livekit()
        source = self._require_media()
        samples = _mono_48k(rtc, pcm, sample_rate, channels)
        step = FRAME_SAMPLES * 2
        for offset in range(0, len(samples), step):
            chunk = samples[offset : offset + step].ljust(step, b"\0")
            self._require_live()
            await self._until_ended(
                source.capture_frame(rtc.AudioFrame(chunk, SAMPLE_RATE, CHANNELS, FRAME_SAMPLES))
            )
        await self._until_ended(source.wait_for_playout())

    async def play_wav(self, path: str | os.PathLike[str]) -> None:
        """Play a 16-bit PCM WAV file (any rate, mono or stereo)."""
        with wave.open(str(Path(path)), "rb") as reader:
            if reader.getsampwidth() != 2:
                raise ValueError("play_wav plays 16-bit PCM WAV files")
            channels = reader.getnchannels()
            sample_rate = reader.getframerate()
            pcm = reader.readframes(reader.getnframes())
        await self.play_pcm(pcm, sample_rate=sample_rate, channels=channels)

    def stop_playback(self) -> None:
        """Drop the audio ``source`` holds and has not played yet (at most ``audio_queue_ms``)."""
        if self.source is not None and not self.ended:
            try:
                self.source.clear_queue()
            except Exception:  # noqa: BLE001 — a source that is closing has nothing to drop
                pass

    async def send_data(self, payload: Mapping[str, Any]) -> bool:
        """Seal ``payload`` (a JSON object with a ``type``) as the next data packet to the peer
        and send it, reliable, on topic ``tao.call`` (docs/protocol.md "Call data packets").
        False when it cannot go out: no room, no key, or the peer is not in the room yet."""
        room, key, identity, peer = self.room, self.key, self.identity, self.peer_identity
        if room is None or not key or identity is None or peer is None or self.ended:
            return False
        self._data_seq += 1
        packet = seal_call_data(key, self.call_id, identity, payload, self._data_seq)
        try:
            await room.local_participant.publish_data(
                packet, reliable=True, destination_identities=[peer], topic=CALL_DATA_TOPIC
            )
        except Exception as error:  # noqa: BLE001 — a lost signal is not a lost call
            _log(f"call {self.call_id}: a data packet was not sent: {type(error).__name__}: {error}")
            return False
        return True

    async def data(self) -> AsyncIterator[dict[str, Any]]:
        """The peer's data packets on topic ``tao.call``, opened: each a JSON object with ``seq``
        and ``type``. Packets from anyone else, ones that do not open and replays are dropped.
        Ends with the call. One reader per call."""
        while True:
            while not self._data.empty():
                yield self._data.get_nowait()
            if self.ended:
                return
            self._data_changed.clear()
            try:
                await self._until_ended(self._data_changed.wait())
            except CallEnded:
                continue

    def on_peer_joined(self, callback: Callable[[], Any]) -> None:
        """Call ``callback()`` whenever the peer (re)joins the room after this side is in it, once
        it can be sent data packets."""
        self._peer_joined_callbacks.append(callback)

    @property
    def peer_left(self) -> bool:
        """The other side was in the room and is not there now."""
        return self.peer_identity is not None and self._peer_in_room() is None

    async def wait_peer_ready(self, timeout: float) -> bool:
        """Until the other side hears this bot and takes its data packets: it is in the room and
        subscribed to the bot's audio, or its microphone's track has come. False when that did not
        happen within ``timeout`` seconds; raises ``CallEnded`` when the call ends first."""
        deadline = time.monotonic() + timeout
        while True:
            self._require_live()
            if self._peer_is_ready():
                return True
            left = deadline - time.monotonic()
            if left <= 0:
                return False
            self._peer_changed.clear()
            try:
                await self._until_ended(asyncio.wait_for(self._peer_changed.wait(), left))
            except TimeoutError:
                pass

    async def send_message(
        self,
        plaintext: bytes,
        *,
        push_behavior: str | None = "suppress",
        push_preview: str | None = None,
    ) -> None:
        """Send a message to the peer of this call, also after it ended: a ``tao-silence-message``
        goes with its self-sync copy when the bot signs its own requests."""
        await self._manager.transport.send_message(
            self.peer_account_id, plaintext, push_behavior=push_behavior, push_preview=push_preview
        )

    async def publish_attachment(self, attachment: Attachment) -> Attachment:
        """``attachment`` with its bytes uploaded encrypted for the peer when the broker hosts files
        (``encrypted-files``), as it is otherwise."""
        return await self._manager.transport.publish_attachment(self.peer_account_id, attachment)

    async def play_tone(
        self, frequency: float = 440.0, seconds: float = 1.0, *, volume: float = 0.3
    ) -> None:
        """Play a sine tone, ``volume`` from 0 to 1."""
        import numpy as np

        count = int(SAMPLE_RATE * seconds)
        wave_ = np.sin(2 * np.pi * frequency * np.arange(count) / SAMPLE_RATE)
        # Five-millisecond ramps, so the tone starts and stops without a click.
        ramp = min(count // 2, SAMPLE_RATE // 200)
        if ramp:
            envelope = np.linspace(0.0, 1.0, ramp)
            wave_[:ramp] *= envelope
            wave_[-ramp:] *= envelope[::-1]
        pcm = (np.clip(volume, 0.0, 1.0) * 32767 * wave_).astype("<i2").tobytes()
        await self.play_pcm(pcm)

    # The runtime's side.

    def _update(self, info: CallInfo) -> None:
        if info.call_id != self.call_id or info.revision < self.info.revision:
            return
        self.info = info
        if self.ended:
            return
        if info.state == "ended":
            self._finish()
        elif info.state == "active":
            if (
                self.direction == "incoming"
                and info.answered_device_id != self._manager.transport.device_id
            ):
                # Another device of this account answered: it talks, this one is done.
                self._finish()
                return
            if self._answered_at is None:
                self._answered_at = time.monotonic()
            self._answered.set()

    async def _ring_out(self, join: LiveKitJoin, ring_timeout: float | None) -> None:
        """The caller's side: join the room at once, wait for the answer, then for the callee to
        listen. Any failure ends the call, so this returns with the call answered or ended."""
        try:
            await self._connect(join)
        except CallEnded:
            return
        except Exception as error:  # noqa: BLE001 — a call that cannot connect fails
            _log(f"call {self.call_id}: could not join the room: {type(error).__name__}: {error}")
            await self._end("failed")
            return
        if ring_timeout is None:
            expires = self.info.ring_expires_at_ms
            ring_timeout = (
                (expires - self.info.created_at_ms) / 1000 if expires is not None else RING_SECONDS
            ) + RING_GRACE_SECONDS
        try:
            await self._until_ended(asyncio.wait_for(self._answered.wait(), ring_timeout))
        except CallEnded:
            return
        except TimeoutError:
            await self._end("hangup")
            return
        await self._wait_listening()

    async def _join(self, join: LiveKitJoin) -> None:
        """The callee's side after its answer: join the room and wait for the caller to listen."""
        try:
            await self._connect(join)
        except CallEnded:
            raise
        except Exception as error:  # noqa: BLE001 — a call that cannot connect fails
            _log(f"call {self.call_id}: could not join the room: {type(error).__name__}: {error}")
            await self._end("failed")
            raise CallEnded(self) from error
        await self._wait_listening()
        self._require_live()

    async def _wait_listening(self) -> None:
        """Until the other side subscribes to this bot's audio, so the first words are heard; a
        peer that never does ends the call as failed."""
        publication = self._publication
        if publication is None:
            return
        try:
            await self._until_ended(
                asyncio.wait_for(publication.wait_for_subscription(), JOIN_TIMEOUT_SECONDS)
            )
        except CallEnded:
            return
        except TimeoutError:
            _log(f"call {self.call_id}: the other side never joined the room")
            await self._end("failed")

    async def _connect(self, join: LiveKitJoin) -> None:
        rtc = _livekit()
        if not self.key:
            raise CallInviteError("the call has no key")
        room = rtc.Room()
        room.on("track_subscribed", self._on_track_subscribed)
        room.on("track_unsubscribed", self._on_track_unsubscribed)
        room.on("local_track_subscribed", self._on_local_track_subscribed)
        room.on("participant_connected", self._on_participant_connected)
        room.on("participant_active", self._on_participant_active)
        room.on("participant_disconnected", self._on_participant_disconnected)
        room.on("disconnected", self._on_disconnected)
        room.on("data_received", self._on_data_received)
        options = rtc.RoomOptions(
            auto_subscribe=True,
            encryption=rtc.E2EEOptions(
                key_provider_options=rtc.KeyProviderOptions(shared_key=self.key.encode("utf-8")),
                encryption_type=rtc.EncryptionType.GCM,
            ),
        )
        source = rtc.AudioSource(SAMPLE_RATE, CHANNELS, queue_size_ms=self.audio_queue_ms)
        try:
            await room.connect(join.url, join.token, options)
            track = rtc.LocalAudioTrack.create_audio_track("microphone", source)
            publication = await room.local_participant.publish_track(
                track, rtc.TrackPublishOptions(source=rtc.TrackSource.SOURCE_MICROPHONE)
            )
        except BaseException:
            await _quietly(room.disconnect())
            await _quietly(source.aclose())
            raise
        if self.ended:
            # The call ended while the room was being joined; ``_close`` found nothing to leave.
            await _quietly(room.disconnect())
            await _quietly(source.aclose())
            raise CallEnded(self)
        self.room, self.source, self._publication = room, source, publication
        self.identity = join.identity
        for participant in room.remote_participants.values():
            if self._is_peer(participant):
                self.peer_identity = participant.identity
                if _is_active(participant):
                    self._announced_sid = participant.sid
            for remote in participant.track_publications.values():
                if remote.track is not None:
                    self._on_track_subscribed(remote.track, remote, participant)

    def _is_peer(self, participant: Any) -> bool:
        identity = getattr(participant, "identity", "")
        return isinstance(identity, str) and identity.startswith(f"{self.peer_account_id}:")

    def _peer_in_room(self) -> Any:
        """The peer's participant while it is in the room, else None."""
        participants = self.room.remote_participants.values() if self.room is not None else ()
        return next((participant for participant in participants if self._is_peer(participant)), None)

    def _peer_is_ready(self) -> bool:
        if self._remote_track is not None:
            return True
        peer = self._peer_in_room()
        return self._audio_taken and peer is not None and _is_active(peer)

    def _peer_arrived(self, participant: Any) -> None:
        """The peer is in the room and takes packets; whichever event says so first tells the
        ``on_peer_joined`` callbacks, once for each time it joins."""
        self.peer_identity = participant.identity
        self._peer_changed.set()
        if self._announced_sid == participant.sid:
            return
        self._announced_sid = participant.sid
        for callback in tuple(self._peer_joined_callbacks):
            try:
                callback()
            except Exception as error:  # noqa: BLE001 — a listener's failure is its own
                _log(f"call {self.call_id}: a peer-joined listener failed: {error}")

    def _on_local_track_subscribed(self, track: Any) -> None:
        self._audio_taken = True
        self._peer_changed.set()

    def _on_track_subscribed(self, track: Any, publication: Any, participant: Any) -> None:
        rtc = _livekit()
        if not self._is_peer(participant):
            return
        if track.kind == rtc.TrackKind.KIND_AUDIO:
            self._remote_track = track
            self._remote_track_changed.set()
        self._peer_arrived(participant)

    def _on_track_unsubscribed(self, track: Any, publication: Any, participant: Any) -> None:
        if track is self._remote_track:
            self._remote_track = None
            self._remote_track_changed.set()

    def _on_participant_connected(self, participant: Any) -> None:
        if not self._is_peer(participant):
            return
        self.peer_identity = participant.identity
        if self._peer_gone is not None:
            self._peer_gone.cancel()
            self._peer_gone = None
        if _is_active(participant):
            self._peer_arrived(participant)

    def _on_participant_active(self, participant: Any) -> None:
        if self._is_peer(participant):
            self._peer_arrived(participant)

    def _on_data_received(self, packet: Any) -> None:
        participant = getattr(packet, "participant", None)
        if getattr(packet, "topic", None) != CALL_DATA_TOPIC or not self._is_peer(participant):
            return
        identity = participant.identity
        if not self.key:
            return
        try:
            payload = open_call_data(
                self.key,
                self.call_id,
                identity,
                bytes(packet.data),
                after_seq=self._data_seen.get(identity, 0),
            )
        except CallDataError:
            return
        self._data_seen[identity] = payload["seq"]
        if self._data.qsize() >= CALL_DATA_BACKLOG:
            self._data.get_nowait()
        self._data.put_nowait(payload)
        self._data_changed.set()

    def _on_participant_disconnected(self, participant: Any) -> None:
        if not self._is_peer(participant):
            return
        self._announced_sid = None
        self._peer_changed.set()
        if self.ended or not self.answered:
            return
        if self._peer_gone is None:
            # Hanging up leaves the room too; the broker's word on it usually comes first.
            self._peer_gone = asyncio.get_running_loop().call_later(
                PEER_GONE_SECONDS, self._fail_soon
            )

    def _on_disconnected(self, reason: Any) -> None:
        if not self.ended:
            _log(f"call {self.call_id}: the room closed ({reason})")
            self._fail_soon()

    def _fail_soon(self) -> None:
        self._peer_gone = None
        if not self.ended:
            self._manager.spawn(self._end("failed"))

    async def _audio(self) -> AsyncIterator[rtc.AudioFrame]:
        rtc = _livekit()
        while not self.ended:
            track = self._remote_track
            if track is None:
                self._remote_track_changed.clear()
                waiter = asyncio.ensure_future(self._remote_track_changed.wait())
                try:
                    await self._until_ended(waiter)
                except CallEnded:
                    return
                continue
            stream = rtc.AudioStream.from_track(
                track=track, sample_rate=SAMPLE_RATE, num_channels=CHANNELS
            )
            try:
                while True:
                    try:
                        event = await self._until_ended(anext(stream))
                    except (CallEnded, StopAsyncIteration):
                        break
                    yield event.frame
            finally:
                await stream.aclose()
            if track is self._remote_track:
                # The stream ended but the track did not: wait for news rather than spin.
                self._remote_track_changed.clear()
                try:
                    await self._until_ended(
                        asyncio.wait_for(self._remote_track_changed.wait(), 1.0)
                    )
                except (CallEnded, TimeoutError):
                    pass

    async def _end(self, reason: str) -> None:
        if not self.ended:
            try:
                info = await self._manager.transport.end(self.call_id, reason)
            except Exception as error:  # noqa: BLE001 — the call ends here either way
                if not (isinstance(error, TaoBotRequestError) and error.status == 404):
                    _log(f"call {self.call_id}: ending it failed: {type(error).__name__}: {error}")
                self._end_locally(reason)
            else:
                self._update(info)
                self._end_locally(reason)
        await self._closed()

    def _end_locally(self, reason: str) -> None:
        if self.ended:
            return
        if reason == "hangup" and not self.answered:
            reason = "cancelled" if self.direction == "outgoing" else "declined"
        self._local_reason = reason if reason in OUTCOMES else "failed"
        self._finish()

    def _finish(self) -> None:
        if self.ended:
            return
        self._ended_at = time.monotonic()
        self._ended.set()
        self._closing = self._manager.spawn(self._close())

    async def _close(self) -> None:
        if self._peer_gone is not None:
            self._peer_gone.cancel()
            self._peer_gone = None
        if self.room is not None:
            await _quietly(self.room.disconnect())
        if self.source is not None:
            await _quietly(self.source.aclose())
        _log(f"call {self.call_id} with {self.peer_account_id} ended: {self.outcome}")
        if self.direction == "outgoing":
            record = CallRecord(
                call_id=self.call_id,
                media=self.info.media,
                outcome=self.outcome or "failed",
                duration_ms=self.duration_ms if self.outcome == "answered" else None,
            )
            try:
                await self._manager.transport.send_record(self.peer_account_id, record)
            except Exception as error:  # noqa: BLE001 — the call is over; the record is extra
                _log(f"call {self.call_id}: the call record was not sent: {error}")
        self._manager.forget(self)

    async def _closed(self) -> None:
        if self._closing is not None:
            await asyncio.shield(self._closing)

    def _require_live(self) -> None:
        if self.ended:
            raise CallEnded(self)

    def _require_media(self) -> rtc.AudioSource:
        self._require_live()
        if self.source is None:
            raise RuntimeError("the call has no audio yet: answer it first")
        return self.source

    async def _until_ended(self, awaitable: Awaitable[T]) -> T:
        """``awaitable``'s result, or ``CallEnded`` as soon as the call ends (what fails because
        the call ended raises ``CallEnded`` too)."""
        work = asyncio.ensure_future(awaitable)
        ended = asyncio.ensure_future(self._ended.wait())
        try:
            await asyncio.wait({work, ended}, return_when=asyncio.FIRST_COMPLETED)
        finally:
            ended.cancel()
            if not work.done():
                work.cancel()
        if not work.done():
            raise CallEnded(self)
        if not work.cancelled() and (error := work.exception()) is not None and self.ended:
            raise CallEnded(self) from error
        return work.result()


class CallManager:
    """The calls of one bot: places them, routes the broker's word on each to its ``Call``, and
    runs the ``@bot.call`` handler for each one that rings. ``max_calls`` is how many calls the bot
    takes at once; past it a ringing call is refused as ``busy`` before the handler runs (None:
    always run the handler)."""

    def __init__(
        self,
        transport: CallTransport,
        *,
        handler: CallHandler | None = None,
        max_calls: int | None = 1,
    ) -> None:
        self.transport = transport
        self.handler = handler
        self.max_calls = max_calls
        self._started = asyncio.Event()
        self._calls: dict[str, Call] = {}
        # Word on calls this bot is placing that came before the start's answer.
        self._early: dict[str, CallInfo] = {}
        self._placing = 0
        self._tasks: set[asyncio.Task[Any]] = set()

    @property
    def started(self) -> bool:
        return self._started.is_set()

    async def wait_started(self) -> None:
        """Until ``start`` has run: the calls left from before are dealt with and new ones are
        taken up."""
        await self._started.wait()

    @property
    def active(self) -> tuple[Call, ...]:
        """The calls that ring or talk."""
        return tuple(call for call in self._calls.values() if not call.ended)

    async def start(self, infos: list[CallInfo] | None = None) -> None:
        """Once, before the broker's word on calls flows: ends what an earlier run of this bot left
        behind on this device (writing the record of a call it placed), and takes up the calls that
        ring for it now. ``infos`` is the broker's list of calls, read when not given."""
        if infos is None:
            infos = await self.transport.calls()
        for info in infos:
            if info.state != "ended" and self._left_behind(info):
                call = Call(
                    self,
                    direction="outgoing"
                    if info.caller_account_id == self.transport.account_id
                    else "incoming",
                    peer_account_id=_peer(info, self.transport.account_id),
                    info=info,
                )
                await call._end("failed" if info.state == "active" else "hangup")
            else:
                self.apply(info)
        self._started.set()

    def apply(self, info: CallInfo) -> None:
        """The broker's word on a call: an update of a call this bot knows, or a new call that
        rings for it."""
        call = self._calls.get(info.call_id)
        if call is not None:
            call._update(info)
            return
        account_id = self.transport.account_id
        if info.caller_account_id == account_id:
            if self._placing and info.caller_device_id == self.transport.device_id:
                known = self._early.get(info.call_id)
                if known is None or known.revision < info.revision:
                    self._early[info.call_id] = info
            return
        if info.callee_account_id == account_id and info.state == "ringing":
            call = Call(self, direction="incoming", peer_account_id=info.caller_account_id, info=info)
            self._calls[info.call_id] = call
            self.spawn(self._ring_in(call))

    async def place(self, peer_account_id: str, *, ring_timeout: float | None = None) -> Call:
        """Ring ``peer_account_id``; returns the call once it is answered and the person can hear
        the bot, or once it has ended (``call.outcome`` says how). Raises ``TaoBotRequestError``
        when the broker refuses to start it (no subscription, calls not configured)."""
        _livekit()  # before ringing someone the bot could not talk to
        # Until the start, a call of this device would read as one an earlier run left behind.
        await self._started.wait()
        self._placing += 1
        try:
            info, join, key = await self.transport.start(peer_account_id)
        finally:
            self._placing -= 1
        early = self._early.pop(info.call_id, None)
        if not self._placing:
            self._early.clear()
        call = Call(self, direction="outgoing", peer_account_id=peer_account_id, info=info, key=key)
        self._calls[info.call_id] = call
        if early is not None:
            call._update(early)
        await call._ring_out(join, ring_timeout)
        return call

    async def close(self) -> None:
        """Hang up every call, as the bot stops."""
        calls = self.active
        if calls:
            await asyncio.gather(*(call.hangup() for call in calls), return_exceptions=True)
        for task in tuple(self._tasks):
            task.cancel()

    def forget(self, call: Call) -> None:
        if self._calls.get(call.call_id) is call:
            del self._calls[call.call_id]

    def spawn(self, coroutine: Coroutine[Any, Any, T]) -> asyncio.Task[T]:
        task = asyncio.ensure_future(coroutine)
        self._tasks.add(task)
        task.add_done_callback(self._task_done)
        return task

    def _task_done(self, task: asyncio.Task[Any]) -> None:
        self._tasks.discard(task)
        if not task.cancelled() and (error := task.exception()) is not None:
            _log(f"call task failed: {type(error).__name__}: {error}")

    async def _ring_in(self, call: Call) -> None:
        try:
            call.key = await self.transport.incoming_key(call.info)
        except Exception as error:  # noqa: BLE001 — a call whose invite does not open is refused
            _log(f"call {call.call_id}: refused, its invite is bad: {error}")
            await call._end("failed")
            return
        if call.ended:
            return
        _log(f"call {call.call_id} from {call.peer_account_id} rings")
        if self.max_calls is not None and len(self.active) > self.max_calls:
            await call.decline(busy=True)
            return
        if self.handler is None:
            await call.decline()
            return
        try:
            result = self.handler(call)
            if inspect.isawaitable(result):
                await result
        except CallEnded:
            pass
        except Exception as error:  # noqa: BLE001 — a handler's failure ends its call, not the bot
            _log(f"call {call.call_id}: the handler failed: {type(error).__name__}: {error}")
            traceback.print_exc()
            await call._end("failed")
        finally:
            if not call.ended:
                # A handler that returns without answering declines; one that answered hangs up.
                await call._end("hangup")

    def _left_behind(self, info: CallInfo) -> bool:
        account_id, device_id = self.transport.account_id, self.transport.device_id
        return (info.caller_account_id == account_id and info.caller_device_id == device_id) or (
            info.callee_account_id == account_id and info.answered_device_id == device_id
        )


def _call_info(response: Mapping[str, Any]) -> CallInfo:
    info = CallInfo.from_payload(response.get("call"))
    if info is None:
        raise ValueError("the broker answered without a call")
    return info


def _error_code(error: TaoBotRequestError) -> str | None:
    payload = error.payload
    code = payload.get("error") if isinstance(payload, dict) else None
    return code if isinstance(code, str) else None


def _peer(info: CallInfo, account_id: str) -> str:
    return info.callee_account_id if info.caller_account_id == account_id else info.caller_account_id


async def _quietly(awaitable: Awaitable[Any]) -> None:
    try:
        await awaitable
    except Exception:  # noqa: BLE001 — tearing down what is already failing
        pass


def _livekit() -> Any:
    try:
        from livekit import rtc
    except ImportError as error:
        raise RuntimeError(LIVEKIT_MISSING) from error
    return rtc


def _mono_48k(rtc: Any, pcm: bytes, sample_rate: int, channels: int) -> bytes:
    import numpy as np

    if channels < 1 or sample_rate < 1:
        raise ValueError("audio needs at least one channel and a positive sample rate")
    samples = np.frombuffer(pcm[: len(pcm) // (2 * channels) * 2 * channels], dtype="<i2")
    if channels > 1:
        samples = samples.reshape(-1, channels).mean(axis=1).astype("<i2")
    if sample_rate == SAMPLE_RATE or not len(samples):
        return samples.tobytes()
    resampler = rtc.AudioResampler(sample_rate, SAMPLE_RATE, num_channels=1)
    frames = resampler.push(rtc.AudioFrame(samples.tobytes(), sample_rate, 1, len(samples)))
    frames += resampler.flush()
    return b"".join(bytes(frame.data) for frame in frames)


def _clock(duration_ms: int) -> str:
    seconds = max(0, duration_ms) // 1000
    hours, rest = divmod(seconds, 3600)
    minutes, seconds = divmod(rest, 60)
    return f"{hours}:{minutes:02}:{seconds:02}" if hours else f"{minutes}:{seconds:02}"


def _log(line: str) -> None:
    print(line, flush=True)


def _string(value: Mapping[str, Any], name: str) -> str:
    item = value[name]
    if not isinstance(item, str) or not item:
        raise ValueError(name)
    return item


def _optional_string(value: Mapping[str, Any], name: str) -> str | None:
    item = value.get(name)
    return item if isinstance(item, str) and item else None


def _integer(value: Mapping[str, Any], name: str) -> int:
    item = value[name]
    if type(item) is not int:
        raise ValueError(name)
    return item


def _optional_integer(value: Mapping[str, Any], name: str) -> int | None:
    item = value.get(name)
    return item if type(item) is int else None

