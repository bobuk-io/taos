"""Groups, the shared code (docs/group-chats.md §4.1, §5.4, §6.1, §7.1): pure functions, the same
in tao-core (Rust, UniFFI and the C ABI) and in ``TaoCore.swift``; ``tests/group_vectors.json``
pins all three.

- The canon of a group document and of a leave statement, their signatures and the checks
  (``verify_group_document``, ``verify_group_leave``). We's member list is a group document too,
  with the id ``we`` (``is_we_document``): the same canon, signature, checks and decision.
- What a device does with a document it is handed (``group_document_decision``): the admin's
  signature, the group admin pin, the server admin pin, revisions only grow, ``previous`` chains.
- Handing a group (or We) over to a new admin (``verify_group_hand_over``, ``sign_group_hand_over``):
  the next revision names the new admin and is signed by the previous one; it moves nobody in and
  changes nothing else.
- The effective membership of a revision (``effective_membership``): its people and its bot minus
  valid leaves against that revision and deleted accounts.
- The route of a copy (``chat_route``): direct, We, a group, or dropped.
- Whether the author of a copy was a member when the broker stored it (``member_at``), and its We
  form (``we_member_at``): before We's first signed list the broker's word stands.
- Who a copy is sealed for (``group_recipients``): the people, and the bot only when
  ``seals_for_bot``; who a message is addressed to (``group_addressed_to``); and which messages the
  history package of a message addressed to the bot carries (``bot_history``).

Leaves and revisions handed to ``effective_membership`` and ``member_at`` must already be checked
(``verify_group_leave``, ``verify_group_document``): those two run per message and do no crypto.

A signer that reissued its keys (docs/protocol.md "Key rotation and device keys") is checked with
its ``key_chain``, as an envelope is (``rotation.envelope_chain_problem``): the chain must hold for
the account and its current key, and the signature verify under the current key, or under a retired
one when the document's or statement's ``issued_at`` is not later than that key's retirement. With
no chain the key must hash to the account id. That holds for the history only: the revision a device
applies as the latest, a hand-over, and a leave statement it has not applied yet must be signed by
the signer's current key (docs/protocol.md "Retired keys"; ``group_document_decision``,
``verify_group_leave_current``).

The rules of a document's shape are the broker's (``check_document_shape``), so a client never
refuses what the broker took: a title of 1–120 characters once trimmed, without control characters.
"""

from __future__ import annotations

import secrets
from collections.abc import Iterable, Mapping, Sequence
from dataclasses import dataclass, replace
from enum import StrEnum
from typing import TYPE_CHECKING, Any

from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey

from .protocol import BASE62_ALPHABET, b64decode, sha256_hex
from .rotation import KeyRotation, key_chain_problem, signing_keys

if TYPE_CHECKING:
    from .crypto import AccountKeys

GROUP_DOCUMENT_TAG = "tao-silence:group:v1"
GROUP_LEAVE_TAG = "tao-silence:group-leave:v1"
GROUP_ID_PREFIX = "grp_"
GROUP_ID_RANDOM_LENGTH = 22
WE_CHAT_ID = "we"
# The We document (docs/we-chat.md "Signed members", docs/protocol.md "We's signed member list") is
# a group document with this id and title, never archived and without a bot.
WE_TITLE = "We"
TITLE_MAX_LENGTH = 120
# An account id: the base62 SHA-256 of a signing key (42 or 43 characters); as the broker, any
# 1–200 base62 characters pass.
ACCOUNT_ID_MAX_LENGTH = 200
MAX_I64 = 2**63 - 1

MESSAGE_KIND = "tao-silence-message"
REACTION_KIND = "tao-silence-reaction"
EDIT_KIND = "tao-silence-edit"
DELETE_KIND = "tao-silence-delete"

_BASE62 = frozenset(BASE62_ALPHABET)
_HEX = frozenset("0123456789abcdef")


def is_group_id(value: object) -> bool:
    """``grp_`` and 22 base62 characters: never an account id (no ``_`` in base62) nor ``we``."""
    return (
        isinstance(value, str)
        and len(value) == len(GROUP_ID_PREFIX) + GROUP_ID_RANDOM_LENGTH
        and value.startswith(GROUP_ID_PREFIX)
        and all(ch in _BASE62 for ch in value[len(GROUP_ID_PREFIX) :])
    )


def new_group_id() -> str:
    """A fresh group id from the CSPRNG; the admin's client picks it before the first signature."""
    return GROUP_ID_PREFIX + "".join(
        secrets.choice(BASE62_ALPHABET) for _ in range(GROUP_ID_RANDOM_LENGTH)
    )


def _is_account_id(value: object) -> bool:
    return (
        isinstance(value, str)
        and 1 <= len(value) <= ACCOUNT_ID_MAX_LENGTH
        and all(ch in _BASE62 for ch in value)
    )


def _is_control(ch: str) -> bool:
    code = ord(ch)
    # Cc (line feeds, returns and NEL among them); a lone surrogate (JSON lets one through) is no
    # character and has no UTF-8.
    return code < 0x20 or 0x7F <= code <= 0x9F or 0xD800 <= code <= 0xDFFF


