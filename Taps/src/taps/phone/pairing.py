"""Pairing a phone from the page, and forgetting it.

``start`` makes the machine visible and pairable for a few minutes and puts an agent on the bus. The
person picks the machine in the phone's Bluetooth settings; both then show the same six digits, and the
person confirms on the phone and on the page (``decide``). Once the phone is paired it is trusted, so it
reconnects on its own, and ``on_paired`` gets its address and name. ``forget`` removes a paired phone
from BlueZ, so another can take its place.

The phone treats the machine as a car kit only if the adapter says it is one: its class must be car audio
(``Class = 0x200420`` in /etc/bluetooth/main.conf, which scripts/install.sh sets); ``car_kit`` says whether it
is, once pairing has started.
"""

from __future__ import annotations

import asyncio
import logging
import time
from collections.abc import Awaitable, Callable
from typing import Any

from dbus_fast import BusType, Variant
from dbus_fast.aio import MessageBus

from taps.phone.agents import PairingAgent
from taps.phone.device import DBusError, _call, _value

log = logging.getLogger(__name__)

BLUEZ = "org.bluez"
AGENT_PATH = "/taps/pairing"
OPEN_SECONDS = 300
DECIDE_SECONDS = 60
CAR_AUDIO = 0x000420  # major class audio/video, minor car audio


