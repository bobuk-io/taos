"""Test a bot without a broker (docs/python-bot-library.md "Testing a bot").

``BotTester(bot)`` runs a :class:`~tao_bot.Bot`'s handlers the way the running bot does — every
message signed by a person, sealed to the bot, checked, opened, handled, answered and
acknowledged — against ``FakeBroker``, a broker in memory. ``tester.person("Alice")`` is somebody
who writes to the bot; ``await alice.say("hi")`` returns what the bot sent her in reply, opened::

    from tao_bot import Bot, Chat
    from tao_bot.testing import BotTester

    bot = Bot(label="Echo")

    @bot.message
    def echo(chat: Chat) -> str:
        return chat.text

    async def test_echo() -> None:
        async with BotTester(bot) as tester:
            alice = tester.person("Alice")
            replies = await alice.say("hello")
            assert replies.texts == ["hello"]

Everything a handler does goes through the real code: ``chat.send``, ``chat.download``,
``chat.reply_file`` (the files are encrypted and kept by the fake broker), streams, ``bot.send``,
``@bot.error`` and the contact-key pins. Handlers behave the same for a token (server-trusted)
bot, so the kit runs the key-holding path only.

Groups (docs/python-bot-library.md "Groups"): ``tester.group("Family", [alice, bob])`` is a group
the server admin (``tester.admin``) signed with the bot as its bot; ``await alice.say_in(group,
"@bot hi")`` sends a message addressed to the bot (``history=`` its history package) and returns
what the bot sent her in the group.
"""

from __future__ import annotations

import hashlib
import json
import os
import time
import uuid
from collections.abc import Iterable, Mapping, Sequence
from dataclasses import dataclass, field, replace
from typing import Any

from .app import (
    Attachment,
    Bot,
    Chat,
    TaoBotApp,
    message_attachments,
    message_plaintext_with_attachments,
)
from .client import Blocked, RecipientFrozen, TaoBotClient, TaoBotRequestError
from .crypto import AccountKeys
from .files import FileBlob, download_file, upload_file
from .groups import (
    ChatRevision,
    GroupDocument,
    GroupHistoryEntry,
    GroupLeave,
    effective_membership,
    group_document_hash,
    new_group_id,
    sign_group_document,
    sign_group_hand_over,
    sign_group_leave,
)
from .protocol import MessageEnvelope, b64decode, json_bytes

__all__ = ["BotTester", "FakeBroker", "Person", "Received", "Replies", "TestGroup"]

DEFAULT_CAPABILITIES = ("encrypted-files", "key-bundle-v2", "saved-messages")


def key_bundle_payload(keys: AccountKeys, issued_at: int | None = None) -> dict[str, Any]:
    bundle = keys.key_bundle(issued_at)
    return {"version": bundle.version, "issued_at": bundle.issued_at, "signature": bundle.signature}


