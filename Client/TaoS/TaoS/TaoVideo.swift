//
//  TaoVideo.swift
//  TaoS
//
//  Video messages and video avatars, shared by the Mac and the iOS app (docs/protocol.md "Video
//  attachments", "Video avatars"): the preparation of an avatar video, the disk cache of avatar
//  videos, and the views that draw a poster, play a video and loop an avatar. An outgoing video is
//  prepared in `TaoVideoTranscoder.swift`.
//

import AVFoundation
import AVKit
import Combine
import CryptoKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// `PUT /v1/accounts/me/avatar-video`: the MP4 itself, sent after the still went out with the
/// profile `PUT` (a profile `PUT` that sets the still drops the video on the broker).
nonisolated struct TaoAvatarVideoUploadPayload: Encodable {
    var mimeType = TaoVideoTranscoder.mimeType
    var data: String

    enum CodingKeys: String, CodingKey {
        case mimeType = "mime_type"
        case data
    }
}

/// Whether the broker hands out avatar videos (`GET /v1/server-info` capability).
nonisolated let taoAvatarVideoCapability = "avatar-video"

// MARK: - Avatar video (docs/protocol.md "Video avatars")

/// What one picked movie becomes as an avatar: the silent square loop and its first frame as the
/// usual still (a square JPEG the profile code shrinks to 512 px).
nonisolated struct TaoAvatarVideo: Sendable {
    var video: Data
    var still: Data

    var reference: TaoAvatarVideoReference {
        TaoAvatarVideoReference(mimeType: TaoVideoTranscoder.mimeType,
                                sha256: SHA256.hash(data: video).hexString, sizeBytes: video.count)
    }
}

nonisolated enum TaoAvatarVideoMaker {
    static let side: CGFloat = 480
    /// The loop's length, and the shorter one tried when the first is over 4 MiB.
    static let lengths: [Double] = [10, 5]
    /// The still is cut from the source at this size, so the 512 px JPEG has real pixels.
    static let stillPixel = 1024

    /// A square centre crop of the first ten seconds at most, 480 × 480, H.264 with **no audio
    /// track**, at most 4 MiB: the composition holds the video track alone, and a shorter loop is
    /// tried when the result is still too big.
    static func make(from source: URL, progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> TaoAvatarVideo {
        let asset = AVURLAsset(url: source)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw TaoVideoError.notAVideo }
        let (naturalSize, transform, timeRange, frameRate) = try await track.load(
            .naturalSize, .preferredTransform, .timeRange, .nominalFrameRate
        )
        guard timeRange.duration > .zero else { throw TaoVideoError.notAVideo }
        let fps = Int32(min(30, max(15, frameRate.rounded())))

        for seconds in lengths {
            let duration = CMTimeMinimum(timeRange.duration, CMTime(seconds: seconds, preferredTimescale: 600))
            let composition = AVMutableComposition()
            guard let videoTrack = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw TaoVideoError.exportFailed(nil)
            }
            try videoTrack.insertTimeRange(CMTimeRange(start: timeRange.start, duration: duration), of: track, at: .zero)
            let videoComposition = squareComposition(
                track: videoTrack,
                transform: cropTransform(naturalSize: naturalSize, preferredTransform: transform),
                duration: duration,
                frameDuration: CMTime(value: 1, timescale: fps)
            )
            // With a 480 × 480 render size the medium preset keeps the size at about 0.7 Mbit/s,
            // under 1 MiB for ten seconds — the protocol's "a few hundred kbit/s".
            let output = try await TaoVideoTranscoder.export(composition, preset: AVAssetExportPresetMediumQuality,
                videoComposition: videoComposition, progress: progress)
            defer { try? FileManager.default.removeItem(at: output) }
            let video = try Data(contentsOf: output)
            guard video.count <= TaoAvatarVideoReference.maxBytes else { continue }
            let frame = try await TaoVideoTranscoder.firstFrame(asset, maxPixel: stillPixel)
            guard let still = squareCrop(frame).flatMap({ TaoVideoTranscoder.jpeg($0, quality: 0.9) }) else {
                throw TaoVideoError.exportFailed(nil)
            }
            return TaoAvatarVideo(video: video, still: still)
        }
        throw TaoVideoError.avatarTooLarge
    }

    /// Upright first, then the centre square moved to the origin and scaled to 480.
    static func cropTransform(naturalSize: CGSize, preferredTransform: CGAffineTransform) -> CGAffineTransform {
        let rect = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
        let display = CGSize(width: abs(rect.width), height: abs(rect.height))
        let square = min(display.width, display.height)
        guard square > 0 else { return preferredTransform }
        let dx = -rect.minX - (display.width - square) / 2
        let dy = -rect.minY - (display.height - square) / 2
        let scale = side / square
        return preferredTransform
            .concatenating(CGAffineTransform(translationX: dx, y: dy))
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
    }

    private static func squareComposition(
        track: AVCompositionTrack,
        transform: CGAffineTransform,
        duration: CMTime,
        frameDuration: CMTime
    ) -> AVVideoComposition {
        #if os(macOS)
        var layer = AVVideoCompositionLayerInstruction.Configuration(assetTrack: track)
        layer.setTransform(transform, at: .zero)
        let instruction = AVVideoCompositionInstruction(configuration: .init(
            layerInstructions: [AVVideoCompositionLayerInstruction(configuration: layer)],
            timeRange: CMTimeRange(start: .zero, duration: duration)
        ))
        return AVVideoComposition(configuration: .init(
            frameDuration: frameDuration,
            instructions: [instruction],
            renderSize: CGSize(width: side, height: side)
        ))
        #else
        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
        layer.setTransform(transform, at: .zero)
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: duration)
        instruction.layerInstructions = [layer]
        let composition = AVMutableVideoComposition()
        composition.renderSize = CGSize(width: side, height: side)
        composition.frameDuration = frameDuration
        composition.instructions = [instruction]
        return composition
        #endif
    }

    static func squareCrop(_ image: CGImage) -> CGImage? {
        let square = min(image.width, image.height)
        return image.cropping(to: CGRect(x: (image.width - square) / 2, y: (image.height - square) / 2,
                                         width: square, height: square))
    }
}

