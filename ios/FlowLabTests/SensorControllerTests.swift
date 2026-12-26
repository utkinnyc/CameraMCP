@testable import CameraKit
import CameraHub
import XCTest
import simd
@testable import FlowLab
import DeviceContracts

/// The local sensor controller and the height measurement, with fake motion, camera, gimbal
/// and LiDAR (docs/designs/cameramcp/README.md: "Keep sensing local"). No hub, no hardware.
@MainActor
final class SensorControllerTests: XCTestCase {

    // MARK: - Fakes

    final class Clock {
        var t = 1_000.0
    }

    final class FakeMotion: MotionSource {
        var isAvailable = true
        var onSample: (@MainActor (MotionSample) -> Void)?
        var starts = 0, stops = 0
        func start(rate: Double, onSample: @escaping @MainActor (MotionSample) -> Void) {
            starts += 1
            self.onSample = onSample
        }
        func stop() { stops += 1; onSample = nil }
        func emit(_ s: MotionSample) { onSample?(s) }
    }

    final class FakeCamera: MeasurementCamera {
        var isRecording = false
        var reserveError: Error?
        var pauseError: Error?
        var log: [String] = []
        nonisolated init() {}   // usable as a default argument
        func reserveForMeasurement() throws {
            log.append("reserve")
            if let reserveError { throw reserveError }
        }
        func pauseForMeasurement() async throws {
            log.append("pause")
            if let pauseError { throw pauseError }
        }
        func releaseMeasurement() { log.append("release") }
    }

    final class GimbalState {
        var canMove = true
        var pitch: Double? = 0
        var moves: [Double] = []
        var onTilt: (() -> Void)?
    }

    struct FakeGimbal: MeasurementGimbal {
        let state: GimbalState
        var canMove: Bool { state.canMove }
        func readPitch() async -> Double? { state.pitch }
        func tilt(toPitch pitch: Double) async throws {
            state.moves.append(pitch)
            state.pitch = pitch
            state.onTilt?()
        }
    }

    struct FakeProbe: FloorProbing {
        var readings: [FloorProbe.Reading]
        var error: Error?
        var during: () -> Void = {}
        func run(seconds: Double, wanted: Int, gravity: @escaping () -> SIMD3<Double>?) async throws -> [FloorProbe.Reading] {
            XCTAssertNotNil(gravity(), "the probe reads gravity from the live sensors")
            during()
            if let error { throw error }
            return readings
        }
    }

    final class TaskBox { var task: Task<[String: Any], Error>? }

    private var clock: Clock!
    private var source: FakeMotion!
    private var motion: SensorController!
    /// Shaking added to the samples the fake stream produces.
    private var shaking = 0.002

    override func setUp() async throws {
        clock = Clock()
        source = FakeMotion()
        let c = clock!
        motion = SensorController(source: source, clock: { c.t }, sleep: { [weak self] seconds in
            try Task.checkCancellation()
            self?.pass(seconds)
            await Task.yield()
        })
    }

    /// Upright portrait, level, camera looking at the horizon.
    private func sample(at t: Double, shaking: Double = 0.002, gz: Double = 0) -> MotionSample {
        let gy = -(1 - gz * gz).squareRoot()
        return MotionSample(t: t, g: (0, gy, gz), m: [1, 0, 0, 0, 0, 1, 0, -1, 0], turning: 0.1, shaking: shaking)
    }

    /// Advances the fake clock, streaming samples at 30 Hz as a running sensor would.
    private func pass(_ seconds: Double) {
        let steps = max(1, Int((seconds * SensorController.rate).rounded()))
        for _ in 0..<steps {
            clock.t += seconds / Double(steps)
            source.emit(sample(at: clock.t, shaking: shaking))
        }
    }

    private func reading(_ floor: Double?) -> FloorProbe.Reading {
        FloorProbe.Reading(levels: floor.map { [FloorProbe.Level(below: 0.8, share: 0.1), FloorProbe.Level(below: $0, share: 0.4)] } ?? [],
                           ahead: 2.346, valid: 0.9, gravityAgreement: 1.23)
    }