class FakeBroker(TaoBotClient):
    """A broker in memory for one bot: the accounts it knows, what the bot sent, acknowledged,
    uploaded, set as a banner, and deleted. A request it does not serve raises
    ``NotImplementedError`` naming it, never reaches a network."""

    __test__ = False

    def __init__(
        self,
        keys: AccountKeys,
        device_id: str = "bot-device",
        *,
        capabilities: Iterable[str] = DEFAULT_CAPABILITIES,
    ) -> None:
        super().__init__("http://fake-broker.invalid", keys, device_id)
        self.capabilities = list(capabilities)
        self.accounts: dict[str, dict[str, Any]] = {}
        self.sent: list[MessageEnvelope] = []
        self.acked: list[str] = []
        self.inbox_envelopes: list[MessageEnvelope] = []
        self.files: dict[str, bytes] = {}
        self.banners: dict[str, MessageEnvelope] = {}
        self.deleted: list[dict[str, Any]] = []
        self.pending_requests: list[str] = []
        self.subscribers: set[str] = set()
        self.blocked_by: set[str] = set()
        self.frozen: set[str] = set()
        # Groups (docs/protocol.md "Groups"): every revision and leave as accepted, with its
        # after_sequence; the account's groups revision; the group sends and group files.
        self.sequence = 0
        self.groups_revision = 0
        self.group_revisions_by_id: dict[str, list[tuple[GroupDocument, int]]] = {}
        self.group_leaves_by_id: dict[str, list[tuple[GroupLeave, int]]] = {}
        self.group_sends: list[dict[str, Any]] = []
        self.group_files: dict[str, str] = {}
        # Accounts the fake names in missing_account_ids on top of the real ones, as a broker that
        # tries to add a reader would.
        self.extra_missing: set[str] = set()

    def add_account(
        self, keys: AccountKeys, display_name: str = "", *, kind: str = "person"
    ) -> dict[str, Any]:
        record = {
            "account_id": keys.account_id,
            "display_name": display_name,
            "kind": kind,
            "signing_public_key": keys.signing_public_key,
            "encryption_public_key": keys.encryption_public_key,
            "key_bundle": key_bundle_payload(keys),
        }
        self.accounts[keys.account_id] = record
        self.subscribers.add(keys.account_id)
        return record

    def swap_key(self, account_id: str) -> str:
        """Hands out a key nobody vouched for as ``account_id``'s — what a hostile broker would
        do. Returns the key."""
        stranger = AccountKeys.generate()
        record = dict(self.accounts[account_id])
        record["encryption_public_key"] = stranger.encryption_public_key
        record["key_bundle"] = None
        self.accounts[account_id] = record
        return stranger.encryption_public_key

    # The routes a bot uses.

    async def account_public(self, account_id: str) -> dict[str, Any]:
        if account_id == self.keys.account_id:
            return {
                "account_id": account_id,
                "signing_public_key": self.keys.signing_public_key,
                "encryption_public_key": self.keys.encryption_public_key,
                "key_bundle": key_bundle_payload(self.keys),
            }
        try:
            return dict(self.accounts[account_id])
        except KeyError:
            raise TaoBotRequestError(404, {"error": "account not found"}) from None

    async def send_message(self, envelope: MessageEnvelope) -> dict[str, Any]:
        recipient = envelope.recipient_account_id
        if recipient != self.keys.account_id and recipient not in self.accounts:
            raise TaoBotRequestError(404, {"error": "account not found"})
        if recipient in self.frozen:
            raise RecipientFrozen(403, {"error": "account_frozen", "account_id": recipient})
        if recipient in self.blocked_by:
            raise Blocked(403, {"error": "blocked"})
        self.sent.append(envelope)
        return {"message_id": envelope.message_id, "accepted_at_ms": int(time.time() * 1000)}

    async def ack(self, message_ids: list[str]) -> dict[str, Any]:
        self.acked.extend(message_ids)
        acked = set(message_ids)
        self.inbox_envelopes = [e for e in self.inbox_envelopes if e.message_id not in acked]
        return {"acked": list(message_ids)}

    async def inbox(self) -> dict[str, Any]:
        return {
            "messages": [{"envelope": json.loads(e.as_json())} for e in self.inbox_envelopes]
        }

    async def pending_subscriptions(self) -> dict[str, Any]:
        return {"requests": [{"requester_account_id": a} for a in self.pending_requests]}

    async def accept_subscription(self, requester_account_id: str) -> dict[str, Any]:
        if requester_account_id in self.pending_requests:
            self.pending_requests.remove(requester_account_id)
        self.subscribers.add(requester_account_id)
        return {"status": "accepted"}

    async def server_info(self) -> dict[str, Any]:
        return {"capabilities": list(self.capabilities)}

    async def upload_encrypted_file(self, recipient_account_id: str, data: bytes) -> FileBlob:
        async def upload(ciphertext: bytes) -> dict[str, Any]:
            file_id = uuid.uuid4().hex
            self.files[file_id] = ciphertext
            return {
                "file_id": file_id,
                "sha256": hashlib.sha256(ciphertext).hexdigest(),
                "size_bytes": len(ciphertext),
            }

        return await upload_file(data, upload)

    async def publish_attachment(
        self,
        recipient_account_id: str,
        data: bytes,
        *,
        filename: str,
        mime_type: str,
        kind: str = "file",
        document_type: str | None = None,
    ) -> Attachment:
        if "encrypted-files" not in self.capabilities:
            return Attachment(kind, filename, mime_type, data=data, document_type=document_type)
        blob = await self.upload_encrypted_file(recipient_account_id, data)
        return Attachment(kind, filename, mime_type, blob=blob, document_type=document_type)

    async def download_encrypted_file(self, blob: FileBlob) -> bytes:
        async def fetch(one: FileBlob) -> bytes:
            try:
                return self.files[one.file_id]
            except KeyError:
                raise TaoBotRequestError(404, {"error": "file not found"}) from None

        return await download_file(blob, fetch)

    async def set_bot_chat_banner(
        self, viewer_account_id: str, envelope: MessageEnvelope
    ) -> dict[str, Any]:
        self.banners[viewer_account_id] = envelope
        return {}

    async def delete_messages(
        self,
        *,
        peer_account_id: str | None = None,
        chat_id: str | None = None,
        client_message_ids: Sequence[str] = (),
        message_ids: Sequence[str] = (),
        file_ids: Sequence[str] = (),
    ) -> dict[str, Any]:
        self.deleted.append(
            {
                "peer_account_id": peer_account_id,
                "chat_id": chat_id,
                "client_message_ids": list(client_message_ids),
                "message_ids": list(message_ids),
                "file_ids": list(file_ids),
            }
        )
        for file_id in file_ids:
            self.files.pop(file_id, None)
        return {
            "deleted_message_ids": list(message_ids),
            "deleted_file_ids": list(file_ids),
            "refused_client_message_ids": [],
        }

    # Groups.

    def next_sequence(self) -> int:
        self.sequence += 1
        return self.sequence

    def add_group_revision(self, document: GroupDocument) -> None:
        """Accepts a revision, as ``PUT /v1/groups/{id}`` would after its checks."""
        self.group_revisions_by_id.setdefault(document.group_id, []).append(
            (document, self.sequence)
        )
        self.groups_revision += 1

    def add_group_leave(self, group_id: str, leave: GroupLeave) -> None:
        self.group_leaves_by_id.setdefault(group_id, []).append((leave, self.sequence))
        self.groups_revision += 1

    def _group_latest(self, group_id: str) -> tuple[GroupDocument, int]:
        return max(self.group_revisions_by_id[group_id], key=lambda item: item[0].revision)

    def _group_membership(self, group_id: str) -> Any:
        document, _after = self._group_latest(group_id)
        leaves = [leave for leave, _ in self.group_leaves_by_id.get(group_id, [])]
        return effective_membership(document, leaves)

    def _group_view(self, group_id: str) -> dict[str, Any] | None:
        own = self.keys.account_id
        revisions = self.group_revisions_by_id.get(group_id) or []
        listed = [
            (document, after)
            for document, after in revisions
            if own in document.members or own == document.bot_account_id
        ]
        if not listed:
            return None
        latest, after = self._group_latest(group_id)
        membership = self._group_membership(group_id)
        member = own in membership.members or own == membership.bot_account_id
        if not (own in latest.members or own == latest.bot_account_id):
            # A former member sees the revision that stopped listing it.
            first_without = min(
                (item for item in revisions if item[0].revision > max(d.revision for d, _ in listed)),
                key=lambda item: item[0].revision,
            )
            latest, after = first_without
        accounts = {*latest.members, latest.admin_account_id}
        if latest.bot_account_id:
            accounts.add(latest.bot_account_id)
        members = []
        for account_id in sorted(accounts):
            record = self.accounts.get(account_id)
            if account_id == own or record is None:
                continue
            members.append(dict(record))
        return {
            "group_id": group_id,
            "member": member,
            "archived": latest.archived,
            "document": latest.as_json(),
            "leaves": [
                {**leave.as_json(), "group_id": group_id}
                for leave, _ in self.group_leaves_by_id.get(group_id, [])
                if leave.revision == latest.revision
            ],
            "members": members,
            "after_sequence": after,
        }

    async def groups(self) -> dict[str, Any]:
        views = [self._group_view(group_id) for group_id in self.group_revisions_by_id]
        return {
            "revision": self.groups_revision,
            "admin": None,
            "manager": False,
            "groups": [view for view in views if view is not None],
        }

    async def group(self, group_id: str) -> dict[str, Any]:
        view = self._group_view(group_id) if group_id in self.group_revisions_by_id else None
        if view is None:
            raise TaoBotRequestError(404, {"error": "group not found"})
        return view

    async def group_revisions(self, group_id: str) -> dict[str, Any]:
        view = await self.group(group_id)
        shown = view["document"]["revision"]
        return {
            "revisions": [
                {**document.as_json(), "after_sequence": after}
                for document, after in sorted(
                    self.group_revisions_by_id[group_id], key=lambda item: item[0].revision
                )
                if document.revision <= shown
            ],
            "leaves": [
                {**leave.as_json(), "group_id": group_id, "after_sequence": after}
                for leave, after in self.group_leaves_by_id.get(group_id, [])
                if leave.revision <= shown
            ],
        }

    def _check_group_writer(self, group_id: str) -> None:
        if group_id not in self.group_revisions_by_id:
            raise TaoBotRequestError(404, {"error": "group not found"})
        membership = self._group_membership(group_id)
        own = self.keys.account_id
        if own not in membership.members and own != membership.bot_account_id:
            raise TaoBotRequestError(403, {"error": "only members can write to this group"})
        if self._group_latest(group_id)[0].archived:
            raise TaoBotRequestError(403, {"error": "group is archived"})

    async def send_group_message(
        self, group_id: str, copies: Sequence[MessageEnvelope]
    ) -> dict[str, Any]:
        self._check_group_writer(group_id)
        if not 1 <= len(copies) <= 1000:
            raise TaoBotRequestError(400, {"error": "a group send carries 1 to 1000 copies"})
        recipients = [copy.recipient_account_id for copy in copies]
        if len(set(recipients)) != len(recipients):
            raise TaoBotRequestError(400, {"error": "a recipient appears once"})
        for copy in copies:
            if copy.chat_id != group_id:
                raise TaoBotRequestError(400, {"error": "chat_id_mismatch"})
            if copy.sender_account_id != self.keys.account_id or copy.sender_device_id != self.device_id:
                raise TaoBotRequestError(400, {"error": "copies are the signer's"})
        membership = self._group_membership(group_id)
        accepted: list[dict[str, Any]] = []
        rejected: list[dict[str, Any]] = []
        for copy in copies:
            recipient = copy.recipient_account_id
            if recipient not in membership.members and recipient != membership.bot_account_id:
                rejected.append(
                    {"message_id": copy.message_id, "recipient_account_id": recipient,
                     "error": "not a member of this group"}
                )
                continue
            if recipient in self.frozen:
                rejected.append(
                    {"message_id": copy.message_id, "recipient_account_id": recipient,
                     "error": "account_frozen"}
                )
                continue
            sequence = self.next_sequence()
            self.sent.append(replace(copy, server_sequence=sequence))
            accepted.append(
                {"message_id": copy.message_id, "recipient_account_id": recipient,
                 "server_sequence": sequence, "accepted_at_ms": int(time.time() * 1000)}
            )
        missing = sorted(
            (set(membership.members) - set(recipients) - {self.keys.account_id})
            | (self.extra_missing - set(recipients))
        )
        response = {"accepted": accepted, "rejected": rejected, "missing_account_ids": missing}
        self.group_sends.append({"group_id": group_id, "copies": list(copies), "response": response})
        return response

    async def upload_group_file(self, group_id: str, data: bytes) -> FileBlob:
        self._check_group_writer(group_id)
        blob = await self.upload_encrypted_file(group_id, data)
        for file_id in blob.file_ids:
            self.group_files[file_id] = group_id
        return blob

    async def _request(self, *, method: str, path: str, **_: Any) -> dict[str, Any]:
        raise NotImplementedError(f"the fake broker does not serve {method} {path}")


