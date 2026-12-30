//
//  TaoLinkPreviewUI.swift
//  TaoS (macOS and iOS)
//
//  The link preview card, the composer's preview strip and the YouTube player
//  (docs/client-ui.md §4.9.1).
//

import SwiftUI
import WebKit
#if os(iOS)
import UIKit
#else
import AppKit
#endif

// MARK: - Where a preview goes

@MainActor
enum TaoLinkPreviewRules {
    /// The link a bubble previews, or nil (docs/client.md "Link previews": direct chats and Saved
    /// only, the account's switch on and its history read, the sender did not opt out).
    static func previewURL(text: String, chatID: String, messageIDs: [String?], scope: TaoAppScope) -> String? {
        let settings = scope.settings
        guard settings.previewsAllowed, !TaoSharedChat.isShared(chatID),
              settings.allowsPreview(messageIDs: messageIDs) else { return nil }
        return TaoLinkCandidate.first(in: text)
    }

    /// The composer's strip: the same rules, for a draft.
    static func draftURL(text: String, chatID: String, scope: TaoAppScope) -> String? {
        let settings = scope.settings
        guard settings.previewsAllowed, !TaoSharedChat.isShared(chatID) else { return nil }
        return TaoLinkCandidate.first(in: text)
    }
}

// MARK: - Card

private func taoImage(_ data: Data) -> Image? {
    #if os(iOS)
    UIImage(data: data).map(Image.init(uiImage:))
    #else
    NSImage(data: data).map(Image.init(nsImage:))
    #endif
}

struct TaoLinkPreviewCard: View {
    @Environment(\.taoScope) private var scope
    let url: String
    let isOutgoing: Bool
    @Environment(\.openURL) private var openURL

    private var center: TaoLinkPreviewCenter { scope.linkPreviews }

    var body: some View {
        Group {
            if let preview = center.preview(for: url), preview.isShowable {
                if preview.isYouTube {
                    youtubeCard(preview)
                } else {
                    linkCard(preview)
                }
            }
        }
        .task(id: url) { await center.load(url) }
    }

    private var barColor: Color { isOutgoing ? Color.white.opacity(0.6) : TaoUIColor.accentText }
    private var domainColor: Color { isOutgoing ? TaoUIColor.outgoingText : TaoUIColor.accentText }
    private var textColor: Color { isOutgoing ? TaoUIColor.outgoingText : TaoUIColor.incomingText }

    private func frame<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(alignment: .top, spacing: 8) {
            RoundedRectangle(cornerRadius: 1.5).fill(barColor).frame(width: 3)
            content()
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(minWidth: 200, alignment: .leading)
    }

