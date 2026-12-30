"""Groups for a key-holding bot (docs/group-chats.md §7, docs/python-bot-library.md "Groups").

The pure group code is ``tao_bot.groups`` (the same in tao-core and ``TaoCore.swift``). This module
is what a running bot keeps on top of it:

- ``GroupStore``: the groups the bot knows, as checked documents — per group its admin (pinned by
  the first document checked), every revision and leave statement with the broker's
  ``after_sequence``, the members' names — and the server admin pin (the admin of the first group
  the bot saw). It lives in the bot's state file under ``groups``; the members' keys are pinned with
  every other account's (``pinned_keys``).
- ``sync_groups``: ``GET /v1/groups`` checked document by document (rules 1–4 of docs/group-chats.md
  §4.1), the chain of revisions fetched for a group whose revision the bot sees for the first time,
  every leave statement checked under its leaver's key.
- ``GroupInfo``: the group as a handler sees it (``chat.group``, ``bot.groups``).

A group from an admin other than the pinned server admin (rule 3) is held aside and not answered
in until the operator accepts it (``bot.accept_group_admin``): a bot has nobody to compare safety
codes with.

After ``TAO_ADMIN_ACCOUNT_ID`` changes, a group moves to the new admin only by its previous admin's
hand-over (docs/protocol.md "Handing over to a new admin"): a revision naming the new admin, signed
by the previous one. The chain proves it; the group's admin pin follows it, and so does the server
admin pin when the previous admin held it (the earlier admin stays one whose groups are not foreign).
"""

from __future__ import annotations

import logging
from collections.abc import Awaitable, Callable, Iterable, Mapping
from dataclasses import dataclass, field, replace
from typing import Any

from .groups import (
    ChatRevision,
    ChatRevisionVerdict,
    GroupDocument,
    GroupDocumentDecision,
    GroupLeave,
    GroupLeaveRecord,
    GroupMembership,
    GroupRevisionRecord,
    chat_revision_verdict,
    effective_membership,
    group_document_decision,
    group_document_hash,
    is_group_hand_over,
    is_group_id,
    member_at,
    verify_group_document,
    verify_group_hand_over,
    verify_group_leave_current,
)
from .pins import KeyPins, KeyRecordRefused, PinnedContact

log = logging.getLogger(__name__)

# docs/protocol.md "Groups": the capability a broker with groups lists.
GROUPS_CAPABILITY = "groups"
# docs/protocol.md "Writing to a group": the copies one request carries at most.
MAX_GROUP_COPIES_PER_REQUEST = 1000
# A copy the broker delivered without ``server_sequence`` (it always sends one) is judged by the
# group as it is now.
LATEST_SEQUENCE = 2**63 - 1

ContactLookup = Callable[[str], Awaitable[PinnedContact | None]]


class GroupFeatureError(ValueError):
    """What a bot tried to send into a group is not in groups (docs/group-chats.md §8): a banner,
    buttons, a secret request or response, a read receipt, a live location, a call, a Mini App
    button. The message says which."""


class GroupUnavailable(RuntimeError):
    """The bot cannot write to this group now: it does not know it, it is not (or no longer) a
    member, the group is archived, or another admin manages it and the operator has not accepted
    that admin (``bot.accept_group_admin``). Final for the message being answered: it is
    acknowledged, and the reason logged."""


@dataclass(frozen=True)
class GroupsRevision:
    """The live socket's ``{"type": "groups", "revision": n}`` frame: the account's groups changed
    (docs/protocol.md "When groups change")."""

    revision: int

    @classmethod
    def from_payload(cls, value: Any) -> GroupsRevision | None:
        revision = value.get("revision") if isinstance(value, Mapping) else None
        if type(revision) is not int or revision < 0:
            return None
        return cls(revision)


@dataclass(frozen=True)
class GroupMember:
    """A member of a group: a person, or the group's bot."""

    account_id: str
    display_name: str = ""
    is_bot: bool = False

    @property
    def name(self) -> str:
        """The display name, else a short account id."""
        if self.display_name.strip():
            return self.display_name.strip()
        account_id = self.account_id
        return account_id if len(account_id) <= 12 else f"{account_id[:6]}…{account_id[-4:]}"


