using System.Net;
using System.Text.Json;
using TaoWindows;

/** docs/client.md "Account spaces", "Several accounts", "Signing out": the registry, and that an erase takes one account only. */
internal static class TaoAccountSpaceTests
{
    private const string Other = "abcdefghij012345";
    private const string Third = "0123456789abcdef";

    internal static void Run()
    {
        var process = TaoLocalSeal.Process; // Erasing a store key forgets the tests' process key too; the other tests still need it.
        try
        {
            Slots();
            Registry();
            UnreadableRegistry();
            Others();
            MissingIdentity();
            EraseKeepsTheOthers();
            EraseOfTheLast();
            Launch();
            Facts();
            ServerLinks();
            SignOut();
        }
        finally { TaoLocalSeal.Process = process; }
        Console.WriteLine("Accounts: registry, spaces, erasing one of several and signing out passed.");
    }

    /** A Credential Vault in memory. */
    private sealed class Vault : ITaoKeyVault
    {
        internal readonly Dictionary<(string Slot, string AccountId), string> Entries = new();
        internal bool Answers = true;

        public string Read(string slot, string accountId) => Entries.TryGetValue((slot, accountId), out var export)
            ? export : throw new System.Runtime.InteropServices.COMException("Element not found.", unchecked((int)0x80070490));
        public void Save(string slot, string accountId, string export) => Entries[(slot, accountId)] = export;
        public void Remove(string slot, string accountId) => Entries.Remove((slot, accountId));
        public void RemoveAll(string slot)
        {
            foreach (var key in Entries.Keys.Where(key => key.Slot == slot).ToList()) Entries.Remove(key);
        }
        public IReadOnlySet<string>? Slots() => Answers ? Entries.Keys.Select(key => key.Slot).ToHashSet() : null;
    }

    /** A PC of its own: LocalState, TempState and settings in a temporary folder. */
    private sealed class Pc : IDisposable
    {
        private readonly string _root = Directory.CreateTempSubdirectory("taos-accounts-").FullName;
        internal readonly Vault Vault = new();
        internal string Local => Path.Combine(_root, "LocalState");
        internal string Temporary => Path.Combine(_root, "TempState");
        internal TaoAccountRegistryFile Registry { get; }
        internal TaoSettingValues Settings { get; }

        internal Pc()
        {
            Directory.CreateDirectory(Local);
            Directory.CreateDirectory(Temporary);
            Registry = new TaoAccountRegistryFile(Local);
            Settings = new TaoSettingValues(Path.Combine(Local, "settings.json"));
        }

        internal TaoSpace Space(string slot) => new(slot, Local, Temporary, Settings, Vault, Registry);

        /** An account with its keys, settings, store key and files. */
        internal TaoSpace Account(string slot, string accountId)
        {
            var space = Space(slot);
            Vault.Save(slot, accountId, "keys of " + accountId);
            space.Settings["account-id"] = accountId;
            space.Settings["device-id"] = "windows-" + accountId;
            space.Settings["server-url"] = "https://" + accountId + ".example";
            _ = TaoLocalStoreKey.LoadOrCreate(space.Folder);
            File.WriteAllText(Path.Combine(space.Folder, "tao-1.db"), accountId);
            Directory.CreateDirectory(Path.Combine(space.Folder, "encrypted-files", "x"));
            File.WriteAllText(Path.Combine(space.Folder, "encrypted-files", "x", "file"), accountId);
            File.WriteAllText(Path.Combine(space.TemporaryFolder, accountId + ".txt"), accountId);
            Check(Registry.Update(registry => registry.Recording(slot, "https://" + accountId + ".example", accountId, "windows-" + accountId), create: true), "recorded");
            return space;
        }

        internal void Whole(string slot, string accountId, string what)
        {
            var space = Space(slot);
            Check(Vault.Entries.ContainsKey((slot, accountId)), what + ": keys");
            Check(space.Settings["account-id"] as string == accountId, what + ": settings");
            Check(File.Exists(Path.Combine(space.Folder, TaoLocalStoreKey.FileName)), what + ": store key");
            Check(File.ReadAllText(Path.Combine(space.Folder, "tao-1.db")) == accountId, what + ": database");
            Check(File.Exists(Path.Combine(space.Folder, "encrypted-files", "x", "file")), what + ": files");
            Check(File.Exists(Path.Combine(space.TemporaryFolder, accountId + ".txt")), what + ": temporary files");
        }

        public void Dispose()
        {
            try { Directory.Delete(_root, recursive: true); }
            catch (IOException) { }
        }
    }

