//
//  TaoInspectorPagesTests.swift
//  TaoSTests
//
//  The pages over the Mac's inspector stay in the inspector (design-spec §4.15, docs/group-chats.md
//  §6.3). On macOS 26 a `NavigationStack` nested in the chat's inspector hands its pushes to the
//  window's `NavigationSplitView`: Group Info's member cards (until H1) and Contact Info's See All
//  (until M1) replaced the whole chat with the pushed page. Screenshots of a programmatic push looked
//  fine at a glance, so these tests host the real chat in the window's real structure — a split view
//  whose detail is `ChatView`, Contact Info or Group Info open beside the chat — press the rows the
//  way VoiceOver or a click does, and check that the chat is still there and the page is beside it.
//

import AppKit
import SwiftUI
import Testing
@testable import TaoS

@MainActor
@Suite(.serialized)
struct TaoInspectorPagesTests {
    /// The window's own shape (`ContentView.splitView`): the chat list and the chat, here with the
    /// chat's info open in its inspector.
    private struct Window: View {
        let model: TaoClientModel
        @State var showsContactInfo = true

        var body: some View {
            NavigationSplitView {
                List { Text("Chats") }
            } detail: {
                ChatView(model: model, showsContactInfo: $showsContactInfo)
            }
            .navigationSplitViewStyle(.balanced)
        }
    }

    /// Eight photos: two over the six-item preview, so Media has its See All.
    private static func photos(in chatID: String) -> [TaoClientModel.DebugFixtureMessage] {
        (0..<8).map { index in
            .init(contactID: chatID, text: "", secondsAgo: Double(900 - index * 60), imageFilename: "Photo \(index).jpg")
        } + [.init(contactID: chatID, text: "Hello", secondsAgo: 0)]
    }

    @Test func contactInfoSeeAllStaysInTheInspector() async throws {
        let model = TaoClientModel()
        let contactID = "see-all-fixture"
        model.debugInstallFixture(contacts: [.init("Masha", contactID)], messages: Self.photos(in: contactID))
        model.selectedContactID = contactID
        model.commitRosterSelection(contactID: contactID)

        try await Self.withChatWindow(model) { window in
            let title = window.title
            try await Self.open("contact-info-see-all", expecting: "contact-info-page-media",
                                back: "contact-info-back", in: window)
            // M-HDR-01: the window keeps the chat's title.
            #expect(window.title == title)
        }
    }

