from __future__ import annotations

import asyncio
import argparse
import hashlib
import inspect
import ipaddress
import json
import logging
import math
import mimetypes
import os
import re
import signal
import socket
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from collections.abc import AsyncIterator, Awaitable, Callable, Mapping, Sequence
from contextlib import suppress
from functools import partial
from dataclasses import dataclass, field, replace
from pathlib import Path
from typing import Any

from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives.asymmetric import ed25519, x25519

from .calls import (
    Call,
    CallHandler,
    CallInfo,
    CallManager,
    CallRecord,
    CallSummary,
    SignedCallTransport,
    TokenCallTransport,
    call_infos,
    call_record,
    call_summary,
    call_summary_payload,
    in_call_id,
)
from .client import (
    RegistrationRefused,
    TaoBotClient,
    TaoBotRequestError,
    Blocked,
    LockedOut,
    RecipientFrozen,
    message_envelope_from_payload,
)
from .crypto import AccountKeys
from .dispatch import ChatDispatcher, HandledMessages
from .files import FileBlob
from .group_chats import (
    GROUPS_CAPABILITY,
    MAX_GROUP_COPIES_PER_REQUEST,
    GroupFeatureError,
    GroupInfo,
    GroupRecord,
    GroupStore,
    GroupUnavailable,
    GroupsRevision,
    chain_holds,
    checked_chain,
    document_decision,
    leave_holds,
    member_names,
    seed_pins,
)
from .groups import (
    DELETE_KIND,
    EDIT_KIND,
    MESSAGE_KIND,
    REACTION_KIND,
    ChatRevision,
    ChatRevisionVerdict,
    GroupDocument,
    GroupDocumentDecision,
    GroupHistoryEntry,
    GroupLeave,
    chat_route,
    group_document_hash,
    group_recipients,
    is_group_id,
)
from .pins import KeyChange, KeyPins, KeyRecordRefused, PinnedContact
from .rotation import KeyRotation, envelope_key_verdict, key_chain_problem, now_ms
from .rotation import private_bytes as rotation_private_bytes
from .protocol import (
    MAX_DELETE_IDS,
    MessageEnvelope,
    account_id_from_signing_public_key,
    b64decode,
    b64encode,
    canonical_message,
    envelope_v1_problem,
    json_bytes,
    timestamp_ms,
)
from .token_client import TaoBotTokenClient
from .transport import close_idle_connections
from .notification_sounds import is_bot_sound

MAX_AVATAR_BYTES = 4 * 1024 * 1024
MAX_AVATAR_VIDEO_BYTES = 4 * 1024 * 1024
MAX_INLINE_IMAGE_BYTES = 8 * 1024 * 1024
# The images of one reply that become its attachments (two cards side by side, a before and after).
MAX_INLINE_IMAGES = 4
RECONNECT_INITIAL_DELAY = 1.0
RECONNECT_MAX_DELAY = 30.0
# `GET /v1/bot-api/calls` holds an empty read at most this long.
CALL_POLL_MAX_WAIT = 25.0
# A streamed reply is flushed once the buffered text crosses this many characters or this many
# seconds elapse, so the recipient sees smooth growth without an envelope per token.
STREAM_FLUSH_CHARS = 48
STREAM_FLUSH_INTERVAL = 0.18
# Push preview for a secret response: deliberately neutral, never the secret itself.
SECRET_RESPONSE_PUSH_PREVIEW = "Секрет получен"
# A location (docs/protocol.md "Locations"): coordinates go out with five decimals (about a metre);
# a place's title and address hold at most this many characters each.
LOCATION_DECIMALS = 5
LOCATION_TEXT_MAX_CHARS = 200
LOCATION_PUSH_PREVIEW = "Location"
LIVE_LOCATION_PUSH_PREVIEW = "Live location"
# A live location (docs/protocol.md "Live locations") is never live longer than this after it started.
LIVE_LOCATION_MAX_MS = 24 * 60 * 60 * 1000
MARKDOWN_IMAGE_RE = re.compile(r"!\[([^\]]*)\]\((https?://[^)\s]+)\)")
URL_RE = re.compile(r"https?://[^\s<>()]+")
# How many chats a bot answers at the same time (docs/python-bot-library.md "Runtime Model").
DEFAULT_MAX_CONCURRENCY = 8
# How long a stopping bot waits for the messages in hand before it cancels them.
DEFAULT_SHUTDOWN_TIMEOUT = 20.0
# While every pending update is already in hand, a token bot asks the broker again at most this often.
TOKEN_BUSY_POLL_INTERVAL = 1.0
# Subscription requests are rare and nothing waits on them: asking every half second, per bot, was most of the
# broker's traffic. A shorter poll_interval does not make this loop faster than this.
SUBSCRIPTION_POLL_MIN_INTERVAL = 5.0

log = logging.getLogger(__name__)


@dataclass(frozen=True)
class TaoBotMessage:
    envelope: MessageEnvelope
    plaintext: bytes
    sender_encryption_public_key: str
    sender_display_name: str = ""
    # The runtime that received the message (TaoBotApp or TaoBotTokenApp): what ``chat.send`` and
    # ``chat.download`` go through. None for a message built by hand.
    runtime: Any = field(default=None, compare=False, repr=False)
    # docs/group-chats.md §7: the group's id for a group copy (the envelope's signed ``chat_id``
    # and the payload's ``chat`` agree), None for a direct message. ``group`` is the group as the
    # bot checked it.
    chat_id: str | None = None
    group: GroupInfo | None = None
    # A group message's ``addressed_to`` and whether this bot is in it (a direct message is
    # addressed to the bot by definition). A reaction, edit or delete in a group is addressed by
    # its target, not by a list: False.
    addressed_to: tuple[str, ...] = ()
    addressed_to_me: bool = True
    # The history package a group message addressed to the bot carries (docs/group-chats.md
    # §7.1): the group's messages since the previous one addressed to the bot, as its sender's
    # device holds them. Context only: answer the message itself.
    history: tuple[GroupHistoryEntry, ...] = ()

    @property
    def sender_account_id(self) -> str:
        return self.envelope.sender_account_id

    @property
    def sent_at_ms(self) -> int:
        """Message time for UI/sorting; envelope.sent_at stays signature-compatible."""
        return self.envelope.sent_at_ms


@dataclass(frozen=True)
class BannerUpdate:
    plaintext: bytes


BotHandler = Callable[
    [TaoBotMessage],
    Awaitable["bytes | StreamingReply | BannerUpdate | FileReply | None"],
]
ProfileStateWriter = Callable[[set[str]], None]
MessageHandler = Callable[["Chat"], Any]
SecretHandler = Callable[["Chat", "SecretResponse"], Any]
SecretRequestHandler = Callable[["Chat", "SecretRequest"], Any]
DeletedHandler = Callable[["Chat", tuple[str, ...]], Any]
LocationUpdateHandler = Callable[["Chat", "LocationUpdate"], Any]
CallRecordHandler = Callable[["Chat", CallRecord], Any]
StateExtraProvider = Callable[[], dict[str, Any]]
StartupHandler = Callable[[dict[str, Any]], Any]
ErrorHandler = Callable[["Chat", Exception], Any]
KeyChangedHandler = Callable[[KeyChange], Any]


@dataclass(frozen=True)
class ButtonReply:
    title: str
    chat_text: str
    message_text: str


@dataclass(frozen=True)
class SecretRequest:
    """An incoming ``tao-silence-secret-request``: the peer asks this side to type a secret."""

    request_id: str
    prompt: str
    placeholder: str | None = None


@dataclass(frozen=True)
class SecretResponse:
    """An incoming ``tao-silence-secret-response``: the peer's answer to a secret request.
    Never rendered in the chat timeline and never exposed through push previews."""

    request_id: str
    text: str


@dataclass(frozen=True)
class Attachment:
    kind: str
    filename: str
    mime_type: str
    data: bytes | None = None
    description: str | None = None
    document_type: str | None = None
    blob: FileBlob | None = None
    # A video's first frame (a JPEG of at most 320 px), its length and its displayed size
    # (docs/protocol.md "Video attachments"); None when the attachment does not carry them.
    poster: bytes | None = None
    duration_ms: int | None = None
    width: int | None = None
    height: int | None = None


ATTACHMENT_KINDS = ("image", "audio", "video", "file")


def attachment_kind_for(mime_type: str) -> str:
    """How clients show a file of this MIME type: ``image``, ``audio``, ``video`` or ``file``."""
    top = mime_type.split("/", 1)[0].lower()
    return top if top in ("image", "audio", "video") else "file"


@dataclass(frozen=True)
class OutgoingFile:
    """A file a reply carries, as bytes the bot has. It is encrypted and uploaded for its
    recipient only when the reply is sent (docs/python-bot-library.md "Files"). ``mime_type`` is
    guessed from ``filename`` when omitted, ``kind`` from ``mime_type``. ``poster`` (a small JPEG),
    ``duration_ms``, ``width`` and ``height`` describe a video."""

    data: bytes
    filename: str
    mime_type: str | None = None
    kind: str | None = None
    description: str | None = None
    document_type: str | None = None
    poster: bytes | None = None
    duration_ms: int | None = None
    width: int | None = None
    height: int | None = None

    def __post_init__(self) -> None:
        if not isinstance(self.data, (bytes, bytearray)):
            raise TypeError("an outgoing file's data is bytes")
        if not self.filename:
            raise ValueError("an outgoing file needs a filename")
        mime_type = self.mime_type or mimetypes.guess_type(self.filename)[0] or "application/octet-stream"
        kind = self.kind or attachment_kind_for(mime_type)
        if kind not in ATTACHMENT_KINDS:
            raise ValueError(f"an attachment kind is one of {', '.join(ATTACHMENT_KINDS)}")
        object.__setattr__(self, "mime_type", mime_type)
        object.__setattr__(self, "kind", kind)
        object.__setattr__(self, "data", bytes(self.data))


@dataclass(frozen=True)
class FileReply:
    """A message with files: ``text`` and the ``files``, uploaded as the reply goes out. Return
    one from a handler (``chat.reply_file(...)`` builds it), or pass it to ``chat.send`` or
    ``bot.send``."""

    files: tuple[OutgoingFile, ...]
    text: str = ""
    thread_root_id: str | None = None
    client_message_id: str | None = None

    def __post_init__(self) -> None:
        object.__setattr__(self, "files", tuple(self.files))


@dataclass(frozen=True)
class SentMessage:
    """What ``chat.send`` and ``bot.send`` sent: ``client_message_id`` is the id reactions, edits,
    deletes and threads use for it (None when the payload carries none), ``message_id`` the
    broker's transport id. Into a group, ``recipient_account_id`` is the group's id and
    ``message_id`` None (every member's copy has a transport id of its own)."""

    recipient_account_id: str
    client_message_id: str | None
    message_id: str | None = None


@dataclass(frozen=True)
class HistoryMessage:
    """One message of a group's history package (``chat.history``, docs/group-chats.md §7.1) as
    its sender's device holds it: edits applied, deleted ones left out. Its author and time are
    that member's word, not checked signatures. ``attachments`` are group files the bot can
    ``chat.download``."""

    client_message_id: str
    author_account_id: str
    author_name: str
    sent_at_ms: int
    text: str
    thread_root_id: str | None = None
    attachments: tuple[Attachment, ...] = ()


@dataclass(frozen=True)
class FileGrant:
    sender_account_id: str
    attachment: Attachment
    source: str
    source_message_id: str
    saved_at_ms: int


@dataclass(frozen=True)
class ReplyTo:
    """The ``reply_to`` of a ``tao-silence-message`` (docs/protocol.md "Replies"): the earlier message it
    quotes, by the id reactions target, and a snapshot of it — ``text`` (at most 200 characters, ``""``
    when it had none) and ``media`` (``image``, ``video``, ``audio``, ``file``, ``location``,
    ``contact``, or None for plain text)."""

    message_id: str
    author_account_id: str
    text: str = ""
    media: str | None = None

    def payload(self) -> dict[str, Any]:
        out: dict[str, Any] = {"message_id": self.message_id, "author_account_id": self.author_account_id}
        if self.text:
            out["text"] = reply_snapshot_text(self.text)
        if self.media:
            out["media"] = self.media
        return out


REPLY_MEDIA = ("image", "video", "audio", "file", "location", "contact")


def reply_snapshot_text(text: str, *, limit: int = 200) -> str:
    """A quoted message's text as a reply's snapshot carries it: whitespace collapsed, at most
    ``limit`` characters with ``...`` at the cut."""
    compact = " ".join(text.split())
    return compact if len(compact) <= limit else f"{compact[: limit - 3]}..."


def reply_to_value(value: Any) -> ReplyTo | None:
    """``reply_to`` as a receiver takes it: None unless it names a message and its author."""
    if not isinstance(value, dict):
        return None
    message_id, author = value.get("message_id"), value.get("author_account_id")
    if not isinstance(message_id, str) or not message_id or not isinstance(author, str) or not author:
        return None
    text = value.get("text")
    media = value.get("media")
    return ReplyTo(
        message_id=message_id,
        author_account_id=author,
        text=reply_snapshot_text(text) if isinstance(text, str) else "",
        media=media if media in REPLY_MEDIA else None,
    )


@dataclass(frozen=True)
class ContactCard:
    """The ``contact`` of a ``tao-silence-message`` (docs/protocol.md "Contact Cards"): an account
    shared in a chat. ``display_name`` is the name the sender sees (``""`` when unknown) and ``kind``
    is ``"person"`` or ``"bot"`` when the sender knows it. A recipient adds the account only after
    checking both keys against ``GET /v1/accounts/{account_id}``."""

    account_id: str
    display_name: str
    kind: str | None
    signing_public_key: str
    encryption_public_key: str


@dataclass(frozen=True)
class Location:
    """The ``location`` of a ``tao-silence-message`` (docs/protocol.md "Locations"): one point on
    the map. ``accuracy_m`` is in metres and ``captured_at_ms`` is when the fix was taken (ms since
    the epoch); ``title`` and ``address`` name a place a bot or the person chose; ``heading_deg``
    (0 ≤ h < 360, from north) and ``speed_mps`` say where and how fast the device moved, and
    ``stationary`` that it stopped (a live location's update). Each optional field is ``None`` when
    the message does not carry it.

    ``live_until_ms`` is set on the start of a live location (docs/protocol.md "Live locations"):
    when the share ends, never more than 24 hours after it started. Its moves arrive later as
    ``LocationUpdate``s to ``@bot.location_update``."""

    latitude: float
    longitude: float
    accuracy_m: float | None = None
    captured_at_ms: int | None = None
    title: str | None = None
    address: str | None = None
    heading_deg: float | None = None
    speed_mps: float | None = None
    stationary: bool | None = None
    live_until_ms: int | None = None

    @property
    def is_live(self) -> bool:
        """Whether this is a live location that has not reached its end time yet (a ``stopped``
        update may still end it sooner: ``LiveLocations`` keeps track of that)."""
        return self.live_until_ms is not None and _now_ms() < self.live_until_ms


def _now_ms() -> int:
    return int(time.time() * 1000)


@dataclass(frozen=True)
class LocationUpdate:
    """A ``tao-silence-location`` envelope (docs/protocol.md "Live locations"): a move of the live
    location whose ``client_message_id`` is ``target_message_id``, sent by ``chat.account_id``.
    ``state`` is ``"update"`` (``location`` is the new point) or ``"stopped"`` (the share ended;
    ``location`` is its last point when the stopping device had one). ``seq`` orders the updates of
    one share; apply one only when it is greater than the last one applied. It counts only when
    the sender is the author of the live message — ``LiveLocations`` checks that."""

    target_message_id: str
    seq: int
    state: str
    location: Location | None = None

    @property
    def stopped(self) -> bool:
        return self.state == "stopped"


@dataclass
class LiveShare:
    """One live location shared with the bot, as ``LiveLocations`` tracks it: who shares it, the
    ``client_message_id`` of its message, its latest point, when it ends, the last ``seq`` applied
    and whether it was stopped."""

    account_id: str
    message_id: str
    location: Location
    live_until_ms: int
    seq: int = 0
    stopped: bool = False

    @property
    def is_live(self) -> bool:
        return not self.stopped and _now_ms() < self.live_until_ms


class LiveLocations:
    """The live locations people share with the bot, in memory (docs/python-bot-library.md "Live
    locations"). Feed it the live location messages from @bot.message (``started(chat)``) and the
    updates from @bot.location_update (``apply(chat, update)``): it applies an update only from the
    message's author, only in ``seq`` order and never after a stop, and keeps the latest point.
    Shares that ended more than an hour ago are forgotten."""

    def __init__(self) -> None:
        self._shares: dict[tuple[str, str], LiveShare] = {}

    def started(self, chat: Chat) -> LiveShare | None:
        """Records the live location ``chat`` carries; None when it carries none (or no id)."""
        location = chat.location
        if location is None or location.live_until_ms is None or not chat.client_message_id:
            return None
        self._prune()
        key = (chat.account_id, chat.client_message_id)
        if key not in self._shares:
            self._shares[key] = LiveShare(
                account_id=chat.account_id,
                message_id=chat.client_message_id,
                location=location,
                live_until_ms=location.live_until_ms,
            )
        return self._shares[key]

    def apply(self, chat: Chat, update: LocationUpdate) -> LiveShare | None:
        """The share after ``update``, or None when the update does not count: a share this sender
        did not start, a ``seq`` not past the last one, anything after the stop."""
        share = self._shares.get((chat.account_id, update.target_message_id))
        if share is None or share.stopped:
            return None
        if update.stopped:
            share.stopped = True
        elif update.seq <= share.seq:
            return None
        else:
            share.seq = update.seq
        if update.location is not None:
            share.location = replace(update.location, live_until_ms=share.live_until_ms)
        return share

    def current(self, account_id: str) -> LiveShare | None:
        """The newest share of ``account_id`` that is still live, if any."""
        live = [share for share in self._shares.values() if share.account_id == account_id and share.is_live]
        return max(live, key=lambda share: share.live_until_ms, default=None)

    def forget(self, account_id: str, message_id: str) -> None:
        """Drops a share, e.g. when its message was deleted (@bot.deleted)."""
        self._shares.pop((account_id, message_id), None)

    def _prune(self) -> None:
        cutoff = _now_ms() - 60 * 60 * 1000
        for key in [key for key, share in self._shares.items() if share.live_until_ms < cutoff]:
            del self._shares[key]


@dataclass(frozen=True)
class DecodedPlaintext:
    text: str
    button: ButtonReply | None = None
    attachments: tuple[Attachment, ...] = ()
    thread_root_id: str | None = None
    client_message_id: str | None = None
    secret_request: SecretRequest | None = None
    secret_response: SecretResponse | None = None
    file_grant: FileGrant | None = None
    contact: ContactCard | None = None
    location: Location | None = None
    # A ``tao-silence-location`` update of a live location (docs/protocol.md "Live locations").
    location_update: LocationUpdate | None = None
    # A ``tao-silence-delete`` tombstone: the messages it deletes, by the id reactions target.
    deleted: tuple[str, ...] = ()
    # A call the sender placed, written into the chat after it ended.
    call_record: CallRecord | None = None
    # The call this message was sent into, while it was on (docs/protocol.md "Messages in a call").
    in_call: str | None = None
    # The summary a bot sent after a call it answered.
    call_summary: CallSummary | None = None
    # The earlier message this one quotes (docs/protocol.md "Replies").
    reply_to: ReplyTo | None = None


@dataclass
class StreamingReply:
    """A reply delivered incrementally. Return one from a handler (or simply make the handler an
    async generator yielding ``str`` chunks) to stream text to the recipient in real time.

    ``client_message_id`` is the stable id the streamed message gets — what reactions, edits and a
    thread rooted on it refer to. Set it to know that id before the stream starts; None mints one."""

    chunks: AsyncIterator[str]
    thread_root_id: str | None = None
    client_message_id: str | None = None


