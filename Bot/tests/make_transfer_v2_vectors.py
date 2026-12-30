"""Writes transfer_v2_vectors.json (docs/protocol.md "Account transfer v2"): the link, the join
proof, the fetch token's hash, the six-digit code and the sealed payload, from fixed keys, and the
links, proofs and sealed payloads every reader must refuse.

    uv run python tests/make_transfer_v2_vectors.py

Everything is fixed (the keys, the secret, the nonce), so the output is the same on every run. The
file goes to both copies: Bot/tests/ and Client/tao-core/tests/vectors/.
"""

from __future__ import annotations

import base64
import hashlib
import hmac
import json
import urllib.parse
from pathlib import Path

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

HERE = Path(__file__).resolve().parent
COPIES = [
    HERE / "transfer_v2_vectors.json",
    HERE.parent.parent / "Client" / "tao-core" / "tests" / "vectors" / "transfer_v2_vectors.json",
]
SERVER = "https://chat.example.org"
TRANSFER_ID = "dHJhbnNmZXItaWQtMDE"
LABEL = "MacBook Алисы"


def b64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def unb64url(value: str) -> bytes:
    return base64.urlsafe_b64decode(value + "=" * (-len(value) % 4))


def seed(s: int) -> bytes:
    return bytes((s + i) % 256 for i in range(32))


def raw_public(key: X25519PrivateKey) -> bytes:
    return key.public_key().public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw)


def link(server: str, transfer_id: str, secret: bytes, offer_public: bytes) -> str:
    query = urllib.parse.urlencode(
        {"v": "2", "server": server, "t": transfer_id, "s": b64url(secret), "k": b64url(offer_public)}
    )
    return f"taos://link-device?{query}"


def join_canon(transfer_id: str, public_key: str, label: str) -> str:
    return "\n".join(
        [
            "tao-silence:transfer-join:v2",
            f"transfer-id:{transfer_id}",
            f"public-key:{public_key}",
            f"label:{label}",
        ]
    )


def proof(secret: bytes, transfer_id: str, public_key: str, label: str) -> str:
    return b64url(hmac.new(secret, join_canon(transfer_id, public_key, label).encode(), hashlib.sha256).digest())


def hkdf(shared: bytes, secret: bytes, info: bytes, length: int) -> bytes:
    return HKDF(algorithm=hashes.SHA256(), length=length, salt=secret, info=info).derive(shared)


def code(shared: bytes, secret: bytes, offer_public: bytes, join_public: bytes) -> str:
    derived = hkdf(shared, secret, b"tao-silence:transfer-code:v2" + offer_public + join_public, 8)
    return f"{int.from_bytes(derived, 'big') % 1_000_000:06d}"


def payload_key(shared: bytes, secret: bytes, offer_public: bytes, join_public: bytes) -> bytes:
    return hkdf(shared, secret, b"tao-silence:transfer:v2" + offer_public + join_public, 32)


def aad(transfer_id: str) -> str:
    return f"tao-silence:transfer:v2\ntransfer-id:{transfer_id}"


def seal(key: bytes, nonce: bytes, transfer_id: str, plaintext: bytes) -> str:
    return b64url(nonce + ChaCha20Poly1305(key).encrypt(nonce, plaintext, aad(transfer_id).encode()))