// MARK: - Avatar video cache

/// Contacts' (and one's own) avatar videos on disk, one file per digest:
/// `Application Support/TaoS/avatar-videos/<sha256>.mp4`. A file is fetched once per digest, checked
/// against it, and dropped once no contact and no own profile refers to it any more.
nonisolated final class TaoAvatarVideoCache: @unchecked Sendable {
    private let root: URL
    private let lock = NSLock()
    private var known: Set<String> = []

    init(root: URL) { self.root = root }

    private func fileURL(_ sha256: String) -> URL {
        root.appendingPathComponent(sha256).appendingPathExtension("mp4")
    }

    /// The local file for this reference, or nil until it has been fetched.
    func cachedFileURL(for reference: TaoAvatarVideoReference) -> URL? {
        guard reference.isValid else { return nil }
        let url = fileURL(reference.sha256)
        lock.lock()
        let isKnown = known.contains(reference.sha256)
        lock.unlock()
        if isKnown { return url }
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        lock.lock()
        known.insert(reference.sha256)
        lock.unlock()
        return url
    }

    func data(for reference: TaoAvatarVideoReference) -> Data? {
        cachedFileURL(for: reference).flatMap { try? Data(contentsOf: $0) }
    }

    /// Keeps bytes this device made or downloaded, under their digest.
    @discardableResult
    func store(_ data: Data) throws -> TaoAvatarVideoReference {
        let reference = TaoAvatarVideoReference(mimeType: TaoVideoTranscoder.mimeType,
                                                sha256: SHA256.hash(data: data).hexString, sizeBytes: data.count)
        guard reference.isValid else { throw TaoClientError.invalidFile }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try data.write(to: fileURL(reference.sha256), options: .atomic)
        lock.lock()
        known.insert(reference.sha256)
        lock.unlock()
        return reference
    }

    /// The public `GET /v1/accounts/{id}/avatar-video`: no signature, no redirects, the whole file,
    /// kept only when its SHA-256 is the one the account advertised.
    func download(_ reference: TaoAvatarVideoReference, accountID: String, serverURL: String) async throws -> URL {
        if let cached = cachedFileURL(for: reference) { return cached }
        guard reference.isValid,
              accountID.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" }),
              let url = URL(string: serverURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/v1/accounts/\(accountID)/avatar-video")
        else { throw TaoClientError.invalidURL }
        // No `If-None-Match`: this runs only when there is no file to keep, so a 304 would leave none.
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        let (data, response) = try await TaoRemoteFileTransport.session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              data.count == reference.sizeBytes, data.count <= TaoAvatarVideoReference.maxBytes,
              SHA256.hash(data: data).hexString == reference.sha256 else { throw TaoClientError.invalidFile }
        try store(data)
        return fileURL(reference.sha256)
    }

    /// Drops every file whose digest is not in `referenced`. A file written in the last hour stays —
    /// an avatar being edited is cached before its profile is saved.
    func prune(keeping referenced: Set<String>, now: Date = Date()) {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }
        for file in files where file.pathExtension == "mp4" {
            let digest = file.deletingPathExtension().lastPathComponent
            guard !referenced.contains(digest) else { continue }
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let modified, now.timeIntervalSince(modified) < 3600 { continue }
            try? FileManager.default.removeItem(at: file)
            lock.lock()
            known.remove(digest)
            lock.unlock()
        }
    }
}

