// Real native Saved/search/cache surfaces, in a separate hermetic process and temporary home.
import AppKit
import ScreenCaptureKit
import SwiftUI
@testable import TaoS

@main struct SavedFixture {
    @MainActor static func main() throws {
        precondition(TaoClientLaunchEnvironment.current.isHermetic)
        TaoHermeticURLProtocol.installIfHermetic()
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let output = CommandLine.arguments[1], mode = CommandLine.arguments[2]
        NSApp.appearance = NSAppearance(named: mode == "cache" ? .aqua : .darkAqua)
        let model = makeModel()
        let root: AnyView
        switch mode {
        case "search": root = AnyView(TaoHistorySearchView(documents: model.historySearchDocuments) { model.openHistorySearchResult($0) })
        case "cache": root = AnyView(Form { TaoFileCacheSettings(model: model) }.formStyle(.grouped).padding())
        default: root = AnyView(ContentView(model: model, appDelegate: TaoAppDelegate()).modifier(TaoMessageFontSizeReader()))
        }
        let controller = NSHostingController(rootView: root)
        let size = NSSize(width: mode == "saved" ? 1240 : 680, height: 720)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -4000, y: -3000), size: size), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "TaoS · Saved Messages fixture"
        window.contentViewController = controller
        window.setContentSize(size); window.orderFront(nil); settle(2)
        if mode == "search", let field = descendants(controller.view).compactMap({ $0 as? NSTextField }).first(where: { $0.isEditable }) {
            field.stringValue = "проект"
            field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
            settle(1)
        }
        var done = false; var failure: Error?
        Task { @MainActor in
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                guard let source = content.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) else { throw NSError(domain: "fixture", code: 1) }
                let config = SCScreenshotConfiguration(); config.width = Int(size.width); config.height = Int(window.frame.height)
                config.showsCursor = false; config.ignoreShadows = true
                let captured = try await SCScreenshotManager.captureScreenshot(contentFilter: SCContentFilter(desktopIndependentWindow: source), configuration: config)
                let image = NSBitmapImageRep(cgImage: captured.sdrImage!)
                try image.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: output))
            } catch { failure = error }
            done = true
        }
        while !done { settle(0.1) }
        window.orderOut(nil)
        if let failure { throw failure }
        print(output)
    }
    @MainActor static func makeModel() -> TaoClientModel {
        let model = TaoClientModel(scope: .hermetic()), own = model.debugInstallOwnAccount()
        model.debugInstallFixture(contacts: [.init("Saved Messages", own), .init("Boris", "boris")], messages: [
            .init(contactID: own, text: "Заметки по проекту: проверить макеты и сохранить документы перед поездкой.", isOutgoing: true, secondsAgo: 300),
            .init(contactID: own, text: "План проекта — версия для поездки.", isOutgoing: true, secondsAgo: 240),
            .init(contactID: own, text: "Голосовая заметка: проект на следующую неделю.", isOutgoing: true, secondsAgo: 180),
            .init(contactID: "boris", text: "Проект готов к проверке", secondsAgo: 120)
        ])
        var notes = model.messagesByContact[own]!
        let reference = TaoEncryptedFileReference(fileID: String(repeating: "a", count: 32), key: Data(repeating: 1, count: 32).base64URLString(), sha256: String(repeating: "b", count: 64), sizeBytes: 24576)
        var file = TaoFileAttachment(kind: "file", filename: "project-notes.pdf", mimeType: "application/pdf", data: Data())
        file.blob = reference; notes[1].file = file
        var audio = TaoAudioAttachment(filename: "voice-note.m4a", mimeType: "audio/mp4", data: Data(), description: "Проверить сроки проекта")
        var audioReference = reference; audioReference.fileID = String(repeating: "c", count: 32)
        audio.blob = audioReference; notes[2].audio = audio
        model.messagesByContact[own] = notes
        model.displayName = "Demo"; model.openSavedMessages()
        return model
    }
    @MainActor static func settle(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
    @MainActor static func descendants(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants($0) } }
}
