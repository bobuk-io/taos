//
//  TaoChatMuteTests.swift
//  TaoSTests
//
//  docs/client.md "Muted chats": the ends of the three choices, when a mute is in force, the list
//  kept with the broker's revision, a change shown at once and taken back, what is silenced and what
//  never is, and the words of the system messages. Hermetic: a stand-in broker, no notification centre.
//

import CryptoKit
import Foundation
import Testing
@testable import TaoS

private func calendar(_ zone: String) -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: zone)!
    calendar.locale = Locale(identifier: "en_GB")
    return calendar
}

private func date(_ text: String, _ calendar: Calendar) -> Date {
    let formatter = DateFormatter()
    formatter.calendar = calendar
    formatter.timeZone = calendar.timeZone
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return formatter.date(from: text)!
}

struct TaoChatMuteRuleTests {
    @Test(arguments: [
        ("2026-12-23 07:59:59", "2026-12-23 08:00:00"),
        ("2026-12-23 08:00:00", "2026-12-24 08:00:00"),
        ("2026-12-23 08:00:01", "2026-12-24 08:00:00"),
        ("2026-12-23 23:59:00", "2026-12-24 08:00:00"),
        ("2026-12-31 22:00:00", "2027-01-01 08:00:00"),
        // Kyiv: the clocks go forward on 28 March 2027 and back on 31 October 2027.
        ("2027-03-27 23:00:00", "2027-03-28 08:00:00"),
        ("2027-10-30 23:00:00", "2027-10-31 08:00:00"),
    ]) func theMorningIsTheNextEightOClock(_ now: String, _ end: String) {
        let calendar = calendar("Europe/Kyiv")
        #expect(TaoMuteChoice.morning.end(after: date(now, calendar), calendar: calendar) == date(end, calendar))
    }

    @Test func aNightTheClocksChangeIsNotNineHours() throws {
        let calendar = calendar("Europe/Kyiv")
        let spring = date("2027-03-27 23:00:00", calendar), autumn = date("2027-10-30 23:00:00", calendar)
        #expect(try #require(TaoMuteChoice.morning.end(after: spring, calendar: calendar)).timeIntervalSince(spring) == 8 * 3600)
        #expect(try #require(TaoMuteChoice.morning.end(after: autumn, calendar: calendar)).timeIntervalSince(autumn) == 10 * 3600)
    }

    @Test func theRequestNamesOneOfTheTwo() throws {
        let now = Date(timeIntervalSince1970: 1_798_092_000)
        #expect(TaoMuteChoice.hour.request(after: now) == TaoChatMuteRequest(untilMs: 1_798_095_600_000, forever: nil))
        #expect(String(decoding: try JSON.data(TaoMuteChoice.hour.request(after: now)), as: UTF8.self) == #"{"until_ms":1798095600000}"#)
        #expect(String(decoding: try JSON.data(TaoMuteChoice.forever.request(after: now)), as: UTF8.self) == #"{"forever":true}"#)
    }

    @Test func aMuteIsOverAtItsEnd() {
        let end = Date(timeIntervalSince1970: 1_798_092_000)
        let mute = TaoChatMute(chatID: "a", untilMs: 1_798_092_000_000, forever: false)
        #expect(mute.isInForce(at: end.addingTimeInterval(-0.001)))
        #expect(!mute.isInForce(at: end))
        #expect(TaoChatMute(chatID: "a", untilMs: nil, forever: true).isInForce(at: .distantFuture))
        #expect(!TaoChatMute(chatID: "a", untilMs: nil, forever: false).isInForce(at: end))
    }

