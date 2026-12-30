//
//  TaoBaukodeGeometry.swift
//  TaoS, TaoSiOS
//
//  What a Baukode looks like: the unit is one cell, the grid's top left corner is (0, 0), a black frame
//  lies around the grid and a cream field around the frame. A port of Baukode/src/draw.js. One drawing
//  for the screen and for a saved picture.
//

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

nonisolated enum TaoBaukodeGeometry {
    /// Black, blue, yellow, red, cream.
    static let palette: [(red: UInt8, green: UInt8, blue: UInt8)] = [
        (0x0d, 0x0d, 0x0d), (0x1a, 0x4b, 0xb8), (0xe8, 0xb5, 0x16), (0xe0, 0x3a, 0x1e), (0xf0, 0xec, 0xe6),
    ]
    static let frame: Double = 0.25
    static let field: Double = 0.75
    static let margin: Double = 1
    static let line: Double = 1 / 27
    static let circle: Double = 0.36
    /// The dot in the middle of a reference cell.
    static let dot: Double = 0.14

    /// The corner of a triangle's right angle: 0 top left, 1 top right, 2 bottom right, 3 bottom left.
    static func triangleCorner(shape: Int, isOdd: Bool) -> Int { (isOdd ? 1 : 0) + (shape == 3 ? 2 : 0) }

    private static let triangles: [[CGPoint]] = [
        [CGPoint(x: 0, y: 0), CGPoint(x: 1, y: 0), CGPoint(x: 0, y: 1)],
        [CGPoint(x: 0, y: 0), CGPoint(x: 1, y: 0), CGPoint(x: 1, y: 1)],
        [CGPoint(x: 1, y: 0), CGPoint(x: 1, y: 1), CGPoint(x: 0, y: 1)],
        [CGPoint(x: 0, y: 0), CGPoint(x: 1, y: 1), CGPoint(x: 0, y: 1)],
    ]

    static func color(_ index: UInt8) -> CGColor {
        let value = palette[Int(index)]
        return CGColor(
            srgbRed: CGFloat(value.red) / 255, green: CGFloat(value.green) / 255, blue: CGFloat(value.blue) / 255, alpha: 1
        )
    }

    /// The whole figure with its field, in cells.
    static func outerSize(_ size: TaoBaukodeSize) -> CGSize {
        CGSize(width: Double(size.width) + 2 * margin, height: Double(size.height) + 2 * margin)
    }

    /// Draws with the field's top left corner at (0, 0) and y downwards; `unit` is the size of a cell.
    static func draw(_ figure: TaoBaukodeFigure, in context: CGContext, unit: CGFloat) {
        let outer = outerSize(figure.size)
        context.saveGState()
        defer { context.restoreGState() }
        context.scaleBy(x: unit, y: unit)
        context.setFillColor(color(TaoBaukodeCodec.cream))
        context.fill(CGRect(origin: .zero, size: outer))
        context.translateBy(x: margin, y: margin)
        context.setStrokeColor(color(0))
        context.setLineWidth(line)
        context.setLineJoin(.bevel)
        for (index, cell) in figure.cells.enumerated() {
            draw(cell, row: index / figure.size.width, column: index % figure.size.width, in: context)
        }
        context.setLineWidth(frame)
        context.setLineJoin(.miter)
        context.stroke(CGRect(
            x: -frame / 2, y: -frame / 2, width: Double(figure.size.width) + frame, height: Double(figure.size.height) + frame
        ))
    }

    private static func draw(_ cell: TaoBaukodeCell, row: Int, column: Int, in context: CGContext) {
        let square = CGRect(x: column, y: row, width: 1, height: 1)
        func disk(_ radius: Double) -> CGRect { square.insetBy(dx: 0.5 - radius, dy: 0.5 - radius) }
        func paint(_ rect: CGRect, _ fill: UInt8) {
            context.setFillColor(color(fill))
            context.addRect(rect)
            context.drawPath(using: .fillStroke)
        }
        switch cell {
        case .reference(let fill):
            paint(square, fill)
            context.setFillColor(color(fill == TaoBaukodeCodec.cream ? 0 : TaoBaukodeCodec.cream))
            context.fillEllipse(in: disk(dot))
        case .data(let symbol):
            let shape = Int(symbol & 3)
            let fill = symbol >> 2
            paint(square, shape == 0 ? fill : TaoBaukodeCodec.cream)
            guard shape != 0 else { return }
            context.setFillColor(color(fill))
            if shape == 1 {
                context.addEllipse(in: disk(circle))
            } else {
                let corners = triangles[triangleCorner(shape: shape, isOdd: (row + column) % 2 == 1)]
                context.addLines(between: corners.map { CGPoint(x: $0.x + square.minX, y: $0.y + square.minY) })
                context.closePath()
            }
            context.drawPath(using: .fillStroke)
        }
    }

    /// The figure as a picture whose longer side is at most `pixels`, a whole number of them a cell.
    static func image(_ figure: TaoBaukodeFigure, pixels: Int = 1200) -> CGImage? {
        let outer = outerSize(figure.size)
        let unit = max(8, (CGFloat(pixels) / max(outer.width, outer.height)).rounded(.down))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB), let context = CGContext(
            data: nil, width: Int(outer.width * unit), height: Int(outer.height * unit), bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        context.translateBy(x: 0, y: outer.height * unit)
        context.scaleBy(x: 1, y: -1)
        draw(figure, in: context, unit: unit)
        return context.makeImage()
    }

    static func png(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    // MARK: For the reader's templates

    enum Part { case ink, line, ground }

    /// What a data cell of a shape shows at (x, y) in 0…1.
    static func part(shape: Int, isOdd: Bool, x: Double, y: Double) -> Part {
        let edge = min(min(x, y), min(1 - x, 1 - y))
        if edge < line / 2 { return .line }
        if shape == 0 { return .ink }
        let depth: Double
        if shape == 1 {
            depth = circle - ((x - 0.5) * (x - 0.5) + (y - 0.5) * (y - 0.5)).squareRoot()
        } else {
            depth = triangleDepth(triangleCorner(shape: shape, isOdd: isOdd), x, y)
        }
        if abs(depth) < line / 2 { return .line }
        return depth > 0 ? .ink : .ground
    }

    /// The distance from the triangle's long side, positive inside.
    private static func triangleDepth(_ corner: Int, _ x: Double, _ y: Double) -> Double {
        let distance: Double
        switch corner {
        case 0: distance = 1 - x - y
        case 1: distance = x - y
        case 2: distance = x + y - 1
        default: distance = y - x
        }
        return distance * 0.5.squareRoot()
    }
}
