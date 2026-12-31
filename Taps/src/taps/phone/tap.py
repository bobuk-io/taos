"""The phone tap inside the service: the phone is paired and forgotten on the page (taps/phone/pairing.py),
needs nothing typed in, and is kept connected for as long as the service runs (taps/phone/device.py).
Every SMS and call it gets goes into the sealed log (taps/journal.py), whether a rule wants it or not. A
ringing call whose rule's webhook answered with a room is carried into it (taps/phone/bridge.py), and a
controller can have the phone call a number for someone in a room (``dial``) — one call at a time."""

from __future__ import annotations

import asyncio
import logging
import re
import time
from pathlib import Path
from typing import Any

from taps.journal import Journal
from taps.phone.bridge import Bridge
from taps.phone.device import DbusPhone
from taps.phone.pairing import Pairing
from taps.phone.relay import Relay, State
from taps.phone.rules import Call, is_number
from taps.recordings import Recordings
from taps.router import Router
from taps.settings import Settings

log = logging.getLogger(__name__)


class NotNow(Exception):
    """The phone cannot make a call now: not connected, or busy with one."""


def dial_number(value: str) -> str:
    """A number the phone can dial: digits, a leading + kept, spaces, dashes, dots and brackets dropped.
    ValueError for anything else."""
    number = re.sub(r"[\s\-().]", "", value)
    if not is_number(number):
        raise ValueError("number is a phone number: digits, perhaps with a leading +")
    return number


def _offer(value: object) -> dict[str, Any]:
    room = value.get("livekit") if isinstance(value, dict) else None
    if not isinstance(value, dict) or not isinstance(room, dict) or not room.get("url") or not room.get("token") \
            or not value.get("key"):
        raise ValueError('bridge is {"livekit": {"url", "token"}, "key", "status_url", "end_url"}')
    return value


