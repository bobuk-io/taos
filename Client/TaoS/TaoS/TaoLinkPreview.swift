//
//  TaoLinkPreview.swift
//  TaoS (macOS and iOS)
//
//  Link previews made by the device that shows the message, and the account's settings
//  (docs/client.md "Link previews", "Account settings"; docs/protocol.md "Link Previews",
//  "Account Settings"). The pure rules here run the shared vectors
//  (`Client/tao-core/tests/vectors/link_preview.json`).
//

import CryptoKit
import Foundation
import ImageIO
import Observation
import UniformTypeIdentifiers
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Which link

nonisolated enum TaoLinkCandidate {
    private static let fenced = try! NSRegularExpression(pattern: "```[\\s\\S]*?(?:```|$)")
    private static let inlineCode = try! NSRegularExpression(pattern: "(`+)[\\s\\S]*?\\1")
    private static let mdImage = try! NSRegularExpression(pattern: "!\\[[^\\]]*\\]\\([^)\\s]*\\)")
    private static let mdLink = try! NSRegularExpression(pattern: "\\[[^\\]]*\\]\\(([^)\\s]+)\\)")
    private static let bare = try! NSRegularExpression(pattern: "https://[^\\s<>\"]+")
    private static let blockedSuffixes = [".local", ".internal", ".lan", ".home.arpa"]

    private static func mask(_ text: NSMutableString, _ pattern: NSRegularExpression) {
        for match in pattern.matches(in: text as String, range: NSRange(location: 0, length: text.length)).reversed() {
            text.replaceCharacters(in: match.range, with: String(repeating: " ", count: match.range.length))
        }
    }

    private static func trim(_ url: String) -> String {
        var url = url
        while let last = url.last {
            if ".,:;!?'\"".contains(last) {
                url.removeLast()
            } else if last == ")", url.filter({ $0 == "(" }).count < url.filter({ $0 == ")" }).count {
                url.removeLast()
            } else {
                break
            }
        }
        return url
    }

    /// The first qualifying link of `text` (vectors `candidates`).
    static func first(in text: String) -> String? {
        let working = NSMutableString(string: text)
        mask(working, fenced)
        mask(working, inlineCode)
        mask(working, mdImage)
        let source = working as String
        let full = NSRange(location: 0, length: working.length)
        var found: [(Int, String)] = []
        for match in mdLink.matches(in: source, range: full) {
            found.append((match.range.location, working.substring(with: match.range(at: 1))))
        }
        mask(working, mdLink)
        for match in bare.matches(in: working as String, range: full) {
            found.append((match.range.location, trim(working.substring(with: match.range))))
        }
        for (_, url) in found.sorted(by: { $0.0 < $1.0 }) where qualifies(url) {
            return url
        }
        return nil
    }

    /// The host of an `https://` link that may be previewed, lowercased without a trailing dot.
    static func previewHost(_ url: String) -> String? {
        guard url.count <= 2048, url.hasPrefix("https://") else { return nil }
        let rest = url.dropFirst("https://".count)
        let authority = String(rest.prefix { !"/?#".contains($0) })
        guard !authority.contains("@"), !authority.hasPrefix("[") else { return nil }
        var host = authority
        if let colon = authority.lastIndex(of: ":") {
            let port = authority[authority.index(after: colon)...]
            guard port == "443" else { return nil }
            host = String(authority[..<colon])
        }
        host = host.lowercased()
        while host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty, !TaoPublicAddress.isIPLiteral(host) else { return nil }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, !labels.contains(where: \.isEmpty) else { return nil }
        guard host != "localhost", !blockedSuffixes.contains(where: { host.hasSuffix($0) }) else { return nil }
        return host
    }

    static func qualifies(_ url: String) -> Bool { previewHost(url) != nil }

    /// The domain line of a card: the host without `www.`.
    static func displayHost(_ url: String) -> String {
        let host = previewHost(url) ?? TaoYouTubeLink.host(of: url) ?? url
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }
}

// MARK: - YouTube

