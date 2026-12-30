//
//  TaoLinkPreviewTests.swift
//  TaoSTests
//
//  docs/client.md "Link previews", "Account settings": the shared vectors
//  (`Client/tao-core/tests/vectors/link_preview.json`, also run by Bot/tests).
//

import AppKit
import Foundation
import SwiftUI
import Testing
import Textual
@testable import TaoS

struct TaoLinkPreviewTests {
    static let vectors: [String: Any] = {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try! Data(contentsOf: repository.appendingPathComponent("Client/tao-core/tests/vectors/link_preview.json"))
        return try! JSONSerialization.jsonObject(with: data) as! [String: Any]
    }()

    private func cases(_ key: String) -> [[String: Any]] { Self.vectors[key] as! [[String: Any]] }

    @Test func candidates() {
        for c in cases("candidates") {
            #expect(TaoLinkCandidate.first(in: c["text"] as! String) == c["url"] as? String, "\(c["name"]!)")
        }
    }

    @Test func youtube() {
        for c in cases("youtube") {
            let parsed = TaoYouTubeLink.parse(c["url"] as! String)
            #expect(parsed?.id == c["id"] as? String, "\(c["url"]!)")
            #expect(parsed?.start == c["start"] as? Int, "\(c["url"]!)")
        }
    }

    @Test func html() {
        for c in cases("html") {
            let expect = c["expect"] as! [String: Any]
            let fields = TaoLinkPreviewHTML.parse(c["html"] as! String, baseURL: URL(string: c["base_url"] as! String)!)
            let name = c["name"] as! String
            #expect(fields.title == expect["title"] as? String, "\(name)")
            #expect(fields.description == expect["description"] as? String, "\(name)")
            #expect(fields.siteName == expect["site_name"] as? String, "\(name)")
            #expect(fields.image == expect["image"] as? String, "\(name)")
        }
    }

    @Test func addresses() {
        for c in cases("addresses") {
            #expect(TaoPublicAddress.isPublic(c["address"] as! String) == c["public"] as! Bool, "\(c["address"]!)")
        }
    }

    @Test func consentHosts() {
        #expect(Set(Self.vectors["consent_hosts"] as! [String]) == TaoLinkPreviewFetcher.consentHosts)
    }

    @Test func settingsMergeInAnyOrder() throws {
        let merge = Self.vectors["settings_merge"] as! [String: Any]
        let defaults = merge["defaults"] as! [String: Bool]
        #expect(defaults == TaoAccountSettingsRules.defaults)
        for c in merge["cases"] as! [[String: Any]] {
            let envelopes = c["envelopes"] as! [[String: Any]]
            for order in [envelopes, envelopes.reversed()] {
                var entries: [String: TaoAccountSettingEntry] = [:]
                for envelope in order where envelope["sender_account_id"] as? String == c["own_account"] as? String {
                    TaoAccountSettingsRules.merge(&entries, settings: envelope["settings"],
                                                  device: envelope["sender_device_id"] as! String)
                }
                let expect = c["expect"] as! [String: [String: Any]]
                #expect(Set(entries.keys) == Set(expect.keys), "\(c["name"]!)")
                for (key, e) in expect {
                    let value = try JSONSerialization.data(withJSONObject: e["value"]!, options: [.fragmentsAllowed, .sortedKeys])
                    #expect(entries[key]?.valueJSON == String(data: value, encoding: .utf8), "\(c["name"]!) \(key)")
                    #expect(entries[key]?.updatedAt == e["updated_at"] as? Int, "\(c["name"]!) \(key)")
                    #expect(entries[key]?.device == e["device"] as? String, "\(c["name"]!) \(key)")
                }
                let effective = c["effective"] as! [String: Bool]
                for (key, value) in effective {
                    #expect(TaoAccountSettingsRules.bool(entries, key) == value, "\(c["name"]!) \(key)")
                }
            }
        }
    }

    @Test func settingsRoundTrip() {
        var entries: [String: TaoAccountSettingEntry] = [:]
        TaoAccountSettingsRules.merge(&entries, settings: [
            "link_previews": ["value": false, "updated_at": 5],
            "future": ["value": ["a": 1], "updated_at": 2],
        ], device: "mac")
        var again: [String: TaoAccountSettingEntry] = [:]
        TaoAccountSettingsRules.merge(&again, plaintext: TaoAccountSettingsRules.plaintext(entries), device: "mac")
        #expect(again == entries)
    }