class PhoneTap:
    def __init__(self, data_dir: Path, settings: Settings, router: Router, journal: Journal,
                 recordings: Recordings | None = None) -> None:
        self.dir = data_dir
        self.recordings = recordings
        self.settings = settings
        self.router = router
        self.journal = journal
        self.pairing = Pairing(self._paired)
        self.device: DbusPhone | None = None
        self.error = ""
        self._job: asyncio.Task[None] | None = None
        self._rings: set[asyncio.Task[None]] = set()
        self._bridge: asyncio.Task[None] | None = None

    def status(self) -> dict[str, Any]:
        phone = self.settings.get("phone")
        device = self.device
        return {
            "address": phone.get("address") or None, "name": phone.get("name") or (device.name if device else ""),
            "calls": bool(device and device.calls_connected), "messages": bool(device and device.messages_connected),
            "battery": device.battery if device and device.calls_connected else None,
            "reconnecting": bool(device and device.reconnecting),
            "call": bool(device and device.in_call) or self.carrying,
            "error": self.error, "pairing": self.pairing.status(),
        }

    def start(self) -> None:
        address = self.settings.get("phone").get("address")
        if address and (self._job is None or self._job.done()):
            self._job = asyncio.create_task(self._run(str(address)))

    async def stop(self) -> None:
        if self._job is not None:
            self._job.cancel()
            await asyncio.gather(self._job, return_exceptions=True)
        self._job, self.device = None, None

    async def _paired(self, address: str, name: str) -> None:
        await self.stop()
        self.settings.put("phone", {"address": address, "name": name})
        log.info("phone: paired with %s (%s)", name, address)
        self.start()

    @property
    def carrying(self) -> bool:
        return self._bridge is not None and not self._bridge.done()

    def dial(self, number: str, offer: object, token: str) -> dict[str, Any]:
        """Have the phone call ``number`` for whoever comes into the room ``offer`` names, once they do
        (taps/phone/bridge.py); ``token`` is what its ``status_url`` and ``end_url`` are asked with. ValueError
        for a number or an offer that will not do, NotNow when the phone cannot call now."""
        number, offer = dial_number(number), _offer(offer)
        device = self.device
        if device is None or not device.calls_connected:
            raise NotNow("the phone is not connected for calls")
        if self.carrying or device.in_call:
            raise NotNow("a call is on the phone already")
        now = int(time.time())
        call = Call(id=f"dial-{now}", date=now, number=number, name=device.contacts.name(number))
        bridge = Bridge(device, call, offer, self.router.http, token, recordings=self.recordings, outgoing=True)
        self._bridge = asyncio.create_task(self._carry(bridge, call))
        log.info("phone: %s will call a number once it is answered in the room", call.id)
        return {"id": call.id, "number": call.number, "name": call.name}

    def reconnect(self) -> None:
        if self.device is None:
            raise ValueError("no phone is paired")
        self.device.reconnect()

    async def forget(self) -> None:
        address = self.settings.get("phone").get("address")
        await self.stop()
        if address:
            await self.pairing.forget(str(address))
        self.settings.put("phone", None)
        self.error = ""
        (self.dir / "state.json").unlink(missing_ok=True)

    def _ring(self, relay: Relay, side: Any, device: DbusPhone, call: Call) -> None:
        task = asyncio.create_task(self._rang(relay, side, device, call))
        self._rings.add(task)
        task.add_done_callback(self._rings.discard)

    async def _rang(self, relay: Relay, side: Any, device: DbusPhone, call: Call) -> None:
        await relay.ring(call)
        rule_id, answer = side.answers.pop(call.id, (None, None))
        offer = answer.get("bridge") if isinstance(answer, dict) else None
        if not isinstance(offer, dict) or rule_id is None:
            return
        if self._bridge is not None and not self._bridge.done():
            log.info("phone: already carrying a call; %s rings on", call.id)
            return
        token = str(((self.router.get(rule_id) or {}).get("deliver") or {}).get("token") or "")
        bridge = Bridge(device, call, offer, self.router.http, token, recordings=self.recordings)
        self._bridge = asyncio.create_task(self._carry(bridge, call))

    async def _carry(self, bridge: Bridge, call: Call) -> None:
        try:
            outcome = await bridge.run()
        except Exception as exc:  # noqa: BLE001 — the phone keeps the call; the log says what failed
            log.exception("phone: carrying %s failed", call.id)
            outcome = f"could not be carried: {exc}"
        log.info("phone: %s %s", call.id, outcome)
        recording = bridge.recording or {}
        entry: dict[str, Any] = {"kind": "call", "id": call.id, "date": call.date, "number": call.number, "name": call.name,
                 "note": f"{'dialled' if bridge.outgoing else 'forwarded'}: {outcome}", "forwarded": [],
                 "recording": recording.get("id")}
        self.journal.add({**entry, "direction": "out"} if bridge.outgoing else entry)

    async def _run(self, address: str) -> None:
        """Keep going: a lost D-Bus connection (a restarted oFono or obexd, say) starts it over."""
        self.dir.mkdir(mode=0o700, parents=True, exist_ok=True)
        device = DbusPhone(address)
        self.device = device
        side = self.router.phone()
        relay = Relay(device, side, State(self.dir / "state.json"), journal=self.journal)
        device.on_call = lambda call: self._ring(relay, side, device, call)
        device.on_inbox = relay.spawn_sync
        device.keep_adapter = lambda: self.pairing.state in ("waiting", "confirm")
        poll = asyncio.create_task(relay.poll_forever())
        try:
            while True:
                try:
                    await device.run()
                except Exception as exc:  # noqa: BLE001 — shown on the page; tried again
                    self.error = str(exc)
                    device.calls_connected = device.messages_connected = False
                    log.warning("phone: %s; starting over in 30 s", exc)
                await asyncio.sleep(30)
        finally:
            poll.cancel()
            for task in relay._tasks:
                task.cancel()