@dataclass(frozen=True)
class Received:
    """One envelope the bot sent a person, opened."""

    envelope: MessageEnvelope
    plaintext: bytes
    payload: dict[str, Any] | None

    @property
    def kind(self) -> str | None:
        return self.payload.get("kind") if self.payload is not None else None

    @property
    def text(self) -> str:
        """A message's text, a finished stream's whole text, a stream chunk's delta; else ``""``."""
        if self.payload is None:
            return self.plaintext.decode("utf-8", errors="replace")
        for name in ("text", "delta"):
            value = self.payload.get(name)
            if isinstance(value, str):
                return value
        return ""

    @property
    def is_message(self) -> bool:
        """A message the person sees as one: a ``tao-silence-message`` (not the empty anchor a
        stream starts with) or a finished stream."""
        if self.kind == "tao-silence-message":
            return self.payload is not None and self.payload.get("streaming") is not True
        return (
            self.kind == "tao-silence-stream"
            and self.payload is not None
            and self.payload.get("state") == "done"
        )

    @property
    def attachments(self) -> tuple[Attachment, ...]:
        return message_attachments(self.payload.get("attachments") if self.payload else None)

    @property
    def client_message_id(self) -> str | None:
        if self.payload is None:
            return None
        value = self.payload.get("client_message_id") or self.payload.get(
            "target_client_message_id"
        )
        return value if isinstance(value, str) else None

    @property
    def thread_root_id(self) -> str | None:
        value = self.payload.get("thread_root_id") if self.payload else None
        return value if isinstance(value, str) else None

    @property
    def push_behavior(self) -> str | None:
        return self.envelope.push_behavior


