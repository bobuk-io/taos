//
//  TaoCallAgentView.swift
//  TaoS
//
//  The Mac call card's agent mode: what a talking bot heard
//  and is saying, and a strip of what it showed during the call. Each tile opens, and offers in its
//  menu, what the same thing does in the chat (§6.2), plus Show in Chat.
//

import AppKit
import SwiftUI

/// Under the card's top row while the peer is an agent, or showed something.
struct TaoCallAgentPanel: View {
    let model: TaoClientModel
    let session: TaoCallSession

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let agent = session.agent, agent.heard != nil || agent.saying != nil {
                Divider()
                captions(agent)
            }
            if !session.artifacts.isEmpty {
                Divider()
                strip
            }
        }
    }

    /// "You: …" in secondary, then the agent's sentence, each on one line.
    private func captions(_ agent: TaoCallAgent) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if let heard = agent.heard {
                Text(TaoCallAgentStrings.heard(heard))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            if let saying = agent.saying {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(saying)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if agent.wasInterrupted {
                        Text(TaoCallAgentStrings.interrupted)
                            .foregroundStyle(.secondary)
                            .fixedSize()
                    }
                }
            }
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var tileCount: Int {
        session.artifacts.reduce(0) { $0 + $1.tiles.count + $1.hiddenTileCount }
    }

    /// A horizontal strip of 56 pt tiles, newest on the right, scrolled to it as one arrives.
    private var strip: some View {
        HStack(alignment: .center, spacing: 8) {
            Text(TaoCallAgentStrings.sharedDuringCall)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.leading)
                .frame(width: 60, alignment: .leading)
                .accessibilityLabel(Text(TaoCallAgentStrings.sharedDuringCall(count: tileCount)))
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(session.artifacts) { artifact in
                            ForEach(artifact.tiles) { tile in
                                TaoCallTileView(model: model, artifact: artifact, tile: tile)
                                    .id(tile.id)
                            }
                            if artifact.hiddenTileCount > 0 {
                                Button(TaoCallAgentStrings.more(artifact.hiddenTileCount)) {
                                    model.showMessage(artifact.messageID, contactID: artifact.contactID)
                                }
                                .buttonStyle(.borderless)
                                .font(.caption)
                                .help(TaoCallAgentStrings.showInChat)
                            }
                        }
                    }
                }
                .onAppear { scrollToNewest(proxy, animated: false) }
                .onChange(of: tileCount) { scrollToNewest(proxy, animated: true) }
            }
        }
    }

    private func scrollToNewest(_ proxy: ScrollViewProxy, animated: Bool) {
        guard let last = session.artifacts.last?.tiles.last?.id else { return }
        if animated {
            withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(last, anchor: .trailing) }
        } else {
            proxy.scrollTo(last, anchor: .trailing)
        }
    }
}

/// One tile of the strip: a thumbnail for a photo, an icon and a name for the rest.
private struct TaoCallTileView: View {
    @Environment(\.taoScope) private var scope
    let model: TaoClientModel
    let artifact: TaoCallArtifact
    let tile: TaoCallTile
    @Environment(\.taoQuickLook) private var quickLook
    @Environment(\.openURL) private var openURL
    /// A remote picture's bytes, once the guarded fetch brought them.
    @State private var remotePicture: NSImage?

    private static let side: CGFloat = 56

    private var message: TaoChatMessage? { model.callArtifactMessage(artifact) }

    var body: some View {
        Button(action: open) {
            face
        }
        .buttonStyle(.plain)
        .help(tile.label)
        .contextMenu { menu }
        .accessibilityLabel(Text(tile.label))
        .accessibilityValue(Text(tile.detail ?? ""))
    }

    // MARK: Face

    @ViewBuilder
    private var face: some View {
        switch tile.kind {
        case .image(let index):
            if let image = image(at: index) {
                if let blob = image.blob {
                    TaoLazyRemoteAttachment(model: model, reference: blob, filename: image.filename, compact: true) { bytes in
                        thumbnail(image.resolved(with: bytes).image)
                    }
                    .frame(width: Self.side, height: Self.side)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                } else {
                    thumbnail(image.image)
                }
            } else {
                thumbnail(nil)
            }
        case .remoteImage(let url):
            // Only with link previews on, and only through the preview fetcher's guarded path
            // (the address checked at every hop, no cookies, a byte cap) — never `AsyncImage`.
            thumbnail(remotePicture)
                .task(id: url) {
                    guard scope.settings.linkPreviews,
                          let data = await TaoLinkPreviewFetcher.guardedImage(url.absoluteString) else { return }
                    remotePicture = NSImage(data: data)
                }
        case .file, .link, .card:
            textFace
        }
    }