def is_valid_group_title(title: object) -> bool:
    """1–120 Unicode scalars once trimmed of white space, no control characters anywhere
    (docs/group-chats.md §4.1, the broker's rule). Emoji, joiners and other format characters are
    fine. The admin's client signs the title trimmed (``sign_group_document``)."""
    if not isinstance(title, str) or any(_is_control(ch) for ch in title):
        return False
    return 1 <= len(title.strip()) <= TITLE_MAX_LENGTH


def _int(value: object, name: str) -> int:
    if isinstance(value, bool) or not isinstance(value, int):
        raise ValueError(f"{name} must be an integer")
    return value


def _str(value: object, name: str) -> str:
    if not isinstance(value, str):
        raise ValueError(f"{name} must be a string")
    return value


def _optional_str(value: object, name: str) -> str | None:
    if value is None or value == "":
        return None
    return _str(value, name)


def _str_list(value: object, name: str) -> tuple[str, ...]:
    if value is None:
        return ()
    if not isinstance(value, list) or not all(isinstance(item, str) for item in value):
        raise ValueError(f"{name} must be a list of strings")
    return tuple(value)


@dataclass(frozen=True)
class GroupDocument:
    """One revision of a group as its admin signed it (docs/group-chats.md §4.1). ``members`` are
    the people, sorted by bytes; the bot is apart in ``bot_account_id``. ``previous`` is the hex
    SHA-256 of the previous revision's canon, empty for revision 1."""

    group_id: str
    revision: int
    previous: str
    admin_account_id: str
    title: str
    archived: bool
    members: tuple[str, ...]
    bot_account_id: str | None
    issued_at: int
    signature: str = ""

    @classmethod
    def from_json(cls, value: Mapping[str, Any]) -> GroupDocument:
        """The JSON form on the wire; ``ValueError`` when a field has the wrong type."""
        if not isinstance(value, Mapping):
            raise ValueError("a group document is a JSON object")
        archived = value.get("archived", False)
        if not isinstance(archived, bool):
            raise ValueError("archived must be a boolean")
        return cls(
            group_id=_str(value.get("group_id"), "group_id"),
            revision=_int(value.get("revision"), "revision"),
            previous=_optional_str(value.get("previous"), "previous") or "",
            admin_account_id=_str(value.get("admin_account_id"), "admin_account_id"),
            title=_str(value.get("title"), "title"),
            archived=archived,
            members=_str_list(value.get("members"), "members"),
            bot_account_id=_optional_str(value.get("bot_account_id"), "bot_account_id"),
            issued_at=_int(value.get("issued_at"), "issued_at"),
            signature=_optional_str(value.get("signature"), "signature") or "",
        )

    def as_json(self) -> dict[str, Any]:
        return {
            "group_id": self.group_id,
            "revision": self.revision,
            "previous": self.previous,
            "admin_account_id": self.admin_account_id,
            "title": self.title,
            "archived": self.archived,
            "members": list(self.members),
            "bot_account_id": self.bot_account_id,
            "issued_at": self.issued_at,
            "signature": self.signature,
        }


@dataclass(frozen=True)
class GroupLeave:
    """A member's signed statement that it leaves (docs/group-chats.md §4.1), against the revision
    it names. ``group_id`` is empty when the statement is listed under its group (``Group.leaves``),
    which then supplies it."""

    account_id: str
    revision: int
    issued_at: int
    signature: str = ""
    group_id: str = ""

    @classmethod
    def from_json(cls, value: Mapping[str, Any]) -> GroupLeave:
        if not isinstance(value, Mapping):
            raise ValueError("a leave statement is a JSON object")
        return cls(
            group_id=_optional_str(value.get("group_id"), "group_id") or "",
            account_id=_str(value.get("account_id"), "account_id"),
            revision=_int(value.get("revision"), "revision"),
            issued_at=_int(value.get("issued_at"), "issued_at"),
            signature=_optional_str(value.get("signature"), "signature") or "",
        )

    def as_json(self) -> dict[str, Any]:
        value: dict[str, Any] = {
            "account_id": self.account_id,
            "revision": self.revision,
            "issued_at": self.issued_at,
            "signature": self.signature,
        }
        if self.group_id:
            value["group_id"] = self.group_id
        return value


def canonical_group_document(document: GroupDocument) -> str:
    """What the admin signs: ten lines joined by ``\\n``, no trailing newline."""
    return "\n".join(
        [
            GROUP_DOCUMENT_TAG,
            f"group-id:{document.group_id}",
            f"revision:{document.revision}",
            f"previous:{document.previous}",
            f"admin-account-id:{document.admin_account_id}",
            f"title:{document.title}",
            f"archived:{'true' if document.archived else 'false'}",
            f"members:{','.join(document.members)}",
            f"bot-account-id:{document.bot_account_id or ''}",
            f"issued-at:{document.issued_at}",
        ]
    )


def group_document_hash(document: GroupDocument) -> str:
    """The lowercase hex SHA-256 of the canon: the next revision's ``previous``."""
    return sha256_hex(canonical_group_document(document).encode("utf-8"))


def canonical_group_leave(group_id: str, leave: GroupLeave) -> str:
    return "\n".join(
        [
            GROUP_LEAVE_TAG,
            f"group-id:{group_id}",
            f"account-id:{leave.account_id}",
            f"revision:{leave.revision}",
            f"issued-at:{leave.issued_at}",
        ]
    )


