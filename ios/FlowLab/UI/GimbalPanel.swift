import SwiftUI

/// Gimbal controls in a sheet over the live view: joystick + the confirmed one-tap actions.
struct GimbalPanel: View {
    @Environment(HubClient.self) private var hub
    @AppStorage("joySpeed") private var speed: Double = 80

    var body: some View {
        VStack(spacing: 14) {
            header
            if hub.gimbalReachable && hub.gimbal.isConnected {
                HStack(alignment: .center, spacing: 20) {
                    SmartWheel(size: 236, cap: Int(speed))
                    VStack(spacing: 16) {
                        ZoomWheelControl()
                        TriggerControl()
                    }
                }
                lastPressLine
                HStack(spacing: 10) {
                    actionRow("arrow.uturn.left.circle", "Flip 180°") { hub.command("flip_180") }
                    Button { hub.stopAll() } label: {
                        Label("STOP", systemImage: "stop.fill").font(.system(size: 14, weight: .bold))
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(Theme.dangerDeep, in: RoundedRectangle(cornerRadius: 10))
                            .foregroundStyle(.white)
                    }
                    .accessibilityLabel("Stop the gimbal")
                }
                HStack(spacing: 10) {
                    Image(systemName: "tortoise.fill").foregroundStyle(Theme.muted).accessibilityHidden(true)
                    Slider(value: $speed, in: 20...127, step: 1)
                        .tint(Theme.hot)
                        .accessibilityLabel("Joystick speed")
                        .accessibilityValue("\(Int((speed - 20) / 107 * 100)) percent")
                    Image(systemName: "hare.fill").foregroundStyle(Theme.muted).accessibilityHidden(true)
                    Text("\(Int(speed))").font(.caption.monospacedDigit()).foregroundStyle(Theme.muted).frame(width: 30)
                        .accessibilityHidden(true)
                }
            } else {
                offline
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 18)
        .padding(.top, 18)
    }

    private var lastPressLine: some View {
        Group {
            if let p = hub.lastPress {
                Text("Gimbal: \(SmartWheel.accessibilityName[p.control] ?? p.control.capitalized) · \(p.gesture)")
                    .foregroundStyle(Theme.hot)
            } else {
                Text("Press a button on the gimbal and it lights up here. Tap one to use it from the phone.")
                    .foregroundStyle(Theme.muted)
            }
        }
        .font(.caption)
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
    }

    private var header: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Gimbal").font(.headline).lineLimit(1).minimumScaleFactor(0.8)
                Text(subtitle).font(.caption).foregroundStyle(Theme.muted).lineLimit(1)
            }
            Spacer(minLength: 0)
            if hub.gimbalReachable && hub.gimbal.isConnected {
                // This sheet covers the camera's shutter, so it carries its own: record while steering.
                ShutterButton(diameter: 48)
            } else {
                GimbalPill()
            }
        }
    }

    private var subtitle: String {
        guard hub.gimbalReachable else { return "Not connected to the CameraMCP hub" }
        if hub.gimbal.isConnected {
            var parts = [hub.isHost ? "Bluetooth, direct" : "via \(hub.hubHostname ?? "the Mac")"]
            if let b = hub.gimbal.battery { parts.insert("\(b)% battery", at: 0) }
            if let r = hub.gimbal.rssi { parts.append("\(r) dBm") }
            return parts.joined(separator: " · ")
        }
        return hub.gimbal.msg.isEmpty ? "Gimbal not connected" : hub.gimbal.msg.cameraDisplayText
    }

    @ViewBuilder private var offline: some View {
        VStack(spacing: 12) {
            if !hub.gimbalReachable {
                Text("The phone can't reach CameraMCP on your Mac. It keeps retrying on its own.")
                    .font(.callout).foregroundStyle(Theme.muted).multilineTextAlignment(.center)
                Button("Retry now") { hub.connect() }.buttonStyle(SecondaryButtonStyle())
            } else {
                Text(hub.isHost
                     ? (hub.gimbal.msg.isEmpty ? "Turn the gimbal on and close other gimbal apps, then connect." : hub.gimbal.msg.cameraDisplayText)
                     : "The Mac isn't connected to the gimbal yet.")
                    .font(.callout).foregroundStyle(Theme.muted).multilineTextAlignment(.center)
                Button {
                    hub.connectGimbal()
                } label: {
                    Label(hub.gimbal.isBusy ? "Connecting…" : "Connect gimbal", systemImage: "dot.radiowaves.left.and.right")
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(hub.gimbal.isBusy)
                if hub.gimbal.isBusy {
                    Button("Stop looking") { hub.disconnectGimbal() }.buttonStyle(SecondaryButtonStyle())
                }
            }
        }
        .padding(.top, 20)
    }

    private func actionRow(_ icon: String, _ title: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.system(size: 14, weight: .semibold))
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .padding(.horizontal, 12)
                .background(Theme.surface2, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.line))
        }
        .foregroundStyle(Theme.text)
    }
}

/// Drag to pan/tilt. Streams the joystick (to this phone's gimbal driver, or to the Mac's Lab) at
/// 10 Hz while held and zeroes on release;
/// the driver also stops by itself 400 ms after the last update (dead-man).
struct JoystickPad: View {
    @Environment(HubClient.self) private var hub
    let cap: Int
    @State private var knob: CGSize = .zero
    @State private var held = false
    private let radius: CGFloat = 78

    var body: some View {
        ZStack {
            Circle().fill(Theme.surface2).overlay(Circle().stroke(Theme.line, lineWidth: 1))
            Path { p in
                p.move(to: CGPoint(x: radius, y: 14)); p.addLine(to: CGPoint(x: radius, y: radius * 2 - 14))
                p.move(to: CGPoint(x: 14, y: radius)); p.addLine(to: CGPoint(x: radius * 2 - 14, y: radius))
            }
            .stroke(Theme.line, style: StrokeStyle(lineWidth: 1, dash: [3, 4]))
            Circle()
                .fill(held ? Theme.hot : Theme.surface3)
                .frame(width: 58, height: 58)
                .shadow(color: .black.opacity(0.4), radius: 6, y: 3)
                .offset(knob)
        }
        .frame(width: radius * 2, height: radius * 2)
        .contentShape(Circle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { v in
                    held = true
                    var d = v.translation
                    let len = sqrt(d.width * d.width + d.height * d.height)
                    let maxLen = radius - 29
                    if len > maxLen { d = CGSize(width: d.width / len * maxLen, height: d.height / len * maxLen) }
                    knob = d
                }
                .onEnded { _ in
                    held = false
                    withAnimation(.spring(duration: 0.25)) { knob = .zero }
                    hub.joystick(x: 0, y: 0)
                }
        )
        .task(id: held) {
            guard held else { return }
            let maxLen = radius - 29
            while !Task.isCancelled && held {
                let x = Int((knob.width / maxLen * CGFloat(cap)).rounded())
                let y = Int((-knob.height / maxLen * CGFloat(cap)).rounded())
                hub.joystick(x: x, y: y)
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        .sensoryFeedback(.impact(weight: .light), trigger: held)
        .accessibilityLabel("Joystick")
    }
}
