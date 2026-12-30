//
//  TaoSystemMessages.swift
//  TaoS
//
//  docs/client.md "System messages", shared by macOS (`TaoClientModel`) and iOS (`TaoIOSModel`):
//  the Server feed's store, how it keeps up with the broker, and its row and page. The wire
//  payloads and the words are in TaoCore.swift (the iOS notification extension words pushes too).
//

import Foundation
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// The Server feed: one more row in Chats that is neither a contact nor a chat with anybody. Its
/// selection id is never an account id (base62, 43 characters), We's or a group's.
nonisolated enum TaoSystemFeed {
    static let chatID = "system"
    /// The SF Symbol of the row, never an avatar.
    static let symbol = "server.rack"
    /// A push of `kind: system` and the Mac's own notification group here.
    static let threadIdentifier = "taos-system"
    /// The broker keeps an account's 200 newest; so does the device.
    static let keptMessages = 200
    /// One local clock line a day at most.
    static let clockNoticeInterval: TimeInterval = 24 * 60 * 60

    /// Where the row sorts among the chats on screen, like any chat: after the pinned ones, before
    /// the first chat whose last message is older than the feed's (or that has none).
    static func rowIndex(ids: [String], isPinned: (String) -> Bool, lastActivity: (String) -> Date?, feedDate: Date) -> Int {
        ids.firstIndex { !isPinned($0) && (lastActivity($0) ?? .distantPast) < feedDate } ?? ids.count
    }
}

/// The account's system messages on this device, and the local lines the client writes itself.
/// Sealed with the store key in `Application Support/TaoS/system-messages.tsl` (docs/client.md
/// "Local store encryption"), so a wipe erases it with the rest; another account's feed is dropped.
@MainActor @Observable
final class TaoSystemFeedCenter {

    private struct Stored: Codable {
        var accountID: String
        var messages: [TaoSystemMessage]
        var readUpToID: Int
        var localLines: [TaoSystemMessage]
        var lastClockNoticeAt: Date?
        var serverName: String?
    }

    private(set) var accountID: String?
    /// The broker's, oldest first, ids above 0.
    private(set) var messages: [TaoSystemMessage] = []
    /// Shared by the account's devices; only grows.
    private(set) var readUpToID = 0
    /// Lines this device wrote (the clock): ids below 0, never unread, never sent or synced.
    private(set) var localLines: [TaoSystemMessage] = []
    /// The server's `name` from `GET /v1/server-info`: the row's title.
    private(set) var serverName: String?
    @ObservationIgnored private var lastClockNoticeAt: Date?
    @ObservationIgnored var syncTask: Task<Void, Never>?
    @ObservationIgnored private let fileURL: URL?
    @ObservationIgnored private let store: TaoLocalStore

    private static let purpose = "system-messages"

    /// `fileURL` nil keeps the feed in memory (tests).
    init(fileURL: URL?, store: TaoLocalStore) {
        self.fileURL = fileURL
        self.store = store
    }

    /// The newest message id this device has: the cursor of the next read.
    var newestID: Int { messages.last?.id ?? 0 }
    var unreadCount: Int { messages.reduce(0) { $0 + ($1.id > readUpToID ? 1 : 0) } }
    /// Every line, server's and local, oldest first.
    var lines: [TaoSystemMessage] {
        (messages + localLines).sorted { ($0.createdAtMs, $0.id) < ($1.createdAtMs, $1.id) }
    }
    var lastLine: TaoSystemMessage? { lines.last }

    /// Reads this account's feed; another account's is dropped.
    func load(accountID: String) {
        guard self.accountID != accountID else { return }
        syncTask?.cancel()
        syncTask = nil
        self.accountID = accountID
        messages = []; readUpToID = 0; localLines = []; serverName = nil; lastClockNoticeAt = nil
        guard let fileURL,
              let data = try? store.read(fileURL, purpose: Self.purpose),
              let stored = try? JSONDecoder().decode(Stored.self, from: data),
              stored.accountID == accountID else { return }
        messages = stored.messages
        readUpToID = stored.readUpToID
        localLines = stored.localLines
        serverName = stored.serverName
        lastClockNoticeAt = stored.lastClockNoticeAt
    }

