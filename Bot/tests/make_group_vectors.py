"""Writes ``tests/group_vectors.json`` and its copies in tao-core and in the Apple clients'
``TaoGroupVectors.swift`` (docs/group-chats.md §6.1): the shared vectors of the group code that the
bot library, tao-core and both Apple clients run.

Every expectation below is written by hand from docs/group-chats.md; only the keys, the signatures
and the hashes are computed. The keys come from fixed seeds and Ed25519 is deterministic, so a run
writes the same bytes every time (``test_groups.py`` checks that the file is this script's output).

    uv run python tests/make_group_vectors.py
"""

from __future__ import annotations

import hashlib
import json
import sys
from dataclasses import replace
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from tao_bot.crypto import AccountKeys  # noqa: E402
from tao_bot.groups import (  # noqa: E402
    GroupDocument,
    GroupLeave,
    canonical_group_document,
    canonical_group_leave,
    group_document_hash,
)
from tao_bot.protocol import BASE62_ALPHABET  # noqa: E402
from tao_bot.rotation import KeyRotation, canonical_of  # noqa: E402

BOT_TESTS = Path(__file__).resolve().parent
TAO_CORE_COPY = BOT_TESTS.parents[1] / "Client" / "tao-core" / "tests" / "vectors" / "group_vectors.json"
# The Apple clients embed the vectors (the iOS self-test has no repository to read) between these.
SWIFT_COPY = BOT_TESTS.parents[1] / "Client" / "TaoS" / "TaoS" / "TaoGroupVectors.swift"
SWIFT_OPEN = 'static let json = #"""\n'
SWIFT_CLOSE = '"""#'


T0 = 1_794_000_000_000
# When the rotated admin of the vectors reissued its keys.
T_ROTATION = T0 + 500_000


def keys_for(name: str) -> AccountKeys:
    seed = hashlib.sha256(f"tao-silence group vectors: {name}".encode()).digest()
    encryption = hashlib.sha256(f"tao-silence group vectors, encryption: {name}".encode()).digest()
    return AccountKeys.from_private_key_bytes(
        signing_private_key=seed, encryption_private_key=encryption
    )


def group_id_for(label: str) -> str:
    digest = hashlib.sha256(f"tao-silence group vectors, group: {label}".encode()).digest()
    return "grp_" + "".join(BASE62_ALPHABET[byte % 62] for byte in digest[:22])


def signed(keys: AccountKeys, document: GroupDocument) -> GroupDocument:
    """Signs the canon as it is — no checks, so malformed documents get a good signature too."""
    unsigned = replace(document, signature="")
    return replace(unsigned, signature=keys.sign(canonical_group_document(unsigned).encode()))


def signed_leave(keys: AccountKeys, group_id: str, leave: GroupLeave) -> GroupLeave:
    unsigned = replace(leave, signature="")
    return replace(unsigned, signature=keys.sign(canonical_group_leave(group_id, unsigned).encode()))