def is_we_document(document: GroupDocument) -> bool:
    """Whether ``document`` is the We document: the group id ``we``. Its shape is checked by
    ``is_well_formed_group_document`` like any other."""
    return document.group_id == WE_CHAT_ID


def is_well_formed_group_document(document: GroupDocument) -> bool:
    """The rules of docs/group-chats.md §4.1 a signature cannot vouch for: the id, a revision from 1
    with ``previous`` empty exactly on revision 1, the title, people sorted by bytes without
    repeats (empty only in an archived group), the bot apart from them, a positive ``issued_at``.

    The We document (``group_id`` ``we``) is titled ``We``, never archived, has no bot, and may list
    nobody: We is there whether or not anyone is in it."""
    we = is_we_document(document)
    if we:
        if document.title != WE_TITLE or document.archived or document.bot_account_id is not None:
            return False
    elif not is_group_id(document.group_id):
        return False
    if not 1 <= document.revision <= MAX_I64 or not 1 <= document.issued_at <= MAX_I64:
        return False
    if document.revision == 1:
        if document.previous != "":
            return False
    elif len(document.previous) != 64 or not all(ch in _HEX for ch in document.previous):
        return False
    if not _is_account_id(document.admin_account_id):
        return False
    if not is_valid_group_title(document.title):
        return False
    members = document.members
    if not members and not document.archived and not we:
        return False
    if not all(_is_account_id(member) for member in members):
        return False
    if any(members[i] >= members[i + 1] for i in range(len(members) - 1)):
        return False
    bot = document.bot_account_id
    if bot is not None and (not _is_account_id(bot) or bot in members):
        return False
    return True


def _verify(signing_public_key: str, message: str, signature: str) -> bool:
    try:
        Ed25519PublicKey.from_public_bytes(b64decode(signing_public_key)).verify(
            b64decode(signature), message.encode("utf-8")
        )
    except (ValueError, TypeError, InvalidSignature, UnicodeError):
        return False
    return True


def _signed_by_account(
    account_id: str,
    signing_public_key: str,
    key_chain: Sequence[KeyRotation],
    message: str,
    signature: str,
    issued_at: int,
    current_only: bool = False,
) -> bool:
    """``signature`` over ``message`` is ``account_id``'s: its chain holds for the account and its
    current key, and the signature verifies under the current key or under a retired key of the
    chain when ``issued_at`` is not later than that key's retirement. ``current_only``: under the
    current key alone (docs/protocol.md "Retired keys": what a device applies as the latest)."""
    if key_chain_problem(account_id, key_chain, signing_public_key) is not None:
        return False
    if current_only:
        return _verify(signing_public_key, message, signature)
    return any(
        (retired_at is None or issued_at <= retired_at) and _verify(key, message, signature)
        for key, retired_at in reversed(signing_keys(key_chain, signing_public_key))
    )


def verify_group_document(
    document: GroupDocument,
    admin_signing_public_key: str,
    key_chain: Sequence[KeyRotation] = (),
    *,
    current_only: bool = False,
) -> bool:
    """Rule 1 of docs/group-chats.md §4.1: the document is well formed and its admin signed it — the
    key is the one ``admin_account_id`` names (or its ``key_chain`` leads there) and the signature
    verifies over the canon. A revision of the history may be signed by a retired key of the chain
    in its time; ``current_only`` asks for the current key alone, as the latest revision must be
    (docs/protocol.md "Retired keys")."""
    return (
        bool(document.signature)
        and is_well_formed_group_document(document)
        and _signed_by_account(
            document.admin_account_id,
            admin_signing_public_key,
            key_chain,
            canonical_group_document(document),
            document.signature,
            document.issued_at,
            current_only,
        )
    )


def verify_group_leave(
    group_id: str,
    leave: GroupLeave,
    signing_public_key: str,
    key_chain: Sequence[KeyRotation] = (),
    *,
    current_only: bool = False,
) -> bool:
    """Rule 5: the statement is the leaver's own — its key (or ``key_chain``) is ``account_id``'s
    and signs the canon — and belongs to ``group_id``."""
    return (
        is_group_id(group_id)
        and leave.group_id in ("", group_id)
        and bool(leave.signature)
        and _is_account_id(leave.account_id)
        and 1 <= leave.revision <= MAX_I64
        and 1 <= leave.issued_at <= MAX_I64
        and _signed_by_account(
            leave.account_id,
            signing_public_key,
            key_chain,
            canonical_group_leave(group_id, leave),
            leave.signature,
            leave.issued_at,
            current_only,
        )
    )


def verify_group_leave_current(
    group_id: str,
    leave: GroupLeave,
    signing_public_key: str,
    key_chain: Sequence[KeyRotation] = (),
) -> bool:
    """``verify_group_leave`` for a statement the device has not applied yet: under the leaver's
    current key alone (docs/protocol.md "Retired keys"); one it applied stays."""
    return verify_group_leave(group_id, leave, signing_public_key, key_chain, current_only=True)