    /// Forgets everything (the account left this device).
    func reset() {
        syncTask?.cancel()
        syncTask = nil
        accountID = nil; messages = []; readUpToID = 0; localLines = []; serverName = nil; lastClockNoticeAt = nil
        if let fileURL { try? FileManager.default.removeItem(at: fileURL) }
    }

    func setServerName(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != serverName else { return }
        serverName = trimmed
        save()
    }

    /// One page of `GET /v1/system-messages`: the messages this device did not have, in order.
    @discardableResult
    func merge(_ page: TaoSystemMessagesPage) -> [TaoSystemMessage] {
        let known = Set(messages.map(\.id))
        let fresh = page.messages.filter { $0.id > 0 && !known.contains($0.id) }
        var changed = false
        if !fresh.isEmpty {
            messages = Array((messages + fresh).sorted { $0.id < $1.id }.suffix(TaoSystemFeed.keptMessages))
            changed = true
        }
        if page.readUpToID > readUpToID {
            readUpToID = page.readUpToID
            changed = true
        }
        if changed { save() }
        return fresh
    }

    /// Read up to `id` (it only grows).
    func setReadUpTo(_ id: Int) {
        guard id > readUpToID else { return }
        readUpToID = id
        save()
    }

    /// docs/client.md "System messages", the clock: while `|offset| ≥ 300 s` a local `clock.skew`
    /// line, at most once a day. True when a line was added.
    @discardableResult
    func noteClockOffset(_ offset: Int, now: Date = Date()) -> Bool {
        guard accountID != nil, abs(offset) >= TaoRequestClock.noticeableOffset else { return false }
        if let last = lastClockNoticeAt, now.timeIntervalSince(last) < TaoSystemFeed.clockNoticeInterval, now >= last {
            return false
        }
        lastClockNoticeAt = now
        let id = (localLines.map(\.id).min() ?? 0) - 1
        localLines.append(TaoSystemMessage(
            id: id, code: TaoSystemMessageText.clockSkewCode, severity: "info",
            params: ["offset_seconds": .number(Double(offset))],
            text: TaoSystemMessageText.clockSkew(offsetSeconds: offset),
            createdAtMs: Int64((now.timeIntervalSince1970 * 1000).rounded())
        ))
        localLines = Array(localLines.suffix(TaoSystemFeed.keptMessages))
        save()
        return true
    }

    private func save() {
        guard let fileURL, let accountID else { return }
        let stored = Stored(accountID: accountID, messages: messages, readUpToID: readUpToID, localLines: localLines,
                            lastClockNoticeAt: lastClockNoticeAt, serverName: serverName)
        guard let data = try? JSONEncoder().encode(stored) else { return }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? store.write(data, to: fileURL, purpose: Self.purpose)
    }
}

// MARK: - Keeping up (docs/client.md "System messages", "Keeping up")

@MainActor
protocol TaoSystemFeedHost: TaoSharedSecurityModel {
    /// The feed changed (new messages, read, a local line): the badge follows it; the Mac notifies a
    /// newly arrived `security` message (`fresh`).
    func systemFeedDidChange(fresh: [TaoSystemMessage])
}

extension TaoSystemFeedHost {
    var systemFeed: TaoSystemFeedCenter { scope.systemFeed }

    var supportsSystemMessages: Bool { serverCapabilities.contains(TaoSystemMessageText.capability) }

    /// The feed belongs to the account signed in here.
    private var systemFeedIsCurrent: Bool {
        guard let owner = account?.accountID else { return false }
        return systemFeed.accountID == owner
    }

