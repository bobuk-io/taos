from __future__ import annotations

import asyncio
import json
import os
import sys
import threading
import urllib.error
import urllib.request
from collections.abc import AsyncIterator
from pathlib import Path
from typing import Any

from .app import Bot, Chat, StreamingReply
from .bundled import asset

OPENROUTER_URL = "https://openrouter.ai/api/v1/chat/completions"
VENICE_TTS_URL = "https://api.venice.ai/api/v1/audio/speech"
DEFAULT_MODEL = "qwen-3.7plus"
DEFAULT_TTS_MODEL = "tts-elevenlabs-turbo-v2-5"
DEFAULT_TTS_VOICE = "Rachel"
MODEL_ALIASES = {
    "qwen-3.7plus": "qwen/qwen3.7-plus",
    "qwen3.7-plus": "qwen/qwen3.7-plus",
}
MAX_HISTORY_MESSAGES = 40
SYSTEM_PROMPT = (
    "You are a concise helpful assistant inside TaoS messenger. "
    "Reply in simple Markdown: paragraphs, #/## headings when useful, "
    "bold, italic, and simple ordered or unordered lists. Do not use HTML."
)

bot = Bot(
    description="Run a TaoS LLM bot.",
    device_id="llm-bot-device",
    label="LLM Bot",
    state_file="/private/tmp/tao-llm-bot.json",
    avatar_file=str(asset("llm-bot-avatar.png")),
    env_prefix="TAO_LLM",
)
histories: dict[str, list[dict[str, str]]] = {}


@bot.startup
def load_history(state: dict[str, Any]) -> None:
    histories.clear()
    histories.update(history_map(state.get("histories")))


@bot.persist
def persist_history() -> dict[str, Any]:
    return {"histories": histories}


@bot.message
async def llm(chat: Chat) -> bytes | str | StreamingReply:
    load_dotenv()
    api_key = os.environ.get("OPENROUTER_API_KEY")
    if not api_key:
        return "OPENROUTER_API_KEY is missing."

    user_content = chat_user_content(chat)
    history = histories.setdefault(chat_history_key(chat), [])
    messages = build_messages(history, user_content)
    model = resolve_model(os.environ.get("OPENROUTER_MODEL", DEFAULT_MODEL))

    if should_reply_with_audio(chat):
        # Audio replies need the whole text up front for TTS, so they stay non-streaming.
        reply = await complete_chat(api_key=api_key, model=model, messages=messages)
        record_history(history, user_content, reply)
        print(f"llm replied {chat.message.envelope.message_id} with audio", flush=True)
        tts_key = venice_api_key()
        if not tts_key:
            return (
                f"{reply}\n\n"
                "Audio reply was requested, but VENICE_API_KEY or VENICE_INFERENCE_KEY is missing."
            )
        try:
            audio = await synthesize_speech(
                api_key=tts_key,
                text=reply,
                model=os.environ.get("VENICE_TTS_MODEL", DEFAULT_TTS_MODEL),
                voice=os.environ.get("VENICE_TTS_VOICE", DEFAULT_TTS_VOICE),
                speed=venice_tts_speed(),
            )
        except Exception as error:
            return f"{reply}\n\nAudio reply failed: {error}"
        return chat.reply_audio(
            "",
            audio,
            filename="llm-reply.mp3",
            mime_type="audio/mpeg",
            description=reply,
        )

    # Text replies stream token-by-token so the user watches the answer grow live in the chat.
    print(
        f"llm streaming reply to {chat.message.envelope.message_id}: {chat.text}",
        flush=True,
    )
    return chat.stream(
        stream_llm_reply(api_key, model, messages, user_content, history)
    )


def build_messages(
    history: list[dict[str, str]],
    user_content: str,
) -> list[dict[str, str]]:
    return [
        {"role": "system", "content": SYSTEM_PROMPT},
        *history[-MAX_HISTORY_MESSAGES:],
        {"role": "user", "content": user_content},
    ]


def record_history(
    history: list[dict[str, str]],
    user_content: str,
    reply: str,
) -> None:
    if not reply:
        return
    history.extend(
        [
            {"role": "user", "content": user_content},
            {"role": "assistant", "content": reply},
        ]
    )
    del history[:-MAX_HISTORY_MESSAGES]


async def stream_llm_reply(
    api_key: str,
    model: str,
    messages: list[dict[str, str]],
    user_content: str,
    history: list[dict[str, str]],
) -> AsyncIterator[str]:
    pieces: list[str] = []
    try:
        async for delta in stream_completion(
            api_key=api_key, model=model, messages=messages
        ):
            pieces.append(delta)
            yield delta
    except Exception as error:
        yield f"\n\n_streaming failed: {error}_"
        return
    record_history(history, user_content, "".join(pieces).strip())


