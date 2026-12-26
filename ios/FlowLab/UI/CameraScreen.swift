import CameraKit
import AVFoundation
import SwiftUI

/// One capture surface. Opening a dial never replaces the preview or moves the shutter.
struct CameraScreen: View {
    @Environment(AppModel.self) private var model
    @Environment(HubClient.self) private var hub
    @Environment(CameraController.self) private var camera
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    private var landscape: Bool { verticalSizeClass == .compact }
    @State private var sheet: Panel?
    @State private var dial: CameraDial?
    @State private var tools = MonitorTools()
    @State private var approvedInvite: BrowserInvite?
    @State private var seenBrowserMessage: String?
    @State private var pinchStart: CGFloat?
    @State private var scanning = false
    @AppStorage("camera.fitPreview") private var fitPreview = false

    enum Panel: String, Identifiable {
        case settings, connect, gimbal, format, audio, presets, slate, review, scanner
        var id: Self { self }
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 0) {
                header
                HStack(spacing: 0) {
                    if landscape { readouts.frame(width: 74) }
                    VStack(spacing: 0) {
                        viewfinder
                            .overlay(alignment: .top) { status.padding(.horizontal, 12).padding(.top, 8) }
                            .overlay(alignment: .bottom) {
                                if let dial {
                                    DialDrawer(dial: dial, tools: tools) {
                                        guard self.dial == dial else { return }
                                        withAnimation(.snappy(duration: 0.18)) { self.dial = nil }
                                    }
                                        .padding(.horizontal, 8).padding(.bottom, 6)
                                        .transition(.move(edge: .bottom).combined(with: .opacity))
                                }
                            }
                            .clipped()
                        if !landscape { readouts }
                        lensRow
                    }
                    if landscape { captureRail }
                }
                if !landscape { captureRow }
            }
            .background(Theme.bg)
            .foregroundStyle(.white)
            .buttonStyle(.plain)
            .tint(Theme.hot)
            if camera.isRecording {
                RoundedRectangle(cornerRadius: 22).strokeBorder(Theme.danger, lineWidth: 3)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .onAppear { model.cameraWanted = true }
        .onDisappear { model.cameraWanted = false }
        .onChange(of: camera.isRecording) { _, recording in
            if recording, sheet != .gimbal { sheet = nil }
        }
        .onChange(of: camera.status) { _, status in if status != .running { dial = nil } }
        .onChange(of: gimbalShown) { _, on in if !on && sheet == .gimbal { sheet = nil } }
        .sheet(item: $sheet, onDismiss: {
            if scanning { model.cameraWanted = true; scanning = false }
            if let approvedInvite {
                model.labHub?.browser.pair(approvedInvite)
                self.approvedInvite = nil
            }
        }) { panel in
            content(for: panel).tint(Theme.hot)
        }
    }

    @ViewBuilder private func content(for panel: Panel) -> some View {
        switch panel {
        case .gimbal:
            GimbalPanel()
                .presentationDetents([.height(500), .large])
                .presentationBackground(.ultraThinMaterial)
                .presentationDragIndicator(.visible)
        case .connect: LabDashboard()
        case .settings: SettingsView()
        case .format, .audio: CaptureSettings(audioFirst: panel == .audio)
        case .presets: CameraPresets()
        case .slate: SlateEditor(slate: camera.takes.slate)
        case .review: CaptureReview()
        case .scanner:
            BrowserPairing { approvedInvite = $0 }
                .onAppear { scanning = true; model.cameraWanted = false }
        }
    }

    private var gimbalShown: Bool { model.gimbalAddOn && hub.gimbalReachable && hub.gimbal.isConnected }

    private func select(_ choice: CameraDial) {
        withAnimation(.snappy(duration: 0.2)) { dial = dial == choice ? nil : choice }
    }

    private var readouts: some View {
        CameraReadouts(vertical: landscape, selected: dial, select: select)
            .disabled(camera.status != .running)
    }

