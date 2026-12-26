import CameraKit
import CameraHub
import AVFoundation
import CoreImage
import XCTest
@testable import FlowLab
import DeviceContracts

@MainActor
final class CameraOpticsTests: XCTestCase {
    private let context = CIContext()

    /// A BGRA camera-like frame rendered from a Core Image picture.
    private func frame(_ image: CIImage, width: Int = 320, height: Int = 240) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        XCTAssertEqual(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attrs, &buffer), kCVReturnSuccess)
        let out = try XCTUnwrap(buffer)
        context.render(image.cropped(to: CGRect(x: 0, y: 0, width: width, height: height)), to: out,
                       bounds: CGRect(x: 0, y: 0, width: width, height: height), colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        return out
    }

    private var checkerboard: CIImage {
        CIFilter(name: "CICheckerboardGenerator", parameters: ["inputWidth": 6, "inputColor0": CIColor.white, "inputColor1": CIColor.black,
                                                               "inputCenter": CIVector(x: 0, y: 0), "inputSharpness": 1])!.outputImage!
    }

    // MARK: Hub surface

    func testOpticsControlsKeepTheirNamesAndParametersAndAddNewOnes() {
        let all = CameraDevice(camera: CameraController(), isReady: { false }).controls
        XCTAssertEqual(Set(all.map(\.name)).count, all.count, "no duplicate control names")
        let base = Set(CameraDevice.baseControls.map(\.name))
        let legacy: [String: [String]] = [
            "set_exposure": ["mode", "iso", "shutter_seconds"], "set_exposure_bias": ["ev"],
            "set_focus": ["mode", "position"], "focus_at": ["x", "y", "lock"], "unlock_ae_af": [],
            "set_white_balance": ["mode", "kelvin", "tint"], "set_shutter_angle": ["degrees"],
        ]
        for (name, params) in legacy {
            XCTAssertFalse(base.contains(name), "\(name) moved to CameraOpticsControls")
            let spec = all.first { $0.name == name }
            XCTAssertNotNil(spec, name)
            XCTAssertTrue(spec?.agent == true, name)
            XCTAssertTrue(Set(spec?.params.map(\.name) ?? []).isSuperset(of: params), name)
        }
        func required(_ name: String) -> Set<String> {
            Set(all.first { $0.name == name }?.inputSchema["required"] as? [String] ?? [])
        }
        XCTAssertEqual(required("set_exposure"), ["mode"], "new parameters are optional")
        XCTAssertEqual(required("focus_at"), ["x", "y"])
        XCTAssertEqual(required("set_white_balance"), ["mode"])
        XCTAssertEqual(required("set_focus"), ["mode"])
        for name in ["focus_loupe", "measure_sharpness"] {
            let spec = all.first { $0.name == name }
            XCTAssertTrue(spec?.agent == true && spec?.readOnly == true, name)
        }
        guard case .choice(let modes)? = all.first(where: { $0.name == "set_exposure" })?.params.first?.kind else {
            return XCTFail("set_exposure mode is a choice")
        }
        XCTAssertEqual(modes, ["auto", "manual", "shutter_priority", "iso_priority"])
    }

    func testHubCallsGiveClearErrorsAndState() async throws {
        let camera = CameraController()
        var outcome: [String: Any] = [:]
        let unknown = try await CameraOpticsControls.apply("set_zoom", args: [:], camera: camera, peer: nil, outcome: &outcome)
        XCTAssertFalse(unknown)
        func message(_ name: String, _ args: [String: Any]) async -> String? {
            var o: [String: Any] = [:]
            do { _ = try await CameraOpticsControls.apply(name, args: args, camera: camera, peer: nil, outcome: &o); return nil }
            catch { return error.localizedDescription }
        }
        let bogus = await message("set_exposure", ["mode": "sport"])
        XCTAssertEqual(bogus, "mode must be one of: auto, manual, shutter_priority, iso_priority.")
        let conflicting = await message("set_exposure", ["mode": "iso_priority", "shutter_angle": 180])
        XCTAssertTrue(conflicting?.contains("shutter follows the light") == true)
        let noCamera = await message("set_exposure", ["mode": "shutter_priority", "shutter_angle": 180])
        XCTAssertEqual(noCamera, OpticsError.noCamera.localizedDescription)
        let preset = await message("set_white_balance", ["mode": "manual", "preset": "neon"])
        XCTAssertTrue(preset?.hasPrefix("preset must be one of: daylight") == true)
        let ramp = await message("set_focus", ["mode": "manual", "ramp_seconds": 2])
        XCTAssertEqual(ramp, "A focus ramp needs a position to move to.")
        let space = await message("focus_at", ["x": 0.5, "y": 0.5, "space": "screen"])
        XCTAssertEqual(space, "space must be frame or preview.")

        let state = CameraOpticsControls.state(camera)
        XCTAssertEqual(state["exposure_mode"] as? String, "auto")
        XCTAssertEqual(state["white_balance_preset"] as? String, "auto")
        XCTAssertEqual(state["face_priority"] as? String, "auto")
        XCTAssertNil(state["focus_owner"])

        if camera.liveViewEnabled {
            camera.frameTap.inject(try frame(checkerboard))
            var loupe: [String: Any] = [:]
            _ = try await CameraOpticsControls.apply("focus_loupe", args: ["x": 0.4, "y": 0.6, "width": 256], camera: camera,
                                                     peer: nil, outcome: &loupe)
            XCTAssertNotNil(loupe[HubImage.key] as? Data)
            XCTAssertEqual(loupe["width"] as? Int, 256)
            XCTAssertNotNil(loupe["sharpness"] as? Double)
            camera.frameTap.inject(try frame(checkerboard))
            var sharp: [String: Any] = [:]
            _ = try await CameraOpticsControls.apply("measure_sharpness", args: [:], camera: camera, peer: nil, outcome: &sharp)
            XCTAssertGreaterThan(sharp["sharpness"] as? Double ?? 0, 0)
        }
    }

    func testOwnersNameTheKindOfClient() {
        XCTAssertEqual(OpticsOwner.of(nil), OpticsOwner.remote)
        let agent = HubPeer(id: "d1", transport: .mcp, kind: "Agent", browser: "MCP", local: true, grant: .admin) { _ in }
        XCTAssertEqual(OpticsOwner.of(agent), "agent")
        let browser = HubPeer(id: "d2", transport: .web, kind: "Mac", browser: "Safari", name: "Studio", local: true, grant: .admin) { _ in }
        XCTAssertEqual(OpticsOwner.of(browser), "browser: Studio")
    }
}
