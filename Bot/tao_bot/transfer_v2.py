"""Account transfer v2 (docs/protocol.md "Account transfer v2 (schema 46)").

The QR is an invitation, not the account: ``taos://link-device?v=2&server=…&t=…&s=…&k=…``. The new
device (N) answers it with a one-time X25519 key of its own through the broker, both devices show the
same six-digit code, and the device with the account (A) sends the ordinary transfer payload sealed to
N's key. The broker never sees the secret ``s``, so it can neither read the payload nor put a key of
its own in N's place.

N: :func:`link_device` (or :func:`parse_transfer_link` + :func:`make_join` for the pieces).
A: :class:`TransferOffer`, opened with :func:`offer_transfer`.
"""

from __future__ import annotations

import asyncio
import hashlib
import hmac
import os
import re
import time
import unicodedata
import urllib.parse
from collections.abc import Awaitable, Callable, Sequence
from dataclasses import dataclass, field
from typing import Any

from cryptography.exceptions import InvalidTag
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import x25519
from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

from . import rotation
from .client import TaoBotClient, TaoBotRequestError, _blocking_request
from .crypto import AccountKeys, TransferPayload, normalize_server_url, read_transfer_payload
from .protocol import b64decode, b64encode, json_bytes

TRANSFER_V2_CAPABILITY = "transfer-v2"
LINK_PREFIX = "taos://link-device"
JOIN_DOMAIN = "tao-silence:transfer-join:v2"
CODE_INFO = b"tao-silence:transfer-code:v2"
PAYLOAD_INFO = b"tao-silence:transfer:v2"
NONCE_BYTES = 12
TAG_BYTES = 16
MAX_SEALED_BYTES = 256 * 1024
LABEL_MAX_CHARACTERS = 64
DEFAULT_POLL_INTERVAL = 2.0
# The rendezvous lives ten minutes at the broker; a poll past that only meets 410.
TRANSFER_LIFETIME_SECONDS = 600

# The strings the spec gives (docs/protocol.md "Account transfer v2").
NOT_A_TRANSFER_CODE = "This is not a TaoS transfer code."
DID_NOT_COME_THROUGH = "This transfer did not come through. Show a new code on the other device."
SOMEBODY_ELSE_ANSWERED = "Somebody else answered this transfer code. Nothing was sent. Show a new code."
FAILURES = {
    "transfer_taken": "This transfer code was already used. Show a new one on the other device.",
    "transfer_cancelled": "The other device cancelled the transfer.",
    "transfer_expired": "This transfer code has expired. Show a new one on the other device.",
    "transfer_not_found": "This transfer code has expired. Show a new one on the other device.",
    "transfer_delivered": "This transfer code was already used. Show a new one on the other device.",
}

_BASE64URL = re.compile(r"[A-Za-z0-9_-]*")
_TRANSFER_ID = re.compile(r"[A-Za-z0-9_-]{1,64}")


class TransferFailed(RuntimeError):
    """A transfer that cannot go on: ``error`` is the broker's code (``transfer_taken``,
    ``transfer_cancelled``, ``transfer_expired``, …) or ``proof_invalid`` / ``sealed_invalid`` /
    ``timeout``; the message is what a person is told."""

    def __init__(self, error: str, message: str | None = None) -> None:
        super().__init__(message or FAILURES.get(error, error))
        self.error = error


def _strict_b64url(value: str) -> bytes | None:
    if not _BASE64URL.fullmatch(value) or len(value) % 4 == 1:
        return None
    try:
        return b64decode(value)
    except ValueError:
        return None


@dataclass(frozen=True)
class TransferLink:
    """A read ``taos://link-device`` link: the server, the rendezvous id, the secret and A's offer key."""

    server: str
    transfer_id: str
    secret: bytes
    offer_public_key: bytes

    def as_link(self) -> str:
        query = urllib.parse.urlencode(
            {
                "v": "2",
                "server": self.server,
                "t": self.transfer_id,
                "s": b64encode(self.secret),
                "k": b64encode(self.offer_public_key),
            }
        )
        return f"{LINK_PREFIX}?{query}"


def is_transfer_link(value: str) -> bool:
    """Whether ``value`` is a ``taos://link-device`` link at all (it may still be refused)."""
    stripped = value.strip()
    return stripped == LINK_PREFIX or stripped.startswith(LINK_PREFIX + "?")


