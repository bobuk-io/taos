//
//  TaoLocationCard.swift
//  TaoS
//
//  A shared location in a Mac bubble (docs/protocol.md "Locations"). The Mac only shows locations: a
//  MapKit snapshot of the point in the muted emphasis, light or dark with the window, a pin at the
//  point, the place's name and address when it has them, and the coordinates small. A click opens the
//  point in Apple Maps; the bubble's menu adds Copy Coordinates. MapKit needs no map configuration
//  from the broker, and Apple sees only the area of the snapshot.
//

import AppKit
import MapKit
import SwiftUI

enum TaoLocationActions {
    static let openInMapsTitle = String(localized: "Open in Maps", comment: "Location action: opens the point in Apple Maps")
    static let copyCoordinatesTitle = String(localized: "Copy Coordinates", comment: "Location action: copies the latitude and longitude")

    /// Apple Maps, centred on the point, under the place's name when it has one.
    static func openInMaps(_ location: TaoLocation) {
        let coordinate = location.coordinate
        let item = MKMapItem(location: CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude), address: nil)
        item.name = location.title
        item.openInMaps(launchOptions: [
            MKLaunchOptionsMapCenterKey: NSValue(mkCoordinate: coordinate),
            MKLaunchOptionsMapSpanKey: NSValue(mkCoordinateSpan: TaoLocationSnapshots.span(for: location)),
        ])
    }
}

extension TaoLocation {
    nonisolated var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    /// "52.52191, 13.41321 · ±8 m": the small line under the card's map.
    nonisolated var coordinateLine: String {
        [coordinateText, accuracyMetres.map { String(localized: "±\($0) m", comment: "Accuracy of a shared location, in metres") }]
            .compactMap { $0 }
            .joined(separator: " · ")
    }
}

/// The cards' snapshots by point, size and appearance, for this launch: a chat scrolled back draws its
/// cards at once. A failed snapshot (no network) is tried again the next time the card appears.
@MainActor
enum TaoLocationSnapshots {
    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 120
        return cache
    }()

    static func key(for location: TaoLocation, size: CGSize, dark: Bool) -> String {
        String(format: "%.5f_%.5f_%.0fx%.0f_%@", location.latitude, location.longitude,
               size.width, size.height, dark ? "dark" : "light")
    }

    static func cached(_ key: String) -> NSImage? {
        cache.object(forKey: key as NSString)
    }

    /// A street for a good fix, the neighbourhood for a coarse one.
    nonisolated static func span(for location: TaoLocation) -> MKCoordinateSpan {
        let degrees: CLLocationDegrees = switch location.accuracyM ?? 0 {
        case ..<300: 0.006
        case ..<2_000: 0.025
        default: 0.1
        }
        return MKCoordinateSpan(latitudeDelta: degrees, longitudeDelta: degrees)
    }

    static func snapshot(of location: TaoLocation, size: CGSize, dark: Bool) async -> NSImage? {
        let key = key(for: location, size: size, dark: dark)
        if let image = cached(key) { return image }
        let options = MKMapSnapshotter.Options()
        options.region = MKCoordinateRegion(center: location.coordinate, span: span(for: location))
        options.size = size
        // Muted and without points of interest: on a card this small the pin is the one thing to see.
        let configuration = MKStandardMapConfiguration(emphasisStyle: .muted)
        configuration.pointOfInterestFilter = .excludingAll
        options.preferredConfiguration = configuration
        options.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        guard let snapshot = try? await MKMapSnapshotter(options: options).start() else { return nil }
        cache.setObject(snapshot.image, forKey: key as NSString)
        return snapshot.image
    }
}

/// The card inside a bubble (§4.9's place for a shared item): the map with the pin, then the place
/// and the coordinates. One button: a click opens Apple Maps.
struct TaoLocationCardView: View {
    let location: TaoLocation
    let isOutgoing: Bool
    /// **Stop Sharing** on this account's own running live location, started on a phone
    /// (docs/client.md "Live locations").
    var onStopLive: (() -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme
    @State private var snapshot: NSImage?
    @State private var didFail = false

    private static let mapSize = CGSize(width: 240, height: 140)

    private var isDark: Bool { colorScheme == .dark }

    private var snapshotKey: String {
        TaoLocationSnapshots.key(for: location, size: Self.mapSize, dark: isDark)
    }

    var body: some View {
        let image = snapshot ?? TaoLocationSnapshots.cached(snapshotKey)
        Button {
            TaoLocationActions.openInMaps(location)
        } label: {
            VStack(alignment: .leading, spacing: TaoUIMetrics.space[2]) {
                map(image)
                if location.title != nil || location.address != nil {
                    VStack(alignment: .leading, spacing: 1) {
                        if let title = location.title {
                            Text(title)
                                .font(.headline)
                                .lineLimit(2)
                        }
                        if let address = location.address {
                            Text(address)
                                .font(.caption)
                                .foregroundStyle(captionColor)
                                .lineLimit(2)
                        }
                    }
                }
                Text(location.coordinateLine)
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle(captionColor)
                    .lineLimit(1)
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
            .frame(width: Self.mapSize.width, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .safeAreaInset(edge: .bottom, spacing: TaoUIMetrics.space[2]) {
            if let onStopLive {
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    if location.isLive(at: context.date) {
                        Button(role: .destructive, action: onStopLive) {
                            Text(TaoLiveLocationText.stop)
                                .frame(maxWidth: .infinity)
                        }
                        .controlSize(.regular)
                        .tint(.red)
                        .frame(width: Self.mapSize.width)
                    }
                }
            }
        }
        .help(TaoLocationActions.openInMapsTitle)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(accessibilityLabel))
        .accessibilityHint(Text(TaoLocationActions.openInMapsTitle))
        .accessibilityAddTraits(.isButton)
        .task(id: snapshotKey) {
            guard TaoLocationSnapshots.cached(snapshotKey) == nil else { return }
            let image = await TaoLocationSnapshots.snapshot(of: location, size: Self.mapSize, dark: isDark)
            guard !Task.isCancelled else { return }
            snapshot = image
            didFail = image == nil
        }
    }

    private func map(_ image: NSImage?) -> some View {
        ZStack {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Rectangle()
                    .fill(TaoUIColor.codeBackground(outgoing: isOutgoing))
                if didFail {
                    Text(location.coordinateText)
                        .font(.callout.monospacedDigit())
                }
            }
            Image(systemName: "mappin.circle.fill")
                .font(.system(size: 24))
                .symbolRenderingMode(.palette)
                .foregroundStyle(.white, .red)
                .background(Circle().fill(.white).padding(2))
                .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
        }
        .overlay(alignment: .topLeading) { liveMark }
        .frame(width: Self.mapSize.width, height: Self.mapSize.height)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    /// The **Live** capsule over the map of a running share; grey once it has gone quiet.
    @ViewBuilder
    private var liveMark: some View {
        if location.live != nil {
            TimelineView(.periodic(from: .now, by: 30)) { context in
                if location.isLive(at: context.date) {
                    Label(TaoLiveLocationText.mark, systemImage: "location.fill")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(TaoUIColor.onAccent)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(location.isQuiet(at: context.date) ? Color.gray : TaoUIColor.accent))
                        .padding(6)
                }
            }
        }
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
