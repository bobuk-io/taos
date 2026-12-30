"""Contact keys, pinned on first use (docs/python-bot-library.md "Contact keys").

A contact's keys come from the broker, and a broker could hand out keys that are not the
contact's. The bot keeps the first keys it sees for an account and holds them for good: the
signing key changes only along a key chain the account signed (docs/protocol.md "Key rotation and
device keys"), which must contain the pinned signing key, and an encryption key that differs from
the pinned one is taken only when the account itself signed it — that chain, or a key bundle v2
(docs/protocol.md "Key bundle v2") newer than the pinned one. Any other new key is held aside and
reported; the bot goes on sealing its replies to the pinned key, which only the real contact can
open. The pins live in the bot's state file, so a restart does not trust the broker afresh.

The pins are a cache too: a contact's record is asked for again only after ``REFRESH_SECONDS``,
instead of on every message.

A pinned chain is replaced only by its continuation (docs/protocol.md "Retired keys",
``orders.chain_replacement``): another chain that holds for the account — a fork — leaves the pin as
it is and is logged. Each record of a pinned chain carries when the bot first saw it
(``learned_at``): the inbox takes an envelope under a retired key only for 7 days after it.
"""

from __future__ import annotations

import logging
import time
from dataclasses import dataclass, field, replace
from typing import Any

from . import rotation
from .orders import chain_replacement
from .protocol import KeyBundle

log = logging.getLogger(__name__)

# How long a contact's record is used before the broker is asked again: often enough to see a new
# display name or a signed rotation the same hour, rarely enough that messages do not each cost one.
REFRESH_SECONDS = 600.0


@dataclass(frozen=True)
class KeyChange:
    """The broker offers a contact's encryption key that differs from the pinned one.

    ``signed`` is True when the account signed the new key itself (a key bundle v2 newer than the
    pinned one): the bot has already taken it, and the hook only hears of it. Otherwise the bot
    keeps the pinned key; a ``@bot.key_changed`` handler that returns True takes the new one."""

    account_id: str
    display_name: str
    pinned_encryption_public_key: str
    offered_encryption_public_key: str
    signed: bool


@dataclass(frozen=True)
class PinnedContact:
    account_id: str
    signing_public_key: str
    encryption_public_key: str
    # The ``issued_at`` of the newest key bundle v2 verified for these keys; 0 for none.
    bundle_issued_at: int = 0
    display_name: str = ""
    # An encryption key the broker offered that differs from the pinned one, held aside.
    offered_encryption_public_key: str | None = None
    offered_at_ms: int | None = None
    # time.monotonic() of the last look at the broker's record; 0 for "never in this process".
    checked_at: float = 0.0
    # The account's key chain as JSON records (docs/protocol.md "Key rotation"); [] for an account
    # that never reissued its keys. The envelope check reads its retired keys.
    key_chain: list[dict[str, Any]] = field(default_factory=list)
    # When the bot first saw each record of ``key_chain`` (Unix ms, by ``rotation.learned_mark``):
    # set once, never moved (docs/protocol.md "Retired keys").
    chain_learned_at: dict[str, int] = field(default_factory=dict)

    def chain(self) -> list[rotation.KeyRotation]:
        return rotation.key_chain_from_json(self.key_chain) or []

    def learned_at(self) -> dict[int, int]:
        """``learned_at`` by generation for the records of the pinned chain, what
        ``rotation.envelope_key_verdict`` reads."""
        marks: dict[int, int] = {}
        for record in self.key_chain:
            at = self.chain_learned_at.get(rotation.learned_mark(record))
            generation = record.get("generation")
            if at is not None and type(generation) is int:
                marks[generation] = at
        return marks

    def is_fresh(self, now: float) -> bool:
        return self.checked_at > 0 and now - self.checked_at < REFRESH_SECONDS

    def as_state(self) -> dict[str, Any]:
        state: dict[str, Any] = {
            "signing_public_key": self.signing_public_key,
            "encryption_public_key": self.encryption_public_key,
        }
        if self.bundle_issued_at:
            state["bundle_issued_at"] = self.bundle_issued_at
        if self.display_name:
            state["display_name"] = self.display_name
        if self.offered_encryption_public_key:
            state["offered_encryption_public_key"] = self.offered_encryption_public_key
            state["offered_at_ms"] = self.offered_at_ms or 0
        if self.key_chain:
            state["key_chain"] = self.key_chain
        if self.chain_learned_at:
            state["chain_learned_at"] = dict(sorted(self.chain_learned_at.items()))
        return state


