import CameraKit
import CameraHub
import Foundation
import DeviceContracts

/// The phone's own motion sensors, as a device on the hub.
///
/// The gimbal only reports how far its motors have been steered. It cannot tell whether the
/// tripod under it is level, or how far the handle has been twisted. The phone can: its
/// accelerometer always knows which way is down, and its gyroscope follows every turn.
///
///     gravity      → how far the camera really tilts up or down, and whether the horizon is level
///     gyroscope    → how far the phone has turned left or right since the app started
///     LiDAR        → how high the camera is above the floor (`HeightMeasurement`, on request)
///
/// A thin adapter: the sensing lives in `SensorController` and the height in
/// `HeightMeasurement`, both of which work with no hub at all. The hub, when there is one,
/// only receives telemetry (the 3D twin's motion stream, state changes, the session log).
@MainActor
final class PhoneSensorsDevice: HubDevice {
    let id = "phone"
    let kind = "phone"
    let title = "iPhone sensors"

    /// One reading. See `MotionSample`.
    typealias Sample = MotionSample

    static let rate = SensorController.rate

    /// The local sensor controller. Usable on its own, with or without the hub.
    let motion: SensorController

    /// Set by the app. The LiDAR needs the lens to itself, so the camera pauses while it reads.
    weak var camera: CameraController?
    /// Set by the app. Looks down for a height measurement while its add-on is on; also says
    /// whether the texts mention a gimbal.
    weak var gimbal: (any GimbalControl)?
    /// Optional telemetry sink: the motion stream for the 3D twin, state changes and the
    /// session log. Nothing here needs it to sense, report or measure.
    weak var hub: (any HubObserver)?

    /// The last height measurement, as reported to controllers.
    private(set) var height: [String: Any]?
    private var probing = false
    private var streamedAt = 0.0

    init(motion: SensorController) {
        self.motion = motion
        motion.onSample = { [weak self] s in self?.stream(s) }
    }

    convenience init() { self.init(motion: SensorController()) }

    var last: Sample? { motion.last }
    var isAvailable: Bool { motion.isAvailable }
    var isRunning: Bool { motion.isRunning }
    /// A gimbal accessory is on, from the gimbal itself rather than the hub.
    var gimbalEnabled: Bool { gimbal?.enabled == true }

    func start() { motion.start() }
    func stop() { motion.stop() }

    /// The 3D twin asks for live angles; it gets the phone's side of the story at the same rate.
    private func stream(_ s: Sample) {
        guard let hub else { return }
        let wanted = hub.callers.compactMap(\.att).max() ?? 0
        guard wanted > 0, s.t - streamedAt >= 1 / min(Self.rate, wanted) - 0.004 else { return }
        streamedAt = s.t
        func r(_ v: Double, _ p: Double = 100_000) -> Double { (v * p).rounded() / p }
        hub.send(["type": "motion", "t": s.t, "g": [r(s.g.x), r(s.g.y), r(s.g.z)], "m": s.m.map { r($0) },
                  "elevation": r(s.elevation, 100), "roll": r(s.roll, 100), "heading": r(s.heading, 100),
                  "turning": r(s.turning, 10), "shaking": r(s.shaking, 1000)],
                 toCallersWhere: { $0.att != nil })
    }

    // MARK: - HubDevice

    /// Without the gimbal add-on the texts say the same without mentioning a gimbal.
    var controls: [ControlSpec] { Self.controls(gimbal: gimbalEnabled).map { $0.inTool("sensors") } }