    private func floorReadings() -> [FloorProbe.Reading] {
        [1.52, 1.50, 1.51, 1.49, 1.50, 1.53, 1.50, 1.48, 1.51, 1.50, 1.52, 1.50].map { reading($0) }
    }

    /// A LiDAR read that takes 3.5 s of (fake) time, as the real one does, then runs `also`.
    private func probe(_ readings: [FloorProbe.Reading]? = nil, error: Error? = nil,
                       also: @escaping () -> Void = {}) -> FakeProbe {
        FakeProbe(readings: readings ?? floorReadings(), error: error, during: { [unowned self] in
            self.pass(3.5)
            also()
        })
    }

    private func measurement(camera: FakeCamera? = FakeCamera(), gimbal: GimbalState? = GimbalState(),
                             probe: FakeProbe? = nil) -> HeightMeasurement {
        let probe = probe ?? self.probe()
        return HeightMeasurement(motion: motion, camera: camera, gimbal: gimbal.map { FakeGimbal(state: $0) },
                                 gimbalEnabled: gimbal != nil, probe: { probe })
    }

    // MARK: - Samples

    func testSampleAngles() {
        let level = sample(at: 0)
        XCTAssertEqual(level.elevation, 0, accuracy: 1e-9)
        XCTAssertEqual(level.roll, 0, accuracy: 1e-9)
        let up = sample(at: 0, gz: 0.5)
        XCTAssertEqual(up.elevation, 30, accuracy: 1e-9)
        let landscape = MotionSample(t: 0, g: (-1, 0, 0), m: Array(repeating: 0, count: 9), turning: 0, shaking: 0)
        XCTAssertEqual(landscape.roll, -90, accuracy: 1e-9)
    }

    func testDescribeAveragesAndNamesTheOrientation() {
        let out = MotionSample.describe([sample(at: 0), sample(at: 0.1, gz: 0.02), sample(at: 0.2)])
        XCTAssertEqual(out["available"] as? Bool, true)
        XCTAssertEqual(out["orientation"] as? String, "portrait")
        XCTAssertEqual(out["roll_deg"] as? Double, 0)
        XCTAssertEqual(out["horizon_error_deg"] as? Double, 0)
        XCTAssertNotNil(out["tilt_jitter_deg"])
        let down = MotionSample.describe([sample(at: 0, gz: -0.99)])
        XCTAssertEqual(down["orientation"] as? String, "camera pointing down")
        XCTAssertNil(down["horizon_error_deg"])
    }

    // MARK: - SensorController

    func testStartStopAndKeepsAFewSeconds() {
        var seen = 0
        motion.onSample = { _ in seen += 1 }
        motion.start()
        motion.start()
        XCTAssertEqual(source.starts, 1, "starting twice opens one stream")
        XCTAssertTrue(motion.isRunning)
        pass(10)
        XCTAssertEqual(seen, 300)
        XCTAssertEqual(motion.recent.count, Int(SensorController.rate * SensorController.keepSeconds))
        XCTAssertEqual(motion.last?.t ?? 0, clock.t, accuracy: 1e-9)
        motion.stop()
        XCTAssertFalse(motion.isRunning)
        XCTAssertEqual(source.stops, 1)
    }

    func testUnavailableNeverStarts() async {
        source.isAvailable = false
        motion.start()
        XCTAssertFalse(motion.isRunning)
        do {
            _ = try await motion.read(seconds: 0)
            XCTFail("no sensors, no reading")
        } catch {
            XCTAssertEqual(error.localizedDescription, "This device has no motion sensors.")
        }
    }

