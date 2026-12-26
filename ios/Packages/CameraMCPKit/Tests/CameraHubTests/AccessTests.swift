import CameraHub
import DeviceContracts
import XCTest

/// CameraHub step 5, part 1: one door, safe by default. Runs on the Mac (`swift test`).
@MainActor
final class AccessTests: XCTestCase {
    /// The hub holds its environment unowned (the app's LabHub owns the hub), so tests keep it.
    private var phones: [FakePhone] = []

    private func hub(gimbal: Bool = true) -> (CameraHub, FakeDirectory, FakePhone) {
        let dir = FakeDirectory(gimbal: gimbal)
        let phone = FakePhone()
        phones.append(phone)
        return (CameraHub(directory: dir, environment: phone, dataDir: nil), dir, phone)
    }

    // MARK: Scopes

    func testScopesAreOrdered() {
        XCTAssertTrue(Grant.admin.allows(.admin))
        XCTAssertTrue(Grant.webrtc.allows(.control))
        XCTAssertFalse(Grant.webrtc.allows(.admin))
        XCTAssertFalse(Grant(scope: .read, credential: .oauth).allows(.control))
        XCTAssertEqual(AccessPolicy.scope(forOp: "ping"), .read)
        XCTAssertEqual(AccessPolicy.scope(forOp: "joy"), .control)
        XCTAssertEqual(AccessPolicy.scope(forOp: "set_rule"), .admin)
    }

    func testAReadOnlyCallerCanLookButNotTouch() async throws {
        let (h, dir, _) = hub()
        let reader = peer(h, Grant(scope: .read, credential: .oauth))
        _ = try await h.call(device: "camera", control: "meter", args: [:], peer: reader)
        do {
            _ = try await h.call(device: "camera", control: "take_photo", args: [:], peer: reader)
            XCTFail("read access can't take a photo")
        } catch let denied as AccessDenied {
            XCTAssertEqual(denied.needed, .control)
            XCTAssertTrue(denied.localizedDescription.contains("needs control access"))
        }
        XCTAssertEqual(dir.calls.map(\.control), ["meter"], "the refused call never reached the devices")
    }

    func testAReadOnlyPagesMessagesAreRefusedWhenTheyRun() async {
        let (h, dir, _) = hub()
        let inbox = Inbox()
        let reader = peer(h, Grant(scope: .read, credential: .oauth), inbox: inbox)
        h.addPeer(reader)
        await h.receive(["op": "joy", "x": 40, "y": 0], from: reader)
        await h.receive(["op": "cmd", "name": "back_center"], from: reader)
        XCTAssertTrue(dir.joys.isEmpty)
        XCTAssertTrue(dir.calls.isEmpty)
        XCTAssertTrue((inbox.last("log")?["msg"] as? String ?? "").hasPrefix("Not allowed"))
        // The grant is read each time: raise it, and the same peer may act.
        reader.grant = .webrtc
        await h.receive(["op": "joy", "x": 40, "y": 0], from: reader)
        XCTAssertEqual(dir.joys.count, 1)
    }

    // MARK: One command path: the Lab's old messages become the directory's calls

    func testLegacyLabMessagesAreTranslatedAtTheEdge() async {
        let (h, dir, _) = hub()
        let page = peer(h, .admin)
        h.addPeer(page)
        await h.receive(["op": "cmd", "name": "back_center", "args": ["x": 1]], from: page)
        await h.receive(["op": "joy", "x": 30, "y": -5], from: page)
        await h.receive(["op": "stop"], from: page)
        await h.receive(["op": "remote", "action": "shutter"], from: page)
        XCTAssertEqual(dir.calls.map(\.control), ["back_center"])
        XCTAssertEqual(dir.calls.first?.device, "gimbal")
        XCTAssertEqual(dir.joys.first?.x, 30)
        XCTAssertEqual(dir.stops, ["gimbal"])
        XCTAssertEqual(dir.buttons, ["shutter"])
    }

    func testABusyGimbalIsReportedToTheCallerOnly() async {
        let (h, dir, _) = hub()
        dir.busyOwner = "This iPhone"
        let inbox = Inbox(), other = Inbox()
        let page = peer(h, .admin, inbox: inbox)
        h.addPeer(page)
        h.addPeer(peer(h, .admin, inbox: other))
        let before = other.texts.count
        await h.receive(["op": "joy", "x": 30, "y": 0], from: page)
        XCTAssertTrue((inbox.last("log")?["msg"] as? String ?? "").contains("This iPhone"))
        XCTAssertFalse(other.texts.dropFirst(before).contains { $0.contains("Busy") })
    }

