using System.Text.Json;
using Microsoft.Data.Sqlite;

namespace TaoWindows;

/**
 * One reading of a chat (or of one thread) for the screen: its newest messages and everything their rows show, so that
 * the UI thread opens nothing. <c>Quoted</c> holds the originals of its replies that are outside <c>Messages</c>.
 */
internal sealed record TaoChatPage(
    long Version,
    IReadOnlyList<TaoStoredMessage> Messages,
    bool HasOlder,
    IReadOnlyList<TaoStoredMessage> Quoted,
    IReadOnlyDictionary<string, TaoReplyTo> Replies,
    IReadOnlySet<string> Deleted,
    IReadOnlySet<string> InOtherChat,
    IReadOnlyDictionary<string, TaoForwardedFrom> Forwards,
    IReadOnlyDictionary<string, TaoCallRecord> Calls,
    IReadOnlyDictionary<string, TaoCallSummaryView> Summaries,
    string? UnreadRootId,
    bool UnreadIsReply);

/**
 * Chats read in pages (docs/client.md "Windows"): the newest top-level messages first, older ones as the person scrolls up,
 * and nothing at all while the chat has not changed. Triggers count the changes of each chat (chat_changes), so no writer
 * has to remember to.
 */
internal sealed partial class TaoLocalStore
{
    /** Tables that describe one message by its message_id; a change in any of them is a change of the message's chat. */
    private static readonly string[] MessageDetailTables =
    [
        "message_aliases", "message_threads", "message_button_replies", "message_secret_requests", "message_origins",
        "message_contact_cards", "message_locations", "message_forwards", "message_calls", "message_call_summaries", "message_replies", "message_attachments",
        "message_reactions", "message_edits", "message_read_receipts", "answered_bot_messages",
    ];

    /** The schema of the change counter: a table and, for each table the timeline shows, three triggers. */
    internal static string ChatChangesSchema()
    {
        var sql = new System.Text.StringBuilder();
        sql.Append("CREATE TABLE IF NOT EXISTS chat_changes(chat_id TEXT PRIMARY KEY, version INTEGER NOT NULL);\n");
        void Trigger(string table, string action, string chat) => sql.Append(
            "CREATE TRIGGER IF NOT EXISTS chat_changed_" + table + "_" + action.ToLowerInvariant() + " AFTER " + action + " ON " + table + " BEGIN "
            + "INSERT INTO chat_changes(chat_id, version) SELECT chat.id, 0 FROM (" + chat + ") AS chat"
            + " WHERE chat.id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM chat_changes c WHERE c.chat_id = chat.id); "
            + "UPDATE chat_changes SET version = version + 1 WHERE chat_id IN (" + chat + "); END;\n");
        foreach (var action in new[] { "INSERT", "UPDATE", "DELETE" })
        {
            var row = action == "DELETE" ? "OLD" : "NEW";
            Trigger("messages", action, "SELECT " + row + ".contact_id AS id");
            Trigger("deleted_messages", action, "SELECT " + row + ".contact_id AS id");
            foreach (var table in MessageDetailTables)
                Trigger(table, action, "SELECT m.contact_id AS id FROM messages m WHERE m.message_id = " + row + ".message_id");
            Trigger("answered_secret_requests", action,
                "SELECT m.contact_id AS id FROM messages m JOIN message_secret_requests s ON s.message_id = m.message_id WHERE s.request_id = " + row + ".request_id");
        }
        return sql.ToString();
    }

    private static async Task InitializeChatChangesAsync(SqliteConnection connection, CancellationToken cancellationToken)
    {
        await using var command = connection.CreateCommand();
        command.CommandText = ChatChangesSchema();
        await command.ExecuteNonQueryAsync(cancellationToken);
    }

    /** How often the chat changed; compared, never shown. 0 for a chat nothing was ever written to. */
    internal async Task<long> GetChatVersionAsync(string contactId, CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        return await ChatVersionAsync(connection, contactId, cancellationToken);
    }

    /** The same for all chats together. */
    internal async Task<long> GetChangesAsync(CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var command = connection.CreateCommand();
        command.CommandText = "SELECT COALESCE(SUM(version), 0) FROM chat_changes;";
        return Convert.ToInt64(await command.ExecuteScalarAsync(cancellationToken));
    }

