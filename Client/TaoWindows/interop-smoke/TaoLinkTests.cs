using TaoWindows;

internal static class TaoLinkTests
{
    internal static void Run()
    {
        const string own = "AEdMLa1Yg4jfrbvWb5ql3OyCPRVwISKaF20kqsuxIfO";
        var other = new string('B', 43);
        var digits = new string('1', 60);
        Check(TaoLink.Parse("taos://contact-bundle/family_123-abc") is TaoLink.Bundle { Code: "family_123-abc" }, "Contact bundle URI");
        Check(TaoLink.Parse("taos://transfer-account?payload=encoded") is TaoLink.Transfer, "Transfer is staged, never executed by parsing");
        Check(TaoLink.Parse($"taos://safety-code/{own}/{other}/{digits}") is TaoLink.Safety { Digits.Length: 60 }, "Safety QR pairs are preserved");
        Check(TaoLink.Parse("taos://invite?server=https%3A%2F%2Fother.invalid&code=0123456789abcdefghij")
            is TaoLink.Invite { Invitation.Server: "https://other.invalid" }, "Invitation names its server explicitly");
        // The landing page's own link is an invitation too (docs/client.md "Registration by invitation").
        Check(TaoLink.Parse("https://Chat.Example.org:443/invite/0123456789abcdefghij") is TaoLink.Invite { Invitation.Server: "https://chat.example.org" },
            "A pasted or scanned https invitation link names its normalized origin");
        foreach (var bad in new[] { "https://server.invalid/prefix/invite/0123456789abcdefghij", "taos://contact-bundle/a%2Fb", "taos://evil@contact-bundle/abc", "taos://contact-bundle:123/abc", "taos://contact-bundle/abc#secret", "taos://transfer-account?payload=", $"taos://safety-code/{own}/{other}/123", "taos://unknown/a" })
        {
            try { TaoLink.Parse(bad); throw new InvalidOperationException("Malformed/unsupported URI accepted: " + bad); }
            catch (ArgumentException) { }
        }
        Console.WriteLine("TaoS protocol transfer/invite/bundle/safety parsing and malformed/foreign URI rejection passed.");
    }
    private static void Check(bool pass, string message) { if (!pass) throw new InvalidOperationException(message); }
}