def parse_transfer_link(value: str) -> TransferLink:
    """The link's five parameters, checked; ``ValueError(NOT_A_TRANSFER_CODE)`` when one is missing
    or wrong. Unknown parameters are ignored; ``server`` is read with or without percent-encoding."""
    stripped = value.strip()
    if not stripped.startswith(LINK_PREFIX + "?"):
        raise ValueError(NOT_A_TRANSFER_CODE)
    query = stripped[len(LINK_PREFIX) + 1 :]
    params: dict[str, str] = {}
    for part in query.split("&"):
        name, separator, raw = part.partition("=")
        if not separator:
            continue
        params.setdefault(urllib.parse.unquote(name), urllib.parse.unquote(raw))
    if params.get("v") != "2":
        raise ValueError(NOT_A_TRANSFER_CODE)
    transfer_id = params.get("t", "")
    if not _TRANSFER_ID.fullmatch(transfer_id):
        raise ValueError(NOT_A_TRANSFER_CODE)
    secret = _strict_b64url(params.get("s", ""))
    offer = _strict_b64url(params.get("k", ""))
    if secret is None or len(secret) != 32 or offer is None or len(offer) != 32:
        raise ValueError(NOT_A_TRANSFER_CODE)
    server = normalize_server_url(params.get("server"))
    if server is None:
        raise ValueError(NOT_A_TRANSFER_CODE)
    return TransferLink(server=server, transfer_id=transfer_id, secret=secret, offer_public_key=offer)


def join_canon(transfer_id: str, public_key: str, label: str) -> str:
    return "\n".join([JOIN_DOMAIN, f"transfer-id:{transfer_id}", f"public-key:{public_key}", f"label:{label}"])


def join_proof(secret: bytes, transfer_id: str, public_key: str, label: str) -> str:
    """base64url of HMAC-SHA256 keyed with the secret over the join canon."""
    canon = join_canon(transfer_id, public_key, label).encode("utf-8")
    return b64encode(hmac.new(secret, canon, hashlib.sha256).digest())


def proof_verifies(secret: bytes, transfer_id: str, public_key: str, label: str, proof: str) -> bool:
    given = _strict_b64url(proof) if isinstance(proof, str) else None
    if given is None or len(given) != 32:
        return False
    expected = b64decode(join_proof(secret, transfer_id, public_key, label))
    return hmac.compare_digest(given, expected)


def fetch_token_hash(token: str) -> str:
    """Lowercase hex SHA-256 of the token's base64url text."""
    return hashlib.sha256(token.encode("utf-8")).hexdigest()


def check_label(label: str) -> str:
    """``label`` when it is 1–64 characters with no control character; ``ValueError`` otherwise."""
    if not 1 <= len(label) <= LABEL_MAX_CHARACTERS or any(unicodedata.category(c) == "Cc" for c in label):
        raise ValueError("a device label is 1-64 characters with no control character")
    return label


def _raw_public(private_key: x25519.X25519PrivateKey) -> bytes:
    return private_key.public_key().public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw)


def shared_secret(private_key: x25519.X25519PrivateKey, peer_public_key: bytes) -> bytes:
    """X25519 of our one-time key and the peer's; an all-zero result is refused."""
    try:
        shared = private_key.exchange(x25519.X25519PublicKey.from_public_bytes(peer_public_key))
    except ValueError as error:
        raise ValueError(DID_NOT_COME_THROUGH) from error
    if not any(shared):
        raise ValueError(DID_NOT_COME_THROUGH)
    return shared


def _hkdf(shared: bytes, secret: bytes, info: bytes, length: int) -> bytes:
    return HKDF(algorithm=hashes.SHA256(), length=length, salt=secret, info=info).derive(shared)


def transfer_code(shared: bytes, secret: bytes, offer_public_key: bytes, join_public_key: bytes) -> str:
    """The six digits both devices show."""
    derived = _hkdf(shared, secret, CODE_INFO + offer_public_key + join_public_key, 8)
    return f"{int.from_bytes(derived, 'big') % 1_000_000:06d}"


def format_code(code: str) -> str:
    """``"123456"`` as a person reads it: ``"123 456"``."""
    return f"{code[:3]} {code[3:]}"


def payload_key(shared: bytes, secret: bytes, offer_public_key: bytes, join_public_key: bytes) -> bytes:
    return _hkdf(shared, secret, PAYLOAD_INFO + offer_public_key + join_public_key, 32)


def transfer_aad(transfer_id: str) -> bytes:
    return f"tao-silence:transfer:v2\ntransfer-id:{transfer_id}".encode("utf-8")