class Replies(list[Received]):
    """What the bot sent a person while it handled one message, its profile left out."""

    @property
    def messages(self) -> list[Received]:
        return [item for item in self if item.is_message]

    @property
    def texts(self) -> list[str]:
        return [item.text for item in self.messages]

    @property
    def text(self) -> str:
        return "\n\n".join(self.texts)

    @property
    def attachments(self) -> list[Attachment]:
        return [attachment for item in self.messages for attachment in item.attachments]


class Person:
    """Somebody who writes to the bot under test, with an account of their own on the fake
    broker."""

    __test__ = False

    def __init__(self, tester: BotTester, keys: AccountKeys, name: str) -> None:
        self.tester = tester
        self.keys = keys
        self.name = name
        self.device_id = f"{name.lower() or 'person'}-device"
        self._old_keys: list[AccountKeys] = []

    @property
    def account_id(self) -> str:
        return self.keys.account_id

    def plaintext(
        self,
        text: str = "",
        *,
        thread_root_id: str | None = None,
        client_message_id: str | None = None,
        attachments: Sequence[Attachment] = (),
        button: dict[str, str] | None = None,
    ) -> bytes:
        payload = message_plaintext_with_attachments(
            text,
            tuple(attachments),
            thread_root_id=thread_root_id,
            client_message_id=client_message_id or str(uuid.uuid4()),
        )
        if button is None:
            return payload
        decoded = json.loads(payload)
        decoded["button"] = button
        return json_bytes(decoded)

    def envelope(self, plaintext: bytes, *, chat_id: str | None = None) -> MessageEnvelope:
        """``plaintext`` as this person sends it to the bot: sealed to it and signed (with
        ``chat_id`` for a group copy), with the broker's next ``server_sequence``."""
        bot_keys = self.tester.keys
        envelope = self.keys.message_envelope(
            sender_device_id=self.device_id,
            recipient_account_id=bot_keys.account_id,
            recipient_encryption_public_key=bot_keys.encryption_public_key,
            plaintext=plaintext,
            chat_id=chat_id,
        )
        return replace(envelope, server_sequence=self.tester.broker.next_sequence())

    def group_plaintext(
        self,
        group: TestGroup,
        text: str = "",
        *,
        addressed: bool = True,
        mentioned: Sequence[Person] = (),
        history: Sequence[GroupHistoryEntry | Mapping[str, Any]] | None = None,
        thread_root_id: str | None = None,
        client_message_id: str | None = None,
        attachments: Sequence[Attachment] = (),
        chat_revision: GroupDocument | ChatRevision | None | bool = True,
    ) -> bytes:
        """A group message as this person's client writes it (docs/group-chats.md §5.4):
        ``chat`` the group's id, ``addressed_to`` the bot when ``addressed`` and whoever
        ``mentioned`` lists, ``history`` — the package the bot's copy of a message addressed
        to it carries (empty when not given) — and ``chat_revision``: the group's latest revision
        by default, the given revision (or field) instead, none for ``None``/``False`` (an older
        client's message)."""
        payload = json.loads(
            message_plaintext_with_attachments(
                text,
                tuple(attachments),
                thread_root_id=thread_root_id,
                client_message_id=client_message_id or str(uuid.uuid4()),
            )
        )
        payload["chat"] = group.group_id
        addressed_to = {person.account_id for person in mentioned}
        if addressed:
            addressed_to.add(self.tester.account_id)
        addressed_to.discard(self.account_id)
        payload["addressed_to"] = sorted(addressed_to)
        if addressed:
            payload["history"] = [
                item.as_json() if isinstance(item, GroupHistoryEntry) else dict(item)
                for item in history or ()
            ]
        if chat_revision is True:
            chat_revision = group.document
        if isinstance(chat_revision, GroupDocument):
            chat_revision = ChatRevision.of(chat_revision)
        if isinstance(chat_revision, ChatRevision):
            payload["chat_revision"] = chat_revision.as_payload()
        return json_bytes(payload)

    async def say_in(self, group: TestGroup, text: str = "", **kwargs: Any) -> Replies:
        """Sends a message in ``group`` — addressed to the bot unless ``addressed=False``, with
        ``history``, ``mentioned``, ``thread_root_id``, ``client_message_id`` and
        ``attachments`` — and returns what the bot sent this person in the group meanwhile."""
        return await self.send_in(group, self.group_plaintext(group, text, **kwargs))

    async def send_in(self, group: TestGroup, plaintext: bytes) -> Replies:
        """Sends ``plaintext`` as this person's copy for the bot in ``group`` (a reaction, an
        edit, a delete with ``"chat"`` set) and returns what the bot sent back meanwhile."""
        before = len(self.tester.broker.sent)
        await self.tester.deliver(self.envelope(plaintext, chat_id=group.group_id))
        return Replies(
            item
            for item in self._open(self.tester.broker.sent[before:])
            if item.kind != "tao-silence-iam"
        )

    def leave(self, group: TestGroup) -> GroupLeave:
        """Leaves ``group``: a statement signed by this person against its latest revision."""
        leave = sign_group_leave(
            self.keys, group.group_id, group.document.revision, int(time.time() * 1000)
        )
        self.tester.broker.add_group_leave(group.group_id, leave)
        return leave

    async def say(self, text: str = "", **kwargs: Any) -> Replies:
        """Sends a message (``thread_root_id``, ``client_message_id``, ``attachments``) and
        returns what the bot sent back while it handled it."""
        return await self.send(self.plaintext(text, **kwargs))

    async def press(self, title: str, *, message_text: str | None = None) -> Replies:
        """Taps a button the bot offered: ``title`` is its label, ``message_text`` what it sends
        (the label by default)."""
        sent = message_text if message_text is not None else title
        return await self.send(
            self.plaintext(
                sent, button={"title": title, "chat_text": sent, "message_text": sent}
            )
        )

    async def send(self, plaintext: bytes) -> Replies:
        """Sends ``plaintext`` as it is and returns what the bot sent back meanwhile."""
        before = len(self.tester.broker.sent)
        await self.tester.deliver(self.envelope(plaintext))
        return Replies(
            item
            for item in self._open(self.tester.broker.sent[before:])
            if item.kind != "tao-silence-iam"
        )

    async def upload(
        self,
        data: bytes,
        *,
        filename: str,
        mime_type: str = "application/octet-stream",
        kind: str = "file",
    ) -> Attachment:
        """A file this person attaches: encrypted and kept by the fake broker, so that the bot's
        ``chat.download`` fetches it as from a real one. Pass it in ``say(attachments=[...])``."""
        return await self.tester.broker.publish_attachment(
            self.tester.keys.account_id, data, filename=filename, mime_type=mime_type, kind=kind
        )

    @property
    def inbox(self) -> Replies:
        """Everything the bot sent this person, the profile included."""
        return Replies(self._open(self.tester.broker.sent))

    async def download(self, attachment: Attachment) -> bytes:
        """The bytes of an attachment the bot sent."""
        if attachment.blob is not None:
            return await self.tester.broker.download_encrypted_file(attachment.blob)
        return attachment.data or b""

    def rotate_key(self) -> None:
        """A new encryption key, signed by the account (a newer key bundle v2): the bot takes it
        at its next look at the broker (``tester.expire_pins()`` makes that the next message)."""
        old = self.keys
        new = AccountKeys.from_private_key_bytes(
            signing_private_key=b64decode(old.signing_private_key_b64),
            encryption_private_key=os.urandom(32),
        )
        self._old_keys.append(old)
        self.keys = new
        record = dict(self.tester.broker.accounts[self.account_id])
        previous = record.get("key_bundle") or {}
        issued_at = max(int(time.time() * 1000), int(previous.get("issued_at") or 0) + 1)
        record["encryption_public_key"] = new.encryption_public_key
        record["key_bundle"] = key_bundle_payload(new, issued_at)
        self.tester.broker.accounts[self.account_id] = record

    def block_bot(self) -> None:
        """Blocks the bot: whatever it sends this person is refused with ``403 blocked``."""
        self.tester.broker.blocked_by.add(self.account_id)

    def freeze(self) -> None:
        """The server admin switches this person's account off: whatever the bot sends them is
        refused with ``403 account_frozen`` (docs/protocol.md "Frozen accounts")."""
        self.tester.broker.frozen.add(self.account_id)

    def unfreeze(self) -> None:
        self.tester.broker.frozen.discard(self.account_id)

    def _open(self, envelopes: Iterable[MessageEnvelope]) -> list[Received]:
        opened: list[Received] = []
        for envelope in envelopes:
            if envelope.recipient_account_id != self.account_id:
                continue
            plaintext = self._decrypt(envelope)
            opened.append(Received(envelope, plaintext, _payload(plaintext)))
        return opened

    def _decrypt(self, envelope: MessageEnvelope) -> bytes:
        for keys in (self.keys, *reversed(self._old_keys)):
            try:
                return keys.decrypt_from_payload(envelope)
            except Exception:  # noqa: BLE001 — sealed to another key of this person, or to none
                continue
        raise AssertionError(
            f"the bot sealed message {envelope.message_id} to a key {self.name} does not have"
        )


