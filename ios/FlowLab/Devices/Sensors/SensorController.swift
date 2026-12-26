import CoreMotion
import Foundation
import DeviceContracts

/// Where motion samples come from. CoreMotion on a phone; a fake in tests.
@MainActor
protocol MotionSource: AnyObject {
    var isAvailable: Bool { get }
    /// Deliver samples on the main actor at about `rate` per second until `stop()`.
    func start(rate: Double, onSample: @escaping @MainActor (MotionSample) -> Void)
    func stop()
}

/// The phone's device-motion stream.
///
/// Turning is measured without the compass (`.xArbitraryZVertical`). The gimbal's motors and
/// the magnetic clamp sit right behind the phone, so a compass reading there is useless. The
/// price is a slow drift (a few degrees over many minutes), and no idea where north is.
@MainActor
final class CoreMotionSource: MotionSource {
    private let manager = CMMotionManager()
    private let queue: OperationQueue = {
        let q = OperationQueue()
        q.name = "flowlab.motion"
        q.maxConcurrentOperationCount = 1
        return q
    }()

    var isAvailable: Bool { manager.isDeviceMotionAvailable }

    func start(rate: Double, onSample: @escaping @MainActor (MotionSample) -> Void) {
        manager.deviceMotionUpdateInterval = 1 / rate
        manager.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: queue) { motion, _ in
            guard let d = motion else { return }
            let r = d.attitude.rotationMatrix
            let w = d.rotationRate, a = d.userAcceleration
            let sample = MotionSample(
                t: Date().timeIntervalSince1970,
                g: (d.gravity.x, d.gravity.y, d.gravity.z),
                m: [r.m11, r.m12, r.m13, r.m21, r.m22, r.m23, r.m31, r.m32, r.m33],
                turning: (w.x * w.x + w.y * w.y + w.z * w.z).squareRoot() * 180 / .pi,
                shaking: (a.x * a.x + a.y * a.y + a.z * a.z).squareRoot())
            Task { @MainActor in onSample(sample) }
        }
    }

    func stop() { manager.stopDeviceMotionUpdates() }
}

/// The phone's own motion sensors, on the phone, with no hub involved.
///
/// Keeps the latest reading and the last few seconds of them, answers "where does the camera
/// point" and "is the phone standing still". `PhoneSensorsDevice` adapts it to the hub;
/// `HeightMeasurement` uses it to wait for the phone to come to rest.
@MainActor
final class SensorController {
    static let rate = 30.0
    /// How many seconds of samples are kept, so a reading can be averaged.
    static let keepSeconds = 6.0

    private let source: MotionSource
    private let clock: () -> Double
    /// How the controller waits. Real time on a phone; a fake clock in tests. Throws on cancellation.
    let sleep: (Double) async throws -> Void

    private(set) var last: MotionSample?
    private(set) var recent: [MotionSample] = []
    private(set) var isRunning = false
    /// Called on every new sample, after `last` and `recent` are updated.
    var onSample: ((MotionSample) -> Void)?

    init(source: MotionSource,
         clock: @escaping () -> Double = { Date().timeIntervalSince1970 },
         sleep: @escaping (Double) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64(max(0, $0) * 1e9)) }) {
        self.source = source
        self.clock = clock
        self.sleep = sleep
    }

    convenience init() { self.init(source: CoreMotionSource()) }

    var isAvailable: Bool { source.isAvailable }
    var now: Double { clock() }

    func start() {
        guard !isRunning, isAvailable else { return }
        isRunning = true
        source.start(rate: Self.rate) { [weak self] sample in self?.took(sample) }
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        source.stop()
    }

    private func took(_ s: MotionSample) {
        guard isRunning else { return }   // a sample already queued when the stream stopped
        last = s
        recent.append(s)
        let keep = Int(Self.rate * Self.keepSeconds)
        if recent.count > keep { recent.removeFirst(recent.count - keep) }
        onSample?(s)
    }

    /// The latest sample if it is younger than `maxAge` seconds.
    func fresh(within maxAge: Double) -> MotionSample? {
        guard let s = last, now - s.t < maxAge else { return nil }
        return s
    }

    /// Which way is down, from the latest sample.
    var gravity: SIMD3<Double>? { last.map { SIMD3($0.g.x, $0.g.y, $0.g.z) } }

    // MARK: - Standing still

    /// Still enough to measure from since `from`: at least five samples, all of them still.
    func isSteady(since from: Double) -> Bool {
        let window = recent.filter { $0.t >= from }
        return window.count >= 5 && window.allSatisfy(\.isStill)
    }

    /// Waits until the phone has been still for `quiet` seconds. False if it never came to
    /// rest within `timeout`. Throws `CancellationError` if the task is cancelled.
    func waitUntilSteady(quiet: Double = 0.6, timeout: Double) async throws -> Bool {
        let end = now + timeout
        while true {
            try Task.checkCancellation()
            if isSteady(since: now - quiet) { return true }
            if now >= end { return false }
            try await sleep(0.1)
        }
    }

    // MARK: - Reading

    /// Averages the motion over `seconds` (0 = the latest reading), starting the sensors if
    /// they are off. The `motion` control's reply.
    func read(seconds: Double) async throws -> [String: Any] {
        guard isAvailable else { throw HubError("This device has no motion sensors.") }
        start()
        let seconds = max(0, min(5, seconds))
        let from = now
        if seconds > 0 { try await sleep(seconds) }
        var window = recent.filter { $0.t >= from }
        if window.isEmpty, let s = fresh(within: 1) { window = [s] }
        if window.isEmpty {   // just started: give the sensors a moment
            try await sleep(0.4)
            window = fresh(within: 1).map { [$0] } ?? []
        }
        guard !window.isEmpty else { throw HubError("The motion sensors gave no reading.") }
        var out = MotionSample.describe(window)
        out["samples"] = window.count
        return out
    }
}