    private func linkCard(_ preview: TaoLinkPreview) -> some View {
        frame {
            VStack(alignment: .leading, spacing: 4) {
                if preview.isWideImage, let data = preview.image, let image = taoImage(data) {
                    image.resizable().scaledToFill()
                        .frame(maxWidth: .infinity, maxHeight: 180)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                HStack(alignment: .top, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: preview.host)
                            .font(.caption.weight(.semibold)).foregroundStyle(domainColor).lineLimit(1)
                        if let title = preview.title {
                            Text(verbatim: title).font(.subheadline.weight(.semibold)).foregroundStyle(textColor).lineLimit(2)
                        }
                        if let description = preview.description {
                            Text(verbatim: description).font(.footnote).foregroundStyle(textColor.opacity(0.75)).lineLimit(3)
                        }
                    }
                    Spacer(minLength: 0)
                    if !preview.isWideImage, let data = preview.image, let image = taoImage(data) {
                        image.resizable().scaledToFill().frame(width: 56, height: 56)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if let target = URL(string: url), TaoYouTubeWebView.isSafeExternalURL(target) { openURL(target) }
        }
        #if os(macOS)
        .contextMenu {
            macCardContextMenu(preview: preview, isYouTube: false)
        }
        #endif
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(preview.title.map {
            String(localized: "Link: \($0), \(preview.host)", comment: "Accessibility label of a link preview card")
        } ?? preview.host)
        .accessibilityAddTraits(.isLink)
    }

    private func youtubeCard(_ preview: TaoLinkPreview) -> some View {
        let link = TaoYouTubeLink.parse(url)
        let domain = preview.author.map { "YouTube · \($0)" } ?? "YouTube"
        return frame {
            VStack(alignment: .leading, spacing: 4) {
                if !preview.youtubeUnavailable {
                    ZStack {
                        Color(white: 0.12)
                        if let data = preview.image, let image = taoImage(data) {
                            image.resizable().scaledToFill()
                        }
                        ZStack {
                            Circle().fill(TaoUIColor.mediaOverlay)
                            Image(systemName: "play.fill").font(.system(size: 18, weight: .bold)).foregroundStyle(.white).offset(x: 2)
                        }
                        .frame(width: 46, height: 46)
                    }
                    .aspectRatio(16.0 / 9.0, contentMode: .fit)
                    .frame(maxWidth: .infinity)
                    .overlay(alignment: .bottomLeading) {
                        if let label = link?.startLabel {
                            Text(verbatim: label)
                                .font(.caption2.weight(.semibold).monospacedDigit()).foregroundStyle(.white)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Capsule().fill(TaoUIColor.mediaOverlay)).padding(6)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .contentShape(Rectangle())
                    .onTapGesture { TaoYouTubePresenter.shared.open(url, title: preview.title, author: preview.author, openURL: openURL) }
                }
                Text(verbatim: domain).font(.caption.weight(.semibold)).foregroundStyle(domainColor).lineLimit(1)
                if preview.youtubeUnavailable {
                    Text("Video unavailable", comment: "A YouTube card whose video is private or deleted")
                        .font(.subheadline.weight(.semibold)).foregroundStyle(textColor)
                } else if let title = preview.title {
                    Text(verbatim: title).font(.subheadline.weight(.semibold)).foregroundStyle(textColor).lineLimit(2)
                        .onTapGesture {
                            if let target = URL(string: url), TaoYouTubeWebView.isSafeExternalURL(target) { openURL(target) }
                        }
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(localized: "YouTube video: \(preview.title ?? domain)", comment: "Accessibility label of a YouTube card"))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(named: Text("Play", comment: "Accessibility action of a YouTube card")) {
            TaoYouTubePresenter.shared.open(url, title: preview.title, author: preview.author, openURL: openURL)
        }
        #if os(macOS)
        .contextMenu {
            macCardContextMenu(preview: preview, isYouTube: true)
        }
        #endif
    }

    #if os(macOS)
    @ViewBuilder
    private func macCardContextMenu(preview: TaoLinkPreview, isYouTube: Bool) -> some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(url, forType: .string)
        } label: {
            Label(String(localized: "Copy Link Address", comment: "Context menu: copy the link URL under the pointer"), systemImage: "link")
        }
        if let target = URL(string: url), TaoYouTubeWebView.isSafeExternalURL(target) {
            Button {
                NSWorkspace.shared.open(target)
            } label: {
                Label(String(localized: "Open in Browser"), systemImage: "safari")
            }
        }
        if isYouTube, scope.settings.youtubeInApp {
            Button {
                TaoYouTubePresenter.shared.open(url, title: preview.title, author: preview.author, openURL: openURL)
            } label: {
                Label(String(localized: "Watch in TaoS"), systemImage: "play.rectangle")
            }
        }
    }
    #endif
}

// MARK: - Composer strip

/// Above the field (§4.10 ⑧): the draft's first link, with ✕ for "this message without a preview".
struct TaoComposerLinkPreviewStrip: View {
    @Environment(\.taoScope) private var scope
    let url: String
    let onRemove: () -> Void

    private var center: TaoLinkPreviewCenter { scope.linkPreviews }

    var body: some View {
        let preview = center.preview(for: url)
        HStack(spacing: 8) {
            Group {
                if let data = preview?.image, let image = taoImage(data) {
                    image.resizable().scaledToFill()
                } else {
                    Image(systemName: "link").foregroundStyle(TaoUIColor.accentText)
                }
            }
            .frame(width: 36, height: 36)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: TaoLinkCandidate.displayHost(url))
                    .font(.caption.weight(.semibold)).foregroundStyle(TaoUIColor.accentText).lineLimit(1)
                if let title = preview?.title {
                    Text(verbatim: title).font(.caption).lineLimit(1)
                } else if preview == nil {
                    ProgressView().controlSize(.mini)
                }
            }
            Spacer(minLength: 0)
            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill").font(.system(size: 18)).foregroundStyle(.secondary)
                    #if os(iOS)
                    .frame(width: 44, height: 44)
                    #endif
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Remove Link Preview", comment: "Composer button that sends a message without its link preview"))
            .help(Text("Remove Link Preview", comment: "Composer button that sends a message without its link preview"))
        }
        .padding(.horizontal, 10).padding(.vertical, 4)
        .task(id: url) {
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            await center.load(url)
        }
    }
}

// MARK: - YouTube player

@MainActor @Observable
final class TaoYouTubePresenter {
    static let shared = TaoYouTubePresenter()

