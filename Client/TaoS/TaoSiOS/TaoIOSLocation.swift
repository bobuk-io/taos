//
//  TaoIOSLocation.swift
//  TaoSiOS
//
//  One-time locations (docs/protocol.md "Locations", "Maps"): the card a location message shows in its
//  bubble, the full-screen map it opens, and the sheet that shares this iPhone's position. Maps are
//  drawn with MapLibre from the style the broker hands out (`TaoIOSModel.mapStyle(dark:)`): the tiles
//  come from the map provider, which sees the area being viewed and nothing else; the broker never
//  learns which point is drawn. Without a style the card shows the coordinates instead of a map.
//  Apple Maps is opened only by the person's own tap.
//

import CoreLocation
import CryptoKit
import MapKit
import MapLibre
import SwiftUI
import UIKit

// MARK: - Metrics and actions

enum TaoIOSLocationMetrics {
    /// The card's width in a bubble, and its map's height (a phone-width bubble keeps the 240 pt of a
    /// file chip, `TaoIOSMediaMetrics.fileChipWidth`).
    static let cardWidth: CGFloat = 240
    static let mapHeight: CGFloat = 140
    static let mapCornerRadius: CGFloat = 12
    static let pin: CGFloat = 28

    /// A street for a good fix, the neighbourhood for a coarse one: the circle of uncertainty should
    /// fit the card rather than fill it.
    static func zoom(for location: TaoLocation) -> Double {
        switch location.accuracyM ?? 0 {
        case ..<300: 14.5
        case ..<2_000: 13
        default: 11
        }
    }
}

/// The two doors every location has — on the card's sheet, in the bubble's menu and as accessibility
/// actions.
enum TaoIOSLocationActions {
    static let openInMapsTitle = String(localized: "Open in Maps", comment: "Location action: opens the point in Apple Maps")
    static let copyCoordinatesTitle = String(localized: "Copy Coordinates", comment: "Location action: copies the latitude and longitude")

    /// Apple Maps, centred on the point, under the place's name when it has one.
    static func openInMaps(_ location: TaoLocation) {
        let coordinate = location.coordinate
        let item: MKMapItem
        if #available(iOS 26, *) {
            item = MKMapItem(location: CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude), address: nil)
        } else {
            item = MKMapItem(placemark: MKPlacemark(coordinate: coordinate))
        }
        item.name = location.title
        item.openInMaps(launchOptions: [
            MKLaunchOptionsMapCenterKey: NSValue(mkCoordinate: coordinate),
            MKLaunchOptionsMapSpanKey: NSValue(mkCoordinateSpan: MKCoordinateSpan(latitudeDelta: 0.01, longitudeDelta: 0.01)),
        ])
    }

    static func copyCoordinates(_ location: TaoLocation) {
        UIPasteboard.general.string = location.coordinateText
    }
}

extension TaoLocation {
    nonisolated var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    /// "±12 m" when the fix said how good it was.
    nonisolated var accuracyText: String? {
        accuracyMetres.map { String(localized: "±\($0) m", comment: "Accuracy of a shared location, in metres") }
    }

    /// "52.52191, 13.41321 · ±8 m": the small line under a card's map.
    nonisolated var coordinateLine: String {
        [coordinateText, accuracyText].compactMap { $0 }.joined(separator: " · ")
    }

    /// A point that came from this iPhone's position: a fix, rounded as the protocol asks.
    nonisolated init(fix: CLLocation) {
        self.init(
            latitude: fix.coordinate.latitude,
            longitude: fix.coordinate.longitude,
            accuracyM: fix.horizontalAccuracy >= 0 ? fix.horizontalAccuracy : nil,
            capturedAt: Int((fix.timestamp.timeIntervalSince1970 * 1000).rounded())
        )
    }
}

/// One presentation of the full-screen map: a fresh `id` every time, so the same card opens twice.
struct TaoIOSLocationTarget: Identifiable {
    let id = UUID()
    let location: TaoLocation
}

// MARK: - Snapshots

/// A bubble's map: the picture, with no text drawn on it, and the names its style credits
/// (`TaoIOSMapCredits`), which the card writes under it on a line of its own — MapLibre's own
/// attribution does not fit a picture this narrow and came out cut.
final class TaoIOSLocationSnapshot {
    let image: UIImage
    let credits: [String]

    init(image: UIImage, credits: [String]) {
        self.image = image
        self.credits = credits
    }
}

/// The bubble's static maps (`MLNMapSnapshotter`), by point, size and appearance: in memory for this
/// launch and on disk in Caches — the picture and its credits beside it — so a chat scrolled back
/// draws its cards without the network. The style is not in the key — a map is not a record, and a
/// changed style only shows on new cards. A hermetic launch writes nothing to disk. A failed snapshot
/// is not retried for five minutes, so a style that does not load costs one request, not one per row.
@MainActor
final class TaoIOSLocationSnapshots {

    private let memory: NSCache<NSString, TaoIOSLocationSnapshot> = {
        let cache = NSCache<NSString, TaoIOSLocationSnapshot>()
        cache.countLimit = 120
        return cache
    }()
    private var waiters: [String: [CheckedContinuation<TaoIOSLocationSnapshot?, Never>]] = [:]
    /// Retained while it works: a snapshotter that goes away cancels its snapshot.
    private var running: [String: MLNMapSnapshotter] = [:]
    private var failures: [String: Date] = [:]
    private let directory: URL?
    private let store: TaoLocalStore

    init(directory: URL?, store: TaoLocalStore) {
        self.directory = directory
        self.store = store
    }