    @Test func aRowThatCannotBeReadCostsOnlyItself() throws {
        let list = try JSONDecoder().decode(TaoChatMuteList.self, from: Data(#"""
        {"revision":4,"mutes":[{"chat_id":"a","forever":true,"set_by":"admin","set_at_ms":1},{"chat_id":7},
         {"chat_id":"we","until_ms":5,"forever":false,"set_by":"account","set_by_device_id":"mac","set_at_ms":1}]}
        """#.utf8))
        #expect(list.revision == 4)
        #expect(list.mutes == [TaoChatMute(chatID: "a", untilMs: nil, forever: true, setBy: "admin"),
                               TaoChatMute(chatID: "we", untilMs: 5, forever: false)])
    }

    /// Muted × kind: only a message of the muted chat itself is silent.
    @Test func onlyMessagesOfTheMutedChatAreSilenced() {
        func silenced(_ info: [AnyHashable: Any]) -> Bool {
            TaoNotificationSubject(userInfo: info).isSilenced { ["anna", "grp_1"].contains($0) }
        }
        #expect(silenced(["kind": "message", "sender_account_id": "anna", "message_id": "m"]))
        #expect(silenced(["sender_account_id": "anna"]), "a push without a kind is a message")
        #expect(silenced(["kind": "message", "sender_account_id": "ben", "chat_id": "grp_1"]))
        #expect(!silenced(["kind": "message", "sender_account_id": "anna", "chat_id": "we"]), "a mute is about the chat, not the person")
        #expect(!silenced(["kind": "message", "sender_account_id": "ben"]))
        for kind in ["call", "system", "wipe", TaoActionNotices.kind] {
            let subject = TaoNotificationSubject(userInfo: ["kind": kind, "sender_account_id": "anna", "chat_id": "anna"])
            #expect(subject.kind == kind)
            let isSilent = subject.isSilenced { _ in true }
            #expect(!isSilent, "\(kind) was silenced")
        }
        #expect(!silenced([:]))
    }

    @Test func theEndIsATimeWhileItIsNear() {
        let calendar = calendar("Europe/Kyiv"), locale = Locale(identifier: "en_GB")
        let now = date("2026-12-23 21:00:00", calendar)
        func text(_ end: String) -> String { TaoMuteEndText.text(date(end, calendar), now: now, calendar: calendar, locale: locale) }
        #expect(text("2026-12-23 22:00:00") == "22:00")
        #expect(["8:00", "08:00"].contains(text("2026-12-24 08:00:00")))
        #expect(text("2026-12-24 12:00:00").contains("24"))
        #expect(text("2026-12-26 08:00:00").contains("26"))
        #expect(TaoMuteText.state(nil) == "On")
        #expect(TaoMuteText.state(TaoChatMute(chatID: "a", untilMs: nil, forever: true)) == "Muted")
    }

    @Test func theSystemMessagesNameTheChat() {
        func message(_ code: String, _ params: [String: TaoJSONValue]) -> TaoSystemMessage {
            TaoSystemMessage(id: 1, code: code, severity: "info", params: params, text: "English from the server", createdAtMs: 0)
        }
        let muted = message("chat.muted", ["chat_id": .string("abcdefghij"), "name": .string("Anna A."), "forever": .bool(true), "by": .string("admin")])
        #expect(TaoSystemMessageText.words(for: muted) { $0 == "abcdefghij" ? "Mum" : nil } == "The server admin muted the chat “Mum”.")
        #expect(TaoSystemMessageText.words(for: muted) == "The server admin muted the chat “Anna A.”.")
        #expect(TaoSystemMessageText.words(for: message("chat.unmuted", ["chat_id": .string("abcdefghij")])) == "The server admin unmuted the chat “abcdef”.")
        #expect(TaoSystemMessageText.words(for: message("chat.unmuted", ["chat_id": .string("we")])) == "The server admin unmuted the chat “We”.")
        let end = Date().addingTimeInterval(60)
        let until = message("chat.muted", ["chat_id": .string("we"), "until_ms": .number((end.timeIntervalSince1970 * 1000).rounded())])
        #expect(TaoSystemMessageText.words(for: until) == "The server admin muted the chat “We” until \(TaoMuteEndText.text(end)).")
        #expect(TaoSystemMessageText.words(for: message("chat.muted", ["chat_id": .string("we")])) == "English from the server")
        #expect(TaoSystemMessageText.words(for: message("chat.muted", [:])) == "English from the server")
        #expect(TaoSystemMessageText.chatID(of: muted) == "abcdefghij")
        #expect(TaoSystemMessageText.chatID(of: message("device.added", ["chat_id": .string("x")])) == nil)
    }
}

@MainActor
struct TaoChatMuteCenterTests {
    private func center(_ url: URL? = nil, store: TaoLocalStore = TaoTest.scope.store, clock: TaoRequestClock = TaoRequestClock(defaults: nil)) -> TaoChatMuteCenter {
        let center = TaoChatMuteCenter(fileURL: url, store: store, clock: clock)
        center.load(accountID: "me")
        center.setSupported(true)
        return center
    }

    private func list(_ revision: Int, _ chats: String...) throws -> TaoChatMuteList {
        let rows = chats.map { #"{"chat_id":"\#($0)","forever":true,"set_by":"account"}"# }.joined(separator: ",")
        return try JSONDecoder().decode(TaoChatMuteList.self, from: Data(#"{"revision":\#(revision),"mutes":[\#(rows)]}"#.utf8))
    }

    private func answer(_ revision: Int, _ mute: TaoChatMute?) throws -> TaoChatMuteAnswer {
        TaoChatMuteAnswer(revision: revision, mute: mute)
    }

    @Test func theServersClockDecides() {
        let clock = TaoRequestClock(defaults: nil)
        let mutes = center(clock: clock)
        let end = Date().addingTimeInterval(300)
        _ = mutes.begin(TaoChatMute(chatID: "a", untilMs: Int64(end.timeIntervalSince1970 * 1000), forever: false), chatID: "a")
        #expect(mutes.isMuted("a"))
        // This device's clock is ten minutes slow: for the broker the five minutes are over.
        clock.adopt(serverTime: Int(Date().timeIntervalSince1970) + 600)
        #expect(!mutes.isMuted("a"))
    }

    @Test func theListIsReadOnceARunAndWhenTheRevisionMoves() throws {
        let mutes = center()
        #expect(mutes.needsFetch(inboxRevision: nil))
        mutes.apply(try list(0), answersBefore: mutes.answers)
        #expect(!mutes.needsFetch(inboxRevision: nil))
        #expect(mutes.needsFetch(inboxRevision: 3))
        mutes.apply(try list(3, "a"), answersBefore: mutes.answers)
        #expect(mutes.isMuted("a") && !mutes.needsFetch(inboxRevision: 3))
        mutes.apply(try list(4, "b"), answersBefore: mutes.answers)
        #expect(!mutes.isMuted("a") && mutes.isMuted("b"), "the answer replaces the whole list")
        mutes.setSupported(false)
        #expect(!mutes.isMuted("b") && !mutes.needsFetch(inboxRevision: 9), "no capability: nothing muted, nothing asked")
    }

    @Test func anAnswerFarAheadAsksForTheList() throws {
        let mutes = center()
        mutes.apply(try list(3), answersBefore: mutes.answers)
        let forever = TaoChatMute(chatID: "a", untilMs: nil, forever: true)
        mutes.finish(mutes.begin(forever, chatID: "a"), chatID: "a", answer: try answer(4, forever))
        #expect(mutes.isMuted("a") && !mutes.needsFetch(inboxRevision: 4))
        mutes.finish(mutes.begin(nil, chatID: "a"), chatID: "a", answer: try answer(6, nil))
        #expect(!mutes.isMuted("a") && mutes.needsFetch(inboxRevision: 6), "revision 5 was another device's")
    }

    @Test func aListOlderThanAnAnswerIsNotTaken() throws {
        let mutes = center()
        mutes.apply(try list(3), answersBefore: mutes.answers)
        let before = mutes.answers
        let forever = TaoChatMute(chatID: "a", untilMs: nil, forever: true)
        mutes.finish(mutes.begin(forever, chatID: "a"), chatID: "a", answer: try answer(4, forever))
        #expect(!mutes.apply(try list(3), answersBefore: before))
        #expect(mutes.isMuted("a"))
        // A broker restored from a backup counts from lower again.
        #expect(mutes.apply(try list(1), answersBefore: mutes.answers))
        #expect(!mutes.isMuted("a"))
    }

    @Test func onlyTheLastChangeIsShownAndRolledBack() throws {
        let mutes = center()
        mutes.apply(try list(1, "a"), answersBefore: mutes.answers)
        let first = mutes.begin(nil, chatID: "a")
        let second = mutes.begin(TaoChatMute(chatID: "a", untilMs: nil, forever: true), chatID: "a")
        mutes.rollBack(first, chatID: "a")
        #expect(mutes.isMuted("a"), "the later choice stands")
        mutes.rollBack(second, chatID: "a")
        #expect(mutes.isMuted("a"), "back to the broker's row")
    }

    @Test func theListOutlivesTheRunSealedAndLeavesWithTheAccount() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("chat-mutes.tsl")
        center(url).apply(try list(3, "secret-chat"), answersBefore: 0)
        let kept = try Data(contentsOf: url)
        #expect(!String(decoding: kept, as: UTF8.self).contains("secret-chat"))

        let next = TaoChatMuteCenter(fileURL: url, store: TaoTest.scope.store, clock: TaoRequestClock(defaults: nil))
        next.load(accountID: "me")
        #expect(next.isMuted("secret-chat"), "muted from the first moment of a launch")
        #expect(next.needsFetch(inboxRevision: 3), "and read once more in this run")
        next.load(accountID: "someone-else")
        #expect(!next.isMuted("secret-chat"))
        next.reset()
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func clearingLocalDataDropsTheListAndReadsItAgain() throws {
        let mutes = center()
        mutes.apply(try list(3, "a"), answersBefore: mutes.answers)
        mutes.clearList()
        #expect(!mutes.isMuted("a") && mutes.needsFetch(inboxRevision: 3))
    }

    @Test func theBellGoesByItselfAtTheEnd() async throws {
        let clock = TaoRequestClock(defaults: nil), mutes = center(clock: clock)
        let gate = AsyncStream<Void>.makeStream()
        var waits: [Duration] = []
        mutes.waitForEnd = { wait in
            waits.append(wait)
            for await _ in gate.stream { break }
        }
        let end = Date().addingTimeInterval(3_000)
        _ = mutes.begin(TaoChatMute(chatID: "a", untilMs: Int64(end.timeIntervalSince1970 * 1000), forever: false), chatID: "a")
        await confirmation("whoever drew the bell is told") { told in
            withObservationTracking { #expect(mutes.isMuted("a")) } onChange: { told() }
            for _ in 0..<500 where waits.isEmpty { try? await Task.sleep(for: .milliseconds(10)) }
            #expect(waits.count == 1 && waits.allSatisfy { $0 > .seconds(2_000) && $0 < .seconds(3_001) })
            // The end has come: the clock is past it, and the wait is over.
            clock.adopt(serverTime: Int(Date().timeIntervalSince1970) + 4_000)
            gate.continuation.yield()
            for _ in 0..<500 where mutes.isMuted("a") { try? await Task.sleep(for: .milliseconds(10)) }
            // `onChange` comes just before the change.
            await Task.yield()
        }
        #expect(!mutes.isMuted("a"))
    }
}

@MainActor
struct TaoChatMuteModelTests {
    private final class Broker {
        var log: [String] = []
        var revision = 0
        var rows: [String: String] = [:]
        var refuses = false
        var inbox = "[]"

        func answer(_ method: String, _ path: String, _ body: Data) throws -> Data {
            if path.hasPrefix("/v1/inbox/") {
                return Data(#"{"messages":\#(inbox),"mutes_revision":\#(revision)}"#.utf8)
            }
            guard path.contains("mute") else { throw TaoClientError.server(#"{"error":"not part of this test"}"#) }
            log.append("\(method) \(path) \(String(decoding: body, as: UTF8.self))")
            if refuses { throw TaoClientError.server(#"{"error":"server busy"}"#) }
            if path == "/v1/mutes" {
                return Data(#"{"revision":\#(revision),"mutes":[\#(rows.values.joined(separator: ","))]}"#.utf8)
            }
            let chat = path.split(separator: "/")[2].description
            revision += 1
            if method == "DELETE" {
                rows[chat] = nil
                return Data(#"{"revision":\#(revision),"mute":null}"#.utf8)
            }
            let end = String(decoding: body, as: UTF8.self).dropFirst().dropLast()
            rows[chat] = #"{"chat_id":"\#(chat)",\#(end),"set_by":"account","set_at_ms":1}"#
            return Data(#"{"revision":\#(revision),"mute":\#(rows[chat]!)}"#.utf8)
        }
    }

    private func setup(_ capabilities: Set<String> = [TaoChatMuteCenter.capability]) -> (TaoClientModel, Broker) {
        let model = TaoClientModel(), broker = Broker()
        _ = model.debugInstallOwnAccount()
        model.debugInstallFixture(contacts: [.init("Anna", "anna"), .init("Server Admin", "admin-app", isBot: true, isTechnical: true)], messages: [])
        model.debugSetServerCapabilities(capabilities)
        model.noteMuteSupport(capabilities)
        model.debugSetRequestHandler { try broker.answer($0, $1, $2) }
        return (model, broker)
    }

    @Test func aBrokerWithoutMutesIsAskedNothing() async throws {
        let (model, broker) = setup([])
        broker.revision = 5
        broker.rows["anna"] = #"{"chat_id":"anna","forever":true,"set_by":"account"}"#
        #expect(try await model.debugPollSavedInbox() == 0)
        #expect(!model.canMute("anna"))
        #expect(await !model.setMute(.forever, for: "anna"))
        #expect(broker.log.isEmpty && !model.isChatMuted("anna"))
    }

    @Test func whatCannotBeMutedHasNoMenu() throws {
        let (model, _) = setup()
        #expect(model.canMute("anna"))
        #expect(!model.canMute(try #require(model.account).accountID), "Saved Messages")
        #expect(!model.canMute(TaoSystemFeed.chatID))
        #expect(!model.canMute("admin-app"))
        #expect(!model.canMute("a-stranger"))
    }

    @Test func aMuteSetElsewhereIsKnownWithThePollAndSilencesTheBanner() async throws {
        let (model, broker) = setup()
        let push: [AnyHashable: Any] = ["kind": "message", "sender_account_id": "anna", "message_id": "m"]
        #expect(!model.isSilenced(TaoNotificationSubject(userInfo: push)))
        broker.revision = 2
        broker.rows["anna"] = #"{"chat_id":"anna","forever":true,"set_by":"admin"}"#
        _ = try await model.debugPollSavedInbox()
        #expect(broker.log == ["GET /v1/mutes "])
        #expect(model.isSilenced(TaoNotificationSubject(userInfo: push)))
        #expect(model.scope.mutes.mute(for: "anna")?.isSetByAdmin == true)
        _ = try await model.debugPollSavedInbox()
        #expect(broker.log.count == 1, "the same revision is not read twice")
        // The counters count as ever.
        _ = model.debugReceiveMessage(contactID: "anna", text: "hello")
        #expect(model.unreadCount(for: "anna") == 1)
    }

    @Test func aFailedReadKeepsTheListAndIsTriedAgain() async throws {
        let (model, broker) = setup()
        #expect(await model.setMute(.forever, for: "anna"))
        broker.log = []
        broker.revision = 9
        broker.refuses = true
        _ = try await model.debugPollSavedInbox()
        #expect(model.isChatMuted("anna"))
        broker.refuses = false
        broker.rows = [:]
        _ = try await model.debugPollSavedInbox()
        #expect(broker.log.count == 2 && !model.isChatMuted("anna"))
    }

    @Test func aChangeIsShownAtOnceAndTakenBackWhenRefused() async throws {
        let (model, broker) = setup()
        let asked = Date()
        #expect(await model.setMute(.hour, for: "anna"))
        #expect(broker.log.first?.hasPrefix(#"PUT /v1/chats/anna/mute {"until_ms":"#) == true)
        let end = try #require(model.scope.mutes.mute(for: "anna")?.end)
        #expect(end >= asked.addingTimeInterval(3_599) && end <= Date().addingTimeInterval(3_601))

        broker.refuses = true
        let change = Task { await model.setMute(nil, for: "anna") }
        await Task.yield()
        #expect(!model.isChatMuted("anna"), "shown before the broker answers")
        #expect(await !change.value)
        #expect(model.isChatMuted("anna"))
        #expect(model.feedback?.message == "Couldn't change the notifications of this chat: server busy")

        broker.refuses = false
        #expect(await model.setMute(nil, for: "anna"))
        #expect(!model.isChatMuted("anna") && broker.rows.isEmpty)
    }

    @Test func theLastOfTwoQuickChoicesStays() async throws {
        let (model, broker) = setup()
        async let first = model.setMute(.forever, for: "anna")
        async let second = model.setMute(nil, for: "anna")
        _ = await (first, second)
        #expect(broker.rows.isEmpty == !model.isChatMuted("anna"), "the device and the broker agree")
    }
}
