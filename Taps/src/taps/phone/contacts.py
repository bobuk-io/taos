"""The phone's address book, so a caller or a sender it knows is named as the phone names them.

The phone hands its contacts to a car kit over PBAP (obexd's PhonebookAccess1; on an iPhone the machine's
**Sync Contacts** switch must be on) as vCards. They are read now and then, kept in memory only — never
written down here — and looked up by number: two numbers of nine digits or more are the same when their
last nine digits are, as the rules match them.
"""

from __future__ import annotations

import re

SAME_TAIL = 9


def _key(number: str) -> str:
    digits = re.sub(r"\D", "", number)
    return digits[-SAME_TAIL:] if len(digits) >= SAME_TAIL else digits


def _unfold(text: str) -> list[str]:
    lines: list[str] = []
    for line in text.replace("\r\n", "\n").split("\n"):
        if line[:1] in (" ", "\t") and lines:
            lines[-1] += line[1:]
        else:
            lines.append(line)
    return lines


def parse_vcards(text: str) -> dict[str, str]:
    """number key → name, from a vCard listing; a card without a name or a number adds nothing."""
    found: dict[str, str] = {}
    name, numbers = "", list[str]()
    for line in _unfold(text):
        key, _, value = line.partition(":")
        field = key.split(";")[0].upper()
        if field == "BEGIN":
            name, numbers = "", []
        elif field == "FN":
            name = value.strip() or name
        elif field == "N" and not name:
            name = " ".join(part for part in (p.strip() for p in reversed(value.split(";"))) if part)
        elif field == "TEL" and value.strip():
            numbers.append(value.strip())
        elif field == "END" and name:
            for number in numbers:
                if _key(number):
                    found.setdefault(_key(number), name)
    return found


class Contacts:
    def __init__(self) -> None:
        self._names: dict[str, str] = {}

    def __len__(self) -> int:
        return len(self._names)

    def replace(self, names: dict[str, str]) -> None:
        self._names = dict(names)

    def name(self, number: str) -> str:
        """The phone's name for this number, or ""."""
        key = _key(number)
        return self._names.get(key, "") if key else ""