def sign_group_document(keys: AccountKeys, document: GroupDocument) -> GroupDocument:
    """The admin's client: ``document`` with its title trimmed and its people sorted and
    deduplicated, signed by ``keys``. ``ValueError`` when ``keys`` is not the document's admin or
    the document breaks a rule."""
    unsigned = replace(
        document,
        title=document.title.strip(),
        members=tuple(sorted(set(document.members))),
        bot_account_id=document.bot_account_id or None,
        signature="",
    )
    if unsigned.admin_account_id != keys.account_id:
        raise ValueError("only the group's admin signs its documents")
    if not is_well_formed_group_document(unsigned):
        raise ValueError("the group document breaks a rule of docs/group-chats.md §4.1")
    return replace(
        unsigned, signature=keys.sign(canonical_group_document(unsigned).encode("utf-8"))
    )


def next_we_document(
    admin_account_id: str,
    members: Iterable[str],
    issued_at: int,
    applied: GroupDocument | None = None,
) -> GroupDocument:
    """The unsigned next revision of the We document (docs/protocol.md "We's signed member list"):
    revision 1 when nothing is applied, else the applied one's next, chained to its hash; the people
    sorted by bytes without repeats. ``sign_group_document`` signs it."""
    return GroupDocument(
        group_id=WE_CHAT_ID,
        revision=applied.revision + 1 if applied else 1,
        previous=group_document_hash(applied) if applied else "",
        admin_account_id=admin_account_id,
        title=WE_TITLE,
        archived=False,
        members=tuple(sorted(set(members))),
        bot_account_id=None,
        issued_at=issued_at,
    )


def is_group_hand_over(document: GroupDocument, previous: GroupDocument) -> bool:
    """Whether ``document`` hands ``previous`` over to a new admin (docs/group-chats.md §4.1, "Handing
    a group over"): exactly the next revision, chained to ``previous``'s hash, of the same group or We, naming
    another admin, with the same title, archive and bot (or the bot dropped) and none but ``previous``'s
    people. It moves the group to the new admin and nobody in. No crypto: see
    ``verify_group_hand_over``."""
    return (
        document.group_id == previous.group_id
        and document.admin_account_id != previous.admin_account_id
        and document.revision == previous.revision + 1
        and document.previous == group_document_hash(previous)
        and document.title == previous.title
        and document.archived == previous.archived
        and document.bot_account_id in (None, previous.bot_account_id)
        and set(document.members) <= set(previous.members)
    )


def verify_group_hand_over(
    document: GroupDocument,
    previous: GroupDocument,
    previous_admin_signing_public_key: str,
    key_chain: Sequence[KeyRotation] = (),
    *,
    current_only: bool = False,
) -> bool:
    """A hand-over holds: ``document`` is well formed, hands ``previous`` over
    (``is_group_hand_over``), and ``previous``'s admin signed it — the key is the one
    ``previous.admin_account_id`` names (or its ``key_chain`` leads there); with ``current_only``,
    its current key (a hand-over applied as the latest revision)."""
    return (
        bool(document.signature)
        and is_well_formed_group_document(document)
        and is_group_hand_over(document, previous)
        and _signed_by_account(
            previous.admin_account_id,
            previous_admin_signing_public_key,
            key_chain,
            canonical_group_document(document),
            document.signature,
            document.issued_at,
            current_only,
        )
    )


def next_group_hand_over(
    previous: GroupDocument,
    new_admin_account_id: str,
    issued_at: int,
    members: Iterable[str] | None = None,
) -> GroupDocument:
    """The unsigned hand-over of ``previous`` to ``new_admin_account_id``: the next revision with the
    same title, archive and bot, and ``members`` (``previous``'s when none are given; fewer only — those
    who left against it, deleted accounts)."""
    return replace(
        previous,
        revision=previous.revision + 1,
        previous=group_document_hash(previous),
        admin_account_id=new_admin_account_id,
        members=tuple(sorted(set(previous.members if members is None else members))),
        issued_at=max(issued_at, previous.issued_at + 1),
        signature="",
    )


def sign_group_hand_over(
    keys: AccountKeys,
    previous: GroupDocument,
    new_admin_account_id: str,
    issued_at: int,
    members: Iterable[str] | None = None,
) -> GroupDocument:
    """The previous admin's client: ``previous`` handed over to ``new_admin_account_id``
    (``next_group_hand_over``), signed by ``keys``. ``ValueError`` when ``keys`` is not ``previous``'s
    admin or the result is not a hand-over."""
    if previous.admin_account_id != keys.account_id:
        raise ValueError("only the group's admin hands it over")
    unsigned = next_group_hand_over(previous, new_admin_account_id, issued_at, members)
    if not is_well_formed_group_document(unsigned) or not is_group_hand_over(unsigned, previous):
        raise ValueError("the hand-over breaks a rule of docs/group-chats.md §4.1")
    return replace(
        unsigned, signature=keys.sign(canonical_group_document(unsigned).encode("utf-8"))
    )


def sign_group_leave(
    keys: AccountKeys, group_id: str, revision: int, issued_at: int
) -> GroupLeave:
    """The leaving member's statement against ``revision``, signed by its own keys."""
    if not is_group_id(group_id) or not 1 <= revision <= MAX_I64 or not 1 <= issued_at <= MAX_I64:
        raise ValueError("a leave names a group id, a revision and issued_at")
    unsigned = GroupLeave(
        group_id=group_id, account_id=keys.account_id, revision=revision, issued_at=issued_at
    )
    return replace(
        unsigned, signature=keys.sign(canonical_group_leave(group_id, unsigned).encode("utf-8"))
    )


