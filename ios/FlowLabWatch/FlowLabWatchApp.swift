import SwiftUI
import WatchKit

/// CameraMCP for Apple Watch: a wrist remote for the camera on the gimbal. See what the camera
/// sees, pan and tilt by dragging on the picture, shoot, and run the gimbal's one-tap moves.
/// Everything goes through the iPhone app, which is the camera and the hub.
@main
struct FlowLabWatchApp: App {
    @State private var link = WatchLink()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            WatchRoot()
                .environment(link)
                .tint(Theme.accent)
                .task { link.activate() }
                .onChange(of: phase) { _, p in
                    WatchLog.note("scenePhase \(p)")
                    link.sceneChanged(active: p == .active)
                }
        }
    }
}

struct WatchRoot: View {
    @Environment(WatchLink.self) private var link
    @Environment(\.scenePhase) private var phase
    @Environment(\.isLuminanceReduced) private var dimmed
    @State private var page = 0

    var body: some View {
        NavigationStack {
            TabView(selection: $page) {
                RemotePage().tag(0)
                if link.state.gimbal { GimbalPage().tag(1) }
                CameraPage().tag(2)
            }
            .tabViewStyle(.verticalPage)
            .onChange(of: dimmed) { _, d in WatchLog.note("luminanceReduced \(d)") }
            .onChange(of: page) { _, p in WatchLog.note("page \(p)") }
            .onChange(of: link.state.gimbal) { _, on in if !on && page == 1 { page = 0 } }
            // Under the clock, and never over STOP or the shutter.
            .overlay(alignment: .top) { ToastView() }
        }
        // The picture only travels while it is on screen: it costs both batteries.
        .task(id: wantsPicture) {
            guard wantsPicture else { return link.wantPicture(false) }
            while !Task.isCancelled {
                link.wantPicture(true)
                try? await Task.sleep(for: .seconds(2))
            }
        }
        #if DEBUG
        .task { await WatchScript.run(link) { page = $0 } }
        #endif
    }

    private var wantsPicture: Bool { page == 0 && phase == .active && link.reachable }
}

/// Gimbal battery / link next to the clock.
struct StatusBadge: View {
    @Environment(WatchLink.self) private var link

    var body: some View {
        if link.state.gimbal { badge }
    }

    private var badge: some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(text).font(.system(size: 13, weight: .semibold).monospacedDigit())
        }
        .foregroundStyle(Theme.text)
        // Readable over the live picture too.
        .padding(.horizontal, 6).padding(.vertical, 2)
        .background(.black.opacity(0.45), in: Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
    }

    private var color: Color {
        let s = link.state
        if !link.phoneHere { return Theme.muted }
        if !s.hubOnline { return Theme.danger }
        return s.conn == "connected" ? Theme.ok : s.gimbalBusy ? Theme.warn : Theme.danger
    }

    private var text: String {
        let s = link.state
        guard link.phoneHere, s.hubOnline else { return "Flow" }
        if s.conn == "connected" { return s.battery.map { "\($0)%" } ?? "On" }
        return s.gimbalBusy ? "…" : "Off"
    }

    private var label: String {
        let s = link.state
        guard link.phoneHere else { return "iPhone not connected" }
        if s.conn == "connected" { return s.battery.map { "Gimbal connected, battery \($0) percent" } ?? "Gimbal connected" }
        return s.gimbalBusy ? "Connecting to the gimbal" : "Gimbal not connected"
    }
}

/// Shown instead of the controls while something between the watch and the gimbal is down.
struct NotReadyView: View {
    @Environment(WatchLink.self) private var link

    var body: some View {
        let s = link.state
        VStack(spacing: 6) {
            Image(systemName: icon).font(.system(size: 22)).foregroundStyle(Theme.muted)
            Text(title).font(.headline).multilineTextAlignment(.center)
                .lineLimit(3).fixedSize(horizontal: false, vertical: true)
            if let detail {
                Text(detail).font(.system(size: 12)).foregroundStyle(Theme.muted).multilineTextAlignment(.center)
                    .lineLimit(3).fixedSize(horizontal: false, vertical: true)
            }
            if link.phoneHere && s.hubOnline && s.gimbal {
                Button {
                    link.gimbal(.connect)
                } label: {
                    Text(s.gimbalBusy ? "Connecting…" : "Connect gimbal")
                }
                .tint(Theme.accent)
                .disabled(s.gimbalBusy)
            } else if !link.phoneHere {
                Button("Retry") { link.hello() }
            }
        }
        .padding(.horizontal, 4)
    }

    private var icon: String {
        if !link.phoneHere { return "iphone.slash" }
        if link.state.hubOnline && !link.state.gimbal { return "camera" }
        return link.state.hubOnline ? "dot.radiowaves.left.and.right" : link.state.host ? "iphone" : "desktopcomputer"
    }

    private var title: String {
        let s = link.state
        if !link.phoneHere { return "Open CameraMCP on your iPhone" }
        switch s.hub {
        case "online" where !s.gimbal: return "Open the camera on your iPhone"
        case "online": return s.gimbalBusy ? "Looking for the gimbal…" : "Gimbal not connected"
        case "setup": return "Finish setting up CameraMCP on your iPhone"
        case "connecting": return "iPhone is joining the Lab on your Mac…"
        default: return "iPhone can't reach the Lab on your Mac"
        }
    }

    private var detail: String? {
        let s = link.state
        if !link.phoneHere { return link.error == title ? nil : link.error }
        if s.hubOnline && !s.gimbal { return "The watch works while CameraMCP shows its camera." }
        if s.hubOnline { return s.gimbalMsg.isEmpty ? "Turn the gimbal on and close other gimbal apps." : s.gimbalMsg }
        return s.hubMsg
    }
}

/// A line from the phone, over whichever page is showing.
struct ToastView: View {
    @Environment(WatchLink.self) private var link

    var body: some View {
        ZStack {
            if let t = link.toast {
                Text(t.text)
                    .font(.system(size: 13, weight: .semibold))
                    .multilineTextAlignment(.center)
                    .lineLimit(4)
                    .minimumScaleFactor(0.8)
                    .foregroundStyle(t.good == nil ? Theme.text : Theme.accentInk)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(t.good == true ? Theme.ok : t.good == false ? Theme.warn : Theme.surface3,
                                in: RoundedRectangle(cornerRadius: 12))
                    .padding(.horizontal, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .id(t.id)
            }
        }
        .animation(.snappy(duration: 0.2), value: link.toast)
        .allowsHitTesting(false)
    }
}

/// A big rounded tile button.
struct Tile: View {
    let icon: String
    let title: String
    var detail: String? = nil
    var tint: Color = Theme.surface3
    var ink: Color = Theme.text
    let action: () -> Void

    var body: some View {
        Button {
            WKInterfaceDevice.current().play(.click)
            action()
        } label: {
            VStack(spacing: 2) {
                Image(systemName: icon).font(.system(size: 17, weight: .semibold)).frame(height: 21)
                HStack(spacing: 4) {
                    Text(title)
                    if let detail { Text(detail).monospacedDigit().opacity(0.7) }
                }
                .font(.system(size: 12, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.7)
            }
            .foregroundStyle(ink)
            .padding(.horizontal, 3)
            .frame(maxWidth: .infinity, minHeight: 36, maxHeight: .infinity)
            .background(tint, in: RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(detail.map { "\(title), \($0)" } ?? title)
    }
}
