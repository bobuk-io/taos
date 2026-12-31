"""Keeping the phone's link up: what a drop sets off, how failed tries are paced, and what is done about a
controller that has stopped answering. oFono and BlueZ are fakes; the clock is the test's."""

from __future__ import annotations

import asyncio
import struct
from collections.abc import Callable
from typing import Any

import pytest
from dbus_fast import Message, Variant

from taps.phone import device as device_module
from taps.phone import hci
from taps.phone.device import DBusError, DbusPhone

ADDRESS = "02:00:5E:10:20:30"
MODEM = "/hfp/org/bluez/hci0/dev_02_00_5E_10_20_30"
ADAPTER = "/org/bluez/hci0"
BEING_SET_UP = 5  # the kernel's BT_CONNECT


class Clock:
    def __init__(self) -> None:
        self.now = 1000.0

    def __call__(self) -> float:
        return self.now


def phone(clock: Clock | None = None) -> DbusPhone:
    made = DbusPhone(ADDRESS)
    made._modem = MODEM
    made.clock = clock or Clock()
    return made


def went_down() -> Message:
    return Message.new_signal(MODEM, "org.ofono.Modem", "PropertyChanged", "sv", ["Powered", Variant("b", False)])


async def until(check: Callable[[], bool]) -> None:
    """Let the loop run until ``check`` holds: how many turns that takes depends on the Python (3.11's
    ``wait_for`` needs more than 3.13's)."""
    async with asyncio.timeout(2):
        while not check():
            await asyncio.sleep(0)


class Tries:
    """Stands in for oFono: counts the tries and says how each ends; ``True`` brings the link up."""

    def __init__(self, target: DbusPhone, *outcomes: bool) -> None:
        self.target = target
        self.outcomes = list(outcomes)
        self.count = 0
        self.tried = asyncio.Event()

    async def __call__(self) -> None:
        self.count += 1
        self.tried.set()
        self.target._set_calls(self.outcomes.pop(0) if self.outcomes else self.target.calls_connected)

    async def next(self) -> None:
        self.tried.clear()
        await asyncio.wait_for(self.tried.wait(), 2)


@pytest.fixture
def pauses(monkeypatch: pytest.MonkeyPatch) -> list[float]:
    """The pauses asked for, none of them really waited: a drop still has to wake a long one."""
    asked: list[float] = []
    real = asyncio.wait_for

    async def wait_for(job: Any, timeout: float | None) -> Any:
        if timeout is None or timeout > 2:  # the watching pause: left long, so only a drop ends it
            return await real(job, timeout)
        asked.append(timeout)
        return await real(job, 0)

    monkeypatch.setattr(device_module.asyncio, "wait_for", wait_for)
    return asked


# ── the link ─────────────────────────────────────────────────────────────────


async def test_a_drop_is_tried_at_once_not_at_the_next_check() -> None:
    clock = Clock()
    target = phone(clock)
    tries = Tries(target, True, True)
    target._check_modem = tries  # type: ignore[method-assign]
    job = asyncio.create_task(target._calls_forever())
    try:
        await until(lambda: tries.count == 1)
        assert target.calls_connected
        clock.now += device_module.STABLE_SECONDS
        target._ofono_signal(went_down())  # nothing else will wake it for 30 s
        await tries.next()
        assert tries.count == 2
    finally:
        job.cancel()


