//
//  TaoIOSMediaViewer.swift
//  TaoSiOS
//
//  The full-screen media viewer of design-spec §4.20 (G-24) and the one host that every media action
//  of a surface goes through (G-23): the viewer cover, the Quick Look panel for files and videos, and
//  the share sheet. Created in step I4.
//
//  A bubble, an inline markdown image, a Contact Info tile and a Shared Items row are all deep inside
//  lazy containers, so none of them can own a presentation: a row that scrolls out of view takes its
//  sheet with it. Instead each surface installs `taoIOSMediaHost(model:contactID:)` once, and the
//  leaves call the `\.taoIOSMedia` action they find in the environment — the same shape the macOS
//  stream uses for its Quick Look host.
//

import Foundation
import Photos
import QuickLook
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - What the viewer shows

/// One presentation of the viewer. A fresh `id` every time, so opening the same photo twice really
/// re-presents (the kept rule of the pre-redesign preview sheet, I-ATT-02).
struct TaoIOSMediaViewerTarget: Identifiable {
    let id = UUID()
    /// The chat whose photos the viewer pages through; nil for a leaf with no chat behind it.
    let contactID: String?
    /// The message the photo belongs to — known for an inline markdown image too, which is what
    /// **Show in Chat** and **Reply in Thread** need (spec §4.20 lists them with no inline exception).
    let messageID: UUID?
    /// Whether this presentation pages over the chat's photos. `false` for an inline markdown image,
    /// which §4.9 opens as a **single item**. Its own field, because "which message is this" and
    /// "does this page" are two questions (I4 review round 1: they used to share `messageID`).
    var pagesOverChat: Bool = true
    /// The photo, or nil when the target is a video message.
    let attachment: TaoIOSImageAttachment?
    /// A video message (docs/protocol.md "Video attachments"): its page plays it.
    var video: TaoIOSFileAttachment? = nil
    /// Which tile of the message's album was tapped (§4.9 "Album"); 0 for a lone photo or video.
    var albumIndex: Int = 0
    /// The http(s) address an inline markdown image came from — the viewer's "Copy Link".
    let sourceURL: URL?
    /// The `matchedTransitionSource` this cover zooms from (spec §4.20).
    let sourceID: String?
}

/// One page of the viewer. The bytes, never the decoded image: `UIImage(data:)` is a real decode and
/// the viewer's body re-runs on every zoom callback, so the decode lives in `TaoIOSMediaViewerImages`
/// and happens only for the pages the reader can actually reach (plan §5.2 item 10).
private struct TaoIOSMediaViewerPage: Identifiable {
    let id: UUID
    let messageID: UUID?
    /// A photo page's picture; nil on a video page.
    let attachment: TaoIOSImageAttachment?
    var video: TaoIOSFileAttachment? = nil
    let title: String
    let sourceURL: URL?
}

/// The decoded photos of **one** presentation, kept out of the view struct so a body pass cannot
/// re-decode them. A page is decoded at most once, and only while it is the current page or one of
/// its two neighbours; the window `TaoIOSMediaViewer.pages(model:target:)` builds bounds the rest.
@MainActor
private final class TaoIOSMediaViewerImages {
    private var decoded: [UUID: UIImage?] = [:]
    private var resolved: [UUID: TaoIOSImageAttachment] = [:]

    func resolve(_ image: UIImage, bytes: Data, for page: TaoIOSMediaViewerPage) {
        decoded[page.id] = image
        resolved[page.id] = page.attachment?.resolved(with: bytes)
    }

    func attachment(for page: TaoIOSMediaViewerPage) -> TaoIOSImageAttachment? { resolved[page.id] ?? page.attachment }

    func image(for page: TaoIOSMediaViewerPage) -> UIImage? {
        if let known = decoded[page.id] { return known }
        let image = page.attachment?.image
        decoded[page.id] = image
        return image
    }
}

// MARK: - The media action (environment)

/// The doors a media leaf can open on the surface above it. A value type of closures, so nothing
/// observes it and a row that re-renders 10 times a second costs nothing.
struct TaoIOSMediaAction {
    fileprivate var present: ((TaoIOSMediaViewerTarget) -> Void)?
    fileprivate var preview: ((URL) -> Void)?
    fileprivate var share: ((TaoIOSShareItem) -> Void)?
    fileprivate var location: ((TaoLocation) -> Void)?

    /// True when a host is above this view, so a menu can hide an item instead of showing a dead one
    /// (spec §9 "no dead UI").
    var isAvailable: Bool { present != nil }

    /// Opens the full-screen viewer (spec §4.20).
    func openViewer(_ target: TaoIOSMediaViewerTarget) {
        present?(target)
    }

    /// Opens a location's full-screen map (docs/protocol.md "Locations"). Without a host above the
    /// card the point goes straight to Apple Maps, the card's other door.
    func openLocation(_ location: TaoLocation) {
        guard let open = self.location else {
            TaoIOSLocationActions.openInMaps(location)
            return
        }
        open(location)
    }

