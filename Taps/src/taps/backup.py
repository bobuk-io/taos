"""Backing the service up and putting it back: the config and the data directory, as one tar.gz.

A controller fetches it through the API (``GET /api/backup``, docs/api.md), so a service behind NAT is backed
up over its link; ``taps backup`` writes the same archive on the machine, and ``taps restore`` puts one back.
The archive holds

- ``config/config.toml``: the config file (taps/config.py);
- ``state/<path>``: every file in the data directory but the Telegram session (``telegram/tdlib``,
  ``telegram/files``: signing in again is cheap, and the session is the whole account), the recordings
  (sealed audio, waiting a day for someone to keep it), temporary files, the lock, and what restores moved
  aside.

What is sealed stays sealed in it (the vault, the log), so it is made while the service is locked as well;
the page's token, the webhooks' tokens and the controller's token are in it as they are on disk. Each file
is read once: the state files are replaced whole, and a log line being appended is left for the next backup.

A backup is put back only while no service runs: ``taps serve`` holds the data directory's lock for as long
as it runs, and restoring takes that lock too — and makes sure nothing answers on the config's listen
address, which an older taps without the lock would.
Every file it replaces is moved first into ``<data dir>/.before-restore-<time>/``, under its name in the
archive. Files the backup does not have are left as they are.
"""

from __future__ import annotations

import base64
import hashlib
import io
import json
import os
import shutil
import socket
import stat
import tarfile
import tomllib
import zlib
from datetime import UTC, datetime
from pathlib import Path, PurePosixPath
from typing import Any

from taps.common import LOCK_FILE, lock_data_dir
from taps.config import parse
from taps.link import VERSION

FORMAT = 1
# A backup travels over the link as one message, a third bigger in base64: 2 MB of archive is 2.7 MB there,
# well under the 4 MB a controller has to take in one message. It is some 20 KB in practice.
MAX_ARCHIVE = 2 * 1024 * 1024
MAX_UNPACKED = 64 * 1024 * 1024  # more than this is not a backup the service made
CONFIG = "config/config.toml"
STATE = "state"
LEFT_OUT = ("telegram/tdlib", "telegram/files", "recordings")
BEFORE_RESTORE = ".before-restore-"


class TooBig(Exception):
    """The archive is more than one message over the link carries."""


class Refused(Exception):
    """Nothing was put back: not a backup, or a service has the data directory. Says which."""


# ── making one ───────────────────────────────────────────────────────────────


def _left_out_folder(path: PurePosixPath) -> bool:
    return path.as_posix() in LEFT_OUT or (len(path.parts) == 1 and path.name.startswith(BEFORE_RESTORE))


def kept(path: PurePosixPath) -> bool:
    """Whether a file in the data directory, by its path there, goes into a backup."""
    if any(_left_out_folder(PurePosixPath(*path.parts[:n])) for n in range(1, len(path.parts))):
        return False
    return path.as_posix() != LOCK_FILE and not path.name.endswith(".tmp")


def _read(path: Path, follow: bool = False) -> tuple[bytes, float] | None:
    """A regular file's bytes and when it changed; None for anything else (a link too, unless ``follow``), or for
    a file gone meanwhile."""
    try:
        found = path.stat() if follow else path.lstat()
        if not stat.S_ISREG(found.st_mode):
            return None
        data = path.read_bytes()
    except FileNotFoundError:
        return None
    if path.suffix == ".jsonl" and not data.endswith(b"\n"):
        data = data[: data.rfind(b"\n") + 1]  # a line half appended
    return data, found.st_mtime


def collect(config_file: Path, data_dir: Path) -> list[tuple[str, bytes, float]]:
    """What goes into a backup, by its name in the archive: the config first, then the data directory's files."""
    found: list[tuple[str, bytes, float]] = []
    if (config := _read(config_file, follow=True)) is not None:
        found.append((CONFIG, *config))
    state: list[tuple[str, bytes, float]] = []
    for root, folders, names in os.walk(data_dir):
        here = PurePosixPath(Path(root).relative_to(data_dir).as_posix())
        folders[:] = [folder for folder in folders if not _left_out_folder(here / folder)]
        for name in names:
            if kept(here / name) and (file := _read(Path(root) / name)) is not None:
                state.append((f"{STATE}/{(here / name).as_posix()}", *file))
    return found + sorted(state)


def build(config_file: Path, data_dir: Path) -> tuple[bytes, list[dict[str, Any]]]:
    """The tar.gz, and what is in it: ``[{"path", "bytes"}]``."""
    files = collect(config_file, data_dir)
    out = io.BytesIO()
    with tarfile.open(fileobj=out, mode="w:gz") as tar:
        for name, data, changed in files:
            info = tarfile.TarInfo(name)
            info.size, info.mtime, info.mode = len(data), int(changed), 0o600
            tar.addfile(info, io.BytesIO(data))
    return out.getvalue(), [{"path": name, "bytes": len(data)} for name, data, _ in files]


def export(config_file: Path, data_dir: Path) -> dict[str, Any]:
    """What ``GET /api/backup`` answers; TooBig when the archive is more than ``MAX_ARCHIVE``."""
    archive, files = build(config_file, data_dir)
    if len(archive) > MAX_ARCHIVE:
        raise TooBig(f"the backup is {len(archive) // 1024} KB, more than the {MAX_ARCHIVE // 1024} KB one answer "
                     "over the link may carry; taps backup on the machine itself has no such limit")
    return {"format": FORMAT, "version": VERSION, "created_at": datetime.now(UTC).isoformat(timespec="seconds"),
            "files": files, "sha256": hashlib.sha256(archive).hexdigest(),
            "archive": base64.b64encode(archive).decode()}


