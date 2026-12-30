namespace TaoWindows;

/**
 * Whether this launch's full sync (docs/client.md "Startup Sequence": the roster, what the server can do, groups, blocks,
 * history) has been through, and when to try it again. The inbox poll alone never loads those, so a start without the
 * network leaves the sync owed until the connection is back.
 */
internal sealed class TaoFullSync
{
    private static readonly TimeSpan[] Delays =
        [TimeSpan.FromSeconds(15), TimeSpan.FromSeconds(30), TimeSpan.FromMinutes(1), TimeSpan.FromMinutes(2), TimeSpan.FromMinutes(5)];

    private int _failures;
    private DateTimeOffset _notBefore = DateTimeOffset.MinValue;
    private bool _offline;

    internal bool Done { get; private set; }

    internal bool IsDue(DateTimeOffset now) => !Done && now >= _notBefore;

    /** Another account or server: everything is owed again. */
    internal void Reset()
    {
        Done = false;
        _failures = 0;
        _notBefore = DateTimeOffset.MinValue;
        _offline = false;
    }

    internal void Completed()
    {
        Done = true;
        _failures = 0;
        _offline = false;
    }

    internal void Failed(DateTimeOffset now, bool unreachable)
    {
        if (Done) return; // A later sync of the same launch: the poll carries on as before.
        _notBefore = now + Delays[Math.Min(_failures, Delays.Length - 1)];
        _failures++;
        _offline = unreachable;
    }

    /** The inbox was read, or was not: the first answer after a time offline makes an owed sync due at once. */
    internal void InboxPolled(bool reached)
    {
        if (reached && _offline)
        {
            _notBefore = DateTimeOffset.MinValue;
            _failures = 0;
        }
        _offline = !reached;
    }
}
