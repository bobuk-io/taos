"""The group code of docs/group-chats.md §6.1 on the shared vectors (``tests/group_vectors.json``,
also run by tao-core and the Apple clients): the canon of a document and of a leave, signing and
checking, what a device does with a document, the effective membership, the route of a copy, the
author at the time of the copy, who a copy is sealed for and the bot's history package."""

from __future__ import annotations

import importlib.util
import json
from pathlib import Path

import pytest

from tao_bot.crypto import AccountKeys
from tao_bot.groups import (
    CHAT_REVISION_REQUIRED_FROM_MS,
    ChatRevision,
    ChatRevisionVerdict,
    GroupDocument,
    GroupDocumentDecision,
    GroupHistoryEntry,
    GroupLeave,
    GroupLeaveRecord,
    GroupMembership,
    GroupMessageRef,
    GroupRevisionRecord,
    GroupTimelineItem,
    bot_history,
    canonical_group_document,
    canonical_group_leave,
    chat_revision_verdict,
    chat_route,
    effective_membership,
    group_addressed_to,
    group_document_decision,
    group_document_hash,
    group_recipients,
    is_group_id,
    is_valid_group_title,
    is_we_document,
    is_group_hand_over,
    member_at,
    new_group_id,
    next_we_document,
    seals_for_bot,
    sign_group_document,
    sign_group_hand_over,
    sign_group_leave,
    verify_group_document,
    verify_group_hand_over,
    verify_group_leave,
    verify_group_leave_current,
    we_member_at,
)
from tao_bot.protocol import b64decode
from tao_bot.rotation import KeyRotation, key_chain_from_json

HERE = Path(__file__).parent
VECTORS_TEXT = (HERE / "group_vectors.json").read_text(encoding="utf-8")
VECTORS = json.loads(VECTORS_TEXT)
REPO = HERE.parents[1]


def _chain(value: list | None) -> list[KeyRotation]:
    chain = key_chain_from_json(value)
    assert chain is not None
    return chain


def _ref(value: dict | None) -> GroupMessageRef | None:
    if value is None:
        return None
    return GroupMessageRef(value["author_account_id"], tuple(value["addressed_to"]))


def test_the_vectors_are_what_the_generator_writes_and_tao_core_has_the_same() -> None:
    spec = importlib.util.spec_from_file_location("make_group_vectors", HERE / "make_group_vectors.py")
    assert spec is not None and spec.loader is not None
    generator = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(generator)
    assert generator.render() == VECTORS_TEXT, "run tests/make_group_vectors.py"
    core_copy = REPO / "Client" / "tao-core" / "tests" / "vectors" / "group_vectors.json"
    if core_copy.exists():
        assert core_copy.read_text(encoding="utf-8") == VECTORS_TEXT
    swift_copy = REPO / "Client" / "TaoS" / "TaoS" / "TaoGroupVectors.swift"
    if swift_copy.exists():
        assert f'static let json = #"""\n{VECTORS_TEXT}"""#' in swift_copy.read_text(encoding="utf-8")


def test_canon_and_hash() -> None:
    for case in VECTORS["canon"]:
        document = GroupDocument.from_json(case["document"])
        assert canonical_group_document(document) == case["canonical"], case["name"]
        assert group_document_hash(document) == case["hash"], case["name"]
        assert GroupDocument.from_json(document.as_json()) == document
    for case in VECTORS["leave_canon"]:
        leave = GroupLeave.from_json(case["statement"])
        assert canonical_group_leave(case["group_id"], leave) == case["canonical"]


def test_signing_reproduces_the_admins_signatures() -> None:
    sign = VECTORS["sign"]
    keys = AccountKeys.from_private_key_bytes(
        signing_private_key=b64decode(sign["signing_private_key"]),
        encryption_private_key=b64decode(sign["encryption_private_key"]),
    )
    signed = sign_group_document(keys, GroupDocument.from_json(sign["document"]))
    assert signed.as_json() == sign["signed"]
    leave = sign_group_leave(keys, sign["leave"]["group_id"], sign["leave"]["revision"], sign["leave"]["issued_at"])
    assert leave.as_json() == sign["signed_leave"]
    with pytest.raises(ValueError, match="admin"):
        sign_group_document(AccountKeys.generate(), GroupDocument.from_json(sign["document"]))
    hand = sign["hand_over"]
    previous = GroupDocument.from_json(hand["previous"])
    handed = sign_group_hand_over(keys, previous, hand["new_admin_account_id"], hand["issued_at"])
    assert handed.as_json() == sign["signed_hand_over"]
    assert is_group_hand_over(handed, previous)
    with pytest.raises(ValueError, match="admin"):
        sign_group_hand_over(AccountKeys.generate(), previous, hand["new_admin_account_id"], hand["issued_at"])
    with pytest.raises(ValueError, match="rule"):
        sign_group_hand_over(keys, previous, previous.admin_account_id, hand["issued_at"])
    with pytest.raises(ValueError, match="rule"):
        sign_group_hand_over(keys, previous, hand["new_admin_account_id"], hand["issued_at"], ["somebody"])
    with pytest.raises(ValueError, match="rule"):
        sign_group_document(keys, GroupDocument.from_json({**sign["document"], "title": ""}))


