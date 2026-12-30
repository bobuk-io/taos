//
//  TaoDemoDirector.swift
//  TaoS
//
//  The view side of DEBUG demo mode (spec §11, plan Appendix A): it applies `-TaoSDemoRoute` and the
//  stage flags once the window exists, and reports every flag this build cannot honour yet, so a
//  screenshot script fails loudly instead of capturing the wrong screen.
//
//  The model side (the seed, the scenarios, the stress stream) lives in TaoClientModel.swift.
//

import AppKit
import OSLog
import SwiftUI

extension View {
    /// Applies the DEBUG demo routes to the main window. A no-op in Release, where demo mode is
    /// compiled out entirely. `showsContactInfo` is the window's inspector state, which `info:<name>`
    /// and `-TaoSDemoInspector info` drive (M2).
    func taoDemoRoutes(model: TaoClientModel, showsContactInfo: Binding<Bool>) -> some View {
        #if DEBUG
        modifier(TaoDemoRouteModifier(model: model, showsContactInfo: showsContactInfo))
        #else
        self
        #endif
    }
}

#if DEBUG
/// Everything the demo director can honour **today**. Each later step moves its own routes and flags
/// out of the "not supported yet" list here, in the same commit that implements them.
@MainActor
enum TaoDemoDirector {
    /// Routes the director applies after step M6. `contacts`, `walkie:` and `onboarding:` are iOS
    /// screens that macOS does not have (§3.2); everything else in Appendix A is here.
    static func canApply(_ route: TaoDemoOptions.Route) -> Bool {
        switch route {
        case .chat, .thread, .info, .gallery, .chats, .newChat, .newGroup, .search, .viewer, .threadWindow,
             .settings, .addContact, .myQR:
            return true
        default:
            return false
        }
    }

    /// Flags whose consumer has landed, keyed the way `TaoDemoOptions.rawValues` keys them.
    static let supportedFlags: Set<String> = [
        "Scenario", "Route", "Screen", "Chat", "Appearance", "Error", "Stress", "WindowSize",
        "Inspector", "Stage", "Composer", "Notification",
    ]

    /// The `-TaoSDemoStage` values this build can put on screen. `selectText` is an **iOS** stage
    /// (the Mac selects text in place, §4.14.2) and is reported as such rather than as "not supported
    /// yet", the way `-TaoSDemoOrientation` already is. `table` is the M3 fix round's shot aid;
    /// `skeleton` is M6's sidebar placeholder; `threads` holds the header's Threads popover open.
    static let supportedStages: Set<TaoDemoOptions.Stage> = [
        .hover, .reactionPopover, .table, .dropTarget, .sendItems, .skeleton, .threads, .call, .callIncoming,
        .callNoMicrophone, .callVideo, .callVideoCalling, .callVideoIncoming, .callVideoOff, .callVideoPaused, .callAgent, .callSummary, .memberCard, .focusEditor, .focusEditorSettings,
        .customColours, .customColoursPicker,
    ]

    /// Stages that belong to the other platform: named, never silently ignored.
    static let otherPlatformStages: Set<TaoDemoOptions.Stage> = [.selectText]

    /// Applies what this build supports, then names the rest on stderr.
    static func apply(
        _ options: TaoDemoOptions,
        to model: TaoClientModel,
        showsContactInfo: Binding<Bool>
    ) {
        if let size = options.windowSize {
            resizeMainWindow(to: size)
        }
        if let route = options.route, canApply(route) {
            apply(route, to: model, showsContactInfo: showsContactInfo)
        }
        applyInspector(options, to: model, showsContactInfo: showsContactInfo)
        if options.stage == .focusEditor {
            applyFocusEditorStage(to: model)
        }
        report(options)
    }

