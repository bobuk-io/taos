//
//  TaoVideoTranscoder.swift
//  TaoS, TaoSiOS, TaoSiOSShare
//
//  An outgoing video (docs/protocol.md "Video attachments"): the wire metadata and the AVFoundation
//  preparation, without any view, so the iPhone's Share extension sends a movie as the app does.
//

import AVFoundation
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Wire metadata

/// `poster` of a `video` attachment: its first frame as a small inline JPEG. Both keys are optional
/// so a malformed poster drops the poster, never the message.
nonisolated struct TaoVideoPosterPayload: Codable, Hashable, Sendable {
    var mimeType: String?
    var data: String?

    enum CodingKeys: String, CodingKey {
        case mimeType = "mime_type"
        case data
    }
}

/// What a `video` attachment carries next to its bytes, every part optional on the wire: the poster,
/// the length and the size as displayed (after rotation). Both models keep it on the file attachment
/// and copy it on forward.
nonisolated struct TaoVideoDetails: Hashable, Sendable {
    var poster: Data?
    var posterMIMEType = "image/jpeg"
    var durationMS: Int?
    var width: Int?
    var height: Int?

    /// The protocol asks for a few tens of KB; anything far past that is dropped rather than decoded.
    static let maxPosterBytes = 512 * 1024

    init(poster: Data? = nil, posterMIMEType: String = "image/jpeg", durationMS: Int? = nil, width: Int? = nil, height: Int? = nil) {
        self.poster = poster
        self.posterMIMEType = posterMIMEType
        self.durationMS = durationMS
        self.width = width
        self.height = height
    }

    /// The wire fields, checked one by one: a value out of range is left out instead of failing the
    /// message. Nil when nothing usable is left.
    init?(poster: TaoVideoPosterPayload?, durationMS: Int?, width: Int?, height: Int?) {
        let mimeType = poster?.mimeType?.lowercased() ?? "image/jpeg"
        let posterData = poster?.data.flatMap { encoded -> Data? in
            guard mimeType.hasPrefix("image/"), let data = try? Data(base64URL: encoded),
                  !data.isEmpty, data.count <= Self.maxPosterBytes else { return nil }
            return data
        }
        let duration = durationMS.flatMap { (0...86_400_000).contains($0) ? $0 : nil }
        let size: (Int, Int)? = {
            guard let width, let height, (1...16_384).contains(width), (1...16_384).contains(height) else { return nil }
            return (width, height)
        }()
        guard posterData != nil || duration != nil || size != nil else { return nil }
        self.init(poster: posterData, posterMIMEType: mimeType, durationMS: duration, width: size?.0, height: size?.1)
    }

    var posterPayload: TaoVideoPosterPayload? {
        poster.map { TaoVideoPosterPayload(mimeType: posterMIMEType, data: $0.base64URLString()) }
    }

    /// Width over height; 16:9 when the size is unknown (the protocol's dark tile).
    var aspectRatio: CGFloat {
        guard let width, let height, width > 0, height > 0 else { return 16.0 / 9.0 }
        return CGFloat(width) / CGFloat(height)
    }

    var durationText: String? {
        durationMS.map(Self.format(milliseconds:))
    }

    /// "0:12", "4:05", "1:02:03".
    static func format(milliseconds: Int) -> String {
        let total = max(0, Int((Double(milliseconds) / 1000).rounded()))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, seconds)
            : String(format: "%d:%02d", minutes, seconds)
    }
}

/// The composer's "Preparing video…" row while an outgoing video is converted (docs/client.md).
nonisolated struct TaoVideoPreparation: Equatable, Sendable {
    let id: UUID
    var filename: String
    var progress: Double
}

nonisolated enum TaoVideoError: LocalizedError {
    case notAVideo
    case exportFailed(String?)
    case avatarTooLarge

    var errorDescription: String? {
        switch self {
        case .notAVideo:
            return String(localized: "This file has no video in it.", comment: "Error when a picked movie has no video track")
        case .exportFailed(let reason):
            let base = String(localized: "The video could not be converted.", comment: "Error when a video export fails")
            return reason.map { "\(base) \($0)" } ?? base
        case .avatarTooLarge:
            return String(localized: "This video could not be made small enough for an avatar.", comment: "Error when an avatar video stays over 4 MiB")
        }
    }
}

// MARK: - Outgoing video (docs/protocol.md "Video attachments")

/// A video made ready to send: an MP4 (H.264 + AAC) of at most 1280 px on its longer side, with its
/// poster, length and displayed size.
nonisolated struct TaoPreparedVideo: Sendable {
    var data: Data
    var filename: String
    var details: TaoVideoDetails
}