    static func key(for location: TaoLocation, size: CGSize, scale: CGFloat, dark: Bool) -> String {
        String(format: "%.5f_%.5f_%.0fx%.0f@%.0f_%@", location.latitude, location.longitude,
               size.width, size.height, scale, dark ? "dark" : "light")
    }

    /// The memory cache only: cheap enough for a view body.
    func cached(_ key: String) -> TaoIOSLocationSnapshot? {
        memory.object(forKey: key as NSString)
    }

    func snapshot(of location: TaoLocation, size: CGSize, scale: CGFloat, dark: Bool, style: URL) async -> TaoIOSLocationSnapshot? {
        let key = Self.key(for: location, size: size, scale: scale, dark: dark)
        if let snapshot = cached(key) { return snapshot }
        if let snapshot = await stored(key, scale: scale) {
            memory.setObject(snapshot, forKey: key as NSString)
            return snapshot
        }
        if let failed = failures[key], Date().timeIntervalSince(failed) < 5 * 60 { return nil }
        if running[key] != nil {
            return await withCheckedContinuation { waiters[key, default: []].append($0) }
        }

        let camera = MLNMapCamera(lookingAtCenter: location.coordinate, altitude: 1_000, pitch: 0, heading: 0)
        let options = MLNMapSnapshotOptions(styleURL: style, camera: camera, size: size)
        options.zoomLevel = TaoIOSLocationMetrics.zoom(for: location)
        options.scale = scale
        // No text on the picture: the card credits the map itself (`TaoIOSMapCreditsLine`), from the
        // same sources MapLibre would have drawn. MapLibre's own logo is optional.
        options.showsAttribution = false
        options.showsLogo = false
        let snapshotter = MLNMapSnapshotter(options: options)
        running[key] = snapshotter
        let image: UIImage? = await withCheckedContinuation { continuation in
            snapshotter.start { snapshot, _ in
                continuation.resume(returning: snapshot?.image)
            }
        }
        // The style has loaded by the time the picture is ready, and stays on the snapshotter.
        let credits = TaoIOSMapCredits.names(Self.attributionTitles(of: snapshotter.style))
        let snapshot = image.map { TaoIOSLocationSnapshot(image: $0, credits: credits) }
        running[key] = nil
        if let snapshot {
            memory.setObject(snapshot, forKey: key as NSString)
            failures[key] = nil
            keep(snapshot, key: key)
        } else {
            failures[key] = Date()
        }
        for waiter in waiters.removeValue(forKey: key) ?? [] {
            waiter.resume(returning: snapshot)
        }
        return snapshot
    }

    /// What a loaded style's tile sources credit, in a stable order; empty before it has loaded.
    private static func attributionTitles(of style: MLNStyle?) -> [String] {
        (style?.sources ?? [])
            .compactMap { $0 as? MLNTileSource }
            .sorted { $0.identifier < $1.identifier }
            .flatMap(\.attributionInfos)
            .filter { !$0.isFeedbackLink }
            .map(\.title.string)
    }

    private static let snapshotStorePurpose = "location-snapshot"

    private func fileURL(_ key: String, _ pathExtension: String) -> URL? {
        // Hash coordinates out of on-disk filenames in Caches.
        let hashed = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory?.appendingPathComponent(hashed).appendingPathExtension(pathExtension)
    }

    private func stored(_ key: String, scale: CGFloat) async -> TaoIOSLocationSnapshot? {
        guard let imageURL = fileURL(key, "img.tsl"), let creditsURL = fileURL(key, "credits.tsl") else { return nil }
        let stored: (Data, String)? = await Task.detached(priority: .userInitiated) { [store] in
            guard let image = try? store.read(imageURL, purpose: Self.snapshotStorePurpose),
                  let creditsData = try? store.read(creditsURL, purpose: Self.snapshotStorePurpose),
                  let credits = String(data: creditsData, encoding: .utf8) else { return nil }
            return (image, credits)
        }.value
        guard let (data, credits) = stored, let image = UIImage(data: data, scale: scale) else { return nil }
        return TaoIOSLocationSnapshot(image: image, credits: TaoIOSMapCredits.names(credits.components(separatedBy: "\n")))
    }

    private static let maxDiskEntries = 200

    private func keep(_ snapshot: TaoIOSLocationSnapshot, key: String) {
        guard let directory, let imageURL = fileURL(key, "img.tsl"), let creditsURL = fileURL(key, "credits.tsl"),
              let data = snapshot.image.pngData() else { return }
        let credits = Data(snapshot.credits.joined(separator: "\n").utf8)
        let maxEntries = Self.maxDiskEntries
        Task.detached(priority: .utility) { [store] in
            let fm = FileManager.default
            try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
            try? store.write(data, to: imageURL, purpose: Self.snapshotStorePurpose)
            try? store.write(credits, to: creditsURL, purpose: Self.snapshotStorePurpose)
            Self.pruneDiskCache(in: directory, maxEntries: maxEntries)
        }
    }

    private nonisolated static func pruneDiskCache(in directory: URL, maxEntries: Int) {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        // Remove any legacy unencrypted `.png` / `.credits` files left by older builds.
        for file in urls where file.pathExtension == "png" || file.pathExtension == "credits" {
            try? fm.removeItem(at: file)
        }
        let images = urls.filter { $0.lastPathComponent.hasSuffix(".img.tsl") }
        guard images.count > maxEntries else { return }
        let sorted = images.sorted { lhs, rhs in
            let lDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return lDate < rDate
        }
        for obsolete in sorted.prefix(images.count - maxEntries) {
            try? fm.removeItem(at: obsolete)
            let stem = obsolete.lastPathComponent.replacingOccurrences(of: ".img.tsl", with: ".credits.tsl")
            try? fm.removeItem(at: directory.appendingPathComponent(stem))
        }
    }
}

