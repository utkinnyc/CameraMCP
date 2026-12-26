import CameraHub
import DeviceContracts
import XCTest

/// CameraHub step 5, part 2: a short tool list that doesn't grow with connectors, old names
/// that keep working, events, rules and jobs for agents.
@MainActor
final class AgentToolTests: XCTestCase {
    private var phones: [FakePhone] = []

    private func hub(gimbal: Bool = true) -> (CameraHub, FakeDirectory) {
        let dir = FakeDirectory(gimbal: gimbal)
        let phone = FakePhone()
        phones.append(phone)
        return (CameraHub(directory: dir, environment: phone, dataDir: nil), dir)
    }

    private func names(_ h: CameraHub) -> [String] { h.mcp.tools().compactMap { $0["name"] as? String } }

    private func call(_ h: CameraHub, _ tool: String, _ args: [String: Any] = [:], as grant: Grant = .admin) async -> (text: String, isError: Bool) {
        toolText(await mcp(h, grant, "tools/call", ["name": tool, "arguments": args]))
    }

    func testTheListIsGroupedAndStaysFlatAsConnectorsArrive() {
        let (h, dir) = hub()
        let before = names(h)
        XCTAssertEqual(before, ["hub_status", "hub_wait_for_event", "hub_rules", "list_controls", "device_call", "job_start", "job_status",
                                "camera_info", "camera_capture", "camera_configure", "camera_look", "gimbal_aim", "gimbal_stop"])
        _ = dir.addLight()
        XCTAssertEqual(names(h), before, "a new accessory adds no tools: device_call reaches it")
        XCTAssertFalse(names(h).contains("camera_zoom_in"), "controls not offered to agents stay out")
    }

    func testAGroupedToolDescribesEachAction() throws {
        let (h, _) = hub()
        let capture = try XCTUnwrap(h.mcp.tools().first { $0["name"] as? String == "camera_capture" })
        let schema = try XCTUnwrap(capture["inputSchema"] as? [String: Any])
        let props = try XCTUnwrap(schema["properties"] as? [String: Any])
        XCTAssertEqual((props["action"] as? [String: Any])?["enum"] as? [String], ["take_photo", "start_recording"])
        XCTAssertNotNil(props["width"], "each action's parameters sit next to the action")
        XCTAssertEqual(schema["required"] as? [String], ["action"])
        let configure = try XCTUnwrap(h.mcp.tools().first { $0["name"] as? String == "camera_configure" })
        XCTAssertTrue((configure["description"] as? String ?? "").contains("- set_zoom (needs zoom)"))
        let stop = try XCTUnwrap(h.mcp.tools().first { $0["name"] as? String == "gimbal_stop" })
        XCTAssertNil(((stop["inputSchema"] as? [String: Any])?["properties"] as? [String: Any])?["action"], "a group of one needs no action")
    }

    func testAGroupedToolRunsItsAction() async {
        let (h, dir) = hub()
        let r = await call(h, "camera_capture", ["action": "take_photo", "width": 640])
        XCTAssertFalse(r.isError, r.text)
        XCTAssertEqual(dir.calls.last?.control, "take_photo")
        XCTAssertEqual(dir.calls.last?.args["width"] as? Int, 640)
        XCTAssertNil(dir.calls.last?.args["action"], "the action isn't passed on as an argument")
        let missing = await call(h, "camera_capture", ["width": 640])
        XCTAssertTrue(missing.isError)
        XCTAssertTrue(missing.text.contains("take_photo, start_recording"))
        _ = await call(h, "gimbal_stop")
        XCTAssertEqual(dir.calls.last?.control, "stop")
    }

    func testOldNamesStillWork() async {
        let (h, dir) = hub()
        let light = dir.addLight()
        let r1 = await call(h, "camera_take_photo")
        XCTAssertFalse(r1.isError)
        let r2 = await call(h, "gimbal_move", ["pan": 10])
        XCTAssertFalse(r2.isError)
        let r3 = await call(h, "call_control", ["device": "camera", "control": "meter"])
        XCTAssertFalse(r3.isError)
        let r4 = await call(h, "light_set_power", ["on": true])
        XCTAssertFalse(r4.isError, "accessories' old per-control tools too")
        XCTAssertTrue(light.on)
        let r5 = await call(h, "device_call", ["device": "light", "control": "set_brightness", "args": ["percent": 80]])
        XCTAssertFalse(r5.isError)
        XCTAssertEqual(light.brightness, 80)
        XCTAssertEqual(dir.calls.map(\.control), ["take_photo", "move", "meter", "set_power", "set_brightness"])
        let r6 = await call(h, "camera_nope")
        XCTAssertTrue(r6.isError)
    }