def seal_payload(key: bytes, transfer_id: str, plaintext: bytes, *, nonce: bytes | None = None) -> str:
    """``sealed``: base64url(nonce || ChaCha20-Poly1305 ciphertext and tag). ``nonce`` is for the
    shared vectors; leave it out."""
    nonce = os.urandom(NONCE_BYTES) if nonce is None else nonce
    if len(nonce) != NONCE_BYTES:
        raise ValueError("a nonce is 12 bytes")
    return b64encode(nonce + ChaCha20Poly1305(key).encrypt(nonce, plaintext, transfer_aad(transfer_id)))


def open_payload(key: bytes, transfer_id: str, sealed: str) -> bytes:
    """The payload's JSON bytes; ``ValueError(DID_NOT_COME_THROUGH)`` when it does not open."""
    raw = _strict_b64url(sealed) if isinstance(sealed, str) else None
    if raw is None or len(raw) < NONCE_BYTES + TAG_BYTES or len(raw) > MAX_SEALED_BYTES:
        raise ValueError(DID_NOT_COME_THROUGH)
    try:
        return ChaCha20Poly1305(key).decrypt(raw[:NONCE_BYTES], raw[NONCE_BYTES:], transfer_aad(transfer_id))
    except InvalidTag as error:
        raise ValueError(DID_NOT_COME_THROUGH) from error


def transfer_payload_bytes(
    keys: AccountKeys,
    *,
    device_id: str,
    label: str,
    server_url: str,
    key_chain: Sequence[rotation.KeyRotation] = (),
    created_at: int | None = None,
) -> bytes:
    """The transfer payload's JSON bytes, exactly what a v1 QR base64url-encodes."""
    exported = keys.export_for_transfer(
        device_id=device_id, label=label, server_url=server_url, key_chain=key_chain, created_at=created_at
    )
    return b64decode(exported.qr_payload.rsplit("payload=", 1)[-1])


# N, the new device.


@dataclass
class TransferJoin:
    """N's answer to a link: its one-time key, its fetch token and its proof."""

    link: TransferLink
    label: str
    private_key: x25519.X25519PrivateKey
    fetch_token: str
    public_key: str = field(init=False)

    def __post_init__(self) -> None:
        self.public_key = b64encode(_raw_public(self.private_key))

    @property
    def proof(self) -> str:
        return join_proof(self.link.secret, self.link.transfer_id, self.public_key, self.label)

    def body(self) -> dict[str, str]:
        """The body of ``POST /v1/transfers/{t}/join``."""
        return {
            "public_key": self.public_key,
            "label": self.label,
            "fetch_token_hash": fetch_token_hash(self.fetch_token),
            "proof": self.proof,
        }

    def _shared(self) -> bytes:
        return shared_secret(self.private_key, self.link.offer_public_key)

    def code(self) -> str:
        return transfer_code(self._shared(), self.link.secret, self.link.offer_public_key, b64decode(self.public_key))

    def open(self, sealed: str) -> bytes:
        key = payload_key(self._shared(), self.link.secret, self.link.offer_public_key, b64decode(self.public_key))
        return open_payload(key, self.link.transfer_id, sealed)

    def read_payload(self, sealed: str, *, now: float | None = None) -> TransferPayload:
        """Opens ``sealed`` and reads it as any transfer payload; its ``server_url`` must also be the
        link's server."""
        payload = read_transfer_payload(b64encode(self.open(sealed)), now=now)
        if payload.server_url != self.link.server:
            raise ValueError("the transfer payload names another server than its link")
        return payload


def make_join(
    link: TransferLink,
    *,
    label: str,
    private_key: x25519.X25519PrivateKey | None = None,
    fetch_token: str | None = None,
) -> TransferJoin:
    """N's join for ``link``; ``private_key`` and ``fetch_token`` are for the shared vectors."""
    return TransferJoin(
        link=link,
        label=check_label(label),
        private_key=private_key or x25519.X25519PrivateKey.generate(),
        fetch_token=fetch_token or b64encode(os.urandom(32)),
    )


def _failure(error: TaoBotRequestError) -> TransferFailed:
    name = error.payload.get("error") if isinstance(error.payload, dict) else None
    if isinstance(name, str) and name in FAILURES:
        return TransferFailed(name)
    return TransferFailed(name if isinstance(name, str) else f"http_{error.status}", str(error))


