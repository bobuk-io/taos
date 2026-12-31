using TaoWindows;

/** docs/client-ui.md §4.10 "Keys": the message ↑ in an empty field edits. */
internal static class TaoEditLastTests
{
    private sealed record Row(string Id, bool CanEdit = false, bool IsUnsent = false);

    internal static void Run()
    {
        Expect("mine", new("older", CanEdit: true), new("mine", CanEdit: true), new("photo"), new("theirs"));
        Expect(null, new("theirs"), new("photo"));
        Expect(null, new("older", CanEdit: true), new("on its way", IsUnsent: true), new("theirs"));
        Expect("newest", new("failed", IsUnsent: true), new("newest", CanEdit: true));
        Expect(null);
        Console.WriteLine("Edit-last-message tests passed.");
    }

    private static void Expect(string? id, params Row[] rows)
    {
        var picked = TaoEditLast.Pick(rows, row => row.CanEdit, row => row.IsUnsent)?.Id;
        if (picked != id) throw new InvalidOperationException($"↑ must edit {id ?? "nothing"}, not {picked ?? "nothing"}.");
    }
}
