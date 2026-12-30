//
//  ShareWindow.swift
//  TaoSiOSShare
//
//  The window of the share sheet (docs/client-ui.md §4.4.1.1): the chat, what is shared, a caption
//  and Send; from TaoS's own icon a list of chats first.
//

import SwiftUI

struct ShareWindow: View {
    @Bindable var model: ShareModel
    @FocusState private var isCaptionFocused: Bool

    var body: some View {
        NavigationStack {
            content
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        if model.phase != .sent {
                            Button(String(localized: "Cancel", comment: "Share extension")) { model.close() }
                        }
                    }
                }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .preparing:
            ProgressView().controlSize(.large)
        case .locked:
            ContentUnavailableView {
                Label { Text(verbatim: "TaoS") } icon: { Image(systemName: "lock.fill") }
            } actions: {
                Button(String(localized: "Unlock", comment: "Share extension: asks Face ID or the passcode again")) {
                    Task { await model.unlockList() }
                }
                .buttonStyle(.borderedProminent)
            }
        case .choosing:
            picker
        case .composing, .sending:
            composer
        case .sent:
            VStack(spacing: 14) {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 56)).foregroundStyle(.tint)
                Text("Sent", comment: "Share extension").font(.headline)
            }
        case .stopped(let message, let continuesInApp):
            VStack(spacing: 20) {
                Text(message).font(.body).multilineTextAlignment(.center)
                if continuesInApp {
                    Button(String(localized: "Continue in TaoS", comment: "Share extension: hands the share to the app")) {
                        Task { await model.continueInApp() }
                    }
                    .buttonStyle(.borderedProminent)
                } else {
                    Button(String(localized: "Done", comment: "Share extension button that closes it")) { model.close() }
                        .buttonStyle(.borderedProminent)
                }
            }
            .padding(32)
        case .saved:
            VStack(spacing: 14) {
                Text("Ready in TaoS", comment: "Share extension, title when the app could not be opened").font(.headline)
                Text("Open TaoS to finish sending it.", comment: "Share extension, when the app could not be opened")
                    .foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button(String(localized: "Done", comment: "Share extension button that closes it")) { model.close() }
                    .buttonStyle(.borderedProminent)
            }
            .padding(32)
        }
    }

    // MARK: Send to

    private var picker: some View {
        List {
            if model.spaces.count > 1 {
                Picker(String(localized: "Account", comment: "Share extension: which account sends"), selection: Binding(
                    get: { model.spaceID ?? "" }, set: { model.chooseSpace($0) }
                )) {
                    ForEach(model.spaces) { space in
                        Text(verbatim: space.targets.accountName ?? String(space.targets.accountID.prefix(8))).tag(space.id)
                    }
                }
            }
            ForEach(model.chats) { chat in
                Button { model.choose(chat) } label: {
                    HStack(spacing: 12) {
                        ShareAvatar(chat: chat, size: 40)
                        Text(verbatim: chat.name).lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .searchable(text: $model.search, placement: .navigationBarDrawer(displayMode: .always),
                    prompt: Text("Search", comment: "Share extension: the field above the chats"))
        .navigationTitle(Text("Send to", comment: "Share extension: the title above the chats"))
        .overlay {
            if model.chats.isEmpty { ContentUnavailableView.search(text: model.search) }
        }
    }

    // MARK: The caption and Send

    private var composer: some View {
        let isSending = model.phase == .sending
        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let chat = model.target {
                    Button { model.chooseAgain() } label: {
                        HStack(spacing: 12) {
                            ShareAvatar(chat: chat, size: 44)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: chat.name).font(.headline).foregroundStyle(Color.primary).lineLimit(2)
                                // With several accounts here: which one sends.
                                if model.spaces.count > 1, let account = model.space?.targets.accountName {
                                    Text(verbatim: account).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                            Spacer(minLength: 0)
                            if !model.isSuggested {
                                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                                    .accessibilityHidden(true)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(model.isSuggested || isSending)
                }
                if !model.previews.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) { ForEach(model.previews) { SharePreview(preview: $0) } }
                    }
                }
                TextField(String(localized: "Add a caption", comment: "Share extension: the field under what is shared"),
                          text: $model.caption, axis: .vertical)
                    .lineLimit(1...8)
                    .focused($isCaptionFocused)
                    .padding(12)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
                    .disabled(isSending)
                if isSending {
                    ProgressView(value: model.progress) {
                        Text("Sending…", comment: "Share extension").font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(16)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(String(localized: "Send", comment: "Share extension")) {
                    isCaptionFocused = false
                    model.send()
                }
                .disabled(!model.canSend)
            }
        }
    }
}

private struct SharePreview: View {
    let preview: ShareModel.Preview

    var body: some View {
        Group {
            if let picture = preview.picture {
                Image(uiImage: picture).resizable().scaledToFill()
            } else {
                VStack(spacing: 6) {
                    Image(systemName: "doc.fill").font(.title2).foregroundStyle(.secondary)
                    Text(verbatim: preview.name).font(.caption2).lineLimit(2).multilineTextAlignment(.center)
                }
                .padding(6)
            }
        }
        .frame(width: 96, height: 96)
        .background(Color(uiColor: .secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: preview.name))
    }
}

/// The picture the app drew for the chat, else its first letter.
private struct ShareAvatar: View {
    let chat: TaoShareTargets.Target
    let size: CGFloat

    var body: some View {
        Group {
            if let picture = chat.avatar.flatMap(UIImage.init(data:)) {
                Image(uiImage: picture).resizable().scaledToFill()
            } else if chat.kind == .saved {
                Image(systemName: "bookmark.fill").foregroundStyle(.white).frame(width: size, height: size).background(.tint)
            } else {
                Text(verbatim: String(chat.name.prefix(1)).uppercased())
                    .font(.headline).foregroundStyle(.white).frame(width: size, height: size).background(Color.gray)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .accessibilityHidden(true)
    }
}