    private static void Slots()
    {
        Check(TaoAccountSlot.IsValid("primary") && TaoAccountSlot.IsValid(TaoAccountSlot.New()), "slots");
        Check(new[] { null, "", "..", "primary2", "ABCDEFGHIJ012345", "abcdefghij01234", "abcdefghij01234\\" }.All(slot => !TaoAccountSlot.IsValid(slot)), "not slots");
        Check(TaoAccountSlot.Folder("root", "primary") == "root", "the primary space stays where it was");
        Check(TaoAccountSlot.Folder("root", Other) == Path.Combine("root", "spaces", Other), "another space's folder");
        Check(TaoAccountRegistry.Limit == 5, "five accounts");
    }

    private static void Registry()
    {
        using var pc = new Pc();
        Check(pc.Registry.Read().State == TaoRegistryState.None, "no registry");
        Check(!pc.Registry.Update(registry => registry with { Active = Other }), "nothing is started without create");
        pc.Account("primary", "anna");
        pc.Account(Other, "work");
        var known = pc.Registry.Read().Registry ?? throw new InvalidOperationException("registry");
        Check(known.Ordered.Select(space => space.Slot).SequenceEqual(["primary", Other]) && known.Active == "primary", "order and the shown one");
        Check(known.Of("primary")!.Title == "anna" && known.Of(Other)!.Title == "work", "names without names");
        var tag = known.Of(Other)!.PushTag;
        pc.Registry.Update(registry => registry.Recording(Other, "https://new.example", "work", "windows-2", "Work"));
        known = pc.Registry.Read().Registry!;
        Check(known.Of(Other) is { ServerUrl: "https://new.example", DeviceId: "windows-2", Title: "Work" } moved && moved.PushTag == tag, "the same account keeps its tag");
        pc.Registry.Update(registry => registry.With(Other, space => space with { LocalName = "Office" }));
        Check(pc.Registry.Read().Registry!.Of(Other)!.Title == "Office", "the person's own name goes first");
        Check(!File.ReadAllText(Path.Combine(pc.Local, TaoAccountRegistryFile.FileName)).Contains("Office", StringComparison.Ordinal), "the file is sealed");
        Check(pc.Registry.Read().Registry!.Reordering([Other, "primary"]).Ordered[0].Slot == Other, "reordered");
        Check(pc.Registry.Read().Registry!.Removing("primary").Active == Other, "another one is shown after a removal");
    }

    private static void UnreadableRegistry()
    {
        using var pc = new Pc();
        pc.Account("primary", "anna");
        var path = Path.Combine(pc.Local, TaoAccountRegistryFile.FileName);
        File.WriteAllText(path, "damaged");
        Check(pc.Registry.Read() is (TaoRegistryState.Unreadable, null), "unreadable");
        Check(!pc.Registry.Update(registry => registry with { Active = Other }, create: true), "not replaced");
        pc.Registry.Remove("primary", keepingOthers: true);
        Check(File.ReadAllText(path) == "damaged", "an unreadable registry is left as it is");
    }

    private static void Others()
    {
        using var pc = new Pc();
        var anna = pc.Account("primary", "anna");
        Check(!anna.MayHaveOthers(), "alone");
        pc.Vault.Answers = false;
        Check(anna.MayHaveOthers(), "a vault that does not answer rules nothing out");
        pc.Vault.Answers = true;
        var work = pc.Account(Other, "work");
        Check(anna.MayHaveOthers() && work.MayHaveOthers(), "two");
        pc.Vault.RemoveAll(Other);
        Check(anna.MayHaveOthers(), "the registry alone says so");
        File.WriteAllText(Path.Combine(pc.Local, TaoAccountRegistryFile.FileName), "damaged");
        Check(anna.MayHaveOthers(), "without the registry the folder says so");
        Directory.Delete(work.Folder, recursive: true);
        Check(!anna.MayHaveOthers(), "nothing says so");
    }

