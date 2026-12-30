"""docs/protocol.md "Signed orders": the shared vectors (`signed_orders`) and how the library reads
a ``401 key_rotated`` that carries the account's chain."""

from __future__ import annotations

import json
from pathlib import Path

import pytest

from tao_bot.client import KeysReissued, request_error
from tao_bot.orders import (
    Holder,
    canonical_account_delete,
    canonical_device_wipe,
    chain_extends,
    deletion_statement_problem,
    key_rotated_proven,
    wipe_order_problem,
)
from tao_bot.rotation import KeyRotation

VECTORS = json.loads((Path(__file__).parent / "envelope_vectors.json").read_text())["signed_orders"]


def records(items: list[dict]) -> list[KeyRotation]:
    return [record for record in (KeyRotation.from_json(item) for item in items) if record]


def holder(value: dict) -> Holder:
    return Holder(
        account_id=value["account_id"],
        device_id=value["device_id"],
        signing_public_key=value["signing_public_key"],
        key_generation=value["key_generation"],
        held_chain=records(value["held_chain"]),
        pinned_admin=value["pinned_admin"],
        admin_held_chain=records(value["admin_held_chain"]),
    )


def test_canons() -> None:
    assert canonical_device_wipe(VECTORS["wipe_orders"][0]["order"]) == VECTORS["canonical_wipe"]
    assert canonical_account_delete(VECTORS["deletion_statements"][0]["statement"]) == VECTORS["canonical_delete"]


@pytest.mark.parametrize("case", VECTORS["wipe_orders"], ids=lambda case: case["name"])
def test_wipe_orders(case: dict) -> None:
    problem = wipe_order_problem(case["order"], case["signer"], holder(case["holder"]))
    assert (problem is None) == case["valid"], problem


@pytest.mark.parametrize("case", VECTORS["deletion_statements"], ids=lambda case: case["name"])
def test_deletion_statements(case: dict) -> None:
    problem = deletion_statement_problem(case["statement"], case["signer"], holder(case["holder"]))
    assert (problem is None) == case["valid"], problem


@pytest.mark.parametrize("case", VECTORS["chain_extends"], ids=lambda case: case["name"])
def test_chain_extends(case: dict) -> None:
    assert chain_extends(records(case["held"]), records(case["offered"])) == case["extends"]


@pytest.mark.parametrize("case", VECTORS["key_rotated"], ids=lambda case: case["name"])
def test_key_rotated(case: dict) -> None:
    held = case["holder"]
    assert key_rotated_proven(
        held["account_id"], held["signing_public_key"], held["key_generation"], records(held["held_chain"]),
        case["key_chain"],
    ) == case["proven"]


def test_keys_reissued_carries_the_chain() -> None:
    proven = next(case for case in VECTORS["key_rotated"] if case["proven"])
    payload = {"error": "key_rotated", "key_generation": len(proven["key_chain"]), "key_chain": proven["key_chain"]}
    error = request_error(401, payload)
    assert isinstance(error, KeysReissued)
    assert len(error.key_chain) == len(proven["key_chain"])
    held = proven["holder"]
    assert error.proven_for(held["account_id"], held["signing_public_key"], held["key_generation"])


def test_keys_reissued_without_a_chain_proves_nothing() -> None:
    error = request_error(401, {"error": "key_rotated", "key_generation": 1})
    assert isinstance(error, KeysReissued)
    assert error.key_chain == []
    held = VECTORS["key_rotated"][0]["holder"]
    assert not error.proven_for(held["account_id"], held["signing_public_key"], held["key_generation"])
    assert "no key chain" in str(error)
