using System.Text.Json.Serialization;

namespace TaoWindows;

internal sealed record TaoReadState(
    [property: JsonPropertyName("revision")] long Revision,
    [property: JsonPropertyName("chats")] List<TaoReadPosition> Chats);
internal sealed record TaoReadPosition(
    [property: JsonPropertyName("peer_account_id")] string ChatId,
    [property: JsonPropertyName("server_sequence")] long Position,
    [property: JsonPropertyName("unread")] bool Unread);
