//
//  TaoBaukodeRecognizer.swift
//  TaoS, TaoSiOS
//
//  From a picture to what a Baukode in it says: threshold, outline, four lines, homography, colors
//  measured on the figure itself, blurred templates. A port of Baukode/src/recognize.js, whose README
//  explains the steps ("How it is read"); the order of attempts and the thresholds are the same.
//
//  Reads pictures of anybody's making: sizes are checked at the door, and every sample is clamped into
//  its picture, so that no coordinate, however wild, reads outside or stops the app.
//
//  The loops over pixels are written with `while`: a build without optimization, which is what the tests
//  run, takes many times longer for a `for` over a range.
//

import Foundation

nonisolated struct TaoBaukodeReading: Equatable, Sendable {
    let content: TaoBaukodeContent
    let size: TaoBaukodeSize
    /// Bytes that had to be corrected.
    let corrected: Int
    let parity: Int
}

nonisolated enum TaoBaukodeRecognizer {
    enum PixelOrder: Sendable { case bgra, rgba }

    /// Reads four bytes a pixel in rows of `bytesPerRow`. `budget`: when to give up, for live frames.
    static func read(
        _ pixels: UnsafeRawBufferPointer, width: Int, height: Int, bytesPerRow: Int, order: PixelOrder,
        budget: Duration? = nil
    ) -> TaoBaukodeReading? {
        let sides = 16...32_768
        guard sides.contains(width), sides.contains(height), bytesPerRow >= width * 4, bytesPerRow <= 1 << 24,
              (height - 1) * bytesPerRow + width * 4 <= pixels.count,
              let base = pixels.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let picture = Level(
            base: base, width: width, height: height, stride: bytesPerRow, red: order == .bgra ? 2 : 0, scale: 1
        )
        return Attempt(picture, budget: budget).run()
    }
}

// MARK: - Geometry

private nonisolated struct Point {
    var x: Double
    var y: Double

    func distance(to other: Point) -> Double { length(x - other.x, y - other.y) }
}

private nonisolated func length(_ x: Double, _ y: Double) -> Double { (x * x + y * y).squareRoot() }

private nonisolated struct Quad {
    var a: Point
    var b: Point
    var c: Point
    var d: Point

    init(_ a: Point, _ b: Point, _ c: Point, _ d: Point) {
        self.a = a
        self.b = b
        self.c = c
        self.d = d
    }

    init?(_ points: [Point]) {
        guard points.count == 4 else { return nil }
        self.init(points[0], points[1], points[2], points[3])
    }

    static let unit = Quad(Point(x: 0, y: 0), Point(x: 1, y: 0), Point(x: 1, y: 1), Point(x: 0, y: 1))

    /// The outer corners of the frame of a grid, in cells; the sides need not be whole.
    static func frame(_ width: Double, _ height: Double) -> Quad {
        let f = TaoBaukodeGeometry.frame
        return Quad(
            Point(x: -f, y: -f), Point(x: width + f, y: -f), Point(x: width + f, y: height + f), Point(x: -f, y: height + f)
        )
    }

    /// Any whole number: the corners go round.
    subscript(index: Int) -> Point {
        switch index & 3 {
        case 0: a
        case 1: b
        case 2: c
        default: d
        }
    }

    func turned(_ turn: Int) -> Quad { Quad(self[turn], self[turn + 1], self[turn + 2], self[turn + 3]) }
    func map(_ change: (Point) -> Point) -> Quad { Quad(change(a), change(b), change(c), change(d)) }

    var isFinite: Bool { (0..<4).allSatisfy { self[$0].x.isFinite && self[$0].y.isFinite } }

    var signedArea: Double {
        var sum: Double = 0
        for i in 0..<4 { sum += self[i].x * self[i + 1].y - self[i].y * self[i + 1].x }
        return sum / 2
    }

    var clockwise: Quad { signedArea < 0 ? Quad(d, c, b, a) : self }

    func side(_ index: Int) -> Double { self[index].distance(to: self[index + 1]) }
    var shortest: Double { min(min(side(0), side(1)), min(side(2), side(3))) }
    var longest: Double { max(max(side(0), side(1)), max(side(2), side(3))) }

    /// Convex and not too stretched for a figure seen at a slant.
    func isPlausible(_ least: Double) -> Bool {
        guard isFinite else { return false }
        for i in 0..<4 {
            let p = self[i], q = self[i + 1], r = self[i + 2]
            let cross: Double = (q.x - p.x) * (r.y - q.y) - (q.y - p.y) * (r.x - q.x)
            let sine: Double = cross / (p.distance(to: q) * q.distance(to: r) + 1e-9)
            if sine < 0.25 { return false }
        }
        return shortest >= least && longest / shortest < 8
    }

    /// How large a cell of a grid in this frame is, in pixels.
    func cellSize(_ width: Double, _ height: Double) -> Double {
        let f = 2 * TaoBaukodeGeometry.frame
        return (abs(signedArea) / ((width + f) * (height + f))).squareRoot()
    }

    /// The cells of a frame whose long side has `count` of them, going by its looks.
    func guessedSize(_ count: Double) -> (width: Double, height: Double) {
        let across = side(0) + side(2), along = side(1) + side(3)
        return across > along ? (count, max(5, count * along / across)) : (max(5, count * across / along), count)
    }
}

/// The projective map that takes four points to four points.
private nonisolated struct Homography {
    private let m: (Double, Double, Double, Double, Double, Double, Double, Double)

    init?(_ from: Quad, _ to: Quad) {
        var rows = [[Double]]()
        for i in 0..<4 {
            let p = from[i], q = to[i]
            rows.append([p.x, p.y, 1, 0, 0, 0, -q.x * p.x, -q.x * p.y, q.x])
            rows.append([0, 0, 0, p.x, p.y, 1, -q.y * p.x, -q.y * p.y, q.y])
        }
        for column in 0..<8 {
            var best = column
            for row in (column + 1)..<8 where abs(rows[row][column]) > abs(rows[best][column]) { best = row }
            guard abs(rows[best][column]) >= 1e-10 else { return nil }
            rows.swapAt(column, best)
            for row in 0..<8 where row != column {
                let factor = rows[row][column] / rows[column][column]
                if factor == 0 { continue }
                for k in column..<9 { rows[row][k] -= factor * rows[column][k] }
            }
        }
        let v: [Double] = (0..<8).map { rows[$0][8] / rows[$0][$0] }
        m = (v[0], v[1], v[2], v[3], v[4], v[5], v[6], v[7])
    }

    @inline(__always) func callAsFunction(_ u: Double, _ v: Double) -> Point {
        let w: Double = m.6 * u + m.7 * v + 1
        let x: Double = m.0 * u + m.1 * v + m.2
        let y: Double = m.3 * u + m.4 * v + m.5
        return Point(x: x / w, y: y / w)
    }
}

/// Where two lines, each a point and a direction, meet.
private nonisolated func intersection(_ p: Point, _ d: Point, _ q: Point, _ e: Point) -> Point? {
    let determinant = d.x * e.y - d.y * e.x
    guard abs(determinant) >= 1e-9 else { return nil }
    let t = ((q.x - p.x) * e.y - (q.y - p.y) * e.x) / determinant
    return Point(x: p.x + t * d.x, y: p.y + t * d.y)
}

/// The point at the share `t` of a side of the grid, `off` cells outside of it.
@inline(__always)
private nonisolated func besideFrame(_ side: Int, _ t: Double, _ off: Double, _ width: Double, _ height: Double) -> Point {
    switch side {
    case 0: Point(x: t * width, y: -off)
    case 1: Point(x: width + off, y: t * height)
    case 2: Point(x: t * width, y: height + off)
    default: Point(x: -off, y: t * height)
    }
}

private nonisolated func median(_ list: [Double]) -> Double {
    let sorted = list.sorted()
    return sorted.isEmpty ? 0 : sorted[sorted.count / 2]
}

private nonisolated func median(_ list: [Float]) -> Float {
    let sorted = list.sorted()
    return sorted.isEmpty ? 0 : sorted[sorted.count / 2]
}

// MARK: - Pictures