    static func controls(gimbal: Bool) -> [ControlSpec] { [
        ControlSpec(name: "motion", group: "Sensors", label: "Read the phone's motion sensors",
                    desc: (gimbal ? "Where the phone really points, from its own motion sensors, independent of the gimbal. "
                                  : "Where the phone really points, from its own motion sensors, whatever it is mounted on. ")
                        + "tilt_deg is the camera's tilt above the horizon (+ up) and roll_deg how far the phone is turned about "
                        + "the camera's axis (0 = upright portrait, ±90 = landscape); both come from gravity and are accurate to a "
                        + "fraction of a degree, so horizon_error_deg shows a crooked horizon. heading_deg is which way the camera "
                        + "points left to right (+ right), from the gyroscope only: it starts at an arbitrary value and drifts slowly, "
                        + "so compare two readings taken close together. Averages over `seconds`.",
                    params: [.num("seconds", 0.5, 0, 5, 0.1, unit: "s", desc: "How long to average. 0 = the latest reading.")],
                    agent: true, readOnly: true),
        ControlSpec(name: "measure_height", group: "Sensors", label: "Measure the camera's height",
                    desc: "Measure how high the camera is above the floor, with the phone's LiDAR. "
                        + (gimbal ? "Takes about 6 seconds: the gimbal "
                            + "tilts the camera down so the floor is in view, the live view pauses while the LiDAR reads, then both "
                            + "return to where they were. "
                                  : "Takes about 6 seconds: the floor has to be in view, and the live view pauses while the LiDAR "
                            + "reads, then comes back. ")
                        + "It waits for the phone to stand still first; if it never does, the reply says "
                        + "moving: true and the number may be a few centimetres off. camera_m is the lens's height above the lowest flat surface in view (the floor, "
                        + "if it is within about 5 m); surfaces lists every flat surface found, such as a table top, as metres "
                        + "below the camera; ahead_m is the distance to whatever was in the centre of the picture. Not while recording.",
                    agent: true, motion: gimbal),   // it tilts the gimbal: under the gimbal's motion lease
    ] }

    func stateJSON() -> [String: Any] {
        guard isAvailable else { return ["available": false, "note": "This device has no motion sensors (the Simulator has none)."] }
        guard let s = motion.fresh(within: 3) else {
            var out: [String: Any] = ["available": true, "running": isRunning, "note": "No reading yet."]
            if let height { out["height"] = height }
            return out
        }
        var out = MotionSample.describe([s])
        if let height { out["height"] = height }
        return out
    }

    func call(_ name: String, args: [String: Any], peer: (any DeviceCaller)?) async throws -> [String: Any] {
        if name == "measure_height" { return try await measureHeight(peer: peer) }
        guard name == "motion" else { throw HubError("\(title) has no control \"\(name)\".") }
        return try await motion.read(seconds: args.num("seconds", 0.5))
    }

    // MARK: - Height above the floor

    /// Runs one `HeightMeasurement`, one at a time. The peer is only passed through to the
    /// gimbal, so its moves are attributed to whoever asked.
    func measureHeight(peer: (any DeviceCaller)? = nil) async throws -> [String: Any] {
        guard FloorProbe.isSupported else { throw HubError("This phone has no LiDAR, so it can't measure its height.") }
        return try await measureHeight(peer: peer, probe: { FloorProbe() })
    }

    /// The same, with the LiDAR reader supplied (tests pass a fake).
    func measureHeight(peer: (any DeviceCaller)?, probe: @escaping () -> FloorProbing) async throws -> [String: Any] {
        guard !probing else { throw HubError("A height measurement is already running.") }
        probing = true
        defer { probing = false }
        let enabled = gimbalEnabled
        let gimbalLink = gimbal.map { GimbalMeasurementMount(device: $0, peer: peer) }
        let out = try await HeightMeasurement(motion: motion, camera: camera, gimbal: gimbalLink,
                                              gimbalEnabled: enabled, probe: probe).run()
        height = out
        hub?.deviceStateChanged(self)
        hub?.record(["type": "height", "t": out["t"] ?? motion.now, "camera_m": out["camera_m"] ?? NSNull(),
                     "surfaces": out["surfaces"] ?? []])
        return out
    }
}

/// Whatever gimbal the phone sits on, as a measurement sees it. Moves only while it is on.
@MainActor
struct GimbalMeasurementMount: MeasurementGimbal {
    weak var device: (any GimbalControl)?
    let peer: (any DeviceCaller)?

    var canMove: Bool { device.map { $0.enabled && $0.isConnected } ?? false }

    func readPitch() async -> Double? { await device?.readAngles()?.pitch }

    func tilt(toPitch pitch: Double) async throws {
        guard let device else { return }
        _ = try await device.pointAt(yaw: nil, pitch: pitch, timeout: 6, peer: peer)
    }
}

// Where the camera really points, for a gimbal connector levelling the picture.
extension PhoneSensorsDevice: MotionReference {
    var cameraAttitude: CameraAttitude? {
        last.map { CameraAttitude(t: $0.t, elevation: $0.elevation, roll: $0.roll, gravityZ: $0.g.z) }
    }
}