    private static async Task<long> ChatVersionAsync(SqliteConnection connection, string contactId, CancellationToken cancellationToken)
    {
        await using var command = connection.CreateCommand();
        command.CommandText = "SELECT version FROM chat_changes WHERE chat_id = $chat;";
        command.Parameters.AddWithValue("$chat", contactId);
        return await command.ExecuteScalarAsync(cancellationToken) is long version ? version : 0;
    }

    internal async Task<bool> HasMessagesAsync(string contactId, CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        await using var command = connection.CreateCommand();
        command.CommandText = "SELECT EXISTS(SELECT 1 FROM messages WHERE contact_id = $chat);";
        command.Parameters.AddWithValue("$chat", contactId);
        return Convert.ToInt64(await command.ExecuteScalarAsync(cancellationToken)) != 0;
    }

    /** One message by any of its ids; null when this chat does not hold it. */
    internal async Task<TaoStoredMessage?> GetMessageAsync(string contactId, string messageId, CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        var ids = await MessageIdsAsync(connection, contactId, [messageId], cancellationToken);
        return ids.Count == 0 ? null : (await ReadMessagesAsync(connection, contactId, ids, cancellationToken)).FirstOrDefault();
    }

    /**
     * The newest <paramref name="limit"/> top-level messages of the chat, or null when its version is still
     * <paramref name="known"/>. The page grows, up to <paramref name="most"/>, to hold the first unread message
     * (<paramref name="toUnread"/>) and the one named by <paramref name="reach"/>.
     */
    internal async Task<TaoChatPage?> GetChatPageAsync(string contactId, int limit, long? known = null, bool toUnread = false,
        string? reach = null, int most = 1000, CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        // Read before the rows: a change made meanwhile is seen as one the next time.
        var version = await ChatVersionAsync(connection, contactId, cancellationToken);
        if (known == version) return null;
        var anchor = (await GetUnreadAsync(contactId)).Anchor;
        var unreadRoot = anchor is null ? null : await RootOfAsync(connection, contactId, anchor, cancellationToken);
        if (toUnread && unreadRoot is not null)
        {
            var depth = await DepthAsync(connection, contactId, unreadRoot, cancellationToken);
            if (depth > 0) limit = Math.Max(limit, Math.Min(most, depth + 10));
        }
        if (reach is not null && await RootOfAsync(connection, contactId, reach, cancellationToken) is { } reached)
        {
            var depth = await DepthAsync(connection, contactId, reached, cancellationToken);
            if (depth > 0) limit = Math.Max(limit, depth + 10);
        }
        var ids = new List<string>();
        await using (var command = connection.CreateCommand())
        {
            command.CommandText = """
                SELECT m.message_id FROM messages m
                LEFT JOIN message_threads t ON t.message_id = m.message_id
                WHERE m.contact_id = $chat AND t.thread_root_id IS NULL
                ORDER BY CASE WHEN m.sent_at < 100000000000 THEN m.sent_at * 1000 ELSE m.sent_at END DESC, m.message_id DESC
                LIMIT $limit;
                """;
            command.Parameters.AddWithValue("$chat", contactId);
            command.Parameters.AddWithValue("$limit", limit + 1);
            await using var reader = await command.ExecuteReaderAsync(cancellationToken);
            while (await reader.ReadAsync(cancellationToken)) ids.Add(reader.GetString(0));
        }
        var hasOlder = ids.Count > limit;
        if (hasOlder) ids.RemoveAt(ids.Count - 1);
        var page = await FillPageAsync(connection, contactId, version, ids, hasOlder, unreadRoot, cancellationToken);
        return page with { UnreadIsReply = unreadRoot is not null && unreadRoot != anchor };
    }

    /** A thread: its root and every reply; no messages when the root is not here. */
    internal async Task<TaoChatPage> GetThreadPageAsync(string contactId, string rootMessageId, CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        var version = await ChatVersionAsync(connection, contactId, cancellationToken);
        var page = await FillPageAsync(connection, contactId, version,
            await ThreadIdsAsync(connection, contactId, rootMessageId, cancellationToken), hasOlder: false, unreadRoot: null, cancellationToken);
        return page with { Messages = RootFirst(page.Messages, rootMessageId) };
    }