/// A map's credits, short enough for a card: the names its style's sources credit, without "©",
/// "contributors" or "Data from", each once, OpenStreetMap last — the one credit the map data always
/// needs, so the one a narrow card keeps longest — and OpenStreetMap alone when the style names nobody.
nonisolated enum TaoIOSMapCredits {
    static let openStreetMap = "OpenStreetMap"

    static func names(_ titles: [String]) -> [String] {
        let noise = ["©", "(c)", "(C)", "Copyright", "copyright", "Data from", "data from", "contributors", "Contributors"]
        var seen: Set<String> = []
        var names: [String] = []
        for title in titles {
            var name = title
            for word in noise { name = name.replacingOccurrences(of: word, with: " ") }
            name = name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                .trimmingCharacters(in: CharacterSet(charactersIn: " ,;|·-–—"))
            guard !name.isEmpty, seen.insert(name.lowercased()).inserted else { continue }
            names.append(name)
        }
        let isOpenStreetMap = { (name: String) in name.localizedCaseInsensitiveContains(openStreetMap) }
        names = names.filter { !isOpenStreetMap($0) } + names.filter(isOpenStreetMap)
        return names.isEmpty ? [openStreetMap] : names
    }

    /// The lines a card tries, longest first: every name after one "©", then the middle ones dropped
    /// one by one — the map provider (first) and OpenStreetMap (last) stay longest — then the last
    /// name alone.
    static func lines(_ names: [String]) -> [String] {
        var kept = names.isEmpty ? [openStreetMap] : names
        var lines = ["© " + kept.joined(separator: ", ")]
        while kept.count > 2 {
            kept.remove(at: kept.count - 2)
            lines.append("© " + kept.joined(separator: ", "))
        }
        if kept.count == 2 {
            lines.append("© " + kept[1])
        }
        return lines
    }
}

/// The map's credits under a card's map: one line in the card's caption colour, the longest of
/// `TaoIOSMapCredits.lines` that fits the card — never cut; the shortest is shrunk rather than cut
/// when even it does not fit (the largest Dynamic Type sizes).
private struct TaoIOSMapCreditsLine: View {
    let credits: [String]
    let color: Color

