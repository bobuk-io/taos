//
//  TaoIOSDemoDirector.swift
//  TaoSiOS
//
//  The view side of DEBUG demo mode (design-spec §7.4/§11, plan Appendix A): it reports the flags and
//  routes that have no consumer yet, applies the demo orientation, and drives the launch route into
//  the navigation stack. The model side (options parsing, seed, generated artwork, self-test) lives in
//  TaoIOSModel.swift. Everything in this file is DEBUG-only and compiles out of Release.
//

import SwiftUI
import UIKit

// The one demo helper that is **not** DEBUG-only, so view files can name the screen they put on
// stage without wrapping every call site in `#if DEBUG`. In Release it is the identity.
extension View {
    /// Prints `TaoS demo: stage <description>` the first time this screen appears, which is what
    /// `$SP/tools/ios-shot.sh --expect` waits for before it saves a PNG.
    func taoIOSDemoStage(_ description: @autoclosure @escaping () -> String) -> some View {
        #if DEBUG
        return onAppear { TaoIOSDemoDirector.stage(description()) }
        #else
        return self
        #endif
    }
}

#if DEBUG
/// One process-wide director. Each job runs once per launch, however often a view re-appears.
@MainActor
enum TaoIOSDemoDirector {
    private static var didReportUnsupported = false
    private static var didApplyOrientation = false
    private static var didApplyRoute = false
    private static var didApplyChatsRoute = false
    private static var didApplyNewChatFollowUp = false
    private static var didApplyNoChatNewChat = false
    private static var didApplySettingsFollowUp = false
    private static var didApplyContactInfoFollowUp = false
    private static var didApplyMediaRoute = false
    private static var didApplySharedItemsStage = false
    private static var didApplyWalkieRoute = false
    private static var didApplySendItemsStage = false
    private static var didApplyLocationStage = false
    private static var didApplyNotificationRoute = false
    private static var didApplySettingsBottom = false
    private static var didApplyCustomColoursRows = false

    /// Chrome that belongs to the whole app: the stderr notes and the demo orientation.
    static func prepare() {
        guard let options = TaoIOSDemoLaunchOptions.current else { return }
        reportUnsupported(options)
        applyOrientation(options)
    }

