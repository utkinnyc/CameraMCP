import CameraKit
import SwiftUI

enum CameraDial: String, CaseIterable {
    case exposure = "Exposure", iso = "ISO", shutter = "Shutter", white = "White balance"
    case bias = "Exposure compensation", focus = "Focus", tools = "Monitor tools"
}

extension CameraExposureMode {
    var shortName: String {
        switch self {
        case .auto: "Auto"
        case .shutterPriority: "S"
        case .isoPriority: "ISO"
        case .manual: "M"
        }
    }
    var title: String { rawValue.replacingOccurrences(of: "_", with: " ").capitalized }
}

struct CameraReadouts: View {
    @Environment(CameraController.self) private var camera
    let vertical: Bool
    let selected: CameraDial?
    let select: (CameraDial) -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.4)) { _ in
            let live = camera.liveReadings
            let shutter = camera.manualExposure ? camera.shutter : live?.shutter ?? 0
            let iso = camera.manualExposure ? camera.iso : live?.iso ?? 0
            let kelvin = camera.whiteBalanceLocked ? camera.whiteBalanceKelvin : live?.kelvin ?? 0
            let layout = vertical ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
            layout {
                cell(.exposure, "AE", camera.exposureMode.shortName, camera.manualExposure)
                cell(.iso, "ISO", iso > 0 ? "\(Int(iso.rounded()))" : "—", camera.manualExposure && camera.exposureMode != .shutterPriority)
                cell(.shutter, "SHUTTER", DialDrawer.shutterText(shutter), camera.manualExposure && camera.exposureMode != .isoPriority)
                cell(.white, "WB", kelvin > 0 ? "\(Int(kelvin.rounded()))K" : "—", camera.whiteBalanceLocked)
                cell(.bias, "EV", String(format: "%+.1f", camera.exposureBias), camera.exposureBias != 0)
                cell(.focus, "FOCUS", camera.manualFocus ? "\(Int(camera.lensPosition * 100))%" : camera.aeafLocked ? "Lock" : "AF", camera.manualFocus)
            }
            .padding(.horizontal, 5).padding(.vertical, 5)
        }
    }

    private func cell(_ id: CameraDial, _ title: String, _ value: String, _ manual: Bool) -> some View {
        Button { select(id) } label: {
            VStack(spacing: 3) {
                Text(title).font(.system(size: 10, weight: .semibold)).tracking(0.35)
                    .foregroundStyle(selected == id ? Theme.hot : .white.opacity(0.64))
                Text(value).font(.system(size: 14, weight: .semibold).monospacedDigit())
                    .foregroundStyle(manual || selected == id ? Theme.hot : .white)
            }
            .lineLimit(1).minimumScaleFactor(0.7)
            .frame(maxWidth: .infinity, minHeight: vertical ? 44 : 47, maxHeight: vertical ? .infinity : nil)
            .background(selected == id ? Theme.hot.opacity(0.14) : Color.clear, in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
        }
        .accessibilityLabel(id.rawValue).accessibilityValue(value)
        .accessibilityAddTraits(selected == id ? .isSelected : [])
    }
}

/// A single adjustment at a time, using the same camera operations as remote changes.
struct DialDrawer: View {
    @Environment(CameraController.self) private var camera
    let dial: CameraDial
    let tools: MonitorTools
    let close: () -> Void
    @State private var sampling = false
    @State private var pullTarget = 0.8