nonisolated struct TaoYouTubeLink: Hashable, Sendable {
    var id: String
    var start: Int?

    private static let hosts: Set<String> = [
        "youtube.com", "www.youtube.com", "m.youtube.com", "music.youtube.com",
        "youtube-nocookie.com", "www.youtube-nocookie.com",
    ]
    private static let idPattern = try! NSRegularExpression(pattern: "^[A-Za-z0-9_-]{11}$")
    private static let timePattern = try! NSRegularExpression(pattern: "^(?:(\\d+)h)?(?:(\\d+)m)?(?:(\\d+)s)?$")

    fileprivate static func host(of url: String) -> String? {
        guard let schemeEnd = url.range(of: "://") else { return nil }
        let rest = url[schemeEnd.upperBound...]
        var authority = String(rest.prefix { !"/?#".contains($0) })
        if let at = authority.lastIndex(of: "@") { authority = String(authority[authority.index(after: at)...]) }
        if let colon = authority.lastIndex(of: ":"), !authority.hasPrefix("[") { authority = String(authority[..<colon]) }
        return authority.lowercased()
    }

    private static func queryItems(_ query: Substring) -> [String: String] {
        var items: [String: String] = [:]
        for pair in query.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[1].isEmpty else { continue }
            let key = String(parts[0]).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String(parts[0])
            let value = String(parts[1]).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String(parts[1])
            if items[key] == nil { items[key] = value }
        }
        return items
    }

    /// The longest start a link may ask for: a day. A larger one — or one too large for an `Int` —
    /// is no start at all (`t=9999999999999999h` used to overflow and crash the chat).
    static let maxStartSeconds = 24 * 3600

    static func startSeconds(_ value: String?) -> Int? {
        guard let value, !value.isEmpty else { return nil }
        if value.allSatisfy(\.isASCII), value.allSatisfy(\.isNumber) {
            guard let seconds = Int(value), seconds <= maxStartSeconds else { return nil }
            return seconds
        }
        let range = NSRange(value.startIndex..., in: value)
        guard let match = timePattern.firstMatch(in: value, range: range) else { return nil }
        var total = 0
        var any = false
        for (index, unit) in [(1, 3600), (2, 60), (3, 1)] {
            let groupRange = match.range(at: index)
            guard groupRange.location != NSNotFound, let r = Range(groupRange, in: value) else { continue }
            guard let n = Int(value[r]) else { return nil }
            let (product, productOverflow) = n.multipliedReportingOverflow(by: unit)
            let (sum, sumOverflow) = total.addingReportingOverflow(product)
            guard !productOverflow, !sumOverflow else { return nil }
            total = sum
            any = true
        }
        return any && total <= maxStartSeconds ? total : nil
    }

    /// The video a link points at (vectors `youtube`); `http://` counts for the player.
    static func parse(_ url: String) -> TaoYouTubeLink? {
        guard let schemeEnd = url.range(of: "://") else { return nil }
        let scheme = url[..<schemeEnd.lowerBound].lowercased()
        guard scheme == "http" || scheme == "https", let host = host(of: url) else { return nil }
        let rest = url[schemeEnd.upperBound...]
        let afterAuthority = rest.drop { !"/?#".contains($0) }
        let beforeFragment = afterAuthority.prefix { $0 != "#" }
        let path = beforeFragment.prefix { $0 != "?" }
        let query = beforeFragment.drop { $0 != "?" }.dropFirst()
        let items = queryItems(query)
        let segments = path.split(separator: "/").map(String.init)
        var video: String?
        if host == "youtu.be" {
            video = segments.count == 1 ? segments[0] : nil
        } else if hosts.contains(host) {
            if path == "/watch" {
                video = items["v"]
            } else if segments.count == 2, ["shorts", "live", "embed"].contains(segments[0]) {
                video = segments[1]
            }
        }
        guard let video, idPattern.firstMatch(in: video, range: NSRange(video.startIndex..., in: video)) != nil else {
            return nil
        }
        return TaoYouTubeLink(id: video, start: startSeconds(items["t"] ?? items["start"]))
    }

    var watchURL: URL {
        var string = "https://www.youtube.com/watch?v=\(id)"
        if let start { string += "&t=\(start)s" }
        return URL(string: string)!
    }

    /// "1:30" / "1:02:03".
    var startLabel: String? {
        guard let start, start > 0 else { return nil }
        let h = start / 3600, m = (start % 3600) / 60, s = start % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}

// MARK: - HTML

nonisolated struct TaoLinkPreviewFields: Equatable, Sendable {
    var title: String?
    var description: String?
    var siteName: String?
    var image: String?
}

