import DeviceContracts
import Foundation

/// The hub's core: one door for every remote controller.
///
///     browser tabs ─┐                     ┌──────────────── CameraHub ───────────────┐
///     Lab pages ────┼─ transports (app) ─▶│ 1. who is it?   the peer's Grant          │
///     agents (MCP) ─┘                     │ 2. allowed?     AccessPolicy, per action  │──▶ DeviceDirectory
///                                         │ 3. call(device, control, args)            │   (the Device Manager)
///                                         └───────────────────────────────────────────┘
///
/// It speaks the Lab's JSON messages (so the bundled pages and the Mac's Lab work unchanged)
/// and MCP (`MCPEndpoint`). The Lab's older gimbal messages (`cmd`, `joy`, `stop`, `connect`,
/// `disconnect`, `remote`) are translated here, at the edge, into the directory's calls, so
/// there is one command path. It depends on DeviceContracts only: listeners, pairing, approval
/// prompts, the keychain and UIKit stay in the app, which supplies `HubEnvironment`.
@MainActor
public final class CameraHub {
    public let directory: any DeviceDirectory
    /// Held weakly: the app's hub owns this core (a job still running after it stops must not crash).
    public private(set) weak var environment: (any HubEnvironment)?
    public private(set) var peers: [HubPeer] = []
    /// Called when the peer list changes (the app shows a count).
    public var onPeersChanged: (() -> Void)?
    public private(set) lazy var mcp = MCPEndpoint(hub: self)
    public var api: HTTPAPI { HTTPAPI(hub: self) }
    /// Recent device events, for agents waiting on them.
    public let events = EventLog()

    public let sessionName: String
    private var sessionFile: FileHandle?
    private var mapping: [String: Any] = ["observations": [Any](), "buttons": [Any]()]
    private let dataDir: URL?
    private var seq = 0
    private var pulseAt: [String: Double] = [:]
    private var peersDirty = false
    private var lastErrorTo: [String: Double] = [:]

    /// `dataDir`: where the session logs and the Lab's findings go (nil: nowhere, for tests).
    public init(directory: any DeviceDirectory, environment: any HubEnvironment, dataDir: URL?) {
        self.directory = directory
        self.environment = environment
        self.dataDir = dataDir
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd_HHmmss"
        sessionName = "session_\(f.string(from: Date())).jsonl"
        openStorage()
        directory.attach(self)
    }

    private var now: Double { Date().timeIntervalSince1970 }

    public func nid(_ prefix: String) -> String {
        seq += 1
        return "\(prefix)\(seq)"
    }

    public var devices: [HubDevice] { directory.devices }
    public func device(_ id: String) -> HubDevice? { directory.device(id) }
    public var gimbalEnabled: Bool { directory.gimbalEnabled }
    public var gimbal: (any GimbalControl)? { directory.gimbal }

    // MARK: - Controllers

    public func addPeer(_ peer: HubPeer) {
        peers.append(peer)
        onPeersChanged?()
        send(hello(for: peer), to: peer)
        record(["type": "device_joined", "t": now, "peer": peer.publicJSON])
        broadcastPeers()
    }

    public func removePeer(_ peer: HubPeer) {
        guard let i = peers.firstIndex(where: { $0 === peer }) else { return }
        peers.remove(at: i)
        onPeersChanged?()
        record(["type": "device_left", "t": now, "peer": peer.publicJSON])
        broadcastPeers()
    }

    /// Every controller that isn't this phone's own screens or Watch is dropped (a new key).
    public func dropRemotePeers(where drop: (HubPeer) -> Bool) {
        for p in peers where drop(p) { removePeer(p) }
    }

    /// What a controller learns when it connects. Other controllers and the Lab's findings go
    /// only to admin callers.
    public func hello(for peer: HubPeer) -> [String: Any] {
        let g = gimbalEnabled ? gimbal : nil
        var m = g?.state ?? ["conn": "disconnected", "device": NSNull(), "battery": NSNull(), "msg": ""]
        m["type"] = "hello"
        // The gimbal's protocol commands: owner only.
        m["catalog"] = peer.grant.scope == .admin ? ((g as? RawCommandDevice)?.labCatalog ?? [Any]()) : [Any]()
        m["addons"] = Dictionary(uniqueKeysWithValues: directory.accessories.map { ($0.manifest.id, $0.enabled) })
        m["att_max_hz"] = g?.attitudeMaxHz ?? 0
        m["flags"] = g?.statusFlags ?? NSNull()
        m["you"] = peer.id
        m["access"] = peer.grant.scope.name
        m["devices"] = devices.map(\.descriptorJSON)
        if peer.grant.scope == .admin {
            m["session"] = sessionName
            m["mapping"] = mapping
            m["hub"] = environment?.hubInfo() ?? ["kind": "iPhone"]
            m["peers"] = peers.map(\.publicJSON)
        } else {
            m["session"] = ""
            m["mapping"] = [String: Any]()
            m["hub"] = ["kind": "iPhone"]
            m["peers"] = [Any]()
        }
        return m
    }