def build() -> dict[str, Any]:
    names = ["admin", "other_admin", "anna", "boris", "vera", "wika"]
    keys = {name: keys_for(name) for name in names}
    ids = {name: keys[name].account_id for name in names}
    admin, other_admin = ids["admin"], ids["other_admin"]
    anna, boris, vera, wika = ids["anna"], ids["boris"], ids["vera"], ids["wika"]

    def people(*accounts: str) -> tuple[str, ...]:
        return tuple(sorted(accounts))

    group = group_id_for("family")
    other_group = group_id_for("elsewhere")

    r1 = signed(
        keys["admin"],
        GroupDocument(
            group_id=group, revision=1, previous="", admin_account_id=admin, title="Family",
            archived=False, members=people(admin, anna, boris), bot_account_id=wika, issued_at=T0,
        ),
    )
    r2 = signed(
        keys["admin"],
        replace(
            r1, revision=2, previous=group_document_hash(r1), title="Семья 🏡",
            members=people(admin, anna, boris, vera), issued_at=T0 + 60_000,
        ),
    )
    r3 = signed(
        keys["admin"],
        replace(
            r2, revision=3, previous=group_document_hash(r2), members=people(admin, anna, vera),
            issued_at=T0 + 120_000,
        ),
    )
    r4_archived = signed(
        keys["admin"],
        replace(
            r3, revision=4, previous=group_document_hash(r3), archived=True, members=(),
            bot_account_id=None, issued_at=T0 + 180_000,
        ),
    )
    r2_other_content = signed(keys["admin"], replace(r2, title="Family 2"))
    r2_broken_chain = signed(
        keys["admin"], replace(r2, previous=hashlib.sha256(b"no such revision").hexdigest())
    )
    foreign = signed(
        keys["other_admin"],
        GroupDocument(
            group_id=other_group, revision=1, previous="", admin_account_id=other_admin,
            title="Not the admin's", archived=False, members=people(anna, other_admin),
            bot_account_id=None, issued_at=T0 + 30_000,
        ),
    )
    hijack = signed(
        keys["other_admin"],
        replace(
            r3, revision=4, previous=group_document_hash(r3), admin_account_id=other_admin,
            members=people(anna, other_admin), issued_at=T0 + 200_000,
        ),
    )
    forged_title = replace(r2, title="Family (changed after signing)")
    impostor = replace(r2, signature=signed(keys["other_admin"], r2).signature)

    def variant(**changes: Any) -> GroupDocument:
        return signed(keys["admin"], replace(r2, **changes))

    pk = {name: keys[name].signing_public_key for name in names}

    def doc_case(name: str, document: GroupDocument, key: str, valid: bool) -> dict[str, Any]:
        return {"name": name, "document": document.as_json(), "signing_public_key": key, "valid": valid}

    # An admin that reissued its keys once (docs/protocol.md "Key rotation and device keys"): its id
    # stays the hash of its first key, its key_chain leads to the new one.
    rotated_old = keys_for("rotated admin")
    rotated_new = keys_for("rotated admin, generation 1")
    rotated_id = rotated_old.account_id
    record = KeyRotation(
        generation=1, previous_signing_public_key=rotated_old.signing_public_key,
        signing_public_key=rotated_new.signing_public_key,
        encryption_public_key=rotated_new.encryption_public_key, issued_at=T_ROTATION,
        previous_signature="", signature="",
    )
    canon_of_record = canonical_of(rotated_id, record).encode()
    record = replace(
        record, previous_signature=rotated_old.sign(canon_of_record), signature=rotated_new.sign(canon_of_record)
    )
    chain = [record.as_json()]
    broken_chain = [replace(record, signature=record.previous_signature).as_json()]
    rotated_group = group_id_for("rotated")
    rotated_doc = GroupDocument(
        group_id=rotated_group, revision=1, previous="", admin_account_id=rotated_id, title="Rotated",
        archived=False, members=people(anna, rotated_id), bot_account_id=None, issued_at=T_ROTATION + 1000,
    )
    by_new_key = signed(rotated_new, rotated_doc)
    by_old_key_before = signed(rotated_old, replace(rotated_doc, issued_at=T_ROTATION - 1000))
    by_old_key_at = signed(rotated_old, replace(rotated_doc, issued_at=T_ROTATION))
    by_old_key_after = signed(rotated_old, rotated_doc)
    new_pk = rotated_new.signing_public_key
    rotated_hand_over = signed(
        rotated_new,
        replace(
            by_new_key, revision=2, previous=group_document_hash(by_new_key), admin_account_id=admin,
            issued_at=T_ROTATION + 5000,
        ),
    )
    # docs/protocol.md "Retired keys": the latest revision must be signed by the admin's current key.
    # Revision 2 by the old key, dated before the rotation (what a thief with the retired key signs),
    # the same revision signed again by the new key after the rotation (what the admin's client does),
    # and a hand-over by the old key, dated before the rotation.
    old_r2 = signed(
        rotated_old,
        replace(by_old_key_before, revision=2, previous=group_document_hash(by_old_key_before), issued_at=T_ROTATION - 500),
    )
    resigned_r2 = signed(
        rotated_new,
        replace(by_old_key_before, revision=2, previous=group_document_hash(by_old_key_before), issued_at=T_ROTATION + 3000),
    )
    old_hand_over = signed(
        rotated_old,
        replace(
            by_old_key_before, revision=2, previous=group_document_hash(by_old_key_before), admin_account_id=admin,
            issued_at=T_ROTATION - 500,
        ),
    )

    # We's member list (docs/protocol.md "We's signed member list"): a group document with the id
    # "we", titled "We", never archived, without a bot, and allowed to list nobody.
    we1 = signed(
        keys["admin"],
        GroupDocument(
            group_id="we", revision=1, previous="", admin_account_id=admin, title="We",
            archived=False, members=people(admin, anna, boris), bot_account_id=None, issued_at=T0 + 5_000,
        ),
    )
    we2 = signed(
        keys["admin"],
        replace(we1, revision=2, previous=group_document_hash(we1), members=people(admin, anna, vera), issued_at=T0 + 65_000),
    )
    we3_empty = signed(
        keys["admin"],
        replace(we2, revision=3, previous=group_document_hash(we2), members=(), issued_at=T0 + 125_000),
    )
    we_foreign = signed(
        keys["other_admin"], replace(we1, admin_account_id=other_admin, members=people(anna, other_admin))
    )

    def we_variant(**changes: Any) -> GroupDocument:
        return signed(keys["admin"], replace(we2, **changes))

    # Handing a group over to a new admin (docs/group-chats.md §4.1, "Передача группы"): the next
    # revision names the new admin and is signed by the previous one, moving nobody in.
    def hand_over(before: GroupDocument, by: str = "admin", **changes: Any) -> GroupDocument:
        document = replace(
            before, revision=before.revision + 1, previous=group_document_hash(before),
            admin_account_id=other_admin, issued_at=before.issued_at + 30_000,
        )
        return signed(keys[by], replace(document, **changes))

    h4 = hand_over(r3)
    h4_without_vera = hand_over(r3, members=people(admin, anna))
    h4_without_bot = hand_over(r3, bot_account_id=None)
    h4_by_new_admin = hand_over(r3, by="other_admin")
    h4_adds_boris = hand_over(r3, members=people(admin, anna, boris, vera))
    h4_renamed = hand_over(r3, title="Family, new admin")
    h4_archived = hand_over(r3, archived=True)
    h4_another_bot = hand_over(r3, bot_account_id=boris, members=people(admin, anna, vera))
    h4_same_admin = hand_over(r3, admin_account_id=admin)
    h4_broken_chain = hand_over(r3, previous=hashlib.sha256(b"no such revision").hexdigest())
    h3_over_r1 = hand_over(r1, revision=3, previous=group_document_hash(r2))
    x5 = signed(
        keys["other_admin"],
        replace(
            h4, revision=5, previous=group_document_hash(h4), members=people(admin, anna, boris, vera),
            issued_at=h4.issued_at + 60_000,
        ),
    )
    x5_by_old_admin = signed(keys["admin"], replace(x5, admin_account_id=admin))
    we_h3 = hand_over(we2)
    we_h3_adds = hand_over(we2, members=people(admin, anna, boris, vera))
    we_x4 = signed(
        keys["other_admin"],
        replace(we_h3, revision=4, previous=group_document_hash(we_h3), members=people(anna, boris), issued_at=we_h3.issued_at + 1),
    )

    documents = [
        doc_case("revision 1", r1, pk["admin"], True),
        doc_case("revision 2, a title in Cyrillic with an emoji", r2, pk["admin"], True),
        doc_case("revision 3, boris removed", r3, pk["admin"], True),
        doc_case("revision 4, archived, nobody left", r4_archived, pk["admin"], True),
        doc_case("another admin's own group", foreign, pk["other_admin"], True),
        doc_case("a 120-scalar title", variant(title="日" * 120), pk["admin"], True),
        doc_case("a title with a joiner sequence", variant(title="👨‍👩‍👧 Family"), pk["admin"], True),
        doc_case("checked with a key that is not the admin's", r1, pk["other_admin"], False),
        doc_case("the title changed after signing", forged_title, pk["admin"], False),
        doc_case("signed by another account in the admin's name", impostor, pk["admin"], False),
        doc_case("signed by another account, checked with its key", impostor, pk["other_admin"], False),
        doc_case("no signature", replace(r1, signature=""), pk["admin"], False),
        doc_case("a signature that is not base64url", replace(r1, signature="***"), pk["admin"], False),
        doc_case("members not sorted", variant(members=(vera, boris, anna, admin)), pk["admin"], False),
        doc_case("a member twice", variant(members=people(admin, anna, anna)), pk["admin"], False),
        doc_case("the bot among the people", variant(members=people(admin, anna, wika)), pk["admin"], False),
        doc_case("a member id that is not base62", variant(members=people(admin, "anna!")), pk["admin"], False),
        doc_case("an empty title", variant(title=""), pk["admin"], False),
        doc_case("a title of white space", variant(title="   "), pk["admin"], False),
        doc_case("a title with a line break", variant(title="Fam\nily"), pk["admin"], False),
        doc_case("a title with white space at its ends (the broker trims to count)", variant(title=" Family "), pk["admin"], True),
        doc_case("a title with a tab", variant(title="Fam\tily"), pk["admin"], False),
        doc_case("a member id of 201 characters", variant(members=people(admin, "a" * 201)), pk["admin"], False),
        doc_case("a title of 121 scalars", variant(title="a" * 121), pk["admin"], False),
        doc_case("revision 1 with a previous", variant(revision=1), pk["admin"], False),
        doc_case("revision 2 without a previous", variant(previous=""), pk["admin"], False),
        doc_case("previous in uppercase hex", variant(previous=r2.previous.upper()), pk["admin"], False),
        doc_case("revision 0", variant(revision=0, previous=""), pk["admin"], False),
        doc_case("issued_at 0", variant(issued_at=0), pk["admin"], False),
        doc_case("a group id one character short", variant(group_id=group[:-1]), pk["admin"], False),
        doc_case("nobody in a group that is not archived", variant(members=()), pk["admin"], False),
        doc_case("We, revision 1", we1, pk["admin"], True),
        doc_case("We, revision 2, boris out and vera in", we2, pk["admin"], True),
        doc_case("We with nobody in it", we3_empty, pk["admin"], True),
        doc_case("We checked with a key that is not the admin's", we1, pk["other_admin"], False),
        doc_case("We under another title", we_variant(title="Family"), pk["admin"], False),
        doc_case("We titled in lowercase", we_variant(title="we"), pk["admin"], False),
        doc_case("We with white space around its title", we_variant(title=" We "), pk["admin"], False),
        doc_case("We archived", we_variant(archived=True), pk["admin"], False),
        doc_case("We with a bot", we_variant(bot_account_id=wika), pk["admin"], False),
        doc_case("We with members not sorted", we_variant(members=(vera, anna, admin)), pk["admin"], False),
        doc_case("an id of WE", we_variant(group_id="WE"), pk["admin"], False),
        {**doc_case("a rotated admin, its new key", by_new_key, new_pk, True), "key_chain": chain},
        {**doc_case("a rotated admin, its old key before the rotation", by_old_key_before, new_pk, True), "key_chain": chain},
        {**doc_case("a rotated admin, its old key at the rotation", by_old_key_at, new_pk, True), "key_chain": chain},
        {**doc_case("a rotated admin, its old key after the rotation", by_old_key_after, new_pk, False), "key_chain": chain},
        {**doc_case("a rotated admin's new key without its chain", by_new_key, new_pk, False), "key_chain": []},
        {**doc_case("a rotated admin with a chain that does not hold", by_new_key, new_pk, False), "key_chain": broken_chain},
        {**doc_case("a chain offered with a key it does not end at", by_new_key, rotated_old.signing_public_key, False), "key_chain": chain},
    ]

    def hand_over_case(
        name: str, document: GroupDocument, previous: GroupDocument, key: str, valid: bool
    ) -> dict[str, Any]:
        return {
            "name": name, "document": document.as_json(), "previous": previous.as_json(),
            "signing_public_key": key, "valid": valid,
        }

    hand_overs = [
        hand_over_case("revision 3 handed to another admin", h4, r3, pk["admin"], True),
        hand_over_case("handed over without vera, who left", h4_without_vera, r3, pk["admin"], True),
        hand_over_case("handed over without the bot", h4_without_bot, r3, pk["admin"], True),
        hand_over_case("We handed over", we_h3, we2, pk["admin"], True),
        hand_over_case("checked with the new admin's key", h4, r3, pk["other_admin"], False),
        hand_over_case("signed by the new admin", h4_by_new_admin, r3, pk["other_admin"], False),
        hand_over_case("signed by the new admin, checked with the previous one's key", h4_by_new_admin, r3, pk["admin"], False),
        hand_over_case("a member added on the way", h4_adds_boris, r3, pk["admin"], False),
        hand_over_case("renamed on the way", h4_renamed, r3, pk["admin"], False),
        hand_over_case("archived on the way", h4_archived, r3, pk["admin"], False),
        hand_over_case("another bot on the way", h4_another_bot, r3, pk["admin"], False),
        hand_over_case("the same admin again", h4_same_admin, r3, pk["admin"], False),
        hand_over_case("not chained to the previous revision", h4_broken_chain, r3, pk["admin"], False),
        hand_over_case("a revision skipped", h3_over_r1, r1, pk["admin"], False),
        hand_over_case("against another revision than its previous", h4, r2, pk["admin"], False),
        hand_over_case("We with a member added on the way", we_h3_adds, we2, pk["admin"], False),
        hand_over_case("the title changed after signing", replace(h4, title="Changed"), r3, pk["admin"], False),
        {**hand_over_case("a rotated admin hands over, its new key", rotated_hand_over, by_new_key, new_pk, True), "key_chain": chain},
        {**hand_over_case("a rotated admin's hand-over without its chain", rotated_hand_over, by_new_key, new_pk, False), "key_chain": []},
    ]

    boris_leaves_r2 = signed_leave(
        keys["boris"], group, GroupLeave(account_id=boris, revision=2, issued_at=T0 + 90_000)
    )
    vera_leaves_r3 = signed_leave(
        keys["vera"], group, GroupLeave(account_id=vera, revision=3, issued_at=T0 + 150_000)
    )
    vera_leaves_r3_with_id = replace(vera_leaves_r3, group_id=group)
    boris_leaves_r1 = signed_leave(
        keys["boris"], group, GroupLeave(account_id=boris, revision=1, issued_at=T0 + 10_000)
    )
    anna_leaves_r1 = signed_leave(
        keys["anna"], group, GroupLeave(account_id=anna, revision=1, issued_at=T0 + 20_000)
    )
    wika_leaves_r2 = signed_leave(
        keys["wika"], group, GroupLeave(account_id=wika, revision=2, issued_at=T0 + 95_000)
    )
    anna_by_boris = signed_leave(
        keys["boris"], group, GroupLeave(account_id=anna, revision=2, issued_at=T0 + 91_000)
    )
    boris_r2_elsewhere = signed_leave(
        keys["boris"],
        other_group,
        GroupLeave(account_id=boris, revision=2, issued_at=T0 + 92_000, group_id=other_group),
    )

    rotated_leave = signed_leave(
        rotated_new, rotated_group, GroupLeave(account_id=rotated_id, revision=1, issued_at=T_ROTATION + 2000)
    )
    rotated_leave_late = signed_leave(
        rotated_old, rotated_group, GroupLeave(account_id=rotated_id, revision=1, issued_at=T_ROTATION + 2000)
    )
    rotated_leave_early = signed_leave(
        rotated_old, rotated_group, GroupLeave(account_id=rotated_id, revision=1, issued_at=T_ROTATION - 2000)
    )

    def leave_case(
        name: str, group_id: str, leave: GroupLeave, key: str, valid: bool, current: bool | None = None
    ) -> dict[str, Any]:
        # `current`: what the check of a statement not applied yet says (docs/protocol.md "Retired
        # keys": only the leaver's current key); the same as `valid` but for a retired key.
        return {
            "name": name, "group_id": group_id, "statement": leave.as_json(),
            "signing_public_key": key, "valid": valid, "current": valid if current is None else current,
        }

    leaves = [
        leave_case("boris leaves revision 2", group, boris_leaves_r2, pk["boris"], True),
        leave_case("vera leaves revision 3, the group named inside", group, vera_leaves_r3_with_id, pk["vera"], True),
        leave_case("anna's leave signed by boris, checked with anna's key", group, anna_by_boris, pk["anna"], False),
        leave_case("anna's leave signed by boris, checked with boris's key", group, anna_by_boris, pk["boris"], False),
        leave_case("boris's leave checked for another group", other_group, boris_leaves_r2, pk["boris"], False),
        leave_case("a statement naming another group", group, boris_r2_elsewhere, pk["boris"], False),
        leave_case("the revision changed after signing", group, replace(boris_leaves_r2, revision=3), pk["boris"], False),
        leave_case("no signature", group, replace(boris_leaves_r2, signature=""), pk["boris"], False),
        {**leave_case("a rotated member, its new key", rotated_group, rotated_leave, new_pk, True), "key_chain": chain},
        {**leave_case("a rotated member, its old key after the rotation", rotated_group, rotated_leave_late, new_pk, False), "key_chain": chain},
        {
            **leave_case("a rotated member, its old key before the rotation", rotated_group, rotated_leave_early, new_pk, True, False),
            "key_chain": chain,
        },
    ]

    def decision(
        name: str, document: GroupDocument, key: str, applied: GroupDocument | None,
        server_admin: str | None, outcome: str, previous_key: str | None = None,
    ) -> dict[str, Any]:
        case = {
            "name": name, "document": document.as_json(), "signing_public_key": key,
            "applied": applied.as_json() if applied else None,
            "server_admin_account_id": server_admin, "decision": outcome,
        }
        if previous_key is not None:
            case["previous_admin_signing_public_key"] = previous_key
        return case

    decisions = [
        decision("a first group on a server with no pin yet", r1, pk["admin"], None, None, "apply"),
        decision("a new group from the pinned server admin", r1, pk["admin"], None, admin, "apply"),
        decision("a new group from another admin", foreign, pk["other_admin"], None, admin, "foreign_admin"),
        decision("another admin's group with no pin yet", foreign, pk["other_admin"], None, None, "apply"),
        decision("the next revision", r2, pk["admin"], r1, admin, "apply"),
        decision("a revision skipped: no chain asked", r3, pk["admin"], r1, admin, "apply"),
        decision("the applied revision again", r2, pk["admin"], r2, admin, "same"),
        decision("an older revision", r1, pk["admin"], r2, admin, "rollback"),
        decision("the applied revision number, other content", r2_other_content, pk["admin"], r2, admin, "rollback"),
        decision("the next revision on another previous", r2_broken_chain, pk["admin"], r1, admin, "previous_mismatch"),
        decision("a broken previous with nothing applied", r2_broken_chain, pk["admin"], None, admin, "apply"),
        decision("the group signed over by another admin", hijack, pk["other_admin"], r3, admin, "other_group_admin"),
        decision("a forged title", forged_title, pk["admin"], r1, admin, "invalid"),
        decision("an impostor's signature", impostor, pk["admin"], r1, admin, "invalid"),
        decision("archived by its admin", r4_archived, pk["admin"], r3, admin, "apply"),
        decision("We's first list on a server with no pin yet", we1, pk["admin"], None, None, "apply"),
        decision("We's first list from the pinned server admin", we1, pk["admin"], None, admin, "apply"),
        decision("We's first list from another admin", we_foreign, pk["other_admin"], None, admin, "foreign_admin"),
        decision("We's next list", we2, pk["admin"], we1, admin, "apply"),
        decision("We's list again", we2, pk["admin"], we2, admin, "same"),
        decision("We's older list", we1, pk["admin"], we2, admin, "rollback"),
        decision("We's list signed over by another admin", signed(keys["other_admin"], replace(we2, admin_account_id=other_admin)), pk["other_admin"], we1, admin, "other_group_admin"),
        decision("We's list against a group's revision", we2, pk["admin"], r1, admin, "invalid"),
        decision("a group's revision against We's list", r2, pk["admin"], we1, admin, "invalid"),
        {**decision("a rotated admin's new group, checked with its chain", by_new_key, new_pk, None, None, "apply"), "admin_key_chain": chain},
        {**decision("a rotated admin's new group without its chain", by_new_key, new_pk, None, None, "invalid"), "admin_key_chain": []},
        decision("a hand-over from the group's admin", h4, pk["other_admin"], r3, admin, "hand_over", pk["admin"]),
        decision("a hand-over from the group's admin, the server pinned to the new one", h4, pk["other_admin"], r3, other_admin, "hand_over", pk["admin"]),
        decision("a hand-over without the previous admin's key", h4, pk["other_admin"], r3, admin, "other_group_admin"),
        decision("a hand-over checked with the new admin's key as the previous one's", h4, pk["other_admin"], r3, admin, "other_group_admin", pk["other_admin"]),
        decision("a hand-over signed by the new admin", h4_by_new_admin, pk["other_admin"], r3, admin, "other_group_admin", pk["admin"]),
        decision("a hand-over that adds a member", h4_adds_boris, pk["other_admin"], r3, admin, "other_group_admin", pk["admin"]),
        decision("a hand-over that renames", h4_renamed, pk["other_admin"], r3, admin, "other_group_admin", pk["admin"]),
        decision("a hand-over over a skipped revision", h4, pk["other_admin"], r2, admin, "other_group_admin", pk["admin"]),
        decision("a hand-over with nothing applied", h4, pk["other_admin"], None, admin, "invalid", pk["admin"]),
        decision("the hand-over again once applied", h4, pk["other_admin"], h4, other_admin, "same", pk["admin"]),
        decision("the new admin's next revision", x5, pk["other_admin"], h4, other_admin, "apply"),
        decision("the previous admin's revision after the hand-over", x5_by_old_admin, pk["admin"], h4, admin, "other_group_admin", pk["other_admin"]),
        decision("an older revision after the hand-over", r3, pk["admin"], h4, other_admin, "other_group_admin", pk["other_admin"]),
        decision("We handed over", we_h3, pk["other_admin"], we2, admin, "hand_over", pk["admin"]),
        decision("We handed over with a member added", we_h3_adds, pk["other_admin"], we2, admin, "other_group_admin", pk["admin"]),
        decision("We's next list from the new admin", we_x4, pk["other_admin"], we_h3, other_admin, "apply"),
        {**decision("a rotated admin hands over", rotated_hand_over, pk["admin"], by_new_key, rotated_id, "hand_over", new_pk), "previous_admin_key_chain": chain},
        {
            **decision("a rotated admin's new group under its old key, dated before the rotation", by_old_key_before, new_pk, None, None, "invalid"),
            "admin_key_chain": chain,
        },
        {
            **decision("a rotated admin's revision under its old key, already applied", by_old_key_before, new_pk, by_old_key_before, rotated_id, "same"),
            "admin_key_chain": chain,
        },
        {
            **decision("a rotated admin's next revision under its old key, dated before the rotation", old_r2, new_pk, by_old_key_before, rotated_id, "invalid"),
            "admin_key_chain": chain,
        },
        {
            **decision("a rotated admin's revision signed again under its new key", resigned_r2, new_pk, by_old_key_before, rotated_id, "apply"),
            "admin_key_chain": chain,
        },
        {
            **decision("a rotated admin hands over under its old key, dated before the rotation", old_hand_over, pk["admin"], by_old_key_before, rotated_id, "other_group_admin", new_pk),
            "previous_admin_key_chain": chain,
        },
    ]

    def effective(
        name: str, document: GroupDocument, leave_list: list[GroupLeave], deleted: list[str],
        members: tuple[str, ...], bot: str | None,
    ) -> dict[str, Any]:
        return {
            "name": name, "document": document.as_json(),
            "leaves": [leave.as_json() for leave in leave_list], "deleted": deleted,
            "members": list(members), "bot_account_id": bot,
        }

    effective_cases = [
        effective("revision 2 as signed", r2, [], [], people(admin, anna, boris, vera), wika),
        effective("boris left revision 2", r2, [boris_leaves_r2], [], people(admin, anna, vera), wika),
        effective("a leave against revision 1 does not touch revision 2", r2, [boris_leaves_r1], [], people(admin, anna, boris, vera), wika),
        effective("a leave of another group does not count", r2, [boris_r2_elsewhere], [], people(admin, anna, boris, vera), wika),
        effective("vera's account was deleted", r3, [], [vera], people(admin, anna), wika),
        effective("the bot left", r2, [wika_leaves_r2], [], people(admin, anna, boris, vera), None),
        effective("the bot's account was deleted", r2, [], [wika], people(admin, anna, boris, vera), None),
        effective("archived", r4_archived, [], [], (), None),
        effective("We as signed", we2, [], [], people(admin, anna, vera), None),
        effective("We with vera's account deleted", we2, [], [vera], people(admin, anna), None),
        effective("We with nobody in it", we3_empty, [], [], (), None),
    ]

    routes = [
        {"envelope_chat_id": None, "payload_chat": None, "route": "direct", "group_id": None},
        {"envelope_chat_id": "", "payload_chat": None, "route": "direct", "group_id": None},
        {"envelope_chat_id": None, "payload_chat": "", "route": "direct", "group_id": None},
        {"envelope_chat_id": "we", "payload_chat": "we", "route": "we", "group_id": None},
        {"envelope_chat_id": group, "payload_chat": group, "route": "group", "group_id": group},
        {"envelope_chat_id": "we", "payload_chat": None, "route": "drop", "group_id": None},
        {"envelope_chat_id": None, "payload_chat": "we", "route": "drop", "group_id": None},
        {"envelope_chat_id": group, "payload_chat": None, "route": "drop", "group_id": None},
        {"envelope_chat_id": None, "payload_chat": group, "route": "drop", "group_id": None},
        {"envelope_chat_id": group, "payload_chat": other_group, "route": "drop", "group_id": None},
        {"envelope_chat_id": group, "payload_chat": "we", "route": "drop", "group_id": None},
        {"envelope_chat_id": "we", "payload_chat": group, "route": "drop", "group_id": None},
        {"envelope_chat_id": group[:-1], "payload_chat": group[:-1], "route": "drop", "group_id": None},
        {"envelope_chat_id": "group", "payload_chat": "group", "route": "drop", "group_id": None},
        {"envelope_chat_id": anna, "payload_chat": anna, "route": "drop", "group_id": None},
        {"envelope_chat_id": "WE", "payload_chat": "WE", "route": "drop", "group_id": None},
    ]

    def revision_record(document: GroupDocument, after: int) -> dict[str, Any]:
        return {**document.as_json(), "after_sequence": after}

    def leave_record(leave: GroupLeave, after: int) -> dict[str, Any]:
        return {**leave.as_json(), "after_sequence": after}

    def at(name: str, account: str, sequence: int, member: bool) -> dict[str, Any]:
        return {"name": name, "account_id": account, "server_sequence": sequence, "member": member}

    member_at = [
        {
            "name": "the whole chain",
            "revisions": [revision_record(r1, 100), revision_record(r2, 200), revision_record(r3, 300)],
            "leaves": [leave_record(anna_leaves_r1, 150), leave_record(vera_leaves_r3, 350)],
            "cases": [
                at("the admin, a member throughout", admin, 150, True),
                at("anna before her leave", anna, 120, True),
                at("anna at her leave's after_sequence", anna, 150, True),
                at("anna after her leave", anna, 151, False),
                at("anna in revision 2, which lists her again", anna, 250, True),
                at("boris in revision 1", boris, 150, True),
                at("boris at revision 3's after_sequence, still revision 2", boris, 300, True),
                at("boris after revision 3 removed him", boris, 301, False),
                at("vera before revision 2 added her", vera, 150, False),
                at("vera in revision 2", vera, 250, True),
                at("vera at her leave's after_sequence", vera, 350, True),
                at("vera after her leave", vera, 351, False),
                at("the bot in revision 1", wika, 120, True),
                at("the bot in revision 3", wika, 400, True),
                at("somebody never in the group", other_admin, 250, False),
                at("a copy older than revision 1", anna, 50, False),
            ],
        },
        {
            "name": "a chain known from revision 2 on",
            "revisions": [revision_record(r2, 200), revision_record(r3, 300)],
            "leaves": [],
            "cases": [
                at("a copy older than the oldest known revision, judged by it", boris, 150, True),
                at("vera, in the oldest known revision", vera, 150, True),
                at("boris after revision 3", boris, 301, False),
            ],
        },
        {
            "name": "no revisions known",
            "revisions": [],
            "leaves": [],
            "cases": [at("nobody is a member of nothing", anna, 150, False)],
        },
    ]

    we_member_at = [
        {
            "name": "We's lists from revision 1",
            "revisions": [revision_record(we1, 100), revision_record(we2, 200), revision_record(we3_empty, 300)],
            "cases": [
                at("vera before any signed list: the broker's word", vera, 50, True),
                at("somebody else before any signed list", other_admin, 100, True),
                at("boris under revision 1", boris, 150, True),
                at("vera under revision 1", vera, 150, False),
                at("boris at revision 2's after_sequence", boris, 200, True),
                at("boris after revision 2 took him off", boris, 201, False),
                at("vera under revision 2", vera, 250, True),
                at("the admin under revision 2", admin, 250, True),
                at("anybody under the empty revision 3", anna, 301, False),
            ],
        },
        {
            "name": "We known from revision 2 on",
            "revisions": [revision_record(we2, 200), revision_record(we3_empty, 300)],
            "cases": [
                at("a copy older than every known list, judged by the oldest", vera, 150, True),
                at("boris, not in the oldest known list", boris, 150, False),
            ],
        },
        {
            "name": "We handed over",
            "revisions": [revision_record(we2, 200), revision_record(we_h3, 300), revision_record(we_x4, 400)],
            "cases": [
                at("vera under the hand-over", vera, 350, True),
                at("vera after the new admin took her off", vera, 401, False),
                at("boris after the new admin added him", boris, 401, True),
            ],
        },
        {
            "name": "no signed list known",
            "revisions": [],
            "cases": [at("anybody: the broker's word", anna, 150, True)],
        },
    ]

    # docs/protocol.md "The chat's revision in a payload" (S-17): the verdict on a copy by the
    # revision its payload names, against the chain the receiving device holds.
    required_from = T0 + 1_000_000

    def named(document: GroupDocument | None, *, revision: int | None = None, hash: str | None = None) -> Any:
        if document is None and revision is None:
            return None
        return {
            "revision": revision if revision is not None else document.revision,  # type: ignore[union-attr]
            "hash": hash if hash is not None else group_document_hash(document),  # type: ignore[arg-type]
        }

    def verdict(
        name: str, author: str, chat_revision: Any, expected: str, *, sent_at: int = T0 + 500_000
    ) -> dict[str, Any]:
        return {
            "name": name,
            "author_account_id": author,
            "chat_revision": chat_revision,
            "sent_at": sent_at,
            "required_from": required_from,
            "verdict": expected,
        }

    future_hash = hashlib.sha256(b"a revision this device has not seen").hexdigest()
    chat_revision = [
        {
            "name": "the whole chain, anna left against revision 1, vera against revision 3",
            "revisions": [revision_record(r1, 100), revision_record(r2, 200), revision_record(r3, 300)],
            "leaves": [leave_record(anna_leaves_r1, 150), leave_record(vera_leaves_r3, 350)],
            "cases": [
                verdict("the admin naming the applied revision", admin, named(r3), "accept"),
                verdict("anna naming the applied revision", anna, named(r3), "accept"),
                verdict("the bot naming the applied revision", wika, named(r3), "accept"),
                verdict("anna naming revision 2, still in the applied one", anna, named(r2), "accept"),
                verdict("anna naming revision 1, which she left", anna, named(r1), "removed"),
                verdict("boris naming revision 2, removed by revision 3", boris, named(r2), "removed"),
                verdict("boris naming revision 1, removed since", boris, named(r1), "removed"),
                verdict("boris naming revision 3, which does not list him", boris, named(r3), "not_member"),
                verdict("vera naming revision 3, which she left", vera, named(r3), "removed"),
                verdict("vera naming revision 2, gone since", vera, named(r2), "removed"),
                verdict("vera naming revision 1, which did not list her", vera, named(r1), "not_member"),
                verdict("somebody never in the group", other_admin, named(r3), "not_member"),
                verdict("revision 3 with revision 2's hash", admin, named(r3, hash=group_document_hash(r2)), "mismatch"),
                verdict("revision 2 with another revision 2's hash", admin, named(r2_other_content), "mismatch"),
                verdict("a hash in capitals", admin, named(r3, hash=group_document_hash(r3).upper()), "mismatch"),
                verdict("revision 0", admin, named(None, revision=0, hash=group_document_hash(r1)), "mismatch"),
                verdict("a revision above the applied one", admin, named(None, revision=4, hash=future_hash), "hold"),
                verdict("a removed member naming a revision above the applied one", boris,
                        named(None, revision=5, hash=future_hash), "hold"),
                verdict("no chat_revision, signed before the date", anna, None, "legacy"),
                verdict("no chat_revision from a removed member, signed before the date", boris, None, "legacy"),
                verdict("no chat_revision, signed at the date", anna, None, "outdated", sent_at=required_from),
                verdict("no chat_revision, signed after the date", admin, None, "outdated", sent_at=required_from + 1),
            ],
        },
        {
            "name": "a chain known from revision 2 on",
            "revisions": [revision_record(r2, 200), revision_record(r3, 300)],
            "leaves": [],
            "cases": [
                verdict("anna naming revision 1, older than the chain, in the applied one", anna,
                        named(r1), "accept"),
                verdict("boris naming revision 1, older than the chain, not in the applied one", boris,
                        named(r1), "removed"),
                verdict("a revision far above the applied one", admin, named(None, revision=9, hash=future_hash),
                        "hold"),
            ],
        },
        {
            "name": "a chain with a gap at revision 2",
            "revisions": [revision_record(r1, 100), revision_record(r3, 300)],
            "leaves": [],
            "cases": [
                verdict("vera naming the missing revision 2, in the applied one", vera, named(r2), "accept"),
                verdict("boris naming the missing revision 2, not in the applied one", boris, named(r2),
                        "removed"),
            ],
        },
        {
            "name": "We's lists up to the empty revision 3",
            "revisions": [revision_record(we1, 100), revision_record(we2, 200), revision_record(we3_empty, 300)],
            "leaves": [],
            "cases": [
                verdict("anna naming the empty revision", anna, named(we3_empty), "not_member"),
                verdict("anna naming revision 2, taken off since", anna, named(we2), "removed"),
            ],
        },
        {
            "name": "We's lists up to revision 2",
            "revisions": [revision_record(we1, 100), revision_record(we2, 200)],
            "leaves": [],
            "cases": [
                verdict("vera naming the applied list", vera, named(we2), "accept"),
                verdict("boris naming revision 1, taken off by revision 2", boris, named(we1), "removed"),
                verdict("vera naming revision 1, which did not list her", vera, named(we1), "not_member"),
                verdict("a group's revision under We's number", vera, named(None, revision=2, hash=group_document_hash(r2)),
                        "mismatch"),
            ],
        },
        {
            "name": "no list held (We before its first signed list)",
            "revisions": [],
            "leaves": [],
            "cases": [
                verdict("no chat_revision, even after the date: the broker's word", anna, None, "legacy",
                        sent_at=required_from + 1),
                verdict("a list this device has not seen", anna, named(we1), "hold"),
            ],
        },
    ]

    def target(author: str, addressed: list[str] | None = None) -> dict[str, Any]:
        return {"author_account_id": author, "addressed_to": addressed or []}

    def seal(
        name: str, kind: str, addressed: list[str], bot: str | None,
        target_ref: dict[str, Any] | None, seals: bool,
    ) -> dict[str, Any]:
        return {
            "name": name, "kind": kind, "addressed_to": addressed, "bot_account_id": bot,
            "target": target_ref, "seals": seals,
        }

    seals_for_bot = [
        seal("a message addressed to the bot", "tao-silence-message", [wika], wika, None, True),
        seal("a message addressed to the bot and a person", "tao-silence-message", [anna, wika], wika, None, True),
        seal("a message addressed to a person", "tao-silence-message", [anna], wika, None, False),
        seal("a message addressed to nobody", "tao-silence-message", [], wika, None, False),
        seal("a message addressed to a bot the group does not have", "tao-silence-message", [wika], None, None, False),
        seal("a reaction to the bot's message", "tao-silence-reaction", [], wika, target(wika), True),
        seal("a reaction to a message addressed to the bot", "tao-silence-reaction", [], wika, target(anna, [wika]), True),
        seal("a reaction to a message addressed to a person", "tao-silence-reaction", [], wika, target(anna, [boris]), False),
        seal("a reaction to a message the sender does not have", "tao-silence-reaction", [], wika, None, False),
        seal("an edit of a message addressed to the bot", "tao-silence-edit", [], wika, target(anna, [wika]), True),
        seal("an edit of the bot's own message", "tao-silence-edit", [], wika, target(wika), False),
        seal("an edit of a message to nobody", "tao-silence-edit", [], wika, target(anna), False),
        seal("a delete", "tao-silence-delete", [], wika, None, True),
        seal("a delete in a group without a bot", "tao-silence-delete", [], None, None, False),
        seal("a read receipt", "tao-silence-read", [wika], wika, target(wika), False),
        seal("a stream chunk", "tao-silence-stream", [wika], wika, target(wika), False),
        seal("a secret request", "tao-silence-secret-request", [wika], wika, None, False),
    ]

    full = {"members": list(people(admin, anna, boris, vera)), "bot_account_id": wika}

    def recipients_case(
        name: str, membership: dict[str, Any], own: str, seal_bot: bool, expected: tuple[str, ...]
    ) -> dict[str, Any]:
        return {
            "name": name, "membership": membership, "own_account_id": own,
            "seal_for_bot": seal_bot, "recipients": list(expected),
        }

    recipients = [
        recipients_case("a person, nothing for the bot", full, anna, False, people(admin, anna, boris, vera)),
        recipients_case("a person, addressed to the bot", full, anna, True, people(admin, anna, boris, vera, wika)),
        recipients_case("the bot itself never seals for itself", full, wika, True, people(admin, anna, boris, vera)),
        recipients_case("somebody outside the group seals nothing", full, other_admin, False, ()),
        recipients_case(
            "a group without a bot", {"members": full["members"], "bot_account_id": None}, anna, True,
            people(admin, anna, boris, vera),
        ),
        recipients_case(
            "boris after his leave", {"members": list(people(admin, anna, vera)), "bot_account_id": wika},
            boris, False, (),
        ),
    ]

    def addressed(
        name: str, sender: str, mentioned: list[str], bot: str | None,
        thread_root: dict[str, Any] | None, expected: tuple[str, ...],
    ) -> dict[str, Any]:
        return {
            "name": name, "sender_account_id": sender, "mentioned": mentioned, "bot_account_id": bot,
            "thread_root": thread_root, "addressed_to": list(expected),
        }

    addressed_to = [
        addressed("@ the bot", anna, [wika], wika, None, (wika,)),
        addressed("a reply in the bot's thread", anna, [], wika, target(wika), (wika,)),
        addressed("a reply in a thread whose root was addressed to the bot", anna, [], wika, target(boris, [wika]), (wika,)),
        addressed("a reply in a person's thread", anna, [boris], wika, target(boris), (boris,)),
        addressed("two people, sorted by id, once each", anna, [vera, boris, boris], wika, None, people(boris, vera)),
        addressed("never the sender", anna, [anna, boris], wika, None, (boris,)),
        addressed("the bot answering in its own thread", wika, [], wika, target(wika), ()),
        addressed("no bot in the group", anna, [], None, target(wika), ()),
    ]

    photo = [
        {
            "type": "image", "file_name": "beach.jpg", "mime_type": "image/jpeg",
            "blob": {
                "file_id": "f_beach", "key_b64": "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8",
                "sha256": "a" * 64, "size_bytes": 482133,
            },
        }
    ]

    def item(
        message: str, author: str, sent: int, text: str, *, addressed_list: list[str] | None = None,
        deleted: bool = False, thread: str | None = None, attachments: list[Any] | None = None,
    ) -> dict[str, Any]:
        value: dict[str, Any] = {
            "client_message_id": message, "author_account_id": author, "sent_at": sent, "text": text,
            "addressed_to": addressed_list or [], "deleted": deleted,
        }
        if thread:
            value["thread_root_id"] = thread
        if attachments is not None:
            value["attachments"] = attachments
        return value

    def entry(value: dict[str, Any]) -> dict[str, Any]:
        return {k: v for k, v in value.items() if k not in ("addressed_to", "deleted")}

    first = [
        item("m1", anna, T0 + 1000, "Hi all"),
        item("m2", boris, T0 + 2000, "typo", deleted=True),
        item("m3", vera, T0 + 3000, "", attachments=photo),
        item("m4", anna, T0 + 4000, "Who is coming on Sunday?", thread="m1"),
    ]
    again = [
        item("m1", anna, T0 + 1000, "Hi"),
        item("m2", boris, T0 + 2000, "@Wika what is the weather on Sunday?", addressed_list=[wika]),
        item("m3", wika, T0 + 3000, "Sunny, 24 °C.", thread="m2"),
        item("m4", anna, T0 + 4000, "Thanks! (edited)"),
        item("m5", vera, T0 + 5000, "gone", deleted=True),
        item("m6", boris, T0 + 6000, "Then the beach.", thread="m2", attachments=photo),
    ]
    deleted_boundary = [
        item("m1", anna, T0 + 1000, "Hi"),
        item("m2", boris, T0 + 2000, "@Wika hello", addressed_list=[wika], deleted=True),
        item("m3", vera, T0 + 3000, "Hello"),
    ]
    self_addressed = [
        item("m1", anna, T0 + 1000, "@Wika hi", addressed_list=[wika]),
        item("m2", boris, T0 + 2000, "Meanwhile"),
        item("m3", wika, T0 + 3000, "Hello!", addressed_list=[wika]),
        item("m4", vera, T0 + 4000, "Nice"),
    ]
    to_a_person = [
        item("m1", anna, T0 + 1000, "@Boris hi", addressed_list=[boris]),
        item("m2", boris, T0 + 2000, "Hi Anna"),
    ]

    def history(name: str, bot: str | None, timeline: list[dict[str, Any]], expected: list[str]) -> dict[str, Any]:
        by_id = {value["client_message_id"]: value for value in timeline}
        return {
            "name": name, "bot_account_id": bot, "timeline": timeline,
            "history": [entry(by_id[message]) for message in expected],
        }

    bot_history = [
        history("the first time anyone addresses the bot: everything, deleted ones left out", wika, first, ["m1", "m3", "m4"]),
        history("after an earlier question: what came since, the bot's own answer included", wika, again, ["m3", "m4", "m6"]),
        history("a deleted question is still where the bot last read", wika, deleted_boundary, ["m3"]),
        history("the bot addressing itself is no boundary", wika, self_addressed, ["m2", "m3", "m4"]),
        history("a message to a person is no boundary", wika, to_a_person, ["m1", "m2"]),
        history("a group without a bot", None, again, []),
        history("nothing yet", wika, [], []),
    ]

    titles = {
        # The broker's rule: 1-120 scalars once trimmed of white space, no control character anywhere.
        "valid": [
            "Family", "\u0421\u0435\u043c\u044c\u044f \U0001f3e1", "\U0001f468\u200d\U0001f469\u200d\U0001f467 Family",
            "a" * 120, "\u65e5" * 120, "Mum & Dad", "x y", " Family", "Family ", "\u00a0Family", "Family\u3000",
            " " + "a" * 120 + " ", "Fam\u2028ily",
        ],
        "invalid": [
            "", " ", "\u3000", "\tFamily", "Family\n", "Fam\nily", "Fam\rily", "Fam\u0085ily",
            "Fam\u0000ily", "Fam\u007fily", "Fam\u009fily", "a" * 121,
        ],
    }
    group_ids = {
        "valid": [group, other_group, "grp_" + "0" * 22, "grp_" + "z" * 22],
        "invalid": [
            "", "we", "grp_", group[:-1], group + "A", "grp-" + group[4:], "GRP_" + group[4:],
            group[:-1] + "_", group[:-1] + "é", anna,
        ],
    }

    canon = [
        {
            "name": name, "document": document.as_json(),
            "canonical": canonical_group_document(document), "hash": group_document_hash(document),
        }
        for name, document in [("revision 1", r1), ("revision 2", r2), ("revision 4, archived", r4_archived)]
    ]
    leave_canon = [
        {
            "group_id": group, "statement": boris_leaves_r2.as_json(),
            "canonical": canonical_group_leave(group, boris_leaves_r2),
        }
    ]

    signer = keys["admin"]
    sign = {
        "signing_private_key": signer.signing_private_key_b64,
        "encryption_private_key": signer.encryption_private_key_b64,
        "document": replace(r1, title="  Family ", members=(boris, admin, anna, boris), signature="").as_json(),
        "signed": r1.as_json(),
        "leave": {"group_id": group, "revision": 2, "issued_at": T0 + 90_000},
        "hand_over": {"previous": r3.as_json(), "new_admin_account_id": other_admin, "issued_at": T0 + 150_000},
        "signed_hand_over": hand_over(r3).as_json(),
        "signed_leave": signed_leave(
            keys["admin"], group, GroupLeave(account_id=admin, revision=2, issued_at=T0 + 90_000, group_id=group)
        ).as_json(),
    }

    return {
        "about": (
            "docs/group-chats.md §6.1: the shared vectors of the group code, run by the bot library "
            "(Bot/tests/test_groups.py), tao-core (cargo test) and the Apple clients (TaoGroupTests, "
            "the iOS self-test). Written by Bot/tests/make_group_vectors.py; expectations by hand."
        ),
        "accounts": {
            name: {
                "account_id": ids[name],
                "signing_public_key": keys[name].signing_public_key,
                "encryption_public_key": keys[name].encryption_public_key,
            }
            for name in names
        },
        "group_id": group,
        "canon": canon,
        "leave_canon": leave_canon,
        "sign": sign,
        "documents": documents,
        "leaves": leaves,
        "decisions": decisions,
        "hand_overs": hand_overs,
        "effective": effective_cases,
        "routes": routes,
        "member_at": member_at,
        "we_member_at": we_member_at,
        "chat_revision": chat_revision,
        "seals_for_bot": seals_for_bot,
        "recipients": recipients,
        "addressed_to": addressed_to,
        "bot_history": bot_history,
        "titles": titles,
        "group_ids": group_ids,
    }


def render() -> str:
    return json.dumps(build(), indent=2, sort_keys=True) + "\n"


def main() -> None:
    text = render()
    for path in (BOT_TESTS / "group_vectors.json", TAO_CORE_COPY):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")
        print(f"wrote {path}")
    if SWIFT_COPY.exists():
        swift = SWIFT_COPY.read_text(encoding="utf-8")
        start = swift.index(SWIFT_OPEN) + len(SWIFT_OPEN)
        end = swift.index(SWIFT_CLOSE, start)
        SWIFT_COPY.write_text(swift[:start] + text + swift[end:], encoding="utf-8")
        print(f"wrote {SWIFT_COPY}")


if __name__ == "__main__":
    main()
