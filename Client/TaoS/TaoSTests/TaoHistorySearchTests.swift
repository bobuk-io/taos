import Foundation
import Testing
@testable import TaoS

@MainActor
struct TaoHistorySearchTests {
    private func document(_ text: String, contactID: String = "chat", sequence: Int? = nil, time: TimeInterval = 1) -> TaoHistorySearchDocument {
        TaoHistorySearchDocument(id: UUID(), contactID: contactID, contactName: contactID,
            text: text, timestamp: Date(timeIntervalSince1970: time), sortSequence: sequence)
    }

    @Test func emptyQueryNeverDumpsHistory() {
        #expect(TaoHistorySearch.results(in: [document("private")], query: " \n ").isEmpty)
    }

    @Test func unicodeCaseAndDiacriticsAndOptionalChatScope() {
        let rows = [document("КИЇВ résumé", contactID: "saved"), document("Київ resume", contactID: "other")]
        #expect(TaoHistorySearch.results(in: rows, query: "київ").count == 2)
        #expect(TaoHistorySearch.results(in: rows, query: " RESUME ", contactID: "saved").map(\.contactID) == ["saved"])
        #expect(TaoHistorySearch.results(in: rows, query: "absent").isEmpty)
    }

    @Test func causalOrderWinsOverClockSkewAndFilteringKeepsMissingSequenceSlots() {
        let first = document("match", sequence: 1, time: 10)
        let second = document("match", sequence: 2, time: 1)
        let pending = document("match", time: 11)
        let rows = TaoHistorySearch.results(in: [second, pending, first], query: "match")
        #expect(rows.map(\.id) == [second.id, pending.id, first.id])
    }

    @Test func searchesCaptionFilenameAndTranscriptWithoutAttachmentBytes() {
        let model = TaoClientModel()
        model.debugInstallFixture(contacts: [.init("Saved", "saved")], messages: [
            .init(contactID: "saved", text: "Caption", isOutgoing: true)
        ])
        var message = model.messagesByContact["saved"]![0]
        message.file = TaoFileAttachment(kind: "file", filename: "Annual résumé.pdf", mimeType: "application/pdf", data: Data())
        message.audio = TaoAudioAttachment(filename: "note.m4a", mimeType: "audio/mp4", data: Data(), description: "Зустріч завтра", duration: nil)
        model.messagesByContact["saved"] = [message]
        for query in ["caption", "resume.pdf", "зустріч", "note.m4a"] {
            #expect(TaoHistorySearch.results(in: model.historySearchDocuments, query: query).map(\.id) == [message.id])
        }
        // An edit replaces the searchable source immediately; no persisted plaintext index.
        model.messagesByContact["saved"]?[0].text = "Replacement"
        #expect(TaoHistorySearch.results(in: model.historySearchDocuments, query: "Caption").isEmpty)
    }

    @Test func resultJumpOpensOriginalThreadAndStaleResultCannotNavigate() {
        let model = TaoClientModel()
        model.debugInstallFixture(contacts: [.init("Chat", "chat")], messages: [
            .init(contactID: "chat", text: "root", secondsAgo: 2),
            .init(contactID: "chat", text: "reply", secondsAgo: 1)
        ])
        var root = model.messagesByContact["chat"]![0]
        root.clientMessageID = "root-id"
        var reply = model.messagesByContact["chat"]![1]
        reply.threadRootMessageID = "root-id"
        model.messagesByContact["chat"] = [root, reply]
        let result = TaoHistorySearch.results(in: model.historySearchDocuments, query: "reply")[0]
        model.openHistorySearchResult(result)
        #expect(model.selectedContactID == "chat")
        #expect(model.selectedThreadRootMessage(for: "chat")?.id == root.id)
        #expect(model.scrollTargetMessageID == reply.id)
        model.messagesByContact = [:]
        model.selectedContactID = nil
        model.scrollTargetMessageID = nil
        model.openHistorySearchResult(result)
        #expect(model.selectedContactID == nil)
        #expect(model.scrollTargetMessageID == nil)
    }
}