    public func broadcast(_ msg: [String: Any]) {
        guard !peers.isEmpty else { return }
        let text = JSONText.encode(msg)
        for p in peers { p.deliver(text) }
    }

    public func send(_ msg: [String: Any], where include: (HubPeer) -> Bool) {
        let targets = peers.filter(include)
        guard !targets.isEmpty else { return }
        let text = JSONText.encode(msg)
        for p in targets { p.deliver(text) }
    }

    public func send(_ msg: [String: Any], to peer: HubPeer) {
        peer.deliver(JSONText.encode(msg))
    }

    /// Coalesced: many things touch the peer list in one turn of the run loop. Each controller
    /// gets the version it may see.
    public func broadcastPeers() {
        guard !peersDirty else { return }
        peersDirty = true
        Task { [weak self] in
            guard let self else { return }
            self.peersDirty = false
            let list = self.peers.map(\.publicJSON)
            self.send(["type": "peers", "peers": list, "hub": self.environment?.hubInfo() ?? [:]],
                      where: { $0.grant.scope == .admin })
            self.send(["type": "peers", "peers": [Any](), "hub": ["kind": "iPhone"]], where: { $0.grant.scope != .admin })
        }
    }

    /// Tell every page a frame just travelled a link, so the live map can animate it.
    public func pulse(_ kind: String, src: String? = nil, throttle: Double = 0, extra: [String: Any] = [:]) {
        let t = now
        if throttle > 0, t - (pulseAt[kind] ?? 0) < throttle { return }
        pulseAt[kind] = t
        var m: [String: Any] = ["type": "pulse", "kind": kind, "src": src ?? NSNull(), "t": t]
        m.merge(extra) { _, new in new }
        broadcast(m)
    }

    public func note(_ msg: String, level: String = "info") {
        broadcast(["type": "log", "level": level, "msg": msg, "t": now])
    }

    /// An error for one controller, at most every 2 s (a held stick asks 10 times a second).
    public func throttledError(_ text: String, to peer: HubPeer) {
        guard now - (lastErrorTo[peer.id] ?? 0) > 2 else { return }
        lastErrorTo[peer.id] = now
        send(["type": "log", "level": "error", "msg": text, "t": now], to: peer)
    }

    // MARK: - Messages from controllers

    public func receive(_ msg: [String: Any], from peer: HubPeer) async {
        do {
            try await dispatch(msg, from: peer)
        } catch let e as AccessDenied {
            throttledError(e.localizedDescription, to: peer)
        } catch let e as DeviceBusy {
            throttledError(e.localizedDescription, to: peer)
        } catch {
            note(error.localizedDescription, level: "error")
        }
    }

    /// The Lab's older gimbal operations, from before the generic `call`.
    private static let gimbalOps: Set<String> = ["connect", "disconnect", "cmd", "joy", "stop", "attitude"]

