"""The phone as a car kit sees it: its calls through oFono (the system bus), its messages through obexd's
MAP client (the user's session bus). Both are kept connected — the phone walks out of reach, restarts,
or ends a session it has had enough of — and what they say becomes calls and inbox changes.

A call can be answered, made (``dial``) and ended here, and its audio taken (taps/phone/bridge.py): the service is oFono's
audio agent, so the phone's audio link (SCO, CVSD at 8 kHz) comes to it — while a call rings, too. oFono
hands the link over with its set-up deferred, and the phone does not answer a call while its link waits, so
the link is accepted at once (by reading from it) and held, answered with silence, until the call is
carried or over. So while the service runs, a ringing call is not heard on the phone itself.

The phone has to be paired and trusted already (docs/phone.md). A link that drops is tried again at once; a
try that fails, or a link that does not hold, waits longer and longer. It does not like a messages session
opened again and again — it then drops the whole link for a few seconds —, so a failed one is opened again
only after a pause that grows, and at once when the phone comes back for calls.

No try can help when the Bluetooth controller itself has stopped answering: the link stays "being set up" for
good, and the phone is never even called. That is watched for, and the adapter switched off and on.

And someone may see that it has hung when nothing here can: the link is up and the phone goes on refusing its
messages, which ends only when the link drops. ``reconnect`` drops it on request, or, with no link to drop, switches
the adapter off and on; either way the tries start from the beginning.
"""

from __future__ import annotations

import asyncio
import logging
import os
import re
import time
from collections.abc import Callable
from datetime import datetime
from pathlib import Path
from typing import Any

from dbus_fast import BusType, Message, MessageType, Variant
from dbus_fast.aio import MessageBus

from taps.phone.contacts import Contacts, parse_vcards
from taps.phone.hci import CONNECTED, links
from taps.phone.rules import Call, Listed, Sms

log = logging.getLogger(__name__)

OFONO = "org.ofono"
OBEX = "org.bluez.obex"
BLUEZ = "org.bluez"
CHECK_SECONDS = 30
RETRY_PAUSES = (0, 2, 5, 10, 30)  # before each try at the phone's link, once it is down
STABLE_SECONDS = 60  # a link that held this long and dropped is tried at once; one that did not is a flapping one
ADAPTER_CHECK_SECONDS = 5
STUCK_SECONDS = 60  # a phone out of reach ends a link being set up in about 5 s, whatever it is doing
RESET_PAUSES = (900, 1800, 3600)  # between switching the adapter off and on, while that does not help
POWER_OFF_TRIES = 3  # the first can fail while the kernel gives up the stuck link
DISCONNECT_SECONDS = 10  # BlueZ drops a link it can drop in about 2 s
RECONNECT_SECONDS = 30  # how long a reconnect counts as under way, when the phone does not come back sooner
MAP_PAUSES = (30, 60, 120, 300)
INBOX_COUNT = 50  # the phone lists its newest messages first
CALL_TIMEOUT = 60
AUDIO_AGENT = "/taps/audio"
CVSD = 1
CONTACTS_SECONDS = 6 * 3600  # the address book is read again this often, and whenever the phone comes back
# What oFono says instead of a number the caller hides.
_HIDDEN = {"withheld", "unknown"}


class DBusError(Exception):
    pass


def _value(props: dict[str, Any], key: str, default: Any = None) -> Any:
    found = props.get(key)
    return found.value if isinstance(found, Variant) else default


def parse_timestamp(stamp: str) -> int:
    """MAP's ``20261030T172432`` (the phone's local time, or with ``Z`` / ``+0200``) as Unix seconds."""
    stamp = stamp.strip()
    if stamp.endswith("Z"):
        stamp = stamp[:-1] + "+0000"
    for shape in ("%Y%m%dT%H%M%S%z", "%Y%m%dT%H%M%S"):
        try:
            return int(datetime.strptime(stamp, shape).timestamp())
        except ValueError:
            continue
    raise ValueError(f"unknown MAP timestamp {stamp!r}")


