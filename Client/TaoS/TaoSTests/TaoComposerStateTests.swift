//
//  TaoComposerStateTests.swift
//  TaoSTests
//
//  Step M5: the per-chat composer (G-05), the recording gate's integration with the model (G-26) and
//  the staging doors (G-27), run against a hermetic `TaoClientModel()`.
//
//  The point of nearly every test here is a chat *boundary*: what one chat holds must never reach
//  another, which is the whole reason the pre-redesign globals went (UX-28, UX-34, UX-39).
//

import AppKit
import Foundation
import Testing
import UniformTypeIdentifiers
@testable import TaoS

@MainActor
struct TaoComposerStateTests {

    // MARK: - Fixture

    private static let momID = "srLnP2fXvizJdyBULSBsG0Vh0rRIuiam57PAwckgHmw"
    private static let dadID = "P2SH5ScqLBawmij6Gp7B4o31sQRwz0WV6WyYDahiNug"

    /// Mom with one message of mine and one thread reply of mine; Dad with one of mine. Enough to
    /// edit in either chat and in either place.
    private func makeModel() -> TaoClientModel {
        let model = TaoClientModel()
        model.debugInstallFixture(
            contacts: [
                .init("Mom", Self.momID),
                .init("Dad", Self.dadID),
            ],
            messages: [
                .init(
                    contactID: Self.momID,
                    text: "Dinner on Sunday?",
                    secondsAgo: 300,
                    clientMessageID: "mom-root"
                ),
                .init(
                    contactID: Self.momID,
                    text: "See you at 7",
                    isOutgoing: true,
                    secondsAgo: 200,
                    clientMessageID: "mom-mine"
                ),
                .init(
                    contactID: Self.momID,
                    text: "Bring the pie",
                    isOutgoing: true,
                    secondsAgo: 100,
                    clientMessageID: "mom-reply",
                    threadRootMessageID: "mom-root"
                ),
                .init(
                    contactID: Self.dadID,
                    text: "On my way",
                    isOutgoing: true,
                    secondsAgo: 150,
                    clientMessageID: "dad-mine"
                ),
            ]
        )
        return model
    }

    /// A **root** message of that chat, by its text.
    private func messageID(_ model: TaoClientModel, contactID: String, text: String) throws -> UUID {
        try #require(model.messages(for: contactID).first { $0.text == text }?.id, "no message '\(text)'")
    }

    /// A real 8 × 8 picture: `NSImage(size:)` alone has no representations and encodes to nothing.
    private static func drawnImage() -> NSImage {
        let image = NSImage(size: NSSize(width: 8, height: 8))
        image.lockFocus()
        NSColor.systemTeal.setFill()
        NSRect(x: 0, y: 0, width: 8, height: 8).fill()
        image.unlockFocus()
        return image
    }

    private static func pngData() throws -> Data {
        try #require(TaoClientModel.debugPNGData(from: drawnImage()))
    }

    private func image(_ name: String = "photo.png") throws -> TaoImageAttachment {
        TaoImageAttachment(filename: name, mimeType: "image/png", data: try Self.pngData())
    }

    private func file(_ name: String = "Tickets.pdf") -> TaoFileAttachment {
        TaoFileAttachment(
            kind: "file",
            filename: name,
            mimeType: "application/pdf",
            documentType: "com.adobe.pdf",
            data: Data([0x25, 0x50, 0x44, 0x46])
        )
    }

    // MARK: - G-05 per-chat text, edit and staged attachments

    @Test func draftTextIsKeptPerChatAndNeverLeaksIntoAnother() {
        let model = makeModel()
        model.setDraftText("for mom", for: Self.momID)
        model.setDraftText("for dad", for: Self.dadID)

        #expect(model.composer(for: Self.momID).text == "for mom")
        #expect(model.composer(for: Self.dadID).text == "for dad")
        #expect(model.draft(for: Self.momID) == "for mom")

        // Sending in one chat clears only that one.
        model.sendDraftMessage(for: Self.momID)
        #expect(model.composer(for: Self.momID).text.isEmpty)
        #expect(model.composer(for: Self.dadID).text == "for dad")
    }

    @Test func anEmptyComposerKeepsNoEntryAtAll() {
        let model = makeModel()
        model.setDraftText("hello", for: Self.momID)
        #expect(model.composerStates[Self.momID] != nil)
        model.setDraftText("", for: Self.momID)
        #expect(model.composerStates[Self.momID] == nil, "an empty composer must not be stored")
    }

