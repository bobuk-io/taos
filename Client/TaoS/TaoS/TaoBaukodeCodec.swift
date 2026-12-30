//
//  TaoBaukodeCodec.swift
//  TaoS, TaoSiOS
//
//  Baukode, our camera-readable code of squares, circles and triangles: a kind and some bytes to the
//  cells of a figure and back. A port of Baukode/src/codec.js; Baukode/README.md has the format, and
//  Baukode/shared is what every port must agree with.
//

import CryptoKit
import Foundation

/// Why there is no figure. `needs` is a size that would do.
nonisolated struct TaoBaukodeError: Error, Equatable {
    enum Code: String, Sendable {
        case empty
        case badText = "bad-text"
        case badSize = "bad-size"
        case tooSmall = "too-small"
        case tooLong = "too-long"
    }

    let code: Code
    var needs: TaoBaukodeSize?
}

/// Cells of the grid, without the frame and the field.
nonisolated struct TaoBaukodeSize: Equatable, Sendable {
    let width: Int
    let height: Int
}

nonisolated enum TaoBaukodeCell: Equatable, Sendable {
    /// `color * 4 + shape`.
    case data(UInt8)
    /// A full square with a dot, in one of the four colors or in cream.
    case reference(UInt8)
}

nonisolated struct TaoBaukodeFigure: Equatable, Sendable {
    let size: TaoBaukodeSize
    let kind: TaoBaukodeKind
    let parity: Int
    let codeword: [UInt8]
    /// In reading order.
    let cells: [TaoBaukodeCell]
}

/// The layout of one size.
nonisolated struct TaoBaukodeFormat: Sendable {
    let size: TaoBaukodeSize
    /// By cell number.
    let references: [(cell: Int, color: UInt8)]
    /// The two cells of every byte of the codeword, the high four bits first.
    let bytes: [(high: Int, low: Int)]
    /// The cell that is left over, or nil.
    let spare: Int?
    /// Parity bytes for each of `TaoBaukodeCodec.levels`.
    let parities: [Int]

    var width: Int { size.width }
    var height: Int { size.height }
    var cellCount: Int { size.width * size.height }
    var total: Int { bytes.count }

    func capacity(level: Int = 0) -> Int { total - parities[level] - TaoBaukodeCodec.headBytes }
}

