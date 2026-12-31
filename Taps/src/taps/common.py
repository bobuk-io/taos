"""What the taps share: what became of a match (``Outcome``), offering it again until it is taken, how a
rule's words and pattern are applied, writing a state file whole, and the lock that says the data directory
is in use."""

from __future__ import annotations

import asyncio
import fcntl
import json
import logging
import re
from collections.abc import Awaitable, Callable
from pathlib import Path
from typing import IO, Any, Literal

log = logging.getLogger(__name__)

Outcome = Literal["done", "retry", "drop"]
RETRY_FIRST_SECONDS = 5.0
RETRY_MAX_SECONDS = 300.0
# How a rule's pattern is applied: Python's re.search over the text.
PATTERN_FLAGS = re.IGNORECASE | re.DOTALL
# Held by ``taps serve`` while it runs and by ``taps restore`` while it puts a backup back.
LOCK_FILE = "serve.lock"


class OutOfDate(Exception):
    """The rules mean something this tap does not know: it has to be updated."""


async def until_taken(offer: Callable[[], Awaitable[Outcome]]) -> Outcome:
    """Offer something until it is taken or refused, waiting longer after each failure."""
    delay = RETRY_FIRST_SECONDS
    while (outcome := await offer()) == "retry":
        await asyncio.sleep(delay)
        delay = min(delay * 2, RETRY_MAX_SECONDS)
    return outcome


def compile_pattern(rule_id: str, pattern: str) -> re.Pattern[str] | None:
    """ValueError for a pattern Python cannot compile."""
    try:
        return re.compile(pattern, PATTERN_FLAGS) if pattern else None
    except re.error as exc:
        raise ValueError(f"rule {rule_id}: bad pattern: {exc}") from exc


def text_matches(words: tuple[str, ...], pattern: re.Pattern[str] | None, text: str) -> bool:
    """Every word is in the text (case-insensitive), and the pattern, if any, is found in it."""
    folded = text.casefold()
    if not all(word.casefold() in folded for word in words):
        return False
    return pattern is None or pattern.search(text) is not None


def save_json(path: Path, data: Any) -> None:
    """Write a state file whole or not at all."""
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps(data, indent=1))
    tmp.replace(path)


def lock_data_dir(data_dir: Path) -> IO[bytes] | None:
    """Take the data directory until the file returned is closed or the process ends, however it ends; None when
    it is taken already."""
    data_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
    handle = (data_dir / LOCK_FILE).open("ab")
    try:
        fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        handle.close()
        return None
    return handle