    /// Applies the launch route through the model's own `navigate(to:)` (G-29), so a demo launch
    /// exercises exactly the path a notification tap or a search result takes. The routes that are
    /// view state — `newchat` (a sheet or a popover) and `search:<q>` — are handed to the views
    /// that own them below.
    static func applyInitialRoute(
        model: TaoIOSModel,
        idiom: UIUserInterfaceIdiom,
        activeSheet: Binding<TaoIOSSheet?>
    ) {
        guard !didApplyRoute, let options = TaoIOSDemoLaunchOptions.current else { return }
        didApplyRoute = true
        // `-TaoSDemoComposer` names no chat of its own, so it is applied to whichever chat the route
        // below opened — on every exit path, the `.gallery` and `info:…:directory` returns included.
        defer { applyComposerState(model: model) }
        // `-TaoSDemoError` takes the same route a failed user action takes (G-17).
        model.applyDemoErrorIfRequested()
        // `-TaoSDemoNotification <name>` (N-01), before the route below so a launch that passes both
        // still ends where the notification says — the tap is the later event in real life too.
        applyNotificationRoute(model: model)
        // `-TaoSDemoStage scanner` (§4.5.2): after the route, so the cover sits over the screen the
        // route opened — the scanner is always presented from somewhere.
        if TaoIOSDemoLaunchOptions.current?.stage == .scanner
            || TaoIOSDemoLaunchOptions.current?.stage == .scannerDenied
            || TaoIOSDemoLaunchOptions.current?.stage == .scannerViewfinder {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 800_000_000)
                model.applyDemoScannerStageIfRequested()
            }
        }
        // `-TaoSDemoStage rootSwap` (§4.18): after the route has opened its sheet, so what the shot
        // answers is whether that sheet survives the root swap it must not survive.
        if TaoIOSDemoLaunchOptions.current?.stage == .rootSwap {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                model.applyDemoRootSwapStageIfRequested()
                stage("rootSwap screen=\(model.screen)")
            }
        }
        // `-TaoSDemoStage myqrLoading` (§4.6): **before** the route, so the sheet the route opens has
        // no bundle on its very first body pass — which is the frame the fix is about.
        model.applyDemoMyQRLoadingStageIfRequested()
        // Waits for the route below to settle before it touches the inspector.
        applyInspector(model: model, idiom: idiom)

        guard let route = options.route, route.isSupportedNow else { return }
        switch route {
        case .gallery:
            // A different root, not a navigation state; `taoIOSDemoChrome()` swaps it in.
            return
        case .chats:
            model.navigate(to: .chats, idiom: idiom)
        case .contacts:
            // Contacts are reached through the New Chat sheet from the four-destination tab bar.
            activeSheet.wrappedValue = .newChat
        case let .newChat(action):
            if action?.lowercased() == "detail" {
                // `newchat:detail` presses the No Chat Selected room's own button; that room exists
                // only on iPad, and the detail drives it itself (`applyNoChatNewChat`).
                if idiom != .pad { note("route 'newchat:detail' needs the iPad detail column") }
            } else if idiom != .pad {
                activeSheet.wrappedValue = .newChat
            }
            // On iPad the popover hangs off its toolbar button, so the sidebar opens it itself.
        case .search:
            break  // the Chats list picks the query up in `taoIOSDemoChatsRoute`
        case let .settings(destination):
            model.navigate(to: .settings(settingsDestination(destination)), idiom: idiom)
        case .newGroup:
            // docs/group-chats.md §6.4: the admin's New Group sheet, which the root presents; after
            // a beat, so it rises over a settled screen.
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                model.isPresentingNewGroup = true
                stage("newgroup")
            }
        case .addContact:
            activeSheet.wrappedValue = .addContact
        case .myQRCode:
            activeSheet.wrappedValue = .shareContact
        case .onboarding:
            // The page itself is view state (spec §4.1: a view-local `page`), so the onboarding root
            // reads the route directly (`TaoIOSDemoDirector.onboardingPage`). Nothing to navigate.
            if TaoIOSDemoLaunchOptions.current?.scenario != .onboarding {
                note("route 'onboarding' needs -TaoSDemoScenario onboarding (no identity)")
            }
        case let .chat(name):
            guard let contactID = contactID(named: name, model: model, route: route) else { return }
            model.navigate(to: .chat(contactID: contactID, messageID: nil), idiom: idiom)
        case let .info(name, origin):
            guard let contactID = contactID(named: name, model: model, route: route) else { return }
            if origin == .directory {
                // `info:<name>:directory` opens the New Chat sheet before the directory's own ⓘ
                // handler (`applyContactInfoFollowUp`), preserving the directory-origin action.
                activeSheet.wrappedValue = .newChat
                return
            }
            // Exactly the call the header tap, the row menu and the directory ⓘ make (spec §3.6):
            // a push on iPhone, the info inspector on iPad.
            model.navigate(to: .contactInfo(contactID: contactID), idiom: idiom)
        case let .viewer(name):
            // The viewer hangs off the chat screen's media host (`applyMediaRoute`), so the route
            // first opens the chat exactly as `chat:<name>` would.
            guard let contactID = contactID(named: name, model: model, route: route) else { return }
            model.navigate(to: .chat(contactID: contactID, messageID: nil), idiom: idiom)
        case let .walkie(name):
            // Same shape as `viewer:`: the cover is the chat screen's own `fullScreenCover`, so the
            // route opens the chat and `applyWalkieRoute` presses **Talk** once it is on stage.
            guard let contactID = contactID(named: name, model: model, route: route) else { return }
            model.navigate(to: .chat(contactID: contactID, messageID: nil), idiom: idiom)
        case let .thread(name):
            guard let contactID = contactID(named: name, model: model, route: route) else { return }
            model.navigate(to: .chat(contactID: contactID, messageID: nil), idiom: idiom)
            // The thread belongs to the chat screen, so it can only open once that screen is on
            // stage; the seeded root is the newest message of this chat that has replies. It goes
            // through `navigate(to: .thread)` (step I2), the same entry point a pinned thread reply
            // and a notification tap on a reply use.
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 600_000_000)
                guard let root = model.messages(for: contactID).last(where: { $0.hasThreadReplies }) else {
                    note("route '\(route.argument)': this chat has no seeded thread")
                    return
                }
                model.navigate(to: .thread(contactID: contactID, rootID: root.id), idiom: idiom)
            }
        default:
            note("route '\(route.argument)' has no consumer in this build")
        }
    }

    /// `-TaoSDemoComposer idle|typing|staged|editing|recording|toggled` (plan Appendix A).
    private static func applyComposerState(model: TaoIOSModel) {
        guard TaoIOSDemoLaunchOptions.current?.composerState != nil else { return }
        guard let contactID = model.selectedChatID else {
            note("-TaoSDemoComposer needs a chat: add -TaoSDemoRoute chat:<name>")
            return
        }
        model.applyDemoComposerIfRequested(to: contactID)
    }

    /// `-TaoSDemoRoute walkie:<name>`: a screenshot cannot tap **Talk**, so the chat screen presents
    /// its own cover once it is on stage — the presentation a finger would reach.
    static func applyWalkieRoute(model: TaoIOSModel, contactID: String, present: @escaping () -> Void) {
        guard !didApplyWalkieRoute,
              case let .walkie(name)? = TaoIOSDemoLaunchOptions.current?.route,
              model.demoContactID(named: name) == contactID
        else { return }
        didApplyWalkieRoute = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 900_000_000)
            present()
        }
    }

    /// `-TaoSDemoStage sendItems`: a screenshot cannot drag three files out of the Files app, so the
    /// demo writes them, wraps them as the item providers a drop would deliver, and opens the same
    /// confirmation. `dropTarget` needs no hook — `TaoIOSDemoDropStage.isActive` pins the highlight.
    static func applySendItemsStage(
        model: TaoIOSModel,
        contactID: String,
        open: @escaping ([NSItemProvider]) -> Void
    ) {
        guard !didApplySendItemsStage,
              TaoIOSDemoDropStage.opensSendItems,
              model.selectedChatID == contactID
        else { return }
        didApplySendItemsStage = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard let providers = await TaoIOSDemoDropStage.itemProviders() else {
                warn("could not write the demo drop items")
                return
            }
            open(providers)
            try? await Task.sleep(nanoseconds: 600_000_000)
            stage("sendItems")
        }
    }

    /// `-TaoSDemoStage location|shareLocation` (docs/protocol.md "Locations"): the open chat's media
    /// host opens its newest location on the full-screen map, or the chat screen its Share Location
    /// sheet — the two things a screenshot cannot tap its way to.
    static func applyLocationStage(
        model: TaoIOSModel,
        contactID: String?,
        openMap: ((TaoLocation) -> Void)?,
        share: (() -> Void)?
    ) {
        // Each door is its own surface's: the media host opens the map, the chat screen the sheet.
        let stage = TaoIOSDemoLaunchOptions.current?.stage
        guard !didApplyLocationStage, (stage == .location && openMap != nil) || (stage == .shareLocation && share != nil),
              let contactID, model.selectedChatID == contactID else { return }
        didApplyLocationStage = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            if let share {
                share()
                return
            }
            guard let location = model.messages(for: contactID).last(where: { $0.location != nil })?.location else {
                warn("-TaoSDemoStage location needs a chat with a location: add -TaoSDemoRoute chat:Dad")
                return
            }
            openMap?(location)
        }
    }

    /// `-TaoSDemoInspector info|thread` (spec §3.4, plan Appendix A): which mode the iPad inspector
    /// shows. `info` is the flag's own effect; `thread` only checks that the route really opened one,
    /// because a thread needs a root message and the route is what names it.
    private static func applyInspector(model: TaoIOSModel, idiom: UIUserInterfaceIdiom) {
        guard let raw = TaoIOSDemoLaunchOptions.current?.inspector?.lowercased() else { return }
        switch raw {
        case "info":
            guard idiom == .pad else {
                note("-TaoSDemoInspector info is the iPad column; iPhone pushes Contact Info instead")
                return
            }
            Task { @MainActor in
                // After the route's own selection, so the inspector has a chat to describe.
                try? await Task.sleep(nanoseconds: 600_000_000)
                guard model.selectedChatID != nil else {
                    note("-TaoSDemoInspector info needs a chat: add -TaoSDemoRoute chat:<name>")
                    return
                }
                model.setInspector(.info)
            }
        case "thread":
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 900_000_000)
                guard let contactID = model.selectedChatID,
                      model.selectedThreadRootMessage(for: contactID) == nil
                else { return }
                note("-TaoSDemoInspector thread needs a thread: add -TaoSDemoRoute thread:<name>")
            }
        default:
            break
        }
    }

    /// `-TaoSDemoRoute search:<q>` / `newchat` on iPad: the Chats list owns both, because the
    /// search text is its view state and the popover hangs off its own toolbar button.
    static func applyChatsRoute(searchText: Binding<String>, isShowingNewChatPopover: Binding<Bool>) {
        guard !didApplyChatsRoute, let route = TaoIOSDemoLaunchOptions.current?.route else { return }
        didApplyChatsRoute = true
        switch route {
        case let .search(query):
            searchText.wrappedValue = query
        // `newchat:detail` is the detail column's button, not the ✎ item — it must not open the
        // popover as well (see `applyNoChatNewChat`).
        case let .newChat(action) where UIDevice.current.userInterfaceIdiom == .pad
            && action?.lowercased() != "detail":
            // Not in this runloop: the popover hangs off the ✎ toolbar item, and UIKit throws when
            // it is presented before that item has a source view (which is still true one tick
            // after the sidebar appears).
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 700_000_000)
                isShowingNewChatPopover.wrappedValue = true
            }
        default:
            break
        }
    }

    /// `-TaoSDemoRoute newchat:<addcontact|myqr>`: the directory taps its own action row once it is
    /// on screen, so a screenshot proves that the New Chat sheet (or popover) really hands over to
    /// the sheet the row names. Without it "the row works" is an unverifiable claim — the shot
    /// scripts cannot drive a tap.
    static func applyNewChatFollowUp(_ present: @escaping (TaoIOSSheet) -> Void) {
        guard !didApplyNewChatFollowUp,
              case let .newChat(action)? = TaoIOSDemoLaunchOptions.current?.route,
              let action
        else { return }
        didApplyNewChatFollowUp = true
        let sheet: TaoIOSSheet
        switch action.lowercased() {
        case "addcontact": sheet = .addContact
        case "myqr", "sharecontact": sheet = .shareContact
        case "detail":
            // The detail column's own button (`applyNoChatNewChat`); the directory it opens is the
            // end of that route, not the start of another one.
            return
        default:
            note("newchat action '\(action)' is not an action row of the directory")
            return
        }
        Task { @MainActor in
            // After the directory's own presentation animation, so the tap lands like a finger's.
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            present(sheet)
        }
    }

    /// `-TaoSDemoRoute viewer:<name>` and `-TaoSDemoStage quicklook`: a screenshot cannot tap a photo
    /// or a file chip, so the chat's media host opens the presentation itself once the chat is on
    /// stage. Both presentations are the ones a finger would reach — the same `TaoIOSMediaViewerTarget`
    /// the bubble builds, and the same materialised temp file the chip awaits (G-23).
    static func applyMediaRoute(
        model: TaoIOSModel,
        contactID: String?,
        openViewer: @escaping (TaoIOSMediaViewerTarget) -> Void,
        openQuickLook: @escaping (URL) -> Void
    ) {
        guard !didApplyMediaRoute,
              let options = TaoIOSDemoLaunchOptions.current,
              let contactID
        else { return }
        var wantsViewer = false
        if case let .viewer(name)? = options.route {
            wantsViewer = model.demoContactID(named: name) == contactID
        }
        let wantsQuickLook = options.stage == .quickLook && model.selectedChatID == contactID
        guard wantsViewer || wantsQuickLook else { return }
        didApplyMediaRoute = true
        Task { @MainActor in
            // After the chat's opening scroll, so the presentation lands the way a tap would.
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            if wantsViewer {
                guard let message = model.mediaMessages(for: contactID).last,
                      let image = message.image else {
                    note("route 'viewer:…': this chat has no seeded photo")
                    return
                }
                openViewer(TaoIOSMediaViewerTarget(
                    contactID: contactID,
                    messageID: message.id,
                    attachment: image,
                    sourceURL: nil,
                    sourceID: message.id.uuidString
                ))
            } else {
                // The newest **document**: the seeded `Beach.mov` is a placeholder movie with no real
                // frames, and a Quick Look panel of a file it cannot decode proves nothing.
                let files = model.sharedFiles(for: contactID).compactMap(\.file)
                guard let file = files.first(where: { !$0.isVideo }) ?? files.first else {
                    note("-TaoSDemoStage quickLook: this chat has no seeded file")
                    return
                }
                do {
                    openQuickLook(try await model.temporaryFileURL(for: file))
                } catch {
                    note("-TaoSDemoStage quickLook: \(error.localizedDescription)")
                }
            }
        }
    }

    /// `-TaoSDemoStage sharedMedia|sharedFiles|sharedVoice`: Contact Info presses its own **See All**
    /// under that segment, which is the only way a screenshot reaches the full §4.15 list (the preview
    /// sits at the bottom of a long page, and a shot script cannot scroll or switch a segment).
    static func applySharedItemsStage(isEnabled: Bool, _ seeAll: @escaping (TaoIOSSharedItemsKind) -> Void) {
        let kind: TaoIOSSharedItemsKind
        switch TaoIOSDemoLaunchOptions.current?.stage {
        case .sharedMedia: kind = .media
        case .sharedFiles: kind = .files
        case .sharedVoice: kind = .voice
        default: return
        }
        guard isEnabled, !didApplySharedItemsStage else { return }
        didApplySharedItemsStage = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            seeAll(kind)
        }
    }

    /// `-TaoSDemoRoute info:<name>:directory`: the Contacts directory presses its own ⓘ once it is on
    /// screen, so a screenshot can show the `origin: .directory` variant of Contact Info — the third
    /// action is **Message** instead of Mark Unread/Read, and "See All" and the pin jumps route
    /// through `contactsPath` (spec §4.15). Same shape as `applyNewChatFollowUp`: the shot scripts
    /// cannot drive a tap, and the only other door hard-codes `origin: .chat` (I2 review round 2).
    static func applyContactInfoFollowUp(
        model: TaoIOSModel,
        _ showContactInfo: @escaping (TaoIOSContact) -> Void
    ) {
        guard !didApplyContactInfoFollowUp,
              case let .info(name, origin)? = TaoIOSDemoLaunchOptions.current?.route,
              origin == .directory
        else { return }
        didApplyContactInfoFollowUp = true
        guard let contact = model.contacts.first(where: {
            $0.displayName.localizedCaseInsensitiveCompare(name) == .orderedSame
        }) else {
            note("route 'info:\(name):directory': no contact named '\(name)'")
            return
        }
        Task { @MainActor in
            // After the tab switch has settled, so the push lands like a finger's.
            try? await Task.sleep(nanoseconds: 900_000_000)
            showContactInfo(contact)
        }
    }

    /// `-TaoSDemoRoute newchat:detail` (iPad): **hides the sidebar**, then presses the detail's own
    /// New Chat button. That is the sequence the I1 review round 2 named — the sidebar's ✎ popover
    /// has no anchor once the sidebar column is off screen, so the No Chat Selected room opens the
    /// sheet instead (`TaoIOSChatsSplitView.presentNewChatFromDetail`). Without the route the claim
    /// is unverifiable: the shot scripts cannot drive a tap or a sidebar toggle.
    static func applyNoChatNewChat(
        columnVisibility: Binding<NavigationSplitViewVisibility>,
        newChat: @escaping () -> Void
    ) {
        guard !didApplyNoChatNewChat,
              case let .newChat(action)? = TaoIOSDemoLaunchOptions.current?.route,
              action?.lowercased() == "detail",
              UIDevice.current.userInterfaceIdiom == .pad
        else { return }
        didApplyNoChatNewChat = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 700_000_000)
            columnVisibility.wrappedValue = .detailOnly
            note("sidebar hidden (columnVisibility = detailOnly)")
            // After the column animation, so the press lands the way a finger's would.
            try? await Task.sleep(nanoseconds: 900_000_000)
            newChat()
        }
    }

    /// `-TaoSDemoRoute settings:addcontact`: once the Settings root is on screen it presses its own
    /// **Add Contact** row — the row that hands a sheet back to the window root while Settings is
    /// itself the iPad sheet (I1 review round 2, `TaoIOSSettingsRoot.present(_:)`).
    static func applySettingsFollowUp(_ present: @escaping (TaoIOSSheet) -> Void) {
        guard !didApplySettingsFollowUp,
              case let .settings(destination)? = TaoIOSDemoLaunchOptions.current?.route,
              destination?.lowercased() == "addcontact"
        else { return }
        didApplySettingsFollowUp = true
        Task { @MainActor in
            // After the Settings sheet's own presentation animation.
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            present(.addContact)
        }
    }

    /// A selection write that disagrees with the chat the last `navigate(to:)` routed to, within a
    /// second of that route, is nobody's tap — it is the split view (or the focus system) writing
    /// through the sidebar binding. Behaviour is unchanged; the line is the evidence a fix would
    /// need, and it only ever appears in a DEBUG build.
    static func noteSelectionOverride(_ written: String?, routed: String?, routedAt: Date) {
        guard written != routed else { return }
        let delay = Date().timeIntervalSince(routedAt)
        guard delay < 1.0 else { return }
        note(
            "selection '\(written ?? "nil")' overrode route '\(routed ?? "nil")' "
                + "\(Int(delay * 1000)) ms after it"
        )
    }

    private static func contactID(named name: String, model: TaoIOSModel, route: TaoIOSDemoRoute) -> String? {
        guard let contactID = model.demoContactID(named: name) else {
            note("route '\(route.argument)' names no seeded contact")
            return nil
        }
        return contactID
    }

    /// `settings:<destination>`; an unknown one opens the Settings root and says so.
    private static func settingsDestination(_ raw: String?) -> TaoIOSSettingsDestination? {
        guard let raw else { return nil }
        // Not a page: the Settings **root**, whose Add Contact row `applySettingsFollowUp` presses.
        guard raw.lowercased() != "addcontact" else { return nil }
        guard let destination = TaoIOSSettingsDestination.demoDestination(raw) else {
            note("settings destination '\(raw)' has no page in this build")
            return nil
        }
        return destination
    }

    /// `-TaoSDemoRoute onboarding:<welcome|move|invite|profile|people>` (spec §4.1, plan Appendix A): which
    /// of the three `screen == .keys` pages the wizard opens on. Page ④ is `screen == .bundle` and
    /// has no view-local page of its own, so it is not answered here.
    ///
    /// The onboarding pages are a view-local `@State` by design (§4.1 "adds no model states"), which
    /// is exactly why the route has to be read by the view rather than navigated to.
    static func onboardingPage(default fallback: TaoIOSOnboardingPage) -> TaoIOSOnboardingPage {
        guard case let .onboarding(raw)? = TaoIOSDemoLaunchOptions.current?.route, let raw else {
            return fallback
        }
        switch raw.lowercased() {
        case "welcome": return .welcome
        case "move", "moveaccount": return .moveAccount
        case "invite": return .invite
        // `profile-nophoto` is ③ with no avatar seeded — the only state whose editor says "Add Photo".
        case "profile", "profile-nophoto": return .profile
        case "people":
            // ④ is the model's own `.bundle` screen, which the seed arranges — this view is never
            // on screen for that route, so there is nothing to choose.
            return fallback
        default:
            note("onboarding page '\(raw)' is not one of welcome|move|invite|profile|profile-nophoto|people")
            return fallback
        }
    }

    /// `-TaoSDemoNotification <name>` (plan Appendix A, N-01): the cold-start path a tapped banner
    /// takes — the response arrives before the model is attached and is replayed once it is, which is
    /// exactly what `TaoIOSAppDelegate` buffers for. A shot script cannot tap a real banner.
    static func applyNotificationRoute(model: TaoIOSModel) {
        guard !didApplyNotificationRoute,
              let name = TaoIOSDemoLaunchOptions.current?.notification
        else { return }
        didApplyNotificationRoute = true
        Task { @MainActor in
            // After the seed and the first layout, so the replay lands on a running app the way a
            // cold-launch replay does.
            try? await Task.sleep(nanoseconds: 700_000_000)
            guard let contact = model.demoContactID(named: name).flatMap({ model.contact(withID: $0) }) else {
                note("-TaoSDemoNotification '\(name)' names no seeded contact")
                return
            }
            let transportID = model.messages(for: contact.id).last { !$0.isOutgoing }?.transportMessageID
            model.handleNotificationResponse(
                senderAccountID: contact.accountID,
                messageTransportID: transportID
            )
            stage("notification \(name)")
        }
    }

    /// `-TaoSDemoStage settingsBottom`: §4.16.1 is one page in the wireframe and two screens on an
    /// iPhone, so its "Advanced + ensō footer" half needs a shot that reaches it.
    static func applySettingsBottom(_ scroll: @escaping () -> Void) {
        guard !didApplySettingsBottom, TaoIOSDemoLaunchOptions.current?.stage == .settingsBottom else { return }
        didApplySettingsBottom = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 900_000_000)
            scroll()
            try? await Task.sleep(nanoseconds: 400_000_000)
            stage("settingsBottom")
        }
    }

    /// `-TaoSDemoStage customColours`: the custom colours page is taller than a screen; its colour
    /// rows sit below the preview.
    static func applyCustomColoursRows(_ scroll: @escaping () -> Void) {
        guard !didApplyCustomColoursRows, TaoIOSDemoLaunchOptions.current?.stage == .customColours else { return }
        didApplyCustomColoursRows = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 900_000_000)
            scroll()
            try? await Task.sleep(nanoseconds: 400_000_000)
            stage("customColours")
        }
    }

    /// `TaoS demo: route/flag '<x>' not supported yet` — one line per flag a shot script passed that
    /// this build cannot act on, so the script fails loudly instead of capturing the wrong screen.
    private static func reportUnsupported(_ options: TaoIOSDemoLaunchOptions) {
        guard !didReportUnsupported else { return }
        didReportUnsupported = true
        for item in options.unsupported {
            note("route/flag '\(item)' not supported yet")
        }
    }

    /// What `application(_:supportedInterfaceOrientationsFor:)` answers. Without the flag it is read
    /// straight out of `Info.plist`, so a normal (DEBUG) launch rotates exactly as it always has; with
    /// the flag it is the one demo orientation, because the system rotates straight back when the app
    /// still supports the others.
    static func supportedOrientations(for idiom: UIUserInterfaceIdiom) -> UIInterfaceOrientationMask {
        guard let orientation = TaoIOSDemoLaunchOptions.current?.orientation else {
            return declaredOrientations(for: idiom)
        }
        return orientation == .landscape ? .landscapeRight : .portrait
    }

    private static func declaredOrientations(for idiom: UIUserInterfaceIdiom) -> UIInterfaceOrientationMask {
        let key = idiom == .pad ? "UISupportedInterfaceOrientations~ipad" : "UISupportedInterfaceOrientations"
        let declared = Bundle.main.object(forInfoDictionaryKey: key) as? [String]
            ?? Bundle.main.object(forInfoDictionaryKey: "UISupportedInterfaceOrientations") as? [String]
        guard let declared, !declared.isEmpty else { return .all }
        var mask: UIInterfaceOrientationMask = []
        for name in declared {
            switch name {
            case "UIInterfaceOrientationPortrait": mask.insert(.portrait)
            case "UIInterfaceOrientationPortraitUpsideDown": mask.insert(.portraitUpsideDown)
            case "UIInterfaceOrientationLandscapeLeft": mask.insert(.landscapeLeft)
            case "UIInterfaceOrientationLandscapeRight": mask.insert(.landscapeRight)
            default: break
            }
        }
        return mask.isEmpty ? .all : mask
    }

    /// `-TaoSDemoOrientation landscape|portrait` — the iPad shots of spec §11.4 are landscape.
    private static func applyOrientation(_ options: TaoIOSDemoLaunchOptions) {
        guard !didApplyOrientation, let orientation = options.orientation else { return }
        didApplyOrientation = true
        let mask: UIInterfaceOrientationMask = orientation == .landscape ? .landscapeRight : .portrait
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            for window in scene.windows {
                window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
            }
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { error in
                note("orientation \(orientation.rawValue) refused: \(error.localizedDescription)")
            }
        }
    }

    /// A demo-only complaint on stderr: a flag was understood but the screen could not honour it.
    static func warn(_ text: String) {
        note(text)
    }

    private static func note(_ text: String) {
        FileHandle.standardError.write(Data("TaoS demo: \(text)\n".utf8))
    }

    private static var reportedStages: Set<String> = []

    /// Names the root that actually reached the screen, once per distinct description. `ios-shot.sh
    /// --expect` waits for this line in the launch console instead of trusting a fixed sleep: in the
    /// 0c review round five iPhone screenshots turned out to be the previous screen, and nothing in
    /// the saved consoles could tell them apart. Later steps add their own markers.
    static func stage(_ description: String) {
        guard reportedStages.insert(description).inserted else { return }
        note("stage \(description)")
    }
}

