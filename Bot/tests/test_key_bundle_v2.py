"""docs/protocol.md "Key bundle v2" and "Safety code" on the shared vectors
(`tests/envelope_vectors.json`, also run by tao-core and the Mac): the canon, the verifier and the
60 digits agree with the other implementations; the keys this library makes carry a bundle that
verifies."""

from __future__ import annotations

import asyncio
import json
from pathlib import Path

from tao_bot.app import ensure_key_bundle
from tao_bot.crypto import AccountKeys
from tao_bot.protocol import (
    KeyBundle,
    canonical_key_bundle_v2,
    safety_code,
    verify_key_bundle_v2,
)

VECTORS = json.loads((Path(__file__).parent / "envelope_vectors.json").read_text())


def _bundle(case: dict) -> KeyBundle:
    return KeyBundle(**case["key_bundle"])


def test_the_canon_and_the_good_bundle_match_the_vectors() -> None:
    case = VECTORS["key_bundle_v2"]["valid"][0]
    bundle = _bundle(case)
    canon = canonical_key_bundle_v2(
        case["signing_public_key"], case["encryption_public_key"], bundle.issued_at
    )
    assert canon == VECTORS["key_bundle_v2"]["canonical_of_good"]
    assert verify_key_bundle_v2(
        case["account_id"], case["signing_public_key"], case["encryption_public_key"], bundle
    )


def test_the_forged_bundles_do_not_verify() -> None:
    for case in VECTORS["key_bundle_v2"]["invalid"]:
        assert not verify_key_bundle_v2(
            case["account_id"],
            case["signing_public_key"],
            case["encryption_public_key"],
            _bundle(case),
        ), case["why"]


def test_the_safety_code_matches_from_either_side() -> None:
    people = VECTORS
    for pair in VECTORS["safety_code"]["pairs"]:
        a, b = people[pair["a"]], people[pair["b"]]
        code = safety_code(
            a["signing_public_key"], a["encryption_public_key"],
            b["signing_public_key"], b["encryption_public_key"],
        )
        assert code == pair["code"]
        assert code == safety_code(
            b["signing_public_key"], b["encryption_public_key"],
            a["signing_public_key"], a["encryption_public_key"],
        )
        assert len(code) == 60 and code.isdigit()


def test_new_keys_register_with_a_bundle_that_verifies() -> None:
    keys = AccountKeys.generate()
    registration = keys.registration("Bot", issued_at=1_790_000_000_000)
    assert registration.key_bundle is not None
    assert verify_key_bundle_v2(
        keys.account_id, keys.signing_public_key, keys.encryption_public_key,
        registration.key_bundle,
    )
    body = json.loads(registration.as_json())
    assert body["key_bundle"] == {
        "version": 2,
        "issued_at": 1_790_000_000_000,
        "signature": registration.key_bundle.signature,
    }
    assert body["key_bundle_signature"]
    # Issued now when no time is given.
    assert keys.key_bundle().issued_at > 1_700_000_000_000


class _BundleRecorder:
    """What ``ensure_key_bundle`` uses of a client: its keys and ``PUT /v1/accounts/me/keys``."""

    def __init__(self) -> None:
        self.keys = AccountKeys.generate()
        self.sent: list[KeyBundle] = []

    async def update_account_keys(self, bundle: KeyBundle) -> dict:
        self.sent.append(bundle)
        return {}


def test_a_bot_without_a_bundle_on_the_broker_publishes_one_that_verifies() -> None:
    """docs/client.md "Key pinning and the safety code": clients hold an account's first keys when a
    broker with ``key-bundle-v2`` has no bundle for it, so every bot made with this library must
    publish one — at registration (above) and, for an account from before the bundle, at start."""
    client = _BundleRecorder()
    account = {"account_id": client.keys.account_id, "key_bundle": None}
    asyncio.run(ensure_key_bundle(client, account))  # type: ignore[arg-type]
    assert len(client.sent) == 1
    assert verify_key_bundle_v2(
        client.keys.account_id, client.keys.signing_public_key, client.keys.encryption_public_key, client.sent[0]
    )
    # One the broker already shows is left alone.
    shown = {"account_id": client.keys.account_id, "key_bundle": {"version": 2}}
    asyncio.run(ensure_key_bundle(client, shown))  # type: ignore[arg-type]
    assert len(client.sent) == 1
