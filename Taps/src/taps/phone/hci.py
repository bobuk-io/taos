"""What the kernel knows about an adapter's links: the question `hcitool con` asks, open to any user. BlueZ's
D-Bus side cannot tell a link stuck being set up from no link at all."""

from __future__ import annotations

import fcntl
import socket
import struct

AF_BLUETOOTH = 31
BTPROTO_HCI = 1
HCIGETCONNLIST = 0x800448D4  # _IOR('H', 212, int)
ACL_LINK = 1
CONNECTED = 1  # the kernel's BT_CONNECTED
_MOST = 16
_HEADER = struct.Struct("<HH")  # the adapter's number, how many links
_LINK = struct.Struct("<H6sBBHI")  # handle, address (last byte first), kind, outgoing, state, link mode


def parse_links(answer: bytes) -> dict[str, int]:
    """Address → the kernel's state of each classic (ACL) link in a HCIGETCONNLIST answer."""
    _, count = _HEADER.unpack_from(answer)
    found = {}
    for index in range(count):
        _, address, kind, _, state, _ = _LINK.unpack_from(answer, _HEADER.size + index * _LINK.size)
        if kind == ACL_LINK:
            found[":".join(f"{byte:02X}" for byte in reversed(address))] = state
    return found


def links(adapter: int) -> dict[str, int]:
    """The classic links of adapter ``hci<adapter>``. OSError when it cannot be asked."""
    request = bytearray(_HEADER.pack(adapter, _MOST)) + bytearray(_MOST * _LINK.size)
    with socket.socket(AF_BLUETOOTH, socket.SOCK_RAW, BTPROTO_HCI) as asked:
        fcntl.ioctl(asked.fileno(), HCIGETCONNLIST, request, True)
    return parse_links(bytes(request))
