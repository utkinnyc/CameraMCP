import CameraHub
import DemoLight
import DeviceContracts
import Foundation

// Stand-ins for the app: a device directory that records what reached it, and a phone.

@MainActor
final class FakeDirectory: DeviceDirectory {
    var devices: [HubDevice]
    var accessories: [any Accessory] { (gimbalDevice.map { [$0] } ?? []) + (light.map { [$0] } ?? []) }
    var gimbalDevice: StubGimbal?
    var light: DemoLight?
    var gimbal: (any GimbalControl)? { gimbalDevice }
    var gimbalEnabled: Bool { gimbalDevice != nil }
    weak var observer: (any HubObserver)?

    private(set) var calls: [(device: String, control: String, args: [String: Any], caller: String?)] = []
    private(set) var joys: [(x: Int, y: Int, caller: String?)] = []
    private(set) var stops: [String] = []
    private(set) var buttons: [String] = []
    var rules: [Rule] = []
    var busyOwner: String?
    /// Every call answers "busy" (someone else is moving it).
    var busyOnCall: String?

    init(gimbal: Bool = true) {
        let g = gimbal ? StubGimbal() : nil
        gimbalDevice = g
        devices = [StubCamera()] + (g.map { [$0] } ?? [])
    }

    /// A new accessory arrives (a connector switched on).
    func addLight() -> DemoLight {
        let l = DemoLight()
        l.connect(by: nil)
        light = l
        devices.append(l)
        return l
    }

    func device(_ id: String) -> HubDevice? { devices.first { $0.id == id } }

    func call(device id: String, control: String, args: [String: Any], peer: (any DeviceCaller)?) async throws -> [String: Any] {
        guard let d = device(id) else { throw HubError("No device \"\(id)\".") }
        if let busyOnCall { throw DeviceBusy(device: id, owner: busyOnCall, ownerOrigin: .person) }
        observer?.noteCall(device: id, control: control, args: args, peer: peer)
        calls.append((id, control, args, peer?.label))
        return try await d.call(control, args: args, peer: peer)
    }

    func joystick(x: Int, y: Int, by caller: (any DeviceCaller)?) -> DeviceBusy? {
        if let busyOwner { return DeviceBusy(device: "gimbal", owner: busyOwner, ownerOrigin: .person) }
        joys.append((x, y, caller?.label))
        return nil
    }

    func stopMotion(_ deviceId: String, by caller: (any DeviceCaller)?) async { stops.append(deviceId) }
    func connectAccessory(_ deviceId: String, by caller: (any DeviceCaller)?) {}
    func disconnectAccessory(_ deviceId: String) async {}
    func cameraButton(_ name: String, by caller: (any DeviceCaller)?) -> Bool { buttons.append(name); return true }
    func motionOwnerJSON(_ deviceId: String) -> [String: Any]? { nil }

    var rulesJSON: [[String: Any]] { rules.map { ["id": $0.id, "enabled": $0.enabled] } }
    var rulesPaused: Bool { false }
    var triggersJSON: [[String: Any]] { [["kind": "event", "device": "camera", "name": "recording_started", "label": "Camera · Recording started"]] }
    func setRule(_ rule: Rule) throws { rules.removeAll { $0.id == rule.id }; rules.append(rule) }
    func removeRule(_ id: String) throws {
        guard rules.contains(where: { $0.id == id }) else { throw HubError("No rule \"\(id)\".") }
        rules.removeAll { $0.id == id }
    }

    func attach(_ observer: any HubObserver) { self.observer = observer }
    func detach(_ observer: any HubObserver) { if self.observer === observer { self.observer = nil } }
}

/// A phone with one Wi-Fi address.
@MainActor
final class FakePhone: HubEnvironment {
    static let address = "http://10.0.0.2:8360/"
    var hostname: String { "Test iPhone" }
    func phoneJSON() -> [String: Any] { ["thermal": "normal"] }
    func hubInfo() -> [String: Any] { ["kind": "iPhone", "url": Self.address, "links": links()] }
    func links() -> [[String: Any]] { [["via": "Wi-Fi", "url": Self.address]] }
    var isServing: Bool { true }
    var port: Int { 8360 }
}

@MainActor
final class StubCamera: HubDevice {
    let id = "camera", kind = "camera", title = "Camera"
    var controls: [ControlSpec] { [
        ControlSpec(name: "status", group: "Camera", label: "Status", agent: true, readOnly: true).inTool("info"),
        ControlSpec(name: "take_photo", group: "Camera", label: "Take a photo", params: [.int("width", 1280, 256, 2048)], agent: true)
            .inTool("capture"),
        ControlSpec(name: "start_recording", group: "Camera", label: "Start recording", agent: true).inTool("capture"),
        ControlSpec(name: "set_zoom", group: "Camera", label: "Zoom", params: [.num("zoom", 1, required: true)], agent: true)
            .inTool("configure"),
        ControlSpec(name: "set_torch", group: "Camera", label: "Torch", params: [.bool("on")], agent: true).inTool("configure"),
        ControlSpec(name: "meter", group: "Camera", label: "Meter", agent: true, readOnly: true).inTool("look"),
        ControlSpec(name: "zoom_in", group: "Camera", label: "Zoom in"),
    ] }
    func stateJSON() -> [String: Any] { ["running": true] }
    func call(_ name: String, args: [String: Any], peer: (any DeviceCaller)?) async throws -> [String: Any] {
        name == "meter" ? ["ok": name, HubImage.key: Data([0xff, 0xd8, 0xff])] : ["ok": name]
    }
}

