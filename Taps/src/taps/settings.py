"""What is set up on the page (or through the API) rather than in the config: the Telegram application,
the paired phone, and the controller the service links to. ``settings.json`` in the data directory,
readable by its owner only. Secrets that must never be read without the passphrase do not go here:
they are in the vault (taps/vault.py)."""

from __future__ import annotations

import json
import threading
from pathlib import Path
from typing import Any

from taps.common import save_json

SECTIONS = ("telegram", "phone", "link", "service")


class Settings:
    def __init__(self, path: Path) -> None:
        self.path = path
        self._lock = threading.Lock()

    def _all(self) -> dict[str, Any]:
        try:
            return dict(json.loads(self.path.read_text()))
        except FileNotFoundError:
            return {}

    def get(self, section: str) -> dict[str, Any]:
        return dict(self._all().get(section) or {})

    def put(self, section: str, values: dict[str, Any] | None) -> None:
        """Replace a section; None removes it."""
        if section not in SECTIONS:
            raise KeyError(section)
        with self._lock:
            data = self._all()
            if values is None:
                data.pop(section, None)
            else:
                data[section] = values
            self.path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            save_json(self.path, data)
            self.path.chmod(0o600)