@pytest.mark.parametrize("case", VECTORS["documents"], ids=lambda case: case["name"])
def test_document_verification(case: dict) -> None:
    document = GroupDocument.from_json(case["document"])
    chain = _chain(case.get("key_chain"))
    assert verify_group_document(document, case["signing_public_key"], chain) is case["valid"]


@pytest.mark.parametrize("case", VECTORS["leaves"], ids=lambda case: case["name"])
def test_leave_verification(case: dict) -> None:
    leave = GroupLeave.from_json(case["statement"])
    chain = _chain(case.get("key_chain"))
    assert verify_group_leave(case["group_id"], leave, case["signing_public_key"], chain) is case["valid"]


@pytest.mark.parametrize("case", VECTORS["leaves"], ids=lambda case: case["name"])
def test_leave_verification_of_a_statement_not_applied_yet(case: dict) -> None:
    # docs/protocol.md "Retired keys": only the leaver's current key.
    leave = GroupLeave.from_json(case["statement"])
    chain = _chain(case.get("key_chain"))
    assert verify_group_leave_current(case["group_id"], leave, case["signing_public_key"], chain) is case["current"]


@pytest.mark.parametrize("case", VECTORS["decisions"], ids=lambda case: case["name"])
def test_document_decision(case: dict) -> None:
    applied = GroupDocument.from_json(case["applied"]) if case["applied"] else None
    outcome = group_document_decision(
        GroupDocument.from_json(case["document"]),
        case["signing_public_key"],
        applied,
        case["server_admin_account_id"],
        _chain(case.get("admin_key_chain")),
        case.get("previous_admin_signing_public_key"),
        _chain(case.get("previous_admin_key_chain")),
    )
    assert outcome == GroupDocumentDecision(case["decision"])


@pytest.mark.parametrize("case", VECTORS["hand_overs"], ids=lambda case: case["name"])
def test_hand_over_verification(case: dict) -> None:
    document = GroupDocument.from_json(case["document"])
    previous = GroupDocument.from_json(case["previous"])
    chain = _chain(case.get("key_chain"))
    assert verify_group_hand_over(document, previous, case["signing_public_key"], chain) is case["valid"]
    if case["valid"]:
        # A hand-over is no document of the admin it names: only the previous admin's key holds.
        assert not verify_group_document(document, case["signing_public_key"], chain)


@pytest.mark.parametrize("case", VECTORS["effective"], ids=lambda case: case["name"])
def test_effective_membership(case: dict) -> None:
    membership = effective_membership(
        GroupDocument.from_json(case["document"]),
        [GroupLeave.from_json(leave) for leave in case["leaves"]],
        case["deleted"],
    )
    assert membership == GroupMembership(tuple(case["members"]), case["bot_account_id"])


def test_routes() -> None:
    for case in VECTORS["routes"]:
        route = chat_route(case["envelope_chat_id"], case["payload_chat"])
        assert (route.kind, route.group_id) == (case["route"], case["group_id"]), case
    # A payload whose chat is not a string never routes anywhere but drop.
    assert chat_route("we", 1).kind == "drop"
    assert chat_route(None, ["we"]).kind == "drop"


def test_member_at_the_time_of_the_copy() -> None:
    for chain in VECTORS["member_at"]:
        revisions = [GroupRevisionRecord.from_json(record) for record in chain["revisions"]]
        leaves = [GroupLeaveRecord.from_json(record) for record in chain["leaves"]]
        for case in chain["cases"]:
            assert (
                member_at(case["account_id"], case["server_sequence"], revisions, leaves)
                is case["member"]
            ), f"{chain['name']}: {case['name']}"


def test_chat_revision_verdicts() -> None:
    """docs/protocol.md "The chat's revision in a payload": the verdict on a group or We copy by
    the revision its payload names, not by the broker's ``server_sequence``."""
    assert VECTORS["chat_revision"]
    for chain in VECTORS["chat_revision"]:
        revisions = [GroupRevisionRecord.from_json(record) for record in chain["revisions"]]
        leaves = [GroupLeaveRecord.from_json(record) for record in chain["leaves"]]
        for case in chain["cases"]:
            named = ChatRevision.from_payload(case["chat_revision"])
            assert (named is None) == (case["chat_revision"] is None)
            verdict = chat_revision_verdict(
                case["author_account_id"],
                named,
                revisions,
                leaves,
                sent_at=case["sent_at"],
                required_from=case["required_from"],
            )
            assert verdict is ChatRevisionVerdict(case["verdict"]), f"{chain['name']}: {case['name']}"