/// `-TaoSDemoStage hover|reactionPopover|selectText|table` (step I3): a screenshot has no pointer to
/// hover with and no finger to long-press with, so the timeline puts the interaction the spec names
/// on stage itself. The twin of the macOS `TaoDemoBubbleStage`.
@MainActor
enum TaoIOSDemoBubbleStage {
    private static var stage: TaoIOSDemoLaunchOptions.Stage? {
        guard let stage = TaoIOSDemoLaunchOptions.current?.stage,
              [.hover, .reactionPopover, .selectText, .table, .reactions].contains(stage) else { return nil }
        return stage
    }

    /// The bubble the stage acts on: the unread anchor when the chat has one — that is the message
    /// the spec names (Mom's "Are you coming at 7?") — otherwise the newest incoming message with
    /// text.
    static func stagedMessageID(messages: [TaoIOSChatMessage], bandAnchor: UUID?) -> UUID? {
        guard let stage, stage != .table, stage != .reactions else { return nil }
        if let bandAnchor, messages.contains(where: { $0.id == bandAnchor }) {
            return bandAnchor
        }
        return messages.last { !$0.isOutgoing && !$0.parsedMessage.text.isEmpty }?.id
    }

    /// True when the stage also opens the quick-reaction popover of the hover bar.
    static var opensReactionPopover: Bool {
        stage == .reactionPopover
    }

