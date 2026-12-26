import CameraHub
import DeviceContracts
@testable import FlowLab

// The app ships with no gimbal connector of its own. Tests build the Device Manager the way the
// app's composition root does, with a stand-in gimbal that speaks DeviceContracts only.
extension DeviceManager {
    convenience init(gimbalEnabled: Bool) {
        self.init(connectors: [FakeGimbal.entry], enabled: gimbalEnabled ? [FakeGimbal.manifest.id] : [])
    }

    /// The stand-in gimbal driver, on or off.
    var testGimbal: FakeGimbal { accessory(FakeGimbal.manifest.id) as! FakeGimbal }

    @discardableResult
    func switchGimbal(_ on: Bool) -> Task<Void, Never> { setEnabled(FakeGimbal.manifest.id, on) }
}

extension LabHub {
    @discardableResult
    func switchGimbal(_ on: Bool) -> Task<Void, Never> { deviceManager.switchGimbal(on) }
}

/// A stand-in gimbal: records the stick, and has one motion ("sweep") that runs until stopped.
@MainActor
final class FakeGimbal: GimbalControl {
    static let manifest = ConnectorManifest(
        id: "fakegimbal", name: "Fake Gimbal", kind: "gimbal", summary: "Test", needsBluetooth: false,
        // A typical gimbal handle: shutter, a zoom wheel and ring, a lens button.
        defaultBindings: [
            "shutter_button:single_click": "shutter",
            "dial_wheel:dial_cw_single": "zoom_in", "dial_wheel:dial_cw_start": "zoom_in", "touch_bar:touch_cw": "zoom_in",
            "dial_wheel:dial_ccw_single": "zoom_out", "dial_wheel:dial_ccw_start": "zoom_out", "touch_bar:touch_ccw": "zoom_out",
            "mid_button:single_click": "next_lens",
        ],
        bindingDescriptions: [
            BindingDescription(control: "Shutter button", action: "Photo, or start / stop video"),
            BindingDescription(control: "Dial wheel or touch ring", action: "Zoom in / out"),
            BindingDescription(control: "Middle button", action: "Next lens"),
        ],
        inputs: [
            InputSpec(name: "shutter_button:single_click", label: "Shutter button"),
            InputSpec(name: "dial_wheel:dial_cw_single", label: "Dial clockwise"),
            InputSpec(name: "dial_wheel:dial_ccw_single", label: "Dial counter-clockwise"),
            InputSpec(name: "touch_bar:touch_cw", label: "Touch ring clockwise"),
            InputSpec(name: "touch_bar:touch_ccw", label: "Touch ring counter-clockwise"),
            InputSpec(name: "mid_button:single_click", label: "Middle button"),
        ])
    static let entry = ConnectorEntry(manifest: manifest) { FakeGimbal() }

    let id = "gimbal", kind = "gimbal", title = "Fake Gimbal"
    var manifest: ConnectorManifest { Self.manifest }
    var enabled = true
    weak var hub: (any DeviceHost)?
    weak var sensors: (any MotionReference)?
    var onButton: ((DeviceInputEvent) -> Void)?
    var onEvent: ((DeviceEvent) -> Void)?
    var events: [EventSpec] { [EventSpec(name: "connected", label: "Gimbal connected"),
                               EventSpec(name: "disconnected", label: "Gimbal disconnected")] }
    var observer: (([String: Any]) -> Void)?
    private(set) var isConnected = false
    var state: [String: Any] { ["conn": isConnected ? "connected" : "disconnected"] }
    var statusFlags: [String: Any]? { nil }
    var countsOwnCommands: Bool { false }
    var attitudeMaxHz: Double { 10 }

    private(set) var joys: [(x: Int, y: Int)] = []
    private(set) var sweeps = 0
    private(set) var stops = 0
    private var stopToken = 0

    var controls: [ControlSpec] { [
        // One agent tool, gimbal_aim, the way a real gimbal groups its motions.
        ControlSpec(name: "sweep", group: "Motion", label: "Sweep", agent: true, motion: true).inTool("aim"),
        ControlSpec(name: "angles", group: "Read", label: "Angles", agent: true, readOnly: true).inTool("aim"),
    ] }

    func stateJSON() -> [String: Any] { state }

    func call(_ name: String, args: [String: Any], peer: (any DeviceCaller)?) async throws -> [String: Any] {
        switch name {
        case "sweep":
            sweeps += 1
            let token = stopToken
            for _ in 0..<200 where token == stopToken { try await Task.sleep(for: .milliseconds(10)) }
            return ["stopped": token != stopToken]
        case "angles": return ["yaw": 0.0]
        default: throw HubError("no \(name)")
        }
    }

    func resumeIfWanted() {}
    func connect(by peer: (any DeviceCaller)?, waitForever: Bool) { isConnected = true }
    func disconnect(forget: Bool) async { isConnected = false }
    func stopAll(send: Bool) async {
        stopToken += 1
        if send { stops += 1 }
    }
    func joyUpdate(x: Int, y: Int, peer: (any DeviceCaller)?) { joys.append((x, y)) }
    func pointAt(yaw: Double?, pitch: Double?, timeout: Double, peer: (any DeviceCaller)?) async throws -> [String: Any] { [:] }
    func readAngles() async -> (roll: Double, pitch: Double, yaw: Double)? { (0, 0, 0) }
    func setAttitudeSubscription(peer: any DeviceCaller, on: Bool, hz: Double) {}
}
