//
//  TaoIOSPadRoot.swift
//  TaoSiOS
//
//  The iPad root (design-spec §3.1, §3.4): the same `TaoIOSChatsSplitView` as the iPhone Chats
//  tab, but without a `TabView` — on iPad the sidebar carries the three destinations instead
//  (Chats is the list, Contacts is the ✎ directory popover, Settings is the me-bar).
//
//  A `TabView` wrapping a split view either produces a double sidebar or collides with the
//  floating tab bar, which is why the doors differ while the rooms stay identical (principle 9).
//

import SwiftUI
import UIKit

struct TaoIOSPadRoot: View {
    @Bindable var model: TaoIOSModel
    @Binding var activeSheet: TaoIOSSheet?

    var body: some View {
        TaoIOSChatsSplitView(
            model: model,
            activeSheet: $activeSheet,
            idiom: .pad
        )
    }
}

/// The sidebar footer (spec §3.4): who I am, how the connection is, and the way into Settings.
/// It is the iPad's answer to the Mac's footer me-bar and to the iPhone's Settings tab.
struct TaoIOSPadMeBar: View {
    @Bindable var model: TaoIOSModel
    let connection: TaoIOSConnectionState

    var body: some View {
        HStack(spacing: 10) {
            Button {
                // §3.4 / G-14: the me-bar avatar opens **Edit Profile**, the same room the Mac's
                // me-bar avatar opens (principle 9).
                model.navigate(to: .settings(.profile), idiom: .pad)
            } label: {
                HStack(spacing: 10) {
                    TaoUIAvatar(
                        image: model.profileAvatar?.image.map(Image.init(uiImage:)),
                        name: ownName,
                        seed: model.account?.accountID ?? "",
                        size: 28,
                        accessibilityHidden: true
                    )
                    Text(ownName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(TaoUIColor.incomingText)
                        .lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // Fix round 2: the label names the destination this button actually has since G-14 —
            // **Edit Profile**, not the Settings root — and is the same sentence the Settings
            // profile row that opens the same page uses. The gear button beside it keeps "Settings".
            .accessibilityLabel(Text(String(
                localized: "\(ownName), edit name and photo",
                comment: "iPad me-bar profile button; opens Edit Profile"
            )))

            Spacer(minLength: 8)

            Button {
                model.navigate(to: .settings(.connection), idiom: .pad)
            } label: {
                HStack(spacing: 6) {
                    TaoIOSConnectionDot(state: connection)
                    Text(connection.text)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(connection.accessibilityLabel))
            .accessibilityValue(Text(model.status))

            Button {
                model.navigate(to: .settings(nil), idiom: .pad)
            } label: {
                Image(systemName: "gearshape")
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(String(localized: "Settings", comment: "iPad me-bar settings button")))
            .accessibilityShowsLargeContentViewer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.bar)
    }

    /// The account's own name (G-14, step I6): the chosen **profile name**, then the contact-share
    /// bundle's, then the short account id. It is never `UIDevice.current.name` — the me-bar is
    /// permanent chrome, and G-14 exists precisely so that the device name ("Anna's iPad") stops
    /// standing in for the account's name (UX-65). The I1 deviation note is discharged with this line.
    private var ownName: String {
        model.ownDisplayName
    }
}

/// The iPad detail column with nothing selected (spec §3.4). The Mac shows the same room.
struct TaoIOSNoChatSelected: View {
    let hasContacts: Bool
    let newChat: () -> Void
    let addContact: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label {
                Text("No Chat Selected")
            } icon: {
                TaoIOSEnsoMark(size: 64)
                    .foregroundStyle(.secondary)
            }
        } description: {
            Text("Choose a conversation, or start a new one.")
        } actions: {
            if hasContacts {
                Button("New Chat", action: newChat)
                    .taoProminentButtonStyle()
            }
            Button("Add Contact", action: addContact)
        }
        .background(TaoUIColor.chatBackground)
        .taoIOSDemoStage("nochat")
    }
}