// MARK: - Playback files

/// A received video is played from a file: the decrypted bytes go to `TaoSVideoPlayback` (the
/// iPhone's App Group temp folder, the Mac's `tmp`) once per file id (or content digest). The folder
/// is cleared when the last player closes, when the app goes to the background, and at launch
/// (`TaoTemporaryFiles`).
nonisolated enum TaoVideoPlaybackFiles {
    static var directory: URL {
        TaoTemporaryFiles.directory(.videoPlayback)
    }

    static func destinationURL(key: String, filename: String) -> URL {
        let ext = URL(fileURLWithPath: filename).pathExtension.lowercased()
        return directory.appendingPathComponent(key).appendingPathExtension(ext.isEmpty ? "mp4" : ext)
    }

    static func url(for bytes: Data, key: String?, filename: String) async throws -> URL {
        try await Task.detached(priority: .userInitiated) {
            let name = key ?? SHA256.hash(data: bytes).prefix(16).map { String(format: "%02x", $0) }.joined()
            let url = destinationURL(key: name, filename: filename)
            if (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize == bytes.count { return url }
            try TaoTemporaryFiles.makeDirectory(directory)
            try bytes.write(to: url, options: TaoTemporaryFiles.writeOptions)
            return url
        }.value
    }

    static func purge() {
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.removeItem(at: TaoTemporaryFiles.legacyDirectory(.videoPlayback))
    }
}

/// A video attachment as both models hand it to the shared views below.
nonisolated struct TaoVideoSource: Hashable, Sendable {
    var filename: String
    var data: Data
    var blob: TaoEncryptedFileReference?
    var details: TaoVideoDetails?

    /// Cheap and stable for `.task(id:)`: the file id, or the inline size and name.
    var loadKey: String {
        blob?.fileID ?? "\(data.count)-\(filename)"
    }

    /// Downloads the blob when there is one (with progress), streaming parts straight to disk.
    @MainActor
    func playableURL<Model: TaoSavedFilesHost>(model: Model, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        if let blob {
            let destination = TaoVideoPlaybackFiles.destinationURL(key: blob.fileID, filename: filename)
            if (try? destination.resourceValues(forKeys: [.fileSizeKey]))?.fileSize == blob.sizeBytes {
                progress(1)
                return destination
            }
            // The folder first, with its protection class, so the streamed file inherits it.
            try TaoTemporaryFiles.makeDirectory(TaoVideoPlaybackFiles.directory)
            try await model.writeRemoteAttachment(blob, to: destination, progress: progress)
            return destination
        }
        return try await TaoVideoPlaybackFiles.url(for: data, key: nil, filename: filename)
    }
}

// MARK: - Poster

/// Decoded posters, memoised: a bubble's body runs on every pass, a JPEG decode should not.
nonisolated enum TaoVideoPosterImage {
    private static let cache: NSCache<NSData, CGImage> = {
        let cache = NSCache<NSData, CGImage>()
        cache.countLimit = 128
        return cache
    }()

    static func image(_ data: Data, maxPixel: Int = 640) -> CGImage? {
        let key = data as NSData
        if let known = cache.object(forKey: key) { return known }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: maxPixel,
              ] as CFDictionary) else { return nil }
        cache.setObject(image, forKey: key)
        return image
    }
}

