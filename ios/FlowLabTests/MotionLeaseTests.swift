import CameraHub
import DeviceContracts
@testable import FlowLab
import XCTest

/// Every hand on the gimbal goes through the Device Manager, and one owner moves it at a time:
/// a person's live stick > a person's one-shot > an agent > rules and jobs (CameraHub step 5,
/// "Motion lease"). Uses a stand-in gimbal, so nothing here names a vendor.
@MainActor
final class MotionLeaseTests: XCTestCase {
    private func rig() -> (DeviceManager, FakeGimbal) {
        let dm = DeviceManager(connectors: [FakeGimbal.entry], enabled: [FakeGimbal.manifest.id])
        let g = dm.accessory(FakeGimbal.manifest.id) as! FakeGimbal
        g.connect(by: nil)
        return (dm, g)
    }

    func testAPersonsStickKeepsAnAgentOut() async throws {
        let (dm, g) = rig()
        let person = TestCaller("p1", "Phone", .person), agent = TestCaller("a1", "Claude", .agent)
        XCTAssertNil(dm.joystick(x: 40, y: 0, by: person))
        XCTAssertEqual(g.joys.last?.x, 40)
        do {
            _ = try await dm.call(device: "gimbal", control: "sweep", args: [:], peer: agent)
            XCTFail("the person is steering")
        } catch let busy as DeviceBusy {
            XCTAssertEqual(busy.owner, "Phone")
            XCTAssertEqual(busy.ownerOrigin, .person)
            XCTAssertTrue(busy.localizedDescription.hasPrefix("Busy:"))
        }
        XCTAssertEqual(g.sweeps, 0)
        // Reading never needs the lease.
        let angles = try await dm.call(device: "gimbal", control: "angles", args: [:], peer: agent)
        XCTAssertEqual(angles["yaw"] as? Double, 0)
    }

    func testAPersonsStickTakesOverFromAnAgent() async throws {
        let (dm, g) = rig()
        let person = TestCaller("p1", "Phone", .person), agent = TestCaller("a1", "Claude", .agent)
        let sweep = Task { try await dm.call(device: "gimbal", control: "sweep", args: [:], peer: agent) }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(dm.motionOwner("gimbal")?.label, "Claude")
        XCTAssertNil(dm.joystick(x: 0, y: 50, by: person), "a person outranks an agent")
        let result = try await sweep.value
        XCTAssertEqual(result["stopped"] as? Bool, true, "the agent's motion was stopped")
        XCTAssertEqual(dm.motionOwner("gimbal")?.label, "Phone")
        XCTAssertEqual(dm.motionOwner("gimbal")?.live, true)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(g.joys.last?.y, 50, "the person's stick applies after the stop")
    }

    func testTwoPeopleTakeTurnsAndOneShotsWaitForTheStick() async throws {
        let (dm, _) = rig()
        let phone = TestCaller("p1", "Phone", .person), watch = TestCaller("w1", "Watch", .person)
        XCTAssertNil(dm.joystick(x: 10, y: 0, by: phone))
        XCTAssertEqual(dm.joystick(x: 10, y: 0, by: watch)?.owner, "Phone", "equal rank: the holder keeps it")
        do {
            _ = try await dm.call(device: "gimbal", control: "sweep", args: [:], peer: watch)
            XCTFail("a one-shot waits for another person's live stick")
        } catch is DeviceBusy {}
    }

    func testRulesYieldToAgents() async throws {
        let (dm, _) = rig()
        let agent = TestCaller("a1", "Claude", .agent)
        let sweep = Task { try await dm.call(device: "gimbal", control: "sweep", args: [:], peer: agent) }
        try await Task.sleep(for: .milliseconds(50))
        do {
            _ = try await dm.call(device: "gimbal", control: "sweep", args: [:], peer: RuleCaller(rule: "r1"))
            XCTFail("a rule never moves what an agent is moving")
        } catch let busy as DeviceBusy {
            XCTAssertEqual(busy.owner, "Claude")
        }
        await dm.stopMotion("gimbal", by: nil)
        _ = try await sweep.value
    }

    func testOnlyTheOwnersReleaseCounts() {
        let (dm, g) = rig()
        let phone = TestCaller("p1", "Phone", .person), watch = TestCaller("w1", "Watch", .person)
        dm.joystick(x: 30, y: 0, by: phone)
        let before = g.joys.count
        dm.joystick(x: 0, y: 0, by: watch)
        XCTAssertEqual(g.joys.count, before, "someone else's zero must not stop the owner")
        dm.joystick(x: 0, y: 0, by: phone)
        XCTAssertEqual(g.joys.last?.x, 0)
        XCTAssertNotNil(dm.motionOwner("gimbal"), "a released stick keeps the lease while the gimbal coasts")
    }

    func testStopIsAlwaysAllowedAndEndsTheLease() async {
        let (dm, g) = rig()
        dm.joystick(x: 30, y: 0, by: TestCaller("p1", "Phone", .person))
        await dm.stopMotion("gimbal", by: TestCaller("a1", "Claude", .agent))
        XCTAssertEqual(g.stops, 1)
        XCTAssertNil(dm.motionOwner("gimbal"))
    }

    func testALapsedLeaseLetsTheNextCallerIn() async throws {
        let (dm, _) = rig()
        dm.joystick(x: 30, y: 0, by: TestCaller("p1", "Phone", .person))
        dm.motionLeases["gimbal"]?.until = Date().timeIntervalSince1970 - 1   // the hand left long ago
        let agent = TestCaller("a1", "Claude", .agent)
        let sweep = Task { try await dm.call(device: "gimbal", control: "sweep", args: [:], peer: agent) }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(dm.motionOwner("gimbal")?.label, "Claude")
        await dm.stopMotion("gimbal", by: nil)
        _ = try await sweep.value
        XCTAssertNil(dm.motionOwner("gimbal"), "a finished call gives the lease back")
    }

    // MARK: - Every controller goes through the Device Manager

    func testThePhonesJoystickGoesThroughTheDeviceManager() {
        let (dm, g) = rig()
        let client = HubClient()
        client.useLocalDevices(dm)
        client.joystick(x: 20, y: 0)
        XCTAssertEqual(g.joys.last?.x, 20)
        XCTAssertEqual(dm.motionOwner("gimbal")?.label, "This iPhone", "the screen's stick holds the lease")
        client.leaveHost()
    }

    func testTheLabsJoyMessageGoesThroughTheDeviceManager() async {
        let (dm, g) = rig()
        let hub = LabHub(devices: dm)
        let page = HubPeer(id: "d9", transport: .web, kind: "Mac", browser: "Safari", local: false, grant: .admin) { _ in }
        hub.addPeer(page)
        await hub.receive(["op": "joy", "x": 25, "y": 0], from: page)
        XCTAssertEqual(g.joys.last?.x, 25)
        XCTAssertEqual(dm.motionOwner("gimbal")?.label, "Mac · Safari")
        await hub.receive(["op": "stop"], from: page)
        XCTAssertEqual(g.stops, 1)
        XCTAssertNil(dm.motionOwner("gimbal"))
        dm.detach(hub)
    }
}

@MainActor
final class TestCaller: DeviceCaller {
    let id: String
    let label: String
    let origin: CallerOrigin
    var att: Double?
    init(_ id: String, _ label: String, _ origin: CallerOrigin) { self.id = id; self.label = label; self.origin = origin }
    func countCommand(_ what: String, at t: Double) {}
}
