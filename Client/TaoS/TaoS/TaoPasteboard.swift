//
//  TaoPasteboard.swift
//  TaoS
//
//  What a paste finds on a pasteboard (docs/client.md "Copy and paste of photos and videos"). Reading
//  only: `TaoClientModel.stageClipboardMedia` decides what happens to it. Mac only; the iPhone reads
//  its `UIPasteboard` through item providers.
//

import AppKit
import UniformTypeIdentifiers

enum TaoPastedMedia {
    /// Files a file manager copied, images and videos only.
    case files([URL])
    /// Files an app promises to write once asked (Photos does, for a video).
    case promised([NSFilePromiseReceiver])
    case videos([Blob])
    case images([Blob])
    /// An ordinary text paste: text, no media, or files that are neither images nor videos.
    case nothing

    struct Blob: Equatable {
        let data: Data
        let type: UTType
    }

    static func read(from pasteboard: NSPasteboard) -> TaoPastedMedia {
        // Read as URLs, not as strings: that is what hands a sandboxed app access to the file. Files
        // come before everything else, because Finder also puts each file's icon up as an image.
        let urls = pasteboard.readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] ?? []
        if !urls.isEmpty {
            let media = urls.filter(isMedia)
            return media.isEmpty ? .nothing : .files(media)
        }

        let promised = (pasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self], options: nil)
            as? [NSFilePromiseReceiver] ?? []).filter { receiver in
                receiver.fileTypes.contains { UTType($0).map { $0.conforms(to: .image) || $0.conforms(to: .movie) } ?? false }
            }
        // A promised video usually comes with a still of itself: the video wins.
        let promisesVideo = promised.contains { receiver in
            receiver.fileTypes.contains { UTType($0)?.conforms(to: .movie) ?? false }
        }
        if promisesVideo { return .promised(promised) }

        let items = pasteboard.pasteboardItems ?? []
        let videos = items.compactMap(video(in:))
        if !videos.isEmpty { return .videos(videos) }

        if let first = items.first, !TaoPasteRules.textWinsOverImage(
            typeIdentifiers: first.types.map(\.rawValue),
            text: { first.string(forType: NSPasteboard.PasteboardType($0)) }
        ) {
            let images = items.compactMap(image(in:))
            if !images.isEmpty { return .images(images) }
        }
        return promised.isEmpty ? .nothing : .promised(promised)
    }

    private static func isMedia(_ url: URL) -> Bool {
        let type = (try? url.resourceValues(forKeys: [.contentTypeKey]).contentType)
            ?? UTType(filenameExtension: url.pathExtension)
        return type.map { $0.conforms(to: .image) || $0.conforms(to: .movie) } ?? false
    }

    private static func video(in item: NSPasteboardItem) -> Blob? {
        for raw in item.types {
            guard let type = UTType(raw.rawValue), type.conforms(to: .movie),
                  let data = item.data(forType: raw), !data.isEmpty else { continue }
            return Blob(data: data, type: type)
        }
        return nil
    }

    private static func image(in item: NSPasteboardItem) -> Blob? {
        let typed = item.types.compactMap { raw in UTType(raw.rawValue).map { (raw: raw, type: $0) } }
        for candidate in typed where TaoPasteRules.keptImageTypes.contains(where: candidate.type.conforms(to:)) {
            if let data = item.data(forType: candidate.raw), NSImage(data: data) != nil {
                return Blob(data: data, type: candidate.type)
            }
        }
        for candidate in typed where candidate.type.conforms(to: .image) {
            if let data = item.data(forType: candidate.raw),
               let tiff = NSImage(data: data)?.tiffRepresentation,
               let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                return Blob(data: png, type: .png)
            }
        }
        return nil
    }
}