    /// `-TaoSDemoStage focusEditor`: the open chat's draft in the focus editor, the caret at its end.
    /// After a beat, like the sheets: a window opened while the main one is still being composited
    /// is not always capturable.
    private static func applyFocusEditorStage(to model: TaoClientModel) {
        guard let contact = model.activeChatContact else {
            warn("-TaoSDemoStage focusEditor needs a chat; none is selected")
            return
        }
        model.setDraftText(
            "Hi! All is well here — I am working on a program that helps me spend more time with my family and friends.\n\n"
                + "Sunday still works for dinner. I will bring the pie, and Masha promised the lemonade.",
            for: contact.id
        )
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            TaoFocusEditorController.shared.open(
                model: model,
                target: .chat(contact.id),
                title: TaoFocusEditorText.windowTitle(contact.displayName),
                selection: nil,
                source: nil
            )
            // The caret is drawn only in the key window of the active app.
            NSApp.activate()
            stage("focusEditor")
        }
    }

    /// `-TaoSDemoInspector info|thread` (Appendix A): which mode the one inspector shows. `info`
    /// wins over an open thread, exactly as the header's ⓘ does (§4.11).
    private static func applyInspector(
        _ options: TaoDemoOptions,
        to model: TaoClientModel,
        showsContactInfo: Binding<Bool>
    ) {
        guard let inspector = options.inspector else { return }
        switch inspector {
        case .info:
            model.closeThread()
            showsContactInfo.wrappedValue = true
            stage("inspector info")
        case .thread:
            guard let contact = model.activeChatContact else {
                warn("-TaoSDemoInspector thread needs a chat; none is selected")
                return
            }
            showsContactInfo.wrappedValue = false
            if model.selectedThreadRootMessage(for: contact.id) == nil {
                guard let root = model.messages(for: contact.id).first(where: { $0.threadSummary != nil }) else {
                    warn("chat '\(contact.displayName)' has no seeded thread root")
                    return
                }
                model.openThread(for: root)
            }
            stage("inspector thread")
        }
    }

    private static func apply(
        _ route: TaoDemoOptions.Route,
        to model: TaoClientModel,
        showsContactInfo: Binding<Bool>
    ) {
        switch route {
        case .chats:
            // The sidebar with nothing selected: the detail shows No Chat Selected (G-29).
            model.selectedContactID = nil
            stage(route.label)
        case .newChat:
            // The sheet hangs off the window root and works with no chat selected (M-APP-02), which
            // is also the state that makes the shot reproducible: the window keeps its own title
            // instead of the seeded chat's, so the shot script can name the window it captures.
            model.selectedContactID = nil
            // A sheet that opens while the window is still being composited leaves the window
            // off-screen for the window server, and `screencapture -l` then refuses it. One extra
            // beat lets the window settle first; the stage line is only printed once it is up, so a
            // shot script still waits for the real thing.
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                model.beginNewChat()
                stage(route.label)
            }
        case .search(let query):
            model.rosterSearchText = query
            stage(route.label)
        case .chat(let name):
            guard let contact = contact(named: name, in: model) else {
                warn("chat '\(name)' is not in the demo cast")
                return
            }
            // The same path a click in the sidebar takes (G-28).
            model.selectedContactID = contact.id
            model.commitRosterSelection(contactID: contact.id)
            stage(route.label)
        case .thread(let name):
            guard let contact = contact(named: name, in: model) else {
                warn("chat '\(name)' is not in the demo cast")
                return
            }
            model.selectedContactID = contact.id
            model.commitRosterSelection(contactID: contact.id)
            guard let root = model.messages(for: contact.id).first(where: { $0.threadSummary != nil }) else {
                warn("chat '\(name)' has no seeded thread root")
                return
            }
            model.openThread(for: root)
            stage(route.label)
        case .viewer(let name):
            // `viewer:<name>` = the chat, plus Quick Look on its newest photo (Appendix A). Only the
            // chat detail can open the panel — it owns the Quick Look host (§4.20) — so the director
            // stops at the selection and `ChatView` prints the stage line once the panel is up.
            guard let contact = contact(named: name, in: model) else {
                warn("chat '\(name)' is not in the demo cast")
                return
            }
            model.selectedContactID = contact.id
            model.commitRosterSelection(contactID: contact.id)
        case .info(let name):
            // Contact Info sits next to its chat (§4.15): select first, then open the inspector.
            guard let contact = contact(named: name, in: model) else {
                warn("chat '\(name)' is not in the demo cast")
                return
            }
            model.selectedContactID = contact.id
            model.commitRosterSelection(contactID: contact.id)
            model.closeThread()
            showsContactInfo.wrappedValue = true
            stage(route.label)
        case .threadWindow:
            // `window:thread` (Appendix A): the detached Thread window on the seeded root. The model
            // update is what the ⧉ button does; the route modifier opens the window afterwards, and
            // the shot script captures it by its title. The route names no chat, so it takes the
            // selected one when that has a thread and otherwise the first chat that does.
            let candidates = [model.activeChatContact].compactMap { $0 } + model.chatListContacts
            let found = candidates.lazy.compactMap { contact in
                model.messages(for: contact.id)
                    .first { $0.threadSummary != nil }
                    .map { (contact, $0) }
            }.first
            guard let (contact, root) = found else {
                warn("window:thread found no chat with a seeded thread root")
                return
            }
            model.selectedContactID = contact.id
            model.openDetachedThread(for: root)
            model.closeThread()
            stage(route.label)
        case .newGroup:
            // docs/group-chats.md §6.4: the admin's New Group sheet, which hangs off the window root
            // like New Chat — with no chat selected and after the same beat, for the same reasons.
            model.selectedContactID = nil
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                model.isPresentingNewGroup = true
                stage(route.label)
            }
        case .addContact, .myQR:
            // Both hang off the window root (M-APP-02) and both are photographed with no chat
            // selected, so the window keeps its own title and the shot script can name it. A sheet
            // presented while the window is still being composited leaves it un-capturable, hence
            // the extra beat — the same rule `newchat` follows.
            model.selectedContactID = nil
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                if case .addContact = route {
                    model.beginAddingContact()
                } else {
                    model.beginSharingContact()
                }
                stage(route.label)
            }
        case .settings(let destination):
            // The tab is chosen the way every door in the app chooses it — by writing the
            // `taos.settingsTab` preference (§3.5) — and `TaoDemoRouteModifier` opens the window.
            // In demo mode that write lands in the `.uidemo` defaults domain (plan §0.3).
            let tab = settingsTab(for: destination)
            // …and that "lands in the `.uidemo` domain" is enforced by the shell, not by the app:
            // `build-mac.sh --demo` overrides the bundle id and `mac-demo-shot.sh` refuses any other
            // one. A DEBUG build carrying the **real** bundle id, run from Xcode with the flag, would
            // write into the owner's preference domain — the one persistent write demo mode makes,
            // and the one thing that contradicts "a hermetic launch never writes" (final audit). The
            // guard puts that invariant in the app, where it belongs.
            if Bundle.main.bundleIdentifier?.hasSuffix(".uidemo") == true {
                UserDefaults.standard.set(tab.rawValue, forKey: "taos.settingsTab")
            } else {
                fputs("TaoS demo: settings tab '\(tab.rawValue)' not applied — this build is not the "
                    + ".uidemo demo product, and demo mode never writes the owner's preferences.\n", stderr)
            }
            // §4.18's shot is the section **after** Export — the white card and its a11y label. In
            // demo mode the payload is a placeholder, never a key export.
            if tab == .account {
                Task { await model.createTransferQR() }
            }
            stage(route.label)
        case .gallery:
            // The gallery replaces the window's content in `TaoDemoRouteModifier`; there is nothing
            // to drive in the model for it.
            break
        default:
            warn("route '\(route.label)' is not supported yet")
        }
    }

    /// `settings:<tab or destination>` (Appendix A). The four macOS tabs are named directly; the iOS
    /// destinations that name a *room* rather than a tab resolve to the tab that holds it on the Mac
    /// (§4.16.3): Connection & Activity, Storage, Server and Server Info all live in Advanced.
    static func settingsTab(for destination: String?) -> TaoSettingsTab {
        guard let destination = destination?.lowercased() else { return .general }
        if let tab = TaoSettingsTab(rawValue: destination) {
            return tab
        }
        switch destination {
        case "connection", "activity", "storage", "server", "serverinfo", "server-info":
            return .advanced
        case "profile":
            return .general
        case "transfer", "identity":
            return .account
        default:
            warn("settings destination '\(destination)' is not a macOS tab; showing General")
            return .general
        }
    }

    private static func contact(named name: String, in model: TaoClientModel) -> TaoContact? {
        model.contacts.first { $0.displayName.localizedCaseInsensitiveCompare(name) == .orderedSame }
            ?? model.contacts.first { $0.displayName.localizedCaseInsensitiveContains(name) }
    }

    /// Everything this launch asked for and this build did not honour, one message per line.
    private static func report(
        _ options: TaoDemoOptions,
        arguments: [String] = Array(CommandLine.arguments.dropFirst())
    ) {
        for message in warnings(for: options, arguments: arguments) {
            warn(message)
        }
    }

    /// The report as data, so the tests pin it: one line per flag whose consumer has not landed or
    /// whose value did not parse, one per route flag that lost to a higher-precedence spelling, and
    /// one per `-TaoSDemo…` argument the parser never read at all (a misspelled flag *name* never
    /// reaches `rawValues`, so only a walk over argv can see it).
    static func warnings(for options: TaoDemoOptions, arguments: [String]) -> [String] {
        var messages: [String] = []
        for (flag, value) in options.rawValues.sorted(by: { $0.key < $1.key }) {
            // The route flags are reported together, once, by `routeWarnings`.
            if TaoDemoOptions.routeFlags.contains(flag) {
                continue
            }
            if !supportedFlags.contains(flag) {
                messages.append("flag '-TaoSDemo\(flag)' (\(value)) is not supported yet")
                continue
            }
            switch flag {
            case "Scenario" where TaoDemoOptions.Scenario(rawValue: value.lowercased()) == nil:
                messages.append("scenario '\(value)' is not a scenario; using family")
            case "Appearance" where options.appearance == nil:
                messages.append("appearance '\(value)' is not light or dark")
            case "WindowSize" where options.windowSize == nil:
                messages.append("window size '\(value)' is not <width>x<height>")
            case "Stage":
                guard let stage = options.stage else {
                    messages.append("stage '\(value)' is not a stage")
                    break
                }
                if otherPlatformStages.contains(stage) {
                    messages.append("stage '\(value)' is an iOS demo stage and does nothing on macOS")
                } else if !supportedStages.contains(stage) {
                    messages.append("stage '\(value)' is not supported yet")
                }
            default:
                break
            }
        }
        return messages + routeWarnings(options) + argumentWarnings(arguments, options: options)
    }

    /// `-TaoSDemoRoute` / `-TaoSDemoScreen` / `-TaoSDemoChat` name one screen between them: the
    /// winner is reported if it cannot be parsed or applied, each loser because it was dropped.
    private static func routeWarnings(_ options: TaoDemoOptions) -> [String] {
        let given = TaoDemoOptions.routeFlags.filter { options.rawValues[$0] != nil }
        guard let winner = given.first, let text = options.rawValues[winner] else { return [] }
        var messages = given.dropFirst().map { loser in
            "flag '-TaoSDemo\(loser)' (\(options.rawValues[loser] ?? "")) is ignored; -TaoSDemo\(winner) wins"
        }
        guard let route = options.route else {
            messages.append("route '\(text)' is not a route")
            return messages
        }
        if !canApply(route) {
            messages.append("route '\(route.label)' is not supported yet")
        }
        return messages
    }

    /// Walks the launch arguments for anything that *looks* like a demo flag and was not read:
    /// a misspelled name (`-TaoSDemoScreeen`), a flag of the other platform, or a known flag written
    /// so that it never reached the argument domain (`--TaoSDemoRoute`, `-TaoSDemoRoute` with no
    /// value). Without this a typo runs the default screen and the shot script captures it happily.
    private static func argumentWarnings(_ arguments: [String], options: TaoDemoOptions) -> [String] {
        var messages: [String] = []
        for argument in arguments {
            guard let name = demoFlagName(argument) else { continue }
            let match = TaoDemoOptions.knownFlags.first { $0.lowercased() == name.lowercased() }
            guard let flag = match else {
                if TaoDemoOptions.otherPlatformFlags.contains(where: { $0.lowercased() == name.lowercased() }) {
                    messages.append("flag '\(argument)' is an iOS demo flag and does nothing on macOS")
                } else {
                    messages.append("flag '\(argument)' is not a demo flag")
                }
                continue
            }
            // `Mode` and `LegacyChrome` are read elsewhere (launch environment / TaoUI), so they
            // never appear in `rawValues`; every other known flag must have been parsed.
            if TaoDemoOptions.parsedFlags.contains(flag), options.rawValues[flag] == nil {
                messages.append(
                    "flag '\(argument)' was not read; pass it as '-TaoSDemo\(flag) <value>' with one leading dash"
                )
            }
        }
        return messages
    }

    /// The part after `-TaoSDemo` of an argument that means to be a demo flag, however it is spelled
    /// (`--TaoS_Demo-Route` counts; the bare `-TaoSDemo` gives ""). `nil` for anything else,
    /// including flag *values*, which never start with a dash.
    private static func demoFlagName(_ argument: String) -> String? {
        guard argument.hasPrefix("-") else { return nil }
        let normalized = String(argument.drop { !$0.isLetter && !$0.isNumber })
            .filter { $0 != "_" && $0 != "-" }
        guard normalized.lowercased().hasPrefix("taosdemo") else { return nil }
        return String(normalized.dropFirst("taosdemo".count))
    }

    /// A macOS app started through LaunchServices has no terminal, so the same line also goes to the
    /// unified log, where a shot script can read it back:
    ///
    ///     log show --last 2m --predicate 'subsystem == "TaoS.demo"' --style compact
    static let log = Logger(subsystem: "TaoS.demo", category: "director")

    static func warn(_ message: String) {
        fputs("TaoS demo: \(message)\n", stderr)
        log.error("TaoS demo: \(message, privacy: .public)")
    }

    private static var reportedStages: Set<String> = []

    /// Names the root that actually reached the screen, once per distinct description. A shot script
    /// waits for this line (`mac-demo-shot.sh --expect`, `ios-shot.sh --expect`) instead of trusting a
    /// fixed sleep: in the 0c review round five iPhone screenshots turned out to be the previous
    /// screen, and nothing in the logs could tell them apart. Later steps add their own markers for
    /// the screens they put on stage.
    static func stage(_ description: String) {
        guard reportedStages.insert(description).inserted else { return }
        fputs("TaoS demo: stage \(description)\n", stderr)
        log.notice("TaoS demo: stage \(description, privacy: .public)")
    }

    /// `-TaoSDemoWindowSize 1280x800`: the macOS screenshot matrix (spec §11.4) is shot at a fixed
    /// content size, so the shots of two steps line up pixel for pixel.
    private static func resizeMainWindow(to size: TaoDemoOptions.WindowSize) {
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil }) else { return }
        window.setContentSize(NSSize(width: size.width, height: size.height))
        window.center()
    }
}