async def _unsigned(server: str, method: str, path: str, body: dict[str, Any] | None = None) -> dict[str, Any]:
    data = json_bytes(body) if body is not None else b""
    return await asyncio.to_thread(
        _blocking_request, f"{server}{path}", method, data, {"content-type": "application/json"}
    )


def print_code(code: str) -> None:
    print(f"Transfer code: {format_code(code)} - confirm it on the other device.", flush=True)


async def link_device(
    link: str,
    *,
    label: str,
    on_code: Callable[[str], Awaitable[None] | None] = print_code,
    poll_interval: float = DEFAULT_POLL_INTERVAL,
    timeout: float = TRANSFER_LIFETIME_SECONDS + 60,
) -> TransferPayload:
    """N's side: join the rendezvous ``link`` names, report the six-digit code through ``on_code``,
    wait for A to confirm and return the payload it sent (read as any transfer payload, its server the
    link's). Raises :class:`TransferFailed` when the code was taken, cancelled or expired, the payload
    does not open, or nothing came within ``timeout`` seconds."""
    parsed = parse_transfer_link(link)
    join = make_join(parsed, label=label)
    path = f"/v1/transfers/{parsed.transfer_id}"
    try:
        await _unsigned(parsed.server, "POST", f"{path}/join", join.body())
    except TaoBotRequestError as error:
        raise _failure(error) from error
    reported = on_code(join.code())
    if reported is not None and hasattr(reported, "__await__"):
        await reported
    deadline = time.monotonic() + timeout
    query = "?" + urllib.parse.urlencode({"token": join.fetch_token})
    while True:
        try:
            answer = await _unsigned(parsed.server, "GET", f"{path}/payload{query}")
        except TaoBotRequestError as error:
            raise _failure(error) from error
        sealed = answer.get("sealed")
        if answer.get("state") == "sealed" and isinstance(sealed, str):
            try:
                return join.read_payload(sealed)
            except ValueError as error:
                raise TransferFailed("sealed_invalid", str(error)) from error
        if time.monotonic() >= deadline:
            raise TransferFailed("timeout", FAILURES["transfer_expired"])
        await asyncio.sleep(poll_interval)


# A, the device that has the account.


@dataclass
class OfferSecrets:
    """A's secret and one-time offer pair for one rendezvous."""

    secret: bytes
    private_key: x25519.X25519PrivateKey

    @classmethod
    def make(cls) -> OfferSecrets:
        return cls(secret=os.urandom(32), private_key=x25519.X25519PrivateKey.generate())

    @property
    def public_key(self) -> bytes:
        return _raw_public(self.private_key)

    def link(self, server: str, transfer_id: str) -> str:
        return TransferLink(server, transfer_id, self.secret, self.public_key).as_link()

    def proof_verifies(self, transfer_id: str, public_key: str, label: str, proof: str) -> bool:
        return proof_verifies(self.secret, transfer_id, public_key, label, proof)

    def _keys_for(self, join_public_key: str) -> tuple[bytes, bytes]:
        join_public = _strict_b64url(join_public_key)
        if join_public is None or len(join_public) != 32:
            raise ValueError(DID_NOT_COME_THROUGH)
        return shared_secret(self.private_key, join_public), join_public

    def code(self, join_public_key: str) -> str:
        shared, join_public = self._keys_for(join_public_key)
        return transfer_code(shared, self.secret, self.public_key, join_public)

    def seal(self, transfer_id: str, join_public_key: str, plaintext: bytes) -> str:
        shared, join_public = self._keys_for(join_public_key)
        return seal_payload(payload_key(shared, self.secret, self.public_key, join_public), transfer_id, plaintext)


@dataclass(frozen=True)
class JoinedDevice:
    """Who answered the offer, once its proof verified, and the code A shows beside its name."""

    label: str
    public_key: str
    code: str