def _marked(chain_json: list[dict[str, Any]], marks: dict[str, int], now_ms: int) -> dict[str, int]:
    """``marks`` for the records of ``chain_json``, each record without one learned at ``now_ms``."""
    result: dict[str, int] = {}
    for record in chain_json:
        mark = rotation.learned_mark(record)
        result[mark] = marks.get(mark, now_ms)
    return result


class KeyRecordRefused(Exception):
    """The broker's record for an account the bot has not pinned yet cannot be trusted; the reason
    says why."""


class KeyPins:
    """The pinned keys of every contact, by account id."""

    def __init__(self, contacts: dict[str, PinnedContact] | None = None) -> None:
        self._contacts: dict[str, PinnedContact] = dict(contacts or {})

    @classmethod
    def from_state(cls, value: Any, *, now_ms: int | None = None) -> KeyPins:
        """The pins as ``as_state`` wrote them; entries that do not hold together are left out (the
        account is pinned again on its next message). A chain record the state has no ``learned_at``
        for (a state from before) is learned ``now_ms``."""
        now_ms = rotation.now_ms() if now_ms is None else now_ms
        contacts: dict[str, PinnedContact] = {}
        if isinstance(value, dict):
            for account_id, item in value.items():
                if not isinstance(account_id, str) or not isinstance(item, dict):
                    continue
                signing = item.get("signing_public_key")
                encryption = item.get("encryption_public_key")
                if not isinstance(signing, str) or not isinstance(encryption, str) or not encryption:
                    continue
                chain = rotation.key_chain_from_json(item.get("key_chain"))
                if chain is None or rotation.key_chain_problem(account_id, chain, signing, encryption) is not None:
                    continue
                issued_at = item.get("bundle_issued_at")
                name = item.get("display_name")
                offered = item.get("offered_encryption_public_key")
                offered_at = item.get("offered_at_ms")
                raw_marks = item.get("chain_learned_at")
                marks = {
                    key: at
                    for key, at in (raw_marks.items() if isinstance(raw_marks, dict) else ())
                    if isinstance(key, str) and type(at) is int
                }
                chain_json = [record.as_json() for record in chain]
                contacts[account_id] = PinnedContact(
                    account_id=account_id,
                    signing_public_key=signing,
                    encryption_public_key=encryption,
                    bundle_issued_at=issued_at if type(issued_at) is int and issued_at > 0 else 0,
                    display_name=name if isinstance(name, str) else "",
                    offered_encryption_public_key=offered if isinstance(offered, str) and offered else None,
                    offered_at_ms=offered_at if type(offered_at) is int else None,
                    key_chain=chain_json,
                    chain_learned_at=_marked(chain_json, marks, now_ms),
                )
        return cls(contacts)

    def as_state(self) -> dict[str, Any]:
        return {account_id: pin.as_state() for account_id, pin in sorted(self._contacts.items())}

    def get(self, account_id: str) -> PinnedContact | None:
        return self._contacts.get(account_id)

    def __contains__(self, account_id: object) -> bool:
        return account_id in self._contacts

    def __len__(self) -> int:
        return len(self._contacts)

    def forget(self, account_id: str) -> None:
        self._contacts.pop(account_id, None)

    def expire(self) -> None:
        """Makes every pin due for a check against the broker at its next use."""
        for account_id, pin in self._contacts.items():
            self._contacts[account_id] = replace(pin, checked_at=0.0)

    def expire_one(self, account_id: str) -> None:
        """Makes one pin due for a check against the broker at its next use."""
        pin = self._contacts.get(account_id)
        if pin is not None:
            self._contacts[account_id] = replace(pin, checked_at=0.0)

    def accept_offered(self, account_id: str) -> bool:
        """Takes the key held aside for ``account_id`` as its pinned key; False when there is none."""
        pin = self._contacts.get(account_id)
        if pin is None or not pin.offered_encryption_public_key:
            return False
        self._contacts[account_id] = replace(
            pin,
            encryption_public_key=pin.offered_encryption_public_key,
            bundle_issued_at=0,
            offered_encryption_public_key=None,
            offered_at_ms=None,
            checked_at=0.0,
        )
        return True

    def apply(
        self, account_id: str, record: dict[str, Any], *, now: float | None = None, now_ms: int | None = None
    ) -> tuple[PinnedContact, KeyChange | None]:
        """Checks the broker's ``record`` for ``account_id`` (``GET /v1/accounts/{id}``) against the
        pin and returns the contact as the bot now holds it, with the change to report, if any.

        An account seen for the first time is pinned (trust on first use) — unless the record does
        not hold together, which raises :class:`KeyRecordRefused`. For a pinned account a record
        that does not hold together is ignored, and the pin stays. A pinned chain is replaced only by
        its continuation (``orders.chain_replacement``); ``now_ms`` is when new records are learned."""
        now = time.monotonic() if now is None else now
        now_ms = rotation.now_ms() if now_ms is None else now_ms
        pin = self._contacts.get(account_id)
        problem, signing, encryption, bundle, chain = _record_keys(account_id, record)
        name = record.get("display_name")
        display_name = name if isinstance(name, str) else ""
        if problem is not None:
            if pin is None:
                raise KeyRecordRefused(problem)
            pin = replace(pin, checked_at=now)
            self._contacts[account_id] = pin
            return pin, None
        assert signing is not None and encryption is not None
        issued_at = bundle.issued_at if bundle is not None else 0
        chain_json = [item.as_json() for item in chain]
        if pin is not None:
            replacement = chain_replacement(pin.chain(), chain)
            if replacement == "conflict":
                # docs/protocol.md "Retired keys": two chains for one account. The held one stays.
                log.warning(
                    "the broker offers %s (%s) a key chain that does not continue the pinned one: "
                    "two chains for one account, the pinned keys stay",
                    display_name or pin.display_name or account_id,
                    account_id,
                )
                pin = replace(pin, checked_at=now)
                self._contacts[account_id] = pin
                return pin, None
            if replacement == "keep":
                # The same chain, or a shorter one the pinned chain continues: nothing to take from it.
                chain_json = pin.key_chain
        if pin is not None and pin.signing_public_key != signing:
            # Another signing key: a rotation the account signed when the chain, which holds, runs
            # through the pinned key — taken silently, with its encryption key. Anything else (two
            # chains for one account) leaves the pin as it is.
            chain_keys = {key for key, _ in rotation.signing_keys(chain, signing)}
            if pin.signing_public_key not in chain_keys:
                pin = replace(pin, checked_at=now)
                self._contacts[account_id] = pin
                return pin, None
            change = KeyChange(
                account_id=account_id,
                display_name=display_name or pin.display_name,
                pinned_encryption_public_key=pin.encryption_public_key,
                offered_encryption_public_key=encryption,
                signed=True,
            )
            pin = replace(
                pin,
                signing_public_key=signing,
                encryption_public_key=encryption,
                bundle_issued_at=issued_at,
                display_name=display_name or pin.display_name,
                offered_encryption_public_key=None,
                offered_at_ms=None,
                checked_at=now,
                key_chain=chain_json,
                chain_learned_at=_marked(chain_json, pin.chain_learned_at, now_ms),
            )
            self._contacts[account_id] = pin
            return pin, change
        if pin is None:
            # First sight: trust on first use.
            pin = PinnedContact(
                account_id=account_id,
                signing_public_key=signing,
                encryption_public_key=encryption,
                bundle_issued_at=issued_at,
                display_name=display_name,
                checked_at=now,
                key_chain=chain_json,
                chain_learned_at=_marked(chain_json, {}, now_ms),
            )
            self._contacts[account_id] = pin
            return pin, None
        if encryption == pin.encryption_public_key:
            pin = replace(
                pin,
                key_chain=chain_json,
                chain_learned_at=_marked(chain_json, pin.chain_learned_at, now_ms),
                bundle_issued_at=max(pin.bundle_issued_at, issued_at),
                display_name=display_name or pin.display_name,
                offered_encryption_public_key=None,
                offered_at_ms=None,
                checked_at=now,
            )
            self._contacts[account_id] = pin
            return pin, None
        if bundle is not None and issued_at > pin.bundle_issued_at:
            # A rotation the account signed itself: taken.
            change = KeyChange(
                account_id=account_id,
                display_name=display_name or pin.display_name,
                pinned_encryption_public_key=pin.encryption_public_key,
                offered_encryption_public_key=encryption,
                signed=True,
            )
            pin = replace(
                pin,
                encryption_public_key=encryption,
                bundle_issued_at=issued_at,
                display_name=display_name or pin.display_name,
                offered_encryption_public_key=None,
                offered_at_ms=None,
                checked_at=now,
            )
            self._contacts[account_id] = pin
            return pin, change
        # A key nobody vouched for: held aside, reported once per key, never sealed to.
        new_offer = pin.offered_encryption_public_key != encryption
        pin = replace(
            pin,
            display_name=display_name or pin.display_name,
            offered_encryption_public_key=encryption,
            offered_at_ms=int(time.time() * 1000) if new_offer else pin.offered_at_ms,
            checked_at=now,
        )
        self._contacts[account_id] = pin
        if not new_offer:
            return pin, None
        return pin, KeyChange(
            account_id=account_id,
            display_name=pin.display_name,
            pinned_encryption_public_key=pin.encryption_public_key,
            offered_encryption_public_key=encryption,
            signed=False,
        )