    func testWithoutAGimbalTheOldGimbalMessagesSaySo() async {
        let (h, dir, _) = hub(gimbal: false)
        let inbox = Inbox()
        let page = peer(h, .admin, inbox: inbox)
        h.addPeer(page)
        await h.receive(["op": "joy", "x": 30, "y": 0], from: page)
        XCTAssertEqual(inbox.last("log")?["msg"] as? String, "No gimbal add-on is on.")
        XCTAssertTrue(dir.joys.isEmpty)
    }

    // MARK: What each caller sees

    func testOnlyAdminsSeeTheOtherControllers() async throws {
        let (h, _, _) = hub()
        let owner = Inbox(), browser = Inbox(), agent = Inbox()
        h.addPeer(peer(h, .admin, inbox: owner))
        h.addPeer(peer(h, .webrtc, inbox: browser))
        h.addPeer(peer(h, Grant(scope: .control, credential: .oauth, relayed: true), transport: .mcp, inbox: agent))
        h.broadcastPeers()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual((owner.last("peers")?["peers"] as? [Any])?.count, 3)
        XCTAssertEqual((browser.last("peers")?["peers"] as? [Any])?.count, 0, "a paired browser doesn't see other controllers")
        XCTAssertEqual((browser.last("hello")?["peers"] as? [Any])?.count, 0)
        XCTAssertNil((browser.last("hello")?["hub"] as? [String: Any])?["url"], "nor the phone's addresses")
        let status = await mcp(h, .admin, "tools/call", ["name": "hub_status", "arguments": [String: Any]()])
        XCTAssertTrue(toolText(status).text.contains("\"access\" : \"admin\""))
    }

    // MARK: MCP

    func testMCPChecksEachToolAgainstTheGrant() async {
        let (h, dir, _) = hub()
        let read = Grant(scope: .read, credential: .oauth)
        let refused = toolText(await mcp(h, read, "tools/call", ["name": "camera_take_photo", "arguments": [String: Any]()]))
        XCTAssertTrue(refused.isError)
        XCTAssertTrue(refused.text.hasPrefix("Not allowed"))
        let looked = toolText(await mcp(h, read, "tools/call", ["name": "camera_status", "arguments": [String: Any]()]))
        XCTAssertFalse(looked.isError)
        let viaCallControl = toolText(await mcp(h, read, "tools/call",
                                                ["name": "call_control", "arguments": ["device": "gimbal", "control": "move"]]))
        XCTAssertTrue(viaCallControl.isError, "call_control can't get around it")
        XCTAssertEqual(dir.calls.map(\.control), ["status"])
    }

    func testASessionTakesEachRequestsGrant() async {
        let (h, dir, _) = hub()
        let reply = await mcp(h, Grant(scope: .control, credential: .oauth), "initialize",
                              ["protocolVersion": "2025-06-18", "clientInfo": ["name": "claude-ai"]])
        XCTAssertNotNil(reply["result"])
        let sid = try? XCTUnwrap(h.peers.first { $0.transport == .mcp })
        XCTAssertEqual(sid?.label, "Claude Ai · MCP")
        XCTAssertEqual(sid?.origin, .agent)
        XCTAssertTrue(dir.calls.isEmpty)
    }

    func testInstructionsNameTheGimbalFromItsConnector() {
        XCTAssertTrue(MCPEndpoint.instructions(gimbalTitle: "Stub Gimbal").contains("an Stub Gimbal gimbal"))
        XCTAssertFalse(MCPEndpoint.instructions(gimbalTitle: nil).lowercased().contains("gimbal"))
    }

    // MARK: Events

    func testEventsAreNumberedAndWaitable() async {
        let (h, _, _) = hub()
        let start = h.events.cursor
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(150))
            h.deviceEvent(DeviceEvent(device: "camera", name: "recording_started"))
        }
        let got = await h.events.wait(after: start, timeout: 3)
        XCTAssertEqual(got.map(\.event.name), ["recording_started"])
        XCTAssertEqual(got.first?.seq, start + 1)
        let none = await h.events.wait(after: h.events.cursor, timeout: 0.2)
        XCTAssertTrue(none.isEmpty)
        for i in 0..<(EventLog.capacity + 5) { h.deviceEvent(DeviceEvent(device: "camera", name: "e\(i)")) }
        XCTAssertEqual(h.events.entries.count, EventLog.capacity, "a ring: the oldest fall off")
    }
}