class TaoBotApp:
    def __init__(
        self,
        *,
        client: TaoBotClient,
        keys: AccountKeys,
        label: str,
        avatar_file: str | None,
        sent_profile_account_ids: set[str],
        write_profile_state: ProfileStateWriter,
        avatar_video_file: str | None = None,
        calls: CallManager | None = None,
        max_concurrency: int | None = DEFAULT_MAX_CONCURRENCY,
        pins: KeyPins | None = None,
        handled: HandledMessages | None = None,
        key_changed: KeyChangedHandler | None = None,
        groups: GroupStore | None = None,
        groups_live: bool = False,
    ) -> None:
        self.client = client
        self.keys = keys
        self.label = label
        self.avatar_file = avatar_file
        self.avatar_video_file = avatar_video_file
        self.sent_profile_account_ids = sent_profile_account_ids
        self.write_profile_state = write_profile_state
        # Set when the broker has calls: the live socket then carries them too.
        self.calls = calls
        # How many chats are answered at once (None: no limit); each chat stays in order.
        self.max_concurrency = max_concurrency
        # The contacts' keys, pinned on first use (tao_bot/pins.py), and the messages answered.
        self.pins = pins if pins is not None else KeyPins()
        self.handled = handled if handled is not None else HandledMessages()
        # ``handler(KeyChange)``: told when a contact's encryption key changes; True takes a new
        # key the account did not sign.
        self.key_changed = key_changed
        self.dispatcher: ChatDispatcher | None = None
        # docs/group-chats.md §7: the groups the bot checked (kept in the state file through
        # ``write_profile_state``). ``groups_live`` (the broker lists ``groups``) reads them at
        # start-up and follows their changes on the live socket and in the inbox; without it a
        # group copy still makes the bot read them.
        self.groups = groups if groups is not None else GroupStore()
        self.groups_live = groups_live
        self._groups_lock = asyncio.Lock()
        # How many times the groups were read: a copy that made the bot wait for a reading in
        # progress does not make it read them again.
        self._groups_synced = 0
        self._group_tasks: set[asyncio.Task[None]] = set()
        # docs/protocol.md "Key rotation and device keys": the inbox says the account's keys are
        # due to be reissued (a device of the account was erased, or the admin removed one, while
        # this one stayed). A bot cannot reissue them (it has no device key and keeps one
        # identity), so it only says so, once; whoever holds the keys can still sign as the account.
        self.key_rotation_due = False

    async def run(
        self,
        handler: BotHandler,
        *,
        poll_interval: float,
        stop: asyncio.Event | None = None,
        shutdown_timeout: float = DEFAULT_SHUTDOWN_TIMEOUT,
    ) -> None:
        """Receives and answers until cancelled, or until ``stop`` is set: then no more messages
        are taken, the ones in hand are answered and acknowledged (for at most
        ``shutdown_timeout`` seconds — what is still running then is cancelled and comes back at
        the next start) and the calls are hung up."""
        # The socket is read on its own; envelopes, the inbox's and then the live socket's, go to
        # a queue per chat behind it: a handler that waits (on a model, on a call) neither stalls
        # the socket nor the other chats.
        envelopes: asyncio.Queue[MessageEnvelope] = asyncio.Queue()
        # The ids waiting or being handled: the inbox is read again after every (re)connect, and
        # what it holds must not be handled twice.
        queued: set[str] = set()
        dispatcher = self.dispatcher = ChatDispatcher(self.max_concurrency, fatal=(LockedOut,))
        handling_task = asyncio.create_task(
            self.process_envelopes_forever(envelopes, handler, queued=queued)
        )
        receiving_task = asyncio.create_task(
            self.receive_forever(envelopes, queued, poll_interval=poll_interval)
        )
        graceful = False
        try:
            graceful = await wait_until_stopped(receiving_task, stop, dispatcher)
        finally:
            for task in (receiving_task, handling_task, *self._group_tasks):
                task.cancel()
            await asyncio.gather(
                receiving_task, handling_task, *self._group_tasks, return_exceptions=True
            )
            if graceful:
                await dispatcher.close(shutdown_timeout)
            else:
                await dispatcher.cancel()
            if self.calls is not None:
                await self.calls.close()

    async def receive_forever(
        self,
        envelopes: asyncio.Queue[MessageEnvelope],
        queued: set[str],
        *,
        poll_interval: float,
    ) -> None:
        """Starts up, then reads the live socket into ``envelopes`` (and calls into
        ``self.calls``), reconnecting with backoff, until cancelled or the device is wiped."""
        subscription_task: asyncio.Task[None] | None = None
        reconnect_delay = RECONNECT_INITIAL_DELAY

        async def drain_inbox() -> None:
            # Whatever arrived while the socket was down waits in the inbox; the broker does not
            # replay it on connect, so a bot that only reconnected would answer it at its next start.
            for envelope in await self.inbox_envelopes():
                self.enqueue(envelopes, queued, envelope)

        try:
            await self.startup_with_reconnect(envelopes, queued)
            subscription_task = asyncio.create_task(
                self.accept_pending_subscriptions_forever(poll_interval)
            )
            while True:
                # Only a broker with groups is asked for their frames (an older runtime's client
                # takes no such argument).
                flags = {"groups": True} if self.groups_live else {}
                try:
                    async for item in self.client.live_deliveries(
                        calls=self.calls is not None, connected=drain_inbox, **flags
                    ):
                        reconnect_delay = RECONNECT_INITIAL_DELAY
                        if isinstance(item, CallInfo):
                            if self.calls is not None:
                                self.calls.apply(item)
                        elif isinstance(item, GroupsRevision):
                            self.groups_changed(item.revision)
                        else:
                            self.enqueue(envelopes, queued, item)
                except (asyncio.CancelledError, LockedOut):
                    # docs/protocol.md "Remote wipe", "Frozen accounts": the bot stops, and says why.
                    raise
                except Exception as error:
                    log.warning(
                        "live websocket reconnecting in %gs after %s: %s",
                        reconnect_delay,
                        type(error).__name__,
                        error,
                    )
                    await asyncio.sleep(reconnect_delay)
                    reconnect_delay = next_reconnect_delay(reconnect_delay)
        finally:
            if subscription_task is not None:
                subscription_task.cancel()
                await asyncio.gather(subscription_task, return_exceptions=True)

    @staticmethod
    def enqueue(
        envelopes: asyncio.Queue[MessageEnvelope], queued: set[str], envelope: MessageEnvelope
    ) -> None:
        """Queues ``envelope`` unless it is already waiting or being handled."""
        if envelope.message_id in queued:
            return
        queued.add(envelope.message_id)
        envelopes.put_nowait(envelope)

    async def process_envelopes_forever(
        self,
        envelopes: asyncio.Queue[MessageEnvelope],
        handler: BotHandler,
        *,
        queued: set[str] | None = None,
    ) -> None:
        """Hands each envelope to its chat's queue (``self.dispatcher``, set by ``run``); without
        one, handles them here one at a time, in order."""
        while True:
            envelope = await envelopes.get()
            dispatcher = self.dispatcher
            if dispatcher is None:
                await self.process_queued_envelope(envelope, handler, queued)
                continue

            def dropped(message_id: str = envelope.message_id) -> None:
                if queued is not None:
                    queued.discard(message_id)

            # A group's copies are answered in order, one at a time per group, whoever wrote them.
            chat_key = envelope.chat_id
            dispatcher.submit(
                chat_key if chat_key is not None and is_group_id(chat_key) else envelope.sender_account_id,
                partial(self.process_queued_envelope, envelope, handler, queued),
                dropped=dropped,
            )

    async def process_queued_envelope(
        self, envelope: MessageEnvelope, handler: BotHandler, queued: set[str] | None
    ) -> None:
        try:
            await self.process_envelope(envelope, handler)
        except (asyncio.CancelledError, LockedOut):
            raise
        except Exception as error:
            # Not acknowledged: the broker keeps it, and the next reconnect or start finds it in
            # the inbox again.
            log.warning(
                "message %s from %s not answered yet after %s: %s; it is tried again after the "
                "next reconnect",
                envelope.message_id,
                envelope.sender_account_id,
                type(error).__name__,
                error,
                exc_info=not isinstance(error, (TaoBotRequestError, OSError)),
            )
        finally:
            if queued is not None:
                queued.discard(envelope.message_id)

    async def startup_with_reconnect(
        self, envelopes: asyncio.Queue[MessageEnvelope], queued: set[str] | None = None
    ) -> None:
        """Accepts pending subscriptions, takes up the calls there are, and queues the inbox.

        A caller that passes the handler instead of a queue (as runtimes written against an older
        version of this library do) has the inbox handled through ``process_inbox`` instead."""
        if queued is None:
            queued = set()
        reconnect_delay = RECONNECT_INITIAL_DELAY
        while True:
            try:
                await self.accept_pending_subscriptions()
                if self.calls is not None and not self.calls.started:
                    await self.calls.start()
                if self.groups_live:
                    # Before the inbox (docs/group-chats.md §6.2): its group copies are checked
                    # against the groups as they are now.
                    await self.sync_groups_logged()
                if not isinstance(envelopes, asyncio.Queue):
                    await self.process_inbox(envelopes)
                    return
                for envelope in await self.inbox_envelopes():
                    self.enqueue(envelopes, queued, envelope)
                return
            except (asyncio.CancelledError, LockedOut):
                raise
            except Exception as error:
                log.warning(
                    "bot startup reconnecting in %gs after %s: %s",
                    reconnect_delay,
                    type(error).__name__,
                    error,
                )
                await asyncio.sleep(reconnect_delay)
                reconnect_delay = next_reconnect_delay(reconnect_delay)

    async def accept_pending_subscriptions_forever(self, poll_interval: float) -> None:
        reconnect_delay = RECONNECT_INITIAL_DELAY
        poll_interval = max(poll_interval, SUBSCRIPTION_POLL_MIN_INTERVAL)
        while True:
            try:
                await self.accept_pending_subscriptions()
                reconnect_delay = RECONNECT_INITIAL_DELAY
                await asyncio.sleep(poll_interval)
            except (asyncio.CancelledError, LockedOut):
                raise
            except Exception as error:
                log.warning(
                    "subscription polling reconnecting in %gs after %s: %s",
                    reconnect_delay,
                    type(error).__name__,
                    error,
                )
                await asyncio.sleep(reconnect_delay)
                reconnect_delay = next_reconnect_delay(reconnect_delay)

    async def accept_pending_subscriptions(self) -> None:
        pending = await self.client.pending_subscriptions()
        requests = pending.get("requests", [])
        if not isinstance(requests, list):
            return

        for request in requests:
            if not isinstance(request, dict):
                continue
            requester_account_id = request.get("requester_account_id")
            if isinstance(requester_account_id, str):
                await self.client.accept_subscription(requester_account_id)
                log.info("accepted subscription from %s", requester_account_id)

    async def process_inbox(self, handler: BotHandler) -> None:
        for envelope in await self.inbox_envelopes():
            await self.process_envelope(envelope, handler)

    async def inbox_envelopes(self) -> list[MessageEnvelope]:
        inbox = await self.client.inbox()
        due = inbox.get("key_rotation_due") is True
        if due and not self.key_rotation_due:
            log.warning(
                "the broker says this bot's account keys are due to be reissued (key_rotation_due): "
                "a device of the account was erased or removed while this one stayed; a bot cannot "
                "reissue its keys, so whoever holds them can still sign as the account — give the "
                "bot a new account if the keys were copied"
            )
        self.key_rotation_due = due
        groups_revision = inbox.get("groups_revision")
        if (
            self.groups_live
            and type(groups_revision) is int
            and groups_revision > self.groups.revision
        ):
            await self.sync_groups_logged()
        messages = inbox.get("messages", [])
        if not isinstance(messages, list):
            return []
        return [
            message_envelope_from_payload(item["envelope"])
            for item in messages
            if isinstance(item, dict) and isinstance(item.get("envelope"), dict)
        ]

    async def process_envelope(
        self, envelope: MessageEnvelope, handler: BotHandler
    ) -> None:
        if envelope.message_id in self.handled:
            # Answered before; the acknowledgement was lost (the bot stopped in between).
            log.info(
                "message %s from %s was answered before: acknowledged without answering again",
                envelope.message_id,
                envelope.sender_account_id,
            )
            await self.client.ack([envelope.message_id])
            return
        # The envelope is what its sender signed, or it is nobody's: the signature is checked
        # under the sender's pinned signing key, which is the key the account id names. The broker
        # checks the same when it accepts a message; checking it here too means a broker that is
        # wrong, or hostile, cannot put words in a contact's mouth. What fails is dropped for good
        # (acknowledged): a forged envelope has no sender who could send it again, and one that
        # does not open never will.
        # docs/protocol.md "Envelope v1, read only": the inbox and the live socket never take v1.
        v1_problem = envelope_v1_problem(envelope, from_history=False)
        if v1_problem is not None:
            await self.drop_envelope(envelope, v1_problem)
            return
        try:
            sender = await self.contact(envelope.sender_account_id)
        except KeyRecordRefused as refused:
            await self.drop_envelope(envelope, str(refused))
            return
        if sender is None:
            await self.drop_envelope(envelope, "its sender account is not on the broker")
            return
        # docs/protocol.md "Retired keys": from the inbox, a retired key counts only for 7 days after
        # the bot learned of the record that retired it.
        problem = envelope_signature_problem(
            envelope, sender.signing_public_key, sender.chain(), learned_at=sender.learned_at(), now_ms=now_ms()
        )
        if problem is not None and sender.is_fresh(time.monotonic()):
            # Signed by a key newer than the pinned one, perhaps: the sender reissued its keys since
            # the pin was checked (docs/protocol.md "Key rotation"). Look again once.
            self.pins.expire_one(envelope.sender_account_id)
            refreshed = await self.contact(envelope.sender_account_id)
            if refreshed is not None:
                sender = refreshed
                problem = envelope_signature_problem(
                    envelope,
                    sender.signing_public_key,
                    sender.chain(),
                    learned_at=sender.learned_at(),
                    now_ms=now_ms(),
                )
        if problem is not None:
            await self.drop_envelope(envelope, problem)
            return
        try:
            plaintext = self.keys.decrypt_from_payload(envelope)
        except Exception as error:  # noqa: BLE001 — whatever the reason, it will not open later
            await self.drop_envelope(
                envelope, f"it does not open with this bot's key ({type(error).__name__})"
            )
            return

        message = TaoBotMessage(
            envelope=envelope,
            plaintext=plaintext,
            sender_encryption_public_key=sender.encryption_public_key,
            sender_display_name=sender.display_name,
            runtime=self,
        )
        # docs/group-chats.md §4.3: the envelope's chat_id (signed on v2) and the payload's chat
        # must agree. A copy where they do not is nobody's message in any chat.
        route = chat_route(envelope.chat_id, plaintext_chat(plaintext))
        if route.kind == "drop":
            await self.drop_envelope(envelope, "its chat marks do not agree")
            return
        if route.kind == "group":
            assert route.group_id is not None
            group_message = await self.group_message(message, route.group_id)
            if group_message is None:
                return
            message = group_message
        try:
            await self.answer_envelope(
                envelope, message, sender.encryption_public_key, plaintext, handler
            )
        except Blocked as error:
            # docs/protocol.md "Blocking", "Frozen accounts": final. The message is acknowledged and
            # nothing is retried.
            log.info("reply to %s not sent: %s", envelope.sender_account_id, refusal_reason(error))
        except LockedOut:
            raise
        except GroupUnavailable as error:
            log.warning(
                "reply in group %s not sent: %s; message %s acknowledged without it",
                message.chat_id,
                error,
                envelope.message_id,
            )
        except GroupFeatureError as error:
            # The handler answered a group with what groups do not have: sending it again will not
            # change that.
            log.error(
                "reply in group %s not sent: %s; message %s acknowledged without it",
                message.chat_id,
                error,
                envelope.message_id,
            )
        except TaoBotRequestError as error:
            if not is_refused_for_good(error):
                raise
            log.error(
                "reply to %s refused by the broker (%s): message %s acknowledged without it",
                message.chat_id or envelope.sender_account_id,
                error,
                envelope.message_id,
            )
        await self.client.ack([envelope.message_id])

    async def group_message(
        self, message: TaoBotMessage, group_id: str
    ) -> TaoBotMessage | None:
        """A group copy, checked (docs/group-chats.md §4.3, §7.1) and with its group: the group is
        one the bot checked, its author is in the revision its ``chat_revision`` names (and still
        in the group when that revision is older; without the field, before the date it became
        mandatory, a member when the broker stored it), and it is a message addressed to the bot,
        or a reaction, edit or delete. None when it is not (it is then acknowledged and dropped,
        nothing kept); a group the bot does not know yet, a revision it does not hold, or an author
        the broker's sequence does not show as a member, makes it read the groups once more first."""
        envelope = message.envelope
        own = self.keys.account_id
        payload = plaintext_payload(message.plaintext) or {}
        named = ChatRevision.from_payload(payload.get("chat_revision"))
        author = envelope.sender_account_id

        def verdict_of(group: GroupRecord) -> ChatRevisionVerdict:
            return group.revision_verdict(author, named, envelope.sent_at)

        record = self.groups.get(group_id)
        # docs/group-chats.md §4.3: the revision the payload names decides; the broker's
        # server_sequence only makes the bot read the groups once more first.
        if (
            record is None
            or verdict_of(record) is ChatRevisionVerdict.HOLD
            or not record.member_at(author, envelope.server_sequence)
        ):
            await self.sync_groups(after=self._groups_synced)
            record = self.groups.get(group_id)
        if record is None:
            reason = (
                "another admin manages its group; bot.accept_group_admin() takes it"
                if group_id in self.groups.held
                else "its group is not one this bot knows"
            )
            await self.drop_envelope(envelope, reason)
            return None
        if envelope.sender_account_id == own:
            # The bot seals no copy for itself; one would be its own message coming back.
            await self.client.ack([envelope.message_id])
            return None
        verdict = verdict_of(record)
        if verdict is ChatRevisionVerdict.LEGACY:
            if not record.member_at(author, envelope.server_sequence):
                await self.drop_envelope(envelope, "its author was not a member of the group then")
                return None
        elif verdict is not ChatRevisionVerdict.ACCEPT:
            await self.drop_envelope(envelope, CHAT_REVISION_DROPS[verdict])
            return None
        kind = payload.get("kind") if payload.get("version") == "v1" else None
        addressed_to: tuple[str, ...] = ()
        history: tuple[GroupHistoryEntry, ...] = ()
        if kind == MESSAGE_KIND:
            addressed_to = payload_addressed_to(payload)
            if own not in addressed_to:
                # A sender's client seals to the bot only what is addressed to it (§7.1).
                log.info(
                    "message %s in group %s is not addressed to this bot: acknowledged, not kept",
                    envelope.message_id,
                    group_id,
                )
                await self.client.ack([envelope.message_id])
                return None
            if payload.get("streaming") is True:
                await self.drop_envelope(envelope, "streams are not in groups")
                return None
            history = payload_history(payload)
        elif kind not in (REACTION_KIND, EDIT_KIND, DELETE_KIND):
            await self.drop_envelope(envelope, f"{kind or 'a payload without kind'} is not in groups")
            return None
        info = record.info(own)
        return replace(
            message,
            chat_id=group_id,
            group=info,
            sender_display_name=info.name_of(envelope.sender_account_id)
            if not message.sender_display_name
            else message.sender_display_name,
            addressed_to=addressed_to,
            addressed_to_me=own in addressed_to,
            history=history,
        )

    async def answer_envelope(
        self,
        envelope: MessageEnvelope,
        message: TaoBotMessage,
        sender_key: str,
        plaintext: bytes,
        handler: BotHandler,
    ) -> None:
        """Runs the handler on one opened message and sends what it answers: into its group for a
        group copy, to its sender otherwise."""
        reply = await handler(message)
        if message.chat_id is not None and is_group_id(message.chat_id):
            await self.deliver_group(message.chat_id, reply)
            self.handled.add(envelope.message_id)
            self.write_profile_state(self.sent_profile_account_ids)
            # Members write to the bot through the group, with no subscription: no profile goes to
            # them one to one (the group shows the bot's name from its account).
            return
        await self.deliver(envelope.sender_account_id, reply, recipient_key=sender_key)
        self.handled.add(envelope.message_id)
        self.write_profile_state(self.sent_profile_account_ids)
        # Vault grants do not establish a chat/subscription. In particular, an automatic
        # reverse profile message would be denied and prevent normal acknowledgment.
        if not is_file_grant_plaintext(plaintext):
            await self.send_profile_if_needed(
                recipient_account_id=envelope.sender_account_id,
                recipient_encryption_public_key=sender_key,
            )

    async def deliver(
        self,
        recipient_account_id: str,
        reply: Any,
        *,
        recipient_key: str | None = None,
        push_behavior: str | None = None,
    ) -> SentMessage | None:
        """Sends one reply of any kind a handler returns (``bytes``, a ``str``, a
        :class:`FileReply`, a :class:`StreamingReply` or a banner) to
        ``recipient_account_id``. ``recipient_key`` is their encryption key when the caller has it;
        otherwise the pinned one is used. ``push_behavior`` (``"notify"`` or ``"suppress"``) is the
        push hint; None takes the one the reply's kind calls for (``default_push_behavior``): a
        message notifies, a reaction, edit, read receipt or deletion does not."""
        check_push_behavior(push_behavior)
        if reply is None:
            return None
        if isinstance(reply, str):
            reply = message_plaintext(reply)
        key = recipient_key or await self.recipient_key(recipient_account_id)
        if isinstance(reply, BannerUpdate):
            await self.set_banner(
                recipient_account_id=recipient_account_id,
                recipient_encryption_public_key=key,
                plaintext=reply.plaintext,
            )
            return None
        if isinstance(reply, StreamingReply):
            if reply.client_message_id is None:
                reply = replace(reply, client_message_id=str(uuid.uuid4()))
            await self.stream_reply(
                recipient_account_id=recipient_account_id,
                recipient_encryption_public_key=key,
                reply=reply,
                push_behavior=push_behavior,
            )
            return SentMessage(recipient_account_id, reply.client_message_id)
        if isinstance(reply, FileReply):
            reply = await file_reply_plaintext(self.client, recipient_account_id, reply)
        if not isinstance(reply, bytes):
            raise TypeError(f"cannot send a {type(reply).__name__}")
        plaintext, push_image_url = await prepare_outgoing_plaintext(reply)
        push_behavior, push_preview, push_image_url = reply_push_fields(
            plaintext, push_image_url, push_behavior
        )
        envelope = await self.send_plaintext(
            recipient_account_id=recipient_account_id,
            recipient_encryption_public_key=key,
            plaintext=plaintext,
            push_behavior=push_behavior,
            push_preview=push_preview,
            push_image_url=push_image_url,
        )
        return SentMessage(recipient_account_id, envelope.client_message_id, envelope.message_id)

    async def send_to(
        self, account_id: str, reply: Any, *, push_behavior: str | None = None
    ) -> SentMessage | None:
        """``bot.send``: ``reply`` to ``account_id`` at any time, sealed to its pinned key, with
        ``push_behavior`` as in ``deliver``; the bot's profile follows the first message to a new
        contact."""
        check_push_behavior(push_behavior)
        if is_group_id(account_id):
            if self.groups.get(account_id) is None:
                await self.sync_groups(after=self._groups_synced)
            return await self.deliver_group(account_id, reply, push_behavior=push_behavior)
        key = await self.recipient_key(account_id)
        sent = await self.deliver(
            account_id, reply, recipient_key=key, push_behavior=push_behavior
        )
        self.write_profile_state(self.sent_profile_account_ids)
        if account_id != self.keys.account_id:
            await self.send_profile_if_needed(
                recipient_account_id=account_id, recipient_encryption_public_key=key
            )
        return sent

    async def download(self, attachment: Attachment) -> bytes:
        """The bytes of an attachment: fetched and checked for a hosted file (``blob``), as they
        came for an inline one."""
        return await download_attachment(self.client, attachment)

    # ---- Groups (docs/group-chats.md §7) ----

    def groups_changed(self, revision: int) -> None:
        """The live socket says the account's groups changed: they are read again, beside the
        socket."""
        if revision <= self.groups.revision:
            return
        task = asyncio.create_task(self.sync_groups_logged(revision=revision))
        self._group_tasks.add(task)
        task.add_done_callback(self._group_tasks.discard)

    async def sync_groups_logged(self, *, revision: int | None = None) -> None:
        """``sync_groups``, a failure logged: a group copy makes the bot read the groups again."""
        try:
            await self.sync_groups(revision=revision)
        except (asyncio.CancelledError, LockedOut):
            raise
        except Exception as error:  # noqa: BLE001 — read again at the next change or group copy
            log.warning("groups not read (%s: %s)", type(error).__name__, error)

    async def sync_groups(self, *, after: int | None = None, revision: int | None = None) -> None:
        """Reads ``GET /v1/groups`` and applies every document that holds (docs/group-chats.md
        §4.1): signed by its admin under the key the bot pinned for that account, the group's admin
        unchanged, revisions only growing, ``previous`` the hash of the applied revision when it is
        the next. A group whose revision the bot sees for the first time has its whole chain read
        (``GET /v1/groups/{id}/revisions``), every leave statement checked under its leaver's key.
        The first group applied pins the server admin; a new group from another admin is held
        aside. ``after`` skips the reading when another one finished since that count
        (``_groups_synced``), ``revision`` when the bot already read the groups at it."""
        async with self._groups_lock:
            if after is not None and self._groups_synced != after:
                return
            if revision is not None and self.groups.revision >= revision:
                return
            response = await self.client.groups()
            views = response.get("groups")
            for view in views if isinstance(views, list) else ():
                if not isinstance(view, dict):
                    continue
                try:
                    await self.apply_group_view(view)
                except (asyncio.CancelledError, LockedOut):
                    raise
                except Exception as error:  # noqa: BLE001 — the other groups still count
                    log.warning(
                        "group %s not read (%s: %s)",
                        view.get("group_id"),
                        type(error).__name__,
                        error,
                    )
            new_revision = response.get("revision")
            if type(new_revision) is int and new_revision > self.groups.revision:
                self.groups.revision = new_revision
            self._groups_synced += 1
        self.write_profile_state(self.sent_profile_account_ids)

    async def apply_group_view(self, view: Mapping[str, Any]) -> None:
        """One group of ``GET /v1/groups``, checked and applied (``sync_groups``)."""
        group_id = view.get("group_id")
        if not is_group_id(group_id):
            return
        assert isinstance(group_id, str)
        try:
            document = GroupDocument.from_json(view.get("document") or {})
        except (ValueError, TypeError):
            log.warning("group %s: its document is malformed", group_id)
            return
        if document.group_id != group_id:
            log.warning("group %s: its document names another group", group_id)
            return
        members = view.get("members")
        members = members if isinstance(members, list) else []
        seed_pins(self.pins, members, self.keys.account_id)
        names = member_names(members)
        record = self.groups.get(group_id)
        # An earlier server admin the pin moved from by a hand-over is no foreign admin.
        server_admin = (
            document.admin_account_id
            if document.admin_account_id in self.groups.former_server_admins
            else self.groups.server_admin_account_id
        )
        decision = await document_decision(
            document,
            record.latest if record is not None else None,
            server_admin,
            self.contact,
            self.pins,
            time.monotonic,
        )
        after_sequence = view.get("after_sequence")
        after_sequence = after_sequence if type(after_sequence) is int else 0
        if decision in (
            GroupDocumentDecision.HAND_OVER,
            GroupDocumentDecision.OTHER_GROUP_ADMIN,
            GroupDocumentDecision.INVALID,
        ):
            # docs/protocol.md "Handing over to a new admin": only the chain proves a document of
            # another admin than the applied one's — or one signed by the previous admin.
            if await self.load_handed_over_chain(group_id, document, after_sequence, names):
                return
            log.warning(
                "group %s: revision %d not applied (%s)", group_id, document.revision, decision.value
            )
            return
        if decision is GroupDocumentDecision.FOREIGN_ADMIN and group_id not in self.groups.accepted:
            if self.groups.held.get(group_id) != document:
                log.warning(
                    "group %s (%s) is managed by %s, not by the server admin %s this bot pinned: "
                    "held aside, nothing in it is answered; bot.accept_group_admin(%r) takes it",
                    group_id,
                    document.title,
                    document.admin_account_id,
                    self.groups.server_admin_account_id,
                    group_id,
                )
            self.groups.held[group_id] = document
            return
        if decision in (GroupDocumentDecision.APPLY, GroupDocumentDecision.FOREIGN_ADMIN):
            await self.load_group_chain(group_id, document, after_sequence, names)
            if (
                record is None
                and decision is GroupDocumentDecision.APPLY
                and self.groups.server_admin_account_id is None
            ):
                self.groups.server_admin_account_id = document.admin_account_id
            self.groups.held.pop(group_id, None)
            return
        if decision is GroupDocumentDecision.SAME and record is not None:
            record.names.update(names)
            unknown = False
            for item in view.get("leaves") or []:
                try:
                    leave = GroupLeave.from_json(item)
                except (ValueError, TypeError, AttributeError):
                    continue
                if not record.knows_leave(leave) and await leave_holds(group_id, leave, self.contact):
                    unknown = True
            if unknown:
                # The leave's after_sequence is in the chain only.
                await self.load_group_chain(group_id, record.latest, after_sequence, names)
            return
        log.warning(
            "group %s: revision %d not applied (%s)", group_id, document.revision, decision.value
        )

    async def load_handed_over_chain(
        self, group_id: str, document: GroupDocument, after_sequence: int, names: dict[str, str]
    ) -> bool:
        """A document the bot cannot check alone — a hand-over, or a revision of the admin a group
        was handed over to — applied when the group's chain proves it: the chain holds up to it
        (``chain_holds``) and reaches the revision the bot applied. The server admin pin follows
        the chain's hand-overs; a group new to the bot whose admin is still not one it knows is
        held aside as rule 3 says. False when the chain does not prove it."""
        chain = await self.client.group_revisions(group_id)
        revisions, leaves = await checked_chain(
            group_id, document, after_sequence, chain, self.contact
        )
        if not await chain_holds(document, revisions, self.contact):
            return False
        record = self.groups.get(group_id)
        if record is not None and not any(
            group_document_hash(item.document) == group_document_hash(record.latest)
            for item in revisions
        ):
            return False
        if self.groups.server_admin_account_id is None:
            self.groups.server_admin_account_id = revisions[0].document.admin_account_id
        self.groups.follow_hand_overs(revisions)
        if (
            record is None
            and not self.groups.is_known_admin(document.admin_account_id)
            and group_id not in self.groups.accepted
        ):
            self.groups.held[group_id] = document
            return True
        if record is not None:
            numbers = {item.document.revision for item in revisions}
            revisions = sorted(
                [*revisions, *(item for item in record.revisions if item.document.revision not in numbers)],
                key=lambda item: item.document.revision,
            )
            leaves = [
                *(item for item in record.leaves if not any(
                    item.leave.account_id == new.leave.account_id
                    and item.leave.revision == new.leave.revision
                    for new in leaves
                )),
                *leaves,
            ]
            names = {**record.names, **names}
        self.groups.groups[group_id] = GroupRecord(
            group_id=group_id,
            admin_account_id=document.admin_account_id,
            revisions=revisions,
            leaves=leaves,
            names=names,
        )
        self.groups.held.pop(group_id, None)
        log.info("group %s is managed by %s now", group_id, document.admin_account_id)
        return True

    async def load_group_chain(
        self, group_id: str, document: GroupDocument, after_sequence: int, names: dict[str, str]
    ) -> None:
        """The group's chain read from the broker and checked (``checked_chain``), merged with the
        revisions and statements the bot already held, ``document`` its latest revision."""
        chain = await self.client.group_revisions(group_id)
        revisions, leaves = await checked_chain(
            group_id, document, after_sequence, chain, self.contact
        )
        record = self.groups.get(group_id)
        if record is not None and record.admin_account_id == document.admin_account_id:
            numbers = {item.document.revision for item in revisions}
            revisions = sorted(
                [*revisions, *(item for item in record.revisions if item.document.revision not in numbers)],
                key=lambda item: item.document.revision,
            )
            known = [item for item in record.leaves if not any(
                item.leave.account_id == new.leave.account_id
                and item.leave.revision == new.leave.revision
                for new in leaves
            )]
            leaves = [*known, *leaves]
            names = {**record.names, **names}
        self.groups.groups[group_id] = GroupRecord(
            group_id=group_id,
            admin_account_id=document.admin_account_id,
            revisions=revisions,
            leaves=leaves,
            names=names,
        )

    def accept_group_admin(self, group_id: str) -> bool:
        """Takes a group held aside because another admin manages it (rule 3 of
        docs/group-chats.md §4.1): it is applied at the next reading of the groups, which starts
        now. False when no such group is held."""
        if group_id not in self.groups.held:
            return False
        self.groups.accepted.add(group_id)
        task = asyncio.create_task(self.sync_groups_logged())
        self._group_tasks.add(task)
        task.add_done_callback(self._group_tasks.discard)
        return True

    def writable_group(self, group_id: str) -> GroupRecord:
        """The group, when the bot may write to it now; ``GroupUnavailable`` saying why not."""
        record = self.groups.get(group_id)
        if record is None:
            if group_id in self.groups.held:
                raise GroupUnavailable(
                    f"another admin manages group {group_id}; bot.accept_group_admin() takes it"
                )
            raise GroupUnavailable(f"this bot is not in group {group_id}")
        if record.latest.archived:
            raise GroupUnavailable(f"group {group_id} is archived")
        if not record.info(self.keys.account_id).member:
            raise GroupUnavailable(f"this bot is no longer a member of group {group_id}")
        return record

    async def deliver_group(
        self, group_id: str, reply: Any, *, push_behavior: str | None = None
    ) -> SentMessage | None:
        """Sends one reply into a group (docs/group-chats.md §7.2): a copy for every person of the
        group's checked document, less those who left (the bot seals none for itself), all in one
        request per thousand. Files go up once, as group files. A stream is collected and goes as
        one message; a banner, buttons, a secret request, a read receipt, a live location or a call
        is a :class:`GroupFeatureError`. When the broker names members without a copy, or refuses
        some, the bot reads the group again and seals the copies its checked document calls for,
        under the same ``client_message_id``."""
        check_push_behavior(push_behavior)
        if reply is None:
            return None
        if isinstance(reply, BannerUpdate):
            raise GroupFeatureError(
                "a bot chat banner is not in groups (docs/group-chats.md §8): send a message"
            )
        self.writable_group(group_id)
        if isinstance(reply, str):
            reply = message_plaintext(reply, client_message_id=str(uuid.uuid4()))
        elif _is_async_iterator(reply):
            reply = StreamingReply(chunks=reply)
        if isinstance(reply, StreamingReply):
            # No streaming in groups: every delta would be a copy in every member's history. The
            # chunks are collected, and the whole text goes as one message.
            text = "".join([chunk async for chunk in reply.chunks if chunk])
            if not text.strip():
                return None
            reply = message_plaintext(
                text,
                thread_root_id=reply.thread_root_id,
                client_message_id=reply.client_message_id or str(uuid.uuid4()),
            )
        if isinstance(reply, FileReply):
            reply = await file_reply_plaintext(self.client, group_id, reply, group_id=group_id)
        if not isinstance(reply, bytes):
            raise TypeError(f"cannot send a {type(reply).__name__}")
        plaintext, _push_image_url = await prepare_outgoing_plaintext(reply)
        plaintext = await self.group_plaintext(group_id, plaintext)
        behavior = check_push_behavior(push_behavior) or default_push_behavior(plaintext)
        await self.send_group_copies(group_id, plaintext, behavior)
        return SentMessage(group_id, plaintext_client_message_id(plaintext))

    async def group_plaintext(self, group_id: str, plaintext: bytes) -> bytes:
        """``plaintext`` as a group copy carries it: ``chat`` the group's id, a message with a
        ``client_message_id`` and every attachment a group file (an inline one is uploaded now).
        :class:`GroupFeatureError` for what groups do not have."""
        payload = plaintext_payload(plaintext)
        if payload is None:
            payload = json.loads(
                message_plaintext(
                    plaintext.decode("utf-8", errors="replace"),
                    client_message_id=str(uuid.uuid4()),
                )
            )
        kind = payload.get("kind")
        if payload.get("version") != "v1":
            raise GroupFeatureError(f"{kind or 'this payload'} is not sent into groups")
        if kind == MESSAGE_KIND:
            check_group_message(payload)
            payload["client_message_id"] = payload.get("client_message_id") or str(uuid.uuid4())
            attachments = payload.get("attachments")
            if isinstance(attachments, list):
                payload["attachments"] = [
                    await self.group_attachment(group_id, item) for item in attachments
                ]
        elif kind not in (REACTION_KIND, EDIT_KIND, DELETE_KIND):
            raise GroupFeatureError(
                GROUP_FEATURE_ERRORS.get(str(kind), f"{kind} is not sent into groups")
            )
        payload["chat"] = group_id
        return json_bytes(payload)

    async def group_attachment(self, group_id: str, item: Any) -> Any:
        """An attachment of a group message: a hosted one as it is, an inline one uploaded as a
        group file (inline attachments are not in groups, docs/group-chats.md §5.4)."""
        if not isinstance(item, dict) or isinstance(item.get("blob"), dict):
            return item
        data = item.get("data")
        blob = await self.client.upload_group_file(
            group_id, b64decode(data) if isinstance(data, str) else b""
        )
        return {**item, "data": "", "blob": blob.as_payload()}

    async def send_group_copies(
        self, group_id: str, plaintext: bytes, push_behavior: str | None
    ) -> set[str]:
        """Seals ``plaintext`` for every person of the group and sends the copies; returns the
        accounts that got one."""
        own = self.keys.account_id
        sent: set[str] = set()
        for attempt in range(2):
            record = self.writable_group(group_id)
            membership = record.membership()
            # docs/protocol.md "The chat's revision in a payload": every copy names the revision
            # the bot sealed it under, read again on the second round.
            sealed = stamp_chat_revision(plaintext, record.chat_revision)
            recipients = [
                account_id
                for account_id in group_recipients(membership, own, seal_for_bot=False)
                if account_id not in sent and account_id != own
            ]
            copies: list[MessageEnvelope] = []
            for account_id in recipients:
                key = await self.group_member_key(account_id)
                if key is None:
                    continue
                copies.append(
                    self.keys.message_envelope(
                        sender_device_id=self.client.device_id,
                        recipient_account_id=account_id,
                        recipient_encryption_public_key=key,
                        plaintext=sealed,
                        push_behavior=push_behavior,
                        chat_id=group_id,
                    )
                )
            missing: set[str] = set()
            stale = False
            for start in range(0, len(copies), MAX_GROUP_COPIES_PER_REQUEST):
                response = await self.client.send_group_message(
                    group_id, copies[start : start + MAX_GROUP_COPIES_PER_REQUEST]
                )
                for item in response.get("accepted") or []:
                    if isinstance(item, dict) and isinstance(item.get("recipient_account_id"), str):
                        sent.add(item["recipient_account_id"])
                for item in response.get("rejected") or []:
                    if not isinstance(item, dict):
                        continue
                    if item.get("error") == "not a member of this group":
                        stale = True
                    log.info(
                        "group %s: the copy for %s refused (%s)",
                        group_id,
                        item.get("recipient_account_id"),
                        item.get("error"),
                    )
                missing.update(
                    account_id
                    for account_id in response.get("missing_account_ids") or []
                    if isinstance(account_id, str)
                )
            missing -= sent
            if attempt or not (missing or stale):
                if missing:
                    log.warning(
                        "group %s: the broker names %s without a copy, whom the checked document "
                        "does not list: none is sealed for them",
                        group_id,
                        ", ".join(sorted(missing)),
                    )
                break
            # docs/group-chats.md §6.2: read the group again, check its document, and seal only
            # for whom it lists.
            await self.sync_groups()
        return sent

    async def group_member_key(self, account_id: str) -> str | None:
        """The pinned encryption key of a group member; None (and no copy for it) when the broker
        has no such account any more or its keys cannot be trusted."""
        try:
            contact = await self.contact(account_id)
        except KeyRecordRefused as refused:
            log.warning("no copy for group member %s: %s", account_id, refused)
            return None
        if contact is None:
            log.info("no copy for group member %s: the account is gone", account_id)
            return None
        return contact.encryption_public_key

    async def contact(self, account_id: str) -> PinnedContact | None:
        """The account's keys as the bot holds them: pinned on first use and checked against the
        broker's record when the pin is older than ``tao_bot.pins.REFRESH_SECONDS``. None when the
        broker has no such account. Raises :class:`KeyRecordRefused` for a new account whose record
        does not hold together; a broker that cannot answer for a pinned account leaves the pin in
        use, and for a new one the error is raised, to be tried again."""
        pin = self.pins.get(account_id)
        if pin is not None and pin.is_fresh(time.monotonic()):
            return pin
        try:
            record = await self.client.account_public(account_id)
        except (asyncio.CancelledError, LockedOut):
            raise
        except TaoBotRequestError as error:
            if error.status == 404:
                self.pins.forget(account_id)
                return None
            if pin is None:
                raise
            log.warning("keys of %s not checked (%s): the pinned ones are used", account_id, error)
            return pin
        except Exception as error:
            if pin is None:
                raise
            log.warning(
                "keys of %s not checked (%s: %s): the pinned ones are used",
                account_id,
                type(error).__name__,
                error,
            )
            return pin
        _pin, change = self.pins.apply(account_id, record if isinstance(record, dict) else {})
        if change is not None:
            await self.report_key_change(change)
        return self.pins.get(account_id)

    async def report_key_change(self, change: KeyChange) -> None:
        name = change.display_name or change.account_id
        if change.signed:
            log.info("%s (%s) rotated its encryption key, signed by the account: taken", name, change.account_id)
        else:
            log.warning(
                "the broker offers %s (%s) an encryption key that is not the pinned one and that the "
                "account did not sign: held aside, replies stay sealed to the pinned key",
                name,
                change.account_id,
            )
        if self.key_changed is None:
            return
        try:
            result = self.key_changed(change)
            if inspect.isawaitable(result):
                result = await result
        except Exception:  # noqa: BLE001 — the hook's failure must not lose the message
            log.exception("@bot.key_changed failed for %s", change.account_id)
            return
        if result is True and not change.signed and self.pins.accept_offered(change.account_id):
            log.info("the new encryption key of %s (%s) is accepted", name, change.account_id)

    async def recipient_key(self, account_id: str) -> str:
        """The encryption key replies to ``account_id`` are sealed to: its pinned key (the bot's
        own for itself). Raises ``ValueError`` when the broker has no usable keys for it."""
        if account_id == self.keys.account_id:
            return self.keys.encryption_public_key
        try:
            contact = await self.contact(account_id)
        except KeyRecordRefused as refused:
            raise ValueError(f"no usable keys for account {account_id}: {refused}") from None
        if contact is None:
            raise ValueError(f"the broker has no account {account_id}")
        return contact.encryption_public_key

    async def sender_account(self, envelope: MessageEnvelope) -> dict[str, Any] | None:
        """The broker's public record of the envelope's sender; None when the broker has no such
        account (gone, or never there). Any other failure to ask is raised, to be tried again."""
        try:
            return await self.client.account_public(envelope.sender_account_id)
        except TaoBotRequestError as error:
            if error.status == 404:
                return None
            raise

    async def drop_envelope(self, envelope: MessageEnvelope, reason: str) -> None:
        """Acknowledges an envelope that must not reach a handler, and says why."""
        log.warning(
            "message %s from %s dropped: %s",
            envelope.message_id,
            envelope.sender_account_id,
            reason,
        )
        await self.client.ack([envelope.message_id])

    async def send_plaintext(
        self,
        *,
        recipient_account_id: str,
        recipient_encryption_public_key: str,
        plaintext: bytes,
        push_behavior: str | None = None,
        push_preview: str | None = None,
        push_image_url: str | None = None,
    ) -> MessageEnvelope:
        """Seals, signs and sends ``plaintext``; returns the envelope sent."""
        reply = self.keys.message_envelope(
            sender_device_id=self.client.device_id,
            recipient_account_id=recipient_account_id,
            recipient_encryption_public_key=recipient_encryption_public_key,
            plaintext=plaintext,
            push_behavior=push_behavior,
            push_preview=push_preview,
            push_image_url=push_image_url,
        )
        await self.client.send_message(reply)
        return reply

    async def set_banner(
        self,
        *,
        recipient_account_id: str,
        recipient_encryption_public_key: str,
        plaintext: bytes,
    ) -> None:
        banner = self.keys.message_envelope(
            sender_device_id=self.client.device_id,
            recipient_account_id=recipient_account_id,
            recipient_encryption_public_key=recipient_encryption_public_key,
            plaintext=plaintext,
            push_behavior="suppress",
        )
        # A banner is not a chat message: nothing in the chat may be deleted through it.
        banner = replace(
            banner, client_message_id=None, target_client_message_id=None, thread_root_id=None
        )
        await self.client.set_bot_chat_banner(recipient_account_id, banner)

    async def delete_messages(
        self,
        peer_account_id: str,
        client_message_ids: Sequence[str],
        *,
        message_ids: Sequence[str] = (),
        file_ids: Sequence[str] = (),
    ) -> dict[str, Any]:
        """Delete messages of the chat with ``peer_account_id`` for both sides (docs/protocol.md
        "Deleting Messages"): sends the peer a ``tao-silence-delete`` tombstone without a push, then
        has the broker drop every stored copy (``TaoBotClient.delete_messages``) and returns its
        answer. ``message_ids`` are transport ids of messages that have no ``client_message_id``,
        ``file_ids`` the encrypted files the messages referenced. A thread root takes its whole
        thread with it: list the replies you know, the broker and every device find the rest. The
        bot's own account id deletes from its Saved Messages. This library sends no self-sync
        copies, so there is none to send."""
        targets = [*client_message_ids, *message_ids]
        if is_group_id(peer_account_id):
            # docs/protocol.md "Read state and deleting": the bot's own messages in a group, the
            # tombstone to every member.
            if targets:
                await self.deliver_group(
                    peer_account_id, delete_plaintext(targets), push_behavior="suppress"
                )
            return await self.client.delete_messages(
                chat_id=peer_account_id,
                client_message_ids=client_message_ids,
                message_ids=message_ids,
                file_ids=file_ids,
            )
        if targets:
            if peer_account_id == self.keys.account_id:
                # Saved Messages: the tombstone is only the self-sync copy.
                plaintext = delete_plaintext(targets, sync_recipient_account_id=peer_account_id)
            else:
                plaintext = delete_plaintext(targets)
            await self.send_plaintext(
                recipient_account_id=peer_account_id,
                recipient_encryption_public_key=await self.recipient_key(peer_account_id),
                plaintext=plaintext,
                push_behavior="suppress",
            )
        return await self.client.delete_messages(
            peer_account_id=peer_account_id,
            client_message_ids=client_message_ids,
            message_ids=message_ids,
            file_ids=file_ids,
        )

    async def stream_reply(
        self,
        *,
        recipient_account_id: str,
        recipient_encryption_public_key: str,
        reply: StreamingReply,
        quiet: bool = False,
        origin: Mapping[str, Any] | None = None,
        push_behavior: str | None = None,
    ) -> None:
        async def send(
            plaintext: bytes,
            push_behavior: str,
            push_preview: str | None,
            push_image_url: str | None,
        ) -> None:
            await self.send_plaintext(
                recipient_account_id=recipient_account_id,
                recipient_encryption_public_key=recipient_encryption_public_key,
                plaintext=plaintext,
                push_behavior=push_behavior,
                push_preview=push_preview,
                push_image_url=push_image_url,
            )

        await drive_stream(send, reply, quiet=quiet, origin=origin, push_behavior=push_behavior)

    async def send_profile_if_needed(
        self,
        *,
        recipient_account_id: str,
        recipient_encryption_public_key: str,
    ) -> None:
        if recipient_account_id in self.sent_profile_account_ids:
            return

        await self.send_plaintext(
            recipient_account_id=recipient_account_id,
            recipient_encryption_public_key=recipient_encryption_public_key,
            plaintext=profile_plaintext(self.label, self.avatar_file, self.avatar_video_file),
            # A profile is not a message: nothing to announce (docs/protocol.md "Messages").
            push_behavior="suppress",
        )
        self.sent_profile_account_ids.add(recipient_account_id)
        self.write_profile_state(self.sent_profile_account_ids)


