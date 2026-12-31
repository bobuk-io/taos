"""The log of what reached the phone: every call with its number, every SMS with its sender and text, and
what the rules did with it.

Each entry is sealed to the service's public key (taps/vault.py) and appended to ``journal.jsonl`` as
``{"at": <unix seconds>, "box": "…"}``: the time is in the clear, so old entries can be dropped without
the passphrase, and nothing else is. Reading needs the opened vault. Entries older than ``KEEP_DAYS`` are
dropped as new ones come.
"""

from __future__ import annotations

import json
import threading
import time
from pathlib import Path
from typing import Any

from taps.vault import Vault, seal

KEEP_DAYS = 90
PRUNE_EVERY = 100  # appends between looks for entries to drop


class Journal:
    def __init__(self, path: Path, vault: Vault) -> None:
        self.path = path
        self.vault = vault
        self._lock = threading.Lock()
        self._appended = 0

    def add(self, entry: dict[str, Any], now: float | None = None) -> bool:
        """Seal and keep one entry; False when the service has no keys yet (nothing can be sealed)."""
        public = self.vault.public_key
        if public is None:
            return False
        at = int(now if now is not None else time.time())
        line = json.dumps({"at": at, "box": seal(public, json.dumps(entry, ensure_ascii=False).encode())})
        with self._lock:
            self.path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            with self.path.open("a", encoding="utf-8") as handle:
                handle.write(line + "\n")
            self.path.chmod(0o600)
            self._appended += 1
            if (self._appended - 1) % PRUNE_EVERY == 0:  # the first append after a start, then every so often
                self._prune(at)
        return True

    def _prune(self, now: float) -> None:
        cutoff = now - KEEP_DAYS * 86400
        lines = self.path.read_text(encoding="utf-8").splitlines()
        kept = [line for line in lines if line and json.loads(line).get("at", 0) >= cutoff]
        if len(kept) != len(lines):
            tmp = self.path.with_suffix(".tmp")
            tmp.write_text("".join(f"{line}\n" for line in kept), encoding="utf-8")
            tmp.chmod(0o600)
            tmp.replace(self.path)

    def read(self, limit: int = 100, skip: int = 0) -> list[dict[str, Any]]:
        """The newest entries after skipping the ``skip`` newest, newest first; PermissionError while locked."""
        if not self.vault.open:
            raise PermissionError("locked")
        try:
            lines = self.path.read_text(encoding="utf-8").splitlines()
        except FileNotFoundError:
            return []
        found: list[dict[str, Any]] = []
        for line in [line for line in reversed(lines) if line][skip:skip + limit]:
            record = json.loads(line)
            found.append({"at": record["at"], **json.loads(self.vault.unseal(record["box"]))})
        return found