/// The two bubble stages of M3 (`-TaoSDemoStage hover|reactionPopover`, Appendix A). The hover bar
/// and the quick-reaction popover only exist under a pointer, which a screenshot has not got, so the
/// timeline asks this which bubble to put them on.
@MainActor
enum TaoDemoBubbleStage {
    private static var stage: TaoDemoOptions.Stage? {
        guard let stage = TaoClientLaunchEnvironment.current.demoOptions?.stage,
              stage == .hover || stage == .reactionPopover || stage == .table else { return nil }
        return stage
    }

    /// The bubble the stage acts on: the unread anchor when the chat has one — that is the message
    /// the spec names (Mom's "Are you coming at 7?") — otherwise the newest incoming message with
    /// text.
    static func stagedMessageID(messages: [TaoChatMessage], bandAnchor: UUID?) -> UUID? {
        guard let stage, stage != .table else { return nil }
        if let bandAnchor, messages.contains(where: { $0.id == bandAnchor }) {
            return bandAnchor
        }
        return messages.last { !$0.isOutgoing && !$0.parsedMessage.text.isEmpty }?.id
    }

    /// True when the stage also opens the quick-reaction popover.
    static var opensReactionPopover: Bool {
        stage == .reactionPopover
    }

    /// `-TaoSDemoStage table`: the message the timeline should park on — the newest one whose text
    /// holds a markdown table (a header row and its `---|---` separator).
    static func tableMessageID(messages: [TaoChatMessage]) -> UUID? {
        guard stage == .table else { return nil }
        return messages.last { message in
            let lines = message.parsedMessage.text.split(separator: "\n", omittingEmptySubsequences: false)
            return lines.contains { line in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                return trimmed.hasPrefix("|") && trimmed.contains("---")
            }
        }?.id
    }