nonisolated enum TaoLinkPreviewHTML {
    private static let meta = try! NSRegularExpression(pattern: "<meta\\b([^>]*)>", options: .caseInsensitive)
    private static let attr = try! NSRegularExpression(pattern: "([a-zA-Z_:-]+)\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s\"'>]+))")
    private static let titleTag = try! NSRegularExpression(pattern: "<title\\b[^>]*>([\\s\\S]*?)</title>", options: .caseInsensitive)
    private static let headEnd = try! NSRegularExpression(pattern: "</head>", options: .caseInsensitive)
    private static let entity = try! NSRegularExpression(pattern: "&(#[0-9]+|#[xX][0-9a-fA-F]+|amp|lt|gt|quot|apos|nbsp);")
    private static let whitespace = try! NSRegularExpression(pattern: "\\s+")
    private static let named = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": "\u{00A0}"]

    static func decode(_ value: String) -> String {
        let ns = value as NSString
        var result = ""
        var last = 0
        for match in entity.matches(in: value, range: NSRange(location: 0, length: ns.length)) {
            result += ns.substring(with: NSRange(location: last, length: match.range.location - last))
            let name = ns.substring(with: match.range(at: 1))
            var replacement: String?
            if name.hasPrefix("#x") || name.hasPrefix("#X") {
                replacement = UInt32(name.dropFirst(2), radix: 16).flatMap(Unicode.Scalar.init).map { String(Character($0)) }
            } else if name.hasPrefix("#") {
                replacement = UInt32(name.dropFirst()).flatMap(Unicode.Scalar.init).map { String(Character($0)) }
            } else {
                replacement = named[name]
            }
            result += replacement ?? ns.substring(with: match.range)
            last = match.range.location + match.range.length
        }
        result += ns.substring(from: last)
        return result
    }

    static func clean(_ value: String?, limit: Int) -> String? {
        guard let value else { return nil }
        let decoded = decode(value)
        let folded = whitespace.stringByReplacingMatches(
            in: decoded, range: NSRange(location: 0, length: (decoded as NSString).length), withTemplate: " "
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !folded.isEmpty else { return nil }
        let scalars = Array(folded.unicodeScalars)
        guard scalars.count > limit else { return folded }
        var cut = String(String.UnicodeScalarView(scalars.prefix(limit - 1)))
        while let last = cut.unicodeScalars.last, CharacterSet.whitespacesAndNewlines.contains(last) {
            cut.unicodeScalars.removeLast()
        }
        return cut + "…"
    }

    /// The card's fields from a page (vectors `html`).
    static func parse(_ html: String, baseURL: URL) -> TaoLinkPreviewFields {
        let ns = html as NSString
        let headRange = headEnd.firstMatch(in: html, range: NSRange(location: 0, length: ns.length))
        let head = headRange.map { ns.substring(to: $0.range.location) } ?? html
        let headNS = head as NSString
        var metas: [String: String] = [:]
        for match in meta.matches(in: head, range: NSRange(location: 0, length: headNS.length)) {
            let attributes = headNS.substring(with: match.range(at: 1))
            let attrNS = attributes as NSString
            var values: [String: String] = [:]
            for a in attr.matches(in: attributes, range: NSRange(location: 0, length: attrNS.length)) {
                let key = attrNS.substring(with: a.range(at: 1)).lowercased()
                for group in 2...4 where a.range(at: group).location != NSNotFound {
                    values[key] = attrNS.substring(with: a.range(at: group))
                    break
                }
            }
            let key = (values["property"] ?? values["name"] ?? "").lowercased()
            if !key.isEmpty, let content = values["content"],
               !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, metas[key] == nil {
                metas[key] = content
            }
        }
        func first(_ keys: String...) -> String? { keys.lazy.compactMap { metas[$0] }.first }
        var title = first("og:title", "twitter:title")
        if title == nil, let t = titleTag.firstMatch(in: head, range: NSRange(location: 0, length: headNS.length)) {
            let text = headNS.substring(with: t.range(at: 1))
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { title = text }
        }
        var image: String?
        if let raw = first("og:image:secure_url", "og:image", "twitter:image") {
            let decoded = decode(raw).trimmingCharacters(in: .whitespacesAndNewlines)
            image = URL(string: decoded, relativeTo: baseURL)?.absoluteString
            if image?.hasPrefix("https://") != true { image = nil }
        }
        return TaoLinkPreviewFields(
            title: clean(title, limit: 200),
            description: clean(first("og:description", "twitter:description", "description"), limit: 300),
            siteName: clean(first("og:site_name"), limit: 100),
            image: image
        )
    }
}

// MARK: - Addresses

nonisolated enum TaoPublicAddress {
    static func isIPLiteral(_ host: String) -> Bool { v4(host) != nil || v6(host) != nil }

    private static func v4(_ s: String) -> [UInt8]? {
        var addr = in_addr()
        guard inet_pton(AF_INET, s, &addr) == 1 else { return nil }
        return withUnsafeBytes(of: addr) { Array($0) }
    }

    private static func v6(_ s: String) -> [UInt8]? {
        var addr = in6_addr()
        guard inet_pton(AF_INET6, s, &addr) == 1 else { return nil }
        return withUnsafeBytes(of: addr) { Array($0) }
    }

    static func isPublicV4(_ b: [UInt8]) -> Bool {
        switch (b[0], b[1]) {
        case (0, _), (10, _), (127, _): return false
        case (100, 64...127): return false
        case (169, 254): return false
        case (172, 16...31): return false
        case (192, 168): return false
        case (198, 18...19): return false
        default: break
        }
        if b[0] == 192, b[1] == 0, b[2] == 0 { return false }
        if b[0] >= 224 { return false }
        return true
    }

    static func isPublicV6(_ b: [UInt8]) -> Bool {
        if b.allSatisfy({ $0 == 0 }) { return false }
        if b[0..<15].allSatisfy({ $0 == 0 }), b[15] == 1 { return false }
        if b[0] & 0xFE == 0xFC { return false }
        if b[0] == 0xFE, b[1] & 0xC0 == 0x80 || b[1] & 0xC0 == 0xC0 { return false }
        if b[0] == 0xFF { return false }
        if b[0..<10].allSatisfy({ $0 == 0 }), b[10] == 0xFF, b[11] == 0xFF { return isPublicV4(Array(b[12..<16])) }
        if b[0..<12].allSatisfy({ $0 == 0 }) { return isPublicV4(Array(b[12..<16])) }
        if b[0] == 0, b[1] == 0x64, b[2] == 0xFF, b[3] == 0x9B, b[4..<12].allSatisfy({ $0 == 0 }) {
            return isPublicV4(Array(b[12..<16]))
        }
        if b[0] == 0x20, b[1] == 0x02 { return isPublicV4(Array(b[2..<6])) }
        return true
    }

    /// Whether a literal address may be fetched (vectors `addresses`).
    static func isPublic(_ address: String) -> Bool {
        if let b = v4(address) { return isPublicV4(b) }
        if let b = v6(address) { return isPublicV6(b) }
        return false
    }

    /// Validates a `URLSessionTaskTransactionMetrics.remoteAddress` value (stripping any `%zone` suffix).
    static func isPublicRemoteAddress(_ raw: String) -> Bool {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let percent = cleaned.firstIndex(of: "%") { cleaned = String(cleaned[..<percent]) }
        return isPublic(cleaned)
    }

    /// Every address of `host`, resolved here; nil when it does not resolve.
    static func resolve(_ host: String) async -> [String]? {
        await Task.detached(priority: .utility) { () -> [String]? in
            var hints = addrinfo()
            hints.ai_family = AF_UNSPEC
            hints.ai_socktype = SOCK_STREAM
            var result: UnsafeMutablePointer<addrinfo>?
            guard getaddrinfo(host, "443", &hints, &result) == 0, let first = result else { return nil }
            defer { freeaddrinfo(first) }
            var addresses: [String] = []
            var cursor: UnsafeMutablePointer<addrinfo>? = first
            while let info = cursor {
                var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(info.pointee.ai_addr, info.pointee.ai_addrlen, &buffer, socklen_t(buffer.count),
                               nil, 0, NI_NUMERICHOST) == 0 {
                    var text = String(cString: buffer)
                    if let percent = text.firstIndex(of: "%") { text = String(text[..<percent]) }
                    addresses.append(text)
                }
                cursor = info.pointee.ai_next
            }
            return addresses
        }.value
    }

    /// The host resolves, and only to public addresses.
    static func hostIsPublic(_ host: String) async -> Bool {
        guard let addresses = await resolve(host), !addresses.isEmpty else { return false }
        return addresses.allSatisfy(isPublic)
    }
}

// MARK: - Account settings

nonisolated struct TaoAccountSettingEntry: Codable, Equatable, Sendable {
    /// The value as JSON text (any JSON for a key this client does not know).
    var valueJSON: String
    var updatedAt: Int
    var device: String
}

nonisolated enum TaoAccountSettingsRules {
    static let kind = "tao-silence-settings"
    static let linkPreviews = "link_previews"
    static let youtubeInApp = "youtube_in_app"
    static let defaults: [String: Bool] = [linkPreviews: true, youtubeInApp: true]
    /// docs/protocol.md "Account Settings": `self_sync_delegate:<account id>` is true while this
    /// account lets that bot post its own side of their chat ("Delegated Self-Sync"). The broker's
    /// `GET /v1/delegations` is not trusted for it: a delegated copy counts only for a delegate an
    /// own device recorded here.
    static let selfSyncDelegatePrefix = "self_sync_delegate:"

    /// The delegates the entries grant.
    static func selfSyncDelegates(_ entries: [String: TaoAccountSettingEntry]) -> Set<String> {
        Set(entries.compactMap { key, entry in
            guard key.hasPrefix(selfSyncDelegatePrefix), Bool(entry.valueJSON) == true else { return nil }
            let id = String(key.dropFirst(selfSyncDelegatePrefix.count))
            return id.isEmpty ? nil : id
        })
    }

    /// A key whose value must be a boolean.
    private static func isBooleanKey(_ key: String) -> Bool {
        defaults[key] != nil || key.hasPrefix(selfSyncDelegatePrefix)
    }

    private static func isBool(_ value: Any) -> Bool {
        guard let number = value as? NSNumber else { return false }
        return CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    private static func wholeNumber(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, !isBool(number), !CFNumberIsFloatType(number) else { return nil }
        let int = number.int64Value
        return int >= 0 ? Int(int) : nil
    }

    /// Merges one envelope's settings into `entries` (vectors `settings_merge`). The caller checks
    /// that the envelope is the account's own.
    static func merge(_ entries: inout [String: TaoAccountSettingEntry], settings: Any?, device: String) {
        guard let settings = settings as? [String: Any] else { return }
        for (key, raw) in settings {
            guard let entry = raw as? [String: Any], entry.keys.contains("value"),
                  let updatedAt = wholeNumber(entry["updated_at"]) else { continue }
            let value = entry["value"]!
            if isBooleanKey(key), !isBool(value) { continue }
            guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys]),
                  let json = String(data: data, encoding: .utf8) else { continue }
            if let held = entries[key] {
                let newer = updatedAt > held.updatedAt
                    || (updatedAt == held.updatedAt && Array(held.device.utf8).lexicographicallyPrecedes(Array(device.utf8)))
                guard newer else { continue }
            }
            entries[key] = TaoAccountSettingEntry(valueJSON: json, updatedAt: updatedAt, device: device)
        }
    }

    static func merge(_ entries: inout [String: TaoAccountSettingEntry], plaintext: Data, device: String) {
        guard let object = try? JSONSerialization.jsonObject(with: plaintext) as? [String: Any],
              object["version"] as? String == "v1", object["kind"] as? String == kind else { return }
        merge(&entries, settings: object["settings"], device: device)
    }

    static func bool(_ entries: [String: TaoAccountSettingEntry], _ key: String) -> Bool {
        if let json = entries[key]?.valueJSON, let value = Bool(json) { return value }
        return defaults[key] ?? false
    }

    static func plaintext(_ entries: [String: TaoAccountSettingEntry]) -> Data {
        var settings: [String: Any] = [:]
        for (key, entry) in entries {
            let value = (try? JSONSerialization.jsonObject(with: Data(entry.valueJSON.utf8), options: .fragmentsAllowed)) ?? NSNull()
            settings[key] = ["value": value, "updated_at": entry.updatedAt]
        }
        let payload: [String: Any] = ["version": "v1", "kind": kind, "settings": settings]
        return (try? JSONSerialization.data(withJSONObject: payload, options: .sortedKeys)) ?? Data()
    }
}

