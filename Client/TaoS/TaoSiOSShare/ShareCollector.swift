//
//  ShareCollector.swift
//  TaoSiOSShare
//
//  What another app shares, copied into the extension's own folder: photos, videos, files, text and
//  links. Nothing whole is held in memory but an image object, which has no file.
//

import ImageIO
import UIKit
import UniformTypeIdentifiers

/// Resumes its continuation with the first answer only.
final class OnceAnswer: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?

    init(_ continuation: CheckedContinuation<Bool, Never>) {
        self.continuation = continuation
    }

    func give(_ value: Bool) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: value)
    }
}

/// Copies one share's items into its inbox directory, in order: files under their own names, and
/// text and links gathered into one text.
struct ShareCollector {
    let directory: URL
    private(set) var files: [TaoShareInbox.File] = []
    private var texts: [String] = []
    /// Whether any item could not be read.
    private(set) var failed = false

    init(directory: URL) {
        self.directory = directory
    }

    var text: String? {
        let joined = texts.joined(separator: "\n")
        return joined.isEmpty ? nil : joined
    }

    mutating func addText(_ value: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        // A link often comes twice, as a URL and as its text.
        guard !trimmed.isEmpty, !texts.contains(trimmed) else { return }
        texts.append(trimmed)
    }

    /// A movie, a photo, a file, a link, text: the first of these the provider has. A file a provider
    /// offers as data goes as that data; a bare text that is no named file goes into the field.
    mutating func collect(_ provider: NSItemProvider) async {
        let types = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
        let isNamedFile = provider.suggestedName.map { !($0 as NSString).pathExtension.isEmpty } ?? false
        do {
            if let movie = types.first(where: { $0.conforms(to: .movie) }) {
                try await copyFile(provider, type: movie)
            } else if types.contains(where: { $0.conforms(to: .image) }) {
                try await copyImage(provider, types: types)
            } else if let data = types.first(where: { $0.conforms(to: .data) && !$0.conforms(to: .text) && !$0.conforms(to: .url) }) {
                try await copyFile(provider, type: data)
            } else if types.contains(where: { $0.conforms(to: .url) }) {
                let url = try await loadURL(provider)
                if url.isFileURL {
                    try copyLocalFile(url, type: types.first { !$0.conforms(to: .url) })
                } else {
                    addText(url.absoluteString)
                }
            } else if types.contains(where: { $0.conforms(to: .text) }), !isNamedFile {
                addText(try await loadText(provider))
            } else if let file = types.first(where: { $0.conforms(to: .data) || $0.conforms(to: .item) }) {
                try await copyFile(provider, type: file)
            }
        } catch {
            failed = true
        }
    }

    // MARK: Files

    /// The file the provider has for `type`, copied while its temporary URL lasts.
    private mutating func copyFile(_ provider: NSItemProvider, type: UTType) async throws {
        let name = try await writeFile(provider, type: type)
        files.append(TaoShareInbox.File(name: name, type: type.identifier))
    }

