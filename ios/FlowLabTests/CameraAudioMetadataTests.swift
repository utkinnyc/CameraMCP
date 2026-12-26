import CameraHub
import AVFoundation
import XCTest
@testable import FlowLab
import DeviceContracts

@MainActor
final class CameraAudioMetadataTests: XCTestCase {

    // MARK: Presets

    private func cameraState(recording: Bool = false) -> [String: Any] {
        ["recording": recording, "facing": "back", "mode": "video", "video_format": "4K 24", "stabilization": true,
         "zoom": 2.0, "exposure": "manual", "iso": 200.0, "shutter_seconds": 1.0 / 48, "exposure_bias_ev": 0.3,
         "white_balance": "auto", "white_balance_kelvin": 5400.0, "white_balance_tint": 0.0,
         "audio_input_choice": "wired", "audio_stereo": false, "audio_gain": 0.7]
    }

    func testPresetCaptureFollowsTheTableOrder() {
        let calls = PresetTable.capture(cameraState())
        XCTAssertEqual(calls.map(\.control), ["flip_camera", "set_mode", "set_video_format", "set_stabilization", "set_zoom",
                                              "set_exposure", "set_exposure_bias", "set_white_balance", "set_audio", "set_audio"])
        XCTAssertEqual(calls[5].args, ["mode": .string("manual"), "iso": .number(200), "shutter_seconds": .number(1.0 / 48)])
        XCTAssertEqual(calls[7].args, ["mode": .string("auto")], "auto white balance doesn't pin a Kelvin")
        XCTAssertEqual(calls[3].args, ["on": .bool(true)], "booleans stay booleans")
        var sparse = cameraState()
        sparse["audio_gain"] = nil
        sparse["video_format"] = nil
        let fewer = PresetTable.capture(sparse).map(\.control)
        XCTAssertFalse(fewer.contains("set_video_format"))
        XCTAssertEqual(fewer.filter { $0 == "set_audio" }.count, 1, "no gain where iOS doesn't allow setting it")
    }

    func testPresetTableIsEasyToExtend() {
        let extra = PresetTable.rules + [PresetRule("set_codec", keys: ["codec"], whileRecording: false) { s in
            (s["codec"] as? String).map { ["codec": $0] }
        }]
        var state = cameraState()
        state["codec"] = "ProRes"
        XCTAssertEqual(PresetTable.capture(state, rules: extra).last, PresetCall("set_codec", ["codec": "ProRes"]))
    }

    func testPresetRoundTripsAsJSON() throws {
        let p = CameraPreset(name: "Interview", created: Date(timeIntervalSince1970: 1_800_000_000), calls: PresetTable.capture(cameraState()))
        let back = try JSONDecoder().decode(CameraPreset.self, from: JSONEncoder().encode(p))
        XCTAssertEqual(back, p)
        XCTAssertEqual(back.calls[3].anyArgs["on"] as? Bool, true)
    }

    func testApplyingAPresetCallsEachControlInOrder() async {
        let device = FakeCamera(state: cameraState())
        device.failing = ["set_exposure"]
        let preset = CameraPreset(name: "Look", created: Date(), calls: PresetTable.capture(cameraState()))
        let report = await PresetRunner.apply(preset, to: device)
        XCTAssertEqual(device.calls.map(\.0), preset.calls.map(\.control), "every call, in order, through the device")
        XCTAssertEqual(device.calls[4].1["zoom"] as? Double, 2)
        XCTAssertEqual(report.failed.keys.sorted(), ["set_exposure"], "a failure is reported and the rest still run")
        XCTAssertEqual(report.applied.count, preset.calls.count - 1)
        XCTAssertTrue(report.skipped.isEmpty)
    }

    func testApplyingDuringARecordingSkipsWhatCantChangeMidTake() async {
        let device = FakeCamera(state: cameraState(recording: true))
        var calls = PresetTable.capture(cameraState())
        calls.append(PresetCall("set_something_new", ["x": 1]))
        let report = await PresetRunner.apply(CameraPreset(name: "Look", created: Date(), calls: calls), to: device)
        XCTAssertEqual(device.calls.map(\.0), ["set_stabilization", "set_zoom", "set_exposure_bias", "set_audio"])
        XCTAssertEqual(device.calls.last?.1.keys.sorted(), ["gain"], "only the gain of the microphone settings")
        XCTAssertEqual(report.applied, ["set_stabilization", "set_zoom", "set_exposure_bias", "set_audio(gain)"])
        XCTAssertEqual(report.skipped, ["flip_camera", "set_mode", "set_video_format", "set_exposure", "set_white_balance",
                                        "set_audio(input,stereo)", "set_something_new"])
    }

    func testPresetStoreSavesReplacesAndDeletesByName() throws {
        let suite = "CameraAudioMetadataTests.presets"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = CameraPresetStore(defaults: defaults)
        try store.save(CameraPreset(name: " Interview ", created: Date(), calls: []))
        try store.save(CameraPreset(name: "interview", created: Date(), calls: [PresetCall("set_zoom", ["zoom": 1])]))
        XCTAssertEqual(store.all().count, 1, "names are matched regardless of case")
        XCTAssertEqual(store.named("INTERVIEW")?.calls.count, 1)
        XCTAssertThrowsError(try store.save(CameraPreset(name: "  ", created: Date(), calls: [])))
        XCTAssertTrue(store.delete("Interview"))
        XCTAssertFalse(store.delete("Interview"))
        XCTAssertTrue(store.all().isEmpty)
    }
}

extension CameraAudioMetadataTests {
    func testHubControlsAreFewAndDontCollide() {
        let names = CameraDevice.audioMetadataControls.map(\.name)
        XCTAssertEqual(names, ["set_audio", "audio_levels", "set_slate", "add_marker", "preset", "storage"])
        let others = Set(CameraDevice.baseControls.map(\.name) + CameraOpticsControls.controls.map(\.name) + CameraDevice.formatControls.map(\.name))
        XCTAssertTrue(others.isDisjoint(with: names))
        let readOnly = CameraDevice.audioMetadataControls.filter(\.readOnly).map(\.name)
        XCTAssertEqual(readOnly, ["audio_levels", "storage"])
        let gain = CameraDevice.audioMetadataControls[0].params.first { $0.name == "gain" }
        XCTAssertNil(gain?.defaultValue, "leaving gain out must not look like a default the call would apply")
    }

    func testPresetRulesOnlyNameRealControls() {
        let known = Set(CameraDevice.baseControls.map(\.name) + CameraOpticsControls.controls.map(\.name)
                        + CameraDevice.formatControls.map(\.name) + CameraDevice.audioMetadataControls.map(\.name))
        for rule in PresetTable.rules { XCTAssertTrue(known.contains(rule.control), "\(rule.control) isn't a camera control") }
    }
}

/// A camera that records the controls it is asked to run.
@MainActor
private final class FakeCamera: HubDevice {
    let id = "camera"
    let kind = "camera"
    let title = "Fake camera"
    let controls: [ControlSpec] = []
    var state: [String: Any]
    var failing: Set<String> = []
    private(set) var calls: [(String, [String: Any])] = []

    init(state: [String: Any]) { self.state = state }

    func stateJSON() -> [String: Any] { state }

    func call(_ name: String, args: [String: Any], peer: (any DeviceCaller)?) async throws -> [String: Any] {
        calls.append((name, args))
        if failing.contains(name) { throw HubError("\(name) failed") }
        return ["ok": true]
    }
}
