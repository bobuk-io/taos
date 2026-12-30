"""Writes the `request_v2` section of envelope_vectors.json (docs/protocol.md "Request canon v2").

    uv run python tests/make_request_vectors.py

Ed25519 signatures are deterministic, so the output is the same on every run. The section goes into
both copies of the file: Bot/tests/ and Client/tao-core/tests/vectors/.
"""

from __future__ import annotations

import base64
import hashlib
import json
from pathlib import Path

from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

HERE = Path(__file__).resolve().parent
COPIES = [
    HERE / "envelope_vectors.json",
    HERE.parent.parent / "Client" / "tao-core" / "tests" / "vectors" / "envelope_vectors.json",
]
DEVICE_ID = "alice-phone"
TIMESTAMP = 1790000000


def b64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def alice() -> Ed25519PrivateKey:
    # key_bundle_v2.derivation: ed25519 seed = bytes((s+i)%256), alice s=1.
    return Ed25519PrivateKey.from_private_bytes(bytes((1 + i) % 256 for i in range(32)))


def account_id(key: Ed25519PrivateKey) -> str:
    raw = key.public_key().public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw)
    number = int.from_bytes(hashlib.sha256(raw).digest(), "big")
    alphabet = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
    digits = ""
    while number:
        number, rest = divmod(number, 62)
        digits = alphabet[rest] + digits
    return digits or "0"


def canon_v1(method: str, path: str, nonce: str, body: str, account: str) -> str:
    body_hash = hashlib.sha256(body.encode()).hexdigest()
    return (
        f"tao-silence:request:v1\nmethod:{method}\npath:{path}\ntimestamp:{TIMESTAMP}\nnonce:{nonce}\n"
        f"body-sha256:{body_hash}\naccount-id:{account}\ndevice-id:{DEVICE_ID}"
    )


def canon_v2(method: str, path: str, query: str, nonce: str, body: str, account: str) -> str:
    body_hash = hashlib.sha256(body.encode()).hexdigest()
    return (
        f"tao-silence:request:v2\nmethod:{method}\npath:{path}\nquery:{query}\ntimestamp:{TIMESTAMP}\n"
        f"nonce:{nonce}\nbody-sha256:{body_hash}\naccount-id:{account}\ndevice-id:{DEVICE_ID}"
    )


def section() -> dict:
    key = alice()
    account = account_id(key)
    sign = lambda canon: b64url(key.sign(canon.encode()))  # noqa: E731

    valid = []
    for name, method, path, query, body in [
        ("no query", "GET", "/v1/roster", "", ""),
        ("a query", "GET", f"/v1/history/{DEVICE_ID}", "limit=200&before_sequence=42", ""),
        (
            "a percent-encoded query, signed as it went",
            "GET",
            "/v1/system-messages",
            "after=0&note=caf%C3%A9%20au%20lait&x=%2B1",
            "",
        ),
        ("the live socket handshake", "GET", f"/v1/live/{DEVICE_ID}", "calls=1&groups=1&system=1", ""),
        ("a body", "PUT", "/v1/system-messages/read", "", '{"up_to_id":41}'),
    ]:
        nonce = "nonce-" + hashlib.sha256(name.encode()).hexdigest()[:12]
        canonical = canon_v2(method, path, query, nonce, body, account)
        valid.append(
            {
                "name": name,
                "method": method,
                "path": path,
                "query": query,
                "url": path + (f"?{query}" if query else ""),
                "body": body,
                "timestamp": TIMESTAMP,
                "nonce": nonce,
                "signature_version": "v2",
                "canonical": canonical,
                "signature": sign(canonical),
            }
        )

    def forged(name: str, signed_query: str, sent_query: str, signed_as: str, header: str | None) -> dict:
        method, path, nonce = "GET", f"/v1/history/{DEVICE_ID}", "nonce-" + hashlib.sha256(name.encode()).hexdigest()[:12]
        canonical = (
            canon_v2(method, path, signed_query, nonce, "", account)
            if signed_as == "v2"
            else canon_v1(method, path, nonce, "", account)
        )
        return {
            "name": name,
            "method": method,
            "path": path,
            # What reaches the broker: this query and this header (null: none).
            "query": sent_query,
            "body": "",
            "timestamp": TIMESTAMP,
            "nonce": nonce,
            "signature_version": header,
            "signed_canonical": canonical,
            "signature": sign(canonical),
        }

    invalid = [
        forged("the query changed on the way", "limit=200", "limit=500", "v2", "v2"),
        forged("the query removed on the way", "limit=200", "", "v2", "v2"),
        forged("a v2 signature without the header", "limit=200", "limit=200", "v2", None),
        forged("a v1 signature with the v2 header", "limit=200", "limit=200", "v1", "v2"),
    ]
    return {
        "derivation": (
            "alice's signing key (key_bundle_v2.derivation), device alice-phone; the canon of docs/protocol.md "
            "'Request canon v2' over the raw query as sent; body is UTF-8; signatures base64url without padding. "
            "valid: each verifies under alice's key. invalid: verify the request as it reached the broker — the v2 "
            "canon over `query` when signature_version is 'v2', else the v1 canon — and it must not verify."
        ),
        "account_id": account,
        "device_id": DEVICE_ID,
        "valid": valid,
        "invalid": invalid,
    }


def main() -> None:
    request_v2 = section()
    for path in COPIES:
        vectors = json.loads(path.read_text())
        assert vectors["alice"]["account_id"] == request_v2["account_id"], "alice's key moved"
        vectors["request_v2"] = request_v2
        path.write_text(json.dumps(vectors, indent=2, sort_keys=True, ensure_ascii=False) + "\n")
        print(f"wrote request_v2 into {path}")


if __name__ == "__main__":
    main()