    @Test func aChatSwitchNeverSubmitsAnotherChatsEdit() throws {
        let model = makeModel()
        let momMessage = try messageID(model, contactID: Self.momID, text: "See you at 7")
        model.selectedContactID = Self.momID
        model.beginEdit(messageID: momMessage)
        model.setDraftText("See you at 8", for: Self.momID)

        // The user walks to Dad's chat and sends something there.
        model.selectedContactID = Self.dadID
        model.setDraftText("hi dad", for: Self.dadID)
        model.sendOrSubmitDraft(for: Self.dadID)

        // Mom's edit is untouched, and the message itself has not changed.
        #expect(model.composer(for: Self.momID).editingMessageID == momMessage)
        #expect(model.composer(for: Self.momID).text == "See you at 8")
        #expect(model.message(localID: momMessage)?.text == "See you at 7")
        #expect(model.message(localID: momMessage)?.isEdited != true)
    }

    @Test func cancelEditRestoresTheDraftTheEditInterrupted() throws {
        let model = makeModel()
        model.setDraftText("half-written", for: Self.momID)
        let momMessage = try messageID(model, contactID: Self.momID, text: "See you at 7")

        model.beginEdit(messageID: momMessage)
        #expect(model.composer(for: Self.momID).text == "See you at 7")
        #expect(model.draft(for: Self.momID) == nil, "an edit is not a draft")

        model.cancelEdit(for: Self.momID)
        #expect(model.composer(for: Self.momID).text == "half-written")
        #expect(model.composer(for: Self.momID).editingMessageID == nil)
        #expect(model.draft(for: Self.momID) == "half-written")
    }

    @Test func stagedAttachmentsSurviveAnEditAndAreNeverShippedWithIt() throws {
        let model = makeModel()
        model.debugStage(image: try image(), file: file(), for: Self.momID)
        let momMessage = try messageID(model, contactID: Self.momID, text: "See you at 7")

        model.beginEdit(messageID: momMessage)
        #expect(model.composer(for: Self.momID).staged.images.count == 1)
        #expect(model.composer(for: Self.momID).staged.files.count == 1)

        model.setDraftText("See you at 8", for: Self.momID)
        let before = model.messages(for: Self.momID).count
        model.submitEdit(for: Self.momID)

        #expect(model.message(localID: momMessage)?.text == "See you at 8")
        #expect(model.messages(for: Self.momID).count == before, "an edit never sends a message")
        #expect(model.composer(for: Self.momID).staged.count == 2, "the tray comes back after the edit")
    }

    @Test func canSendDraftFollowsTheTextAndTheTray() throws {
        let model = makeModel()
        #expect(!model.canSendDraft(for: Self.momID))

        model.setDraftText("   \n ", for: Self.momID)
        #expect(!model.canSendDraft(for: Self.momID), "whitespace is not a message")

        model.setDraftText("hello", for: Self.momID)
        #expect(model.canSendDraft(for: Self.momID))

        model.setDraftText("", for: Self.momID)
        model.debugStage(image: try image(), file: nil, for: Self.momID)
        #expect(model.canSendDraft(for: Self.momID), "a staged attachment alone can be sent")
    }

    @Test func editModeNeedsTextEvenWithSomethingStaged() throws {
        let model = makeModel()
        model.debugStage(image: try image(), file: nil, for: Self.momID)
        let momMessage = try messageID(model, contactID: Self.momID, text: "See you at 7")
        model.beginEdit(messageID: momMessage)
        model.setDraftText("", for: Self.momID)
        #expect(!model.canSendDraft(for: Self.momID), "an empty edit cannot be saved")
    }

    /// Spec §7.2 G-05 "Persistence": at most one write every two seconds while typing, never one per
    /// keystroke — `saveSnapshot` re-encodes every message.
    @Test func draftPersistenceIsDebouncedAndFlushedOnDemand() async {
        let model = makeModel()
        for index in 0..<20 {
            model.setDraftText(String(repeating: "a", count: index + 1), for: Self.momID)
        }
        #expect(model.debugDraftPersistenceWrites == 0, "typing must not write straight away")

        model.flushDraft(for: Self.momID)
        #expect(model.debugDraftPersistenceWrites == 1)

        // …and the pending debounce was cancelled by the flush, so nothing writes a second time.
        try? await Task.sleep(nanoseconds: 300_000_000)
        #expect(model.debugDraftPersistenceWrites == 1)
    }

