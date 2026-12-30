"""Writes the `retired_keys` section of envelope_vectors.json (docs/protocol.md "Retired keys").

    uv run python tests/make_retired_key_vectors.py

The envelopes are `key_rotation`'s (alice's chain of two rotations); this section adds what a client
knows besides them — where the envelope came from, when the device learned of each record of the
chain, its clock — and the verdict every client must reach. The `chain_replacement` cases add two
forks of alice's chain, signed with fixed keys (Ed25519 is deterministic, so a run writes the same
bytes). Expectations are written by hand; a small reference of the rule below checks them before
anything is written. The section goes into the three copies of the file: Bot/tests/,
Client/tao-core/tests/vectors/ and the one TaoCore.swift embeds (`TaoEnvelopeVectors`).
"""

from __future__ import annotations

import base64
import json
from pathlib import Path
from typing import Any

from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey, Ed25519PublicKey
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
COPIES = [
    HERE / "envelope_vectors.json",
    ROOT / "Client" / "tao-core" / "tests" / "vectors" / "envelope_vectors.json",
]
SWIFT_COPY = ROOT / "Client" / "TaoS" / "TaoS" / "TaoCore.swift"
SWIFT_ENUM = "enum TaoEnvelopeVectors"
SWIFT_OPEN = 'static let json = #"""\n'
SWIFT_CLOSE = '"""#'

DAY = 86_400_000
CLIENT_WINDOW_MS = 7 * DAY
BROKER_WINDOW_MS = DAY
# When the device of the cases learned of a record, unless a case says otherwise.
LEARNED = 1_795_000_000_000


def b64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def unb64url(text: str) -> bytes:
    return base64.urlsafe_b64decode(text + "=" * (-len(text) % 4))


def ed25519(seed: int) -> Ed25519PrivateKey:
    # key_bundle_v2.derivation: ed25519 seed = bytes((s+i)%256).
    return Ed25519PrivateKey.from_private_bytes(bytes((seed + i) % 256 for i in range(32)))


def x25519_public(seed: int) -> str:
    key = X25519PrivateKey.from_private_bytes(bytes((seed + i) % 256 for i in range(32)))
    return b64url(key.public_key().public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw))


def public(private: Ed25519PrivateKey) -> str:
    return b64url(private.public_key().public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw))


def rotation_canon(account_id: str, record: dict[str, Any]) -> str:
    return "\n".join(
        [
            "tao-silence:key-rotation:v1",
            f"account-id:{account_id}",
            f"generation:{record['generation']}",
            f"previous-signing-public-key:{record['previous_signing_public_key']}",
            f"signing-public-key:{record['signing_public_key']}",
            f"encryption-public-key:{record['encryption_public_key']}",
            f"issued-at:{record['issued_at']}",
        ]
    )


def record(
    account_id: str, generation: int, previous: Ed25519PrivateKey, new: Ed25519PrivateKey, encryption_seed: int, issued_at: int
) -> dict[str, Any]:
    body: dict[str, Any] = {
        "generation": generation,
        "previous_signing_public_key": public(previous),
        "signing_public_key": public(new),
        "encryption_public_key": x25519_public(encryption_seed),
        "issued_at": issued_at,
    }
    canon = rotation_canon(account_id, body).encode()
    return {**body, "previous_signature": b64url(previous.sign(canon)), "signature": b64url(new.sign(canon))}


def message_canon(envelope: dict[str, Any]) -> str:
    lines = [
        "tao-silence:message:v2",
        f"message-id:{envelope['message_id']}",
        f"sender-account-id:{envelope['sender_account_id']}",
        f"sender-device-id:{envelope['sender_device_id']}",
        f"recipient-account-id:{envelope['recipient_account_id']}",
        f"chat-id:{envelope.get('chat_id') or ''}",
        f"sent-at:{envelope['sent_at']}",
        f"nonce:{envelope['nonce']}",
        f"ciphertext:{envelope['ciphertext']}",
    ]
    return "\n".join(lines)