class TransferOffer:
    """A's side of one rendezvous, through ``client`` (signed requests, after ``server_info()``)."""

    def __init__(self, client: TaoBotClient, *, server_url: str | None = None) -> None:
        server = normalize_server_url(server_url or client.base_url)
        if server is None:
            raise ValueError(f"not a server origin: {server_url or client.base_url!r}")
        self.client = client
        self.server = server
        self.secrets = OfferSecrets.make()
        self.transfer_id: str | None = None
        self.expires_at: int | None = None
        self.joined: JoinedDevice | None = None

    @property
    def path(self) -> str:
        if self.transfer_id is None:
            raise RuntimeError("the offer is not open yet")
        return f"/v1/transfers/{self.transfer_id}"

    @property
    def link(self) -> str:
        if self.transfer_id is None:
            raise RuntimeError("the offer is not open yet")
        return self.secrets.link(self.server, self.transfer_id)

    async def open(self) -> str:
        """``POST /v1/transfers``; the link to show."""
        answer = await self.client._signed_json(method="POST", path="/v1/transfers", payload={})
        transfer_id = answer.get("transfer_id")
        if not isinstance(transfer_id, str) or not _TRANSFER_ID.fullmatch(transfer_id):
            raise RuntimeError(f"the broker gave no transfer id: {answer!r}")
        self.transfer_id = transfer_id
        expires_at = answer.get("expires_at")
        self.expires_at = expires_at if isinstance(expires_at, int) else None
        return self.link

    async def status(self) -> dict[str, Any]:
        """``GET /v1/transfers/{t}``."""
        try:
            return await self.client._request(method="GET", path=self.path, body=b"", signed=True)
        except TaoBotRequestError as error:
            raise _failure(error) from error

    async def wait_for_join(
        self, *, poll_interval: float = DEFAULT_POLL_INTERVAL, timeout: float = TRANSFER_LIFETIME_SECONDS
    ) -> JoinedDevice:
        """Polls until somebody joined; checks the proof (a forged one cancels the rendezvous and
        raises ``TransferFailed("proof_invalid")``) and returns the joiner with the code."""
        deadline = time.monotonic() + timeout
        while True:
            answer = await self.status()
            joiner = answer.get("joiner")
            if answer.get("state") == "cancelled":
                raise TransferFailed("transfer_cancelled")
            if answer.get("state") in ("joined", "sealed") and isinstance(joiner, dict):
                public_key, label, proof = joiner.get("public_key"), joiner.get("label"), joiner.get("proof")
                if not (
                    isinstance(public_key, str)
                    and isinstance(label, str)
                    and isinstance(proof, str)
                    and self.secrets.proof_verifies(self.transfer_id or "", public_key, label, proof)
                ):
                    await self.cancel()
                    raise TransferFailed("proof_invalid", SOMEBODY_ELSE_ANSWERED)
                self.joined = JoinedDevice(label=label, public_key=public_key, code=self.secrets.code(public_key))
                return self.joined
            if time.monotonic() >= deadline:
                raise TransferFailed("timeout", FAILURES["transfer_expired"])
            await asyncio.sleep(poll_interval)

    async def send(
        self,
        keys: AccountKeys | None = None,
        *,
        label: str = "TaoS bot",
        key_chain: Sequence[rotation.KeyRotation] = (),
    ) -> dict[str, Any]:
        """A's **Add**: seals the transfer payload of ``keys`` (the client's by default) to the joiner
        and sends it (``PUT /v1/transfers/{t}/payload``)."""
        if self.joined is None:
            raise RuntimeError("nobody has joined yet: wait_for_join() first")
        keys = keys or self.client.keys
        plaintext = transfer_payload_bytes(
            keys, device_id=self.client.device_id, label=label, server_url=self.server, key_chain=key_chain
        )
        sealed = self.secrets.seal(self.transfer_id or "", self.joined.public_key, plaintext)
        try:
            return await self.client._signed_json(method="PUT", path=f"{self.path}/payload", payload={"sealed": sealed})
        except TaoBotRequestError as error:
            raise _failure(error) from error

    async def wait_for_delivery(
        self, *, poll_interval: float = DEFAULT_POLL_INTERVAL, timeout: float = TRANSFER_LIFETIME_SECONDS
    ) -> None:
        deadline = time.monotonic() + timeout
        while True:
            state = (await self.status()).get("state")
            if state == "delivered":
                return
            if state == "cancelled":
                raise TransferFailed("transfer_cancelled")
            if time.monotonic() >= deadline:
                raise TransferFailed("timeout", FAILURES["transfer_expired"])
            await asyncio.sleep(poll_interval)

    async def cancel(self) -> dict[str, Any]:
        """A's **Cancel**: ``DELETE /v1/transfers/{t}``."""
        try:
            return await self.client._request(method="DELETE", path=self.path, body=b"", signed=True)
        except TaoBotRequestError as error:
            raise _failure(error) from error


async def offer_transfer(client: TaoBotClient, *, server_url: str | None = None) -> TransferOffer:
    """Opens a rendezvous for ``client``'s account; ``offer.link`` is what to show."""
    offer = TransferOffer(client, server_url=server_url)
    await offer.open()
    return offer
