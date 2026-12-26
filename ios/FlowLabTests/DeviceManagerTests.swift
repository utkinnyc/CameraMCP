import CameraHub
import XCTest
@testable import FlowLab
import DeviceContracts

/// The local device directory and the gimbal's button bindings (docs/designs/cameramcp/README.md,
/// "First implementation", step 2): they work with no hub at all, one press is one action, and
/// a copy of a press seen by the hub never runs the binding again.
@MainActor
final class DeviceManagerTests: XCTestCase {
    private var savedAddress: Any?

    override func setUp() async throws {
        savedAddress = UserDefaults.standard.object(forKey: "hub.address")
    }

    override func tearDown() async throws {
        UserDefaults.standard.set(savedAddress, forKey: "hub.address")
    }

    // MARK: - Registry

    func testRegistryWorksWithoutAHub() async throws {
        let dm = DeviceManager(gimbalEnabled: true)
        XCTAssertNil(dm.hub)
        XCTAssertEqual(dm.devices.map(\.id), ["gimbal", "phone"])
        dm.register(FakeDevice(id: "camera"), first: true)
        dm.register(FakeDevice(id: "camera"), first: true)   // once only
        XCTAssertEqual(dm.devices.map(\.id), ["camera", "gimbal", "phone"])

        let result = try await dm.call(device: "camera", control: "ping", args: [:], peer: nil)
        XCTAssertEqual(result["pong"] as? Bool, true)
        do {
            _ = try await dm.call(device: "light", control: "ping", args: [:], peer: nil)
            XCTFail("no such device: never another one")
        } catch {
            XCTAssertTrue(error.localizedDescription.hasPrefix("No device"))
        }
        do {
            _ = try await dm.call(device: "camera", control: "nope", args: [:], peer: nil)
            XCTFail("no such control")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("has no control"))
        }
    }

    func testSwitchingKeepsTheOrder() async throws {
        let dm = DeviceManager(gimbalEnabled: false)
        dm.register(FakeDevice(id: "camera"), first: true)
        XCTAssertEqual(dm.devices.map(\.id), ["camera", "phone"])
        XCTAssertFalse(dm.testGimbal.enabled)
        await dm.switchGimbal(true).value
        XCTAssertTrue(dm.gimbalEnabled)
        XCTAssertTrue(dm.testGimbal.enabled)
        XCTAssertEqual(dm.devices.map(\.id), ["camera", "gimbal", "phone"])
        dm.switchGimbal(false)
        dm.switchGimbal(true)
        await dm.switchGimbal(false).value
        XCTAssertFalse(dm.testGimbal.enabled)
        XCTAssertEqual(dm.devices.map(\.id), ["camera", "phone"])
    }

    func testTheHubObservesTheSameDevices() async throws {
        let dm = DeviceManager(gimbalEnabled: true)
        dm.register(FakeDevice(id: "camera"), first: true)
        let hub = LabHub(devices: dm)
        XCTAssertTrue(dm.hub === hub.core)
        XCTAssertTrue(dm.testGimbal.hub === hub.core)
        XCTAssertTrue(dm.sensors.hub === hub.core)
        XCTAssertTrue(hub.gimbal === dm.gimbal)
        XCTAssertEqual(hub.devices.map(\.id), ["camera", "gimbal", "phone"])
        XCTAssertTrue(hub.gimbalEnabled)

        // The add-on switched on the manager is what the hub (and so MCP) sees.
        await dm.switchGimbal(false).value
        XCTAssertFalse(hub.gimbalEnabled)
        XCTAssertNil(hub.device("gimbal"))
        XCTAssertFalse(hub.mcp.tools().contains { ($0["name"] as? String ?? "").hasPrefix("gimbal_") })

        // The hub going away leaves the devices where they were.
        dm.detach(hub)
        XCTAssertNil(dm.hub)
        XCTAssertNil(dm.testGimbal.hub)
        XCTAssertEqual(dm.devices.map(\.id), ["camera", "phone"])
    }

    func testAHubOfItsOwnStillWorks() {
        let hub = LabHub()
        XCTAssertTrue(hub.deviceManager.hub === hub.core)
        XCTAssertEqual(hub.devices.map(\.id).last, "phone")
    }

    // MARK: - Button bindings

    func testOneShutterPressIsOneCapture() {
        let (dm, cam) = manager()
        var shown: [String] = []
        dm.onBinding = { shown.append($0) }
        let press = event(1, "shutter_button:single_click")
        XCTAssertEqual(dm.handle(press), .shutter)
        XCTAssertNil(dm.handle(press))   // the same press again: nothing
        XCTAssertEqual(cam.shutter, 1)
        XCTAssertEqual(shown, ["Shutter"])
        dm.handle(event(2, "shutter_button:single_click"))
        XCTAssertEqual(cam.shutter, 2)
    }

    func testTheDriversPressReachesTheBindingOnce() {
        let (dm, cam) = manager()
        dm.testGimbal.onButton?(event(1, "shutter_button:single_click"))
        dm.testGimbal.onButton?(event(1, "shutter_button:single_click"))
        XCTAssertEqual(cam.shutter, 1)
    }

    func testDialAndMiddleButtonKeepTheirBindings() {
        let (dm, cam) = manager()
        var seq = 0
        for label in ["dial_wheel:dial_cw_single", "dial_wheel:dial_cw_start", "touch_bar:touch_cw",
                      "dial_wheel:dial_ccw_single", "dial_wheel:dial_ccw_start", "touch_bar:touch_ccw",
                      "mid_button:single_click", "main_button:single_click", "touch_bar:touch_start"] {
            seq += 1
            dm.handle(event(seq, label))
        }
        XCTAssertEqual(cam.zooms, [1, 1, 1, -1, -1, -1])
        XCTAssertEqual(cam.lens, 1)
        XCTAssertEqual(cam.shutter, 0)
    }

    func testButtonsOffDoNothing() {
        let (dm, cam) = manager()
        dm.buttonsDriveCamera = false
        XCTAssertNil(dm.handle(event(1, "shutter_button:single_click")))
        XCTAssertNil(dm.handleForwarded("mid_button:single_click"))
        XCTAssertEqual(cam.shutter + cam.lens + cam.zooms.count, 0)
    }

    func testAddOnOffDoesNothing() {
        let (dm, cam) = manager(gimbal: false)
        XCTAssertNil(dm.handle(event(1, "shutter_button:single_click")))
        XCTAssertEqual(cam.shutter, 0)
    }

    /// A press on a gimbal held by the Mac's Lab: each message is its own press.
    func testForwardedPressesRunTheBinding() {
        let (dm, cam) = manager()
        dm.handleForwarded("shutter_button:single_click")
        dm.handleForwarded("shutter_button:single_click")
        XCTAssertEqual(cam.shutter, 2)
    }

    /// With the gimbal on this phone, the app's controller hears the press from the driver (for
    /// the screen) and again from the in-app hub. Neither copy reaches `onButton`.
    func testTheHubsCopyNeverBindsAgain() {
        let (dm, cam) = manager()
        let hub = LabHub(devices: dm)
        let client = HubClient()
        var forwarded = 0
        client.onButton = { _ in forwarded += 1 }
        client.useLocalDevices(dm)
        client.host(hub)

        let rx: [String: Any] = ["type": "rx", "id": "r1", "t": 1.0, "kind": "button", "label": "shutter_button:single_click"]
        dm.testGimbal.onButton?(event(1, "shutter_button:single_click"))   // what the driver does: bind once …
        dm.testGimbal.observer?(rx)                                         // … tell the app's screens …
        hub.broadcast(rx)                                               // … and the hub's controllers

        XCTAssertEqual(cam.shutter, 1)
        XCTAssertEqual(forwarded, 0)
        XCTAssertEqual(client.lastPress?.control, "shutter")
        client.leaveHost()
        XCTAssertFalse(client.gimbalIsLocal)
        XCTAssertNil(dm.testGimbal.observer)
        dm.detach(hub)
    }

    // MARK: - Helpers

    private func manager(gimbal: Bool = true) -> (DeviceManager, FakeCamera) {
        let dm = DeviceManager(gimbalEnabled: gimbal)
        let cam = FakeCamera()
        dm.camera = cam
        retained.append(cam)
        return (dm, cam)
    }

    /// `DeviceManager.camera` is weak, as the app's camera outlives it.
    private var retained: [FakeCamera] = []

    private func event(_ seq: Int, _ label: String) -> GimbalInputEvent {
        GimbalInputEvent(device: "gimbal", seq: seq, label: label, t: Date().timeIntervalSince1970)
    }
}

@MainActor
private final class FakeCamera: CameraInputTarget {
    var shutter = 0
    var zooms: [Int] = []
    var lens = 0
    func shutterPressed() { shutter += 1 }
    func zoomStep(_ direction: Int) { zooms.append(direction) }
    func cycleLens() { lens += 1 }
}

@MainActor
private final class FakeDevice: HubDevice {
    let id: String
    let kind = "test"
    let title = "Test device"
    let controls = [ControlSpec(name: "ping", group: "Test", label: "Ping")]

    init(id: String) { self.id = id }

    func stateJSON() -> [String: Any] { [:] }
    func call(_ name: String, args: [String: Any], peer: (any DeviceCaller)?) async throws -> [String: Any] { ["pong": true] }
}