    private var header: some View {
        let layout = landscape ? AnyLayout(HStackLayout(spacing: 18)) : AnyLayout(VStackLayout(spacing: 0))
        return layout {
            HStack(spacing: 0) {
                Button { sheet = .connect } label: { HubPill().frame(height: 44).contentShape(Rectangle()) }
                    .accessibilityLabel("Connect")
                Spacer(minLength: 2)
                if let start = camera.recordingStarted, camera.isRecording {
                    TimelineView(.periodic(from: start, by: 1)) { context in
                        let s = max(0, Int(context.date.timeIntervalSince(start)))
                        Text(String(format: "● REC %02d:%02d", s / 60, s % 60))
                            .font(.system(size: 14, weight: .bold).monospacedDigit())
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(Theme.dangerDeep, in: Capsule())
                    }
                } else {
                    Button { sheet = .format } label: {
                        HStack(spacing: 6) {
                            Text(camera.formatTitle).font(.system(size: 14, weight: .bold).monospacedDigit())
                            Image(systemName: "chevron.down").font(.system(size: 10, weight: .bold))
                        }
                        .lineLimit(1).minimumScaleFactor(0.75)
                        .padding(.horizontal, 12).frame(height: 32)
                        .background(.white.opacity(0.11), in: Capsule()).frame(height: 44)
                        .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Capture format").accessibilityValue(camera.formatTitle)
                    .disabled(camera.status != .running)
                }
                Spacer(minLength: 2)
                CameraIcon("viewfinder", "Monitor tools", active: dial == .tools || tools.active) { select(.tools) }
                CameraIcon("gearshape", "Settings") { sheet = .settings }
            }
            HStack(spacing: 0) {
                if camera.mode == .video {
                    Button { sheet = .audio } label: { AudioBars().frame(height: 44).contentShape(Rectangle()) }
                        .accessibilityLabel("Audio settings")
                    Spacer(minLength: 3)
                    Button {
                        if camera.isRecording {
                            do {
                                let marker = try camera.takes.addMarker("")
                                camera.flashToast("\(marker.label) · \(Int(marker.seconds))s")
                            } catch { camera.flashToast(error.localizedDescription) }
                        } else { sheet = .slate }
                    } label: {
                        Label(camera.isRecording ? "Mark" : camera.takes.slate.heading, systemImage: camera.isRecording ? "flag.fill" : "movieclapper")
                            .lineLimit(1).frame(height: 44).contentShape(Rectangle())
                    }
                    .accessibilityLabel(camera.isRecording ? "Add marker" : "Slate")
                    Spacer(minLength: 3)
                } else {
                    Label(camera.photoQualityInUse.rawValue.capitalized, systemImage: "camera.aperture").lineLimit(1)
                    Spacer()
                }
                CapacityLabel()
                Spacer(minLength: 3)
                if camera.mode == .photo && camera.flashChoices.count > 1 {
                    Menu {
                        ForEach(camera.flashChoices, id: \.rawValue) { mode in
                            Button { camera.flash = mode } label: {
                                Label(mode == .auto ? "Auto" : mode == .on ? "On" : "Off",
                                      systemImage: mode == camera.flash ? "checkmark" : "bolt")
                            }
                        }
                    } label: {
                        Image(systemName: camera.flash == .off ? "bolt.slash.fill" : camera.flash == .auto ? "bolt.badge.automatic.fill" : "bolt.fill")
                            .foregroundStyle(camera.flash == .off ? .white : Theme.hot)
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }.accessibilityLabel("Flash")
                }
                if camera.hasTorch {
                    CameraIcon(camera.torchOn ? "flashlight.on.fill" : "flashlight.off.fill", "Torch", active: camera.torchOn) {
                        camera.setTorch(!camera.torchOn)
                    }
                }
            }
            .font(.system(size: 13, weight: .medium).monospacedDigit())
            .foregroundStyle(.white.opacity(0.82))
        }
        .frame(height: landscape ? 44 : 88)
        .padding(.leading, 16).padding(.trailing, 6)
    }

    @ViewBuilder private var viewfinder: some View {
        switch camera.status {
        case .unavailable(let why):
            ContentUnavailableView {
                Label("Camera unavailable", systemImage: "camera")
            } description: { Text(why) } actions: {
                if AVCaptureDevice.authorizationStatus(for: .video) == .denied {
                    Button("Open Settings") { UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!) }
                        .buttonStyle(.bordered)
                } else { Button("Retry") { camera.start() }.buttonStyle(.bordered) }
            }
        default:
            GeometryReader { geo in
                let frame = previewSize(in: geo.size)
                CameraPreview(camera: camera)
                    .frame(width: frame.width, height: frame.height)
                    .overlay { MonitorOverlay(tools: tools, gimbalShown: gimbalShown).allowsHitTesting(false) }
                    .overlay { if camera.shutterBlink { Color.black.opacity(0.6) } }
                    .overlay { FocusSquare().allowsHitTesting(false) }
                    .contentShape(Rectangle())
                    .gesture(SpatialTapGesture().onEnded { tap in
                        if tools.loupe {
                            let p = CGPoint(x: tap.location.x / frame.width, y: tap.location.y / frame.height)
                            if let point = try? camera.devicePoint(fromPreview: p) { tools.center = camera.framePoint(fromDevice: point) }
                        } else { camera.focus(at: tap.location) }
                    }.exclusively(before: LongPressGesture(minimumDuration: 0.5)
                        .sequenced(before: DragGesture(minimumDistance: 0)).onEnded { value in
                            if case .second(true, let drag?) = value { camera.focus(at: drag.location, lock: true) }
                        }))
                    .simultaneousGesture(MagnifyGesture().onChanged { v in
                        if pinchStart == nil { pinchStart = camera.zoom }
                        camera.setZoom((pinchStart ?? camera.zoom) * v.magnification)
                    }.onEnded { _ in pinchStart = nil })
                    .overlay {
                        if !camera.previewReady {
                            ProgressView("Starting camera…").font(.footnote).tint(.white)
                                .padding(16).background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 16))
                                .allowsHitTesting(false)
                        }
                    }
                    .accessibilityIdentifier("viewfinder")
                    .position(x: geo.size.width / 2, y: geo.size.height / 2)
            }
        }
    }

    /// Keep the gesture coordinates, guides and monitoring image in the same
    /// rectangle as the preview layer, including when showing the entire frame.
    private func previewSize(in bounds: CGSize) -> CGSize {
        guard fitPreview, let info = camera.activeFormat?.info, info.width > 0, info.height > 0 else { return bounds }
        let ratio = CGFloat(max(info.width, info.height)) / CGFloat(min(info.width, info.height))
        let aspect = landscape ? ratio : 1 / ratio
        let width = min(bounds.width, bounds.height * aspect)
        return CGSize(width: width, height: width / aspect)
    }

    private var status: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                if gimbalShown {
                    Button { sheet = .gimbal } label: { GimbalPill().frame(height: 44) }
                        .accessibilityIdentifier("camera.gimbal")
                    CameraIcon("scope", "Center") { hub.command("back_center") }.background(.black.opacity(0.55), in: Circle())
                }
                BrowserPill()
                Spacer(minLength: 0)
                if camera.aeafLocked {
                    Button { camera.unlockAEAF() } label: { Label("AE/AF LOCK", systemImage: "lock.fill") }
                        .buttonStyle(ChipButtonStyle(selected: true, tint: Theme.hot))
                }
            }
            if let browser = model.labHub?.browser, !browser.connecting, !browser.connected,
               let message = browser.message, message != seenBrowserMessage, !camera.isRecording {
                BrowserBanner(message: message, pair: { sheet = .scanner }, dismiss: { browser.dismissMessage() })
                    .task(id: message) {
                        try? await Task.sleep(for: .seconds(8))
                        if !Task.isCancelled { seenBrowserMessage = message }
                    }
            }
            if let text = camera.toast ?? model.lastGimbalButton?.cameraDisplayText {
                Text(text).font(.footnote.weight(.semibold)).multilineTextAlignment(.center)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 16))
                    .allowsHitTesting(false)
            } else { RemoteChangeLabel() }
        }
    }

    private var lensRow: some View {
        HStack(spacing: 2) {
            CameraIcon("square.stack.3d.up", "Presets") { sheet = .presets }
            Spacer(minLength: 0)
            LensBar()
            Spacer(minLength: 0)
            CameraIcon(fitPreview ? "arrow.up.left.and.arrow.down.right" : "arrow.down.right.and.arrow.up.left",
                       "Show entire frame", active: fitPreview) { fitPreview.toggle() }
        }
        .padding(.horizontal, 12).disabled(camera.status != .running)
    }

    private var reviewButton: some View {
        Button { sheet = .review } label: { LastCaptureTile() }
            .accessibilityLabel("Last capture")
    }

    @ViewBuilder private var flipButton: some View {
        if camera.isRecording && !camera.logActive {
            CameraIcon("camera.fill", "Take photo while recording") { camera.takePhoto() }
                .frame(width: 54, height: 54).background(Theme.surface3, in: Circle())
        } else {
            CameraIcon("arrow.triangle.2.circlepath.camera", "Flip camera") { camera.flipCamera() }
                .frame(width: 54, height: 54).background(.white.opacity(0.1), in: Circle())
                .accessibilityValue(camera.position == .front ? "Front" : "Back")
                .disabled(camera.isRecording || camera.status != .running)
        }
    }

    private var captureRail: some View {
        VStack(spacing: 0) {
            flipButton
            Spacer(minLength: 0)
            ModeButton(mode: .photo)
            ShutterButton()
            ModeButton(mode: .video)
            Spacer(minLength: 0)
            reviewButton
        }
        .frame(width: 96)
        .padding(.vertical, 6)
    }

    private var captureRow: some View {
        VStack(spacing: 4) {
            if camera.isRecording {
                Label("Mode and format locked", systemImage: "lock.fill").font(.caption).foregroundStyle(.secondary).frame(height: 44)
            } else {
                HStack(spacing: 2) {
                    ForEach(CameraController.Mode.allCases) { ModeButton(mode: $0) }
                }
            }
            HStack {
                reviewButton
                Spacer()
                ShutterButton()
                Spacer()
                flipButton
            }
            .padding(.horizontal, 36).padding(.bottom, 10)
        }
    }
}