@MainActor
final class StubGimbal: GimbalControl, RawCommandDevice {
    static let manifest = ConnectorManifest(id: "stubgimbal", name: "Stub Gimbal", kind: "gimbal", summary: "", needsBluetooth: false)
    let id = "gimbal", kind = "gimbal", title = "Stub Gimbal"
    var manifest: ConnectorManifest { Self.manifest }
    var enabled = true
    weak var hub: (any DeviceHost)?
    weak var sensors: (any MotionReference)?
    var onButton: ((DeviceInputEvent) -> Void)?
    var onEvent: ((DeviceEvent) -> Void)?
    var events: [EventSpec] { [] }
    var observer: (([String: Any]) -> Void)?
    var isConnected: Bool { true }
    var state: [String: Any] { ["conn": "connected"] }
    var statusFlags: [String: Any]? { nil }
    var countsOwnCommands: Bool { false }
    var attitudeMaxHz: Double { 10 }
    var labCatalog: [[String: Any]] { [["name": "back_center"]] }
    var controls: [ControlSpec] { [
        ControlSpec(name: "move", group: "Agent", label: "Move", agent: true, motion: true).inTool("aim"),
        ControlSpec(name: "angles", group: "Agent", label: "Angles", agent: true, readOnly: true).inTool("aim"),
        ControlSpec(name: "stop", group: "Agent", label: "Stop", agent: true).inTool("stop"),
        ControlSpec(name: "back_center", group: "Position", label: "Recenter", motion: true),
        ControlSpec(name: "raw", group: "Raw", label: "Send raw frame", params: [.text("payload")], raw: true),
    ] }
    func stateJSON() -> [String: Any] { state }
    func call(_ name: String, args: [String: Any], peer: (any DeviceCaller)?) async throws -> [String: Any] { ["ok": name] }
    func runCommand(_ name: String, args: [String: Any], peer: (any DeviceCaller)?) async throws -> String? { nil }
    func resumeIfWanted() {}
    func connect(by peer: (any DeviceCaller)?, waitForever: Bool) {}
    func disconnect(forget: Bool) async {}
    func stopAll(send: Bool) async {}
    func joyUpdate(x: Int, y: Int, peer: (any DeviceCaller)?) {}
    func pointAt(yaw: Double?, pitch: Double?, timeout: Double, peer: (any DeviceCaller)?) async throws -> [String: Any] { [:] }
    func readAngles() async -> (roll: Double, pitch: Double, yaw: Double)? { nil }
    func setAttitudeSubscription(peer: any DeviceCaller, on: Bool, hz: Double) {}
}

/// A controller that keeps what the hub sent it.
final class Inbox: @unchecked Sendable {
    var texts: [String] = []
    var messages: [[String: Any]] { texts.compactMap(JSONText.object) }
    func last(_ type: String) -> [String: Any]? { messages.last { $0["type"] as? String == type } }
}

@MainActor
func peer(_ hub: CameraHub, _ grant: Grant, transport: HubPeer.Transport = .web, inbox: Inbox = Inbox()) -> HubPeer {
    HubPeer(id: hub.nid("d"), transport: transport, kind: "Mac", browser: "Safari", local: false, grant: grant) { inbox.texts.append($0) }
}

/// One MCP JSON-RPC request, answered.
@MainActor
func mcp(_ hub: CameraHub, _ grant: Grant, _ method: String, _ params: [String: Any] = [:], session: String? = nil) async -> [String: Any] {
    let body = try! JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": method, "params": params] as [String: Any])
    var headers: [String: String] = [:]
    if let session { headers["mcp-session-id"] = session }
    let r = await hub.mcp.handle(HTTPRequest(method: "POST", path: "/mcp", query: [:], headers: headers, body: body),
                                 grant: grant, ip: nil, local: false)
    return (try? JSONSerialization.jsonObject(with: r.body)) as? [String: Any] ?? [:]
}

/// The text of a tools/call answer, and whether it was an error.
func toolText(_ reply: [String: Any]) -> (text: String, isError: Bool) {
    let result = reply["result"] as? [String: Any] ?? [:]
    let content = result["content"] as? [[String: Any]] ?? []
    return (content.compactMap { $0["text"] as? String }.joined(separator: "\n"), result["isError"] as? Bool ?? false)
}
