"""Lazy E2E file content. Only the opaque combined ciphertext is uploaded to the broker.

A file whose ciphertext fits one upload (plaintext up to ``PART_PLAINTEXT_BYTES``) is one encrypted
file; a larger one goes in parts (``blob.parts``, docs/protocol.md "Big files in parts"): each part
an ordinary encrypted file of its own, all under the file's one key, each with its own nonce.
"""

from __future__ import annotations

import hashlib
import hmac
import http.client
import os
import re
from collections.abc import Awaitable, Callable, Mapping
from dataclasses import dataclass
from typing import Any

from cryptography.hazmat.primitives.ciphers.aead import AESGCM

from .protocol import b64decode, b64encode

MAX_ENCRYPTED_FILE_BYTES = 64 * 1024 * 1024
# The AES-GCM overhead of one encrypted file: the 12-byte nonce and the 16-byte tag.
ENCRYPTION_OVERHEAD = 28
# The plaintext of one encrypted file at most, and of every part but the last.
PART_PLAINTEXT_BYTES = MAX_ENCRYPTED_FILE_BYTES - ENCRYPTION_OVERHEAD
# The most parts a file may have (docs/protocol.md "Big files in parts"): the most ids one message
# deletion can name. A descriptor with more is refused; a bigger file is refused before it goes up.
MAX_PARTS = 500
MAX_PLAINTEXT_BYTES = MAX_PARTS * PART_PLAINTEXT_BYTES
# How many times a part whose transfer broke off on the link is sent or fetched again.
PART_RETRIES = 3

_FILE_ID_RE = re.compile(r"[0-9a-f]{32}")
_SHA256_RE = re.compile(r"[0-9a-f]{64}")


@dataclass(frozen=True)
class FilePart:
    """One part of a big file: an ordinary encrypted file. ``size_bytes`` counts its ciphertext,
    as the upload receipt does."""

    file_id: str
    sha256: str
    size_bytes: int

    def __post_init__(self) -> None:
        if (
            not isinstance(self.file_id, str)
            or not _FILE_ID_RE.fullmatch(self.file_id)
            or not isinstance(self.sha256, str)
            or not _SHA256_RE.fullmatch(self.sha256)
            or type(self.size_bytes) is not int
            or not ENCRYPTION_OVERHEAD <= self.size_bytes <= MAX_ENCRYPTED_FILE_BYTES
        ):
            raise ValueError("invalid encrypted file part")

    def as_payload(self) -> dict[str, Any]:
        return {"file_id": self.file_id, "sha256": self.sha256, "size_bytes": self.size_bytes}


@dataclass(frozen=True)
class FileBlob:
    """The ``blob`` of an attachment. With ``parts`` the file went in parts; ``file_id`` and
    ``sha256`` then repeat the first part's (so a client from before parts still decodes the
    message), and ``size_bytes`` is the whole plaintext either way."""

    file_id: str
    key_b64: str
    sha256: str
    size_bytes: int  # Plaintext length, unlike the upload response's ciphertext length.
    parts: tuple[FilePart, ...] | None = None

    def __post_init__(self) -> None:
        if (
            not isinstance(self.file_id, str)
            or not _FILE_ID_RE.fullmatch(self.file_id)
            or not isinstance(self.sha256, str)
            or not _SHA256_RE.fullmatch(self.sha256)
            or not isinstance(self.key_b64, str)
            or not re.fullmatch(r"[A-Za-z0-9_-]{43}=?", self.key_b64)
            or len(b64decode(self.key_b64)) != 32
            or type(self.size_bytes) is not int
            or self.size_bytes < 0
        ):
            raise ValueError("invalid encrypted file descriptor")
        if self.parts is None:
            if self.size_bytes > PART_PLAINTEXT_BYTES:
                raise ValueError("invalid encrypted file descriptor")
            return
        parts = self.parts
        if (
            not isinstance(parts, tuple)
            or not parts
            or len(parts) > MAX_PARTS
            or not all(isinstance(part, FilePart) for part in parts)
            or len({part.file_id for part in parts}) != len(parts)
            or sum(part.size_bytes - ENCRYPTION_OVERHEAD for part in parts) != self.size_bytes
            or (self.file_id, self.sha256) != (parts[0].file_id, parts[0].sha256)
        ):
            raise ValueError("invalid encrypted file parts")

    @property
    def file_ids(self) -> tuple[str, ...]:
        """Every encrypted file this blob stands for: its parts in order, or its one file."""
        return tuple(part.file_id for part in self.parts) if self.parts else (self.file_id,)

    def part_blobs(self) -> tuple[FileBlob, ...]:
        """Each part as the one-file blob it is (the file's key, the part's id, digest and
        plaintext length); a file that is not in parts is its own only part."""
        if not self.parts:
            return (self,)
        return tuple(
            FileBlob(
                file_id=part.file_id,
                key_b64=self.key_b64,
                sha256=part.sha256,
                size_bytes=part.size_bytes - ENCRYPTION_OVERHEAD,
            )
            for part in self.parts
        )

    def as_payload(self) -> dict[str, Any]:
        payload: dict[str, Any] = {
            "file_id": self.file_id,
            "key_b64": self.key_b64,
            "sha256": self.sha256,
            "size_bytes": self.size_bytes,
        }
        if self.parts:
            payload["parts"] = [part.as_payload() for part in self.parts]
        return payload

    @classmethod
    def from_payload(cls, value: dict[str, Any]) -> FileBlob:
        raw_parts = value.get("parts")
        if raw_parts is None:
            return cls(
                file_id=value["file_id"],
                key_b64=value["key_b64"],
                sha256=value["sha256"],
                size_bytes=value["size_bytes"],
            )
        if (
            not isinstance(raw_parts, list)
            or len(raw_parts) > MAX_PARTS
            or not all(isinstance(p, dict) for p in raw_parts)
        ):
            raise ValueError("invalid encrypted file parts")
        parts = tuple(
            FilePart(file_id=p.get("file_id"), sha256=p.get("sha256"), size_bytes=p.get("size_bytes"))
            for p in raw_parts
        )
        if not parts:
            raise ValueError("invalid encrypted file parts")
        # The top file_id and sha256 are the first part's for older readers; parts decide.
        return cls(
            file_id=parts[0].file_id,
            key_b64=value["key_b64"],
            sha256=parts[0].sha256,
            size_bytes=value["size_bytes"],
            parts=parts,
        )