    /// True when the stage opens the Select Text sheet instead of the hover bar.
    static var opensSelectText: Bool {
        stage == .selectText
    }

    /// The message the timeline should **park on** rather than decorate: `table` the newest markdown
    /// table (a header row and its `---|---` separator), `reactions` the newest message that carries
    /// reaction chips. Both sit above the viewport in a chat that opens at its band or its latest
    /// message, so a screenshot cannot otherwise reach them.
    static func parkedMessageID(messages: [TaoIOSChatMessage]) -> UUID? {
        switch stage {
        case .table:
            return messages.last { message in
                let lines = message.parsedMessage.text.split(separator: "\n", omittingEmptySubsequences: false)
                return lines.contains { line in
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    return trimmed.hasPrefix("|") && trimmed.contains("---")
                }
            }?.id
        case .reactions:
            return messages.last { !$0.reactions.isEmpty }?.id
        default:
            return nil
        }
    }

    /// The marker a shot script waits for (`ios-shot.sh --expect`).
    static var name: String? {
        stage?.rawValue
    }

    static func announce() {
        guard let name else { return }
        TaoIOSDemoDirector.stage(name)
    }
}

/// The two drop stages of I5 (`-TaoSDemoStage dropTarget|sendItems`, plan Appendix A). A screenshot
/// has no Files app to drag out of, so `dropTarget` pins the highlight on and `sendItems` builds
/// three item providers from the demo artwork and opens the confirmation the drop would.
/// The twin of the macOS `TaoDemoDropStage`.
@MainActor
enum TaoIOSDemoDropStage {
    private static var stage: TaoIOSDemoLaunchOptions.Stage? {
        TaoIOSDemoLaunchOptions.current?.stage
    }