    var body: some View {
        let lines = TaoIOSMapCredits.lines(credits)
        ViewThatFits(in: .horizontal) {
            ForEach(lines.dropLast(), id: \.self) { line in
                Text(line).fixedSize()
            }
            Text(lines.last ?? "")
                .lineLimit(1)
                .minimumScaleFactor(0.5)
        }
        .font(.caption2)
        .foregroundStyle(color)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

// MARK: - The card (in a bubble)

/// A location inside its bubble: the map with a pin at the point — or, without a map style, the
/// coordinates in its place — then the place's name and address when it has them, and the
/// coordinates small. A tap opens the full-screen map (`TaoIOSLocationViewer`); the bubble's menu has
/// Open in Maps and Copy Coordinates.
struct TaoIOSLocationCard: View {
    let model: TaoIOSModel
    let location: TaoLocation
    let isOutgoing: Bool
    /// The bubble's width limit (§4.8.1): a narrow column narrows the card.
    let maxWidth: CGFloat
    /// **Stop Sharing** on this account's own running live location (docs/client.md "Live locations").
    var onStopLive: (() -> Void)? = nil

    @Environment(\.taoIOSMedia) private var media
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale
    @State private var snapshot: TaoIOSLocationSnapshot?
    @State private var didFail = false

    private var width: CGFloat {
        max(160, min(TaoIOSLocationMetrics.cardWidth, maxWidth - TaoUIMetrics.bubblePadding.leading - TaoUIMetrics.bubblePadding.trailing))
    }

    private var mapSize: CGSize {
        CGSize(width: width.rounded(), height: TaoIOSLocationMetrics.mapHeight)
    }

    private var isDark: Bool { colorScheme == .dark }

    private var style: URL? { model.mapStyle(dark: isDark) }

    private var snapshotKey: String {
        TaoIOSLocationSnapshots.key(for: location, size: mapSize, scale: displayScale, dark: isDark)
    }

    var body: some View {
        // Read here, not only in the task: a card scrolled back into view draws its map in the first
        // frame instead of flashing the placeholder.
        let map = snapshot ?? model.scope.locationSnapshots.cached(snapshotKey)
        let hasStyle = style != nil
        Button {
            media.openLocation(location)
        } label: {
            VStack(alignment: .leading, spacing: TaoUIMetrics.space[2]) {
                VStack(spacing: TaoUIMetrics.space[0]) {
                    mapArea(image: map?.image, hasStyle: hasStyle)
                        .overlay(alignment: .topLeading) { liveMark }
                    if let map {
                        TaoIOSMapCreditsLine(credits: map.credits, color: captionColor)
                    }
                }
                if location.title != nil || location.address != nil {
                    TaoIOSLocationPlace(location: location, secondary: captionColor)
                }
                if hasStyle, !didFail {
                    Text(location.coordinateLine)
                        .font(.caption2)
                        .monospacedDigit()
                        .foregroundStyle(captionColor)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                if location.live != nil {
                    TimelineView(.periodic(from: .now, by: 30)) { context in
                        if let line = TaoLiveLocationText.status(of: location, now: context.date) {
                            Text(line)
                                .font(.caption)
                                .foregroundStyle(captionColor)
                                .lineLimit(2)
                        }
                    }
                }
            }
            .frame(width: width, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .safeAreaInset(edge: .bottom, spacing: TaoUIMetrics.space[2]) {
            if let onStopLive, location.isLive() {
                Button(role: .destructive, action: onStopLive) {
                    Text(TaoLiveLocationText.stop)
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .tint(.red)
                .frame(width: width)
            }
        }
        .foregroundStyle(isOutgoing ? TaoUIColor.outgoingText : TaoUIColor.incomingText)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(accessibilityLabel))
        .accessibilityHint(Text(String(localized: "Opens the map", comment: "Accessibility hint of a location card")))
        .accessibilityAddTraits(.isButton)
        .task(id: "\(snapshotKey)|\(hasStyle)") {
            await loadSnapshot()
        }
    }

    @ViewBuilder
    private func mapArea(image: UIImage?, hasStyle: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: TaoIOSLocationMetrics.mapCornerRadius, style: .continuous)
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .overlay { TaoIOSLocationPin() }
            } else if hasStyle, !didFail {
                // Loading: the map's own quiet colour, with the pin already where it will be.
                Rectangle()
                    .fill(TaoUIColor.codeBackground(outgoing: isOutgoing))
                    .overlay { TaoIOSLocationPin() }
            } else {
                TaoIOSLocationPlaceholder(location: location, isOutgoing: isOutgoing)
            }
        }
        .frame(width: mapSize.width, height: mapSize.height)
        .clipShape(shape)
    }

    /// The **Live** capsule over the map of a running share; grey once it has gone quiet.
    @ViewBuilder
    private var liveMark: some View {
        if location.live != nil {
            TimelineView(.periodic(from: .now, by: 30)) { context in
                if location.isLive(at: context.date) {
                    Label(TaoLiveLocationText.mark, systemImage: "location.fill")
                        .font(.caption2.weight(.bold))
                        .labelStyle(.titleAndIcon)
                        .foregroundStyle(TaoUIColor.onAccent)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(location.isQuiet(at: context.date) ? Color.gray : TaoUIColor.accent))
                        .padding(6)
                }
            }
        }
    }

    private func loadSnapshot() async {
        guard let style else {
            snapshot = nil
            didFail = false
            model.refreshMapConfigIfNeeded()
            return
        }
        if let cached = model.scope.locationSnapshots.cached(snapshotKey) {
            snapshot = cached
            return
        }
        let map = await model.scope.locationSnapshots.snapshot(
            of: location, size: mapSize, scale: displayScale, dark: isDark, style: style
        )
        guard !Task.isCancelled else { return }
        snapshot = map
        didFail = map == nil
    }

    private var accessibilityLabel: String {
        let place = [location.title, location.address].compactMap { $0 }.joined(separator: ", ")
        if location.live != nil, let status = TaoLiveLocationText.status(of: location) {
            return [TaoLiveLocationText.mark, location.coordinateLine, status].joined(separator: ", ")
        }
        return place.isEmpty
            ? String(localized: "Location \(location.coordinateLine)", comment: "Accessibility label of a location card without a place name")
            : String(localized: "Location \(place)", comment: "Accessibility label of a location card with a place name")
    }

    private var captionColor: Color {
        isOutgoing ? TaoUIColor.outgoingSecondary : TaoUIColor.incomingSecondary
    }
}

/// The place's name and address, as a card and the full-screen map show them.
private struct TaoIOSLocationPlace: View {
    let location: TaoLocation
    let secondary: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            if let title = location.title {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
            }
            if let address = location.address {
                Text(address)
                    .font(.caption)
                    .foregroundStyle(secondary)
                    .lineLimit(2)
            }
        }
        .multilineTextAlignment(.leading)
    }
}

/// What stands in for the map without a style (docs/protocol.md "Maps"): the coordinates, with the
/// accuracy under them.
private struct TaoIOSLocationPlaceholder: View {
    let location: TaoLocation
    var isOutgoing = false
    var isLarge = false