    /// Fix round 2: `flushDraft` fires on **every** chat switch — one ↑/↓ in the sidebar (§5.1.2) —
    /// and `saveSnapshot()` re-encodes every cached message plus a Keychain write. A flush with
    /// nothing new to say must therefore write nothing at all.
    @Test func aFlushWithNoChangeWritesNothing() {
        let model = makeModel()
        model.setDraftText("half-written", for: Self.momID)
        model.flushDraft(for: Self.momID)
        #expect(model.debugDraftPersistenceWrites == 1)

        // Walking the roster with the arrow keys: a flush per row, none of them a change.
        model.flushDraft(for: Self.momID)
        model.flushDraft(for: Self.dadID)
        model.flushDraft(for: Self.momID)
        #expect(model.debugDraftPersistenceWrites == 1, "nothing moved, nothing is written")

        // Staging an attachment is not a draft either — only the text is persisted.
        model.debugStage(image: try? image(), file: nil, for: Self.momID)
        model.flushDraft(for: Self.momID)
        #expect(model.debugDraftPersistenceWrites == 1)

        // …and a real change still writes.
        model.setDraftText("half-written, then some", for: Self.momID)
        model.flushDraft(for: Self.momID)
        #expect(model.debugDraftPersistenceWrites == 2)
    }