    /// The space of the account on screen: its switch and its previews decide. Set at launch.
    @ObservationIgnored var scope: TaoAppScope = .hermetic()

    struct Item: Identifiable, Equatable {
        var link: TaoYouTubeLink
        var url: String
        var title: String?
        var author: String?
        var id: String { url }
    }

    var current: Item?

    /// A YouTube link opens the player while the account's switch is on; anything else opens outside.
    func open(_ url: String, title: String? = nil, author: String? = nil, openURL: OpenURLAction) {
        guard let link = TaoYouTubeLink.parse(url), scope.settings.youtubeInApp else {
            if let target = URL(string: url) { openURL(target) }
            return
        }
        let preview = scope.linkPreviews.preview(for: url)
        current = Item(link: link, url: url, title: title ?? preview?.title, author: author ?? preview?.author)
    }

    /// The `openURL` of every message text and of each window's root: a YouTube link opens the player
    /// (where a window hosts it, `playerHosted`), a `taos://` link goes to the app's own link handling
    /// (`TaoAppLinkRouter`), anything else opens outside only when its scheme is safe.
    func handle(_ url: URL, playerHosted: Bool = true) -> OpenURLAction.Result {
        if playerHosted, let link = TaoYouTubeLink.parse(url.absoluteString), scope.settings.youtubeInApp {
            let preview = scope.linkPreviews.preview(for: url.absoluteString)
            current = Item(link: link, url: url.absoluteString, title: preview?.title, author: preview?.author)
            return .handled
        }
        if TaoAppLinkRouter.isAppLink(url) {
            TaoAppLinkRouter.open(url)
            return .handled
        }
        return TaoYouTubeWebView.isSafeTapURL(url) ? .systemAction : .discarded
    }
}

/// A `taos://` link tapped in a message is never handed to the system — which opens it
/// in whichever app claims the scheme, and used to add contacts or mark a safety code verified
/// without a word. It goes to this app's own link handling instead, where every action asks first
/// or only shows something: a contact link names who it would add and waits for Add, a safety code
/// opens the code to compare, an invitation opens its sheet, a transfer asks.
@MainActor
enum TaoAppLinkRouter {
    /// Set by the app once its model exists (`TaoSApp`, `TaoSiOSApp`); nil drops the link.
    static var handler: (@MainActor (URL) -> Void)?

    static func isAppLink(_ url: URL) -> Bool { url.scheme?.lowercased() == "taos" }

    static func open(_ url: URL) {
        guard isAppLink(url) else { return }
        handler?(url)
    }
}

extension EnvironmentValues {
    /// This window shows the YouTube player (`taoYouTubePlayerHost()`); a window without it — the
    /// Mac's detached Thread window — opens YouTube links outside instead of into a player it
    /// cannot show.
    @Entry var taoYouTubePlayerHosted = false
}

private struct TaoYouTubeHost: ViewModifier {
    @State private var presenter = TaoYouTubePresenter.shared

