"""``taps serve``: the page, its API, the taps and the link to a controller, in one process.

The service is *new* until a passphrase is chosen on the page, *locked* after every start until it is typed
again, and *unlocked* then: the Telegram tap runs and the log can be read only while it is unlocked. The
phone tap needs nothing typed in, so it runs from the start, and its calls and messages are logged even
while the service is locked (taps/journal.py). Stopping the service closes TDLib properly, so its database
is never left half-written.
"""

from __future__ import annotations

import asyncio
import logging
import signal
import sys
from typing import Any

from aiohttp import web

from taps.common import lock_data_dir
from taps.config import Config
from taps.journal import Journal
from taps.link import Link
from taps.phone.tap import PhoneTap
from taps.recordings import Recordings
from taps.router import Activity, Router
from taps.settings import Settings
from taps.telegram.tap import TelegramTap, derive_key
from taps.vault import Vault

log = logging.getLogger(__name__)


class Service:
    def __init__(self, config: Config) -> None:
        data = config.data_dir
        self.config = config
        self.settings = Settings(data / "settings.json")
        self.vault = Vault(data / "vault.json")
        self.journal = Journal(data / "journal.jsonl", self.vault)
        self.activity = Activity()
        self.router = Router(data, self.activity)
        self.telegram = TelegramTap(data / "telegram", self.settings, self.router)
        self.recordings = Recordings(data / "recordings", self.vault)
        self.phone = PhoneTap(data / "phone", self.settings, self.router, self.journal, self.recordings)
        self._sweeping: asyncio.Task[None] | None = None
        self.link = Link(self.settings, f"http://127.0.0.1:{config.port}", config.web_token, config.web_url)

    @property
    def state(self) -> str:
        return "unlocked" if self.vault.open else ("locked" if self.vault.exists else "new")

    def status(self) -> dict[str, Any]:
        return {"service": {"state": self.state, "page": self.config.web_url},
                "telegram": self.telegram.status(), "phone": self.phone.status(), "link": self.link.status(),
                "senders": self.router.senders, "activity": list(self.activity.entries)}

    async def setup(self, passphrase: str) -> None:
        """Choose the passphrase (the first time): the service is unlocked then."""
        self.vault.create(passphrase)
        await self._unlocked(passphrase)

    async def unlock(self, passphrase: str) -> None:
        """WrongPassphrase when it is not the service's."""
        if self.vault.open:
            return
        await asyncio.to_thread(self.vault.unlock, passphrase)
        await self._unlocked(passphrase)

    async def _unlocked(self, passphrase: str) -> None:
        await self.telegram.unlocked(await asyncio.to_thread(derive_key, passphrase, self.telegram.salt()))

    async def lock(self) -> None:
        self.vault.lock()
        await self.telegram.locked()

    async def start(self) -> None:
        self.phone.start()
        self.link.start()
        self._sweeping = asyncio.create_task(self._sweep_forever())

    async def _sweep_forever(self) -> None:
        """Erase the recordings nobody decided about within a day."""
        while True:
            for gone in await asyncio.to_thread(self.recordings.sweep):
                log.info("recording %s erased: nobody kept it", gone)
            await asyncio.sleep(600)

    async def stop(self) -> None:
        if self._sweeping is not None:
            self._sweeping.cancel()
        await self.lock()
        await self.link.stop()
        await self.phone.stop()


async def serve(config: Config) -> None:
    """Run until SIGINT or SIGTERM. Exits at once when the data directory is in use: a backup is put back
    (taps/backup.py) only while no service has it."""
    from taps.web import make_app

    held = lock_data_dir(config.data_dir)
    if held is None:
        sys.exit(f"{config.data_dir} is in use: taps serve is running already, or taps restore is putting a backup back.")
    service = Service(config)
    runner = web.AppRunner(make_app(service), access_log=None)
    await runner.setup()
    await web.TCPSite(runner, config.host, config.port).start()
    log.info("serving on http://%s:%s (%s)", config.host, config.port, service.state)
    await service.start()

    stop = asyncio.Event()
    loop = asyncio.get_running_loop()
    for signum in (signal.SIGINT, signal.SIGTERM):
        loop.add_signal_handler(signum, stop.set)
    await stop.wait()
    log.info("stopping")
    await service.stop()
    await runner.cleanup()
    held.close()