    @Test func groupInfoPagesStayInTheInspector() async throws {
        let admin = TaoAccount.generate(), olga = TaoAccount.generate()
        let broker = TaoFakeGroupBroker(admin: admin)
        broker.add(olga, "Olga")
        let model = TaoClientModel()
        let meID = model.debugInstallOwnAccount()
        model.debugSetSupportsGroups(true)
        model.debugSetRequestHandler { method, path, body in
            if let data = try broker.handle(method, path, body, me: meID) { return data }
            throw TaoClientError.server("unexpected \(method) \(path)")
        }
        broker.add(try #require(model.account), "Me")
        let group = TaoGroups.newGroupID()
        model.debugInstallFixture(contacts: [], messages: Self.photos(in: group))
        try broker.issue(members: [admin, olga, try #require(model.account)], afterSequence: 0, groupID: group)
        try await model.debugLoadGroups()
        model.selectedContactID = group
        model.commitRosterSelection(contactID: group)

        try await Self.withChatWindow(model) { window in
            // A member's card (H1's case), then a segment's See All.
            try await Self.open(TaoGroupInfoPage.member(olga.accountID).rowIdentifier, expecting: nil,
                                back: "group-info-back", in: window)
            try await Self.open("group-info-see-all", expecting: "group-info-page-media",
                                back: "group-info-back", in: window)
        }
    }

    // MARK: Driving the window

    /// Hosts the chat in an offscreen window of its own, with the accessibility tree switched on.
    private static func withChatWindow(_ model: TaoClientModel, _ body: (NSWindow) async throws -> Void) async throws {
        let host = NSHostingController(rootView: Window(model: model))
        // The chat's title travels to the window as in the app.
        host.sceneBridgingOptions = [.title]
        let window = NSWindow(
            contentRect: NSRect(x: -4000, y: -3000, width: 1280, height: 800),
            styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = host
        window.setContentSize(NSSize(width: 1280, height: 800))
        window.orderFront(nil)
        // SwiftUI builds its accessibility tree once an assistive client asks for it (VoiceOver, a
        // UI-scripting tool), and this attribute is how such a client says so. Off again after.
        setAccessibilityClientAttached(true)
        defer {
            setAccessibilityClientAttached(false)
            window.orderOut(nil)
            window.close()
        }
        try await body(window)
    }

    /// Presses the row `row`, checks the page opened beside the chat with Back in the inspector's
    /// header, and goes Back to the row.
    private static func open(_ row: String, expecting page: String?, back: String, in window: NSWindow) async throws {
        let button = try #require(await element(row, in: window), "no \(row) in the inspector")
        #expect(composers(in: window) == 1, "the chat is not on screen next to the inspector")
        #expect(button.press())

        let backButton = await element(back, in: window)
        #expect(backButton != nil, "\(row) opened no page with Back in the inspector")
        // The chat stays: its composer is still in the window, and the page is beside it.
        #expect(composers(in: window) == 1, "\(row) replaced the chat")
        if let page {
            let opened = element(now: page, in: window)
            #expect(opened != nil, "\(row) did not open \(page)")
            if let opened, let composer = composerFrame(in: window) {
                #expect(opened.frame.minX >= composer.maxX, "\(page) is not beside the chat: \(opened.frame) vs \(composer)")
            }
        }

        #expect(backButton?.press() == true)
        #expect(await element(row, in: window) != nil, "Back did not return from \(row)")
        #expect(composers(in: window) == 1)
    }

    // MARK: Accessibility

    /// An element of the window's accessibility tree. SwiftUI's elements answer the `NSAccessibility`
    /// methods without declaring the protocol, so they are reached by message, as a client does.
    private struct Element {
        let object: AnyObject

        var identifier: String? { object.accessibilityIdentifier?() }
        var children: [Element] { (object.accessibilityChildren?() ?? []).map { Element(object: $0 as AnyObject) } }
        var frame: NSRect { object.accessibilityFrame?() ?? .zero }
        func press() -> Bool { object.accessibilityPerformPress?() ?? false }
    }

    private static func setAccessibilityClientAttached(_ attached: Bool) {
        let selector = Selector(("accessibilitySetEnhancedUserInterfaceAttribute:"))
        guard NSApp.responds(to: selector) else { return }
        _ = NSApp.perform(selector, with: NSNumber(value: attached))
    }

    /// Waits up to ten seconds, a frame at a time, for the element with this accessibility identifier.
    private static func element(_ identifier: String, in window: NSWindow) async -> Element? {
        // Looks are counted, not seconds: a machine that stalls gives the window no turn to draw meanwhile.
        for _ in 0..<200 {
            if let found = element(now: identifier, in: window) { return found }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return nil
    }

    private static func element(now identifier: String, in window: NSWindow) -> Element? {
        guard let root = window.contentView else { return nil }
        return find(identifier, in: Element(object: root), depth: 0)
    }

    private static func find(_ identifier: String, in element: Element, depth: Int) -> Element? {
        guard depth < 80 else { return nil }
        if element.identifier == identifier { return element }
        for child in element.children {
            if let found = find(identifier, in: child, depth: depth + 1) { return found }
        }
        return nil
    }

    // MARK: The chat

    /// The chat's composers in the window: one while the chat is on screen, none once a page has
    /// taken the whole detail.
    private static func composers(in window: NSWindow) -> Int {
        guard let root = window.contentView else { return 0 }
        return descendants(root).filter { $0 is MessageTextView }.count
    }

    private static func composerFrame(in window: NSWindow) -> NSRect? {
        guard let root = window.contentView,
              let composer = descendants(root).first(where: { $0 is MessageTextView }) else { return nil }
        return composer.accessibilityFrame()
    }

    private static func descendants(_ view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants($0) }
    }
}
