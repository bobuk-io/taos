//
//  TaoIOSPhoneRoot.swift
//  TaoSiOS
//
//  The iPhone root: Chats · Saved · Apps · Settings. Contacts open from New Chat / Quick Actions,
//  keeping a destination free for the two daily shortcuts. The style remains the native labelled
//  tab bar; iPad keeps its split-view sidebar.
//

import SwiftUI

struct TaoIOSPhoneRoot: View {
    @Bindable var model: TaoIOSModel
    @Binding var activeSheet: TaoIOSSheet?

    var body: some View {
        TabView(selection: tabBinding) {
            Tab("Chats", systemImage: "bubble.left.and.bubble.right", value: TaoIOSTab.chats) {
                TaoIOSChatsSplitView(
                    model: model,
                    activeSheet: $activeSheet,
                    idiom: .phone
                )
            }
            .badge(model.totalUnreadCount)

            Tab("Saved", systemImage: "bookmark", value: TaoIOSTab.savedMessages) {
                TaoIOSPhoneSavedMessagesTab(model: model, isTopmost: activeSheet == nil)
            }

            // Mini Apps' first-class door on iPhone (§4.3.2): the tab is always there, so the bar
            // never reflows; without Mini Apps on the server it says so.
            Tab("Apps", systemImage: "square.grid.2x2", value: TaoIOSTab.apps) {
                if model.supportsMiniApps {
                    TaoMiniAppLaunchpad(model: model, showsCloseButton: false)
                } else {
                    ContentUnavailableView(
                        "No Mini Apps",
                        systemImage: "square.grid.2x2",
                        description: Text("Apps shared by your subscribed bots will appear here.")
                    )
                }
            }

            Tab("Settings", systemImage: "gearshape", value: TaoIOSTab.settings) {
                TaoIOSSettingsRoot(model: model, activeSheet: $activeSheet, isSheet: false)
            }
            // The other accounts' unread; Chats counts this one's.
            .badge((model.accountsHost?.totalUnread ?? 0) - (model.accountsHost?.unread(of: model) ?? 0))
        }
        .background { TaoIOSSettingsTabPress { model.accountsHost?.isSwitcherShown = true } }
        .tint(TaoUIColor.accentText)
        .taoIOSTabBarChrome()
    }

    private var tabBinding: Binding<TaoIOSTab> {
        Binding(get: { model.tab }, set: { model.setTab($0) })
    }

}

private struct TaoIOSPhoneSavedMessagesTab: View {
    @Bindable var model: TaoIOSModel
    let isTopmost: Bool

    var body: some View {
        Group {
            if let accountID = model.account?.accountID {
                NavigationStack {
                    TaoIOSChatView(
                        model: model,
                        contactID: accountID,
                        idiom: .phone,
                        isTopmost: isTopmost
                    )
                }
                .task { model.ensureSavedMessagesContact() }
            } else {
                ContentUnavailableView("Saved Messages", systemImage: "bookmark")
            }
        }
    }
}

private extension View {
    /// iOS 26 minimizes the tab bar on scroll, which hides the labels the tab bar exists for.
    @ViewBuilder
    func taoIOSTabBarChrome() -> some View {
        if #available(iOS 26.0, *) {
            tabBarMinimizeBehavior(.never)
        } else {
            self
        }
    }
}
