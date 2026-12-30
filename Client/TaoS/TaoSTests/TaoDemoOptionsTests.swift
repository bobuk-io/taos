//
//  TaoDemoOptionsTests.swift
//  TaoSTests
//
//  The DEBUG demo flag grammar (plan Appendix A). A macOS app launched through LaunchServices has no
//  terminal, so the director's "not supported yet" lines cannot be asserted from a screenshot; these
//  tests pin the parse and the support decision behind them instead. The lines themselves are read
//  back from the unified log (see `TaoDemoDirector.log`).
//

import Foundation
import Testing
@testable import TaoS

@MainActor
struct TaoDemoOptionsTests {

    /// `-TaoSDemo…` launch arguments land in UserDefaults' volatile argument domain; in the app
    /// `fromLaunchArguments` reads them from there and hands them to `fromValues`. The tests use that
    /// seam directly: a `UserDefaults(suiteName:)` would leave a plist behind in the owner's
    /// `~/Library/Preferences` (`removePersistentDomain` empties the domain but keeps the file), and
    /// the test host is unsandboxed.
    ///
    /// Keys are written the way the command line spells them (`TaoSDemoRoute`), so the mapping from
    /// flag to lookup key is part of what the tests pin.
    private func options(_ values: [String: String], demoMode: Bool = true) -> TaoDemoOptions? {
        TaoDemoOptions.fromValues(isDemoMode: demoMode) { values["TaoSDemo" + $0] }
    }

    // MARK: - The gate

    @Test func withoutDemoModeThereAreNoOptions() {
        #expect(options(["TaoSDemoScenario": "family"], demoMode: false) == nil)
    }

    @Test func demoModeAloneIsTheFamilyScenario() throws {
        let parsed = try #require(options([:]))

        #expect(parsed.scenario == .family)
        #expect(parsed.route == nil)
        #expect(parsed.isStress == false)
    }

    // MARK: - Scenarios

    @Test func everyScenarioParses() throws {
        for scenario in TaoDemoOptions.Scenario.allCases {
            let parsed = try #require(options(["TaoSDemoScenario": scenario.rawValue.uppercased()]))
            #expect(parsed.scenario == scenario)
        }
    }

    @Test func anUnknownScenarioFallsBackToFamilyAndIsReported() throws {
        let parsed = try #require(options(["TaoSDemoScenario": "chaos"]))

        #expect(parsed.scenario == .family)
        // Kept verbatim, so the director can name it.
        #expect(parsed.rawValues["Scenario"] == "chaos")
    }

    // MARK: - Routes

    @Test func everyAppendixARouteParses() throws {
        let expected: [(String, TaoDemoOptions.Route)] = [
            ("chats", .chats),
            ("contacts", .contacts),
            ("newchat", .newChat),
            ("newgroup", .newGroup),
            ("addcontact", .addContact),
            ("myqr", .myQR),
            ("gallery", .gallery(nil)),
            ("gallery:avatars", .gallery("avatars")),
            ("settings", .settings(nil)),
            ("settings:audio", .settings("audio")),
            ("window:thread", .threadWindow),
            ("search:gra", .search("gra")),
            ("chat:Mom", .chat("Mom")),
            ("thread:Mom", .thread("Mom")),
            ("info:Weather", .info("Weather")),
            ("viewer:Mom", .viewer("Mom")),
            ("walkie:Mom", .walkie("Mom")),
            ("onboarding:welcome", .onboarding("welcome")),
        ]

        for (text, route) in expected {
            #expect(TaoDemoOptions.parseRoute(text) == route, "route \(text)")
        }
    }

    @Test func aMisspelledRouteIsNotAccepted() {
        #expect(TaoDemoOptions.parseRoute("chatt:Mom") == nil)
        #expect(TaoDemoOptions.parseRoute("chat:") == nil)
        #expect(TaoDemoOptions.parseRoute("window:sidebar") == nil)
    }

    @Test func screenIsAnAliasAndChatIsTheLegacySpelling() throws {
        #expect(try #require(options(["TaoSDemoScreen": "chat:Weather"])).route == .chat("Weather"))
        #expect(try #require(options(["TaoSDemoChat": "Grandma Lena"])).route == .chat("Grandma Lena"))
        // `-TaoSDemoRoute` wins over the alias and the legacy flag.
        let both = try #require(options(["TaoSDemoRoute": "thread:Mom", "TaoSDemoChat": "Dad"]))
        #expect(both.route == .thread("Mom"))
    }

