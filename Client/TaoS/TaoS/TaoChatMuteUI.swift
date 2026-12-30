//
//  TaoChatMuteUI.swift
//  TaoS, TaoSiOS
//
//  docs/client-ui.md §4.3.1 "Muted chats", §4.15 "Notifications": the bell of a muted chat, the row
//  menu's Mute / Unmute, and the Notifications row of Contact Info, Group Info and We's page.
//

import SwiftUI

nonisolated enum TaoMuteText {
    static var mute: String { String(localized: "chat.mute", comment: "mute: the chat menu item that opens the three choices") }
    static var unmute: String { String(localized: "chat.unmute", comment: "unmute: the chat menu item") }
    static var notifications: String { String(localized: "Notifications", comment: "chat_notifications: the row in Contact Info") }
    static var on: String { String(localized: "chat.notifications.on", comment: "notifications_on: the state of the Notifications row") }
    static var muted: String { String(localized: "Muted", comment: "muted_forever: the state of the Notifications row") }
    static var mutedChat: String { String(localized: "Muted chat", comment: "muted_label: the accessibility label of the crossed bell") }
    static var setByAdmin: String {
        String(localized: "Set by the server admin. You can change it.", comment: "muted_by_admin")
    }
    static var footer: String {
        String(localized: "You will not be notified of new messages in this chat on any of your devices. Calls still ring. The server and its admin can see which chats you muted.",
               comment: "mute_footer")
    }

    static func choice(_ choice: TaoMuteChoice) -> String {
        switch choice {
        case .hour: String(localized: "For an hour", comment: "mute_hour")
        case .morning: String(localized: "Until morning", comment: "mute_morning: until 08:00")
        case .forever: String(localized: "Forever", comment: "mute_forever")
        }
    }

    /// The state on the right of the Notifications row.
    static func state(_ mute: TaoChatMute?, now: Date = Date()) -> String {
        guard let mute else { return on }
        guard let end = mute.end else { return muted }
        return String(localized: "Muted until \(TaoMuteEndText.text(end, now: now))", comment: "mute_until; the argument is a time")
    }
}

/// The crossed bell after a muted chat's name. The row or the header that holds it says the words.
struct TaoMutedBell: View {
    var body: some View {
        Image(systemName: "bell.slash.fill")
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .accessibilityLabel(Text(TaoMuteText.mutedChat))
    }
}

/// The chat menu's item: Unmute, which acts at once, or Mute with the three choices.
struct TaoMuteMenuItem: View {
    let host: any TaoChatMuteHost
    let chatID: String

    var body: some View {
        if host.canMute(chatID) {
            if host.scope.mutes.isMuted(chatID) {
                Button {
                    Task { await host.setMute(nil, for: chatID) }
                } label: {
                    Label(TaoMuteText.unmute, systemImage: "bell")
                }
            } else {
                Menu {
                    TaoMuteChoices(host: host, chatID: chatID)
                } label: {
                    Label(TaoMuteText.mute, systemImage: "bell.slash")
                }
            }
        }
    }
}

private struct TaoMuteChoices: View {
    let host: any TaoChatMuteHost
    let chatID: String

    var body: some View {
        ForEach(TaoMuteChoice.allCases, id: \.self) { choice in
            Button(TaoMuteText.choice(choice)) {
                Task { await host.setMute(choice, for: chatID) }
            }
        }
    }
}

/// Contact Info's row **Notifications**: the state on the right, and a menu of the three choices and
/// Unmute. The caller shows `TaoMuteFooter` under it.
struct TaoMuteRow: View {
    let host: any TaoChatMuteHost
    let chatID: String

    var body: some View {
        let mute = host.scope.mutes.mute(for: chatID)
        // Not a `LabeledContent`: outside a form the Mac puts its value right beside the label.
        HStack(alignment: .firstTextBaseline, spacing: TaoUIMetrics.space[4]) {
            Label(TaoMuteText.notifications, systemImage: mute == nil ? "bell" : "bell.slash")
            Spacer(minLength: 0)
            Menu {
                TaoMuteChoices(host: host, chatID: chatID)
                if mute != nil {
                    Divider()
                    Button(TaoMuteText.unmute) { Task { await host.setMute(nil, for: chatID) } }
                }
            } label: {
                Text(TaoMuteText.state(mute))
                    .multilineTextAlignment(.trailing)
            }
            .fixedSize(horizontal: false, vertical: true)
            #if os(macOS)
            .menuStyle(.button)
            .buttonStyle(.borderless)
            #endif
        }
        .accessibilityElement(children: .contain)
    }
}

/// What a mute does and who knows of it, and whose word the present one is.
struct TaoMuteFooter: View {
    let host: any TaoChatMuteHost
    let chatID: String

    var body: some View {
        VStack(alignment: .leading, spacing: TaoUIMetrics.space[1]) {
            if host.scope.mutes.mute(for: chatID)?.isSetByAdmin == true {
                Text(TaoMuteText.setByAdmin)
            }
            Text(TaoMuteText.footer)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The row and its footer as one part of Contact Info; nothing where a chat has no mute.
struct TaoMuteSection: View {
    let host: any TaoChatMuteHost
    let chatID: String

    var body: some View {
        if host.canMute(chatID) {
            VStack(alignment: .leading, spacing: TaoUIMetrics.space[2]) {
                TaoMuteRow(host: host, chatID: chatID)
                TaoMuteFooter(host: host, chatID: chatID)
            }
        }
    }
}