    func body(content: Content) -> some View {
        content
            .environment(\.openURL, OpenURLAction { presenter.handle($0) })
            .environment(\.taoYouTubePlayerHosted, true)
            #if os(iOS)
            .fullScreenCover(item: $presenter.current) { TaoYouTubePlayerScreen(item: $0) }
            #else
            .sheet(item: $presenter.current) { TaoYouTubePlayerScreen(item: $0) }
            #endif
    }
}

extension View {
    /// The app's YouTube player and the `openURL` that opens it (put once on each window's root).
    func taoYouTubePlayerHost() -> some View { modifier(TaoYouTubeHost()) }
}

struct TaoYouTubePlayerScreen: View {
    let item: TaoYouTubePresenter.Item
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var failed = false
    @State private var copied = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button { dismiss() } label: {
                    Image(systemName: "xmark").font(.body.weight(.semibold)).foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel(Text("Close", comment: "Closes the YouTube player"))
                Spacer()
            }
            .padding(.horizontal, 8)
            Spacer(minLength: 0)
            Group {
                if failed {
                    ContentUnavailableView {
                        Label {
                            Text("This video can't be played in TaoS.", comment: "YouTube player error")
                        } icon: {
                            Image(systemName: "play.slash")
                        }
                    }
                    .foregroundStyle(.white)
                } else {
                    TaoYouTubeWebView(link: item.link) { failed = true }
                }
            }
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .frame(minWidth: 200, minHeight: 200 * 9 / 16)
            VStack(alignment: .leading, spacing: 6) {
                if let title = item.title {
                    Text(verbatim: title).font(.headline).foregroundStyle(.white).lineLimit(2)
                }
                if let author = item.author {
                    Text(verbatim: author).font(.subheadline).foregroundStyle(.white.opacity(0.7))
                }
                HStack(spacing: 12) {
                    Button {
                        openURL(item.link.watchURL)
                    } label: {
                        Text("Open in YouTube", comment: "Opens the video outside TaoS")
                    }
                    Button {
                        copy(item.url)
                        copied = true
                    } label: {
                        Text(copied ? String(localized: "Copied ✓") : String(localized: "Copy Link"))
                    }
                }
                .buttonStyle(.bordered)
                .tint(.white)
                .padding(.top, 4)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            Spacer(minLength: 0)
        }
        .background(Color.black.ignoresSafeArea())
        #if os(macOS)
        .frame(minWidth: 640, idealWidth: 800, minHeight: 520, idealHeight: 620)
        #endif
        // Links inside the screen open outside, never the player again.
        .environment(\.openURL, OpenURLAction { _ in .systemAction })
    }

    private func copy(_ string: String) {
        #if os(iOS)
        UIPasteboard.general.string = string
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
        #endif
    }
}

/// YouTube's own embedded player in the system web view (docs/client.md "Link previews", the
/// player): a local page whose base URL names the app, so the player gets a `Referer` (error 153
/// otherwise), and non-persistent storage.
struct TaoYouTubeWebView {
    let link: TaoYouTubeLink
    let onError: () -> Void

    static var appOrigin: String { "https://\((Bundle.main.bundleIdentifier ?? "taos.app").lowercased())" }

    static func html(_ link: TaoYouTubeLink) -> String {
        let start = link.start.map { ",start:\($0)" } ?? ""
        return """
        <!doctype html><html><head><meta name="viewport" content="width=device-width,initial-scale=1">
        <meta name="referrer" content="strict-origin-when-cross-origin">
        <style>html,body{margin:0;height:100%;background:#000;overflow:hidden}#p{position:absolute;inset:0;width:100%;height:100%}</style>
        </head><body><div id="p"></div>
        <script src="https://www.youtube.com/iframe_api"></script>
        <script>
        function onYouTubeIframeAPIReady(){
          new YT.Player('p',{host:'https://www.youtube-nocookie.com',videoId:'\(link.id)',
            playerVars:{playsinline:1,autoplay:1,rel:0,origin:'\(appOrigin)'\(start)},
            events:{onReady:function(e){e.target.playVideo()},
                    onError:function(e){window.webkit.messageHandlers.tao.postMessage(String(e.data))}}});
        }
        </script></body></html>
        """
    }

    static let allowedHosts = ["youtube.com", "youtube-nocookie.com", "ytimg.com", "googlevideo.com", "google.com",
                               "gstatic.com", "googleapis.com", "doubleclick.net", "googlesyndication.com", "ggpht.com"]

    static func isAppOrigin(_ url: URL) -> Bool {
        guard let origin = URL(string: appOrigin) else { return false }
        return url.scheme?.lowercased() == origin.scheme?.lowercased()
            && url.host?.lowercased() == origin.host?.lowercased()
            && url.port == origin.port
    }