    @Test func onlyTheTextIsPersistedAndAnEditKeepsTheDraftUnderneath() throws {
        let model = makeModel()
        model.setDraftText("half-written", for: Self.momID)
        model.debugStage(image: try image(), file: nil, for: Self.momID)
        #expect(model.debugPersistedDrafts[Self.momID] == "half-written")

        let momMessage = try messageID(model, contactID: Self.momID, text: "See you at 7")
        model.beginEdit(messageID: momMessage)
        #expect(
            model.debugPersistedDrafts[Self.momID] == "half-written",
            "the edit text is not a draft; the draft it interrupted is"
        )
    }

    @Test func removingAContactTakesItsComposerAndPutsItBackOnFailure() {
        let model = makeModel()
        model.setDraftText("for mom", for: Self.momID)
        model.setDraftText("for dad", for: Self.dadID)

        let restore = model.debugPurgeContactLocally(Self.momID)
        #expect(model.composerStates[Self.momID] == nil)
        #expect(model.composer(for: Self.dadID).text == "for dad")

        restore()
        #expect(model.composer(for: Self.momID).text == "for mom")
    }

    // MARK: - Thread composers (keyed by root)

    @Test func threadDraftsAreKeptPerRootAndReplyEditsGoToTheThread() throws {
        let model = makeModel()
        let root = try #require(model.messages(for: Self.momID).first { $0.threadSummary != nil })
        let reply = try #require(model.threadMessages(for: root).first { $0.text == "Bring the pie" })

        model.setDraftText("main draft", for: Self.momID)
        model.setThreadDraftText("thread draft", for: root.id)

        model.beginEdit(messageID: reply.id)
        // Appendix A #7: the reply's edit lives in the thread composer; the main draft is untouched.
        #expect(model.threadComposer(for: root.id).editingMessageID == reply.id)
        #expect(model.threadComposer(for: root.id).text == "Bring the pie")
        #expect(model.composer(for: Self.momID).text == "main draft")
        #expect(model.composer(for: Self.momID).editingMessageID == nil)

        model.setThreadDraftText("Bring two pies", for: root.id)
        model.submitThreadComposer(for: root)
        #expect(model.message(localID: reply.id)?.text == "Bring two pies")
        #expect(model.message(localID: reply.id)?.isEdited == true)
        #expect(model.threadComposer(for: root.id).text == "thread draft", "the thread draft comes back")
        #expect(model.composer(for: Self.momID).text == "main draft")
    }

    // MARK: - ↑ in an empty composer

    @Test func upInAnEmptyComposerEditsMyLastMessageOfThatPlace() throws {
        let model = makeModel()
        let root = try #require(model.messages(for: Self.momID).first { $0.threadSummary != nil })

        // The chat's own newest message: neither the thread reply that is newer, nor Dad's chat.
        #expect(model.editLastMessage(from: .chat(Self.momID)))
        #expect(model.composer(for: Self.momID).text == "See you at 7")
        #expect(model.threadComposer(for: root.id).isEmpty)
        #expect(model.composer(for: Self.dadID).isEmpty)

        #expect(model.editLastMessage(from: .thread(root.id)))
        #expect(model.threadComposer(for: root.id).text == "Bring the pie")
    }

    @Test func upLeavesAComposerThatHoldsSomethingAlone() throws {
        let model = makeModel()
        model.setDraftText("half-written", for: Self.momID)
        #expect(!model.editLastMessage(from: .chat(Self.momID)))
        #expect(model.composer(for: Self.momID).text == "half-written")

        model.setDraftText("", for: Self.momID)
        model.debugStage(image: try image(), file: nil, for: Self.momID)
        #expect(!model.editLastMessage(from: .chat(Self.momID)), "a staged photo waits for its caption")

        #expect(model.editLastMessage(from: .chat(Self.dadID)))
        model.setDraftText("", for: Self.dadID)
        #expect(!model.editLastMessage(from: .chat(Self.dadID)), "an emptied edit is still an edit")
    }

    @Test func upSkipsWhatHasNoTextAndNeedsAMessageOfMine() {
        let model = TaoClientModel()
        model.debugInstallFixture(
            contacts: [.init("Mom", Self.momID), .init("Dad", Self.dadID)],
            messages: [
                .init(contactID: Self.momID, text: "older", isOutgoing: true, secondsAgo: 300, clientMessageID: "a"),
                .init(contactID: Self.momID, text: "", isOutgoing: true, secondsAgo: 200, clientMessageID: "b",
                      imageFilename: "photo.jpg"),
                .init(contactID: Self.momID, text: "hers", secondsAgo: 100, clientMessageID: "c"),
                .init(contactID: Self.dadID, text: "his", secondsAgo: 100, clientMessageID: "d"),
            ]
        )
        #expect(model.editLastMessage(from: .chat(Self.momID)))
        #expect(model.composer(for: Self.momID).text == "older")
        #expect(!model.editLastMessage(from: .chat(Self.dadID)))
        #expect(model.composerStates[Self.dadID] == nil)
    }

    @Test func onlyAPlainUpInTheEmptyFieldAsksForTheEdit() throws {
        let field = MessageTextView()
        var asked = 0
        field.onEditLast = { asked += 1; return true }
        func press(_ modifiers: NSEvent.ModifierFlags = [], isARepeat: Bool = false) throws {
            let arrow = String(UnicodeScalar(NSUpArrowFunctionKey)!)
            // An arrow key always carries these two flags.
            field.keyDown(with: try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: modifiers.union([.function, .numericPad]),
                timestamp: 0, windowNumber: 0, context: nil, characters: arrow,
                charactersIgnoringModifiers: arrow, isARepeat: isARepeat, keyCode: 126
            )))
        }

        try press()
        #expect(asked == 1)
        try press(.shift)
        try press(.option)
        try press(isARepeat: true)
        #expect(asked == 1)

        field.string = "See you at 7"
        #expect(field.selectedRange().location == 12, "the edited text opens with the caret at its end")
        try press()
        #expect(asked == 1, "with text in the field ↑ moves the caret")
    }

    @Test func aThreadReplyIsSentIntoItsThread() throws {
        let model = makeModel()
        let root = try #require(model.messages(for: Self.momID).first { $0.threadSummary != nil })
        let before = model.threadMessages(for: root).count

        model.setThreadDraftText("coming", for: root.id)
        #expect(model.canSendThreadDraft(for: root.id))
        model.submitThreadComposer(for: root)

        #expect(model.threadMessages(for: root).count == before + 1)
        #expect(model.threadComposer(for: root.id).text.isEmpty)
        #expect(model.threadComposerStates[root.id] == nil, "an empty thread composer is not stored")
    }

    // MARK: - G-27 staging

    @Test func stagingIsRefusedWhileThatComposerIsEditing() throws {
        let model = makeModel()
        let momMessage = try messageID(model, contactID: Self.momID, text: "See you at 7")
        model.beginEdit(messageID: momMessage)

        let url = try temporaryImageFile(named: "drop.png")
        defer { try? FileManager.default.removeItem(at: url) }
        model.stageAttachment(from: url, for: Self.momID)

        #expect(model.composer(for: Self.momID).staged.isEmpty, "refused while editing")
        #expect(model.feedback?.message == "Finish editing before sending attachments.")
    }

    /// Fix round 2, §5.1.6: a drop is refused **at the drop**, however many files it carries.
    @Test func aDropIsRefusedWhileEditing() throws {
        let model = makeModel()
        let momMessage = try messageID(model, contactID: Self.momID, text: "See you at 7")
        let root = try #require(model.messages(for: Self.momID).first { $0.threadSummary != nil })

        #expect(!model.refuseDropWhileEditing(contactID: Self.momID), "nothing is refused idle")
        #expect(!model.isComposerEditing(for: Self.momID))
        #expect(!model.refuseDropWhileEditing(threadRoot: root.id))
        #expect(!model.isThreadComposerEditing(for: root.id))

        model.beginEdit(messageID: momMessage)
        #expect(model.isComposerEditing(for: Self.momID), "the drop highlight stays away")
        #expect(model.refuseDropWhileEditing(contactID: Self.momID))
        #expect(model.feedback?.message == "Finish editing before sending attachments.")
    }

    @Test func aDroppedFileIsStagedRatherThanSent() throws {
        let model = makeModel()
        let before = model.messages(for: Self.momID).count
        let url = try temporaryImageFile(named: "drop.png")
        defer { try? FileManager.default.removeItem(at: url) }

        model.stageAttachment(from: url, for: Self.momID)
        #expect(model.composer(for: Self.momID).staged.images.first?.filename == "drop.png")
        #expect(model.messages(for: Self.momID).count == before, "G-27: nothing is sent behind the user")
    }

    // MARK: Paste (docs/client.md "Copy and paste of photos and videos")

    private func board(_ name: String, _ fill: (NSPasteboardItem) -> Void) -> NSPasteboard {
        let board = NSPasteboard(name: NSPasteboard.Name("tao-tests-\(name)"))
        board.clearContents()
        let item = NSPasteboardItem()
        fill(item)
        board.writeObjects([item])
        return board
    }

    /// Spreadsheet cells carry an image representation too, after their text, and used to be sent as
    /// a picture (UX-29): they stay text.
    @Test func textBeforeAnImagePastesAsText() throws {
        let png = try Self.pngData()
        let cells = board("text") { item in
            item.setString("a\tb\tc", forType: .string)
            item.setData(png, forType: .png)
        }
        let model = makeModel()
        #expect(!model.stageClipboardMedia(from: cells, into: .chat(Self.momID)))
        #expect(model.composer(for: Self.momID).staged.isEmpty)
    }

    @Test func anImageBeforeTextPastesAsTheImage() throws {
        let png = try Self.pngData()
        let image = board("image") { item in
            item.setData(png, forType: .png)
            item.setString("also text", forType: .string)
        }
        let model = makeModel()
        #expect(model.stageClipboardMedia(from: image, into: .chat(Self.momID)))
        #expect(model.composer(for: Self.momID).staged.images.first?.data == png, "PNG keeps its bytes")
    }

    /// Why a browser's Copy Image pasted nothing: HTML came first, and only the first type was read.
    @Test func aBrowsersCopyImagePastesThePicture() throws {
        let png = try Self.pngData()
        let htmlFirst = board("browser") { item in
            item.setString("<img src=\"https://example.com/a.png\">", forType: .html)
            item.setData(png, forType: .png)
        }
        let addressFirst = board("browser-url") { item in
            item.setString("https://example.com/a.png", forType: .string)
            item.setData(png, forType: .png)
        }
        let model = makeModel()
        #expect(model.stageClipboardMedia(from: htmlFirst, into: .chat(Self.momID)))
        #expect(model.stageClipboardMedia(from: addressFirst, into: .chat(Self.momID)), "a bare address is no text")
        #expect(model.composer(for: Self.momID).staged.images.count == 2)
    }

    @Test func tiffBecomesPNGAndPDFAloneIsNoPicture() throws {
        let png = try Self.pngData()
        let tiff = try #require(NSImage(data: png)?.tiffRepresentation)
        let viewer = board("tiff") { item in
            item.setData(Data("%PDF".utf8), forType: .pdf)
            item.setData(tiff, forType: .tiff)
        }
        let model = makeModel()
        #expect(model.stageClipboardMedia(from: viewer, into: .chat(Self.momID)))
        let staged = try #require(model.composer(for: Self.momID).staged.images.first)
        #expect(staged.mimeType == "image/png" && staged.filename.hasSuffix(".png"))
        let pdf = board("pdf") { $0.setData(Data("%PDF".utf8), forType: .pdf) }
        #expect(!model.stageClipboardMedia(from: pdf, into: .chat(Self.momID)))
    }

    @Test func copiedFilesPasteTheirImagesInOrderAndNeverAnIcon() throws {
        let first = try temporaryImageFile(named: "one.png")
        let second = try temporaryImageFile(named: "two.png")
        let note = FileManager.default.temporaryDirectory.appendingPathComponent("note-\(UUID().uuidString).txt")
        try Data("hi".utf8).write(to: note)
        defer { for url in [first, second, note] { try? FileManager.default.removeItem(at: url) } }

        let model = makeModel()
        let files = NSPasteboard(name: NSPasteboard.Name("tao-tests-files"))
        files.clearContents()
        files.writeObjects([first, note, second].map { $0 as NSURL })
        #expect(model.stageClipboardMedia(from: files, into: .chat(Self.momID)))
        #expect(model.composer(for: Self.momID).staged.images.map(\.filename) == ["one.png", "two.png"])

        let noteOnly = NSPasteboard(name: NSPasteboard.Name("tao-tests-note"))
        noteOnly.clearContents()
        noteOnly.writeObjects([note as NSURL])
        #expect(!model.stageClipboardMedia(from: noteOnly, into: .chat(Self.momID)), "not a picture: text paste")
    }

    @Test func aCopiedVideoIsRecognisedAsAFileAndAsData() throws {
        let movie = FileManager.default.temporaryDirectory.appendingPathComponent("clip-\(UUID().uuidString).mov")
        try Data("moov".utf8).write(to: movie)
        defer { try? FileManager.default.removeItem(at: movie) }
        let files = NSPasteboard(name: NSPasteboard.Name("tao-tests-movie-file"))
        files.clearContents()
        files.writeObjects([movie as NSURL])
        guard case .files(let urls) = TaoPastedMedia.read(from: files) else {
            Issue.record("a copied movie file is media")
            return
        }
        #expect(urls.map(\.lastPathComponent) == [movie.lastPathComponent])

        let data = board("movie-data") { item in
            item.setData(Data([1, 2, 3]), forType: NSPasteboard.PasteboardType(UTType.quickTimeMovie.identifier))
        }
        guard case .videos(let videos) = TaoPastedMedia.read(from: data) else {
            Issue.record("movie data is media")
            return
        }
        #expect(videos.first?.type == .quickTimeMovie)
    }

    @Test func anImagePasteIsStillConsumedWhileEditing() throws {
        let model = makeModel()
        let momMessage = try messageID(model, contactID: Self.momID, text: "See you at 7")
        model.beginEdit(messageID: momMessage)

        let board = NSPasteboard(name: NSPasteboard.Name("tao-tests-editing"))
        board.clearContents()
        let item = NSPasteboardItem()
        let png = try Self.pngData()
        item.setData(png, forType: .png)
        board.writeObjects([item])

        // M-KB-02 PRESERVE: refused, but the key is still swallowed.
        #expect(model.stageClipboardMedia(from: board, into: .chat(Self.momID)))
        #expect(model.composer(for: Self.momID).staged.isEmpty)
        #expect(model.feedback?.message == "Finish editing before sending attachments.")
    }

    /// The bug this replaced: a second drop took the first one's place. Drops add up in the tray, and
    /// Send makes **one** message of all of them, the draft its caption (docs/protocol.md "Several
    /// attachments").
    @Test func dropsAddUpAndGoAsOneMessage() throws {
        let model = makeModel()
        let first = try temporaryImageFile(named: "one.png")
        let second = try temporaryImageFile(named: "two.png")
        let third = try temporaryImageFile(named: "three.png")
        defer {
            for url in [first, second, third] { try? FileManager.default.removeItem(at: url) }
        }
        model.stageAttachment(from: first, for: Self.momID)
        model.stageDroppedFiles([second, third], into: .chat(Self.momID))
        #expect(model.composer(for: Self.momID).staged.images.map(\.filename) == ["one.png", "two.png", "three.png"])

        model.setDraftText("beach day", for: Self.momID)
        let before = model.messages(for: Self.momID).count
        model.sendDraftMessage(for: Self.momID)

        let sent = model.messages(for: Self.momID).suffix(from: before)
        #expect(sent.count == 1, "one message carries the whole tray")
        #expect(sent.first?.text == "beach day")
        #expect(sent.first?.images.map(\.filename) == ["one.png", "two.png", "three.png"])
        #expect(sent.first?.albumItems.count == 3)
        #expect(model.composer(for: Self.momID).staged.isEmpty)
        #expect(model.composer(for: Self.momID).text.isEmpty)
    }

    @Test func theTrayStopsAtTheLimit() throws {
        let model = makeModel()
        for index in 0..<TaoAttachmentLimit.perMessage {
            model.debugStage(image: try image(), file: nil, for: Self.momID)
            #expect(model.composer(for: Self.momID).staged.count == index + 1)
        }
        #expect(model.trayRoom(for: .chat(Self.momID)) == 0)
        let url = try temporaryImageFile(named: "eleven.png")
        defer { try? FileManager.default.removeItem(at: url) }
        model.stageAttachment(from: url, for: Self.momID)
        #expect(model.composer(for: Self.momID).staged.count == TaoAttachmentLimit.perMessage)
        #expect(model.feedback?.message == "A message can carry up to 10 attachments.")
    }

    @Test func oneTrayItemCanBeRemoved() throws {
        let model = makeModel()
        model.debugStage(image: try image(), file: file(), for: Self.momID)
        let staged = model.composer(for: Self.momID).staged
        #expect(staged.count == 2)
        model.removeStagedAttachment(staged[0].id, for: Self.momID)
        #expect(model.composer(for: Self.momID).staged == [staged[1]])
    }

    @Test func aMessageKeepsEveryPhotoAndFileOnTheWireAndOnDisk() throws {
        let photos = try (0..<3).map { index in
            TaoImageAttachment(filename: "p\(index).png", mimeType: "image/png", data: try Self.pngData())
        }
        let documents = (0..<2).map { index in
            TaoFileAttachment(
                kind: "file", filename: "d\(index).pdf", mimeType: "application/pdf",
                documentType: "com.adobe.pdf", data: Data("pdf \(index)".utf8)
            )
        }
        let message = TaoClientModel.debugMessage(text: "trip", images: photos, files: documents)
        for copy in [try TaoClientModel.debugWireRoundTrip(message), try TaoClientModel.debugSnapshotRoundTrip(message)] {
            #expect(copy.text == "trip")
            #expect(copy.images.map(\.filename) == ["p0.png", "p1.png", "p2.png"])
            #expect(copy.files.map(\.filename) == ["d0.pdf", "d1.pdf"])
            #expect(copy.files.map(\.data) == documents.map(\.data))
            #expect(copy.albumItems.count == 3)
            #expect(copy.documentFiles.count == 2)
        }
    }

    @Test func albumRowsHaveTwoOrThreeTilesWithTheThreesLast() {
        #expect(TaoAlbumLayout.rows(for: 0) == [])
        #expect(TaoAlbumLayout.rows(for: 1) == [1])
        #expect(TaoAlbumLayout.rows(for: 2) == [2])
        #expect(TaoAlbumLayout.rows(for: 3) == [3])
        #expect(TaoAlbumLayout.rows(for: 4) == [2, 2])
        #expect(TaoAlbumLayout.rows(for: 5) == [2, 3])
        #expect(TaoAlbumLayout.rows(for: 6) == [3, 3])
        #expect(TaoAlbumLayout.rows(for: 7) == [2, 2, 3])
        #expect(TaoAlbumLayout.rows(for: 8) == [2, 3, 3])
        #expect(TaoAlbumLayout.rows(for: 9) == [3, 3, 3])
        #expect(TaoAlbumLayout.rows(for: 10) == [2, 2, 3, 3])
    }

    // MARK: - G-26 model ↔ recording gate

    /// The race of UX-39: the finger comes up while the recorder is still asking for the microphone.
    /// The release is remembered and the clip is discarded the moment the recorder is real.
    @Test func aReleaseWhilePreparingDiscardsTheRecording() async {
        let model = makeModel()
        model.selectedContactID = Self.momID

        model.beginHoldRecording()
        #expect(model.debugRecordingPhase == .preparing(mode: .hold, pendingStop: nil))
        #expect(model.isRecordingActive)
        #expect(model.debugRecordingTargetContactID == Self.momID)

        await model.endHoldRecording()
        #expect(model.debugRecordingPhase == .preparing(mode: .hold, pendingStop: .release))

        model.debugRecorderStarted()
        #expect(model.debugRecordingPhase == .idle)
        #expect(!model.isRecordingActive)
        #expect(model.recordingHint == TaoRecordingGate.tooShortHint)
        #expect(model.messages(for: Self.momID).allSatisfy { $0.audio == nil }, "nothing was sent")
    }

    @Test func theRecordingTargetIsTheChatItStartedIn() async {
        let model = makeModel()
        model.selectedContactID = Self.momID
        model.beginHoldRecording()
        model.debugRecorderStarted()

        // The user switches chats mid-hold (UX-39: this used to redirect the note to Dad).
        model.selectedContactID = Self.dadID
        #expect(model.debugRecordingTargetContactID == Self.momID)
    }

    @Test func losingTheKeyWindowTurnsAHoldIntoAToggledRecording() {
        let model = makeModel()
        model.selectedContactID = Self.momID
        model.beginHoldRecording(fromKeyboard: true)
        model.debugRecorderStarted()
        #expect(!model.isToggledRecording)

        model.switchToToggledRecording()
        #expect(model.isToggledRecording, "§5.1.3: a lost keyUp never leaves a hold running unseen")
        #expect(model.recordingStartedAt != nil)
    }

    @Test func anAccessibilityToggleStartsAndStopsWithoutHolding() async {
        let model = makeModel()
        model.selectedContactID = Self.momID

        await model.toggleHoldRecording()
        model.debugRecorderStarted()
        #expect(model.isToggledRecording)
        #expect(model.isRecordingActive)

        await model.toggleHoldRecording()
        #expect(!model.isRecordingActive)
        #expect(!model.isToggledRecording)
    }

    @Test func withNoChatSelectedNothingRecords() {
        let model = makeModel()
        model.selectedContactID = nil
        model.beginHoldRecording()
        #expect(model.debugRecordingPhase == .idle, "G-29: no silent recording into contacts.first")
        #expect(!model.isRecordingActive)
    }

    @Test func cancellingSaysSoAndSendsNothing() {
        let model = makeModel()
        model.selectedContactID = Self.momID
        model.beginHoldRecording()
        model.debugRecorderStarted()
        model.cancelHoldRecording()

        #expect(model.debugRecordingPhase == .idle)
        #expect(model.recordingHint == TaoClientModel.cancelledRecordingHint)
        #expect(model.messages(for: Self.momID).allSatisfy { $0.audio == nil })
    }

    /// M5 fix round 1: the bar is global by design, the **hint** is not — a discard in one chat may
    /// not paint "Cancelled" over another chat's text field during its 1.4 s.
    @Test func theDiscardHintBelongsToTheChatTheRecordingWasAimedAt() {
        let model = makeModel()
        model.selectedContactID = Self.momID
        model.beginHoldRecording()
        model.debugRecorderStarted()

        // The user walks to Dad's chat and only then gives up on the recording.
        model.selectedContactID = Self.dadID
        model.cancelHoldRecording()

        #expect(model.recordingHint == TaoClientModel.cancelledRecordingHint)
        #expect(
            model.recordingHintContactID == Self.momID,
            "the hint follows the recording's target chat (UX-39), not the selection"
        )
    }

    /// Fix round 2: the hint lives 1.4 s and the composer draws it **instead of** the recording bar,
    /// so a second press inside that window would show "Cancelled" over a running recording.
    @Test func startingAgainTakesTheOldHintDown() {
        let model = makeModel()
        model.selectedContactID = Self.momID
        model.beginHoldRecording()
        model.debugRecorderStarted()
        model.cancelHoldRecording()
        #expect(model.recordingHint == TaoClientModel.cancelledRecordingHint)

        model.beginHoldRecording()
        #expect(model.recordingHint == nil, "the new take owns the bar")
        #expect(model.recordingHintContactID == nil)
        #expect(model.isRecordingActive)
    }

    /// M5 fix round 1: the edit accessory's line is resolved once, not looked up on every body pass.
    @Test func theEditAccessoryTextIsResolvedOnceAndClearedWithTheEdit() throws {
        let model = makeModel()
        let momMessage = try messageID(model, contactID: Self.momID, text: "See you at 7")

        model.beginEdit(messageID: momMessage)
        #expect(model.composer(for: Self.momID).editingOriginalText == "See you at 7")

        model.cancelEdit(for: Self.momID)
        #expect(model.composer(for: Self.momID).editingOriginalText == nil)

        model.beginEdit(messageID: momMessage)
        model.setDraftText("See you at 8", for: Self.momID)
        model.submitEdit(for: Self.momID)
        #expect(model.composer(for: Self.momID).editingOriginalText == nil)
    }

    // MARK: - Helpers

    private func temporaryImageFile(named name: String) throws -> URL {
        let data = try Self.pngData()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("tao-tests-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent(name)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: url)
        return url
    }
}
