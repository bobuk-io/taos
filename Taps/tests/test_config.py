"""The config file: only the page's address and token; everything else is set up on the page."""

from __future__ import annotations

from pathlib import Path

import pytest

from taps import config

TOKEN = "t" * 32


def test_the_page_needs_a_long_token():
    found = config.parse({"web": {"listen": "0.0.0.0:9000", "token": TOKEN, "url": "https://taps.example.org/"}}, Path("/data"))
    assert (found.host, found.port, found.web_url, found.data_dir) == ("0.0.0.0", 9000, "https://taps.example.org", Path("/data"))
    assert config.parse({"web": {"token": TOKEN}}, Path("/d")).port == 8470
    with pytest.raises(ValueError, match="at least 32"):
        config.parse({"web": {"token": "short"}}, Path("/d"))


def test_a_config_others_can_read_is_refused(tmp_path, monkeypatch):
    path = tmp_path / "config.toml"
    path.write_text(f'[web]\ntoken = "{TOKEN}"\n')
    monkeypatch.setenv("TAPS_CONFIG", str(path))
    path.chmod(0o644)
    with pytest.raises(SystemExit, match="chmod 600"):
        config.load()
    path.chmod(0o600)
    assert config.load().web_token == TOKEN
    monkeypatch.setenv("TAPS_CONFIG", str(tmp_path / "nope.toml"))
    with pytest.raises(SystemExit, match="install.sh"):
        config.load()
