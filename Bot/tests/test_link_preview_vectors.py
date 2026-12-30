"""Link preview and account settings vectors (docs/client.md "Link previews", "Account settings").

The bot library makes no previews. This file holds a small reference implementation of the
client rules, so the shared vectors in ``link_preview_vectors.json`` are known to agree with the
spec before the Swift and Kotlin clients run them. It also checks that the library skips
``tao-silence-settings`` and reads a message with ``link_preview`` as an ordinary one.
"""

from __future__ import annotations

import ipaddress
import json
import re
import unittest
from pathlib import Path
from urllib.parse import parse_qs, urljoin, urlsplit

from tao_bot.app import decode_plaintext

HERE = Path(__file__).parent
VECTORS = json.loads((HERE / "link_preview_vectors.json").read_text(encoding="utf-8"))
CORE_COPY = HERE.parent.parent / "Client" / "tao-core" / "tests" / "vectors" / "link_preview.json"

# --- Which link ------------------------------------------------------------------------------

FENCED = re.compile(r"```[\s\S]*?(?:```|$)")
INLINE_CODE = re.compile(r"(`+)[\s\S]*?\1")
MD_IMAGE = re.compile(r"!\[[^\]]*\]\([^)\s]*\)")
MD_LINK = re.compile(r"\[[^\]]*\]\(([^)\s]+)\)")
BARE = re.compile(r"https://[^\s<>\"]+")
TRAILING = ".,:;!?'\""
BLOCKED_SUFFIXES = (".local", ".internal", ".lan", ".home.arpa")


def _mask(text: str, pattern: re.Pattern[str]) -> str:
    return pattern.sub(lambda m: " " * len(m.group(0)), text)


def _trim(url: str) -> str:
    while url:
        if url[-1] in TRAILING:
            url = url[:-1]
        elif url[-1] == ")" and url.count("(") < url.count(")"):
            url = url[:-1]
        else:
            break
    return url


def qualifies(url: str) -> bool:
    if len(url) > 2048 or not url.startswith("https://"):
        return False
    parts = urlsplit(url)
    if parts.username is not None or parts.password is not None:
        return False
    try:
        port = parts.port
    except ValueError:
        return False
    if port not in (None, 443):
        return False
    host = (parts.hostname or "").rstrip(".").lower()
    if not host or "[" in parts.netloc and "]" in parts.netloc:
        return False
    try:
        ipaddress.ip_address(host)
        return False
    except ValueError:
        pass
    labels = host.split(".")
    if len(labels) < 2 or any(not label for label in labels):
        return False
    if host == "localhost" or host.endswith(BLOCKED_SUFFIXES):
        return False
    return True


def candidate(text: str) -> str | None:
    text = _mask(_mask(text, FENCED), INLINE_CODE)
    text = _mask(text, MD_IMAGE)
    found: list[tuple[int, str]] = []
    for match in MD_LINK.finditer(text):
        found.append((match.start(), match.group(1)))
    bare_text = _mask(text, MD_LINK)
    for match in BARE.finditer(bare_text):
        found.append((match.start(), _trim(match.group(0))))
    for _, url in sorted(found):
        if qualifies(url):
            return url
    return None


# --- YouTube ---------------------------------------------------------------------------------

YT_HOSTS = {
    "youtube.com",
    "www.youtube.com",
    "m.youtube.com",
    "music.youtube.com",
    "youtube-nocookie.com",
    "www.youtube-nocookie.com",
}
YT_ID = re.compile(r"[A-Za-z0-9_-]{11}")
YT_TIME = re.compile(r"(?:(\d+)h)?(?:(\d+)m)?(?:(\d+)s)?")


YT_MAX_START = 24 * 3600  # a start past a day is not a start (docs/client.md "Link previews")


def _start(value: str | None) -> int | None:
    if not value:
        return None
    if value.isdigit():
        total = int(value)
    else:
        match = YT_TIME.fullmatch(value)
        if not match or not any(match.groups()):
            return None
        h, m, s = (int(g) if g else 0 for g in match.groups())
        total = h * 3600 + m * 60 + s
    return total if total <= YT_MAX_START else None