/// The account's settings on this device (docs/client.md "Account settings"), shared by the views
/// and the model. Sealed on disk with the store key.
@MainActor @Observable
final class TaoAccountSettingsCenter {
    /// nil keeps the settings in memory (a hermetic launch, a test).
    @ObservationIgnored private let fileURL: URL?
    @ObservationIgnored private let store: TaoLocalStore
    /// Link previews were switched off: what was fetched for them goes.
    @ObservationIgnored var previewsWentOff: (() -> Void)?

    init(fileURL: URL?, store: TaoLocalStore) {
        self.fileURL = fileURL
        self.store = store
    }

    private struct Stored: Codable {
        var accountID: String
        var historyRead: Bool
        var pendingSend: Bool
        var entries: [String: TaoAccountSettingEntry]
        var noPreviewMessageIDs: [String]?
    }

    private(set) var accountID: String?
    private(set) var entries: [String: TaoAccountSettingEntry] = [:]
    /// The account's history was read once on this device since the account arrived.
    private(set) var historyRead = false
    @ObservationIgnored private var pendingSend = false
    /// Messages whose sender asked for no preview (`"link_preview": false`).
    private(set) var noPreviewMessageIDs: Set<String> = []
    /// Sends a `tao-silence-settings` plaintext to the account itself; set by the model.
    @ObservationIgnored var sender: ((Data) async -> Bool)?

