# mypy: ignore-errors
"""Objects the service puts on the system bus for BlueZ to call (dbus-fast reads their D-Bus signatures from
the annotations, which are D-Bus type codes, not Python types — hence no type checking here).

``PairingAgent`` is the agent BlueZ asks while a phone pairs: it hands the code to the page and answers
with what the person decided there (taps/phone/pairing.py). ``AudioAgent`` is what oFono hands a call's audio
link to (taps/phone/device.py)."""

from dbus_fast import DBusError
from dbus_fast.service import ServiceInterface, method

REJECTED = "org.bluez.Error.Rejected"


class PairingAgent(ServiceInterface):
    def __init__(self, pairing) -> None:
        super().__init__("org.bluez.Agent1")
        self.pairing = pairing

    async def _decide(self, device: str, passkey) -> None:
        if not await self.pairing.confirm(device, passkey):
            raise DBusError(REJECTED, "not confirmed on the page")

    @method()
    async def RequestConfirmation(self, device: "o", passkey: "u"):  # noqa: N802 — BlueZ's names
        await self._decide(device, f"{passkey:06d}")

    @method()
    async def RequestAuthorization(self, device: "o"):  # noqa: N802
        await self._decide(device, None)

    @method()
    def AuthorizeService(self, device: "o", uuid: "s"):  # noqa: N802
        if not self.pairing.allowed(device):
            raise DBusError(REJECTED, "not the phone being paired")

    @method()
    def RequestPinCode(self, device: "o") -> "s":  # noqa: N802
        raise DBusError(REJECTED, "phones pair with a code to compare")

    @method()
    def RequestPasskey(self, device: "o") -> "u":  # noqa: N802
        raise DBusError(REJECTED, "phones pair with a code to compare")

    @method()
    def DisplayPasskey(self, device: "o", passkey: "u", entered: "q"):  # noqa: N802
        return None

    @method()
    def DisplayPinCode(self, device: "o", pincode: "s"):  # noqa: N802
        return None

    @method()
    def Cancel(self):  # noqa: N802
        self.pairing.cancelled()

    @method()
    def Release(self):  # noqa: N802
        return None


class AudioAgent(ServiceInterface):
    def __init__(self, device) -> None:
        super().__init__("org.ofono.HandsfreeAudioAgent")
        self.device = device

    @method()
    def NewConnection(self, card: "o", fd: "h", codec: "y"):  # noqa: N802 — oFono's names
        self.device.sco_offered(fd, codec)

    @method()
    def Release(self):  # noqa: N802
        return None
