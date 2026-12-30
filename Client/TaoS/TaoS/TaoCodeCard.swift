//
//  TaoCodeCard.swift
//  TaoS, TaoSiOS
//
//  A code to be scanned, on its white card: a Baukode, or the QR code for what does not fit into one
//  (docs/protocol.md "Baukode", "What stays a QR code").
//

import SwiftUI

/// Icons of a Baukode; SF Symbols has none of its own.
enum TaoCodeSymbol {
    static let baukode = "square.on.circle"
    static let scan = "viewfinder"
}

/// How a text is shown to a camera.
enum TaoCodePicture {
    case baukode(TaoBaukodeFigure)
    case qrCode(String)

    /// Nil for an empty text only. `server`: for a contact's link, the server of the account it is of.
    init?(_ text: String, server: String? = nil) {
        guard !text.isEmpty else { return nil }
        // The v1 transfer link: old clients read it, and it is too long anyway.
        let isTransferV1 = text.hasPrefix("taos://transfer-account")
        let mark = server.map(Self.serverMark) ?? 0
        if !isTransferV1, let figure = try? TaoBaukode.encode(text, mark: mark) {
            self = .baukode(figure)
        } else {
            self = .qrCode(text)
        }
    }

    /// A contact's own code. The link of the server's answer is what is copied and shared; the figure has
    /// the short form of it, with the mark of the server it is on.
    init?(contact bundle: ContactBundleResponsePayload, server: String) {
        self.init("taos://contact-bundle/\(bundle.code)", server: server)
    }

    static func serverMark(_ server: String) -> UInt8 {
        TaoBaukode.serverMark(TaoServerAddress.normalized(server) ?? server)
    }

    /// For Share and Save. One entry is kept: a view asks again on every pass of its body.
    var image: CGImage? {
        switch self {
        case .baukode(let figure):
            if let last = Self.last, last.figure == figure { return last.image }
            guard let image = TaoBaukodeGeometry.image(figure) else { return nil }
            Self.last = (figure, image)
            return image
        case .qrCode(let text):
            #if os(macOS)
            return QRCodeRenderer.image(from: text)?.cgImage(forProposedRect: nil, context: nil, hints: nil)
            #else
            return TaoIOSQRCodeRenderer.image(from: text)?.cgImage
            #endif
        }
    }

    private static var last: (figure: TaoBaukodeFigure, image: CGImage)?
}

/// The figure as shapes, crisp at any size, in its own colors in light and dark.
struct TaoBaukodeView: View {
    let figure: TaoBaukodeFigure

    var body: some View {
        let outer = TaoBaukodeGeometry.outerSize(figure.size)
        Canvas { context, size in
            context.withCGContext { drawing in
                let unit = min(size.width / outer.width, size.height / outer.height)
                TaoBaukodeGeometry.draw(figure, in: drawing, unit: unit)
            }
        }
        .aspectRatio(outer.width / outer.height, contentMode: .fit)
    }
}

/// The white card of every code: white in both appearances. A Baukode brings its own cream field, for a
/// QR code the card is the quiet zone.
struct TaoCodeCard: View {
    let picture: TaoCodePicture
    /// The picture's longer side; a narrow screen may make it smaller.
    let side: CGFloat
    var padding: CGFloat = 16
    let label: Text

    var body: some View {
        code
            .frame(maxWidth: side, maxHeight: side)
            .accessibilityElement()
            .accessibilityLabel(label)
            .accessibilityAddTraits(.isImage)
            .padding(padding)
            .background(TaoUIColor.qrCard, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .shadow(color: .black.opacity(0.08), radius: 12, y: 4)
            // §6.1 Smart Invert: neither code can be read inverted.
            .accessibilityIgnoresInvertColors()
    }

    @ViewBuilder private var code: some View {
        switch picture {
        case .baukode(let figure):
            TaoBaukodeView(figure: figure)
        case .qrCode:
            if let image = picture.image {
                Image(decorative: image, scale: 1)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
            }
        }
    }
}
