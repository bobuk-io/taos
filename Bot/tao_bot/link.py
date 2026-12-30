"""``python -m tao_bot.link "<taos://link-device…>" --state-file PATH``: a bot takes an account from
a person's device by account transfer v2 (docs/protocol.md "Account transfer v2"). It joins the
rendezvous, prints the six-digit code to confirm on the other device, waits, and writes the account's
keys to a new state file, which the bot then starts with (its first start joins the account under its
own device id and request key)."""

from __future__ import annotations

import argparse
import asyncio
import sys
import uuid
from pathlib import Path

from .app import write_state
from .transfer_v2 import TransferFailed, link_device


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="python -m tao_bot.link", description=__doc__)
    parser.add_argument("link", help="the taos://link-device link the other device shows")
    parser.add_argument("--state-file", required=True, help="where to write the bot's keys (must not exist)")
    parser.add_argument("--label", default="TaoS bot", help="this device's name, shown on the other device")
    parser.add_argument("--device-id", default=None, help="this device's id (a new one by default)")
    args = parser.parse_args(argv)
    if Path(args.state_file).exists():
        print(f"{args.state_file} exists: a bot's keys live there; choose another path", file=sys.stderr)
        return 2
    try:
        payload = asyncio.run(link_device(args.link, label=args.label))
    except (TransferFailed, ValueError) as error:
        print(f"Transfer failed: {error}", file=sys.stderr)
        return 1
    if payload.keys.key_generation > 0:
        # A bot's state file names the account by its signing key, which a reissued account's is not.
        print("Transfer failed: a bot cannot hold an account that reissued its keys yet", file=sys.stderr)
        return 1
    device_id = args.device_id or str(uuid.uuid4())
    write_state(args.state_file, payload.keys, device_id, args.label, None, set())
    print(f"TAO_BOT_ACCOUNT_ID={payload.account_id}", flush=True)
    print(f"TAO_BOT_SERVER_URL={payload.server_url}", flush=True)
    print(f"TAO_BOT_STATE_FILE={args.state_file}", flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
