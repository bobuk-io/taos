//
//  TaoMiniAppWindow.swift
//  TaoS
//
//  A Mini App on the Mac opens in a window of its own (docs/client.md "Mini Apps"): a sheet was as
//  small as its parent let it be — over the launchpad, a sheet on a sheet — and forgot its size. The
//  window is resizable, its size is kept for the next app, and opening an app already open brings its
//  window forward.
//

#if os(macOS)
import AppKit
import SwiftUI

/// What opens a Mini App window: the instance, the title it was opened under, and the bot that sent
/// the button (for the app-owned origin line). One window per value.
nonisolated struct TaoMiniAppWindowRequest: Codable, Hashable, Sendable {
    var instanceID: String
    var title: String
    var senderAccountID: String?
    /// The account it was opened in.
    var slot = TaoAccountSlot.primary
}

struct TaoMiniAppWindow: View {
    @Bindable var model: TaoClientModel
    let request: TaoMiniAppWindowRequest
    @Environment(\.dismiss) private var dismiss
    @State private var launch: TaoMiniAppLaunch?
    @State private var error: String?
    @State private var sized = false

    /// Where the window's frame is kept between apps and launches.
    private static let frameName = "TaoMiniAppWindow"

    var body: some View {
        Group {
            if let launch {
                TaoMiniAppSheet(
                    launch: launch,
                    close: { dismiss() },
                    getState: { try await model.miniAppState(instanceID: launch.instanceID) },
                    setState: { state, version in
                        try await model.setMiniAppState(instanceID: launch.instanceID, state: state, expectedVersion: version)
                    },
                    sendEvent: { event in try await model.sendMiniAppEvent(instanceID: launch.instanceID, event: event) },
                    pinControl: AnyView(TaoMiniAppHeaderControl(model: model, instanceID: launch.instanceID, title: launch.title)),
                    origin: model.miniAppOrigin(instanceID: launch.instanceID, buttonTitle: launch.title,
                                                senderAccountID: request.senderAccountID)
                )
            } else if let error {
                ContentUnavailableView("Could not open Mini App", systemImage: "exclamationmark.triangle",
                                       description: Text(error))
            } else {
                ProgressView()
            }
        }
        .frame(minWidth: 420, minHeight: 520)
        .navigationTitle(request.title)
        .background(TaoHostWindowReader { window in keepFrame(of: window) })
        .task(id: request) {
            do {
                launch = try await model.launchMiniApp(instanceID: request.instanceID, title: request.title)
                error = nil
            } catch where taoMiniAppIsCancellation(error) {
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    /// The size the person last gave a Mini App window, and kept as they change it.
    private func keepFrame(of window: NSWindow?) {
        guard let window, !sized else { return }
        sized = true
        DispatchQueue.main.async {
            window.setFrameUsingName(Self.frameName)
            window.setFrameAutosaveName(Self.frameName)
        }
    }
}
#endif