    var body: some View {
        VStack(spacing: 4) {
            HStack {
                Text(dial.rawValue).font(.subheadline.bold())
                Spacer()
                switch dial {
                case .tools: Button("Clear") { tools.clear(); close() }
                case .exposure, .iso, .shutter: Text(camera.exposureMode.title).foregroundStyle(Theme.hot)
                case .bias: Button("Reset") { camera.setExposureBias(0) }
                case .focus: Button(camera.manualFocus ? "Auto focus" : "Manual focus") { camera.setManualFocus(!camera.manualFocus) }
                case .white:
                    Button(camera.whiteBalanceLocked ? "Auto WB" : "Lock WB") {
                        camera.setWhiteBalanceLocked(!camera.whiteBalanceLocked)
                    }
                }
                CameraIcon("xmark", "Close controls", action: close)
            }
            .font(.footnote.bold()).foregroundStyle(Theme.hot)
            .buttonStyle(.plain)
            Group {
                switch dial {
                case .exposure: exposure
                case .iso: iso
                case .shutter: shutter
                case .white: whiteBalance
                case .focus: focus
                case .bias:
                    if camera.exposureMode == .manual {
                        Button("Switch to auto exposure to use EV") { camera.setManualExposure(false) }
                            .frame(minHeight: 44)
                    } else {
                        slider("EV", String(format: "%+.1f", camera.exposureBias),
                               Double(camera.exposureBias), Double(camera.biasRange.lowerBound)...Double(camera.biasRange.upperBound)) {
                            camera.setExposureBias(Float(($0 * 10).rounded() / 10))
                        }
                    }
                case .tools: MonitorControls(tools: tools, close: close)
                }
            }
            .font(.footnote).padding(.bottom, 10)
        }
        .padding(.leading, 14).padding(.trailing, 10)
        .background(Theme.surface.opacity(0.96), in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(.white.opacity(0.15)))
    }

