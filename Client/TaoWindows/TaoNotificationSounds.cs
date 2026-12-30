namespace TaoWindows;

/// <summary>
/// TaoS's notification sounds (docs/protocol.md "Notification sounds", docs/notification-sounds.json):
/// 18 built-in wooden-fish chimes (2 for people circles, 16 for bots). Files live under
/// <c>Assets\Sounds\tao_&lt;id with '-' as '_'&gt;.wav</c>.
/// </summary>
internal static class TaoNotificationSounds
{
    internal sealed record Sound(string Id, bool ForBots)
    {
        internal string FileName => $"tao_{Id.Replace('-', '_')}.wav";
    }

    internal const string Family = "family";
    internal const string Friends = "friends";
    internal const string BotDefault = "rise";

    internal static readonly IReadOnlyList<Sound> All =
    [
        new("family", false),
        new("friends", false),
        new("rise", true),
        new("ladder", true),
        new("high-ladder", true),
        new("repeat-step", true),
        new("question", true),
        new("swing", true),
        new("long-short", true),
        new("short-long", true),
        new("low-fish", true),
        new("run", true),
        new("down-to-d", true),
        new("fifth-up", true),
        new("woodpecker", true),
        new("grace-up", true),
        new("two-tones", true),
        new("e-g-e", true),
    ];

    private static readonly Dictionary<string, Sound> ById = All.ToDictionary(sound => sound.Id, StringComparer.Ordinal);

    /** The catalog sound for <paramref name="id"/>, or null for an unknown id. */
    internal static Sound? Of(string? id) => id is not null && ById.TryGetValue(id, out var sound) ? sound : null;

    /** Keeps a catalog id sent by the roster/account, drops unknown values to null. */
    internal static string? Parse(string? value)
    {
        var trimmed = value?.Trim();
        return trimmed is { Length: > 0 } && ById.ContainsKey(trimmed) ? trimmed : null;
    }

    /** Picks the sound for a sender: roster/account sound if known, else 'rise' for bots and 'family' for everyone else. */
    internal static Sound Choose(string? contactSound, bool isBot) =>
        Of(contactSound) ?? ById[isBot ? BotDefault : Family];

    /** Asset relative file name for <paramref name="id"/> (e.g. "tao_high_ladder.wav"). */
    internal static string FileName(string id) => $"tao_{id.Replace('-', '_')}.wav";
}
