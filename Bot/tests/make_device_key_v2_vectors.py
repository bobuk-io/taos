"""Writes the `device_key_v2` and `request_v3` sections of envelope_vectors.json (docs/protocol.md
"Device request keys", "Request canon v3").

    uv run python tests/make_device_key_v2_vectors.py

Ed25519 signatures are deterministic, so the output is the same on every run. The sections go into
both copies of the file: Bot/tests/ and Client/tao-core/tests/vectors/.
"""

from __future__ import annotations

import base64
import hashlib
import json
from pathlib import Path

from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey

HERE = Path(__file__).resolve().parent
COPIES = [
    HERE / "envelope_vectors.json",
    HERE.parent.parent / "Client" / "tao-core" / "tests" / "vectors" / "envelope_vectors.json",
]
HOST = "https://chat.example.org"
TIMESTAMP = 1790000000
ISSUED_AT = 1795000000000


def b64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def seed(s: int) -> bytes:
    return bytes((s + i) % 256 for i in range(32))


def ed25519(s: int) -> Ed25519PrivateKey:
    return Ed25519PrivateKey.from_private_bytes(seed(s))


def x25519_public(s: int) -> str:
    raw = X25519PrivateKey.from_private_bytes(seed(s)).public_key()
    return b64url(raw.public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw))


def public(key: Ed25519PrivateKey) -> str:
    return b64url(key.public_key().public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw))


def account_id(key: Ed25519PrivateKey) -> str:
    raw = key.public_key().public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw)
    number = int.from_bytes(hashlib.sha256(raw).digest(), "big")
    alphabet = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
    digits = ""
    while number:
        number, rest = divmod(number, 62)
        digits = alphabet[rest] + digits
    return digits or "0"


def sign(key: Ed25519PrivateKey, canon: str) -> str:
    return b64url(key.sign(canon.encode()))


def certificate_canon(account: str, device: str, request_key: str, package_key: str, generation: int, issued_at: int) -> str:
    return (
        f"tao-silence:device-key:v2\naccount-id:{account}\ndevice-id:{device}\n"
        f"request-public-key:{request_key}\npackage-public-key:{package_key}\n"
        f"key-generation:{generation}\nissued-at:{issued_at}"
    )


def certificate(account_key, account, device, request_key, package_key, generation=0, issued_at=ISSUED_AT, signed_as=None):
    """A device certificate v2; `signed_as` overrides what the two signatures are made over."""
    canon = certificate_canon(account, device, public(request_key), package_key, generation, issued_at)
    signed = signed_as or canon
    return canon, {
        "version": 2,
        "request_public_key": public(request_key),
        "package_public_key": package_key,
        "key_generation": generation,
        "issued_at": issued_at,
        "signature": sign(account_key, signed),
        "request_signature": sign(request_key, signed),
    }


def device_key_section() -> dict:
    alice, mallory, bob = ed25519(1), ed25519(7), ed25519(3)
    account = account_id(alice)
    mac_request, phone_request = ed25519(70), ed25519(80)
    mac_package, phone_package = x25519_public(50), x25519_public(60)

    valid = []
    for device, request_key, package_key in [
        ("alice-mac", mac_request, mac_package),
        ("alice-phone", phone_request, phone_package),
    ]:
        canon, cert = certificate(alice, account, device, request_key, package_key)
        valid.append({"why": f"{device}, certified by alice at generation 0", "device_id": device,
                      "device_key": cert, "canonical": canon})

    _, mac_cert = certificate(alice, account, "alice-mac", mac_request, mac_package)
    invalid = []

    def refuse(why: str, device: str, cert: dict) -> None:
        invalid.append({"why": why, "device_id": device, "device_key": cert})

    refuse("alice-mac's certificate presented for another device id", "alice-phone", mac_cert)
    _, forged = certificate(mallory, account, "alice-mac", mac_request, mac_package)
    refuse("the account signature is mallory's", "alice-mac", forged)
    _, for_bob = certificate(alice, account_id(bob), "alice-mac", mac_request, mac_package)
    refuse("a certificate for bob's account id", "alice-mac", for_bob)
    refuse("no request_signature", "alice-mac", {k: v for k, v in mac_cert.items() if k != "request_signature"})
    refuse("request_signature by another request key", "alice-mac",
           {**mac_cert, "request_signature": sign(phone_request, certificate_canon(
               account, "alice-mac", public(mac_request), mac_package, 0, ISSUED_AT))})
    refuse("another request key under alice-mac's signatures", "alice-mac",
           {**mac_cert, "request_public_key": public(phone_request)})
    refuse("another package key under alice-mac's signatures", "alice-mac",
           {**mac_cert, "package_public_key": phone_package})
    refuse("the generation changed after signing (signed at 0, says 1)", "alice-mac",
           {**mac_cert, "key_generation": 1})
    _, gen1 = certificate(alice, account, "alice-mac", mac_request, mac_package, generation=1)
    refuse("certified at generation 1 while the account is at 0", "alice-mac", gen1)
    refuse("a version 1 certificate's fields", "alice-mac", {"public_key": mac_package, "signature": mac_cert["signature"]})
    return {
        "derivation": (
            "alice's account key is key_bundle_v2's (ed25519 seed bytes((s+i)%256), s=1), mallory s=7, bob s=3; "
            "request keys are ed25519 seeds alice-mac s=70, alice-phone s=80; package keys are key_rotation's x25519 "
            "device keys (alice-mac s=50, alice-phone s=60); issued_at fixed. A certificate is accepted for "
            "(account_id, device_id) when it is version 2, both keys are 32 bytes, key_generation is the account's "
            "(here 0), `signature` verifies under the account's signing key and `request_signature` under "
            "request_public_key, both over the canon built from the certificate's own fields and the given ids."
        ),
        "account_id": account,
        "account_signing_public_key": public(alice),
        "account_key_generation": 0,
        "request_keys": {"alice-mac": public(mac_request), "alice-phone": public(phone_request)},
        "valid": valid,
        "invalid": invalid,
    }