@dataclass(frozen=True)
class GroupInfo:
    """A group as the bot holds it now: its latest checked revision and its members (people and the
    bot, less those that left against that revision). ``member`` says whether this bot is one of
    them — only then can it write there."""

    group_id: str
    title: str
    revision: int
    admin_account_id: str
    archived: bool
    members: tuple[GroupMember, ...]
    bot_account_id: str | None
    member: bool

    @property
    def people(self) -> tuple[GroupMember, ...]:
        return tuple(member for member in self.members if not member.is_bot)

    def name_of(self, account_id: str) -> str:
        """The name of a member (or of someone who was one), else a short account id."""
        for member in self.members:
            if member.account_id == account_id:
                return member.name
        return GroupMember(account_id).name


@dataclass
class GroupRecord:
    """One group as the bot checked it: every revision it holds (each signed by the group's admin)
    and every leave statement (each signed by its leaver), with the broker's ``after_sequence``."""

    group_id: str
    admin_account_id: str
    revisions: list[GroupRevisionRecord]
    leaves: list[GroupLeaveRecord] = field(default_factory=list)
    names: dict[str, str] = field(default_factory=dict)

    @property
    def latest(self) -> GroupDocument:
        return max(self.revisions, key=lambda record: record.document.revision).document

    def membership(self) -> GroupMembership:
        """The effective membership of the latest revision (docs/group-chats.md §4.1)."""
        return effective_membership(self.latest, (record.leave for record in self.leaves))

    def member_at(self, account_id: str, server_sequence: int | None) -> bool:
        """Whether ``account_id`` was a member when the broker stored a copy at
        ``server_sequence`` (docs/group-chats.md §4.3)."""
        sequence = server_sequence if server_sequence is not None else LATEST_SEQUENCE
        return member_at(account_id, sequence, self.revisions, self.leaves)

    def revision_verdict(
        self, account_id: str, chat_revision: ChatRevision | None, sent_at: int
    ) -> ChatRevisionVerdict:
        """The verdict on a copy by the ``chat_revision`` its payload names (docs/group-chats.md
        §4.3), against the revisions and leaves this bot checked."""
        return chat_revision_verdict(
            account_id, chat_revision, self.revisions, self.leaves, sent_at=sent_at
        )

    @property
    def chat_revision(self) -> ChatRevision:
        """What the bot's own copies name: the latest revision it applied."""
        return ChatRevision.of(self.latest)

    def info(self, own_account_id: str) -> GroupInfo:
        document = self.latest
        membership = self.membership()
        members = [
            GroupMember(account_id, self.names.get(account_id, ""))
            for account_id in membership.members
        ]
        if membership.bot_account_id:
            members.append(
                GroupMember(
                    membership.bot_account_id,
                    self.names.get(membership.bot_account_id, ""),
                    is_bot=True,
                )
            )
        return GroupInfo(
            group_id=self.group_id,
            title=document.title,
            revision=document.revision,
            admin_account_id=document.admin_account_id,
            archived=document.archived,
            members=tuple(members),
            bot_account_id=document.bot_account_id,
            member=own_account_id in membership.members
            or own_account_id == membership.bot_account_id,
        )

    def knows_leave(self, leave: GroupLeave) -> bool:
        return any(
            record.leave.account_id == leave.account_id
            and record.leave.revision == leave.revision
            and record.leave.signature == leave.signature
            for record in self.leaves
        )

    def as_state(self) -> dict[str, Any]:
        state: dict[str, Any] = {
            "admin_account_id": self.admin_account_id,
            "revisions": [
                {**record.document.as_json(), "after_sequence": record.after_sequence}
                for record in sorted(self.revisions, key=lambda item: item.document.revision)
            ],
        }
        if self.leaves:
            state["leaves"] = [
                {**replace(record.leave, group_id=self.group_id).as_json(),
                 "after_sequence": record.after_sequence}
                for record in self.leaves
            ]
        if self.names:
            state["names"] = dict(sorted(self.names.items()))
        return state

    @classmethod
    def from_state(cls, group_id: str, value: Any) -> GroupRecord | None:
        """The record as ``as_state`` wrote it; None when it does not hold together (the group is
        read from the broker again)."""
        if not isinstance(value, Mapping) or not is_group_id(group_id):
            return None
        admin = value.get("admin_account_id")
        raw_revisions = value.get("revisions")
        if not isinstance(admin, str) or not isinstance(raw_revisions, list):
            return None
        try:
            revisions = [GroupRevisionRecord.from_json(item) for item in raw_revisions]
            leaves = [GroupLeaveRecord.from_json(item) for item in value.get("leaves") or []]
        except (ValueError, TypeError, AttributeError):
            return None
        # Revisions before a hand-over name the previous admin; the latest names the group's.
        if (
            not revisions
            or any(record.document.group_id != group_id for record in revisions)
            or max(revisions, key=lambda record: record.document.revision).document.admin_account_id
            != admin
        ):
            return None
        names = value.get("names")
        return cls(
            group_id=group_id,
            admin_account_id=admin,
            revisions=revisions,
            leaves=[record for record in leaves if record.leave.group_id in ("", group_id)],
            names={
                key: item
                for key, item in (names.items() if isinstance(names, Mapping) else ())
                if isinstance(key, str) and isinstance(item, str)
            },
        )