async def wait_until_stopped(
    main: asyncio.Task[Any], stop: asyncio.Event | None, dispatcher: ChatDispatcher
) -> bool:
    """Waits for ``main`` (a loop that runs until cancelled) to fail, ``stop`` to be set or the
    dispatcher to hit a fatal error. True for ``stop``; raises what ``main`` or the dispatcher
    raised otherwise."""
    waiters: set[asyncio.Future[Any]] = {main}
    stop_task = asyncio.create_task(stop.wait()) if stop is not None else None
    failed_task = asyncio.create_task(dispatcher.failed.wait())
    waiters.add(failed_task)
    if stop_task is not None:
        waiters.add(stop_task)
    try:
        done, _pending = await asyncio.wait(waiters, return_when=asyncio.FIRST_COMPLETED)
    finally:
        for task in (stop_task, failed_task):
            if task is not None and not task.done():
                task.cancel()
    if failed_task in done and dispatcher.error is not None:
        raise dispatcher.error
    if main in done:
        main.result()
        return False
    return stop_task is not None and stop_task in done


def refusal_reason(error: Blocked) -> str:
    """Why a final refusal reached nobody, for the log: a reader who blocks the bot, or one the
    server admin switched off (docs/protocol.md "Frozen accounts")."""
    if isinstance(error, RecipientFrozen):
        return "the server's administrator switched their account off"
    return "they block this bot"


def is_refused_for_good(error: TaoBotRequestError) -> bool:
    """Whether the broker refused a request in a way that trying again will not change: a 4xx
    other than 401 (a clock that is off), 408, 425 and 429."""
    return 400 <= error.status < 500 and error.status not in (401, 408, 425, 429)