    /// The row is there from its first line (the server's or the clock's).
    var showsSystemFeed: Bool { systemFeedIsCurrent && systemFeed.lastLine != nil }

    var systemFeedUnreadCount: Int { systemFeedIsCurrent ? systemFeed.unreadCount : 0 }

    /// The server's `name`; "TaoS" until it is read (docs/client-ui.md §4.17.0).
    var systemFeedTitle: String {
        if systemFeedIsCurrent, let name = systemFeed.serverName { return name }
        return "TaoS"
    }

    /// Loads the signed-in account's feed (a hermetic launch keeps none).
    func prepareSystemFeed() {
        guard !isHermeticLaunch, let account else { return }
        systemFeed.load(accountID: account.accountID)
    }

    /// Startup step 1a read the broker: its name titles the feed, and the feed is read once.
    func noteSystemServerInfo(_ info: ServerInfoPayload) {
        guard !isHermeticLaunch, account != nil else { return }
        prepareSystemFeed()
        systemFeed.setServerName(info.name)
        noteClockForSystemFeed()
        syncSystemMessages()
    }

    /// After an inbox poll: `system_revision` above the newest id here means news.
    func noteInboxSystemRevision(_ revision: Int?) {
        guard !isHermeticLaunch, account != nil else { return }
        prepareSystemFeed()
        noteClockForSystemFeed()
        guard let revision, revision > systemFeed.newestID else { return }
        syncSystemMessages()
    }

    /// While the clock is off by five minutes or more, the local line (at most once a day).
    func noteClockForSystemFeed() {
        guard systemFeedIsCurrent, systemFeed.noteClockOffset(scope.clock.offset) else { return }
        systemFeedDidChange(fresh: [])
    }

    /// `GET /v1/system-messages?after=<newest id>`, paging while `has_more`; one read at a time.
    func syncSystemMessages() {
        guard !isHermeticLaunch, supportsSystemMessages, systemFeedIsCurrent, systemFeed.syncTask == nil else { return }
        let feed = systemFeed
        feed.syncTask = Task { [weak self] in
            await self?.readSystemMessages()
            feed.syncTask = nil
        }
    }

    func readSystemMessages() async {
        guard let owner = account?.accountID, systemFeed.accountID == owner else { return }
        var after = systemFeed.newestID
        var fresh: [TaoSystemMessage] = []
        let readBefore = systemFeed.readUpToID
        // A page is at most 200 and the broker keeps 200 per account; the bound only stops a broker
        // that keeps answering `has_more`.
        for _ in 0..<10 {
            guard !Task.isCancelled,
                  let page: TaoSystemMessagesPage = try? await signedRequest(
                      method: "GET", path: "/v1/system-messages", body: Data(),
                      query: "?after=\(after)&limit=\(TaoSystemFeed.keptMessages)"
                  ),
                  account?.accountID == owner, systemFeed.accountID == owner else { break }
            fresh += systemFeed.merge(page)
            guard page.hasMore, let last = page.messages.last?.id, last > after else { break }
            after = last
        }
        if !fresh.isEmpty || systemFeed.readUpToID != readBefore { systemFeedDidChange(fresh: fresh) }
    }

    /// The feed is open: everything shown is read, here and on the account's other devices.
    func markSystemFeedRead() {
        guard systemFeedIsCurrent else { return }
        let newest = systemFeed.newestID
        guard newest > systemFeed.readUpToID else { return }
        systemFeed.setReadUpTo(newest)
        systemFeedDidChange(fresh: [])
        guard supportsSystemMessages, !isHermeticLaunch else { return }
        Task { [weak self] in
            guard let self else { return }
            let response: TaoSystemMessagesReadResponse? = try? await signedJSON(
                method: "PUT", path: "/v1/system-messages/read", payload: TaoSystemMessagesReadRequest(upToID: newest)
            )
            if let response, systemFeedIsCurrent { systemFeed.setReadUpTo(response.readUpToID) }
        }
    }

