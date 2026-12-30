"""What pyproject.toml promises whoever installs the library."""

from __future__ import annotations

import importlib
import tomllib
from pathlib import Path

import pytest

from tao_bot import bundled

ROOT = Path(__file__).resolve().parents[1]
PROJECT = tomllib.loads((ROOT / "pyproject.toml").read_text())


@pytest.mark.parametrize("command", sorted(PROJECT["project"]["scripts"]))
def test_every_command_names_a_function(command: str) -> None:
    module, _, function = PROJECT["project"]["scripts"][command].partition(":")
    assert callable(getattr(importlib.import_module(module), function))
    assert f"`{command}`" in (ROOT / "README.md").read_text()


def test_the_wheel_carries_the_assets_where_the_library_looks(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    wheel = PROJECT["tool"]["hatch"]["build"]["targets"]["wheel"]
    assert wheel["force-include"] == {"assets": "tao_bot/assets"}
    assert bundled.asset("llm-bot-avatar.png") == ROOT / "assets" / "llm-bot-avatar.png"
    package = tmp_path / "site-packages" / "tao_bot"
    (package / "assets").mkdir(parents=True)
    (package / "assets" / "llm-bot-avatar.png").write_bytes(b"picture")
    monkeypatch.setattr(bundled, "PACKAGE", package)
    assert bundled.asset("llm-bot-avatar.png") == package / "assets" / "llm-bot-avatar.png"


def test_the_moderation_command_prints_a_refusal(
    monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    from tao_bot import moderation

    def refuse(argv: list[str] | None = None) -> int:
        raise RuntimeError("--admin-token or TAO_ADMIN_TOKEN is required")

    monkeypatch.setattr(moderation, "main", refuse)
    assert moderation.cli() == 1
    assert capsys.readouterr().err == "error: --admin-token or TAO_ADMIN_TOKEN is required\n"
