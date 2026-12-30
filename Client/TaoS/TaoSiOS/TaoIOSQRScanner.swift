//
//  TaoIOSQRScanner.swift
//  TaoSiOS
//
//  The scanner cover (design-spec §4.5.2) and the QR code renderer (I-QR-04).
//
//  Step I6 turned the chromeless sheet of I-QR-01 into a **full-screen cover** with a viewfinder, a
//  ✕ and a torch, and gave the denied case the room UX-58 asked for — the pre-redesign scanner showed
//  a black rectangle with no message when camera access was refused, and no way out but a swipe. The
//  capture logic itself is kept: `didScan` guarantees one callback, the session
//  is stopped **before** the callback and `isScanningQRCode` is cleared before `handleScannedCode`
//  (the one-shot flow of I-QR-03). What is new is the relayout in `layoutSubviews` (rotation) and the
//  stop on disappear, which the old view left running.
//
//  Baukodes are read from the camera's frames, QR codes (older clients) by the system; the first wins.
//

import AVFoundation
import Combine
import CoreImage.CIFilterBuiltins
import Foundation
import PhotosUI
import Speech
import SwiftUI
import Textual
import UIKit
import UniformTypeIdentifiers
import UserNotifications

/// What the cover can be doing right now.
enum TaoIOSScannerState: Equatable {
    case scanning
    /// Camera access was refused or is restricted (UX-58).
    case denied
    /// The device has no camera at all — the simulator, and an iPad with the camera disabled by a
    /// profile. Not in §4.5.2, which names only "denied/restricted", but the alternative is the black
    /// rectangle the redesign is removing; recorded as a deviation in the step report.
    case unavailable
}

/// The scanner as the user sees it (§4.5.2): the camera under a dimmed surround, a 260 pt viewfinder
/// with white corner brackets, ✕ and torch as 44 pt glass circles, and one line of instruction.
struct TaoIOSQRScannerCover: View {
    var onScan: (TaoScannedCode) -> Void
    var onClose: () -> Void

    /// Resolved before the first body pass, not in `onAppear`: the denied and unavailable rooms are
    /// what the cover shows *instead of* the camera, so building the capture view first and swapping
    /// it out a frame later would flash a black rectangle — the very thing UX-58 is about.
    @State private var state: TaoIOSScannerState = TaoIOSScannerTorch.initialState()
    @State private var isTorchOn = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            switch state {
            case .scanning:
                camera
            case .denied, .unavailable:
                unavailable
            }

