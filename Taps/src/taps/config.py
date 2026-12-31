"""The service's config file: only what it needs before anyone has opened its page.
``~/.config/taps/config.toml`` (``TAPS_CONFIG``), readable by its owner only (``chmod 600``)::

    [web]
    listen = "127.0.0.1:8470"
    token = "…"                       # 32+ characters: what the page asks for, and the API's bearer token
    url = "https://taps.example.org"  # optional: where people open the page

Everything else — the passphrase, Telegram, the phone, the rules, the link to a controller — is set up on
the page (or through the API) and kept in ``~/.local/share/taps`` (``TAPS_DATA``). ``scripts/install.sh``
writes this file.
"""

from __future__ import annotations

import os
import sys
import tomllib
from dataclasses import dataclass
from pathlib import Path
from typing import Any

MIN_TOKEN = 32


@dataclass(frozen=True)
class Config:
    host: str
    port: int
    web_token: str
    web_url: str
    data_dir: Path


def config_path() -> Path:
    return Path(os.environ.get("TAPS_CONFIG", "~/.config/taps/config.toml")).expanduser()


def data_path() -> Path:
    return Path(os.environ.get("TAPS_DATA", "~/.local/share/taps")).expanduser()


def parse(raw: dict[str, Any], data_dir: Path) -> Config:
    """ValueError naming what is missing or wrong."""
    web = raw.get("web") or {}
    host, _, port = str(web.get("listen") or "127.0.0.1:8470").rpartition(":")
    token = str(web.get("token") or "")
    problems = []
    if len(token) < MIN_TOKEN:
        problems.append(f"[web] token of at least {MIN_TOKEN} characters (`taps token` makes one)")
    if not port.isdigit():
        problems.append("[web] listen as host:port")
    if problems:
        raise ValueError(", ".join(problems))
    return Config(host or "127.0.0.1", int(port), token, str(web.get("url") or "").rstrip("/"), data_dir)


def load() -> Config:
    """The settings; exits saying what is wrong when they are missing or unsafe."""
    path = config_path()
    try:
        raw = tomllib.loads(path.read_text())
    except FileNotFoundError:
        sys.exit(f"No config at {path}: run scripts/install.sh, or see docs/install.md.")
    except tomllib.TOMLDecodeError as exc:
        sys.exit(f"{path}: {exc}")
    if path.stat().st_mode & 0o077:
        sys.exit(f"{path} holds the page's token, so only its owner may read it: chmod 600 {path}")
    try:
        return parse(raw, data_path())
    except ValueError as exc:
        sys.exit(f"{path} lacks {exc}.")