def _record_keys(
    account_id: str, record: dict[str, Any]
) -> tuple[str | None, str | None, str | None, KeyBundle | None, list[rotation.KeyRotation]]:
    """``(problem, signing, encryption, bundle, chain)`` of a broker record: ``problem`` is None
    when the signing key names the account — directly, or through a ``key_chain`` that holds for
    the two keys — there is an encryption key, and the key bundle, if any, verifies over both.
    ``bundle`` is None when the record has none."""
    signing = record.get("signing_public_key")
    encryption = record.get("encryption_public_key")
    if not isinstance(signing, str) or not signing:
        return "the broker gives no signing key for its sender", None, None, None, []
    if not isinstance(encryption, str) or not encryption:
        return "the broker gives no encryption key for its sender", None, None, None, []
    chain = rotation.key_chain_from_json(record.get("key_chain"))
    if chain is None:
        return "the broker's key chain for its sender is malformed", None, None, None, []
    if rotation.key_chain_problem(account_id, chain, signing, encryption) is not None:
        reason = (
            "the broker's signing key for its sender is not the key the account id names"
            if not chain
            else "the broker's key chain for its sender does not hold"
        )
        return reason, None, None, None, []
    raw_bundle = record.get("key_bundle")
    if raw_bundle is None:
        return None, signing, encryption, None, chain
    bundle = _key_bundle(raw_bundle)
    if bundle is None or not rotation.key_bundle_verifies(signing, encryption, bundle):
        return "the broker's key bundle for its sender does not verify", None, None, None, []
    return None, signing, encryption, bundle, chain


def _key_bundle(value: Any) -> KeyBundle | None:
    if not isinstance(value, dict):
        return None
    version = value.get("version")
    issued_at = value.get("issued_at")
    signature = value.get("signature")
    if type(version) is not int or type(issued_at) is not int or not isinstance(signature, str):
        return None
    return KeyBundle(version=version, issued_at=issued_at, signature=signature)
