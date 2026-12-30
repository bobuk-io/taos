//
//  TaoShareInbox.swift
//  TaoSiOSShare + TaoSiOS
//
//  The hand-over between the Share extension and the app (docs/client.md "Sharing into TaoS").
//  The extension gathers what was shared in its own temporary folder, seals each file into one
//  directory of the App Group's inbox under the store key (`share/<uuid>/<name>`, docs/client.md
//  "Local store encryption") and seals the manifest last; the app picks a chat for it, opens and
//  stages it there and removes the directory — within a day at most, if nobody ever does.
//

import Foundation

nonisolated enum TaoShareInbox {
    /// Shared by the app and its Share extension: `TAO_APP_GROUP` of Config/TaoS.xcconfig, in the
    /// Info.plist and the entitlements of both.
    static let appGroup = (Bundle.main.object(forInfoDictionaryKey: "TaoAppGroup") as? String) ?? ""
    /// How long an unclaimed share is kept before the app sweeps it.
    static let lifetime: TimeInterval = 24 * 60 * 60

    /// One file of a share, in the order it was shared, under its own name in the share's directory.
    nonisolated struct File: Codable, Hashable, Sendable {
        /// The file's name in the share's directory, which is also the name it is sent under.
        var name: String
        /// Its uniform type, as the sharing app said it.
        var type: String
    }

    /// What one share holds: files, and the text and links that came with them.
    nonisolated struct Manifest: Codable, Hashable, Sendable {
        var version = 1
        var created: Date
        var files: [File]
        var text: String?
        /// The chat already chosen for it in the share sheet.
        var chat: String?
    }

    /// One share as the app finds it: its id, its directory and what it holds.
    nonisolated struct Share: Hashable, Sendable {
        var id: String
        var directory: URL
        var manifest: Manifest

        /// The sealed file, `<name>.tsl`.
        func url(of file: File) -> URL {
            directory.appendingPathComponent(sealedName(file.name), isDirectory: false)
        }

        func purpose(of file: File) -> String {
            TaoShareInbox.purpose(id: id, name: file.name)
        }
    }

    static let manifestName = "manifest.json"

    /// The purpose a shared file is sealed under (docs/client.md "Local store encryption").
    static func purpose(id: String, name: String) -> String {
        "share/\(id)/\(name)"
    }

    static func sealedName(_ name: String) -> String {
        name + "." + TaoLocalSeal.fileExtension
    }

    /// `…/SharedInbox` in the App Group container, or nil when the entitlement is missing.
    static var root: URL? {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: appGroup)?
            .appendingPathComponent("SharedInbox", isDirectory: true)
    }

    /// `taos://share/<id>`: the link the extension opens the app with.
    static func link(for id: String) -> URL {
        URL(string: "taos://share/\(id)")!
    }

    /// The share id of a `taos://share/<id>` link; nil for any other link. An empty id means "look
    /// in the inbox".
    static func id(fromLink url: URL) -> String? {
        guard url.scheme?.lowercased() == "taos", url.host?.lowercased() == "share" else { return nil }
        let id = url.pathComponents.first { $0 != "/" } ?? ""
        return isValidID(id) ? id : ""
    }

    /// A share id is a UUID: nothing else may name a directory of the inbox.
    static func isValidID(_ id: String) -> Bool {
        UUID(uuidString: id) != nil
    }

    /// A new, empty directory for a share being written.
    static func makeDirectory() throws -> (id: String, directory: URL) {
        guard let root else { throw CocoaError(.fileNoSuchFile) }
        let id = UUID().uuidString
        let directory = root.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return (id, directory)
    }

    /// A new, empty folder in this process's own temporary directory, where the extension gathers
    /// the plaintext before it seals it into the inbox.
    static func makeStagingDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TaoSShareStaging", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// Seals every file of the manifest from `staging` into the share's directory, then the
    /// manifest — which is what makes the share visible to the app: a directory without one is a
    /// share still being written, or one whose writer died.
    static func commit(_ manifest: Manifest, id: String, in directory: URL, staging: URL,
                       store: TaoLocalStore) throws {
        for file in manifest.files {
            try store.sealFile(staging.appendingPathComponent(file.name, isDirectory: false),
                               to: directory.appendingPathComponent(sealedName(file.name), isDirectory: false),
                               purpose: purpose(id: id, name: file.name))
        }
        try store.write(JSONEncoder().encode(manifest), to: directory.appendingPathComponent(sealedName(manifestName)),
                        purpose: purpose(id: id, name: manifestName))
    }

    /// The share `id`, when it is complete, still here and opens under the store key.
    static func share(id: String, store: TaoLocalStore) -> Share? {
        guard isValidID(id), let root else { return nil }
        let directory = root.appendingPathComponent(id, isDirectory: true)
        guard let data = try? store.read(directory.appendingPathComponent(sealedName(manifestName)),
                                         purpose: purpose(id: id, name: manifestName)),
              let manifest = try? JSONDecoder().decode(Manifest.self, from: data) else { return nil }
        return Share(id: id, directory: directory, manifest: manifest)
    }

    /// The plaintext of one shared file (sealed at `url` under `purpose`) as the file `destination`.
    static func open(_ url: URL, purpose: String, to destination: URL, store: TaoLocalStore) throws {
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try store.openFile(url, to: destination, purpose: purpose)
    }

    /// Every complete share, oldest first.
    static func pending(store: TaoLocalStore) -> [Share] {
        guard let root,
              let ids = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return [] }
        return ids.compactMap { share(id: $0, store: store) }.sorted { $0.manifest.created < $1.manifest.created }
    }

    static func remove(id: String) {
        guard isValidID(id), let root else { return }
        try? FileManager.default.removeItem(at: root.appendingPathComponent(id, isDirectory: true))
    }

    /// Removes what nobody claimed within `lifetime`, and anything in the inbox that is not a share.
    static func sweep(now: Date = Date()) {
        guard let root,
              let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return }
        for name in names {
            let url = root.appendingPathComponent(name)
            let created = (try? url.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
            if !isValidID(name) || now.timeIntervalSince(created) > lifetime {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    /// `name` made safe to be a file name in a share's directory, and unlike every name in `taken`:
    /// no path, no leading dot, and a number before the extension when it is already there.
    static func uniqueName(_ name: String, taken: Set<String>) -> String {
        var base = (name as NSString).lastPathComponent
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasPrefix(".") { base.removeFirst() }
        if base.isEmpty || base == manifestName { base = "file" }
        guard taken.contains(base) else { return base }
        let stem = (base as NSString).deletingPathExtension
        let ext = (base as NSString).pathExtension
        var index = 2
        while true {
            let candidate = ext.isEmpty ? "\(stem)-\(index)" : "\(stem)-\(index).\(ext)"
            if !taken.contains(candidate) { return candidate }
            index += 1
        }
    }
}
