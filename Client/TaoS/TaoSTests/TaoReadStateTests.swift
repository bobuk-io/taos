import Foundation
import Testing
@testable import TaoS

/// docs/protocol.md "Read State": one chat's read position, shared by the account's devices.
@MainActor
struct TaoReadStateTests {
    private static let momID = "srLnP2fXvizJdyBULSBsG0Vh0rRIuiam57PAwckgHmw"

    private func makeModel() -> TaoClientModel {
        let model = TaoClientModel()
        model.debugInstallOwnAccount()
        model.debugInstallFixture(contacts: [.init("Mom", Self.momID)], messages: [])
        return model
    }

    private func row(_ sequence: Int, unread: Bool = false) -> TaoReadStateRow {
        TaoReadStateRow(peerAccountID: Self.momID, serverSequence: sequence, unread: unread, revision: 1)
    }

    // MARK: The tracker

    @Test func fetchesOnceAndThenOnlyOnANewRevision() {
        var tracker = TaoReadStateTracker()
        #expect(tracker.needsFetch(inboxRevision: nil), "the first poll after launch fetches")
        _ = tracker.noteFetched(TaoReadStateListPayload(revision: 0, chats: []))
        #expect(!tracker.needsFetch(inboxRevision: nil), "no rows yet, nothing new")
        #expect(tracker.needsFetch(inboxRevision: 3))
        _ = tracker.noteFetched(TaoReadStateListPayload(revision: 3, chats: [row(10)]))
        #expect(!tracker.needsFetch(inboxRevision: 3))
    }

    @Test func reportsOnlyAPositionTheBrokerDoesNotHave() {
        var tracker = TaoReadStateTracker()
        _ = tracker.noteFetched(TaoReadStateListPayload(revision: 1, chats: [row(10)]))
        tracker.noteRead(Self.momID, upTo: 9)
        tracker.noteRead(Self.momID, upTo: 10)
        tracker.noteRead(Self.momID, upTo: nil)
        #expect(tracker.pending.isEmpty, "nothing beyond what the broker holds")
        tracker.noteRead(Self.momID, upTo: 12)
        #expect(tracker.pending[Self.momID] == TaoReadReportPayload(serverSequence: 12, unread: nil))
        tracker.noteReported(Self.momID, report: TaoReadReportPayload(serverSequence: 12), row: row(12))
        #expect(tracker.pending.isEmpty)
        #expect(tracker.known[Self.momID] == 12)
    }

    @Test func readingAChatMarkedUnreadElsewhereClearsTheMark() {
        var tracker = TaoReadStateTracker()
        _ = tracker.noteFetched(TaoReadStateListPayload(revision: 1, chats: [row(10, unread: true)]))
        tracker.noteRead(Self.momID, upTo: 10)
        #expect(tracker.pending[Self.momID]?.serverSequence == 10, "the same position, sent to clear the mark")
        #expect(tracker.ignoresUnreadMark(Self.momID), "the read on its way wins over the old mark")
    }

    @Test func markAsUnreadIsReported() {
        var tracker = TaoReadStateTracker()
        tracker.noteMarkedUnread(Self.momID)
        #expect(tracker.pending[Self.momID]?.unread == true)
        let body = String(decoding: try! JSON.data(tracker.pending[Self.momID]!), as: UTF8.self)
        #expect(body == #"{"unread":true}"#)
        tracker.noteRead(Self.momID, upTo: 4)
        #expect(tracker.pending[Self.momID] == TaoReadReportPayload(serverSequence: 4, unread: nil),
                "reading it again here takes the mark back")
    }

    @Test func aRowOnlyLowersTheCountButTheMarkKeepsOne() {
        #expect(TaoReadStateTracker.remainingUnread(countableSequences: [8, 9, 10, 11, nil], above: 9) == 2)
        #expect(TaoReadStateTracker.appliedCount(local: 4, remaining: 2, markedUnread: false) == 2)
        #expect(TaoReadStateTracker.appliedCount(local: 1, remaining: 3, markedUnread: false) == 1)
        #expect(TaoReadStateTracker.appliedCount(local: 0, remaining: 0, markedUnread: true) == 1)
    }

    // MARK: The model

    @Test func aChatReadOnAnotherDeviceStopsCountingHere() {
        let model = makeModel()
        for sequence in 1...3 {
            model.debugReceiveMessage(contactID: Self.momID, text: "m\(sequence)", sortSequence: 100 + sequence)
        }
        #expect(model.unreadCount(for: Self.momID) == 3)

        model.debugApplyReadState(TaoReadStateListPayload(revision: 1, chats: [row(102)]))
        #expect(model.unreadCount(for: Self.momID) == 1, "only the message above the position")

        model.debugApplyReadState(TaoReadStateListPayload(revision: 2, chats: [row(103)]))
        #expect(model.unreadCount(for: Self.momID) == 0)

        model.debugReceiveMessage(contactID: Self.momID, text: "new", sortSequence: 104)
        model.debugApplyReadState(TaoReadStateListPayload(revision: 3, chats: [row(50)]))
        #expect(model.unreadCount(for: Self.momID) == 1, "an older position never raises the count")
    }

    @Test func markedUnreadElsewhereShowsTheBadgeAndReadingHereReportsIt() {
        let model = makeModel()
        model.debugReceiveMessage(contactID: Self.momID, text: "hi", sortSequence: 7)
        model.markChatRead(Self.momID)
        #expect(model.unreadCount(for: Self.momID) == 0)
        #expect(model.debugPendingReadReports[Self.momID]?.serverSequence == 7, "this Mac's read goes out")

        model.debugApplyReadState(TaoReadStateListPayload(revision: 4, chats: [row(7)]))
        model.debugApplyReadState(TaoReadStateListPayload(revision: 5, chats: [row(7, unread: true)]))
        #expect(model.unreadCount(for: Self.momID) == 1, "marked unread on the phone")

        model.markChatUnread(Self.momID)
        #expect(model.debugPendingReadReports[Self.momID]?.unread == true)
    }
}