    /// `dropTarget`: the dashed inset and the "Drop to attach to …" capsule, held on.
    static var isActive: Bool {
        stage == .dropTarget
    }

    static var opensSendItems: Bool {
        stage == .sendItems
    }

    /// The three demo items, as the `NSItemProvider`s a real drop would deliver — written into the
    /// same temp store Quick Look uses, which is purged at launch and is never app state (G-23).
    static func itemProviders() async -> [NSItemProvider]? {
        let items = TaoIOSModel.demoDropItems()
        var providers: [NSItemProvider] = []
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TaoSDemoDrop", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for item in items {
                let url = directory.appendingPathComponent(item.filename)
                try item.data.write(to: url, options: .atomic)
                guard let provider = NSItemProvider(contentsOf: url) else { continue }
                provider.suggestedName = item.filename
                providers.append(provider)
            }
        } catch {
            return nil
        }
        return providers.isEmpty ? nil : providers
    }
}

extension View {
    /// Root-level demo chrome: the stderr notes, `-TaoSDemoOrientation`, and the one route that is a
    /// different root rather than a navigation state — `-TaoSDemoRoute gallery`.
    func taoIOSDemoChrome() -> some View {
        modifier(TaoIOSDemoChromeModifier())
    }

    /// Drives the launch route into the model's navigation state (and this window's sheet).
    func taoIOSDemoRoute(
        model: TaoIOSModel,
        idiom: UIUserInterfaceIdiom,
        activeSheet: Binding<TaoIOSSheet?>
    ) -> some View {
        onAppear {
            TaoIOSDemoDirector.applyInitialRoute(model: model, idiom: idiom, activeSheet: activeSheet)
        }
    }