    private static let purpose = "account-settings"
    #if DEBUG
    /// Tests: the delegations this account granted, in memory only — nothing is written or sent.
    func debugSetSelfSyncDelegates(_ delegates: Set<String>) {
        let prefix = TaoAccountSettingsRules.selfSyncDelegatePrefix
        entries = entries.filter { !$0.key.hasPrefix(prefix) }
        for id in delegates {
            entries[prefix + id] = TaoAccountSettingEntry(valueJSON: "true", updatedAt: 1, device: "test")
        }
    }
    #endif

    var linkPreviews: Bool { TaoAccountSettingsRules.bool(entries, TaoAccountSettingsRules.linkPreviews) }
    var youtubeInApp: Bool { TaoAccountSettingsRules.bool(entries, TaoAccountSettingsRules.youtubeInApp) }
    /// The bots this account let post its own side of their chat (docs/client.md "Delegated Self-Sync").
    var selfSyncDelegates: Set<String> { TaoAccountSettingsRules.selfSyncDelegates(entries) }

    /// The Contact Info switch went through on the broker (or the broker no longer lists a grant):
    /// recorded and sent to the account's other devices like any setting change.
    func setSelfSyncDelegate(_ delegateAccountID: String, granted: Bool, deviceID: String) {
        guard !delegateAccountID.isEmpty else { return }
        let key = TaoAccountSettingsRules.selfSyncDelegatePrefix + delegateAccountID
        guard TaoAccountSettingsRules.bool(entries, key) != granted else { return }
        set(key, granted, deviceID: deviceID)
    }
    /// Previews may be made now.
    var previewsAllowed: Bool { historyRead && linkPreviews }

    /// Reads this account's settings; another account's are dropped.
    func load(accountID: String) {
        guard self.accountID != accountID else { return }
        self.accountID = accountID
        entries = [:]; historyRead = false; pendingSend = false; noPreviewMessageIDs = []
        if let fileURL, let data = try? store.read(fileURL, purpose: Self.purpose),
           let stored = try? JSONDecoder().decode(Stored.self, from: data), stored.accountID == accountID {
            entries = stored.entries
            historyRead = stored.historyRead
            pendingSend = stored.pendingSend
            noPreviewMessageIDs = Set(stored.noPreviewMessageIDs ?? [])
        }
    }

    /// Forgets everything (the account left this device).
    func reset() {
        accountID = nil; entries = [:]; historyRead = false; pendingSend = false; noPreviewMessageIDs = []
        if let fileURL { try? FileManager.default.removeItem(at: fileURL) }
    }

    private func save() {
        guard let fileURL, let accountID else { return }
        let stored = Stored(accountID: accountID, historyRead: historyRead, pendingSend: pendingSend, entries: entries,
                            noPreviewMessageIDs: Array(noPreviewMessageIDs.suffix(5000)))
        guard let data = try? JSONEncoder().encode(stored) else { return }
        try? store.write(data, to: fileURL, purpose: Self.purpose)
    }

    /// A `tao-silence-settings` envelope, live or from history. Only the account's own counts.
    func apply(plaintext: Data, senderAccountID: String, senderDeviceID: String) {
        guard let accountID, senderAccountID == accountID else { return }
        let wasOn = linkPreviews
        var merged = entries
        TaoAccountSettingsRules.merge(&merged, plaintext: plaintext, device: senderDeviceID)
        guard merged != entries else { return }
        entries = merged
        save()
        if wasOn, !linkPreviews { previewsWentOff?() }
    }

    func markHistoryRead() {
        guard accountID != nil, !historyRead else { return }
        historyRead = true
        save()
    }

    func noteNoPreview(_ id: String?) {
        guard let id, !id.isEmpty, accountID != nil, !noPreviewMessageIDs.contains(id) else { return }
        noPreviewMessageIDs.insert(id)
        save()
    }

    func allowsPreview(messageIDs: [String?]) -> Bool {
        !messageIDs.contains { $0.map(noPreviewMessageIDs.contains) ?? false }
    }

    /// A person's change in Settings: kept, then sent to the account's other devices.
    func set(_ key: String, _ value: Bool, deviceID: String) {
        guard accountID != nil else { return }
        let wasOn = linkPreviews
        let now = Int(Date().timeIntervalSince1970 * 1000)
        let stamp = max(now, (entries[key]?.updatedAt ?? 0) + 1)
        entries[key] = TaoAccountSettingEntry(valueJSON: value ? "true" : "false", updatedAt: stamp, device: deviceID)
        pendingSend = true
        save()
        if wasOn, !linkPreviews { previewsWentOff?() }
        Task { await flush() }
    }

    /// Sends the entries when a change has not gone yet (after a change, and after each sync).
    func flush() async {
        guard pendingSend, let sender else { return }
        let plaintext = TaoAccountSettingsRules.plaintext(entries)
        if await sender(plaintext) {
            pendingSend = false
            save()
        }
    }
}

// MARK: - Fetching

nonisolated struct TaoLinkPreview: Codable, Equatable, Sendable {
    var url: String
    var title: String?
    var description: String?
    var siteName: String?
    var image: Data?
    var imageWidth: Int?
    var imageHeight: Int?
    var author: String?
    var youtubeID: String?
    var youtubeUnavailable = false
    var domainOnly = false
    var failed = false
    var fetchedAt: Date

    var host: String { TaoLinkCandidate.displayHost(url) }
    var isYouTube: Bool { youtubeID != nil }
    /// Whether there is a card to show.
    var isShowable: Bool {
        !failed && (isYouTube || domainOnly || title != nil || image != nil)
    }
    var isWideImage: Bool {
        guard let w = imageWidth, let h = imageHeight, h > 0 else { return false }
        return Double(w) / Double(h) >= 1.5
    }
    var isFresh: Bool {
        Date().timeIntervalSince(fetchedAt) < (failed ? 3600 : 7 * 24 * 3600)
    }
}

