import CameraHub
import DemoLight
import DeviceContracts
@testable import FlowLab
import XCTest

/// Step 4: rules (any trigger → any device's control) and device events. The rig reacts to
/// itself through the Device Manager; devices never learn about each other.
@MainActor
final class RulesTests: XCTestCase {
    private func rig(gimbal: Bool = false, light: Bool = true) -> DeviceManager {
        var on: Set<String> = []
        if gimbal { on.insert(FakeGimbal.manifest.id) }
        if light { on.insert(DemoLightConnector.manifest.id) }
        return DeviceManager(connectors: [FakeGimbal.entry, DemoLightConnector.entry], enabled: on)
    }

    private func light(_ dm: DeviceManager) -> DemoLight { dm.accessory(DemoLightConnector.manifest.id) as! DemoLight }

    /// Rule actions run asynchronously (like an agent's call): wait for the effect.
    private func until(_ what: String, timeout: Double = 2, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(condition(), what)
    }

    // MARK: Defaults are today's bindings

    func testDefaultsAreTheConnectorsBindings() {
        let dm = rig(gimbal: true, light: false)
        let shutter = dm.rules.first { $0.id == "fakegimbal.shutter_button:single_click" }
        XCTAssertEqual(shutter?.trigger, .init(kind: .input, device: "gimbal", name: "shutter_button:single_click"))
        XCTAssertEqual(shutter?.action, .init(device: "camera", control: "shutter"))
        XCTAssertEqual(dm.rules.count, FakeGimbal.manifest.defaultBindings.count)
        XCTAssertTrue(rig(gimbal: false, light: false).rules.isEmpty, "an accessory that is off brings no rules")
    }

    func testEditingADefaultOverridesItAndRemovingPutsItBack() {
        let dm = rig(gimbal: true, light: false)
        let camera = Shutters()
        dm.camera = camera
        var shutter = dm.rules.first { $0.id == "fakegimbal.shutter_button:single_click" }!
        shutter.enabled = false
        dm.setRule(shutter)
        dm.handle(DeviceInputEvent(device: "gimbal", seq: 1, label: "shutter_button:single_click", t: 0))
        XCTAssertEqual(camera.count, 0, "switched off")
        dm.removeRule(shutter.id)
        dm.handle(DeviceInputEvent(device: "gimbal", seq: 2, label: "shutter_button:single_click", t: 1))
        XCTAssertEqual(camera.count, 1, "back to the default")
    }

    // MARK: Any trigger → any device

    func testAButtonCanDriveAnotherDevice() async {
        let dm = rig()
        light(dm).connect(by: nil)
        dm.setRule(Rule(id: "u1", trigger: .init(kind: .input, device: "light", name: "light_button:click"),
                        action: .init(device: "light", control: "set_brightness", args: ["percent": .number(90)])))
        light(dm).pressButton()
        await until("the rule set the brightness") { self.light(dm).brightness == 90 }
    }

    func testAnEventTriggersARule() async {
        let dm = rig()
        light(dm).connect(by: nil)
        dm.setRule(Rule(id: "u2", trigger: .init(kind: .event, device: "light", name: "turned_on"),
                        action: .init(device: "light", control: "set_brightness", args: ["percent": .number(100)])))
        _ = try? await dm.call(device: "light", control: "set_power", args: ["on": true], peer: nil)
        await until("turned_on → full brightness") { self.light(dm).brightness == 100 }
    }

    func testAutomationsOffStopsEventRulesButNotButtons() async {
        let dm = rig()
        dm.automationsEnabled = false
        light(dm).connect(by: nil)
        dm.setRule(Rule(id: "u3", trigger: .init(kind: .event, device: "light", name: "turned_on"),
                        action: .init(device: "light", control: "set_brightness", args: ["percent": .number(100)])))
        _ = try? await dm.call(device: "light", control: "set_power", args: ["on": true], peer: nil)
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(light(dm).brightness, 50, "automations off")
        let camera = Shutters()
        dm.camera = camera
        light(dm).pressButton()
        XCTAssertEqual(camera.count, 1, "buttons still work")
    }

    // MARK: Loop guard

    func testRulesThatTriggerEachOtherArePaused() async {
        let dm = rig()
        light(dm).connect(by: nil)
        dm.setRule(Rule(id: "off", trigger: .init(kind: .event, device: "light", name: "turned_on"),
                        action: .init(device: "light", control: "set_power", args: ["on": .bool(false)])))
        dm.setRule(Rule(id: "on", trigger: .init(kind: .event, device: "light", name: "turned_off"),
                        action: .init(device: "light", control: "set_power", args: ["on": .bool(true)])))
        _ = try? await dm.call(device: "light", control: "set_power", args: ["on": true], peer: nil)
        await until("the guard paused the rules") { dm.rulesPaused }
        let state = light(dm).on
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(light(dm).on, state, "nothing toggles while paused")
    }