private nonisolated struct RGB {
    var r: Float
    var g: Float
    var b: Float

    static let zero = RGB(r: 0, g: 0, b: 0)

    var brightest: Float { max(r, max(g, b)) }

    func distance(to other: RGB) -> Float {
        let dr = r - other.r, dg = g - other.g, db = b - other.b
        return (dr * dr + dg * dg + db * db).squareRoot()
    }

    subscript(channel: Int) -> Float {
        get { channel == 0 ? r : channel == 1 ? g : b }
        set {
            switch channel {
            case 0: r = newValue
            case 1: g = newValue
            default: b = newValue
            }
        }
    }
}

/// The picture or a halved copy of it. Coordinates are always those of the full size.
private nonisolated struct Level {
    let base: UnsafePointer<UInt8>
    let width: Int
    let height: Int
    let stride: Int
    /// Where red is in a pixel; blue is on the other side of green.
    let red: Int
    let scale: Double

    var longSide: Int { max(width, height) }

    @inline(__always) func callAsFunction(_ point: Point) -> RGB {
        var fx = (point.x + 0.5) / scale - 0.5
        var fy = (point.y + 0.5) / scale - 0.5
        // Written so that not-a-number becomes zero too.
        if !(fx > 0) { fx = 0 }
        if !(fy > 0) { fy = 0 }
        if fx > Double(width &- 1) { fx = Double(width &- 1) }
        if fy > Double(height &- 1) { fy = Double(height &- 1) }
        var x0 = Int(fx)
        var y0 = Int(fy)
        if x0 > width &- 2 { x0 = width &- 2 }
        if y0 > height &- 2 { y0 = height &- 2 }
        let tx = Float(fx - Double(x0)), ty = Float(fy - Double(y0))
        let top = base + (y0 &* stride &+ x0 &* 4)
        let bottom = top + stride
        let a: Float = (1 - tx) * (1 - ty), b: Float = tx * (1 - ty)
        let c: Float = (1 - tx) * ty, d: Float = tx * ty
        let blue = 2 &- red
        let r: Float = a * Float(top[red]) + b * Float(top[red &+ 4]) + c * Float(bottom[red]) + d * Float(bottom[red &+ 4])
        let g: Float = a * Float(top[1]) + b * Float(top[5]) + c * Float(bottom[1]) + d * Float(bottom[5])
        let bl: Float = a * Float(top[blue]) + b * Float(top[blue &+ 4]) + c * Float(bottom[blue]) + d * Float(bottom[blue &+ 4])
        return RGB(r: r, g: g, b: bl)
    }
}

/// Memory for the arithmetic, given back together.
private nonisolated final class Memory {
    private var blocks: [UnsafeMutableRawPointer] = []

    /// Zeroed. `count` is never negative.
    func make<Element: BitwiseCopyable>(_ type: Element.Type, _ count: Int) -> UnsafeMutablePointer<Element> {
        let bytes = max(1, count) * MemoryLayout<Element>.stride
        let block = UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: 16)
        memset(block, 0, bytes)
        blocks.append(block)
        return block.bindMemory(to: type, capacity: max(1, count))
    }

    deinit { for block in blocks { block.deallocate() } }
}

private nonisolated func halved(_ level: Level, _ memory: Memory) -> Level {
    let width = level.width / 2, height = level.height / 2
    let line = width * 4
    let out = memory.make(UInt8.self, line * height)
    for y in 0..<height {
        let top = level.base + 2 &* y &* level.stride
        let bottom = top + level.stride
        let row = out + y &* line
        // The fourth byte is averaged with the others: it costs less than to skip it.
        var o = 0
        while o < line {
            let i = (o & ~3) &* 2 &+ (o & 3)
            let above: UInt32 = UInt32(top[i]) &+ UInt32(top[i &+ 4])
            let below: UInt32 = UInt32(bottom[i]) &+ UInt32(bottom[i &+ 4])
            row[o] = UInt8(truncatingIfNeeded: (above &+ below &+ 2) >> 2)
            o &+= 1
        }
    }
    return Level(base: UnsafePointer(out), width: width, height: height, stride: line, red: level.red, scale: level.scale * 2)
}

// MARK: - Finding the frame

/// A threshold: the window as a share of the picture's long side, a factor of the mean, a gap to close,
/// and whether to outline the light field around the frame instead of the dark frame.
private nonisolated struct Pass {
    let window: Double
    let factor: Float
    var close = 0
    var isLight = false

    static let all = [
        Pass(window: 24, factor: 0.85), Pass(window: 70, factor: 0.92),
        Pass(window: 24, factor: 0.85, isLight: true), Pass(window: 9, factor: 0.8),
        Pass(window: 40, factor: 0.95), Pass(window: 70, factor: 0.9, close: 1),
        Pass(window: 24, factor: 0.85, close: 3), Pass(window: 24, factor: 0.9, close: 5),
    ]
}

private nonisolated struct Pixel {
    let x: Int32
    let y: Int32
}

/// A connected area of marked pixels.
private nonisolated struct Area {
    let label: Int32
    let x: Int
    let y: Int
    let width: Int
    let height: Int
}