@dataclass
class GroupStore:
    """Everything the bot keeps about groups (the ``groups`` key of its state file)."""

    # The admin of the first group the bot applied on this server (rule 3 of docs/group-chats.md
    # §4.1): a new group from anyone else is held aside.
    server_admin_account_id: str | None = None
    # The account's groups revision the bot last read ``GET /v1/groups`` at.
    revision: int = 0
    groups: dict[str, GroupRecord] = field(default_factory=dict)
    # Groups from another admin, held aside: the latest document the broker showed for each.
    held: dict[str, GroupDocument] = field(default_factory=dict)
    # Groups whose other admin the operator accepted (``bot.accept_group_admin``).
    accepted: set[str] = field(default_factory=set)
    # Earlier server admins the pin moved from by a hand-over: their groups are not foreign either.
    former_server_admins: set[str] = field(default_factory=set)

    def is_known_admin(self, account_id: str) -> bool:
        """The pinned server admin, or one it moved from by a hand-over (or no pin yet)."""
        return (
            self.server_admin_account_id is None
            or account_id == self.server_admin_account_id
            or account_id in self.former_server_admins
        )

    def follow_hand_overs(self, revisions: Iterable[GroupRevisionRecord]) -> None:
        """Moves the server admin pin along the hand-overs of a checked chain (oldest first): a
        hand-over from the pinned admin pins the new one, the earlier staying known."""
        ordered = sorted(revisions, key=lambda record: record.document.revision)
        for before, after in zip(ordered, ordered[1:], strict=False):
            if (
                after.document.revision == before.document.revision + 1
                and after.document.admin_account_id != before.document.admin_account_id
                and self.server_admin_account_id == before.document.admin_account_id
            ):
                self.former_server_admins.add(before.document.admin_account_id)
                self.server_admin_account_id = after.document.admin_account_id
                self.former_server_admins.discard(after.document.admin_account_id)

    def get(self, group_id: str) -> GroupRecord | None:
        return self.groups.get(group_id)

    def info(self, group_id: str, own_account_id: str) -> GroupInfo | None:
        record = self.groups.get(group_id)
        return record.info(own_account_id) if record is not None else None

    def as_state(self) -> dict[str, Any]:
        state: dict[str, Any] = {"revision": self.revision}
        if self.server_admin_account_id:
            state["server_admin_account_id"] = self.server_admin_account_id
        if self.groups:
            state["groups"] = {
                group_id: record.as_state() for group_id, record in sorted(self.groups.items())
            }
        if self.held:
            state["held"] = {
                group_id: document.as_json() for group_id, document in sorted(self.held.items())
            }
        if self.accepted:
            state["accepted"] = sorted(self.accepted)
        if self.former_server_admins:
            state["former_server_admin_account_ids"] = sorted(self.former_server_admins)
        return state

    @classmethod
    def from_state(cls, value: Any) -> GroupStore:
        if not isinstance(value, Mapping):
            return cls()
        admin = value.get("server_admin_account_id")
        revision = value.get("revision")
        groups: dict[str, GroupRecord] = {}
        raw_groups = value.get("groups")
        for group_id, item in (raw_groups.items() if isinstance(raw_groups, Mapping) else ()):
            record = GroupRecord.from_state(group_id, item)
            if record is not None:
                groups[group_id] = record
        held: dict[str, GroupDocument] = {}
        raw_held = value.get("held")
        for group_id, item in (raw_held.items() if isinstance(raw_held, Mapping) else ()):
            try:
                document = GroupDocument.from_json(item)
            except (ValueError, TypeError):
                continue
            if document.group_id == group_id:
                held[group_id] = document
        accepted = value.get("accepted")
        former = value.get("former_server_admin_account_ids")
        return cls(
            former_server_admins={item for item in former if isinstance(item, str) and item}
            if isinstance(former, list)
            else set(),
            server_admin_account_id=admin if isinstance(admin, str) and admin else None,
            # Read again at the next start: what the file says is only what was last seen.
            revision=revision if type(revision) is int and revision >= 0 else 0,
            groups=groups,
            held=held,
            accepted={item for item in accepted if is_group_id(item)}
            if isinstance(accepted, list)
            else set(),
        )