/// The poster of a video message (docs/protocol.md "Video attachments"): the first frame, or a dark
/// tile when there is none, with the play button in the middle and the length in the corner. While
/// the video downloads the play button becomes the download's progress ring. The caller frames it.
struct TaoVideoPosterTile: View {
    let details: TaoVideoDetails?
    /// The download's fraction while the video is being fetched; nil when idle.
    var progress: Double?
    var showsDuration = true

    var body: some View {
        ZStack {
            Color(white: 0.12)
            if let poster = details?.poster, let image = TaoVideoPosterImage.image(poster) {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .scaledToFill()
                    .accessibilityIgnoresInvertColors()
            }
            playBadge
        }
        .overlay(alignment: .bottomLeading) {
            if showsDuration, let duration = details?.durationText {
                Text(duration)
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(TaoUIColor.mediaOverlay))
                    .padding(6)
            }
        }
        .clipped()
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var playBadge: some View {
        ZStack {
            Circle().fill(TaoUIColor.mediaOverlay)
            if let progress {
                TaoVideoProgressRing(progress: progress)
                    .padding(6)
            } else {
                Image(systemName: "play.fill")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(.white)
                    .offset(x: 2)
            }
        }
        .frame(width: 46, height: 46)
        .accessibilityHidden(true)
    }

    /// Fitted into `box`, keeping the aspect ratio (16:9 when the size is unknown), never wider than
    /// `box` and never narrower than `minWidth`.
    static func size(for details: TaoVideoDetails?, fitting box: CGSize, minWidth: CGFloat = 120) -> CGSize {
        let aspect = details?.aspectRatio ?? 16.0 / 9.0
        var width = box.width
        var height = width / aspect
        if height > box.height {
            height = box.height
            width = height * aspect
        }
        width = max(minWidth, width)
        return CGSize(width: width.rounded(), height: height.rounded())
    }
}

/// A determinate white ring, drawn rather than a `ProgressView`: the circular style is a spinner
/// on iOS whatever its value, and the download and the conversion both know how far they are.
struct TaoVideoProgressRing: View {
    let progress: Double

    var body: some View {
        Circle()
            .trim(from: 0, to: max(0.02, min(1, progress)))
            .stroke(Color.white, style: StrokeStyle(lineWidth: 3, lineCap: .round))
            .rotationEffect(.degrees(-90))
            .animation(.linear(duration: 0.2), value: progress)
            .accessibilityHidden(true)
    }
}

/// One square video in Contact Info's Media grid, next to the photos: the poster cropped to the
/// square with the play button and the length. A tap plays it.
struct TaoSharedVideoTile: View {
    let details: TaoVideoDetails?
    let filename: String
    var cornerRadius: CGFloat = 8
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            Color.clear
                .aspectRatio(1, contentMode: .fit)
                .overlay { TaoVideoPosterTile(details: details) }
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(Text(String(localized: "Play video", comment: "Accessibility label of a video message")))
        .accessibilityValue(Text(filename))
    }
}

/// The composer tray's row while a picked video is converted: a film tile with the progress, the
/// file name and "Preparing video… 42 %". The tray hangs its own ✕ on it.
struct TaoVideoPreparationRow: View {
    let preparation: TaoVideoPreparation
    var height: CGFloat = 56