    /// Messages that came in a sync, worth a notification: `security`, unread, and recent — a first
    /// read of an account's whole feed is not news.
    func notifiableSystemMessages(_ fresh: [TaoSystemMessage], now: Date = Date()) -> [TaoSystemMessage] {
        fresh.filter { $0.isSecurity && $0.id > systemFeed.readUpToID && now.timeIntervalSince($0.date) < 15 * 60 }
    }
}

// MARK: - The row and the page (docs/client-ui.md §4.17.0)

/// The feed's icon, drawn in code: `server.rack` in white on a circle in the secondary label colour,
/// about half its diameter.
struct TaoSystemFeedIcon: View {
    var size: CGFloat

    var body: some View {
        Image(systemName: TaoSystemFeed.symbol)
            .font(.system(size: size * 0.5, weight: .medium))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(Color.secondary, in: Circle())
            .accessibilityHidden(true)
    }
}

/// The Server feed's row in Chats: the server's name, its subtitle line "Server", then the last
/// line's words; placed and badged like a chat. Its menu has only **Mark as Read**.
struct TaoSystemFeedRow: View {
    let title: String
    let lastLine: TaoSystemMessage?
    let unreadCount: Int
    var avatarSize: CGFloat = TaoUIMetrics.rowAvatar
    /// The name this device has for a chat a line is about.
    var chatName: (String) -> String? = { _ in nil }
    let markRead: () -> Void

    private var words: String { lastLine.map { TaoSystemMessageText.words(for: $0, chatName: chatName) } ?? "" }

    var body: some View {
        HStack(alignment: .top, spacing: TaoUIMetrics.space[4]) {
            TaoSystemFeedIcon(size: avatarSize)
            VStack(alignment: .leading, spacing: TaoUIMetrics.space[0]) {
                HStack(spacing: TaoUIMetrics.space[1]) {
                    Text(title)
                        .fontWeight(.semibold)
                        .lineLimit(1)
                    Spacer(minLength: TaoUIMetrics.space[1])
                    if let lastLine {
                        Text(TaoUIDate.rowTimestamp(lastLine.date))
                            .font(.caption)
                            .foregroundStyle(unreadCount > 0 ? AnyShapeStyle(TaoUIColor.accentText) : AnyShapeStyle(.secondary))
                    }
                }
                Text(TaoSystemMessageText.feedSubtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                HStack(alignment: .top, spacing: TaoUIMetrics.space[1]) {
                    Text(words)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: TaoUIMetrics.space[1])
                    if unreadCount > 0 {
                        Text(unreadCount.formatted())
                            .font(.caption.weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(TaoUIColor.onAccent)
                            .padding(.horizontal, 6)
                            .frame(minWidth: 20, minHeight: 20)
                            .background(TaoUIColor.accentFill, in: Capsule())
                    }
                }
            }
        }
        .padding(.vertical, TaoUIMetrics.space[2])
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text([title, TaoSystemMessageText.feedSubtitle, words].joined(separator: ", ")))
        .contextMenu {
            if unreadCount > 0 {
                Button(action: markRead) {
                    Label(String(localized: "Mark as Read", comment: "Chat row menu item"), systemImage: "checkmark.message")
                }
            }
        }
    }
}

/// Inside the feed: no bubbles and no composer. Each line is full-width text with its time on the
/// right, under date separators like a chat; `security` lines stand out. Nothing but reading and
/// copying a line. The header is the icon and the server's name, subtitled "Server".
struct TaoSystemFeedView: View {
    let feed: TaoSystemFeedCenter
    let title: String
    /// The name this device has for a chat a line is about, and the way there.
    var chatName: (String) -> String? = { _ in nil }
    var openChat: (String) -> Void = { _ in }
    /// The feed is on screen and its newest line shown.
    let markRead: () -> Void

