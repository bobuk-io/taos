import Foundation
import SwiftUI

/// Metadata from decrypted, retained messages only. No attachment data or network-backed loaders.
struct TaoHistorySearchDocument: Identifiable {
    let id: UUID
    let contactID: String
    let contactName: String
    let text: String
    let timestamp: Date
    let sortSequence: Int?
}

enum TaoHistorySearch {
    static func results(in documents: [TaoHistorySearchDocument], query: String, contactID: String? = nil) -> [TaoHistorySearchDocument] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        // Apply the timeline's causal ordering before filtering so missing sequence slots stay stable.
        return taoOrderedByCausalSequence(documents, sequence: { $0.sortSequence }, timestamp: { $0.timestamp }, identifier: { $0.id.uuidString })
            .reversed().filter {
                (contactID == nil || $0.contactID == contactID) &&
                $0.text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
            }
    }
}

struct TaoHistorySearchView: View {
    let documents: [TaoHistorySearchDocument]
    let open: (TaoHistorySearchDocument) -> Void
    @State private var query = ""
    @State private var contactID = ""
    @Environment(\.dismiss) private var dismiss

    private var contacts: [(id: String, name: String)] {
        Dictionary(grouping: documents, by: \.contactID).compactMap { id, rows in
            rows.first.map { (id: id, name: $0.contactName) }
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                TextField(String(localized: "Search messages"), text: $query)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("historySearchQuery")
                Picker(String(localized: "Search scope"), selection: $contactID) {
                    Text(String(localized: "All chats")).tag("")
                    ForEach(contacts, id: \.id) { contact in
                        Text(contact.name).tag(contact.id)
                    }
                }
                Text(String(localized: "Searches decrypted history on this device only. Older messages not retained here cannot be recovered by search."))
                    .font(.caption).foregroundStyle(.secondary)
                let results = TaoHistorySearch.results(in: documents, query: query, contactID: contactID.isEmpty ? nil : contactID)
                List(results) { result in
                    Button {
                        dismiss()
                        open(result)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(result.contactName).font(.headline)
                                Spacer()
                                Text(result.timestamp, style: .date).font(.caption).foregroundStyle(.secondary)
                            }
                            Text(result.text).lineLimit(3).multilineTextAlignment(.leading)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .overlay {
                    if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && results.isEmpty {
                        ContentUnavailableView.search(text: query)
                    }
                }
            }
            .padding()
            .navigationTitle(String(localized: "Search messages"))
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "Done")) { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 480)
        #endif
    }
}

#if os(macOS)
extension TaoClientModel {
    var historySearchDocuments: [TaoHistorySearchDocument] {
        contacts.flatMap { contact in
            messagesByContact[contact.id, default: []].map { message in
                TaoHistorySearchDocument(id: message.id, contactID: contact.id, contactName: contact.displayName,
                    text: [message.parsedMessage.text, message.image?.filename, message.audio?.filename,
                           message.audio?.description, message.file?.filename,
                           message.contactCard?.name, message.location?.title,
                           message.location?.address].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n"),
                    timestamp: message.timestamp, sortSequence: message.sortSequence)
            }
        }
    }

    func openHistorySearchResult(_ result: TaoHistorySearchDocument) {
        // Resolve again against the current account/history; never fetch a missing result.
        guard contacts.contains(where: { $0.id == result.contactID }),
              let message = messagesByContact[result.contactID]?.first(where: { $0.id == result.id }) else { return }
        commitRosterSelection(contactID: result.contactID)
        closeThread()
        if let rootID = message.threadRootMessageID,
           let root = messagesByContact[result.contactID]?.first(where: { $0.threadIdentifier == rootID }) {
            openThread(for: root)
        }
        scrollTargetMessageID = message.id
    }
}
#else
extension TaoIOSModel {
    var historySearchDocuments: [TaoHistorySearchDocument] {
        contacts.flatMap { contact in
            messagesByContact[contact.id, default: []].map { message in
                TaoHistorySearchDocument(id: message.id, contactID: contact.id, contactName: contact.displayName,
                    text: [message.parsedMessage.text, message.image?.filename, message.audio?.filename,
                           message.audio?.description, message.file?.filename,
                           message.contactCard?.name, message.location?.title,
                           message.location?.address].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n"),
                    timestamp: message.timestamp, sortSequence: message.sortSequence)
            }
        }
    }

    func openHistorySearchResult(_ result: TaoHistorySearchDocument) {
        guard contacts.contains(where: { $0.id == result.contactID }),
              let message = messagesByContact[result.contactID]?.first(where: { $0.id == result.id }) else { return }
        navigate(to: .chat(contactID: result.contactID, messageID: message.id))
        if let rootID = message.threadRootMessageID,
           let root = messagesByContact[result.contactID]?.first(where: { $0.threadIdentifier == rootID }) {
            navigate(to: .thread(contactID: result.contactID, rootID: root.id))
            scrollTargetMessageID = message.id
        }
    }
}
#endif