    // MARK: Saved, and what agents see

    func testUserRulesAreSaved() {
        let saved = UserDefaults.standard.data(forKey: DefaultsRuleStore.key)
        defer { UserDefaults.standard.set(saved, forKey: DefaultsRuleStore.key) }
        let rule = Rule(id: "u9", trigger: .init(kind: .event, device: "camera", name: "recording_started"),
                        action: .init(device: "light", control: "set_power", args: ["on": .bool(true)]))
        let a = rig()
        a.ruleStore = DefaultsRuleStore()
        a.setRule(rule)
        let b = rig()
        b.ruleStore = DefaultsRuleStore()
        XCTAssertEqual(b.userRules, [rule])
    }

    func testAgentsSeeTheRulesOfDevicesOnTheList() {
        let dm = rig(gimbal: false, light: true)
        dm.setRule(Rule(id: "u4", trigger: .init(kind: .input, device: "light", name: "light_button:click"),
                        action: .init(device: "light", control: "set_power", args: ["on": .bool(true)])))
        dm.setRule(Rule(id: "u5", trigger: .init(kind: .input, device: "gimbal", name: "mid_button:single_click"),
                        action: .init(device: "light", control: "set_power")))
        let hub = LabHub(devices: dm)
        let rules = hub.statusJSON()["rules"] as? [[String: Any]] ?? []
        let ids = rules.compactMap { $0["id"] as? String }
        XCTAssertTrue(ids.contains("u4"))
        XCTAssertFalse(ids.contains("u5"), "the gimbal is off, so its rule isn't shown")
        XCTAssertEqual(rules.first { $0["id"] as? String == "u4" }?["when"] as? String, "Demo Light · Light button")
    }
}

/// The camera's moments → events (pure: no camera needed).
final class CameraMomentTests: XCTestCase {
    func testFirstLookReportsNothing() {
        XCTAssertTrue(CameraMoment.events(from: nil, to: CameraMoment(recording: true)).isEmpty)
    }

    func testRecordingAndSaves() {
        let idle = CameraMoment()
        var rec = idle
        rec.recording = true
        XCTAssertEqual(CameraMoment.events(from: idle, to: rec).map(\.name), ["recording_started"])
        var saved = idle
        saved.captureAt = Date()
        saved.captureWasVideo = true
        XCTAssertEqual(CameraMoment.events(from: rec, to: saved).map(\.name), ["recording_stopped", "video_saved"])
        var photo = idle
        photo.captureAt = Date().addingTimeInterval(1)
        XCTAssertEqual(CameraMoment.events(from: idle, to: photo).map(\.name), ["photo_saved"])
    }

    func testThresholdsFireOnceOnTheWayIn() {
        var a = CameraMoment()
        a.minutesLeft = 20
        var b = a
        b.minutesLeft = 4
        var c = b
        c.minutesLeft = 3
        XCTAssertEqual(CameraMoment.events(from: a, to: b).map(\.name), ["storage_low"])
        XCTAssertTrue(CameraMoment.events(from: b, to: c).isEmpty)
        var hot = a
        hot.thermal = "serious"
        var hotter = hot
        hotter.thermal = "critical"
        XCTAssertEqual(CameraMoment.events(from: a, to: hot).map(\.name), ["too_hot"])
        XCTAssertTrue(CameraMoment.events(from: hot, to: hotter).isEmpty)
    }

    func testModeAndFacing() {
        let a = CameraMoment()
        var b = a
        b.mode = "photo"
        b.facing = "front"
        XCTAssertEqual(CameraMoment.events(from: a, to: b).map(\.name), ["mode_changed", "camera_flipped"])
    }
}

/// The Add-ons switches, per connector.
@MainActor
final class AddOnCatalogTests: XCTestCase {
    func testEveryConnectorHasItsOwnSwitchOffByDefault() {
        let id = "test.unknown.\(UUID().uuidString.prefix(6))"
        defer { UserDefaults.standard.removeObject(forKey: AddOns.key(id)) }
        XCTAssertEqual(AddOns.key("demolight"), "addon.demolight")
        XCTAssertFalse(AddOns.isOn(id))
        AddOns.set(id, true)
        XCTAssertTrue(AddOns.isOn(id))
    }
}

@MainActor
private final class Shutters: CameraInputTarget {
    var count = 0
    func shutterPressed() { count += 1 }
    func zoomStep(_ direction: Int) {}
    func cycleLens() {}
}