    /// Writes the file the provider has for `type` into the share's directory; returns its name.
    private func writeFile(_ provider: NSItemProvider, type: UTType) async throws -> String {
        let suggested = provider.suggestedName
        let directory = self.directory
        let taken = Set(files.map(\.name))
        return try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, error in
                guard let url else {
                    continuation.resume(throwing: error ?? CocoaError(.fileReadUnknown))
                    return
                }
                do {
                    let name = TaoShareInbox.uniqueName(Self.filename(suggested: suggested, url: url, type: type), taken: taken)
                    try Self.place(url, at: directory.appendingPathComponent(name))
                    continuation.resume(returning: name)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// A photo as the file of its own format (JPEG, HEIC, PNG…) when the provider has one that
    /// really is a picture; else the picture itself — an image object, as Telegram shares it —
    /// written upright as JPEG, or PNG when it has transparency. The bare "image" type says
    /// nothing of its bytes: for an image object they are an archive of it, not a picture.
    private mutating func copyImage(_ provider: NSItemProvider, types: [UTType]) async throws {
        let formats = types.filter { $0.conforms(to: .image) && $0 != .image && $0.preferredFilenameExtension != nil }
        for type in formats {
            guard let name = try? await writeFile(provider, type: type) else { continue }
            let url = directory.appendingPathComponent(name)
            if Self.isPicture(url) {
                files.append(TaoShareInbox.File(name: name, type: type.identifier))
                return
            }
            try? FileManager.default.removeItem(at: url)
        }
        let (data, type) = try await loadPicture(provider)
        let stem = provider.suggestedName.map { ($0 as NSString).deletingPathExtension }.flatMap { $0.isEmpty ? nil : $0 } ?? "photo"
        let name = TaoShareInbox.uniqueName("\(stem).\(type.preferredFilenameExtension ?? "jpg")", taken: Set(files.map(\.name)))
        try data.write(to: directory.appendingPathComponent(name))
        files.append(TaoShareInbox.File(name: name, type: type.identifier))
    }

    /// Whether the file at `url` decodes as a picture.
    private static func isPicture(_ url: URL) -> Bool {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return false }
        return CGImageSourceGetType(source) != nil && CGImageSourceGetCount(source) > 0
    }

    /// An image object as a file: upright, JPEG when it is opaque, PNG when it has transparency.
    private static func encoded(_ image: UIImage) throws -> (Data, UTType) {
        let alpha = image.cgImage?.alphaInfo ?? .none
        let opaque = [.none, .noneSkipFirst, .noneSkipLast].contains(alpha)
        var upright = image
        if image.imageOrientation != .up {
            let format = UIGraphicsImageRendererFormat()
            format.scale = image.scale
            format.opaque = opaque
            upright = UIGraphicsImageRenderer(size: image.size, format: format).image { _ in
                image.draw(in: CGRect(origin: .zero, size: image.size))
            }
        }
        if opaque, let jpeg = upright.jpegData(compressionQuality: 0.9) { return (jpeg, .jpeg) }
        if let png = upright.pngData() { return (png, .png) }
        throw CocoaError(.fileWriteUnknown)
    }

    /// The picture itself as the bytes of a known format: an image object encoded, or — when the
    /// provider says no more than "image", as UIActivityViewController wraps a UIImage — its legacy
    /// item, which is the object, its bytes, its archive or its file.
    private func loadPicture(_ provider: NSItemProvider) async throws -> (Data, UTType) {
        if provider.canLoadObject(ofClass: UIImage.self), let image = try? await loadImage(provider) {
            return try Self.encoded(image)
        }
        return try await withCheckedThrowingContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.image.identifier) { item, error in
                continuation.resume(with: Result { try Self.picture(from: item, error: error) })
            }
        }
    }

    private static func picture(from item: (any NSSecureCoding)?, error: (any Error)?) throws -> (Data, UTType) {
        if let error { throw error }
        switch item {
        case let image as UIImage:
            return try encoded(image)
        case let data as Data:
            // Bytes of a format any decoder knows go as they are; an archived image object is opened.
            if let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0,
               let identifier = CGImageSourceGetType(source) as String?, let type = UTType(identifier) {
                return (data, type)
            }
            if let image = try? NSKeyedUnarchiver.unarchivedObject(ofClass: UIImage.self, from: data) {
                return try encoded(image)
            }
        case let url as URL where url.isFileURL:
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            return try picture(from: try Data(contentsOf: url) as NSData, error: nil)
        default:
            break
        }
        throw CocoaError(.fileReadCorruptFile)
    }

    private func loadImage(_ provider: NSItemProvider) async throws -> UIImage {
        try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadObject(ofClass: UIImage.self) { object, error in
                if let image = object as? UIImage {
                    continuation.resume(returning: image)
                } else {
                    continuation.resume(throwing: error ?? CocoaError(.fileReadCorruptFile))
                }
            }
        }
    }

    /// A file the sharing app gave by its URL (Files, a document provider).
    private mutating func copyLocalFile(_ url: URL, type: UTType?) throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let fileType = type ?? UTType(filenameExtension: url.pathExtension) ?? .data
        let name = TaoShareInbox.uniqueName(url.lastPathComponent, taken: Set(files.map(\.name)))
        try FileManager.default.copyItem(at: url, to: directory.appendingPathComponent(name))
        files.append(TaoShareInbox.File(name: name, type: fileType.identifier))
    }

    /// The name a file goes under: the one the app suggested, with the extension of its type when
    /// it has none, else the temporary file's own.
    private static func filename(suggested: String?, url: URL, type: UTType) -> String {
        let ext = url.pathExtension.isEmpty ? (type.preferredFilenameExtension ?? "") : url.pathExtension
        guard let suggested, !suggested.trimmingCharacters(in: .whitespaces).isEmpty else {
            return url.lastPathComponent
        }
        if !(suggested as NSString).pathExtension.isEmpty || ext.isEmpty { return suggested }
        return "\(suggested).\(ext)"
    }

    /// Moves the temporary file when it can (a video can be large), copies it otherwise.
    private static func place(_ url: URL, at destination: URL) throws {
        do {
            try FileManager.default.moveItem(at: url, to: destination)
        } catch {
            try FileManager.default.copyItem(at: url, to: destination)
        }
    }

    // MARK: Links and text

    private func loadURL(_ provider: NSItemProvider) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadObject(ofClass: URL.self) { url, error in
                if let url {
                    continuation.resume(returning: url)
                } else {
                    continuation.resume(throwing: error ?? CocoaError(.fileReadUnknown))
                }
            }
        }
    }

    private func loadText(_ provider: NSItemProvider) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadObject(ofClass: String.self) { text, error in
                if let text {
                    continuation.resume(returning: text)
                } else {
                    continuation.resume(throwing: error ?? CocoaError(.fileReadUnknown))
                }
            }
        }
    }
}
