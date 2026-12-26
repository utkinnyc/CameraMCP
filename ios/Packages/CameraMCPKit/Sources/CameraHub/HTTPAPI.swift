import DeviceContracts
import Foundation

/// The HTTP API (`/api/v1/…`): the same devices, controls, rules and events as MCP, for web
/// apps and scripts. Plain JSON in and out; every call is checked against the caller's grant.
///
///     GET    /api/v1/status                       everything at a glance (read)
///     GET    /api/v1/devices                      devices with their controls (read)
///     GET    /api/v1/devices/{id}                 one device (read)
///     POST   /api/v1/devices/{id}/{control}       run a control; body = its arguments (as the control needs)
///     GET    /api/v1/events?after=&device=&name=&timeout=   wait for events, up to 50 s (read)
///     GET    /api/v1/rules · /api/v1/rules/triggers           (read)
///     PUT    /api/v1/rules/{id}  {when, do, enabled}          (admin)
///     DELETE /api/v1/rules/{id}                               (admin)
///
/// Errors: 400 bad request · 403 not allowed · 404 no such device or control · 409 busy (someone
/// else is moving it) · 422 the device refused. The app serves `/api/v1/health` and the camera's
/// pictures itself.
@MainActor
public struct HTTPAPI {
    public static let prefix = "/api/v1/"
    unowned let hub: CameraHub

    public init(hub: CameraHub) { self.hub = hub }

    /// One request under `/api/v1/`. `caller`: who it is, for logs and the motion lease.
    public func handle(_ req: HTTPRequest, grant: Grant, caller: String) async -> HTTPResponse {
        let parts = req.path.dropFirst(Self.prefix.count).split(separator: "/").map(String.init)
        let peer = HubPeer(id: hub.nid("api"), transport: .api, kind: "App", browser: "HTTP API", name: caller,
                           local: false, grant: grant) { _ in }
        do {
            switch (req.method, parts.first ?? "", parts.count) {
            case ("GET", "status", 1):
                try AccessPolicy.check(grant, .read, "status")
                var s = hub.statusJSON(for: grant)
                s["events_cursor"] = hub.events.cursor
                return .json(s)
            case ("GET", "devices", 1):
                try AccessPolicy.check(grant, .read, "devices")
                return .json(["devices": hub.devices.map { describe($0, for: grant) }])
            case ("GET", "devices", 2):
                try AccessPolicy.check(grant, .read, "devices")
                guard let d = hub.device(parts[1]) else { return Self.problem(404, "No device \"\(parts[1])\".") }
                return .json(describe(d, for: grant))
            case ("POST", "devices", 3):
                let args = try Self.body(req)
                guard let d = hub.device(parts[1]) else { return Self.problem(404, "No device \"\(parts[1])\".") }
                guard d.controls.contains(where: { $0.name == parts[2] }) else {
                    return Self.problem(404, "\(d.title) has no control \"\(parts[2])\".")
                }
                var result = try await hub.call(device: parts[1], control: parts[2], args: args, peer: peer)
                if let jpeg = result.removeValue(forKey: HubImage.key) as? Data {
                    result["image"] = ["mime_type": "image/jpeg", "base64": jpeg.base64EncodedString()]
                }
                return .json(["ok": true, "result": result])
            case ("GET", "events", 1):
                try AccessPolicy.check(grant, .read, "events")
                let q = req.query
                let after = Int(q["after"] ?? "") ?? hub.events.cursor
                let device = q["device"] ?? "", name = q["name"] ?? ""
                let timeout = max(0, min(MCPEndpoint.maxWait, Double(q["timeout"] ?? "") ?? 0))
                let found = await hub.events.wait(after: after, timeout: timeout) { e in
                    (device.isEmpty || e.device == device) && (name.isEmpty || e.name == name)
                }
                return .json(["events": found.map(\.json), "cursor": found.last?.seq ?? max(after, 0)])
            case ("GET", "rules", 1):
                try AccessPolicy.check(grant, .read, "rules")
                return .json(["rules": hub.directory.rulesJSON, "paused": hub.directory.rulesPaused])
            case ("GET", "rules", 2) where parts[1] == "triggers":
                try AccessPolicy.check(grant, .read, "rules")
                return .json(["triggers": hub.directory.triggersJSON])
            case ("PUT", "rules", 2):
                try AccessPolicy.check(grant, .admin, "rules")
                var args = try Self.body(req)
                args["id"] = parts[1]
                let rule = try MCPEndpoint.rule(from: args, directory: hub.directory)
                try hub.directory.setRule(rule)
                return .json(["set": rule.id, "rules": hub.directory.rulesJSON])
            case ("DELETE", "rules", 2):
                try AccessPolicy.check(grant, .admin, "rules")
                try hub.directory.removeRule(parts[1])
                return .json(["removed": parts[1], "rules": hub.directory.rulesJSON])
            default:
                return Self.problem(404, "No such API route: \(req.method) \(req.path). See /api/v1/devices.")
            }
        } catch let e as AccessDenied {
            return Self.problem(403, e.localizedDescription)
        } catch let e as DeviceBusy {
            var body: [String: Any] = ["ok": false, "error": e.localizedDescription]
            body.merge(e.json) { a, _ in a }
            return .json(body, status: 409)
        } catch let e as BadRequest {
            return Self.problem(400, e.message)
        } catch {
            return Self.problem(422, error.localizedDescription)
        }
    }

    /// A device as a caller sees it: raw protocol commands only for admins.
    private func describe(_ d: HubDevice, for grant: Grant) -> [String: Any] {
        let controls = d.controls.filter { grant.scope == .admin || !$0.raw }
        return ["id": d.id, "kind": d.kind, "title": d.title, "state": d.stateJSON(), "controls": controls.map(\.json)]
    }

    private struct BadRequest: Error { let message: String }

    /// The JSON object in the body (empty body: no arguments).
    private static func body(_ req: HTTPRequest) throws -> [String: Any] {
        if req.body.isEmpty { return [:] }
        guard let obj = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any] else {
            throw BadRequest(message: "The body must be a JSON object of the control's arguments.")
        }
        return obj
    }

    static func problem(_ status: Int, _ message: String) -> HTTPResponse {
        .json(["ok": false, "error": message], status: status)
    }
}