    /// §4.9 "Video / file" + G-23: materialise the bytes, then hand the URL to Quick Look. The write
    /// happens **inside this action** — never while a row or a menu is built.
    func openQuickLook(_ file: TaoIOSFileAttachment, model: TaoIOSModel, contactID: String?) {
        guard let preview else { return }
        Task { @MainActor in
            do {
                preview(try await model.temporaryFileURL(for: file))
            } catch {
                model.report(TaoIOSMediaStrings.couldNotOpenFile, kind: .error, contactID: contactID)
            }
        }
    }

    /// A voice note in Quick Look: the call screen's tile of one, where no voice row plays it.
    func openQuickLook(_ audio: TaoIOSAudioAttachment, model: TaoIOSModel, contactID: String?) {
        guard let preview else { return }
        Task { @MainActor in
            do {
                preview(try await model.temporaryFileURL(for: audio))
            } catch {
                model.report(TaoIOSMediaStrings.couldNotOpenFile, kind: .error, contactID: contactID)
            }
        }
    }

    /// §4.14.1 item 10 — the system share sheet over a temp-file URL, which is what gives it
    /// "Save to Files".
    func shareFile(_ file: TaoIOSFileAttachment, model: TaoIOSModel, contactID: String?) {
        guard let share else { return }
        Task { @MainActor in
            do {
                share(.file(try await model.temporaryFileURL(for: file)))
            } catch {
                model.report(TaoIOSMediaStrings.couldNotOpenFile, kind: .error, contactID: contactID)
            }
        }
    }

    func shareAudio(_ audio: TaoIOSAudioAttachment, model: TaoIOSModel, contactID: String?) {
        guard let share else { return }
        Task { @MainActor in
            do {
                share(.file(try await model.temporaryFileURL(for: audio)))
            } catch {
                model.report(TaoIOSMediaStrings.couldNotOpenFile, kind: .error, contactID: contactID)
            }
        }
    }

    /// Images keep the pre-redesign items — `[http(s) source URL?, UIImage]` with the custom
    /// **Copy Image** activity (I-ATT-03 PRESERVE) — and need no temp file.
    func shareImage(_ image: TaoIOSImageAttachment, model: TaoIOSModel, contactID: String? = nil, sourceURL: URL? = nil) {
        guard let share else { return }
        Task { @MainActor in
            do { share(.image(try await model.imageForInteraction(image), sourceURL: sourceURL)) }
            catch where taoMiniAppIsCancellation(error) {}
            catch { model.report(TaoIOSMediaStrings.couldNotOpenFile, kind: .error, contactID: contactID) }
        }
    }

    /// The source URL of an inline markdown image, which is what its Share… can offer from the
    /// message menu (I-CONTENT-02 PRESERVE "long-press share incl. source URL").
    func shareLink(_ url: URL) {
        share?(.link(url))
    }

    /// Save to Photos for a video message: the same add-only access and toasts as for a photo.
    func saveVideoToPhotos(_ video: TaoIOSFileAttachment, model: TaoIOSModel, contactID: String?) {
        Task { @MainActor in
            do {
                try await model.saveVideoToPhotos(video)
                model.report(TaoIOSMediaStrings.savedToPhotos, kind: .success, contactID: contactID)
            } catch {
                model.report(
                    String(localized: "Saving to Photos failed: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"),
                    kind: .error,
                    contactID: contactID,
                    action: .openSettings
                )
            }
        }
    }

    /// §4.14.1 item 11 / §4.20 "Save to Photos": add-only photo-library access, success toast
    /// "Saved to Photos".
    func saveToPhotos(_ image: TaoIOSImageAttachment, model: TaoIOSModel, contactID: String?) {
        Task { @MainActor in
            do {
                try await model.saveImageToPhotos(image)
                model.report(TaoIOSMediaStrings.savedToPhotos, kind: .success, contactID: contactID)
            } catch {
                model.report(
                    String(localized: "Saving to Photos failed: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"),
                    kind: .error,
                    contactID: contactID,
                    // The add-only permission lives in the app's own Settings page (spec §4.21).
                    action: .openSettings
                )
            }
        }
    }
}

/// The two catalogue strings this step adds (spec §4.21): looked up once per process rather than on
/// every menu build.
enum TaoIOSMediaStrings {
    static let couldNotOpenFile = String(
        localized: "Couldn't open the file.",
        comment: "Error toast when an attachment cannot be materialised"
    )
    static let savedToPhotos = String(
        localized: "Saved to Photos",
        comment: "Success toast after saving an image to the photo library"
    )
}

private struct TaoIOSMediaActionKey: EnvironmentKey {
    nonisolated static let defaultValue = TaoIOSMediaAction()
}

private struct TaoIOSMediaZoomNamespaceKey: EnvironmentKey {
    nonisolated static let defaultValue: Namespace.ID? = nil
}

extension EnvironmentValues {
    var taoIOSMedia: TaoIOSMediaAction {
        get { self[TaoIOSMediaActionKey.self] }
        set { self[TaoIOSMediaActionKey.self] = newValue }
    }