    private func dispatch(_ msg: [String: Any], from peer: HubPeer) async throws {
        let op = msg.str("op")
        guard !op.isEmpty else { return }
        try AccessPolicy.check(peer.grant, AccessPolicy.scope(forOp: op), op)
        if Self.gimbalOps.contains(op), !gimbalEnabled || gimbal == nil {
            send(["type": "log", "level": "error", "msg": "No gimbal add-on is on.", "t": now], to: peer)
            return
        }
        // The Lab's older gimbal messages are translated here, at the edge, into the
        // directory's calls: the same path (and motion lease) every other controller uses.
        let gimbalId = gimbal?.id ?? "gimbal"
        switch op {
        case "connect":
            directory.connectAccessory(gimbalId, by: peer)
        case "disconnect":
            await directory.disconnectAccessory(gimbalId)
        case "cmd":
            _ = try await call(device: gimbalId, control: msg.str("name"), args: msg["args"] as? [String: Any] ?? [:], peer: peer)
        case "joy":
            if let busy = directory.joystick(x: msg.int("x"), y: msg.int("y"), by: peer) {
                throttledError(busy.localizedDescription, to: peer)
            }
        case "stop":
            await directory.stopMotion(gimbalId, by: peer)
        case "call":
            // Generic: any control of any device. Answers the caller with a `result`.
            let rid = msg["id"] ?? NSNull()
            do {
                var result = try await call(device: msg.str("device"), control: msg.str("name"),
                                            args: msg["args"] as? [String: Any] ?? [:], peer: peer)
                if result.removeValue(forKey: HubImage.key) != nil { result["image_url"] = "/camera.jpg" }   // pages fetch it themselves
                send(["type": "result", "id": rid, "ok": true, "result": result], to: peer)
            } catch {
                var reply: [String: Any] = ["type": "result", "id": rid, "ok": false, "error": error.localizedDescription]
                if let busy = error as? DeviceBusy { reply.merge(busy.json) { a, _ in a } }
                send(reply, to: peer)
                throw error
            }
        case "label":
            saveLabel(msg)
        case "delete_label":
            deleteLabel(bucket: msg.str("bucket"), index: msg.int("index", -1))
        case "note":
            record(["type": "note", "t": now, "text": msg.str("text")])
        case "remote":
            try relayRemote(msg.str("action"), from: peer)
        case "attitude":
            gimbal?.setAttitudeSubscription(peer: peer, on: msg.bool("on", true), hz: msg.num("hz", 20))
        case "whoami":
            // The page knows itself better than its User-Agent does (an iPad reports "Mac").
            for key in ["kind", "browser", "screen"] {
                let v = String(msg.str(key).prefix(40))
                guard !v.isEmpty else { continue }
                switch key {
                case "kind": peer.kind = v
                case "browser": peer.browser = v
                default: peer.screen = v
                }
            }
            let name = String(msg.str("name").prefix(40))
            if !name.isEmpty { peer.name = name }
            broadcastPeers()
        case "ping":
            if msg.has("rtt") {
                peer.rtt = (msg.num("rtt") * 10).rounded() / 10
                broadcastPeers()
            }
            send(["type": "pong", "t": msg["t"] ?? NSNull()], to: peer)
        default:
            break
        }
    }

    /// Any control of any device, checked against the caller's grant when it runs. Without a
    /// peer (the app itself) there is nothing to check.
    public func call(device id: String, control: String, args: [String: Any], peer: HubPeer?) async throws -> [String: Any] {
        if let peer {
            let spec = directory.device(id)?.controls.first { $0.name == control }
            try AccessPolicy.check(peer.grant, AccessPolicy.scope(for: spec), "\(id) \(control)")
        }
        return try await directory.call(device: id, control: control, args: args, peer: peer)
    }

    /// Count something a controller did without going through `call` (the watch drives the
    /// camera directly, so it also works while the hub is on a Mac).
    public func noteActivity(of peer: HubPeer, _ what: String) {
        peer.tx += 1
        peer.last = what
        peer.lastT = now
        record(["type": "activity", "t": now, "what": what, "src_label": peer.label])
        broadcastPeers()
    }

    /// Camera actions a page may ask for.
    public static let remoteActions = ["shutter", "zoom_in", "zoom_out", "next_lens"]

    private func relayRemote(_ action: String, from peer: HubPeer) throws {
        guard Self.remoteActions.contains(action) else { throw HubError("unknown remote action \(action)") }
        // Runs here, through the directory; the record below only tells the pages.
        _ = directory.cameraButton(action, by: peer)
        let phones = peers.filter { $0.browser == "Flow Lab app" }.count
        let rec: [String: Any] = ["type": "remote", "t": now, "action": action, "phones": phones,
                                  "src": peer.id, "src_label": peer.label]
        record(rec)
        broadcast(rec)
    }

    /// Everything, for an agent's first look or a status page.
    public func statusJSON(for grant: Grant? = nil) -> [String: Any] {
        var out: [String: Any] = [
            "hub": ["name": environment?.hostname ?? "", "serving": environment?.isServing ?? false, "port": environment?.port ?? 0,
                    "links": environment?.links() ?? []],
            "phone": environment?.phoneJSON() ?? [:],
            "devices": devices.map { d -> [String: Any] in
                var e: [String: Any] = ["id": d.id, "kind": d.kind, "title": d.title, "state": d.stateJSON()]
                if let owner = directory.motionOwnerJSON(d.id) { e["motion_owner"] = owner }
                return e
            },
            "controllers": peers.map { ["name": $0.label, "via": $0.transport.rawValue, "commands_sent": $0.tx] },
            // What the rig does by itself: button bindings and automations.
            "rules": directory.rulesJSON,
            "rules_paused": directory.rulesPaused,
        ]
        if let grant { out["you"] = ["access": grant.scope.name] }
        return out
    }

