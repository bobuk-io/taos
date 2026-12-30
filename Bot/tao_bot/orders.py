"""Signed orders (docs/protocol.md "Signed orders (schema 43)").

A device erases itself, or leaves a deleted account, only on an order the broker cannot forge: a
wipe order (``tao-silence:device-wipe:v1``) or a deletion statement (``tao-silence:account-delete:v1``)
signed by the account itself or by the server admin the device pinned. Beside an order the broker
hands out its ``signer`` — the key that signed and that account's key chain — so a device that is
cut off checks it without asking anyone.

``chain_extends`` is the one rule for replacing a key chain one holds: the offered chain must be
the held one with records added at the end, field for field. ``key_rotated`` (docs/protocol.md "Key
rotation") and the orders use it, and ``chain_replacement`` (docs/protocol.md "Retired keys") decides
with it whether a chain the library keeps for an account is replaced.

The bot library signs no orders and erases nothing (it stops on a wipe, a ``410`` or a rotation); the
pure functions here make and check the shared vectors (``tests/envelope_vectors.json``,
``signed_orders``), as tao-core, Swift and the broker do.
"""

from __future__ import annotations

from dataclasses import dataclass, field
from typing import Any, Mapping, Sequence

from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives.asymmetric import ed25519

from .protocol import b64decode
from .rotation import KeyRotation, key_chain_from_json, key_chain_problem

DEVICE_WIPE_CANON = "tao-silence:device-wipe:v1"
ACCOUNT_DELETE_CANON = "tao-silence:account-delete:v1"
ORDERED_BY = ("account", "admin")


def chain_extends(held: Sequence[KeyRotation], offered: Sequence[KeyRotation]) -> bool:
    """Whether ``offered`` is ``held`` or ``held`` with records added at the end: at least as long,
    and its first ``len(held)`` records equal to ``held``'s, field for field."""
    return len(offered) >= len(held) and all(a == b for a, b in zip(held, offered))


def chain_replacement(held: Sequence[KeyRotation], offered: Sequence[KeyRotation]) -> str:
    """What a device holding ``held`` for an account does with ``offered`` (both hold;
    docs/protocol.md "Retired keys": a chain is replaced only by its continuation): ``"replace"``
    when ``offered`` extends ``held`` and is longer; ``"keep"`` when it is ``held`` or a prefix of it
    (a stale answer); ``"conflict"`` otherwise — two chains for one account, the held one stays."""
    if chain_extends(held, offered):
        return "replace" if len(offered) > len(held) else "keep"
    if chain_extends(offered, held):
        return "keep"
    return "conflict"


def passes_through(chain: Sequence[KeyRotation], key_generation: int, signing_public_key: str) -> bool:
    """Whether ``chain`` goes past ``key_generation`` and its key at that generation is
    ``signing_public_key``: the device's own key, from which the newer ones follow."""
    if len(chain) <= key_generation:
        return False
    if key_generation == 0:
        return chain[0].previous_signing_public_key == signing_public_key
    return chain[key_generation - 1].signing_public_key == signing_public_key


def canonical_device_wipe(order: Mapping[str, Any]) -> str:
    return (
        f"{DEVICE_WIPE_CANON}\naccount-id:{order['account_id']}\ndevice-id:{order['device_id']}\n"
        f"ordered-by:{order['ordered_by']}\nsigner-account-id:{order['signer_account_id']}\n"
        f"ordered-at:{order['ordered_at']}"
    )


def canonical_account_delete(statement: Mapping[str, Any]) -> str:
    return (
        f"{ACCOUNT_DELETE_CANON}\naccount-id:{statement['account_id']}\n"
        f"deleted-by:{statement['deleted_by']}\nsigner-account-id:{statement['signer_account_id']}\n"
        f"issued-at:{statement['issued_at']}"
    )


@dataclass(frozen=True)
class Holder:
    """What the device holds that an order is checked against: its own account, device and key
    (``key_generation`` and ``held_chain``, its own chain up to that generation, ``[]`` when it does
    not know it), and the server admin it pinned with the admin's chain as far as it knows it."""

    account_id: str
    device_id: str
    signing_public_key: str
    key_generation: int = 0
    held_chain: Sequence[KeyRotation] = field(default_factory=list)
    pinned_admin: str | None = None
    admin_held_chain: Sequence[KeyRotation] = field(default_factory=list)