    /// The marker a shot script waits for (`mac-demo-shot.sh --expect`).
    static var name: String? {
        stage?.rawValue
    }
}

/// The two drop stages of M5 (`-TaoSDemoStage dropTarget|sendItems`, Appendix A). A screenshot has
/// no Finder to drag out of, so `dropTarget` pins the highlight on and `sendItems` writes three files
/// and opens the confirmation the drop would.
@MainActor
enum TaoDemoDropStage {
    private static var stage: TaoDemoOptions.Stage? {
        TaoClientLaunchEnvironment.current.demoOptions?.stage
    }

    /// `dropTarget`: the dashed inset and the "Drop to attach to …" capsule, held on.
    static var isActive: Bool {
        stage == .dropTarget
    }

    static var opensSendItems: Bool {
        stage == .sendItems
    }

    /// The three demo files, written into the same temp store Quick Look uses — purged at launch and
    /// never app state (spec §7.2 G-23, plan §3.2 M4).
    static func itemURLs() async -> [URL]? {
        try? await TaoAttachmentFileStore.shared.urls(for: TaoClientModel.demoDropItems())
    }
}

/// `-TaoSDemoRoute viewer:<name>` (Appendix A, M4): Quick Look on that chat's newest photo. The panel
/// belongs to the chat detail, which is where this is read.
@MainActor
enum TaoDemoMediaStage {
    static var contactName: String? {
        guard case .viewer(let name) = TaoClientLaunchEnvironment.current.demoOptions?.route else {
            return nil
        }
        return name
    }