    @Test func noPreviewFlag() {
        let plain = Data(#"{"version":"v1","kind":"tao-silence-message","text":"https://example.org"}"#.utf8)
        #expect(!TaoLinkPreviewPayload.asksNoPreview(plain))
        #expect(TaoLinkPreviewPayload.asksNoPreview(TaoLinkPreviewPayload.withoutPreview(plain)))
    }

    @Test func remoteAddressCheckBlocksPrivateAndScopedLocalIPs() {
        #expect(TaoPublicAddress.isPublicRemoteAddress("93.184.216.34"))
        #expect(TaoPublicAddress.isPublicRemoteAddress("2606:2800:220:1:248:1893:25c8:1946"))
        #expect(!TaoPublicAddress.isPublicRemoteAddress("127.0.0.1"))
        #expect(!TaoPublicAddress.isPublicRemoteAddress("10.0.0.1"))
        #expect(!TaoPublicAddress.isPublicRemoteAddress("192.168.1.5"))
        #expect(!TaoPublicAddress.isPublicRemoteAddress("::1"))
        #expect(!TaoPublicAddress.isPublicRemoteAddress("fe80::1%en0"))
        #expect(!TaoPublicAddress.isPublicRemoteAddress("fd00::1"))
    }

    @MainActor
    @Test func macRightClickMenuAddsCopyLinkAddressAndResolvesLinkURL() throws {
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "Copy", action: nil, keyEquivalent: ""))
        let targetURL = try #require(URL(string: "https://example.org/docs?a=1"))
        var copied: URL?
        var opened: URL?

        TaoMacLinkContextMenu.augment(
            menu: menu,
            for: targetURL,
            copyAction: { copied = $0 },
            openAction: { opened = $0 }
        )

        #expect(menu.items.count == 4)
        #expect(menu.items[0].title == String(localized: "Copy Link Address", comment: "Context menu: copy the link URL under the pointer"))
        #expect(menu.items[1].title == String(localized: "Open Link", comment: "Context menu: open the link under the pointer"))
        #expect(menu.items[2].isSeparatorItem)
        #expect(menu.items[3].title == "Copy")

        // Trigger the menu items via their target/action.
        let copyItem = menu.items[0]
        _ = (copyItem.target as AnyObject?)?.perform(copyItem.action, with: copyItem)
        #expect(copied == targetURL)

        let openItem = menu.items[1]
        _ = (openItem.target as AnyObject?)?.perform(openItem.action, with: openItem)
        #expect(opened == targetURL)

        // Unsafe URLs still offer Copy Link Address, but do not offer Open Link.
        let unsafeMenu = NSMenu()
        let jsURL = try #require(URL(string: "javascript:alert(1)"))
        TaoMacLinkContextMenu.augment(menu: unsafeMenu, for: jsURL, copyAction: { _ in }, openAction: { _ in })
        #expect(unsafeMenu.items.count == 1)
        #expect(unsafeMenu.items[0].title == String(localized: "Copy Link Address", comment: "Context menu: copy the link URL under the pointer"))

        // Render a real StructuredText with two links and verify hit-testing resolves both URLs.
        let host = NSHostingView(
            rootView: StructuredText(markdown: "Visit [Apple](https://apple.com) and [TaoS](https://taos.example)")
                .textual.textSelection(.enabled)
                .font(.system(size: 14))
                .frame(width: 360, height: 60, alignment: .topLeading)
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 60),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = host
        host.frame = NSRect(x: 0, y: 0, width: 360, height: 60)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))

        func findInteractionView(in root: NSView) -> NSView? {
            if TaoMacLinkContextMenu.isTextInteractionView(root) { return root }
            for subview in root.subviews {
                if let found = findInteractionView(in: subview) { return found }
            }
            return nil
        }

        let interactionView = try #require(findInteractionView(in: host))
        // Trigger menu(for:) once so Textual materializes its layouts, just like a real right-click.
        if let synthetic = NSEvent.mouseEvent(
            with: .rightMouseDown,
            location: NSPoint(x: 10, y: 50),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ) {
            _ = interactionView.menu(for: synthetic)
        }

        var foundURLs = Set<String>()
        var foundPlainTextNil = false
        let width = Int(interactionView.bounds.width)
        let midY = interactionView.bounds.midY
        for x in stride(from: 2, to: max(width, 4), by: 4) {
            if let url = TaoMacLinkContextMenu.linkURL(in: interactionView, at: CGPoint(x: CGFloat(x), y: midY)) {
                foundURLs.insert(url.absoluteString)
            } else {
                foundPlainTextNil = true
            }
        }
        #expect(foundURLs.contains("https://apple.com"))
        #expect(foundURLs.contains("https://taos.example"))
        #expect(foundPlainTextNil)
    }
}
