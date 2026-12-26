import CameraKit
import Foundation
import simd
import DeviceContracts

/// What a height measurement needs from the camera: the LiDAR needs the lens to itself.
@MainActor
protocol MeasurementCamera: AnyObject {
    var isRecording: Bool { get }
    /// Claims the camera for a measurement, synchronously. Throws if it can't be lent now.
    func reserveForMeasurement() throws
    /// Pauses capture so ARKit can open the lens. Only after `reserveForMeasurement()`.
    func pauseForMeasurement() async throws
    /// Gives the camera back; it resumes whatever it was doing if that is still wanted.
    /// Called exactly once after every successful `reserveForMeasurement()`.
    func releaseMeasurement()
}

extension CameraController: MeasurementCamera {}

/// What a height measurement needs from a gimbal: look down, then put things back.
@MainActor
protocol MeasurementGimbal {
    /// Enabled and connected, so it can move now.
    var canMove: Bool { get }
    /// The gimbal's own pitch, in degrees, or nil if it didn't answer.
    func readPitch() async -> Double?
    func tilt(toPitch pitch: Double) async throws
}

/// The LiDAR reader. `FloorProbe` on a phone; a fake in tests.
@MainActor
protocol FloorProbing {
    func run(seconds: Double, wanted: Int, gravity: @escaping () -> SIMD3<Double>?) async throws -> [FloorProbe.Reading]
}

extension FloorProbe: FloorProbing {}

/// One height measurement: how high the camera is above the floor.
///
///     reserve camera ─► wait for rest ─► gimbal looks down ─► pause camera ─► LiDAR (≤ 2 tries)
///          │                                                                     │
///          └───────── on success, error or cancellation ─────────────────────────┤
///                                                                                ▼
///                                       release camera ─► gimbal back (only if nobody moved it)
///
/// The camera is reserved before the first suspension point, so nothing else can grab it
/// mid-way, and released exactly once. The gimbal goes back to where it was only while it
/// still sits where this measurement put it: if a person or another controller moved it in
/// the meantime, their move wins. Single use: make a new one per measurement.
@MainActor
final class HeightMeasurement {
    /// From the middle of the phone to its main camera, in metres, in the phone's own axes
    /// (seen from the screen side the lens sits top right). Close enough for any recent iPhone.
    static let lensOffset = SIMD3<Double>(0.020, 0.059, -0.008)
    /// Within this many degrees of where the measurement left it, the gimbal is still ours to move back.
    static let ownedPitchTolerance = 4.0

    private let motion: SensorController
    private let camera: MeasurementCamera?
    private let gimbal: MeasurementGimbal?
    private let gimbalEnabled: Bool
    private let makeProbe: () -> FloorProbing

    private var reserved = false
    private var restorePitch: Double?
    private var tiltedTo: Double?

    init(motion: SensorController, camera: MeasurementCamera?, gimbal: MeasurementGimbal?,
         gimbalEnabled: Bool, probe: @escaping () -> FloorProbing) {
        self.motion = motion
        self.camera = camera
        self.gimbal = gimbal
        self.gimbalEnabled = gimbalEnabled
        self.makeProbe = probe
    }

    /// Measures and returns the reply of the `measure_height` control.
    func run() async throws -> [String: Any] {
        if camera?.isRecording == true { throw HubError("Stop recording first: measuring borrows the camera for a few seconds.") }
        // Before the first await: nothing may take the camera between the check and the claim.
        try camera?.reserveForMeasurement()
        reserved = camera != nil

        let measured: Measured
        do {
            measured = try await measure()
        } catch {
            await giveBack()
            throw error
        }
        await giveBack()
        return try Self.summarize(readings: measured.readings, pose: measured.pose, moved: measured.moved,
                                  gimbalEnabled: gimbalEnabled, now: motion.now)
    }

    private typealias Measured = (readings: [FloorProbe.Reading], moved: Bool, pose: MotionSample?)