def youtube(url: str) -> tuple[str | None, int | None]:
    parts = urlsplit(url)
    if parts.scheme.lower() not in ("http", "https"):
        return None, None
    host = (parts.hostname or "").lower()
    query = parse_qs(parts.query)
    segments = [s for s in parts.path.split("/") if s]
    video = None
    if host == "youtu.be":
        video = segments[0] if len(segments) == 1 else None
    elif host in YT_HOSTS:
        if parts.path == "/watch":
            values = query.get("v")
            video = values[0] if values else None
        elif len(segments) == 2 and segments[0] in ("shorts", "live", "embed"):
            video = segments[1]
    if video is None or not YT_ID.fullmatch(video):
        return None, None
    raw = (query.get("t") or query.get("start") or [None])[0]
    return video, _start(raw)


# --- HTML ------------------------------------------------------------------------------------

META = re.compile(r"<meta\b([^>]*)>", re.IGNORECASE)
ATTR = re.compile(r"""([a-zA-Z_:-]+)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+))""")
TITLE = re.compile(r"<title\b[^>]*>([\s\S]*?)</title>", re.IGNORECASE)
HEAD_END = re.compile(r"</head>", re.IGNORECASE)
ENTITY = re.compile(r"&(#[0-9]+|#[xX][0-9a-fA-F]+|amp|lt|gt|quot|apos|nbsp);")
NAMED = {"amp": "&", "lt": "<", "gt": ">", "quot": '"', "apos": "'", "nbsp": " "}
LIMITS = {"title": 200, "description": 300, "site_name": 100}


def _decode(value: str) -> str:
    def one(match: re.Match[str]) -> str:
        name = match.group(1)
        if name.startswith("#x") or name.startswith("#X"):
            return chr(int(name[2:], 16))
        if name.startswith("#"):
            return chr(int(name[1:]))
        return NAMED[name]

    return ENTITY.sub(one, value)


def _clean(value: str | None, limit: int) -> str | None:
    if value is None:
        return None
    value = re.sub(r"\s+", " ", _decode(value)).strip()
    if not value:
        return None
    if len(value) > limit:
        value = value[: limit - 1].rstrip() + "…"
    return value


def parse_html(text: str, base_url: str) -> dict[str, str | None]:
    end = HEAD_END.search(text)
    head = text[: end.start()] if end else text
    metas: dict[str, str] = {}
    for match in META.finditer(head):
        attrs = {
            m.group(1).lower(): next(g for g in m.groups()[1:] if g is not None)
            for m in ATTR.finditer(match.group(1))
        }
        key = (attrs.get("property") or attrs.get("name") or "").lower()
        content = attrs.get("content")
        if key and content and content.strip() and key not in metas:
            metas[key] = content
    title_tag = TITLE.search(head)

    def first(*keys: str) -> str | None:
        for key in keys:
            if key in metas:
                return metas[key]
        return None

    title = first("og:title", "twitter:title")
    if title is None and title_tag and title_tag.group(1).strip():
        title = title_tag.group(1)
    image = first("og:image:secure_url", "og:image", "twitter:image")
    if image is not None:
        image = urljoin(base_url, _decode(image).strip())
        if not image.startswith("https://"):
            image = None
    return {
        "title": _clean(title, LIMITS["title"]),
        "description": _clean(
            first("og:description", "twitter:description", "description"), LIMITS["description"]
        ),
        "site_name": _clean(first("og:site_name"), LIMITS["site_name"]),
        "image": image,
    }


# --- Addresses -------------------------------------------------------------------------------

BLOCKED_V4 = [
    ipaddress.ip_network(n)
    for n in (
        "0.0.0.0/8",
        "10.0.0.0/8",
        "100.64.0.0/10",
        "127.0.0.0/8",
        "169.254.0.0/16",
        "172.16.0.0/12",
        "192.0.0.0/24",
        "192.168.0.0/16",
        "198.18.0.0/15",
        "224.0.0.0/3",
    )
]
BLOCKED_V6 = [
    ipaddress.ip_network(n)
    for n in ("::/128", "::1/128", "fc00::/7", "fe80::/10", "fec0::/10", "ff00::/8")
]
EMBEDDING_V6 = {
    ipaddress.ip_network("::ffff:0:0/96"): lambda a: int(a) & 0xFFFFFFFF,
    ipaddress.ip_network("::/96"): lambda a: int(a) & 0xFFFFFFFF,
    ipaddress.ip_network("64:ff9b::/96"): lambda a: int(a) & 0xFFFFFFFF,
    ipaddress.ip_network("2002::/16"): lambda a: (int(a) >> 80) & 0xFFFFFFFF,
}