    private static void MissingIdentity()
    {
        using var pc = new Pc();
        Check(pc.Space("primary").WithoutIdentity(recorded: false) == TaoSpace.Launch.FirstRun, "a new PC");
        var anna = pc.Account("primary", "anna");
        pc.Vault.RemoveAll("primary");
        Check(anna.WithoutIdentity(recorded: true) == TaoSpace.Launch.Damaged, "the registry names it and its keys are gone");
        pc.Vault.Answers = false;
        Check(anna.WithoutIdentity(recorded: true) == TaoSpace.Launch.Damaged, "no answer is not no account");
        pc.Vault.Answers = true;
        pc.Settings.Remove("account-id");
        Check(anna.WithoutIdentity(recorded: false) == TaoSpace.Launch.FirstRun, "an earlier build let the account go");
        var work = pc.Account(Other, "work");
        work.Settings.Remove("account-id");
        Check(work.WithoutIdentity(recorded: false) == TaoSpace.Launch.Damaged, "its keys are here and its settings are not");
        File.WriteAllText(Path.Combine(pc.Local, TaoAccountRegistryFile.FileName), "damaged");
        Check(anna.WithoutIdentity(recorded: false) == TaoSpace.Launch.Damaged, "an unreadable registry is not no account");
    }

    private static void EraseKeepsTheOthers()
    {
        foreach (var leaving in new[] { "primary", Other })
        {
            using var pc = new Pc();
            pc.Account("primary", "anna");
            pc.Account(Other, "work");
            pc.Settings["theme"] = "Dark";
            var space = pc.Space(leaving);
            var keeping = space.MayHaveOthers();
            Check(keeping, "two accounts");
            space.Erase(keeping);
            Check(!pc.Vault.Entries.Keys.Any(key => key.Slot == leaving), "its keys went");
            pc.Whole(leaving == "primary" ? Other : "primary", leaving == "primary" ? "work" : "anna", "the other account after " + leaving);
            Check(pc.Registry.Read().Registry is { Spaces.Count: 1 } left && left.Of(leaving) is null, "the registry keeps the other");
            Check(pc.Settings["theme"] as string == "Dark", "the PC's settings stay");
            if (leaving == "primary")
            {
                Check(pc.Settings["account-id"] is null && pc.Settings["device-id"] is null && pc.Settings["server-url"] is null, "the primary account's settings went");
                Check(!File.Exists(Path.Combine(pc.Local, "tao-1.db")) && !Directory.Exists(Path.Combine(pc.Local, "encrypted-files")), "the primary account's files went");
                Check(!File.Exists(Path.Combine(pc.Temporary, "anna.txt")), "the primary account's temporary files went");
            }
            else Check(!Directory.Exists(Path.Combine(pc.Local, "spaces", Other)) && !Directory.Exists(Path.Combine(pc.Temporary, "spaces", Other)), "its folders went");
        }
        // An unreadable registry beside another account: nobody else loses a byte, and the file stays.
        using var damaged = new Pc();
        damaged.Account("primary", "anna");
        damaged.Account(Other, "work");
        var registry = Path.Combine(damaged.Local, TaoAccountRegistryFile.FileName);
        File.WriteAllText(registry, "damaged");
        var primary = damaged.Space("primary");
        primary.Erase(primary.MayHaveOthers());
        damaged.Whole(Other, "work", "beside an unreadable registry");
        Check(File.ReadAllText(registry) == "damaged", "the unreadable registry stays");
    }

    private static void EraseOfTheLast()
    {
        using var pc = new Pc();
        var work = pc.Account(Other, "work");
        Check(!work.MayHaveOthers(), "the last one");
        work.Erase(keepingOthers: false);
        Check(!File.Exists(Path.Combine(pc.Local, TaoAccountRegistryFile.FileName)) && pc.Vault.Entries.Count == 0, "the last one takes the registry");
    }

    private static void Launch()
    {
        Check(TaoSpaces.AtLaunch(null, new HashSet<string>(), primaryRecorded: false).SequenceEqual(["primary"]), "nobody: the first run is the primary space's");
        Check(TaoSpaces.AtLaunch(null, null, primaryRecorded: true).SequenceEqual(["primary"]), "an install before spaces");
        Check(TaoSpaces.AtLaunch(null, new HashSet<string> { "primary", Other }, primaryRecorded: true).SequenceEqual(["primary", Other]), "without a registry the vault names them");
        var known = TaoAccountRegistry.Empty.Recording(Other, "https://a.example", "work", "d1").Recording(Third, "https://b.example", "home", "d2");
        Check(TaoSpaces.AtLaunch(known, new HashSet<string> { Other, Third }, primaryRecorded: false).SequenceEqual([Other, Third]), "the primary account left");
        using var pc = new Pc();
        Directory.CreateDirectory(Path.Combine(pc.Local, "spaces", Other));
        Directory.CreateDirectory(Path.Combine(pc.Local, "spaces", "not ours"));
        var others = TaoAccountRegistry.Empty.Recording("primary", "https://a.example", "anna", "d1");
        Check(TaoSpaces.Leftovers(pc.Local, others, new HashSet<string> { "primary" }, ["primary"]).SequenceEqual([Other]), "a cancelled Add Account");
        Check(TaoSpaces.Leftovers(pc.Local, null, new HashSet<string>(), ["primary"]).Count == 0, "no registry: any folder may be somebody's");
        Check(TaoSpaces.Leftovers(pc.Local, others, null, ["primary"]).Count == 0, "no answer: any folder may be somebody's");
        Check(TaoSpaces.Leftovers(pc.Local, others, new HashSet<string> { Other }, ["primary"]).Count == 0, "an identity owns it");
    }

