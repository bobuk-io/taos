//
//  TaoVideoTests.swift
//  TaoSTests
//
//  Video messages and video avatars (docs/protocol.md "Video attachments", "Video avatars"): the
//  optional wire fields of a `video` attachment through the real decoder, encoder and snapshot,
//  `avatar_video` on accounts, rosters, bundles and the IAM, the avatar crop, and the disk cache.
//
//  The AVFoundation half — converting a real movie and making a real avatar video — needs movie
//  files, which are not checked in. Point `TAO_VIDEO_FIXTURES` at a directory holding
//  `portrait-hevc.mov` (1920×1080 HEVC + AAC, rotated 90°, 12 s) and `small-h264.mp4` (640×360
//  H.264 + AAC, 3 s) to run it; `xcodebuild test` passes it as `TEST_RUNNER_TAO_VIDEO_FIXTURES`.
//

import AVFoundation
import CryptoKit
import Foundation
import Testing
@testable import TaoS

@MainActor
struct TaoVideoTests {
    private static let poster = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x01, 0x02, 0x03])
    private static let blob = TaoEncryptedFileReference(
        fileID: String(repeating: "0a", count: 16),
        key: Data(repeating: 7, count: 32).base64URLString(),
        sha256: String(repeating: "b", count: 64),
        sizeBytes: 7_340_032
    )
    private static let digest = String(repeating: "c", count: 64)

    private static func messageJSON(_ attachment: String) -> Data {
        Data(#"{"version":"v1","kind":"tao-silence-message","text":"","attachments":[\#(attachment)]}"#.utf8)
    }

    private static var blobJSON: String {
        #"{"file_id":"\#(blob.fileID)","key_b64":"\#(blob.key)","sha256":"\#(blob.sha256)","size_bytes":\#(blob.sizeBytes)}"#
    }

    // MARK: - The `video` attachment on the wire

    @Test func aVideoAttachmentDecodesItsPosterLengthAndSize() throws {
        let json = Self.messageJSON(#"""
        {"kind":"video","filename":"video.mp4","mime_type":"video/mp4","data":"","blob":\#(Self.blobJSON),
         "poster":{"mime_type":"image/jpeg","data":"\#(Self.poster.base64URLString())"},
         "duration_ms":12480,"width":1280,"height":720}
        """#)
        let file = try #require(try TaoClientModel.debugDecodedFile(json))
        #expect(file.isVideoMessage)
        #expect(file.blob?.fileID == Self.blob.fileID)
        #expect(file.video?.poster == Self.poster)
        #expect(file.video?.durationMS == 12_480)
        #expect(file.video?.width == 1280)
        #expect(file.video?.height == 720)
        #expect(file.video?.durationText == "0:12")
    }

    /// A video from a client that knows none of the new fields is still a video message: the
    /// receiver draws the dark 16:9 tile.
    @Test func aVideoWithoutTheNewFieldsIsStillAVideo() throws {
        let json = Self.messageJSON(#"{"kind":"video","filename":"clip.mov","mime_type":"video/quicktime","data":"AAEC"}"#)
        let file = try #require(try TaoClientModel.debugDecodedFile(json))
        #expect(file.isVideoMessage)
        #expect(file.video == nil)
        #expect(file.data == Data([0, 1, 2]))
        let tile = TaoVideoPosterTile.size(for: file.video, fitting: CGSize(width: 320, height: 280))
        #expect(tile == CGSize(width: 320, height: 180))
    }

    /// Out-of-range values are dropped one by one; none of them costs the message.
    @Test func badVideoFieldsAreDroppedNotFatal() throws {
        let json = Self.messageJSON(#"""
        {"kind":"video","filename":"video.mp4","mime_type":"video/mp4","data":"","blob":\#(Self.blobJSON),
         "poster":{"mime_type":"text/plain","data":"AAEC"},"duration_ms":-5,"width":0,"height":720}
        """#)
        let file = try #require(try TaoClientModel.debugDecodedFile(json))
        #expect(file.isVideoMessage)
        #expect(file.video == nil)

        let partial = TaoVideoDetails(poster: nil, durationMS: 3000, width: 1280, height: nil)
        #expect(partial?.durationMS == 3000)
        #expect(partial?.width == nil, "a size needs both sides")
        #expect(abs((partial?.aspectRatio ?? 0) - 16.0 / 9.0) < 0.0001)
    }

    @Test func aFileIsNeverAVideoMessage() throws {
        let json = Self.messageJSON(#"{"kind":"file","filename":"a.pdf","mime_type":"application/pdf","data":"AAEC","duration_ms":5}"#)
        let file = try #require(try TaoClientModel.debugDecodedFile(json))
        #expect(!file.isVideoMessage)
        #expect(file.video == nil)
    }

    /// What goes out: every optional field, `data` kept empty next to the blob, and the same values
    /// back through the decoder — which is also what a forwarded copy carries, being the same value.
    @Test func theWirePayloadCarriesEveryVideoField() throws {
        var file = TaoFileAttachment(
            kind: "video", filename: "video.mp4", mimeType: "video/mp4", documentType: "public.mpeg-4",
            data: Data(), video: TaoVideoDetails(poster: Self.poster, durationMS: 61_000, width: 720, height: 1280)
        )
        file.blob = Self.blob
        let plaintext = try TaoClientModel.debugPlaintext(file: file)
        let object = try #require(try JSONSerialization.jsonObject(with: plaintext) as? [String: Any])
        let attachment = try #require((object["attachments"] as? [[String: Any]])?.first)
        #expect(attachment["kind"] as? String == "video")
        #expect(attachment["data"] as? String == "")
        #expect(attachment["duration_ms"] as? Int == 61_000)
        #expect(attachment["width"] as? Int == 720)
        #expect(attachment["height"] as? Int == 1280)
        let poster = try #require(attachment["poster"] as? [String: Any])
        #expect(poster["mime_type"] as? String == "image/jpeg")
        #expect(poster["data"] as? String == Self.poster.base64URLString())

        let decoded = try #require(try TaoClientModel.debugDecodedFile(plaintext))
        #expect(decoded == file)
        #expect(decoded.video?.durationText == "1:01")
    }

    // MARK: - Snapshot

    @Test func theSnapshotKeepsTheVideoFields() throws {
        let file = TaoFileAttachment(
            kind: "video", filename: "video.mp4", mimeType: "video/mp4", data: Data([9, 8, 7]),
            video: TaoVideoDetails(poster: Self.poster, durationMS: 4_200, width: 640, height: 360)
        )
        let restored = try #require(try TaoClientModel.debugSnapshotRoundTrip(file: file))
        #expect(restored.video == file.video)
        #expect(restored.data == file.data)
    }

    /// A row an older build wrote has none of the new keys and must still decode (spec §7.1 rule 2).
    @Test func anOlderSnapshotRowStillDecodes() throws {
        let row = Data(#"""
        {"id":"4C9B1F02-0009-4E11-9A55-0A11A0DE3009","contact_id":"mom","text":"","is_outgoing":true,
         "timestamp":780000000.0,
         "file":{"kind":"video","filename":"clip.mov","mime_type":"video/quicktime","data":"AAEC"}}
        """#.utf8)
        let file = try #require(try TaoClientModel.debugDecodeSnapshotFile(row))
        #expect(file.isVideoMessage)
        #expect(file.video == nil)
    }

    // MARK: - `avatar_video`

    @Test func accountsRostersAndBundlesCarryAvatarVideo() throws {
        let video = #""avatar_video":{"mime_type":"video/mp4","sha256":"\#(Self.digest)","size_bytes":812345}"#
        let keys = #""signing_public_key":"s","encryption_public_key":"e""#
        let account = try JSONDecoder().decode(AccountPublicPayload.self, from: Data(
            #"{"account_id":"a",\#(keys),"active_device_ids":[],\#(video)}"#.utf8))
        #expect(account.avatarVideo?.sha256 == Self.digest)
        #expect(account.avatarVideo?.sizeBytes == 812_345)
        #expect(account.avatarVideo?.isValid == true)

        let roster = try JSONDecoder().decode(RosterContactPayload.self, from: Data(
            #"{"account_id":"a",\#(keys),"active_device_ids":[],"kind":"person","created_at":1,"updated_at":2,\#(video)}"#.utf8))
        #expect(roster.avatarVideo?.sha256 == Self.digest)

        let bundle = try JSONDecoder().decode(ContactBundleAccountPayload.self, from: Data(
            #"{"account_id":"a",\#(keys),\#(video)}"#.utf8))
        #expect(bundle.avatarVideo?.mimeType == "video/mp4")

        let older = try JSONDecoder().decode(AccountPublicPayload.self, from: Data(
            #"{"account_id":"a",\#(keys),"active_device_ids":[]}"#.utf8))
        #expect(older.avatarVideo == nil, "a broker without video avatars sends no field")
    }

    @Test func avatarVideoReferencesAreChecked() {
        let good = TaoAvatarVideoReference(mimeType: "video/mp4", sha256: Self.digest, sizeBytes: 1024)
        #expect(good.validated == good)
        #expect(TaoAvatarVideoReference(mimeType: "video/quicktime", sha256: Self.digest, sizeBytes: 1024).validated == nil)
        #expect(TaoAvatarVideoReference(mimeType: "video/mp4", sha256: String(repeating: "C", count: 64), sizeBytes: 1024).validated == nil)
        #expect(TaoAvatarVideoReference(mimeType: "video/mp4", sha256: "abc", sizeBytes: 1024).validated == nil)
        #expect(TaoAvatarVideoReference(mimeType: "video/mp4", sha256: Self.digest, sizeBytes: 0).validated == nil)
        #expect(TaoAvatarVideoReference(mimeType: "video/mp4", sha256: Self.digest, sizeBytes: 4 * 1024 * 1024 + 1).validated == nil)
    }

    /// The IAM names a video only next to the still it belongs to, and the receiver reads it back.
    @Test func theIAMCarriesAvatarVideoOnlyWithItsStill() throws {
        let reference = TaoAvatarVideoReference(mimeType: "video/mp4", sha256: Self.digest, sizeBytes: 2048)
        let still = TaoImageAttachment(filename: "avatar.jpg", mimeType: "image/jpeg", data: Self.poster)

        let alone = try TaoClientModel.debugIAMPlaintext(avatar: nil, avatarVideo: reference)
        let aloneObject = try #require(try JSONSerialization.jsonObject(with: alone) as? [String: Any])
        #expect(aloneObject["avatar_video"] == nil)

        let both = try TaoClientModel.debugIAMPlaintext(avatar: still, avatarVideo: reference)
        let object = try #require(try JSONSerialization.jsonObject(with: both) as? [String: Any])
        let video = try #require(object["avatar_video"] as? [String: Any])
        #expect(video["sha256"] as? String == Self.digest)
        #expect(video["size_bytes"] as? Int == 2048)
        #expect(video["data"] == nil, "bytes never travel in the IAM")
        #expect(try TaoClientModel.debugIAMAvatarVideo(both) == reference)
    }

    // MARK: - Geometry

    @Test func theDisplaySizeTurnsWithTheTransform() {
        let natural = CGSize(width: 1920, height: 1080)
        let quarterTurn = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 1080, ty: 0)
        #expect(TaoVideoTranscoder.displaySize(natural, quarterTurn) == CGSize(width: 1080, height: 1920))
        #expect(TaoVideoTranscoder.displaySize(natural, .identity) == natural)
    }

    /// The avatar crop takes the centre square of the upright picture and scales it to 480.
    @Test func theAvatarCropCentresTheSquare() {
        let landscape = CGRect(x: 0, y: 0, width: 1440, height: 1080)
            .applying(TaoAvatarVideoMaker.cropTransform(naturalSize: CGSize(width: 1440, height: 1080),
                                                        preferredTransform: .identity))
        #expect(abs(landscape.height - 480) < 0.001)
        #expect(abs(landscape.midX - 240) < 0.001)
        #expect(abs(landscape.minY) < 0.001)

        let quarterTurn = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 1080, ty: 0)
        let portrait = CGRect(x: 0, y: 0, width: 1920, height: 1080)
            .applying(TaoAvatarVideoMaker.cropTransform(naturalSize: CGSize(width: 1920, height: 1080),
                                                        preferredTransform: quarterTurn))
        #expect(abs(portrait.width - 480) < 0.001)
        #expect(abs(portrait.minX) < 0.001)
        #expect(abs(portrait.midY - 240) < 0.001)
    }

    @Test func lengthsReadLikeAPlayer() {
        #expect(TaoVideoDetails.format(milliseconds: 0) == "0:00")
        #expect(TaoVideoDetails.format(milliseconds: 12_480) == "0:12")
        #expect(TaoVideoDetails.format(milliseconds: 245_000) == "4:05")
        #expect(TaoVideoDetails.format(milliseconds: 3_723_000) == "1:02:03")
    }

    @Test func thePosterTileFitsTheBox() {
        let box = CGSize(width: 320, height: 280)
        #expect(TaoVideoPosterTile.size(for: TaoVideoDetails(width: 1280, height: 720), fitting: box) == CGSize(width: 320, height: 180))
        let portrait = TaoVideoPosterTile.size(for: TaoVideoDetails(width: 720, height: 1280), fitting: box)
        #expect(portrait.height == 280)
        #expect(portrait.width == 158)
    }

    // MARK: - Tap to play (small avatars)

    @Test func onlyOneSmallAvatarPlaysAtATime() {
        let mom = URL(fileURLWithPath: "/tmp/mom.mp4")
        let dad = URL(fileURLWithPath: "/tmp/dad.mp4")
        var state = TaoAvatarPreviewState()
        let fetchesMom = state.tap("chats-mom", cachedURL: mom)
        #expect(!fetchesMom, "a cached file needs no fetch")
        #expect(state.playingURL("chats-mom") == mom)

        let fetchesDad = state.tap("chats-dad", cachedURL: dad)
        #expect(!fetchesDad)
        #expect(state.playingURL("chats-dad") == dad)
        #expect(state.playingURL("chats-mom") == nil, "starting another stops the previous")

        // The same contact in another list is another avatar.
        let fetchesDirectoryDad = state.tap("directory-dad", cachedURL: dad)
        #expect(!fetchesDirectoryDad)
        #expect(state.playingURL("chats-dad") == nil)
    }

    @Test func aSecondTapTheEndOrLeavingBringsTheStillBack() {
        let url = URL(fileURLWithPath: "/tmp/mom.mp4")
        var state = TaoAvatarPreviewState()
        _ = state.tap("chats-mom", cachedURL: url)
        _ = state.tap("chats-mom", cachedURL: url)
        #expect(state.phase == .idle, "a second tap while it plays stops it")

        _ = state.tap("chats-mom", cachedURL: url)
        state.stop("chats-dad")
        #expect(state.playingURL("chats-mom") == url, "another avatar's end changes nothing")
        state.stop("chats-mom")
        #expect(state.phase == .idle, "played to its end, or scrolled away")
    }

    /// A file that is not on disk is fetched first and plays only if its avatar is still the one
    /// asked for when it arrives.
    @Test func aFetchedVideoPlaysOnlyIfItsAvatarIsStillWanted() {
        let url = URL(fileURLWithPath: "/tmp/mom.mp4")
        var state = TaoAvatarPreviewState()
        let fetches = state.tap("chats-mom", cachedURL: nil)
        #expect(fetches, "no file yet: fetch")
        #expect(state.isFetching("chats-mom"))
        state.fetched("chats-mom", url: url)
        #expect(state.playingURL("chats-mom") == url)

        var gone = TaoAvatarPreviewState()
        _ = gone.tap("chats-mom", cachedURL: nil)
        gone.stop("chats-mom")
        gone.fetched("chats-mom", url: url)
        #expect(gone.phase == .idle, "the row went away before the file came")

        var replaced = TaoAvatarPreviewState()
        _ = replaced.tap("chats-mom", cachedURL: nil)
        _ = replaced.tap("chats-dad", cachedURL: URL(fileURLWithPath: "/tmp/dad.mp4"))
        replaced.fetched("chats-mom", url: url)
        #expect(replaced.playingURL("chats-mom") == nil, "a later tap won")

        var failed = TaoAvatarPreviewState()
        _ = failed.tap("chats-mom", cachedURL: nil)
        failed.fetched("chats-mom", url: nil)
        #expect(failed.phase == .idle, "a failed fetch leaves the still")
    }

    // MARK: - Cache

    @Test func theCacheKeepsFilesByDigestAndDropsTheUnreferenced() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = TaoAvatarVideoCache(root: root)
        let bytes = Data("not really a movie".utf8)
        let reference = try cache.store(bytes)
        #expect(reference.sha256 == SHA256.hash(data: bytes).hexString)
        #expect(cache.data(for: reference) == bytes)

        cache.prune(keeping: [])
        #expect(cache.cachedFileURL(for: reference) != nil, "a file written in the last hour stays")
        cache.prune(keeping: [reference.sha256], now: Date().addingTimeInterval(7200))
        #expect(cache.cachedFileURL(for: reference) != nil, "a referenced file stays")
        cache.prune(keeping: [], now: Date().addingTimeInterval(7200))
        #expect(cache.cachedFileURL(for: reference) == nil)
    }

    // MARK: - AVFoundation (needs `TAO_VIDEO_FIXTURES`)

    nonisolated private static var fixtures: URL? {
        ProcessInfo.processInfo.environment["TAO_VIDEO_FIXTURES"].map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    private static func write(_ data: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("mp4")
        try data.write(to: url)
        return url
    }

    @Test(.enabled(if: TaoVideoTests.fixtures != nil))
    func aPortraitHEVCMovieBecomesAnH264MP4Within1280() async throws {
        let source = try #require(Self.fixtures).appendingPathComponent("portrait-hevc.mov")
        let prepared = try await TaoVideoTranscoder.prepare(source) { _ in }
        let url = try Self.write(prepared.data)
        defer { try? FileManager.default.removeItem(at: url) }

        let asset = AVURLAsset(url: url)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let (naturalSize, transform, formats) = try await track.load(.naturalSize, .preferredTransform, .formatDescriptions)
        #expect(formats.allSatisfy { CMFormatDescriptionGetMediaSubType($0) == kCMVideoCodecType_H264 })
        let display = TaoVideoTranscoder.displaySize(naturalSize, transform)
        #expect(max(display.width, display.height) <= 1280)
        #expect(display.height > display.width, "still portrait")
        let audio = try await asset.loadTracks(withMediaType: .audio)
        #expect(audio.count == 1, "the sound stays")

        #expect(prepared.filename == "portrait-hevc.mp4")
        #expect(prepared.details.width == Int(display.width.rounded()))
        #expect(prepared.details.height == Int(display.height.rounded()))
        #expect(abs((prepared.details.durationMS ?? 0) - 12_000) < 200)
        let poster = try #require(prepared.details.poster)
        let image = try #require(TaoVideoPosterImage.image(poster, maxPixel: 4096))
        #expect(max(image.width, image.height) <= 320)
        #expect(image.height > image.width, "the poster is upright")
    }

    @Test(.enabled(if: TaoVideoTests.fixtures != nil))
    func aSmallH264MP4GoesAsItIs() async throws {
        let source = try #require(Self.fixtures).appendingPathComponent("small-h264.mp4")
        let prepared = try await TaoVideoTranscoder.prepare(source) { _ in }
        #expect(prepared.data == (try Data(contentsOf: source)))
        #expect(prepared.details.width == 640)
        #expect(prepared.details.height == 360)
        #expect(prepared.details.poster != nil)
    }

    @Test(.enabled(if: TaoVideoTests.fixtures != nil))
    func anAvatarVideoIsASilentSquareOfTenSecondsAtMost() async throws {
        let source = try #require(Self.fixtures).appendingPathComponent("portrait-hevc.mov")
        let made = try await TaoAvatarVideoMaker.make(from: source)
        #expect(made.video.count <= TaoAvatarVideoReference.maxBytes)
        #expect(made.reference.isValid)
        let url = try Self.write(made.video)
        defer { try? FileManager.default.removeItem(at: url) }

        let asset = AVURLAsset(url: url)
        #expect(try await asset.loadTracks(withMediaType: .audio).isEmpty, "no audio track")
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let (naturalSize, transform, formats) = try await track.load(.naturalSize, .preferredTransform, .formatDescriptions)
        #expect(TaoVideoTranscoder.displaySize(naturalSize, transform) == CGSize(width: 480, height: 480))
        #expect(formats.allSatisfy { CMFormatDescriptionGetMediaSubType($0) == kCMVideoCodecType_H264 })
        #expect(CMTimeGetSeconds(try await asset.load(.duration)) <= 10.1)

        let still = try #require(TaoVideoPosterImage.image(made.still, maxPixel: 4096))
        #expect(still.width == still.height, "the still is the same square")
    }
}
