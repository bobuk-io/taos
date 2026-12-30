"""docs/protocol.md "Envelope v1, read only": a v1 envelope (no ``version``) is read from history
alone, and only when its signed ``sent_at`` is before the flag day (2026-11-11T00:00Z). The inbox, the
live socket and a call's invite refuse it: the bot acknowledges it and drops it."""

from __future__ import annotations

import asyncio
import json
from dataclasses import replace
from pathlib import Path

from tao_bot import AccountKeys
from tao_bot.calls import CallInviteError, call_invite_plaintext, new_call_key, open_call_invite
from tao_bot.client import message_envelope_from_payload
from tao_bot.protocol import (
    ENVELOPE_V1_CUTOFF_MS,
    MessageEnvelope,
    canonical_message,
    envelope_v1_problem,
)

from test_calls import call_info
from test_hardening import account_record, e2e_app, recording_bot

VECTORS = json.loads((Path(__file__).parent / "envelope_vectors.json").read_text())


def _as_v1(keys: AccountKeys, envelope: MessageEnvelope, **changes: object) -> MessageEnvelope:
    """``envelope`` without its version, with ``changes``, signed again over the v1 canon by
    ``keys``: a genuine v1 envelope, as an old client would have written it."""
    v1 = replace(envelope, version=None, envelope_signature="", **changes)  # type: ignore[arg-type]
    return replace(v1, envelope_signature=keys.sign(canonical_message(v1).encode("utf-8")))


def test_the_flag_day_is_2026_11_11_utc() -> None:
    assert ENVELOPE_V1_CUTOFF_MS == 1_794_355_200_000


def test_v1_only_from_history_and_only_before_the_flag_day() -> None:
    stored = message_envelope_from_payload(VECTORS["message_key"]["envelope"])
    assert stored.version is None
    assert stored.sent_at_ms < ENVELOPE_V1_CUTOFF_MS
    assert envelope_v1_problem(stored, from_history=True) is None
    assert envelope_v1_problem(stored, from_history=False) is not None
    # The last millisecond before the flag day, and the flag day itself.
    assert envelope_v1_problem(replace(stored, sent_at=ENVELOPE_V1_CUTOFF_MS - 1), from_history=True) is None
    assert envelope_v1_problem(replace(stored, sent_at=ENVELOPE_V1_CUTOFF_MS), from_history=True) is not None
    # An old client's seconds are read as milliseconds (docs/protocol.md "Timestamp units").
    assert envelope_v1_problem(replace(stored, sent_at=1_793_000_001), from_history=True) is None
    assert envelope_v1_problem(replace(stored, sent_at=1_795_000_000), from_history=True) is not None
    # v2 is none of this rule's business.
    v2 = message_envelope_from_payload(VECTORS["envelope_v2"]["cases"][0]["envelope"])
    for from_history in (True, False):
        assert envelope_v1_problem(v2, from_history=from_history) is None


def test_a_v1_envelope_from_the_inbox_is_acknowledged_and_dropped() -> None:
    peer = AccountKeys.generate()
    app, client, bot_keys = e2e_app({peer.account_id: account_record(peer)})
    bot, seen = recording_bot()
    sealed = peer.message_envelope(
        sender_device_id="peer-device",
        recipient_account_id=bot_keys.account_id,
        recipient_encryption_public_key=bot_keys.encryption_public_key,
        plaintext=b'{"version":"v1","kind":"tao-silence-message","text":"old"}',
    )
    # Signed by its sender, and from before the flag day: still not from the inbox.
    old = _as_v1(peer, sealed, sent_at=ENVELOPE_V1_CUTOFF_MS - 60_000)
    asyncio.run(app.process_envelope(old, bot._handle_message))
    assert seen == []
    assert client.sent == []
    assert client.acked == [[old.message_id]]


def test_a_v1_call_invite_is_refused() -> None:
    caller, callee = AccountKeys.generate(), AccountKeys.generate()
    key = new_call_key()
    invite = caller.message_envelope(
        sender_device_id="phone",
        recipient_account_id=callee.account_id,
        recipient_encryption_public_key=callee.encryption_public_key,
        plaintext=call_invite_plaintext("call-1", key),
    )
    call = call_info(
        caller_account_id=caller.account_id,
        caller_device_id="phone",
        callee_account_id=callee.account_id,
        invite=_as_v1(caller, invite, sent_at=ENVELOPE_V1_CUTOFF_MS - 60_000),
    )
    try:
        open_call_invite(callee, call, caller.signing_public_key)
    except CallInviteError:
        return
    raise AssertionError("a v1 invite opened")
