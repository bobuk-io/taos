"""The pictures the demo bots come with."""

from __future__ import annotations

from pathlib import Path

PACKAGE = Path(__file__).resolve().parent


def asset(name: str) -> Path:
    """``name`` among the assets: inside the installed package, or beside it in the repository
    (pyproject.toml puts them into the wheel). The file may be missing, as in a copy of the package
    alone."""
    installed = PACKAGE / "assets" / name
    return installed if installed.exists() else PACKAGE.parent / "assets" / name