def _verifies(public_key: str, message: bytes, signature: str) -> bool:
    try:
        key = b64decode(public_key)
        if len(key) != 32:
            return False
        ed25519.Ed25519PublicKey.from_public_bytes(key).verify(b64decode(signature), message)
        return True
    except (InvalidSignature, ValueError, TypeError):
        return False


def _signer_problem(by: str, signer: Any, signer_account_id: Any, canon: str, signature: Any, holder: Holder) -> str | None:
    if not isinstance(signer, Mapping):
        return "the order has no signer"
    account_id = signer.get("account_id")
    key = signer.get("signing_public_key")
    chain = key_chain_from_json(signer.get("key_chain"))
    if not isinstance(account_id, str) or not isinstance(key, str) or chain is None:
        return "the order's signer is malformed"
    if account_id != signer_account_id:
        return "the signer is not the one the order names"
    if key_chain_problem(account_id, chain, key) is not None:
        return "the signer's key chain does not hold"
    if not isinstance(signature, str) or not _verifies(key, canon.encode("utf-8"), signature):
        return "the order's signature does not verify"
    if by == "account":
        if account_id != holder.account_id:
            return "an account order signed by another account"
        if key == holder.signing_public_key:
            return None
        if not passes_through(chain, holder.key_generation, holder.signing_public_key):
            return "the signer's key chain does not go on from this device's key"
        if not chain_extends(holder.held_chain, chain):
            return "the signer's key chain does not extend the one this device holds"
        return None
    if holder.pinned_admin is None:
        return "this device has no pinned server admin"
    if account_id != holder.pinned_admin:
        return "an admin order not signed by the pinned server admin"
    if not chain_extends(holder.admin_held_chain, chain):
        return "the admin's key chain does not extend the one this device holds"
    return None


def wipe_order_problem(order: Any, signer: Any, holder: Holder) -> str | None:
    """Why the wipe order does not let this device erase itself, or None when it does."""
    if not isinstance(order, Mapping):
        return "there is no order"
    try:
        canon = canonical_device_wipe(order)
    except KeyError:
        return "the order is malformed"
    if type(order.get("ordered_at")) is not int:
        return "the order is malformed"
    if order.get("account_id") != holder.account_id:
        return "the order names another account"
    if order.get("device_id") != holder.device_id:
        return "the order names another device"
    by = order.get("ordered_by")
    if by not in ORDERED_BY:
        return "the order's ordered_by is unknown"
    return _signer_problem(by, signer, order.get("signer_account_id"), canon, order.get("signature"), holder)


def deletion_statement_problem(statement: Any, signer: Any, holder: Holder) -> str | None:
    """Why the deletion statement does not let this device leave the account, or None when it does."""
    if not isinstance(statement, Mapping):
        return "there is no statement"
    try:
        canon = canonical_account_delete(statement)
    except KeyError:
        return "the statement is malformed"
    if type(statement.get("issued_at")) is not int:
        return "the statement is malformed"
    if statement.get("account_id") != holder.account_id:
        return "the statement names another account"
    by = statement.get("deleted_by")
    if by not in ORDERED_BY:
        return "the statement's deleted_by is unknown"
    return _signer_problem(
        by, signer, statement.get("signer_account_id"), canon, statement.get("signature"), holder
    )


def key_rotated_proven(
    account_id: str,
    signing_public_key: str,
    key_generation: int,
    held_chain: Sequence[KeyRotation],
    key_chain: Any,
) -> bool:
    """Whether a ``401 key_rotated``'s ``key_chain`` proves a rotation past what the device holds: it
    holds for the account (ending at its own last key), goes on from the device's own key past its
    generation, and extends the held chain."""
    chain = key_chain_from_json(key_chain)
    if not chain or not passes_through(chain, key_generation, signing_public_key):
        return False
    if key_chain_problem(account_id, chain, chain[-1].signing_public_key) is not None:
        return False
    return chain_extends(held_chain, chain)


__all__ = [
    "ACCOUNT_DELETE_CANON",
    "DEVICE_WIPE_CANON",
    "Holder",
    "KeyRotation",
    "canonical_account_delete",
    "canonical_device_wipe",
    "chain_extends",
    "deletion_statement_problem",
    "key_rotated_proven",
    "passes_through",
    "wipe_order_problem",
]