async def test_failed_tries_wait_longer_and_longer(pauses: list[float], monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(device_module, "RETRY_PAUSES", (0, 0.5, 1, 2))
    target = phone()
    tries = Tries(target, False, False, False, False, False, True)
    target._check_modem = tries  # type: ignore[method-assign]
    job = asyncio.create_task(target._calls_forever())
    try:
        async with asyncio.timeout(2):
            while not target.calls_connected:
                await asyncio.sleep(0)
    finally:
        job.cancel()
    assert pauses == [0, 0.5, 1, 2, 2, 2]


async def test_a_link_that_does_not_hold_is_not_tried_at_once(pauses: list[float], monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(device_module, "RETRY_PAUSES", (0, 0.5, 1))
    clock = Clock()
    target = phone(clock)
    tries = Tries(target, True, True, True, True)
    target._check_modem = tries  # type: ignore[method-assign]
    job = asyncio.create_task(target._calls_forever())
    try:
        await until(lambda: tries.count == 1)
        clock.now += device_module.STABLE_SECONDS - 1
        target._ofono_signal(went_down())  # up for less than a minute: the phone is flapping
        await until(lambda: tries.count == 2)
        clock.now += device_module.STABLE_SECONDS - 1
        target._ofono_signal(went_down())
        await until(lambda: tries.count == 3)
        assert pauses == [0, 0.5, 1]
        clock.now += device_module.STABLE_SECONDS
        target._ofono_signal(went_down())  # it held this time: at once again
        await until(lambda: tries.count == 4)
        assert pauses == [0, 0.5, 1, 0]
    finally:
        job.cancel()


async def test_a_failed_check_of_a_connected_phone_counts_as_a_drop() -> None:
    target = phone()
    target.calls_connected = True
    target._set_calls(False)
    assert not target.calls_connected and target._check_now.is_set()


async def test_messages_try_again_when_the_phone_comes_back_during_a_failed_try(monkeypatch: pytest.MonkeyPatch) -> None:
    target = phone()
    opened: list[int] = []

    async def open_map() -> None:
        opened.append(len(opened))
        if len(opened) == 1:
            target._set_calls(True)  # the phone is back while this try is still failing
            raise DBusError("CreateSession: Unable to find service record")
        target._map = "/session"

    target._open_map = open_map  # type: ignore[method-assign]
    job = asyncio.create_task(target._messages_forever())
    try:
        async with asyncio.timeout(1):  # far less than the 30 s it would otherwise wait
            while not target._map:
                await asyncio.sleep(0)
    finally:
        job.cancel()
    assert len(opened) == 2


async def test_a_failed_messages_try_waits_when_the_phone_came_back_before_it() -> None:
    """Opening them again at once would make the phone drop the whole link."""
    target = phone()
    target._phone_back.set()
    opened = 0

    async def open_map() -> None:
        nonlocal opened
        opened += 1
        raise DBusError("CreateSession: Unable to find service record")

    target._open_map = open_map  # type: ignore[method-assign]
    job = asyncio.create_task(target._messages_forever())
    await asyncio.sleep(0.05)
    job.cancel()
    assert opened == 1


# ── the controller ───────────────────────────────────────────────────────────


class Bluez:
    """Records what the adapter is told to do; ``refuse`` fails that many of the next calls."""

    def __init__(self, monkeypatch: pytest.MonkeyPatch) -> None:
        self.powered: list[bool] = []
        self.refuse = 0
        self.disconnects = 0
        self.refuse_disconnect = False
        monkeypatch.setattr(device_module, "_call", self.call)
        monkeypatch.setattr(device_module.asyncio, "sleep", self.no_sleep)

    async def no_sleep(self, seconds: float) -> None:
        pass

    async def call(self, bus: Any, destination: str, path: str, interface: str, member: str,
                   signature: str = "", body: list[Any] | None = None, timeout: float = 0) -> list[Any]:
        if member == "Disconnect":
            assert (destination, path, interface) == ("org.bluez", f"{ADAPTER}/dev_02_00_5E_10_20_30", "org.bluez.Device1")
            self.disconnects += 1
            if self.refuse_disconnect:
                raise DBusError("Disconnect: org.bluez.Error.Failed")
            return []
        assert (destination, path, member) == ("org.bluez", ADAPTER, "Set") and body is not None
        assert body[:2] == ["org.bluez.Adapter1", "Powered"]
        if self.refuse:
            self.refuse -= 1
            raise DBusError("Set: org.bluez.Error.Failed")
        self.powered.append(body[2].value)
        return []


@pytest.fixture
def bluez(monkeypatch: pytest.MonkeyPatch) -> Bluez:
    return Bluez(monkeypatch)


def stuck_link(monkeypatch: pytest.MonkeyPatch, state: int | None = BEING_SET_UP) -> None:
    links = {ADDRESS: state} if state is not None else {}
    monkeypatch.setattr(device_module, "links", lambda adapter: links)


async def wait_out_stuck(target: DbusPhone, clock: Clock) -> None:
    await target._check_adapter()
    clock.now += device_module.STUCK_SECONDS
    await target._check_adapter()


async def test_a_link_stuck_being_set_up_gets_the_adapter_switched_off_and_on(bluez: Bluez, monkeypatch: pytest.MonkeyPatch) -> None:
    clock = Clock()
    target = phone(clock)
    target._system = object()  # type: ignore[assignment]
    stuck_link(monkeypatch)
    await target._check_adapter()
    clock.now += device_module.STUCK_SECONDS - 1
    await target._check_adapter()
    assert bluez.powered == []  # not for long enough yet
    clock.now += 1
    target._retries = 3
    await target._check_adapter()
    assert bluez.powered == [False, True]
    assert target._retries == 0 and target._check_now.is_set()  # and the phone is tried at once


@pytest.mark.parametrize("state", [None, hci.CONNECTED])
async def test_a_link_that_is_gone_or_up_is_not_stuck(bluez: Bluez, monkeypatch: pytest.MonkeyPatch, state: int | None) -> None:
    clock = Clock()
    target = phone(clock)
    target._system = object()  # type: ignore[assignment]
    stuck_link(monkeypatch, state)
    await wait_out_stuck(target, clock)
    assert bluez.powered == []


async def test_a_page_that_ends_starts_the_count_over(bluez: Bluez, monkeypatch: pytest.MonkeyPatch) -> None:
    """A phone out of reach: each try is a link being set up for a few seconds, gone again by the next look."""
    clock = Clock()
    target = phone(clock)
    target._system = object()  # type: ignore[assignment]
    for _ in range(5):
        stuck_link(monkeypatch)
        await target._check_adapter()
        clock.now += device_module.STUCK_SECONDS / 2
        stuck_link(monkeypatch, None)
        await target._check_adapter()
        clock.now += device_module.STUCK_SECONDS / 2
    assert bluez.powered == []


async def test_a_phone_being_paired_keeps_the_adapter(bluez: Bluez, monkeypatch: pytest.MonkeyPatch) -> None:
    clock = Clock()
    target = phone(clock)
    target._system = object()  # type: ignore[assignment]
    target.keep_adapter = lambda: True
    stuck_link(monkeypatch)
    await wait_out_stuck(target, clock)
    assert bluez.powered == []


async def test_a_reset_that_does_not_help_is_repeated_less_and_less(bluez: Bluez, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(device_module, "RESET_PAUSES", (100, 200))
    clock = Clock()
    target = phone(clock)
    target._system = object()  # type: ignore[assignment]
    stuck_link(monkeypatch)

    started = clock.now
    resets = []
    while clock.now - started < 600:
        before = len(bluez.powered)
        await target._check_adapter()
        if len(bluez.powered) > before:
            resets.append(clock.now - started)
        clock.now += 10
    assert resets == [60, 160, 360, 560]  # 100 s after the first, then 200 s each: no more often than the longest


async def test_a_link_that_held_forgets_the_resets(bluez: Bluez, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(device_module, "RESET_PAUSES", (10_000,))
    clock = Clock()
    target = phone(clock)
    target._system = object()  # type: ignore[assignment]
    stuck_link(monkeypatch)
    await wait_out_stuck(target, clock)
    assert bluez.powered.count(False) == 1

    target._set_calls(True)
    clock.now += device_module.STABLE_SECONDS
    stuck_link(monkeypatch, hci.CONNECTED)
    await target._check_adapter()
    target._set_calls(False)
    stuck_link(monkeypatch)
    await wait_out_stuck(target, clock)
    assert bluez.powered.count(False) == 2


async def test_switching_off_is_tried_again(bluez: Bluez, monkeypatch: pytest.MonkeyPatch) -> None:
    clock = Clock()
    target = phone(clock)
    target._system = object()  # type: ignore[assignment]
    stuck_link(monkeypatch)
    bluez.refuse = 1  # the kernel can give up the stuck link and still say the power-off failed
    await wait_out_stuck(target, clock)
    assert bluez.powered == [False, True]


async def test_it_is_switched_on_even_if_it_never_went_off(bluez: Bluez, monkeypatch: pytest.MonkeyPatch) -> None:
    clock = Clock()
    target = phone(clock)
    target._system = object()  # type: ignore[assignment]
    stuck_link(monkeypatch)
    bluez.refuse = device_module.POWER_OFF_TRIES
    await wait_out_stuck(target, clock)
    assert bluez.powered == [True]
    assert not target._switched_off


async def test_an_adapter_left_off_is_switched_on_at_the_next_look(bluez: Bluez, monkeypatch: pytest.MonkeyPatch) -> None:
    clock = Clock()
    target = phone(clock)
    target._system = object()  # type: ignore[assignment]
    stuck_link(monkeypatch)
    await target._check_adapter()
    clock.now += device_module.STUCK_SECONDS

    real = bluez.call
    calls = 0

    async def refuses_the_power_on(*args: Any, **kwargs: Any) -> list[Any]:
        nonlocal calls
        calls += 1
        if calls == 2:
            raise DBusError("Set: org.bluez.Error.Busy")
        return await real(*args, **kwargs)

    monkeypatch.setattr(device_module, "_call", refuses_the_power_on)
    await target._check_adapter()
    assert bluez.powered == [False]  # left off: everything else on this adapter is waiting

    stuck_link(monkeypatch, None)  # with the adapter off there is no link to look at
    await target._check_adapter()
    assert bluez.powered == [False, True]


# ── the battery ──────────────────────────────────────────────────────────────


class Ofono:
    """A phone connected for calls, whose hands-free side says what ``battery`` holds."""

    def __init__(self, monkeypatch: pytest.MonkeyPatch) -> None:
        self.battery: Any = 4
        self.online = True
        monkeypatch.setattr(device_module, "_call", self.call)

    async def call(self, bus: Any, destination: str, path: str, interface: str, member: str,
                   signature: str = "", body: list[Any] | None = None, timeout: float = 0) -> list[Any]:
        if member == "GetModems":
            return [[(MODEM, {"Type": Variant("s", "hfp"), "Name": Variant("s", "MobileLine"), "Powered": Variant("b", True),
                              "Online": Variant("b", self.online), "Interfaces": Variant("as", ["org.ofono.VoiceCallManager"])})]]
        assert interface == "org.ofono.Handsfree" and member == "GetProperties"
        if isinstance(self.battery, Exception):
            raise self.battery
        return [{} if self.battery is None else {"BatteryChargeLevel": Variant("y", self.battery)}]


async def test_the_battery_is_read_along_with_the_link(monkeypatch: pytest.MonkeyPatch) -> None:
    ofono = Ofono(monkeypatch)
    target = phone()
    target._system = object()  # type: ignore[assignment]
    await target._check_modem()
    assert target.calls_connected and target.battery == 4
    ofono.battery = 1
    await target._check_modem()
    assert target.battery == 1


@pytest.mark.parametrize("failure", [DBusError("GetProperties: org.ofono.Error.NotAvailable"), TimeoutError()])
async def test_a_battery_that_cannot_be_read_does_not_drop_the_link(monkeypatch: pytest.MonkeyPatch, failure: Exception) -> None:
    ofono = Ofono(monkeypatch)
    target = phone()
    target._system = object()  # type: ignore[assignment]
    await target._check_modem()
    ofono.battery = failure
    await target._check_modem()
    assert target.calls_connected and target.battery == 4  # the last known level stands


async def test_a_phone_that_does_not_say_has_no_level(monkeypatch: pytest.MonkeyPatch) -> None:
    ofono = Ofono(monkeypatch)
    ofono.battery = None
    target = phone()
    target._system = object()  # type: ignore[assignment]
    await target._check_modem()
    assert target.calls_connected and target.battery is None


# ── reconnecting, when someone asks ──────────────────────────────────────────


def connected_phone(clock: Clock | None = None) -> DbusPhone:
    target = phone(clock)
    target._system = object()  # type: ignore[assignment]
    target.calls_connected = target.messages_connected = True
    target._map = "/session"
    return target


async def reconnected(target: DbusPhone) -> None:
    target.reconnect()
    assert target._reconnect_job is not None
    await target._reconnect_job


async def test_a_reconnect_drops_a_link_that_is_up_and_leaves_the_adapter_alone(bluez: Bluez, monkeypatch: pytest.MonkeyPatch) -> None:
    target = connected_phone()
    stuck_link(monkeypatch, hci.CONNECTED)
    target._retries, target._map_failures = 3, 3
    await reconnected(target)
    assert bluez.disconnects == 1 and bluez.powered == []
    assert not target.calls_connected and not target.messages_connected and target._map == ""
    assert target._retries == 0 and target._map_failures == 0 and target._check_now.is_set()


@pytest.mark.parametrize("state", [None, BEING_SET_UP])
async def test_a_reconnect_with_no_link_up_switches_the_adapter_off_and_on(bluez: Bluez, monkeypatch: pytest.MonkeyPatch, state: int | None) -> None:
    target = connected_phone()
    stuck_link(monkeypatch, state)
    await reconnected(target)
    assert bluez.disconnects == 0 and bluez.powered == [False, True]


async def test_a_link_that_will_not_drop_gets_the_adapter_switched_off_and_on(bluez: Bluez, monkeypatch: pytest.MonkeyPatch) -> None:
    target = connected_phone()
    stuck_link(monkeypatch, hci.CONNECTED)
    bluez.refuse_disconnect = True
    await reconnected(target)
    assert bluez.disconnects == 1 and bluez.powered == [False, True]


async def test_a_reconnect_never_cuts_a_call_or_a_pairing(bluez: Bluez, monkeypatch: pytest.MonkeyPatch) -> None:
    target = connected_phone()
    stuck_link(monkeypatch, hci.CONNECTED)
    target._calls_ended["/call"] = asyncio.Event()
    with pytest.raises(ValueError, match="a call is on the phone"):
        target.reconnect()
    target._calls_ended.clear()
    target.keep_adapter = lambda: True
    with pytest.raises(ValueError, match="being paired"):
        target.reconnect()
    assert bluez.disconnects == 0 and bluez.powered == [] and not target.reconnecting


async def test_a_reconnect_needs_a_phone_the_bluetooth_knows() -> None:
    target = phone()
    target._modem = ""
    with pytest.raises(ValueError, match="does not know the phone"):
        target.reconnect()


async def test_reconnecting_lasts_until_the_phone_is_back_and_is_not_started_twice(bluez: Bluez, monkeypatch: pytest.MonkeyPatch) -> None:
    target = connected_phone()
    stuck_link(monkeypatch, hci.CONNECTED)
    assert not target.reconnecting
    target.reconnect()
    assert target.reconnecting  # nothing has been dropped yet, and it shows already
    with pytest.raises(ValueError, match="already"):
        target.reconnect()
    assert target._reconnect_job is not None
    await target._reconnect_job
    assert target.reconnecting and bluez.disconnects == 1
    target.calls_connected = True
    assert target.reconnecting  # the messages are not back yet
    target.messages_connected = True
    assert not target.reconnecting


async def test_reconnecting_ends_when_the_phone_has_had_its_time(bluez: Bluez, monkeypatch: pytest.MonkeyPatch) -> None:
    clock = Clock()
    target = connected_phone(clock)
    stuck_link(monkeypatch, hci.CONNECTED)
    await reconnected(target)
    clock.now += device_module.RECONNECT_SECONDS - 1
    assert target.reconnecting
    clock.now += 1
    assert not target.reconnecting
    await reconnected(target)  # and it can be asked for again
    assert bluez.disconnects == 2


async def test_messages_in_their_longest_pause_are_tried_at_once_after_a_reconnect(monkeypatch: pytest.MonkeyPatch) -> None:
    async def no_call(*args: Any, **kwargs: Any) -> list[Any]:
        return []

    monkeypatch.setattr(device_module, "_call", no_call)
    stuck_link(monkeypatch, hci.CONNECTED)
    target = connected_phone()
    target.messages_connected, target._map = False, ""
    target._map_failures = len(device_module.MAP_PAUSES)
    opened = 0

    async def open_map() -> None:
        nonlocal opened
        opened += 1
        if opened == 1:
            raise DBusError("CreateSession: OBEX Connect failed with 0x43")
        target._map = "/session"

    target._open_map = open_map  # type: ignore[method-assign]
    job = asyncio.create_task(target._messages_forever())
    try:
        await until(lambda: opened == 1)
        await reconnected(target)
        target._set_calls(True)  # the phone is back
        await until(lambda: opened == 2)
    finally:
        job.cancel()
    assert target._map_failures == 0


# ── the kernel's answer ──────────────────────────────────────────────────────


def _link(address: str, kind: int, state: int, handle: int = 65535) -> bytes:
    raw = bytes(reversed(bytes.fromhex(address.replace(":", ""))))
    return struct.pack("<H6sBBHI", handle, raw, kind, 1, state, 0)


def test_the_kernels_list_of_links_is_read() -> None:
    answer = struct.pack("<HH", 0, 3) + _link(ADDRESS, hci.ACL_LINK, BEING_SET_UP) \
        + _link("AA:BB:CC:DD:EE:FF", 0, hci.CONNECTED) + _link("11:22:33:44:55:66", hci.ACL_LINK, hci.CONNECTED, 12)
    assert hci.parse_links(answer + bytes(16)) == {ADDRESS: BEING_SET_UP, "11:22:33:44:55:66": hci.CONNECTED}


def test_an_empty_list_is_no_links() -> None:
    assert hci.parse_links(struct.pack("<HH", 0, 0) + bytes(64)) == {}


# ── calls made here ──────────────────────────────────────────────────────────


def call_signal(member: str, *body: Any) -> Message:
    signature = {"CallAdded": "oa{sv}", "CallRemoved": "o"}[member]
    return Message.new_signal(MODEM, "org.ofono.VoiceCallManager", member, signature, list(body))


async def test_a_dialled_call_is_followed_until_it_is_answered_and_over(monkeypatch: pytest.MonkeyPatch) -> None:
    target = phone()
    target._system = object()  # type: ignore[assignment]
    target.calls_connected = True
    rung: list[Any] = []
    target.on_call = rung.append
    path = MODEM + "/voicecall01"
    asked: list[tuple[str, str, list[Any]]] = []

    async def call(bus: Any, destination: str, at: str, interface: str, member: str,
                   signature: str = "", body: list[Any] | None = None, timeout: float = 0) -> list[Any]:
        asked.append((at, member, list(body or [])))
        target._ofono_signal(call_signal("CallAdded", path, {"State": Variant("s", "dialing")}))  # before the answer
        return [path]

    monkeypatch.setattr(device_module, "_call", call)
    assert await target.dial("+447700900123") == path
    assert asked == [(MODEM, "Dial", ["+447700900123", ""])] and not rung  # followed, not forwarded
    assert target.in_call and not target.ended(path).is_set() and not target.active(path).is_set()
    with pytest.raises(ValueError, match="a call is on the phone already"):
        await target.dial("+447700900456")

    target._ofono_signal(Message.new_signal(path, "org.ofono.VoiceCall", "PropertyChanged", "sv", ["State", Variant("s", "alerting")]))
    assert not target.active(path).is_set()
    target._ofono_signal(Message.new_signal(path, "org.ofono.VoiceCall", "PropertyChanged", "sv", ["State", Variant("s", "active")]))
    assert target.active(path).is_set()
    ended = target.ended(path)
    target._ofono_signal(call_signal("CallRemoved", path))
    assert ended.is_set() and not target.in_call


async def test_a_call_over_before_oFono_answers_the_dial_is_over(monkeypatch: pytest.MonkeyPatch) -> None:
    target = phone()
    target._system = object()  # type: ignore[assignment]
    target.calls_connected = True
    path = MODEM + "/voicecall01"
    target._gone.add(path)  # an earlier call of the same object: forgotten when a dial begins

    async def call(*args: Any, **kwargs: Any) -> list[Any]:
        target._ofono_signal(call_signal("CallAdded", path, {"State": Variant("s", "dialing")}))
        target._ofono_signal(call_signal("CallRemoved", path))  # refused by the network at once
        return [path]

    monkeypatch.setattr(device_module, "_call", call)
    assert await target.dial("112") == path
    assert target.ended(path).is_set() and not target.in_call


async def test_a_phone_not_connected_for_calls_dials_nothing() -> None:
    target = phone()
    with pytest.raises(ValueError, match="not connected for calls"):
        await target.dial("+447700900123")
