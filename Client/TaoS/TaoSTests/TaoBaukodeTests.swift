//
//  TaoBaukodeTests.swift
//  TaoSTests
//
//  The Swift port of Baukode against Baukode/shared, and what the clients do with a code that was read.
//

import AppKit
import CoreVideo
import Foundation
import Testing
@testable import TaoS

@Suite(.serialized)
@MainActor
struct TaoBaukodeTests {
    private static let shared = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Baukode/shared")

    private struct Vectors: Decodable {
        struct Layout: Decodable { let width: Int, height: Int, rows: [String], byte_cells: [[Int]] }
        struct Options: Decodable {
            let width: Int?, height: Int?, aspect: Double?, mark: UInt8?
            var fit: TaoBaukodeCodec.Fit {
                if let width, let height { return .exactly(TaoBaukodeSize(width: width, height: height)) }
                return aspect.map { .aspect($0) } ?? .square
            }
        }
        struct Figure: Decodable {
            let text: String, options: Options, kind: String, kind_number: Int, width: Int, height: Int
            let parity: Int, codeword: String, rows: [String]
        }
        struct Size: Decodable { let width: Int, height: Int }
        struct Refused: Decodable { let text: String, options: Options, code: String, needs: Size? }
        struct Expected: Decodable { let kind: String, text: String, mark: UInt8?, parity: Int, corrected_bytes: Int }
        struct Damaged: Decodable {
            let name: String, width: Int, height: Int, rows: [String], confidence: [String]?, expect: Expected?
        }
        struct Mark: Decodable { let origin: String, mark: UInt8 }
        let mask: String
        let sizes: [[Int]]
        let layouts: [Layout]
        let figures: [Figure]
        let refused: [Refused]
        let damaged: [Damaged]
        let marks: [Mark]
    }

