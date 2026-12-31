"""The service's page and its API (docs/api.md).

Everything under ``/api/`` needs the config's ``[web] token``: as a bearer token, or as the session cookie
the page gets by sending it once (``POST /api/session``). A request the cookie carries must also send
``X-Taps: 1`` to change anything, which a page on another site cannot do; the cookie is HttpOnly and
SameSite=Strict as well. The log is read only while the service is unlocked (423 otherwise); a backup is
made either way (taps/backup.py).
"""

from __future__ import annotations

import asyncio
import hmac
import logging
from collections.abc import Awaitable, Callable
from hashlib import sha256
from importlib import resources
from typing import Any

from aiohttp import web

from taps import backup
from taps.config import config_path
from taps.phone.tap import NotNow
from taps.router import DEFAULT_PAYLOAD, public
from taps.service import Service
from taps.vault import WrongPassphrase

log = logging.getLogger(__name__)

COOKIE = "taps_session"
WRONG_TOKEN_PAUSE = 1.0  # slows down guessing
SESSION_DAYS = 30
STATIC = {"/": ("index.html", "text/html"), "/app.js": ("app.js", "text/javascript"),
          "/style.css": ("style.css", "text/css")}
SECURITY_HEADERS = {
    "Content-Security-Policy": "default-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'",
    "X-Content-Type-Options": "nosniff",
    "Referrer-Policy": "no-referrer",
}

Handler = Callable[[web.Request], Awaitable[web.StreamResponse]]
SERVICE = web.AppKey("service", Service)


def _session_value(token: str) -> str:
    return hmac.new(token.encode(), b"taps-session", sha256).hexdigest()


def _authorized(request: web.Request) -> tuple[bool, bool]:
    """(authorized, by the cookie)."""
    token = request.app[SERVICE].config.web_token
    scheme, _, sent = request.headers.get("Authorization", "").partition(" ")
    if scheme.lower() == "bearer" and hmac.compare_digest(sent.strip().encode(), token.encode()):
        return True, False
    cookie = request.cookies.get(COOKIE, "")
    return bool(cookie) and hmac.compare_digest(cookie.encode(), _session_value(token).encode()), True


@web.middleware
async def _guard(request: web.Request, handler: Handler) -> web.StreamResponse:
    if request.path.startswith("/api/") and request.path != "/api/session":
        ok, by_cookie = _authorized(request)
        if not ok:
            return web.json_response({"error": "sign in"}, status=401)
        if by_cookie and request.method not in ("GET", "HEAD") and request.headers.get("X-Taps") != "1":
            return web.json_response({"error": "X-Taps: 1 is required"}, status=403)
    response = await handler(request)
    response.headers.update(SECURITY_HEADERS)
    if request.path.startswith("/api/"):
        response.headers["Cache-Control"] = "no-store"
    return response


async def _body(request: web.Request) -> dict[str, Any]:
    if not request.can_read_body:
        return {}
    try:
        body = await request.json()
    except ValueError:
        raise web.HTTPBadRequest(text='{"error": "expected a JSON object"}', content_type="application/json") from None
    if not isinstance(body, dict):
        raise web.HTTPBadRequest(text='{"error": "expected a JSON object"}', content_type="application/json")
    return body


def _error(message: str, status: int = 400) -> web.Response:
    return web.json_response({"error": message}, status=status)


async def _static(request: web.Request) -> web.Response:
    name, kind = STATIC[request.path]
    text = resources.files("taps").joinpath("static", name).read_text(encoding="utf-8")
    return web.Response(text=text, content_type=kind)


def _status(request: web.Request) -> web.Response:
    return web.json_response(request.app[SERVICE].status())


async def _act(request: web.Request, act: Callable[[Service, dict[str, Any]], Awaitable[Any]]) -> web.Response:
    """Do something to the service; ValueError is the caller's mistake (409), and the answer is the status."""
    service = request.app[SERVICE]
    try:
        await act(service, await _body(request))
    except WrongPassphrase as exc:
        return _error(str(exc), 403)
    except (ValueError, LookupError) as exc:
        return _error(str(exc), 409)
    return _status(request)


# ── signing in to the page ───────────────────────────────────────────────────


async def session_post(request: web.Request) -> web.Response:
    config = request.app[SERVICE].config
    token = str((await _body(request)).get("token") or "")
    if not hmac.compare_digest(token.encode(), config.web_token.encode()):
        await asyncio.sleep(WRONG_TOKEN_PAUSE)
        return _error("That is not the token.", 401)
    response = web.json_response({"ok": True})
    secure = request.secure or request.headers.get("X-Forwarded-Proto") == "https" or config.web_url.startswith("https:")
    response.set_cookie(COOKIE, _session_value(config.web_token), max_age=SESSION_DAYS * 86400, httponly=True,
                        samesite="Strict", secure=secure, path="/")
    return response