            VStack {
                HStack {
                    TaoIOSScannerCircleButton(
                        systemImage: "xmark",
                        label: String(localized: "Close", comment: "Scanner button"),
                        action: onClose
                    )
                    Spacer()
                    if state == .scanning, TaoIOSScannerTorch.isAvailable {
                        TaoIOSScannerCircleButton(
                            systemImage: isTorchOn ? "flashlight.on.fill" : "flashlight.off.fill",
                            label: isTorchOn
                                ? String(localized: "Turn Off Torch", comment: "Scanner button")
                                : String(localized: "Turn On Torch", comment: "Scanner button")
                        ) {
                            isTorchOn = TaoIOSScannerTorch.toggle(on: !isTorchOn)
                        }
                    }
                }
                .padding(.horizontal, TaoUIMetrics.space[6])
                .padding(.top, TaoUIMetrics.space[5])
                Spacer()
            }
        }
        .preferredColorScheme(.dark)
        .taoIOSDemoStage("scanner \(stageName)")
        .onDisappear {
            if isTorchOn { _ = TaoIOSScannerTorch.toggle(on: false) }
        }
    }

    private var stageName: String {
        switch state {
        case .scanning: return "scanning"
        case .denied: return "denied"
        case .unavailable: return "unavailable"
        }
    }

    private var camera: some View {
        ZStack {
            TaoIOSQRScannerView(
                onScan: onScan,
                onStateChange: { state = $0 }
            )
            .ignoresSafeArea()

            // The dimmed surround and its brackets are **one** layout (step F): the wash is the base,
            // the punched hole is its mask and the brackets are its overlay, so all three are centred
            // in the same frame and `.ignoresSafeArea()` moves them together. They used to be two
            // siblings of this `ZStack` — the wash full-screen, the brackets inside the safe area —
            // so the clear window sat off the brackets by half the difference of the two insets
            // (~12 pt on an iPhone, ~2 pt on an iPad), which is a different amount on every device.
            Color.black.opacity(0.45)
                .reverseMask {
                    TaoIOSScannerMetrics.window
                }
                .overlay {
                    TaoIOSScannerViewfinder()
                }
                .ignoresSafeArea()
                .accessibilityHidden(true)

            VStack {
                Spacer()
                Text("Point at a TaoS Baukode")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, TaoUIMetrics.space[8])
                    .padding(.bottom, TaoUIMetrics.space[9])
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(String(
            localized: "Point at a TaoS Baukode",
            comment: "Accessibility label of the scanner viewfinder"
        )))
    }

    private var unavailable: some View {
        VStack(spacing: TaoUIMetrics.space[6]) {
            if state == .denied {
                // §4.5.2 asks for "message + **Open Settings** + ✕". The action goes in the view's own
                // `actions:` closure, not beside it in the stack: `ContentUnavailableView` expands to
                // the room it is given, so a sibling button was pushed to the bottom screen edge while
                // the message sat mid-screen (fix round 3, `ios-I6-scanner-denied2`).
                ContentUnavailableView {
                    Label("Camera Access Needed", systemImage: "camera")
                } description: {
                    Text("Allow camera access in Settings to scan codes. You can also close this and choose the code from Photos.")
                } actions: {
                    Button(String(localized: "Open Settings", comment: "Scanner denied action")) {
                        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
                        UIApplication.shared.open(url)
                    }
                    .taoProminentButtonStyle()
                    .controlSize(.large)
                }
            } else {
                ContentUnavailableView(
                    "Camera Unavailable",
                    systemImage: "camera",
                    description: Text("This device has no camera. Close this and choose the code from Photos or Files.")
                )
            }
        }
        .padding(.horizontal, TaoUIMetrics.space[8])
    }
}

/// One 44 pt glass circle of the scanner chrome (§4.5.2: "glass circles 44 pt (18: material)").
struct TaoIOSScannerCircleButton: View {
    var systemImage: String
    var label: String
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: TaoUIMetrics.minHitTarget, height: TaoUIMetrics.minHitTarget)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .taoGlass(Circle())
        .accessibilityLabel(Text(label))
    }
}

/// The one set of numbers the punched hole and the brackets both read (§4.5.2), so the clear window
/// cannot drift out of the brackets again.
enum TaoIOSScannerMetrics {
    static let side: CGFloat = 260
    static let cornerRadius: CGFloat = 24
    static let strokeWidth: CGFloat = 4

    /// The clear window itself — the shape that is punched out of the wash and that the brackets sit on.
    static var window: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .frame(width: side, height: side)
    }
}

/// The 260 pt frame with the four white corner brackets.
struct TaoIOSScannerViewfinder: View {
    var body: some View {
        TaoIOSScannerBrackets(cornerRadius: TaoIOSScannerMetrics.cornerRadius)
            .stroke(
                Color.white,
                style: StrokeStyle(lineWidth: TaoIOSScannerMetrics.strokeWidth, lineCap: .round)
            )
            .frame(width: TaoIOSScannerMetrics.side, height: TaoIOSScannerMetrics.side)
            .accessibilityHidden(true)
    }
}

/// Four L-shaped corners of a 24 pt-radius rounded square.
struct TaoIOSScannerBrackets: Shape {
    var cornerRadius: CGFloat = 24
    var armLength: CGFloat = 34

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let r = cornerRadius
        let a = armLength