    var body: some View {
        HStack(spacing: TaoUIMetrics.space[3]) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(white: 0.12))
                TaoVideoProgressRing(progress: preparation.progress)
                    .frame(width: height * 0.5, height: height * 0.5)
            }
            .frame(width: height, height: height)
            VStack(alignment: .leading, spacing: 1) {
                Text(preparation.filename)
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(String(
                    localized: "Preparing video… \(Int((preparation.progress * 100).rounded())) %",
                    comment: "Composer row while a video is converted before sending"
                ))
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
            }
            Spacer(minLength: 0)
        }
        .frame(width: 240, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Player

/// The download's fraction for a player, kept off the view so that progress callbacks from the
/// transport can land here from any thread.
@MainActor
@Observable
final class TaoVideoDownloadProgress {
    var fraction: Double = 0

    nonisolated func report(_ value: Double) {
        Task { @MainActor [weak self] in self?.fraction = value }
    }
}

/// A video bubble fetches its file as soon as it is on screen (docs/client.md "Attachments"), so a
/// click plays it at once: `content` gets the download's fraction while it runs — the poster turns
/// its play button into the ring — and nil otherwise. It only fills the encrypted cache; the
/// plaintext is made when the video is played. A failed fetch leaves the play button, and playing
/// tries again.
struct TaoVideoPrefetch<Model: TaoSavedFilesHost, Content: View>: View {
    let model: Model
    let video: TaoVideoSource
    @ViewBuilder let content: (Double?) -> Content

    @State private var download = TaoVideoDownloadProgress()
    @State private var isLoading = false

    var body: some View {
        content(isLoading ? download.fraction : nil)
            .task(id: (model.fileCacheScope ?? "") + video.loadKey) {
                guard let blob = video.blob, await !model.remoteAttachmentIsCached(blob), !Task.isCancelled else { return }
                isLoading = true
                defer { isLoading = false }
                let progress = download
                try? await model.prefetchRemoteAttachment(blob) { progress.report($0) }
            }
    }
}

/// Plays one video message with sound and the system controls: the poster and a progress ring while
/// the file downloads, then AVKit's player. `isActive` pauses it (a media viewer page swiped away);
/// leaving the screen pauses it too.
struct TaoVideoPlayerSurface<Model: TaoSavedFilesHost>: View {
    let model: Model
    let video: TaoVideoSource
    var isActive = true

    @State private var player: AVPlayer?
    @State private var download = TaoVideoDownloadProgress()
    @State private var isLoading = false
    @State private var failure: String?

    var body: some View {
        ZStack {
            Color.black
            if let player {
                VideoPlayer(player: player)
            } else {
                TaoVideoPosterTile(details: video.details, progress: isLoading ? download.fraction : nil, showsDuration: false)
                    .aspectRatio(video.details?.aspectRatio ?? 16.0 / 9.0, contentMode: .fit)
                if let failure {
                    Text(failure)
                        .font(.callout)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(TaoUIColor.mediaOverlay))
                        .frame(maxHeight: .infinity, alignment: .bottom)
                        .padding(.bottom, 24)
                }
            }
        }
        .task(id: video.loadKey) {
            guard isActive else { return }
            await load()
        }
        .onChange(of: isActive) { _, active in
            if active {
                if let player { player.play() } else { Task { await load() } }
            } else {
                player?.pause()
            }
        }
        // The decrypted file goes when the last player or viewer closes (TaoTemporaryFileViewers).
        .onAppear { TaoTemporaryFileViewers.begin() }
        .onDisappear {
            player?.pause()
            player = nil
            TaoTemporaryFileViewers.end()
        }
    }

    private func load() async {
        guard player == nil, !isLoading else { return }
        isLoading = true
        failure = nil
        defer { isLoading = false }
        do {
            let progress = download
            let url = try await video.playableURL(model: model) { progress.report($0) }
            guard !Task.isCancelled else { return }
            // A movie this platform cannot decode (another client's format) says so instead of
            // showing a silent black player; Quick Look and Share still reach the file.
            guard try await AVURLAsset(url: url).load(.isPlayable) else {
                failure = String(localized: "Couldn't play the video.", comment: "Error in the video player")
                return
            }
            #if os(iOS)
            // Sound even with the ring switch on silent, as a movie the person chose to play.
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            #endif
            let player = AVPlayer(url: url)
            self.player = player
            if isActive { player.play() }
        } catch where taoMiniAppIsCancellation(error) {
        } catch {
            failure = String(localized: "Couldn't play the video.", comment: "Error in the video player")
        }
    }
}