    /// The namespace a bubble's photo registers its `matchedTransitionSource` in, so the cover can
    /// zoom out of it (spec §4.20). `nil` outside a host: the cover then cross-fades.
    var taoIOSMediaZoomNamespace: Namespace.ID? {
        get { self[TaoIOSMediaZoomNamespaceKey.self] }
        set { self[TaoIOSMediaZoomNamespaceKey.self] = newValue }
    }
}

// MARK: - The host

extension View {
    /// Registers this view as the `matchedTransitionSource` the viewer zooms out of (spec §4.20).
    /// A leaf with no media host above it simply does not animate.
    func taoIOSMediaZoomSource(id: String) -> some View {
        modifier(TaoIOSMediaZoomSourceModifier(id: id))
    }

    /// Installs the media viewer, the Quick Look panel and the share sheet on this surface, and puts
    /// the action that opens them into the environment. One per surface that can show media: the chat
    /// screen, the thread view, Contact Info and the Shared Items page.
    func taoIOSMediaHost(model: TaoIOSModel, contactID: String? = nil) -> some View {
        modifier(TaoIOSMediaHost(model: model, contactID: contactID))
    }
}

private struct TaoIOSMediaZoomSourceModifier: ViewModifier {
    let id: String
    @Environment(\.taoIOSMediaZoomNamespace) private var namespace

    @ViewBuilder
    func body(content: Content) -> some View {
        if let namespace {
            content.matchedTransitionSource(id: id, in: namespace)
        } else {
            content
        }
    }
}

private struct TaoIOSMediaHost: ViewModifier {
    /// A plain reference: the host reads nothing published, so it must not re-run its body (and
    /// rebuild the cover's content) on every poll cycle.
    let model: TaoIOSModel
    let contactID: String?

    @State private var viewerTarget: TaoIOSMediaViewerTarget?
    @State private var quickLookURL: URL?
    @State private var shareItem: TaoIOSShareItem?
    @State private var locationTarget: TaoIOSLocationTarget?
    @Namespace private var zoom

    /// The viewer, Quick Look or a share sheet is up.
    private var isShowingDecryptedFiles: Bool {
        viewerTarget != nil || quickLookURL != nil || shareItem != nil
    }

    func body(content: Content) -> some View {
        content
            .environment(\.taoIOSMedia, TaoIOSMediaAction(
                present: { viewerTarget = $0 },
                preview: { quickLookURL = $0 },
                share: { shareItem = $0 },
                location: { locationTarget = TaoIOSLocationTarget(location: $0) }
            ))
            .environment(\.taoIOSMediaZoomNamespace, zoom)
            .fullScreenCover(item: $viewerTarget) { target in
                TaoIOSMediaViewer(model: model, target: target, namespace: zoom)
            }
            .fullScreenCover(item: $locationTarget) { target in
                TaoIOSLocationViewer(model: model, location: target.location)
            }
            // §4.20 "Files & videos": one item, no paging — Quick Look supplies zoom, video playback,
            // share, markup and Save to Files.
            .quickLookPreview($quickLookURL)
            #if DEBUG
            // The Quick Look presentation reported no stage, so `ios-F-quicklook` could not be
            // captured by `--expect` at all and the matrix silently kept a stale frame (final audit).
            .onChange(of: quickLookURL) { _, url in
                guard let url else { return }
                TaoIOSDemoDirector.stage("quickLook \(url.lastPathComponent)")
            }
            #endif
            .sheet(item: $shareItem) { item in
                TaoIOSActivityView(item: item)
                    .ignoresSafeArea()
            }
            // docs/client.md "Local store encryption": the decrypted copies these show go when the
            // last of them closes (TaoTemporaryFileViewers).
            .onChange(of: isShowingDecryptedFiles) { _, showing in
                if showing { TaoTemporaryFileViewers.begin() } else { TaoTemporaryFileViewers.end() }
            }
            .onDisappear {
                if isShowingDecryptedFiles { TaoTemporaryFileViewers.end() }
            }
            #if DEBUG
            .taoIOSDemoMediaRoute(model: model, contactID: contactID) { target in
                viewerTarget = target
            } quickLook: { url in
                quickLookURL = url
            }
            .taoIOSDemoLocationStage(model: model, contactID: contactID, openMap: { location in
                locationTarget = TaoIOSLocationTarget(location: location)
            })
            #endif
    }
}

// MARK: - The viewer (design-spec §4.20)