# docs/group-chats.md §8: what a bot cannot send into a group, by payload kind.
GROUP_FEATURE_ERRORS = {
    "tao-silence-secret-request": "secret requests are not in groups (docs/group-chats.md §8): "
    "ask for a secret in the private chat",
    "tao-silence-secret-response": "secret responses are not in groups (docs/group-chats.md §8)",
    "tao-silence-read": "read receipts are not in groups (docs/group-chats.md §8)",
    "tao-silence-stream": "streams are not in groups: return the stream itself, it goes as one "
    "message",
    "tao-silence-location": "live locations are not in groups (docs/group-chats.md §8)",
    "tao-silence-iam": "a profile is not sent into groups",
    "tao-silence-file-grant": "file grants are not in groups",
}
# A bot's buttons (buttons.md): a run of ``:::[…]`` in a message's text.
BUTTONS_RE = re.compile(r":::\s*\[[^\]]+\]")


def stamp_chat_revision(plaintext: bytes, chat_revision: ChatRevision) -> bytes:
    """``plaintext`` (a group payload) with ``chat_revision`` set to the revision it is sealed
    under (docs/protocol.md "The chat's revision in a payload")."""
    payload = plaintext_payload(plaintext)
    if payload is None:
        return plaintext
    payload["chat_revision"] = chat_revision.as_payload()
    return json_bytes(payload)


CHAT_REVISION_DROPS: dict[ChatRevisionVerdict, str] = {
    ChatRevisionVerdict.HOLD: (
        "it names a revision of the group this bot cannot read yet (docs/group-chats.md §4.3)"
    ),
    ChatRevisionVerdict.MISMATCH: "the revision it names is not the group's (a forked member list)",
    ChatRevisionVerdict.NOT_MEMBER: "the revision it names does not list its author",
    ChatRevisionVerdict.REMOVED: "its author is no longer in the group (it names an older revision)",
    ChatRevisionVerdict.OUTDATED: "it names no revision of the group, and its sender's TaoS is out of date",
}


def check_group_message(payload: Mapping[str, Any]) -> None:
    """``GroupFeatureError`` when a message carries what groups do not have (docs/group-chats.md
    §8): buttons, a button press, a Mini App button, a stream, a call, a live location or a
    self-sync."""
    text = payload.get("text")
    if isinstance(text, str) and BUTTONS_RE.search(text):
        raise GroupFeatureError(
            "buttons are not in groups (docs/group-chats.md §8): a bot answers a group in text"
        )
    if payload.get("button") is not None:
        raise GroupFeatureError("a button press is not in groups")
    if payload.get("mini_app_action") is not None:
        raise GroupFeatureError("Mini App buttons are not in groups (docs/group-chats.md §8)")
    if payload.get("streaming") is True:
        raise GroupFeatureError("streams are not in groups: they go as one message")
    if any(payload.get(name) is not None for name in ("in_call", "call_summary", "call")):
        raise GroupFeatureError("calls are not in groups (docs/group-chats.md §8)")
    location = payload.get("location")
    if isinstance(location, dict) and location.get("live_until_ms") is not None:
        raise GroupFeatureError("live locations are not in groups (docs/group-chats.md §8)")
    if payload.get("sync_recipient_account_id") is not None:
        raise GroupFeatureError("a self-sync is not sent into a group")


def plaintext_payload(plaintext: bytes) -> dict[str, Any] | None:
    """The JSON object a plaintext carries, of any kind; None for legacy text or anything else."""
    try:
        payload = json.loads(plaintext)
    except (ValueError, UnicodeDecodeError):
        return None
    return payload if isinstance(payload, dict) else None


def plaintext_chat(plaintext: bytes) -> object:
    """The payload's ``chat`` mark (``"we"``, a group's id), None when it has none."""
    payload = plaintext_payload(plaintext)
    return payload.get("chat") if payload is not None else None


def payload_addressed_to(payload: Mapping[str, Any]) -> tuple[str, ...]:
    """A group message's ``addressed_to`` (docs/group-chats.md §5.4): the account ids it lists."""
    value = payload.get("addressed_to")
    if not isinstance(value, list):
        return ()
    return tuple(dict.fromkeys(item for item in value if isinstance(item, str) and item))


def payload_history(payload: Mapping[str, Any]) -> tuple[GroupHistoryEntry, ...]:
    """The history package of a group message addressed to the bot (docs/group-chats.md §7.1), in
    order; an entry that does not hold together is left out, the rest taken as they are."""
    value = payload.get("history")
    if not isinstance(value, list):
        return ()
    entries: list[GroupHistoryEntry] = []
    for item in value:
        try:
            entries.append(GroupHistoryEntry.from_json(item))
        except (ValueError, TypeError, AttributeError):
            continue
    return tuple(entries)


def plaintext_client_message_id(plaintext: bytes) -> str | None:
    try:
        payload = json.loads(plaintext)
    except (ValueError, UnicodeDecodeError):
        return None
    if not isinstance(payload, dict):
        return None
    value = payload.get("client_message_id")
    return value if isinstance(value, str) and value else None


async def file_reply_plaintext(
    client: TaoBotClient | TaoBotTokenClient,
    recipient_account_id: str,
    reply: FileReply,
    *,
    group_id: str | None = None,
) -> bytes:
    """The ``tao-silence-message`` of a :class:`FileReply`, its files encrypted and uploaded for
    ``recipient_account_id`` (inline on a broker without ``encrypted-files``) — or, with
    ``group_id``, once each as a file of that group (docs/protocol.md "Group files"). Mints a
    ``client_message_id`` when the reply has none."""
    attachments: list[Attachment] = []
    for item in reply.files:
        assert item.mime_type is not None and item.kind is not None
        if group_id is not None:
            assert isinstance(client, TaoBotClient)
            attachment = Attachment(
                kind=item.kind,
                filename=item.filename,
                mime_type=item.mime_type,
                document_type=item.document_type,
                blob=await client.upload_group_file(group_id, item.data),
            )
        else:
            attachment = await client.publish_attachment(
                recipient_account_id,
                item.data,
                filename=item.filename,
                mime_type=item.mime_type,
                kind=item.kind,
                document_type=item.document_type,
            )
        attachments.append(
            replace(
                attachment,
                description=item.description,
                poster=item.poster,
                duration_ms=item.duration_ms,
                width=item.width,
                height=item.height,
            )
        )
    return message_plaintext_with_attachments(
        reply.text,
        tuple(attachments),
        thread_root_id=reply.thread_root_id,
        client_message_id=reply.client_message_id or str(uuid.uuid4()),
    )


async def download_attachment(
    client: TaoBotClient | TaoBotTokenClient, attachment: Attachment
) -> bytes:
    if attachment.blob is not None:
        return await client.download_encrypted_file(attachment.blob)
    if attachment.data is not None:
        return attachment.data
    raise ValueError(f"the attachment {attachment.filename!r} carries no content")


StreamSend = Callable[[bytes, str, "str | None", "str | None"], Awaitable[None]]


async def drive_stream(
    send: StreamSend,
    reply: StreamingReply,
    *,
    quiet: bool = False,
    origin: Mapping[str, Any] | None = None,
    push_behavior: str | None = None,
) -> None:
    """Deliver a streamed reply: an initial empty streaming message that anchors the bubble, a series
    of append deltas, and a final ``done`` envelope carrying the canonical text. ``send`` abstracts
    the transport (``send(plaintext, push_behavior, push_preview)``) so both the E2E and the
    server-trusted token apps share the exact same wire payloads and flush cadence.

    ``quiet`` streams a message the person already saw elsewhere: the anchor carries ``quiet`` (and
    ``origin``), deltas and ``done`` inherit it, and every envelope — ``done`` included — is sent
    with ``push_behavior="suppress"`` and no push preview. ``push_behavior="suppress"`` without
    ``quiet`` sends ``done`` unannounced too, and the message stays an ordinary one (no ``quiet``
    mark: it is unread like any other); None or ``"notify"`` announces ``done`` as usual."""
    check_push_behavior(push_behavior)
    client_message_id = reply.client_message_id or str(uuid.uuid4())
    thread_root_id = reply.thread_root_id

    await send(
        message_plaintext(
            "",
            thread_root_id=thread_root_id,
            client_message_id=client_message_id,
            streaming=True,
            quiet=quiet,
            origin=origin,
        ),
        "suppress",
        None,
        None,
    )

    collected: list[str] = []
    buffer: list[str] = []
    last_flush = time.monotonic()
    seq = 0

    async def flush() -> None:
        nonlocal last_flush, seq
        if not buffer:
            return
        delta = "".join(buffer)
        buffer.clear()
        last_flush = time.monotonic()
        seq += 1
        await send(
            stream_delta_plaintext(
                client_message_id,
                delta,
                thread_root_id=thread_root_id,
                seq=seq,
            ),
            "suppress",
            None,
            None,
        )

    async for chunk in reply.chunks:
        if not chunk:
            continue
        collected.append(chunk)
        buffer.append(chunk)
        buffered = sum(len(piece) for piece in buffer)
        if (
            buffered >= STREAM_FLUSH_CHARS
            or (time.monotonic() - last_flush) >= STREAM_FLUSH_INTERVAL
        ):
            await flush()

    await flush()
    text = "".join(collected)
    final_plaintext, push_image_url = await prepare_outgoing_plaintext(
        stream_done_plaintext(
            client_message_id,
            text,
            thread_root_id=thread_root_id,
        )
    )
    if quiet or push_behavior == "suppress":
        await send(final_plaintext, "suppress", None, None)
        return
    await send(
        final_plaintext,
        "notify",
        push_preview_from_plaintext(final_plaintext) or compact_push_preview(text),
        push_image_url,
    )


class TaoBotTokenApp:
    """Runtime for a server-trusted bot: a long-poll loop that receives server-decrypted plaintext
    updates and sends plaintext replies, one chat at a time per chat and chats side by side.
    Preserves the same handler contract as :class:`TaoBotApp`, so ``@bot.message`` handlers and
    the :class:`Chat` object are unchanged."""

    def __init__(
        self,
        *,
        client: TaoBotTokenClient,
        account_id: str,
        write_cursor: Callable[[str | None], None],
        calls: CallManager | None = None,
        max_concurrency: int | None = DEFAULT_MAX_CONCURRENCY,
        handled: HandledMessages | None = None,
    ) -> None:
        self.client = client
        self.account_id = account_id
        self.write_cursor = write_cursor
        self._cursor: str | None = None
        # Set when the broker has calls: they are long-polled next to the updates.
        self.calls = calls
        self.max_concurrency = max_concurrency
        self.handled = handled if handled is not None else HandledMessages()
        self.dispatcher: ChatDispatcher | None = None

    async def run(
        self,
        handler: BotHandler,
        *,
        wait: float,
        stop: asyncio.Event | None = None,
        shutdown_timeout: float = DEFAULT_SHUTDOWN_TIMEOUT,
    ) -> None:
        """Polls and answers until cancelled, or until ``stop`` is set: then no more updates are
        taken, the ones in hand are answered and acknowledged (for at most ``shutdown_timeout``
        seconds) and the calls are hung up."""
        dispatcher = self.dispatcher = ChatDispatcher(self.max_concurrency)
        calls_task = (
            asyncio.create_task(self.poll_calls_forever(wait=wait))
            if self.calls is not None
            else None
        )
        polling_task = asyncio.create_task(
            self.poll_updates_forever(handler, wait=wait, dispatcher=dispatcher)
        )
        graceful = False
        try:
            graceful = await wait_until_stopped(polling_task, stop, dispatcher)
        finally:
            tasks = [task for task in (polling_task, calls_task) if task is not None]
            for task in tasks:
                task.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)
            if graceful:
                await dispatcher.close(shutdown_timeout)
            else:
                await dispatcher.cancel()
            if self.calls is not None:
                await self.calls.close()

    async def poll_updates_forever(
        self,
        handler: BotHandler,
        *,
        wait: float,
        dispatcher: ChatDispatcher | None = None,
    ) -> None:
        """Polls the updates and handles them: in their chats' queues with a ``dispatcher``,
        here one at a time without one."""
        # The updates being handled: the broker returns every update until it is acknowledged.
        in_hand: set[str] = set()
        reconnect_delay = RECONNECT_INITIAL_DELAY
        while True:
            try:
                result = await self.client.poll(cursor=self._cursor, wait=wait)
                updates = result.get("updates", [])
                fresh = 0
                if isinstance(updates, list):
                    for update in updates:
                        if not isinstance(update, dict):
                            continue
                        if dispatcher is None:
                            await self.process_update_or_drop(update, handler)
                            continue
                        message_id = update.get("message_id")
                        if not isinstance(message_id, str) or message_id in in_hand:
                            continue
                        in_hand.add(message_id)
                        fresh += 1
                        dispatcher.submit(
                            str(update.get("sender_account_id") or ""),
                            partial(self.process_update_in_hand, update, handler, in_hand),
                            dropped=partial(in_hand.discard, message_id),
                        )
                cursor = result.get("cursor")
                if isinstance(cursor, str):
                    self._cursor = cursor
                self.write_cursor(self._cursor)
                reconnect_delay = RECONNECT_INITIAL_DELAY
                if dispatcher is not None and in_hand and not fresh:
                    # Everything the broker holds is in hand already, and it would answer the
                    # next poll at once: ask again when one is done, or a second from now.
                    await dispatcher.wait_for_progress(TOKEN_BUSY_POLL_INTERVAL)
            except asyncio.CancelledError:
                raise
            except Exception as error:
                log.warning(
                    "bot updates reconnecting in %gs after %s: %s",
                    reconnect_delay,
                    type(error).__name__,
                    error,
                )
                await asyncio.sleep(reconnect_delay)
                reconnect_delay = next_reconnect_delay(reconnect_delay)

    async def process_update_in_hand(
        self, update: dict[str, Any], handler: BotHandler, in_hand: set[str]
    ) -> None:
        try:
            await self.process_update_or_drop(update, handler)
        finally:
            in_hand.discard(str(update.get("message_id")))

    async def poll_calls_forever(self, *, wait: float) -> None:
        """Long-polls the bot's calls (``GET /v1/bot-api/calls``) into ``self.calls``: first the
        whole list, then every change after the cursor."""
        assert self.calls is not None
        wait = min(max(wait, 0.0), CALL_POLL_MAX_WAIT)
        cursor = 0
        reconnect_delay = RECONNECT_INITIAL_DELAY
        while True:
            try:
                if not self.calls.started:
                    result = await self.client.calls(after=0, wait=0)
                    await self.calls.start(call_infos(result))
                else:
                    result = await self.client.calls(after=cursor, wait=wait)
                    for info in call_infos(result):
                        self.calls.apply(info)
                next_cursor = result.get("cursor")
                if type(next_cursor) is int:
                    cursor = max(cursor, next_cursor)
                reconnect_delay = RECONNECT_INITIAL_DELAY
            except asyncio.CancelledError:
                raise
            except Exception as error:
                log.warning(
                    "bot calls reconnecting in %gs after %s: %s",
                    reconnect_delay,
                    type(error).__name__,
                    error,
                )
                await asyncio.sleep(reconnect_delay)
                reconnect_delay = next_reconnect_delay(reconnect_delay)

    async def process_update_or_drop(self, update: dict[str, Any], handler: BotHandler) -> None:
        """Handles one update; one that fails is said and acknowledged. The broker returns a
        pending update on every poll until it is acknowledged, so left alone it would come back at
        once — a chat that heard nothing more after one failure."""
        try:
            await self.process_update(update, handler)
        except asyncio.CancelledError:
            raise
        except Exception as error:
            message_id = update.get("message_id")
            log.error(
                "update %s failed after %s: %s; acknowledged",
                message_id,
                type(error).__name__,
                error,
                exc_info=True,
            )
            if isinstance(message_id, str) and message_id:
                await self.client.ack([message_id])

    async def process_update(self, update: dict[str, Any], handler: BotHandler) -> None:
        message = self._message_from_update(update)
        if message is None:
            return
        message_id = message.envelope.message_id
        if message_id not in self.handled:
            try:
                await self.answer_update(message, handler)
            except Blocked as error:
                # docs/protocol.md "Blocking", "Frozen accounts": final. The message is acknowledged
                # and nothing is retried.
                log.info("reply to %s not sent: %s", message.sender_account_id, refusal_reason(error))
            self.handled.add(message_id)
            self.write_cursor(self._cursor)
        # Ack only after the reply is sent, so a crash mid-handle redelivers (at-least-once).
        await self.client.ack([message_id])

    async def answer_update(self, message: TaoBotMessage, handler: BotHandler) -> None:
        """Runs the handler on one update and sends what it answers."""
        reply = await handler(message)
        await self.deliver(message.sender_account_id, reply)

    async def deliver(
        self,
        recipient_account_id: str,
        reply: Any,
        *,
        push_behavior: str | None = None,
        **_: Any,
    ) -> SentMessage | None:
        """Sends one reply of any kind a handler returns to ``recipient_account_id``, with
        ``push_behavior`` as in ``TaoBotApp.deliver`` (None: by the reply's kind)."""
        check_push_behavior(push_behavior)
        if is_group_id(recipient_account_id):
            # docs/protocol.md "The group bot": the broker would read what is addressed to it.
            raise GroupUnavailable("a server-trusted bot is never in a group")
        if reply is None:
            return None
        if isinstance(reply, str):
            reply = message_plaintext(reply)
        if isinstance(reply, BannerUpdate):
            await self.client.set_banner(recipient_account_id, reply.plaintext)
            return None
        if isinstance(reply, StreamingReply):
            if reply.client_message_id is None:
                reply = replace(reply, client_message_id=str(uuid.uuid4()))
            await self.stream_reply(recipient_account_id, reply, push_behavior=push_behavior)
            return SentMessage(recipient_account_id, reply.client_message_id)
        if isinstance(reply, FileReply):
            reply = await file_reply_plaintext(self.client, recipient_account_id, reply)
        if not isinstance(reply, bytes):
            raise TypeError(f"cannot send a {type(reply).__name__}")
        plaintext, push_image_url = await prepare_outgoing_plaintext(reply)
        push_behavior, push_preview, push_image_url = reply_push_fields(
            plaintext, push_image_url, push_behavior
        )
        response = await self.client.send(
            recipient_account_id,
            plaintext,
            push_behavior=push_behavior,
            push_preview=push_preview,
            push_image_url=push_image_url,
        )
        message_id = response.get("message_id") if isinstance(response, dict) else None
        return SentMessage(
            recipient_account_id,
            plaintext_client_message_id(plaintext),
            message_id if isinstance(message_id, str) else None,
        )

    async def send_to(
        self, account_id: str, reply: Any, *, push_behavior: str | None = None
    ) -> SentMessage | None:
        """``bot.send``: ``reply`` to ``account_id`` at any time."""
        return await self.deliver(account_id, reply, push_behavior=push_behavior)

    async def download(self, attachment: Attachment) -> bytes:
        return await download_attachment(self.client, attachment)

    async def stream_reply(
        self,
        recipient_account_id: str,
        reply: StreamingReply,
        *,
        quiet: bool = False,
        origin: Mapping[str, Any] | None = None,
        push_behavior: str | None = None,
    ) -> None:
        async def send(
            plaintext: bytes,
            push_behavior: str,
            push_preview: str | None,
            push_image_url: str | None,
        ) -> None:
            await self.client.send(
                recipient_account_id,
                plaintext,
                push_behavior=push_behavior,
                push_preview=push_preview,
                push_image_url=push_image_url,
            )

        await drive_stream(send, reply, quiet=quiet, origin=origin, push_behavior=push_behavior)

    def _message_from_update(self, update: dict[str, Any]) -> TaoBotMessage | None:
        message_id = update.get("message_id")
        sender_account_id = update.get("sender_account_id")
        plaintext_b64 = update.get("plaintext_b64")
        if not (
            isinstance(message_id, str)
            and isinstance(sender_account_id, str)
            and isinstance(plaintext_b64, str)
        ):
            return None
        push_behavior = update.get("push_behavior")
        push_preview = update.get("push_preview")
        push_image_url = update.get("push_image_url")
        # The crypto fields are empty: the server already decrypted the payload. Everything the Chat
        # object needs (ids, sender, sent_at, plaintext) is carried on the synthetic envelope.
        envelope = MessageEnvelope(
            message_id=message_id,
            sender_account_id=sender_account_id,
            sender_device_id=str(update.get("sender_device_id") or ""),
            recipient_account_id=self.account_id,
            sent_at=int(update.get("sent_at") or 0),
            accepted_at_ms=int(update["accepted_at_ms"]) if update.get("accepted_at_ms") is not None else None,
            nonce="",
            ciphertext="",
            envelope_signature="",
            push_behavior=push_behavior if isinstance(push_behavior, str) else None,
            push_preview=push_preview if isinstance(push_preview, str) else None,
            push_image_url=push_image_url if isinstance(push_image_url, str) else None,
        )
        display_name = update.get("sender_display_name")
        return TaoBotMessage(
            envelope=envelope,
            plaintext=b64decode(plaintext_b64),
            sender_encryption_public_key="",
            sender_display_name=display_name if isinstance(display_name, str) else "",
            runtime=self,
        )


def envelope_signature_problem(
    envelope: MessageEnvelope,
    signing_public_key: object,
    key_chain: Sequence[KeyRotation] | None = None,
    *,
    from_history: bool = False,
    learned_at: Mapping[int, int] | None = None,
    now_ms: int | None = None,
) -> str | None:
    """Why ``envelope`` is not what its ``sender_account_id`` sent, or None when it is. The
    broker's signing key for that account must be the key the account id names (the id is the
    key's digest, docs/protocol.md "Identity") — or the account's ``key_chain`` must hold for it
    (docs/protocol.md "Key rotation") — and ``envelope_signature`` must verify under it over the
    canonical message, or under a retired key of the chain when the envelope was sent before that
    key was retired — and, unless it comes from history (``from_history``), the bot learned of the
    record that retired it (``learned_at``, by generation) less than 7 days before ``now_ms``
    (docs/protocol.md "Retired keys"). Sealing needs only the recipient's public key, so without
    this check anyone who can hand the bot an envelope — the broker above all — could sign nothing
    and still be read as any contact."""
    if not isinstance(signing_public_key, str) or not signing_public_key:
        return "the broker gives no signing key for its sender"
    if key_chain:
        if key_chain_problem(envelope.sender_account_id, key_chain, signing_public_key) is not None:
            return "the broker's key chain for its sender does not hold"
        verdict = envelope_key_verdict(
            envelope,
            envelope.sender_account_id,
            signing_public_key,
            key_chain,
            from_history=from_history,
            learned_at=learned_at or {},
            now_ms=_now_ms() if now_ms is None else now_ms,
        )
        if verdict in ("current", "retired"):
            return None
        if verdict == "retired_window_closed":
            return "a retired key, learned of more than 7 days ago"
        return "its signature does not verify under its sender's key"
    try:
        if account_id_from_signing_public_key(signing_public_key) != envelope.sender_account_id:
            return "the broker's signing key for its sender is not the key the account id names"
        ed25519.Ed25519PublicKey.from_public_bytes(b64decode(signing_public_key)).verify(
            b64decode(envelope.envelope_signature), canonical_message(envelope).encode("utf-8")
        )
    except (InvalidSignature, ValueError, TypeError):
        return "its signature does not verify under its sender's key"
    return None


def _now_ms() -> int:
    return now_ms()


def profile_plaintext(label: str, avatar_file: str | None, avatar_video_file: str | None = None) -> bytes:
    payload: dict[str, Any] = {
        "version": "v1",
        "kind": "tao-silence-iam",
        "display_name": label,
        "avatar": avatar_payload(avatar_file),
    }
    video = avatar_video_metadata(avatar_video_file)
    if video is not None:
        payload["avatar_video"] = video
    return json_bytes(payload)