/// One halved picture in which the frame is looked for, with its brightness, sums and work space.
private nonisolated final class Search {
    let level: Level
    let width: Int
    let height: Int
    private let memory = Memory()
    /// The brightest of the three channels: only black stays dark in it.
    private let bright: UnsafeMutablePointer<UInt8>
    /// Sums of `bright` above and left of a pixel. They may wrap: the sum of a window never does.
    private let sums: UnsafeMutablePointer<UInt32>
    private let marked: UnsafeMutablePointer<UInt8>
    private let spare: UnsafeMutablePointer<UInt8>
    private let labels: UnsafeMutablePointer<Int32>
    /// Room for every pixel and a border around them.
    private let stack: UnsafeMutablePointer<Int32>
    private let seen: UnsafeMutablePointer<UInt8>

    init(_ level: Level) {
        self.level = level
        width = level.width
        height = level.height
        let count = width * height
        let bordered = (width + 2) * (height + 2)
        bright = memory.make(UInt8.self, count)
        sums = memory.make(UInt32.self, (width + 1) * (height + 1))
        marked = memory.make(UInt8.self, count)
        spare = memory.make(UInt8.self, count)
        labels = memory.make(Int32.self, count)
        stack = memory.make(Int32.self, bordered)
        seen = memory.make(UInt8.self, bordered)
        let red = level.red, blue = 2 - level.red
        for y in 0..<height {
            let source = level.base + y &* level.stride
            let row = bright + y &* width
            var x = 0
            while x < width {
                let pixel = source + x &* 4
                let most = pixel[red] > pixel[1] ? pixel[red] : pixel[1]
                row[x] = most > pixel[blue] ? most : pixel[blue]
                x &+= 1
            }
            let above = sums + y &* (width &+ 1)
            let below = above + (width &+ 1)
            var sum: UInt32 = 0
            x = 0
            while x < width {
                sum = sum &+ UInt32(row[x])
                below[x &+ 1] = above[x &+ 1] &+ sum
                x &+= 1
            }
        }
    }

    /// Marks what is darker than its surroundings, or for a light pass everything else.
    func mark(_ pass: Pass) {
        let long = Double(max(width, height))
        threshold(radius: Int((long / pass.window).rounded()), factor: pass.factor)
        if pass.isLight { invert() }
        guard pass.close > 0 else { return }
        grow(pass.close)
        invert()
        grow(pass.close)
        invert()
    }

    private func invert() {
        let count = width &* height
        var i = 0
        while i < count {
            marked[i] = 1 &- marked[i]
            i &+= 1
        }
    }

    private func threshold(radius: Int, factor: Float) {
        let line = width &+ 1
        // Windows cut by the left or right edge, then the middle, where their size stays the same.
        let first = min(radius, width), last = max(first, width &- radius &- 1)
        for y in 0..<height {
            let y0 = max(0, y - radius), y1 = min(height, y + radius + 1)
            let top = sums + y0 &* line, bottom = sums + y1 &* line
            let source = bright + y &* width, out = marked + y &* width
            func edge(_ x: Int) {
                let x0 = max(0, x - radius), x1 = min(width, x + radius + 1)
                let sum = (bottom[x1] &- top[x1]) &- (bottom[x0] &- top[x0])
                let mean = Float(sum) / Float((x1 - x0) * (y1 - y0))
                out[x] = Float(source[x]) < mean * factor - 2 ? 1 : 0
            }
            var x = 0
            while x < first {
                edge(x)
                x &+= 1
            }
            let scale = factor / Float((2 * radius + 1) * (y1 - y0))
            let ahead = radius &+ 1
            while x < last {
                let sum = (bottom[x &+ ahead] &- top[x &+ ahead]) &- (bottom[x &- radius] &- top[x &- radius])
                out[x] = Float(source[x]) < Float(sum) * scale - 2 ? 1 : 0
                x &+= 1
            }
            while x < width {
                edge(x)
                x &+= 1
            }
        }
    }

    /// Grows the marked pixels by a square, so that small gaps in a frame close.
    private func grow(_ radius: Int) {
        func pass(_ source: UnsafeMutablePointer<UInt8>, _ out: UnsafeMutablePointer<UInt8>, lines: Int, lineStep: Int, count: Int, step: Int) {
            for line in 0..<lines {
                let from = source + line &* lineStep, to = out + line &* lineStep
                var last = -1_000_000
                var i = 0
                while i < count &+ radius {
                    if i < count, from[i &* step] != 0 { last = i }
                    let j = i &- radius
                    if j >= 0 { to[j &* step] = last >= j &- radius ? 1 : 0 }
                    i &+= 1
                }
            }
        }
        pass(marked, spare, lines: height, lineStep: width, count: width, step: 1)
        pass(spare, marked, lines: width, lineStep: 1, count: height, step: width)
    }

    /// The marked areas large enough for a frame, the largest first.
    func areas() -> [Area] {
        memset(labels, 0, width * height * MemoryLayout<Int32>.stride)
        let width = Int32(self.width), height = Int32(self.height)
        var found: [Area] = []
        var label: Int32 = 0
        let count = self.width * self.height
        var next = 0
        while next < count {
            let start = next
            next &+= 1
            if marked[start] == 0 || labels[start] != 0 { continue }
            label &+= 1
            labels[start] = label
            stack[0] = Int32(start)
            var top = 1
            var x0 = width, x1: Int32 = 0, y0 = height, y1: Int32 = 0
            while top > 0 {
                top &-= 1
                let p = stack[top]
                let y = p / width, x = p &- y &* width
                if x < x0 { x0 = x }
                if x > x1 { x1 = x }
                if y < y0 { y0 = y }
                if y > y1 { y1 = y }
                let left = x > 0 ? x &- 1 : x, right = x < width &- 1 ? x &+ 1 : x
                var yy = y > 0 ? y &- 1 : y
                let lower = y < height &- 1 ? y &+ 1 : y
                while yy <= lower {
                    var q = Int(yy &* width &+ left)
                    let end = Int(yy &* width &+ right)
                    while q <= end {
                        if marked[q] != 0, labels[q] == 0 {
                            labels[q] = label
                            stack[top] = Int32(truncatingIfNeeded: q)
                            top &+= 1
                        }
                        q &+= 1
                    }
                    yy &+= 1
                }
            }
            let w = Int(x1 - x0) + 1, h = Int(y1 - y0) + 1
            if max(w, h) >= 40, min(w, h) >= 16 { found.append(Area(label: label, x: Int(x0), y: Int(y0), width: w, height: h)) }
        }
        found.sort { $0.width * $0.height > $1.width * $1.height }
        return Array(found.prefix(24))
    }

    /// The pixels of an area that touch the outside, not those around holes: a flood from a border of
    /// one pixel around the area's box.
    func outline(_ area: Area) -> [Pixel] {
        let w = area.width + 2, h = area.height + 2
        memset(seen, 0, w * h)
        var outline: [Pixel] = []
        outline.reserveCapacity(4 * (w + h))
        stack[0] = 0
        seen[0] = 1
        var top = 1
        while top > 0 {
            top &-= 1
            let p = Int(stack[top])
            let y = p / w, x = p &- y &* w
            var k = 0
            while k < 4 {
                let xx = k == 0 ? x &+ 1 : k == 1 ? x &- 1 : x
                let yy = k == 2 ? y &+ 1 : k == 3 ? y &- 1 : y
                k &+= 1
                guard xx >= 0, yy >= 0, xx < w, yy < h else { continue }
                let q = yy &* w &+ xx
                if seen[q] != 0 { continue }
                seen[q] = 1
                let isInside = xx > 0 && yy > 0 && xx < w &- 1 && yy < h &- 1
                let px = xx &- 1 &+ area.x, py = yy &- 1 &+ area.y
                if isInside, labels[py &* width &+ px] == area.label {
                    outline.append(Pixel(x: Int32(truncatingIfNeeded: px), y: Int32(truncatingIfNeeded: py)))
                } else {
                    stack[top] = Int32(truncatingIfNeeded: q)
                    top &+= 1
                }
            }
        }
        return outline
    }

    /// The mean brightness of a box, 0 outside of the picture.
    @inline(__always) private func mean(_ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int) -> Double {
        let a = max(0, x0), b = max(0, y0), c = min(width, x1), d = min(height, y1)
        guard c > a, d > b else { return 0 }
        let line = width &+ 1
        let sum = (sums[d &* line &+ c] &- sums[b &* line &+ c]) &- (sums[d &* line &+ a] &- sums[b &* line &+ a])
        return Double(sum) / Double((c - a) * (d - b))
    }

    /// Quads from the strongest straight runs of an outline, for frames with something stuck to them.
    /// Every pixel votes with the direction its light side faces, so that a side of the frame never
    /// pairs with the inside of another, and four sides face outwards all around.
    func quadsFromLines(_ outline: [Pixel], isLight: Bool) -> [Quad] {
        guard !outline.isEmpty else { return [] }
        let turns = 120
        let step = 2 * Double.pi / Double(turns), unit = 1.5
        let r = 3
        let sign: Double = isLight ? -1 : 1
        var ox: Double = 0, oy: Double = 0
        for p in outline {
            ox += Double(p.x)
            oy += Double(p.y)
        }
        ox /= Double(outline.count)
        oy /= Double(outline.count)
        var reach: Double = 0
        for p in outline { reach = max(reach, length(Double(p.x) - ox, Double(p.y) - oy)) }
        let bins = Int((2 * reach / unit).rounded(.up)) + 3
        let cosines = (0..<turns).map { cos(Double($0) * step) }
        let sines = (0..<turns).map { sin(Double($0) * step) }
        var votes = [Float](repeating: 0, count: turns * bins)
        for p in outline {
            let x = Int(p.x), y = Int(p.y)
            let gx = mean(x + 1, y - r, x + 1 + r, y + r + 1) - mean(x - r, y - r, x, y + r + 1)
            let gy = mean(x - r, y + 1, x + r + 1, y + 1 + r) - mean(x - r, y - r, x + r + 1, y)
            if abs(gx) + abs(gy) < 4 { continue }
            let facing = Int((atan2(sign * gy, sign * gx) / step).rounded()) + turns
            for k in -3...3 {
                let turn = (facing + k) % turns
                let rho: Double = (Double(x) - ox) * cosines[turn] + (Double(y) - oy) * sines[turn]
                let bin = Int(((rho + reach) / unit).rounded())
                if bin >= 0, bin < bins { votes[turn * bins + bin] += 1 }
            }
        }
        var lines: [StraightRun] = []
        for _ in 0..<11 {
            var top = 0
            for i in 1..<votes.count where votes[i] > votes[top] { top = i }
            if votes[top] < 9 { break }
            let turn = top / bins, bin = top % bins
            lines.append(StraightRun(turn: turn, angle: Double(turn) * step, at: Double(bin) * unit - reach, votes: Double(votes[top])))
            for da in -4...4 {
                for db in -3...3 where bin + db >= 0 && bin + db < bins { votes[(turn + da + turns) % turns * bins + bin + db] = 0 }
            }
        }
        lines.sort { $0.turn < $1.turn }
        let least = turns / 9, most = turns / 2 - turns / 9
        // 40 to 140 degrees between neighbours.
        func isApart(_ l: StraightRun, _ m: StraightRun) -> Bool {
            let d = (m.turn - l.turn + turns) % turns
            return d >= least && d <= most
        }
        var quads: [(quad: Quad, score: Double)] = []
        let count = lines.count
        for i in 0..<count {
            for j in (i + 1)..<max(i + 1, count) where isApart(lines[i], lines[j]) {
                for k in (j + 1)..<max(j + 1, count) where isApart(lines[j], lines[k]) {
                    for l in (k + 1)..<max(k + 1, count) where isApart(lines[k], lines[l]) && isApart(lines[l], lines[i]) {
                        let four = [lines[i], lines[j], lines[k], lines[l]]
                        let origin = Point(x: ox, y: oy)
                        let quad = Quad(
                            four[3].meet(four[0], origin), four[0].meet(four[1], origin),
                            four[1].meet(four[2], origin), four[2].meet(four[3], origin)
                        )
                        guard quad.signedArea > 0, quad.isPlausible(24) else { continue }
                        // Votes against the length of the outline they should cover.
                        let around: Double = quad.side(0) + quad.side(1) + quad.side(2) + quad.side(3)
                        let sum = four.reduce(0) { $0 + $1.votes }
                        quads.append((quad, sum * min(1, sum / around)))
                    }
                }
            }
        }
        quads.sort { $0.score > $1.score }
        return quads.prefix(14).map(\.quad)
    }

    private struct StraightRun {
        let turn: Int
        let angle: Double
        let at: Double
        let votes: Double

        func meet(_ other: StraightRun, _ origin: Point) -> Point {
            let determinant = sin(other.angle - angle)
            let x: Double = (at * sin(other.angle) - other.at * sin(angle)) / determinant
            let y: Double = (other.at * cos(angle) - at * cos(other.angle)) / determinant
            return Point(x: origin.x + x, y: origin.y + y)
        }
    }
}