def is_public(address: str) -> bool:
    ip = ipaddress.ip_address(address)
    if ip.version == 4:
        return not any(ip in net for net in BLOCKED_V4)
    if any(ip in net for net in BLOCKED_V6):
        return False
    for net, inner in EMBEDDING_V6.items():
        if ip in net:
            return is_public(str(ipaddress.IPv4Address(inner(ip))))
    return True


# --- Settings merge --------------------------------------------------------------------------

KNOWN_TYPES = {"link_previews": bool, "youtube_in_app": bool}


def merge(
    state: dict[str, dict], own_account: str, envelope: dict
) -> None:
    if envelope["sender_account_id"] != own_account:
        return
    settings = envelope.get("settings")
    if not isinstance(settings, dict):
        return
    device = envelope["sender_device_id"]
    for key, entry in settings.items():
        if not isinstance(entry, dict) or "value" not in entry:
            continue
        updated_at = entry.get("updated_at")
        if type(updated_at) is not int or updated_at < 0:
            continue
        value = entry["value"]
        expected = KNOWN_TYPES.get(key)
        if expected is not None and type(value) is not expected:
            continue
        held = state.get(key)
        if held is not None:
            newer = updated_at > held["updated_at"] or (
                updated_at == held["updated_at"]
                and device.encode("utf-8") > held["device"].encode("utf-8")
            )
            if not newer:
                continue
        state[key] = {"value": value, "updated_at": updated_at, "device": device}


class LinkPreviewVectorTests(unittest.TestCase):
    @unittest.skipUnless(CORE_COPY.exists(), "the clients are not in this checkout")
    def test_vectors_match_the_core_copy(self) -> None:
        self.assertEqual(
            VECTORS, json.loads(CORE_COPY.read_text(encoding="utf-8"))
        )

    def test_candidates(self) -> None:
        for case in VECTORS["candidates"]:
            with self.subTest(case["name"]):
                self.assertEqual(candidate(case["text"]), case["url"])

    def test_youtube(self) -> None:
        for case in VECTORS["youtube"]:
            with self.subTest(case["url"]):
                video, start = youtube(case["url"])
                self.assertEqual(video, case["id"])
                self.assertEqual(start, case["start"])

    def test_html(self) -> None:
        for case in VECTORS["html"]:
            with self.subTest(case["name"]):
                self.assertEqual(parse_html(case["html"], case["base_url"]), case["expect"])

    def test_addresses(self) -> None:
        for case in VECTORS["addresses"]:
            with self.subTest(case["address"]):
                self.assertEqual(is_public(case["address"]), case["public"])

    def test_settings_merge_in_any_order(self) -> None:
        merge_vectors = VECTORS["settings_merge"]
        for case in merge_vectors["cases"]:
            for order in (case["envelopes"], list(reversed(case["envelopes"]))):
                with self.subTest(case["name"], reversed=order is not case["envelopes"]):
                    state: dict[str, dict] = {}
                    for envelope in order:
                        merge(state, case["own_account"], envelope)
                    self.assertEqual(state, case["expect"])
                    effective = {
                        key: state[key]["value"] if key in state else default
                        for key, default in merge_vectors["defaults"].items()
                    }
                    self.assertEqual(effective, case["effective"])


class BotLibraryTests(unittest.TestCase):
    def test_settings_kind_is_skipped(self) -> None:
        payload = {
            "version": "v1",
            "kind": "tao-silence-settings",
            "settings": {"link_previews": {"value": False, "updated_at": 1}},
        }
        self.assertIsNone(decode_plaintext(json.dumps(payload).encode()))

    def test_link_preview_flag_is_an_ordinary_message(self) -> None:
        payload = {
            "version": "v1",
            "kind": "tao-silence-message",
            "client_message_id": "m1",
            "text": "My page https://example.org/private",
            "link_preview": False,
        }
        decoded = decode_plaintext(json.dumps(payload).encode())
        assert decoded is not None
        self.assertEqual(decoded.text, "My page https://example.org/private")


if __name__ == "__main__":
    unittest.main()