def avatar_payload(avatar_file: str | None) -> dict[str, str] | None:
    if not avatar_file:
        return None

    path = Path(avatar_file)
    try:
        data = path.read_bytes()
    except OSError:
        return None
    if not data or len(data) > MAX_AVATAR_BYTES:
        return None

    mime_type = mimetypes.guess_type(path.name)[0] or "image/png"
    return {
        "kind": "image",
        "filename": path.name or "avatar.png",
        "mime_type": mime_type,
        "data": b64encode(data),
    }


def avatar_video_bytes(avatar_video_file: str | None) -> bytes | None:
    """The video avatar to publish (docs/protocol.md "Video avatars"): an MP4 of 1 byte to 4 MiB
    whose bytes 4..8 are its ``ftyp`` box — what the broker takes; None for anything else."""
    if not avatar_video_file:
        return None
    try:
        data = Path(avatar_video_file).read_bytes()
    except OSError:
        return None
    if not data or len(data) > MAX_AVATAR_VIDEO_BYTES or data[4:8] != b"ftyp":
        return None
    return data


def avatar_video_metadata(avatar_video_file: str | None) -> dict[str, Any] | None:
    """``avatar_video`` as account JSON and the IAM carry it: no bytes, only what names them."""
    data = avatar_video_bytes(avatar_video_file)
    if data is None:
        return None
    return {"mime_type": "video/mp4", "sha256": hashlib.sha256(data).hexdigest(), "size_bytes": len(data)}


async def sync_avatar_video(
    client: TaoBotClient, avatar_video_file: str | None, account: Mapping[str, Any]
) -> None:
    """Make the broker's video avatar the one in ``avatar_video_file`` (none: remove it), given the
    account as the profile PUT returned it. Uploads only when the digest differs, so a restart
    sends nothing. A broker without video avatars, or a failed upload, leaves the still alone."""
    data = avatar_video_bytes(avatar_video_file)
    current = account.get("avatar_video")
    current_sha = current.get("sha256") if isinstance(current, Mapping) else None
    try:
        if data is not None and current_sha != hashlib.sha256(data).hexdigest():
            await client.set_avatar_video(data)
        elif data is None and current_sha:
            await client.delete_avatar_video()
    except Exception as error:  # noqa: BLE001 — the still is published; the video can wait
        log.warning("bot avatar video not published: %s: %s", type(error).__name__, error)


def decode_plaintext(
    plaintext: bytes, sender_account_id: str = ""
) -> DecodedPlaintext | None:
    try:
        payload = json.loads(plaintext)
    except json.JSONDecodeError:
        return DecodedPlaintext(text=plaintext.decode("utf-8", errors="replace"))
    if not isinstance(payload, dict):
        return None
    kind = payload.get("kind")
    if kind == "tao-silence-file-grant":
        return file_grant_decoded(payload, sender_account_id)
    if payload.get("version") != "v1":
        return None
    if kind == "tao-silence-secret-request":
        return secret_request_decoded(payload)
    if kind == "tao-silence-secret-response":
        return secret_response_decoded(payload)
    if kind == "tao-silence-delete":
        return deletion_decoded(payload)
    if kind == "tao-silence-location":
        return location_update_decoded(payload)
    if kind != "tao-silence-message":
        return None
    text = payload.get("text")
    button = button_reply(payload.get("button"))
    thread_root_id = payload.get("thread_root_id")
    client_message_id = payload.get("client_message_id")
    return DecodedPlaintext(
        text=text if isinstance(text, str) else "",
        button=button,
        attachments=message_attachments(payload.get("attachments")),
        thread_root_id=thread_root_id
        if isinstance(thread_root_id, str) and thread_root_id
        else None,
        client_message_id=client_message_id
        if isinstance(client_message_id, str) and client_message_id
        else None,
        contact=contact_card(payload.get("contact")),
        location=message_location(payload.get("location")),
        call_record=call_record(payload.get("call")),
        in_call=in_call_id(payload.get("in_call")),
        call_summary=call_summary(payload.get("call_summary")),
        reply_to=reply_to_value(payload.get("reply_to")),
    )


def deletion_decoded(payload: dict[str, Any]) -> DecodedPlaintext | None:
    targets = payload.get("target_client_message_ids")
    if not isinstance(targets, list):
        return None
    deleted = tuple(dict.fromkeys(item for item in targets if isinstance(item, str) and item))
    if not deleted:
        return None
    # Dispatch keys on ``deleted``, so a tombstone never reaches @bot.message as an empty text.
    return DecodedPlaintext(text="", deleted=deleted)


def location_update_decoded(payload: dict[str, Any]) -> DecodedPlaintext | None:
    """A ``tao-silence-location`` update, or None when it is not one a receiver can apply: no
    target, a state other than ``update`` and ``stopped``, an ``update`` without a valid point or a
    ``seq``. Dispatch keys on ``location_update``, so it never reaches @bot.message."""
    target = payload.get("target_client_message_id")
    state = payload.get("state")
    if not isinstance(target, str) or not target or state not in ("update", "stopped"):
        return None
    seq = payload.get("seq")
    seq = seq if isinstance(seq, int) and not isinstance(seq, bool) and seq >= 0 else None
    location = message_location(payload.get("location"))
    if state == "update" and (location is None or seq is None):
        return None
    if location is not None and location.live_until_ms is not None:
        location = replace(location, live_until_ms=None)
    update = LocationUpdate(
        target_message_id=target, seq=seq if seq is not None else 0, state=state, location=location
    )
    return DecodedPlaintext(text="", location_update=update)


def contact_card(value: Any) -> ContactCard | None:
    if not isinstance(value, dict):
        return None
    account_id = value.get("account_id")
    signing_public_key = value.get("signing_public_key")
    encryption_public_key = value.get("encryption_public_key")
    if not (
        isinstance(account_id, str)
        and account_id
        and isinstance(signing_public_key, str)
        and signing_public_key
        and isinstance(encryption_public_key, str)
        and encryption_public_key
    ):
        return None
    display_name = value.get("display_name")
    kind = value.get("kind")
    return ContactCard(
        account_id=account_id,
        display_name=display_name if isinstance(display_name, str) else "",
        kind=kind if kind in ("person", "bot") else None,
        signing_public_key=signing_public_key,
        encryption_public_key=encryption_public_key,
    )


def message_location(value: Any) -> Location | None:
    """The ``location`` object of a message, or None: a missing, non-numeric or out-of-range
    coordinate means no location at all. An optional field that is not valid reads as absent."""
    if not isinstance(value, dict):
        return None
    latitude = _finite_number(value.get("latitude"))
    longitude = _finite_number(value.get("longitude"))
    if (
        latitude is None
        or longitude is None
        or not -90 <= latitude <= 90
        or not -180 <= longitude <= 180
    ):
        return None
    accuracy_m = _finite_number(value.get("accuracy_m"))
    captured_at = _finite_number(value.get("captured_at"))
    captured_at_ms = int(captured_at) if captured_at is not None and captured_at >= 0 else None
    heading = _finite_number(value.get("heading_deg"))
    speed = _finite_number(value.get("speed_mps"))
    stationary = value.get("stationary")
    return Location(
        latitude=latitude,
        longitude=longitude,
        accuracy_m=accuracy_m if accuracy_m is not None and accuracy_m >= 0 else None,
        captured_at_ms=captured_at_ms,
        title=_location_text(value.get("title")),
        address=_location_text(value.get("address")),
        heading_deg=heading if heading is not None and 0 <= heading < 360 else None,
        speed_mps=speed if speed is not None and speed >= 0 else None,
        stationary=stationary if isinstance(stationary, bool) else None,
        live_until_ms=_live_until(value.get("live"), captured_at_ms),
    )


def _live_until(value: Any, captured_at_ms: int | None) -> int | None:
    """``live.until`` of a live location's start, never more than 24 hours after its capture (or
    after now, without one); None for anything that is not ``{"until": <number>}``."""
    if not isinstance(value, dict) or (until := _finite_number(value.get("until"))) is None:
        return None
    started = captured_at_ms if captured_at_ms is not None else _now_ms()
    return int(min(until, started + LIVE_LOCATION_MAX_MS))


def _finite_number(value: Any) -> float | None:
    # JSON true/false parse as bool, which Python counts as an int: not a coordinate.
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return None
    number = float(value)
    return number if math.isfinite(number) else None


def _location_text(value: Any) -> str | None:
    if not isinstance(value, str) or not (text := value.strip()):
        return None
    return text[:LOCATION_TEXT_MAX_CHARS]


def is_file_grant_plaintext(plaintext: bytes) -> bool:
    try:
        payload = json.loads(plaintext)
        return (
            isinstance(payload, dict)
            and payload.get("kind") == "tao-silence-file-grant"
        )
    except (ValueError, UnicodeDecodeError):
        return False


def file_grant_decoded(
    payload: dict[str, Any], sender_account_id: str
) -> DecodedPlaintext | None:
    try:
        item = payload["attachment"]
        if not (
            payload.get("version") == "v1"
            and payload.get("quiet") is True
            and payload.get("source") == "saved"
            and isinstance(payload.get("source_message_id"), str)
            and payload["source_message_id"]
            and type(payload.get("saved_at")) is int
            and payload["saved_at"] >= 0
            and isinstance(item, dict)
            and item.get("kind") in ("image", "audio", "video", "file")
            and isinstance(item.get("filename"), str)
            and isinstance(item.get("mime_type"), str)
            and item.get("data") == ""
            and isinstance(item.get("blob"), dict)
        ):
            raise ValueError("invalid grant shape")
        # Attachment parsing validates the blob but never fetches bytes.
        attachment = message_attachments([item])[0]
        return DecodedPlaintext(
            text="",
            file_grant=FileGrant(
                sender_account_id,
                attachment,
                payload["source"],
                payload["source_message_id"],
                payload["saved_at"],
            ),
        )
    except (KeyError, TypeError, ValueError, IndexError):
        logging.getLogger(__name__).warning("Dropping malformed tao-silence-file-grant")
        return None


def message_text(plaintext: bytes) -> str | None:
    decoded = decode_plaintext(plaintext)
    return decoded.text if decoded is not None and not decoded.deleted else None


def button_reply(value: Any) -> ButtonReply | None:
    if not isinstance(value, dict):
        return None
    title = value.get("title")
    chat_text = value.get("chat_text")
    message_text_value = value.get("message_text")
    if (
        not isinstance(title, str)
        or not isinstance(chat_text, str)
        or not isinstance(message_text_value, str)
    ):
        return None
    if not title or not message_text_value:
        return None
    return ButtonReply(
        title=title, chat_text=chat_text, message_text=message_text_value
    )


def secret_request_decoded(payload: dict[str, Any]) -> DecodedPlaintext | None:
    request_id = payload.get("request_id")
    prompt = payload.get("prompt")
    if not isinstance(request_id, str) or not request_id:
        return None
    if not isinstance(prompt, str) or not prompt:
        return None
    placeholder = payload.get("placeholder")
    client_message_id = payload.get("client_message_id")
    return DecodedPlaintext(
        # The prompt doubles as the visible text so a bot without a @bot.secret_request
        # handler sees the request as a normal message it can answer.
        text=prompt,
        secret_request=SecretRequest(
            request_id=request_id,
            prompt=prompt,
            placeholder=placeholder
            if isinstance(placeholder, str) and placeholder
            else None,
        ),
        client_message_id=client_message_id
        if isinstance(client_message_id, str) and client_message_id
        else None,
    )


def secret_response_decoded(payload: dict[str, Any]) -> DecodedPlaintext | None:
    request_id = payload.get("request_id")
    text = payload.get("text")
    if not isinstance(request_id, str) or not request_id:
        return None
    if not isinstance(text, str):
        return None
    return DecodedPlaintext(
        # The secret stays out of the generic text field so it can never leak into a
        # chat timeline or a fallback @bot.message handler.
        text="",
        secret_response=SecretResponse(request_id=request_id, text=text),
    )


def message_attachments(value: Any) -> tuple[Attachment, ...]:
    if not isinstance(value, list):
        return ()

    attachments: list[Attachment] = []
    for item in value:
        if not isinstance(item, dict):
            continue
        kind = item.get("kind")
        filename = item.get("filename")
        mime_type = item.get("mime_type")
        document_type = item.get("document_type")
        description = item.get("description")
        data = item.get("data")
        if (
            not isinstance(kind, str)
            or not isinstance(filename, str)
            or not isinstance(mime_type, str)
        ):
            continue
        attachments.append(
            Attachment(
                kind=kind,
                filename=filename,
                mime_type=mime_type,
                document_type=document_type
                if isinstance(document_type, str) and document_type
                else None,
                data=b64decode(data) if isinstance(data, str) and not isinstance(item.get("blob"), dict) else None,
                blob=FileBlob.from_payload(item["blob"]) if isinstance(item.get("blob"), dict) else None,
                description=description
                if isinstance(description, str) and description
                else None,
                poster=_poster_bytes(item.get("poster")),
                duration_ms=_positive_int(item.get("duration_ms")),
                width=_positive_int(item.get("width")),
                height=_positive_int(item.get("height")),
            )
        )
    return tuple(attachments)


def _poster_bytes(value: Any) -> bytes | None:
    if not isinstance(value, dict) or not isinstance(value.get("data"), str):
        return None
    try:
        return b64decode(value["data"]) or None
    except (ValueError, TypeError):
        return None


def _positive_int(value: Any) -> int | None:
    return value if type(value) is int and value > 0 else None


def message_plaintext(
    text: str,
    *,
    thread_root_id: str | None = None,
    client_message_id: str | None = None,
    streaming: bool = False,
    quiet: bool = False,
    origin: Mapping[str, Any] | None = None,
    mini_app_action: Mapping[str, Any] | None = None,
    in_call: str | None = None,
    call_summary: CallSummary | None = None,
    reply_to: ReplyTo | None = None,
) -> bytes:
    return message_plaintext_with_attachments(
        text,
        (),
        reply_to=reply_to,
        thread_root_id=thread_root_id,
        client_message_id=client_message_id,
        streaming=streaming,
        quiet=quiet,
        origin=origin,
        mini_app_action=mini_app_action,
        in_call=in_call,
        call_summary=call_summary,
    )


def compact_push_preview(text: str, *, limit: int = 180) -> str | None:
    compact = " ".join(text.split())
    if not compact:
        return None
    if len(compact) <= limit:
        return compact
    return f"{compact[: limit - 3]}..."


def push_preview_from_plaintext(plaintext: bytes) -> str | None:
    try:
        decoded = plaintext.decode("utf-8")
    except UnicodeDecodeError:
        return None

    try:
        payload = json.loads(decoded)
    except json.JSONDecodeError:
        return compact_push_preview(decoded)

    if not isinstance(payload, dict):
        return compact_push_preview(decoded)

    kind = payload.get("kind")
    # These kinds must be checked before the generic "text" handling: a secret response
    # carries the secret itself in "text", and it must never reach a push notification.
    if kind == "tao-silence-secret-response":
        return SECRET_RESPONSE_PUSH_PREVIEW
    if kind == "tao-silence-secret-request":
        prompt = payload.get("prompt")
        if isinstance(prompt, str):
            return compact_push_preview(prompt)
        return None
    if kind == "tao-silence-message" and (card := contact_card(payload.get("contact"))):
        return compact_push_preview(f"Contact: {contact_name(card)}")
    # A location's text is its coordinates, and a push preview never carries them.
    if kind == "tao-silence-message" and isinstance(payload.get("location"), dict):
        place = message_location(payload["location"])
        if place is not None and place.live_until_ms is not None:
            return f"📍 {LIVE_LOCATION_PUSH_PREVIEW}"
        return compact_push_preview(
            f"📍 {place.title if place is not None and place.title else LOCATION_PUSH_PREVIEW}"
        )

    text = payload.get("text")
    if isinstance(text, str):
        if preview := compact_push_preview(text):
            return preview

    attachments = payload.get("attachments")
    if isinstance(attachments, list) and attachments:
        first = attachments[0]
        if isinstance(first, dict):
            match first.get("kind"):
                case "image":
                    return "Image"
                case "audio":
                    return "Audio"
                case "video":
                    return "Video"
                case _:
                    return "File"

    return None


def plaintext_is_quiet(plaintext: bytes) -> bool:
    payload = message_payload_object(plaintext)
    return payload is not None and payload.get("quiet") is True


# The values of ``push_behavior`` (docs/protocol.md "Messages"): the hint a sender may give; None
# leaves the field out, which the broker reads as ``notify``.
PUSH_BEHAVIORS = ("notify", "suppress")

# Plaintext kinds that never announce themselves (docs/protocol.md "Messages", ``push_behavior``):
# they change a chat without being a message in it, and a notifying one would alert as "New
# message" and open the sender's push window for nothing.
SILENT_KINDS = frozenset(
    {
        "tao-silence-reaction",
        "tao-silence-edit",
        "tao-silence-read",
        "tao-silence-delete",
        "tao-silence-iam",
        "tao-silence-file-grant",
        "tao-silence-location",
    }
)


def check_push_behavior(push_behavior: str | None) -> str | None:
    """``push_behavior`` as given, once it is one the protocol defines (or None)."""
    if push_behavior is not None and push_behavior not in PUSH_BEHAVIORS:
        raise ValueError(
            f"push_behavior is 'notify', 'suppress' or None, not {push_behavior!r}"
        )
    return push_behavior


def default_push_behavior(plaintext: bytes) -> str | None:
    """The push hint a reply goes with when the sender names none: ``"suppress"`` for a reaction,
    an edit, a read receipt, a deletion, a profile update or a file-key grant (SILENT_KINDS), for a
    stream's anchor and its deltas (only its ``done`` announces it) and for a ``quiet`` message (the
    person saw it elsewhere already); None — the broker's normal push — for everything else."""
    try:
        payload = json.loads(plaintext)
    except (UnicodeDecodeError, json.JSONDecodeError):
        return None
    if not isinstance(payload, dict):
        return None
    kind = payload.get("kind")
    if kind in SILENT_KINDS:
        return "suppress"
    if kind == "tao-silence-stream" and payload.get("state") != "done":
        return "suppress"
    if kind == "tao-silence-message" and (
        payload.get("quiet") is True or payload.get("streaming") is True
    ):
        return "suppress"
    return None


def reply_push_fields(
    plaintext: bytes, push_image_url: str | None, push_behavior: str | None = None
) -> tuple[str | None, str | None, str | None]:
    """``(push_behavior, push_preview, push_image_url)`` for a one-shot reply. ``push_behavior`` is
    the sender's hint; None takes the one the plaintext's kind calls for
    (``default_push_behavior``). A suppressed reply hands the push path nothing — no preview, no
    image."""
    behavior = check_push_behavior(push_behavior) or default_push_behavior(plaintext)
    if behavior == "suppress":
        return "suppress", None, None
    return behavior, push_preview_from_plaintext(plaintext), push_image_url


async def prepare_outgoing_plaintext(plaintext: bytes) -> tuple[bytes, str | None]:
    """Every image the reply's text links (up to MAX_INLINE_IMAGES) becomes an attachment of it, in
    order; the first one with an ``https://`` address is what a push shows (the broker takes no
    other, docs/protocol.md "Messages"). One that cannot be fetched stays a link."""
    image_urls = inline_image_urls(plaintext)
    if not image_urls:
        return plaintext, None
    for image_url in image_urls:
        try:
            attachment = await fetch_image_attachment(image_url)
        except Exception as error:
            log.warning("inline image fetch failed for %s: %s", image_url, error)
            continue
        plaintext = inline_image_attachment(plaintext, image_url, attachment)
    push_image_url = next(
        (url for url in image_urls if url.lower().startswith("https://")), None
    )
    return plaintext, push_image_url


def inline_image_urls(plaintext: bytes) -> list[str]:
    """The images a reply's text links — markdown images first, then bare image URLs — at most
    MAX_INLINE_IMAGES; none when the message carries an image already."""
    payload = message_payload_object(plaintext)
    if payload is None or has_image_attachment(payload):
        return []
    text = payload.get("text")
    if not isinstance(text, str):
        return []
    found = [match.group(2) for match in MARKDOWN_IMAGE_RE.finditer(text)]
    for match in URL_RE.finditer(text):
        url = match.group(0).rstrip(".,;:")
        if looks_like_image_url(url):
            found.append(url)
    return list(dict.fromkeys(found))[:MAX_INLINE_IMAGES]


def first_inline_image_url(plaintext: bytes) -> str | None:
    found = inline_image_urls(plaintext)
    return found[0] if found else None


def inline_image_attachment(
    plaintext: bytes, image_url: str, attachment: Attachment
) -> bytes:
    payload = message_payload_object(plaintext)
    if payload is None:
        return plaintext
    text = payload.get("text")
    if isinstance(text, str):
        payload["text"] = text_without_inline_image_url(text, image_url)
    attachments = payload.get("attachments")
    if not isinstance(attachments, list):
        attachments = []
    attachments.append(attachment_payload(attachment))
    payload["attachments"] = attachments
    return json_bytes(payload)


def message_payload_object(plaintext: bytes) -> dict[str, Any] | None:
    try:
        decoded = plaintext.decode("utf-8")
        payload = json.loads(decoded)
    except (UnicodeDecodeError, json.JSONDecodeError):
        return None
    if not isinstance(payload, dict):
        return None
    if payload.get("version") != "v1" or payload.get("kind") != "tao-silence-message":
        return None
    return payload


def has_image_attachment(payload: dict[str, Any]) -> bool:
    attachments = payload.get("attachments")
    if not isinstance(attachments, list):
        return False
    return any(
        isinstance(attachment, dict) and attachment.get("kind") == "image"
        for attachment in attachments
    )


def text_without_inline_image_url(text: str, image_url: str) -> str:
    def replace_markdown(match: re.Match[str]) -> str:
        alt_text = " ".join(match.group(1).split())
        return alt_text if match.group(2) == image_url else match.group(0)

    without_markdown = MARKDOWN_IMAGE_RE.sub(replace_markdown, text)
    without_bare_url = without_markdown.replace(image_url, "")
    return "\n".join(line.rstrip() for line in without_bare_url.splitlines()).strip()


def looks_like_image_url(url: str) -> bool:
    path = urllib.parse.urlparse(url).path.lower()
    return path.endswith((".png", ".jpg", ".jpeg", ".gif", ".webp", ".heic"))


async def fetch_image_attachment(url: str) -> Attachment:
    return await asyncio.to_thread(blocking_fetch_image_attachment, url)


def public_http_url_problem(url: str) -> str | None:
    """Why ``url`` is not one this bot fetches, or None: it must be http(s), without credentials,
    with a host whose every address is public. A bot relays what people write, so a link in a
    reply must not make it reach the machine it runs on or the network around it — a local broker,
    a router, a cloud metadata service."""
    try:
        parts = urllib.parse.urlsplit(url)
    except ValueError as error:
        return f"the URL does not parse ({error})"
    if parts.scheme not in ("http", "https"):
        return "only http(s) URLs are fetched"
    if parts.username is not None or parts.password is not None:
        return "the URL carries credentials"
    host = parts.hostname
    if not host:
        return "the URL has no host"
    try:
        port = parts.port or (443 if parts.scheme == "https" else 80)
        infos = socket.getaddrinfo(host, port, proto=socket.IPPROTO_TCP)
    except (OSError, ValueError) as error:
        return f"the host does not resolve ({error})"
    for info in infos:
        address = ipaddress.ip_address(info[4][0])
        if isinstance(address, ipaddress.IPv6Address) and address.ipv4_mapped is not None:
            address = address.ipv4_mapped
        if not address.is_global:
            return f"the host resolves to a non-public address ({address})"
    return None


