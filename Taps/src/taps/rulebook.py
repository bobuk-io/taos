"""Checking a rule's filter: where it arrives (``SOURCES``), its sender — a Telegram @username or numeric
chat id; for the phone a number, the name the phone shows for the sender, or "" for anyone —, words the
text must all contain and an optional regular expression. A call has no text, so a call rule takes no
words and no pattern. Where a rule's matches go is the router's business (taps/router.py).
"""

from __future__ import annotations

import re
import secrets
from datetime import UTC, datetime
from typing import Any

from taps.common import PATTERN_FLAGS

SOURCES = ("telegram", "sms", "call")
MAX_WORD = 100
MAX_PATTERN = 300
MAX_PHONE_SENDER = 40

_USERNAME = re.compile(r"[A-Za-z][A-Za-z0-9_]{3,31}")
_LINK = re.compile(r"^(?:https?://)?(?:t\.me|telegram\.me)/", re.IGNORECASE)
_NUMBER = re.compile(r"\+?\d{3,15}")


def normalize_sender(source: str, value: str) -> str:
    """Telegram: ``@username`` (from a name, an @name or a t.me link) or a numeric chat id. Phone: a number
    (spaces, dashes and brackets dropped), a sender's name as the phone shows it, or "" for anyone."""
    if source != "telegram":
        text = " ".join(str(value or "").split())
        number = re.sub(r"[\s\-().]", "", text)
        if not text or _NUMBER.fullmatch(number):
            return number
        if len(text) > MAX_PHONE_SENDER:
            raise ValueError(f"a sender's name is at most {MAX_PHONE_SENDER} characters")
        return text
    sender = _LINK.sub("", str(value or "").strip()).strip().rstrip("/")
    if re.fullmatch(r"-?\d{5,20}", sender):
        return sender
    name = sender.removeprefix("@")
    if _USERNAME.fullmatch(name):
        return f"@{name.lower()}"
    raise ValueError(f"{value!r} is not a Telegram @username or a numeric chat id")


def make_rule(spec: dict[str, Any], now: datetime | None = None) -> dict[str, Any]:
    """A new rule's filter from what the page or the API asked for; ValueError saying what is wrong."""
    source = str(spec.get("source") or "")
    if source not in SOURCES:
        raise ValueError(f"source must be one of: {', '.join(SOURCES)}")
    words = list(dict.fromkeys(str(w).strip() for w in spec.get("words") or () if str(w).strip()))
    if any(len(w) > MAX_WORD for w in words):
        raise ValueError(f"a word is longer than {MAX_WORD} characters")
    pattern = str(spec.get("pattern") or "").strip()
    if len(pattern) > MAX_PATTERN:
        raise ValueError(f"the pattern is longer than {MAX_PATTERN} characters")
    try:
        re.compile(pattern, PATTERN_FLAGS)
    except re.error as exc:
        raise ValueError(f"{pattern!r} is not a valid regular expression: {exc}") from exc
    if source == "call" and (words or pattern):
        raise ValueError("a call has no text: a call rule names only the caller (or nobody, for every call)")
    return {
        "id": secrets.token_hex(3), "source": source, "sender": normalize_sender(source, str(spec.get("sender") or "")),
        "words": words, "pattern": pattern,
        "created_at": (now or datetime.now(UTC)).astimezone(UTC).isoformat(timespec="seconds"),
    }