    private func measure() async throws -> Measured {
        motion.start()

        // Someone may still be raising or lowering the stand: a reading taken mid-move is a
        // few centimetres off. Give it time to come to rest first.
        _ = try await motion.waitUntilSteady(timeout: 8)

        // Look down, so the floor fills more of the picture. The phone knows its real tilt; the
        // gimbal knows how to move. Its pitch and the real tilt differ by a constant while it only tilts.
        if let gimbal, gimbal.canMove, let s = motion.fresh(within: 1), s.elevation > -25,
           let pitch = await gimbal.readPitch() {
            try Task.checkCancellation()
            let target = max(-35, pitch + (-32 - s.elevation))
            restorePitch = pitch   // set before moving: a move cut short is still put back
            tiltedTo = target
            do {
                try await gimbal.tilt(toPitch: target)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Measure anyway, as before: the floor may still be in view.
            }
            try Task.checkCancellation()
        }

        if let camera { try await camera.pauseForMeasurement() }
        try await motion.sleep(0.4)
        var readings: [FloorProbe.Reading] = []
        var moved = false
        for attempt in 0..<2 {   // moved while reading: wait for it to rest and read once more
            let rested = try await motion.waitUntilSteady(timeout: attempt == 0 ? 3 : 6)
            let from = motion.now
            readings = try await makeProbe().run(seconds: 3.5, wanted: 12, gravity: { [weak m = self.motion] in m?.gravity })
            try Task.checkCancellation()
            moved = !rested || !motion.isSteady(since: from)
            if !moved { break }
        }
        let pose = motion.last   // the pose it was measured in
        try await motion.sleep(0.3)
        return (readings: readings, moved: moved, pose: pose)
    }

    /// Hands back what this measurement still owns. Runs to the end even if the measuring task
    /// was cancelled: a cancelled caller must not leave the camera paused or the gimbal down.
    private func giveBack() async {
        if reserved {
            reserved = false
            camera?.releaseMeasurement()
        }
        guard let gimbal, let back = restorePitch else { return }
        restorePitch = nil
        let target = tiltedTo
        await Task { @MainActor in
            // A missing reading or a move away from the target means we cannot
            // assume the measurement still owns the gimbal.
            guard gimbal.canMove, let target, let now = await gimbal.readPitch(),
                  gimbal.canMove, abs(now - target) <= Self.ownedPitchTolerance else { return }
            try? await gimbal.tilt(toPitch: back)
        }.value
    }

    // MARK: - Readings → reply

    /// The reply, from the LiDAR readings and the pose they were taken in. Pure.
    static func summarize(readings: [FloorProbe.Reading], pose at: MotionSample?, moved: Bool,
                          gimbalEnabled: Bool, now: Double) throws -> [String: Any] {
        let floors = readings.compactMap { $0.levels.last?.below }.sorted()
        guard !readings.isEmpty else { throw HubError("The LiDAR gave no depth picture.") }
        guard floors.count >= max(3, readings.count / 2) else {
            throw HubError("The LiDAR found no flat surface below the camera. The floor has to be in view and within about 5 m: tilt the camera down and try again.")
        }
        let floor = floors[floors.count / 2]
        let typical = readings.min { abs(($0.levels.last?.below ?? 99) - floor) < abs(($1.levels.last?.below ?? 99) - floor) }!
        func r(_ v: Double, _ p: Double = 100) -> Double { (v * p).rounded() / p }
        var out: [String: Any] = [
            "camera_m": r(floor),
            "t": now,
            "spread_cm": r((floors[floors.count - 1] - floors[0]) * 100, 10),
            "frames": readings.count,
            "surfaces": typical.levels.map { ["below_camera_m": r($0.below), "share_pct": r($0.share * 100, 1)] },
            "meaning": "camera_m: the lens above the lowest flat surface the LiDAR saw, normally the floor. phone_centre_m: the "
                + (gimbalEnabled ? "same for the middle of the phone, which stays put when the gimbal tilts or rotates it."
                                 : "same for the middle of the phone, which stays put when the phone tilts or turns on its mount."),
        ]
        if let at {
            // The lens sits off-centre, so its height changes as the phone tilts. The centre's doesn't.
            let g = SIMD3(at.g.x, at.g.y, at.g.z)
            out["phone_centre_m"] = r(floor + simd_dot(lensOffset, g))
            out["tilt_deg"] = r(at.elevation, 10)
        }
        if moved {
            out["moving"] = true
            out["note"] = "The phone was still moving while this was measured, so it may be a few centimetres off. Measure again once it stands still."
        }
        if let ahead = typical.ahead { out["ahead_m"] = r(ahead) }
        if let a = typical.gravityAgreement { out["gravity_check_deg"] = r(a, 10) }
        return out
    }
}