    private func thumbnail(_ picture: NSImage?) -> some View {
        ZStack {
            Color.secondary.opacity(0.12)
            if let picture {
                Image(nsImage: picture)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "photo").foregroundStyle(.secondary)
            }
        }
        .frame(width: Self.side, height: Self.side)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var textFace: some View {
        VStack(alignment: .leading, spacing: 2) {
            Image(systemName: tile.iconName)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(tile.label)
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .truncationMode(.middle)
            if let detail = cardFirstLine ?? tile.detail {
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 8)
        .frame(width: 120, height: Self.side, alignment: .leading)
        .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var cardFirstLine: String? {
        if case .card(let body, _, _) = tile.kind { return body.first }
        return nil
    }

    // MARK: What it does

    private func image(at index: Int) -> TaoImageAttachment? {
        guard let images = message?.images, images.indices.contains(index) else { return nil }
        return images[index]
    }

    private func open() {
        switch tile.kind {
        case .image(let index):
            guard let images = message?.images, images.indices.contains(index) else { return }
            quickLook(images.count > 1 ? .album(images, selected: index) : .image(images[index]))
        case .remoteImage(let url), .link(let url):
            openURL(url)
        case .file(let index):
            guard let message else { return }
            let target = model.callTileAttachment(message, fileIndex: index)
            if let audio = target.audio {
                quickLook(.audio(audio))
            } else if let file = target.file {
                quickLook(file.isVideoMessage ? .video(file) : .file(file))
            }
        case .card:
            showInChat()
        }
    }

    private func showInChat() {
        model.showMessage(artifact.messageID, contactID: artifact.contactID)
    }

    @ViewBuilder
    private var menu: some View {
        switch tile.kind {
        case .image(let index):
            if let image = image(at: index) {
                Button(String(localized: "Save Image…", comment: "Call screen tile menu: save a photo")) {
                    model.saveImage(image)
                }
                Button(String(localized: "Copy", comment: "Message context menu item")) {
                    withResolved(image) { TaoImageSharePresenter.copyImage($0) }
                }
                Button(String(localized: "Share…", comment: "Call screen tile menu: share")) {
                    withResolved(image) { TaoImageSharePresenter.present(attachment: $0, sourceURL: nil) }
                }
            }
        case .remoteImage(let url), .link(let url):
            Button(TaoCallAgentStrings.copyLink) { TaoImageSharePresenter.copyLink(url) }
            Button(String(localized: "Share…", comment: "Call screen tile menu: share")) {
                TaoImageSharePresenter.present(items: [url as NSURL], anchor: nil)
            }
        case .file(let index):
            Button(String(localized: "Share…", comment: "Call screen tile menu: share")) {
                shareFile(index)
            }
        case .card:
            Button(String(localized: "Copy", comment: "Message context menu item")) {
                if let message { model.copy(message.parsedMessage.text) }
            }
        }
        Divider()
        Button(TaoCallAgentStrings.showInChat) { showInChat() }
    }

    private func withResolved(_ image: TaoImageAttachment, _ use: @escaping @MainActor (TaoImageAttachment) -> Void) {
        Task { @MainActor in
            guard let resolved = try? await model.imageForInteraction(image) else { return }
            use(resolved)
        }
    }

    private func shareFile(_ index: Int) {
        guard let message else { return }
        let target = model.callTileAttachment(message, fileIndex: index)
        Task { @MainActor in
            let url: URL?
            if let file = target.file {
                url = try? await model.temporaryFileURL(for: file)
            } else if let audio = target.audio {
                url = try? await model.temporaryFileURL(for: audio)
            } else {
                url = nil
            }
            if let url { TaoImageSharePresenter.present(items: [url], anchor: nil) }
        }
    }
}