nonisolated enum TaoLinkPreviewFetcher {
    static let userAgent = "Mozilla/5.0 (compatible; TaoS-LinkPreview)"
    static let consentHosts: Set<String> = [
        "consent.youtube.com", "consent.google.com", "consent.yahoo.com", "guce.yahoo.com", "consent.tiktok.com",
    ]
    static let pageLimit = 512 * 1024
    static let imageLimit = 5 * 1024 * 1024

    private final class Guard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var redirects = 0
        private var nonPublicRemoteAddress = false

        var sawNonPublicRemoteAddress: Bool {
            lock.withLock { nonPublicRemoteAddress }
        }

        // The completion-handler form, not `async -> URLRequest?`: under the apps' NonisolatedNonsendingByDefault
        // the @objc thunk of the async form read a freed argument and crashed the app on any redirect (a
        // vt.tiktok.com short link pasted into the composer, 2026-12-08). Only values cross into the Task.
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            let count = lock.withLock { () -> Int in
                redirects += 1
                return redirects
            }
            guard count <= 5, let url = request.url?.absoluteString, let host = TaoLinkCandidate.previewHost(url) else {
                completionHandler(nil)
                return
            }
            var next = request
            next.setValue(nil, forHTTPHeaderField: "Referer")
            Task.detached(priority: .utility) { [next] in
                completionHandler(await TaoPublicAddress.hostIsPublic(host) ? next : nil)
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
            for tx in metrics.transactionMetrics {
                if let remote = tx.remoteAddress, !TaoPublicAddress.isPublicRemoteAddress(remote) {
                    lock.withLock { nonPublicRemoteAddress = true }
                    return
                }
            }
        }
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 8
        configuration.httpAdditionalHeaders = ["User-Agent": userAgent]
        return URLSession(configuration: configuration)
    }()

    /// Up to `limit` bytes of a public `https` resource, stopping early once `stop` holds. Nil when
    /// the address, a redirect or the limit refuses it.
    private static func get(_ url: String, accept: String, limit: Int, overflowFails: Bool,
                            stop: ((Data) -> Bool)? = nil) async -> (Data, HTTPURLResponse)? {
        guard let host = TaoLinkCandidate.previewHost(url), let target = URL(string: url),
              await TaoPublicAddress.hostIsPublic(host) else { return nil }
        var request = URLRequest(url: target)
        request.setValue(accept, forHTTPHeaderField: "Accept")
        request.setValue(Locale.preferredLanguages.first ?? "en", forHTTPHeaderField: "Accept-Language")
        let guardDelegate = Guard()
        do {
            let (bytes, response) = try await session.bytes(for: request, delegate: guardDelegate)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let finalURL = http.url?.absoluteString,
                  let finalHost = TaoLinkCandidate.previewHost(finalURL),
                  await TaoPublicAddress.hostIsPublic(finalHost) else { return nil }
            var data = Data()
            data.reserveCapacity(min(limit, 64 * 1024))
            var checked = 0
            for try await byte in bytes {
                data.append(byte)
                if data.count >= limit {
                    if overflowFails { return nil }
                    break
                }
                if let stop, data.count - checked >= 4096 {
                    checked = data.count
                    if stop(data) { break }
                }
            }
            guard !guardDelegate.sawNonPublicRemoteAddress else { return nil }
            return (data, http)
        } catch {
            return nil
        }
    }

    private static func decodePage(_ data: Data, response: HTTPURLResponse) -> String {
        if let name = response.textEncodingName {
            let cf = CFStringConvertIANACharSetNameToEncoding(name as CFString)
            if cf != kCFStringEncodingInvalidId,
               let text = String(data: data, encoding: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))) {
                return text
            }
        }
        if let text = String(data: data, encoding: .utf8) { return text }
        return String(decoding: data, as: UTF8.self)
    }

    /// A picture, shrunk to at most 600 px and kept as a JPEG.
    static func thumbnail(_ data: Data) -> (Data, Int, Int)? {
        reencode(data, maxPixelSize: 600, keepingAlpha: false).map { ($0.data, $0.width, $0.height) }
    }

    /// A picture decoded, shrunk to at most `maxPixelSize` and written again — a JPEG, or a PNG when
    /// `keepingAlpha` and it has transparency — so no byte of the original reaches anything else.
    static func reencode(_ data: Data, maxPixelSize: Int, keepingAlpha: Bool)
        -> (data: Data, mimeType: String, width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 8000, height <= 8000 else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let alpha = image.alphaInfo
        let png = keepingAlpha && !(alpha == .none || alpha == .noneSkipFirst || alpha == .noneSkipLast)
        let type = png ? UTType.png : UTType.jpeg
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, (png ? [:] : [kCGImageDestinationLossyCompressionQuality: 0.8]) as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return (output as Data, png ? "image/png" : "image/jpeg", image.width, image.height)
    }

    /// docs/client.md "Inline images": a remote markdown image the person tapped, fetched
    /// under every rule of the preview fetcher — `https` to a public name, each redirect and the
    /// connected address checked, no cookies or cache, at most `imageLimit` bytes, an `image/*`
    /// answer — and re-encoded at most 1600 px. Nil when anything refuses it. Off the main actor:
    /// up to 5 MB are read and decoded.
    @concurrent
    static func image(_ url: String) async -> (data: Data, mimeType: String)? {
        guard let (data, response) = await get(url, accept: "image/*", limit: imageLimit, overflowFails: true),
              (response.mimeType ?? "").lowercased().hasPrefix("image/"),
              let picture = reencode(data, maxPixelSize: 1600, keepingAlpha: true) else { return nil }
        return (picture.data, picture.mimeType)
    }

    private static func picture(_ url: String?) async -> (Data, Int, Int)? {
        guard let url, let data = await guardedImage(url) else { return nil }
        return thumbnail(data)
    }

    /// The bytes of a public `https` picture, fetched like a preview's (call tiles and a bot's
    /// push picture): the address checked at every hop, no cookies or cache, at most `imageLimit`,
    /// and an `image/*` answer. Whether to fetch at all (link previews on) is the caller's to check.
    static func guardedImage(_ url: String) async -> Data? {
        guard let (data, response) = await get(url, accept: "image/*", limit: imageLimit, overflowFails: true),
              (response.mimeType ?? "").hasPrefix("image/") else { return nil }
        return data
    }

    static func fetch(_ url: String) async -> TaoLinkPreview {
        var preview = TaoLinkPreview(url: url, fetchedAt: Date())
        if let video = TaoYouTubeLink.parse(url) {
            preview.youtubeID = video.id
            let oembed = "https://www.youtube.com/oembed?format=json&url=https://www.youtube.com/watch?v=\(video.id)"
            if let (data, _) = await get(oembed, accept: "application/json", limit: 64 * 1024, overflowFails: true),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                preview.title = TaoLinkPreviewHTML.clean(json["title"] as? String, limit: 200)
                preview.author = TaoLinkPreviewHTML.clean(json["author_name"] as? String, limit: 100)
                if let (jpeg, w, h) = await picture("https://i.ytimg.com/vi/\(video.id)/mqdefault.jpg") {
                    preview.image = jpeg; preview.imageWidth = w; preview.imageHeight = h
                }
            } else {
                preview.youtubeUnavailable = true
            }
            return preview
        }
        guard let (data, response) = await get(
            url, accept: "text/html,application/xhtml+xml", limit: pageLimit, overflowFails: false,
            stop: { data in data.range(of: Data("</head>".utf8)) != nil || data.range(of: Data("</HEAD>".utf8)) != nil }
        ) else {
            preview.failed = true
            return preview
        }
        let finalHost = response.url?.host?.lowercased() ?? ""
        if consentHosts.contains(finalHost) {
            preview.domainOnly = true
            return preview
        }
        let mime = (response.mimeType ?? "").lowercased()
        guard mime == "text/html" || mime == "application/xhtml+xml" else {
            preview.domainOnly = true
            return preview
        }
        let fields = TaoLinkPreviewHTML.parse(decodePage(data, response: response), baseURL: response.url ?? URL(string: url)!)
        preview.title = fields.title
        preview.description = fields.description
        preview.siteName = fields.siteName
        if let (jpeg, w, h) = await picture(fields.image) {
            preview.image = jpeg; preview.imageWidth = w; preview.imageHeight = h
        }
        return preview
    }
}