struct TaoIOSMediaViewer: View {
    let model: TaoIOSModel
    let target: TaoIOSMediaViewerTarget
    let namespace: Namespace.ID
    /// The window of the chat's photos this presentation pages over (spec §4.20).
    private let pages: [TaoIOSMediaViewerPage]
    /// `pages` by id — the pager asks "how far is this page from the current one?" on every body pass.
    private let pageIndex: [UUID: Int]

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var selection: UUID
    @State private var isChromeVisible = true
    @State private var shareItem: TaoIOSShareItem?
    @State private var isShowingInfo = false
    /// Which pages are zoomed in, reported by the zoom representable: a swipe down only dismisses
    /// while the photo on screen is unzoomed. One shared flag would let a zoom left behind by a
    /// neighbour disable the gesture on an unzoomed photo — a fresh scroll view starts at 1 and fires
    /// no delegate callback to say so (I4 review round 2) — so the fact is per page, inserted when a
    /// pinch passes 1 and removed when it comes back or the page goes away.
    ///
    /// A **set**, not the live scale: the gesture only ever asks *whether* this page is zoomed, while
    /// `scrollViewDidZoom` fires ~60 times a second during a pinch. Storing the scale wrote `@State`
    /// on every one of those callbacks and re-ran this whole body — the `TabView`, three
    /// `updateUIView` passes and the chrome — for a number nothing reads (I4 review round 3). A pinch
    /// now changes state at most twice.
    @State private var zoomedPages: Set<UUID> = []
    @State private var images = TaoIOSMediaViewerImages()
    @State private var remoteImageRevision = 0

    init(model: TaoIOSModel, target: TaoIOSMediaViewerTarget, namespace: Namespace.ID) {
        self.model = model
        self.target = target
        self.namespace = namespace
        let pages = Self.pages(model: model, target: target)
        self.pages = pages
        pageIndex = Dictionary(
            pages.enumerated().map { ($0.element.id, $0.offset) },
            uniquingKeysWith: { first, _ in first }
        )
        _selection = State(initialValue: target.messageID.map {
            Self.pageID(message: $0, albumIndex: target.pagesOverChat ? target.albumIndex : 0)
        } ?? target.id)
    }

    var body: some View {
        let _ = remoteImageRevision
        NavigationStack {
            ZStack {
                TaoUIColor.mediaViewerBackground
                    .ignoresSafeArea()
                pager
            }
            // §4.21 "Host": while this cover is up it is the window's topmost surface, so it hosts
            // its own feedback — "Saved to Photos" and a save failure belong to the surface that
            // raised them, and the reader stays on photo 3 of 10. Inside the `NavigationStack`, so
            // §4.21's "below the sheet's nav bar" holds. The chat underneath still hosts the same
            // line, but it is fully covered, and the VoiceOver announcement is posted once, by
            // `report(…)` in the model.
            .taoIOSToastHost(model: model, isTopmost: true, contactID: target.contactID)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { chrome }
            // Over black the bars carry no ground of their own (spec §4.20).
            .toolbarBackgroundVisibility(.hidden, for: .navigationBar, .bottomBar)
            .toolbarVisibility(isChromeVisible ? .visible : .hidden, for: .navigationBar, .bottomBar)
        }
        // White glyphs and labels on the black ground, whatever the app's appearance is.
        .preferredColorScheme(.dark)
        .modifier(TaoIOSMediaZoomTransition(
            sourceID: reduceMotion ? nil : target.sourceID,
            namespace: namespace
        ))
        // Swipe ↓ to dismiss (spec §4.20). Simultaneous, so it never takes the pan away from a zoomed
        // photo or the horizontal paging; and only while unzoomed, where nothing else uses a vertical
        // drag. With the zoom transition the system offers the same gesture interactively; this keeps
        // it under Reduce Motion, where there is no zoom transition to drag.
        .simultaneousGesture(
            DragGesture(minimumDistance: 24)
                .onEnded { value in
                    guard !zoomedPages.contains(selection) else { return }
                    guard value.translation.height > 90,
                          abs(value.translation.width) < value.translation.height else { return }
                    dismiss()
                }
        )
        .sheet(item: $shareItem) { item in
            TaoIOSActivityView(item: item)
                .ignoresSafeArea()
        }
        .alert(
            Text(String(localized: "Info", comment: "Media viewer menu item showing the file details")),
            isPresented: $isShowingInfo
        ) {
            Button(String(localized: "OK", comment: "Closes the media viewer's info alert"), role: .cancel) {}
        } message: {
            Text(infoText)
        }
        .taoIOSDemoStage("viewer \(currentPage?.title ?? "")")
    }

    // MARK: Pages