class GroupDocumentDecision(StrEnum):
    """What a device does with a document it is handed (docs/group-chats.md §4.1, rules 1–4)."""

    # Apply it: the next revision of a known group, or a new group (whose admin becomes the server
    # admin pin when the device has none yet).
    APPLY = "apply"
    # A new group from an admin other than the pinned server admin (rule 3): shown with the "another
    # admin manages this group" banner, sending paused until the user checks the code and accepts.
    FOREIGN_ADMIN = "foreign_admin"
    # The revision already applied, unchanged: nothing to do.
    SAME = "same"
    # Rule 1: malformed, or not signed by the key its admin's id names. Not applied; Activity log.
    INVALID = "invalid"
    # Rule 2: the group is pinned to another admin. Not applied.
    OTHER_GROUP_ADMIN = "other_group_admin"
    # Rule 4: a revision at or below the applied one. Not applied.
    ROLLBACK = "rollback"
    # Rule 4: exactly the next revision, but its ``previous`` is not the applied one's hash.
    PREVIOUS_MISMATCH = "previous_mismatch"
    # The applied revision's admin handed the group over to the admin this one names (rule 2 lets
    # it through): apply it, pin the group to the new admin, and move the server admin pin to it when
    # the previous admin held that pin.
    HAND_OVER = "hand_over"


def group_document_decision(
    document: GroupDocument,
    admin_signing_public_key: str,
    applied: GroupDocument | None = None,
    server_admin_account_id: str | None = None,
    admin_key_chain: Sequence[KeyRotation] = (),
    previous_admin_signing_public_key: str | None = None,
    previous_admin_key_chain: Sequence[KeyRotation] = (),
) -> GroupDocumentDecision:
    """``applied`` is the revision of this group the device holds (none for a group it has not
    seen); ``server_admin_account_id`` the admin of the first group it saw on this server;
    ``admin_key_chain`` the admin's ``key_chain`` when it reissued its keys.

    A document naming another admin than ``applied``'s is a hand-over only when ``applied``'s admin
    signed it: ``previous_admin_signing_public_key`` (and ``previous_admin_key_chain``) are that
    admin's keys. Without them, or when it does not hold, it is ``OTHER_GROUP_ADMIN``. The revision
    already applied is ``SAME`` before any signature is checked: a hand-over, once applied, is not
    signed by the admin it names — nor, after a rotation, by the admin's current key.

    Anything else is applied as the latest revision, so it must be signed by the admin's (for a
    hand-over: the previous admin's) **current** key; a retired key of the chain makes it
    ``INVALID`` (``OTHER_GROUP_ADMIN`` for a hand-over), whatever its ``issued_at`` says
    (docs/protocol.md "Retired keys")."""
    if (
        applied is not None
        and applied.group_id == document.group_id
        and applied.revision == document.revision
        and group_document_hash(applied) == group_document_hash(document)
    ):
        return GroupDocumentDecision.SAME
    if (
        applied is not None
        and applied.group_id == document.group_id
        and applied.admin_account_id != document.admin_account_id
    ):
        if previous_admin_signing_public_key and verify_group_hand_over(
            document, applied, previous_admin_signing_public_key, previous_admin_key_chain, current_only=True
        ):
            return GroupDocumentDecision.HAND_OVER
        return GroupDocumentDecision.OTHER_GROUP_ADMIN
    if not verify_group_document(document, admin_signing_public_key, admin_key_chain, current_only=True):
        return GroupDocumentDecision.INVALID
    if applied is None:
        if server_admin_account_id and document.admin_account_id != server_admin_account_id:
            return GroupDocumentDecision.FOREIGN_ADMIN
        return GroupDocumentDecision.APPLY
    if applied.group_id != document.group_id:
        return GroupDocumentDecision.INVALID
    if document.admin_account_id != applied.admin_account_id:
        return GroupDocumentDecision.OTHER_GROUP_ADMIN
    applied_hash = group_document_hash(applied)
    if document.revision <= applied.revision:
        return GroupDocumentDecision.ROLLBACK
    if document.revision == applied.revision + 1 and document.previous != applied_hash:
        return GroupDocumentDecision.PREVIOUS_MISMATCH
    return GroupDocumentDecision.APPLY


@dataclass(frozen=True)
class GroupMembership:
    """The effective membership of one revision: the people a copy goes to, and the bot."""

    members: tuple[str, ...]
    bot_account_id: str | None


def effective_membership(
    document: GroupDocument, leaves: Iterable[GroupLeave], deleted: Iterable[str] = ()
) -> GroupMembership:
    """``members`` of the revision minus the accounts with a (checked) leave against that very
    revision and minus deleted accounts; the bot likewise."""
    gone = set(deleted)
    gone.update(
        leave.account_id
        for leave in leaves
        if leave.revision == document.revision and leave.group_id in ("", document.group_id)
    )
    bot = document.bot_account_id
    return GroupMembership(
        members=tuple(member for member in document.members if member not in gone),
        bot_account_id=bot if bot and bot not in gone else None,
    )


@dataclass(frozen=True)
class ChatRoute:
    """Where a received copy belongs: ``direct``, ``we``, ``group`` (with ``group_id``) or
    ``drop`` (acknowledge and drop)."""

    kind: str
    group_id: str | None = None