    /// The two routes the Chats list owns: `search:<q>` and, on iPad, the `newchat` popover.
    func taoIOSDemoChatsRoute(searchText: Binding<String>, isShowingNewChatPopover: Binding<Bool>) -> some View {
        onAppear {
            TaoIOSDemoDirector.applyChatsRoute(
                searchText: searchText,
                isShowingNewChatPopover: isShowingNewChatPopover
            )
        }
    }

    /// `newchat:<action>` — the directory taps its own action row (see `applyNewChatFollowUp`).
    func taoIOSDemoNewChatFollowUp(_ present: @escaping (TaoIOSSheet) -> Void) -> some View {
        onAppear { TaoIOSDemoDirector.applyNewChatFollowUp(present) }
    }

    /// `newchat:detail` — hide the iPad sidebar, then press the detail's own New Chat button.
    func taoIOSDemoNoChatNewChat(
        columnVisibility: Binding<NavigationSplitViewVisibility>,
        newChat: @escaping () -> Void
    ) -> some View {
        onAppear {
            TaoIOSDemoDirector.applyNoChatNewChat(columnVisibility: columnVisibility, newChat: newChat)
        }
    }

    /// `settings:addcontact` — the Settings root presses its own Add Contact row.
    func taoIOSDemoSettingsFollowUp(_ present: @escaping (TaoIOSSheet) -> Void) -> some View {
        onAppear { TaoIOSDemoDirector.applySettingsFollowUp(present) }
    }