    static func label(_ name: String) -> String {
        "viewer:\(name)"
    }
}

/// Runs the director once, after the first layout pass, so the window and the roster list exist.
/// `-TaoSDemoRoute gallery` is the one route that is not a state change but a different root: it
/// replaces the window's content with the design-system gallery.
struct TaoDemoRouteModifier: ViewModifier {
    let model: TaoClientModel
    let showsContactInfo: Binding<Bool>
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @State private var didRun = false

    /// `nil` unless this launch asked for `-TaoSDemoRoute gallery[:section]`.
    private var gallerySection: String?? {
        guard case .gallery(let section) = TaoClientLaunchEnvironment.current.demoOptions?.route else {
            return nil
        }
        return .some(section)
    }

    func body(content: Content) -> some View {
        Group {
            if let section = gallerySection {
                TaoDemoGallery(section: section)
            } else {
                content.onAppear { TaoDemoDirector.stage("app") }
            }
        }
        // A gated capture (plan §0.3) never activates the app, and AppKit then draws every control
        // — row titles, the sidebar selection, prominent buttons — in its inactive appearance. The
        // screenshots have to show what the user sees while using the app, so demo mode pins the
        // active look, exactly as the 0c gallery already does.
        .environment(\.appearsActive, true)
        .task {
            guard !didRun, let options = TaoClientLaunchEnvironment.current.demoOptions else { return }
            didRun = true
            // One turn of the run loop: `NavigationSplitView` needs its window before a route can
            // resize it or commit a selection into the sidebar's `List`.
            try? await Task.sleep(nanoseconds: 250_000_000)
            TaoDemoDirector.apply(options, to: model, showsContactInfo: showsContactInfo)
            // `window:thread` needs a scene action, which only a view has (M5).
            if case .threadWindow = options.route, model.detachedThreadRootMessageID != nil {
                openWindow(id: TaoWindowIdentifiers.thread)
            }
            // …and so does `settings:<tab>` (M6): the tab itself was written to the preference the
            // Settings window reads, so opening it lands on the right one.
            if case .settings = options.route {
                openSettings()
            }
        }
    }
}

// MARK: - `-TaoSDemoRoute gallery` (step 0c)

/// The design-system gallery: every token of design-spec §10 rendered once, so a screenshot proves
/// the shared file rather than a screen that happens to use it. Captured in light and dark, with
/// Increase Contrast (the IC columns of §2.1) and with `-TaoSDemoLegacyChrome YES` (the iOS 18
/// branches of §10.7, which no installed simulator runtime could show otherwise).
///
/// Layout rules, so one screenshot can carry the whole system: every row wraps (no horizontal
/// scrolling anywhere), a wide viewport gets two or three columns, and the whole page is scaled down
/// to the viewport height when it would not otherwise fit — which is what happens on an iPhone.
struct TaoDemoGallery: View {
    /// `nil` = the whole page; otherwise the one section named by `-TaoSDemoRoute gallery:<section>`,
    /// which is how a phone screenshot stays readable.
    let section: String?

    @State private var contentHeight: CGFloat = 0

    init(section: String? = nil) {
        self.section = section
    }

    /// The section names `gallery:<section>` accepts, in page order.
    static let sectionNames = ["colours", "avatars", "bubbles", "enso", "glass", "dates"]

    private static let reference: Date = {
        var components = DateComponents()
        components.year = 2026
        components.month = 3
        components.day = 12
        components.hour = 14
        components.minute = 5
        return Calendar.current.date(from: components) ?? Date(timeIntervalSince1970: 1_773_324_300)
    }()