    var body: some View {
        ZStack {
            Rectangle()
                .fill(isLarge ? AnyShapeStyle(Color(uiColor: .secondarySystemBackground)) : AnyShapeStyle(TaoUIColor.codeBackground(outgoing: isOutgoing)))
            VStack(spacing: TaoUIMetrics.space[2]) {
                Image(systemName: "mappin.and.ellipse")
                    .font(isLarge ? .largeTitle : .title2)
                    .foregroundStyle(TaoUIColor.destructive)
                Text(location.coordinateText)
                    .font(isLarge ? .title3.monospacedDigit() : .callout.monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                if let accuracy = location.accuracyText {
                    Text(accuracy)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(TaoUIMetrics.space[3])
        }
    }
}

/// The pin at the centre of a card's map, where the point is.
private struct TaoIOSLocationPin: View {
    var body: some View {
        Image(systemName: "mappin.circle.fill")
            .font(.system(size: TaoIOSLocationMetrics.pin))
            .symbolRenderingMode(.palette)
            .foregroundStyle(.white, .red)
            .background(Circle().fill(.white).padding(2))
            .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
            .accessibilityHidden(true)
    }
}

// MARK: - The interactive map

/// MapLibre's map view centred on the point, with a pin. Rotation and pitch are off: this is a place
/// to look at, not a globe to turn.
struct TaoIOSMapView: UIViewRepresentable {
    let style: URL
    let location: TaoLocation

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MLNMapView {
        let view = MLNMapView(frame: .zero, styleURL: style)
        view.logoView.isHidden = true
        // Top right: a bottom panel or a sheet's edge would cover the provider's attribution.
        view.attributionButtonPosition = .topRight
        view.automaticallyAdjustsContentInset = false
        view.isRotateEnabled = false
        view.isPitchEnabled = false
        view.compassView.compassVisibility = .hidden
        view.setCenter(location.coordinate, zoomLevel: TaoIOSLocationMetrics.zoom(for: location), animated: false)
        context.coordinator.pin.coordinate = location.coordinate
        context.coordinator.pin.title = location.title
        view.addAnnotation(context.coordinator.pin)
        return view
    }

    func updateUIView(_ view: MLNMapView, context: Context) {
        if view.styleURL != style {
            view.styleURL = style
        }
        let pin = context.coordinator.pin
        if pin.coordinate.latitude != location.latitude || pin.coordinate.longitude != location.longitude {
            pin.coordinate = location.coordinate
            view.setCenter(location.coordinate, zoomLevel: TaoIOSLocationMetrics.zoom(for: location), animated: true)
        }
    }

    final class Coordinator {
        let pin = MLNPointAnnotation()
    }
}

// MARK: - The full-screen map

/// What a card opens: the interactive map with the pin — the coordinates where there is no style —
/// and, in a panel at the bottom, the place, the coordinates with their accuracy and when the fix was
/// taken, Open in Maps and Copy Coordinates.
struct TaoIOSLocationViewer: View {
    let model: TaoIOSModel
    let location: TaoLocation

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var copyCount = 0

    var body: some View {
        NavigationStack {
            Group {
                if let style = model.mapStyle(dark: colorScheme == .dark) {
                    TaoIOSMapView(style: style, location: location)
                        .ignoresSafeArea(edges: .bottom)
                } else {
                    TaoIOSLocationPlaceholder(location: location, isLarge: true)
                        .ignoresSafeArea(edges: .bottom)
                }
            }
            .safeAreaInset(edge: .bottom) { panel }
            .navigationTitle(location.title ?? String(localized: "Location", comment: "Title of a shared location's map"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "Done", comment: "Closes a location's map")) { dismiss() }
                }
            }
        }
        .sensoryFeedback(.success, trigger: copyCount)
        .task { model.refreshMapConfigIfNeeded() }
        .taoIOSDemoStage("location \(location.coordinateText)")
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: TaoUIMetrics.space[4]) {
            if location.title != nil || location.address != nil {
                TaoIOSLocationPlace(location: location, secondary: .secondary)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(location.coordinateLine)
                    .font(.callout.monospacedDigit())
                    .textSelection(.enabled)
                if let captured = location.capturedDate {
                    Text(String(
                        localized: "Taken \(TaoUIDate.fullTimestamp(captured))",
                        comment: "When a shared location's fix was taken"
                    ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            // Side by side while both titles fit on one line each; stacked otherwise (Dynamic Type,
            // and the longer Russian and Ukrainian titles).
            ViewThatFits(in: .horizontal) {
                HStack(spacing: TaoUIMetrics.space[3]) { actionButtons }
                VStack(spacing: TaoUIMetrics.space[3]) { actionButtons }
            }
            .controlSize(.large)
            .labelStyle(.titleOnly)
        }
        .padding(TaoUIMetrics.space[6])
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .padding(.horizontal, TaoUIMetrics.space[5])
        .padding(.bottom, TaoUIMetrics.space[3])
    }

    @ViewBuilder
    private var actionButtons: some View {
        Button {
            TaoIOSLocationActions.openInMaps(location)
        } label: {
            Label(TaoIOSLocationActions.openInMapsTitle, systemImage: "map")
                .lineLimit(1)
                .fixedSize()
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        Button {
            TaoIOSLocationActions.copyCoordinates(location)
            copyCount += 1
        } label: {
            Label(TaoIOSLocationActions.copyCoordinatesTitle, systemImage: "doc.on.doc")
                .lineLimit(1)
                .fixedSize()
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
    }
}

// MARK: - Sharing this iPhone's position

/// One fix of this iPhone's position: When-In-Use permission, then `requestLocation()` — never a
/// stream, never in the background. A hermetic launch (demo, self-test) touches no location service
/// and stands at a fixed point instead.
@Observable
final class TaoIOSLocationFix: NSObject, CLLocationManagerDelegate {
    enum State: Equatable {
        case idle
        case locating
        case located(TaoLocation)
        case denied
        case failed
    }

    private(set) var state: State = .idle
    @ObservationIgnored private var manager: CLLocationManager?

    /// Where a hermetic launch stands: the demo seed's Berlin.
    static let hermeticPoint = TaoLocation(latitude: 52.52, longitude: 13.405, accuracyM: 10)

    var location: TaoLocation? {
        if case let .located(location) = state { return location }
        return nil
    }

    func start() {
        guard !TaoIOSLaunchEnvironment.isHermetic else {
            state = .located(Self.hermeticPoint)
            return
        }
        let manager = self.manager ?? CLLocationManager()
        self.manager = manager
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        state = .locating
        switch manager.authorizationStatus {
        case .notDetermined:
            manager.requestWhenInUseAuthorization()
        case .denied, .restricted:
            state = .denied
        default:
            manager.requestLocation()
        }
    }

    func stop() {
        manager?.delegate = nil
        manager = nil
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor in self.authorizationChanged(status) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let fix = locations.last else { return }
        let location = TaoLocation(fix: fix)
        Task { @MainActor in self.located(location) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // `locationUnknown` is transient: Core Location keeps trying and calls again.
        let isTransient = (error as? CLError)?.code == .locationUnknown
        let isDenied = (error as? CLError)?.code == .denied
        Task { @MainActor in self.failed(denied: isDenied, transient: isTransient) }
    }

    private func authorizationChanged(_ status: CLAuthorizationStatus) {
        guard state == .locating, let manager else { return }
        switch status {
        case .denied, .restricted:
            state = .denied
        case .notDetermined:
            break
        default:
            manager.requestLocation()
        }
    }

    private func located(_ location: TaoLocation) {
        guard manager != nil, location.isValid else { return }
        state = .located(location)
    }

    private func failed(denied: Bool, transient: Bool) {
        guard manager != nil, !transient, location == nil else { return }
        state = denied ? .denied : .failed
    }
}

/// The attach menu's **Location**: finds this iPhone once, shows the point on the map with its
/// accuracy, and sends it only on **Send**. Nothing leaves before that — Cancel sends nothing.
struct TaoIOSShareLocationSheet: View {
    let model: TaoIOSModel
    let contactID: String

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openURL) private var openURL
    @State private var fix = TaoIOSLocationFix()

    var body: some View {
        NavigationStack {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .navigationTitle(String(localized: "Share Location", comment: "Title of the sheet that sends this iPhone's location"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(String(localized: "Cancel", comment: "Closes a sheet without doing anything")) {
                            dismiss()
                        }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button(String(localized: "Send", comment: "Sends the shown location")) {
                            send()
                        }
                        .disabled(fix.location == nil)
                    }
                }
        }
        .presentationDetents([.medium, .large])
        .task {
            model.refreshMapConfigIfNeeded()
            fix.start()
        }
        .onDisappear { fix.stop() }
        .taoIOSDemoStage("shareLocation")
    }

    @ViewBuilder
    private var content: some View {
        switch fix.state {
        case .idle, .locating:
            VStack(spacing: TaoUIMetrics.space[4]) {
                ProgressView()
                Text(String(localized: "Finding your location…", comment: "Share Location while the fix is coming"))
                    .foregroundStyle(.secondary)
            }
        case .denied:
            ContentUnavailableView {
                Label(String(localized: "Location Is Off", comment: "Share Location without permission"), systemImage: "location.slash")
            } description: {
                Text(String(
                    localized: "To share where you are, allow TaoS to use your location in Settings.",
                    comment: "Share Location without permission: what to do"
                ))
            } actions: {
                Button(String(localized: "Open Settings", comment: "Opens the app's page in Settings")) {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
            }
        case .failed:
            ContentUnavailableView {
                Label(String(localized: "Couldn't Find Your Location", comment: "Share Location when no fix came"), systemImage: "location.slash")
            } actions: {
                Button(String(localized: "Try Again", comment: "Asks for a location fix again")) {
                    fix.start()
                }
            }
        case let .located(location):
            VStack(alignment: .leading, spacing: TaoUIMetrics.space[4]) {
                Group {
                    if let style = model.mapStyle(dark: colorScheme == .dark) {
                        TaoIOSMapView(style: style, location: location)
                    } else {
                        TaoIOSLocationPlaceholder(location: location, isLarge: true)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                Text(location.coordinateLine)
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                if model.canShareLiveLocation(in: contactID) {
                    // docs/client.md "Live locations": for 15 minutes, 1 hour, 8 hours or 24 hours.
                    Menu {
                        Section(TaoLiveLocationText.periodTitle) {
                            ForEach(TaoLiveLocationRules.periods, id: \.self) { period in
                                Button(TaoLiveLocationText.period(period)) { shareLive(for: period) }
                            }
                        }
                    } label: {
                        Label(TaoLiveLocationText.share, systemImage: "location.fill")
                            .font(.body.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .accessibilityIdentifier("taos.location.shareLive")
                }
            }
            .padding(TaoUIMetrics.space[6])
        }
    }

    private func send() {
        guard let location = fix.location else { return }
        model.sendLocation(location, to: contactID)
        fix.stop()
        dismiss()
    }

    private func shareLive(for period: TimeInterval) {
        guard let location = fix.location else { return }
        model.startLiveLocation(location, period: period, to: contactID)
        fix.stop()
        dismiss()
    }
}

// MARK: - Live locations (docs/protocol.md "Live locations", docs/client.md "Live locations")

/// One share this iPhone runs: the chat, its live message, when it ends and the last update's `seq`.
nonisolated struct TaoIOSLiveShare: Codable, Hashable, Sendable {
    var contactAccountID: String
    var target: String
    var until: Int
    var seq: Int = 0

    var untilDate: Date { taoSentAtDate(until) }
}

/// A `stopped` this iPhone still has to deliver: a stop made offline still arrives.
nonisolated struct TaoIOSPendingLiveStop: Codable, Hashable, Sendable {
    var contactAccountID: String
    var target: String
    var seq: Int
    var point: TaoLocation?
}

/// The live locations this iPhone shares. A share starts in the foreground (the location sheet), which
/// makes the `CLBackgroundActivitySession` that keeps `CLLocationUpdate.liveUpdates()` running in the
/// background on When In Use — the system shows its location indicator meanwhile. Each fix goes to
/// every running share by `TaoLiveLocationRules.shouldSend`; a share ends at its end time, on **Stop**,
/// or when another device of the account stops it. The shares (ids, times and the last stop's point)
/// are kept per account in a sealed file (`TaoIOSLiveShareStore`, purpose `live-location/<account>`),
/// so a relaunch — in the background, too — picks them up again.
@MainActor
@Observable
final class TaoIOSLiveLocationSharer {
    private(set) var shares: [TaoIOSLiveShare] = []
    @ObservationIgnored weak var host: TaoIOSModel?
    @ObservationIgnored private var pendingStops: [TaoIOSPendingLiveStop] = []
    @ObservationIgnored private var session: CLBackgroundActivitySession?
    @ObservationIgnored private var updates: Task<Void, Never>?
    @ObservationIgnored private var endTimer: Task<Void, Never>?
    @ObservationIgnored private var lastSent: [String: (point: TaoLocation, at: Date)] = [:]
    @ObservationIgnored private var lastFix: TaoLocation?
    @ObservationIgnored private var sending: Set<String> = []
    @ObservationIgnored private var isFlushingStops = false
    @ObservationIgnored private let isHermetic = TaoIOSLaunchEnvironment.isHermetic

    typealias Stored = TaoIOSLiveShareStore.Stored

    func isSharing(_ target: String) -> Bool {
        shares.contains { $0.target == target }
    }

    /// The running share in the chat with this account, if this iPhone runs one.
    func share(with contactAccountID: String) -> TaoIOSLiveShare? {
        shares.last { $0.contactAccountID == contactAccountID && $0.untilDate > Date() }
    }

    func start(contactAccountID: String, target: String, until: Int, point: TaoLocation) {
        shares.removeAll { $0.target == target }
        shares.append(TaoIOSLiveShare(contactAccountID: contactAccountID, target: target, until: until))
        lastSent[target] = (point, Date())
        lastFix = point
        save()
        run()
    }

    /// **Stop Sharing**: the share ends now and its `stopped` goes out.
    func stop(target: String) {
        guard let share = shares.first(where: { $0.target == target }) else { return }
        end(share, sendStop: true)
    }

    /// Another device of the account stopped it (its self-synced `stopped`), or its message was
    /// deleted: it ends here without a word.
    func stoppedElsewhere(target: String) {
        guard let share = shares.first(where: { $0.target == target }) else { return }
        end(share, sendStop: false)
    }

    /// At launch: the shares that have not ended go on; a stop that did not go is sent.
    func resume() {
        guard !isHermetic else { return }
        load()
        shares.removeAll { $0.untilDate <= Date() }
        save()
        flushStops()
        if !shares.isEmpty { run() }
    }

    /// The account went (sign-out, transfer, wipe): everything stops here, nothing is sent.
    func reset() {
        let accountID = host?.account?.accountID
        shares = []
        pendingStops = []
        lastSent = [:]
        halt()
        if !isHermetic, let accountID, let scope = host?.scope {
            TaoIOSLiveShareStore.remove(accountID: accountID, root: scope.layout.root, defaults: scope.defaults)
        }
    }

    private func end(_ share: TaoIOSLiveShare, sendStop: Bool) {
        shares.removeAll { $0.target == share.target }
        let point = lastSent[share.target]?.point
        lastSent[share.target] = nil
        if sendStop {
            let seq = share.seq + 1
            host?.markLiveLocationStopped(contactAccountID: share.contactAccountID, target: share.target, seq: seq, point: point)
            pendingStops.append(TaoIOSPendingLiveStop(contactAccountID: share.contactAccountID, target: share.target, seq: seq, point: point))
            flushStops()
        }
        save()
        if shares.isEmpty { halt() } else { scheduleEnd() }
    }

    private func run() {
        scheduleEnd()
        guard !isHermetic, updates == nil else { return }
        if session == nil { session = CLBackgroundActivitySession() }
        updates = Task { [weak self] in
            do {
                for try await update in CLLocationUpdate.liveUpdates() {
                    guard let self, !Task.isCancelled else { return }
                    self.received(update)
                }
            } catch {
                // The stream ends with the share, or when Core Location gives up; the shares end at
                // their end times either way.
            }
        }
    }

    private func halt() {
        updates?.cancel()
        updates = nil
        session?.invalidate()
        session = nil
        endTimer?.cancel()
        endTimer = nil
        lastFix = nil
    }

    private func received(_ update: CLLocationUpdate) {
        endExpired()
        guard !shares.isEmpty else { return }
        guard let fix = update.location else {
            // Paused because the device is not moving: say so once with the last point.
            if update.stationary, var last = lastFix, last.stationary != true {
                last.stationary = true
                lastFix = last
                consider(last)
            }
            return
        }
        var point = TaoLocation(fix: fix)
        point.stationary = update.stationary
        if fix.course >= 0, fix.courseAccuracy >= 0 { point.headingDeg = fix.course }
        if fix.speed >= 0 { point.speedMps = fix.speed }
        lastFix = point
        consider(point)
    }

    private func consider(_ point: TaoLocation) {
        let now = Date()
        for share in shares where !sending.contains(share.target) {
            let last = lastSent[share.target]
            guard TaoLiveLocationRules.shouldSend(point, last: last?.point, lastSentAt: last?.at, now: now) else { continue }
            send(point, for: share)
        }
        flushStops()
    }

    private func send(_ point: TaoLocation, for share: TaoIOSLiveShare) {
        guard let index = shares.firstIndex(where: { $0.target == share.target }) else { return }
        shares[index].seq += 1
        let seq = shares[index].seq
        save()
        lastSent[share.target] = (point, Date())
        sending.insert(share.target)
        Task { [weak self] in
            _ = await self?.host?.sendLiveLocationUpdate(contactAccountID: share.contactAccountID, target: share.target, seq: seq, point: point)
            self?.sending.remove(share.target)
        }
    }

    private func endExpired() {
        let now = Date()
        for share in shares where share.untilDate <= now {
            end(share, sendStop: true)
        }
    }

    private func scheduleEnd() {
        endTimer?.cancel()
        guard let next = shares.map(\.untilDate).min() else {
            endTimer = nil
            return
        }
        endTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, next.timeIntervalSinceNow)))
            guard !Task.isCancelled else { return }
            self?.endExpired()
        }
    }

    private func flushStops() {
        guard !pendingStops.isEmpty, !isFlushingStops, host != nil else { return }
        isFlushingStops = true
        Task { [weak self] in
            guard let self else { return }
            for stop in self.pendingStops {
                let sent = await self.host?.sendLiveLocationStop(
                    contactAccountID: stop.contactAccountID, target: stop.target, seq: stop.seq, point: stop.point
                ) ?? false
                if sent { self.pendingStops.removeAll { $0.target == stop.target } }
            }
            self.save()
            self.isFlushingStops = false
        }
    }

    private func save() {
        guard !isHermetic, let host, let accountID = host.account?.accountID else { return }
        TaoIOSLiveShareStore.save(Stored(shares: shares, pendingStops: pendingStops), accountID: accountID,
                                  store: host.scope.store, root: host.scope.layout.root, defaults: host.scope.defaults)
    }

    private func load() {
        guard !isHermetic, let host, let accountID = host.account?.accountID,
              let stored = TaoIOSLiveShareStore.load(accountID: accountID, store: host.scope.store, root: host.scope.layout.root,
                                                     defaults: host.scope.defaults) else { return }
        shares = stored.shares
        pendingStops = stored.pendingStops
    }
}

/// Where the live shares are kept (docs/client.md "Local store encryption"): a sealed file per
/// account, `Application Support/TaoS/live-locations/<sha-256 of the account id>.tsl`, purpose
/// `live-location/<account>`. Earlier builds kept them as plaintext JSON in the defaults under
/// `TaoIOSLiveLocationShares.<account>`: read once, sealed, and the old key deleted.
nonisolated enum TaoIOSLiveShareStore {
    struct Stored: Codable, Equatable {
        var shares: [TaoIOSLiveShare]
        var pendingStops: [TaoIOSPendingLiveStop]
    }

    static let legacyDefaultsPrefix = "TaoIOSLiveLocationShares."

    static func purpose(_ accountID: String) -> String { "live-location/\(accountID)" }

    static func fileURL(accountID: String, root: URL) -> URL {
        let name = SHA256.hash(data: Data(accountID.utf8)).map { String(format: "%02x", $0) }.joined()
        return root.appendingPathComponent("live-locations", isDirectory: true).appendingPathComponent("\(name).tsl")
    }

    static func save(_ stored: Stored, accountID: String, store: TaoLocalStore,
                     root: URL, defaults: TaoScopedDefaults) {
        guard let data = try? JSONEncoder().encode(stored) else { return }
        do {
            try store.write(data, to: fileURL(accountID: accountID, root: root), purpose: purpose(accountID))
            defaults.removeObject(forKey: legacyDefaultsPrefix + accountID)
        } catch {
            // No store key (a phone not unlocked since it started): nothing is kept in the clear.
        }
    }

    /// The sealed file; else the defaults of an earlier build, moved into the sealed file.
    static func load(accountID: String, store: TaoLocalStore,
                     root: URL, defaults: TaoScopedDefaults) -> Stored? {
        let url = fileURL(accountID: accountID, root: root)
        if let data = try? store.read(url, purpose: purpose(accountID)),
           let stored = try? JSONDecoder().decode(Stored.self, from: data) {
            return stored
        }
        guard let legacy = defaults.data(forKey: legacyDefaultsPrefix + accountID) else { return nil }
        let stored = try? JSONDecoder().decode(Stored.self, from: legacy)
        if let stored {
            save(stored, accountID: accountID, store: store, root: root, defaults: defaults)
        } else {
            defaults.removeObject(forKey: legacyDefaultsPrefix + accountID)
        }
        return stored
    }

    static func remove(accountID: String, root: URL, defaults: TaoScopedDefaults) {
        try? FileManager.default.removeItem(at: fileURL(accountID: accountID, root: root))
        defaults.removeObject(forKey: legacyDefaultsPrefix + accountID)
    }
}

/// Over the chat while this iPhone shares its location there: "Sharing your location · until 18:40"
/// and **Stop** (docs/client.md "Live locations").
struct TaoIOSLiveLocationBar: View {
    let model: TaoIOSModel
    let contactAccountID: String

    var body: some View {
        if let share = model.liveSharer.share(with: contactAccountID) {
            HStack(spacing: TaoUIMetrics.space[3]) {
                Image(systemName: "location.fill")
                    .foregroundStyle(TaoUIColor.accent)
                    .accessibilityHidden(true)
                Text(TaoLiveLocationText.bar(until: share.untilDate))
                    .font(.footnote)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 0)
                Button(TaoLiveLocationText.stop, role: .destructive) {
                    model.liveSharer.stop(target: share.target)
                }
                .font(.footnote.weight(.semibold))
                .buttonStyle(.borderless)
                .accessibilityIdentifier("taos.liveLocation.stop")
            }
            .padding(.horizontal, TaoUIMetrics.space[4])
            .padding(.vertical, TaoUIMetrics.space[2])
            .background(.bar)
        }
    }
}