def request_canon(host, signer, method, path, query, nonce, body, account, device) -> str:
    body_hash = hashlib.sha256(body.encode()).hexdigest()
    return (
        f"tao-silence:request:v3\nhost:{host}\nsigner:{signer}\nmethod:{method}\npath:{path}\nquery:{query}\n"
        f"timestamp:{TIMESTAMP}\nnonce:{nonce}\nbody-sha256:{body_hash}\naccount-id:{account}\ndevice-id:{device}"
    )


def request_section() -> dict:
    alice = ed25519(1)
    account = account_id(alice)
    phone_request, mac_request = ed25519(80), ed25519(70)
    keys = {"device": phone_request, "account": alice}

    def nonce_of(name: str) -> str:
        return "nonce-" + hashlib.sha256(name.encode()).hexdigest()[:12]

    valid = []
    for name, signer, method, path, query, body, device in [
        ("no query, signed by the device", "device", "GET", "/v1/roster", "", "", "alice-phone"),
        ("a query, signed by the device", "device", "GET", "/v1/history/alice-phone", "limit=200&before_sequence=42", "", "alice-phone"),
        ("the live socket handshake", "device", "GET", "/v1/live/alice-phone", "calls=1&groups=1&system=1", "", "alice-phone"),
        ("a body, signed by the device", "device", "PUT", "/v1/system-messages/read", "", '{"up_to_id":41}', "alice-phone"),
        ("a new device signs in with the account key", "account", "POST", "/v1/devices", "",
         '{"device_id":"alice-phone","label":"Phone"}', "alice-phone"),
    ]:
        nonce = nonce_of(name)
        canonical = request_canon(HOST, signer, method, path, query, nonce, body, account, device)
        valid.append({
            "name": name, "host": HOST, "signer": signer, "method": method, "path": path, "query": query,
            "url": path + (f"?{query}" if query else ""), "body": body, "timestamp": TIMESTAMP,
            "nonce": nonce, "device_id": device, "canonical": canonical,
            "signature": sign(keys[signer], canonical),
        })

    def forged(name, signed_host, sent_host, signed_signer, sent_signer, key, signed_as="v3") -> dict:
        method, path, query, device = "GET", "/v1/history/alice-phone", "limit=200", "alice-phone"
        nonce = nonce_of(name)
        if signed_as == "v3":
            canonical = request_canon(signed_host, signed_signer, method, path, query, nonce, "", account, device)
        else:
            body_hash = hashlib.sha256(b"").hexdigest()
            canonical = (
                f"tao-silence:request:v2\nmethod:{method}\npath:{path}\nquery:{query}\ntimestamp:{TIMESTAMP}\n"
                f"nonce:{nonce}\nbody-sha256:{body_hash}\naccount-id:{account}\ndevice-id:{device}"
            )
        return {
            "name": name, "method": method, "path": path, "query": query, "body": "", "timestamp": TIMESTAMP,
            "nonce": nonce, "device_id": device,
            # What reaches the broker: this host and signer in the v3 canon.
            "host": sent_host, "signer": sent_signer,
            "signed_canonical": canonical, "signature": sign(key, canonical),
        }

    invalid = [
        forged("signed for another host", "https://other.example.org", HOST, "device", "device", phone_request),
        forged("the signer changed on the way: a device signature presented as the account's", HOST, HOST, "device", "account", phone_request),
        forged("the signer changed on the way: an account signature presented as the device's", HOST, HOST, "account", "device", alice),
        forged("another device's request key", HOST, HOST, "device", "device", mac_request),
        forged("a v2 signature presented as v3", HOST, HOST, "account", "account", alice, signed_as="v2"),
    ]
    return {
        "derivation": (
            "alice's account key (key_bundle_v2.derivation, s=1) and alice-phone's request key (device_key_v2, s=80). "
            "The canon of docs/protocol.md 'Request canon v3' over the host and signer given; body is UTF-8; signatures "
            "base64url without padding. valid: each verifies under the key its signer names (`device`: alice-phone's "
            "request key, `account`: alice's signing key). invalid: rebuild the v3 canon from what reached the broker "
            "(host, signer and the rest) and verify under the key the signer names; it must not verify."
        ),
        "account_id": account,
        "device_id": "alice-phone",
        "account_signing_public_key": public(alice),
        "device_request_public_key": public(phone_request),
        "valid": valid,
        "invalid": invalid,
    }


def main() -> None:
    device_key_v2 = device_key_section()
    request_v3 = request_section()
    for path in COPIES:
        vectors = json.loads(path.read_text())
        assert vectors["alice"]["account_id"] == request_v3["account_id"], "alice's key moved"
        vectors["device_key_v2"] = device_key_v2
        vectors["request_v3"] = request_v3
        path.write_text(json.dumps(vectors, indent=2, sort_keys=True, ensure_ascii=False) + "\n")
        print(f"wrote device_key_v2 and request_v3 into {path}")


if __name__ == "__main__":
    main()