// MARK: - Looping avatar

/// Whether a large avatar may move: never with Reduce Motion or Low Power Mode (docs/client.md).
nonisolated enum TaoAvatarMotion {
    static var isLowPower: Bool {
        ProcessInfo.processInfo.isLowPowerModeEnabled
    }
}

/// The moving half of a large avatar, laid over its still: it plays only while Reduce Motion and
/// Low Power Mode are off and while the avatar is on screen, scrolled out of sight included.
struct TaoAvatarVideoLayer: View {
    let url: URL
    let cornerRadius: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isLowPower = TaoAvatarMotion.isLowPower
    @State private var isScrolledIntoView = true

    var body: some View {
        Color.clear
            .overlay {
                if !reduceMotion, !isLowPower {
                    TaoMutedVideoView(url: url, cornerRadius: cornerRadius, isPlaying: isScrolledIntoView)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onScrollVisibilityChange(threshold: 0.1) { isScrolledIntoView = $0 }
            .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)
                .receive(on: RunLoop.main)) { _ in
                isLowPower = TaoAvatarMotion.isLowPower
            }
    }
}

// MARK: - Tap to play (small avatars)

/// The one small avatar that plays its video after a tap (docs/client-ui.md §2.2), app-wide: a tap
/// on another avatar replaces it, a second tap on the same one, the end of the video or the row
/// going away brings the still back. A file not on disk yet is fetched first, and plays only if
/// that avatar is still the one asked for when it arrives. `key` names one avatar on one surface
/// ("chats-<account id>"), so the row's accessibility action can drive the same avatar.
nonisolated struct TaoAvatarPreviewState: Equatable, Sendable {
    enum Phase: Equatable, Sendable {
        case idle
        case fetching(key: String)
        case playing(key: String, url: URL)

        var key: String? {
            switch self {
            case .idle: nil
            case .fetching(let key), .playing(let key, _): key
            }
        }
    }

    private(set) var phase = Phase.idle

    /// A tap on `key`. Returns true when the file has to be fetched first.
    mutating func tap(_ key: String, cachedURL: URL?) -> Bool {
        if phase.key == key {
            phase = .idle
            return false
        }
        if let cachedURL {
            phase = .playing(key: key, url: cachedURL)
            return false
        }
        phase = .fetching(key: key)
        return true
    }

    /// The fetch for `key` is done; nil when it failed.
    mutating func fetched(_ key: String, url: URL?) {
        guard phase == .fetching(key: key) else { return }
        phase = url.map { .playing(key: key, url: $0) } ?? .idle
    }

    /// The video of `key` played to its end, or its avatar went away.
    mutating func stop(_ key: String) {
        if phase.key == key { phase = .idle }
    }

    func playingURL(_ key: String) -> URL? {
        guard case let .playing(playingKey, url) = phase, playingKey == key else { return nil }
        return url
    }

    func isFetching(_ key: String) -> Bool {
        phase == .fetching(key: key)
    }
}

@MainActor
@Observable
final class TaoAvatarPreviewPlayer {
    private let videos: TaoAvatarVideoCache

    init(videos: TaoAvatarVideoCache) { self.videos = videos }

    private(set) var state = TaoAvatarPreviewState()
    /// The last avatar tap, so a row's own tap handler can tell it went to the avatar.
    @ObservationIgnored private var lastTap: (key: String, at: Date)?

    func toggle(_ key: String, accountID: String, reference: TaoAvatarVideoReference, serverURL: String) {
        lastTap = (key, Date())
        guard state.tap(key, cachedURL: videos.cachedFileURL(for: reference)) else { return }
        Task { [weak self, videos] in
            let url = try? await videos.download(reference, accountID: accountID, serverURL: serverURL)
            self?.state.fetched(key, url: url)
        }
    }