struct CameraIcon: View {
    let system: String
    let label: String
    let active: Bool
    let action: () -> Void

    init(_ system: String, _ label: String, active: Bool = false, action: @escaping () -> Void) {
        self.system = system
        self.label = label
        self.active = active
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: system).font(.system(size: 19, weight: .medium))
                .foregroundStyle(active ? Theme.hot : .white)
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel(label).accessibilityAddTraits(active ? .isSelected : [])
    }
}

struct HubPill: View {
    @Environment(AppModel.self) private var model
    @Environment(HubClient.self) private var hub

    var body: some View {
        HStack(spacing: 6) {
            StatusDot(color: color, pulsing: hub.link == .connecting)
            Text(text).font(.system(size: 12, weight: .semibold)).lineLimit(1)
        }
        .fixedSize()
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(.white.opacity(0.08), in: Capsule())
        .foregroundStyle(.white)
    }

    private var color: Color {
        if let h = model.labHub { return h.isServing ? Theme.ok : Theme.danger }
        return switch hub.link {
        case .online: Theme.ok
        case .connecting: Theme.warn
        default: Theme.danger
        }
    }

    private var text: String {
        if let h = model.labHub {
            // Everyone but this app: browsers, agents, other phones.
            let others = max(0, h.controllerCount - 1)
            return !h.isServing ? "Connect off" : others == 0 ? "Connect" : "Connect · \(others)"
        }
        return switch hub.link {
        case .online: hub.rtt.map { "Connect \(Int($0)) ms" } ?? "Connect"
        case .connecting: "Connect…"
        case .offline: "Connect offline"
        case .unpaired: "Not paired"
        }
    }
}

