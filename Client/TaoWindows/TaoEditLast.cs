namespace TaoWindows;

/** docs/client-ui.md §4.10 "Keys": which message ↑ in an empty message field edits. */
internal static class TaoEditLast
{
    /**
     * The newest row that can be edited, or null. An own text that is still on its way, or never arrived, ends the search:
     * the message before it is not the one the person means.
     */
    internal static T? Pick<T>(IReadOnlyList<T> rows, Func<T, bool> canEdit, Func<T, bool> isUnsent) where T : class
    {
        for (var index = rows.Count - 1; index >= 0; index--)
        {
            if (canEdit(rows[index])) return rows[index];
            if (isUnsent(rows[index])) return null;
        }
        return null;
    }
}