def chat_route(envelope_chat_id: object, payload_chat: object) -> ChatRoute:
    """The generalization of ``TaoWe.route``: the broker's (on v2 the sender's, signed) ``chat_id``
    of the envelope and the payload's ``chat`` must agree. Neither set (or empty) is a direct
    message; both ``we`` is We; both the same well-formed group id is that group; anything else is
    dropped. Whether the group is known is the caller's to check."""
    envelope = envelope_chat_id if envelope_chat_id != "" else None
    payload = payload_chat if payload_chat != "" else None
    if envelope is None and payload is None:
        return ChatRoute("direct")
    if not isinstance(envelope, str) or envelope != payload:
        return ChatRoute("drop")
    if envelope == WE_CHAT_ID:
        return ChatRoute("we")
    if is_group_id(envelope):
        return ChatRoute("group", envelope)
    return ChatRoute("drop")


@dataclass(frozen=True)
class GroupRevisionRecord:
    """A revision with the broker's ``after_sequence`` (``GET /v1/groups/{id}/revisions``)."""

    document: GroupDocument
    after_sequence: int

    @classmethod
    def from_json(cls, value: Mapping[str, Any]) -> GroupRevisionRecord:
        return cls(GroupDocument.from_json(value), _int(value.get("after_sequence"), "after_sequence"))


@dataclass(frozen=True)
class GroupLeaveRecord:
    """A leave statement with the broker's ``after_sequence``."""

    leave: GroupLeave
    after_sequence: int

    @classmethod
    def from_json(cls, value: Mapping[str, Any]) -> GroupLeaveRecord:
        return cls(GroupLeave.from_json(value), _int(value.get("after_sequence"), "after_sequence"))


def member_at(
    account_id: str,
    server_sequence: int,
    revisions: Sequence[GroupRevisionRecord],
    leaves: Iterable[GroupLeaveRecord],
) -> bool:
    """Whether ``account_id`` was in the effective membership when the broker stored a copy at
    ``server_sequence`` (docs/group-chats.md §4.3). A revision or leave the broker accepted with
    ``after_sequence`` A is in force for the copies after it (sequence > A). The revision in force is
    the highest one accepted before the copy; a copy older than every known revision is judged by
    the oldest known one, unless that is revision 1 — before it there was no group."""
    if not revisions:
        return False
    ordered = sorted(revisions, key=lambda record: record.document.revision)
    in_force: GroupRevisionRecord | None = None
    for record in ordered:
        if record.after_sequence < server_sequence:
            in_force = record
    if in_force is None:
        if ordered[0].document.revision == 1:
            return False
        in_force = ordered[0]
    document = in_force.document
    if account_id not in document.members and account_id != document.bot_account_id:
        return False
    return not any(
        record.leave.account_id == account_id
        and record.leave.revision == document.revision
        and record.after_sequence < server_sequence
        for record in leaves
    )


def we_member_at(
    account_id: str, server_sequence: int, revisions: Sequence[GroupRevisionRecord]
) -> bool:
    """``member_at`` for We (docs/protocol.md "We's signed member list"): whether the author of a We
    copy stored at ``server_sequence`` was in We by the signed lists. We was there before its first
    signed list, and so was the broker's word: with no list known, or for a copy older than revision
    1, the author counts. A copy older than every known revision but a later one is judged by the
    oldest known, as a group's; We has no leave statements."""
    if not revisions:
        return True
    oldest = min(revisions, key=lambda record: record.document.revision)
    if oldest.document.revision == 1 and all(
        record.after_sequence >= server_sequence for record in revisions
    ):
        return True
    return member_at(account_id, server_sequence, revisions, ())


# docs/protocol.md "The chat's revision in a payload": a group or We payload without
# ``chat_revision`` that its author signed (``sent_at``) at or after this time is dropped;
# 2026-12-28T00:00:00Z, two weeks after the clients that send it.
CHAT_REVISION_REQUIRED_FROM_MS = 1_798_416_000_000


@dataclass(frozen=True)
class ChatRevision:
    """``chat_revision`` of a group or We payload: the revision of the member list the sender had
    applied when it sealed the copy, and the hex SHA-256 of that revision's canon. Inside the
    ciphertext: the broker neither sees nor changes it."""

    revision: int
    hash: str

    @classmethod
    def of(cls, document: GroupDocument) -> ChatRevision:
        return cls(document.revision, group_document_hash(document))

    @classmethod
    def from_payload(cls, value: object) -> ChatRevision | None:
        """The field as a payload carries it; None for anything that is not one."""
        if not isinstance(value, Mapping):
            return None
        revision, digest = value.get("revision"), value.get("hash")
        if isinstance(revision, bool) or not isinstance(revision, int) or not isinstance(digest, str):
            return None
        return cls(revision, digest)

    def as_payload(self) -> dict[str, Any]:
        return {"revision": self.revision, "hash": self.hash}