    func stop(_ key: String) {
        state.stop(key)
    }

    /// True right after a tap on the avatar `key` — the row underneath must not open its chat too.
    func didJustTap(_ key: String) -> Bool {
        guard let lastTap, lastTap.key == key else { return false }
        return Date().timeIntervalSince(lastTap.at) < 0.5
    }
}

/// What a tapped small avatar draws: the video to play once over the still, and whether its file
/// is still on the way.
struct TaoAvatarTapPlayback {
    var url: URL?
    var isFetching: Bool
    var end: () -> Void
}

/// A small avatar a tap plays (docs/client-ui.md §2.2): for a contact with a video avatar the
/// avatar is its own borderless button — muted, from the start, once, even under Reduce Motion — and
/// never opens the row it sits in. Without a video avatar it is the plain avatar, part of the row.
struct TaoAvatarTapToPlay<Avatar: View>: View {
    @Environment(\.taoScope) private var scope
    let key: String
    let accountID: String
    let reference: TaoAvatarVideoReference?
    let serverURL: String
    @ViewBuilder let avatar: (TaoAvatarTapPlayback) -> Avatar

    var body: some View {
        if let reference {
            let player = scope.avatarPreview
            Button {
                player.toggle(key, accountID: accountID, reference: reference, serverURL: serverURL)
            } label: {
                avatar(TaoAvatarTapPlayback(
                    url: player.state.playingURL(key),
                    isFetching: player.state.isFetching(key),
                    end: { player.stop(key) }
                ))
            }
            .buttonStyle(.borderless)
            .onDisappear { player.stop(key) }
            .onScrollVisibilityChange(threshold: 0.2) { visible in
                if !visible { player.stop(key) }
            }
        } else {
            avatar(TaoAvatarTapPlayback(url: nil, isFetching: false, end: {}))
        }
    }
}

extension View {
    /// The row-level door to the same avatar for VoiceOver and Voice Control, whose rows are one
    /// combined element: "Play Video Avatar", only for a contact that has one.
    func taoPlayVideoAvatarAction(key: String, accountID: String, reference: TaoAvatarVideoReference?, serverURL: String) -> some View {
        modifier(TaoPlayVideoAvatarAction(key: key, accountID: accountID, reference: reference, serverURL: serverURL))
    }
}

private struct TaoPlayVideoAvatarAction: ViewModifier {
    let key: String
    let accountID: String
    let reference: TaoAvatarVideoReference?
    let serverURL: String
    @Environment(\.taoScope) private var scope

    func body(content: Content) -> some View {
        content.accessibilityActions {
            if let reference {
                Button(String(localized: "Play Video Avatar", comment: "Accessibility action of a chat or contact row")) {
                    scope.avatarPreview.toggle(key, accountID: accountID, reference: reference, serverURL: serverURL)
                }
            }
        }
    }
}

// MARK: - Muted video view

/// The video of an avatar: muted, aspect-filled and clipped to the avatar's shape, transparent until
/// its first frame so the still underneath shows. A large avatar loops it; a tapped small one plays
/// it once and calls `onEnd`. It plays only while it is in a window, so an avatar scrolled or
/// navigated away costs nothing.
#if os(macOS)
struct TaoMutedVideoView: NSViewRepresentable {
    let url: URL
    let cornerRadius: CGFloat
    var isPlaying = true
    var loops = true
    var onEnd: (() -> Void)?

    func makeNSView(context: Context) -> TaoMutedVideoPlatformView {
        let view = TaoMutedVideoPlatformView()
        view.configure(url: url, cornerRadius: cornerRadius, isPlaying: isPlaying, loops: loops, onEnd: onEnd)
        return view
    }

    func updateNSView(_ nsView: TaoMutedVideoPlatformView, context: Context) {
        nsView.configure(url: url, cornerRadius: cornerRadius, isPlaying: isPlaying, loops: loops, onEnd: onEnd)
    }