def parse_bmessage(raw: str) -> tuple[str, str, str]:
    """``(number, name, text)`` of a bMessage: the originator's card, then the text of every part."""
    lines = raw.replace("\r\n", "\n").split("\n")
    number = name = ""
    if "BEGIN:VCARD" in lines:
        card = lines[lines.index("BEGIN:VCARD"):]
        card = card[:card.index("END:VCARD")] if "END:VCARD" in card else card
        for line in card:
            key, _, value = line.partition(":")
            field = key.split(";")[0].upper()
            if field == "TEL" and not number:
                number = value.strip()
            elif field == "FN" and value.strip():
                name = value.strip()
            elif field == "N" and not name:
                name = " ".join(part for part in reversed(value.split(";")) if part.strip()).strip()
    parts = re.findall(r"BEGIN:MSG\n(.*?)\nEND:MSG", "\n".join(lines), re.S)
    return number, name, "\n".join(parts)


async def _call(bus: MessageBus, destination: str, path: str, interface: str, member: str,
                signature: str = "", body: list[Any] | None = None, timeout: float = CALL_TIMEOUT) -> list[Any]:
    reply = await asyncio.wait_for(bus.call(Message(
        destination=destination, path=path, interface=interface, member=member, signature=signature, body=body or [],
    )), timeout)
    if reply is None:
        raise DBusError(f"{member}: no reply")
    if reply.message_type == MessageType.ERROR:
        raise DBusError(f"{member}: {reply.error_name}: {reply.body[0] if reply.body else ''}")
    return list(reply.body)


