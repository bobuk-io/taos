using System.Globalization;

namespace TaoWindows;

/// <summary>Searches decrypted retained metadata only, without opening or fetching attachment bytes.</summary>
internal static class TaoHistorySearch
{
    internal static IReadOnlyList<TaoStoredMessage> Results(
        IEnumerable<TaoStoredMessage> messages, string query, string? contactId = null)
    {
        query = query.Trim();
        if (query.Length == 0) return [];
        return TaoTimestamp.Order(messages).Reverse()
            .Where(message => (contactId is null || message.ContactId == contactId)
                && CultureInfo.CurrentCulture.CompareInfo.IndexOf(
                    SearchText(message), query, CompareOptions.IgnoreCase | CompareOptions.IgnoreNonSpace) >= 0)
            .ToList();
    }

    internal static TaoStoredMessage? RetainedMatch(IEnumerable<TaoStoredMessage> current, string messageId, string query, string? contactId) =>
        Results(current, query, contactId).FirstOrDefault(message => message.MessageId == messageId);

    internal static string SearchText(TaoStoredMessage message) => string.Join("\n",
        new[] { TaoInlineBotParser.Parse(message.Text).Text }.Concat(
            (message.Attachments ?? []).SelectMany(attachment => new[] { attachment.Filename, attachment.Description ?? "" })));
}

internal static class TaoHistorySearchText
{
    internal static string Get(string text) => (CultureInfo.CurrentUICulture.TwoLetterISOLanguageName, text) switch
    {
        ("ru", "Search messages") => "Поиск сообщений",
        ("uk", "Search messages") => "Пошук повідомлень",
        ("ru", "All chats") => "Все чаты",
        ("uk", "All chats") => "Усі чати",
        ("ru", "Done") => "Готово",
        ("uk", "Done") => "Готово",
        ("ru", "No messages found") => "Сообщения не найдены",
        ("uk", "No messages found") => "Повідомлень не знайдено",
        ("ru", "Could not search local history") => "Не удалось найти сообщения в локальной истории",
        ("uk", "Could not search local history") => "Не вдалося знайти повідомлення в локальній історії",
        ("ru", "Searches decrypted history on this device only. Older messages not retained here cannot be recovered by search.") => "Поиск только в расшифрованной истории на этом устройстве. Старые сообщения, не сохранённые здесь, восстановить поиском нельзя.",
        ("uk", "Searches decrypted history on this device only. Older messages not retained here cannot be recovered by search.") => "Пошук лише в розшифрованій історії на цьому пристрої. Старі повідомлення, не збережені тут, неможливо відновити пошуком.",
        _ => text
    };
}