    internal async Task<IReadOnlyList<TaoStoredMessage>> GetThreadMessagesAsync(
        string contactId, string rootMessageId, CancellationToken cancellationToken = default)
    {
        await using var connection = await OpenAsync(cancellationToken);
        var ids = await ThreadIdsAsync(connection, contactId, rootMessageId, cancellationToken);
        return ids.Count == 0 ? [] : RootFirst(await ReadMessagesAsync(connection, contactId, ids, cancellationToken), rootMessageId);
    }

    private static List<TaoStoredMessage> RootFirst(IReadOnlyList<TaoStoredMessage> messages, string rootMessageId)
    {
        bool IsRoot(TaoStoredMessage message) => message.MessageId == rootMessageId || message.ClientMessageId == rootMessageId
            || message.TransportMessageId == rootMessageId;
        return messages.OrderBy(message => IsRoot(message) ? 0 : 1).ToList();
    }

    private static async Task<List<string>> ThreadIdsAsync(SqliteConnection connection, string contactId, string rootMessageId, CancellationToken cancellationToken)
    {
        var ids = new List<string>();
        await using var command = connection.CreateCommand();
        command.CommandText = """
            WITH root AS (
                SELECT m.message_id AS id, a.client_message_id AS client, a.transport_message_id AS transport
                FROM messages m LEFT JOIN message_aliases a ON a.message_id = m.message_id
                WHERE m.contact_id = $chat
                  AND (m.message_id = $root OR a.client_message_id = $root OR a.transport_message_id = $root)
                LIMIT 1)
            SELECT id FROM root
            UNION
            SELECT m.message_id FROM messages m JOIN message_threads t ON t.message_id = m.message_id
            WHERE m.contact_id = $chat
              AND t.thread_root_id IN (SELECT id FROM root UNION SELECT client FROM root UNION SELECT transport FROM root);
            """;
        command.Parameters.AddWithValue("$chat", contactId);
        command.Parameters.AddWithValue("$root", rootMessageId);
        await using var reader = await command.ExecuteReaderAsync(cancellationToken);
        while (await reader.ReadAsync(cancellationToken)) ids.Add(reader.GetString(0));
        return ids;
    }

    /** The stored ids of the messages of this chat that any of <paramref name="ids"/> names. */
    private static async Task<List<string>> MessageIdsAsync(SqliteConnection connection, string contactId, IReadOnlyCollection<string> ids, CancellationToken cancellationToken)
    {
        var found = new List<string>();
        if (ids.Count == 0) return found;
        await using var command = connection.CreateCommand();
        command.CommandText = """
            WITH wanted AS (SELECT value AS id FROM json_each($ids))
            SELECT m.message_id FROM messages m WHERE m.contact_id = $chat AND m.message_id IN (
                SELECT id FROM wanted
                UNION SELECT message_id FROM message_aliases WHERE client_message_id IN (SELECT id FROM wanted)
                UNION SELECT message_id FROM message_aliases WHERE transport_message_id IN (SELECT id FROM wanted));
            """;
        command.Parameters.AddWithValue("$chat", contactId);
        command.Parameters.AddWithValue("$ids", JsonSerializer.Serialize(ids));
        await using var reader = await command.ExecuteReaderAsync(cancellationToken);
        while (await reader.ReadAsync(cancellationToken)) found.Add(reader.GetString(0));
        return found;
    }

    /** The top-level message <paramref name="messageId"/> stands under: itself, or the root of its thread. */
    private static async Task<string?> RootOfAsync(SqliteConnection connection, string contactId, string messageId, CancellationToken cancellationToken)
    {
        var own = (await MessageIdsAsync(connection, contactId, [messageId], cancellationToken)).FirstOrDefault();
        if (own is null) return null;
        await using var command = connection.CreateCommand();
        command.CommandText = "SELECT thread_root_id FROM message_threads WHERE message_id = $id AND thread_root_id IS NOT NULL;";
        command.Parameters.AddWithValue("$id", own);
        if (await command.ExecuteScalarAsync(cancellationToken) is not string root) return own;
        return (await MessageIdsAsync(connection, contactId, [root], cancellationToken)).FirstOrDefault();
    }