nonisolated enum TaoVideoTranscoder {
    static let maxLongerSide: CGFloat = 1280
    static let posterMaxPixel = 320
    static let mimeType = "video/mp4"
    static let documentType = UTType.mpeg4Movie.identifier

    /// A movie by its type — what every staging door asks before reading a file into memory.
    static func isMovie(_ url: URL) -> Bool {
        let type = (try? url.resourceValues(forKeys: [.contentTypeKey]).contentType)
            ?? UTType(filenameExtension: url.pathExtension)
        return isMovie(type)
    }

    static func isMovie(_ type: UTType?) -> Bool {
        guard let type else { return false }
        return type.conforms(to: .movie) || type.conforms(to: .video)
    }

    /// Converts when the source is bigger than 1280 px or not H.264/AAC in MP4; otherwise sends it as
    /// it is. There is no size limit: a video bigger than one encrypted file goes in parts
    /// (docs/protocol.md "Big files in parts").
    static func prepare(_ source: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> TaoPreparedVideo {
        let movie = try await prepareFile(source, progress: progress)
        defer { if movie.url != source { try? FileManager.default.removeItem(at: movie.url) } }
        let data = movie.url == source ? try Data(contentsOf: source, options: .mappedIfSafe) : try Data(contentsOf: movie.url)
        return TaoPreparedVideo(data: data, filename: movie.filename, details: movie.details)
    }

    /// The same without reading the movie into memory: `url` is the source itself, or a temporary file
    /// that is the caller's to remove.
    static func prepareFile(
        _ source: URL, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> (url: URL, filename: String, details: TaoVideoDetails) {
        let asset = AVURLAsset(url: source)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw TaoVideoError.notAVideo }
        let (naturalSize, transform, formats) = try await track.load(.naturalSize, .preferredTransform, .formatDescriptions)
        let display = displaySize(naturalSize, transform)
        let longer = max(display.width, display.height)
        var audioIsAAC = true
        for audio in try await asset.loadTracks(withMediaType: .audio) {
            let audioFormats = try await audio.load(.formatDescriptions)
            if !audioFormats.allSatisfy({ CMFormatDescriptionGetMediaSubType($0) == kAudioFormatMPEG4AAC }) { audioIsAAC = false }
        }
        let isH264 = !formats.isEmpty && formats.allSatisfy { CMFormatDescriptionGetMediaSubType($0) == kCMVideoCodecType_H264 }
        let isMP4 = UTType(filenameExtension: source.pathExtension)?.conforms(to: .mpeg4Movie) == true
        let filename = mp4Filename(for: source)

        if isMP4, isH264, audioIsAAC, longer <= maxLongerSide {
            progress(1)
            return (source, filename, try await details(of: asset))
        }

        try Task.checkCancellation()
        let preset = longer > maxLongerSide ? AVAssetExportPreset1280x720 : AVAssetExportPresetHighestQuality
        let output = try await export(asset, preset: preset, progress: progress)
        do {
            return (output, filename, try await details(of: AVURLAsset(url: output)))
        } catch {
            try? FileManager.default.removeItem(at: output)
            throw error
        }
    }

    /// Poster, length and the displayed size of a finished movie.
    static func details(of asset: AVURLAsset) async throws -> TaoVideoDetails {
        let duration = try await asset.load(.duration)
        var width: Int?
        var height: Int?
        if let track = try await asset.loadTracks(withMediaType: .video).first {
            let (naturalSize, transform) = try await track.load(.naturalSize, .preferredTransform)
            let display = displaySize(naturalSize, transform)
            width = Int(display.width.rounded())
            height = Int(display.height.rounded())
        }
        let seconds = CMTimeGetSeconds(duration)
        return TaoVideoDetails(
            poster: try? await firstFrameJPEG(asset, maxPixel: posterMaxPixel),
            durationMS: seconds.isFinite ? Int((seconds * 1000).rounded()) : nil,
            width: width,
            height: height
        )
    }

    /// The first frame, upright, as a JPEG no larger than `maxPixel` on its longer side.
    static func firstFrameJPEG(_ asset: AVAsset, maxPixel: Int, quality: CGFloat = 0.7) async throws -> Data? {
        let image = try await firstFrame(asset, maxPixel: maxPixel)
        return jpeg(image, quality: quality)
    }

    static func firstFrame(_ asset: AVAsset, maxPixel: Int) async throws -> CGImage {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixel, height: maxPixel)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 10)
        return try await generator.image(at: .zero).image
    }

    static func jpeg(_ image: CGImage, quality: CGFloat) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    /// The size as the viewer sees it: the natural size turned by the track's preferred transform.
    static func displaySize(_ naturalSize: CGSize, _ transform: CGAffineTransform) -> CGSize {
        let rect = CGRect(origin: .zero, size: naturalSize).applying(transform)
        return CGSize(width: abs(rect.width), height: abs(rect.height))
    }

    static func export(
        _ asset: AVAsset,
        preset: String,
        videoComposition: AVVideoComposition? = nil,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        guard let session = AVAssetExportSession(asset: asset, presetName: preset) else {
            throw TaoVideoError.exportFailed(nil)
        }
        session.shouldOptimizeForNetworkUse = true
        if let videoComposition { session.videoComposition = videoComposition }
        let output = temporaryMovieURL()
        let observer = Task {
            for await state in session.states(updateInterval: 0.25) {
                if case .exporting(let fraction) = state { progress(fraction.fractionCompleted) }
            }
        }
        defer { observer.cancel() }
        do {
            try await session.export(to: output, as: .mp4)
        } catch is CancellationError {
            try? FileManager.default.removeItem(at: output)
            throw CancellationError()
        } catch {
            try? FileManager.default.removeItem(at: output)
            throw TaoVideoError.exportFailed(error.localizedDescription)
        }
        progress(1)
        return output
    }

    /// A fresh name straight in `tmp`: every conversion removes its own output once it is read.
    static func temporaryMovieURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("TaoSVideoExport-\(UUID().uuidString)")
            .appendingPathExtension("mp4")
    }

    static func fileSize(_ url: URL) -> Int? {
        (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
    }

    /// "IMG_0042.MOV" → "IMG_0042.mp4"; a nameless source becomes "video.mp4".
    static func mp4Filename(for source: URL) -> String {
        let base = source.deletingPathExtension().lastPathComponent
        return (base.isEmpty ? "video" : base) + ".mp4"
    }
}
