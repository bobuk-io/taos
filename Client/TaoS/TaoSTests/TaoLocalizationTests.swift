//
//  TaoLocalizationTests.swift
//  TaoSTests
//
//  docs/client-ui.md §4.21 "Language": the status line is in the reader's language and says what it is
//  about by its kind. That every text has a translation is `scripts/apple-strings-check.py`'s to say.
//

import Foundation
import Testing
@testable import TaoS

@MainActor
struct TaoLocalizationTests {
    private func bundle(_ language: String) throws -> Bundle {
        let path = try #require(Bundle.main.path(forResource: language, ofType: "lproj"), "the app has no \(language)")
        return try #require(Bundle(path: path))
    }

    private func replies(_ count: Int, _ language: String) throws -> String {
        String(localized: "\(count) replies", bundle: try bundle(language), locale: Locale(identifier: language))
    }

    @Test func countsFollowEachLanguagesPlurals() throws {
        #expect(try [1, 2, 5, 11, 21].map { try replies($0, "en") } == ["1 reply", "2 replies", "5 replies", "11 replies", "21 replies"])
        #expect(try [1, 2, 5, 11, 21].map { try replies($0, "ru") } == ["1 ответ", "2 ответа", "5 ответов", "11 ответов", "21 ответ"])
        #expect(try [1, 2, 5, 11, 21].map { try replies($0, "uk") } == ["1 відповідь", "2 відповіді", "5 відповідей", "11 відповідей", "21 відповідь"])
    }

    @Test func aPluralKeepsItsOtherArgumentInPlace() throws {
        let name = "Анна"
        let text = String(
            localized: "This message and its \(3) replies will be deleted for you and \(name) on every device.",
            bundle: try bundle("ru"), locale: Locale(identifier: "ru")
        )
        #expect(text == "Это сообщение и 3 ответа на него будут удалены у вас и у Анна на всех устройствах.")
    }

    @Test func aStatusLinesKindLastsUntilTheNextLine() {
        let model = TaoClientModel()
        model.setStatus(TaoStatusText.syncingHistory, .startup)
        #expect(model.status == TaoStatusText.syncingHistory)
        #expect(model.statusKind == .startup)
        // The words alone never decide: the same text written plainly is about nothing in particular.
        model.status = TaoStatusText.syncingHistory
        #expect(model.statusKind == .other)
        model.setStatus(TaoStatusText.sending, .sending)
        model.report("Edited.", kind: .success)
        #expect(model.statusKind == .other)
    }
}
