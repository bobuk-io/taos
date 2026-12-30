//
//  TaoCodeReader.swift
//  TaoS, TaoSiOS
//
//  A code from a camera frame or a picture: our Baukode, or a QR code, which older clients show and
//  every client reads for good (docs/protocol.md "Baukode"). What it says is untrusted text.
//

import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import ImageIO

/// The text of a code. It goes through `TaoQRCodePayload.parse`, as a pasted link does.
nonisolated struct TaoScannedCode: Equatable, Sendable {
    let text: String
    var isBaukode = false
    /// A contact's Baukode only: which server it is for, as `TaoBaukode.serverMark`.
    var serverMark: UInt8?

    /// `TaoQRCodePayload.parse`, which takes any text for a contact code: a Baukode with something else
    /// than a TaoS link in it is refused instead.
    func payload() throws -> TaoQRCodePayload {
        let payload = try TaoQRCodePayload.parse(text)
        guard isBaukode else { return payload }
        let link = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard link.lowercased().hasPrefix("taos://") else { throw TaoScanError.notTaoS }
        if case .contactBundle(let code) = payload, code == link { throw TaoScanError.notTaoS }
        return payload
    }
}

nonisolated enum TaoScanError: LocalizedError {
    case notTaoS
    case noCode
    case otherServer

    var errorDescription: String? {
        switch self {
        case .notTaoS: String(localized: "It is not a TaoS code.", comment: "Why a scanned code is unsupported; follows \"Unsupported code:\"")
        case .otherServer: String(localized: "This Baukode is from another server, and you have no account there.", comment: "baukode_other_server: a contact's Baukode whose server has none of this device's accounts")
        case .noCode: String(localized: "No code was found in that image.", comment: "The chosen image has no Baukode and no QR code")
        }
    }
}

nonisolated enum TaoCodeReader {
    // MARK: Pictures

    /// The longer side a picture is read at; photos are larger.
    private static let largestSide = 4096

    @concurrent
    static func read(imageData data: Data) async throws -> TaoScannedCode {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let picture = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: largestSide,
              ] as CFDictionary) else { throw TaoClientError.invalidImage }
        guard let code = baukode(in: picture) ?? qrCode(in: picture) else { throw TaoScanError.noCode }
        return code
    }

    /// The same for a file a picker gave.
    @concurrent
    static func read(imageAt url: URL) async throws -> TaoScannedCode {
        let isSecurityScoped = url.startAccessingSecurityScopedResource()
        defer { if isSecurityScoped { url.stopAccessingSecurityScopedResource() } }
        return try await read(imageData: Data(contentsOf: url))
    }

    static func baukode(in picture: CGImage) -> TaoScannedCode? {
        let width = picture.width, height = picture.height
        guard width > 0, height > 0, let space = CGColorSpace(name: CGColorSpace.sRGB), let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ), let data = context.data else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        // What is transparent is seen on white.
        context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        context.fill(bounds)
        context.draw(picture, in: bounds)
        let pixels = UnsafeRawBufferPointer(start: data, count: context.bytesPerRow * height)
        return withExtendedLifetime(context) {
            code(TaoBaukodeRecognizer.read(pixels, width: width, height: height, bytesPerRow: context.bytesPerRow, order: .bgra))
        }
    }

    private static func qrCode(in picture: CGImage) -> TaoScannedCode? {
        let detector = CIDetector(
            ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]
        )
        return detector?.features(in: CIImage(cgImage: picture))
            .lazy
            .compactMap { ($0 as? CIQRCodeFeature)?.messageString?.nilIfEmpty }
            .first
            .map { TaoScannedCode(text: $0) }
    }

    // MARK: Camera frames

    /// How long one frame may take: one that holds no figure takes the longest.
    private static let frameBudget: Duration = .milliseconds(150)

    /// `frame` is `kCVPixelFormatType_32BGRA`; anything else reads as nothing.
    static func baukode(inFrame frame: CVPixelBuffer) -> TaoScannedCode? {
        guard CVPixelBufferGetPixelFormatType(frame) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(frame, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(frame) else { return nil }
        let height = CVPixelBufferGetHeight(frame), bytesPerRow = CVPixelBufferGetBytesPerRow(frame)
        return code(TaoBaukodeRecognizer.read(
            UnsafeRawBufferPointer(start: base, count: bytesPerRow * height),
            width: CVPixelBufferGetWidth(frame), height: height, bytesPerRow: bytesPerRow, order: .bgra, budget: frameBudget
        ))
    }

    private static func code(_ reading: TaoBaukodeReading?) -> TaoScannedCode? {
        reading.map { TaoScannedCode(text: $0.content.text, isBaukode: true, serverMark: $0.content.mark) }
    }
}