/// The hull's corners in order. Only the ends of every column can be among them.
private nonisolated func convexHull(_ outline: [Pixel], width: Int) -> [Point] {
    var ends = [(low: Int32, high: Int32)](repeating: (Int32.max, Int32.min), count: width)
    for p in outline {
        let x = Int(p.x)
        guard ends.indices.contains(x) else { continue }
        ends[x] = (min(ends[x].low, p.y), max(ends[x].high, p.y))
    }
    var points: [Point] = []
    for (x, end) in ends.enumerated() where end.low <= end.high {
        points.append(Point(x: Double(x), y: Double(end.low)))
        if end.high > end.low { points.append(Point(x: Double(x), y: Double(end.high))) }
    }
    func half(_ list: some Sequence<Point>) -> [Point] {
        var out: [Point] = []
        for p in list {
            while out.count > 1 {
                let o = out[out.count - 2], a = out[out.count - 1]
                let cross: Double = (a.x - o.x) * (p.y - o.y) - (a.y - o.y) * (p.x - o.x)
                if cross > 0 { break }
                out.removeLast()
            }
            out.append(p)
        }
        return Array(out.dropLast())
    }
    return half(points) + half(points.reversed())
}

/// The hull reduced to four corners: again and again drop the side whose removal, with its neighbours
/// prolonged until they meet, adds the least area. A corner under a finger grows back.
private nonisolated func quad(fromHull hull: [Point]) -> Quad? {
    var corners = hull
    while corners.count > 4 {
        let n = corners.count
        var best = -1
        var bestArea = Double.infinity
        var bestPoint = corners[0]
        for i in 0..<n {
            let a = corners[(i + n - 1) % n], b = corners[i], c = corners[(i + 1) % n], d = corners[(i + 2) % n]
            let u = Point(x: b.x - a.x, y: b.y - a.y), w = Point(x: d.x - c.x, y: d.y - c.y)
            guard u.x * w.y - u.y * w.x > 1e-9, let p = intersection(b, u, c, w) else { continue }
            let area: Double = abs((p.x - b.x) * (c.y - b.y) - (p.y - b.y) * (c.x - b.x)) / 2
            if area < bestArea {
                bestArea = area
                best = i
                bestPoint = p
            }
        }
        guard best >= 0 else { return nil }
        corners[best] = bestPoint
        corners.remove(at: (best + 1) % n)
    }
    return Quad(corners)
}

// MARK: - Measuring a frame

private nonisolated extension Level {
    /// The share of points along the four sides where the inside is darker than the outside.
    func frameSupport(_ quad: Quad, _ width: Double, _ height: Double) -> Double {
        guard let h = Homography(.frame(width, height), quad) else { return 0 }
        let inner = TaoBaukodeGeometry.frame / 2
        let outer = TaoBaukodeGeometry.frame + TaoBaukodeGeometry.field * 0.45
        var good = 0
        var weakest = 18
        for side in 0..<4 {
            var here = 0
            for i in 0..<18 {
                let t = (Double(i) + 0.5) / 18
                let p = besideFrame(side, t, inner, width, height), q = besideFrame(side, t, outer, width, height)
                let inside = self(h(p.x, p.y)).brightest, outside = self(h(q.x, q.y)).brightest
                if outside - inside > 8, inside < outside * 0.9 { here += 1 }
            }
            good += here
            weakest = min(weakest, here)
        }
        return Double(good) / 72 - (Double(weakest) / 18 < 0.12 ? 0.25 : 0)
    }

    /// The frame's corners when the outline is the outer edge of the field around it: from every side
    /// inwards to the strongest fall from light to dark, and the median of 24 such depths.
    func frameInside(_ field: Quad) -> Quad? {
        guard let h = Homography(.unit, field) else { return nil }
        let depths = 56
        func depth(_ k: Int) -> Double { 0.12 * Double(k) / Double(depths - 1) }
        var values = [Float](repeating: 0, count: depths)
        var shift: [Double] = []
        for side in 0..<4 {
            var found: [Double] = []
            for i in 0..<24 {
                let t = 0.12 + 0.76 * (Double(i) + 0.5) / 24
                for k in 0..<depths {
                    let d = depth(k)
                    let p = side == 0 ? h(t, d) : side == 1 ? h(1 - d, t) : side == 2 ? h(t, 1 - d) : h(d, t)
                    values[k] = self(p).brightest
                }
                var at = -1
                var fall: Float = 8
                for k in 6..<(depths - 2) where values[k - 2] - values[k + 2] > fall {
                    fall = values[k - 2] - values[k + 2]
                    at = k
                }
                if at > 0 { found.append(depth(at)) }
            }
            if found.count < 10 { return nil }
            shift.append(median(found))
        }
        let top = shift[0], right = 1 - shift[1], bottom = 1 - shift[2], left = shift[3]
        return Quad(h(left, top), h(right, top), h(right, bottom), h(left, bottom))
    }

    /// How far the picture's changes at the places where `count` cells would have their outlines rise
    /// above the usual, in standard errors, for every count; the best first. `isDown`: along the columns.
    func countScores(_ h: Homography, isDown: Bool) -> [(count: Int, score: Double)] {
        let samples = 288, lines = 28
        var change = [Float](repeating: 0, count: samples)
        for l in 0..<lines {
            let t = 0.05 + 0.9 * (Double(l) + 0.5) / Double(lines)
            var before = RGB.zero, after = RGB.zero
            var i = -1
            while i < samples - 1 {
                i &+= 1
                let s = (Double(i) + 0.5) / Double(samples)
                let now = self(isDown ? h(t, s) : h(s, t))
                // The change over two samples belongs to the one between them.
                if i > 1 {
                    let sum: Float = abs(now.r - before.r) + abs(now.g - before.g) + abs(now.b - before.b)
                    change[i - 1] += sum < 90 ? sum : 90
                }
                before = after
                after = now
            }
        }
        var mean: Double = 0, square: Double = 0
        let used = 6..<(samples - 6)
        for i in used {
            let value = Double(change[i])
            mean += value
            square += value * value
        }
        mean /= Double(used.count)
        let spread = max(0, square / Double(used.count) - mean * mean).squareRoot() + 1e-6
        let scores = TaoBaukodeCodec.sides.map { count -> (count: Int, score: Double) in
            var sum: Double = 0
            for i in 1..<count {
                let place = (TaoBaukodeGeometry.frame + Double(i)) / (Double(count) + 2 * TaoBaukodeGeometry.frame)
                let at = place * Double(samples) - 0.5
                let k = Int(at)
                sum += Double(change[k]) + (at - Double(k)) * Double(change[k + 1] - change[k])
            }
            let score = (sum / Double(count - 1) - mean) / spread * Double(count - 1).squareRoot()
            return (count, score)
        }
        return scores.sorted { $0.score > $1.score }
    }

    /// Moves the sides of a frame to its edge, looking `reach` cells to both sides.
    func refine(_ quad: Quad, _ width: Double, _ height: Double, reach: Double) -> Quad {
        guard let h = Homography(.frame(width, height), quad) else { return quad }
        let cell = quad.cellSize(width, height)
        let wanted = (2 * reach * cell / scale).rounded() * 2 + 1
        let steps = wanted > 9 ? Int(min(33, wanted)) : 9
        let unit = max(1, cell * 0.06)
        var values = [Double](repeating: 0, count: steps)
        var lines: [(p: Point, d: Point)] = []
        for side in 0..<4 {
            func place(_ i: Int, _ k: Double) -> Point {
                let off = TaoBaukodeGeometry.frame + (k / Double(steps - 1) * 2 - 1) * reach
                let p = besideFrame(side, (Double(i) + 0.5) / 36, off, width, height)
                return h(p.x, p.y)
            }
            var points: [Point] = []
            for i in 0..<36 {
                for k in 0..<steps { values[k] = Double(self(place(i, Double(k))).brightest) }
                // The strongest rise from dark (inside) to light (outside).
                var at = -1
                var rise: Double = 7
                for k in 1..<(steps - 1) where values[k + 1] - values[k - 1] > rise {
                    rise = values[k + 1] - values[k - 1]
                    at = k
                }
                if at < 0 { continue }
                func slope(_ k: Int) -> Double { k < 1 || k > steps - 2 ? 0 : values[k + 1] - values[k - 1] }
                let a = slope(at - 1), b = slope(at), c = slope(at + 1)
                let bend = a - 2 * b + c
                let shift = bend < 0 ? max(-0.5, min(0.5, 0.5 * (a - c) / bend)) : 0
                points.append(place(i, Double(at) + shift))
            }
            let from = quad[side], to = quad[side + 1]
            let straight = points.count >= 8 ? fitLine(points, unit: unit) : nil
            lines.append(straight ?? (from, Point(x: to.x - from.x, y: to.y - from.y)))
        }
        let corners = (0..<4).compactMap { i -> Point? in
            let before = lines[(i + 3) % 4]
            return intersection(before.p, before.d, lines[i].p, lines[i].d)
        }
        guard let next = Quad(corners), next.isPlausible(20) else { return quad }
        // A corner may not run away further than the search did.
        return (0..<4).contains { next[$0].distance(to: quad[$0]) > cell * reach * 4 } ? quad : next
    }
}

