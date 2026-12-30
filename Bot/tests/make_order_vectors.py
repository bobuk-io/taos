"""Writes the `signed_orders` section of envelope_vectors.json (docs/protocol.md "Signed orders").

    uv run python tests/make_order_vectors.py

Ed25519 signatures are deterministic, so the output is the same on every run. The section goes into
both copies of the file: Bot/tests/ and Client/tao-core/tests/vectors/. Each case says whether it
must pass (`valid`); the script checks that `tao_bot.orders` agrees before it writes anything.
"""

from __future__ import annotations

import base64
import json
import sys
from pathlib import Path
from typing import Any

from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))

from tao_bot.orders import (  # noqa: E402
    Holder,
    canonical_account_delete,
    canonical_device_wipe,
    chain_extends,
    deletion_statement_problem,
    key_rotated_proven,
    wipe_order_problem,
)
from tao_bot.protocol import account_id_from_signing_public_key  # noqa: E402
from tao_bot.rotation import KeyRotation, canonical_of  # noqa: E402

COPIES = [
    HERE / "envelope_vectors.json",
    HERE.parent.parent / "Client" / "tao-core" / "tests" / "vectors" / "envelope_vectors.json",
]
DEVICE_ID = "alice-phone"
ORDERED_AT = 1795000000000


def b64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def key(seed: int) -> Ed25519PrivateKey:
    # key_bundle_v2.derivation: ed25519 seed = bytes((s+i)%256).
    return Ed25519PrivateKey.from_private_bytes(bytes((seed + i) % 256 for i in range(32)))


def public(private: Ed25519PrivateKey) -> str:
    return b64url(private.public_key().public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw))


def sign(private: Ed25519PrivateKey, canon: str) -> str:
    return b64url(private.sign(canon.encode("utf-8")))


ALICE = key(1)
GEN1 = key(11)
GEN2 = key(21)
BOB = key(3)
MALLORY = key(7)
ALICE_ID = account_id_from_signing_public_key(public(ALICE))
BOB_ID = account_id_from_signing_public_key(public(BOB))
MALLORY_ID = account_id_from_signing_public_key(public(MALLORY))


def chain_of(vectors: dict[str, Any]) -> list[KeyRotation]:
    records = [KeyRotation.from_json(item) for item in vectors["key_rotation"]["key_chain"]]
    assert all(records) and vectors["key_rotation"]["account_id"] == ALICE_ID
    return [record for record in records if record is not None]


def fork_record() -> KeyRotation:
    """Alice's first key reissued to mallory's: a chain that holds for alice but is not hers."""
    unsigned = KeyRotation(1, public(ALICE), public(MALLORY), public(MALLORY), 1793000000000, "", "")
    canon = canonical_of(ALICE_ID, unsigned)
    return KeyRotation(
        1, public(ALICE), public(MALLORY), public(MALLORY), 1793000000000, sign(ALICE, canon), sign(MALLORY, canon)
    )


def chain_json(chain: list[KeyRotation]) -> list[dict[str, Any]]:
    return [record.as_json() for record in chain]


def signer(account_id: str, private: Ed25519PrivateKey, chain: list[KeyRotation]) -> dict[str, Any]:
    return {"account_id": account_id, "signing_public_key": public(private), "key_chain": chain_json(chain)}


def wipe(by: str, signer_id: str, private: Ed25519PrivateKey, **change: Any) -> dict[str, Any]:
    order = {
        "account_id": ALICE_ID,
        "device_id": DEVICE_ID,
        "ordered_by": by,
        "signer_account_id": signer_id,
        "ordered_at": ORDERED_AT,
    }
    order.update(change)
    order["signature"] = sign(private, canonical_device_wipe(order))
    return order


def statement(by: str, signer_id: str, private: Ed25519PrivateKey, **change: Any) -> dict[str, Any]:
    body = {"account_id": ALICE_ID, "deleted_by": by, "signer_account_id": signer_id, "issued_at": ORDERED_AT}
    body.update(change)
    body["signature"] = sign(private, canonical_account_delete(body))
    return body