@dataclass
class TestGroup:
    """A group on the fake broker, signed by its ``admin`` (``tester.group(...)``)."""

    __test__ = False

    tester: BotTester
    admin: Person
    document: GroupDocument
    people: list[Person] = field(default_factory=list)

    @property
    def group_id(self) -> str:
        return self.document.group_id

    def update(
        self,
        *,
        members: Sequence[Person] | None = None,
        title: str | None = None,
        archived: bool | None = None,
        bot: bool | None = None,
    ) -> GroupDocument:
        """The admin's next revision with what changed; the broker takes it now."""
        if members is not None:
            self.people = list(members)
        current = self.document
        document = sign_group_document(
            self.admin.keys,
            replace(
                current,
                revision=current.revision + 1,
                previous=group_document_hash(current),
                title=title if title is not None else current.title,
                archived=archived if archived is not None else current.archived,
                members=tuple(person.account_id for person in self.people),
                bot_account_id=(self.tester.account_id if bot else None)
                if bot is not None
                else current.bot_account_id,
                issued_at=int(time.time() * 1000),
            ),
        )
        self.document = document
        self.tester.broker.add_group_revision(document)
        return document

    def hand_over(self, to: Person, *, members: Sequence[Person] | None = None) -> GroupDocument:
        """The admin hands the group over to ``to`` (docs/protocol.md "Handing over to a new
        admin"): the next revision naming ``to``, signed by the admin it had; ``to`` signs from
        then on. ``members`` may only leave people out."""
        if members is not None:
            self.people = list(members)
        document = sign_group_hand_over(
            self.admin.keys,
            self.document,
            to.account_id,
            int(time.time() * 1000),
            None if members is None else [person.account_id for person in members],
        )
        self.document = document
        self.admin = to
        self.tester.broker.add_group_revision(document)
        return document


