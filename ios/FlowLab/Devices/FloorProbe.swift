import ARKit
import Foundation
import simd
import DeviceContracts

/// Measures how high the camera is above the floor, with the phone's LiDAR.
///
/// The LiDAR gives a distance for every point of the picture. Gravity (from the motion
/// sensors) says which way is down. So for every point we know how far it lies *below the
/// camera*. A floor is many points at the same depth below the camera; so is a table top.
///
///     camera ●─────────────► looking slightly down
///            │ ╲  ╲   ╲
///            │  ╲   ╲    ╲          every ray that ends on the floor ends the same
///     height │   ╲    ╲     ╲       distance below the camera, however far away it lands
///            │    ╲     ╲      ╲
///     ───────┴─────●──────●──────●──── floor
///
/// ARKit runs for a couple of seconds to read the LiDAR. It needs the camera to itself, so
/// the caller pauses the camera app's own capture session first (see `HeightMeasurement`).
@MainActor
final class FloorProbe: NSObject, ARSessionDelegate {
    /// A horizontal surface in view.
    struct Level {
        /// Metres from the lens straight down to it.
        var below: Double
        /// Share of the depth picture it fills, 0…1.
        var share: Double
    }

    struct Reading {
        /// Horizontal surfaces, nearest first. The last one is the floor, if the floor is in view.
        var levels: [Level]
        /// Metres to whatever is in the centre of the picture.
        var ahead: Double?
        /// Share of the depth picture with a usable distance, 0…1.
        var valid: Double
        /// Degrees between ARKit's idea of "down" and the motion sensors'. Near 0 when all is well.
        var gravityAgreement: Double?
    }