nonisolated enum TaoBaukodeCodec {
    enum Fit: Equatable, Sendable {
        case square
        /// The smallest of about this width / height.
        case aspect(Double)
        case exactly(TaoBaukodeSize)
    }

    static let version: UInt8 = 1
    static let cream: UInt8 = 4
    static let sides = 7...24
    static let maxBytes = 255
    static let checkBytes = 6
    static let headBytes = 7
    /// Parity bytes that erasures never use up: with none left every input is a codeword.
    static let reservedParity = 2
    /// Shares of the codeword that may be parity, in 48ths. A size chosen here has at least `levels[autoLevel]`
    /// unless the content is too long for that.
    static let levels = [12, 16, 21, 27]
    static let autoLevel = 2
    /// A red circle, in the cell that is left over.
    static let filler: UInt8 = 13

    // MARK: Sizes and layout

    private static let formats: [TaoBaukodeFormat?] = {
        var all: [TaoBaukodeFormat?] = []
        for width in sides {
            for height in sides { all.append(makeFormat(TaoBaukodeSize(width: width, height: height))) }
        }
        return all
    }()

    static func format(width: Int, height: Int) -> TaoBaukodeFormat? {
        guard sides.contains(width), sides.contains(height) else { return nil }
        return formats[(width - sides.lowerBound) * sides.count + height - sides.lowerBound]
    }

    private static func makeFormat(_ size: TaoBaukodeSize) -> TaoBaukodeFormat? {
        let references = referenceCells(size)
        var taken = [Bool](repeating: false, count: size.width * size.height)
        for reference in references { taken[reference.cell] = true }
        // A walk along the rows, every other one from right to left.
        var path: [Int] = []
        for row in 0..<size.height {
            for step in 0..<size.width {
                let column = row % 2 == 1 ? size.width - 1 - step : step
                let cell = row * size.width + column
                if !taken[cell] { path.append(cell) }
            }
        }
        let total = path.count / 2
        guard total <= maxBytes else { return nil }
        return TaoBaukodeFormat(
            size: size,
            references: references,
            bytes: (0..<total).map { (high: path[2 * $0], low: path[2 * $0 + 1]) },
            spare: path.count % 2 == 1 ? path.last : nil,
            parities: levels.map { 2 * ((total * $0 + 95) / 96) }
        )
    }

    /// The corners, the middle, and one for each block of about six cells, moved a step to the middle.
    private static func referenceCells(_ size: TaoBaukodeSize) -> [(cell: Int, color: UInt8)] {
        let (width, height) = (size.width, size.height)
        var found: [(cell: Int, color: UInt8)] = [
            (0, 0), (width - 1, 3), (height * width - 1, 1), ((height - 1) * width, 2),
        ]
        let middleRow = height / 2, middleColumn = width / 2
        found.append((middleRow * width + middleColumn, cream))
        let down = max(2, (height + 3) / 6), across = max(2, (width + 3) / 6)
        var color: UInt8 = 1
        for i in 0..<down {
            for j in 0..<across {
                var row = (2 * i + 1) * height / (2 * down)
                var column = (2 * j + 1) * width / (2 * across)
                if (i + j) % 2 == 1 { row += (down - 1 - 2 * i).signum() } else { column += (across - 1 - 2 * j).signum() }
                if abs(row - middleRow) <= 1, abs(column - middleColumn) <= 1 { continue }
                found.append((row * width + column, color))
                color = (color + 1) % 4
            }
        }
        return found.sorted { $0.cell < $1.cell }
    }

    /// The sizes of about one proportion, from the smallest.
    private static func formats(aspect: Double) -> [TaoBaukodeFormat] {
        let ratio = aspect >= 1 ? aspect : 1 / aspect
        guard ratio.isFinite, ratio > 0, ratio < 100 else { return [] }
        return sides.compactMap { side in
            let other = Int((Double(side) * ratio + 0.5).rounded(.down))
            return aspect >= 1 ? format(width: other, height: side) : format(width: side, height: other)
        }
    }

    private static func smallest(_ count: Int, aspect: Double) -> TaoBaukodeFormat? {
        let list = formats(aspect: aspect)
        if let good = list.first(where: { $0.capacity(level: autoLevel) >= count }) { return good }
        guard let last = list.last, last.capacity() >= count else { return nil }
        return last
    }

    private static func choose(_ count: Int, _ fit: Fit) throws -> TaoBaukodeFormat {
        guard case .exactly(let size) = fit else {
            var aspect: Double = 1
            if case .aspect(let wanted) = fit { aspect = wanted }
            guard aspect > 0, !formats(aspect: aspect).isEmpty else { throw TaoBaukodeError(code: .badSize) }
            if let format = smallest(count, aspect: aspect) { return format }
            throw TaoBaukodeError(code: .tooLong, needs: smallest(count, aspect: 1)?.size)
        }
        guard let format = format(width: size.width, height: size.height) else { throw TaoBaukodeError(code: .badSize) }
        if format.capacity() >= count { return format }
        let ratio = Double(size.width) / Double(size.height)
        guard let next = smallest(count, aspect: ratio) ?? smallest(count, aspect: 1) else {
            throw TaoBaukodeError(code: .tooLong)
        }
        throw TaoBaukodeError(code: .tooSmall, needs: next.size)
    }

    // MARK: Writing

    static func encode(kind: TaoBaukodeKind, bytes: [UInt8], fit: Fit) throws -> TaoBaukodeFigure {
        let format = try choose(bytes.count, fit)
        let parity = format.parities.last { format.total - $0 - headBytes >= bytes.count } ?? format.parities[0]
        let end = format.total - parity - checkBytes
        var message = [UInt8](repeating: 0, count: end)
        message[0] = version << 4 | kind.rawValue
        message.replaceSubrange(1..<(1 + bytes.count), with: bytes)
        message += check(message)
        let word = TaoBaukodeReedSolomon.encode(message, parity: parity)
        return TaoBaukodeFigure(size: format.size, kind: kind, parity: parity, codeword: word, cells: cells(word, format))
    }

    private static func cells(_ word: [UInt8], _ format: TaoBaukodeFormat) -> [TaoBaukodeCell] {
        var cells = [TaoBaukodeCell](repeating: .data(filler), count: format.cellCount)
        for reference in format.references { cells[reference.cell] = .reference(reference.color) }
        for (index, pair) in format.bytes.enumerated() {
            let value = word[index] ^ mask[index]
            cells[pair.high] = .data(value >> 4)
            cells[pair.low] = .data(value & 15)
        }
        return cells
    }

    private static func check(_ head: [UInt8]) -> [UInt8] {
        var hash = SHA256()
        hash.update(data: Array("baukode/1:".utf8))
        hash.update(data: head)
        return Array(hash.finalize().prefix(checkBytes))
    }

    /// Fixed whitening, so that no content looks empty.
    static let mask: [UInt8] = {
        let blocks = (0..<8).flatMap { Array(SHA256.hash(data: Array("baukode/mask\($0)".utf8))) }
        return Array(blocks.prefix(maxBytes))
    }()

    // MARK: Reading

    struct Decoded<Content> {
        let content: Content
        let parity: Int
        /// Bytes of the codeword that had been read wrong.
        let corrected: Int
    }

    /// `symbols` and `confidence` are per cell; the reference cells and the spare one are ignored.
    /// Without a confidence only errors are corrected. `accept` says what the content, with the zeros
    /// behind it, means, or nil to refuse it. Growing numbers of erasures, the least sure bytes first,
    /// with every share of parity; the first that passes the check and `accept` is taken.
    static func decode<Content>(
        symbols: [UInt8],
        confidence: [Float]?,
        format: TaoBaukodeFormat,
        accept: (UInt8, [UInt8]) -> Content?
    ) -> Decoded<Content>? {
        guard symbols.count == format.cellCount, confidence.map({ $0.count == symbols.count }) ?? true else { return nil }
        let total = format.total
        var word = [UInt8](repeating: 0, count: total)
        for (index, pair) in format.bytes.enumerated() {
            word[index] = ((symbols[pair.high] & 15) << 4 | (symbols[pair.low] & 15)) ^ mask[index]
        }
        var order: [Int] = []
        if let confidence {
            let sure: [Float] = format.bytes.map { min(confidence[$0.high], confidence[$0.low]) }
            order = (0..<total).sorted { sure[$0] < sure[$1] || (sure[$0] == sure[$1] && $0 < $1) }
        }
        // The roots of a smaller parity are roots of a larger one: one row of syndromes serves all.
        let syndromes = TaoBaukodeReedSolomon.syndromes(word, parity: format.parities[levels.count - 1])
        var round = 0
        while true {
            var isMore = false
            for parity in format.parities {
                let step = max(2, 2 * (parity / 16))
                let most = confidence == nil ? 0 : parity - reservedParity
                if round > 0, (round - 1) * step >= most { continue }
                isMore = true
                let erased = order.prefix(min(most, round * step))
                guard let fixed = TaoBaukodeReedSolomon.decode(word, parity: parity, erased: Array(erased), syndromes: syndromes),
                      let content = open(Array(fixed.prefix(total - parity)), accept) else { continue }
                var corrected = 0
                for index in 0..<total where fixed[index] != word[index] { corrected += 1 }
                return Decoded(content: content, parity: parity, corrected: corrected)
            }
            if !isMore { return nil }
            round += 1
        }
    }

    private static func open<Content>(_ message: [UInt8], _ accept: (UInt8, [UInt8]) -> Content?) -> Content? {
        let end = message.count - checkBytes
        guard end >= 1, message[0] >> 4 == version, Array(message[end...]) == check(Array(message[..<end])) else { return nil }
        return accept(message[0] & 15, Array(message[1..<end]))
    }
}