def device(generation: int, private: Ed25519PrivateKey, held: list[KeyRotation], pinned: str | None,
           admin_held: list[KeyRotation] | None = None) -> dict[str, Any]:
    return {
        "account_id": ALICE_ID,
        "device_id": DEVICE_ID,
        "signing_public_key": public(private),
        "key_generation": generation,
        "held_chain": chain_json(held),
        "pinned_admin": pinned,
        "admin_held_chain": chain_json(admin_held or []),
    }


def holder(value: dict[str, Any]) -> Holder:
    def records(items: list[dict[str, Any]]) -> list[KeyRotation]:
        return [record for record in (KeyRotation.from_json(item) for item in items) if record]

    return Holder(
        account_id=value["account_id"],
        device_id=value["device_id"],
        signing_public_key=value["signing_public_key"],
        key_generation=value["key_generation"],
        held_chain=records(value["held_chain"]),
        pinned_admin=value["pinned_admin"],
        admin_held_chain=records(value["admin_held_chain"]),
    )


def section(vectors: dict[str, Any]) -> dict[str, Any]:
    chain = chain_of(vectors)
    r1, r2 = chain
    fork = fork_record()
    gen0 = device(0, ALICE, [], BOB_ID)
    gen1 = device(1, GEN1, [r1], BOB_ID)

    wipes = [
        ("from the account, its first key, to a device at generation 0", wipe("account", ALICE_ID, ALICE),
         signer(ALICE_ID, ALICE, []), gen0, True),
        ("from the account, a newer key along a chain from the device's key", wipe("account", ALICE_ID, GEN1),
         signer(ALICE_ID, GEN1, [r1]), gen0, True),
        ("from the account, generation 2, to a device holding generation 1", wipe("account", ALICE_ID, GEN2),
         signer(ALICE_ID, GEN2, [r1, r2]), gen1, True),
        ("from the pinned server admin", wipe("admin", BOB_ID, BOB), signer(BOB_ID, BOB, []), gen0, True),
        ("from the admin, but the device pinned no admin", wipe("admin", BOB_ID, BOB),
         signer(BOB_ID, BOB, []), device(0, ALICE, [], None), False),
        ("from an admin that is not the pinned one", wipe("admin", MALLORY_ID, MALLORY),
         signer(MALLORY_ID, MALLORY, []), gen0, False),
        ("the account signs as the admin", wipe("admin", ALICE_ID, ALICE), signer(ALICE_ID, ALICE, []), gen0, False),
        ("for another device", wipe("account", ALICE_ID, ALICE, device_id="alice-mac"),
         signer(ALICE_ID, ALICE, []), gen0, False),
        ("for another account", wipe("account", MALLORY_ID, MALLORY, account_id=MALLORY_ID),
         signer(MALLORY_ID, MALLORY, []), gen0, False),
        ("signed by another key than the signer's", wipe("account", ALICE_ID, MALLORY),
         signer(ALICE_ID, ALICE, []), gen0, False),
        ("a signer whose chain does not hold for the account", wipe("account", ALICE_ID, MALLORY),
         signer(ALICE_ID, MALLORY, []), gen0, False),
        ("a signature over another time", {**wipe("account", ALICE_ID, ALICE), "ordered_at": ORDERED_AT + 1},
         signer(ALICE_ID, ALICE, []), gen0, False),
        ("a fork of the chain the device holds", wipe("account", ALICE_ID, MALLORY),
         signer(ALICE_ID, MALLORY, [fork]), gen1, False),
        ("the device's retired key, after the device took the new one", wipe("account", ALICE_ID, ALICE),
         signer(ALICE_ID, ALICE, []), gen1, False),
        ("the admin's chain does not extend the one the device holds for the admin",
         wipe("admin", BOB_ID, BOB), signer(BOB_ID, BOB, []), device(0, ALICE, [], BOB_ID, [r1]), False),
        ("an unknown ordered_by", wipe("server", ALICE_ID, ALICE), signer(ALICE_ID, ALICE, []), gen0, False),
    ]
    deletions = [
        ("from the account itself", statement("account", ALICE_ID, ALICE), signer(ALICE_ID, ALICE, []), gen0, True),
        ("from the pinned server admin", statement("admin", BOB_ID, BOB), signer(BOB_ID, BOB, []), gen0, True),
        ("from the admin, but the device pinned no admin", statement("admin", BOB_ID, BOB),
         signer(BOB_ID, BOB, []), device(0, ALICE, [], None), False),
        ("for another account", statement("account", MALLORY_ID, MALLORY, account_id=MALLORY_ID),
         signer(MALLORY_ID, MALLORY, []), gen0, False),
        ("signed by mallory for alice", statement("account", ALICE_ID, MALLORY),
         signer(ALICE_ID, MALLORY, []), gen0, False),
    ]
    extends = [
        ("nothing held, nothing offered", [], [], True),
        ("nothing held", [], [r1], True),
        ("the same chain", [r1], [r1], True),
        ("one record more", [r1], [r1, r2], True),
        ("shorter than the held one", [r1, r2], [r1], False),
        ("a fork of the first record", [r1], [fork], False),
    ]
    rotated = [
        ("the chain past the device's generation", gen0, [r1], True),
        ("two records past a device at generation 1", gen1, [r1, r2], True),
        ("no chain", gen0, [], False),
        ("not longer than the device's generation", gen1, [r1], False),
        ("a fork", gen1, [fork], False),
    ]

    out: dict[str, Any] = {
        "note": (
            "docs/protocol.md \"Signed orders\". keys as key_bundle_v2.derivation: alice s=1 (the account, "
            "key_rotation's account and chain), gen1 s=11, gen2 s=21, bob s=3 (the server admin), mallory s=7; "
            "the fork is alice's first key reissued to mallory's. Each case: the order or statement, its signer, "
            "the holder (the device: its account, device id, key, generation, own chain up to that generation, "
            "pinned admin and the admin chain it holds) and whether it must be accepted."
        ),
        "account_id": ALICE_ID,
        "admin_account_id": BOB_ID,
        "device_id": DEVICE_ID,
        "canonical_wipe": canonical_device_wipe(wipes[0][1]),
        "canonical_delete": canonical_account_delete(deletions[0][1]),
        "wipe_orders": [],
        "deletion_statements": [],
        "chain_extends": [],
        "key_rotated": [],
    }
    for name, order, who, held, valid in wipes:
        problem = wipe_order_problem(order, who, holder(held))
        assert (problem is None) == valid, (name, problem)
        out["wipe_orders"].append({"name": name, "order": order, "signer": who, "holder": held, "valid": valid})
    for name, body, who, held, valid in deletions:
        problem = deletion_statement_problem(body, who, holder(held))
        assert (problem is None) == valid, (name, problem)
        out["deletion_statements"].append(
            {"name": name, "statement": body, "signer": who, "holder": held, "valid": valid}
        )
    for name, held_chain, offered, result in extends:
        assert chain_extends(held_chain, offered) == result, name
        out["chain_extends"].append(
            {"name": name, "held": chain_json(held_chain), "offered": chain_json(offered), "extends": result}
        )
    for name, held, offered, result in rotated:
        proven = key_rotated_proven(
            held["account_id"], held["signing_public_key"], held["key_generation"],
            holder(held).held_chain, chain_json(offered),
        )
        assert proven == result, name
        out["key_rotated"].append({"name": name, "holder": held, "key_chain": chain_json(offered), "proven": result})
    return out


def main() -> None:
    for path in COPIES:
        vectors = json.loads(path.read_text())
        vectors["signed_orders"] = section(vectors)
        path.write_text(json.dumps(vectors, indent=2, sort_keys=True, ensure_ascii=False) + "\n")
        print(f"wrote {path}")


if __name__ == "__main__":
    main()
