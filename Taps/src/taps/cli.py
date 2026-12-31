"""taps: hand on what reaches a Telegram account and a phone, by rules edited on its own page or by a controller.

    taps serve           the page, its API and the configured taps, until stopped
    taps token           print a new random token for the config
    taps backup [FILE]   the config and the data directory as a tar.gz, to FILE or the standard output
    taps restore FILE    put a backup back while the service is stopped (FILE: the tar.gz, the JSON
                         GET /api/backup answers, or - for the standard input)

Settings: ~/.config/taps/config.toml (see the README).
"""

from __future__ import annotations

import argparse
import asyncio
import logging
import secrets
import sys
from pathlib import Path


def _backup(file: str | None) -> None:
    from taps import backup, config

    if file is None and sys.stdout.isatty():
        sys.exit("A backup is a tar.gz: name a file for it, or send it into a pipe.")
    archive, files = backup.build(config.config_path(), config.data_path())
    if not any(found["path"] == backup.CONFIG for found in files):
        print(f"No config at {config.config_path()}: the backup holds the data directory only.", file=sys.stderr)
    if file is None:
        sys.stdout.buffer.write(archive)
    else:
        backup.write_private(Path(file), archive)
    print(f"Backed up {len(files)} files ({len(archive)} bytes of tar.gz){f' to {file}' if file else ''}.", file=sys.stderr)


def _restore(file: str) -> None:
    from taps import backup, config

    try:
        data = sys.stdin.buffer.read() if file == "-" else Path(file).read_bytes()
    except OSError as exc:
        sys.exit(f"Cannot read {file}: {exc.strerror or exc}.")
    try:
        names, aside = backup.restore(data, config.config_path(), config.data_path())
    except backup.Refused as exc:
        sys.exit(f"Nothing was restored: {exc}.")
    print(f"Restored {len(names)} files: {', '.join(names)}.")
    if aside is not None:
        print(f"What they replaced is in {aside}.")
    print("Start the service (systemctl --user start taps) and type the passphrase the backup was made under on the "
          "page; sign Telegram in again there if this machine has no session.")


def main() -> None:
    parser = argparse.ArgumentParser(prog="taps", description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("serve")
    commands.add_parser("token")
    commands.add_parser("backup").add_argument("file", nargs="?", help="where to write it; the standard output when left out")
    commands.add_parser("restore").add_argument("file", help="the tar.gz, the JSON GET /api/backup answers, or - for the standard input")
    args = parser.parse_args()
    if args.command == "token":
        print(secrets.token_urlsafe(32))
        return
    if args.command == "backup":
        _backup(args.file)
        return
    if args.command == "restore":
        _restore(args.file)
        return
    from taps import config
    from taps.service import serve

    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s: %(message)s")
    logging.getLogger("httpx").setLevel(logging.WARNING)
    asyncio.run(serve(config.load()))


if __name__ == "__main__":
    main()
