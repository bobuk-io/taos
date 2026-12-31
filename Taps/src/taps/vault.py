"""The service's keys, opened by one passphrase that is typed on the page and kept nowhere.

``vault.json`` holds an X25519 key pair whose private half is encrypted (AES-GCM) under a key made from
the passphrase (scrypt). Anything the service must keep but nobody may read without the passphrase — the
log of calls and messages — is sealed to the public half: writing needs nothing, so the phone's calls are
logged while the service is locked; reading needs the private half, which exists in memory only between
an unlock and a lock. The Telegram session's key is made from the same passphrase (taps/telegram/tap.py).

Each sealed record carries its own ephemeral key pair: X25519 with the service's public key, HKDF-SHA256,
AES-GCM. Without the passphrase, ``vault.json`` and every sealed record are useless.
"""

from __future__ import annotations

import base64
import hashlib
import json
import os
from pathlib import Path

from cryptography.exceptions import InvalidTag
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

from taps.common import save_json

MIN_PASSPHRASE = 8
SEAL_INFO = b"taps sealed record v1"


class WrongPassphrase(Exception):
    pass


def _b64(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).decode().rstrip("=")


def _unb64(text: str) -> bytes:
    return base64.urlsafe_b64decode(text + "=" * (-len(text) % 4))


def passphrase_key(passphrase: str, salt: bytes) -> bytes:
    return hashlib.scrypt(passphrase.encode(), salt=salt, n=2**15, r=8, p=1, maxmem=64 * 1024 * 1024, dklen=32)


def _raw(public: X25519PublicKey) -> bytes:
    return public.public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw)


def _box_key(shared: bytes, ephemeral: bytes, recipient: bytes) -> bytes:
    return HKDF(algorithm=hashes.SHA256(), length=32, salt=ephemeral + recipient, info=SEAL_INFO).derive(shared)


def seal(public_key: bytes, plaintext: bytes) -> str:
    """Encrypt to the service's public key: only the opened vault can read it."""
    ephemeral = X25519PrivateKey.generate()
    ephemeral_public = _raw(ephemeral.public_key())
    key = _box_key(ephemeral.exchange(X25519PublicKey.from_public_bytes(public_key)), ephemeral_public, public_key)
    nonce = os.urandom(12)
    return _b64(ephemeral_public + nonce + AESGCM(key).encrypt(nonce, plaintext, None))


class Vault:
    def __init__(self, path: Path) -> None:
        self.path = path
        self._private: X25519PrivateKey | None = None

    @property
    def exists(self) -> bool:
        return self.path.exists()

    @property
    def open(self) -> bool:
        return self._private is not None

    def _stored(self) -> dict[str, str]:
        return dict(json.loads(self.path.read_text()))

    @property
    def public_key(self) -> bytes | None:
        return _unb64(self._stored()["public"]) if self.exists else None

    def create(self, passphrase: str) -> None:
        """Make the keys, under a passphrase chosen now; the vault is then open."""
        if self.exists:
            raise ValueError("the service has a passphrase already")
        if len(passphrase) < MIN_PASSPHRASE:
            raise ValueError(f"the passphrase needs at least {MIN_PASSPHRASE} characters")
        private = X25519PrivateKey.generate()
        salt, nonce = os.urandom(16), os.urandom(12)
        raw = private.private_bytes(serialization.Encoding.Raw, serialization.PrivateFormat.Raw, serialization.NoEncryption())
        self.path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        save_json(self.path, {"version": 1, "salt": _b64(salt), "nonce": _b64(nonce), "public": _b64(_raw(private.public_key())),
                              "private": _b64(AESGCM(passphrase_key(passphrase, salt)).encrypt(nonce, raw, None))})
        self.path.chmod(0o600)
        self._private = private

    def unlock(self, passphrase: str) -> None:
        """WrongPassphrase when it is not the one the vault was made with."""
        stored = self._stored()
        try:
            raw = AESGCM(passphrase_key(passphrase, _unb64(stored["salt"]))).decrypt(
                _unb64(stored["nonce"]), _unb64(stored["private"]), None)
        except InvalidTag:
            raise WrongPassphrase("Wrong passphrase.") from None
        self._private = X25519PrivateKey.from_private_bytes(raw)

    def lock(self) -> None:
        self._private = None

    def unseal(self, sealed: str) -> bytes:
        if self._private is None:
            raise PermissionError("locked")
        blob = _unb64(sealed)
        ephemeral, nonce, ciphertext = blob[:32], blob[32:44], blob[44:]
        public = _raw(self._private.public_key())
        key = _box_key(self._private.exchange(X25519PublicKey.from_public_bytes(ephemeral)), ephemeral, public)
        return AESGCM(key).decrypt(nonce, ciphertext, None)
