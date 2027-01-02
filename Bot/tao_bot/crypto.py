from __future__ import annotations

import os
import time
import urllib.parse
import uuid
from dataclasses import dataclass, field, replace
from typing import Any, Iterable, Sequence

from cryptography.exceptions import InvalidSignature, InvalidTag
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ed25519, x25519
from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

from . import rotation
from .protocol import (
    ENVELOPE_VERSION,
    KEY_BUNDLE_V2_VERSION,
    AccountRegistration,
    KeyBundle,
    MessageEnvelope,
    SignedRequestParts,
    account_id_from_signing_public_key,
    attachment_file_ids,
    b64decode,
    b64encode,
    canonical_key_bundle,
    canonical_key_bundle_v2,
    canonical_message,
    canonical_request,
    canonical_request_v2,
    canonical_request_v3,
    BROKER_CLOCK,
    SIGNER_ACCOUNT,
    SIGNER_DEVICE,
    deletion_keys,
    envelope_header,
    json_bytes,
)

# docs/protocol.md "Envelope v2": HKDF info of a v2 envelope's key, followed by epk and rpk; and the
# info of a stored v1 envelope (docs/protocol.md "Envelope v1, read only").
MESSAGE_KEY_INFO_V2 = b"tao-silence:message:v2"
MESSAGE_KEY_INFO_V1 = b"tao-silence-message-v1"
# The padding buckets (docs/protocol.md "Envelope v2", Padding); past the last, multiples of it.
PADDING_BUCKETS = (256, 1024, 4096)

# Passwordless account transfer (the TaoS client's "transfer QR"). The raw keys travel in the clear
# inside the payload — no passphrase — so whoever scans it can copy the account. The server never
# sees it. Matches the client's `tao-account-transfer` format.
ACCOUNT_TRANSFER_KIND = "tao-account-transfer"
ACCOUNT_TRANSFER_URL_PREFIX = "taos://transfer-account?payload="
# A transfer payload moves the account for ten minutes from ``created_at``, with this much leeway either way for
# the two devices' clocks (docs/protocol.md "Account Transfer QR").
ACCOUNT_TRANSFER_LIFETIME_SECONDS = 600
ACCOUNT_TRANSFER_CLOCK_LEEWAY_SECONDS = 120
# What an importer says about a payload without a usable ``server_url`` (docs/client.md "Strings",
# ``transfer_no_server``): every client writes the field since schema 27, so such a payload is from an
# older TaoS.
ACCOUNT_TRANSFER_NO_SERVER = (
    "This transfer code is from an older TaoS. Update TaoS on the other device and show a new code."
)
_LOCAL_HTTP_HOSTS = frozenset({"localhost", "127.0.0.1", "::1"})


@dataclass(frozen=True)
class ExportedAccountKeys:
    account_id: str
    device_id: str
    label: str
    server_url: str
    qr_payload: str


@dataclass(frozen=True)
class TransferPayload:
    """A read transfer payload: the account's keys and the server the account lives on."""

    keys: AccountKeys
    account_id: str
    device_id: str | None
    label: str | None
    server_url: str
    created_at: int


def normalize_server_url(value: object) -> str | None:
    """A server address as docs/protocol.md "The broker's public address" defines one, normalized
    (lowercase scheme and host, no default port, no trailing ``/``), or ``None`` when ``value`` is not
    an ``https://`` origin (``http://`` only for ``localhost``, ``127.0.0.1`` and ``[::1]``)."""
    if not isinstance(value, str) or not value or value != value.strip():
        return None
    try:
        parts = urllib.parse.urlsplit(value)
        port = parts.port
    except ValueError:
        return None
    scheme = parts.scheme.lower()
    host = (parts.hostname or "").lower()
    if (
        not host
        or parts.username is not None
        or parts.password is not None
        or parts.path not in ("", "/")
        or "?" in value
        or "#" in value
    ):
        return None
    if scheme == "https":
        default_port = 443
    elif scheme == "http" and host in _LOCAL_HTTP_HOSTS:
        default_port = 80
    else:
        return None
    shown_host = f"[{host}]" if ":" in host else host
    if port is None or port == default_port:
        return f"{scheme}://{shown_host}"
    return f"{scheme}://{shown_host}:{port}"