    var body: some View {
        GeometryReader { proxy in
            let scale = contentHeight > 0 ? min(1, proxy.size.height / contentHeight) : 1
            page(columns: columnCount(for: proxy.size.width))
                .frame(width: proxy.size.width, alignment: .topLeading)
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
                .scaleEffect(scale, anchor: .top)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .background(TaoUIColor.chatBackground)
        .ignoresSafeArea(edges: .bottom)
        .onAppear { TaoDemoDirector.stage(stageDescription) }
    }

    /// What the shot scripts wait for (`--expect "stage gallery:avatars"`), so a capture can never
    /// again be saved while a different screen is still on the display.
    private var stageDescription: String {
        let chrome = TaoUIRuntime.forceLegacyChrome ? "legacy" : "glass"
        guard let section else { return "gallery:all chrome=\(chrome)" }
        guard let index = selectedSection else { return "gallery:unknown-\(section) chrome=\(chrome)" }
        return "gallery:\(TaoDemoGallery.sectionNames[index]) chrome=\(chrome)"
    }

    private func columnCount(for width: CGFloat) -> Int {
        if selectedSection != nil { return 1 }
        if width >= 1400 { return 3 }
        if width >= 880 { return 2 }
        return 1
    }

    /// Which sections each column carries, balanced by eye so no column runs far past the others.
    /// A single-section page is always one column.
    private func groups(columns: Int) -> [[Int]] {
        if let index = selectedSection {
            return [[index]]
        }
        switch columns {
        case 3: return [[0, 5], [1], [2, 3, 4]]
        case 2: return [[0, 1], [2, 3, 4, 5]]
        default: return [[0, 1, 2, 3, 4, 5]]
        }
    }

    private var selectedSection: Int? {
        guard let section else { return nil }
        return TaoDemoGallery.sectionNames.firstIndex { $0 == section.lowercased() }
    }

    private func page(columns: Int) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            header
            HStack(alignment: .top, spacing: 24) {
                ForEach(Array(groups(columns: columns).enumerated()), id: \.offset) { _, indices in
                    VStack(alignment: .leading, spacing: 24) {
                        ForEach(indices, id: \.self) { index in
                            sectionView(index)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(20)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("TaoS design system")
                .font(.title2.bold())
                .fontDesign(.serif)
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(TaoUIColor.incomingSecondary)
        }
        .foregroundStyle(TaoUIColor.incomingText)
    }

    private var subtitle: String {
        let chrome = TaoUIRuntime.forceLegacyChrome
            ? "Legacy chrome — the iOS 18 / Reduce Transparency branches"
            : "Liquid Glass — the 26 branches"
        guard let section else { return chrome }
        guard selectedSection != nil else { return "\(chrome) · unknown section '\(section)'" }
        return chrome
    }

    @ViewBuilder
    private func sectionView(_ index: Int) -> some View {
        switch index {
        case 0: section("Colour tokens — §10.1") { colours }
        case 1: section("Avatars — §10.2 / §2.2") { avatars }
        case 2: section("Bubbles & grouping — §10.3 / §2.5") { bubbles }
        case 3: section("Ensō — §10.3 / §2.9") { enso }
        case 4: section("Glass & materials — §10.7 / §2.6") { glass }
        default: section("Dates & durations — §10.5") { dates }
        }
    }

    @ViewBuilder
    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.headline)
                .foregroundStyle(TaoUIColor.incomingText)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(TaoUIColor.incomingSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Colours

    private enum Swatch: Identifiable {
        case fill(String, Color)
        case text(String, Color, Color)

        var id: String {
            switch self {
            case .fill(let name, _), .text(let name, _, _): return name
            }
        }
    }

    private var swatches: [Swatch] {
        [
            .fill("accentFill", TaoUIColor.accentFill),
            .text("accentText", TaoUIColor.accentText, TaoUIColor.chatBackground),
            .fill("outgoingBubble", TaoUIColor.outgoingBubble),
            .text("outgoingText", TaoUIColor.outgoingText, TaoUIColor.outgoingBubble),
            .text("outgoingSecondary", TaoUIColor.outgoingSecondary, TaoUIColor.outgoingBubble),
            .fill("incomingBubble", TaoUIColor.incomingBubble),
            .fill("incomingStroke", TaoUIColor.incomingStroke),
            .text("incomingText", TaoUIColor.incomingText, TaoUIColor.incomingBubble),
            .text("incomingSecondary", TaoUIColor.incomingSecondary, TaoUIColor.incomingBubble),
            .fill("chatBackground", TaoUIColor.chatBackground),
            .fill("bannerBackground", TaoUIColor.bannerBackground),
            .fill("bannerStroke", TaoUIColor.bannerStroke),
            .fill("unreadBandFill", TaoUIColor.unreadBandFill),
            .fill("unreadBandHairline", TaoUIColor.unreadBandHairline),
            .fill("highlightFlash", TaoUIColor.highlightFlash),
            .fill("kindBadgeFill", TaoUIColor.kindBadgeFill),
            .text("kindBadgeText", TaoUIColor.kindBadgeText, TaoUIColor.kindBadgeFill),
            .text("draftLabel", TaoUIColor.draftLabel, TaoUIColor.incomingBubble),
            .fill("reactionChipFill", TaoUIColor.reactionChipFill),
            .fill("reactionChipMineFill", TaoUIColor.reactionChipMineFill),
            .fill("reactionChipMineStroke", TaoUIColor.reactionChipMineStroke),
            .fill("codeBackground(in)", TaoUIColor.codeBackground(outgoing: false)),
            .fill("codeBackground(out)", TaoUIColor.codeBackground(outgoing: true)),
            .fill("online", TaoUIColor.online),
            .fill("connecting", TaoUIColor.connecting),
            .fill("offline", TaoUIColor.offline),
            .fill("recording", TaoUIColor.recording),
            .fill("mediaOverlay", TaoUIColor.mediaOverlay),
            .fill("qrCard", TaoUIColor.qrCard),
            .fill("mediaViewerBackground", TaoUIColor.mediaViewerBackground),
        ]
    }

    private var colours: some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 108, maximum: 190), spacing: 8)],
            alignment: .leading,
            spacing: 8
        ) {
            ForEach(swatches) { swatch in
                VStack(alignment: .leading, spacing: 3) {
                    ZStack {
                        // Every chip sits on paper first, so the tokens with an alpha channel show
                        // the colour the app actually composites.
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(TaoUIColor.chatBackground)
                        switch swatch {
                        case .fill(_, let color):
                            RoundedRectangle(cornerRadius: 7, style: .continuous).fill(color)
                        case .text(_, let color, let backdrop):
                            RoundedRectangle(cornerRadius: 7, style: .continuous).fill(backdrop)
                            Text("Aa 14:05").font(.caption.monospacedDigit()).foregroundStyle(color)
                        }
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .stroke(Color.primary.opacity(0.10), lineWidth: 0.5)
                    }
                    .frame(height: 34)
                    Text(swatch.id)
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(TaoUIColor.incomingSecondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.65)
                }
            }
        }
    }

    // MARK: Avatars

    private struct GalleryPerson {
        let name: String
        let seed: String
    }

    private static let cast: [GalleryPerson] = [
        GalleryPerson(name: "Mom", seed: "acct-mom-01"),
        GalleryPerson(name: "Dad", seed: "acct-dad-02"),
        GalleryPerson(name: "Grandma Lena", seed: "acct-lena-03"),
        GalleryPerson(name: "Uncle Pete", seed: "acct-pete-04"),
        GalleryPerson(name: "Masha", seed: "acct-masha-05"),
        GalleryPerson(name: "Weather", seed: "acct-weather-06"),
    ]

    private var avatars: some View {
        VStack(alignment: .leading, spacing: 12) {
            avatarRow(
                "circle — every size of §2.2",
                sizes: [20, 24, 28, 32, 40, 52, 60, 64, 72, 88, 96],
                shape: .circle,
                online: false
            )
            avatarRow(
                "squircle (bots) — radius 0.28 × size",
                sizes: [24, 32, 40, 52, 72, 96],
                shape: .squircle,
                online: false
            )
            avatarRow(
                "presence dot max(7, size × 0.34), bottom-trailing, on the corner arc",
                sizes: [24, 32, 40, 52, 72],
                shape: .squircle,
                online: true
            )
            avatarRow(
                "the same dot on a circle",
                sizes: [24, 32, 40, 52, 72],
                shape: .circle,
                online: true
            )
        }
    }

    private func avatarRow(
        _ text: String,
        sizes: [CGFloat],
        shape: TaoUIAvatarShape,
        online: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            caption(text)
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 102), spacing: 6)],
                alignment: .leading,
                spacing: 6
            ) {
                ForEach(Array(sizes.enumerated()), id: \.offset) { index, size in
                    let person = TaoDemoGallery.cast[index % TaoDemoGallery.cast.count]
                    VStack(spacing: 3) {
                        Spacer(minLength: 0)
                        TaoUIAvatar(
                            image: nil,
                            name: person.name,
                            seed: person.seed,
                            size: size,
                            shape: shape,
                            isOnline: online
                        )
                        Text("\(Int(size))")
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundStyle(TaoUIColor.incomingSecondary)
                    }
                    .frame(height: 112)
                }
            }
        }
    }

    // MARK: Bubbles

    private var bubbles: some View {
        VStack(alignment: .leading, spacing: 14) {
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 230, maximum: 300), spacing: 12)],
                alignment: .leading,
                spacing: 12
            ) {
                bubbleSample("incoming, tail", text: "Are you coming at 7?", outgoing: false, tail: .leading)
                bubbleSample("incoming, no tail", text: "Tickets are in my bag", outgoing: false, tail: .none)
                bubbleSample("outgoing, tail", text: "See you at 7", outgoing: true, tail: .trailing)
                bubbleSample("outgoing, no tail", text: "On my way", outgoing: true, tail: .none)
            }
            VStack(alignment: .leading, spacing: 6) {
                caption("grouped run — 2 pt inside a group, 10 pt between, tail on the last bubble only")
                VStack(alignment: .trailing, spacing: TaoUIMetrics.groupSpacing) {
                    bubble("Picking Masha up now", outgoing: true, tail: .none)
                    bubble("Traffic is fine", outgoing: true, tail: .none)
                    bubble("Home in ten minutes", outgoing: true, tail: .trailing)
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.bottom, TaoUIMetrics.betweenGroups - TaoUIMetrics.groupSpacing)
                VStack(alignment: .leading, spacing: TaoUIMetrics.groupSpacing) {
                    bubble("Thank you!", outgoing: false, tail: .none)
                    bubble("Dinner is ready", outgoing: false, tail: .leading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 190, maximum: 300), spacing: 12)],
                alignment: .leading,
                spacing: 12
            ) {
                VStack(alignment: .leading, spacing: 6) {
                    caption("media only — clipped, tail included")
                    LinearGradient(
                        colors: [Color.orange, Color.pink, Color.purple],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    .frame(width: 170, height: 112)
                    .overlay(alignment: .bottomTrailing) {
                        Text("14:05")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(TaoUIColor.mediaOverlay, in: Capsule())
                            .padding(6)
                    }
                    .taoBubble(isOutgoing: false, tail: .leading, isMediaOnly: true)
                }
                VStack(alignment: .leading, spacing: 6) {
                    caption("highlightFlash — the 1.2 s jump flash")
                    bubbleBody("Jumped to this message", outgoing: false)
                        .taoBubble(isOutgoing: false, tail: .leading, highlighted: true)
                }
            }
        }
    }

    private func bubbleSample(_ title: String, text: String, outgoing: Bool, tail: TaoUIBubbleTail) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            caption(title)
            bubble(text, outgoing: outgoing, tail: tail)
                .frame(maxWidth: .infinity, alignment: outgoing ? .trailing : .leading)
        }
    }

    private func bubble(_ text: String, outgoing: Bool, tail: TaoUIBubbleTail) -> some View {
        bubbleBody(text, outgoing: outgoing)
            .taoBubble(isOutgoing: outgoing, tail: tail)
    }

    private func bubbleBody(_ text: String, outgoing: Bool) -> some View {
        Text(text)
            .font(.body)
            .foregroundStyle(outgoing ? TaoUIColor.outgoingText : TaoUIColor.incomingText)
            .padding(TaoUIMetrics.bubblePadding)
            .frame(maxWidth: 200, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Ensō

    private var enso: some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 130), spacing: 10)],
            alignment: .leading,
            spacing: 10
        ) {
            ForEach([24, 64, 120], id: \.self) { size in
                ensoCell(size: CGFloat(size), label: "\(size) · secondary") {
                    TaoEnsoMark(size: CGFloat(size)).foregroundStyle(.secondary)
                }
            }
            ensoCell(size: 120, label: "120 · accentText") {
                TaoEnsoMark(size: 120).foregroundStyle(TaoUIColor.accentText)
            }
        }
    }

    private func ensoCell<Mark: View>(
        size: CGFloat,
        label: String,
        @ViewBuilder mark: () -> Mark
    ) -> some View {
        VStack(spacing: 6) {
            Spacer(minLength: 0)
            mark()
            Text(label)
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(TaoUIColor.incomingSecondary)
        }
        .frame(height: 146)
    }

    // MARK: Glass

    private var glass: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "pin.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(TaoUIColor.accentText)
                VStack(alignment: .leading, spacing: 0) {
                    Text("Pinned 2 of 3")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(TaoUIColor.accentText)
                    Text("Bring the tickets")
                        .font(.subheadline)
                        .foregroundStyle(TaoUIColor.incomingText)
                }
                Image(systemName: "list.bullet")
                    .font(.system(size: 12))
                    .foregroundStyle(TaoUIColor.accentText)
            }
            .padding(.horizontal, 12)
            .frame(height: TaoUIMetrics.pinnedBarHeight)
            .taoGlass(Capsule())

            HStack(spacing: 12) {
                Image(systemName: "chevron.down")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(TaoUIColor.accentText)
                    .frame(width: TaoUIMetrics.jumpButton, height: TaoUIMetrics.jumpButton)
                    .taoGlass(Circle(), interactive: true)

                TaoUIGlassGroup(spacing: 8) {
                    HStack(spacing: 8) {
                        ForEach(["face.smiling", "arrowshape.turn.up.left", "ellipsis"], id: \.self) { symbol in
                            Image(systemName: symbol)
                                .font(.system(size: 13))
                                .foregroundStyle(TaoUIColor.accentText)
                                .frame(width: 28, height: 28)
                                .taoGlass(Circle(), interactive: true)
                        }
                    }
                }

                Text("Today")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(TaoUIColor.incomingSecondary)
                    .padding(.horizontal, 10)
                    .frame(height: TaoUIMetrics.dayCapsuleHeight)
                    .taoGlass(Capsule(), shadow: false)
            }

            HStack(spacing: 12) {
                Button("Send") {}
                    .taoProminentButtonStyle()
                Button {
                } label: {
                    Label("Talk", systemImage: "person.wave.2.fill")
                }
                .taoGlassButtonStyle()
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text("Pinned.")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(TaoUIColor.incomingText)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .taoGlass(Capsule())
            }

            HStack(spacing: 8) {
                Image(systemName: "circle.fill")
                    .font(.system(size: 8))
                    .foregroundStyle(TaoUIColor.recording)
                Text("0:07")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(TaoUIColor.incomingText)
                Text("Release to send · drag away to cancel")
                    .font(.caption)
                    .foregroundStyle(TaoUIColor.incomingSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            .padding(.horizontal, 12)
            .frame(height: 32)
            .taoGlass(Capsule(), tint: Color.red.opacity(0.12), shadow: false)
        }
        #if os(macOS)
        // A gated demo capture (plan §0.3) launches with `open -n -g` and never activates the app,
        // because activating it would pull the owner out of their full-screen Space. AppKit then
        // draws `.borderedProminent` / `.glassProminent` in their inactive appearance — grey capsule,
        // grey label — and the shot would not evidence §2.1's "white on accentFill" rule. This is
        // DEBUG demo-only presentation of an already-correct control; the app itself never sets it.
        .environment(\.appearsActive, true)
        #endif
    }

    // MARK: Dates

    private var dates: some View {
        let calendar = Calendar.current
        let now = TaoDemoGallery.reference
        let samples: [(String, Date)] = [
            ("today", now.addingTimeInterval(-3600)),
            ("yesterday", calendar.date(byAdding: .day, value: -1, to: now) ?? now),
            ("3 days", calendar.date(byAdding: .day, value: -3, to: now) ?? now),
            ("same year", calendar.date(byAdding: .day, value: -40, to: now) ?? now),
            ("older", calendar.date(byAdding: .day, value: -400, to: now) ?? now),
        ]
        return VStack(alignment: .leading, spacing: 5) {
            ForEach(samples, id: \.0) { label, date in
                HStack(spacing: 8) {
                    Text(label)
                        .frame(width: 62, alignment: .leading)
                        .foregroundStyle(TaoUIColor.incomingSecondary)
                    Text(TaoUIDate.rowTimestamp(date, now: now))
                        .frame(width: 86, alignment: .leading)
                        .foregroundStyle(TaoUIColor.incomingText)
                    Text(TaoUIDate.daySeparator(date, now: now))
                        .foregroundStyle(TaoUIColor.incomingText)
                    Spacer(minLength: 0)
                }
                .font(.system(size: 10, design: .monospaced))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            }
            HStack(spacing: 8) {
                Text("duration")
                    .frame(width: 62, alignment: .leading)
                    .foregroundStyle(TaoUIColor.incomingSecondary)
                Text("\(TaoUIDate.duration(7))  ·  \(TaoUIDate.duration(760))  ·  \(TaoUIDate.duration(3723))")
                    .foregroundStyle(TaoUIColor.incomingText)
                Spacer(minLength: 0)
            }
            .font(.system(size: 10, design: .monospaced))
        }
    }
}
#endif