    // MARK: - Session log and findings

    private func openStorage() {
        guard let dataDir else { return }
        let fm = FileManager.default
        let sessions = dataDir.appendingPathComponent("sessions", isDirectory: true)
        try? fm.createDirectory(at: sessions, withIntermediateDirectories: true)
        // Keep the 30 newest logs.
        if let old = try? fm.contentsOfDirectory(at: sessions, includingPropertiesForKeys: nil)
            .filter({ $0.pathExtension == "jsonl" }).sorted(by: { $0.lastPathComponent > $1.lastPathComponent }) {
            for url in old.dropFirst(29) { try? fm.removeItem(at: url) }
        }
        let url = sessions.appendingPathComponent(sessionName)
        fm.createFile(atPath: url.path, contents: nil)
        sessionFile = try? FileHandle(forWritingTo: url)
        if let mappingURL, let data = try? Data(contentsOf: mappingURL),
           let saved = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            mapping = saved
        }
    }

    private var mappingURL: URL? { dataDir?.appendingPathComponent("mapping.json") }

    public func record(_ rec: [String: Any]) {
        guard let sessionFile else { return }
        try? sessionFile.write(contentsOf: Data((JSONText.encode(rec) + "\n").utf8))
    }

    private func saveMapping() {
        if let mappingURL, let data = try? JSONSerialization.data(withJSONObject: mapping, options: [.prettyPrinted]) {
            try? data.write(to: mappingURL, options: .atomic)
        }
        send(["type": "mapping", "data": mapping], where: { $0.grant.scope == .admin })
    }

    private func saveLabel(_ msg: [String: Any]) {
        var entry: [String: Any] = ["t": now]
        for key in ["ref", "ref_name", "ref_args", "effects", "magnitude", "notes", "physical", "frames"] {
            entry[key] = msg[key] ?? NSNull()
        }
        var rec = entry
        rec["type"] = "label"
        record(rec)
        let bucket = msg.bool("physical") || (msg["physical"] as? String).map({ !$0.isEmpty }) == true ? "buttons" : "observations"
        var list = mapping[bucket] as? [Any] ?? []
        list.append(entry)
        mapping[bucket] = list
        saveMapping()
    }

    private func deleteLabel(bucket: String, index: Int) {
        guard var list = mapping[bucket] as? [Any], list.indices.contains(index) else { return }
        list.remove(at: index)
        mapping[bucket] = list
        record(["type": "label_deleted", "t": now, "bucket": bucket, "index": index])
        saveMapping()
    }
}

// MARK: - What the device directory tells the hub; the hub as connectors see it

extension CameraHub: HubObserver {
    public var callers: [any DeviceCaller] { peers }

    public func send(_ msg: [String: Any], toCallersWhere include: (any DeviceCaller) -> Bool) {
        send(msg, where: { include($0) })
    }

    public func noteCall(device id: String, control: String, args: [String: Any], peer: (any DeviceCaller)?) {
        // Accessories that count their own frames (some gimbals) aren't counted twice.
        if let peer, !(directory.accessories.contains { $0.id == id && $0.countsOwnCommands }) {
            peer.countCommand("\(id) \(control)", at: now)
            broadcastPeers()
        }
        record(["type": "call", "t": now, "device": id, "name": control, "args": args, "src_label": peer?.label ?? NSNull()])
    }

    public func deviceStateChanged(_ device: HubDevice) {
        broadcast(["type": "device", "id": device.id, "state": device.stateJSON()])
    }

    /// The directory switched an accessory on or off: every controller gets a fresh hello.
    public func devicesChanged(addon on: Bool) {
        var rec: [String: Any] = ["type": "addon", "t": now]
        for a in directory.accessories { rec[a.manifest.id] = a.enabled }
        record(rec)
        for p in peers { send(hello(for: p), to: p) }
    }

    public func deviceEvent(_ event: DeviceEvent) {
        record(["type": "event", "t": event.t, "device": event.device, "name": event.name, "details": event.details])
        events.append(event)
    }
}