@dataclass
class AccountKeys:
    signing_private_key: ed25519.Ed25519PrivateKey
    encryption_private_key: x25519.X25519PrivateKey
    # docs/protocol.md "Key rotation and device keys": an account that reissued its keys keeps its
    # id (the hash of its first signing key), counts its rotations, and keeps its earlier
    # encryption keys (oldest first) so what was sealed to them still opens. All three are absent —
    # None, 0, () — for an account that never reissued them.
    account_id_override: str | None = None
    key_generation: int = 0
    previous_encryption_private_keys: tuple[x25519.X25519PrivateKey, ...] = ()
    # This device's own X25519 key, which the account's packages are sealed to; never exported.
    device_private_key: x25519.X25519PrivateKey | None = None
    # docs/protocol.md "Device request keys": this device's own Ed25519 key, which signs its requests
    # once the broker holds its certificate v2; never exported, never in a transfer.
    request_private_key: ed25519.Ed25519PrivateKey | None = None
    # docs/protocol.md "Late devices": whom the rotation that made these keys gave a package, device id to
    # the package key it was sealed to; never exported.
    packaged_devices: dict[str, str] = field(default_factory=dict)

    @classmethod
    def generate(cls) -> AccountKeys:
        return cls(
            signing_private_key=ed25519.Ed25519PrivateKey.generate(),
            encryption_private_key=x25519.X25519PrivateKey.generate(),
        )

    @classmethod
    def from_private_key_bytes(
        cls, *, signing_private_key: bytes, encryption_private_key: bytes
    ) -> AccountKeys:
        return cls(
            signing_private_key=ed25519.Ed25519PrivateKey.from_private_bytes(
                signing_private_key
            ),
            encryption_private_key=x25519.X25519PrivateKey.from_private_bytes(
                encryption_private_key
            ),
        )

    @classmethod
    def import_transfer_payload(cls, payload: str, *, now: float | None = None) -> AccountKeys:
        """Import an account from a passwordless transfer payload — either the full
        ``taos://transfer-account?payload=…`` URL or the bare base64url body. No passphrase: whoever
        holds the payload gets the account, so it does so only for ten minutes after it was made.
        ``read_transfer_payload`` also gives the server the account lives on."""
        return read_transfer_payload(payload, now=now).keys

    @classmethod
    def _read_transfer_payload(cls, payload: str, *, now: float | None) -> TransferPayload:
        wrapper = _decode_json(_transfer_payload_value(payload))
        _require_transfer_kind(wrapper)
        created_at = wrapper.get("created_at")
        moment = BROKER_CLOCK.now() if now is None else now
        if (
            not isinstance(created_at, int)
            or created_at + ACCOUNT_TRANSFER_LIFETIME_SECONDS + ACCOUNT_TRANSFER_CLOCK_LEEWAY_SECONDS < moment
            or created_at > moment + ACCOUNT_TRANSFER_CLOCK_LEEWAY_SECONDS
        ):
            raise ValueError("this transfer payload has expired: make a new one on the other device")
        account = wrapper.get("account")
        if not isinstance(account, dict):
            raise ValueError("missing account in transfer payload")

        keys = cls(
            signing_private_key=ed25519.Ed25519PrivateKey.from_private_bytes(
                b64decode(_require_string(account, "signing_private_key"))
            ),
            encryption_private_key=x25519.X25519PrivateKey.from_private_bytes(
                b64decode(_require_string(account, "encryption_private_key"))
            ),
        )
        # docs/protocol.md "Account Transfer QR": an account that reissued its keys carries its
        # generation, earlier encryption keys and key chain, and its id is the payload's only when the
        # chain runs from the key the id names to the keys carried (the id alone is anyone's).
        generation = account.get("key_generation", 0)
        if type(generation) is not int or generation < 0:
            raise ValueError("transfer payload key_generation is not a count")
        chain = rotation.key_chain_from_json(wrapper.get("key_chain"))
        if chain is None:
            raise ValueError("transfer payload key_chain is malformed")
        if generation == 0 and chain:
            raise ValueError("transfer payload carries a key_chain for an account that never reissued its keys")
        if generation > 0 and not chain:
            raise ValueError(ACCOUNT_TRANSFER_NO_SERVER)
        if generation > 0:
            previous = account.get("previous_encryption_private_keys", [])
            if not isinstance(previous, list) or not all(isinstance(item, str) for item in previous):
                raise ValueError("transfer payload previous_encryption_private_keys is not a list of keys")
            keys = replace(
                keys,
                account_id_override=_require_string(wrapper, "account_id"),
                key_generation=generation,
                previous_encryption_private_keys=tuple(
                    x25519.X25519PrivateKey.from_private_bytes(b64decode(item)) for item in previous
                ),
            )
        if keys.account_id != _require_string(wrapper, "account_id"):
            raise ValueError("transfer payload account_id mismatch")
        if len(chain) != generation or rotation.key_chain_problem(
            keys.account_id,
            chain,
            keys.signing_public_key,
            keys.encryption_public_key if generation > 0 else None,
        ) is not None:
            raise ValueError("transfer payload key_chain does not hold for its keys")
        server_url = normalize_server_url(wrapper.get("server_url"))
        if server_url is None:
            raise ValueError(ACCOUNT_TRANSFER_NO_SERVER)
        device_id = wrapper.get("device_id")
        label = wrapper.get("label")
        return TransferPayload(
            keys=keys,
            account_id=keys.account_id,
            device_id=device_id if isinstance(device_id, str) else None,
            label=label if isinstance(label, str) else None,
            server_url=server_url,
            created_at=created_at,
        )

    @property
    def signing_public_key(self) -> str:
        return b64encode(
            self.signing_private_key.public_key().public_bytes(
                encoding=serialization.Encoding.Raw,
                format=serialization.PublicFormat.Raw,
            )
        )

    @property
    def encryption_public_key(self) -> str:
        return b64encode(
            self.encryption_private_key.public_key().public_bytes(
                encoding=serialization.Encoding.Raw,
                format=serialization.PublicFormat.Raw,
            )
        )

    @property
    def signing_private_key_b64(self) -> str:
        return b64encode(
            self.signing_private_key.private_bytes(
                encoding=serialization.Encoding.Raw,
                format=serialization.PrivateFormat.Raw,
                encryption_algorithm=serialization.NoEncryption(),
            )
        )

    @property
    def encryption_private_key_b64(self) -> str:
        return b64encode(
            self.encryption_private_key.private_bytes(
                encoding=serialization.Encoding.Raw,
                format=serialization.PrivateFormat.Raw,
                encryption_algorithm=serialization.NoEncryption(),
            )
        )

    @property
    def account_id(self) -> str:
        if self.account_id_override:
            return self.account_id_override
        return account_id_from_signing_public_key(self.signing_public_key)

    def registration(
        self, display_name: str | None, *, issued_at: int | None = None
    ) -> AccountRegistration:
        """The registration body with both key-bundle signatures: v1 for every broker, and the
        checkable v2 (docs/protocol.md "Key bundle v2") issued now, or at ``issued_at`` ms."""
        registration = AccountRegistration(
            display_name=display_name,
            signing_public_key=self.signing_public_key,
            encryption_public_key=self.encryption_public_key,
            key_bundle_signature="",
        )
        signature = self.sign(canonical_key_bundle(registration).encode("utf-8"))
        return AccountRegistration(
            display_name=display_name,
            signing_public_key=self.signing_public_key,
            encryption_public_key=self.encryption_public_key,
            key_bundle_signature=signature,
            key_bundle=self.key_bundle(issued_at),
        )

    def key_bundle(self, issued_at: int | None = None) -> KeyBundle:
        """docs/protocol.md "Key bundle v2" over this account's keys, issued now or at
        ``issued_at`` ms."""
        issued_at = int(time.time() * 1000) if issued_at is None else issued_at
        canon = canonical_key_bundle_v2(
            self.signing_public_key, self.encryption_public_key, issued_at
        )
        return KeyBundle(
            version=KEY_BUNDLE_V2_VERSION,
            issued_at=issued_at,
            signature=self.sign(canon.encode("utf-8")),
        )

    def sign(self, message: bytes) -> str:
        return b64encode(self.signing_private_key.sign(message))

    def verify_own_signature(self, message: bytes, signature: str) -> bool:
        try:
            self.signing_private_key.public_key().verify(b64decode(signature), message)
        except InvalidSignature:
            return False
        return True

    def sign_request(
        self,
        *,
        method: str,
        path: str,
        body: bytes,
        device_id: str,
        nonce: str | None = None,
        timestamp: int | None = None,
        query: str | None = None,
        host: str | None = None,
        signer: str = SIGNER_ACCOUNT,
    ) -> SignedRequestParts:
        """The request's signature headers. With ``host`` (the broker's origin, ``request_origin``)
        canon v3 signs the host, the ``signer`` (``"device"``: this device's request key;
        ``"account"``: the account's key) and ``query`` (docs/protocol.md "Request canon v3"). With
        ``query`` alone (the raw query string as sent, without ``?``; ``""`` for none) the v2 canon
        signs it too ("Request canon v2"); with neither, the v1 canon signs the path alone. The time
        is the broker's, as far as the library knows it (``BROKER_CLOCK``)."""
        timestamp = timestamp or int(BROKER_CLOCK.now())
        nonce = nonce or b64encode(os.urandom(18))
        if host is not None:
            if signer == SIGNER_DEVICE:
                if self.request_private_key is None:
                    raise ValueError("this device has no request key")
                sign = lambda message: b64encode(self.request_private_key.sign(message))  # noqa: E731
            elif signer == SIGNER_ACCOUNT:
                sign = self.sign
            else:
                raise ValueError(f"unknown signer {signer!r}")
            canonical = canonical_request_v3(
                host=host,
                signer=signer,
                method=method,
                path=path,
                query=query or "",
                timestamp=timestamp,
                nonce=nonce,
                body=body,
                account_id=self.account_id,
                device_id=device_id,
            )
            return SignedRequestParts(
                account_id=self.account_id,
                device_id=device_id,
                timestamp=timestamp,
                nonce=nonce,
                signature=sign(canonical.encode("utf-8")),
                signature_version="v3",
                signer=signer,
                host=host,
            )
        if query is None:
            canonical = canonical_request(
                method=method,
                path=path,
                timestamp=timestamp,
                nonce=nonce,
                body=body,
                account_id=self.account_id,
                device_id=device_id,
            )
        else:
            canonical = canonical_request_v2(
                method=method,
                path=path,
                query=query,
                timestamp=timestamp,
                nonce=nonce,
                body=body,
                account_id=self.account_id,
                device_id=device_id,
            )
        return SignedRequestParts(
            account_id=self.account_id,
            device_id=device_id,
            timestamp=timestamp,
            nonce=nonce,
            signature=self.sign(canonical.encode("utf-8")),
            signature_version=None if query is None else "v2",
        )

    def decrypt_from_payload(self, envelope: MessageEnvelope) -> bytes:
        """The plaintext of ``envelope``, addressed to this account: a v2 envelope opened with its
        header as AAD and its padding removed, or a stored v1 one opened the old way
        (docs/protocol.md "Envelope v2", "Envelope v1, read only"). Opening needs the whole
        envelope, not only its nonce and ciphertext. Check its signature first. Raises
        ``InvalidTag`` or ``ValueError`` when it does not open."""
        return open_with_message_key(self.message_key(envelope), envelope)

    def message_key(self, envelope: MessageEnvelope) -> bytes:
        """The 32-byte key that opens this one envelope addressed to this account (docs/protocol.md
        "Reports", ``message_key``): HKDF-SHA256 of the X25519 secret of the envelope's ephemeral key
        and this account's encryption key — for v2 with info ``tao-silence:message:v2`` || epk ||
        rpk, for a stored v1 envelope with ``tao-silence-message-v1``. Each envelope has its own
        ephemeral key, so the key opens that envelope and nothing else. An account that reissued its
        keys tries the current key, then the earlier ones, newest first, and gives the key that opens
        the envelope (docs/protocol.md "Key rotation and device keys")."""
        keys = (self.encryption_private_key, *reversed(self.previous_encryption_private_keys))
        if len(keys) == 1:
            return self._message_key_with(self.encryption_private_key, envelope)
        for private_key in keys:
            candidate = self._message_key_with(private_key, envelope)
            try:
                open_with_message_key(candidate, envelope)
            except (InvalidTag, ValueError):
                continue
            return candidate
        return self._message_key_with(self.encryption_private_key, envelope)

    @staticmethod
    def _message_key_with(private_key: x25519.X25519PrivateKey, envelope: MessageEnvelope) -> bytes:
        wrapper = _decode_json(envelope.ciphertext)
        ephemeral_public_key = b64decode(_require_string(wrapper, "ephemeral_public_key"))
        shared = private_key.exchange(x25519.X25519PublicKey.from_public_bytes(ephemeral_public_key))
        own_public_key = private_key.public_key().public_bytes(
            encoding=serialization.Encoding.Raw, format=serialization.PublicFormat.Raw
        )
        return _derive_message_key(shared, _message_key_info(envelope, ephemeral_public_key, own_public_key))

    # ---- docs/protocol.md "Key rotation and device keys" ----------------------------------------

    def device_key_certificate(self, device_id: str) -> dict[str, str]:
        """``{"public_key", "signature"}`` for ``PUT /v1/devices/{device_id}/key``: this device's
        own key (made now if there is none yet), certified by the account's current signing key."""
        if self.device_private_key is None:
            self.device_private_key = x25519.X25519PrivateKey.generate()
        public_key = b64encode(rotation.x25519_public(self.device_private_key))
        canon = rotation.canonical_device_key(self.account_id, device_id, public_key)
        return {"public_key": public_key, "signature": self.sign(canon.encode("utf-8"))}

    def ensure_device_keys(self) -> bool:
        """Makes this device's package key and request key when it has none (docs/protocol.md
        "Device request keys"); whether it made one — the caller stores the keys before it sends a
        certificate with them."""
        made = False
        if self.device_private_key is None:
            self.device_private_key = x25519.X25519PrivateKey.generate()
            made = True
        if self.request_private_key is None:
            self.request_private_key = ed25519.Ed25519PrivateKey.generate()
            made = True
        return made

    @property
    def request_public_key(self) -> str | None:
        if self.request_private_key is None:
            return None
        return b64encode(rotation.ed25519_public(self.request_private_key))

    def device_key_certificate_v2(self, device_id: str, issued_at: int | None = None) -> dict[str, Any]:
        """This device's certificate v2 under the account's current keys and generation
        (docs/protocol.md "Device request keys"): the package and request keys, made now if missing,
        signed by the account and by the request key. For ``POST /v1/devices``,
        ``PUT /v1/devices/{device_id}/key`` and a rotation's ``device_key``."""
        self.ensure_device_keys()
        assert self.device_private_key is not None and self.request_private_key is not None
        issued_at = rotation.now_ms() if issued_at is None else issued_at
        request_key = b64encode(rotation.ed25519_public(self.request_private_key))
        package_key = b64encode(rotation.x25519_public(self.device_private_key))
        canon = rotation.canonical_device_key_v2(
            self.account_id,
            device_id,
            request_public_key=request_key,
            package_public_key=package_key,
            key_generation=self.key_generation,
            issued_at=issued_at,
        ).encode("utf-8")
        return {
            "version": rotation.DEVICE_KEY_V2_VERSION,
            "request_public_key": request_key,
            "package_public_key": package_key,
            "key_generation": self.key_generation,
            "issued_at": issued_at,
            "signature": self.sign(canon),
            "request_signature": b64encode(self.request_private_key.sign(canon)),
        }

    def rotate(
        self,
        *,
        devices: Iterable[rotation.RotationDevice],
        key_chain: Sequence[rotation.KeyRotation],
        own_device_id: str,
        issued_at: int | None = None,
        new_keys: AccountKeys | None = None,
    ) -> tuple[AccountKeys, dict[str, Any], list[str]]:
        """Reissue this account's keys (docs/client.md "Key rotation", steps 2 and 3): the new
        identity, the body of ``POST /v1/accounts/me/keys/rotate``, and the device ids left out
        (their device key is missing or does not verify under the current signing key). Store the
        new identity only once the broker took the body."""
        problem = rotation.key_chain_problem(
            self.account_id, key_chain, self.signing_public_key, self.encryption_public_key
        )
        if problem is not None:
            raise ValueError(f"this account's own key chain does not hold: {problem}")
        issued_at = rotation.now_ms() if issued_at is None else issued_at
        if key_chain and issued_at <= key_chain[-1].issued_at:
            issued_at = key_chain[-1].issued_at + 1
        fresh = new_keys or AccountKeys.generate()
        generation = self.key_generation + 1
        canon = rotation.canonical_key_rotation(
            self.account_id,
            generation=generation,
            previous_signing_public_key=self.signing_public_key,
            signing_public_key=fresh.signing_public_key,
            encryption_public_key=fresh.encryption_public_key,
            issued_at=issued_at,
        ).encode("utf-8")
        record = rotation.KeyRotation(
            generation=generation,
            previous_signing_public_key=self.signing_public_key,
            signing_public_key=fresh.signing_public_key,
            encryption_public_key=fresh.encryption_public_key,
            issued_at=issued_at,
            previous_signature=self.sign(canon),
            signature=fresh.sign(canon),
        )
        bundle = fresh.sign(
            canonical_key_bundle_v2(fresh.signing_public_key, fresh.encryption_public_key, issued_at).encode("utf-8")
        )
        previous = (*self.previous_encryption_private_keys, self.encryption_private_key)
        packaged: dict[str, str] = {}
        left_out: list[str] = []
        for device in devices:
            if device.device_id == own_device_id:
                continue
            # docs/protocol.md "Device request keys", "Retired keys": a certificate v2 only under the
            # current key, at the current generation; a v1 certificate (the transition) only under the
            # current key too — a device certifies its key again at every start and after a package.
            if device.certificate is not None:
                certified = rotation.device_key_v2_problem(
                    self.account_id, device.device_id, device.certificate, self.signing_public_key, self.key_generation
                ) is None
            else:
                certified = rotation.device_key_verifies(
                    self.account_id, device.device_id, device.public_key, device.signature, [self.signing_public_key]
                )
            # "Late devices": it has not taken the last keys yet, so nothing certifies it under them;
            # that the last rotation sealed a package to this very key does, while the broker holds it.
            late = device.package_waiting and self.packaged_devices.get(device.device_id) == device.public_key
            if certified or late:
                packaged[device.device_id] = device.public_key
            else:
                left_out.append(device.device_id)
        plaintext = rotation.key_package_plaintext(
            account_id=self.account_id,
            key_generation=generation,
            signing_private_key=fresh.signing_private_key_b64,
            encryption_private_key=fresh.encryption_private_key_b64,
            previous_encryption_private_keys=[b64encode(rotation.private_bytes(key)) for key in previous],
            packaged_devices=packaged,
        )
        packages = [
            {
                "device_id": device_id,
                "package": rotation.seal_key_package(
                    package_public_key,
                    account_id=self.account_id,
                    device_id=device_id,
                    key_generation=generation,
                    plaintext=plaintext,
                ),
            }
            for device_id, package_public_key in packaged.items()
        ]
        # docs/protocol.md "Key rotation and device keys": every other active device is either in
        # ``packages`` or named in ``leave_out``; the broker refuses a rotation that skips one.
        body = {
            "rotation": record.as_json(),
            "key_bundle": {"version": 2, "issued_at": issued_at, "signature": bundle},
            "packages": packages,
            # Every other device without a package is named (docs/protocol.md "Key rotation").
            "leave_out": left_out,
        }
        rotated = AccountKeys(
            signing_private_key=fresh.signing_private_key,
            encryption_private_key=fresh.encryption_private_key,
            account_id_override=self.account_id,
            key_generation=generation,
            previous_encryption_private_keys=previous,
            device_private_key=self.device_private_key,
            request_private_key=self.request_private_key,
            packaged_devices=packaged,
        )
        if self.request_private_key is not None:
            # This device's own certificate under the new keys, stored with the rotation; its request
            # key does not change (docs/protocol.md "Device request keys").
            body["device_key"] = rotated.device_key_certificate_v2(own_device_id, issued_at)
        return rotated, body, left_out

    def install_key_package(self, response: dict[str, Any], device_id: str) -> AccountKeys:
        """The identity a ``GET /v1/devices/{device_id}/key-package`` answer hands this device,
        checked as docs/protocol.md "Key rotation" says. ``ValueError`` when it does not check."""
        if self.device_private_key is None:
            raise ValueError("this device has no device key")
        generation = response.get("key_generation")
        chain = rotation.key_chain_from_json(response.get("key_chain"))
        package = response.get("package")
        if type(generation) is not int or chain is None or not isinstance(package, str):
            raise ValueError("the key package answer is malformed")
        if generation != len(chain) or generation <= self.key_generation:
            raise ValueError("the key package is not for the account's current generation")
        content = rotation.open_key_package(
            self.device_private_key, package, account_id=self.account_id, device_id=device_id, key_generation=generation
        )
        try:
            fresh = AccountKeys.from_private_key_bytes(
                signing_private_key=b64decode(str(content["signing_private_key"])),
                encryption_private_key=b64decode(str(content["encryption_private_key"])),
            )
            previous = tuple(
                x25519.X25519PrivateKey.from_private_bytes(b64decode(item))
                for item in content.get("previous_encryption_private_keys", [])
            )
        except (KeyError, TypeError, ValueError) as error:
            raise ValueError(f"the key package's keys are malformed: {error}") from error
        problem = rotation.key_chain_problem(
            self.account_id, chain, fresh.signing_public_key, fresh.encryption_public_key
        )
        if problem is not None:
            raise ValueError(f"the key package's chain does not hold: {problem}")
        if self.signing_public_key not in {key for key, _ in rotation.signing_keys(chain, fresh.signing_public_key)}:
            raise ValueError("the key package's chain does not contain this device's signing key")
        known = {rotation.private_bytes(key) for key in previous}
        merged = list(previous)
        for key in (*self.previous_encryption_private_keys, self.encryption_private_key):
            if rotation.private_bytes(key) not in known:
                merged.append(key)
                known.add(rotation.private_bytes(key))
        return AccountKeys(
            signing_private_key=fresh.signing_private_key,
            encryption_private_key=fresh.encryption_private_key,
            account_id_override=self.account_id,
            key_generation=generation,
            previous_encryption_private_keys=tuple(merged),
            device_private_key=self.device_private_key,
            request_private_key=self.request_private_key,
            packaged_devices=rotation.packaged_devices_of(content),
        )

    def message_envelope(
        self,
        *,
        sender_device_id: str,
        recipient_account_id: str,
        recipient_encryption_public_key: str,
        plaintext: bytes,
        push_behavior: str | None = None,
        push_preview: str | None = None,
        push_image_url: str | None = None,
        chat_id: str | None = None,
    ) -> MessageEnvelope:
        """A v2 envelope of ``plaintext`` for ``recipient_account_id``. ``chat_id`` is ``"we"`` for a
        copy in We (docs/protocol.md "Envelope v2": signed and in the AAD), None for a direct one."""
        return self._signed_envelope(
            sender_account_id=self.account_id,
            sender_device_id=sender_device_id,
            recipient_account_id=recipient_account_id,
            recipient_encryption_public_key=recipient_encryption_public_key,
            plaintext=plaintext,
            push_behavior=push_behavior,
            push_preview=push_preview,
            push_image_url=push_image_url,
            chat_id=chat_id,
        )

    def delegated_sync_envelope(
        self,
        *,
        sender_device_id: str,
        account_id: str,
        account_encryption_public_key: str,
        plaintext: bytes,
    ) -> MessageEnvelope:
        """A delegated self-sync (protocol "Delegated Self-Sync"): an envelope from ``account_id`` to
        ``account_id`` — the person who granted this bot ``self-sync`` — sealed to that person's
        encryption key and signed with *this* bot's key from its ``sender_device_id``. Send it with
        ``TaoBotClient.send_delegated_message``; build ``plaintext`` with
        ``delegated_sync_plaintext``. Never pushed."""
        return self._signed_envelope(
            sender_account_id=account_id,
            sender_device_id=sender_device_id,
            recipient_account_id=account_id,
            recipient_encryption_public_key=account_encryption_public_key,
            plaintext=plaintext,
            push_behavior="suppress",
        )

    def _signed_envelope(
        self,
        *,
        sender_account_id: str,
        sender_device_id: str,
        recipient_account_id: str,
        recipient_encryption_public_key: str,
        plaintext: bytes,
        push_behavior: str | None = None,
        push_preview: str | None = None,
        push_image_url: str | None = None,
        chat_id: str | None = None,
    ) -> MessageEnvelope:
        # The deletion keys come from the plaintext, so every envelope this library builds has them.
        keys = deletion_keys(plaintext)
        # docs/protocol.md "Envelope v2": the header first, since the ciphertext is bound to it.
        envelope = MessageEnvelope(
            version=ENVELOPE_VERSION,
            chat_id=chat_id,
            message_id=str(uuid.uuid4()),
            sender_account_id=sender_account_id,
            sender_device_id=sender_device_id,
            recipient_account_id=recipient_account_id,
            # Milliseconds since epoch — whole-second resolution let a reply tie with (or, after
            # truncation, precede) the message it answered, so clients sorting by sent_at showed them
            # out of order. The value is signed verbatim, so it stays an opaque integer end to end.
            sent_at=int(BROKER_CLOCK.now() * 1000),
            nonce=b64encode(os.urandom(12)),
            ciphertext="",
            envelope_signature="",
            push_behavior=push_behavior,
            # Retired (docs/protocol.md "Messages"): a push carries no text of the message, so the
            # argument is accepted for older callers and never sent.
            push_preview=None,
            push_image_url=push_image_url,
            client_message_id=keys.client_message_id,
            target_client_message_id=keys.target_client_message_id,
            thread_root_id=keys.thread_root_id,
            file_ids=attachment_file_ids(plaintext),
        )
        envelope = replace(
            envelope,
            ciphertext=seal_envelope_ciphertext(envelope, recipient_encryption_public_key, plaintext),
        )
        return replace(
            envelope,
            envelope_signature=self.sign(canonical_message(envelope).encode("utf-8")),
        )

    def signed_by_current_key(self, envelope: MessageEnvelope) -> MessageEnvelope:
        """``envelope`` as it goes now (docs/protocol.md "Retired keys", sending again under the new
        key): unchanged when its signature verifies under this account's current signing key, else
        the same envelope — the same ``message_id``, header and ciphertext — with a new
        ``envelope_signature`` by the current key. Sealing does not involve the sender's keys, so
        nothing is sealed again; the broker answers a copy it already stored as a retry."""
        canon = canonical_message(envelope).encode("utf-8")
        try:
            ed25519.Ed25519PublicKey.from_public_bytes(b64decode(self.signing_public_key)).verify(
                b64decode(envelope.envelope_signature), canon
            )
            return envelope
        except (InvalidSignature, ValueError, TypeError):
            return replace(envelope, envelope_signature=self.sign(canon))

    def _raw_export(self) -> dict[str, Any]:
        export: dict[str, Any] = {
            "version": "v1",
            "signing_private_key": self.signing_private_key_b64,
            "encryption_private_key": self.encryption_private_key_b64,
        }
        if self.key_generation > 0:
            export["key_generation"] = self.key_generation
            export["previous_encryption_private_keys"] = [
                b64encode(rotation.private_bytes(key)) for key in self.previous_encryption_private_keys
            ]
        return export

    def export_for_transfer(
        self,
        *,
        device_id: str,
        label: str,
        server_url: str,
        created_at: int | None = None,
        key_chain: Sequence[rotation.KeyRotation] = (),
    ) -> ExportedAccountKeys:
        """Export this account as a passwordless transfer payload (the TaoS client's "transfer QR").

        There is NO passphrase: the raw account keys travel in the clear inside the payload, so
        whoever scans it can copy the account. The server never receives it. ``server_url`` is the
        server the account lives on (an ``https://`` origin, normalized; ``ValueError`` otherwise):
        the importer connects there. ``qr_payload`` is the full ``taos://transfer-account?payload=…``
        URL. ``key_chain`` is this account's own chain (``GET /v1/accounts/{id}``): an account that
        reissued its keys must give the one that ends at its keys, which the payload carries so the
        importer can tie the id to them (``ValueError`` otherwise).
        """
        normalized = normalize_server_url(server_url)
        if normalized is None:
            raise ValueError(f"server_url is not an https:// origin: {server_url!r}")
        chain = list(key_chain) if self.key_generation > 0 else []
        if self.key_generation > 0 and (
            len(chain) != self.key_generation
            or rotation.key_chain_problem(self.account_id, chain, self.signing_public_key, self.encryption_public_key)
            is not None
        ):
            raise ValueError("this account's key chain does not end at its keys: fetch it from the broker first")
        wrapper = {
            "version": "v1",
            "kind": ACCOUNT_TRANSFER_KIND,
            "created_at": int(BROKER_CLOCK.now()) if created_at is None else created_at,
            "device_id": device_id,
            "label": label,
            "account_id": self.account_id,
            "server_url": normalized,
            "account": self._raw_export(),
        }
        if chain:
            wrapper["key_chain"] = [record.as_json() for record in chain]
        return ExportedAccountKeys(
            account_id=self.account_id,
            device_id=device_id,
            label=label,
            server_url=normalized,
            qr_payload=f"{ACCOUNT_TRANSFER_URL_PREFIX}{b64encode(json_bytes(wrapper))}",
        )