class DbusPhone:
    def __init__(self, address: str) -> None:
        self.address = address.upper()
        self.device = "dev_" + self.address.replace(":", "_")
        self.name = ""
        self.calls_connected = False
        self.messages_connected = False
        self.battery: int | None = None  # as the phone tells a car kit: 0 to 5, seen while calls are connected
        # Set by the caller before run(): what to do with a call as it rings, and when the inbox changed.
        self.on_call: Callable[[Call], None] = lambda call: None
        self.on_inbox: Callable[[], None] = lambda: None
        self.keep_adapter: Callable[[], bool] = lambda: False  # say True while it must not be switched off
        self.clock: Callable[[], float] = time.monotonic
        self._calls_ended: dict[str, asyncio.Event] = {}
        self._calls_active: dict[str, asyncio.Event] = {}  # set once the call is answered, at either end
        self._gone: set[str] = set()  # calls over since the last dial began: oFono may say so before Dial answers
        self._sco: int | None = None  # an accepted audio link nobody has taken: held with silence
        self._sco_wanted: asyncio.Future[int] | None = None
        self._accepting: asyncio.Task[None] | None = None
        self._system: MessageBus | None = None
        self._session: MessageBus | None = None
        self._modem = ""  # oFono's object for the phone
        self._map = ""  # the messages session's object
        self._map_lock = asyncio.Lock()
        self._phone_back = asyncio.Event()
        self._check_now = asyncio.Event()  # wakes the wait before the next try at the link
        self._retries = 0  # tries since the link last held
        self._calls_up_at = 0.0
        self._stuck_since: float | None = None  # when the phone's link was first seen being set up
        self._resets = 0  # adapter resets since the link last held
        self._reset_at = 0.0
        self._switched_off = ""  # the adapter this service switched off and has not managed to switch on yet
        self._reconnect_job: asyncio.Task[None] | None = None  # the last reconnect someone asked for
        self._reconnected_at = 0.0
        self._map_failures = 0  # messages sessions that failed to open, in a row
        self.contacts = Contacts()
        self._contacts_due = asyncio.Event()

    @property
    def system(self) -> MessageBus:
        assert self._system is not None
        return self._system

    @property
    def session(self) -> MessageBus:
        assert self._session is not None
        return self._session

    async def run(self) -> None:
        """Keep the phone connected until a bus goes away (then it is started over)."""
        self._modem, self._map = "", ""
        self._stuck_since = None
        self.calls_connected = self.messages_connected = False
        self._system = await MessageBus(bus_type=BusType.SYSTEM, negotiate_unix_fd=True).connect()
        from taps.phone.agents import AudioAgent

        self.system.export(AUDIO_AGENT, AudioAgent(self))
        try:
            await _call(self.system, OFONO, "/", "org.ofono.HandsfreeAudioManager", "Register", "oay", [AUDIO_AGENT, bytes([CVSD])])
        except DBusError as exc:
            log.warning("calls: could not take the phone's audio (calls are not carried): %s", exc)
        self._session = await MessageBus(bus_type=BusType.SESSION).connect()
        self.system.add_message_handler(self._ofono_signal)
        self.session.add_message_handler(self._obex_signal)
        for bus, sender in ((self.system, OFONO), (self.session, OBEX)):
            await _call(bus, "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "AddMatch", "s",
                        [f"type='signal',sender='{sender}'"])
        waiting = [asyncio.ensure_future(job) for job in (
            self._calls_forever(), self._messages_forever(), self._contacts_forever(), self._adapter_forever(),
            self.system.wait_for_disconnect(), self.session.wait_for_disconnect(),  # type: ignore[no-untyped-call]
        )]
        try:
            done, _ = await asyncio.wait(waiting, return_when=asyncio.FIRST_COMPLETED)
        finally:
            for job in waiting:
                job.cancel()
            for bus in (self._system, self._session):
                if bus is not None and bus.connected:
                    bus.disconnect()
            self.calls_connected = self.messages_connected = False
        raise ConnectionError(f"a D-Bus connection ended: {[job.exception() for job in done if not job.cancelled()]}")

    # ── calls ────────────────────────────────────────────────────────────────

    def _set_calls(self, connected: bool) -> None:
        if connected != self.calls_connected:
            log.info("calls %s", "connected" if connected else "NOT connected")
            if connected:
                self._calls_up_at = self.clock()
                self._phone_back.set()
                self._contacts_due.set()
            else:
                if self.clock() - self._calls_up_at >= STABLE_SECONDS:
                    self._retries = 0
                self._check_now.set()
        self.calls_connected = connected

    async def _pause(self, seconds: float) -> None:
        """Wait, unless the link drops or the adapter has just been reset."""
        try:
            await asyncio.wait_for(self._check_now.wait(), seconds)
        except TimeoutError:
            pass
        self._check_now.clear()

    async def _calls_forever(self) -> None:
        while True:
            if self.calls_connected:
                await self._pause(CHECK_SECONDS)
            if not self.calls_connected:
                pause = RETRY_PAUSES[min(self._retries, len(RETRY_PAUSES) - 1)]
                self._retries += 1
                await self._pause(pause)
            try:
                await self._check_modem()
            except (DBusError, TimeoutError) as exc:
                log.warning("calls: %s", exc)
                self._set_calls(False)

    async def _check_modem(self) -> None:
        """Find oFono's hands-free modem for the phone and switch it on: oFono then connects to the phone."""
        (modems,) = await _call(self.system, OFONO, "/", "org.ofono.Manager", "GetModems")
        found = [(path, props) for path, props in modems
                 if str(path).endswith("/" + self.device) and _value(props, "Type") == "hfp"]
        if not found:
            self._modem = ""
            self._set_calls(False)
            log.warning("oFono has no hands-free modem for %s: is the phone paired?", self.address)
            return
        self._modem, props = found[0]
        self.name = str(_value(props, "Name", "") or self.name)
        if not _value(props, "Powered", False):
            await _call(self.system, OFONO, self._modem, "org.ofono.Modem", "SetProperty", "sv",
                        ["Powered", Variant("b", True)])
            (props,) = await _call(self.system, OFONO, self._modem, "org.ofono.Modem", "GetProperties")
        self._set_calls(bool(_value(props, "Online", False)) and
                        "org.ofono.VoiceCallManager" in (_value(props, "Interfaces", []) or []))
        if self.calls_connected:
            await self._read_battery()

    async def _read_battery(self) -> None:
        """Not knowing it says nothing about the link, so a failure here is only that."""
        try:
            (props,) = await _call(self.system, OFONO, self._modem, "org.ofono.Handsfree", "GetProperties")
        except (DBusError, TimeoutError) as exc:
            log.debug("battery: %s", exc)
            return
        level = _value(props, "BatteryChargeLevel")
        self.battery = None if level is None else int(level)

    def _ofono_signal(self, message: Message) -> None:
        if (message.message_type != MessageType.SIGNAL or not self._modem
                or not (message.path == self._modem or str(message.path).startswith(self._modem + "/"))):
            return
        if message.interface == "org.ofono.VoiceCall" and message.member == "PropertyChanged":
            name, value = message.body
            if name == "State" and value.value == "active":
                self._calls_active.setdefault(str(message.path), asyncio.Event()).set()
            return
        if message.path != self._modem:
            return
        if message.interface == "org.ofono.Modem" and message.member == "PropertyChanged":
            name, value = message.body
            if name == "Interfaces":
                self._set_calls("org.ofono.VoiceCallManager" in value.value)
            elif name in ("Powered", "Online") and not value.value:
                self._set_calls(False)
        elif message.interface == "org.ofono.VoiceCallManager" and message.member == "CallRemoved":
            path = str(message.body[0])
            self._gone.add(path)
            self._calls_active.pop(path, None)
            ended = self._calls_ended.pop(path, None)
            if ended is not None:
                ended.set()
            if not self._calls_ended:
                self._release_sco()
        elif message.interface == "org.ofono.VoiceCallManager" and message.member == "CallAdded":
            path, props = message.body
            state = _value(props, "State")
            self._gone.discard(str(path))
            if state not in ("incoming", "waiting"):
                # One being made — by ``dial`` or on the phone itself —, or one already on: it is followed, not forwarded.
                self._calls_ended.setdefault(str(path), asyncio.Event())
                active = self._calls_active.setdefault(str(path), asyncio.Event())
                if state == "active":
                    active.set()
                return
            now = int(time.time())
            number = str(_value(props, "LineIdentification", "") or "")
            number = "" if number.lower() in _HIDDEN else number
            name = str(_value(props, "Name", "") or "") or self.contacts.name(number)
            log.info("a call is ringing")
            self._calls_ended[str(path)] = asyncio.Event()
            self.on_call(Call(id=f"call-{now}", date=now, number=number, name=name, path=str(path)))

    # ── a call's control and audio (taps/phone/bridge.py) ────────────────────

    def ended(self, path: str) -> asyncio.Event:
        """Set when the call is over on the phone's side (or was never known)."""
        event = self._calls_ended.get(path)
        if event is None:
            event = asyncio.Event()
            event.set()
        return event

    async def answer(self, path: str) -> None:
        await _call(self.system, OFONO, path, "org.ofono.VoiceCall", "Answer")

    async def hangup(self, path: str) -> None:
        if not self.ended(path).is_set():
            await _call(self.system, OFONO, path, "org.ofono.VoiceCall", "Hangup")

    @property
    def in_call(self) -> bool:
        """Whether a call is on the phone: ringing, being made, or talked on."""
        return bool(self._calls_ended)

    async def dial(self, number: str) -> str:
        """Have the phone call ``number``; oFono's object for the call. ValueError when the phone cannot now,
        DBusError when it refused."""
        if not self.calls_connected or not self._modem:
            raise ValueError("the phone is not connected for calls")
        if self.in_call:
            raise ValueError("a call is on the phone already")
        self._gone.clear()
        (path,) = await _call(self.system, OFONO, self._modem, "org.ofono.VoiceCallManager", "Dial", "ss", [number, ""])
        path = str(path)
        if path not in self._gone:  # oFono says CallAdded before it answers, as a rule; this is in case it does not
            self._calls_ended.setdefault(path, asyncio.Event())
            self._calls_active.setdefault(path, asyncio.Event())
        log.info("calling a number")
        return path

    def active(self, path: str) -> asyncio.Event:
        """Set once the call is answered (for one made here: by whoever was called); never for an unknown one."""
        return self._calls_active.get(path) or asyncio.Event()

    def sco_offered(self, fd: int, codec: int) -> None:
        """oFono's audio agent got the phone's audio link: accept it, for whoever waits for it or to hold."""
        if codec != CVSD:
            os.close(fd)
            return
        task = asyncio.create_task(self._accept(fd))
        self._accepting = task  # kept so it is not collected

    async def _accept(self, fd: int) -> None:
        try:
            os.set_blocking(fd, True)
            await asyncio.wait_for(asyncio.to_thread(os.read, fd, 1), 5)  # a real read: what accepts a deferred link
            os.set_blocking(fd, False)
        except (OSError, TimeoutError) as exc:
            log.warning("calls: the phone's audio link could not be accepted: %s", exc)
            os.close(fd)
            return
        wanted = self._sco_wanted
        if wanted is not None and not wanted.done():
            wanted.set_result(fd)
            return
        self._release_sco()
        self._sco = fd
        asyncio.get_running_loop().add_reader(fd, self._hold, fd)

    def _hold(self, fd: int) -> None:
        """While nobody carries the call: take what the link sends and answer with as much silence."""
        try:
            data = os.read(fd, 1024)
        except BlockingIOError:
            return
        except OSError:
            data = b""
        if not data:
            self._release_sco()
            return
        try:
            os.write(fd, bytes(len(data)))
        except OSError:
            pass

    def _release_sco(self) -> None:
        fd, self._sco = self._sco, None
        if fd is not None:
            asyncio.get_running_loop().remove_reader(fd)
            os.close(fd)

    async def take_sco(self, timeout: float) -> int:
        """The call's audio link, accepted: raw 16-bit 8 kHz mono both ways. TimeoutError when none comes."""
        fd, self._sco = self._sco, None
        if fd is not None:
            asyncio.get_running_loop().remove_reader(fd)
            return fd
        self._sco_wanted = asyncio.get_running_loop().create_future()
        try:
            return await asyncio.wait_for(self._sco_wanted, timeout)
        finally:
            self._sco_wanted = None

    # ── the adapter ──────────────────────────────────────────────────────────

    async def _adapter_forever(self) -> None:
        while True:
            await asyncio.sleep(ADAPTER_CHECK_SECONDS)
            await self._check_adapter()

    def _adapter(self) -> str:
        """The BlueZ path of the phone's adapter, known once oFono's modem is."""
        found = re.search(r"/org/bluez/hci\d+(?=/)", self._modem)
        return found[0] if found else ""

    def _link_state(self, adapter: str) -> int | None:
        """What the kernel says of the phone's link; None for no link, or when it cannot be asked."""
        try:
            return links(int(adapter.rpartition("hci")[2])).get(self.address)
        except OSError as exc:
            log.debug("the kernel's links: %s", exc)
            return None

    def _link_stuck(self, adapter: str) -> bool:
        """Whether the phone's link has been "being set up" at every look for longer than any page lasts: the
        controller took the order to call the phone and will never say how it ended."""
        state = self._link_state(adapter)
        if state is None or state == CONNECTED:
            self._stuck_since = None
            return False
        if self._stuck_since is None:
            self._stuck_since = self.clock()
        return self.clock() - self._stuck_since >= STUCK_SECONDS

    async def _check_adapter(self) -> None:
        if self.calls_connected and self.clock() - self._calls_up_at >= STABLE_SECONDS:
            self._resets = 0
        if self._switched_off:
            await self._switch_on()
            return
        adapter = self._adapter()
        if not adapter or not self._link_stuck(adapter) or self.keep_adapter():
            return
        if self._resets and self.clock() - self._reset_at < RESET_PAUSES[min(self._resets, len(RESET_PAUSES)) - 1]:
            return
        log.warning("the link to the phone has been stuck for %d s, the Bluetooth controller is not answering: "
                    "switching %s off and on", self.clock() - (self._stuck_since or 0), adapter)
        self._resets += 1
        await self._reset_adapter(adapter)

    async def _reset_adapter(self, adapter: str) -> None:
        self._stuck_since = None
        self._reset_at = self.clock()
        self._switched_off = adapter
        await self._switch_off()
        await self._switch_on()

    async def _power(self, adapter: str, powered: bool) -> None:
        await _call(self.system, BLUEZ, adapter, "org.freedesktop.DBus.Properties", "Set", "ssv",
                    ["org.bluez.Adapter1", "Powered", Variant("b", powered)])

    async def _switch_off(self) -> None:
        for _ in range(POWER_OFF_TRIES):
            try:
                await self._power(self._switched_off, False)
                return
            except (DBusError, TimeoutError) as exc:
                log.warning("could not switch the Bluetooth adapter off: %s", exc)
                await asyncio.sleep(1)

    async def _switch_on(self) -> None:
        """Kept up until it works: everything else on this adapter is waiting too."""
        try:
            await self._power(self._switched_off, True)
        except (DBusError, TimeoutError) as exc:
            log.warning("could not switch the Bluetooth adapter on: %s", exc)
            return
        log.info("the Bluetooth adapter is on again; trying the phone")
        self._switched_off = ""
        self._retries = 0
        self._check_now.set()

    # ── reconnecting, when someone asks ──────────────────────────────────────

    @property
    def reconnecting(self) -> bool:
        """From being asked until the phone is back for calls and messages, or has had its time."""
        job = self._reconnect_job
        if job is None:
            return False
        if not job.done():
            return True
        return (self.clock() - self._reconnected_at < RECONNECT_SECONDS
                and not (self.calls_connected and self.messages_connected))

    def reconnect(self) -> None:
        """Drop the phone's link and bring it back, in the background (``reconnecting`` says how long).
        ValueError when it cannot be done now."""
        if self._calls_ended:
            raise ValueError("a call is on the phone, and reconnecting would cut it off")
        if self.keep_adapter():
            raise ValueError("a phone is being paired")
        adapter = self._adapter()
        if not adapter:
            raise ValueError("this machine's Bluetooth does not know the phone yet")
        if self.reconnecting:
            raise ValueError("the phone is being reconnected already")
        self._reconnect_job = asyncio.create_task(self._reconnect(adapter))

    async def _reconnect(self, adapter: str) -> None:
        if not await self._drop_link(adapter):
            log.warning("no link to the phone could be dropped: switching %s off and on", adapter)
            await self._reset_adapter(adapter)
        self._map, self.messages_connected, self._map_failures = "", False, 0
        self._set_calls(False)
        self._retries = 0
        self._reconnected_at = self.clock()
        self._check_now.set()

    async def _drop_link(self, adapter: str) -> bool:
        """Whether a link that was up has been dropped. BlueZ answers "done" for a link it does not know, stuck
        ones included, and the tries are going on already then, so what is left to do is the adapter's."""
        if self._link_state(adapter) != CONNECTED:
            return False
        try:
            await _call(self.system, BLUEZ, f"{adapter}/{self.device}", "org.bluez.Device1", "Disconnect",
                        timeout=DISCONNECT_SECONDS)
        except (DBusError, TimeoutError) as exc:
            log.warning("could not drop the link to the phone: %s", exc)
            return False
        log.info("the link to the phone was dropped, as asked; trying the phone")
        return True

    # ── messages ─────────────────────────────────────────────────────────────

    async def _messages_forever(self) -> None:
        while True:
            if self._map:
                await asyncio.sleep(5)
                continue
            self._phone_back.clear()  # from here on, so a phone back while this try fails is not missed
            try:
                await self._open_map()
            except (DBusError, TimeoutError) as exc:
                pause = MAP_PAUSES[min(self._map_failures, len(MAP_PAUSES) - 1)]
                self._map_failures += 1
                log.warning("messages: %s; trying again in %s s", exc, pause)
                try:
                    await asyncio.wait_for(self._phone_back.wait(), pause)
                    log.info("messages: the phone is back; trying again now")
                except TimeoutError:
                    pass
                continue
            self._map_failures = 0
            self.on_inbox()

    async def _open_map(self) -> None:
        async with self._map_lock:
            await self._remove_own_sessions()
            (session,) = await _call(self.session, OBEX, "/org/bluez/obex", "org.bluez.obex.Client1", "CreateSession",
                                     "sa{sv}", [self.address, {"Target": Variant("s", "map")}])
            for folder in ("/", "telecom", "msg", "inbox"):
                await _call(self.session, OBEX, session, "org.bluez.obex.MessageAccess1", "SetFolder", "s", [folder])
            self._map = str(session)
            self.messages_connected = True
            log.info("messages connected")

    async def _remove_own_sessions(self) -> None:
        """A session that was still being opened when its call gave up would keep the phone's messages from
        any new one."""
        (objects,) = await _call(self.session, OBEX, "/", "org.freedesktop.DBus.ObjectManager", "GetManagedObjects")
        for path, interfaces in objects.items():
            session = interfaces.get("org.bluez.obex.Session1")
            if session and str(_value(session, "Destination", "")).upper() == self.address:
                try:
                    await _call(self.session, OBEX, "/org/bluez/obex", "org.bluez.obex.Client1", "RemoveSession", "o", [path])
                except DBusError:
                    pass  # another program's, or gone already

    async def _drop_map(self, why: str) -> None:
        if not self._map:
            return
        log.warning("messages NOT connected: %s", why)
        gone, self._map, self.messages_connected = self._map, "", False
        try:
            await _call(self.session, OBEX, "/org/bluez/obex", "org.bluez.obex.Client1", "RemoveSession", "o", [gone])
        except (DBusError, TimeoutError):
            pass

    def _obex_signal(self, message: Message) -> None:
        if message.message_type != MessageType.SIGNAL or not self._map:
            return
        if message.member == "InterfacesAdded":
            path, interfaces = message.body
            if "org.bluez.obex.Message1" in interfaces and str(path).startswith(self._map + "/"):
                self.on_inbox()  # a new message the phone told of (or one a listing found)
        elif message.member == "InterfacesRemoved" and message.body[0] == self._map:
            log.warning("messages NOT connected: the phone ended the session")
            self._map, self.messages_connected = "", False

    async def inbox(self) -> list[Listed]:
        async with self._map_lock:
            if not self._map:
                raise ConnectionError("messages are not connected")
            try:
                (listed,) = await _call(self.session, OBEX, self._map, "org.bluez.obex.MessageAccess1", "ListMessages",
                                        "sa{sv}", ["", {"MaxCount": Variant("q", INBOX_COUNT)}])
            except (DBusError, TimeoutError) as exc:
                await self._drop_map(f"listing the inbox failed: {exc}")
                raise
        found = []
        for path, props in listed.items():
            address = str(_value(props, "SenderAddress", "") or "")
            shown = str(_value(props, "Sender", "") or "")
            try:
                date = parse_timestamp(str(_value(props, "Timestamp", "")))
            except ValueError as exc:
                log.warning("%s", exc)
                continue
            found.append(Listed(id=str(path).rsplit("/", 1)[-1], date=date, sender=address or shown,
                                name=shown if shown and shown != address else self.contacts.name(address)))
        return found

    async def message(self, listed: Listed) -> Sms:
        """The whole message: obexd saves it to a file, which is read and deleted at once."""
        async with self._map_lock:
            if not self._map:
                raise ConnectionError("messages are not connected")
            transfer, props = await _call(self.session, OBEX, f"{self._map}/{listed.id}", "org.bluez.obex.Message1",
                                          "Get", "sb", ["", False])
            filename = Path(str(_value(props, "Filename", "")))
            try:
                await self._finished(str(transfer))
                raw = filename.read_text(encoding="utf-8", errors="replace")
            finally:
                filename.unlink(missing_ok=True)
        number, name, text = parse_bmessage(raw)
        sender = listed.sender or number
        return Sms(id=listed.id, date=listed.date, sender=sender, name=listed.name or name or self.contacts.name(sender), text=text)

    # ── the address book ─────────────────────────────────────────────────────

    async def _contacts_forever(self) -> None:
        while True:
            self._contacts_due.clear()
            if self.calls_connected:
                try:
                    await self.read_contacts()
                except (DBusError, TimeoutError, OSError) as exc:
                    log.warning("contacts: %s (on the phone: Sync Contacts for this machine)", exc)
            try:
                await asyncio.wait_for(self._contacts_due.wait(), CONTACTS_SECONDS)
            except TimeoutError:
                pass

    async def read_contacts(self) -> None:
        """The phone's address book, over PBAP: into memory, the file obexd saved deleted at once."""
        async with self._map_lock:  # one OBEX conversation with the phone at a time
            (session,) = await _call(self.session, OBEX, "/org/bluez/obex", "org.bluez.obex.Client1", "CreateSession",
                                     "sa{sv}", [self.address, {"Target": Variant("s", "pbap")}])
            try:
                await _call(self.session, OBEX, session, "org.bluez.obex.PhonebookAccess1", "Select", "ss", ["int", "pb"])
                transfer, props = await _call(self.session, OBEX, session, "org.bluez.obex.PhonebookAccess1", "PullAll",
                                              "sa{sv}", ["", {"Format": Variant("s", "vcard30")}])
                filename = Path(str(_value(props, "Filename", "")))
                try:
                    await self._finished(str(transfer))
                    text = filename.read_text(encoding="utf-8", errors="replace")
                finally:
                    filename.unlink(missing_ok=True)
            finally:
                try:
                    await _call(self.session, OBEX, "/org/bluez/obex", "org.bluez.obex.Client1", "RemoveSession", "o", [session])
                except (DBusError, TimeoutError):
                    pass
        self.contacts.replace(parse_vcards(text))
        log.info("contacts: %d numbers from the phone's address book", len(self.contacts))

    async def _finished(self, transfer: str) -> None:
        deadline = time.monotonic() + CALL_TIMEOUT
        while time.monotonic() < deadline:
            try:
                (status,) = await _call(self.session, OBEX, transfer, "org.freedesktop.DBus.Properties", "Get", "ss",
                                        ["org.bluez.obex.Transfer1", "Status"])
            except DBusError as exc:
                if "UnknownObject" in str(exc) or "UnknownMethod" in str(exc):
                    return  # done and cleaned up already
                raise
            if status.value == "complete":
                return
            if status.value == "error":
                raise DBusError("fetching the message failed")
            await asyncio.sleep(0.2)
        raise TimeoutError("fetching the message took too long")
