import CameraHub
import DeviceContracts
import XCTest

/// The HTTP API (`/api/v1`): the same devices and checks as MCP, as plain JSON for web apps and
/// scripts. Also: raw protocol commands are owner-only, wherever they are asked for.
@MainActor
final class HTTPAPITests: XCTestCase {
    private var phones: [FakePhone] = []

    private func hub() -> (CameraHub, FakeDirectory) {
        let dir = FakeDirectory()
        let phone = FakePhone()
        phones.append(phone)
        return (CameraHub(directory: dir, environment: phone, dataDir: nil), dir)
    }

    private func api(_ h: CameraHub, _ method: String, _ path: String, _ body: Any? = nil, query: [String: String] = [:],
                     as grant: Grant = .admin) async -> (status: Int, json: [String: Any]) {
        let data = body.map { try! JSONSerialization.data(withJSONObject: $0) } ?? Data()
        let r = await h.api.handle(HTTPRequest(method: method, path: "/api/v1/" + path, query: query, headers: [:], body: data),
                                   grant: grant, caller: "test script")
        return (r.status, (try? JSONSerialization.jsonObject(with: r.body)) as? [String: Any] ?? [:])
    }

    private let control = Grant(scope: .control, credential: .token)
    private let reader = Grant(scope: .read, credential: .token)

    func testStatusAndDevices() async {
        let (h, _) = hub()
        let status = await api(h, "GET", "status", as: reader)
        XCTAssertEqual(status.status, 200)
        XCTAssertNotNil(status.json["events_cursor"])
        let devices = await api(h, "GET", "devices", as: reader)
        XCTAssertEqual((devices.json["devices"] as? [[String: Any]])?.map { $0["id"] as? String }, ["camera", "gimbal"])
        let gimbal = await api(h, "GET", "devices/gimbal", as: control)
        let names = (gimbal.json["controls"] as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? []
        XCTAssertFalse(names.contains("raw"), "raw commands are only listed for the owner")
        let owner = await api(h, "GET", "devices/gimbal", as: .admin)
        XCTAssertTrue(((owner.json["controls"] as? [[String: Any]]) ?? []).contains { $0["name"] as? String == "raw" })
        let v1 = await api(h, "GET", "devices/toaster")
        XCTAssertEqual(v1.status, 404)
    }

    func testRunningAControl() async {
        let (h, dir) = hub()
        let r = await api(h, "POST", "devices/camera/set_zoom", ["zoom": 2], as: control)
        XCTAssertEqual(r.status, 200)
        XCTAssertEqual(r.json["ok"] as? Bool, true)
        XCTAssertEqual(dir.calls.last?.args["zoom"] as? Int, 2)
        XCTAssertEqual(dir.calls.last?.caller, "test script", "the token's name is who did it")
        let picture = await api(h, "POST", "devices/camera/meter", as: reader)
        XCTAssertEqual(((picture.json["result"] as? [String: Any])?["image"] as? [String: Any])?["mime_type"] as? String, "image/jpeg")
        let v2 = await api(h, "POST", "devices/camera/self_destruct")
        XCTAssertEqual(v2.status, 404)
        let bad = await h.api.handle(HTTPRequest(method: "POST", path: "/api/v1/devices/camera/set_zoom", query: [:], headers: [:],
                                                 body: Data("not json".utf8)), grant: .admin, caller: "x")
        XCTAssertEqual(bad.status, 400)
    }

    func testRefusalsHaveTheirOwnCodes() async {
        let (h, dir) = hub()
        let denied = await api(h, "POST", "devices/camera/take_photo", as: reader)
        XCTAssertEqual(denied.status, 403)
        XCTAssertTrue((denied.json["error"] as? String ?? "").hasPrefix("Not allowed"))
        let raw = await api(h, "POST", "devices/gimbal/raw", ["payload": "01"], as: control)
        XCTAssertEqual(raw.status, 403, "raw commands need the owner")
        dir.busyOnCall = "This iPhone"
        let busy = await api(h, "POST", "devices/gimbal/move", as: control)
        XCTAssertEqual(busy.status, 409)
        XCTAssertEqual((busy.json["busy"] as? [String: Any])?["owner"] as? String, "This iPhone")
        let v3 = await api(h, "DELETE", "status")
        XCTAssertEqual(v3.status, 404)
    }

    func testEventsCanBeWaitedFor() async {
        let (h, _) = hub()
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(100))
            h.deviceEvent(DeviceEvent(device: "camera", name: "video_saved"))
        }
        let r = await api(h, "GET", "events", query: ["timeout": "3", "device": "camera"], as: reader)
        XCTAssertEqual((r.json["events"] as? [[String: Any]])?.first?["name"] as? String, "video_saved")
        XCTAssertEqual(r.json["cursor"] as? Int, 1)
    }

    func testRulesNeedTheOwnerToChange() async {
        let (h, dir) = hub()
        let rule: [String: Any] = ["when": ["kind": "event", "device": "camera", "name": "recording_started"],
                                   "do": ["device": "camera", "control": "set_torch", "args": ["on": true]]]
        let v4 = await api(h, "GET", "rules/triggers", as: reader)
        XCTAssertEqual(v4.status, 200)
        let v5 = await api(h, "PUT", "rules/r1", rule, as: control)
        XCTAssertEqual(v5.status, 403)
        let v6 = await api(h, "PUT", "rules/r1", rule)
        XCTAssertEqual(v6.status, 200)
        XCTAssertEqual(dir.rules.map(\.id), ["r1"])
        let v7 = await api(h, "DELETE", "rules/r1")
        XCTAssertEqual(v7.status, 200)
        XCTAssertTrue(dir.rules.isEmpty)
    }

    // The gimbal's protocol commands: owner only, through every door.
    func testRawCommandsAreOwnerOnly() async throws {
        XCTAssertEqual(AccessPolicy.scope(for: ControlSpec(name: "raw", group: "Raw", label: "Raw", raw: true)), .admin)
        let (h, dir) = hub()
        let inbox = Inbox()
        let browser = peer(h, .webrtc, inbox: inbox)
        h.addPeer(browser)
        await h.receive(["op": "cmd", "name": "raw", "args": ["payload": "01"]], from: browser)
        XCTAssertTrue(dir.calls.isEmpty)
        XCTAssertEqual((inbox.last("hello")?["catalog"] as? [Any])?.count, 0, "the protocol catalog is only sent to the owner")
        let mcpRaw = await mcp(h, control, "tools/call", ["name": "device_call", "arguments": ["device": "gimbal", "control": "raw"]])
        XCTAssertTrue(toolText(mcpRaw).isError)
        await h.receive(["op": "cmd", "name": "back_center"], from: browser)
        XCTAssertEqual(dir.calls.map(\.control), ["back_center"], "everyday commands stay open to remotes")
    }

    func testEachSessionlessAgentIsItsOwnCaller() async {
        let (h, _) = hub()
        let a = await mcp(h, control, "tools/call", ["name": "job_start", "arguments": ["device": "camera", "control": "meter"]])
        let job = JSONText.object(toolText(a).text)?["job"] as? String ?? ""
        let other = await mcp(h, control, "tools/call", ["name": "job_status", "arguments": ["job": job]])
        XCTAssertTrue(toolText(other).isError, "another caller can't read this job")
        let owner = await mcp(h, .admin, "tools/call", ["name": "job_status", "arguments": ["job": job, "wait": 3]])
        XCTAssertFalse(toolText(owner).isError, "the owner sees every job")
    }
}
