//
//  TaoAppScope.swift
//  TaoS, TaoSiOS
//
//  docs/client.md "Account spaces": the parts of an account's space only the apps have — its file
//  caches, archives, settings, previews and system messages.
//

import SwiftUI

nonisolated final class TaoAppScope: TaoAccountScope, @unchecked Sendable {
    let partitions: TaoSavedHistoryPartitions
    let files: TaoRemoteFileCache
    let partUploads = TaoFilePartUploads()
    let avatarVideos: TaoAvatarVideoCache
    let vaultDisk: TaoFileVaultDisk

    @MainActor private(set) lazy var tappedImages = TaoTappedImageMemory()
    @MainActor private(set) lazy var longTexts = TaoLongTexts()
    @MainActor private(set) lazy var settings = TaoAccountSettingsCenter(
        fileURL: isHermetic ? nil : layout.root.appendingPathComponent("account-settings.tsl"), store: store
    )
    @MainActor private(set) lazy var linkPreviews = TaoLinkPreviewCenter(
        directory: layout.root.appendingPathComponent("link-previews", isDirectory: true), store: store,
        settings: settings, tappedImages: tappedImages
    )
    @MainActor private(set) lazy var systemFeed = TaoSystemFeedCenter(
        fileURL: isHermetic ? nil : layout.root.appendingPathComponent("system-messages.tsl"), store: store
    )
    /// docs/client.md "Muted chats".
    @MainActor private(set) lazy var mutes = TaoChatMuteCenter(
        fileURL: isHermetic ? nil : layout.root.appendingPathComponent("chat-mutes.tsl"), store: store, clock: clock
    )
    /// docs/client.md "Signing out".
    @MainActor private(set) lazy var signOut = TaoSignOutState()
    /// The chats whose pinned banner is open.
    @MainActor private(set) lazy var expandedBanners = TaoExpandedBanners(defaults: defaults)
    @MainActor private(set) lazy var avatarPreview = TaoAvatarPreviewPlayer(videos: avatarVideos)
    @MainActor private(set) lazy var miniAppIcons = TaoMiniAppIconCache()
    #if os(iOS)
    @MainActor private(set) lazy var locationSnapshots = TaoIOSLocationSnapshots(
        directory: isHermetic ? nil : FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first.map {
            TaoAccountSlot.directory(slot, in: $0.appendingPathComponent("TaoLocationSnapshots", isDirectory: true))
        }, store: store
    )
    #endif

    init(slot: String = TaoAccountSlot.primary, places: TaoAccountPlaces, registry: TaoAccountRegistryFile? = nil) {
        let root = TaoAccountSlot.directory(slot, in: places.applicationSupport)
        files = TaoRemoteFileCache(root: root.appendingPathComponent("encrypted-file-cache", isDirectory: true))
        avatarVideos = TaoAvatarVideoCache(root: root.appendingPathComponent("avatar-videos", isDirectory: true))
        // One store for the whole space: a key replaced or erased is so for all that seals with it.
        let store = places.localStore(slot: slot)
        partitions = TaoSavedHistoryPartitions(root: root.appendingPathComponent("history-accounts", isDirectory: true), store: store)
        vaultDisk = TaoFileVaultDisk(store: store)
        super.init(slot: slot, places: places, registry: registry, store: store)
    }

    /// Takes away everything this space holds here (docs/client.md "Several accounts", Leaving: no
    /// other space loses a byte). The registry entry goes first and the identity with it: an erase
    /// that is cut short leaves a space without keys, never one that looks whole. `keepsIdentityToTheEnd`
    /// is for a sign-out: its request key may have to repeat the request.
    @MainActor func erase(keepsIdentityToTheEnd: Bool = false) {
        retire()
        let notifications = TaoSpaceNotifications(self), keepingOthers = mayHaveOtherAccounts()
        if keepsIdentityToTheEnd {
            shareTargets.forget()
            store.eraseKey()
            places.didEraseStep?("store-key")
            TaoDeviceErase.eraseFiles(scope: self, keepingOthers: keepingOthers)
        }
        shredKeys(keepingOthers: keepingOthers)
        TaoDeviceErase.eraseEverything(scope: self, keepingOthers: keepingOthers, notifications: notifications)
        defaults.eraseAccount()
        sharedDefaults.eraseAccount()
        places.didEraseStep?("settings")
    }

    /// This space's part of the caches folder outside its root: sealed pictures of maps.
    var cacheFolders: [URL] {
        #if os(iOS)
        guard !isHermetic else { return [] }
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)
            .map { TaoAccountSlot.directory(slot, in: $0.appendingPathComponent("TaoLocationSnapshots", isDirectory: true)) }
        #else
        return []
        #endif
    }

    /// A scope that keeps nothing outside memory and `tmp`: demo, self-test, test host.
    static func hermetic() -> TaoAppScope { TaoAppScope(places: .hermetic()) }
}

/// Which chats show their banner open (docs/client-ui.md, pinned banner): per account, as ids of one
/// server mean nothing on another. The primary space keeps the name of earlier builds.
@MainActor @Observable
final class TaoExpandedBanners {
    nonisolated static let key = "taos.bannerExpanded"
    @ObservationIgnored private let defaults: TaoScopedDefaults
    private var stored: String

    init(defaults: TaoScopedDefaults) {
        self.defaults = defaults
        stored = defaults.string(forKey: Self.key) ?? "[]"
    }

    func contains(_ chatID: String) -> Bool { TaoUIBannerPreferences.expandedContacts(stored).contains(chatID) }

    func set(_ isExpanded: Bool, for chatID: String) {
        stored = TaoUIBannerPreferences.setting(isExpanded, for: chatID, in: stored)
        defaults.set(stored, forKey: Self.key)
    }
}

/// Whoever acts for one account names the space it acts in.
@MainActor protocol TaoScopedHost: AnyObject {
    var scope: TaoAppScope { get }
}

private struct TaoScopeKey: EnvironmentKey {
    /// A view outside any account: nothing kept, previews off until the history is read.
    static let defaultValue = TaoAppScope.hermetic()
}

extension EnvironmentValues {
    /// The space of the account a view shows, for the parts of a message that know no model.
    var taoScope: TaoAppScope {
        get { self[TaoScopeKey.self] }
        set { self[TaoScopeKey.self] = newValue }
    }
}
