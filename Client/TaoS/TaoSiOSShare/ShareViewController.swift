//
//  ShareViewController.swift
//  TaoSiOSShare
//
//  TaoS in the system share sheet (docs/client.md "Sharing into TaoS"): the window with a caption and
//  Send. The extension encrypts and sends by itself (`ShareModel`); the app is opened only for what
//  the extension may not decide.
//

import SwiftUI
import UIKit

final class ShareViewController: UIViewController {
    private lazy var model = ShareModel(host: self)
    private var started = false
    /// The extension context takes one answer.
    private var finished = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGroupedBackground
        let window = UIHostingController(rootView: ShareWindow(model: model))
        addChild(window)
        window.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(window.view)
        NSLayoutConstraint.activate([
            window.view.topAnchor.constraint(equalTo: view.topAnchor),
            window.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            window.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            window.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        window.didMove(toParent: self)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !started else { return }
        started = true
        Task { await model.start() }
    }

    func complete() {
        guard !finished else { return }
        finished = true
        extensionContext?.completeRequest(returningItems: nil)
    }

    func cancel() {
        guard !finished else { return }
        finished = true
        extensionContext?.cancelRequest(withError: CocoaError(.userCancelled))
    }

    /// Opens `url` via the public `NSExtensionContext.open(_:completionHandler:)` API. When iOS
    /// declines, the window says to switch to TaoS, where the sealed share already waits.
    func openApp(_ url: URL) async -> Bool {
        guard let context = extensionContext else { return false }
        return await withCheckedContinuation { continuation in
            let answer = OnceAnswer(continuation)
            context.open(url) { opened in answer.give(opened) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { answer.give(false) }
        }
    }
}
