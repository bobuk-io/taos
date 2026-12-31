"""Recordings of the calls the service carried (taps/phone/bridge.py), until someone decides what becomes of them.

A carried call is recorded as two tracks — the caller (from the phone) and whoever answered (from the room) —,
each a WAV (8 kHz, 16-bit, mono) sealed to the service's public key (taps/vault.py), with who called sealed
the same way. A new recording is *pending*: it is kept when someone says so (``keep``) and erased when they
say so (``delete``) — or, when nobody says anything, erased ``PENDING_HOURS`` after the call. Listing needs
nothing; who called and the audio need the service unlocked. In the clear are only an id, when the call was
and how long, and what becomes of it.
"""

from __future__ import annotations

import io
import json
from array import array
import secrets
import threading
import time
import wave
from pathlib import Path
from typing import Any

from taps.common import save_json
from taps.vault import Vault, seal

RATE = 8000
PENDING_HOURS = 24
CHANNELS = ("caller", "answerer")


def wav(pcm: bytes) -> bytes:
    out = io.BytesIO()
    with wave.open(out, "wb") as writer:
        writer.setnchannels(1)
        writer.setsampwidth(2)
        writer.setframerate(RATE)
        writer.writeframes(pcm)
    return out.getvalue()


def stereo(left: bytes, right: bytes) -> bytes:
    """One WAV with the caller on the left and whoever answered on the right."""
    length = max(len(left), len(right)) // 2
    frames = array("h", bytes(4 * length))
    frames[0:2 * len(left) // 2:2] = array("h", left[: len(left) // 2 * 2])
    frames[1:2 * len(right) // 2:2] = array("h", right[: len(right) // 2 * 2])
    out = io.BytesIO()
    with wave.open(out, "wb") as writer:
        writer.setnchannels(2)
        writer.setsampwidth(2)
        writer.setframerate(RATE)
        writer.writeframes(frames.tobytes())
    return out.getvalue()


def pcm_of(data: bytes) -> bytes:
    with wave.open(io.BytesIO(data), "rb") as reader:
        return reader.readframes(reader.getnframes())


class Recordings:
    def __init__(self, directory: Path, vault: Vault) -> None:
        self.dir = directory
        self.vault = vault
        self._lock = threading.Lock()

    def _meta_path(self, recording_id: str) -> Path:
        if not recording_id.isalnum():
            raise LookupError("no such recording")
        return self.dir / f"{recording_id}.json"

    def _meta(self, recording_id: str) -> dict[str, Any]:
        try:
            return dict(json.loads(self._meta_path(recording_id).read_text()))
        except FileNotFoundError:
            raise LookupError("no such recording") from None

    def save(self, number: str, name: str, caller: bytes, answerer: bytes, seconds: int,
             now: float | None = None) -> dict[str, Any] | None:
        """Keep a call's two tracks, pending; None when the service has no keys yet (nothing can be sealed)."""
        public = self.vault.public_key
        if public is None:
            return None
        moment = int(now if now is not None else time.time())
        recording_id = secrets.token_hex(6)
        meta = {"id": recording_id, "at": moment, "seconds": seconds, "state": "pending",
                "expires_at": moment + PENDING_HOURS * 3600,
                "who": seal(public, json.dumps({"number": number, "name": name}, ensure_ascii=False).encode())}
        with self._lock:
            self.dir.mkdir(mode=0o700, parents=True, exist_ok=True)
            for channel, pcm in zip(CHANNELS, (caller, answerer)):
                path = self.dir / f"{recording_id}.{channel}.sealed"
                path.write_text(seal(public, wav(pcm)))
                path.chmod(0o600)
            save_json(self._meta_path(recording_id), meta)
            self._meta_path(recording_id).chmod(0o600)
        return self.public(meta)

    def public(self, meta: dict[str, Any]) -> dict[str, Any]:
        """What the API shows: who called only while the service is unlocked."""
        shown = {key: value for key, value in meta.items() if key != "who"}
        if self.vault.open:
            shown.update(json.loads(self.vault.unseal(meta["who"])))
        return shown

    def all(self) -> list[dict[str, Any]]:
        if not self.dir.exists():
            return []
        found = [json.loads(path.read_text()) for path in self.dir.glob("*.json")]
        return [self.public(meta) for meta in sorted(found, key=lambda m: -int(m["at"]))]

    def keep(self, recording_id: str) -> dict[str, Any]:
        with self._lock:
            meta = self._meta(recording_id)
            meta["state"], meta["expires_at"] = "kept", None
            save_json(self._meta_path(recording_id), meta)
        return self.public(meta)

    def delete(self, recording_id: str) -> None:
        with self._lock:
            self._meta(recording_id)
            for path in self.dir.glob(f"{recording_id}.*"):
                path.unlink()

    def sweep(self, now: float | None = None) -> list[str]:
        """Erase the pending recordings nobody decided about in time; their ids."""
        moment = now if now is not None else time.time()
        gone = [meta["id"] for meta in self.all() if meta["state"] == "pending" and meta["expires_at"] <= moment]
        for recording_id in gone:
            self.delete(recording_id)
        return gone

    def audio(self, recording_id: str, channel: str) -> bytes:
        """A WAV: ``caller``, ``answerer``, or ``both`` (stereo, the caller left). PermissionError while locked."""
        self._meta(recording_id)
        if not self.vault.open:
            raise PermissionError("locked")
        tracks = {name: self.vault.unseal((self.dir / f"{recording_id}.{name}.sealed").read_text()) for name in CHANNELS}
        if channel == "both":
            return stereo(pcm_of(tracks["caller"]), pcm_of(tracks["answerer"]))
        if channel not in tracks:
            raise LookupError("channel is caller, answerer or both")
        return tracks[channel]
