from __future__ import annotations

import random
from typing import Any, Protocol

from .app import Bot, Chat

DICE_BUTTONS = [
    ("⚀ 1", "1"),
    ("⚁ 2", "2"),
    ("⚂ 3", "3"),
    ("⚃ 4", "4"),
    ("⚄ 5", "5"),
    ("⚅ 6", "6"),
]

bot = Bot(
    description="Run a TaoS riddle bot.",
    device_id="riddle-bot-device",
    label="Riddle Bot",
    state_file="/private/tmp/tao-riddle-bot.json",
    env_prefix="TAO_RIDDLE",
)
pending_answers: dict[str, int] = {}


class RandomNumberGenerator(Protocol):
    def randint(self, start: int, end: int) -> int: ...


rng: RandomNumberGenerator = random.SystemRandom()


@bot.startup
def load_pending_answers(state: dict[str, Any]) -> None:
    pending_answers.clear()
    pending_answers.update(answer_map(state.get("pending_answers")))


@bot.persist
def persist_pending_answers() -> dict[str, Any]:
    return {"pending_answers": pending_answers}


@bot.message
def riddle(chat: Chat) -> bytes:
    reply_text = reply_for_text(chat.account_id, chat.text, pending_answers, rng)
    print(f"riddled {chat.message.envelope.message_id}: {chat.text}", flush=True)
    return chat.reply(reply_text)


def reply_for_text(
    account_id: str,
    text: str,
    answers: dict[str, int],
    number_generator: RandomNumberGenerator,
) -> str:
    guess = parse_guess(text)
    if guess is not None and account_id in answers:
        answer = answers.pop(account_id)
        if guess == answer:
            return f"Correct: {answer}."
        return f"No, it was {answer}."

    answers[account_id] = number_generator.randint(1, 6)
    return guess_prompt()


def guess_prompt() -> str:
    buttons = " ".join(
        f"[{title}|{title}=>{message}]" for title, message in DICE_BUTTONS
    )
    return f"Guess how many?\n:::{buttons}"


def parse_guess(text: str) -> int | None:
    stripped = text.strip()
    if stripped.isdigit():
        parsed = int(stripped)
        return parsed if 1 <= parsed <= 6 else None
    for _, dice_value in DICE_BUTTONS:
        if stripped.endswith(dice_value):
            return int(dice_value)
    return None


def answer_map(value: Any) -> dict[str, int]:
    if not isinstance(value, dict):
        return {}
    answers: dict[str, int] = {}
    for key, raw_answer in value.items():
        if not isinstance(key, str):
            continue
        try:
            answer = int(raw_answer)
        except (TypeError, ValueError):
            continue
        if 1 <= answer <= 6:
            answers[key] = answer
    return answers


def main() -> None:
    bot.run()


if __name__ == "__main__":
    main()