class BotTester:
    """Runs ``bot`` against a :class:`FakeBroker`: the bot's handlers, ``bot.send`` and
    ``bot.client`` work as in a running bot until ``close()`` (or the end of ``async with``).
    ``failures`` lists the ``(chat, error)`` of every handler that failed for good."""

    __test__ = False

    def __init__(
        self,
        bot: Bot,
        *,
        capabilities: Iterable[str] = DEFAULT_CAPABILITIES,
        label: str | None = None,
    ) -> None:
        self.bot = bot
        self.keys = AccountKeys.generate()
        self.broker = FakeBroker(self.keys, capabilities=capabilities)
        self.failures: list[tuple[Chat, Exception]] = []
        self.app = TaoBotApp(
            client=self.broker,
            keys=self.keys,
            label=label or bot.label,
            avatar_file=None,
            sent_profile_account_ids=set(),
            write_profile_state=lambda _profiles: None,
            max_concurrency=bot.max_concurrency,
            key_changed=self._key_changed,
        )
        self._previous: tuple[Any, Any] | None = None
        self._admin: Person | None = None
        self.start()

    @property
    def account_id(self) -> str:
        return self.keys.account_id

    def start(self) -> None:
        if self._previous is not None:
            return
        self._previous = (self.bot.client, self.bot._app)
        self.bot.client = self.broker
        self.bot._app = self.app
        self.bot._ready.set()
        self.bot._failure_listeners.append(self._failed)

    def close(self) -> None:
        if self._previous is None:
            return
        if self.bot._app is self.app:
            self.bot.client, self.bot._app = self._previous
        if self._failed in self.bot._failure_listeners:
            self.bot._failure_listeners.remove(self._failed)
        self._previous = None

    async def __aenter__(self) -> BotTester:
        self.start()
        return self

    async def __aexit__(self, *_: object) -> None:
        self.close()

    def __enter__(self) -> BotTester:
        self.start()
        return self

    def __exit__(self, *_: object) -> None:
        self.close()

    def person(self, name: str = "Person", *, kind: str = "person") -> Person:
        """A new account that has added the bot."""
        keys = AccountKeys.generate()
        self.broker.add_account(keys, name, kind=kind)
        return Person(self, keys, name)

    @property
    def admin(self) -> Person:
        """The server admin, who signs every group ``group()`` makes (made at first use)."""
        if self._admin is None:
            self._admin = self.person("Admin")
        return self._admin

    def group(
        self,
        title: str,
        members: Sequence[Person],
        *,
        admin: Person | None = None,
        bot: bool = True,
        group_id: str | None = None,
    ) -> TestGroup:
        """A group the admin (``tester.admin`` unless given) signed: ``members`` are its people —
        the admin is one only when listed — and the bot under test its bot unless ``bot=False``.
        The broker takes revision 1 now; the bot reads it when the first copy comes."""
        signer = admin or self.admin
        document = sign_group_document(
            signer.keys,
            GroupDocument(
                group_id=group_id or new_group_id(),
                revision=1,
                previous="",
                admin_account_id=signer.account_id,
                title=title,
                archived=False,
                members=tuple(person.account_id for person in members),
                bot_account_id=self.account_id if bot else None,
                issued_at=int(time.time() * 1000),
            ),
        )
        self.broker.add_group_revision(document)
        return TestGroup(self, signer, document, list(members))

    async def deliver(self, envelope: MessageEnvelope) -> None:
        """Hands ``envelope`` to the bot as the live socket would, and waits until it is answered
        and acknowledged (or dropped)."""
        await self.app.process_envelope(envelope, self.bot._handle_message)

    def expire_pins(self) -> None:
        """Makes the bot look up every contact's keys again at its next message."""
        self.app.pins.expire()

    @property
    def errors(self) -> list[Exception]:
        return [error for _chat, error in self.failures]

    def _failed(self, chat: Chat, error: Exception) -> None:
        self.failures.append((chat, error))

    def _key_changed(self, change: Any) -> Any:
        handler = self.bot._key_changed_handler
        return handler(change) if handler is not None else None


def _payload(plaintext: bytes) -> dict[str, Any] | None:
    try:
        value = json.loads(plaintext)
    except (ValueError, UnicodeDecodeError):
        return None
    return value if isinstance(value, dict) else None
