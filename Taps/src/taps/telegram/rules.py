"""The rules for Telegram, and what a Telegram message is to them.

A rule names a sender (an @username or a numeric chat id), words a message must all contain,
optionally a regular expression it must match as well (neither: every message), and the moment it was
made; the tap never forwards a message older than its rule. Who receives a forwarded message is
the router's business (taps/router.py): the tap only says which rule matched.

"""

from __future__ import annotations

import re
from dataclasses import dataclass, field
from datetime import datetime
from typing import Any

from taps.common import compile_pattern, text_matches


# The kinds of message whose caption is their text.
_CAPTIONED = {
    "messagePhoto", "messageVideo", "messageDocument", "messageAudio", "messageAnimation", "messageVoiceNote",
}


@dataclass(frozen=True)
class Rule:
    id: str
    sender: str
    words: tuple[str, ...]
    created: int  # Unix seconds
    pattern: str = ""
    _compiled: re.Pattern[str] | None = field(default=None, compare=False, repr=False)

    @classmethod
    def from_json(cls, raw: dict[str, Any]) -> Rule:
        """ValueError for a pattern Python cannot compile."""
        pattern = str(raw.get("pattern") or "")
        return cls(
            id=str(raw["id"]),
            sender=str(raw["sender"]),
            words=tuple(str(w) for w in raw.get("words") or ()),
            created=int(datetime.fromisoformat(str(raw["created_at"])).timestamp()),
            pattern=pattern,
            _compiled=compile_pattern(str(raw.get("id")), pattern),
        )

    def matches(self, text: str) -> bool:
        return text_matches(self.words, self._compiled, text)


@dataclass(frozen=True)
class Message:
    id: int
    chat_id: int
    date: int  # Unix seconds
    outgoing: bool
    text: str
    kind: str  # "text", "photo", "sticker", …

    @classmethod
    def from_td(cls, raw: dict[str, Any]) -> Message:
        content = raw.get("content") or {}
        kind = str(content.get("@type", "message"))
        if kind == "messageText":
            text = content.get("text", {}).get("text", "")
        elif kind in _CAPTIONED:
            text = (content.get("caption") or {}).get("text", "")
        else:
            text = ""
        short = kind.removeprefix("message")
        return cls(
            id=int(raw["id"]),
            chat_id=int(raw["chat_id"]),
            date=int(raw.get("date", 0)),
            outgoing=bool(raw.get("is_outgoing")),
            text=str(text),
            kind=short[:1].lower() + short[1:] if short else "message",
        )