    /// `-TaoSDemoStage settingsBottom` — scroll the Settings root to its ensō footer.
    func taoIOSDemoSettingsBottom(_ scroll: @escaping () -> Void) -> some View {
        onAppear { TaoIOSDemoDirector.applySettingsBottom(scroll) }
    }

    /// `-TaoSDemoStage customColours` — scroll the custom colours page to its colour rows.
    func taoIOSDemoCustomColoursRows(_ scroll: @escaping () -> Void) -> some View {
        onAppear { TaoIOSDemoDirector.applyCustomColoursRows(scroll) }
    }

    /// `info:<name>:directory` — the Contacts directory presses its own ⓘ.
    func taoIOSDemoContactInfoFollowUp(
        model: TaoIOSModel,
        _ showContactInfo: @escaping (TaoIOSContact) -> Void
    ) -> some View {
        onAppear { TaoIOSDemoDirector.applyContactInfoFollowUp(model: model, showContactInfo) }
    }

    /// `viewer:<name>` / `-TaoSDemoStage quickLook` — the media host opens its own presentation.
    func taoIOSDemoMediaRoute(
        model: TaoIOSModel,
        contactID: String?,
        openViewer: @escaping (TaoIOSMediaViewerTarget) -> Void,
        quickLook: @escaping (URL) -> Void
    ) -> some View {
        onAppear {
            TaoIOSDemoDirector.applyMediaRoute(
                model: model,
                contactID: contactID,
                openViewer: openViewer,
                openQuickLook: quickLook
            )
        }
    }

