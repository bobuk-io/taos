// Offscreen, hermetic screenshots of the REAL app views, linked against a Debug TaoS build.
// No substitute UI or production account; see run.sh. Only this process's window is captured.
import AppKit
import ScreenCaptureKit
import SwiftUI
@testable import TaoS

@main struct LayoutFixture {
    @MainActor static func main() throws {
        precondition(TaoClientLaunchEnvironment.current.isHermetic)
        TaoHermeticURLProtocol.installIfHermetic()
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let outputPath = CommandLine.arguments[1]
        let width = Double(CommandLine.arguments[2])!
        let flags = Set(CommandLine.arguments.dropFirst(3))
        NSApp.appearance = NSAppearance(named: flags.contains("light") ? .aqua : .darkAqua)
        let model = makeModel()
        let delegate = TaoAppDelegate()
        let controller = NSHostingController(rootView:
            ContentView(model: model, appDelegate: delegate).modifier(TaoMessageFontSizeReader())
        )
        let view = controller.view
        let window = NSWindow(
            contentRect: NSRect(x: -4000, y: -3000, width: flags.contains("resize") ? 1800 : width, height: 720),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        window.title = "TaoS layout fixture"
        window.contentViewController = controller
        // Assigning an NSHostingController can resize to its fitting size; apply the requested
        // viewport afterwards, so a nominal 1490 pt capture cannot silently be an 860 pt view.
        window.setContentSize(NSSize(width: flags.contains("resize") ? 1800 : width, height: 720))
        window.orderFront(nil)
        settle(3)

        // Exercise user-resized dividers, including the old failure at inspector width 520.
        for split in descendants(view).compactMap({ $0 as? NSSplitView }) where split.isVertical {
            guard split.arrangedSubviews.count == 2 else { continue }
            if split.arrangedSubviews[0].frame.width < 400 {
                split.setPosition(flags.contains("wide-sidebar") ? 380 : 290, ofDividerAt: 0)
            } else {
                split.setPosition(split.bounds.width - 520, ofDividerAt: 0)
            }
        }
        if flags.contains("resize") { window.setContentSize(NSSize(width: width, height: 720)) }
        settle(1)

        // Main chat: pin the date while a bot keyboard passes beneath it. Thread: a long reply,
        // a visible outgoing reply and the jump button, rather than only the end of the thread.
        let scrolls = descendants(view).compactMap { $0 as? NSScrollView }
            .filter { $0.bounds.width > 180 && $0.bounds.height > 200 }
        for scroll in scrolls {
            let rect = scroll.convert(scroll.bounds, to: view)
            if scroll.documentView is NSTableView { continue }
            let offset: CGFloat = rect.minX > width * 0.5
                ? max(0, (scroll.documentView?.frame.height ?? 1200) - 1200)
                : (flags.contains("top") ? -scroll.contentInsets.top : 50)
            scroll.contentView.scroll(to: NSPoint(x: 0, y: offset))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        settle(1)
        view.layoutSubtreeIfNeeded()
        precondition(abs(view.bounds.width - width) < 1 && abs(view.bounds.height - 720) < 1)
        for scroll in scrolls {
            let rect = scroll.convert(scroll.bounds, to: view)
            print("\(type(of: scroll)): \(rect), document: \(scroll.documentView?.frame ?? .zero)")
            if flags.contains("assert") {
                precondition(rect.minX >= -1 && rect.maxX <= width + 1, "Column escaped the window: \(rect)")
                if scroll.documentView is NSTableView {
                    precondition(rect.maxY <= view.bounds.height - 40, "List overlaps the profile footer")
                }
            }
        }
        for editor in descendants(view).compactMap({ $0 as? MessageTextView }) where flags.contains("assert") {
            let rect = editor.convert(editor.bounds, to: view)
            precondition(rect.minX >= 0 && rect.maxX <= width, "Composer escaped the window: \(rect)")
        }

        var finished = false
        var captureError: Error?
        Task { @MainActor in
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                let source = content.windows.first { $0.windowID == CGWindowID(window.windowNumber) }!
                let config = SCScreenshotConfiguration()
                config.width = Int(width)
                config.height = Int(window.frame.height)
                config.showsCursor = false
                config.ignoreShadows = true
                let output = try await SCScreenshotManager.captureScreenshot(
                    contentFilter: SCContentFilter(desktopIndependentWindow: source), configuration: config
                )
                let bitmap = NSBitmapImageRep(cgImage: output.sdrImage!)
                try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: outputPath))
            } catch { captureError = error }
            finished = true
        }
        while !finished { settle(0.1) }
        window.orderOut(nil)
        if let captureError { throw captureError }
        print("Captured \(view.bounds) → \(outputPath)")
    }

    @MainActor static func makeModel() -> TaoClientModel {
        let model = TaoClientModel(scope: .hermetic())
        let names = ["Boris", "Bei Feng", "Pi", "Wika", "Nazar", "Finik", "Tent", "Nine", "Isaac", "Rita"]
            + (1...12).map { "Contact \($0)" }
        let contacts = names.enumerated().map {
            TaoClientModel.DebugFixtureContact($0.element, "contact-\($0.offset)", isBot: $0.offset < 10)
        }
        let longText = """
        **Предлагаю сначала проверить документ.**

        Если вы дадите добро, я бы поправил документ:
        - **Убрать из рекомендаций** лишние решения. Модели доступа не должны терять смысл при изменении структуры проекта.
        - **Зафиксировать цели.** Их две: версионирование и резервные копии. Критерии такие:
          - история правок есть;
          - откат возможен;
          - бэкап едет вне сервера.
        - **Выбрать схему под эти цели.** Скорее всего, один приватный репозиторий на весь проект. Но это ещё не резервная копия.

        Нужно проверить фактический фильтр на обоих узлах и убедиться, что изменения не теряются.
        """
        var messages: [TaoClientModel.DebugFixtureMessage] = contacts.enumerated().dropFirst().map { index, contact in
            .init(contactID: contact.accountID,
                  text: "Новый ответ: всё готово, можно проверить. Длинный preview для проверки отступов.",
                  secondsAgo: Double(index * 1000))
        }
        messages += [
            .init(contactID: "contact-0", text: "Как продолжим работу над проектом? Подготовим дизайн-документ и обсудим варианты. ::: [Запусти Pi: дизайн-док] [Сразу реализовать] [Пока не надо]", secondsAgo: 3700),
            .init(contactID: "contact-0", text: "Запусти Pi: сначала только дизайн-документ по проекту, без кода.", isOutgoing: true, secondsAgo: 3650),
            .init(contactID: "contact-0", text: longText, secondsAgo: 3600),
            .init(contactID: "contact-0", text: "🔧 **Дизайн-док: проект**\n\n> Подготовь только дизайн-документ. Код не писать и существующие файлы не менять — только новый файл с документом.\n\nВопросы Pi и итог — в этом треде, ход работы — в приложении. ::: [Статус] [Остановить] [Открыть Pi]", secondsAgo: 3550, clientMessageID: "root")
        ]
        for index in 1...18 {
            messages.append(.init(
                contactID: "contact-0",
                text: index % 3 == 0 ? "Понятно, продолжай проверку. Сообщение \(index)." : longText,
                isOutgoing: index % 3 == 0, secondsAgo: Double(3500 - index * 100), threadRootMessageID: "root"
            ))
        }
        model.debugInstallFixture(contacts: contacts, messages: messages, unread: ["contact-1": 12, "contact-3": 5])
        model.debugInstallOwnAccount()
        model.displayName = "Anna"
        model.selectedContactID = "contact-0"
        model.openThread(for: model.messages(for: "contact-0").first { $0.clientMessageID == "root" }!)
        return model
    }

    @MainActor static func settle(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }
    @MainActor static func descendants(_ view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants($0) }
    }
}