    private static void Facts()
    {
        using var pc = new Pc();
        Check(ReferenceEquals(pc.Space("primary").Facts, TaoServerFacts.Shared), "the primary account's facts");
        var first = pc.Space(Other);
        var second = pc.Space(Third);
        first.Facts.BundleRequired = true;
        first.ClockOffsetSeconds = 90;
        Check(!second.Facts.BundleRequired && !TaoServerFacts.Shared.BundleRequired, "one server's rules are not another's");
        Check(pc.Space(Other).ClockOffsetSeconds == 90 && second.ClockOffsetSeconds == 0 && pc.Space("primary").ClockOffsetSeconds == 0, "one server's clock is not another's");
    }

    private static void ServerLinks()
    {
        Check(TaoLink.Parse("taos://contact-bundle/abc") is TaoLink.Bundle { Code: "abc", Server: null }, "a contact link without a server");
        Check(TaoLink.Parse("taos://contact-bundle/abc?server=https%3A%2F%2Ftaos.example") is TaoLink.Bundle { Code: "abc", Server: "https://taos.example" }, "a contact link with its server");
        foreach (var value in new[] { "taos://contact-bundle/abc?x=1", "taos://contact-bundle/abc?server=https%3A%2F%2Ftaos.example&x=1", "taos://contact-bundle/abc?server=" })
        {
            var refused = false;
            try { _ = TaoLink.Parse(value); }
            catch (ArgumentException) { refused = true; }
            Check(refused, value);
        }
    }

    private static void SignOut()
    {
        static TaoDevices Devices(string json) => JsonSerializer.Deserialize<TaoDevices>(json)!;
        Check(TaoSignOut.First(Devices("""{"devices":[{"device_id":"a","this_device":true}]}""")) == TaoSignOut.Step.AskLast, "the only device");
        Check(TaoSignOut.First(Devices("""{"devices":[{"device_id":"a","this_device":true},{"device_id":"b","this_device":false}]}""")) == TaoSignOut.Step.Ask, "another device");
        Check(TaoSignOut.First(Devices("""{"devices":[{"device_id":"a","this_device":true},{"device_id":"b","this_device":false,"wipe":{"state":"ordered","ordered_at":1}}]}""")) == TaoSignOut.Step.AskLast,
            "a device that is being erased keeps nothing");
        static Exception Refusal(HttpStatusCode status, string code)
        {
            var error = new HttpRequestException("refused", null, status);
            error.Data["tao-error"] = code;
            return error;
        }
        Check(TaoSignOut.After(Refusal(HttpStatusCode.Forbidden, "device_signed_out"), sent: true) == TaoSignOut.Step.Finished, "the lost answer's repeat");
        Check(TaoSignOut.After(Refusal(HttpStatusCode.Forbidden, "device_signed_out"), sent: false) == TaoSignOut.Step.Failed, "not asked for here: nothing is erased");
        Check(TaoSignOut.After(Refusal(HttpStatusCode.Conflict, "last_device"), sent: true) == TaoSignOut.Step.AskLast, "the list was out of date");
        Check(TaoSignOut.After(Refusal(HttpStatusCode.Forbidden, "device_wiped"), sent: true) == TaoSignOut.Step.Elsewhere, "an order goes first");
        Check(TaoSignOut.After(Refusal(HttpStatusCode.BadRequest, "this account is the server admin"), sent: true) == TaoSignOut.Step.Failed, "refused");
        Check(TaoSignOut.After(new HttpRequestException("no route"), sent: true) == TaoSignOut.Step.Offline, "no answer");
        Check(TaoSignOut.After(new TaskCanceledException(), sent: false) == TaoSignOut.Step.Offline, "a timeout");
    }

    private static void Check(bool condition, string what)
    {
        if (!condition) throw new InvalidOperationException("Accounts: " + what);
    }
}