class ChatRevisionVerdict(StrEnum):
    """What a receiver does with a group or We copy by its ``chat_revision``
    (docs/group-chats.md §4.3)."""

    ACCEPT = "accept"
    """The author is in the named revision and, when that is older, in the applied one too."""
    LEGACY = "legacy"
    """No ``chat_revision`` from a sender that had none to give: judge it by ``server_sequence``."""
    HOLD = "hold"
    """The copy names a revision newer than the applied one: read the group again, keep it aside."""
    MISMATCH = "mismatch"
    """The named revision is held here with another hash: a forked member list. Drop."""
    NOT_MEMBER = "not_member"
    """The named revision does not list the author. Drop."""
    REMOVED = "removed"
    """The author is no longer in the group: removed, or left, after the revision it names. Drop,
    with a line in the chat."""
    OUTDATED = "outdated"
    """No ``chat_revision`` on a copy signed after the date it became mandatory. Drop, with a line."""


def chat_revision_verdict(
    author_account_id: str,
    chat_revision: ChatRevision | None,
    revisions: Sequence[GroupRevisionRecord],
    leaves: Iterable[GroupLeaveRecord],
    *,
    sent_at: int,
    required_from: int | None = None,
) -> ChatRevisionVerdict:
    """Whether the author of a group or We copy counts, by the ``chat_revision`` its payload names
    rather than by the broker's ``server_sequence``. ``revisions`` is the checked chain the device
    holds, the applied revision (``a``) the highest; ``leaves`` its checked leave statements.

    - No ``chat_revision``: ``LEGACY`` when no list is held (We before its first) or the copy was
      signed before ``required_from``; ``OUTDATED`` after it.
    - A revision ``r`` that is held: ``MISMATCH`` when the hash is not ``r``'s; ``NOT_MEMBER`` when
      ``r`` does not list the author; ``REMOVED`` when the author left against ``r``, or ``r`` is
      older than ``a`` and the author is not in ``a``'s effective membership; else ``ACCEPT``.
    - A revision that is not held: ``HOLD`` above ``a``; below it ``ACCEPT`` when the author is in
      ``a``'s effective membership, ``REMOVED`` when not.

    ``required_from`` defaults to ``CHAT_REVISION_REQUIRED_FROM_MS`` as it is when called."""
    if required_from is None:
        required_from = CHAT_REVISION_REQUIRED_FROM_MS
    if not revisions:
        return ChatRevisionVerdict.HOLD if chat_revision is not None else ChatRevisionVerdict.LEGACY
    if chat_revision is None:
        return ChatRevisionVerdict.LEGACY if sent_at < required_from else ChatRevisionVerdict.OUTDATED
    digest = chat_revision.hash
    if chat_revision.revision < 1 or len(digest) != 64 or not set(digest) <= _HEX:
        return ChatRevisionVerdict.MISMATCH
    applied = max(revisions, key=lambda record: record.document.revision).document
    statements = [record.leave for record in leaves]
    membership = effective_membership(applied, statements)
    in_applied = (
        author_account_id in membership.members or author_account_id == membership.bot_account_id
    )
    held = next(
        (record.document for record in revisions if record.document.revision == chat_revision.revision),
        None,
    )
    if held is None:
        if chat_revision.revision > applied.revision:
            return ChatRevisionVerdict.HOLD
        return ChatRevisionVerdict.ACCEPT if in_applied else ChatRevisionVerdict.REMOVED
    if group_document_hash(held) != digest:
        return ChatRevisionVerdict.MISMATCH
    if author_account_id not in held.members and author_account_id != held.bot_account_id:
        return ChatRevisionVerdict.NOT_MEMBER
    left_against_named = any(
        leave.account_id == author_account_id
        and leave.revision == held.revision
        and leave.group_id in ("", held.group_id)
        for leave in statements
    )
    if left_against_named or not in_applied:
        return ChatRevisionVerdict.REMOVED
    return ChatRevisionVerdict.ACCEPT


@dataclass(frozen=True)
class GroupMessageRef:
    """What a sender knows of a message another one refers to (the target of a reaction or edit,
    the root of a thread): its author and whom it was addressed to."""

    author_account_id: str
    addressed_to: tuple[str, ...] = ()


def seals_for_bot(
    kind: str,
    addressed_to: Iterable[str],
    bot_account_id: str | None,
    target: GroupMessageRef | None = None,
) -> bool:
    """docs/group-chats.md §7.1: whether the group's bot gets a copy. A message only when addressed
    to it; a reaction when its target is the bot's or was addressed to the bot; an edit when its
    target was addressed to the bot; a delete always; anything else never."""
    if not bot_account_id:
        return False
    if kind == MESSAGE_KIND:
        return bot_account_id in addressed_to
    if kind == REACTION_KIND:
        return target is not None and (
            target.author_account_id == bot_account_id or bot_account_id in target.addressed_to
        )
    if kind == EDIT_KIND:
        return target is not None and bot_account_id in target.addressed_to
    return kind == DELETE_KIND


def group_recipients(
    membership: GroupMembership, own_account_id: str, seal_for_bot: bool
) -> tuple[str, ...]:
    """The accounts a copy is sealed for, sorted: every person of the effective membership (the
    sender's own account among them, for its other devices) and the bot when ``seal_for_bot``. The
    bot sending seals for the people only. Empty when the sender is not a member."""
    bot = membership.bot_account_id
    if own_account_id not in membership.members and own_account_id != bot:
        return ()
    recipients = set(membership.members)
    if seal_for_bot and bot and own_account_id != bot:
        recipients.add(bot)
    return tuple(sorted(recipients))