def main() -> None:
    envelope_vectors = json.loads((HERE / "envelope_vectors.json").read_text(encoding="utf-8"))
    transfer = envelope_vectors["transfer_payload"]
    good = next(case for case in transfer["valid"] if case.get("server_url") == SERVER)
    plaintext = unb64url(good["payload"].rsplit("payload=", 1)[-1])
    assert json.loads(plaintext)["server_url"] == SERVER

    offer = X25519PrivateKey.from_private_bytes(seed(0x40))
    join = X25519PrivateKey.from_private_bytes(seed(0x60))
    other = X25519PrivateKey.from_private_bytes(seed(0x80))
    offer_public, join_public, other_public = raw_public(offer), raw_public(join), raw_public(other)
    secret = seed(0xA0)
    fetch_token = b64url(seed(0xC0))
    nonce = bytes(range(0xE0, 0xEC))

    shared = offer.exchange(X25519PublicKey.from_public_bytes(join_public))
    assert shared == join.exchange(X25519PublicKey.from_public_bytes(offer_public))
    key = payload_key(shared, secret, offer_public, join_public)
    sealed = seal(key, nonce, TRANSFER_ID, plaintext)
    join_public_b64 = b64url(join_public)

    # A sealed payload some other key or transfer made: it never opens.
    other_shared = offer.exchange(X25519PublicKey.from_public_bytes(other_public))
    other_key = payload_key(other_shared, secret, offer_public, other_public)
    tampered = bytearray(unb64url(sealed))
    tampered[-1] ^= 0x01

    good_link = link(SERVER, TRANSFER_ID, secret, offer_public)
    params = {"v": "2", "server": SERVER, "t": TRANSFER_ID, "s": b64url(secret), "k": b64url(offer_public)}

    def with_params(**changes: str | None) -> str:
        merged = {name: value for name, value in {**params, **changes}.items() if value is not None}
        return "taos://link-device?" + urllib.parse.urlencode(merged)

    vectors = {
        "derivation": (
            "docs/protocol.md \"Account transfer v2\". X25519 private keys are raw 32-byte scalars (seed(s) = "
            "bytes (s+i) mod 256); base64url without padding everywhere. open `sealed` with the join key and "
            "read the payload at check_at as a transfer payload"
        ),
        "server": SERVER,
        "transfer_id": TRANSFER_ID,
        "secret": b64url(secret),
        "offer_private_key": b64url(seed(0x40)),
        "offer_public_key": b64url(offer_public),
        "join_private_key": b64url(seed(0x60)),
        "join_public_key": join_public_b64,
        "link": good_link,
        "label": LABEL,
        "join_canon": join_canon(TRANSFER_ID, join_public_b64, LABEL),
        "proof": proof(secret, TRANSFER_ID, join_public_b64, LABEL),
        "fetch_token": fetch_token,
        "fetch_token_hash": hashlib.sha256(fetch_token.encode()).hexdigest(),
        "shared_secret": b64url(shared),
        "code": code(shared, secret, offer_public, join_public),
        "payload_key": b64url(key),
        "nonce": b64url(nonce),
        "aad": aad(TRANSFER_ID),
        "plaintext": b64url(plaintext),
        "sealed": sealed,
        "check_at": transfer["check_at"],
        "links": {
            "valid": [
                {"link": good_link, "why": "as written"},
                {
                    "link": "taos://link-device?k={k}&s={s}&t={t}&server={server}&v=2&x=ignored".format(**params),
                    "why": "another order, the server not percent-encoded, an unknown parameter",
                },
            ],
            "invalid": [
                {"link": with_params(v="1"), "why": "not version 2"},
                {"link": with_params(v=None), "why": "no version"},
                {"link": with_params(s=None), "why": "no secret"},
                {"link": with_params(s=b64url(secret[:16])), "why": "the secret is not 32 bytes"},
                {"link": with_params(k=b64url(offer_public[:31])), "why": "the offer key is not 32 bytes"},
                {"link": with_params(t=""), "why": "an empty transfer id"},
                {"link": with_params(t="has space"), "why": "the transfer id is not base64url"},
                {"link": with_params(server=None), "why": "no server"},
                {"link": with_params(server="https://chat.example.org/taos"), "why": "the server has a path"},
                {"link": with_params(server="http://chat.example.org"), "why": "http:// on a host that is not local"},
                {"link": good_link.replace("taos://link-device", "taos://transfer-account"), "why": "another link"},
            ],
        },
        "bad_proofs": [
            {
                "public_key": join_public_b64,
                "label": "MacBook",
                "proof": proof(secret, TRANSFER_ID, join_public_b64, LABEL),
                "why": "the label was changed on the way",
            },
            {
                "public_key": b64url(other_public),
                "label": LABEL,
                "proof": proof(secret, TRANSFER_ID, join_public_b64, LABEL),
                "why": "the public key was swapped on the way",
            },
            {
                "public_key": join_public_b64,
                "label": LABEL,
                "proof": proof(seed(0xA1), TRANSFER_ID, join_public_b64, LABEL),
                "why": "made without the secret",
            },
        ],
        "bad_sealed": [
            {"transfer_id": TRANSFER_ID, "sealed": b64url(bytes(tampered)), "why": "one bit changed"},
            {"transfer_id": "b3RoZXItdHJhbnNmZXI", "sealed": sealed, "why": "another transfer's id in the AAD"},
            {
                "transfer_id": TRANSFER_ID,
                "sealed": seal(other_key, nonce, TRANSFER_ID, plaintext),
                "why": "sealed to another join key",
            },
            {"transfer_id": TRANSFER_ID, "sealed": b64url(nonce[:8]), "why": "shorter than a nonce and a tag"},
        ],
    }
    text = json.dumps(vectors, indent=2, ensure_ascii=False) + "\n"
    for path in COPIES:
        path.write_text(text, encoding="utf-8")
        print(f"wrote {path}")


if __name__ == "__main__":
    main()