// MARK: - Inline markdown images

/// docs/client.md "Inline images": what an `![alt](source)` in a message may do. Only a `data:`
/// picture is drawn as the bubble is drawn; a remote one shows "Show image · <host>" and is fetched
/// only when tapped, so a message alone never makes the device reach out (no IP or read signal to
/// the sender, nothing on the local network).
nonisolated enum TaoMarkdownImagePolicy: Equatable, Sendable {
    /// `data:…;base64`: decoded in process when the bubble is drawn.
    case inline
    /// `http(s)://`: a placeholder naming the host until the person taps it.
    case onTap(host: String)
    /// Any other scheme: "Image unavailable".
    case unsupported

    static func of(_ source: String) -> TaoMarkdownImagePolicy {
        let lowered = source.lowercased()
        if lowered.hasPrefix("data:") { return .inline }
        guard let url = URL(string: source), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host(percentEncoded: false)?.lowercased(), !host.isEmpty else { return .unsupported }
        return .onTap(host: host)
    }

    /// What a tap on the placeholder does.
    enum Tap: Equatable, Sendable {
        /// Fetch through `TaoLinkPreviewFetcher.image` and show it in place.
        case fetch
        /// The account's link previews are off: the device fetches nothing itself, the browser opens
        /// the address instead.
        case openInBrowser
        /// Demo mode and the test host never reach the network.
        case unavailable
    }

    static func tap(linkPreviews: Bool, hermetic: Bool) -> Tap {
        if hermetic { return .unavailable }
        return linkPreviews ? .fetch : .openInBrowser
    }

    /// The placeholder's words.
    static func showLabel(host: String) -> String {
        String(localized: "Show image · \(host)", comment: "Placeholder of a remote image in a message, loaded only on tap; the argument is the image's host")
    }
}

/// The remote markdown images the person tapped in this run, by address, so a picture stays shown
/// when its row is laid out again. Memory only; the account leaving or previews turned off clears it.
@MainActor
final class TaoTappedImageMemory {
    private static let capacity = 40
    private var images: [String: (data: Data, mimeType: String)] = [:]
    private var order: [String] = []

    func image(for source: String) -> (data: Data, mimeType: String)? { images[source] }

    func store(_ image: (data: Data, mimeType: String), for source: String) {
        if images[source] == nil { order.append(source) }
        images[source] = image
        while order.count > Self.capacity { images[order.removeFirst()] = nil }
    }

    func clear() {
        images = [:]
        order = []
    }
}

/// Previews in memory and on disk (sealed), and the fetches under way: at most three at a time.
@MainActor @Observable
final class TaoLinkPreviewCenter {
    @ObservationIgnored private let directory: URL
    @ObservationIgnored private let store: TaoLocalStore
    @ObservationIgnored private let settings: TaoAccountSettingsCenter
    @ObservationIgnored private let tappedImages: TaoTappedImageMemory

