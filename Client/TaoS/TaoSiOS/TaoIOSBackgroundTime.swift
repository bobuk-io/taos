//
//  TaoIOSBackgroundTime.swift
//  TaoSiOS
//
//  The time iOS gives an app that has left the screen, for the send that is still going out
//  (docs/client.md "Sending in the background (iOS)").
//

import UIKit

/// `beginBackgroundTask` behind `TaoBackgroundTime`. The outbox takes the time when its first lane
/// starts — in front or not, so a send is covered from its first byte — and gives it back when the
/// last one ends.
@MainActor
final class TaoIOSBackgroundTime: TaoBackgroundTime {
    /// Less than this is not worth starting for: the app is about to be suspended.
    static let minimumRemaining: TimeInterval = 5

    func begin(onExpiration: @escaping @MainActor () -> Void) -> (@MainActor () -> Void)? {
        let application = UIApplication.shared
        // After an expiration the system would grant the same few seconds again and expire at once.
        guard application.applicationState != .background
            || application.backgroundTimeRemaining > Self.minimumRemaining else { return nil }
        let assertion = Assertion()
        assertion.identifier = application.beginBackgroundTask(withName: "TaoS outbox") {
            // UIKit calls this on the main thread, and ends the app if the task is still open when it
            // returns.
            MainActor.assumeIsolated {
                onExpiration()
                assertion.end()
            }
        }
        guard assertion.identifier != .invalid else { return nil }
        return { assertion.end() }
    }

    /// One background task, ended exactly once.
    @MainActor
    private final class Assertion {
        var identifier = UIBackgroundTaskIdentifier.invalid

        func end() {
            guard identifier != .invalid else { return }
            let ended = identifier
            identifier = .invalid
            UIApplication.shared.endBackgroundTask(ended)
        }
    }
}