async def session_delete(request: web.Request) -> web.Response:
    response = web.json_response({"ok": True})
    response.del_cookie(COOKIE, path="/")
    return response


# ── the service ──────────────────────────────────────────────────────────────


async def status_get(request: web.Request) -> web.Response:
    return _status(request)


def _origin(request: web.Request) -> str:
    """Where a request came from, for the service's own log: the page, the controller, or the API."""
    if request.headers.get("X-Taps-Via") == "link":
        return "through the controller"
    return "on the page" if request.cookies.get(COOKIE) else "through the API"


async def setup_post(request: web.Request) -> web.Response:
    log.info("the passphrase is being chosen %s", _origin(request))
    return await _act(request, lambda s, body: s.setup(str(body.get("passphrase") or "")))


async def unlock_post(request: web.Request) -> web.Response:
    response = await _act(request, lambda s, body: s.unlock(str(body.get("passphrase") or "")))
    log.info("unlock %s %s", "succeeded" if response.status == 200 else "refused", _origin(request))
    return response


async def lock_post(request: web.Request) -> web.Response:
    log.info("locked %s", _origin(request))
    return await _act(request, lambda s, body: s.lock())


async def log_get(request: web.Request) -> web.Response:
    try:
        limit = max(1, min(500, int(request.query.get("limit", "100"))))
        skip = max(0, int(request.query.get("skip", "0")))
    except ValueError:
        return _error("limit and skip are numbers")
    try:
        entries = await asyncio.to_thread(request.app[SERVICE].journal.read, limit, skip)
    except PermissionError:
        return _error("the log is sealed: unlock the service to read it", 423)
    return web.json_response({"entries": entries})


async def backup_get(request: web.Request) -> web.Response:
    try:
        found = await asyncio.to_thread(backup.export, config_path(), request.app[SERVICE].config.data_dir)
    except backup.TooBig as exc:
        log.warning("no backup %s: %s", _origin(request), exc)
        return _error(str(exc), 413)
    log.info("a backup was taken %s (%s files)", _origin(request), len(found["files"]))
    return web.json_response(found)


# ── recordings ───────────────────────────────────────────────────────────────

AUDIO_PART = 512 * 1024  # what one link answer carries of a recording (base64 makes it a third bigger)


async def recordings_get(request: web.Request) -> web.Response:
    return web.json_response({"recordings": await asyncio.to_thread(request.app[SERVICE].recordings.all)})


async def recording_keep(request: web.Request) -> web.Response:
    try:
        kept = await asyncio.to_thread(request.app[SERVICE].recordings.keep, request.match_info["recording_id"])
    except LookupError as exc:
        return _error(str(exc), 404)
    return web.json_response({"recording": kept})


async def recording_delete(request: web.Request) -> web.Response:
    try:
        await asyncio.to_thread(request.app[SERVICE].recordings.delete, request.match_info["recording_id"])
    except LookupError as exc:
        return _error(str(exc), 404)
    log.info("recording %s erased %s", request.match_info["recording_id"], _origin(request))
    return web.json_response({"ok": True})