class Pairing:
    def __init__(self, on_paired: Callable[[str, str], Awaitable[None]]) -> None:
        self.on_paired = on_paired
        self.state = "idle"  # idle, waiting, confirm, failed
        self.error = ""
        self.device = ""  # the D-Bus path of the phone being paired
        self.name = ""
        self.machine = ""  # how the phone lists this machine
        self.car_kit = True
        self.passkey: str | None = None
        self.until = 0.0
        self._bus: MessageBus | None = None
        self._adapter = ""
        self._decision: asyncio.Future[bool] | None = None
        self._job: asyncio.Task[None] | None = None

    def status(self) -> dict[str, Any]:
        return {"state": self.state, "error": self.error, "name": self.name, "passkey": self.passkey,
                "machine": self.machine, "car_kit": self.car_kit,
                "seconds_left": max(0, int(self.until - time.time())) if self.state in ("waiting", "confirm") else 0}

    async def _connect(self) -> MessageBus:
        if self._bus is None or not self._bus.connected:
            self._bus = await MessageBus(bus_type=BusType.SYSTEM).connect()
        return self._bus

    async def adapter(self) -> tuple[str, dict[str, Any]]:
        """The first Bluetooth adapter's path and properties."""
        bus = await self._connect()
        (objects,) = await _call(bus, BLUEZ, "/", "org.freedesktop.DBus.ObjectManager", "GetManagedObjects")
        for path, interfaces in objects.items():
            if "org.bluez.Adapter1" in interfaces:
                return str(path), interfaces["org.bluez.Adapter1"]
        raise DBusError("no Bluetooth adapter")

    async def _set(self, prop: str, signature: str, value: Any) -> None:
        bus = await self._connect()
        await _call(bus, BLUEZ, self._adapter, "org.freedesktop.DBus.Properties", "Set", "ssv",
                    ["org.bluez.Adapter1", prop, Variant(signature, value)])

    # ── pairing ──────────────────────────────────────────────────────────────

    async def start(self) -> None:
        if self.state in ("waiting", "confirm"):
            return
        bus = await self._connect()
        self._adapter, props = await self.adapter()
        self.machine = str(_value(props, "Alias", "") or "")
        self.car_kit = (int(_value(props, "Class", 0)) & 0x001FFC) == CAR_AUDIO
        bus.export(AGENT_PATH, PairingAgent(self))
        await _call(bus, BLUEZ, "/org/bluez", "org.bluez.AgentManager1", "RegisterAgent", "os", [AGENT_PATH, "DisplayYesNo"])
        await _call(bus, BLUEZ, "/org/bluez", "org.bluez.AgentManager1", "RequestDefaultAgent", "o", [AGENT_PATH])
        for prop, signature, value in (("PairableTimeout", "u", OPEN_SECONDS), ("DiscoverableTimeout", "u", OPEN_SECONDS),
                                       ("Pairable", "b", True), ("Discoverable", "b", True)):
            await self._set(prop, signature, value)
        self.state, self.error, self.device, self.name, self.passkey = "waiting", "", "", "", None
        self.until = time.time() + OPEN_SECONDS
        self._job = asyncio.create_task(self._close_later())

    async def _close_later(self) -> None:
        await asyncio.sleep(OPEN_SECONDS)
        if self.state in ("waiting", "confirm"):
            await self._finish("failed", "No phone paired in time.")

    async def confirm(self, device: str, passkey: str | None) -> bool:
        """The agent's question: may this phone pair? The person answers on the page."""
        if self.state != "waiting":
            return False
        bus = await self._connect()
        try:
            (props,) = await _call(bus, BLUEZ, device, "org.freedesktop.DBus.Properties", "GetAll", "s", ["org.bluez.Device1"])
            self.name = str(_value(props, "Alias", "") or "")
        except DBusError:
            self.name = ""
        self.device, self.passkey, self.state = device, passkey, "confirm"
        self._decision = asyncio.get_running_loop().create_future()
        try:
            accepted = await asyncio.wait_for(self._decision, DECIDE_SECONDS)
        except TimeoutError:
            accepted = False
        if not accepted:
            await self._finish("failed", "The pairing was not confirmed on the page.")
            return False
        asyncio.create_task(self._paired_soon(device))
        return True

    def decide(self, accept: bool) -> None:
        if self.state != "confirm" or self._decision is None or self._decision.done():
            raise ValueError("no phone is waiting to be confirmed")
        self._decision.set_result(accept)

    def allowed(self, device: str) -> bool:
        return bool(self.device) and device == self.device

    def cancelled(self) -> None:
        if self._decision is not None and not self._decision.done():
            self._decision.set_result(False)

    async def _paired_soon(self, device: str) -> None:
        """Wait for BlueZ to call the phone paired, then trust it and hand it on."""
        bus = await self._connect()
        for _ in range(60):
            try:
                (props,) = await _call(bus, BLUEZ, device, "org.freedesktop.DBus.Properties", "GetAll", "s", ["org.bluez.Device1"])
            except DBusError:
                props = {}
            if _value(props, "Paired", False):
                await _call(bus, BLUEZ, device, "org.freedesktop.DBus.Properties", "Set", "ssv",
                            ["org.bluez.Device1", "Trusted", Variant("b", True)])
                address, name = str(_value(props, "Address", "")), str(_value(props, "Alias", "") or self.name)
                await self._finish("idle", "")
                await self.on_paired(address, name)
                return
            await asyncio.sleep(1)
        await self._finish("failed", "The phone did not finish pairing.")

    async def cancel(self) -> None:
        self.cancelled()
        await self._finish("idle", "")

    async def _finish(self, state: str, error: str) -> None:
        self.state, self.error, self.passkey = state, error, None
        if self._job is not None and self._job is not asyncio.current_task():
            self._job.cancel()
        self._job = None
        bus = await self._connect()
        for prop, value in (("Discoverable", False), ("Pairable", False)):
            try:
                await self._set(prop, "b", value)
            except DBusError as exc:
                log.warning("pairing: could not set %s: %s", prop, exc)
        try:
            await _call(bus, BLUEZ, "/org/bluez", "org.bluez.AgentManager1", "UnregisterAgent", "o", [AGENT_PATH])
        except DBusError:
            pass
        bus.unexport(AGENT_PATH)

    # ── forgetting ───────────────────────────────────────────────────────────

    async def forget(self, address: str) -> None:
        """Remove the phone from BlueZ: it is no longer paired, and another may take its place."""
        bus = await self._connect()
        adapter, _ = await self.adapter()
        device = f"{adapter}/dev_{address.upper().replace(':', '_')}"
        try:
            await _call(bus, BLUEZ, adapter, "org.bluez.Adapter1", "RemoveDevice", "o", [device])
        except DBusError as exc:
            if "DoesNotExist" not in str(exc):
                raise