private nonisolated func fitLine(_ points: [Point], unit: Double) -> (p: Point, d: Point)? {
    func isNear(_ q: Point, _ p: Point, _ d: Point) -> Bool { abs((q.x - p.x) * d.y - (q.y - p.y) * d.x) < 0.75 * unit }
    // From the pair of points most others agree with, then least squares on those.
    var line: (p: Point, d: Point)?
    var best = -1
    for i in points.indices {
        for j in stride(from: i + 4, to: points.count, by: 3) {
            let p = points[i], dx = points[j].x - p.x, dy = points[j].y - p.y
            let long = length(dx, dy)
            if long < 1e-6 { continue }
            let d = Point(x: dx / long, y: dy / long)
            var near = 0
            for q in points where isNear(q, p, d) { near += 1 }
            if near > best {
                best = near
                line = (p, d)
            }
        }
    }
    guard var found = line, best >= 6 else { return nil }
    for _ in 0..<2 {
        let use = points.filter { isNear($0, found.p, found.d) }
        if use.count < 5 { return found }
        let count = Double(use.count)
        let mx = use.reduce(0) { $0 + $1.x } / count, my = use.reduce(0) { $0 + $1.y } / count
        var xx: Double = 0, xy: Double = 0, yy: Double = 0
        for q in use {
            let a = q.x - mx, b = q.y - my
            xx += a * a
            xy += a * b
            yy += b * b
        }
        let angle = 0.5 * atan2(2 * xy, xx - yy)
        found = (Point(x: mx, y: my), Point(x: cos(angle), y: sin(angle)))
    }
    return found
}

// MARK: - Templates

/// Sample points across a cell, `side` × `side` of them.
private nonisolated enum Grid {
    static let side = 9
    static let count = 81
    static let places: [Double] = (0..<side).map { 0.1 + 0.8 * Double($0) / Double(side - 1) }
    static func x(_ i: Int) -> Double { places[i % side] }
    static func y(_ i: Int) -> Double { places[i / side] }
    static func edge(_ i: Int) -> Double { min(min(x(i), y(i)), min(1 - x(i), 1 - y(i))) }

    /// The points of a full square, without its middle dot and its edges.
    static let plain: [Int] = (0..<count).filter { edge($0) >= 0.15 && length(x($0) - 0.5, y($0) - 0.5) >= 0.22 }

    /// The middle of a cell and its four corners: the places a haze must cover to be one.
    static let zones = 5
    static let zone: [Int] = (0..<count).map { i in
        let dx = x(i) - 0.5, dy = y(i) - 0.5
        return length(dx, dy) < 0.22 ? 0 : 1 + (dx > 0 ? 1 : 0) + (dy > 0 ? 2 : 0)
    }
    /// What makes the sum of a zone's three channels their mean.
    static let zoneShare: [Float] = (0..<zones).map { zone in 1 / Float(3 * Grid.zone.count { $0 == zone }) }
}

/// What a cell looks like at one sharpness.
private nonisolated struct Template {
    /// For flip * 4 + shape, at each sample point: the shares of ink and of black line; the rest is ground.
    let ink: [Float]
    let line: [Float]
    /// Points near the edge see the neighbours; the blurrier, the less they count.
    let weight: [Float]

    static let all: [Template] = [0.03, 0.055, 0.09, 0.16, 0.25].map(Template.init(sigma:))

    private init(sigma: Double) {
        let fine = 40, pad = 20
        let wide = fine + 2 * pad
        let radius = min(pad - 1, Int((sigma * Double(fine) * 2.5).rounded(.up)))
        // A sample point lies between two fine pixels, half a pixel from both.
        let kernel: [Double] = ((1 - radius)...radius).map { k in
            let distance = (Double(k) - 0.5) / (sigma * Double(fine))
            return exp(-distance * distance / 2)
        }
        let sum = kernel.reduce(0, +)
        let centers = Grid.places.map { Int(Double(pad) + $0 * Double(fine) - 0.5 + 1e-6) }
        // Across first, then down: the kernel is the same both ways.
        func blurred(_ source: [Double]) -> [Float] {
            var across = [Double](repeating: 0, count: wide * Grid.side)
            for y in 0..<wide {
                for (i, center) in centers.enumerated() {
                    var value: Double = 0
                    for (k, weight) in kernel.enumerated() {
                        let x = min(wide - 1, max(0, center + k + 1 - radius))
                        value += weight * source[y * wide + x]
                    }
                    across[y * Grid.side + i] = value
                }
            }
            return (0..<Grid.count).map { point in
                var value: Double = 0
                for (k, weight) in kernel.enumerated() {
                    let y = min(wide - 1, max(0, centers[point / Grid.side] + k + 1 - radius))
                    value += weight * across[y * Grid.side + point % Grid.side]
                }
                return Float(value / (sum * sum))
            }
        }
        var ink: [Float] = [], line: [Float] = []
        for flip in 0..<2 {
            for shape in 0..<4 {
                var inks = [Double](repeating: 0, count: wide * wide), lines = inks
                for y in 0..<wide {
                    for x in 0..<wide {
                        // Outside of the cell the neighbour is unknown: take the cell's own edge.
                        let cx = (Double(min(fine - 1, max(0, x - pad))) + 0.5) / Double(fine)
                        let cy = (Double(min(fine - 1, max(0, y - pad))) + 0.5) / Double(fine)
                        let near = (pad - 1)...(pad + fine)
                        var part = TaoBaukodeGeometry.part(shape: shape, isOdd: flip == 1, x: cx, y: cy)
                        if part == .line, !near.contains(x) || !near.contains(y) {
                            part = TaoBaukodeGeometry.part(
                                shape: shape, isOdd: flip == 1, x: min(0.97, max(0.03, cx)), y: min(0.97, max(0.03, cy))
                            )
                        }
                        if part == .ink { inks[y * wide + x] = 1 }
                        if part == .line { lines[y * wide + x] = 1 }
                    }
                }
                ink += blurred(inks)
                line += blurred(lines)
            }
        }
        self.ink = ink
        self.line = line
        let weights: [Double] = (0..<Grid.count).map { i in
            let distance = (Grid.edge(i) + 0.02) / (sigma + 0.05)
            return 1 - exp(-distance * distance)
        }
        let total = weights.reduce(0, +)
        weight = weights.map { Float($0 / total) }
    }
}

