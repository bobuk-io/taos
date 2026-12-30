import SwiftUI

/// How many attachments one message may carry (docs/protocol.md "Several attachments"). Every
/// composer refuses the one past it; a message that arrives with more still shows them all.
enum TaoAttachmentLimit {
    static let perMessage = 10
}

/// The photos and videos of one message as a grid (docs/client-ui.md §4.9 "Album"). Every client
/// splits them the same way: rows of two or three tiles, the rows of three last, never a row of one —
/// 4 → 2 + 2, 5 → 2 + 3, 7 → 2 + 2 + 3, 10 → 2 + 2 + 3 + 3.
enum TaoAlbumLayout {
    static let spacing: CGFloat = 2

    static func rows(for count: Int) -> [Int] {
        guard count > 1 else { return count == 1 ? [1] : [] }
        let rowCount = (count + 2) / 3
        // Every row holds two; each tile left over turns one row, from the end, into a three.
        let threes = count - 2 * rowCount
        return Array(repeating: 2, count: rowCount - threes) + Array(repeating: 3, count: threes)
    }
}

/// The grid itself: square tiles that share each row's width, cropped to fill, `spacing` apart.
/// `tile` is handed the item's index in the message's album order.
struct TaoAlbumGrid<Tile: View>: View {
    let count: Int
    let width: CGFloat
    @ViewBuilder let tile: (Int) -> Tile

    var body: some View {
        let rows = TaoAlbumLayout.rows(for: count)
        VStack(spacing: TaoAlbumLayout.spacing) {
            ForEach(Array(rows.enumerated()), id: \.offset) { row, tiles in
                let start = rows.prefix(row).reduce(0, +)
                let side = (width - TaoAlbumLayout.spacing * CGFloat(tiles - 1)) / CGFloat(tiles)
                HStack(spacing: TaoAlbumLayout.spacing) {
                    ForEach(start..<(start + tiles), id: \.self) { index in
                        tile(index)
                            .frame(width: side, height: side)
                            .clipped()
                            .contentShape(Rectangle())
                    }
                }
            }
        }
        .frame(width: width)
    }
}

/// What an album tile shows while its picture is not there yet: the bubble's own tint, so the grid
/// keeps its shape, and a spinner — or, after a failure, a retry glyph.
struct TaoAlbumTilePlaceholder: View {
    var failed = false

    var body: some View {
        ZStack {
            Rectangle().fill(Color.secondary.opacity(0.15))
            if failed {
                Image(systemName: "arrow.clockwise")
                    .foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small)
            }
        }
    }
}
