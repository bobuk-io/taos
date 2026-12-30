"""The order of updates to one message (docs/protocol.md "Reactions, Edits, Read Receipts, and
Streaming", S-16) on the shared vectors ``tests/update_order_vectors.json``: a reference
implementation of the receiver's rules, which the clients follow (both Apple clients run an
embedded copy, ``TaoUpdateOrderVectors`` in ``TaoGroupVectors.swift``; Android reads this file)."""

from __future__ import annotations

import json
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

import pytest

HERE = Path(__file__).parent
VECTORS_TEXT = (HERE / "update_order_vectors.json").read_text(encoding="utf-8")
VECTORS = json.loads(VECTORS_TEXT)
SWIFT_COPY = HERE.parents[1] / "Client" / "TaoS" / "TaoS" / "TaoGroupVectors.swift"
SWIFT_ANCHOR = "enum TaoUpdateOrderVectors"
SWIFT_OPEN = 'static let json = #"""\n'
SWIFT_CLOSE = '"""#'


def key(t: int | None, sent_at: int, message_id: str) -> tuple[int, bytes]:
    """``(t, message_id)``: ``t`` the payload's time, else the envelope's signed ``sent_at``."""
    return (t if t is not None else sent_at, message_id.encode("utf-8"))


@dataclass
class Message:
    text: str = "original"
    edited: bool = False
    edit_key: tuple[int, bytes] | None = None
    # (reactor, emoji) -> (key, added)
    reactions: dict[tuple[str, str], tuple[tuple[int, bytes], bool]] = field(default_factory=dict)
    streaming: bool = False
    next_seq: int = 1
    waiting: dict[int, str] = field(default_factory=dict)
    seen: set[str] = field(default_factory=set)

    def edit(self, update: dict[str, Any]) -> None:
        candidate = key(update["edited_at"], update["sent_at"], update["message_id"])
        if self.edit_key is not None and candidate <= self.edit_key:
            return
        self.edit_key, self.text, self.edited = candidate, update["text"], True

    def react(self, update: dict[str, Any]) -> None:
        slot = (update["reactor"], update["emoji"])
        candidate = key(update["reacted_at"], update["sent_at"], update["message_id"])
        held = self.reactions.get(slot)
        if held is not None and candidate <= held[0]:
            return
        self.reactions[slot] = (candidate, update["action"] != "remove")

    def shown_reactions(self) -> dict[str, list[str]]:
        shown: dict[str, list[str]] = {}
        for (reactor, emoji), (_key, added) in self.reactions.items():
            if added:
                shown.setdefault(emoji, []).append(reactor)
        return {emoji: sorted(reactors) for emoji, reactors in shown.items()}

    def stream(self, update: dict[str, Any]) -> None:
        if not self.streaming:
            return  # done came: nothing more, done itself once
        if update["state"] == "done":
            if update.get("text") is not None:
                self.text = update["text"]
            self.streaming = False
            self.waiting.clear()
            return
        message_id = update["message_id"]
        if message_id in self.seen:
            return
        seq = update.get("seq")
        if seq is None:
            self.seen.add(message_id)
            self.text += update["delta"]
            return
        if seq < self.next_seq or seq in self.waiting:
            return
        self.seen.add(message_id)
        self.waiting[seq] = update["delta"]
        while self.next_seq in self.waiting:
            self.text += self.waiting.pop(self.next_seq)
            self.next_seq += 1


def test_edits() -> None:
    assert VECTORS["edits"]
    for case in VECTORS["edits"]:
        message = Message()
        for update in case["updates"]:
            message.edit(update)
        assert (message.text, message.edited) == (case["text"], case["edited"]), case["name"]


def test_reactions() -> None:
    assert VECTORS["reactions"]
    for case in VECTORS["reactions"]:
        message = Message()
        for update in case["updates"]:
            message.react(update)
        expected = {emoji: sorted(reactors) for emoji, reactors in case["reactions"].items()}
        assert message.shown_reactions() == expected, case["name"]


def test_streams() -> None:
    assert VECTORS["streams"]
    for case in VECTORS["streams"]:
        message = Message(text="", streaming=True)
        for update in case["updates"]:
            message.stream(update)
        assert (message.text, message.streaming) == (case["text"], case["streaming"]), case["name"]


@pytest.mark.skipif(not SWIFT_COPY.exists(), reason="the clients are not in this checkout")
def test_the_macs_copy_is_this_one() -> None:
    swift = SWIFT_COPY.read_text(encoding="utf-8")
    start = swift.index(SWIFT_OPEN, swift.index(SWIFT_ANCHOR)) + len(SWIFT_OPEN)
    end = swift.index(SWIFT_CLOSE, start)
    assert swift[start:end] == VECTORS_TEXT