    /// A **window** of the chat's photos in causal order around the tapped one (G-24), or a single
    /// page for an inline markdown image (§4.9). Built in `init`, so nothing here runs per body pass.
    ///
    /// The window is the macOS twin's: the tapped item plus up to 10 earlier and 9 later (spec §4.20
    /// macOS). A chat holds up to `maxSnapshotMessages` cached messages with images of any size,
    /// and a paging `TabView` over a `ForEach` is **not** lazy — without the window one tap on one
    /// photo would build a `UIScrollView` per photo of the whole chat.
    private static func pages(
        model: TaoIOSModel,
        target: TaoIOSMediaViewerTarget
    ) -> [TaoIOSMediaViewerPage] {
        func single() -> [TaoIOSMediaViewerPage] {
            // One page still gets §4.20's "<who> · <day> <time>" whenever the owning message is
            // known — an inline markdown image opens as a single item, not as an anonymous file.
            // The file name is the last resort (a bot banner image carries no message), and it is
            // never lost: ⋯ › Info and the VoiceOver value both show it (I4 review round 2).
            let owner = target.contactID.flatMap { contactID in
                target.messageID.flatMap { model.message(withID: $0, contactID: contactID) }
            }
            return [TaoIOSMediaViewerPage(
                id: target.messageID ?? target.id,
                messageID: target.messageID,
                attachment: target.attachment,
                video: target.video,
                title: owner.map { Self.title(for: $0, model: model) }
                    ?? target.attachment?.filename ?? target.video?.filename ?? "",
                sourceURL: target.sourceURL
            )]
        }
        guard target.pagesOverChat,
              let contactID = target.contactID,
              let messageID = target.messageID else { return single() }
        // `image` here is the attachment, not a decode: the filter costs nothing. Every photo and
        // video of a message is a page of its own, in album order (§4.9 "Album").
        let messages = model.mediaMessages(for: contactID)
        guard let anchor = messages.firstIndex(where: { $0.id == messageID }) else { return single() }
        let window = messages[max(0, anchor - 10)..<min(messages.count, anchor + 10)]
        return window.flatMap { message -> [TaoIOSMediaViewerPage] in
            let title = title(for: message, model: model)
            return message.albumItems.enumerated().map { index, item in
                // The tapped tile may already hold its downloaded bytes: that copy is the one shown.
                let isTarget = message.id == messageID && index == target.albumIndex
                let id = pageID(message: message.id, albumIndex: index)
                switch item {
                case .image(let image):
                    return TaoIOSMediaViewerPage(id: id, messageID: message.id,
                                                 attachment: isTarget ? target.attachment ?? image : image,
                                                 title: title, sourceURL: nil)
                case .video(let video):
                    return TaoIOSMediaViewerPage(id: id, messageID: message.id, attachment: nil,
                                                 video: isTarget ? target.video ?? video : video,
                                                 title: title, sourceURL: nil)
                }
            }
        }
    }

    /// One album tile's page id: the message's own id for the first, a stable one derived from it
    /// for the rest, so the pages of one message never share an id.
    static func pageID(message: UUID, albumIndex: Int) -> UUID {
        guard albumIndex > 0 else { return message }
        var bytes = message.uuid
        bytes.14 ^= 0xA5
        bytes.15 = bytes.15 &+ UInt8(truncatingIfNeeded: albumIndex)
        return UUID(uuid: bytes)
    }

    private var currentPage: TaoIOSMediaViewerPage? {
        pages.first { $0.id == selection } ?? pages.first
    }

    /// The decoded photo of the current page, or nil when it will not decode. Goes through the
    /// presentation's cache, so asking for it in a menu costs a dictionary lookup.
    private var currentImage: UIImage? {
        currentPage.flatMap { images.image(for: $0) }
    }

    private var currentAttachment: TaoIOSImageAttachment? {
        guard let currentPage else { return target.attachment }
        return images.attachment(for: currentPage)
    }

    /// The video of the current page, when it is a video message's.
    private var currentVideo: TaoIOSFileAttachment? {
        currentPage?.video
    }

    /// Whether the share sheet would have anything in it: the decoded photo, the source URL of an
    /// inline markdown image, or a video (shared as its file). `TaoIOSShareItem.image` skips
    /// whichever of the first two is missing, so with neither it presents an empty sheet.
    private var canShare: Bool {
        currentImage != nil || currentPage?.sourceURL != nil || currentVideo != nil
    }

    /// A page the reader can reach without another swipe. Everything else stays an empty ground, so
    /// at most three photos are decoded and at most three `UIScrollView`s carry an image.
    private func isNear(_ page: TaoIOSMediaViewerPage) -> Bool {
        guard let index = pageIndex[page.id] else { return true }
        // A selection outside the window cannot happen, but if it did, `currentPage` falls back to the
        // first page — so this has to agree with it rather than wake every page up.
        return abs(index - (pageIndex[selection] ?? 0)) <= 1
    }

    /// "Mom · Today 14:05" (spec §4.20).
    private static func title(for message: TaoIOSChatMessage, model: TaoIOSModel) -> String {
        let who = message.isOutgoing
            ? String(localized: "You", comment: "The account's own name in the media viewer's title")
            : (model.contact(withID: message.contactID)?.displayName ?? "")
        let when = "\(TaoUIDate.daySeparator(message.timestamp)) \(TaoUIDate.bubbleTime(message.timestamp))"
        return who.isEmpty ? when : "\(who) · \(when)"
    }