    /// `walkie:<name>` — the chat screen presents its own walkie cover.
    func taoIOSDemoWalkieRoute(
        model: TaoIOSModel,
        contactID: String,
        present: @escaping () -> Void
    ) -> some View {
        onAppear { TaoIOSDemoDirector.applyWalkieRoute(model: model, contactID: contactID, present: present) }
    }

    /// `-TaoSDemoStage sendItems` — the chat detail opens the confirmation a multi-item drop would.
    func taoIOSDemoSendItemsStage(
        model: TaoIOSModel,
        contactID: String,
        open: @escaping ([NSItemProvider]) -> Void
    ) -> some View {
        onAppear { TaoIOSDemoDirector.applySendItemsStage(model: model, contactID: contactID, open: open) }
    }

    /// `-TaoSDemoStage location|shareLocation` — a location's map or the Share Location sheet.
    func taoIOSDemoLocationStage(
        model: TaoIOSModel,
        contactID: String?,
        openMap: ((TaoLocation) -> Void)? = nil,
        share: (() -> Void)? = nil
    ) -> some View {
        onAppear { TaoIOSDemoDirector.applyLocationStage(model: model, contactID: contactID, openMap: openMap, share: share) }
    }

    /// `-TaoSDemoStage sharedMedia` — Contact Info presses its own See All under Media.
    func taoIOSDemoSharedItemsStage(
        isEnabled: Bool,
        _ seeAll: @escaping (TaoIOSSharedItemsKind) -> Void
    ) -> some View {
        onAppear { TaoIOSDemoDirector.applySharedItemsStage(isEnabled: isEnabled, seeAll) }
    }
}

private struct TaoIOSDemoChromeModifier: ViewModifier {
    /// `nil` unless this launch asked for `-TaoSDemoRoute gallery[:section]`.
    private var gallerySection: String?? {
        guard case .gallery(let section) = TaoIOSDemoLaunchOptions.current?.route else { return nil }
        return .some(section)
    }

    func body(content: Content) -> some View {
        Group {
            if let section = gallerySection {
                TaoIOSDemoGallery(section: section)
            } else {
                content.onAppear { TaoIOSDemoDirector.stage("app") }
            }
        }
        .onAppear { TaoIOSDemoDirector.prepare() }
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
struct TaoIOSDemoGallery: View {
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
        .onAppear { TaoIOSDemoDirector.stage(stageDescription) }
    }

    /// What the shot scripts wait for (`--expect "stage gallery:avatars"`), so a capture can never
    /// again be saved while a different screen is still on the display.
    private var stageDescription: String {
        let chrome = TaoUIRuntime.forceLegacyChrome ? "legacy" : "glass"
        guard let section else { return "gallery:all chrome=\(chrome)" }
        guard let index = selectedSection else { return "gallery:unknown-\(section) chrome=\(chrome)" }
        return "gallery:\(TaoIOSDemoGallery.sectionNames[index]) chrome=\(chrome)"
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
        return TaoIOSDemoGallery.sectionNames.firstIndex { $0 == section.lowercased() }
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
                    let person = TaoIOSDemoGallery.cast[index % TaoIOSDemoGallery.cast.count]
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
                    TaoIOSEnsoMark(size: CGFloat(size)).foregroundStyle(.secondary)
                }
            }
            ensoCell(size: 120, label: "120 · accentText") {
                TaoIOSEnsoMark(size: 120).foregroundStyle(TaoUIColor.accentText)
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
        let now = TaoIOSDemoGallery.reference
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
