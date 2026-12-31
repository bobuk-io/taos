"""Backups: what goes into one and what is left out, the API that hands it to a controller (over the link
too, and while the service is locked), the size a link can carry, and putting one back — only while the
service is stopped, moving aside what it replaces."""

from __future__ import annotations

import asyncio
import base64
import hashlib
import io
import json
import os
import socket
import sys
import tarfile
from datetime import UTC, datetime
from pathlib import Path
from typing import Any

import pytest
import pytest_asyncio
from aiohttp import web as aioweb
from aiohttp.test_utils import TestClient, TestServer

from taps import backup, cli, config, web
from taps import service as service_module
from taps.common import lock_data_dir
from taps.link import VERSION

TOKEN = "t" * 32
BEARER = {"Authorization": f"Bearer {TOKEN}"}
CONFIG_TEXT = f'[web]\nlisten = "127.0.0.1:1"\ntoken = "{TOKEN}"\n'
STATE = {
    "rules.json": b'{"rules": []}',
    "settings.json": b'{"link": {"url": "wss://controller.example.org/api/taps/link", "token": "cccccccccccccccc"}}',
    "vault.json": b'{"version": 1}',
    "delivered.json": b'{"a1b2c3": 7}',
    "journal.jsonl": b'{"at": 1, "box": "x"}\n{"at": 2, "box": "y"}\n',
    "phone/state.json": b'{"seen": {}}',
    "telegram/state.json": b'{"rules": {}}',
    "telegram/salt": b"0123456789abcdef",
}
LEFT_OUT = {
    "telegram/tdlib/db.sqlite": b"the session",
    "telegram/files/photo.jpg": b"a photo",
    "recordings/abc.json": b'{"id": "abc"}',
    "recordings/abc.caller.sealed": b"sealed audio",
    "rules.tmp": b'{"rules": [half',
    "telegram/state.tmp": b"{",
    "serve.lock": b"",
    ".before-restore-20260101T000000Z/state/rules.json": b"an older restore's",
}
OLDER_RESTORE = ".before-restore-20260101T000000Z"


def write(root: Path, files: dict[str, bytes]) -> None:
    for name, content in files.items():
        (root / name).parent.mkdir(parents=True, exist_ok=True)
        (root / name).write_bytes(content)