/// Reed–Solomon over GF(256), polynomial 0x11d, generator roots 2^0…2^(parity-1), byte 0 the highest power.
nonisolated enum TaoBaukodeReedSolomon {
    /// `exp` is twice as long as the group, so that a sum of two logarithms needs no remainder.
    private static let tables: (exp: [UInt8], log: [Int]) = {
        var exp = [UInt8](repeating: 0, count: 512)
        var log = [Int](repeating: 0, count: 256)
        var x = 1
        for i in 0..<255 {
            exp[i] = UInt8(x)
            exp[i + 255] = UInt8(x)
            log[x] = i
            x <<= 1
            if x & 0x100 != 0 { x ^= 0x11d }
        }
        return (exp, log)
    }()

    private struct Field {
        let exp: UnsafeBufferPointer<UInt8>
        let log: UnsafeBufferPointer<Int>

        @inline(__always) func multiply(_ a: UInt8, _ b: UInt8) -> UInt8 {
            if a == 0 || b == 0 { return 0 }
            return exp[log[Int(a)] &+ log[Int(b)]]
        }

        @inline(__always) func inverse(_ a: UInt8) -> UInt8 { exp[255 &- log[Int(a)]] }
    }

    private static func withField<Result>(_ body: (Field) -> Result) -> Result {
        tables.exp.withUnsafeBufferPointer { exp in
            tables.log.withUnsafeBufferPointer { log in body(Field(exp: exp, log: log)) }
        }
    }

    static func encode(_ message: [UInt8], parity: Int) -> [UInt8] {
        withField { field in
            // The generator, highest power first.
            var generator: [UInt8] = [1]
            for i in 0..<parity {
                var next = [UInt8](repeating: 0, count: generator.count + 1)
                for j in generator.indices {
                    next[j] ^= generator[j]
                    next[j + 1] ^= field.multiply(generator[j], field.exp[i])
                }
                generator = next
            }
            var out = message + [UInt8](repeating: 0, count: parity)
            for i in message.indices {
                let factor = out[i]
                if factor == 0 { continue }
                for j in 1..<generator.count { out[i + j] ^= field.multiply(generator[j], factor) }
            }
            out.replaceSubrange(message.indices, with: message)
            return out
        }
    }

    static func syndromes(_ word: [UInt8], parity: Int) -> [UInt8] {
        withField { field in
            (0..<parity).map { i in
                let root = field.exp[i]
                return word.withUnsafeBufferPointer { word in
                    var sum: UInt8 = 0
                    var j = 0
                    while j < word.count {
                        sum = field.multiply(sum, root) ^ word[j]
                        j &+= 1
                    }
                    return sum
                }
            }
        }
    }

    /// Corrects errors and erasures as long as 2 * errors + erasures <= parity; nil when it cannot.
    /// `syndromes` may be longer than `parity`.
    static func decode(_ received: [UInt8], parity: Int, erased: [Int], syndromes: [UInt8]) -> [UInt8]? {
        let count = received.count
        guard count <= 255, parity <= count, erased.count <= parity, syndromes.count >= parity,
              erased.allSatisfy({ (0..<count).contains($0) }) else { return nil }
        if syndromes.prefix(parity).allSatisfy({ $0 == 0 }) { return received }
        return withField { field in
            guard let (locator, degree) = locator(field, parity: parity, count: count, erased: erased, syndromes: syndromes) else { return nil }
            var omega = [UInt8](repeating: 0, count: parity)
            for i in 0..<parity {
                for j in 0...min(i, degree) { omega[i] ^= field.multiply(locator[j], syndromes[i - j]) }
            }
            var word = received
            var roots = 0
            for position in 0..<count {
                let power = (count - 1 - position) % 255
                let xi = field.exp[(255 - power) % 255]
                var value: UInt8 = 0
                var j = degree
                while j >= 0 {
                    value = field.multiply(value, xi) ^ locator[j]
                    j &-= 1
                }
                if value != 0 { continue }
                roots += 1
                // Forney, the first root being 2^0.
                var numerator: UInt8 = 0
                for j in stride(from: parity - 1, through: 0, by: -1) { numerator = field.multiply(numerator, xi) ^ omega[j] }
                var denominator: UInt8 = 0
                var step: UInt8 = 1
                let square = field.multiply(xi, xi)
                for j in stride(from: 1, through: degree, by: 2) {
                    denominator ^= field.multiply(locator[j], step)
                    step = field.multiply(step, square)
                }
                if denominator == 0 { return nil }
                word[position] ^= field.multiply(field.multiply(numerator, field.inverse(denominator)), field.exp[power])
            }
            guard roots == degree else { return nil }
            return Self.syndromes(word, parity: parity).allSatisfy { $0 == 0 } ? word : nil
        }
    }

    /// Berlekamp–Massey continued from the locator of the erasures; the lowest power first.
    private static func locator(
        _ field: Field, parity: Int, count: Int, erased: [Int], syndromes: [UInt8]
    ) -> ([UInt8], Int)? {
        var locator = [UInt8](repeating: 0, count: parity + 1)
        locator[0] = 1
        for (index, position) in erased.enumerated() {
            let x = field.exp[(count - 1 - position) % 255]
            for j in stride(from: index + 1, to: 0, by: -1) { locator[j] ^= field.multiply(locator[j - 1], x) }
        }
        var previous = locator
        var next = locator
        var length = erased.count
        for step in erased.count..<parity {
            var delta: UInt8 = 0
            // Higher powers than this are still zero.
            let top = min(step, length)
            var j = 0
            while j <= top {
                delta ^= field.multiply(locator[j], syndromes[step - j])
                j += 1
            }
            previous.removeLast()
            previous.insert(0, at: 0)
            if delta == 0 { continue }
            j = 0
            while j <= parity {
                next[j] = locator[j] ^ field.multiply(delta, previous[j])
                j += 1
            }
            if 2 * length <= step + erased.count {
                length = step + 1 + erased.count - length
                let scale = field.inverse(delta)
                for j in 0...parity { previous[j] = field.multiply(locator[j], scale) }
            }
            swap(&locator, &next)
        }
        var degree = parity
        while degree > 0, locator[degree] == 0 { degree -= 1 }
        guard degree == length, 2 * (degree - erased.count) + erased.count <= parity else { return nil }
        return (locator, degree)
    }
}
