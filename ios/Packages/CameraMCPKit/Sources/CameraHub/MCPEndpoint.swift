import Foundation
import DeviceContracts

/// The hub as an MCP server (Model Context Protocol, "Streamable HTTP" transport) at `/mcp`,
/// so an agent such as Claude Code can drive the camera and every connected device:
///
///     claude mcp add --transport http cameramcp "http://<iphone>:8360/mcp?k=<key>"
///
/// The tools aren't written by hand. Each device lists its controls once (`HubDevice`); the
/// controls that name a `tool` become the actions of one grouped tool, `<device>_<tool>`
/// (`camera_configure`, `gimbal_aim`), for the built-in devices and the gimbal. Every other
/// accessory, and every low-level control, is reached through `device_call`, so the list stays
/// short however many connectors there are. The tools themselves: `MCPTools.swift`.
///
/// Requests are answered with plain JSON (no event stream), which the transport allows.
@MainActor
public final class MCPEndpoint {
    private static let versions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    private static let idleLimit: TimeInterval = 300

    unowned let hub: CameraHub
    /// Long work an agent started and can check on.
    public let jobs = Jobs()
    private var sessions: [String: (peer: HubPeer, lastSeen: Date)] = [:]

    init(hub: CameraHub) {
        self.hub = hub
        jobs.onFinish = { [unowned hub] job in
            hub.deviceEvent(DeviceEvent(device: "hub", name: "job_finished", details: ["job": job.id, "state": job.state.rawValue]))
        }
    }

    // MARK: - HTTP

    /// One HTTP request to `/mcp`. `grant`: what this request's credential allows; it is
    /// applied to the session again on every request, so a revoked token stops at once.
    public func handle(_ req: HTTPRequest, grant: Grant, ip: String?, local: Bool) async -> HTTPResponse {
        switch req.method {
        case "POST":
            break
        case "DELETE":   // the client ends its session
            if let sid = req.headers["mcp-session-id"] { end(sid) }
            return HTTPResponse(status: 200)
        default:         // GET would open an event stream; this server never pushes
            return HTTPResponse(status: 405, headers: ["Allow": "POST, DELETE"])
        }
        guard let json = try? JSONSerialization.jsonObject(with: req.body) else {
            return .json(Self.error(NSNull(), -32700, "Parse error: the body isn't JSON."), status: 400)
        }
        var sid = req.headers["mcp-session-id"]
        let batch = json as? [[String: Any]]
        let messages = batch ?? [(json as? [String: Any] ?? [:])]
        var replies: [[String: Any]] = []
        for m in messages {
            guard let method = m["method"] as? String else { continue }   // a client's reply to us: nothing to do
            if method == "initialize" { sid = begin(m, grant: grant, ip: ip, local: local) }
            // A client that skips the session still acts as someone, with this request's grant.
            let peer = sid.map { session($0, grant: grant, ip: ip, local: local) }
                ?? HubPeer(id: hub.nid("mcp"), transport: .mcp, kind: "Agent", browser: "MCP", name: "Agent · MCP", ip: ip,
                           local: local, grant: grant) { _ in }
            guard let id = m["id"], !(id is NSNull) else { continue }      // a notification: no answer
            replies.append(await answer(method, m["params"] as? [String: Any] ?? [:], id: id, peer: peer))
        }
        let headers = sid.map { ["Mcp-Session-Id": $0] } ?? [:]
        if replies.isEmpty { return HTTPResponse(status: 202, headers: headers) }
        return .json(batch == nil ? replies[0] : replies, headers: headers)
    }

    // MARK: - Sessions (each agent shows up on the live map)

    private func begin(_ m: [String: Any], grant: Grant, ip: String?, local: Bool) -> String {
        let info = (m["params"] as? [String: Any])?["clientInfo"] as? [String: Any]
        let sid = UUID().uuidString
        _ = session(sid, grant: grant, ip: ip, local: local, client: info?["name"] as? String)
        return sid
    }

    @discardableResult
    private func session(_ sid: String, grant: Grant, ip: String?, local: Bool, client: String? = nil) -> HubPeer {
        if let s = sessions[sid] {
            sessions[sid]?.lastSeen = Date()
            s.peer.grant = grant
            return s.peer
        }
        // Unknown id: a new session, or one from before the hub restarted. Take it either way.
        let peer = HubPeer(id: hub.nid("d"), transport: .mcp, kind: "Agent", browser: "MCP",
                           name: Self.agentName(client), ip: ip, local: local, grant: grant) { _ in }
        sessions[sid] = (peer, Date())
        hub.addPeer(peer)
        return peer
    }

    private static func agentName(_ client: String?) -> String {
        guard let client, !client.isEmpty else { return "Agent · MCP" }
        let pretty = client.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ")
            .split(separator: " ").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
        return String("\(pretty) · MCP".prefix(40))
    }

    private func end(_ sid: String) {
        if let s = sessions.removeValue(forKey: sid) { hub.removePeer(s.peer) }
    }

    /// Every agent session ends (a new key: they must sign in again).
    public func endAll() {
        for sid in Array(sessions.keys) { end(sid) }
    }

    /// Agents don't hold a connection open, so one that has been quiet for a while leaves the map.
    public func pruneIdle() {
        for (sid, s) in sessions where Date().timeIntervalSince(s.lastSeen) > Self.idleLimit { end(sid) }
    }

    // MARK: - JSON-RPC

    private static func result(_ id: Any, _ result: [String: Any]) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "result": result]
    }

    private static func error(_ id: Any, _ code: Int, _ message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
    }

    private func answer(_ method: String, _ params: [String: Any], id: Any, peer: HubPeer) async -> [String: Any] {
        switch method {
        case "initialize":
            let asked = params["protocolVersion"] as? String ?? ""
            return Self.result(id, [
                "protocolVersion": Self.versions.contains(asked) ? asked : Self.versions[1],
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": "cameramcp", "title": "CameraMCP hub",
                               "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"],
                "instructions": Self.instructions(gimbalTitle: hub.gimbalEnabled ? hub.gimbal?.title : nil),
            ])
        case "ping":
            return Self.result(id, [:])
        case "tools/list":
            return Self.result(id, ["tools": tools()])
        case "tools/call":
            let name = params["name"] as? String ?? ""
            let args = params["arguments"] as? [String: Any] ?? [:]
            do {
                var out = try await run(name, args, peer: peer)
                var content: [[String: Any]] = []
                if let jpeg = out.removeValue(forKey: HubImage.key) as? Data {
                    content.append(["type": "image", "data": jpeg.base64EncodedString(), "mimeType": "image/jpeg"])
                }
                content.append(["type": "text", "text": JSONText.encode(out, pretty: true)])
                return Self.result(id, ["content": content, "isError": false])
            } catch let busy as DeviceBusy {
                let text = busy.localizedDescription + "\n" + JSONText.encode(busy.json, pretty: true)
                return Self.result(id, ["content": [["type": "text", "text": text]], "isError": true])
            } catch {
                return Self.result(id, ["content": [["type": "text", "text": error.localizedDescription]], "isError": true])
            }
        case "resources/list":
            return Self.result(id, ["resources": [Any]()])
        case "prompts/list":
            return Self.result(id, ["prompts": [Any]()])
        default:
            return Self.error(id, -32601, "Method not found: \(method)")
        }
    }

}
