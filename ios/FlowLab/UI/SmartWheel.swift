import CameraKit
import SwiftUI

/// A gimbal's handle controls, drawn like the web Lab's "Gimbal controls" card.
/// Each control lights up when the real gimbal reports a press (gimbal → Mac → app), and
/// tapping it does that control's job from the app.
struct SmartWheel: View {
    @Environment(HubClient.self) private var hub
    @Environment(CameraController.self) private var camera
    let size: CGFloat
    let cap: Int

    @State private var lit: Set<String> = []
    @State private var stick: CGSize = .zero
    @State private var held = false
    @State private var hint: String?

    /// What tapping each control does in the app.
    static let tapAction: [String: String] = [
        "c": "next lens", "shutter": "photo / record", "switch": "portrait ↔ landscape",
        "m": "not decoded yet", "joystick": "drag to pan / tilt", "trigger": "recenter", "zoom": "drag to zoom",
    ]

    private var s: CGFloat { size / 236 }   // web SVG units → points

    var body: some View {
        ZStack {
            // Touch panel = the whole outer ring
            Circle()
                .stroke(lit.contains("touch") ? Theme.hot : Theme.line, lineWidth: 14 * s)
                .frame(width: 208 * s, height: 208 * s)
                .shadow(color: lit.contains("touch") ? Theme.hot.opacity(0.6) : .clear, radius: 8)
            Circle()
                .fill(RadialGradient(colors: [Theme.surface3, Theme.surface2], center: UnitPoint(x: 0.5, y: 0.4),
                                     startRadius: 0, endRadius: 100 * s))
                .frame(width: 172 * s, height: 172 * s)

            wheelButton("c", x: 0, y: -97) { Text("C").font(.system(size: 15 * s, weight: .bold)) }
            wheelButton("shutter", x: -97, y: 0) { Circle().frame(width: 12 * s, height: 12 * s) }
            wheelButton("switch", x: 97, y: 0) {
                Image(systemName: "arrow.triangle.2.circlepath").font(.system(size: 14 * s, weight: .bold))
            }
            wheelButton("m", x: 0, y: 97) { Text("M").font(.system(size: 15 * s, weight: .bold)) }

            // Joystick in the middle — drag it like the real one
            Circle().fill(Theme.bg.opacity(0.55)).frame(width: 88 * s, height: 88 * s)
            ForEach(0..<4) { i in
                Image(systemName: "arrowtriangle.up.fill")
                    .font(.system(size: 7 * s))
                    .foregroundStyle(Theme.muted.opacity(0.7))
                    .offset(y: -37 * s)
                    .rotationEffect(.degrees(Double(i) * 90))
                    .accessibilityHidden(true)
            }
            Circle()
                .fill(held || lit.contains("joystick") ? Theme.hot : Theme.surface3)
                .overlay(Circle().stroke(Theme.line))
                .frame(width: 54 * s, height: 54 * s)
                .shadow(color: .black.opacity(0.4), radius: 5, y: 2)
                .offset(stick)
                .gesture(stickGesture)
                .accessibilityLabel("Joystick")
                .accessibilityHint("Drag to pan and tilt the gimbal")
        }
        .frame(width: size, height: size)
        .overlay(alignment: .bottom) {
            if let hint {
                Text(hint).font(.caption2.weight(.semibold))
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(.black.opacity(0.7), in: Capsule())
                    .offset(y: 14)
                    .transition(.opacity)
            }
        }
        .onChange(of: hub.lastPress) { _, press in
            if let press { light(press.control) }
        }
        .task(id: held) {
            guard held else { return }
            let maxLen = 30 * s
            while !Task.isCancelled && held {
                hub.joystick(x: Int((stick.width / maxLen * CGFloat(cap)).rounded()),
                             y: Int((-stick.height / maxLen * CGFloat(cap)).rounded()))
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        .sensoryFeedback(.impact(weight: .light), trigger: held)
    }

    private var stickGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { v in
                held = true
                var d = v.translation
                let len = sqrt(d.width * d.width + d.height * d.height), maxLen = 30 * s
                if len > maxLen { d = CGSize(width: d.width / len * maxLen, height: d.height / len * maxLen) }
                stick = d
            }
            .onEnded { _ in
                held = false
                withAnimation(.spring(duration: 0.25)) { stick = .zero }
                hub.joystick(x: 0, y: 0)
            }
    }

    private func wheelButton<G: View>(_ id: String, x: CGFloat, y: CGFloat, @ViewBuilder glyph: () -> G) -> some View {
        let on = lit.contains(id)
        return Button { tap(id) } label: {
            glyph()
                .foregroundStyle(on ? Theme.accentInk : (id == "m" ? Theme.muted : Theme.text))
                .frame(width: 34 * s, height: 34 * s)
                .background(on ? Theme.hot : Theme.chip, in: Circle())
                .overlay(Circle().stroke(on ? Theme.hot : Theme.line, lineWidth: 1))
                .shadow(color: on ? Theme.hot.opacity(0.7) : .clear, radius: 8)
                .hitSlop(horizontal: 5, vertical: 5)
        }
        .buttonStyle(.plain)
        .offset(x: x * s, y: y * s)
        .accessibilityLabel(Self.accessibilityName[id] ?? id)
        .accessibilityHint(Self.tapAction[id] ?? "")
    }

    static let accessibilityName = ["c": "C button", "shutter": "Shutter button", "switch": "Switch button",
                                    "m": "M button", "trigger": "Trigger", "zoom": "Zoom wheel",
                                    "joystick": "Joystick", "touch": "Touch ring"]

    func tap(_ id: String) {
        light(id)
        switch id {
        case "c": camera.cycleLens()
        case "shutter": camera.shutterPressed()
        case "switch": hub.command("toggle_vh")
        case "trigger": hub.command("back_center")
        default: break
        }
        show("\(Self.accessibilityName[id] ?? id): \(Self.tapAction[id] ?? "")")
    }

    private func light(_ id: String) {
        withAnimation(.easeOut(duration: 0.12)) { _ = lit.insert(id) }
        Task {
            try? await Task.sleep(for: .milliseconds(650))
            withAnimation(.easeOut(duration: 0.35)) { _ = lit.remove(id) }
        }
    }

    private func show(_ text: String) {
        withAnimation { hint = text }
        Task {
            try? await Task.sleep(for: .seconds(1.6))
            if hint == text { withAnimation { hint = nil } }
        }
    }
}

/// The zoom wheel on the side of the handle: drag up/down to zoom the camera.
struct ZoomWheelControl: View {
    @Environment(HubClient.self) private var hub
    @Environment(CameraController.self) private var camera
    @State private var start: CGFloat?
    @State private var lit = false