def verifies(key: str, message: str, signature: str) -> bool:
    try:
        Ed25519PublicKey.from_public_bytes(unb64url(key)).verify(unb64url(signature), message.encode())
        return True
    except Exception:
        return False


def reference_verdict(case: dict[str, Any], chain: list[dict[str, Any]], current: str) -> str:
    """The rule of docs/protocol.md "Retired keys", for checking the hand-written expectations."""
    envelope = case["envelope"]
    canon = message_canon(envelope)
    if verifies(current, canon, envelope["envelope_signature"]):
        return "current"
    learned = {int(generation): at for generation, at in case["learned_at"].items()}
    for index, retiring in enumerate(chain):
        key = retiring["previous_signing_public_key"]
        if envelope["sent_at"] > retiring["issued_at"] or not verifies(key, canon, envelope["envelope_signature"]):
            continue
        if case["from_history"]:
            return "retired"
        learned_at = learned.get(retiring["generation"], case["now"])
        return "retired" if case["now"] - learned_at < CLIENT_WINDOW_MS else "retired_window_closed"
    return "invalid"


def section(vectors: dict[str, Any]) -> dict[str, Any]:
    rotation = vectors["key_rotation"]
    account_id = rotation["account_id"]
    chain = rotation["key_chain"]
    current = rotation["signing_public_key"]
    envelopes = {item["envelope"]["message_id"]: item["envelope"] for item in rotation["envelopes"]}

    def case(
        name: str, message_id: str, from_history: bool, learned_at: dict[int, int], now: int, verdict: str
    ) -> dict[str, Any]:
        return {
            "name": name,
            "envelope": envelopes[message_id],
            "from_history": from_history,
            "learned_at": {str(generation): at for generation, at in learned_at.items()},
            "now": now,
            "verdict": verdict,
            "accept": verdict in ("current", "retired"),
        }

    both = {1: LEARNED, 2: LEARNED}
    cases = [
        case("the first key, a day after the device learned of its retirement", "rotation-vector-1", False, both, LEARNED + DAY, "retired"),
        case("the first key, the window's last millisecond", "rotation-vector-1", False, both, LEARNED + CLIENT_WINDOW_MS - 1, "retired"),
        case("the first key, the window closed", "rotation-vector-1", False, both, LEARNED + CLIENT_WINDOW_MS, "retired_window_closed"),
        case("the first key from history, long after the window", "rotation-vector-1", True, both, LEARNED + 30 * DAY, "retired"),
        case("the first key, no mark yet: the window starts now", "rotation-vector-1", False, {}, LEARNED + 30 * DAY, "retired"),
        case("the first key at its retirement, the window open", "rotation-vector-2", False, both, LEARNED + DAY, "retired"),
        case(
            "gen1's key, judged by the record that retired it (the second)", "rotation-vector-4", False,
            {1: LEARNED - 30 * DAY, 2: LEARNED}, LEARNED + DAY, "retired",
        ),
        case(
            "gen1's key, the second record learned long ago", "rotation-vector-4", False,
            {1: LEARNED, 2: LEARNED - 30 * DAY}, LEARNED + DAY, "retired_window_closed",
        ),
        case(
            "the current key, every window closed", "rotation-vector-6", False,
            {1: LEARNED - 30 * DAY, 2: LEARNED - 30 * DAY}, LEARNED, "current",
        ),
        case("the current key from history", "rotation-vector-7", True, both, LEARNED, "current"),
        case("the first key after its retirement, from history", "rotation-vector-3", True, both, LEARNED, "invalid"),
        case("the first key after its retirement, the window open", "rotation-vector-3", False, both, LEARNED + DAY, "invalid"),
        case("gen1's key after gen2 retired it, the window open", "rotation-vector-5", False, both, LEARNED + DAY, "invalid"),
        case("mallory's key", "rotation-vector-8", False, both, LEARNED + DAY, "invalid"),
    ]
    for item in cases:
        got = reference_verdict(item, chain, current)
        assert got == item["verdict"], f"{item['name']}: the reference says {got}"

    # Two forks of alice's chain (docs/protocol.md "Retired keys", a chain is replaced only by its
    # continuation): one at the last record, by whoever kept gen1's key, and one at the first.
    first, gen1 = ed25519(1), ed25519(11)
    fork_last = [chain[0], record(account_id, 2, gen1, ed25519(31), 32, chain[1]["issued_at"])]
    fork_first = [record(account_id, 1, first, ed25519(41), 42, chain[0]["issued_at"])]
    fork_first_longer = fork_first + [record(account_id, 2, ed25519(41), ed25519(43), 44, chain[1]["issued_at"])]

    def replacement(name: str, held: list[dict[str, Any]], offered: list[dict[str, Any]], verdict: str) -> dict[str, Any]:
        return {"name": name, "held": held, "offered": offered, "replacement": verdict}

    one, two = chain[:1], chain[:2]
    replacements = [
        replacement("nothing held, nothing offered", [], [], "keep"),
        replacement("nothing held, a chain offered", [], two, "replace"),
        replacement("the same chain", two, two, "keep"),
        replacement("the chain with a record more", one, two, "replace"),
        replacement("a shorter chain the held one continues (a stale answer)", two, one, "keep"),
        replacement("no chain offered for an account that holds one", two, [], "keep"),
        replacement("a fork at the last record, the same length", two, fork_last, "conflict"),
        replacement("a fork at the last record, offered to a device holding one record", one, fork_last, "replace"),
        replacement("a fork at the first record", one, fork_first, "conflict"),
        replacement("a fork at the first record, longer", two, fork_first_longer, "conflict"),
        replacement("a fork at the first record against the last fork", fork_last, fork_first_longer, "conflict"),
    ]
    return {
        "about": (
            "docs/protocol.md \"Retired keys\": the verdict on an envelope under alice's chain (key_rotation's) given where it "
            "came from (from_history), when the device learned of each record (learned_at, by generation; a record without "
            "one is learned now) and its clock (now, ms). current: the current key signed it; retired: a retired key signed "
            "it before its retirement and it came from history or the device learned of the retiring record less than "
            "client_window_ms ago; retired_window_closed: the same, from the inbox, learned of longer ago; invalid: anything "
            "else. accept is current or retired. chain_replacement: what a device holding `held` does with `offered` (both "
            "hold): replace when offered extends held and is longer, keep when it is held or a prefix of it, conflict "
            "otherwise. Forks: gen1's key retiring to ed25519 s=31 (x25519 s=32), the first key to s=41 (x25519 s=42) and "
            "on to s=43 (x25519 s=44)."
        ),
        "account_id": account_id,
        "signing_public_key": current,
        "key_chain": chain,
        "client_window_ms": CLIENT_WINDOW_MS,
        "broker_window_ms": BROKER_WINDOW_MS,
        "envelopes": cases,
        "chain_replacement": replacements,
    }


def main() -> None:
    text = ""
    for path in COPIES:
        vectors = json.loads(path.read_text())
        vectors["retired_keys"] = section(vectors)
        text = json.dumps(vectors, indent=2, sort_keys=True, ensure_ascii=False) + "\n"
        path.write_text(text)
        print(f"wrote {path}")
    swift = SWIFT_COPY.read_text()
    start = swift.index(SWIFT_OPEN, swift.index(SWIFT_ENUM)) + len(SWIFT_OPEN)
    end = swift.index(SWIFT_CLOSE, start)
    SWIFT_COPY.write_text(swift[:start] + text + swift[end:])
    print(f"wrote {SWIFT_COPY}")


if __name__ == "__main__":
    main()