    static func isSafeExternalURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
        return url.host?.isEmpty == false
    }

    /// Schemes a link tapped in chat text may hand to the system (blocks `file://`, `ssh://`,
    /// `smb://`, `javascript:`, etc.). Not `taos`: those go to `TaoAppLinkRouter`.
    static func isSafeTapURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        switch scheme {
        case "http", "https":
            return url.host?.isEmpty == false
        case "mailto":
            return true
        default:
            return false
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        let onError: () -> Void
        init(onError: @escaping () -> Void) { self.onError = onError }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            if ["100", "101", "150", "153", "2", "5"].contains("\(message.body)") { onError() }
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let url = action.request.url else { return .cancel }
            if url.scheme?.lowercased() == "about" || TaoYouTubeWebView.isAppOrigin(url) { return .allow }
            let host = url.host?.lowercased() ?? ""
            let allowed = TaoYouTubeWebView.allowedHosts.contains { host == $0 || host.hasSuffix("." + $0) }
            // A frame inside the player may load what the player needs; the page itself never leaves.
            if allowed, action.targetFrame?.isMainFrame == false { return .allow }
            if action.navigationType == .linkActivated || action.targetFrame == nil || action.targetFrame?.isMainFrame == true {
                guard TaoYouTubeWebView.isSafeExternalURL(url) else { return .cancel }
                await MainActor.run {
                    #if os(iOS)
                    UIApplication.shared.open(url)
                    #else
                    NSWorkspace.shared.open(url)
                    #endif
                }
                return .cancel
            }
            return allowed ? .allow : .cancel
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(onError: onError) }

    func makeWebView(_ context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.mediaTypesRequiringUserActionForPlayback = []
        #if os(iOS)
        configuration.allowsInlineMediaPlayback = true
        configuration.allowsPictureInPictureMediaPlayback = true
        #endif
        configuration.userContentController.add(context.coordinator, name: "tao")
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.isInspectable = false
        #if os(iOS)
        webView.isOpaque = false
        webView.backgroundColor = .black
        webView.scrollView.isScrollEnabled = false
        #else
        webView.setValue(false, forKey: "drawsBackground")
        #endif
        webView.loadHTMLString(Self.html(link), baseURL: URL(string: Self.appOrigin + "/"))
        return webView
    }

    static func tearDown(_ webView: WKWebView) {
        webView.evaluateJavaScript("document.querySelectorAll('iframe').forEach(f=>f.remove())")
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "tao")
        webView.stopLoading()
    }
}

#if os(iOS)
extension TaoYouTubeWebView: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView { makeWebView(context) }
    func updateUIView(_ view: WKWebView, context: Context) {}
    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) { tearDown(view) }
}
#else
extension TaoYouTubeWebView: NSViewRepresentable {
    func makeNSView(context: Context) -> WKWebView { makeWebView(context) }
    func updateNSView(_ view: WKWebView, context: Context) {}
    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) { tearDown(view) }
}
#endif

// MARK: - Settings

/// Settings › Chats (§4.16): the account's two switches, applied to every device of the account.
struct TaoLinkPreviewSettingsSection: View {
    let set: (String, Bool) -> Void
    @Environment(\.taoScope) private var scope
    private var settings: TaoAccountSettingsCenter { scope.settings }

    var body: some View {
        Section {
            Toggle(isOn: Binding(
                get: { settings.linkPreviews },
                set: { set(TaoAccountSettingsRules.linkPreviews, $0) }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Link Previews", comment: "Settings switch")
                    Text("In personal chats, TaoS loads the title and picture of links from this device, and the site sees your IP address. Off: no requests, links stay plain text. Applies to all your devices.",
                         comment: "Footer of the Link Previews switch")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            Toggle(isOn: Binding(
                get: { settings.youtubeInApp },
                set: { set(TaoAccountSettingsRules.youtubeInApp, $0) }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Play YouTube in TaoS", comment: "Settings switch")
                    Text("Videos play in TaoS without your YouTube account. Off: they open in the YouTube app or the browser. Applies to all your devices.",
                         comment: "Footer of the Play YouTube in TaoS switch")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        .disabled(settings.accountID == nil)
    }
}
