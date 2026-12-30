//
//  TaoBaukodeContent.swift
//  TaoS, TaoSiOS
//
//  What the bytes of a Baukode mean: any text, and the TaoS links written shorter. A port of
//  Baukode/src/content.js. Everything works on UTF-8 bytes: Swift would call two different texts equal
//  when they only look the same.
//

import CryptoKit
import Foundation

nonisolated enum TaoBaukodeKind: UInt8, Sendable {
    case contact = 0, invite, transfer, safety, text, shortText

    /// The name the shared vectors use.
    var name: String {
        switch self {
        case .contact: "contact"
        case .invite: "invite"
        case .transfer: "transfer"
        case .safety: "safety"
        case .text, .shortText: "text"
        }
    }
}

/// What a figure says. Untrusted, whatever its kind: anybody can draw one.
nonisolated struct TaoBaukodeContent: Equatable, Sendable {
    let kind: TaoBaukodeKind
    let text: String
    /// `TaoBaukode.serverMark` of the server a contact code belongs to; nil for every other kind.
    let mark: UInt8?
}

nonisolated enum TaoBaukode {
    /// `mark` is kept by a contact code only.
    static func encode(_ text: String, mark: UInt8 = 0, fit: TaoBaukodeCodec.Fit = .square) throws -> TaoBaukodeFigure {
        let packed = try pack(Array(text.utf8), mark: mark)
        return try TaoBaukodeCodec.encode(kind: packed.kind, bytes: packed.bytes, fit: fit)
    }

    static func decode(symbols: [UInt8], confidence: [Float]?, format: TaoBaukodeFormat) -> TaoBaukodeCodec.Decoded<TaoBaukodeContent>? {
        TaoBaukodeCodec.decode(symbols: symbols, confidence: confidence, format: format, accept: unpack)
    }

    /// One byte that says which server a contact code belongs to: a hint, one other server in 256 has
    /// the same.
    static func serverMark(_ origin: String) -> UInt8 {
        var name = origin.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while name.hasSuffix("/") { name.removeLast() }
        return SHA256.hash(data: Array(name.utf8)).first { _ in true } ?? 0
    }

    struct Packed: Equatable {
        let kind: TaoBaukodeKind
        let bytes: [UInt8]
    }

    static func pack(_ text: [UInt8], mark: UInt8) throws -> Packed {
        if let link = packLink(text, mark: mark) { return link }
        guard !text.isEmpty else { throw TaoBaukodeError(code: .empty) }
        // Zero bytes fill the figure behind the text.
        guard !text.contains(0) else { throw TaoBaukodeError(code: .badText) }
        if let short = packShort(text), short.count < text.count { return Packed(kind: .shortText, bytes: short) }
        return Packed(kind: .text, bytes: text)
    }

    /// `bytes` may have zeros behind the content. One text has one spelling: the bytes must be those
    /// `pack` writes.
    static func unpack(kind number: UInt8, bytes: [UInt8]) -> TaoBaukodeContent? {
        guard let kind = TaoBaukodeKind(rawValue: number) else { return nil }
        var text: [UInt8]
        var mark: UInt8?
        switch kind {
        case .text:
            text = bytes
            while text.last == 0 { text.removeLast() }
        case .shortText:
            text = unpackShort(bytes)
        case .contact, .invite, .transfer, .safety:
            guard let link = unpackLink(kind, bytes) else { return nil }
            text = link.text
            mark = link.mark
        }
        guard let same = try? pack(text, mark: mark ?? 0), same.kind == kind, bytes.starts(with: same.bytes),
              bytes.dropFirst(same.bytes.count).allSatisfy({ $0 == 0 }) else { return nil }
        let string = String(decoding: text, as: UTF8.self)
        // Text that was not UTF-8 comes back changed.
        guard string.utf8.elementsEqual(text) else { return nil }
        return TaoBaukodeContent(kind: kind, text: string, mark: mark)
    }

    // MARK: Groups of six bits, and large numbers

    private static let url64 = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_".utf8)
    private static let base62 = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz".utf8)
    private static let digits = Array("0123456789".utf8)
    private static let url64Values = values(of: url64)
    private static let base62Values = values(of: base62)

    /// The place of every byte in an alphabet, 255 for none.
    private static func values(of alphabet: [UInt8]) -> [UInt8] {
        var values = [UInt8](repeating: 255, count: 256)
        for (index, sign) in alphabet.enumerated() { values[Int(sign)] = UInt8(index) }
        return values
    }

    /// The first value in the highest bits; the last byte is filled with zeros.
    private static func packSix(_ values: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: (values.count * 6 + 7) / 8)
        for (index, value) in values.enumerated() {
            let place = index * 6
            let shifted = Int(value) << (10 - place % 8)
            out[place / 8] |= UInt8(truncatingIfNeeded: shifted >> 8)
            let rest = UInt8(truncatingIfNeeded: shifted)
            if rest != 0, place / 8 + 1 < out.count { out[place / 8 + 1] |= rest }
        }
        return out
    }

    /// Bits behind the end of `bytes` are zeros.
    private static func unpackSix(_ bytes: [UInt8], count: Int) -> [UInt8] {
        (0..<count).map { index in
            let place = index * 6
            let at = place / 8
            let high = at < bytes.count ? Int(bytes[at]) : 0
            let low = at + 1 < bytes.count ? Int(bytes[at + 1]) : 0
            let pair = high << 8 | low
            return UInt8(pair >> (10 - place % 8) & 63)
        }
    }

    /// The caller has checked the alphabet.
    private static func pack64(_ text: some Sequence<UInt8>) -> [UInt8] {
        packSix(text.map { url64Values[Int($0)] & 63 })
    }

    private static func unpack64(_ bytes: [UInt8], count: Int) -> [UInt8] {
        unpackSix(bytes, count: count).map { url64[Int($0)] }
    }

    private static func isURL64(_ text: some Sequence<UInt8>) -> Bool {
        text.allSatisfy { url64Values[Int($0)] != 255 }
    }

    private static func isBase62(_ text: some Sequence<UInt8>) -> Bool {
        text.allSatisfy { base62Values[Int($0)] != 255 }
    }

    /// A whole number in base 62 or 10 (base 62 begins with the digits) as `size` bytes, highest first;
    /// nil if it is larger.
    private static func packNumber(_ text: some Sequence<UInt8>, base: Int, size: Int) -> [UInt8]? {
        var out = [UInt8](repeating: 0, count: size)
        for sign in text {
            var carry = Int(base62Values[Int(sign)])
            guard carry < base else { return nil }
            for index in stride(from: size - 1, through: 0, by: -1) {
                carry += Int(out[index]) * base
                out[index] = UInt8(carry & 255)
                carry >>= 8
            }
            if carry != 0 { return nil }
        }
        return out
    }

    private static func unpackNumber(_ bytes: [UInt8], base: Int) -> [UInt8] {
        var number = bytes
        var out: [UInt8] = []
        while number.contains(where: { $0 != 0 }) {
            var rest = 0
            for index in number.indices {
                rest = rest * 256 + Int(number[index])
                number[index] = UInt8(rest / base)
                rest %= base
            }
            out.append(base62[rest])
        }
        return out.isEmpty ? [base62[0]] : out.reversed()
    }

    // MARK: Parts of links

    /// 1 to 64 base64url characters: the length, then six bits a character. Bit 7 of the length says
    /// that the bits behind the last whole byte are zeros and are left out.
    private static func packToken(_ text: ArraySlice<UInt8>) -> [UInt8] {
        let packed = pack64(text)
        let whole = text.count * 6 / 8
        if whole == packed.count || packed[whole] == 0 { return [0x80 | UInt8(text.count)] + packed.prefix(whole) }
        return [UInt8(text.count)] + packed
    }

    /// `form * 64 + length`, then the name. Form 0: https, a host; 1: https, a host, a port; 2: http, a
    /// host, a port (0: none); 3: the whole origin. In forms 0–2 a character takes six bits, `_`
    /// standing for `.`. Nil when the origin has no short form.
    private static func packOrigin(_ origin: [UInt8]) -> [UInt8]? {
        let isPlain: Bool
        let isHTTP = origin.starts(with: Array("http://".utf8))
        guard isHTTP || origin.starts(with: Array("https://".utf8)) else { return nil }
        var rest = origin.dropFirst(isHTTP ? 7 : 8)
        let host: ArraySlice<UInt8>
        if rest.first == UInt8(ascii: "[") {
            guard let end = rest.firstIndex(of: UInt8(ascii: "]")) else { return nil }
            let inside = rest[(rest.startIndex + 1)..<end]
            guard !inside.isEmpty, inside.allSatisfy({ hexValue($0) != nil || $0 == UInt8(ascii: ":") || $0 == UInt8(ascii: ".") }) else { return nil }
            host = rest[...end]
            isPlain = false
        } else {
            host = rest.prefix { isURL64(CollectionOfOne($0)) || $0 == UInt8(ascii: ".") }
            guard !host.isEmpty else { return nil }
            isPlain = !host.contains(UInt8(ascii: "_"))
        }
        rest = rest[host.endIndex...]
        var port = 0
        if let first = rest.first {
            let number = rest.dropFirst()
            guard first == UInt8(ascii: ":"), (1...5).contains(number.count), number.first != UInt8(ascii: "0"),
                  number.allSatisfy({ digits.contains($0) }) else { return nil }
            port = number.reduce(0) { $0 * 10 + Int($1 - UInt8(ascii: "0")) }
            guard port <= 65535 else { return nil }
        }
        let length = isPlain ? host.count : origin.count
        guard length <= 63 else { return nil }
        guard isPlain else { return [192 | UInt8(length)] + origin }
        let form: UInt8 = isHTTP ? 2 : port != 0 ? 1 : 0
        let name = pack64(host.map { $0 == UInt8(ascii: ".") ? UInt8(ascii: "_") : $0 })
        return [form << 6 | UInt8(length)] + name + (form == 0 ? [] : [UInt8(port >> 8), UInt8(port & 255)])
    }

    private static func hexValue(_ sign: UInt8) -> UInt8? {
        switch sign {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): sign - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): sign - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): sign - UInt8(ascii: "A") + 10
        default: nil
        }
    }

    private static func percent(_ text: [UInt8]) -> [UInt8] {
        let capitals = Array("0123456789ABCDEF".utf8)
        var out: [UInt8] = []
        for byte in text {
            if url64Values[Int(byte)] != 255 || byte == UInt8(ascii: ".") || byte == UInt8(ascii: "~") {
                out.append(byte)
            } else {
                out += [UInt8(ascii: "%"), capitals[Int(byte >> 4)], capitals[Int(byte & 15)]]
            }
        }
        return out
    }

    private static func unpercent(_ text: ArraySlice<UInt8>) -> [UInt8] {
        var out: [UInt8] = []
        var at = text.startIndex
        while at < text.endIndex {
            if text[at] == UInt8(ascii: "%"), at + 2 < text.endIndex,
               let high = hexValue(text[at + 1]), let low = hexValue(text[at + 2]) {
                out.append(high << 4 | low)
                at += 3
            } else {
                out.append(text[at])
                at += 1
            }
        }
        return out
    }

    // MARK: Links

    /// Walks through a link: `take` one fixed part, `field` up to a separator.
    private struct Scanner {
        var rest: ArraySlice<UInt8>

        mutating func take(_ prefix: String) -> Bool {
            guard rest.starts(with: prefix.utf8) else { return false }
            rest = rest.dropFirst(prefix.utf8.count)
            return true
        }

        mutating func field(until end: Character?) -> ArraySlice<UInt8> {
            let found = rest.prefix { $0 != end?.asciiValue }
            rest = rest.dropFirst(found.count)
            return found
        }
    }

    /// The short form of a TaoS link, or nil when the text is not one or would come back changed.
    private static func packLink(_ text: [UInt8], mark: UInt8) -> Packed? {
        guard let packed = shortLink(text, mark: mark), let back = unpackLink(packed.kind, packed.bytes), back.text == text else { return nil }
        return packed
    }

    private static func shortLink(_ text: [UInt8], mark: UInt8) -> Packed? {
        var scanner = Scanner(rest: text[...])
        guard scanner.take("taos://") else { return nil }
        if scanner.take("contact-bundle/") {
            let code = scanner.rest
            guard code.count == 16, isURL64(code) else { return nil }
            return Packed(kind: .contact, bytes: [mark] + pack64(code))
        }
        if scanner.take("invite?server=") {
            let server = scanner.field(until: "&")
            guard scanner.take("&code="), let origin = packOrigin(unpercent(server)) else { return nil }
            let code = scanner.rest
            guard (1...64).contains(code.count), isURL64(code) else { return nil }
            return Packed(kind: .invite, bytes: origin + packToken(code))
        }
        if scanner.take("link-device?v=2&server=") {
            let server = scanner.field(until: "&")
            guard scanner.take("&t="), let origin = packOrigin(unpercent(server)) else { return nil }
            let id = scanner.field(until: "&")
            guard (1...64).contains(id.count), isURL64(id), scanner.take("&s=") else { return nil }
            let secret = scanner.field(until: "&")
            guard secret.count == 43, isURL64(secret), scanner.take("&k=") else { return nil }
            let key = scanner.rest
            guard key.count == 43, isURL64(key) else { return nil }
            var bytes: [UInt8] = origin
            bytes += packToken(id)
            bytes += pack64(secret).prefix(32)
            bytes += pack64(key).prefix(32)
            return Packed(kind: .transfer, bytes: bytes)
        }
        if scanner.take("safety-code/") {
            let first = scanner.field(until: "/")
            guard (1...43).contains(first.count), isBase62(first), scanner.take("/") else { return nil }
            let second = scanner.field(until: "/")
            guard (1...43).contains(second.count), isBase62(second), scanner.take("/"), scanner.rest.count == 60,
                  let a = packNumber(first, base: 62, size: 32),
                  let b = packNumber(second, base: 62, size: 32),
                  let code = packNumber(scanner.rest, base: 10, size: 25) else { return nil }
            return Packed(kind: .safety, bytes: a + b + code)
        }
        return nil
    }

    private struct Reader {
        let bytes: [UInt8]
        var at = 0

        mutating func take(_ count: Int) -> [UInt8]? {
            guard count <= bytes.count - at else { return nil }
            defer { at += count }
            return Array(bytes[at..<(at + count)])
        }

        mutating func token() -> [UInt8]? {
            guard let head = take(1)?.first else { return nil }
            let length = Int(head & 127)
            let packed = head & 128 != 0 ? length * 6 / 8 : (length * 6 + 7) / 8
            return take(packed).map { TaoBaukode.unpack64($0, count: length) }
        }

        mutating func origin() -> [UInt8]? {
            guard let head = take(1)?.first else { return nil }
            let form = head >> 6
            let length = Int(head & 63)
            if form == 3 { return take(length) }
            guard let packed = take((length * 6 + 7) / 8) else { return nil }
            let host = TaoBaukode.unpack64(packed, count: length).map { $0 == UInt8(ascii: "_") ? UInt8(ascii: ".") : $0 }
            var out = Array((form == 2 ? "http://" : "https://").utf8) + host
            if form != 0 {
                guard let port = take(2) else { return nil }
                let number = Int(port[0]) * 256 + Int(port[1])
                if number != 0 { out += Array(":\(number)".utf8) }
            }
            return out
        }
    }

    private static func unpackLink(_ kind: TaoBaukodeKind, _ bytes: [UInt8]) -> (text: [UInt8], mark: UInt8?)? {
        var reader = Reader(bytes: bytes)
        switch kind {
        case .contact:
            guard let mark = reader.take(1)?.first, let code = reader.take(12) else { return nil }
            return (Array("taos://contact-bundle/".utf8) + unpack64(code, count: 16), mark)
        case .invite:
            guard let server = reader.origin(), let code = reader.token() else { return nil }
            return (Array("taos://invite?server=".utf8) + percent(server) + Array("&code=".utf8) + code, nil)
        case .transfer:
            guard let server = reader.origin(), let id = reader.token(),
                  let secret = reader.take(32), let key = reader.take(32) else { return nil }
            var text = Array("taos://link-device?v=2&server=".utf8) + percent(server)
            text += Array("&t=".utf8) + id
            text += Array("&s=".utf8) + unpack64(secret, count: 43)
            text += Array("&k=".utf8) + unpack64(key, count: 43)
            return (text, nil)
        case .safety:
            guard let first = reader.take(32), let second = reader.take(32), let number = reader.take(25) else { return nil }
            let code = unpackNumber(number, base: 10)
            var text = Array("taos://safety-code/".utf8) + unpackNumber(first, base: 62)
            text += Array("/".utf8) + unpackNumber(second, base: 62) + Array("/".utf8)
            text += [UInt8](repeating: UInt8(ascii: "0"), count: max(0, 60 - code.count)) + code
            return (text, nil)
        case .text, .shortText:
            return nil
        }
    }

    // MARK: Short text

    /// 0 ends the text, 1–61 are these characters, 62 is `https://`, 63 makes the next letter a capital.
    private static let common = Array("\0abcdefghijklmnopqrstuvwxyz0123456789 .,-_/:?&=%#+@!'\"();*~$\n|".utf8)
    private static let commonValues = values(of: common)
    private static let https = Array("https://".utf8)
    private static let httpsValue: UInt8 = 62
    private static let capitalValue: UInt8 = 63

    private static func isCapital(_ sign: UInt8) -> Bool { (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(sign) }

    private static func packShort(_ text: [UInt8]) -> [UInt8]? {
        var out: [UInt8] = []
        var at = 0
        while at < text.count {
            if text[at...].starts(with: https) {
                out.append(httpsValue)
                at += https.count
                continue
            }
            var sign = text[at]
            if isCapital(sign) {
                out.append(capitalValue)
                sign += 32
            }
            let value = commonValues[Int(sign)]
            guard (1...61).contains(value) else { return nil }
            out.append(value)
            at += 1
        }
        return packSix(out)
    }

    private static func unpackShort(_ bytes: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        var isCapital = false
        for value in unpackSix(bytes, count: bytes.count * 8 / 6) {
            if value == 0 { break }
            if value == capitalValue {
                isCapital = true
                continue
            }
            if value == httpsValue {
                out += https
            } else {
                let sign = common[Int(value)]
                let isLetter = (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(sign)
                out.append(isCapital && isLetter ? sign - 32 : sign)
            }
            isCapital = false
        }
        return out
    }
}