async def recording_audio(request: web.Request) -> web.Response:
    """The WAV itself, or — ``?format=base64&part=n`` — a part of it as JSON, which the link can carry."""
    channel = request.query.get("channel", "both")
    try:
        data = await asyncio.to_thread(request.app[SERVICE].recordings.audio, request.match_info["recording_id"], channel)
    except PermissionError:
        return _error("recordings are sealed: unlock the service to hear one", 423)
    except LookupError as exc:
        return _error(str(exc), 404)
    if request.query.get("format") != "base64":
        return web.Response(body=data, content_type="audio/wav")
    import base64

    parts = max(1, -(-len(data) // AUDIO_PART))
    try:
        part = int(request.query.get("part", "0"))
    except ValueError:
        return _error("part is a number")
    if not 0 <= part < parts:
        return _error(f"part is 0 … {parts - 1}")
    chunk = data[part * AUDIO_PART:(part + 1) * AUDIO_PART]
    return web.json_response({"part": part, "parts": parts, "content_type": "audio/wav",
                              "data": base64.b64encode(chunk).decode()})


# ── rules ────────────────────────────────────────────────────────────────────


async def rules_get(request: web.Request) -> web.Response:
    return web.json_response({"rules": [public(rule) for rule in request.app[SERVICE].router.all()],
                              "default_payload": DEFAULT_PAYLOAD})


async def rules_post(request: web.Request) -> web.Response:
    try:
        rule = await request.app[SERVICE].router.add(await _body(request))
    except ValueError as exc:
        return _error(str(exc))
    return web.json_response({"rule": public(rule)}, status=201)


async def rule_delete(request: web.Request) -> web.Response:
    try:
        await request.app[SERVICE].router.remove(request.match_info["rule_id"])
    except LookupError as exc:
        return _error(str(exc), 404)
    return web.json_response({"ok": True})


# ── Telegram ─────────────────────────────────────────────────────────────────


async def telegram_put(request: web.Request) -> web.Response:
    return await _act(request, lambda s, body: s.telegram.configure(body.get("api_id"), body.get("api_hash")))


async def telegram_delete(request: web.Request) -> web.Response:
    return await _act(request, lambda s, body: s.telegram.remove())


async def telegram_sign_in(request: web.Request) -> web.Response:
    return await _act(request, lambda s, body: s.telegram.sign_in())


async def telegram_answer(request: web.Request) -> web.Response:
    async def act(service: Service, body: dict[str, Any]) -> None:
        service.telegram.answer(str(body.get("value") or ""))
        await asyncio.sleep(0.5)  # TDLib usually takes it at once: show what came of it

    return await _act(request, act)


async def telegram_logout(request: web.Request) -> web.Response:
    return await _act(request, lambda s, body: s.telegram.logout())


async def telegram_chats(request: web.Request) -> web.Response:
    try:
        return web.json_response({"chats": await request.app[SERVICE].telegram.chats()})
    except ValueError as exc:
        return _error(str(exc), 409)


# ── the phone ────────────────────────────────────────────────────────────────


async def phone_pair(request: web.Request) -> web.Response:
    return await _act(request, lambda s, body: s.phone.pairing.start())


async def phone_pair_confirm(request: web.Request) -> web.Response:
    async def act(service: Service, body: dict[str, Any]) -> None:
        service.phone.pairing.decide(bool(body.get("accept")))

    return await _act(request, act)


async def phone_pair_cancel(request: web.Request) -> web.Response:
    return await _act(request, lambda s, body: s.phone.pairing.cancel())


async def phone_delete(request: web.Request) -> web.Response:
    return await _act(request, lambda s, body: s.phone.forget())


async def phone_reconnect(request: web.Request) -> web.Response:
    async def act(service: Service, body: dict[str, Any]) -> None:
        service.phone.reconnect()

    return await _act(request, act)


async def phone_dial(request: web.Request) -> web.Response:
    body = await _body(request)
    try:
        call = request.app[SERVICE].phone.dial(str(body.get("number") or ""), body.get("bridge"), str(body.get("token") or ""))
    except NotNow as exc:
        return _error(str(exc), 409)
    except ValueError as exc:
        return _error(str(exc))
    return web.json_response({"call": call}, status=202)


# ── the link to a controller ─────────────────────────────────────────────────


async def link_put(request: web.Request) -> web.Response:
    return await _act(request, lambda s, body: s.link.configure(str(body.get("url") or ""), str(body.get("token") or "")))


async def link_delete(request: web.Request) -> web.Response:
    return await _act(request, lambda s, body: s.link.remove())


def make_app(service: Service) -> web.Application:
    app = web.Application(middlewares=[_guard], client_max_size=64 * 1024)
    app[SERVICE] = service
    for path in STATIC:
        app.router.add_get(path, _static)
    routes = [
        ("POST", "/api/session", session_post), ("DELETE", "/api/session", session_delete),
        ("GET", "/api/status", status_get), ("POST", "/api/setup", setup_post),
        ("POST", "/api/unlock", unlock_post), ("POST", "/api/lock", lock_post), ("GET", "/api/log", log_get),
        ("GET", "/api/backup", backup_get),
        ("GET", "/api/recordings", recordings_get), ("POST", "/api/recordings/{recording_id}/keep", recording_keep),
        ("DELETE", "/api/recordings/{recording_id}", recording_delete),
        ("GET", "/api/recordings/{recording_id}/audio", recording_audio),
        ("GET", "/api/rules", rules_get), ("POST", "/api/rules", rules_post), ("DELETE", "/api/rules/{rule_id}", rule_delete),
        ("PUT", "/api/telegram", telegram_put), ("DELETE", "/api/telegram", telegram_delete),
        ("POST", "/api/telegram/sign-in", telegram_sign_in), ("POST", "/api/telegram/answer", telegram_answer),
        ("POST", "/api/telegram/logout", telegram_logout), ("GET", "/api/telegram/chats", telegram_chats),
        ("POST", "/api/phone/pair", phone_pair), ("POST", "/api/phone/pair/confirm", phone_pair_confirm),
        ("POST", "/api/phone/pair/cancel", phone_pair_cancel), ("DELETE", "/api/phone", phone_delete),
        ("POST", "/api/phone/reconnect", phone_reconnect), ("POST", "/api/phone/dial", phone_dial),
        ("PUT", "/api/link", link_put), ("DELETE", "/api/link", link_delete),
    ]
    for method, path, handler in routes:
        app.router.add_route(method, path, handler)
    return app