// MARK: - Colors

/// How bright cream is at each place: a plane per channel through the field around the frame.
private nonisolated struct CreamField {
    private struct Plane {
        var base: Float
        var slopeU: Float = 0
        var slopeV: Float = 0

        func at(_ u: Float, _ v: Float) -> Float { base + slopeU * u + slopeV * v }
    }

    private struct Spot {
        let u: Float
        let v: Float
        let color: RGB
    }

    private let planes: [Plane]
    private let width: Double
    private let height: Double

    init?(_ level: Level, _ h: Homography, width: Int, height: Int) {
        self.width = Double(width)
        self.height = Double(height)
        var spots: [Spot] = []
        let right = Double(level.width - 1) * level.scale, bottom = Double(level.height - 1) * level.scale
        for i in 0..<20 {
            for side in 0..<4 {
                let at = besideFrame(side, (Double(i) + 0.5) / 20 * 1.1 - 0.05, 0.62, self.width, self.height)
                let p = h(at.x, at.y)
                guard p.x >= 0, p.y >= 0, p.x <= right, p.y <= bottom else { continue }
                spots.append(Spot(u: Float(at.x / self.width - 0.5), v: Float(at.y / self.height - 0.5), color: level(p)))
            }
        }
        if spots.count < 12 { return nil }
        let start = (0..<3).map { channel in median(spots.map { $0.color[channel] }) }
        var keep = spots.filter { spot in
            (0..<3).allSatisfy { abs(spot.color[$0] - start[$0]) < 0.45 * start[$0] + 6 }
        }
        var planes = start.map { Plane(base: $0) }
        // Without the points that something covers.
        for _ in 0..<4 {
            if keep.count < 10 { break }
            planes = (0..<3).map { Self.plane(keep, $0) }
            let off = spots.map { spot -> Float in
                (0..<3).reduce(0) { max($0, abs(spot.color[$1] - planes[$1].at(spot.u, spot.v))) }
            }
            let limit = max(5, 2.5 * median(off))
            keep = zip(spots, off).filter { $0.1 < limit }.map(\.0)
        }
        self.planes = planes
    }

    func at(_ u: Double, _ v: Double) -> RGB {
        let x = Float(u / width - 0.5), y = Float(v / height - 0.5)
        return RGB(r: max(8, planes[0].at(x, y)), g: max(8, planes[1].at(x, y)), b: max(8, planes[2].at(x, y)))
    }

    /// Least squares with a slight pull of the slopes to zero.
    private static func plane(_ spots: [Spot], _ channel: Int) -> Plane {
        var s1: Double = 0, su: Double = 0, sv: Double = 0
        var suu: Double = 0.3, suv: Double = 0, svv: Double = 0.3
        var b0: Double = 0, b1: Double = 0, b2: Double = 0
        for spot in spots {
            let u = Double(spot.u), v = Double(spot.v), z = Double(spot.color[channel])
            s1 += 1
            su += u
            sv += v
            suu += u * u
            suv += u * v
            svv += v * v
            b0 += z
            b1 += z * u
            b2 += z * v
        }
        let m0: Double = suu * svv - suv * suv
        let m1: Double = su * svv - suv * sv
        let m2: Double = su * suv - suu * sv
        let determinant: Double = s1 * m0 - su * m1 + sv * m2
        let n0: Double = b1 * svv - suv * b2
        let n1: Double = b1 * suv - suu * b2
        let n2: Double = su * b2 - b1 * sv
        let base: Double = b0 * m0 - su * n0 + sv * n1
        let slopeU: Double = s1 * n0 - b0 * m1 + sv * n2
        let slopeV: Double = -s1 * n1 - su * n2 + b0 * m2
        return Plane(base: Float(base / determinant), slopeU: Float(slopeU / determinant), slopeV: Float(slopeV / determinant))
    }
}

private nonisolated enum Palette {
    /// The palette divided by cream.
    private static let nominal: [RGB] = TaoBaukodeGeometry.palette.map { color in
        let cream = TaoBaukodeGeometry.palette[4]
        return RGB(
            r: Float(color.red) / Float(cream.red), g: Float(color.green) / Float(cream.green), b: Float(color.blue) / Float(cream.blue)
        )
    }

    /// What each color should look like, given how dark black is.
    static func expected(_ black: RGB) -> [RGB] {
        nominal.map { color in
            var out = RGB.zero
            for channel in 0..<3 {
                let darkest = nominal[0][channel]
                out[channel] = black[channel] + (color[channel] - darkest) / (1 - darkest) * (1 - black[channel])
            }
            return out
        }
    }

    /// A distance where a common grey offset counts for less than half.
    static func hazeless(_ color: RGB, _ want: RGB) -> Float {
        let sum: Float = color.r + color.g + color.b - want.r - want.g - want.b
        let o = max(0, min(0.35, 0.6 * sum / 3))
        return color.distance(to: RGB(r: want.r + o, g: want.g + o, b: want.b + o))
    }
}

// MARK: - Reading the grid

/// A frame taken for one size and turn.
private nonisolated struct Look {
    /// The mean misfit of the reference cells.
    let cost: Float
    let colors: [RGB]
    let homography: Homography
    let cream: CreamField
    /// The figure's top left one first.
    let corners: Quad
    let format: TaoBaukodeFormat
}

private nonisolated struct GridReading {
    var symbols: [UInt8]
    var confidence: [Float]
    var residual: [Float]
    var cost: Float
}