    func testSteadiness() async throws {
        motion.start()
        pass(1)
        XCTAssertTrue(motion.isSteady(since: clock.t - 0.6))
        let rested = try await motion.waitUntilSteady(timeout: 1)
        XCTAssertTrue(rested)
        shaking = 0.2   // someone adjusting the stand
        pass(1)
        XCTAssertFalse(motion.isSteady(since: clock.t - 0.6))
        let start = clock.t
        let restedWhileShaking = try await motion.waitUntilSteady(timeout: 2)
        XCTAssertFalse(restedWhileShaking)
        XCTAssertGreaterThanOrEqual(clock.t - start, 2)
    }

    func testWaitingIsCancellable() async {
        motion.start()
        shaking = 0.2
        let m = motion!
        let task = Task { try await m.waitUntilSteady(timeout: 60) }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("cancelled")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testReadAveragesOverSeconds() async throws {
        let out = try await motion.read(seconds: 0.5)
        XCTAssertTrue(motion.isRunning, "reading starts the sensors")
        XCTAssertEqual(out["samples"] as? Int, 15)
        XCTAssertEqual(out["tilt_deg"] as? Double, 0)
        let latest = try await motion.read(seconds: 0)
        XCTAssertEqual(latest["samples"] as? Int, 1)
    }

    func testStalledSourceDoesNotReportAnOldSampleAsCurrent() async {
        motion.start()
        pass(1)
        clock.t += 10
        source.stop()
        do {
            _ = try await motion.read(seconds: 0)
            XCTFail("an old reading should not be returned")
        } catch {
            XCTAssertEqual(error.localizedDescription, "The motion sensors gave no reading.")
        }
    }

    // MARK: - Height measurement

    func testMeasuresAndPutsEverythingBack() async throws {
        let camera = FakeCamera(), gimbal = GimbalState()
        gimbal.pitch = 5
        motion.start()
        pass(1)
        let out = try await measurement(camera: camera, gimbal: gimbal).run()
        XCTAssertEqual(camera.log, ["reserve", "pause", "release"])
        XCTAssertEqual(gimbal.moves, [-27, 5], "looks down by 32°, then back to where it was")
        XCTAssertEqual(out["camera_m"] as? Double, 1.5)
        XCTAssertEqual(out["frames"] as? Int, 12)
        XCTAssertEqual(out["spread_cm"] as? Double, 5)
        XCTAssertEqual(out["ahead_m"] as? Double, 2.35)
        XCTAssertEqual(out["gravity_check_deg"] as? Double, 1.2)
        XCTAssertEqual(out["tilt_deg"] as? Double, 0)
        XCTAssertEqual(out["phone_centre_m"] as? Double, 1.44)   // the lens sits 5.9 cm above the centre
        XCTAssertNil(out["moving"])
        XCTAssertEqual((out["surfaces"] as? [[String: Double]])?.count, 2)
        XCTAssertTrue((out["meaning"] as? String ?? "").contains("gimbal"))
    }

    func testWithoutGimbalOrCameraStillMeasures() async throws {
        motion.start()
        pass(1)
        let out = try await measurement(camera: nil, gimbal: nil).run()
        XCTAssertEqual(out["camera_m"] as? Double, 1.5)
        XCTAssertFalse((out["meaning"] as? String ?? "").contains("gimbal"))
    }

    func testDisconnectedGimbalIsLeftAlone() async throws {
        let gimbal = GimbalState()
        gimbal.canMove = false
        motion.start()
        pass(1)
        _ = try await measurement(gimbal: gimbal).run()
        XCTAssertEqual(gimbal.moves, [])
    }

    func testRecordingRefusesBeforeReserving() async {
        let camera = FakeCamera(), gimbal = GimbalState()
        camera.isRecording = true
        do {
            _ = try await measurement(camera: camera, gimbal: gimbal).run()
            XCTFail("not while recording")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Stop recording first: measuring borrows the camera for a few seconds.")
        }
        XCTAssertEqual(camera.log, [])
        XCTAssertEqual(gimbal.moves, [])
    }

    func testReserveFailureTouchesNothing() async {
        let camera = FakeCamera(), gimbal = GimbalState()
        camera.reserveError = HubError("busy")
        motion.start()
        pass(1)
        do {
            _ = try await measurement(camera: camera, gimbal: gimbal).run()
            XCTFail("the camera wasn't lent")
        } catch {
            XCTAssertEqual(error.localizedDescription, "busy")
        }
        XCTAssertEqual(camera.log, ["reserve"], "nothing to release: it was never reserved")
        XCTAssertEqual(gimbal.moves, [])
    }

    func testPauseFailureStillReleasesAndRestores() async {
        let camera = FakeCamera(), gimbal = GimbalState()
        camera.pauseError = HubError("no pause")
        motion.start()
        pass(1)
        do {
            _ = try await measurement(camera: camera, gimbal: gimbal).run()
            XCTFail("pause failed")
        } catch {
            XCTAssertEqual(error.localizedDescription, "no pause")
        }
        XCTAssertEqual(camera.log, ["reserve", "pause", "release"])
        XCTAssertEqual(gimbal.moves, [-32, 0])
    }

    func testProbeFailureStillReleasesAndRestores() async {
        let camera = FakeCamera(), gimbal = GimbalState()
        motion.start()
        pass(1)
        let probe = self.probe([], error: HubError("The LiDAR couldn't start: x"))
        do {
            _ = try await measurement(camera: camera, gimbal: gimbal, probe: probe).run()
            XCTFail("probe failed")
        } catch {
            XCTAssertEqual(error.localizedDescription, "The LiDAR couldn't start: x")
        }
        XCTAssertEqual(camera.log, ["reserve", "pause", "release"])
        XCTAssertEqual(gimbal.moves, [-32, 0])
    }

    func testCancelledBeforeStartingReleasesTheCamera() async {
        let camera = FakeCamera(), gimbal = GimbalState()
        let op = measurement(camera: camera, gimbal: gimbal)
        let task = Task { try await op.run() }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("cancelled")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(camera.log, ["reserve", "release"], "reserved synchronously, released on cancellation")
        XCTAssertEqual(gimbal.moves, [])
    }

    func testCancelledAfterLookingDownStillLooksBack() async {
        let camera = FakeCamera(), gimbal = GimbalState()
        motion.start()
        pass(1)
        let box = TaskBox()
        gimbal.onTilt = { if gimbal.moves.count == 1 { box.task?.cancel() } }
        let op = measurement(camera: camera, gimbal: gimbal)
        box.task = Task { try await op.run() }
        do {
            _ = try await box.task!.value
            XCTFail("cancelled")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(camera.log, ["reserve", "release"])
        XCTAssertEqual(gimbal.moves, [-32, 0], "the restore runs even though the caller was cancelled")
    }

    func testSomeoneElsesMoveWins() async throws {
        let gimbal = GimbalState()
        motion.start()
        pass(1)
        let probe = self.probe(also: { gimbal.pitch = 20 })   // a person grabs the joystick
        _ = try await measurement(gimbal: gimbal, probe: probe).run()
        XCTAssertEqual(gimbal.moves, [-32], "not dragged back to where it was")
    }

    func testMissingPitchAfterProbeDoesNotTriggerBlindRestore() async throws {
        let gimbal = GimbalState()
        motion.start()
        pass(1)
        let probe = self.probe(also: { gimbal.pitch = nil })
        _ = try await measurement(gimbal: gimbal, probe: probe).run()
        XCTAssertEqual(gimbal.moves, [-32])
    }

    func testMovingWhileReadingIsReported() async throws {
        motion.start()
        pass(1)
        let probe = self.probe(also: { [unowned self] in
            self.shaking = 0.2
            self.pass(0.5)
            self.shaking = 0.002
        })
        let out = try await measurement(probe: probe).run()
        XCTAssertEqual(out["moving"] as? Bool, true)
        XCTAssertNotNil(out["note"])
    }

    func testSummarizeNeedsAFloor() {
        XCTAssertThrowsError(try HeightMeasurement.summarize(readings: [], pose: nil, moved: false, gimbalEnabled: false, now: 0)) {
            XCTAssertEqual($0.localizedDescription, "The LiDAR gave no depth picture.")
        }
        let noFloor = [reading(nil), reading(nil), reading(nil), reading(1.5)]
        XCTAssertThrowsError(try HeightMeasurement.summarize(readings: noFloor, pose: nil, moved: false, gimbalEnabled: false, now: 0)) {
            XCTAssertTrue($0.localizedDescription.hasPrefix("The LiDAR found no flat surface below the camera."))
        }
    }

    // MARK: - The hub adapter

    func testRealCameraReservationSurvivesUntilProbeFailureThenReleases() async throws {
        let camera = CameraController()
        let device = PhoneSensorsDevice(motion: motion)
        device.camera = camera
        device.start()
        pass(1)
        let probe = self.probe(error: HubError("probe failed"), also: {
            XCTAssertTrue(camera.isMeasuring)
            XCTAssertEqual(camera.check(.photo), .measuring)
            XCTAssertEqual(camera.check(.startRecording), .measuring)
        })
        do {
            _ = try await device.measureHeight(peer: nil, probe: { probe })
            XCTFail("the probe was expected to fail")
        } catch {
            XCTAssertEqual(error.localizedDescription, "probe failed")
        }
        XCTAssertFalse(camera.isMeasuring)
        XCTAssertNil(camera.check(.reserveMeasurement))
        XCTAssertFalse(camera.wantsRunning)
    }

    func testDeviceWorksWithoutAHub() async throws {
        let device = PhoneSensorsDevice(motion: motion)
        XCTAssertNil(device.hub)
        XCTAssertNil(device.gimbal)
        XCTAssertFalse(device.gimbalEnabled)
        XCTAssertEqual(device.controls.map(\.desc), PhoneSensorsDevice.controls(gimbal: false).map(\.desc))
        XCTAssertEqual(device.stateJSON()["note"] as? String, "No reading yet.")
        device.start()
        pass(1)
        XCTAssertNotNil(device.last)
        XCTAssertEqual(device.stateJSON()["orientation"] as? String, "portrait")
        let out = try await device.call("motion", args: ["seconds": 0.2], peer: nil)
        XCTAssertEqual(out["samples"] as? Int, 7, "6 new ones plus the one taken the instant it was asked")

        let probe = self.probe()
        let height = try await device.measureHeight(peer: nil, probe: { probe })
        XCTAssertEqual(height["camera_m"] as? Double, 1.5)
        XCTAssertEqual((device.stateJSON()["height"] as? [String: Any])?["camera_m"] as? Double, 1.5)
        do {
            _ = try await device.call("nope", args: [:], peer: nil)
            XCTFail("no such control")
        } catch {
            XCTAssertEqual(error.localizedDescription, #"iPhone sensors has no control "nope"."#)
        }
    }

    func testOneMeasurementAtATime() async throws {
        let device = PhoneSensorsDevice(motion: motion)
        device.start()
        pass(1)
        let box = TaskBox()
        var second: Error?
        let probe = self.probe()
        let blocking = self.probe(also: {
            box.task = Task { try await device.measureHeight(peer: nil, probe: { probe }) }
        })
        _ = try await device.measureHeight(peer: nil, probe: { blocking })
        do { _ = try await box.task!.value } catch { second = error }
        XCTAssertEqual(second?.localizedDescription, "A height measurement is already running.")
    }

    func testGimbalTextsFollowTheGimbalsOwnSwitch() {
        let manager = DeviceManager(gimbalEnabled: true)
        let device = manager.sensors
        XCTAssertNil(device.hub)
        XCTAssertEqual(device.controls.map(\.desc), PhoneSensorsDevice.controls(gimbal: true).map(\.desc))
        manager.testGimbal.enabled = false
        XCTAssertEqual(device.controls.map(\.desc), PhoneSensorsDevice.controls(gimbal: false).map(\.desc))
    }
}
