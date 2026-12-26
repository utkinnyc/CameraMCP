import CameraHub
import DemoLight
import DeviceContracts
@testable import FlowLab
import XCTest

/// The many-connectors promise, tested: a light the app has never heard of plugs in through
/// DeviceContracts and shows up in the Device Manager, the hub and MCP, with its button bound to
/// the camera, without one line about lights anywhere in the app. If one of these needs an app
/// edit to pass, a vendor or a device kind has leaked into a shared layer.
@MainActor
final class DemoLightTests: XCTestCase {
    private let lightId = DemoLightConnector.manifest.id

    private func manager(lightOn: Bool, gimbalOn: Bool = false) -> DeviceManager {
        var on: Set<String> = []
        if lightOn { on.insert(lightId) }
        if gimbalOn { on.insert(FakeGimbal.manifest.id) }
        return DeviceManager(connectors: [FakeGimbal.entry, DemoLightConnector.entry], enabled: on)
    }

    private var light: (DeviceManager) -> DemoLight { { $0.accessory(self.lightId) as! DemoLight } }

    func testItIsListedOnlyWhileOn() async {
        let dm = manager(lightOn: true)
        XCTAssertEqual(dm.devices.map(\.id), ["light", "phone"], "camera first, accessories, sensors last")
        XCTAssertNil(dm.gimbal?.enabled == true ? dm.gimbal : nil, "a light is not a gimbal")
        XCTAssertFalse(dm.gimbalEnabled)
        await dm.setEnabled(lightId, false).value
        XCTAssertNil(dm.device("light"))
        await dm.setEnabled(lightId, true).value
        XCTAssertNotNil(dm.device("light"))
    }

    func testAccessoriesKeepTheAppsOrder() async {
        let dm = manager(lightOn: true)
        await dm.setEnabled(FakeGimbal.manifest.id, true).value
        XCTAssertEqual(dm.devices.map(\.id), ["gimbal", "light", "phone"], "connector order, sensors last")
    }

    func testItsControlsWorkThroughTheDeviceManager() async throws {
        let dm = manager(lightOn: true)
        light(dm).connect(by: nil)
        let out = try await dm.call(device: "light", control: "set_brightness", args: ["percent": 80], peer: nil)
        XCTAssertEqual(out["brightness"] as? Int, 80)
        do {
            _ = try await dm.call(device: "light", control: "set_brightness", args: ["percent": 150], peer: nil)
            XCTFail("out of range")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("0 to 100"))
        }
    }

    func testTheHubAndMCPOfferIt() async {
        let dm = manager(lightOn: true)
        let hub = LabHub(devices: dm)
        let names = hub.mcp.tools().compactMap { $0["name"] as? String }
        // Tools don't grow with connectors: the light is on the hub, reached with device_call.
        XCTAssertFalse(names.contains { $0.hasPrefix("light_") })
        XCTAssertTrue(names.contains("device_call"))
        XCTAssertTrue(hub.devices.contains { $0.id == "light" })
        XCTAssertFalse(names.contains { $0.hasPrefix("gimbal_") }, "the gimbal is off")
        light(dm).connect(by: nil)
        _ = try? await hub.call(device: "light", control: "set_power", args: ["on": true])
        XCTAssertTrue(light(dm).on)
        await dm.setEnabled(lightId, false).value
        XCTAssertNil(hub.device("light"))
    }

    func testItsButtonFollowsItsManifestBinding() {
        let dm = manager(lightOn: true)
        let camera = ShutterCounter()
        dm.camera = camera
        light(dm).pressButton()
        XCTAssertEqual(camera.shutters, 1, "light_button:click → shutter, from DemoLight's manifest")
        dm.buttonsDriveCamera = false
        light(dm).pressButton()
        XCTAssertEqual(camera.shutters, 1, "the setting turns every accessory's bindings off")
        XCTAssertTrue(dm.bindingDescriptions.contains { $0.control == "Light button" })
    }

    func testAnOffAccessorysButtonDoesNothing() async {
        let dm = manager(lightOn: false)
        let camera = ShutterCounter()
        dm.camera = camera
        light(dm).pressButton()
        XCTAssertEqual(camera.shutters, 0)
    }

    func testGimbalOnlyLabOperationsSayThereIsNoGimbal() async {
        let hub = LabHub(devices: manager(lightOn: true))
        XCTAssertFalse(hub.gimbalEnabled)
        XCTAssertNil(hub.gimbal?.enabled == true ? hub.gimbal : nil)
    }
}

@MainActor
private final class ShutterCounter: CameraInputTarget {
    var shutters = 0
    func shutterPressed() { shutters += 1 }
    func zoomStep(_ direction: Int) {}
    func cycleLens() {}
}