    private static func vectors() throws -> Vectors {
        try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: shared.appendingPathComponent("baukode_vectors.json")))
    }

    private static func hex(_ bytes: [UInt8]) -> String { bytes.map { String(format: "%02x", $0) }.joined() }

    private static let referenceSigns: [Character] = Array("KBYRW")

    private static func rows(_ figure: TaoBaukodeFigure) -> [String] {
        let signs: [Character] = figure.cells.map { cell in
            switch cell {
            case .data(let value): Character(String(value, radix: 16))
            case .reference(let color): referenceSigns[Int(color)]
            }
        }
        return (0..<figure.size.height).map { String(signs[($0 * figure.size.width)..<(($0 + 1) * figure.size.width)]) }
    }

    /// As a reader gives them; what a reference cell reads as does not matter.
    private static func symbols(_ rows: [String]) -> [UInt8] {
        rows.joined().map { UInt8(String($0), radix: 16) ?? 0 }
    }

    // MARK: Vectors

    @Test func theSizesAndLayoutsAreTheReferences() throws {
        let vectors = try Self.vectors()
        #expect(Self.hex(TaoBaukodeCodec.mask) == vectors.mask)
        var count = 0
        for width in 5...26 {
            for height in 5...26 where TaoBaukodeCodec.format(width: width, height: height) != nil { count += 1 }
        }
        #expect(count == vectors.sizes.count)
        for row in vectors.sizes {
            let format = try #require(TaoBaukodeCodec.format(width: row[0], height: row[1]))
            #expect([format.width, format.height, format.references.count, format.total] + format.parities == row)
        }
        for layout in vectors.layouts {
            let format = try #require(TaoBaukodeCodec.format(width: layout.width, height: layout.height))
            var signs = [Character](repeating: ".", count: format.cellCount)
            for reference in format.references { signs[reference.cell] = Self.referenceSigns[Int(reference.color)] }
            if let spare = format.spare { signs[spare] = "o" }
            #expect(String(signs) == layout.rows.joined())
            #expect(format.bytes.map { [$0.high, $0.low] } == layout.byte_cells)
        }
    }

    @Test func theFiguresAreTheReferences() throws {
        for vector in try Self.vectors().figures {
            let figure = try TaoBaukode.encode(vector.text, mark: vector.options.mark ?? 0, fit: vector.options.fit)
            #expect(figure.size == TaoBaukodeSize(width: vector.width, height: vector.height))
            #expect(figure.kind.name == vector.kind && Int(figure.kind.rawValue) == vector.kind_number)
            #expect(figure.parity == vector.parity)
            #expect(Self.hex(figure.codeword) == vector.codeword)
            #expect(Self.rows(figure) == vector.rows)
            let format = try #require(TaoBaukodeCodec.format(width: vector.width, height: vector.height))
            let back = try #require(TaoBaukode.decode(symbols: Self.symbols(vector.rows), confidence: nil, format: format))
            #expect(back.content.text == vector.text && back.corrected == 0)
        }
    }

    @Test func whatDoesNotFitIsRefused() throws {
        for vector in try Self.vectors().refused {
            let needs = vector.needs.map { TaoBaukodeSize(width: $0.width, height: $0.height) }
            let expected = TaoBaukodeError(code: try #require(.init(rawValue: vector.code)), needs: needs)
            #expect(throws: expected) { try TaoBaukode.encode(vector.text, mark: vector.options.mark ?? 0, fit: vector.options.fit) }
        }
    }

    @Test func damagedGridsReadAsTheReferenceReadsThem() throws {
        let vectors = try Self.vectors()
        for vector in vectors.damaged {
            let format = try #require(TaoBaukodeCodec.format(width: vector.width, height: vector.height))
            let confidence = vector.confidence.map { $0.joined().map { Float($0.wholeNumberValue ?? 0) } }
            let got = TaoBaukode.decode(symbols: Self.symbols(vector.rows), confidence: confidence, format: format)
            #expect(got?.content.text == vector.expect?.text, "\(vector.name)")
            #expect(got?.content.kind.name == vector.expect?.kind, "\(vector.name)")
            #expect(got?.content.mark == vector.expect?.mark, "\(vector.name)")
            #expect(got?.parity == vector.expect?.parity, "\(vector.name)")
            #expect(got?.corrected == vector.expect?.corrected_bytes, "\(vector.name)")
        }
        for vector in vectors.marks { #expect(TaoBaukode.serverMark(vector.origin) == vector.mark) }
    }

    // MARK: Pictures

    private struct Picture: Decodable { let file: String, text: String?, kind: String?, mark: UInt8?, width: Int?, height: Int? }

    /// Every picture with a figure, and one without. The other pictures without one take 8 to 20 s each in
    /// an unoptimized build: they get a budget, which is what a camera frame has.
    @Test func thePicturesReadAsTheReferenceReadsThem() async throws {
        let folder = Self.shared.appendingPathComponent("baukode_pictures")
        let pictures = try JSONDecoder().decode([Picture].self, from: Data(contentsOf: folder.appendingPathComponent("expected.json")))
        #expect(pictures.count == 28)
        for picture in pictures {
            let data = try Data(contentsOf: folder.appendingPathComponent(picture.file))
            let image = try #require(NSBitmapImageRep(data: data)?.cgImage)
            let budget: Duration? = picture.text == nil && !picture.file.hasPrefix("30") ? .milliseconds(700) : nil
            let reading = Self.read(image, budget: budget)
            #expect(reading?.content.text == picture.text, "\(picture.file)")
            #expect(reading?.content.kind.name == picture.kind, "\(picture.file)")
            #expect(reading?.content.mark == picture.mark, "\(picture.file)")
            #expect(reading?.size.width == picture.width && reading?.size.height == picture.height, "\(picture.file)")
        }
    }

    private static func read(_ image: CGImage, budget: Duration?) -> TaoBaukodeReading? {
        let width = image.width, height = image.height, bytesPerRow = width * 4 + 32
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * height)
        return pixels.withUnsafeMutableBytes { buffer in
            let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: bytesPerRow,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            )
            context?.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return TaoBaukodeRecognizer.read(
                UnsafeRawBufferPointer(buffer), width: width, height: height, bytesPerRow: bytesPerRow, order: .rgba, budget: budget
            )
        }
    }

    @Test func whatIsDrawnReads() async throws {
        for vector in try Self.vectors().figures.prefix(12) {
            let figure = try TaoBaukode.encode(vector.text, mark: vector.options.mark ?? 0, fit: vector.options.fit)
            let image = try #require(TaoBaukodeGeometry.image(figure, pixels: 600))
            let png = try #require(TaoBaukodeGeometry.png(image))
            let code = try await TaoCodeReader.read(imageData: png)
            #expect(code.text == vector.text && code.isBaukode)
            #expect(code.serverMark == (figure.kind == .contact ? vector.options.mark ?? 0 : nil))
        }
    }

    @Test func aCameraFrameReads() throws {
        let text = "taos://contact-bundle/AAECAwQFBgcICQoL"
        let image = try #require(TaoBaukodeGeometry.image(TaoBaukode.encode(text, mark: 7), pixels: 400))
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, 1280, 720, kCVPixelFormatType_32BGRA, nil, &made)
        let frame = try #require(made)
        #expect(TaoCodeReader.baukode(inFrame: frame) == nil)
        CVPixelBufferLockBaseAddress(frame, [])
        let context = CGContext(
            data: CVPixelBufferGetBaseAddress(frame), width: 1280, height: 720, bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(frame), space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        )
        context?.setFillColor(CGColor(gray: 0.4, alpha: 1))
        context?.fill(CGRect(x: 0, y: 0, width: 1280, height: 720))
        context?.draw(image, in: CGRect(x: 430, y: 150, width: 400, height: 400))
        CVPixelBufferUnlockBaseAddress(frame, [])
        #expect(TaoCodeReader.baukode(inFrame: frame) == TaoScannedCode(text: text, isBaukode: true, serverMark: 7))
    }

    // MARK: Garbage

    @Test func garbageNeverTraps() {
        var seed: UInt64 = 7
        func next() -> UInt8 {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return UInt8(truncatingIfNeeded: seed >> 40)
        }
        for (width, height) in [(0, 0), (1, 1), (15, 400), (16, 16), (17, 90), (200, 130), (131, 64)] {
            let bytesPerRow = width * 4
            let noise = (0..<(bytesPerRow * height)).map { _ in next() }
            for fill in [noise, [UInt8](repeating: 0, count: noise.count), [UInt8](repeating: 255, count: noise.count)] {
                fill.withUnsafeBytes { buffer in
                    #expect(TaoBaukodeRecognizer.read(buffer, width: width, height: height, bytesPerRow: bytesPerRow, order: .bgra, budget: .milliseconds(300)) == nil)
                    // A size the buffer does not hold.
                    #expect(TaoBaukodeRecognizer.read(buffer, width: width, height: height + 1, bytesPerRow: bytesPerRow, order: .bgra, budget: nil) == nil)
                    #expect(TaoBaukodeRecognizer.read(buffer, width: Int.max, height: Int.max, bytesPerRow: Int.max, order: .bgra, budget: nil) == nil)
                    #expect(TaoBaukodeRecognizer.read(buffer, width: -4, height: -4, bytesPerRow: -16, order: .bgra, budget: nil) == nil)
                }
            }
        }
        for (width, height) in [(7, 7), (9, 9), (24, 7), (23, 23)] {
            guard let format = TaoBaukodeCodec.format(width: width, height: height) else { continue }
            for _ in 0..<20 {
                let symbols = (0..<format.cellCount).map { _ in next() }
                let confidence = (0..<format.cellCount).map { _ in Float(next()) }
                #expect(TaoBaukode.decode(symbols: symbols, confidence: confidence, format: format) == nil)
            }
            #expect(TaoBaukode.decode(symbols: [], confidence: nil, format: format) == nil)
            #expect(TaoBaukode.decode(symbols: [1], confidence: [.nan, 1], format: format) == nil)
            #expect(TaoBaukode.decode(
                symbols: [UInt8](repeating: 3, count: format.cellCount),
                confidence: [Float](repeating: .nan, count: format.cellCount), format: format
            ) == nil)
        }
    }

    // MARK: In the client

    @Test func aBaukodeOfAnythingElseIsRefused() throws {
        let link = "taos://contact-bundle/AAECAwQFBgcICQoL"
        guard case .contactBundle("AAECAwQFBgcICQoL") = try TaoScannedCode(text: link, isBaukode: true).payload() else {
            Issue.record("a contact link in a Baukode")
            return
        }
        for text in ["https://example.org/abc", "AAECAwQFBgcICQoL", "hello", "taos://", "taos://something/else"] {
            #expect(throws: (any Error).self, "\(text)") { try TaoScannedCode(text: text, isBaukode: true).payload() }
        }
        // A QR code of a bare code has always been a contact's.
        guard case .contactBundle("AAECAwQFBgcICQoL") = try TaoScannedCode(text: "AAECAwQFBgcICQoL").payload() else {
            Issue.record("a bare code in a QR code")
            return
        }
    }

    @Test func whatIsDrawnForAText() throws {
        guard case .baukode(let contact)? = TaoCodePicture("taos://contact-bundle/AAECAwQFBgcICQoL", server: "https://Chat.Example.org/") else {
            Issue.record("a contact's link is a Baukode")
            return
        }
        #expect(contact.size == TaoBaukodeSize(width: 9, height: 9))
        #expect(contact == (try TaoBaukode.encode("taos://contact-bundle/AAECAwQFBgcICQoL", mark: TaoBaukode.serverMark("https://chat.example.org"))))
        #expect(TaoCodePicture("") == nil)
        for text in ["taos://transfer-account?payload=abc", String(repeating: "Ж", count: 300)] {
            guard case .qrCode(text)? = TaoCodePicture(text) else {
                Issue.record("stays a QR code: \(text.prefix(30))")
                continue
            }
            #expect(TaoCodePicture(text)?.image != nil)
        }
    }

    @Test func anOldQRCodeStillReads() async throws {
        let text = "taos://contact-bundle/AAECAwQFBgcICQoL"
        let image = try #require(TaoCodePicture.qrCode(text).image)
        let png = try #require(TaoBaukodeGeometry.png(image))
        #expect(try await TaoCodeReader.read(imageData: png) == TaoScannedCode(text: text))
        let empty = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 200, pixelsHigh: 200, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        )?.representation(using: .png, properties: [:]))
        await #expect(throws: TaoScanError.noCode) { try await TaoCodeReader.read(imageData: empty) }
        await #expect(throws: (any Error).self) { try await TaoCodeReader.read(imageData: Data("no picture".utf8)) }
    }
}