    func testAgentsCanWaitForEvents() async throws {
        let (h, _) = hub()
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(150))
            h.deviceEvent(DeviceEvent(device: "camera", name: "photo_saved"))
            h.deviceEvent(DeviceEvent(device: "camera", name: "recording_stopped"))
        }
        let r = await call(h, "hub_wait_for_event", ["name": "recording_stopped", "timeout": 5], as: Grant(scope: .read, credential: .oauth))
        XCTAssertFalse(r.isError, r.text)
        let reply = try XCTUnwrap(JSONText.object(r.text))
        let events = try XCTUnwrap(reply["events"] as? [[String: Any]])
        XCTAssertEqual(events.map { $0["name"] as? String }, ["recording_stopped"], "filtered by name")
        XCTAssertEqual(reply["cursor"] as? Int, 2)
        let r101 = await call(h, "hub_wait_for_event", ["after": 2, "timeout": 0.2])
        let quiet = try XCTUnwrap(JSONText.object(r101.text))
        XCTAssertEqual(quiet["timed_out"] as? Bool, true)
        // The status says where to start.
        let r102 = await call(h, "hub_status")
        let status = try XCTUnwrap(JSONText.object(r102.text))
        XCTAssertEqual(status["events_cursor"] as? Int, 2)
    }

    func testOnlyTheOwnerEditsRules() async throws {
        let (h, dir) = hub()
        let agent = Grant(scope: .control, credential: .oauth, relayed: true)
        let r7 = await call(h, "hub_rules", ["action": "list"], as: agent)
        XCTAssertFalse(r7.isError)
        let r8 = await call(h, "hub_rules", ["action": "triggers"], as: agent)
        XCTAssertFalse(r8.isError)
        let rule: [String: Any] = ["action": "set", "id": "r1",
                                   "when": ["kind": "event", "device": "camera", "name": "recording_started"],
                                   "do": ["device": "camera", "control": "set_torch", "args": ["on": true]]]
        let refused = await call(h, "hub_rules", rule, as: agent)
        XCTAssertTrue(refused.isError)
        XCTAssertTrue(refused.text.contains("needs admin access"))
        XCTAssertTrue(dir.rules.isEmpty)

        let set = await call(h, "hub_rules", rule, as: .admin)
        XCTAssertFalse(set.isError, set.text)
        XCTAssertEqual(dir.rules.first?.action.args["on"], .bool(true), "true stays a bool, not 1")
        XCTAssertEqual(dir.rules.first?.trigger.name, "recording_started")

        var bad = rule
        bad["when"] = ["kind": "event", "device": "camera", "name": "exploded"]
        let r9 = await call(h, "hub_rules", bad, as: .admin)
        XCTAssertTrue(r9.text.contains("No trigger"))
        bad = rule
        bad["do"] = ["device": "camera", "control": "self_destruct"]
        let r10 = await call(h, "hub_rules", bad, as: .admin)
        XCTAssertTrue(r10.text.contains("No control"))

        let r11 = await call(h, "hub_rules", ["action": "remove", "id": "r1"], as: .admin)
        XCTAssertFalse(r11.isError)
        XCTAssertTrue(dir.rules.isEmpty)
    }

    func testJobsRunInTheBackgroundAndSayWhenTheyAreDone() async throws {
        let (h, dir) = hub()
        let r103 = await call(h, "job_start", ["device": "camera", "control": "meter"])
        let start = try XCTUnwrap(JSONText.object(r103.text))
        let id = try XCTUnwrap(start["job"] as? String)
        let r104 = await call(h, "job_status", ["job": id, "wait": 5])
        let status = try XCTUnwrap(JSONText.object(r104.text))
        XCTAssertEqual(status["state"] as? String, "done")
        XCTAssertEqual((status["result"] as? [String: Any])?["ok"] as? String, "meter")
        XCTAssertEqual(dir.calls.last?.control, "meter")
        XCTAssertEqual(h.events.entries.last?.event.name, "job_finished")
        XCTAssertEqual(h.events.entries.last?.event.details["job"], id)
        // Refused at once when the grant doesn't reach.
        let read = Grant(scope: .read, credential: .oauth)
        let r12 = await call(h, "job_start", ["device": "camera", "control": "take_photo"], as: read)
        XCTAssertTrue(r12.isError)
    }

    func testWithoutAGimbalNoToolMentionsOne() {
        let (h, _) = hub(gimbal: false)
        let text = JSONText.encode(["tools": h.mcp.tools()]) + MCPEndpoint.instructions(gimbalTitle: nil)
        XCTAssertNil(text.range(of: "gimbal", options: .caseInsensitive))
    }
}
