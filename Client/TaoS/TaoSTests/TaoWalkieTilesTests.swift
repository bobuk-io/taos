//
//  TaoWalkieTilesTests.swift
//  TaoSTests
//
//  docs/client-ui.md §4.19 "Tiles": which messages the Walkie-Talkie shows as the call screen's
//  tiles, and the list it keeps of them — the newest on top, a copy in place, the last eight. The
//  iPhone model's side (only while open, only from its chat, read when shown) is the iOS self-test's
//  `walkie-tiles` check.
//

import Foundation
import Testing
@testable import TaoS

@MainActor
struct TaoWalkieTilesTests {
    private func shows(images: [String] = [], files: [TaoCallTiles.File] = [], text: String = "",
                       buttons: [String] = []) -> Bool {
        TaoWalkieTiles.shows(.init(imageNames: images, files: files, text: text, buttons: buttons))
    }

    private let voiceNote = TaoCallTiles.File(name: "voice.m4a", detail: "0:07", symbol: "waveform", isVoiceNote: true)

    @Test func aMessageGoesOnTheWalkieOnlyWithSomethingToLookAtOrPress() {
        // What the walkie already says or plays stays off its screen.
        #expect(!shows(text: "Sunny, around fourteen degrees."))
        #expect(!shows(text: "**Tomorrow**\nSunny"))
        #expect(!shows(files: [voiceNote]))
        #expect(!shows(files: [voiceNote], text: "The transcript"))
        #expect(!shows())

        #expect(shows(images: ["Warnemünde.jpg"]))
        #expect(shows(files: [.init(name: "Timetable.pdf", detail: "240 KB", symbol: "doc")]))
        #expect(shows(files: [voiceNote, .init(name: "route.gpx", detail: "2 KB", symbol: "doc")]))
        #expect(shows(text: "[Deutsche Bahn](https://www.bahn.de/)"))
        #expect(shows(text: "Here: https://example.com/a."))
        #expect(shows(text: "![the map](https://maps.test/r.png)"))
        #expect(shows(text: "![chart](http://charts.test/c.png)"), "a plain http picture is a link, and shown")
        #expect(shows(text: "Pick one", buttons: ["Hourly", "Weekend"]))
    }

    @Test func aShownMessageKeepsAllItsTilesTheCardIncluded() {
        let input = TaoCallTiles.Input(imageNames: ["Warnemünde.jpg"], files: [voiceNote], text: "The beach today")
        #expect(TaoWalkieTiles.shows(input))
        #expect(TaoCallTiles.derive(input, id: "m").tiles.map(\.label) == ["Warnemünde.jpg", "voice.m4a", "The beach today"])
    }

    private func artifact(_ id: String, label: String = "tile") -> TaoCallArtifact {
        TaoCallArtifact(clientMessageID: id, messageID: UUID(), contactID: "wika",
                        tiles: [TaoCallTile(id: "\(id)#0", kind: .link(URL(string: "https://example.com/\(id)")!), label: label)])
    }

    @Test func theNewestIsOnTopACopyStaysWhereItIsAndTheLastEightAreKept() {
        var list = TaoWalkieTiles.adding(artifact("a"), to: [])
        list = TaoWalkieTiles.adding(artifact("b"), to: list)
        #expect(list.map(\.clientMessageID) == ["b", "a"])

        list = TaoWalkieTiles.adding(artifact("a", label: "finished"), to: list)
        #expect(list.map(\.clientMessageID) == ["b", "a"], "a message already there is updated where it is")
        #expect(list.last?.tiles.first?.label == "finished")

        for index in 0..<10 {
            list = TaoWalkieTiles.adding(artifact("n\(index)"), to: list)
        }
        #expect(list.count == TaoWalkieTiles.messageLimit)
        #expect(list.map(\.clientMessageID) == (2..<10).reversed().map { "n\($0)" })
    }
}