    private var pager: some View {
        TabView(selection: $selection) {
            ForEach(pages) { page in
                pageView(page)
                    .tag(page.id)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
        .ignoresSafeArea()
    }

    @ViewBuilder
    private func pageView(_ page: TaoIOSMediaViewerPage) -> some View {
        if !isNear(page) {
            // Two pages away: nothing to show and nothing to decode until a swipe brings it closer.
            Color.clear
        } else if let video = page.video {
            // A video page downloads (with its progress) and plays only while it is the current one.
            TaoVideoPlayerSurface(model: model, video: video.videoSource, isActive: page.id == selection)
                .accessibilityLabel(Text(page.title))
                .accessibilityValue(Text(video.filename))
        } else if let image = images.image(for: page) {
            zoomableImage(image, page: page)
        } else if let attachment = page.attachment, let blob = attachment.blob {
            TaoLazyRemoteAttachment(model: model, reference: blob, filename: attachment.filename) { bytes in
                if let image = UIImage(data: bytes) {
                    zoomableImage(image, page: page).onAppear {
                        images.resolve(image, bytes: bytes, for: page)
                        remoteImageRevision &+= 1
                    }
                } else { ContentUnavailableView("Image Unavailable", systemImage: "photo") }
            }
        } else {
            ContentUnavailableView("Image Unavailable", systemImage: "photo")
                .onTapGesture {
                    withAnimation(.easeInOut(duration: 0.2)) { isChromeVisible.toggle() }
                }
        }
    }

    private func zoomableImage(_ image: UIImage, page: TaoIOSMediaViewerPage) -> some View {
            TaoIOSZoomableImage(
                image: image,
                onSingleTap: { withAnimation(.easeInOut(duration: 0.2)) { isChromeVisible.toggle() } },
                onZoomChange: { scale in
                    // Only the crossing is state: a continuous pinch reports a new scale ~60 times a
                    // second and every one of them would otherwise republish this view.
                    let isZoomed = scale > 1.01
                    guard isZoomed != zoomedPages.contains(page.id) else { return }
                    if isZoomed {
                        zoomedPages.insert(page.id)
                    } else {
                        zoomedPages.remove(page.id)
                    }
                }
            )
            // A scroll view is built unzoomed, and a page that goes away stops being zoomed — both
            // are "not in the set", which is also what a page the set has never heard of means.
            .onDisappear { zoomedPages.remove(page.id) }
            .accessibilityLabel(Text(page.title))
            .accessibilityValue(Text(page.attachment?.filename ?? ""))
    }

    // MARK: Chrome

    @ToolbarContentBuilder
    private var chrome: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button {
                dismiss()
            } label: {
                Label(
                    String(localized: "Close", comment: "Closes the media viewer"),
                    systemImage: "xmark"
                )
            }
        }

        ToolbarItem(placement: .principal) {
            Text(currentPage?.title ?? "")
                .font(.subheadline.weight(.medium))
                .lineLimit(1)
        }

        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                moreMenu
            } label: {
                Label(
                    String(localized: "More", comment: "Media viewer overflow menu"),
                    systemImage: "ellipsis"
                )
            }
        }

        // §4.20's bottom bar is "(⇪ Share) (↓ Save) (💬 Reply)" — the short words, not the glyphs
        // alone. A `Label` inside a toolbar item inherits the bar's icon-only style unless it is told
        // otherwise (the lesson of I2's Talk capsule), and three bare glyphs leave the reader guessing
        // which one saves. The full wording of §4.14.1 stays as each button's VoiceOver label.
        ToolbarItemGroup(placement: .bottomBar) {
            Button {
                if let video = currentVideo {
                    shareVideo(video)
                } else if let attachment = currentAttachment {
                    shareItem = .image(
                        attachment,
                        sourceURL: currentPage?.sourceURL
                    )
                }
            } label: {
                barLabel("Share", systemImage: "square.and.arrow.up")
            }
            .accessibilityLabel(Text(String(
                localized: "Share…",
                comment: "Media viewer and message menu item"
            )))
            // Dimmed when the page has nothing to hand over, which is the rule the ⋯ menu already
            // applies to Copy Image (spec §9 "no dead UI"): a photo that will not decode builds a
            // share item with an **empty** `activityItems`, i.e. a sheet with nothing in it. A source
            // URL is still something to share, so an inline image that failed to decode keeps the
            // button (I4 review round 3).
            .disabled(!canShare)

            Spacer()

            Button {
                save()
            } label: {
                barLabel("Save", systemImage: "photo.badge.arrow.down")
            }
            .accessibilityLabel(Text(String(
                localized: "Save to Photos",
                comment: "Media viewer and message menu item"
            )))
            // Photos can only be given a decoded image or a video; without one the button's whole
            // job is to raise "Saving to Photos failed: …" (I4 review round 3).
            .disabled(currentImage == nil && currentVideo == nil)

            Spacer()

            Button {
                replyInThread()
            } label: {
                barLabel("Reply", systemImage: "arrowshape.turn.up.left")
            }
            .accessibilityLabel(Text(String(
                localized: "Reply in Thread",
                comment: "Hover bar button and context menu item"
            )))
            .disabled(threadRoot == nil)
        }
    }

    /// A `Label` inside a toolbar item inherits the bar's icon-only style, and on iOS 26 the bottom
    /// bar strips the title even from `.labelStyle(.titleAndIcon)` (the clamp I2 met on the Talk
    /// capsule). An explicit `HStack` is not a `Label` and keeps both halves.
    private func barLabel(_ title: String.LocalizationValue, systemImage: String) -> some View {
        HStack(spacing: TaoUIMetrics.space[1]) {
            Image(systemName: systemImage)
                // The three symbols have different optical widths, so laid out freely the gap
                // between glyph and word differed per button — `square.and.arrow.up` sat roughly
                // twice as far from its label as the other two (final audit). One column, wide
                // enough for the widest of them (`photo.badge.arrow.down`) and **trailing**-aligned,
                // puts every glyph's right edge at the same place, so the gap to the word is the
                // spacing and nothing else.
                .frame(width: 30, alignment: .trailing)
            Text(String(localized: title, comment: "Media viewer bottom bar"))
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder
    private var moreMenu: some View {
        // Hidden on the page that reads "Image Unavailable" — an item that silently does nothing is
        // dead UI (spec §9), and Copy Link / Show in Chat beside it are gated the same way.
        if let image = currentImage {
            Button {
                UIPasteboard.general.image = image
            } label: {
                Label(
                    String(localized: "Copy Image", comment: "Message context menu item"),
                    systemImage: "doc.on.clipboard"
                )
            }
        }

        if let link = currentPage?.sourceURL {
            Button {
                UIPasteboard.general.url = link
            } label: {
                Label(
                    String(localized: "Copy Link", comment: "Message context menu item"),
                    systemImage: "link"
                )
            }
        }

        if let messageID = currentPage?.messageID, let contactID = target.contactID {
            Button {
                stepAside { model in
                    model.navigate(to: .chat(contactID: contactID, messageID: messageID))
                }
            } label: {
                Label(
                    String(localized: "Show in Chat", comment: "Media viewer menu item"),
                    systemImage: "bubble.left.and.text.bubble.right"
                )
            }
        }

        Button {
            isShowingInfo = true
        } label: {
            Label(
                String(localized: "Info", comment: "Media viewer menu item showing the file details"),
                systemImage: "info.circle"
            )
        }
    }

    /// "photo.jpg · 1.2 MB · JPEG" (spec §4.20; I-ATT-02 kept the filename and size), and for a
    /// video "video.mp4 · 7 MB · MP4 · 0:12".
    private var infoText: String {
        if let video = currentVideo {
            return ([video.filename, video.sizeDescription, video.typeDescription] + [video.video?.durationText].compactMap { $0 })
                .joined(separator: " · ")
        }
        guard let attachment = currentAttachment else { return "" }
        let type = TaoIOSTypeDescription.of(mimeType: attachment.mimeType, filename: attachment.filename)
        return "\(attachment.filename) · \(attachment.sizeDescription) · \(type)"
    }

    /// A video shares as its file, which is what gives the sheet "Save to Files" (§4.14.1 item 10).
    private func shareVideo(_ video: TaoIOSFileAttachment) {
        Task { @MainActor in
            do {
                shareItem = .file(try await model.temporaryFileURL(for: video))
            } catch {
                model.report(TaoIOSMediaStrings.couldNotOpenFile, kind: .error, contactID: target.contactID)
            }
        }
    }

    // MARK: Actions

    /// §4.20 draws Save as one of three equal bottom-bar actions, and §4.21 gives the toast to the
    /// surface that raised it — which is this one. Neither path dismisses: saving photo 3 of 10 must
    /// not eject the reader from the pager, and a failure must not lose the photo as well.
    private func save() {
        Task { @MainActor in
            let attachment = currentAttachment
            let video = currentVideo
            do {
                if let video {
                    try await model.saveVideoToPhotos(video)
                } else if let attachment {
                    try await model.saveImageToPhotos(attachment)
                } else {
                    return
                }
                model.report(
                    TaoIOSMediaStrings.savedToPhotos,
                    kind: .success,
                    contactID: target.contactID
                )
            } catch {
                model.report(
                    String(localized: "Saving to Photos failed: \(error.localizedDescription)", comment: "Error toast; the last argument is the reason"),
                    kind: .error,
                    contactID: target.contactID,
                    action: .openSettings
                )
            }
        }
    }

    private var threadRoot: TaoIOSChatMessage? {
        guard let contactID = target.contactID, let messageID = currentPage?.messageID else { return nil }
        guard let message = model.messages(for: contactID).first(where: { $0.id == messageID }),
              message.canStartThread else { return nil }
        return message
    }

    private func replyInThread() {
        guard let root = threadRoot else { return }
        stepAside { model in model.openThread(for: root) }
    }

    /// The stream's "step aside, then present" pattern (requests-ios.md, I1 → I6): both of these
    /// actions hand a presentation or a navigation to the surface underneath, and on iPhone the
    /// thread sheet hangs off the very hosting controller this cover is dismissing from. One
    /// dismissal animation first, then act — the same 350 ms the contacts directory and Settings use.
    private func stepAside(_ act: @escaping @MainActor (TaoIOSModel) -> Void) {
        dismiss()
        let model = model
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 350_000_000)
            act(model)
        }
    }
}

