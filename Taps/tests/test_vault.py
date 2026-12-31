"""The service's keys and the sealed log: written while locked, read only with the passphrase."""

from __future__ import annotations

import json

import pytest

from taps import journal as journal_module
from taps.journal import Journal
from taps.vault import Vault, WrongPassphrase


def test_the_vault_opens_only_with_its_passphrase(tmp_path):
    vault = Vault(tmp_path / "vault.json")
    assert not vault.exists and vault.public_key is None
    with pytest.raises(ValueError, match="at least 8"):
        vault.create("short")
    vault.create("correct horse")
    assert vault.open and (tmp_path / "vault.json").stat().st_mode & 0o777 == 0o600
    with pytest.raises(ValueError, match="already"):
        vault.create("another one")
    vault.lock()
    with pytest.raises(WrongPassphrase):
        Vault(tmp_path / "vault.json").unlock("wrong horse")
    again = Vault(tmp_path / "vault.json")
    again.unlock("correct horse")
    assert again.open


def test_the_log_is_written_while_locked_and_read_only_when_open(tmp_path):
    vault = Vault(tmp_path / "vault.json")
    log = Journal(tmp_path / "journal.jsonl", vault)
    assert not log.add({"kind": "sms"})  # no keys yet: nothing can be sealed
    vault.create("correct horse")
    vault.lock()

    assert log.add({"kind": "call", "number": "+447700900123"}, now=1_800_000_000)
    assert log.add({"kind": "sms", "sender": "ACMEBANK", "text": "Your OTP: 123456"}, now=1_800_000_060)
    on_disk = (tmp_path / "journal.jsonl").read_text()
    assert "123456" not in on_disk and "ACMEBANK" not in on_disk and "+447700900123" not in on_disk
    assert (tmp_path / "journal.jsonl").stat().st_mode & 0o777 == 0o600
    with pytest.raises(PermissionError):
        log.read()

    vault.unlock("correct horse")
    assert log.read() == [{"at": 1_800_000_060, "kind": "sms", "sender": "ACMEBANK", "text": "Your OTP: 123456"},
                          {"at": 1_800_000_000, "kind": "call", "number": "+447700900123"}]
    assert [entry["kind"] for entry in log.read(limit=1, skip=1)] == ["call"]


def test_old_entries_are_dropped_without_the_passphrase(tmp_path, monkeypatch):
    monkeypatch.setattr(journal_module, "PRUNE_EVERY", 1)
    vault = Vault(tmp_path / "vault.json")
    vault.create("correct horse")
    vault.lock()
    log = Journal(tmp_path / "journal.jsonl", vault)
    log.add({"n": 1}, now=1_000_000)
    log.add({"n": 2}, now=1_000_000 + journal_module.KEEP_DAYS * 86400 + 1)
    assert [json.loads(line)["at"] for line in (tmp_path / "journal.jsonl").read_text().splitlines()] == [
        1_000_000 + journal_module.KEEP_DAYS * 86400 + 1]


def test_a_recording_is_sealed_pending_and_erased_unless_kept(tmp_path):
    import io
    import wave

    from taps.recordings import PENDING_HOURS, Recordings

    vault = Vault(tmp_path / "vault.json")
    store = Recordings(tmp_path / "recordings", vault)
    assert store.save("+447700900123", "Jane", b"\x01\x00" * 800, b"\x02\x00" * 400, 7) is None  # no keys yet
    vault.create("correct horse")
    vault.lock()
    made = store.save("+447700900123", "Jane", b"\x01\x00" * 800, b"\x02\x00" * 400, 7, now=1_800_000_000)
    assert made is not None and made["state"] == "pending" and "number" not in made
    assert made["expires_at"] == 1_800_000_000 + PENDING_HOURS * 3600
    on_disk = "".join(p.read_text() for p in (tmp_path / "recordings").iterdir())
    assert "+447700900123" not in on_disk and "Jane" not in on_disk
    with pytest.raises(PermissionError):
        store.audio(made["id"], "both")

    vault.unlock("correct horse")
    assert store.all()[0]["number"] == "+447700900123" and store.all()[0]["name"] == "Jane"
    with wave.open(io.BytesIO(store.audio(made["id"], "both"))) as both:
        assert (both.getnchannels(), both.getframerate(), both.getnframes()) == (2, 8000, 800)
        frames = both.readframes(2)
    assert frames == b"\x01\x00\x02\x00\x01\x00\x02\x00"  # the caller left, whoever answered right
    with wave.open(io.BytesIO(store.audio(made["id"], "answerer"))) as answerer:
        assert answerer.getnframes() == 400

    other = store.save("", "", b"", b"", 1, now=1_800_000_000)
    store.keep(made["id"])
    assert store.sweep(now=1_800_000_000 + PENDING_HOURS * 3600) == [other["id"]]  # kept stays, pending goes
    assert [r["id"] for r in store.all()] == [made["id"]] and store.all()[0]["state"] == "kept"
    store.delete(made["id"])
    assert store.all() == [] and not list((tmp_path / "recordings").iterdir())
    with pytest.raises(LookupError):
        store.delete("../vault")