    private var exposure: some View {
        VStack(spacing: 8) {
            HStack(spacing: 5) {
                ForEach([CameraExposureMode.auto, .isoPriority, .shutterPriority, .manual], id: \.self) { mode in
                    Button(mode == .isoPriority ? "ISO" : mode == .shutterPriority ? "Shutter" : mode.title) {
                        do { try camera.setExposure(mode) } catch { camera.flashToast(error.localizedDescription) }
                    }
                    .buttonStyle(ChipButtonStyle(selected: camera.exposureMode == mode, tint: Theme.hot))
                    .accessibilityLabel(mode.title)
                }
            }
            Text(camera.exposureLimit ?? "Set ISO or shutter priority to let the camera adjust the other value.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var iso: some View {
        if camera.exposureMode == .auto || camera.exposureMode == .shutterPriority {
            priorityButton(.isoPriority)
        } else {
            let r = Double(camera.isoRange.lowerBound)...Double(camera.isoRange.upperBound)
            slider("ISO", "\(Int(camera.iso))", Self.logPosition(Double(camera.iso), r), 0...1) {
                camera.setISO(Float(Self.logValue($0, r)))
            }
        }
    }

    private func priorityButton(_ mode: CameraExposureMode) -> some View {
        HStack {
            Button("Use " + (mode == .isoPriority ? "ISO priority" : "shutter priority")) {
                do { try camera.setExposure(mode) } catch { camera.flashToast(error.localizedDescription) }
            }.buttonStyle(ChipButtonStyle(selected: true, tint: Theme.hot))
            Button("Manual") { camera.setManualExposure(true) }.buttonStyle(ChipButtonStyle())
        }
    }

    @ViewBuilder private var shutter: some View {
        if camera.exposureMode == .auto || camera.exposureMode == .isoPriority {
            priorityButton(.shutterPriority)
        } else {
            let longest = ManualExposure.longest(fps: camera.frameRate, video: camera.mode == .video, timeRange: camera.shutterRange)
            let r = camera.shutterRange.lowerBound...max(camera.shutterRange.lowerBound, longest)
            slider("Speed", Self.shutterText(camera.shutter), Self.logPosition(camera.shutter, r), 0...1) {
                camera.setShutter(Self.logValue($0, r))
            }
            if camera.mode == .video {
                HStack(spacing: 4) {
                    Text(String(format: "%.0f°", camera.shutterAngle)).monospacedDigit().foregroundStyle(Theme.hot)
                    Spacer()
                    ForEach([90, 144, 180, 216, 360], id: \.self) { angle in
                        Button("\(angle)°") { camera.setShutterAngle(Double(angle)) }
                            .frame(minWidth: 44, minHeight: 44)
                            .foregroundStyle(camera.shutterTarget == .angle(Double(angle)) ? Theme.hot : .white)
                    }
                }
            }
        }
    }

    private var whiteBalance: some View {
        VStack(spacing: 2) {
            HStack {
                Menu("Light source") {
                    ForEach(WhiteBalancePreset.allCases, id: \.self) { preset in
                        Button(preset.rawValue.capitalized) {
                            do { try camera.setWhiteBalance(preset: preset) } catch { camera.flashToast(error.localizedDescription) }
                        }
                    }
                }
                Spacer()
                Button(sampling ? "Sampling…" : "Sample gray card") {
                    sampling = true
                    Task {
                        defer { sampling = false }
                        do { try await camera.sampleLocalGreyCard() }
                        catch { camera.flashToast(error.localizedDescription) }
                    }
                }.disabled(sampling)
            }
            .buttonStyle(.bordered).controlSize(.regular)
            if camera.whiteBalanceLocked {
                slider("Temp", "\(Int(camera.whiteBalanceKelvin)) K", Double(camera.whiteBalanceKelvin), 2500...10000) {
                    camera.setWhiteBalance(kelvin: Float(($0 / 50).rounded() * 50), tint: camera.whiteBalanceTint)
                }
                slider("Tint", String(format: "%+.0f", camera.whiteBalanceTint), Double(camera.whiteBalanceTint), -100...100) {
                    camera.setWhiteBalance(kelvin: camera.whiteBalanceKelvin, tint: Float($0.rounded()))
                }
            } else { Text("Center a neutral gray card before sampling.").foregroundStyle(.secondary) }
        }
    }

    @ViewBuilder private var focus: some View {
        if camera.manualFocus {
            slider("Distance", "\(Int(camera.lensPosition * 100))%", Double(camera.lensPosition), 0...1) {
                camera.setLensPosition(Float($0))
            }
            HStack {
                slider("Target", "\(Int(pullTarget * 100))%", pullTarget, 0...1) { pullTarget = $0 }
                Button("Pull · 2s") {
                    Task {
                        do { try await camera.rampFocus(to: Float(pullTarget), seconds: 2) }
                        catch { camera.flashToast(error.localizedDescription) }
                    }
                }.buttonStyle(ChipButtonStyle()).disabled(camera.focusRamp != nil)
            }
        } else {
            HStack {
                Text("Tap to focus. Hold to lock.").foregroundStyle(.secondary)
                Spacer()
                Menu("Faces · \(camera.activeFacePriority.rawValue.capitalized)") {
                    ForEach(FacePriority.allCases, id: \.self) { mode in
                        Button(mode.rawValue.capitalized) {
                            do { try camera.setFacePriority(mode) } catch { camera.flashToast(error.localizedDescription) }
                        }
                    }
                }.buttonStyle(.bordered)
            }
        }
    }

    private func slider(_ name: String, _ value: String, _ current: Double, _ range: ClosedRange<Double>,
                        set: @escaping (Double) -> Void) -> some View {
        HStack {
            Text(name)
            if range.lowerBound < range.upperBound {
                Slider(value: Binding(get: { current }, set: set), in: range)
                    .accessibilityLabel(name).accessibilityValue(value)
            }
            Text(value).monospacedDigit().foregroundStyle(Theme.hot).frame(minWidth: 50)
        }.frame(minHeight: 40)
    }

    static func shutterText(_ s: Double) -> String {
        guard s.isFinite, s > 0 else { return "—" }
        return s >= 0.5 ? String(format: "%.1fs", s) : "1/\(Int((1 / s).rounded()))"
    }

    static func logPosition(_ v: Double, _ r: ClosedRange<Double>) -> Double {
        guard r.upperBound > r.lowerBound else { return 0 }
        return log(max(v, r.lowerBound) / r.lowerBound) / log(r.upperBound / r.lowerBound)
    }

    static func logValue(_ p: Double, _ r: ClosedRange<Double>) -> Double {
        r.lowerBound * pow(r.upperBound / r.lowerBound, p)
    }
}

struct RemoteChangeLabel: View {
    @Environment(CameraController.self) private var camera
    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
            let changes = [(CameraController.OpticsArea.focus, "focus"), (.exposure, "exposure"), (.whiteBalance, "white balance")]
            if let first = changes.compactMap({ area, label -> (String, Double)? in
                guard let change = camera.recentOwner(area), change.seconds < 3, change.owner != OpticsOwner.phone else { return nil }
                return ("\(change.owner) · \(label)", change.seconds)
            }).min(by: { $0.1 < $1.1 }) {
                Text(first.0).font(.caption.bold()).lineLimit(1).padding(8).background(.black.opacity(0.75), in: Capsule())
            }
        }
        .allowsHitTesting(false)
    }
}