@pytest.fixture
def home(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> tuple[Path, Path]:
    """A config and a data directory, as ``taps serve`` would leave them; TAPS_CONFIG and TAPS_DATA point there."""
    config_file, data_dir = tmp_path / "config" / "config.toml", tmp_path / "data"
    config_file.parent.mkdir()
    config_file.write_text(CONFIG_TEXT)
    config_file.chmod(0o600)
    write(data_dir, STATE | LEFT_OUT)
    monkeypatch.setenv("TAPS_CONFIG", str(config_file))
    monkeypatch.setenv("TAPS_DATA", str(data_dir))
    return config_file, data_dir


def files_in(archive: bytes) -> dict[str, bytes]:
    with tarfile.open(fileobj=io.BytesIO(archive), mode="r:gz") as tar:
        return {member.name: tar.extractfile(member).read() for member in tar.getmembers()}  # type: ignore[union-attr]


def test_a_backup_holds_the_config_and_the_state_but_not_the_session_the_recordings_or_temporary_files(home):
    config_file, data_dir = home
    (data_dir / "journal.jsonl").write_bytes(STATE["journal.jsonl"] + b'{"at": 3, "bo')  # being appended
    (data_dir / "link-to-elsewhere").symlink_to(config_file)
    found = backup.export(config_file, data_dir)
    archive = base64.b64decode(found["archive"])
    assert (found["format"], found["version"]) == (1, VERSION)
    assert datetime.fromisoformat(found["created_at"]).utcoffset() is not None
    assert found["sha256"] == hashlib.sha256(archive).hexdigest()
    expected = {"config/config.toml": CONFIG_TEXT.encode()} | {f"state/{name}": content for name, content in STATE.items()}
    assert files_in(archive) == expected
    assert found["files"][0] == {"path": "config/config.toml", "bytes": len(CONFIG_TEXT)}
    assert found["files"] == [{"path": name, "bytes": len(content)} for name, content in files_in(archive).items()]
    assert len(archive) < 4096


@pytest_asyncio.fixture
async def page(home, monkeypatch):
    monkeypatch.setattr(web, "WRONG_TOKEN_PAUSE", 0)
    monkeypatch.setattr(service_module, "derive_key", lambda passphrase, salt: passphrase.encode().ljust(32, b"."))
    _, data_dir = home
    for name in STATE:
        (data_dir / name).unlink()  # the service makes its own
    service = service_module.Service(config.parse({"web": {"token": TOKEN}}, data_dir))
    async with TestClient(TestServer(web.make_app(service))) as client:
        client.service = service  # type: ignore[attr-defined]
        yield client
        await service.stop()


async def test_the_api_hands_a_backup_to_a_controller_over_the_link_while_the_service_is_locked(page):
    assert (await page.get("/api/backup")).status == 401
    await page.post("/api/setup", headers=BEARER, json={"passphrase": "correct horse"})
    await page.post("/api/rules", headers=BEARER, json={"source": "sms", "sender": "ACMEBANK",
                                                        "deliver": {"url": "https://hooks.example/in"}})
    await page.post("/api/lock", headers=BEARER)
    assert page.service.state == "locked"
    answer = await page.get("/api/backup", headers=BEARER)
    assert answer.status == 200 and answer.headers["Cache-Control"] == "no-store"
    names = [found["path"] for found in (await answer.json())["files"]]
    assert names == ["config/config.toml", "state/rules.json", "state/telegram/salt", "state/vault.json"]

    replies: asyncio.Queue[dict[str, Any]] = asyncio.Queue()

    async def controller(request: aioweb.Request) -> aioweb.WebSocketResponse:
        ws = aioweb.WebSocketResponse(max_msg_size=4 * 1024 * 1024)  # as a controller may take them
        await ws.prepare(request)
        await ws.receive_json()  # hello
        await ws.send_json({"type": "request", "id": "1", "method": "GET", "path": "/api/backup"})
        await replies.put(await ws.receive_json())
        await ws.close()
        return ws

    app = aioweb.Application()
    app.router.add_get("/link", controller)
    async with TestServer(app) as server:
        page.service.link.api_base = str(page.server.make_url("")).rstrip("/")
        await page.put("/api/link", headers=BEARER, json={"url": str(server.make_url("/link")).replace("http", "ws"), "token": "c" * 20})
        reply = await asyncio.wait_for(replies.get(), 5)
    await page.delete("/api/link", headers=BEARER)
    assert reply["status"] == 200
    archive = base64.b64decode(reply["body"]["archive"])
    assert hashlib.sha256(archive).hexdigest() == reply["body"]["sha256"]
    restored = files_in(archive)
    assert restored["config/config.toml"] == CONFIG_TEXT.encode()
    assert json.loads(restored["state/rules.json"])["rules"][0]["sender"] == "ACMEBANK"
    assert json.loads(restored["state/vault.json"])["private"]  # sealed as it is on disk


async def test_a_backup_bigger_than_a_link_message_is_refused(page, monkeypatch):
    # what the link carries in one message to a controller is 4 MB; a backup at the limit is well under it in base64
    assert backup.MAX_ARCHIVE * 4 / 3 < 0.7 * 4 * 1024 * 1024
    monkeypatch.setattr(backup, "MAX_ARCHIVE", 4096)
    (page.service.config.data_dir / "journal.jsonl").write_bytes(base64.b64encode(os.urandom(8192)) + b"\n")
    refused = await page.get("/api/backup", headers=BEARER)
    assert refused.status == 413 and "more than the 4 KB" in (await refused.json())["error"]


def test_a_backup_is_put_back_and_what_it_replaces_is_moved_aside(home):
    config_file, data_dir = home
    archive, _ = backup.build(config_file, data_dir)
    config_file.write_text("[web]\n# changed since\n")
    (data_dir / "rules.json").write_bytes(b'{"rules": ["changed since"]}')
    (data_dir / "settings.json").unlink()
    (data_dir / "telegram" / "tdlib" / "db.sqlite").write_bytes(b"a newer session")
    (data_dir / "phone" / "state.json").unlink()
    (data_dir / "phone").rmdir()
    (data_dir / "added-since.json").write_bytes(b"{}")

    now = datetime(2026, 11, 7, 12, 0, 0, tzinfo=UTC)
    names, aside = backup.restore(archive, config_file, data_dir, now=now)
    assert names[0] == "config/config.toml" and len(names) == len(STATE) + 1
    assert config_file.read_text() == CONFIG_TEXT and config_file.stat().st_mode & 0o777 == 0o600
    for name, content in STATE.items():
        assert (data_dir / name).read_bytes() == content and (data_dir / name).stat().st_mode & 0o777 == 0o600
    assert (data_dir / "phone").stat().st_mode & 0o777 == 0o700
    assert aside == data_dir / ".before-restore-20261107T120000Z" and aside.stat().st_mode & 0o777 == 0o700
    assert (aside / "config" / "config.toml").read_text() == "[web]\n# changed since\n"
    assert (aside / "state" / "rules.json").read_bytes() == b'{"rules": ["changed since"]}'
    assert not (aside / "state" / "settings.json").exists()  # nothing was there to replace
    assert (data_dir / "telegram" / "tdlib" / "db.sqlite").read_bytes() == b"a newer session"
    assert (data_dir / "added-since.json").exists()

    # the JSON the API answers is a backup too; a second restore within the second keeps the first's files
    answer = json.dumps(backup.export(config_file, data_dir)).encode()
    _, again = backup.restore(answer, config_file, data_dir, now=now)
    assert again == data_dir / ".before-restore-20261107T120000Z-1"
    assert (aside / "state" / "rules.json").read_bytes() == b'{"rules": ["changed since"]}'
    assert ".before-restore-" not in str(backup.build(config_file, data_dir)[1])


def test_nothing_is_put_back_while_the_service_runs(home):
    config_file, data_dir = home
    archive, _ = backup.build(config_file, data_dir)
    (data_dir / "rules.json").write_bytes(b"current")

    held = lock_data_dir(data_dir)  # as taps serve holds it
    assert held is not None
    with held, pytest.raises(backup.Refused, match="taps serve is running"):
        backup.restore(archive, config_file, data_dir)
    with socket.socket() as listener:  # a service without the lock (an older taps) answering on its address
        listener.bind(("127.0.0.1", 0))
        listener.listen()
        config_file.write_text(CONFIG_TEXT.replace("127.0.0.1:1", f"127.0.0.1:{listener.getsockname()[1]}"))
        with pytest.raises(backup.Refused, match="something answers on 127.0.0.1:"):
            backup.restore(archive, config_file, data_dir)
    assert (data_dir / "rules.json").read_bytes() == b"current"
    assert [found.name for found in data_dir.glob(".before-restore-*")] == [OLDER_RESTORE]  # nothing new


async def test_the_service_does_not_start_while_a_restore_has_the_data_directory(home):
    _, data_dir = home
    held = lock_data_dir(data_dir)
    assert held is not None
    with held, pytest.raises(SystemExit, match="is in use"):
        await service_module.serve(config.parse({"web": {"token": TOKEN, "listen": "127.0.0.1:1"}}, data_dir))


def tar_of(files: dict[str, bytes]) -> bytes:
    out = io.BytesIO()
    with tarfile.open(fileobj=out, mode="w:gz") as tar:
        for name, content in files.items():
            info = tarfile.TarInfo(name)
            info.size = len(content)
            tar.addfile(info, io.BytesIO(content))
    return out.getvalue()


@pytest.mark.parametrize(("data", "says"), [
    (b"not a backup", "not a taps backup"),
    (tar_of({}), "empty"),
    (tar_of({"state/rules.json": b"{}", "state/telegram/tdlib/db.sqlite": b"x"}), "not a file a backup holds"),
    (tar_of({"state/../../.bashrc": b"x"}), "not a file a backup holds"),
    (tar_of({"/etc/passwd": b"x"}), "not a file a backup holds"),
    (tar_of({"config/config.toml": b"[web]\n"}), "would not start the service"),
    (json.dumps({"format": 1, "sha256": "0" * 64, "archive": base64.b64encode(tar_of({"state/a": b"x"})).decode()}).encode(),
     "does not match its sha256"),
    (json.dumps({"format": 2, "archive": ""}).encode(), "knows only format 1"),
    (b'{"error": "sign in"}', "not what GET /api/backup answers"),
], ids=["garbage", "empty", "the session", "outside the data directory", "absolute", "a broken config", "damaged",
        "a newer format", "an error answer"])
def test_what_is_not_a_backup_is_refused_whole(home, data, says):
    config_file, data_dir = home
    with pytest.raises(backup.Refused, match=says):
        backup.restore(data, config_file, data_dir)
    assert (data_dir / "rules.json").read_bytes() == STATE["rules.json"]
    assert [found.name for found in data_dir.glob(".before-restore-*")] == [OLDER_RESTORE]  # nothing new


def test_the_commands_write_a_backup_only_its_owner_reads_and_put_it_back(home, tmp_path, monkeypatch, capsys):
    config_file, data_dir = home
    target = tmp_path / "taps-backup.tar.gz"
    monkeypatch.setattr(sys, "argv", ["taps", "backup", str(target)])
    cli.main()
    assert target.stat().st_mode & 0o777 == 0o600
    assert set(files_in(target.read_bytes())) == {"config/config.toml"} | {f"state/{name}" for name in STATE}
    assert f"Backed up {len(STATE) + 1} files" in capsys.readouterr().err

    (data_dir / "vault.json").write_bytes(b"another vault")
    monkeypatch.setattr(sys, "argv", ["taps", "restore", str(target)])
    cli.main()
    printed = capsys.readouterr().out
    assert "Restored 9 files" in printed and ".before-restore-" in printed
    assert (data_dir / "vault.json").read_bytes() == STATE["vault.json"]

    held = lock_data_dir(data_dir)
    assert held is not None
    with held, pytest.raises(SystemExit, match="Nothing was restored: taps serve is running"):
        cli.main()