    static var isSupported: Bool {
        ARWorldTrackingConfiguration.isSupported && ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth)
    }

    private let session = ARSession()
    private var readings: [Reading] = []
    private var seen = 0
    private var failure: String?
    /// Which way is down, in the phone's own axes (x right, y to its top, z out of the screen).
    private var gravity: () -> SIMD3<Double>? = { nil }

    /// Reads the LiDAR for up to `seconds` and returns one reading per usable frame.
    /// Throws `CancellationError` if the task is cancelled; the AR session is paused either way,
    /// so the lens is free again for the camera.
    func run(seconds: Double = 3.5, wanted: Int = 12, gravity: @escaping () -> SIMD3<Double>?) async throws -> [Reading] {
        guard Self.isSupported else { throw HubError("This phone has no LiDAR, so it can't measure distances.") }
        try Task.checkCancellation()
        self.gravity = gravity
        readings = []
        seen = 0
        failure = nil
        let config = ARWorldTrackingConfiguration()
        config.frameSemantics = .sceneDepth
        config.worldAlignment = .gravity
        config.planeDetection = []
        config.environmentTexturing = .none
        config.isLightEstimationEnabled = false
        session.delegate = self
        session.run(config, options: [.resetTracking, .removeExistingAnchors])
        defer {
            session.pause()
            session.delegate = nil
            self.gravity = { nil }
        }
        let end = Date().addingTimeInterval(seconds)
        while Date() < end, readings.count < wanted, failure == nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        if readings.isEmpty, let failure { throw HubError("The LiDAR couldn't start: \(failure)") }
        return readings
    }

    nonisolated func session(_ session: ARSession, didUpdate frame: ARFrame) {
        // ARSession calls its delegate on the main queue (no delegateQueue is set).
        MainActor.assumeIsolated {
            seen += 1
            guard seen > 6 else { return }   // the first depth pictures are still settling
            if let r = Self.analyze(frame, gravityDevice: gravity()) { readings.append(r) }
        }
    }

    nonisolated func session(_ session: ARSession, didFailWithError error: Error) {
        let text = error.localizedDescription
        MainActor.assumeIsolated { failure = text }
    }

    // MARK: - One depth picture → horizontal surfaces

    private static func analyze(_ frame: ARFrame, gravityDevice g: SIMD3<Double>?) -> Reading? {
        guard let depth = frame.sceneDepth else { return nil }
        let map = depth.depthMap
        guard CVPixelBufferGetPixelFormatType(map) == kCVPixelFormatType_DepthFloat32 else { return nil }
        CVPixelBufferLockBaseAddress(map, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
        let conf = depth.confidenceMap
        if let conf { CVPixelBufferLockBaseAddress(conf, .readOnly) }
        defer { if let conf { CVPixelBufferUnlockBaseAddress(conf, .readOnly) } }
        guard let base = CVPixelBufferGetBaseAddress(map) else { return nil }
        let w = CVPixelBufferGetWidth(map), h = CVPixelBufferGetHeight(map)
        let rowBytes = CVPixelBufferGetBytesPerRow(map)
        let confBase = conf.flatMap { CVPixelBufferGetBaseAddress($0) }
        let confRowBytes = conf.map { CVPixelBufferGetBytesPerRow($0) } ?? 0

        // The lens model is given for the full picture; the depth picture is a smaller copy of it.
        let res = frame.camera.imageResolution
        let k = frame.camera.intrinsics
        let sx = Double(w) / Double(res.width), sy = Double(h) / Double(res.height)
        let fx = Double(k[0][0]) * sx, fy = Double(k[1][1]) * sy
        let cx = Double(k[2][0]) * sx, cy = Double(k[2][1]) * sy

        // "Down" in the camera's axes: x along the phone towards its bottom edge, y towards the
        // phone's right edge, z out of the screen (the camera looks along −z).
        let t = frame.camera.transform
        let arDown = simd_normalize(SIMD3<Double>(-Double(t.columns.0.y), -Double(t.columns.1.y), -Double(t.columns.2.y)))
        var down = arDown
        var agreement: Double?
        if let g, simd_length(g) > 0.5 {
            let sensed = simd_normalize(SIMD3<Double>(-g.y, g.x, g.z))
            agreement = acos(max(-1, min(1, simd_dot(sensed, arDown)))) * 180 / .pi
            down = sensed   // the motion sensors have had since launch to settle; ARKit has had a second
        }

        // How far below the camera does each point lie? Count them in 1 cm steps, down to 6 m.
        var hist = [Int](repeating: 0, count: 600)
        var valid = 0
        for v in 0..<h {
            let row = base.advanced(by: v * rowBytes).assumingMemoryBound(to: Float32.self)
            let crow = confBase?.advanced(by: v * confRowBytes).assumingMemoryBound(to: UInt8.self)
            let yn = -(Double(v) + 0.5 - cy) / fy
            for u in 0..<w {
                let d = Double(row[u])
                guard d.isFinite, d > 0.15, d < 6, (crow?[u] ?? 2) >= 1 else { continue }
                valid += 1
                let xn = (Double(u) + 0.5 - cx) / fx
                let below = d * (xn * down.x + yn * down.y - down.z)
                let bin = Int(below * 100)
                if bin >= 8, bin < 600 { hist[bin] += 1 }
            }
        }
        let total = w * h
        guard valid > total / 20 else { return Reading(levels: [], ahead: nil, valid: Double(valid) / Double(total), gravityAgreement: agreement) }

        // A horizontal surface shows up as a spike: many points within a few centimetres of the
        // same depth. A wall spreads its points evenly from top to bottom and makes no spike.
        var band = [Int](repeating: 0, count: 600)   // points within ±2 cm
        for i in 2..<598 { band[i] = hist[i - 2] + hist[i - 1] + hist[i] + hist[i + 1] + hist[i + 2] }
        let needed = max(300, valid / 40)
        var levels: [Level] = []
        var i = 2
        while i < 598 {
            guard band[i] >= needed else { i += 1; continue }
            // climb to the top of this spike, then skip past it
            var peak = i
            var j = i
            while j < 598, band[j] >= needed / 2 {
                if band[j] > band[peak] { peak = j }
                j += 1
            }
            var sum = 0.0, weight = 0.0
            for b in max(0, peak - 4)...min(599, peak + 4) {
                sum += (Double(b) + 0.5) * Double(hist[b])
                weight += Double(hist[b])
            }
            if weight > 0 { levels.append(Level(below: sum / weight / 100, share: weight / Double(total))) }
            i = j + 6
        }

        // Distance to the middle of the picture: the median of a small patch.
        var patch: [Float32] = []
        for v in (h / 2 - 4)...(h / 2 + 4) {
            let row = base.advanced(by: v * rowBytes).assumingMemoryBound(to: Float32.self)
            for u in (w / 2 - 4)...(w / 2 + 4) where row[u].isFinite && row[u] > 0.15 { patch.append(row[u]) }
        }
        patch.sort()
        let ahead = patch.count > 20 ? Double(patch[patch.count / 2]) : nil
        return Reading(levels: levels, ahead: ahead, valid: Double(valid) / Double(total), gravityAgreement: agreement)
    }
}