    init(directory: URL, store: TaoLocalStore, settings: TaoAccountSettingsCenter, tappedImages: TaoTappedImageMemory) {
        self.directory = directory
        self.store = store
        self.settings = settings
        self.tappedImages = tappedImages
        settings.previewsWentOff = { [weak self] in self?.clearCache() }
    }

    private(set) var previews: [String: TaoLinkPreview] = [:]
    @ObservationIgnored private var previewOrder: [String] = []
    @ObservationIgnored private var inFlight: [String: Task<TaoLinkPreview, Never>] = [:]
    @ObservationIgnored private var running = 0
    @ObservationIgnored private var waiting: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var generation = 0
    private static let maxMemoryEntries = 200

    nonisolated static let cacheLimit = 50 * 1024 * 1024

    private nonisolated static func key(_ url: String) -> String {
        SHA256.hash(data: Data(url.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func preview(for url: String) -> TaoLinkPreview? { previews[url] }

    /// The composer strips closed with ✕: chat → the link it showed (docs/client.md "Link previews",
    /// Sending). A different first link brings the strip back.
    private(set) var removedDraftLinks: [String: String] = [:]

    func removeDraftLink(_ url: String, chat: String) { removedDraftLinks[chat] = url }

    func isDraftLinkRemoved(_ url: String?, chat: String) -> Bool {
        guard let url else { return false }
        return removedDraftLinks[chat] == url
    }

    /// Whether the draft about to go asks for no preview; forgets the ✕ either way.
    func takeDraftRemoval(text: String, chat: String) -> Bool {
        defer { removedDraftLinks[chat] = nil }
        return isDraftLinkRemoved(TaoLinkCandidate.first(in: text), chat: chat)
    }

    /// Loads the preview of `url` once, from the cache or the network.
    func load(_ url: String) async {
        if let held = previews[url], held.isFresh { return }
        if let task = inFlight[url] { _ = await task.value; return }
        let generation = self.generation
        let key = Self.key(url)
        let task = Task<TaoLinkPreview, Never> { @MainActor [directory, store] in
            if let cached = await Self.readDisk(key: key, in: directory, store: store), cached.url == url, cached.isFresh { return cached }
            await self.acquire()
            defer { self.release() }
            let fresh = await TaoLinkPreviewFetcher.fetch(url)
            await Self.writeDisk(fresh, key: key, in: directory, store: store)
            return fresh
        }
        inFlight[url] = task
        let result = await task.value
        inFlight[url] = nil
        guard generation == self.generation, settings.linkPreviews else { return }
        if previews[url] == nil {
            previewOrder.append(url)
            while previewOrder.count > Self.maxMemoryEntries {
                let oldest = previewOrder.removeFirst()
                previews.removeValue(forKey: oldest)
            }
        }
        previews[url] = result
    }

    private func acquire() async {
        if running < 3 { running += 1; return }
        await withCheckedContinuation { waiting.append($0) }
    }

    private func release() {
        if waiting.isEmpty { running -= 1 } else { waiting.removeFirst().resume() }
    }

    /// Empties the cache (Clear Local History, previews switched off).
    func clearCache() {
        generation += 1
        previews = [:]
        previewOrder = []
        tappedImages.clear()
        Task.detached(priority: .utility) { [directory] in try? FileManager.default.removeItem(at: directory) }
    }

    private nonisolated static func readDisk(key: String, in directory: URL, store: TaoLocalStore) async -> TaoLinkPreview? {
        await Task.detached(priority: .utility) {
            let url = directory.appendingPathComponent("\(key).tsl")
            guard let data = try? store.read(url, purpose: "link-preview/\(key)") else { return nil }
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
            return try? JSONDecoder().decode(TaoLinkPreview.self, from: data)
        }.value
    }

    private nonisolated static func writeDisk(_ preview: TaoLinkPreview, key: String, in directory: URL, store: TaoLocalStore) async {
        await Task.detached(priority: .utility) {
            guard let data = try? JSONEncoder().encode(preview) else { return }
            try? store.write(data, to: directory.appendingPathComponent("\(key).tsl"), purpose: "link-preview/\(key)")
            trim(directory)
        }.value
    }

    private nonisolated static func trim(_ directory: URL) {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys) else { return }
        var entries = files.compactMap { url -> (URL, Date, Int)? in
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { return nil }
            return (url, values.contentModificationDate ?? .distantPast, values.fileSize ?? 0)
        }
        var total = entries.reduce(0) { $0 + $1.2 }
        guard total > cacheLimit else { return }
        entries.sort { $0.1 < $1.1 }
        for (url, _, size) in entries where total > cacheLimit {
            try? FileManager.default.removeItem(at: url)
            total -= size
        }
    }
}

// MARK: - Sending

nonisolated enum TaoLinkPreviewPayload {
    /// `plaintext` with `"link_preview": false` added, when it is a `tao-silence-message`.
    static func withoutPreview(_ plaintext: Data) -> Data {
        guard var object = try? JSONSerialization.jsonObject(with: plaintext) as? [String: Any],
              object["kind"] as? String == "tao-silence-message" else { return plaintext }
        object["link_preview"] = false
        return (try? JSONSerialization.data(withJSONObject: object)) ?? plaintext
    }

    /// Whether a payload asks for no preview.
    static func asksNoPreview(_ plaintext: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: plaintext) as? [String: Any],
              object["kind"] as? String == "tao-silence-message",
              let flag = object["link_preview"] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { return false }
        return !flag.boolValue
    }
}