def group_addressed_to(
    sender_account_id: str,
    mentioned: Iterable[str],
    bot_account_id: str | None,
    thread_root: GroupMessageRef | None = None,
) -> tuple[str, ...]:
    """``addressed_to`` of a message (docs/group-chats.md §5.4), sorted: the members picked in the
    ``@`` suggestion, plus the bot when the message replies in a thread whose root the bot wrote or
    was addressed to the bot. Never the sender itself."""
    addressed = {account for account in mentioned if account}
    if (
        bot_account_id
        and thread_root is not None
        and (
            thread_root.author_account_id == bot_account_id
            or bot_account_id in thread_root.addressed_to
        )
    ):
        addressed.add(bot_account_id)
    addressed.discard(sender_account_id)
    return tuple(sorted(addressed))


@dataclass(frozen=True)
class GroupHistoryEntry:
    """One message of the history package (``history``, docs/group-chats.md §5.4) in its current
    form: edits applied. ``attachments`` are the message's own, as its payload carries them (lazy
    group files with their keys)."""

    client_message_id: str
    author_account_id: str
    sent_at: int
    text: str
    thread_root_id: str | None = None
    attachments: list[Any] | None = None

    @classmethod
    def from_json(cls, value: Mapping[str, Any]) -> GroupHistoryEntry:
        if not isinstance(value, Mapping):
            raise ValueError("a history entry is a JSON object")
        attachments = value.get("attachments")
        if attachments is not None and not isinstance(attachments, list):
            raise ValueError("attachments must be a list")
        return cls(
            client_message_id=_str(value.get("client_message_id"), "client_message_id"),
            author_account_id=_str(value.get("author_account_id"), "author_account_id"),
            sent_at=_int(value.get("sent_at"), "sent_at"),
            text=_str(value.get("text", ""), "text"),
            thread_root_id=_optional_str(value.get("thread_root_id"), "thread_root_id"),
            attachments=attachments,
        )

    def as_json(self) -> dict[str, Any]:
        value: dict[str, Any] = {
            "client_message_id": self.client_message_id,
            "author_account_id": self.author_account_id,
            "sent_at": self.sent_at,
            "text": self.text,
        }
        if self.thread_root_id:
            value["thread_root_id"] = self.thread_root_id
        if self.attachments is not None:
            value["attachments"] = self.attachments
        return value


@dataclass(frozen=True)
class GroupTimelineItem:
    """A message of the group as the sender's device holds it, in order: the entry it would put in
    a history package, whom it was addressed to, and whether it was deleted (a tombstone kept or
    not, it never goes to the bot)."""

    entry: GroupHistoryEntry
    addressed_to: tuple[str, ...] = ()
    deleted: bool = False

    @classmethod
    def from_json(cls, value: Mapping[str, Any]) -> GroupTimelineItem:
        deleted = value.get("deleted", False)
        if not isinstance(deleted, bool):
            raise ValueError("deleted must be a boolean")
        return cls(
            entry=GroupHistoryEntry.from_json(value),
            addressed_to=_str_list(value.get("addressed_to"), "addressed_to"),
            deleted=deleted,
        )


def bot_history(
    timeline: Sequence[GroupTimelineItem], bot_account_id: str | None
) -> list[GroupHistoryEntry]:
    """The history package of a message addressed to the bot (docs/group-chats.md §7.1):
    ``timeline`` is the group as the sender's device holds it, in order, up to but not including
    that message. The package is every message after the last one somebody (not the bot itself)
    addressed to the bot, deleted ones left out; the whole timeline when there is no such message."""
    if not bot_account_id:
        return []
    start = 0
    for index, item in enumerate(timeline):
        if bot_account_id in item.addressed_to and item.entry.author_account_id != bot_account_id:
            start = index + 1
    return [item.entry for item in timeline[start:] if not item.deleted]


__all__ = [
    "CHAT_REVISION_REQUIRED_FROM_MS",
    "ChatRevision",
    "ChatRevisionVerdict",
    "ChatRoute",
    "DELETE_KIND",
    "EDIT_KIND",
    "GROUP_DOCUMENT_TAG",
    "GROUP_ID_PREFIX",
    "GROUP_LEAVE_TAG",
    "GroupDocument",
    "GroupDocumentDecision",
    "GroupHistoryEntry",
    "GroupLeave",
    "GroupLeaveRecord",
    "GroupMembership",
    "GroupMessageRef",
    "GroupRevisionRecord",
    "GroupTimelineItem",
    "MESSAGE_KIND",
    "REACTION_KIND",
    "bot_history",
    "canonical_group_document",
    "canonical_group_leave",
    "chat_revision_verdict",
    "chat_route",
    "effective_membership",
    "group_addressed_to",
    "group_document_decision",
    "group_document_hash",
    "group_recipients",
    "is_group_hand_over",
    "is_group_id",
    "is_valid_group_title",
    "is_well_formed_group_document",
    "member_at",
    "new_group_id",
    "next_group_hand_over",
    "next_we_document",
    "seals_for_bot",
    "sign_group_document",
    "sign_group_hand_over",
    "sign_group_leave",
    "verify_group_document",
    "verify_group_hand_over",
    "verify_group_leave",
    "verify_group_leave_current",
    "we_member_at",
]
