import CameraKit
import SwiftUI

/// Monitoring is per viewer. These choices never modify the movie or the photo.
@MainActor @Observable
final class MonitorTools {
    private let defaults: UserDefaults
    var mode: CameraMonitorMode? {
        didSet { defaults.set(mode?.rawValue ?? "off", forKey: "monitor.mode") }
    }
    var grid: Bool { didSet { defaults.set(grid, forKey: "monitor.grid") } }
    var level: Bool { didSet { defaults.set(level, forKey: "monitor.level") } }
    var loupe: Bool { didSet { defaults.set(loupe, forKey: "monitor.loupe") } }
    var center: CGPoint {
        didSet { defaults.set([Double(center.x), Double(center.y)], forKey: "monitor.center") }
    }
    var threshold: Double { didSet { defaults.set(threshold, forKey: "monitor.threshold") } }
    var sensitivity: Double { didSet { defaults.set(sensitivity, forKey: "monitor.sensitivity") } }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let saved = defaults.string(forKey: "monitor.mode") {
            mode = CameraMonitorMode(rawValue: saved)
        } else {
            mode = defaults.bool(forKey: "showHistogram") ? .histogram : nil
        }
        grid = defaults.bool(forKey: "monitor.grid")
        level = defaults.bool(forKey: "monitor.level")
        loupe = defaults.bool(forKey: "monitor.loupe")
        if let point = defaults.array(forKey: "monitor.center") as? [Double], point.count == 2 {
            center = CGPoint(x: point[0], y: point[1])
        } else {
            center = CGPoint(x: 0.5, y: 0.5)
        }
        threshold = defaults.object(forKey: "monitor.threshold") as? Double ?? 0.95
        sensitivity = defaults.object(forKey: "monitor.sensitivity") as? Double ?? 0.5
    }

    var active: Bool { grid || level || needsFrames }
    var needsFrames: Bool { mode != nil || loupe }
    func clear() { grid = false; level = false; loupe = false; mode = nil }
}

private extension CameraMonitorMode {
    var title: String {
        switch self {
        case .falseColor: "False color"
        case .peaking: "Peaking"
        default: rawValue.capitalized
        }
    }
    var icon: String {
        switch self {
        case .zebras: "lines.measurement.horizontal"
        case .peaking: "viewfinder.circle"
        case .falseColor: "paintpalette"
        case .waveform: "waveform"
        case .histogram: "chart.bar.fill"
        }
    }
}

struct MonitorControls: View {
    @Bindable var tools: MonitorTools
    let close: () -> Void
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilitySwitchControlEnabled) private var switchControl
    @State private var adjusting = false

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 4), spacing: 4) {
            tool("Grid", "grid", tools.grid) { tools.grid.toggle(); close() }
            tool("Level", "level", tools.level) { tools.level.toggle(); close() }
            tool("Loupe", "plus.magnifyingglass", tools.loupe) { tools.loupe.toggle(); close() }
            ForEach(CameraMonitorMode.allCases, id: \.self) { mode in
                tool(mode.title, mode.icon, tools.mode == mode) {
                    tools.mode = tools.mode == mode ? nil : mode
                    if tools.mode != .zebras && tools.mode != .peaking { close() }
                }
            }
        }
        .task(id: idleTimer) {
            guard idleTimer != nil else { return }
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            close()
        }
        if tools.mode == .zebras {
            HStack {
                Text("Threshold · \(Int((tools.threshold * 100).rounded()))%")
                Slider(value: $tools.threshold, in: 0.5...1, step: 0.01, onEditingChanged: edit)
                    .accessibilityLabel("Zebra threshold")
            }
        } else if tools.mode == .peaking {
            HStack {
                Text("Sensitivity · \(Int((tools.sensitivity * 100).rounded()))%")
                Slider(value: $tools.sensitivity, in: 0...1, step: 0.01, onEditingChanged: edit)
                    .accessibilityLabel("Peaking sensitivity")
            }
        }
    }

    // Changing tools starts a fresh interval. Never dismiss during a drag or
    // while someone is navigating the buttons with assistive technology.
    private var idleTimer: String? {
        guard !adjusting, !voiceOver, !switchControl else { return nil }
        return tools.mode?.rawValue ?? "off"
    }

    private func edit(_ editing: Bool) {
        adjusting = editing
        if !editing && !voiceOver && !switchControl { close() }
    }

    private func tool(_ title: String, _ icon: String, _ on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 17))
                Text(title).font(.system(size: 11, weight: .medium)).lineLimit(1).minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity, minHeight: 50)
            .foregroundStyle(on ? Theme.hot : .white)
            .background(.white.opacity(on ? 0.15 : 0.05), in: RoundedRectangle(cornerRadius: 10))
        }.accessibilityLabel(title).accessibilityAddTraits(on ? .isSelected : [])
    }
}