def chat_history_key(chat: Any) -> str:
    thread_root_id = getattr(chat, "thread_root_id", None)
    if isinstance(thread_root_id, str) and thread_root_id:
        return f"{chat.account_id}:thread:{thread_root_id}"
    return chat.account_id


def should_reply_with_audio(chat: Any) -> bool:
    has_audio = any(attachment.kind == "audio" for attachment in chat.attachments)
    has_text = bool(chat.text.strip()) or any(
        attachment.kind == "audio"
        and attachment.description
        and attachment.description.strip()
        for attachment in chat.attachments
    )
    return has_audio and has_text


def chat_user_content(chat: Any) -> str:
    parts: list[str] = []
    text = chat.text.strip()
    if text:
        parts.append(text)

    audio_descriptions = [
        attachment.description.strip()
        for attachment in chat.attachments
        if attachment.kind == "audio"
        and attachment.description
        and attachment.description.strip()
    ]
    if audio_descriptions:
        parts.append("\n\n".join(audio_descriptions))

    described_attachments = [
        attachment
        for attachment in chat.attachments
        if attachment.kind != "audio"
        and attachment.description
        and attachment.description.strip()
    ]
    for index, attachment in enumerate(described_attachments, start=1):
        parts.append(
            "\n".join(
                [
                    f"Attachment {index}: {attachment.filename}",
                    f"Type: {attachment.kind} ({attachment.mime_type})",
                    f"Description: {attachment.description.strip()}",
                ]
            )
        )

    return "\n\n".join(parts) if parts else "[empty message]"


def venice_api_key() -> str | None:
    for key in ("VENICE_API_KEY", "VENICE_INFERENCE_KEY", "VENICE_INFERENCE_API_KEY"):
        value = os.environ.get(key)
        if value:
            return value
    return None


def venice_tts_speed() -> float:
    raw = os.environ.get("VENICE_TTS_SPEED", "1")
    try:
        speed = float(raw)
    except ValueError:
        return 1.0
    return min(max(speed, 0.25), 4.0)


async def synthesize_speech(
    *,
    api_key: str,
    text: str,
    model: str,
    voice: str,
    speed: float,
) -> bytes:
    return await asyncio.to_thread(
        blocking_synthesize_speech,
        api_key,
        text,
        model,
        voice,
        speed,
    )


def blocking_synthesize_speech(
    api_key: str,
    text: str,
    model: str,
    voice: str,
    speed: float,
) -> bytes:
    body = json.dumps(
        {
            "model": model,
            "input": text,
            "voice": voice,
            "response_format": "mp3",
            "speed": speed,
        },
        separators=(",", ":"),
    ).encode("utf-8")
    request = urllib.request.Request(
        VENICE_TTS_URL,
        method="POST",
        data=body,
        headers={
            "authorization": f"Bearer {api_key}",
            "content-type": "application/json",
        },
    )
    try:
        with urllib.request.urlopen(request, timeout=60) as response:
            audio = response.read()
    except urllib.error.HTTPError as error:
        detail = error.read().decode("utf-8", errors="replace")
        raise RuntimeError(f"Venice TTS HTTP {error.code}: {detail}") from error
    if not audio:
        raise RuntimeError("Venice TTS returned empty audio")
    return audio


async def complete_chat(
    *,
    api_key: str,
    model: str,
    messages: list[dict[str, str]],
) -> str:
    return await asyncio.to_thread(
        blocking_complete_chat,
        api_key,
        model,
        messages,
    )


def blocking_complete_chat(
    api_key: str,
    model: str,
    messages: list[dict[str, str]],
) -> str:
    body = json.dumps(
        {
            "model": model,
            "messages": messages,
        },
        separators=(",", ":"),
    ).encode("utf-8")
    request = urllib.request.Request(
        OPENROUTER_URL,
        method="POST",
        data=body,
        headers={
            "authorization": f"Bearer {api_key}",
            "content-type": "application/json",
            "http-referer": "https://tao-silence.local",
            "x-title": "TaoS",
        },
    )
    try:
        with urllib.request.urlopen(request, timeout=60) as response:
            raw = response.read()
    except urllib.error.HTTPError as error:
        detail = error.read().decode("utf-8", errors="replace")
        raise RuntimeError(f"OpenRouter HTTP {error.code}: {detail}") from error

    payload = json.loads(raw)
    if not isinstance(payload, dict):
        raise RuntimeError("OpenRouter returned a non-object response")
    choices = payload.get("choices")
    if not isinstance(choices, list) or not choices:
        raise RuntimeError(f"OpenRouter response has no choices: {payload}")
    first = choices[0]
    if not isinstance(first, dict):
        raise RuntimeError(f"OpenRouter returned an invalid choice: {first}")
    message = first.get("message")
    if not isinstance(message, dict):
        raise RuntimeError(f"OpenRouter returned a choice without a message: {first}")
    content = message.get("content")
    if not isinstance(content, str) or not content.strip():
        raise RuntimeError(f"OpenRouter returned an empty message: {message}")
    return content.strip()