private nonisolated final class Attempt {
    // The mean misfit of the reference cells: the worst before the frame is refined and after, and one
    // so good that no other size is looked at.
    private static let lookCost: Float = 0.3
    private static let referenceCost: Float = 0.24
    private static let sureCost: Float = 0.06
    // How many counts of cells are considered each way and how many pairs of them; what the scores of a
    // pair must come to, and how far a pair may be behind the best.
    private static let counts = 3
    private static let pairs = 5
    private static let leastScore: Double = 2.5
    private static let scoreGap: Double = 4

    private let memory = Memory()
    private var levels: [Level]
    private let deadline: ContinuousClock.Instant?
    private var tried: [Quad] = []
    private var reading: TaoBaukodeReading?
    /// Samples of every cell divided by cream: 1 is cream, near 0 is black.
    private let patches: UnsafeMutablePointer<Float>
    /// What the 16 symbols look like at every sample point, for both flips: 16 reds, greens and blues.
    private let looks: UnsafeMutablePointer<Float>
    private let costs: UnsafeMutablePointer<Float>
    private let offsets: UnsafeMutablePointer<Float>

    init(_ picture: Level, budget: Duration?) {
        deadline = budget.map { ContinuousClock.now + $0 }
        patches = memory.make(Float.self, 24 * 24 * Grid.count * 3)
        looks = memory.make(Float.self, 2 * Grid.count * 48)
        costs = memory.make(Float.self, 16)
        offsets = memory.make(Float.self, 16 * Grid.zones)
        levels = [picture]
        while let last = levels.last, last.longSide > 200, min(last.width, last.height) >= 16 {
            levels.append(halved(last, memory))
        }
    }

    private var isLate: Bool { deadline.map { ContinuousClock.now > $0 } ?? false }

    func run() -> TaoBaukodeReading? {
        // Look for the frame in a picture of up to 800 px first, then in larger ones.
        var searched = Array(levels.filter { $0.longSide <= 800 }.prefix(1))
        searched += levels.reversed().filter { $0.longSide > 800 && $0.longSide <= 2600 }
        if searched.isEmpty { searched = levels.suffix(1) }
        for level in searched {
            if isLate { return nil }
            search(Search(level))
            if reading != nil { return reading }
        }
        return nil
    }

    private func search(_ search: Search) {
        let scale = search.level.scale
        func up(_ p: Point) -> Point { Point(x: (p.x + 0.5) * scale - 0.5, y: (p.y + 0.5) * scale - 0.5) }
        var leftovers: [(outline: [Pixel], isLight: Bool)] = []
        for pass in Pass.all {
            if isLate { return }
            search.mark(pass)
            for area in search.areas() {
                if isLate { return }
                if area.width >= search.width - 2, area.height >= search.height - 2 { continue }
                let outline = search.outline(area)
                let hull = convexHull(outline, width: search.width)
                if hull.count >= 4, let quad = quad(fromHull: hull), quad.isPlausible(24) {
                    if tryOutline(quad.clockwise.map(up), isLight: pass.isLight) { return }
                }
                leftovers.append((outline, pass.isLight))
            }
        }
        for part in leftovers {
            for quad in search.quadsFromLines(part.outline, isLight: part.isLight) {
                if tryOutline(quad.map(up), isLight: part.isLight) { return }
                if isLate { return }
            }
        }
    }

    /// An outline may be the frame's or the field's, whatever was being looked for.
    private func tryOutline(_ quad: Quad, isLight: Bool) -> Bool { tryQuad(quad, isLight) || tryQuad(quad, !isLight) }

    /// One outline as the frame's outer edge, or as the outer edge of the field around it.
    private func tryQuad(_ outline: Quad, _ isLight: Bool) -> Bool {
        guard var quad = isLight ? levels[0].frameInside(outline) : outline, quad.isFinite else { return false }
        let near = 0.03 * abs(quad.signedArea).squareRoot()
        let isKnown = tried.contains { other in
            (0..<4).allSatisfy { i in (0..<4).contains { other[i].distance(to: quad[$0]) < near } }
        }
        if isKnown { return false }
        // The frame's thickness is not known yet: a few numbers of cells stand for all.
        var support: Double = 0
        var size: (width: Double, height: Double) = (10, 10)
        for count in [10.0, 15, 21] {
            let guess = quad.guessedSize(count)
            let here = levels[0].frameSupport(quad, guess.width, guess.height)
            if here > support {
                support = here
                size = guess
            }
        }
        if support < 0.35 { return false }
        if support < 0.6 {
            // Perhaps the right frame, only not quite in place.
            quad = levels[0].refine(quad, size.width, size.height, reach: 0.35)
            if levels[0].frameSupport(quad, size.width, size.height) < 0.6 { return false }
        }
        tried.append(quad)
        for pass in 0..<2 {
            let (list, seen) = guesses(quad)
            for guess in list {
                readGrid(guess)
                if reading != nil { return true }
                if isLate { return false }
            }
            guard pass == 0, let seen else { return false }
            // A corner that was half a cell off spoils the count of a long side: move the sides, count again.
            let width = Double(seen.width), height = Double(seen.height)
            let cell = quad.cellSize(width, height)
            let moved = level(for: cell, least: 14).refine(quad, width, height, reach: 0.35)
            let most = (0..<4).reduce(0) { max($0, moved[$1].distance(to: quad[$1])) }
            if most < 0.15 * cell { return false }
            quad = moved
        }
        return false
    }

    /// The smallest of the halved pictures in which something of `size` pixels still has `least`.
    private func level(for size: Double, least: Double) -> Level {
        levels.last { size / $0.scale >= least } ?? levels[0]
    }

    /// The sizes and turns a frame may have, the likeliest first, and the likeliest numbers of cells along
    /// its top and its side. The outlines of the cells give the counts, the reference cells decide. A
    /// figure on its side has its height along the frame's top.
    private func guesses(_ quad: Quad) -> ([Look], TaoBaukodeSize?) {
        guard let h = Homography(.unit, quad) else { return ([], nil) }
        let counted = level(for: quad.shortest, least: 170)
        let across = counted.countScores(h, isDown: false).prefix(Self.counts)
        let along = counted.countScores(h, isDown: true).prefix(Self.counts)
        var pairs: [(size: TaoBaukodeSize, score: Double)] = []
        for a in across {
            for b in along { pairs.append((TaoBaukodeSize(width: a.count, height: b.count), a.score + b.score)) }
        }
        pairs.sort { $0.score > $1.score }
        guard let best = pairs.first, best.score >= Self.leastScore else { return ([], nil) }
        var list: [Look] = []
        for pair in pairs.prefix(Self.pairs) {
            if pair.score < Self.leastScore || pair.score < best.score - Self.scoreGap { break }
            let (a, b) = (pair.size.width, pair.size.height)
            let level = self.level(for: quad.cellSize(Double(a), Double(b)), least: 14)
            for turn in 0..<4 {
                let isOnSide = turn % 2 == 1
                guard let format = TaoBaukodeCodec.format(width: isOnSide ? b : a, height: isOnSide ? a : b),
                      let look = lookAtReferences(level, quad.turned(turn), format), look.cost < Self.lookCost else { continue }
                list.append(look)
            }
            if list.contains(where: { $0.cost < Self.sureCost }) { break }
        }
        list.sort { $0.cost < $1.cost }
        // The right one fits far better than the others; those are only tried when it is a close call.
        guard let first = list.first else { return ([], best.size) }
        return (Array(list.filter { $0.cost <= 1.5 * first.cost + 0.02 }.prefix(3)), best.size)
    }

    private func lookAtReferences(_ level: Level, _ corners: Quad, _ format: TaoBaukodeFormat) -> Look? {
        guard let h = Homography(.frame(Double(format.width), Double(format.height)), corners),
              let cream = CreamField(level, h, width: format.width, height: format.height) else { return nil }
        for reference in format.references { sample(level, h, cream, format.width, reference.cell) }
        guard let fit = fitReferences(format) else { return nil }
        return Look(cost: fit.cost, colors: fit.colors, homography: h, cream: cream, corners: corners, format: format)
    }

    private func sample(_ level: Level, _ h: Homography, _ cream: CreamField, _ width: Int, _ cell: Int) {
        let row = Double(cell / width), column = Double(cell % width)
        let white = cream.at(column + 0.5, row + 0.5)
        let r = 1 / white.r, g = 1 / white.g, b = 1 / white.b
        var out = patches + cell * Grid.count * 3
        Grid.places.withUnsafeBufferPointer { places in
            var i = 0
            while i < Grid.count {
                let color = level(h(column + places[i % Grid.side], row + places[i / Grid.side]))
                out[0] = color.r * r
                out[1] = color.g * g
                out[2] = color.b * b
                out += 3
                i &+= 1
            }
        }
    }

    /// The median color of a full square.
    private func squareColor(_ cell: Int) -> RGB {
        let patch = patches + cell * Grid.count * 3
        var out = RGB.zero
        for channel in 0..<3 { out[channel] = median(Grid.plain.map { patch[$0 * 3 + channel] }) }
        return out
    }

    /// How badly the reference cells fit, 0 is best, and the colors they show; nil when nothing is black.
    private func fitReferences(_ format: TaoBaukodeFormat) -> (cost: Float, colors: [RGB])? {
        let seen = format.references.map { (color: Int($0.color), rgb: squareColor($0.cell)) }
        var best: (cost: Float, want: [RGB])?
        for black in seen where black.color == 0 && black.rgb.brightest <= 0.93 {
            let want = Palette.expected(black.rgb)
            let cost = seen.reduce(Float(0)) { $0 + min(0.35, Palette.hazeless($1.rgb, want[$1.color])) }
            if cost < best?.cost ?? .infinity { best = (cost, want) }
        }
        guard let best else { return nil }
        let colors = best.want.enumerated().map { index, want -> RGB in
            let mine = seen.filter { $0.color == index && $0.rgb.distance(to: want) < 0.33 }.map(\.rgb)
            // Of several, those near the one that looks most like it should.
            guard let model = mine.min(by: { $0.distance(to: want) < $1.distance(to: want) }) else { return want }
            let good = mine.filter { $0.distance(to: model) <= 0.15 }
            var sum = RGB.zero
            for color in good { for channel in 0..<3 { sum[channel] += color[channel] / Float(good.count) } }
            return sum
        }
        return (best.cost / Float(seen.count), colors)
    }

    /// Reads the grid of one guess into `reading`.
    private func readGrid(_ guess: Look) {
        let format = guess.format
        let width = Double(format.width), height = Double(format.height)
        let level = self.level(for: guess.corners.cellSize(width, height), least: 14)
        var corners = level.refine(guess.corners, width, height, reach: 0.3)
        corners = level.refine(corners, width, height, reach: 0.14)
        guard let look = lookAtReferences(level, corners, format), look.cost <= Self.referenceCost else { return }
        for cell in 0..<format.cellCount { sample(level, look.homography, look.cream, format.width, cell) }
        // A fifth of the cells is enough to judge the sharpness of a large figure.
        let every = format.cellCount > 100 ? (format.width % 5 == 0 ? 7 : 5) : 1
        var colors = look.colors
        var template = Template.all[0]
        var least = Float.infinity
        for candidate in Template.all {
            let cost = classify(format, colors, candidate, every: every).cost
            if cost < least {
                least = cost
                template = candidate
            }
        }
        for round in 0..<3 {
            if round > 0, isLate { return }
            let read = classify(format, colors, template, every: 1)
            if let found = TaoBaukode.decode(symbols: read.symbols, confidence: read.confidence, format: format) {
                reading = TaoBaukodeReading(content: found.content, size: format.size, corrected: found.corrected, parity: found.parity)
                return
            }
            if round < 2 { colors = relearn(format, colors, read, template) }
        }
    }

    /// Fills `looks` for a template and the colors measured.
    private func prepare(_ template: Template, _ colors: [RGB]) {
        let black = colors[0], cream = colors[4]
        for flip in 0..<2 {
            for point in 0..<Grid.count {
                let out = looks + (flip * Grid.count + point) * 48
                var symbol = 0
                while symbol < 16 {
                    let index = (flip * 4 + symbol % 4) * Grid.count + point
                    let ink = template.ink[index], line = template.line[index]
                    let ground = 1 - ink - line
                    let color = colors[symbol / 4]
                    let r: Float = ground * cream.r + line * black.r + ink * color.r
                    let g: Float = ground * cream.g + line * black.g + ink * color.g
                    let b: Float = ground * cream.b + line * black.b + ink * color.b
                    out[symbol] = r
                    out[symbol + 16] = g
                    out[symbol + 32] = b
                    symbol += 1
                }
            }
        }
    }

    /// The squared difference of a cell from each of the 16 symbols goes to `costs`. Gives the best and
    /// the second, and the best one's misfit before haze is forgiven.
    private func compare(_ cell: Int, _ template: UnsafeBufferPointer<Float>, isOdd: Bool) -> (best: Int, second: Int, plain: Float) {
        var patch = UnsafePointer(patches) + cell * Grid.count * 3
        var look = UnsafePointer(looks) + (isOdd ? Grid.count * 48 : 0)
        let costs = costs, offsets = offsets
        memset(costs, 0, 16 * MemoryLayout<Float>.stride)
        memset(offsets, 0, 16 * Grid.zones * MemoryLayout<Float>.stride)
        Grid.zone.withUnsafeBufferPointer { zones in
            var point = 0
            while point < Grid.count {
                let weight = template[point]
                let r = patch[0], g = patch[1], b = patch[2]
                let offset = offsets + zones[point] &* 16
                var symbol = 0
                while symbol < 16 {
                    let dr = r - look[symbol], dg = g - look[symbol &+ 16], db = b - look[symbol &+ 32]
                    let d: Float = dr * dr + dg * dg + db * db
                    costs[symbol] += weight * (d < 0.25 ? d : 0.25)
                    offset[symbol] += dr + dg + db
                    symbol &+= 1
                }
                patch += 3
                look += 48
                point &+= 1
            }
        }
        // Haze from a reflection adds grey everywhere in a cell: what all its parts share costs less.
        let haze: Float = 0.7
        var best = -1, second = -1
        var plain: Float = 0
        for symbol in 0..<16 {
            var shared: Float = 0.2
            var zone = 0
            while zone < Grid.zones {
                let mean = offsets[zone * 16 + symbol] * Grid.zoneShare[zone]
                if mean < shared { shared = mean }
                zone += 1
            }
            shared = max(0, shared)
            let before = costs[symbol]
            costs[symbol] = max((1 - haze) * before, before - haze * 3 * shared * shared)
            if best < 0 || costs[symbol] < costs[best] {
                second = best
                best = symbol
                plain = before
            } else if second < 0 || costs[symbol] < costs[second] {
                second = symbol
            }
        }
        return (best, second, plain)
    }

    /// Reads every `every`-th cell; the cost is of those.
    private func classify(_ format: TaoBaukodeFormat, _ colors: [RGB], _ template: Template, every: Int) -> GridReading {
        let count = format.cellCount, width = format.width, height = format.height
        prepare(template, colors)
        var references = [Int](repeating: -1, count: count)
        for reference in format.references { references[reference.cell] = Int(reference.color) }
        var read = GridReading(
            symbols: [UInt8](repeating: 0, count: count), confidence: [Float](repeating: 0, count: count),
            residual: [Float](repeating: 0, count: count), cost: 0
        )
        var lead = [Float](repeating: 0, count: count)
        template.weight.withUnsafeBufferPointer { weight in
            for cell in stride(from: 0, to: count, by: every) {
                if references[cell] >= 0 {
                    if every > 1 { continue }
                    // One that does not look like itself says that something covers this place.
                    let off = squareColor(cell).distance(to: colors[references[cell]])
                    lead[cell] = log(0.02 / (off * off + 0.004))
                    continue
                }
                let found = compare(cell, weight, isOdd: (cell / width + cell % width) % 2 == 1)
                read.symbols[cell] = UInt8(found.best)
                read.residual[cell] = found.plain
                // The lead over the runner-up against the misfit that is left.
                lead[cell] = log((costs[found.second] - costs[found.best] + 1e-5) / (found.plain + 0.004))
                read.cost += min(0.05, costs[found.best])
            }
        }
        if every > 1 { return read }
        // What hides one cell usually hides its neighbours: they have a say.
        for row in 0..<height {
            for column in 0..<width {
                let cell = row * width + column
                var around: Float = 0, near: Float = 0
                func ask(_ neighbour: Int) {
                    around += min(2, lead[neighbour])
                    near += 1
                }
                if column + 1 < width { ask(cell + 1) }
                if row + 1 < height { ask(cell + width) }
                if column > 0 { ask(cell - 1) }
                if row > 0 { ask(cell - width) }
                read.confidence[cell] = exp(lead[cell] + 0.5 * around / near)
            }
        }
        return read
    }

    /// Colors measured again on the cells that are surely read: follows tints the references miss.
    private func relearn(_ format: TaoBaukodeFormat, _ colors: [RGB], _ read: GridReading, _ template: Template) -> [RGB] {
        var sums = [RGB](repeating: .zero, count: 5)
        var counts = [Int](repeating: 0, count: 5)
        let references = Set(format.references.map(\.cell))
        for cell in 0..<format.cellCount {
            if references.contains(cell) || read.confidence[cell] < 1.5 || read.residual[cell] > 0.03 { continue }
            let symbol = Int(read.symbols[cell])
            let isOdd = (cell / format.width + cell % format.width) % 2 == 1
            let bank = ((isOdd ? 4 : 0) + symbol & 3) * Grid.count
            let patch = patches + cell * Grid.count * 3
            for i in 0..<Grid.count {
                let ink = template.ink[bank + i], line = template.line[bank + i]
                let which = ink > 0.93 ? symbol >> 2 : 1 - ink - line > 0.93 ? 4 : -1
                if which < 0 { continue }
                counts[which] += 1
                sums[which].r += patch[i * 3]
                sums[which].g += patch[i * 3 + 1]
                sums[which].b += patch[i * 3 + 2]
            }
        }
        return colors.enumerated().map { index, color in
            guard counts[index] >= 60 else { return color }
            var out = RGB.zero
            for channel in 0..<3 { out[channel] = 0.25 * color[channel] + 0.75 * sums[index][channel] / Float(counts[index]) }
            return out
        }
    }
}
