"""The link to a controller: a server elsewhere that manages this service through its API.

The home machine is usually behind NAT, so the controller cannot reach the page. Instead the service opens
a WebSocket to the controller (``settings.link = {url, token}``; the token as ``Authorization: Bearer``)
and keeps it open; the controller sends requests over it and the service answers each from its own API,
as if the controller held the page's token:

    → {"type": "hello", "page": "<the page's address>", "version": "…"}
    ← {"type": "request", "id": "…", "method": "GET", "path": "/api/status", "body": null}
    → {"type": "response", "id": "…", "status": 200, "body": {…}}

Only paths under ``/api/`` (but not ``/api/session``) are answered. A dropped link is opened again, after a
pause that grows to a minute.
"""

from __future__ import annotations

import asyncio
import json
import logging
from typing import Any

import aiohttp

from taps.settings import Settings

log = logging.getLogger(__name__)

VERSION = "0.5"  # 0.4: POST /api/phone/reconnect; 0.5: POST /api/phone/dial
PAUSES = (2, 5, 15, 30, 60)


class Link:
    def __init__(self, settings: Settings, api_base: str, api_token: str, page: str) -> None:
        self.settings = settings
        self.api_base = api_base
        self.api_token = api_token
        self.page = page
        self.connected = False
        self.error = ""
        self._job: asyncio.Task[None] | None = None
        self._session: aiohttp.ClientSession | None = None

    def status(self) -> dict[str, Any] | None:
        link = self.settings.get("link")
        if not link.get("url"):
            return None
        return {"url": link["url"], "connected": self.connected, "error": self.error}

    def start(self) -> None:
        if self.settings.get("link").get("url") and (self._job is None or self._job.done()):
            self._job = asyncio.create_task(self._run())

    async def stop(self) -> None:
        if self._job is not None:
            self._job.cancel()
            await asyncio.gather(self._job, return_exceptions=True)
        self._job, self.connected = None, False

    async def configure(self, url: str, token: str) -> None:
        url = url.strip()
        if not url.startswith(("wss://", "ws://")):
            raise ValueError("the controller's link address starts with wss:// (or ws:// on a test machine)")
        if len(token.strip()) < 16:
            raise ValueError("the controller's token is missing or too short")
        await self.stop()
        self.settings.put("link", {"url": url, "token": token.strip()})
        self.error = ""
        self.start()

    async def remove(self) -> None:
        await self.stop()
        self.settings.put("link", None)
        self.error = ""

    async def _run(self) -> None:
        failures = 0
        async with aiohttp.ClientSession() as session:
            self._session = session
            while True:
                link = self.settings.get("link")
                try:
                    async with session.ws_connect(link["url"], headers={"Authorization": f"Bearer {link['token']}"},
                                                  heartbeat=30) as ws:
                        self.connected, self.error, failures = True, "", 0
                        log.info("link: connected to %s", link["url"])
                        await ws.send_json({"type": "hello", "page": self.page, "version": VERSION})
                        async for frame in ws:
                            if frame.type == aiohttp.WSMsgType.TEXT:
                                asyncio.create_task(self._answer(ws, frame.data))
                            elif frame.type in (aiohttp.WSMsgType.CLOSED, aiohttp.WSMsgType.ERROR):
                                break
                        self.error = f"closed by the controller ({ws.close_code})"
                except (aiohttp.ClientError, OSError, TimeoutError) as exc:
                    self.error = str(exc) or type(exc).__name__
                self.connected = False
                pause = PAUSES[min(failures, len(PAUSES) - 1)]
                failures += 1
                log.warning("link: %s; trying again in %s s", self.error, pause)
                await asyncio.sleep(pause)

    async def _answer(self, ws: aiohttp.ClientWebSocketResponse, data: str) -> None:
        try:
            request = json.loads(data)
        except ValueError:
            return
        if request.get("type") != "request":
            return
        reply: dict[str, Any] = {"type": "response", "id": request.get("id")}
        path, method = str(request.get("path") or ""), str(request.get("method") or "GET").upper()
        if not path.startswith("/api/") or path.startswith("/api/session") or method not in ("GET", "POST", "PUT", "DELETE"):
            reply.update(status=400, body={"error": "only the service's API is answered over the link"})
        else:
            assert self._session is not None
            body = request.get("body")
            try:
                async with self._session.request(method, self.api_base + path, json=body if body is not None else None,
                                                 headers={"Authorization": f"Bearer {self.api_token}", "X-Taps-Via": "link"}) as response:
                    reply.update(status=response.status, body=await response.json(content_type=None))
            except (aiohttp.ClientError, ValueError) as exc:
                reply.update(status=502, body={"error": str(exc)})
        if not ws.closed:
            await ws.send_json(reply)