        // Top-left
        path.move(to: CGPoint(x: rect.minX, y: rect.minY + r + a))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
        path.addArc(
            center: CGPoint(x: rect.minX + r, y: rect.minY + r),
            radius: r,
            startAngle: .degrees(180),
            endAngle: .degrees(270),
            clockwise: false
        )
        path.addLine(to: CGPoint(x: rect.minX + r + a, y: rect.minY))

        // Top-right
        path.move(to: CGPoint(x: rect.maxX - r - a, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
        path.addArc(
            center: CGPoint(x: rect.maxX - r, y: rect.minY + r),
            radius: r,
            startAngle: .degrees(270),
            endAngle: .degrees(0),
            clockwise: false
        )
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + r + a))

        // Bottom-right
        path.move(to: CGPoint(x: rect.maxX, y: rect.maxY - r - a))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
        path.addArc(
            center: CGPoint(x: rect.maxX - r, y: rect.maxY - r),
            radius: r,
            startAngle: .degrees(0),
            endAngle: .degrees(90),
            clockwise: false
        )
        path.addLine(to: CGPoint(x: rect.maxX - r - a, y: rect.maxY))

        // Bottom-left
        path.move(to: CGPoint(x: rect.minX + r + a, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX + r, y: rect.maxY))
        path.addArc(
            center: CGPoint(x: rect.minX + r, y: rect.maxY - r),
            radius: r,
            startAngle: .degrees(90),
            endAngle: .degrees(180),
            clockwise: false
        )
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - r - a))

        return path
    }
}

/// The torch, kept out of the view so the cover holds no `AVCaptureDevice`.
enum TaoIOSScannerTorch {
    static var isAvailable: Bool {
        AVCaptureDevice.default(for: .video)?.hasTorch ?? false
    }

    /// Returns the state the torch actually ended in.
    @discardableResult
    static func toggle(on: Bool) -> Bool {
        guard let device = AVCaptureDevice.default(for: .video), device.hasTorch else { return false }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            device.torchMode = on ? .on : .off
            return on
        } catch {
            return false
        }
    }

    /// What the cover shows before the capture session has answered: the authorization state, plus
    /// "this device has no camera" for the simulator and for a camera-less iPad.
    static func initialState() -> TaoIOSScannerState {
        #if DEBUG
        // `-TaoSDemoStage scannerDenied`: the UX-58 room. A simulator has no camera to refuse, so
        // the only way to photograph the state that fix exists for is to name it.
        if TaoIOSDemoLaunchOptions.current?.stage == .scannerDenied { return .denied }
        // `-TaoSDemoStage scannerViewfinder` (step F): the scanning room, whose dim + brackets a
        // camera-less simulator cannot otherwise reach.
        if TaoIOSDemoLaunchOptions.current?.stage == .scannerViewfinder { return .scanning }
        #endif
        guard AVCaptureDevice.default(for: .video) != nil else { return .unavailable }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .denied, .restricted:
            return .denied
        default:
            return .scanning
        }
    }
}