class _PublicRedirectHandler(urllib.request.HTTPRedirectHandler):
    """Follows a redirect only to another public http(s) URL: a public image URL must not lead
    the fetch somewhere `public_http_url_problem` would have refused."""

    def redirect_request(  # type: ignore[override]
        self,
        req: urllib.request.Request,
        fp: Any,
        code: int,
        msg: str,
        headers: Any,
        newurl: str,
    ) -> urllib.request.Request | None:
        problem = public_http_url_problem(newurl)
        if problem is not None:
            raise urllib.error.HTTPError(newurl, code, f"redirect refused: {problem}", headers, fp)
        return super().redirect_request(req, fp, code, msg, headers, newurl)


_image_opener = urllib.request.build_opener(_PublicRedirectHandler)


def blocking_fetch_image_attachment(url: str) -> Attachment:
    problem = public_http_url_problem(url)
    if problem is not None:
        raise RuntimeError(f"not fetched: {problem}")
    request = urllib.request.Request(url, headers={"user-agent": "TaoSilenceBot/1.0"})
    try:
        with _image_opener.open(request, timeout=30) as response:
            mime_type = response.headers.get_content_type()
            data = response.read(MAX_INLINE_IMAGE_BYTES + 1)
    except urllib.error.HTTPError as error:
        detail = error.read().decode("utf-8", errors="replace")
        raise RuntimeError(f"HTTP {error.code}: {detail}") from error
    if len(data) > MAX_INLINE_IMAGE_BYTES:
        raise RuntimeError("image is too large")
    if not mime_type.startswith("image/"):
        raise RuntimeError(f"URL did not return an image: {mime_type}")
    filename = image_filename_from_url(url, mime_type)
    return Attachment(kind="image", filename=filename, mime_type=mime_type, data=data)


def image_filename_from_url(url: str, mime_type: str) -> str:
    parsed = urllib.parse.urlparse(url)
    name = Path(urllib.parse.unquote(parsed.path)).name
    if name and "." in name:
        return name
    extension = mimetypes.guess_extension(mime_type) or ".img"
    return f"generated-image{extension}"


def attachment_payload(attachment: Attachment) -> dict[str, Any]:
    payload: dict[str, Any] = {
        "kind": attachment.kind,
        "filename": attachment.filename,
        "mime_type": attachment.mime_type,
        "data": "" if attachment.blob is not None else b64encode(attachment.data or b""),
    }
    if attachment.blob is not None:
        payload["blob"] = attachment.blob.as_payload()
    if attachment.document_type is not None:
        payload["document_type"] = attachment.document_type
    if attachment.description is not None:
        payload["description"] = attachment.description
    if attachment.poster:
        payload["poster"] = {"mime_type": "image/jpeg", "data": b64encode(attachment.poster)}
    for name in ("duration_ms", "width", "height"):
        value = getattr(attachment, name)
        if value is not None:
            payload[name] = value
    return payload


def message_plaintext_with_attachments(
    text: str,
    attachments: tuple[Attachment, ...],
    *,
    thread_root_id: str | None = None,
    client_message_id: str | None = None,
    streaming: bool = False,
    quiet: bool = False,
    origin: Mapping[str, Any] | None = None,
    mini_app_action: Mapping[str, Any] | None = None,
    in_call: str | None = None,
    call_summary: CallSummary | None = None,
    reply_to: ReplyTo | None = None,
) -> bytes:
    """A ``tao-silence-message``; ``reply_to`` quotes an earlier message (docs/protocol.md "Replies").
    ``quiet`` marks a message the person already saw elsewhere (no
    unread, no alert, no audio autoplay — send it with ``push_behavior="suppress"``); ``origin``
    (``{"surface": "browser", "label": "Chrome · macOS"}``) says where it was written. Both are
    omitted by default. ``in_call`` (a call id) sends the message into a call that is on, to be
    shown on the call screen; ``call_summary`` makes it the summary of a call that ended
    (docs/protocol.md "Messages in a call"). Send either with ``push_behavior="suppress"``."""
    return json_bytes(
        _message_payload(
            text,
            attachments,
            thread_root_id=thread_root_id,
            client_message_id=client_message_id,
            streaming=streaming,
            quiet=quiet,
            origin=origin,
            mini_app_action=mini_app_action,
            in_call=in_call,
            call_summary=call_summary,
            reply_to=reply_to,
        )
    )


def delegated_sync_plaintext(
    text: str,
    *,
    chat_account_id: str,
    thread_root_id: str | None = None,
    client_message_id: str | None = None,
    origin: Mapping[str, Any] | None = None,
    attachments: Sequence[Attachment] = (),
) -> bytes:
    """Plaintext for a delegated self-sync (``AccountKeys.delegated_sync_envelope``): the person's
    own message, written on another surface, placed into their chat with ``chat_account_id`` — this
    bot's own account, the only chat a delegate may write into. Mints a ``client_message_id`` when
    none is given."""
    payload = _message_payload(
        text,
        attachments,
        thread_root_id=thread_root_id,
        client_message_id=client_message_id or str(uuid.uuid4()),
        origin=origin,
    )
    payload["sync_recipient_account_id"] = chat_account_id
    return json_bytes(payload)


def _message_payload(
    text: str,
    attachments: Sequence[Attachment],
    *,
    thread_root_id: str | None = None,
    client_message_id: str | None = None,
    streaming: bool = False,
    quiet: bool = False,
    origin: Mapping[str, Any] | None = None,
    mini_app_action: Mapping[str, Any] | None = None,
    in_call: str | None = None,
    call_summary: CallSummary | None = None,
    reply_to: ReplyTo | None = None,
) -> dict[str, Any]:
    if in_call is not None and call_summary is not None:
        raise ValueError("a message is either in a call or the summary of one, not both")
    payload: dict[str, Any] = {
        "version": "v1",
        "kind": "tao-silence-message",
        "text": text,
        "attachments": [attachment_payload(attachment) for attachment in attachments],
        "thread_root_id": thread_root_id,
    }
    if client_message_id is not None:
        payload["client_message_id"] = client_message_id
    if reply_to is not None:
        payload["reply_to"] = reply_to.payload()
    if streaming:
        payload["streaming"] = True
    if quiet:
        payload["quiet"] = True
    if origin is not None:
        payload["origin"] = dict(origin)
    if mini_app_action is not None:
        action_type = mini_app_action.get("type")
        title = mini_app_action.get("title")
        instance_id = mini_app_action.get("instance_id")
        if (
            action_type != "mini_app"
            or not isinstance(title, str)
            or not title.strip()
            or len(title) > 120
            or not isinstance(instance_id, str)
            or not re.fullmatch(r"[A-Za-z0-9_-]{8,128}", instance_id)
        ):
            raise ValueError("mini_app_action must contain type=mini_app, a title, and a valid instance_id")
        payload["mini_app_action"] = {
            "type": "mini_app",
            "title": title.strip(),
            "instance_id": instance_id,
        }
    if in_call is not None:
        if not isinstance(in_call, str) or not in_call:
            raise ValueError("in_call is the id of the call")
        payload["in_call"] = {"call_id": in_call}
    if call_summary is not None:
        payload["call_summary"] = call_summary_payload(call_summary)
    return payload


def contact_payload(card: ContactCard) -> dict[str, Any]:
    payload: dict[str, Any] = {
        "account_id": card.account_id,
        "display_name": card.display_name,
        "signing_public_key": card.signing_public_key,
        "encryption_public_key": card.encryption_public_key,
    }
    if card.kind is not None:
        payload["kind"] = card.kind
    return payload


def contact_name(card: ContactCard) -> str:
    """The name a card shows: the sender's, else the short account id."""
    if name := card.display_name.strip():
        return name
    account_id = card.account_id
    return account_id if len(account_id) <= 12 else f"{account_id[:6]}...{account_id[-6:]}"


def contact_plaintext(
    card: ContactCard,
    *,
    text: str = "",
    client_message_id: str | None = None,
    thread_root_id: str | None = None,
) -> bytes:
    """A contact card (docs/protocol.md "Contact Cards"): a ``tao-silence-message`` with a
    ``contact`` object and an optional ``text`` comment. Mints a ``client_message_id`` when none is
    given. Its push preview reads "Contact: <name>"."""
    payload = _message_payload(
        text,
        (),
        thread_root_id=thread_root_id,
        client_message_id=client_message_id or str(uuid.uuid4()),
    )
    payload["contact"] = contact_payload(card)
    return json_bytes(payload)


def location_plaintext(
    latitude: float,
    longitude: float,
    *,
    accuracy_m: float | None = None,
    title: str | None = None,
    address: str | None = None,
    thread_root_id: str | None = None,
    client_message_id: str | None = None,
) -> bytes:
    """A location (docs/protocol.md "Locations"): a ``tao-silence-message`` with a ``location``
    object — a point, or a named place with ``title`` and ``address``. Coordinates are rounded to
    five decimals; ``text`` is the fallback line older clients show and bots read
    (``📍 lat, lon (±N m)``, then the title and the address on lines of their own). Mints a
    ``client_message_id`` when none is given. Its push preview reads "📍 <title>" or "📍 Location".
    Raises ``ValueError`` for a coordinate out of range, a negative accuracy or a title or address
    longer than 200 characters."""
    latitude = _location_coordinate("latitude", latitude, 90)
    longitude = _location_coordinate("longitude", longitude, 180)
    location: dict[str, Any] = {"latitude": latitude, "longitude": longitude}
    lines = [f"📍 {latitude:.{LOCATION_DECIMALS}f}, {longitude:.{LOCATION_DECIMALS}f}"]
    if accuracy_m is not None:
        accuracy = _finite_number(accuracy_m)
        if accuracy is None or accuracy < 0:
            raise ValueError("accuracy_m must be a number of metres, at least 0")
        location["accuracy_m"] = accuracy_m
        lines[0] += f" (±{round(accuracy)} m)"
    for name, value in (("title", title), ("address", address)):
        if value is None or not (text := value.strip()):
            continue
        if len(text) > LOCATION_TEXT_MAX_CHARS:
            raise ValueError(f"{name} holds at most {LOCATION_TEXT_MAX_CHARS} characters")
        location[name] = text
        lines.append(text)
    payload = _message_payload(
        "\n".join(lines),
        (),
        thread_root_id=thread_root_id,
        client_message_id=client_message_id or str(uuid.uuid4()),
    )
    payload["location"] = location
    return json_bytes(payload)


def _location_coordinate(name: str, value: float, limit: int) -> float:
    number = _finite_number(value)
    if number is None or not -limit <= number <= limit:
        raise ValueError(f"{name} must be a number from {-limit} to {limit}")
    # Adding 0.0 turns a rounded -0.0 into 0.0, so the text never reads "-0.00000".
    return round(number, LOCATION_DECIMALS) + 0.0


def delete_plaintext(
    target_client_message_ids: Sequence[str],
    *,
    chat: str | None = None,
    sync_recipient_account_id: str | None = None,
) -> bytes:
    """A ``tao-silence-delete`` tombstone (docs/protocol.md "Deleting Messages"): every device of
    both sides removes the named messages — each by its ``client_message_id``, or the transport id of
    one that has none. ``chat`` is ``"we"`` only in We, ``sync_recipient_account_id`` only on a
    self-sync copy. Send it with ``push_behavior="suppress"``; it carries no deletion keys."""
    if isinstance(target_client_message_ids, str):
        raise TypeError("target_client_message_ids must be a sequence of ids, not a string")
    targets = list(dict.fromkeys(target_client_message_ids))
    if not 1 <= len(targets) <= MAX_DELETE_IDS:
        raise ValueError(f"a tombstone names 1 to {MAX_DELETE_IDS} messages")
    payload: dict[str, Any] = {
        "version": "v1",
        "kind": "tao-silence-delete",
        "target_client_message_ids": targets,
        "deleted_at": time.time_ns() // 1_000_000,
    }
    if chat is not None:
        payload["chat"] = chat
    if sync_recipient_account_id is not None:
        payload["sync_recipient_account_id"] = sync_recipient_account_id
    return json_bytes(payload)


def stream_delta_plaintext(
    target_client_message_id: str,
    delta: str,
    *,
    thread_root_id: str | None = None,
    seq: int | None = None,
) -> bytes:
    """One ``append`` of a stream. ``seq`` numbers the deltas of one stream from 1 (docs/protocol.md
    "Reactions, Edits, Read Receipts, and Streaming"): a receiver applies them in that order,
    drops one it already has, and waits for a missing one."""
    payload: dict[str, Any] = {
        "version": "v1",
        "kind": "tao-silence-stream",
        "target_client_message_id": target_client_message_id,
        "delta": delta,
        "state": "append",
        "thread_root_id": thread_root_id,
    }
    if seq is not None:
        payload["seq"] = seq
    return json_bytes(payload)


def stream_done_plaintext(
    target_client_message_id: str,
    text: str,
    *,
    thread_root_id: str | None = None,
) -> bytes:
    return json_bytes(
        {
            "version": "v1",
            "kind": "tao-silence-stream",
            "target_client_message_id": target_client_message_id,
            "state": "done",
            "text": text,
            "thread_root_id": thread_root_id,
        }
    )


def reaction_plaintext(
    target_client_message_id: str,
    emoji: str,
    *,
    action: str = "add",
    thread_root_id: str | None = None,
) -> bytes:
    return json_bytes(
        {
            "version": "v1",
            "kind": "tao-silence-reaction",
            "target_client_message_id": target_client_message_id,
            "emoji": emoji,
            "action": action,
            "reacted_at": time.time_ns() // 1_000_000,
            "thread_root_id": thread_root_id,
        }
    )


def edit_plaintext(
    target_client_message_id: str,
    text: str,
    *,
    edited_at: int | None = None,
) -> bytes:
    return json_bytes(
        {
            "version": "v1",
            "kind": "tao-silence-edit",
            "target_client_message_id": target_client_message_id,
            "text": text,
            "edited_at": time.time_ns() // 1_000_000 if edited_at is None else timestamp_ms(edited_at),
        }
    )


def read_plaintext(
    client_message_ids: list[str],
    *,
    read_at: int | None = None,
) -> bytes:
    return json_bytes(
        {
            "version": "v1",
            "kind": "tao-silence-read",
            "client_message_ids": list(client_message_ids),
            "read_at": time.time_ns() // 1_000_000 if read_at is None else timestamp_ms(read_at),
        }
    )


def secret_request_plaintext(
    prompt: str,
    placeholder: str | None = None,
    *,
    request_id: str | None = None,
    client_message_id: str | None = None,
) -> bytes:
    """A ``tao-silence-secret-request``: renders as a normal chat bubble with a button that
    opens a secret input. Senders self-sync it like a normal message."""
    payload: dict[str, Any] = {
        "version": "v1",
        "kind": "tao-silence-secret-request",
        "request_id": request_id or str(uuid.uuid4()),
        "client_message_id": client_message_id or str(uuid.uuid4()),
        "prompt": prompt,
    }
    if placeholder is not None:
        payload["placeholder"] = placeholder
    return json_bytes(payload)


def secret_response_plaintext(request_id: str, text: str) -> bytes:
    """A ``tao-silence-secret-response``: the peer's secret, addressed only to the requester.
    Clients never render it in the timeline and never self-sync it; the push preview is
    the neutral SECRET_RESPONSE_PUSH_PREVIEW (see push_preview_from_plaintext)."""
    return json_bytes(
        {
            "version": "v1",
            "kind": "tao-silence-secret-response",
            "request_id": request_id,
            "text": text,
        }
    )


class Chat:
    def __init__(
        self,
        message: TaoBotMessage,
        decoded: DecodedPlaintext,
        *,
        calls: CallManager | None = None,
        runtime: Any = None,
    ) -> None:
        self.message = message
        self.text = decoded.text
        self.button = decoded.button
        self.attachments = decoded.attachments
        self.thread_root_id = decoded.thread_root_id
        self.client_message_id = decoded.client_message_id
        self.secret_request = decoded.secret_request
        self.secret_response = decoded.secret_response
        self.contact = decoded.contact
        self.location = decoded.location
        self.location_update = decoded.location_update
        self.deleted = decoded.deleted
        self.call_record = decoded.call_record
        # The call the message was sent into while it was on, and a bot's summary of a call.
        self.in_call = decoded.in_call
        self.call_summary = decoded.call_summary
        # The earlier message this one quotes — its id, author and a snapshot of its text — or None.
        self.reply_to = decoded.reply_to
        self.account_id = message.sender_account_id
        self.sender_display_name = message.sender_display_name
        self.raw = message.plaintext
        self._calls = calls
        # What sends and downloads for this chat: the runtime that received the message.
        self._runtime = runtime if runtime is not None else message.runtime
        # docs/python-bot-library.md "Groups": in a group, ``chat_id`` is the group's id and
        # ``group`` the group as the bot checked it; ``account_id`` stays the author. Replies go
        # into the group. ``history`` is the context the message brought (§7.1).
        self.chat_id = message.chat_id
        self.group = message.group
        self.addressed_to = message.addressed_to
        self.addressed_to_me = message.addressed_to_me
        group = message.group
        self.history = tuple(
            HistoryMessage(
                client_message_id=entry.client_message_id,
                author_account_id=entry.author_account_id,
                author_name=group.name_of(entry.author_account_id) if group is not None else "",
                sent_at_ms=timestamp_ms(entry.sent_at),
                text=entry.text,
                thread_root_id=entry.thread_root_id,
                attachments=message_attachments(entry.attachments),
            )
            for entry in message.history
        )
        if self.group is not None:
            # Groups have no buttons: a press is read as the text it carries.
            self.button = None

    @property
    def is_group(self) -> bool:
        return self.group is not None

    def _not_in_groups(self, what: str) -> None:
        if self.group is not None:
            raise GroupFeatureError(f"{what} not in groups (docs/group-chats.md §8)")

    @property
    def target_message_id(self) -> str:
        """Stable id of the incoming message, used to target reactions and read receipts.
        Falls back to the transport message id when the sender did not supply a client id.
        Not an edit target: clients apply an edit only to a message its sender wrote."""
        return self.client_message_id or self.message.envelope.message_id

    def reply(self, text: str) -> bytes:
        return message_plaintext(text, thread_root_id=self.thread_root_id)

    async def send(self, reply: Any, *, push_behavior: str | None = None) -> SentMessage | None:
        """Send ``reply`` to the sender now, from inside the handler, as many times as needed —
        "one moment…" before a slow answer, a second message after the first. ``reply`` is
        anything a handler returns: a ``str`` (a message in the incoming thread, with a
        ``client_message_id`` of its own), ``bytes``, ``chat.reply_file(...)``, ``chat.stream(...)``
        or an async iterator of text chunks. ``push_behavior="suppress"`` delivers it without a
        push, ``"notify"`` with one; None (the default) pushes a message and nothing else — a
        reaction, an edit, a read receipt or a deletion goes unannounced. Returns what was sent
        (its ``client_message_id``). What the handler returns is still sent after it, as always."""
        check_push_behavior(push_behavior)
        runtime = self._require_runtime("chat.send")
        if isinstance(reply, str):
            reply = message_plaintext(
                reply, thread_root_id=self.thread_root_id, client_message_id=str(uuid.uuid4())
            )
        elif _is_async_iterator(reply):
            reply = StreamingReply(chunks=reply, thread_root_id=self.thread_root_id)
        # Only a hint that was given is passed on: a runtime written for an older library has no
        # such argument.
        hint = {"push_behavior": push_behavior} if push_behavior is not None else {}
        if self.group is not None:
            return await runtime.deliver_group(self.group.group_id, reply, **hint)
        return await runtime.deliver(
            self.account_id,
            reply,
            recipient_key=self.message.sender_encryption_public_key or None,
            **hint,
        )

    async def download(self, attachment: Attachment) -> bytes:
        """The bytes of one of ``chat.attachments``: a hosted file (``attachment.blob``) is fetched
        and checked (digest, AEAD tag, size) now; an inline one is returned as it came."""
        runtime = self._require_runtime("chat.download")
        return await runtime.download(attachment)

    def reply_file(
        self,
        data: bytes,
        *,
        filename: str,
        mime_type: str | None = None,
        kind: str | None = None,
        text: str = "",
        description: str | None = None,
        document_type: str | None = None,
    ) -> FileReply:
        """A message with one file, in the incoming thread. The file is encrypted and uploaded for
        the sender when the reply is sent. ``mime_type`` is guessed from ``filename`` when
        omitted, and ``kind`` (``image``, ``audio``, ``video`` or ``file``) from ``mime_type``."""
        return self.reply_files(
            [
                OutgoingFile(
                    data,
                    filename,
                    mime_type=mime_type,
                    kind=kind,
                    description=description,
                    document_type=document_type,
                )
            ],
            text=text,
        )

    def reply_image(
        self,
        data: bytes,
        *,
        filename: str = "image.png",
        mime_type: str | None = None,
        text: str = "",
        description: str | None = None,
    ) -> FileReply:
        """A message with one image (shown in the chat), in the incoming thread."""
        return self.reply_file(
            data,
            filename=filename,
            mime_type=mime_type,
            kind="image",
            text=text,
            description=description,
        )

    def reply_video(
        self,
        data: bytes,
        *,
        filename: str = "video.mp4",
        mime_type: str = "video/mp4",
        text: str = "",
        poster: bytes | None = None,
        duration_ms: int | None = None,
        width: int | None = None,
        height: int | None = None,
    ) -> FileReply:
        """A message with one video (docs/protocol.md "Video attachments": an MP4 of H.264 and
        AAC, at most 1280 px on its longer side). ``poster`` is its first frame as a JPEG of at most
        320 px, shown before anything is downloaded; ``duration_ms``, ``width`` and ``height``
        size the bubble and show the length."""
        return self.reply_files(
            [
                OutgoingFile(
                    data,
                    filename,
                    mime_type=mime_type,
                    kind="video",
                    poster=poster,
                    duration_ms=duration_ms,
                    width=width,
                    height=height,
                )
            ],
            text=text,
        )

    def reply_files(self, files: Sequence[OutgoingFile], *, text: str = "") -> FileReply:
        """A message with several files (``OutgoingFile``), in the incoming thread."""
        return FileReply(files=tuple(files), text=text, thread_root_id=self.thread_root_id)

    def _require_runtime(self, what: str) -> Any:
        if self._runtime is None:
            raise RuntimeError(
                f"{what} needs a running bot: this Chat was not made by one (tao_bot.testing "
                "gives handlers a running bot in tests)"
            )
        return self._runtime

    async def call(self, *, ring_timeout: float | None = None) -> Call:
        """Ring the sender (docs/python-bot-library.md "Calls"). Returns the call once it is
        answered and the person can hear the bot, or once it has ended unanswered —
        ``call.answered`` and ``call.outcome`` tell which. ``ring_timeout`` gives up (as
        ``cancelled``) before the broker's 60 seconds. The bot writes the call into the chat when
        it ends."""
        self._not_in_groups("calls are")
        if self._calls is None:
            raise RuntimeError(
                "calls are not available: the server does not list `calls` in /v1/server-info"
            )
        return await self._calls.place(self.account_id, ring_timeout=ring_timeout)

    def stream(self, chunks: AsyncIterator[str]) -> StreamingReply:
        """Wrap an async iterator of text chunks as a streamed reply that grows live in the chat."""
        return StreamingReply(chunks=chunks, thread_root_id=self.thread_root_id)

    def react(self, emoji: str, *, action: str = "add") -> bytes:
        """A reaction (add or remove an emoji) on the incoming message."""
        return reaction_plaintext(
            self.target_message_id,
            emoji,
            action=action,
            thread_root_id=self.thread_root_id,
        )

    def mark_read(self) -> bytes:
        """A read receipt for the incoming message, sent back to its author. Not in groups."""
        self._not_in_groups("read receipts are")
        return read_plaintext([self.target_message_id])

    def request_secret(self, prompt: str, placeholder: str | None = None) -> bytes:
        """Ask the peer to type a secret. Renders as a normal chat bubble with an input
        button, self-synced like a normal message; the push preview is the prompt. Not in groups:
        ask in the private chat."""
        self._not_in_groups("secret requests are")
        return secret_request_plaintext(prompt, placeholder)

    def reply_secret(self, request_id: str, text: str) -> bytes:
        """Answer a secret request. Addressed only to the requester with no self-sync
        copy; clients never render it in the timeline and the push preview is the
        neutral "Секрет получен", never the secret. Not in groups."""
        self._not_in_groups("secret responses are")
        return secret_response_plaintext(request_id, text)

    def reply_contact(self, card: ContactCard, text: str = "") -> bytes:
        """Share an account in this chat as a contact card (``TaoBotClient.account_contact_card``
        builds one), with an optional comment; stays in the incoming thread."""
        return contact_plaintext(card, text=text, thread_root_id=self.thread_root_id)

    def reply_location(
        self,
        latitude: float,
        longitude: float,
        *,
        accuracy_m: float | None = None,
        title: str | None = None,
        address: str | None = None,
    ) -> bytes:
        """Share a point, or a named place, in this chat (``location_plaintext``); stays in the
        incoming thread."""
        return location_plaintext(
            latitude,
            longitude,
            accuracy_m=accuracy_m,
            title=title,
            address=address,
            thread_root_id=self.thread_root_id,
        )

    def reply_audio(
        self,
        text: str,
        audio: bytes,
        *,
        filename: str = "reply.mp3",
        mime_type: str = "audio/mpeg",
        description: str | None = None,
    ) -> bytes:
        return message_plaintext_with_attachments(
            text,
            (
                Attachment(
                    kind="audio",
                    filename=filename,
                    mime_type=mime_type,
                    data=audio,
                    description=description if description is not None else text,
                ),
            ),
            thread_root_id=self.thread_root_id,
        )

    def reply_raw(self, plaintext: bytes | None = None) -> bytes:
        return plaintext if plaintext is not None else self.raw

    def banner(self, text: str) -> BannerUpdate:
        """The banner over this person's chat with the bot. Not in groups."""
        self._not_in_groups("bot chat banners are")
        return BannerUpdate(message_plaintext(text))

    def banner_raw(self, plaintext: bytes | None = None) -> BannerUpdate:
        self._not_in_groups("bot chat banners are")
        return BannerUpdate(plaintext if plaintext is not None else self.raw)


