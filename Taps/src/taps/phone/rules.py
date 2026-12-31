"""The rules for the phone, and what an SMS or a call is to them.

A rule is for SMS or for calls. It names the sender — a number, or the name the phone shows for it (a
bank's sender name, a contact) —, or nobody, which means anyone. An SMS must also contain all of the
rule's words and, when it has one, match its regular expression; a call has no text, so a call rule is
the caller alone. The tap never forwards anything older than its rule. Who receives it is the
router's business (taps/router.py): the tap only says which rule matched.

"""

from __future__ import annotations

import re
from dataclasses import dataclass, field
from datetime import datetime
from typing import Any

from taps.common import compile_pattern, text_matches

# Two numbers this long are the same when their last digits are: +44 7700 900123 and 07700 900123 are one phone.
SAME_TAIL = 9

_NUMBER = re.compile(r"\+?\d{3,15}")


def is_number(value: str) -> bool:
    return bool(_NUMBER.fullmatch(re.sub(r"[\s\-().]", "", value)))


def same_number(a: str, b: str) -> bool:
    a, b = re.sub(r"\D", "", a), re.sub(r"\D", "", b)
    if not a or not b:
        return False
    if len(a) >= SAME_TAIL and len(b) >= SAME_TAIL:
        return a[-SAME_TAIL:] == b[-SAME_TAIL:]
    return a == b


@dataclass(frozen=True)
class Rule:
    id: str
    source: str  # "sms" or "call"
    sender: str  # a number, a sender's name, or "" for anyone
    words: tuple[str, ...]
    created: int  # Unix seconds
    pattern: str = ""
    _compiled: re.Pattern[str] | None = field(default=None, compare=False, repr=False)

    @classmethod
    def from_json(cls, raw: dict[str, Any]) -> Rule:
        """ValueError for a source this daemon does not watch or a pattern Python cannot compile."""
        source = str(raw.get("source") or "")
        if source not in ("sms", "call"):
            raise ValueError(f"rule {raw.get('id')}: unknown source {source!r}")
        pattern = str(raw.get("pattern") or "")
        compiled = compile_pattern(str(raw.get("id")), pattern)
        return cls(
            id=str(raw["id"]),
            source=source,
            sender=str(raw.get("sender") or ""),
            words=tuple(str(w) for w in raw.get("words") or ()),
            created=int(datetime.fromisoformat(str(raw["created_at"])).timestamp()),
            pattern=pattern,
            _compiled=compiled,
        )

    def wants_sender(self, address: str, name: str) -> bool:
        """Whether the sender (its number or name as the phone has it, and its contact name) is the rule's."""
        if not self.sender:
            return True
        if is_number(self.sender):
            return same_number(self.sender, address)
        wanted = self.sender.casefold()
        return wanted in (address.casefold(), name.casefold())

    def matches(self, text: str) -> bool:
        return text_matches(self.words, self._compiled, text)


@dataclass(frozen=True)
class Listed:
    """A message in the phone's inbox, as its listing has it: no text yet."""

    id: str  # the phone's handle for it, the same in every session
    date: int  # Unix seconds
    sender: str  # the number, or the sender's name for one that has no number
    name: str  # the contact's name, when the sender is one


@dataclass(frozen=True)
class Sms:
    id: str
    date: int
    sender: str
    name: str
    text: str


@dataclass(frozen=True)
class Call:
    id: str
    date: int
    number: str  # "" when the caller hides it
    name: str
    path: str = ""  # oFono's object for it, to answer or end it