struct TaoIOSQRScannerView: UIViewControllerRepresentable {
    var onScan: (TaoScannedCode) -> Void
    var onStateChange: (TaoIOSScannerState) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onScan: onScan, onStateChange: onStateChange)
    }

    func makeUIViewController(context: Context) -> UIViewController {
        let controller = TaoIOSScannerController()
        controller.view.backgroundColor = .black
        #if DEBUG
        // `-TaoSDemoStage scannerViewfinder` (step F): a hermetic launch has no camera feed, and a
        // 45 % black wash over a black view is still black — so the punched clear window would be
        // invisible in a shot and the alignment it is captured to prove unprovable. A flat light
        // ground stands in for the picture; nothing here touches a capture device.
        if TaoIOSDemoLaunchOptions.current?.stage == .scannerViewfinder {
            controller.view.backgroundColor = UIColor(white: 0.82, alpha: 1)
        }
        #endif
        context.coordinator.configure(in: controller)
        controller.onDeinit = { [weak coordinator = context.coordinator] in
            coordinator?.stop()
        }
        return controller
    }

    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {}

    static func dismantleUIViewController(_ uiViewController: UIViewController, coordinator: Coordinator) {
        // Kept promise of §4.5.2: the session stops when the cover goes away, where the pre-redesign
        // sheet left it running until the object was collected.
        coordinator.stop()
    }

    final class Coordinator: NSObject, AVCaptureMetadataOutputObjectsDelegate {
        private let onScan: (TaoScannedCode) -> Void
        private let onStateChange: (TaoIOSScannerState) -> Void
        private let session = AVCaptureSession()
        /// Starts and stops the session, in the order they were asked for.
        private let sessionQueue = DispatchQueue(label: "taos.scanner.session", qos: .userInitiated)
        private var frames: TaoIOSBaukodeFrames?
        private var didScan = false

        init(onScan: @escaping (TaoScannedCode) -> Void, onStateChange: @escaping (TaoIOSScannerState) -> Void) {
            self.onScan = onScan
            self.onStateChange = onStateChange
        }

        func configure(in controller: TaoIOSScannerController) {
            // A hermetic launch (DEBUG demo, XCTest host) never asks for camera access: the prompt is
            // a system alert on a screenshot, and demo mode touches no device (plan §0.3).
            guard !TaoIOSLaunchEnvironment.isHermetic else {
                #if DEBUG
                // The one stage that wants the scanning room (step F) keeps it: reporting
                // `.unavailable` here would swap the viewfinder out from under the shot.
                if TaoIOSDemoLaunchOptions.current?.stage == .scannerViewfinder { return }
                #endif
                onStateChange(.unavailable)
                return
            }
            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .authorized:
                start(in: controller)
            case .notDetermined:
                AVCaptureDevice.requestAccess(for: .video) { [weak self, weak controller] granted in
                    guard let self else { return }
                    DispatchQueue.main.async {
                        guard granted, let controller else {
                            self.onStateChange(.denied)
                            return
                        }
                        self.start(in: controller)
                    }
                }
            default:
                // UX-58: say so, and offer a way out — this used to be a black screen.
                onStateChange(.denied)
            }
        }

        private func start(in controller: TaoIOSScannerController) {
            guard let device = AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: device),
                  setUp(with: input) else {
                onStateChange(.unavailable)
                return
            }

            let preview = AVCaptureVideoPreviewLayer(session: session)
            preview.videoGravity = .resizeAspectFill
            preview.frame = controller.view.bounds
            controller.view.layer.addSublayer(preview)
            // New in §4.5.2: the preview follows a rotation instead of staying at its first frame.
            controller.previewLayer = preview

            sessionQueue.async { [session] in
                session.startRunning()
            }
        }

        /// The input and both readers. The configuration is committed when this returns: starting the session
        /// before that raises an exception.
        private func setUp(with input: AVCaptureDeviceInput) -> Bool {
            session.beginConfiguration()
            defer { session.commitConfiguration() }
            guard session.canAddInput(input) else { return false }
            session.addInput(input)
            // A transfer's code, a Baukode of 20 cells or an old dense QR code, needs the pixels.
            if let preset = [AVCaptureSession.Preset.hd1920x1080, .hd1280x720].first(where: session.canSetSessionPreset) {
                session.sessionPreset = preset
            }

            let output = AVCaptureMetadataOutput()
            guard session.canAddOutput(output) else { return false }
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            output.metadataObjectTypes = [.qr]

            let frames = TaoIOSBaukodeFrames { [weak self] code in self?.finish(code) }
            if session.canAddOutput(frames.output) {
                session.addOutput(frames.output)
                self.frames = frames
            }
            return true
        }

        /// `stopRunning()` blocks until the capture pipeline is torn down, and Apple's guidance is to
        /// keep it off the main queue — the same hop `start(in:)` already makes for `startRunning()`.
        /// It ran on the main thread here, which stalled the frame that dismisses the scanner cover
        /// and the frame that recognises a code; `deinit` could reach it from either thread.
        func stop() {
            sessionQueue.async { [session] in
                if session.isRunning { session.stopRunning() }
            }
        }

        func metadataOutput(
            _ output: AVCaptureMetadataOutput,
            didOutput metadataObjects: [AVMetadataObject],
            from connection: AVCaptureConnection
        ) {
            guard let code = metadataObjects.compactMap({ $0 as? AVMetadataMachineReadableCodeObject }).first,
                  let value = code.stringValue else {
                return
            }
            finish(TaoScannedCode(text: value))
        }

        private func finish(_ code: TaoScannedCode) {
            guard !didScan else { return }
            didScan = true
            // Both readers call on the main queue: the haptic and the hand-off happen now, the blocking
            // teardown happens off it (`stop()`).
            stop()
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            onScan(code)
        }
    }
}