    /** How many top-level messages, itself included, the chat has from <paramref name="messageId"/> on; 0 when it is not one of them. */
    private static async Task<int> DepthAsync(SqliteConnection connection, string contactId, string messageId, CancellationToken cancellationToken)
    {
        await using var command = connection.CreateCommand();
        command.CommandText = """
            WITH top AS (
                SELECT m.message_id AS id, CASE WHEN m.sent_at < 100000000000 THEN m.sent_at * 1000 ELSE m.sent_at END AS at
                FROM messages m LEFT JOIN message_threads t ON t.message_id = m.message_id
                WHERE m.contact_id = $chat AND t.thread_root_id IS NULL)
            SELECT count(*) FROM top, (SELECT id AS mark_id, at AS mark_at FROM top WHERE id = $id) AS mark
            WHERE top.at > mark.mark_at OR (top.at = mark.mark_at AND top.id >= mark.mark_id);
            """;
        command.Parameters.AddWithValue("$chat", contactId);
        command.Parameters.AddWithValue("$id", messageId);
        return Convert.ToInt32(await command.ExecuteScalarAsync(cancellationToken));
    }

    private async Task<TaoChatPage> FillPageAsync(SqliteConnection connection, string contactId, long version, IReadOnlyList<string> ids,
        bool hasOlder, string? unreadRoot, CancellationToken cancellationToken)
    {
        var messages = await ReadMessagesAsync(connection, contactId, ids, cancellationToken);
        var replies = await DetailsAsync<TaoReplyTo>(connection, "message_replies", "reply_to_json", ids, cancellationToken);
        var forwards = await DetailsAsync<TaoForwardedFrom>(connection, "message_forwards", "author_json", ids, cancellationToken);
        var calls = await DetailsAsync<TaoCallRecord>(connection, "message_calls", "call_json", ids, cancellationToken);
        var summaries = new Dictionary<string, TaoCallSummaryView>(StringComparer.Ordinal);
        foreach (var (id, summary) in await DetailsAsync<TaoCallSummary>(connection, "message_call_summaries", "summary_json", ids, cancellationToken))
        {
            var shown = await MessageIdsAsync(connection, contactId, summary.Artifacts, cancellationToken);
            summaries[id] = new(summary.Title, shown.Count == 0 ? [] : TaoCallTiles.Chips(summary, await ReadMessagesAsync(connection, contactId, shown, cancellationToken)));
        }
        var quotedIds = replies.Values.Select(reply => reply.MessageId).Distinct(StringComparer.Ordinal).ToList();
        IReadOnlyList<TaoStoredMessage> quoted = [];
        IReadOnlySet<string> deleted = new HashSet<string>(StringComparer.Ordinal);
        var elsewhere = new HashSet<string>(StringComparer.Ordinal);
        if (quotedIds.Count > 0)
        {
            var held = new HashSet<string>(ids, StringComparer.Ordinal);
            var originals = (await MessageIdsAsync(connection, contactId, quotedIds, cancellationToken)).Where(id => !held.Contains(id)).ToList();
            if (originals.Count > 0) quoted = await ReadMessagesAsync(connection, contactId, originals, cancellationToken);
            deleted = await GetDeletedMessageIdsAsync(contactId, cancellationToken);
            foreach (var id in quotedIds)
                if (await IsMessageInOtherChatAsync(contactId, id, cancellationToken)) elsewhere.Add(id);
        }
        return new TaoChatPage(version, messages, hasOlder, quoted, replies, deleted, elsewhere, forwards, calls, summaries, unreadRoot, UnreadIsReply: false);
    }

    /** One sealed JSON column kept per message, for the messages asked about. The table and column are this file's own names. */
    private static async Task<Dictionary<string, T>> DetailsAsync<T>(SqliteConnection connection, string table, string column,
        IReadOnlyCollection<string> ids, CancellationToken cancellationToken) where T : class
    {
        var details = new Dictionary<string, T>(StringComparer.Ordinal);
        await using var command = connection.CreateCommand();
        command.CommandText = "SELECT message_id, tsl_open('" + table + "." + column + "', " + column + ") FROM " + table
            + " WHERE message_id IN (SELECT value FROM json_each($ids));";
        command.Parameters.AddWithValue("$ids", JsonSerializer.Serialize(ids));
        await using var reader = await command.ExecuteReaderAsync(cancellationToken);
        while (await reader.ReadAsync(cancellationToken))
        {
            if (reader.IsDBNull(1)) continue;
            if (JsonSerializer.Deserialize<T>(reader.GetString(1)) is { } value) details[reader.GetString(0)] = value;
        }
        return details;
    }
}