def read_transfer_payload(payload: str, *, now: float | None = None) -> TransferPayload:
    """Read a transfer payload (the full ``taos://transfer-account?payload=…`` URL or the bare
    base64url body): the account's keys and its ``server_url``. Refuses an expired payload, one whose
    keys do not reproduce ``account_id`` — for an account that reissued its keys, through its
    ``key_chain`` — and one without a usable ``server_url`` or, reissued, without a chain
    (``ACCOUNT_TRANSFER_NO_SERVER``: both are from an older TaoS)."""
    return AccountKeys._read_transfer_payload(payload, now=now)


def padded_length(length: int) -> int:
    """How long a ``length``-byte plaintext is once padded (docs/protocol.md "Envelope v2",
    Padding): the smallest of 256, 1024 and 4096 bytes that holds it and the 0x80 marker, past that
    the next multiple of 4096."""
    need = length + 1
    for bucket in PADDING_BUCKETS:
        if need <= bucket:
            return bucket
    step = PADDING_BUCKETS[-1]
    return -(-need // step) * step


def pad_plaintext(plaintext: bytes) -> bytes:
    """``plaintext`` || 0x80 || 0x00.. to ``padded_length``."""
    total = padded_length(len(plaintext))
    return plaintext + b"\x80" + bytes(total - len(plaintext) - 1)


def unpad_plaintext(padded: bytes) -> bytes:
    """``padded`` without its trailing zeros and its 0x80 marker; ``ValueError`` without one."""
    end = len(padded.rstrip(b"\x00"))
    if end == 0 or padded[end - 1] != 0x80:
        raise ValueError("the plaintext has no padding marker")
    return padded[: end - 1]


def seal_envelope_ciphertext(
    envelope: MessageEnvelope,
    recipient_encryption_public_key: str,
    plaintext: bytes,
    *,
    ephemeral_private_key: x25519.X25519PrivateKey | None = None,
) -> str:
    """The ``ciphertext`` field of the v2 ``envelope`` (docs/protocol.md "Envelope v2", Sealing):
    ``plaintext`` padded and sealed for the recipient's key, bound to the envelope's header
    (``version``, ids, ``sent_at`` and ``nonce`` must already be set) as AAD. Sign the envelope
    after. ``ephemeral_private_key`` is for the shared vectors; leave it out."""
    if envelope.version != ENVELOPE_VERSION:
        raise ValueError("only a v2 envelope is sealed")
    recipient_public_key = b64decode(recipient_encryption_public_key)
    ephemeral = ephemeral_private_key or x25519.X25519PrivateKey.generate()
    ephemeral_public_key = ephemeral.public_key().public_bytes(
        encoding=serialization.Encoding.Raw, format=serialization.PublicFormat.Raw
    )
    shared = ephemeral.exchange(x25519.X25519PublicKey.from_public_bytes(recipient_public_key))
    message_key = _derive_message_key(
        shared, MESSAGE_KEY_INFO_V2 + ephemeral_public_key + recipient_public_key
    )
    sealed = ChaCha20Poly1305(message_key).encrypt(
        b64decode(envelope.nonce),
        pad_plaintext(plaintext),
        envelope_header(envelope).encode("utf-8"),
    )
    return b64encode(
        json_bytes(
            {"ephemeral_public_key": b64encode(ephemeral_public_key), "ciphertext": b64encode(sealed)}
        )
    )


def open_with_message_key(message_key: bytes, envelope: MessageEnvelope) -> bytes:
    """Open ``envelope`` with its own message key (``AccountKeys.message_key``): the inner
    ``ciphertext`` of the JSON the envelope's ``ciphertext`` field encodes, with its ``nonce`` — for
    v2 with the envelope's header as AAD and the padding removed, for a stored v1 envelope with
    neither. Raises ``cryptography.exceptions.InvalidTag`` when the key is not this envelope's (or
    its header changed), ``ValueError`` when it has no padding marker or an unknown version."""
    wrapper = _decode_json(envelope.ciphertext)
    sealed = b64decode(_require_string(wrapper, "ciphertext"))
    nonce = b64decode(envelope.nonce)
    match envelope.version:
        case None:
            return ChaCha20Poly1305(message_key).decrypt(nonce, sealed, None)
        case "v2":
            aad = envelope_header(envelope).encode("utf-8")
            return unpad_plaintext(ChaCha20Poly1305(message_key).decrypt(nonce, sealed, aad))
        case other:
            raise ValueError(f"unknown envelope version: {other!r}")


def _message_key_info(
    envelope: MessageEnvelope, ephemeral_public_key: bytes, recipient_public_key: bytes
) -> bytes:
    match envelope.version:
        case None:
            return MESSAGE_KEY_INFO_V1
        case "v2":
            return MESSAGE_KEY_INFO_V2 + ephemeral_public_key + recipient_public_key
        case other:
            raise ValueError(f"unknown envelope version: {other!r}")


def _derive_message_key(shared_key: bytes, info: bytes) -> bytes:
    return HKDF(
        algorithm=hashes.SHA256(),
        length=32,
        salt=None,
        info=info,
    ).derive(shared_key)


def _decode_json(value: str) -> dict[str, object]:
    import json

    result = json.loads(b64decode(value))
    if not isinstance(result, dict):
        raise ValueError("expected json object")
    return result


def _require_string(payload: dict[str, object], key: str) -> str:
    value = payload.get(key)
    if not isinstance(value, str):
        raise ValueError(f"missing string field: {key}")
    return value


def _transfer_payload_value(value: str) -> str:
    """The base64url body of a transfer payload, accepting either the bare body or the full
    ``taos://transfer-account?payload=…`` URL (mirrors the client's QR ingestion)."""
    if value.startswith("taos://"):
        _, _, query = value.partition("?")
        for part in query.split("&"):
            name, _, raw = part.partition("=")
            if name == "payload" and raw:
                return raw
        raise ValueError("transfer url missing payload")
    return value


def _require_transfer_kind(wrapper: dict[str, object]) -> None:
    match wrapper:
        case {"version": "v1", "kind": "tao-account-transfer"}:
            return
        case _:
            raise ValueError("unsupported account transfer payload")