    static func dismantleNSView(_ nsView: TaoMutedVideoPlatformView, coordinator: ()) {
        nsView.stop()
    }
}

final class TaoMutedVideoPlatformView: NSView {
    private let playback = TaoMutedVideoPlayback()
    private var isPlaying = true

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.addSublayer(playback.layer)
    }

    required init?(coder: NSCoder) { nil }

    func configure(url: URL, cornerRadius: CGFloat, isPlaying: Bool, loops: Bool, onEnd: (() -> Void)?) {
        layer?.cornerRadius = cornerRadius
        layer?.cornerCurve = .continuous
        self.isPlaying = isPlaying
        playback.onEnd = onEnd
        playback.load(url, loops: loops)
        playback.setPlaying(isPlaying && window != nil)
    }

    func stop() { playback.stop() }

    override func layout() {
        super.layout()
        playback.layer.frame = bounds
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        playback.setPlaying(isPlaying && window != nil)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
#else
struct TaoMutedVideoView: UIViewRepresentable {
    let url: URL
    let cornerRadius: CGFloat
    var isPlaying = true
    var loops = true
    var onEnd: (() -> Void)?

    func makeUIView(context: Context) -> TaoMutedVideoPlatformView {
        let view = TaoMutedVideoPlatformView()
        view.configure(url: url, cornerRadius: cornerRadius, isPlaying: isPlaying, loops: loops, onEnd: onEnd)
        return view
    }

    func updateUIView(_ uiView: TaoMutedVideoPlatformView, context: Context) {
        uiView.configure(url: url, cornerRadius: cornerRadius, isPlaying: isPlaying, loops: loops, onEnd: onEnd)
    }

    static func dismantleUIView(_ uiView: TaoMutedVideoPlatformView, coordinator: ()) {
        uiView.stop()
    }
}

final class TaoMutedVideoPlatformView: UIView {
    private let playback = TaoMutedVideoPlayback()
    private var isPlaying = true

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        clipsToBounds = true
        layer.addSublayer(playback.layer)
    }

    required init?(coder: NSCoder) { nil }

    func configure(url: URL, cornerRadius: CGFloat, isPlaying: Bool, loops: Bool, onEnd: (() -> Void)?) {
        layer.cornerRadius = cornerRadius
        layer.cornerCurve = .continuous
        self.isPlaying = isPlaying
        playback.onEnd = onEnd
        playback.load(url, loops: loops)
        playback.setPlaying(isPlaying && window != nil)
    }

    func stop() { playback.stop() }

    override func layoutSubviews() {
        super.layoutSubviews()
        playback.layer.frame = bounds
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        playback.setPlaying(isPlaying && window != nil)
    }
}
#endif

/// One muted player — looping, or once with an end callback — and the layer it draws into.
@MainActor
final class TaoMutedVideoPlayback {
    let layer = AVPlayerLayer()
    var onEnd: (() -> Void)?
    private var player: AVQueuePlayer?
    private var looper: AVPlayerLooper?
    private var endObserver: NSObjectProtocol?
    private var url: URL?

    init() {
        layer.videoGravity = .resizeAspectFill
    }

    func load(_ url: URL, loops: Bool) {
        guard url != self.url else { return }
        stop()
        self.url = url
        let player = AVQueuePlayer()
        player.isMuted = true
        // An avatar never keeps the display awake or claims the audio route.
        player.preventsDisplaySleepDuringVideoPlayback = false
        player.audiovisualBackgroundPlaybackPolicy = .pauses
        if loops {
            looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: url))
        } else {
            let item = AVPlayerItem(url: url)
            player.insert(item, after: nil)
            endObserver = NotificationCenter.default.addObserver(
                forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.onEnd?() }
            }
        }
        layer.player = player
        self.player = player
    }

    func setPlaying(_ playing: Bool) {
        if playing { player?.play() } else { player?.pause() }
    }

    func stop() {
        player?.pause()
        looper?.disableLooping()
        looper = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        player = nil
        layer.player = nil
        url = nil
    }
}