/// A browser paired over WebRTC: shown only while pairing or connected; tap to end it.
private struct BrowserPill: View {
    @Environment(AppModel.self) private var model
    @State private var confirm = false

    var body: some View {
        if let browser = model.labHub?.browser, browser.connecting || browser.connected {
            Button { confirm = true } label: {
                HStack(spacing: 6) {
                    StatusDot(color: browser.connected ? Theme.ok : Theme.warn, pulsing: browser.connecting)
                    Image(systemName: "display").font(.system(size: 11, weight: .semibold))
                }
                .fixedSize()
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(.black.opacity(0.45), in: Capsule())
                .foregroundStyle(.white)
                .hitSlop(vertical: 9)
            }
            .accessibilityLabel(browser.connected ? "Browser connected" : "Pairing browser")
            .confirmationDialog(browser.connected ? "Browser connected" : "Pairing a browser",
                                isPresented: $confirm, titleVisibility: .visible) {
                Button(browser.connected ? "Disconnect browser" : "Cancel pairing", role: .destructive) { browser.disconnect() }
            } message: {
                Text(browser.connected ? "The browser sees the live picture and controls the camera." : "Waiting for the browser to connect.")
            }
        }
    }
}

struct GimbalPill: View {
    @Environment(HubClient.self) private var hub

    var body: some View {
        HStack(spacing: 6) {
            StatusDot(color: color, pulsing: hub.gimbal.isBusy)
            Text(text).font(.system(size: 12, weight: .semibold)).lineLimit(1)
        }
        .fixedSize()
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(.black.opacity(0.45), in: Capsule())
        .foregroundStyle(.white)
    }