    var body: some View {
        VStack(spacing: 4) {
            ZStack {
                Capsule().fill(lit ? Theme.hot : Theme.chip).overlay(Capsule().stroke(Theme.line))
                VStack(spacing: 6) {
                    ForEach(0..<9) { _ in
                        Rectangle().fill(lit ? Theme.accentInk.opacity(0.5) : Theme.line).frame(width: 18, height: 1.5)
                    }
                }
            }
            .frame(width: 34, height: 118)
            .hitSlop(horizontal: 5)
            .gesture(
                DragGesture(minimumDistance: 2)
                    .onChanged { v in
                        if start == nil { start = camera.zoom }
                        camera.setZoom((start ?? camera.zoom) * exp(-v.translation.height / 120))
                        lit = true
                    }
                    .onEnded { _ in start = nil; lit = false }
            )
            .accessibilityLabel("Zoom wheel")
            .accessibilityValue("\(CameraController.zoomLabel(camera.displayZoom))×")
            .accessibilityAdjustableAction { direction in
                camera.setZoom(camera.zoom * (direction == .increment ? 1.25 : 0.8))
            }
            Text("Zoom \(CameraController.zoomLabel(camera.displayZoom))×")
                .font(.caption2.weight(.semibold).monospacedDigit()).foregroundStyle(Theme.muted)
        }
        .onChange(of: hub.lastPress) { _, p in
            guard p?.control == "zoom" else { return }
            lit = true
            Task { try? await Task.sleep(for: .milliseconds(500)); lit = false }
        }
        .animation(.easeOut(duration: 0.15), value: lit)
    }
}

/// The trigger on the back of the handle. Tap = recenter (what a double-press does on the gimbal).
struct TriggerControl: View {
    @Environment(HubClient.self) private var hub
    @State private var lit = false

    var body: some View {
        VStack(spacing: 4) {
            Button {
                hub.command("back_center")
                flash()
            } label: {
                ZStack {
                    RoundedRectangle(cornerRadius: 16).fill(lit ? Theme.hot : Theme.chip)
                        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Theme.line))
                    Circle().fill(lit ? Theme.accentInk.opacity(0.5) : Theme.muted.opacity(0.5)).frame(width: 14, height: 14)
                }
                .frame(width: 34, height: 58)
                .hitSlop(horizontal: 5)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Trigger, recenter")
            Text("Trigger").font(.caption2.weight(.semibold)).foregroundStyle(Theme.muted)
        }
        .onChange(of: hub.lastPress) { _, p in if p?.control == "trigger" { flash() } }
    }

    private func flash() {
        withAnimation(.easeOut(duration: 0.12)) { lit = true }
        Task {
            try? await Task.sleep(for: .milliseconds(600))
            withAnimation { lit = false }
        }
    }
}
