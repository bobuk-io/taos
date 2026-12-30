"""TaoS's notification sounds (docs/protocol.md "Notification sounds"; the catalog is
docs/notification-sounds.json, which a test keeps this copy equal to).

A person's messages knock by their circle (``family``, ``friends``); a bot's with the sound it chose, one
of the ``bot`` sounds, or :data:`DEFAULT_BOT_SOUND`. A bot chooses with ``TaoBot(notification_sound=…)`` or
:meth:`TaoBot.set_notification_sound`.
"""

from __future__ import annotations

from dataclasses import dataclass


@dataclass(frozen=True)
class NotificationSound:
    id: str
    for_: str  # "people" or "bot"
    name: dict[str, str]  # en, ru, uk
    notes: str


NOTIFICATION_SOUNDS: tuple[NotificationSound, ...] = (
    NotificationSound('family', 'people', {"en": 'Family', "ru": 'Семья', "uk": 'Сім’я'}, '(A)G – (D)C'),
    NotificationSound('friends', 'people', {"en": 'Friends', "ru": 'Друзья', "uk": 'Друзі'}, 'C⁷ – G – (D)C'),
    NotificationSound('rise', 'bot', {"en": 'Rise', "ru": 'Подъём', "uk": 'Підйом'}, 'C – G'),
    NotificationSound('ladder', 'bot', {"en": 'Ladder', "ru": 'Лесенка', "uk": 'Драбинка'}, 'C – E – G'),
    NotificationSound('high-ladder', 'bot', {"en": 'High ladder', "ru": 'Высокая лесенка', "uk": 'Висока драбинка'}, 'G – A – C'),
    NotificationSound('repeat-step', 'bot', {"en": 'Repeat and step', "ru": 'Повтор и шаг', "uk": 'Повтор і крок'}, 'E – E – G'),
    NotificationSound('question', 'bot', {"en": 'Question', "ru": 'Вопрос', "uk": 'Питання'}, 'A – E'),
    NotificationSound('swing', 'bot', {"en": 'Swing', "ru": 'Качели', "uk": 'Гойдалка'}, 'G – C – G'),
    NotificationSound('long-short', 'bot', {"en": 'Long, then short', "ru": 'Долгий — короткие', "uk": 'Довгий — короткі'}, 'C … E G'),
    NotificationSound('short-long', 'bot', {"en": 'Short, then long', "ru": 'Короткие — долгий', "uk": 'Короткі — довгий'}, 'E G … C'),
    NotificationSound('low-fish', 'bot', {"en": 'Low fish', "ru": 'Низкая рыба', "uk": 'Низька риба'}, 'G₅ – C'),
    NotificationSound('run', 'bot', {"en": 'Run', "ru": 'Пробежка', "uk": 'Пробіжка'}, 'C D E G'),
    NotificationSound('down-to-d', 'bot', {"en": 'Down to D', "ru": 'Спуск к ре', "uk": 'Спуск до ре'}, 'A G E D'),
    NotificationSound('fifth-up', 'bot', {"en": 'Fifth up', "ru": 'Квинта вверх', "uk": 'Квінта вгору'}, 'D – A'),
    NotificationSound('woodpecker', 'bot', {"en": 'Woodpecker', "ru": 'Дятел', "uk": 'Дятел'}, 'C⁷ ×3'),
    NotificationSound('grace-up', 'bot', {"en": 'Grace note up', "ru": 'Форшлаг вверх', "uk": 'Форшлаг угору'}, '(G)C⁷'),
    NotificationSound('two-tones', 'bot', {"en": 'Two tones', "ru": 'Два тона', "uk": 'Два тони'}, 'E – E⁷'),
    NotificationSound('e-g-e', 'bot', {"en": 'E–G–E', "ru": 'Ми-соль-ми', "uk": 'Мі-соль-мі'}, 'E – G – E'),
)

BOT_NOTIFICATION_SOUNDS: tuple[str, ...] = tuple(sound.id for sound in NOTIFICATION_SOUNDS if sound.for_ == "bot")
DEFAULT_BOT_SOUND = "rise"


def is_bot_sound(sound: str) -> bool:
    """Whether ``sound`` is one a bot may choose."""
    return sound in BOT_NOTIFICATION_SOUNDS