async def stream_completion(
    *,
    api_key: str,
    model: str,
    messages: list[dict[str, str]],
) -> AsyncIterator[str]:
    """Bridges the blocking OpenRouter SSE stream into an async generator of content deltas by
    reading the stream on a worker thread and handing chunks back through an asyncio queue."""
    queue: asyncio.Queue[Any] = asyncio.Queue()
    loop = asyncio.get_running_loop()
    done = object()

    def worker() -> None:
        try:
            for delta in blocking_stream_chat(api_key, model, messages):
                loop.call_soon_threadsafe(queue.put_nowait, delta)
        except BaseException as error:  # noqa: BLE001 - surfaced to the awaiting generator
            loop.call_soon_threadsafe(queue.put_nowait, error)
        finally:
            loop.call_soon_threadsafe(queue.put_nowait, done)

    threading.Thread(target=worker, daemon=True).start()

    while True:
        item = await queue.get()
        if item is done:
            break
        if isinstance(item, BaseException):
            raise item
        yield item


def blocking_stream_chat(
    api_key: str,
    model: str,
    messages: list[dict[str, str]],
) -> Any:
    body = json.dumps(
        {
            "model": model,
            "messages": messages,
            "stream": True,
        },
        separators=(",", ":"),
    ).encode("utf-8")
    request = urllib.request.Request(
        OPENROUTER_URL,
        method="POST",
        data=body,
        headers={
            "authorization": f"Bearer {api_key}",
            "content-type": "application/json",
            "accept": "text/event-stream",
            "http-referer": "https://tao-silence.local",
            "x-title": "TaoS",
        },
    )
    try:
        with urllib.request.urlopen(request, timeout=120) as response:
            for raw_line in response:
                line = raw_line.decode("utf-8", errors="replace").strip()
                if not line or line.startswith(":") or not line.startswith("data:"):
                    continue
                data = line[len("data:") :].strip()
                if data == "[DONE]":
                    break
                try:
                    payload = json.loads(data)
                except json.JSONDecodeError:
                    continue
                content = _stream_delta_content(payload)
                if content:
                    yield content
    except urllib.error.HTTPError as error:
        detail = error.read().decode("utf-8", errors="replace")
        raise RuntimeError(f"OpenRouter HTTP {error.code}: {detail}") from error


def _stream_delta_content(payload: Any) -> str | None:
    if not isinstance(payload, dict):
        return None
    choices = payload.get("choices")
    if not isinstance(choices, list) or not choices:
        return None
    first = choices[0]
    if not isinstance(first, dict):
        return None
    delta = first.get("delta")
    if not isinstance(delta, dict):
        return None
    content = delta.get("content")
    return content if isinstance(content, str) and content else None


def load_dotenv() -> None:
    for path in dotenv_paths():
        if not path.exists():
            continue
        for line in path.read_text(encoding="utf-8").splitlines():
            key, value = parse_env_line(line)
            if key and key not in os.environ:
                os.environ[key] = value


def dotenv_paths() -> list[Path]:
    package_file = Path(__file__).resolve()
    return [
        Path.cwd() / ".env",
        Path.cwd().parent / ".env",
        package_file.parents[2] / ".env",
    ]


def parse_env_line(line: str) -> tuple[str | None, str]:
    stripped = line.strip()
    if not stripped or stripped.startswith("#") or "=" not in stripped:
        return None, ""
    key, raw_value = stripped.split("=", 1)
    key = key.strip()
    value = raw_value.strip().strip("'").strip('"')
    return (key, value) if key else (None, "")


def history_map(value: Any) -> dict[str, list[dict[str, str]]]:
    if not isinstance(value, dict):
        return {}
    mapped: dict[str, list[dict[str, str]]] = {}
    for account_id, raw_messages in value.items():
        if not isinstance(account_id, str) or not isinstance(raw_messages, list):
            continue
        messages: list[dict[str, str]] = []
        for raw_message in raw_messages:
            if not isinstance(raw_message, dict):
                continue
            role = raw_message.get("role")
            content = raw_message.get("content")
            if role in {"user", "assistant"} and isinstance(content, str):
                messages.append({"role": role, "content": content})
        if messages:
            mapped[account_id] = messages[-MAX_HISTORY_MESSAGES:]
    return mapped


def resolve_model(model: str) -> str:
    return MODEL_ALIASES.get(model, model)


def main() -> None:
    bot.run()


if __name__ == "__main__":
    main()