    /// The value that loses is still read, so the director can say it was dropped instead of leaving
    /// the operator with a screenshot of the wrong screen.
    @Test func aDroppedRouteSpellingIsKeptAndReported() throws {
        let parsed = try #require(
            options(["TaoSDemoRoute": "thread:Mom", "TaoSDemoScreen": "chats", "TaoSDemoChat": "Dad"])
        )

        #expect(parsed.route == .thread("Mom"))
        #expect(parsed.rawValues["Screen"] == "chats")
        #expect(parsed.rawValues["Chat"] == "Dad")

        let messages = TaoDemoDirector.warnings(for: parsed, arguments: [])
        #expect(messages.contains("flag '-TaoSDemoScreen' (chats) is ignored; -TaoSDemoRoute wins"))
        #expect(messages.contains("flag '-TaoSDemoChat' (Dad) is ignored; -TaoSDemoRoute wins"))
        // The winner is applied in 0b, so it is not reported.
        #expect(!messages.contains { $0.contains("thread:Mom") })
    }

    @Test func aRouteThatDoesNotParseIsReportedOnce() throws {
        let parsed = try #require(options(["TaoSDemoRoute": "chatt:Mom"]))

        #expect(parsed.route == nil)
        #expect(TaoDemoDirector.warnings(for: parsed, arguments: []) == ["route 'chatt:Mom' is not a route"])
    }

    /// M6 gave `settings:`, `addcontact` and `myqr` their routes, so the example is now one of the
    /// iOS-only screens the Mac will never have (Appendix A).
    @Test func aRouteNoStepAppliesYetIsReportedOnce() throws {
        let parsed = try #require(options(["TaoSDemoScreen": "walkie:Mom"]))

        #expect(
            TaoDemoDirector.warnings(for: parsed, arguments: []) == ["route 'walkie:Mom' is not supported yet"]
        )
    }

    @Test func aRouteThatNamesAChatExposesTheName() {
        #expect(TaoDemoOptions.Route.chat("Mom").contactName == "Mom")
        #expect(TaoDemoOptions.Route.thread("Mom").contactName == "Mom")
        #expect(TaoDemoOptions.Route.chats.contactName == nil)
    }

    // MARK: - The flags no step consumes yet

    @Test func everyFlagIsStoredEvenBeforeItsConsumerExists() throws {
        let parsed = try #require(
            options([
                "TaoSDemoRoute": "chat:Mom",
                "TaoSDemoComposer": "editing",
                "TaoSDemoError": "Pin failed: The network connection was lost.",
                "TaoSDemoInspector": "thread",
                "TaoSDemoStage": "reactionPopover",
                "TaoSDemoNotification": "Mom",
                "TaoSDemoStress": "YES",
                "TaoSDemoAppearance": "dark",
                "TaoSDemoWindowSize": "1280x800",
            ])
        )

        #expect(parsed.composer == .editing)
        #expect(parsed.errorMessage == "Pin failed: The network connection was lost.")
        #expect(parsed.inspector == .thread)
        #expect(parsed.stage == .reactionPopover)
        #expect(parsed.notificationContactName == "Mom")
        #expect(parsed.isStress)
        #expect(parsed.appearance == .dark)
        #expect(parsed.windowSize == TaoDemoOptions.WindowSize(width: 1280, height: 800))
    }

    @Test func windowSizeNeedsTwoDimensions() {
        #expect(TaoDemoOptions.parseWindowSize("1280x800") == TaoDemoOptions.WindowSize(width: 1280, height: 800))
        #expect(TaoDemoOptions.parseWindowSize("1280 X 800") == TaoDemoOptions.WindowSize(width: 1280, height: 800))
        #expect(TaoDemoOptions.parseWindowSize("1280") == nil)
        #expect(TaoDemoOptions.parseWindowSize("10x10") == nil)
    }

    /// Step 0b applies the two chat routes, 0c adds `gallery` and M1 adds the three routes of the
    /// chat list; every other one has to be reported rather than silently ignored. A later step
    /// moves its own routes out of this list.
    @Test func onlyTheRoutesOfTheStepsSoFarAreApplied() {
        #expect(TaoDemoDirector.canApply(.chat("Mom")))
        #expect(TaoDemoDirector.canApply(.thread("Mom")))
        #expect(TaoDemoDirector.canApply(.gallery(nil)))
        #expect(TaoDemoDirector.canApply(.gallery("avatars")))
        #expect(TaoDemoOptions.parseRoute("gallery:avatars") == .gallery("avatars"))
        #expect(TaoDemoOptions.parseRoute("gallery") == .gallery(nil))
        // M1: the sidebar, the New Chat sheet and the search field.
        #expect(TaoDemoDirector.canApply(.chats))
        #expect(TaoDemoDirector.canApply(.newChat))
        #expect(TaoDemoDirector.canApply(.search("gra")))
        // M2: Contact Info in the inspector.
        #expect(TaoDemoDirector.canApply(.info("Mom")))
        // M4: Quick Look on a chat's newest photo (Appendix A `viewer:<name>`).
        #expect(TaoDemoDirector.canApply(.viewer("Masha")))
        // M5: the detached Thread window (Appendix A `window:thread`).
        #expect(TaoDemoDirector.canApply(.threadWindow))
        // M6: the Settings window and the two root sheets.
        #expect(TaoDemoDirector.canApply(.settings(nil)))
        #expect(TaoDemoDirector.canApply(.settings("advanced")))
        #expect(TaoDemoDirector.canApply(.addContact))
        #expect(TaoDemoDirector.canApply(.myQR))

        // What is left is the iOS-only half of Appendix A: macOS has no Contacts tab, no
        // Walkie-Talkie and no onboarding (§3.2).
        for route in [TaoDemoOptions.Route.contacts, .walkie("Mom"), .onboarding("welcome")] {
            #expect(!TaoDemoDirector.canApply(route), "route \(route.label) must be reported, not applied")
        }
    }

    @Test func theFlagsWithNoConsumerYetAreNotClaimedAsSupported() {
        // M6 consumes the last one: `-TaoSDemoNotification <name>` (the synthetic response of §3.8),
        // so every parsed flag now has a consumer and the "not yet" list is empty.
        for flag in TaoDemoOptions.parsedFlags {
            #expect(TaoDemoDirector.supportedFlags.contains(flag), "flag \(flag) has a consumer now")
        }
        for flag in ["Scenario", "Route", "Screen", "Chat", "Appearance", "Error", "Stress", "WindowSize"] {
            #expect(TaoDemoDirector.supportedFlags.contains(flag), "flag \(flag) is consumed in 0b")
        }
        // M2 consumes `-TaoSDemoInspector info|thread` (Appendix A).
        #expect(TaoDemoDirector.supportedFlags.contains("Inspector"))
        // M3 consumes the two bubble stages plus `table` (the fix round's aid for the §4.9 table
        // shot); M5 adds the two drop stages and `-TaoSDemoComposer`. `selectText` is an iOS stage
        // and is still reported here (Appendix A).
        #expect(TaoDemoDirector.supportedFlags.contains("Stage"))
        #expect(TaoDemoDirector.supportedFlags.contains("Composer"))
        // M6 adds `skeleton` (the sidebar placeholder of §4.3.2, which no scenario could reach), and
        // the Threads list `threads` (§4.7.2, its popover held open); calls add the call card,
        // talking and ringing (§4.19.1); H1 the member card of the demo's group (docs/group-chats.md §6.11);
        // the focus editor and its settings section (client-ui.md §4.10.1); custom colours' rows and
        // their theme picker (§2.10).
        #expect(
            TaoDemoDirector.supportedStages
                == [.hover, .reactionPopover, .table, .dropTarget, .sendItems, .skeleton, .threads,
                    .call, .callIncoming, .callNoMicrophone, .callVideo, .callVideoCalling,
                    .callVideoIncoming, .callVideoOff, .callVideoPaused, .callAgent, .callSummary, .memberCard,
                    .focusEditor, .focusEditorSettings, .customColours, .customColoursPicker]
        )
        #expect(TaoDemoDirector.otherPlatformStages == [.selectText])
    }

    /// A stage this build cannot put on screen is still named on stderr, so a shot script cannot
    /// take a picture of the wrong screen and call it `mac-13-drop`. `selectText` is the iOS one, and
    /// M6 names it as such rather than as "not supported yet" — it never will be (M5 → M6 audit 1).
    @Test func anIOSOnlyStageIsNamedAsSuch() throws {
        let parsed = try #require(options(["TaoSDemoStage": "selectText"]))
        let warnings = TaoDemoDirector.warnings(for: parsed, arguments: ["-TaoSDemoStage", "selectText"])
        #expect(warnings.contains { $0.contains("selectText") && $0.contains("iOS demo stage") })
        #expect(!warnings.contains { $0.contains("not supported yet") })
    }

    /// …and a value that is not a stage at all is still reported as such.
    @Test func aStageValueThatDoesNotParseIsReported() throws {
        let parsed = try #require(options(["TaoSDemoStage": "nonsense"]))
        let warnings = TaoDemoDirector.warnings(for: parsed, arguments: ["-TaoSDemoStage", "nonsense"])
        #expect(warnings.contains { $0.contains("nonsense") && $0.contains("is not a stage") })
    }

    @Test func aSupportedStageIsNotReported() throws {
        let parsed = try #require(options(["TaoSDemoStage": "hover"]))
        let warnings = TaoDemoDirector.warnings(for: parsed, arguments: ["-TaoSDemoStage", "hover"])
        #expect(warnings.isEmpty, "\(warnings)")
    }

    // MARK: - Flags that are misspelled or never reach the argument domain

    /// The two lists must stay honest with each other: everything the parser reads is a known flag,
    /// and everything the director calls supported is something the parser reads.
    @Test func theFlagListsAgree() {
        for flag in TaoDemoOptions.parsedFlags {
            #expect(TaoDemoOptions.knownFlags.contains(flag), "parsed flag \(flag) is not in knownFlags")
        }
        for flag in TaoDemoDirector.supportedFlags {
            #expect(TaoDemoOptions.parsedFlags.contains(flag), "supported flag \(flag) is not parsed")
        }
        #expect(TaoDemoOptions.knownFlags.contains("Mode"))       // read by TaoClientLaunchEnvironment
        #expect(TaoDemoOptions.knownFlags.contains("LegacyChrome"))  // read by TaoUI in 0c
    }

    /// A typo in the flag *name* never reaches the parser at all: the value stays in the argument
    /// domain under a key nobody reads, and without the argv walk the app would quietly show the
    /// default screen while the shot script captured it as the requested one.
    @Test func aMisspelledFlagNameIsReported() throws {
        let parsed = try #require(options([:]))
        let messages = TaoDemoDirector.warnings(
            for: parsed,
            arguments: ["-TaoSDemoMode", "YES", "-TaoSDemoScreeen", "chats"]
        )

        #expect(messages == ["flag '-TaoSDemoScreeen' is not a demo flag"])
    }

    /// `--TaoSDemoRoute chats` (two dashes) never lands in the argument domain, so the flag is known
    /// but unread.
    @Test func aKnownFlagThatWasNotReadIsReported() throws {
        let parsed = try #require(options([:]))
        let messages = TaoDemoDirector.warnings(for: parsed, arguments: ["--TaoSDemoRoute", "chats"])

        #expect(messages.count == 1)
        #expect(messages[0].contains("--TaoSDemoRoute"))
        #expect(messages[0].contains("was not read"))
    }

    @Test func theOtherPlatformsFlagIsNamedAsSuch() throws {
        let parsed = try #require(options([:]))
        let messages = TaoDemoDirector.warnings(for: parsed, arguments: ["-TaoSDemoOrientation", "landscape"])

        #expect(messages == ["flag '-TaoSDemoOrientation' is an iOS demo flag and does nothing on macOS"])
    }

    /// A launch the build fully honours says nothing — flag values are not mistaken for flags, and
    /// neither are the arguments the shot script always passes.
    @Test func aLaunchThisBuildHonoursIsSilent() throws {
        let parsed = try #require(options(["TaoSDemoRoute": "chat:Mom", "TaoSDemoAppearance": "dark"]))
        let messages = TaoDemoDirector.warnings(
            for: parsed,
            arguments: [
                "-TaoSDemoMode", "YES", "-ApplePersistenceIgnoreState", "YES",
                "-TaoSDemoAppearance", "dark", "-TaoSDemoRoute", "chat:Mom",
            ]
        )

        #expect(messages.isEmpty)
    }
}
