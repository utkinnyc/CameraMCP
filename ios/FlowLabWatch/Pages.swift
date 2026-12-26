import SwiftUI
import WatchKit

// MARK: - Remote: picture, joystick, shutter

/// The page you shoot from: the camera's live picture, dragged like a joystick to pan and
/// tilt, with the shutter and zoom underneath. Without a picture it is a plain joystick, and
/// without a gimbal it is still a camera remote.
struct RemotePage: View {
    @Environment(WatchLink.self) private var link
    @AppStorage("joySpeed") private var speed: Double = 80

    var body: some View {
        Group {
            if link.ready || link.cameraLive {
                // An upright picture fills the whole screen, under the clock and the buttons.
                // A wide one sits above the buttons, and only reaches up under the clock.
                let size = link.picture?.size
                let upright = size.map { $0.height >= $0.width } ?? false
                ZStack(alignment: .bottom) {
                    StickPad(cap: Int(speed))
                        .padding(.bottom, upright ? 0 : CameraRow.height + (size == nil ? 4 : 0))
                        .ignoresSafeArea(edges: upright ? .all : size == nil ? [] : .top)
                    VStack(spacing: 4) {
                        if !link.ready && link.state.gimbal { GimbalChip() }
                        CameraRow()
                    }
                }
            } else {
                NotReadyView()
            }
        }
        .toolbar { ToolbarItem(placement: .topBarLeading) { StatusBadge() } }
        .containerBackground(Theme.bg.gradient, for: .tabView)
    }
}

/// The joystick. Streams to the phone at 10 Hz while held and zeroes on release; the phone
/// (and the gimbal driver after it) stop on their own if updates stop arriving.
struct StickPad: View {
    @Environment(WatchLink.self) private var link
    let cap: Int
    @State private var knob: CGSize = .zero
    @State private var origin: CGPoint = .zero
    @State private var held = false