async def document_decision(
    document: GroupDocument,
    applied: GroupDocument | None,
    server_admin_account_id: str | None,
    contact: ContactLookup,
    pins: KeyPins,
    now: Callable[[], float],
) -> GroupDocumentDecision:
    """``group_document_decision`` with the admin's key as the bot holds it (pinned, its key chain
    if it reissued its keys), and the applied revision's admin's when the document names another
    (a hand-over). A document that does not verify under a pin checked a while ago is tried once
    more after a fresh look at the admin's record: the admin may have reissued its keys since."""
    previous_admin = None
    if applied is not None and applied.admin_account_id != document.admin_account_id:
        previous_admin = await _contact_or_none(contact, applied.admin_account_id)
        if previous_admin is None:
            return GroupDocumentDecision.OTHER_GROUP_ADMIN
        return group_document_decision(
            document,
            "",
            applied,
            server_admin_account_id,
            (),
            previous_admin.signing_public_key,
            previous_admin.chain(),
        )
    admin = await _contact_or_none(contact, document.admin_account_id)
    if admin is None:
        return GroupDocumentDecision.INVALID
    decision = group_document_decision(
        document,
        admin.signing_public_key,
        applied,
        server_admin_account_id,
        admin.chain(),
    )
    if decision is GroupDocumentDecision.INVALID and admin.is_fresh(now()):
        pins.expire_one(document.admin_account_id)
        refreshed = await _contact_or_none(contact, document.admin_account_id)
        if refreshed is not None:
            decision = group_document_decision(
                document,
                refreshed.signing_public_key,
                applied,
                server_admin_account_id,
                refreshed.chain(),
            )
    return decision


async def _contact_or_none(contact: ContactLookup, account_id: str) -> PinnedContact | None:
    try:
        return await contact(account_id)
    except KeyRecordRefused as refused:
        log.warning("the keys of %s are not usable: %s", account_id, refused)
        return None


async def checked_chain(
    group_id: str,
    target: GroupDocument,
    target_after_sequence: int,
    chain: Mapping[str, Any],
    contact: ContactLookup,
) -> tuple[list[GroupRevisionRecord], list[GroupLeaveRecord]]:
    """The revisions and leave statements of ``GET /v1/groups/{id}/revisions`` that hold, up to
    ``target``: each revision signed by its own admin, or — a hand-over — by the admin of the
    revision right before it; each exactly following one ``previous`` names when its number is the
    next, and another admin's only through its hand-over (never across a gap); every leave statement
    signed by its leaver. ``target`` is always in, with ``target_after_sequence`` when the chain does
    not list it: the caller checked it, or the chain proves it (``chain_holds``)."""
    parsed: dict[int, GroupRevisionRecord] = {}
    for item in chain.get("revisions") or []:
        try:
            record = GroupRevisionRecord.from_json(item)
        except (ValueError, TypeError, AttributeError):
            continue
        if record.document.group_id == group_id and record.document.revision <= target.revision:
            parsed[record.document.revision] = record
    if target.revision not in parsed or group_document_hash(
        parsed[target.revision].document
    ) != group_document_hash(target):
        parsed[target.revision] = GroupRevisionRecord(target, target_after_sequence)
    revisions: dict[int, GroupRevisionRecord] = {}
    for number, record in parsed.items():
        document = record.document
        if group_document_hash(document) == group_document_hash(target) or await _revision_holds(
            document, parsed.get(number - 1), contact
        ):
            revisions[number] = record
        else:
            log.warning("group %s: revision %d left out, it does not hold", group_id, number)
    # Rule 4 inside the chain: a revision right after another names its hash; another admin's
    # revision only before its hand-over.
    ordered: list[GroupRevisionRecord] = []
    for number in sorted(revisions, reverse=True):
        record = revisions[number]
        if ordered:
            later = ordered[-1].document
            if (later.revision == number + 1 and later.previous != group_document_hash(record.document)) or (
                later.admin_account_id != record.document.admin_account_id
                and not is_group_hand_over(later, record.document)
            ):
                log.warning(
                    "group %s: revision %d left out, revision %d does not follow it",
                    group_id,
                    number,
                    later.revision,
                )
                continue
        ordered.append(record)
    ordered.reverse()
    leaves: list[GroupLeaveRecord] = []
    for item in chain.get("leaves") or []:
        try:
            statement = GroupLeaveRecord.from_json(item)
        except (ValueError, TypeError, AttributeError):
            continue
        if await leave_holds(group_id, statement.leave, contact):
            leaves.append(replace(statement, leave=replace(statement.leave, group_id=group_id)))
    return ordered, leaves