def default_state_file(name: str = "tao-python-bot.json") -> str:
    """Where a bot keeps its keys unless told otherwise: ``/private/tmp`` on a Mac, ``/tmp``
    elsewhere (a Linux box has no ``/private``, and making it needs root). A real deployment
    names its own ``state_file``, somewhere that outlives a reboot."""
    base = Path("/private/tmp") if Path("/private/tmp").is_dir() else Path(tempfile.gettempdir())
    return str(base / name)


class Bot:
    def __init__(
        self,
        *,
        description: str = "Run a TaoS bot.",
        base_url: str = "http://127.0.0.1:1033",
        device_id: str = "python-bot-device",
        label: str = "Python Bot",
        state_file: str | None = None,
        avatar_file: str | None = None,
        avatar_video_file: str | None = None,
        # The sound its messages knock with (docs/protocol.md "Notification sounds"): one of
        # tao_bot.BOT_NOTIFICATION_SOUNDS, "" for the default (rise), None to leave the broker's as it is.
        notification_sound: str | None = None,
        # How often pending subscriptions are asked for: a person who added the bot waits this long
        # at most before their first message is accepted.
        poll_interval: float = 1.0,
        env_prefix: str = "TAO_BOT",
        state_extra: StateExtraProvider | None = None,
        token: str | None = None,
        long_poll_wait: float = 25.0,
        admin_token: str | None = None,
        invite_code: str | None = None,
        # How many chats are answered at the same time (None: no limit); each chat stays in order.
        max_concurrency: int | None = DEFAULT_MAX_CONCURRENCY,
        # How many times a handler that raises is run for one message before the bot gives up,
        # the first retry ``retry_delay`` seconds later, each next one twice as late.
        max_attempts: int = 1,
        retry_delay: float = 1.0,
        # How long a stopping bot (SIGTERM, SIGINT, bot.stop()) waits for the messages in hand.
        shutdown_timeout: float = DEFAULT_SHUTDOWN_TIMEOUT,
    ) -> None:
        if max_attempts < 1:
            raise ValueError("max_attempts is at least 1")
        self.description = description
        self.base_url = base_url
        self.device_id = device_id
        self.label = label
        self.state_file = state_file if state_file is not None else default_state_file()
        self.avatar_file = avatar_file
        self.avatar_video_file = avatar_video_file
        if notification_sound and not is_bot_sound(notification_sound):
            raise ValueError(f"unknown notification sound {notification_sound!r}")
        self.notification_sound = notification_sound
        self.poll_interval = poll_interval
        self.env_prefix = env_prefix
        self.state_extra = state_extra
        # When a bearer token is present (constructor, --token, or {ENV_PREFIX}_TOKEN), the bot runs
        # as a server-trusted token bot; otherwise it stays on the legacy E2E key-file path.
        self.token = token
        self.long_poll_wait = long_poll_wait
        # A key-file bot registering with a broker that takes new accounts only by invitation
        # (docs/protocol.md "Invites"): the operator's token (--admin-token, {ENV_PREFIX}_ADMIN_TOKEN
        # or TAO_ADMIN_TOKEN) or an invitation code (--invite-code, {ENV_PREFIX}_INVITE_CODE or
        # TAO_INVITE_CODE).
        self.admin_token = admin_token
        self.invite_code = invite_code
        self._message_handler: MessageHandler | None = None
        self._buttons_handler: MessageHandler | None = None
        self._file_grant_handler: Callable[[Chat, FileGrant], Any] | None = None
        self._secret_handler: SecretHandler | None = None
        self._secret_request_handler: SecretRequestHandler | None = None
        self._deleted_handler: DeletedHandler | None = None
        self._location_update_handler: LocationUpdateHandler | None = None
        self._call_handler: CallHandler | None = None
        self._max_calls: int | None = 1
        self._call_record_handler: CallRecordHandler | None = None
        self._calls: CallManager | None = None
        self.max_concurrency = max_concurrency
        self.max_attempts = max_attempts
        self.retry_delay = retry_delay
        self.shutdown_timeout = shutdown_timeout
        self._error_handler: ErrorHandler | None = None
        self._key_changed_handler: KeyChangedHandler | None = None
        # Told of every message whose handler failed for good (tao_bot.testing listens).
        self._failure_listeners: list[Callable[[Chat, Exception], None]] = []
        # The running bot: its client (TaoBotClient, or TaoBotTokenClient in token mode) and its
        # runtime (TaoBotApp or TaoBotTokenApp), set once it has registered.
        self.client: TaoBotClient | TaoBotTokenClient | None = None
        self._app: TaoBotApp | TaoBotTokenApp | None = None
        self._ready = asyncio.Event()
        self._stop: asyncio.Event | None = None
        self._stop_requested = False
        self._startup_handlers: list[StartupHandler] = []
        self._parsed_args = False

    def message(self, handler: MessageHandler) -> MessageHandler:
        self._message_handler = handler
        return handler

    def buttons(self, handler: MessageHandler) -> MessageHandler:
        self._buttons_handler = handler
        return handler

    def file_grant(
        self, handler: Callable[[Chat, FileGrant], Any]
    ) -> Callable[[Chat, FileGrant], Any]:
        """Handle a lazy file-key grant; never falls back to @bot.message."""
        self._file_grant_handler = handler
        return handler

    def secret(self, handler: SecretHandler) -> SecretHandler:
        """Handles incoming secret responses: ``handler(chat, secret_response)``.
        Without it, secret responses are dropped and never reach @bot.message."""
        self._secret_handler = handler
        return handler

    def secret_request(self, handler: SecretRequestHandler) -> SecretRequestHandler:
        """Handles incoming secret requests: ``handler(chat, secret_request)``.
        Without it, secret requests fall back to @bot.message with the prompt as text."""
        self._secret_request_handler = handler
        return handler

    def deleted(self, handler: DeletedHandler) -> DeletedHandler:
        """Handles incoming ``tao-silence-delete`` tombstones: ``handler(chat, target_ids)``, where
        the ids name messages of the chat with ``chat.account_id`` that both sides no longer have —
        forget them, and with a thread root every message whose ``thread_root_id`` it is (the whole
        thread goes). Without it tombstones are dropped; they never reach @bot.message."""
        self._deleted_handler = handler
        return handler

    def location_update(self, handler: LocationUpdateHandler) -> LocationUpdateHandler:
        """Handles the moves of live locations (docs/protocol.md "Live locations"):
        ``handler(chat, update)`` for each ``tao-silence-location`` a person sends, where
        ``update.target_message_id`` is the ``client_message_id`` of the live location message that
        reached @bot.message earlier (``chat.location.live_until_ms`` set). An update counts only
        from that message's author and in ``seq`` order — feed both to a ``LiveLocations`` to get
        that for free. Without a handler updates are dropped; they never reach @bot.message, and a
        bot never answers one by itself."""
        self._location_update_handler = handler
        return handler

    def call(
        self, handler: CallHandler | None = None, *, max_calls: int | None = 1
    ) -> Any:
        """Handles calls that ring for the bot: ``handler(call)`` answers (``await call.answer()``)
        or declines; when it returns, the call is hung up (or declined, if it was never answered).
        Use as ``@bot.call`` or ``@bot.call(max_calls=...)``: while the bot is in ``max_calls``
        calls, another one is refused as ``busy`` without running the handler (None: the handler
        decides every time; ``bot.calls`` lists the ones in progress). Without a handler, calls
        are declined."""

        def register(function: CallHandler) -> CallHandler:
            self._call_handler = function
            self._max_calls = max_calls
            if self._calls is not None:
                self._calls.handler, self._calls.max_calls = function, max_calls
            return function

        return register(handler) if handler is not None else register

    def call_record(self, handler: CallRecordHandler) -> CallRecordHandler:
        """Handles the calls people write into the chat after a call they placed:
        ``handler(chat, record)`` with a ``CallRecord`` (``outcome``, ``duration_ms``), and may
        reply. Without it call records are dropped; they never reach @bot.message."""
        self._call_record_handler = handler
        return handler

    async def set_notification_sound(self, sound: str) -> None:
        """Change the sound the bot's messages knock with (docs/protocol.md "Notification sounds"): one of
        BOT_NOTIFICATION_SOUNDS, or "" for the default. A running bot tells the broker at once; one not
        started yet does at start-up."""
        if sound and not is_bot_sound(sound):
            raise ValueError(f"unknown notification sound {sound!r}")
        self.notification_sound = sound
        client = self.client
        if isinstance(client, TaoBotTokenClient):
            await client.update_profile(
                self.label, avatar_payload(self.avatar_file), notification_sound=sound
            )
        elif client is not None:
            await client.update_account_profile(
                self.label, avatar_payload(self.avatar_file), notification_sound=sound
            )

    @property
    def accepts_calls(self) -> bool:
        """What the bot tells the broker at start-up (``accepts_calls`` in its profile, which makes
        clients show its call button): a ``@bot.call`` handler is registered and the LiveKit SDK
        imports."""
        if self._call_handler is None:
            return False
        try:
            import livekit.rtc  # noqa: F401
        except ImportError:
            return False
        return True

    @property
    def calls(self) -> tuple[Call, ...]:
        """The calls the bot is in now: ringing or talking."""
        return self._calls.active if self._calls is not None else ()

    async def wait_ready(self) -> None:
        """Wait until the running bot is connected: registered, its runtime up and — on a broker
        that lists ``calls`` — taking calls (whatever rang before it started dealt with), so
        ``bot.send``, ``bot.place_call`` and ``@bot.call`` work. Returns at once for a bot that is;
        raises ``RuntimeError`` once it has stopped. Put a timeout around it with
        ``asyncio.wait_for``: a broker that cannot be reached keeps it waiting."""
        await self._ready.wait()
        if self._app is None:
            raise RuntimeError("the bot is not running")
        calls = self._calls
        if calls is not None:
            await calls.wait_started()

    async def place_call(self, account_id: str, *, ring_timeout: float | None = None) -> Call:
        """Ring an account (one with an accepted subscription to the bot) from anywhere in the
        running bot, as ``chat.call()`` rings the sender of a message. Waits for the bot to be
        connected first."""
        await self._ready.wait()
        if self._calls is None:
            raise RuntimeError(
                "calls are not available: the server does not list `calls` in /v1/server-info"
            )
        return await self._calls.place(account_id, ring_timeout=ring_timeout)

    def startup(self, handler: StartupHandler) -> StartupHandler:
        self._startup_handlers.append(handler)
        return handler

    def persist(self, state_extra: StateExtraProvider) -> StateExtraProvider:
        self.state_extra = state_extra
        return state_extra

    def error(self, handler: ErrorHandler) -> ErrorHandler:
        """Handles a handler that raised: ``handler(chat, error)``, sync or async, once the bot
        gives up on the message (after ``max_attempts`` runs). What it returns is the reply, as
        from a message handler — say sorry, or return None to stay silent. The failure is logged
        with its traceback either way, and the message is acknowledged: it does not come back."""
        self._error_handler = handler
        return handler

    def key_changed(self, handler: KeyChangedHandler) -> KeyChangedHandler:
        """Told when a contact's encryption key changes (key-holding bots only, docs/python-bot-
        library.md "Contact keys"): ``handler(change)`` with a :class:`KeyChange`, sync or async.
        A rotation the account signed (``change.signed``) is already taken; for any other new key
        the bot keeps sealing to the pinned one, and the handler returns True to take the new key
        instead (or call ``bot.accept_new_key(account_id)`` later)."""
        self._key_changed_handler = handler
        if isinstance(self._app, TaoBotApp):
            self._app.key_changed = handler
        return handler

    async def send(
        self,
        account_id: str,
        reply: Any,
        *,
        thread_root_id: str | None = None,
        push_behavior: str | None = None,
    ) -> SentMessage | None:
        """Send ``reply`` to ``account_id`` at any time — a reminder at nine, a job that finished —
        not only as the answer to a message. ``reply`` is a ``str`` (a message with a
        ``client_message_id`` of its own), ``bytes``, a :class:`FileReply`, a
        :class:`StreamingReply` or an async iterator of text chunks; ``thread_root_id`` puts a
        text, files or a stream into that thread. ``push_behavior`` is the push hint, as in
        ``chat.send``: ``"suppress"`` sends silently, None pushes a message and nothing else. The
        account must have added the bot. Waits for the bot to be connected first; raises
        ``RuntimeError`` once it has stopped. Returns what was sent (its ``client_message_id``).
        ``account_id`` may be a group's id (``grp_…``) the bot is a member of: the reply goes into
        the group (docs/python-bot-library.md "Groups")."""
        check_push_behavior(push_behavior)
        await self._ready.wait()
        app = self._app
        if app is None:
            raise RuntimeError("the bot is not running")
        if isinstance(reply, str):
            reply = message_plaintext(
                reply, thread_root_id=thread_root_id, client_message_id=str(uuid.uuid4())
            )
        elif _is_async_iterator(reply):
            reply = StreamingReply(chunks=reply, thread_root_id=thread_root_id)
        elif isinstance(reply, (FileReply, StreamingReply)) and reply.thread_root_id is None:
            reply = replace(reply, thread_root_id=thread_root_id)
        if push_behavior is None:
            return await app.send_to(account_id, reply)
        return await app.send_to(account_id, reply, push_behavior=push_behavior)

    @property
    def groups(self) -> tuple[GroupInfo, ...]:
        """The groups this bot is a member of (docs/python-bot-library.md "Groups"), as it checked
        them; empty in token mode (a server-trusted bot is never in a group)."""
        app = self._app
        if not isinstance(app, TaoBotApp):
            return ()
        infos = (record.info(app.keys.account_id) for record in app.groups.groups.values())
        return tuple(info for info in infos if info.member)

    def group(self, group_id: str) -> GroupInfo | None:
        """A group the bot checked (a member of it now or not), None for one it does not know."""
        app = self._app
        if not isinstance(app, TaoBotApp):
            return None
        return app.groups.info(group_id, app.keys.account_id)

    def accept_group_admin(self, group_id: str) -> bool:
        """Takes a group the bot held aside because an admin other than the one it pinned manages
        it (docs/group-chats.md §4.1, rule 3; the log names the group and both admins): call it
        once you checked that admin is the server's. False when no such group is held."""
        app = self._app
        if not isinstance(app, TaoBotApp) or not app.accept_group_admin(group_id):
            return False
        app.write_profile_state(app.sent_profile_account_ids)
        return True

    def accept_new_key(self, account_id: str) -> bool:
        """Takes the encryption key held aside for ``account_id`` (see ``@bot.key_changed``) as
        its pinned key from now on. False when no key is held aside, or in token mode."""
        app = self._app
        if not isinstance(app, TaoBotApp) or not app.pins.accept_offered(account_id):
            return False
        app.write_profile_state(app.sent_profile_account_ids)
        log.info("the new encryption key of %s is accepted", account_id)
        return True

    def stop(self) -> None:
        """Stop the running bot gracefully: it takes no more messages, answers and acknowledges
        the ones in hand (for at most ``shutdown_timeout`` seconds), hangs up its calls, and
        ``run_async`` returns. SIGTERM and SIGINT do this for ``bot.run()``; call it yourself when
        you run the bot with ``run_async`` inside your own program."""
        self._stop_requested = True
        if self._stop is not None:
            self._stop.set()

    def run(self) -> None:
        configure_logging()
        try:
            asyncio.run(self._run_until_signalled())
        except KeyboardInterrupt:
            sys.exit(0)

    async def _run_until_signalled(self) -> None:
        """``run_async`` with SIGTERM and SIGINT stopping it gracefully; a second signal stops it
        at once."""
        loop = asyncio.get_running_loop()
        main = asyncio.current_task()
        installed: list[int] = []

        def on_signal(signum: int) -> None:
            name = signal.Signals(signum).name
            if self._stop_requested or self._app is None:
                # Nothing in hand yet, or asked twice: stop at once.
                log.info("%s: stopping now", name)
                self._stop_requested = True
                if main is not None:
                    main.cancel()
                return
            log.info(
                "%s: stopping after the messages in hand (at most %gs; again to stop now)",
                name,
                self.shutdown_timeout,
            )
            self.stop()

        for signum in (signal.SIGINT, signal.SIGTERM):
            try:
                loop.add_signal_handler(signum, on_signal, signum)
            except (NotImplementedError, RuntimeError, ValueError):
                continue
            installed.append(signum)
        try:
            await self.run_async()
        except asyncio.CancelledError:
            if not self._stop_requested:
                raise
        finally:
            for signum in installed:
                loop.remove_signal_handler(signum)

    async def run_async(self) -> None:
        self.parse_args()
        self._stop = asyncio.Event()
        if self._stop_requested:
            self._stop.set()
        try:
            if self.token:
                await self._run_token()
            else:
                await self._run_e2e()
        finally:
            self._app = None
            self._stop = None
            self._stop_requested = False
            close_idle_connections()

    async def _run_e2e(self) -> None:
        state = read_state(self.state_file)
        for handler in self._startup_handlers:
            result = handler(state)
            if inspect.isawaitable(result):
                await result
        stored_keys = keys_from_state(state)
        keys = stored_keys or AccountKeys.generate()
        device_id = require_state_string(state, "device_id") or self.device_id
        label = require_state_string(state, "label") or self.label
        avatar_file = profile_file(self.avatar_file, state, "avatar_file")
        avatar_video_file = profile_file(self.avatar_video_file, state, "avatar_video_file")
        sent_profiles = string_set(state.get("sent_profile_account_ids"))
        if require_state_string(state, "profile_fingerprint") != profile_fingerprint(
            label, avatar_file, avatar_video_file
        ):
            sent_profiles.clear()
        pins = KeyPins.from_state(state.get("pinned_keys"))
        handled = HandledMessages.from_state(state.get("handled_message_ids"))
        groups = GroupStore.from_state(state.get("groups"))
        client = TaoBotClient(
            self.base_url,
            keys,
            device_id,
            admin_token=self.admin_token,
            invite_code=self.invite_code,
        )
        self.client = client
        client.restore_binding(state.get("request_key_bound"))

        def save(updated_profiles: set[str]) -> None:
            write_state(
                self.state_file,
                keys,
                device_id,
                label,
                avatar_file,
                updated_profiles,
                extra=self.state_extra() if self.state_extra else None,
                avatar_video_file=avatar_video_file,
                pinned_keys=pins.as_state(),
                handled_message_ids=handled.as_state(),
                groups=groups.as_state(),
                request_key_bound=client.binding(),
            )

        # The state file follows the binding of the request key (docs/client.md "Device request keys").
        client.on_binding_change = lambda: save(sent_profiles)
        # What the broker can do comes first: the canon to sign with (a bound device signs nothing with
        # the account's key), and with `device-keys-v2` the device's package and request keys, made and
        # stored before any certificate with them goes out (docs/client.md "Device request keys"). A
        # bot without a state file yet writes it once registered, as before.
        await server_capabilities(client)
        if client.device_keys_v2 and keys.ensure_device_keys() and stored_keys is not None:
            save(sent_profiles)

        await register_with_reconnect(
            client,
            label,
            avatar_file,
            avatar_video_file,
            accepts_calls=self.accepts_calls,
            notification_sound=self.notification_sound,
        )

        save(sent_profiles)

        print(f"{self.env_prefix}_ACCOUNT_ID={keys.account_id}", flush=True)
        print(f"{self.env_prefix}_STATE_FILE={self.state_file}", flush=True)

        capabilities = await server_capabilities(client)
        if "calls" in capabilities:
            self._calls = CallManager(
                SignedCallTransport(client, keys),
                handler=self._call_handler,
                max_calls=self._max_calls,
            )
        app = TaoBotApp(
            client=client,
            keys=keys,
            label=label,
            avatar_file=avatar_file,
            avatar_video_file=avatar_video_file,
            sent_profile_account_ids=sent_profiles,
            write_profile_state=save,
            calls=self._calls,
            max_concurrency=self.max_concurrency,
            pins=pins,
            handled=handled,
            key_changed=self._key_changed_handler,
            groups=groups,
            groups_live=GROUPS_CAPABILITY in capabilities,
        )
        self._app = app
        self._ready.set()
        await app.run(
            self._handle_message,
            poll_interval=self.poll_interval,
            stop=self._stop,
            shutdown_timeout=self.shutdown_timeout,
        )

    async def _run_token(self) -> None:
        token = self.token
        assert token is not None
        state = read_state(self.state_file)
        for handler in self._startup_handlers:
            result = handler(state)
            if inspect.isawaitable(result):
                await result

        client = TaoBotTokenClient(self.base_url, token, device_id=self.device_id)
        self.client = client
        whoami = await whoami_with_reconnect(client)
        account_id = str(whoami.get("account_id") or "")
        await client.update_profile(
            self.label,
            avatar_payload(self.avatar_file),
            accepts_calls=self.accepts_calls,
            notification_sound=self.notification_sound,
        )

        print(f"{self.env_prefix}_ACCOUNT_ID={account_id}", flush=True)
        print(f"{self.env_prefix}_STATE_FILE={self.state_file}", flush=True)
        handled = HandledMessages.from_state(state.get("handled_message_ids"))

        def write_cursor(cursor: str | None) -> None:
            write_token_state(
                self.state_file,
                account_id,
                self.device_id,
                self.label,
                cursor,
                extra=self.state_extra() if self.state_extra else None,
                handled_message_ids=handled.as_state(),
            )

        if await server_has_calls(client):
            # The broker answers a call on the bot's own device, not the one named here.
            device_id = str(whoami.get("device_id") or self.device_id)
            self._calls = CallManager(
                TokenCallTransport(client, account_id, device_id),
                handler=self._call_handler,
                max_calls=self._max_calls,
            )
        app = TaoBotTokenApp(
            client=client,
            account_id=account_id,
            write_cursor=write_cursor,
            calls=self._calls,
            max_concurrency=self.max_concurrency,
            handled=handled,
        )
        app._cursor = require_state_string(state, "cursor")
        self._app = app
        self._ready.set()
        await app.run(
            self._handle_message,
            wait=self.long_poll_wait,
            stop=self._stop,
            shutdown_timeout=self.shutdown_timeout,
        )

    async def _handle_message(
        self, message: TaoBotMessage
    ) -> bytes | StreamingReply | BannerUpdate | FileReply | None:
        decoded = decode_plaintext(message.plaintext, message.sender_account_id)
        if decoded is None:
            return None
        chat = Chat(message, decoded, calls=self._calls, runtime=message.runtime or self._app)
        call = self._handler_call(chat, decoded)
        if call is None:
            return None
        attempt = 1
        while True:
            try:
                return await self._run_handler(chat, call)
            except (asyncio.CancelledError, LockedOut, Blocked):
                raise
            except Exception as error:
                if attempt >= self.max_attempts:
                    return await self._handler_failed(chat, error, attempts=attempt)
                delay = self.retry_delay * 2 ** (attempt - 1)
                log.warning(
                    "message %s from %s: the handler failed (%s: %s), attempt %d of %d; "
                    "trying again in %gs",
                    message.envelope.message_id,
                    message.sender_account_id,
                    type(error).__name__,
                    error,
                    attempt,
                    self.max_attempts,
                    delay,
                )
                await asyncio.sleep(delay)
                attempt += 1

    def _handler_call(self, chat: Chat, decoded: DecodedPlaintext) -> Callable[[], Any] | None:
        """The registered handler for this message, bound to its arguments; None when no handler
        takes it."""
        if decoded.deleted:
            deleted_handler = self._deleted_handler
            if deleted_handler is None:
                return None
            return lambda: deleted_handler(chat, decoded.deleted)
        if decoded.location_update is not None:
            update_handler = self._location_update_handler
            update = decoded.location_update
            if update_handler is None:
                return None
            return lambda: update_handler(chat, update)
        if decoded.call_record is not None:
            # A call record is the peer's client writing the call into the chat, not words to
            # answer: without a @bot.call_record handler it is dropped.
            record_handler = self._call_record_handler
            record = decoded.call_record
            if record_handler is None:
                return None
            return lambda: record_handler(chat, record)
        if decoded.file_grant is not None:
            grant_handler = self._file_grant_handler
            grant = decoded.file_grant
            if grant_handler is None:
                return None
            return lambda: grant_handler(chat, grant)
        if decoded.secret_response is not None:
            # A secret is sensitive: without a registered @bot.secret handler it is
            # dropped, never forwarded to the generic message handler.
            secret_handler = self._secret_handler
            response = decoded.secret_response
            if secret_handler is None:
                return None
            return lambda: secret_handler(chat, response)
        if decoded.secret_request is not None and self._secret_request_handler is not None:
            request_handler = self._secret_request_handler
            request = decoded.secret_request
            return lambda: request_handler(chat, request)
        handler = (
            self._buttons_handler
            if chat.button is not None and self._buttons_handler
            else self._message_handler
        )
        if handler is None:
            return None
        return lambda: handler(chat)

    async def _run_handler(
        self, chat: Chat, call: Callable[[], Any]
    ) -> bytes | StreamingReply | BannerUpdate | FileReply | None:
        result = call()
        # An async generator (or any async iterator) means the handler streams its reply.
        if _is_async_iterator(result):
            return StreamingReply(
                chunks=self._guarded_stream(chat, result), thread_root_id=chat.thread_root_id
            )
        if inspect.isawaitable(result):
            result = await result
            if _is_async_iterator(result):
                return StreamingReply(
                    chunks=self._guarded_stream(chat, result), thread_root_id=chat.thread_root_id
                )
        if isinstance(result, StreamingReply):
            return replace(result, chunks=self._guarded_stream(chat, result.chunks))
        return normalize_reply(result, thread_root_id=chat.thread_root_id)

    async def _guarded_stream(self, chat: Chat, chunks: AsyncIterator[str]) -> AsyncIterator[str]:
        """``chunks``, with a failure inside them taken as a failed handler: the stream ends with
        what it had, and the ``@bot.error`` reply follows as a message of its own. A stream is
        never run again: the person has seen part of it."""
        try:
            async for chunk in chunks:
                yield chunk
        except (asyncio.CancelledError, LockedOut, Blocked):
            raise
        except Exception as error:
            reply = await self._handler_failed(chat, error, attempts=1)
            if reply is None:
                return
            try:
                await chat.send(reply)
            except (asyncio.CancelledError, LockedOut, Blocked):
                raise
            except Exception:  # noqa: BLE001 — the stream itself still ends
                log.exception("the error reply to %s was not sent", chat.account_id)

    async def _handler_failed(
        self, chat: Chat, error: Exception, *, attempts: int
    ) -> bytes | StreamingReply | BannerUpdate | FileReply | None:
        """Logs a handler that failed for good and returns the ``@bot.error`` reply, if any."""
        log.error(
            "message %s from %s: the handler failed%s; the message is acknowledged",
            chat.message.envelope.message_id,
            chat.account_id,
            f" {attempts} times" if attempts > 1 else "",
            exc_info=error,
        )
        for listener in list(self._failure_listeners):
            try:
                listener(chat, error)
            except Exception:  # noqa: BLE001
                log.exception("a failure listener failed")
        if self._error_handler is None:
            return None
        try:
            result = self._error_handler(chat, error)
            if inspect.isawaitable(result):
                result = await result
            if _is_async_iterator(result):
                return StreamingReply(chunks=result, thread_root_id=chat.thread_root_id)
            if isinstance(result, StreamingReply):
                return result
            return normalize_reply(result, thread_root_id=chat.thread_root_id)
        except (asyncio.CancelledError, LockedOut, Blocked):
            raise
        except Exception:  # noqa: BLE001 — a broken error handler must not lose the message
            log.exception(
                "@bot.error failed for message %s", chat.message.envelope.message_id
            )
            return None

    def parse_args(self) -> None:
        if self._parsed_args:
            return
        self._parsed_args = True
        parser = argparse.ArgumentParser(description=self.description)
        parser.add_argument("--base-url", default=self.base_url)
        parser.add_argument("--device-id", default=self.device_id)
        parser.add_argument("--label", default=self.label)
        parser.add_argument("--state-file", default=self.state_file)
        parser.add_argument("--avatar-file", default=self.avatar_file)
        parser.add_argument("--avatar-video-file", default=self.avatar_video_file)
        parser.add_argument("--poll-interval", type=float, default=self.poll_interval)
        parser.add_argument("--token", default=self.token)
        parser.add_argument(
            "--long-poll-wait", type=float, default=self.long_poll_wait
        )
        parser.add_argument("--admin-token", default=self.admin_token)
        parser.add_argument("--invite-code", default=self.invite_code)
        args = parser.parse_args()
        # A command line is visible to every user of the machine (``ps``): a secret does not
        # belong there.
        for flag, given, default, variable in (
            ("--token", args.token, self.token, "TOKEN"),
            ("--admin-token", args.admin_token, self.admin_token, "ADMIN_TOKEN"),
        ):
            if given and given != default:
                log.warning(
                    "%s on the command line is visible to every user of this machine (ps): "
                    "pass it in %s_%s or %s_%s_FILE instead",
                    flag,
                    self.env_prefix,
                    variable,
                    self.env_prefix,
                    variable,
                )
        self.base_url = args.base_url
        self.device_id = args.device_id
        self.label = args.label
        self.state_file = args.state_file
        self.avatar_file = args.avatar_file
        self.avatar_video_file = args.avatar_video_file
        self.poll_interval = args.poll_interval
        self.long_poll_wait = args.long_poll_wait
        self.token = (
            args.token
            or os.environ.get(f"{self.env_prefix}_TOKEN")
            or secret_from_file(os.environ.get(f"{self.env_prefix}_TOKEN_FILE"))
            or os.environ.get("TAO_BOT_TOKEN")
            or secret_from_file(os.environ.get("TAO_BOT_TOKEN_FILE"))
        )
        self.admin_token = (
            args.admin_token
            or os.environ.get(f"{self.env_prefix}_ADMIN_TOKEN")
            or secret_from_file(os.environ.get(f"{self.env_prefix}_ADMIN_TOKEN_FILE"))
            or os.environ.get("TAO_ADMIN_TOKEN")
            or secret_from_file(os.environ.get("TAO_ADMIN_TOKEN_FILE"))
            or None
        )
        self.invite_code = (
            args.invite_code
            or os.environ.get(f"{self.env_prefix}_INVITE_CODE")
            or os.environ.get("TAO_INVITE_CODE")
            or None
        )