    var body: some View {
        GeometryReader { geo in
            let picture = link.picture
            let d = min(geo.size.width, geo.size.height)
            let knobSize = picture == nil ? d * 0.36 : 30
            // On the picture the stick appears under the finger; on the plain pad it sits in the middle.
            let travel = picture == nil ? (d - knobSize) / 2 : d * 0.3
            let base = picture == nil ? CGPoint(x: geo.size.width / 2, y: geo.size.height / 2) : origin
            ZStack {
                if let picture {
                    Image(uiImage: picture)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .accessibilityLabel("Live picture")
                } else if link.ready {
                    Circle().fill(Theme.surface2).overlay(Circle().stroke(Theme.line, lineWidth: 1.5))
                        .frame(width: d, height: d)
                    ForEach(0..<4) { i in
                        Image(systemName: "arrowtriangle.up.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(Theme.muted.opacity(0.7))
                            .offset(y: -d / 2 + 11)
                            .rotationEffect(.degrees(Double(i) * 90))
                    }
                } else {
                    RoundedRectangle(cornerRadius: 10).fill(Theme.surface2)
                    Image(systemName: "video.slash").font(.system(size: 24)).foregroundStyle(Theme.muted)
                }

                if link.ready {
                    if picture != nil && held {
                        Circle().stroke(.white.opacity(0.55), lineWidth: 1.5)
                            .frame(width: travel * 2, height: travel * 2)
                            .position(base)
                    }
                    if picture == nil || held {
                        Circle()
                            .fill(held ? Theme.accent : Theme.surface3)
                            .overlay(Circle().stroke(picture == nil ? Theme.line : .white.opacity(0.8)))
                            .frame(width: knobSize, height: knobSize)
                            .shadow(color: .black.opacity(0.5), radius: 4, y: 2)
                            .position(x: base.x + knob.width, y: base.y + knob.height)
                    }
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .contentShape(Rectangle())
            // High priority so dragging the stick never swipes to the next page.
            .highPriorityGesture(link.ready ? drag(travel: travel) : nil)
            .task(id: held) {
                guard held else { return }
                while !Task.isCancelled && held {
                    link.joystick(x: Int((knob.width / travel * CGFloat(cap)).rounded()),
                                  y: Int((-knob.height / travel * CGFloat(cap)).rounded()))
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
            .onChange(of: link.ready) { _, ready in
                if !ready { held = false; knob = .zero }
            }
        }
        .padding(.horizontal, 2)
        .accessibilityLabel(link.state.gimbal ? "Joystick" : "Live picture")
    }

    private func drag(travel: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { v in
                if !held {
                    WKInterfaceDevice.current().play(.start)
                    origin = v.startLocation
                }
                held = true
                var t = v.translation
                let len = sqrt(t.width * t.width + t.height * t.height)
                if len > travel { t = CGSize(width: t.width / len * travel, height: t.height / len * travel) }
                knob = t
            }
            .onEnded { _ in
                held = false
                withAnimation(.spring(duration: 0.25)) { knob = .zero }
                link.joystick(x: 0, y: 0)
            }
    }
}

/// The camera works but the gimbal doesn't: say why, and offer to connect it.
private struct GimbalChip: View {
    @Environment(WatchLink.self) private var link

    var body: some View {
        let s = link.state
        if s.hubOnline && !s.gimbalBusy {
            Button {
                WKInterfaceDevice.current().play(.click)
                link.gimbal(.connect)
            } label: {
                Text("Connect gimbal")
                    .font(.system(size: 12, weight: .semibold))
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(Theme.accent, in: Capsule())
                    .foregroundStyle(Theme.accentInk)
            }
            .buttonStyle(.plain)
        } else {
            // A status, not a dimmed button: full-strength text on the dark capsule the status
            // badge uses, so it reads over the live picture instead of fading into it.
            Text(!s.hubOnline ? "No gimbal" : "Finding gimbal…")
                .font(.system(size: 12, weight: .semibold))
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(.black.opacity(0.55), in: Capsule())
                .foregroundStyle(Theme.text)
        }
    }
}

/// Zoom out · shutter · zoom in, with the zoom and the recording clock above them.
private struct CameraRow: View {
    @Environment(WatchLink.self) private var link
    static let height: CGFloat = 60

    var body: some View {
        let s = link.state
        let live = link.cameraLive
        VStack(spacing: 2) {
            HStack(spacing: 4) {
                if s.recording, let start = s.recStart {
                    HStack(spacing: 3) {
                        Circle().fill(.white).frame(width: 6, height: 6)
                        Text(Date(timeIntervalSince1970: start), style: .timer)
                    }
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(Theme.danger, in: Capsule())
                }
                Spacer(minLength: 0)
                if live {
                    Text("\(s.zoom)×")
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(.black.opacity(0.55), in: Capsule())
                }
            }
            .font(.system(size: 12, weight: .semibold).monospacedDigit())
            .foregroundStyle(.white)
            .frame(height: 16)
            .padding(.horizontal, 6)
            .allowsHitTesting(false)

            HStack(spacing: 12) {
                round("minus", "Zoom out") { link.camera(.zoomOut) }
                Button {
                    WKInterfaceDevice.current().play(.click)
                    link.camera(.shutter)
                } label: {
                    ZStack {
                        Circle().fill(.black.opacity(0.35)).frame(width: 42, height: 42)
                        Circle().stroke(.white, lineWidth: 3).frame(width: 40, height: 40)
                        if s.recording {
                            RoundedRectangle(cornerRadius: 4).fill(Theme.danger).frame(width: 16, height: 16)
                        } else {
                            Circle().fill(s.mode == "Video" ? Theme.danger : .white).frame(width: 31, height: 31)
                        }
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(s.recording ? "Stop recording" : s.mode == "Video" ? "Start recording" : "Take photo")
                round("plus", "Zoom in") { link.camera(.zoomIn) }
            }
            .frame(height: 42)
            .disabled(!live)
            .opacity(live ? 1 : 0.4)
        }
        .frame(height: Self.height)
    }

    private func round(_ icon: String, _ label: String, _ action: @escaping () -> Void) -> some View {
        Button {
            WKInterfaceDevice.current().play(.click)
            action()
        } label: {
            Image(systemName: icon).font(.system(size: 15, weight: .bold))
                .frame(width: 36, height: 36)
                .background(Theme.surface3.opacity(0.9), in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

// MARK: - Gimbal moves

struct GimbalPage: View {
    @Environment(WatchLink.self) private var link

    var body: some View {
        Group {
            if link.ready {
                let s = link.state
                VStack(spacing: 5) {
                    HStack(spacing: 5) {
                        Tile(icon: "scope", title: "Recenter") { link.gimbal(.recenter) }
                        if s.host {
                            // Level is judged by the phone's own sensors, so it needs the hub there.
                            Tile(icon: "level", title: "Level", detail: s.tilt.map(Self.degrees)) { link.gimbal(.level) }
                        } else {
                            rotate(s)
                        }
                    }
                    HStack(spacing: 5) {
                        if s.host { rotate(s) }
                        Tile(icon: "arrow.uturn.left.circle", title: "Flip 180°") { link.gimbal(.flip) }
                    }
                    Button {
                        WKInterfaceDevice.current().play(.stop)
                        link.gimbal(.stop)
                    } label: {
                        Label("STOP", systemImage: "stop.fill")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity, minHeight: 36)
                            .background(Theme.danger, in: RoundedRectangle(cornerRadius: 14))
                    }
                    .buttonStyle(.plain)
                }
            } else {
                NotReadyView()
            }
        }
        .toolbar { ToolbarItem(placement: .topBarLeading) { StatusBadge() } }
        .containerBackground(Theme.bg.gradient, for: .tabView)
    }

    private func rotate(_ s: WatchState) -> some View {
        // The arrows say what it does; the word says how the phone sits now.
        Tile(icon: s.landscape == true ? "rectangle.landscape.rotate" : "rectangle.portrait.rotate",
             title: s.landscape.map { $0 ? "Landscape" : "Portrait" } ?? "Rotate") { link.gimbal(.rotate) }
            .accessibilityLabel(s.landscape.map { "Rotate. Now \($0 ? "landscape" : "portrait")" } ?? "Rotate")
    }

    /// "+3°", "0°", "−12°": the camera's real tilt.
    private static func degrees(_ v: Int) -> String {
        v == 0 ? "0°" : v > 0 ? "+\(v)°" : "−\(-v)°"
    }
}

// MARK: - Camera settings (the iPhone's)

/// The gimbal has no camera of its own: these drive the CameraMCP camera on the phone.
struct CameraPage: View {
    @Environment(WatchLink.self) private var link
    @AppStorage("joySpeed") private var speed: Double = 80

    var body: some View {
        let s = link.state
        let live = link.cameraLive
        VStack(spacing: 5) {
            Group {
                HStack(spacing: 5) {
                    mode("Photo", "camera.fill", .photo, s)
                    mode("Video", "video.fill", .video, s)
                }
                HStack(spacing: 5) {
                    Tile(icon: "camera.aperture", title: "\(s.zoom)× lens") { link.camera(.nextLens) }
                    Tile(icon: "arrow.triangle.2.circlepath.camera", title: s.front ? "Front" : "Back") { link.camera(.flipCamera) }
                    if let torch = s.torch {
                        Tile(icon: torch ? "flashlight.on.fill" : "flashlight.off.fill", title: "Light",
                             tint: torch ? Theme.hot : Theme.surface3, ink: torch ? Theme.accentInk : Theme.text) { link.camera(.torch) }
                    }
                }
            }
            .disabled(!live)
            .opacity(live ? 1 : 0.4)
            if s.gimbal { speedRow }
            Text(footer(s, live: live))
                .font(.system(size: 11)).foregroundStyle(s.heat == nil || !live ? Theme.muted : Theme.warn)
                .lineLimit(1).minimumScaleFactor(0.7)
        }
        .toolbar { ToolbarItem(placement: .topBarLeading) { StatusBadge() } }
        .containerBackground(Theme.bg.gradient, for: .tabView)
    }

    private func mode(_ title: String, _ icon: String, _ action: WatchCameraAction, _ s: WatchState) -> some View {
        let on = s.mode == title
        return Tile(icon: icon, title: title, tint: on ? Theme.accent : Theme.surface3, ink: on ? Theme.accentInk : Theme.text) {
            if !on { link.camera(action) }
        }
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    /// Why the camera buttons are dim, or how the phone is holding up.
    private func footer(_ s: WatchState, live: Bool) -> String {
        if !link.phoneHere { return "Open CameraMCP on your iPhone" }
        if !live { return "Open the camera on your iPhone" }
        var parts: [String] = []
        if let b = s.phoneBattery { parts.append("iPhone \(b)%") }
        if let heat = s.heat { parts.append("running \(heat)") }
        return parts.isEmpty ? "iPhone camera" : parts.joined(separator: " · ")
    }

    /// Joystick speed: how fast a full push moves the gimbal (20…127, as on the phone).
    private var speedRow: some View {
        HStack(spacing: 4) {
            Button { speed = max(20, speed - 10) } label: { Image(systemName: "tortoise.fill") }
                .buttonStyle(.plain).foregroundStyle(Theme.muted).frame(width: 30, height: 26)
            Gauge(value: speed, in: 20...127) { EmptyView() }
                .gaugeStyle(.linearCapacity)
                .tint(Theme.accent)
            Text("\(Int(speed))").font(.system(size: 12, weight: .semibold).monospacedDigit())
                .foregroundStyle(Theme.muted).frame(width: 26)
            Button { speed = min(127, speed + 10) } label: { Image(systemName: "hare.fill") }
                .buttonStyle(.plain).foregroundStyle(Theme.muted).frame(width: 30, height: 26)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Joystick speed \(Int(speed))")
        .accessibilityAdjustableAction { dir in
            speed = dir == .increment ? min(127, speed + 10) : max(20, speed - 10)
        }
    }
}