def seal_file_part(data: bytes | memoryview, key: bytes) -> bytes:
    """One encrypted file's combined bytes (nonce + ciphertext + tag) under ``key``, with a fresh
    nonce: a whole small file, or one part of a big one."""
    if not 0 <= len(data) <= PART_PLAINTEXT_BYTES:
        raise ValueError("file plaintext must be 0 bytes through 64MiB minus 28 bytes")
    nonce = os.urandom(12)
    return nonce + AESGCM(key).encrypt(nonce, bytes(data), None)


def encrypt_file(data: bytes) -> tuple[bytes, str]:
    key = os.urandom(32)
    return seal_file_part(data, key), b64encode(key)


def decrypt_file(ciphertext: bytes, blob: FileBlob) -> bytes:
    """One encrypted file (or one part, as ``FileBlob.part_blobs`` gives it), checked: its size,
    its digest, the AEAD tag and the plaintext length."""
    if blob.parts:
        raise ValueError("a file in parts is opened part by part")
    if len(ciphertext) != blob.size_bytes + ENCRYPTION_OVERHEAD or not hmac.compare_digest(
        hashlib.sha256(ciphertext).hexdigest(), blob.sha256
    ):
        raise ValueError("encrypted file size or digest mismatch")
    plaintext = AESGCM(b64decode(blob.key_b64)).decrypt(
        ciphertext[:12], ciphertext[12:], None
    )
    if len(plaintext) != blob.size_bytes:
        raise ValueError("file plaintext size mismatch")
    return plaintext


def is_transient_transfer_error(error: BaseException) -> bool:
    """A transfer that broke off on the link — refused connection, reset, timeout, a body cut
    short, a proxy in front of the broker that lost it (502, 503, 504) — and is worth another try;
    never the broker refusing or failing the file."""
    from .client import TaoBotRequestError

    if isinstance(error, TaoBotRequestError):
        return error.status in (408, 429, 502, 503, 504)
    return isinstance(error, (OSError, http.client.HTTPException))


async def _with_retries(attempt: Callable[[], Awaitable[Any]]) -> Any:
    import asyncio

    for retry in range(PART_RETRIES + 1):
        try:
            return await attempt()
        except Exception as error:
            if retry == PART_RETRIES or not is_transient_transfer_error(error):
                raise
            await asyncio.sleep(0.5 * (1 << retry))
    raise AssertionError("unreachable")


async def upload_file(
    data: bytes, upload: Callable[[bytes], Awaitable[Mapping[str, Any]]]
) -> FileBlob:
    """Encrypts ``data`` under a fresh key and uploads it with ``upload`` (one encrypted file's
    combined bytes in, the broker's receipt out): as one file when it fits, otherwise in parts, one
    after another, each retried on its own when its upload breaks off. Every receipt must describe
    exactly the bytes sent."""
    key = os.urandom(32)
    view = memoryview(data)

    async def send(chunk: memoryview) -> FilePart:
        ciphertext = seal_file_part(chunk, key)
        receipt = await _with_retries(lambda: upload(ciphertext))
        digest = hashlib.sha256(ciphertext).hexdigest()
        if receipt.get("sha256") != digest or receipt.get("size_bytes") != len(ciphertext):
            raise ValueError("broker returned inconsistent encrypted file metadata")
        return FilePart(file_id=receipt.get("file_id"), sha256=digest, size_bytes=len(ciphertext))

    if len(data) > MAX_PLAINTEXT_BYTES:
        raise ValueError("file too large: at most 500 parts")
    if len(data) <= PART_PLAINTEXT_BYTES:
        part = await send(view)
        return FileBlob(part.file_id, b64encode(key), part.sha256, len(data))
    parts = []
    for offset in range(0, len(data), PART_PLAINTEXT_BYTES):
        parts.append(await send(view[offset : offset + PART_PLAINTEXT_BYTES]))
    return FileBlob(
        file_id=parts[0].file_id,
        key_b64=b64encode(key),
        sha256=parts[0].sha256,
        size_bytes=len(data),
        parts=tuple(parts),
    )


async def download_file(blob: FileBlob, fetch: Callable[[FileBlob], Awaitable[bytes]]) -> bytes:
    """The plaintext of ``blob``: ``fetch`` gets one encrypted file's ciphertext (at most its
    ``size_bytes + 28`` bytes); a file in parts is fetched part by part, each checked and opened,
    retried on its own when its download breaks off, and joined in order."""
    if not blob.parts:
        return decrypt_file(await _with_retries(lambda: fetch(blob)), blob)
    plaintext = bytearray()
    for part in blob.part_blobs():
        ciphertext = await _with_retries(lambda part=part: fetch(part))
        plaintext += decrypt_file(ciphertext, part)
    if len(plaintext) != blob.size_bytes:
        raise ValueError("file plaintext size mismatch")
    return bytes(plaintext)