struct MonitorOverlay: View {
    @Environment(CameraController.self) private var camera
    @Environment(AppModel.self) private var model
    let tools: MonitorTools
    let gimbalShown: Bool
    @State private var image: UIImage?
    @State private var detail: UIImage?
    @State private var problem: String?

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if let image, let mode = tools.mode {
                    let scope = mode == .histogram || mode == .waveform
                    if scope {
                        // Only recolor the phone's plots. Keep exposure bands, peaking,
                        // camera frames and the shared monitoring feed untouched.
                        Image(uiImage: image).resizable().scaledToFit().frame(width: 140)
                            .saturation(0).contrast(1.25).colorMultiply(Theme.accent)
                            .clipShape(RoundedRectangle(cornerRadius: 8)).padding(10)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    } else {
                        Image(uiImage: image).resizable().scaledToFill()
                            .scaleEffect(x: camera.position == .front ? -1 : 1)
                            .frame(width: geo.size.width, height: geo.size.height).clipped()
                    }
                }
                if tools.grid {
                    Path { p in
                        for f in [1.0 / 3, 2.0 / 3] {
                            let x = geo.size.width * f, y = geo.size.height * f
                            p.move(to: .init(x: x, y: 0)); p.addLine(to: .init(x: x, y: geo.size.height))
                            p.move(to: .init(x: 0, y: y)); p.addLine(to: .init(x: geo.size.width, y: y))
                        }
                    }.stroke(.white.opacity(0.6), lineWidth: 0.6).shadow(radius: 1)
                }
                if tools.level {
                    TimelineView(.periodic(from: .now, by: 0.08)) { _ in
                        if let sample = model.devices.sensors.motion.fresh(within: 1), abs(sample.g.z) < 0.94 {
                            let roll = sample.roll.remainder(dividingBy: 90)
                            Capsule().fill(.white).frame(width: 124, height: 1)
                            Capsule().fill(abs(roll) < 1 ? Theme.hot : .white)
                                .frame(width: 84, height: 3).rotationEffect(.degrees(-roll))
                        }
                    }.shadow(radius: 2)
                }
                if let detail, tools.loupe {
                    Image(uiImage: detail).resizable().scaledToFill().frame(width: 116, height: 116)
                        .scaleEffect(x: camera.position == .front ? -1 : 1)
                        .clipShape(Circle()).overlay(Circle().strokeBorder(Theme.hot, lineWidth: 2))
                        .padding(12).padding(.top, gimbalShown ? 46 : 0)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
                if let problem {
                    Text(problem).font(.caption).padding(8).background(.black.opacity(0.8), in: Capsule())
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .onChange(of: tools.needsFrames, initial: true) { _, needed in camera.setMonitoring(needed) }
        .onDisappear { camera.setMonitoring(false) }
        .task(id: Request(mode: tools.mode, loupe: tools.loupe, ready: camera.previewReady, sharing: camera.liveViewEnabled)) {
            image = nil; detail = nil; problem = nil
            guard tools.needsFrames, camera.previewReady else { return }
            while !Task.isCancelled {
                let tap = camera.monitorFrames
                var frame: UIImage?, crop: UIImage?
                if let mode = tools.mode {
                    let jpeg = await tap.monitor(mode, maxWidth: 360, zebraThreshold: tools.threshold,
                                                 peakingSensitivity: tools.sensitivity)
                    frame = jpeg.flatMap { UIImage(data: $0.data) }
                }
                if tools.loupe {
                    let region = await tap.loupe(center: tools.center, zoom: 4, width: 270, peaking: tools.mode == .peaking)
                    crop = region.flatMap { UIImage(data: $0.jpeg.data) }
                }
                guard !Task.isCancelled else { return }
                image = frame; detail = crop
                if (tools.mode != nil && frame == nil) || (tools.loupe && crop == nil) {
                    problem = camera.liveViewProblem ?? (camera.isRecording ? "Enable monitoring before recording." : "Waiting for frames…")
                } else { problem = nil }
                try? await Task.sleep(for: .milliseconds(135))
            }
        }
    }

    private struct Request: Equatable {
        let mode: CameraMonitorMode?
        let loupe, ready, sharing: Bool
    }
}
