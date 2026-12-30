import AppKit
import Testing

@main struct TestMain {
    @MainActor static func main() async {
        precondition(ProcessInfo.processInfo.environment["TAOS_HERMETIC"] == "1")
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let code: CInt = await Testing.__swiftPMEntryPoint()
        exit(code)
    }
}