def write_private(path: Path, content: bytes) -> None:
    """Write a file whole, readable by its owner only from its first byte."""
    tmp = path.with_name(path.name + ".tmp")
    with os.fdopen(os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "wb") as handle:
        handle.write(content)
    tmp.chmod(0o600)
    tmp.replace(path)


# ── putting one back ─────────────────────────────────────────────────────────


def _archive_of(answer_text: bytes) -> bytes:
    """The tar.gz in what ``GET /api/backup`` answered, checked against its hash."""
    try:
        answer = json.loads(answer_text)
        archive = base64.b64decode(answer["archive"], validate=True)
    except (ValueError, KeyError, TypeError):
        raise Refused("not a taps backup: JSON, but not what GET /api/backup answers") from None
    if answer.get("format") != FORMAT:
        raise Refused(f"the backup is of format {answer.get('format')!r}, and this taps knows only format {FORMAT}")
    if hashlib.sha256(archive).hexdigest() != answer.get("sha256"):
        raise Refused("the backup's archive does not match its sha256: it is damaged")
    return archive


def _name(member: tarfile.TarInfo) -> str:
    path = PurePosixPath(member.name)
    if path.is_absolute() or ".." in path.parts or not member.isfile():
        raise Refused(f"{member.name!r} in the archive is not a file a backup holds")
    if path.as_posix() == CONFIG:
        return CONFIG
    if len(path.parts) < 2 or path.parts[0] != STATE or not kept(PurePosixPath(*path.parts[1:])):
        raise Refused(f"{member.name!r} in the archive is not a file a backup holds")
    return path.as_posix()


def unpack(data: bytes) -> list[tuple[str, bytes]]:
    """The files in a backup — the tar.gz, or the JSON ``GET /api/backup`` answers — by their names in the
    archive; Refused when it is not a backup the service makes, or its config would not start it."""
    if data.lstrip()[:1] == b"{":
        data = _archive_of(data)
    files: list[tuple[str, bytes]] = []
    try:
        with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as tar:
            total = 0
            for member in tar.getmembers():
                name = _name(member)
                total += member.size
                if total > MAX_UNPACKED:
                    raise Refused(f"the archive unpacks to more than {MAX_UNPACKED // 2**20} MB: not a taps backup")
                handle = tar.extractfile(member)
                assert handle is not None  # a regular file has its contents
                files.append((name, handle.read()))
    except (tarfile.TarError, OSError, EOFError, zlib.error) as exc:
        raise Refused(f"not a taps backup (a tar.gz): {exc}") from None
    names = [name for name, _ in files]
    if not files:
        raise Refused("the backup is empty")
    if len(set(names)) != len(names):
        raise Refused("the archive holds a file twice: not a taps backup")
    for name, content in files:
        if name == CONFIG:
            try:
                parse(tomllib.loads(content.decode()), Path("."))
            except ValueError as exc:  # TOMLDecodeError and UnicodeDecodeError are ValueErrors as well
                raise Refused(f"the backup's config would not start the service: {exc}") from None
    return files


def _answering(config_file: Path) -> str:
    """The listen address in the config, when something answers there; "" when nothing does."""
    try:
        found = parse(tomllib.loads(config_file.read_text()), Path("."))
    except (OSError, ValueError):
        return ""  # no config, or one no service could start with
    host = found.host.strip("[]")
    host = {"": "127.0.0.1", "0.0.0.0": "127.0.0.1", "::": "::1"}.get(host, host)
    try:
        with socket.create_connection((host, found.port), timeout=1):
            return f"{found.host}:{found.port}"
    except OSError:
        return ""


def _folder(path: Path) -> None:
    """Make a folder, and any above it that is missing, each readable by its owner only."""
    if not path.exists():
        _folder(path.parent)
        path.mkdir(mode=0o700)


def restore(data: bytes, config_file: Path, data_dir: Path, now: datetime | None = None) -> tuple[list[str], Path | None]:
    """Put a backup back: the names put back, and the folder what they replaced was moved into (None when they
    replaced nothing). Refused, with nothing changed, when it is not a backup or the service is running."""
    files = unpack(data)
    held = lock_data_dir(data_dir)
    if held is None:
        raise Refused(f"taps serve is running (it holds {data_dir / LOCK_FILE}): stop it first")
    with held:
        if address := _answering(config_file):
            raise Refused(f"something answers on {address}, where the service listens: stop the service first")
        stamp = (now or datetime.now(UTC)).astimezone(UTC).strftime("%Y%m%dT%H%M%SZ")
        aside, tries = data_dir / f"{BEFORE_RESTORE}{stamp}", 1
        while aside.exists():
            aside, tries = data_dir / f"{BEFORE_RESTORE}{stamp}-{tries}", tries + 1
        moved = False
        for name, content in files:
            target = config_file if name == CONFIG else data_dir / name.removeprefix(f"{STATE}/")
            if target.exists() or target.is_symlink():
                _folder((aside / name).parent)
                shutil.move(target, aside / name)
                moved = True
            _folder(target.parent)
            write_private(target, content)
    return [name for name, _ in files], aside if moved else None