async def _revision_holds(
    document: GroupDocument,
    before: GroupRevisionRecord | None,
    contact: ContactLookup,
    *,
    current_only: bool = False,
) -> bool:
    """A revision of a chain holds: its admin signed it, or it hands ``before`` over and
    ``before``'s admin signed it — in its time, for the history; with ``current_only``, with the
    signer's current key (the latest revision, docs/protocol.md "Retired keys")."""
    if before is not None and before.document.admin_account_id != document.admin_account_id:
        previous_admin = await _contact_or_none(contact, before.document.admin_account_id)
        return previous_admin is not None and verify_group_hand_over(
            document,
            before.document,
            previous_admin.signing_public_key,
            previous_admin.chain(),
            current_only=current_only,
        )
    admin = await _contact_or_none(contact, document.admin_account_id)
    return admin is not None and verify_group_document(
        document, admin.signing_public_key, admin.chain(), current_only=current_only
    )


async def chain_holds(target: GroupDocument, ordered: list[GroupRevisionRecord], contact: ContactLookup) -> bool:
    """Whether a chain from ``checked_chain`` proves ``target``, which the caller could not check
    alone (a hand-over, or the revisions after one): the revision before it is in the chain and
    ``target`` holds after it, under its signer's current key (it becomes the latest revision)."""
    before = next(
        (record for record in ordered if record.document.revision == target.revision - 1), None
    )
    return before is not None and await _revision_holds(target, before, contact, current_only=True)


async def leave_holds(group_id: str, leave: GroupLeave, contact: ContactLookup) -> bool:
    """Rule 5: the statement is its leaver's own, under the key the bot holds for that account —
    its current key: callers check only statements the bot has not applied yet, and the ones it
    holds stay with its records (docs/protocol.md "Retired keys")."""
    leaver = await _contact_or_none(contact, leave.account_id)
    return leaver is not None and verify_group_leave_current(
        group_id, leave, leaver.signing_public_key, leaver.chain()
    )


def seed_pins(pins: KeyPins, members: Iterable[Any], own_account_id: str) -> None:
    """Pins the keys of the accounts a group lists that the bot has not pinned yet, from the
    ``members`` hint of ``GET /v1/groups`` (as an account lookup would, trust on first use), so a
    reply to a big group costs no lookup per member. A record that does not hold together is left
    for the lookup; a pinned account keeps its pin and its usual refresh."""
    for member in members:
        if not isinstance(member, Mapping):
            continue
        account_id = member.get("account_id")
        if not isinstance(account_id, str) or account_id == own_account_id or account_id in pins:
            continue
        try:
            pins.apply(account_id, dict(member))
        except KeyRecordRefused:
            continue


def member_names(members: Iterable[Any]) -> dict[str, str]:
    names: dict[str, str] = {}
    for member in members:
        if not isinstance(member, Mapping):
            continue
        account_id = member.get("account_id")
        name = member.get("display_name")
        if isinstance(account_id, str) and isinstance(name, str) and name:
            names[account_id] = name
    return names


__all__ = [
    "GROUPS_CAPABILITY",
    "GroupFeatureError",
    "GroupInfo",
    "GroupMember",
    "GroupRecord",
    "GroupStore",
    "GroupUnavailable",
    "GroupsRevision",
    "MAX_GROUP_COPIES_PER_REQUEST",
    "chain_holds",
]