def test_chat_revision_payload_form() -> None:
    document = GroupDocument.from_json(VECTORS["member_at"][0]["revisions"][2])
    named = ChatRevision.of(document)
    assert named.as_payload() == {"revision": document.revision, "hash": group_document_hash(document)}
    assert ChatRevision.from_payload(named.as_payload()) == named
    # Anything else in its place is no chat_revision at all.
    for value in (
        None,
        "7",
        {"revision": "7", "hash": "x"},
        {"revision": 7},
        {"hash": "x"},
        [7, "x"],
        {"revision": True, "hash": "x"},
    ):
        assert ChatRevision.from_payload(value) is None, value
    # 2026-12-28T00:00:00Z, two weeks after the clients that send it.
    assert CHAT_REVISION_REQUIRED_FROM_MS == 1_798_416_000_000


def test_we_member_at_the_time_of_the_copy() -> None:
    for chain in VECTORS["we_member_at"]:
        revisions = [GroupRevisionRecord.from_json(record) for record in chain["revisions"]]
        for case in chain["cases"]:
            assert (
                we_member_at(case["account_id"], case["server_sequence"], revisions) is case["member"]
            ), f"{chain['name']}: {case['name']}"


@pytest.mark.parametrize("case", VECTORS["seals_for_bot"], ids=lambda case: case["name"])
def test_seals_for_bot(case: dict) -> None:
    assert (
        seals_for_bot(case["kind"], case["addressed_to"], case["bot_account_id"], _ref(case["target"]))
        is case["seals"]
    )


@pytest.mark.parametrize("case", VECTORS["recipients"], ids=lambda case: case["name"])
def test_recipients(case: dict) -> None:
    membership = GroupMembership(
        tuple(case["membership"]["members"]), case["membership"]["bot_account_id"]
    )
    assert list(group_recipients(membership, case["own_account_id"], case["seal_for_bot"])) == case[
        "recipients"
    ]


@pytest.mark.parametrize("case", VECTORS["addressed_to"], ids=lambda case: case["name"])
def test_addressed_to(case: dict) -> None:
    addressed = group_addressed_to(
        case["sender_account_id"], case["mentioned"], case["bot_account_id"], _ref(case["thread_root"])
    )
    assert list(addressed) == case["addressed_to"]


@pytest.mark.parametrize("case", VECTORS["bot_history"], ids=lambda case: case["name"])
def test_bot_history(case: dict) -> None:
    timeline = [GroupTimelineItem.from_json(item) for item in case["timeline"]]
    history = bot_history(timeline, case["bot_account_id"])
    assert [entry.as_json() for entry in history] == case["history"]
    assert [GroupHistoryEntry.from_json(entry) for entry in case["history"]] == history


def test_titles_and_group_ids() -> None:
    for title in VECTORS["titles"]["valid"]:
        assert is_valid_group_title(title), title
    for title in VECTORS["titles"]["invalid"]:
        assert not is_valid_group_title(title), repr(title)
    for value in VECTORS["group_ids"]["valid"]:
        assert is_group_id(value), value
    for value in VECTORS["group_ids"]["invalid"]:
        assert not is_group_id(value), value
    fresh = {new_group_id() for _ in range(64)}
    assert len(fresh) == 64 and all(is_group_id(value) for value in fresh)


def test_a_document_of_the_wrong_shape_is_a_value_error() -> None:
    good = VECTORS["canon"][0]["document"]
    for broken in (
        {**good, "revision": "1"},
        {**good, "revision": True},
        {**good, "archived": "false"},
        {**good, "members": "a,b"},
        {**good, "members": [1, 2]},
        {key: value for key, value in good.items() if key != "group_id"},
    ):
        with pytest.raises(ValueError):
            GroupDocument.from_json(broken)
    # The bot and previous may come as null or empty: both read as none.
    assert GroupDocument.from_json({**good, "bot_account_id": ""}).bot_account_id is None
    assert GroupDocument.from_json({**good, "previous": None}).previous == ""


def test_the_we_document_chains_like_a_group() -> None:
    """docs/protocol.md "We's signed member list": the admin's client signs the next We list with
    the group code, and a member applies it by the same decision."""
    admin = AccountKeys.generate()
    anna, boris = AccountKeys.generate(), AccountKeys.generate()
    first = sign_group_document(
        admin, next_we_document(admin.account_id, [anna.account_id, admin.account_id, anna.account_id], 1000)
    )
    assert is_we_document(first) and first.revision == 1 and first.previous == ""
    assert first.members == tuple(sorted({admin.account_id, anna.account_id}))
    assert verify_group_document(first, admin.signing_public_key)
    second = sign_group_document(
        admin, next_we_document(admin.account_id, [boris.account_id], 2000, applied=first)
    )
    assert second.revision == 2 and second.previous == group_document_hash(first)
    assert (
        group_document_decision(second, admin.signing_public_key, first, admin.account_id)
        == GroupDocumentDecision.APPLY
    )
    assert group_recipients(effective_membership(second, []), boris.account_id, False) == (
        boris.account_id,
    )
    # Nobody in We is a list too; the one who signs is the admin, not a member.
    empty = sign_group_document(admin, next_we_document(admin.account_id, [], 3000, applied=second))
    assert verify_group_document(empty, admin.signing_public_key) and empty.members == ()
    with pytest.raises(ValueError):
        sign_group_document(anna, next_we_document(admin.account_id, [anna.account_id], 1000))