    private var color: Color {
        guard hub.gimbalReachable else { return Theme.muted }
        return hub.gimbal.isConnected ? Theme.ok : hub.gimbal.isBusy ? Theme.warn : Theme.danger
    }

    private var text: String {
        guard hub.gimbalReachable else { return "Gimbal ?" }
        if hub.gimbal.isConnected { return hub.gimbal.battery.map { "Gimbal \($0)%" } ?? "Gimbal" }
        return hub.gimbal.isBusy ? "Gimbal…" : "Gimbal off"
    }
}

private struct FocusSquare: View {
    @Environment(CameraController.self) private var camera

    var body: some View {
        GeometryReader { _ in
            if let p = camera.focusPoint {
                RoundedRectangle(cornerRadius: 4)
                    .stroke(camera.aeafLocked ? Theme.hot : Theme.hot.opacity(0.9), lineWidth: 1.5)
                    .frame(width: 76, height: 76)
                    .position(p)
                    .allowsHitTesting(false)
                    .transition(.scale(scale: 1.4).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.2), value: camera.focusPoint)
    }
}

private struct LensBar: View {
    @Environment(CameraController.self) private var camera

    var body: some View {
        HStack(spacing: 0) {
            ForEach(camera.zoomShortcuts) { lens in
                let active = camera.activeLens == lens
                Button { camera.select(lens) } label: {
                    Text(lens.label + (active ? "×" : ""))
                        .font(.system(size: 14, weight: .semibold).monospacedDigit())
                        .frame(width: 40, height: 36)
                        .foregroundStyle(active ? Theme.hot : .white)
                        .background(active ? Color.white.opacity(0.14) : .clear, in: Capsule())
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("\(lens.label)× lens")
                .accessibilityAddTraits(active ? .isSelected : [])
            }
            if camera.activeLens == nil && !camera.zoomShortcuts.isEmpty {
                Text("\(CameraController.zoomLabel(camera.displayZoom))×").font(.caption.bold()).foregroundStyle(Theme.hot)
            }
        }
        .padding(.horizontal, 3)
        .background(.white.opacity(0.06), in: Capsule())
    }
}

private struct ModeButton: View {
    @Environment(CameraController.self) private var camera
    let mode: CameraController.Mode

    var body: some View {
        Button { camera.mode = mode } label: {
            Text(mode.rawValue.uppercased()).kerning(1.4)
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(camera.mode == mode ? Theme.hot : .white.opacity(0.75))
                .frame(width: 88, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel("\(mode.rawValue) mode")
        .accessibilityAddTraits(camera.mode == mode ? .isSelected : [])
        .disabled(camera.isRecording || camera.status != .running)
        .opacity(camera.isRecording && camera.mode != mode ? 0.4 : 1)
    }
}

/// The shutter. Full size on the camera screen; a small one rides in the gimbal panel's header,
/// which covers the big one.
struct ShutterButton: View {
    @Environment(CameraController.self) private var camera
    var diameter: CGFloat = 78

    var body: some View {
        let k = diameter / 78
        Button { camera.shutterPressed() } label: {
            ZStack {
                Circle().stroke(.white, lineWidth: 5 * k).frame(width: diameter, height: diameter)
                if camera.mode == .photo {
                    Circle().fill(.white).frame(width: 64 * k, height: 64 * k)
                } else if camera.isRecording {
                    RoundedRectangle(cornerRadius: 7 * k).fill(Theme.danger).frame(width: 30 * k, height: 30 * k)
                } else {
                    Circle().fill(Theme.danger).frame(width: 64 * k, height: 64 * k)
                }
            }
            .animation(.snappy(duration: 0.2), value: camera.isRecording)
        }
        .disabled(!camera.isRecording && (!camera.previewReady || camera.isMeasuring))
        .accessibilityLabel(camera.mode == .photo ? "Take photo" : camera.isRecording ? "Stop recording" : "Record")
    }
}

/// A message about the paired browser, over the viewfinder: tap it to pair again, × to drop it.
private struct BrowserBanner: View {
    let message: String
    let pair: () -> Void
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            Button(action: pair) {
                Label(message, systemImage: "qrcode.viewfinder")
                    .font(.footnote.weight(.medium))
                    .multilineTextAlignment(.leading)
                    .padding(.leading, 14).padding(.vertical, 12)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .accessibilityHint("Opens the scanner to pair a browser")
            Button(action: dismiss) {
                Image(systemName: "xmark").font(.footnote.weight(.bold))
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("Dismiss")
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 14))
    }
}