#if DEBUG
extension TaoIOSMediaViewer {
    /// The self-test's window on `pages(model:target:)` — the page list is private to this file and
    /// built in `init`, so there is no other way to assert the §4.20 window (G-24).
    static func selfTestPageMessageIDs(
        model: TaoIOSModel,
        target: TaoIOSMediaViewerTarget
    ) -> [UUID?] {
        pages(model: model, target: target).map(\.messageID)
    }

    /// The same window's top-bar titles (§4.20 "<who> · <day> <time>"), so the single-page branch can
    /// be asserted to carry one too rather than the file name (I4 review round 2).
    static func selfTestPageTitles(
        model: TaoIOSModel,
        target: TaoIOSMediaViewerTarget
    ) -> [String] {
        pages(model: model, target: target).map(\.title)
    }
}
#endif

/// The zoom transition of spec §4.20, or nothing at all under Reduce Motion (where the cover
/// cross-fades, which is what `fullScreenCover` does without a navigation transition).
private struct TaoIOSMediaZoomTransition: ViewModifier {
    let sourceID: String?
    let namespace: Namespace.ID

    @ViewBuilder
    func body(content: Content) -> some View {
        if let sourceID {
            content.navigationTransition(.zoom(sourceID: sourceID, in: namespace))
        } else {
            content
        }
    }
}

