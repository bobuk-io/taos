using System.Globalization;

namespace TaoWindows;

internal static class TaoMiniAppText
{
    internal static string Get(string text) => (CultureInfo.CurrentUICulture.TwoLetterISOLanguageName, text) switch
    {
        ("ru", "Apps") => "Приложения",
        ("uk", "Apps") => "Застосунки",
        ("ru", "Pinned Apps") => "Закреплённые",
        ("uk", "Pinned Apps") => "Закріплені",
        ("ru", "Other Apps") => "Другие приложения",
        ("uk", "Other Apps") => "Інші застосунки",
        ("ru", "Pin Mini App") => "Закрепить",
        ("uk", "Pin Mini App") => "Закріпити",
        ("ru", "Unpin Mini App") => "Открепить",
        ("uk", "Unpin Mini App") => "Відкріпити",
        ("ru", "Open") => "Открыть",
        ("uk", "Open") => "Відкрити",
        ("ru", "Close") => "Закрыть",
        ("uk", "Close") => "Закрити",
        ("ru", "No Mini Apps. Apps shared by your subscribed bots will appear here.") => "Здесь появятся приложения ботов, на которых вы подписаны.",
        ("uk", "No Mini Apps. Apps shared by your subscribed bots will appear here.") => "Тут з’являться застосунки ботів, на яких ви підписані.",
        ("ru", "Mini App content and state are readable by the server and bot.") => "Содержимое и данные приложения доступны серверу и боту.",
        ("uk", "Mini App content and state are readable by the server and bot.") => "Вміст і дані застосунку доступні серверу та боту.",
        ("ru", "Edit Apps") => "Изменить",
        ("uk", "Edit Apps") => "Редагувати",
        ("ru", "Done") => "Готово",
        ("uk", "Done") => "Готово",
        ("ru", "Move earlier") => "Передвинуть раньше",
        ("uk", "Move earlier") => "Перемістити раніше",
        ("ru", "Move later") => "Передвинуть дальше",
        ("uk", "Move later") => "Перемістити далі",
        ("ru", "Use the arrows to rearrange icons within a group.") => "Меняйте порядок значков внутри группы стрелками.",
        ("uk", "Use the arrows to rearrange icons within a group.") => "Змінюйте порядок значків усередині групи стрілками.",
        ("ru", "Delete Mini App") => "Удалить приложение",
        ("uk", "Delete Mini App") => "Видалити застосунок",
        ("ru", "Delete") => "Удалить",
        ("uk", "Delete") => "Видалити",
        ("ru", "Cancel") => "Отмена",
        ("uk", "Cancel") => "Скасувати",
        ("ru", "Delete “{0}” and its data for this account on all devices? This cannot be undone.") => "Удалить «{0}» и его данные для этого аккаунта на всех устройствах? Это действие нельзя отменить.",
        ("uk", "Delete “{0}” and its data for this account on all devices? This cannot be undone.") => "Видалити «{0}» та його дані для цього акаунта на всіх пристроях? Цю дію не можна скасувати.",
        _ => text
    };
}
