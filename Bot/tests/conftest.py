from __future__ import annotations

from collections.abc import Iterator

import pytest

from tao_bot.protocol import BROKER_CLOCK


@pytest.fixture(autouse=True)
def the_broker_clock_starts_right() -> Iterator[None]:
    """The offset to the broker's clock is one per process: a test whose fake broker lives in another
    time would leave it to the next one."""
    BROKER_CLOCK.offset_seconds = 0
    yield
    BROKER_CLOCK.offset_seconds = 0