def secret_from_file(path: str | None) -> str | None:
    """The secret in the file at ``path`` (a ``*_TOKEN_FILE`` variable), stripped; None for no
    path. A file named but unreadable stops the bot: running without the secret it was given would
    be a surprise."""
    if not path:
        return None
    try:
        value = Path(path).read_text(encoding="utf-8").strip()
    except OSError as error:
        raise RuntimeError(f"the secret file {path} cannot be read ({error})") from error
    return value or None


def configure_logging() -> None:
    """For a bot run on its own (``bot.run()``): the library's lines go to stdout, at the level
    ``TAO_BOT_LOG_LEVEL`` names (INFO by default) — unless the program set up logging itself."""
    package = logging.getLogger("tao_bot")
    if logging.getLogger().handlers or package.handlers:
        return
    handler = logging.StreamHandler(sys.stdout)
    handler.setFormatter(logging.Formatter("%(asctime)s %(levelname)s %(message)s"))
    package.addHandler(handler)
    level = logging.getLevelName(os.environ.get("TAO_BOT_LOG_LEVEL", "INFO").upper())
    package.setLevel(level if isinstance(level, int) else logging.INFO)


def _is_async_iterator(value: Any) -> bool:
    return hasattr(value, "__aiter__")


def normalize_reply(
    value: Any, *, thread_root_id: str | None = None
) -> bytes | BannerUpdate | FileReply | None:
    if isinstance(value, (BannerUpdate, FileReply)):
        return value
    if value is None:
        return None
    if isinstance(value, bytes):
        return value
    if isinstance(value, str):
        return message_plaintext(value, thread_root_id=thread_root_id)
    raise TypeError(f"bot handler returned unsupported value: {type(value).__name__}")


async def register_account_if_needed(client: TaoBotClient, label: str) -> None:
    try:
        await client.register_account(label)
    except RuntimeError as error:
        if "account already exists" not in str(error):
            raise


async def register_device_if_needed(client: TaoBotClient, label: str) -> None:
    try:
        await client.register_device(label)
    except RuntimeError as error:
        if "device already exists" not in str(error):
            raise


async def claim_device_key(client: TaoBotClient) -> None:
    """docs/client.md "Device request keys": at every start, with a broker that lists
    ``device-keys-v2``, ``PUT /v1/devices/{id}/key`` with the certificate v2 — signed with the
    request key once bound, with the account's key before (the claim). Another installation's
    binding (``DeviceKeyBound``) stops the bot; any other refusal is logged and the bot goes on
    signing as before."""
    if not client.device_keys_v2:
        return
    try:
        await client.register_device_key()
    except LockedOut:
        raise
    except TaoBotRequestError as error:
        log.warning("bot request key not bound: %s", error)


async def ensure_key_bundle(client: TaoBotClient, account: dict[str, Any]) -> None:
    """docs/protocol.md "Key bundle v2": an account registered before the bundle existed sends
    its checkable signature once. A broker that has none (an older one answers 404) is left alone;
    a failure is logged, never fatal — the bot works without the bundle as it did before."""
    if not isinstance(account, dict) or account.get("key_bundle") is not None:
        return
    try:
        await client.update_account_keys(client.keys.key_bundle())
    except TaoBotRequestError as error:
        if error.status != 404:
            log.warning("bot key bundle not stored: %s", error)
    except Exception as error:  # noqa: BLE001 - the bundle is a courtesy, not a condition
        log.warning("bot key bundle not stored: %s: %s", type(error).__name__, error)


async def register_with_reconnect(
    client: TaoBotClient,
    label: str,
    avatar_file: str | None,
    avatar_video_file: str | None = None,
    *,
    accepts_calls: bool | None = None,
    notification_sound: str | None = None,
) -> None:
    reconnect_delay = RECONNECT_INITIAL_DELAY
    while True:
        try:
            await register_account_if_needed(client, label)
            await register_device_if_needed(client, label)
            await claim_device_key(client)
            account = await client.update_account_profile(
                label,
                avatar_payload(avatar_file),
                accepts_calls=accepts_calls,
                notification_sound=notification_sound,
            )
            await ensure_key_bundle(client, account)
            await sync_avatar_video(client, avatar_video_file, account)
            return
        except (asyncio.CancelledError, RegistrationRefused, LockedOut):
            # An invite-only broker refused the bot: retrying does not help until the operator
            # gives it a token or an invitation code.
            raise
        except Exception as error:
            log.warning(
                "bot registration reconnecting in %gs after %s: %s",
                reconnect_delay,
                type(error).__name__,
                error,
            )
            await asyncio.sleep(reconnect_delay)
            reconnect_delay = next_reconnect_delay(reconnect_delay)


async def server_has_calls(client: TaoBotClient | TaoBotTokenClient) -> bool:
    """Whether the broker lists ``calls`` in ``GET /v1/server-info``; retried until it answers."""
    return "calls" in await server_capabilities(client)


async def server_capabilities(client: TaoBotClient | TaoBotTokenClient) -> list[str]:
    """The ``capabilities`` of ``GET /v1/server-info``; retried until the broker answers."""
    reconnect_delay = RECONNECT_INITIAL_DELAY
    while True:
        try:
            info = await client.server_info()
            capabilities = info.get("capabilities")
            if not isinstance(capabilities, list):
                return []
            return [item for item in capabilities if isinstance(item, str)]
        except asyncio.CancelledError:
            raise
        except Exception as error:
            log.warning(
                "bot server-info reconnecting in %gs after %s: %s",
                reconnect_delay,
                type(error).__name__,
                error,
            )
            await asyncio.sleep(reconnect_delay)
            reconnect_delay = next_reconnect_delay(reconnect_delay)


async def whoami_with_reconnect(client: TaoBotTokenClient) -> dict[str, Any]:
    reconnect_delay = RECONNECT_INITIAL_DELAY
    while True:
        try:
            return await client.whoami()
        except asyncio.CancelledError:
            raise
        except Exception as error:
            log.warning(
                "bot whoami reconnecting in %gs after %s: %s",
                reconnect_delay,
                type(error).__name__,
                error,
            )
            await asyncio.sleep(reconnect_delay)
            reconnect_delay = next_reconnect_delay(reconnect_delay)


def write_token_state(
    path: str,
    account_id: str,
    device_id: str,
    label: str,
    cursor: str | None,
    extra: dict[str, Any] | None = None,
    *,
    handled_message_ids: Sequence[str] | None = None,
) -> None:
    """State file for a token bot: no private keys — only the resume cursor, the ids of the
    messages last answered, plus any @bot.persist extra state."""
    state: dict[str, Any] = {
        "account_id": account_id,
        "device_id": device_id,
        "label": label,
    }
    if cursor is not None:
        state["cursor"] = cursor
    if handled_message_ids:
        state["handled_message_ids"] = list(handled_message_ids)
    if extra:
        state.update(extra)
    state_path = Path(path)
    state_path.parent.mkdir(parents=True, exist_ok=True)
    write_private_file(state_path, json.dumps(state, indent=2, sort_keys=True).encode("utf-8"))


def next_reconnect_delay(current_delay: float) -> float:
    return min(max(current_delay * 2, RECONNECT_INITIAL_DELAY), RECONNECT_MAX_DELAY)


def read_state(path: str) -> dict[str, Any]:
    """The bot's state file as a dict, ``{}`` when there is none yet. A file that is there but
    cannot be read is an error, never an empty state: the keys live in it, and starting over would
    mint a new account and orphan every chat, subscription and Mini App of the old one."""
    state_path = Path(path)
    if not state_path.exists():
        return {}
    try:
        value = json.loads(state_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        raise RuntimeError(
            f"the state file {path} is there but cannot be read ({error}); "
            "fix it or move it away before starting the bot"
        ) from error
    if not isinstance(value, dict):
        raise RuntimeError(f"the state file {path} does not hold a JSON object")
    return value


def keys_from_state(state: dict[str, Any]) -> AccountKeys | None:
    signing_private_key = state.get("signing_private_key")
    encryption_private_key = state.get("encryption_private_key")
    if not isinstance(signing_private_key, str) or not isinstance(
        encryption_private_key, str
    ):
        return None
    keys = AccountKeys.from_private_key_bytes(
        signing_private_key=b64decode(signing_private_key),
        encryption_private_key=b64decode(encryption_private_key),
    )
    # docs/client.md "Device request keys": this device's package key and request key, kept with
    # the account's keys (absent from a state file written before them).
    device_private_key = state.get("device_private_key")
    if isinstance(device_private_key, str) and device_private_key:
        keys.device_private_key = x25519.X25519PrivateKey.from_private_bytes(b64decode(device_private_key))
    request_private_key = state.get("request_private_key")
    if isinstance(request_private_key, str) and request_private_key:
        keys.request_private_key = ed25519.Ed25519PrivateKey.from_private_bytes(b64decode(request_private_key))
    return keys


def require_state_string(state: dict[str, Any], key: str) -> str | None:
    value = state.get(key)
    return value if isinstance(value, str) and value else None


def profile_file(given: str | None, state: dict[str, Any], key: str) -> str | None:
    """The avatar (``key`` ``"avatar_file"``) or video avatar (``"avatar_video_file"``) a key-file
    bot starts with: the path it was given; ``""`` for none at all — the bot then removes the one
    the broker holds, and contacts get a profile without it; None (not given) for the one the state
    file remembers."""
    if given is not None:
        return given or None
    return require_state_string(state, key)


def string_set(value: Any) -> set[str]:
    if not isinstance(value, list):
        return set()
    return {item for item in value if isinstance(item, str) and item}


def write_state(
    path: str,
    keys: AccountKeys,
    device_id: str,
    label: str,
    avatar_file: str | None,
    sent_profile_account_ids: set[str],
    extra: dict[str, Any] | None = None,
    avatar_video_file: str | None = None,
    *,
    pinned_keys: dict[str, Any] | None = None,
    handled_message_ids: Sequence[str] | None = None,
    groups: dict[str, Any] | None = None,
    request_key_bound: dict[str, str] | None = None,
) -> None:
    """The key-holding bot's state file. ``pinned_keys`` (``KeyPins.as_state()``),
    ``handled_message_ids`` and ``groups`` (``GroupStore.as_state()``) are written when given; a
    caller that does not pass them leaves them out of the file. The device's package and request
    keys go in when ``keys`` has them, and ``request_key_bound`` (``TaoBotClient.binding()``) says
    where its request key is bound (docs/client.md "Device request keys")."""
    state: dict[str, Any] = {
        "account_id": keys.account_id,
        "device_id": device_id,
        "label": label,
        "avatar_file": avatar_file,
        "avatar_video_file": avatar_video_file,
        "profile_fingerprint": profile_fingerprint(label, avatar_file, avatar_video_file),
        "sent_profile_account_ids": sorted(sent_profile_account_ids),
        "signing_private_key": keys.signing_private_key_b64,
        "encryption_private_key": keys.encryption_private_key_b64,
        "signing_public_key": keys.signing_public_key,
        "encryption_public_key": keys.encryption_public_key,
    }
    if keys.device_private_key is not None:
        state["device_private_key"] = b64encode(rotation_private_bytes(keys.device_private_key))
    if keys.request_private_key is not None:
        state["request_private_key"] = b64encode(rotation_private_bytes(keys.request_private_key))
    if request_key_bound:
        state["request_key_bound"] = dict(request_key_bound)
    if pinned_keys:
        state["pinned_keys"] = pinned_keys
    if handled_message_ids:
        state["handled_message_ids"] = list(handled_message_ids)
    if groups and (groups.get("groups") or groups.get("server_admin_account_id") or groups.get("held")):
        state["groups"] = groups
    if extra:
        state.update(extra)
    state_path = Path(path)
    state_path.parent.mkdir(parents=True, exist_ok=True)
    write_private_file(state_path, json.dumps(state, indent=2, sort_keys=True).encode("utf-8"))


def write_private_file(path: Path, content: bytes) -> None:
    """Writes ``content`` to ``path`` readable by its owner only, and whole or not at all: the
    bytes go to a temporary file beside it, which takes the path's place once they are on disk.
    Nothing is written when the file already holds ``content`` (a bot writes its state after
    every message), except that a file others can read is made private."""
    try:
        current = path.stat()
    except OSError:
        current = None
    if current is not None and current.st_mode & 0o077:
        os.chmod(path, 0o600)
    if current is not None:
        with suppress(OSError):
            if path.read_bytes() == content:
                return
    handle, temporary = tempfile.mkstemp(
        prefix=f".{path.name}.", suffix=".tmp", dir=str(path.parent)
    )
    try:
        with os.fdopen(handle, "wb") as file:
            file.write(content)
            file.flush()
            os.fsync(file.fileno())
        os.chmod(temporary, 0o600)
        os.replace(temporary, path)
    except BaseException:
        with suppress(OSError):
            os.unlink(temporary)
        raise


def profile_fingerprint(label: str, avatar_file: str | None, avatar_video_file: str | None = None) -> str:
    digest = hashlib.sha256()
    digest.update(label.encode("utf-8"))
    digest.update(b"\0")
    if avatar_file:
        digest.update(str(Path(avatar_file)).encode("utf-8"))
        digest.update(b"\0")
        try:
            digest.update(Path(avatar_file).read_bytes())
        except OSError:
            digest.update(b"<missing-avatar>")
    # Only a video counts: without one the fingerprint stays what it was, so contacts are not sent
    # the profile again for nothing.
    video = avatar_video_metadata(avatar_video_file)
    if video is not None:
        digest.update(b"\0video\0")
        digest.update(str(video["sha256"]).encode("ascii"))
    return digest.hexdigest()
