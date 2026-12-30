//
//  TaoAudioPlayer.swift
//  TaoS, TaoSiOS
//
//  The one place a sound of the app gets its player from: voice notes and the ringback. In the unit-test
//  host and the iOS self-test it is a player that opens no audio device: CoreAudio may hold the main
//  thread for minutes on a busy machine, and a check of who plays what needs no sound.
//

import AVFoundation
import Foundation

@MainActor
protocol TaoAudioPlayer: AnyObject {
    var isPlaying: Bool { get }
    var currentTime: TimeInterval { get set }
    var duration: TimeInterval { get }
    @discardableResult func prepareToPlay() -> Bool
    @discardableResult func play() -> Bool
    func pause()
    func stop()
    #if os(macOS)
    /// A CoreAudio UID; nil for the system default.
    var currentDevice: String? { get set }
    #endif
}

extension AVAudioPlayer: TaoAudioPlayer {}

@MainActor
enum TaoAudioPlayers {
    /// The process checks itself: no sound comes out of it.
    static let isSilent = ProcessInfo.processInfo.environment.keys.contains { $0.hasPrefix("XCTest") }
        || UserDefaults.standard.bool(forKey: "TaoSSelfTest")

    /// Throws for bytes that are no sound, silent or not.
    static func make(data: Data, isSilent: Bool = isSilent) throws -> any TaoAudioPlayer {
        let player = try AVAudioPlayer(data: data)
        return isSilent ? TaoSilentAudioPlayer(duration: player.duration) : player
    }

    static func make(contentsOf url: URL, repeats: Bool, volume: Float, isSilent: Bool = isSilent) throws -> any TaoAudioPlayer {
        let player = try AVAudioPlayer(contentsOf: url)
        if isSilent { return TaoSilentAudioPlayer(duration: repeats ? .infinity : player.duration) }
        player.numberOfLoops = repeats ? -1 : 0
        player.volume = volume
        return player
    }
}

/// Plays nothing for as long as the sound lasts.
@MainActor
final class TaoSilentAudioPlayer: TaoAudioPlayer {
    let duration: TimeInterval
    var currentDevice: String?
    private var position: TimeInterval = 0
    private var startedAt: ContinuousClock.Instant?

    init(duration: TimeInterval) { self.duration = duration }

    private var played: TimeInterval { position + (startedAt.map { ($0.duration(to: .now)) / .seconds(1) } ?? 0) }

    var isPlaying: Bool { startedAt != nil && played < duration }

    /// Zero again at the end, like `AVAudioPlayer`.
    var currentTime: TimeInterval {
        get { played < duration ? played : 0 }
        set {
            position = newValue
            if startedAt != nil { startedAt = .now }
        }
    }

    func prepareToPlay() -> Bool { true }

    func play() -> Bool {
        guard !isPlaying else { return true }
        position = currentTime
        startedAt = .now
        return true
    }

    func pause() {
        position = currentTime
        startedAt = nil
    }

    func stop() { pause() }
}