    private struct Day: Identifiable {
        var id: Date
        var lines: [TaoSystemMessage]
    }

    /// A line about a chat this device has opens it.
    private func openAction(_ line: TaoSystemMessage) -> (() -> Void)? {
        guard let chatID = TaoSystemMessageText.chatID(of: line), chatName(chatID) != nil else { return nil }
        return { openChat(chatID) }
    }

    private static func days(_ lines: [TaoSystemMessage]) -> [Day] {
        let calendar = Calendar.current
        var days: [Day] = []
        for line in lines {
            let day = calendar.startOfDay(for: line.date)
            if days.last?.id == day { days[days.count - 1].lines.append(line) } else { days.append(Day(id: day, lines: [line])) }
        }
        return days
    }

    var body: some View {
        let lines = feed.lines
        ScrollView {
            LazyVStack(alignment: .leading, spacing: TaoUIMetrics.space[2]) {
                ForEach(Self.days(lines)) { day in
                    Text(TaoUIDate.daySeparator(day.id))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, TaoUIMetrics.space[2])
                        .accessibilityAddTraits(.isHeader)
                    ForEach(day.lines) { line in
                        TaoSystemFeedLine(line: line, words: TaoSystemMessageText.words(for: line, chatName: chatName),
                                          open: openAction(line))
                            .id(line.id)
                    }
                }
            }
            .padding(.horizontal, TaoUIMetrics.space[6])
            .padding(.vertical, TaoUIMetrics.space[4])
        }
        .defaultScrollAnchor(.bottom)
        .background(TaoUIColor.chatBackground)
        .overlay {
            if lines.isEmpty {
                ContentUnavailableView(title, systemImage: TaoSystemFeed.symbol)
            }
        }
        .navigationTitle(title)
        #if os(macOS)
        .navigationSubtitle(TaoSystemMessageText.feedSubtitle)
        .toolbar {
            ToolbarItem(placement: .navigation) {
                TaoSystemFeedIcon(size: 28)
            }
        }
        #else
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                HStack(spacing: TaoUIMetrics.space[3]) {
                    TaoSystemFeedIcon(size: 32)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(title)
                            .font(.headline)
                            .lineLimit(1)
                        Text(TaoSystemMessageText.feedSubtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
        #endif
        .onAppear(perform: markRead)
        .onChange(of: feed.newestID) { markRead() }
    }
}

private struct TaoSystemFeedLine: View {
    let line: TaoSystemMessage
    let words: String
    let open: (() -> Void)?

    /// The clock line is the client's own (an id below 0).
    private var symbol: String? {
        if line.id < 0 { return "clock.badge.exclamationmark" }
        return line.isSecurity ? "exclamationmark.shield.fill" : nil
    }

    var body: some View {
        if let open {
            Button(action: open) { content }
                .buttonStyle(.plain)
        } else {
            content
        }
    }

    private var content: some View {
        HStack(alignment: .firstTextBaseline, spacing: TaoUIMetrics.space[3]) {
            if let symbol {
                Image(systemName: symbol)
                    .foregroundStyle(line.isSecurity ? AnyShapeStyle(TaoUIColor.warning) : AnyShapeStyle(.secondary))
                    .accessibilityHidden(true)
            }
            Text(words)
                .font(.body)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(TaoUIDate.bubbleTime(line.date))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, TaoUIMetrics.space[4])
        .padding(.vertical, TaoUIMetrics.space[3])
        .background(
            line.isSecurity ? AnyShapeStyle(TaoUIColor.warning.opacity(0.12)) : AnyShapeStyle(Color.clear),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .contentShape(Rectangle())
        .contextMenu {
            Button {
                #if os(macOS)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(words, forType: .string)
                #else
                UIPasteboard.general.string = words
                #endif
            } label: {
                Label("Copy", systemImage: "doc.on.doc")
            }
        }
        .accessibilityElement(children: .combine)
    }
}