/// Reads Baukodes from the camera's frames on a queue of its own, one at a time: a frame that comes while
/// another is read is dropped.
private nonisolated final class TaoIOSBaukodeFrames: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let output = AVCaptureVideoDataOutput()
    private let onRead: @MainActor @Sendable (TaoScannedCode) -> Void
    /// Of the queue.
    private var didRead = false

    init(onRead: @escaping @MainActor @Sendable (TaoScannedCode) -> Void) {
        self.onRead = onRead
        super.init()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: DispatchQueue(label: "taos.scanner.baukode", qos: .userInitiated))
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard !didRead, let frame = CMSampleBufferGetImageBuffer(sampleBuffer),
              let code = TaoCodeReader.baukode(inFrame: frame) else { return }
        didRead = true
        Task { @MainActor [onRead] in onRead(code) }
    }
}

/// The hosting controller, whose only job is to keep the preview layer the size of its view — the
/// one thing `layoutSubviews` is for (§4.5.2 "the preview layer is re-laid out in `layoutSubviews`").
final class TaoIOSScannerController: UIViewController {
    var previewLayer: AVCaptureVideoPreviewLayer?
    var onDeinit: (() -> Void)?

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // No implicit animation: a rotation would otherwise slide the camera image into place.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        previewLayer?.frame = view.bounds
        CATransaction.commit()
    }

    deinit {
        onDeinit?()
    }
}

extension View {
    /// Punches `mask` out of the receiver (the dimmed surround of §4.5.2).
    fileprivate func reverseMask<Mask: View>(@ViewBuilder _ mask: () -> Mask) -> some View {
        self.mask {
            Rectangle()
                .overlay(alignment: .center) {
                    mask()
                        .blendMode(.destinationOut)
                }
                .compositingGroup()
        }
    }
}

@MainActor
enum TaoIOSQRCodeRenderer {
    /// Fix round 1 (plan §5.2 item 10): a render is a `CIContext` plus an 8×-scaled bitmap, and it
    /// used to happen inside a body — My QR Code asks for the *same* payload twice (the card and the
    /// **Share QR** preview), and an `@ObservedObject` re-runs that body on every poll, incoming
    /// message and status write. One entry is enough: one screen shows one code, and the two call
    /// sites that could differ (My QR Code, Transfer to Another Device) are never on screen together.
    private static var cached: (payload: String, image: UIImage)?

    static func image(from text: String) -> UIImage? {
        guard !text.isEmpty else { return nil }
        if let cached, cached.payload == text { return cached.image }
        guard let image = render(text) else { return nil }
        cached = (text, image)
        return image
    }

    /// A `CIContext` owns Metal state and caches; building one per render is the costly part.
    private static let context = CIContext()

    private static func render(_ text: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"

        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
              let cgImage = context.createCGImage(output, from: output.extent) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }
}