/// "JPEG" / "PNG" for the Info line.
enum TaoIOSTypeDescription {
    static func of(mimeType: String, filename: String) -> String {
        if let ext = UTType(mimeType: mimeType)?.preferredFilenameExtension
            ?? URL(fileURLWithPath: filename).pathExtension.nilIfEmpty {
            return ext.uppercased()
        }
        return UTType(mimeType: mimeType)?.localizedDescription
            ?? String(localized: "Image", comment: "Fallback type of an image attachment")
    }
}

// MARK: - Pinch and pan (design-spec §4.20)

/// A `UIScrollView` is the robust way to pinch and pan a photo: SwiftUI's `MagnifyGesture` inside a
/// paging `TabView` fights the page pan, and neither keeps the pinch anchored under the fingers.
/// 1–5×, double-tap toggles 1× ↔ 2.5×, single tap toggles the chrome.
struct TaoIOSZoomableImage: UIViewRepresentable {
    let image: UIImage
    let onSingleTap: () -> Void
    let onZoomChange: (CGFloat) -> Void

    func makeUIView(context: Context) -> TaoIOSZoomScrollView {
        let view = TaoIOSZoomScrollView(image: image)
        view.onSingleTap = onSingleTap
        view.onZoomChange = onZoomChange
        return view
    }

    func updateUIView(_ uiView: TaoIOSZoomScrollView, context: Context) {
        uiView.onSingleTap = onSingleTap
        uiView.onZoomChange = onZoomChange
    }
}

final class TaoIOSZoomScrollView: UIScrollView, UIScrollViewDelegate {
    var onSingleTap: (() -> Void)?
    var onZoomChange: ((CGFloat) -> Void)?

    private let imageView: UIImageView
    private var lastLaidOutSize: CGSize = .zero

    init(image: UIImage) {
        imageView = UIImageView(image: image)
        super.init(frame: .zero)
        imageView.contentMode = .scaleAspectFit
        imageView.isUserInteractionEnabled = true
        // §6.1 Smart Invert: a photo keeps its own colours, here as the UIKit spelling of the
        // `.accessibilityIgnoresInvertColors()` every SwiftUI photo carries (step F sweep).
        imageView.accessibilityIgnoresInvertColors = true
        addSubview(imageView)

        delegate = self
        minimumZoomScale = 1
        maximumZoomScale = 5
        bouncesZoom = true
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        backgroundColor = .clear
        contentInsetAdjustmentBehavior = .never
        // Unzoomed the photo fits, so the scroll view has nothing to pan and the paging `TabView`
        // and the swipe-down keep the gesture.
        alwaysBounceHorizontal = false
        alwaysBounceVertical = false

        let double = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        double.numberOfTapsRequired = 2
        addGestureRecognizer(double)
        let single = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap))
        single.numberOfTapsRequired = 1
        single.require(toFail: double)
        addGestureRecognizer(single)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size != lastLaidOutSize, bounds.width > 0, bounds.height > 0 else {
            centerContent()
            return
        }
        lastLaidOutSize = bounds.size
        zoomScale = 1
        imageView.frame = CGRect(origin: .zero, size: bounds.size)
        contentSize = bounds.size
        centerContent()
    }

    @objc private func handleSingleTap() {
        onSingleTap?()
    }

    @objc private func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
        if zoomScale > 1.01 {
            setZoomScale(1, animated: true)
            return
        }
        let point = recognizer.location(in: imageView)
        let scale: CGFloat = 2.5
        let size = CGSize(width: bounds.width / scale, height: bounds.height / scale)
        zoom(
            to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height),
            animated: true
        )
    }

    /// Keeps a zoomed-out photo in the middle instead of pinned to the top-left corner.
    private func centerContent() {
        let extraWidth = max(0, bounds.width - contentSize.width) / 2
        let extraHeight = max(0, bounds.height - contentSize.height) / 2
        contentInset = UIEdgeInsets(top: extraHeight, left: extraWidth, bottom: extraHeight, right: extraWidth)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        imageView
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerContent()
        onZoomChange?(scrollView.zoomScale)
    }
}
