import CameraHub
import Foundation
import Network

/// The hub's front door: a small HTTP/1.1 + WebSocket server on the phone (Network.framework,
/// no dependencies). It decides who is calling (a signed-in app or a named token: there is no
/// shared key) and hands the request to CameraHub: `/mcp` for agents, `/api/status`, the
/// camera's pictures, and OAuth sign-in. It serves no web pages: the Studio website is hosted
/// elsewhere and reaches the phone over WebRTC.
///
/// Everything runs on the main queue, like the rest of the hub: the traffic is a few small
/// JSON messages a second, so simplicity wins over throughput.
@MainActor
final class HubServer {
    /// (serving, port, message for the UI)
    var onState: ((Bool, UInt16?, String?) -> Void)?

    fileprivate unowned let hub: LabHub
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: HubConnection] = [:]
    private var port = LabHub.defaultPort
    private var retryPortsLeft = 9
    fileprivate var liveStreams = 0
    private var housekeeping: Task<Void, Never>?

    // Limits that keep one misbehaving client from taking the hub down.
    static let maxConnections = 64
    static let maxPerAddress = 16
    /// A connection with no request in progress closes after this long.
    var idleTimeout: TimeInterval = 30
    /// Sign-in failures from one address in `failureWindow` before it is refused for a while.
    static let maxFailures = 20
    static let failureWindow: TimeInterval = 60
    private var failures: [String: [Date]] = [:]

    init(hub: LabHub) {
        self.hub = hub
    }

    func start() {
        if let listener, listener.state == .ready || listener.state == .setup { return }
        listener?.cancel()
        listener = nil
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            guard let p = NWEndpoint.Port(rawValue: port) else { return }
            let l = try NWListener(using: params, on: p)
            // Advertising also makes iOS ask for Local Network access, which incoming
            // connections from the Wi-Fi need.
            l.service = NWListener.Service(name: "CameraMCP", type: "_flowlab._tcp")
            l.stateUpdateHandler = { [weak self] state in
                MainActor.assumeIsolated { self?.listenerChanged(state) }
            }
            l.newConnectionHandler = { [weak self] conn in
                MainActor.assumeIsolated { self?.accept(conn) }
            }
            listener = l
            l.start(queue: .main)
        } catch {
            onState?(false, nil, "Couldn't start the hub server: \(error.localizedDescription)")
        }
    }

    func stop() {
        housekeeping?.cancel()
        housekeeping = nil
        listener?.cancel()
        listener = nil
        for c in connections.values { c.close() }
        connections.removeAll()
    }

    /// After everyone is signed out: every connection must authenticate again (none of them is
    /// this phone's own screens, which never use the listener).
    func dropRemoteControllers() {
        for c in connections.values { c.close() }
    }

    private func listenerChanged(_ state: NWListener.State) {
        switch state {
        case .ready:
            retryPortsLeft = 9
            onState?(true, listener?.port?.rawValue ?? port, nil)
        case .failed(let error):
            listener?.cancel()
            listener = nil
            if case .posix(let code) = error, code == .EADDRINUSE, retryPortsLeft > 0 {
                retryPortsLeft -= 1
                port += 1
                start()
            } else {
                onState?(false, nil, "The hub server stopped: \(error.localizedDescription)")
            }
        case .waiting(let error):
            onState?(false, nil, "Waiting for the network: \(error.localizedDescription)")
        case .cancelled:
            onState?(false, nil, nil)
        default:
            break
        }
    }

    /// A connection that came through the relay, already decrypted by RelayLink's TLS listener.
    /// It arrives over loopback but is remote: it must sign in like any other.
    func adoptRelayed(_ conn: NWConnection) {
        admit(HubConnection(conn, server: self, relayed: true))
    }

    private func accept(_ conn: NWConnection) {
        admit(HubConnection(conn, server: self))
    }

    /// Too many connections in all, or from one address (the relay counts as many): refused.
    private func admit(_ c: HubConnection) {
        let fromHere = c.isRelayed ? 0 : connections.values.filter { $0.remoteIP == c.remoteIP }.count
        guard connections.count < Self.maxConnections, fromHere < Self.maxPerAddress else {
            c.refuse()
            return
        }
        connections[ObjectIdentifier(c)] = c
        c.start()
        if housekeeping == nil {
            housekeeping = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(min(10, max(0.2, (self?.idleTimeout ?? 30) / 3))))
                    self?.closeIdle()
                }
            }
        }
    }

    private func closeIdle() {
        let now = Date()
        for c in connections.values where c.isIdle && now.timeIntervalSince(c.lastActivity) > idleTimeout { c.close() }
        failures = failures.compactMapValues { list in
            let recent = list.filter { now.timeIntervalSince($0) < Self.failureWindow }
            return recent.isEmpty ? nil : recent
        }
    }

    fileprivate func closed(_ c: HubConnection) {
        connections[ObjectIdentifier(c)] = nil
    }

    // MARK: - Routing

    /// Who is asking, as a grant, or nil when they proved nothing. Only a bearer token counts:
    /// an app's OAuth token (control) or a named token made in the app (the access it was given).
    /// Being on this phone (loopback) proves nothing: any app or web page here could be asking.
    func grant(for req: HTTPRequest, relayed: Bool) -> Grant? { signIn(req, relayed: relayed)?.grant }

    /// The grant and the name it was given ("Claude", "device-check").
    func signIn(_ req: HTTPRequest, relayed: Bool) -> (grant: Grant, name: String)? {
        guard let bearer = Self.bearer(req), let g = hub.oauth.authenticate(bearer) else { return nil }
        return (Grant(scope: g.access, credential: g.kind == .token ? .token : .oauth, relayed: relayed), g.clientName)
    }

    /// Cross-site requests are fine: there are no cookies or other ambient credentials, so a
    /// page can only act with a token it was given. A browser app on another site (someone's web
    /// app) is answered with CORS headers for its own origin.
    static func cors(_ req: HTTPRequest) -> [String: String] {
        guard let origin = req.headers["origin"], !origin.isEmpty else { return [:] }
        return ["Access-Control-Allow-Origin": origin, "Vary": "Origin",
                "Access-Control-Expose-Headers": "Mcp-Session-Id, WWW-Authenticate"]
    }

    private static func preflight(_ req: HTTPRequest) -> HTTPResponse {
        var h = cors(req)
        h["Access-Control-Allow-Methods"] = "GET, POST, PUT, DELETE, OPTIONS"
        h["Access-Control-Allow-Headers"] = "Authorization, Content-Type, Mcp-Session-Id, MCP-Protocol-Version"
        h["Access-Control-Max-Age"] = "600"
        return HTTPResponse(status: 204, headers: h)
    }

    /// An address that keeps failing to sign in is refused for a while (LAN only: the relay is
    /// one address for everyone on the internet).
    private func tooManyFailures(_ c: HubConnection) -> Bool {
        guard !c.isRelayed, let ip = c.remoteIP else { return false }
        return (failures[ip]?.count ?? 0) >= Self.maxFailures
    }

    private func failed(_ c: HubConnection) {
        guard !c.isRelayed, let ip = c.remoteIP else { return }
        failures[ip, default: []].append(Date())
    }

    /// One line per request in the session log: who, what, how it went.
    private func log(_ req: HTTPRequest, _ c: HubConnection, _ status: Int, _ grant: Grant?) {
        guard req.path != "/api/v1/health" else { return }
        hub.record(["type": "http", "t": Date().timeIntervalSince1970, "method": req.method, "path": req.path,
                    "status": status, "access": grant?.scope.name ?? NSNull(),
                    "via": c.isRelayed ? "relay" : (c.remoteIP ?? "unknown")])
    }

    private static func bearer(_ req: HTTPRequest) -> String? {
        guard let auth = req.headers["authorization"], auth.lowercased().hasPrefix("bearer ") else { return nil }
        return String(auth.dropFirst(7)).trimmingCharacters(in: .whitespaces)
    }

    /// The address the client used to reach us, for OAuth metadata: https through the relay
    /// (TLS ended in RelayLink), plain http on the Wi-Fi.
    private func base(_ req: HTTPRequest, _ c: HubConnection) -> String {
        let host = req.headers["host"].flatMap { $0.isEmpty ? nil : $0 } ?? hub.relay.host ?? "localhost"
        return (c.isRelayed ? "https://" : "http://") + host
    }

    private static func same(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        return zip(x, y).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    /// Answers one HTTP request.
    fileprivate func respond(to req: HTTPRequest, from c: HubConnection) async -> HTTPResponse {
        var r = await route(req, from: c)
        r.headers.merge(Self.cors(req)) { mine, _ in mine }
        return r
    }

    private func route(_ req: HTTPRequest, from c: HubConnection) async -> HTTPResponse {
        if req.method == "OPTIONS" { return Self.preflight(req) }
        if HubOAuth.isOAuthPath(req.path) {
            return hub.oauth.handle(req, base: base(req, c))
        }
        if req.path == "/api/v1/health" {
            return .json(["ok": true, "app": "CameraMCP", "api": 1, "serving": hub.isServing,
                          "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"])
        }
        guard !tooManyFailures(c) else {
            log(req, c, 429, nil)
            return .text(429, "Too many failed sign-ins from this address. Wait a minute.\n")
        }
        guard let (grant, name) = signIn(req, relayed: c.isRelayed) else {
            failed(c)
            log(req, c, 401, nil)
            // 401 + where to sign in: how Claude's connectors (and other MCP clients) find HubOAuth.
            var r = HTTPResponse.text(401, "Sign in required: connect from an app and tap Allow on the iPhone, "
                                          + "or send Authorization: Bearer <token> (Hub → Create token in CameraMCP).\n")
            r.headers["WWW-Authenticate"] = HubOAuth.challenge(base: base(req, c), invalidToken: Self.bearer(req) != nil)
            return r
        }
        let response: HTTPResponse
        switch req.path {
        case "/mcp":
            response = await hub.mcp.handle(req, grant: grant, ip: c.remoteIP, local: c.isLocal)
        case "/api/status":   // the old address of /api/v1/status
            response = .json(hub.statusJSON(for: grant))
        case "/camera.jpg", "/api/v1/camera.jpg":
            response = await snapshot(req)
        case "/camera.mjpg", "/api/v1/camera.mjpg":
            response = liveView(req)
        case let p where p.hasPrefix(HTTPAPI.prefix):
            response = await hub.core.api.handle(req, grant: grant, caller: name)
        default:
            response = .text(404, "Not found. This phone serves /mcp and /api/v1 (see /api/v1/devices); the Studio is a website.\n")
        }
        log(req, c, response.status, grant)
        return response
    }

    /// One frame of what the camera sees right now.
    private func snapshot(_ req: HTTPRequest) async -> HTTPResponse {
        guard let tap = hub.frames, let shot = await tap.jpeg(maxWidth: Int(req.query["w"] ?? "") ?? 1280) else {
            return .text(503, "No live picture. Open the camera screen in CameraMCP (and turn on Live view in its settings).\n")
        }
        return HTTPResponse(status: 200, headers: ["Content-Type": "image/jpeg", "Cache-Control": "no-store"], body: shot.data)
    }

    /// A live view: JPEG frames in one never-ending response (on the Wi-Fi; from anywhere, the
    /// Studio website uses WebRTC).
    private func liveView(_ req: HTTPRequest) -> HTTPResponse {
        guard let tap = hub.frames else { return .text(503, "No live picture.\n") }
        guard liveStreams < 4 else { return .text(503, "Too many live views are open.\n") }
        let width = max(160, min(1920, Int(req.query["w"] ?? "") ?? 640))
        let fps = max(1, min(30, Double(req.query["fps"] ?? "") ?? 10))
        var response = HTTPResponse(status: 200, headers: ["Content-Type": "multipart/x-mixed-replace; boundary=flowlabframe",
                                                           "Cache-Control": "no-store"])
        response.stream = { [weak self] conn in
            self?.liveStreams += 1
            defer { self?.liveStreams -= 1 }
            var idle = 0.0
            while !conn.isClosed, idle < 60 {
                let start = ProcessInfo.processInfo.systemUptime
                if let shot = await tap.jpeg(maxWidth: width, quality: 0.6) {
                    idle = 0
                    var part = Data("--flowlabframe\r\nContent-Type: image/jpeg\r\nContent-Length: \(shot.data.count)\r\n\r\n".utf8)
                    part.append(shot.data)
                    part.append(Data("\r\n".utf8))
                    guard await conn.writeAwait(part) else { return }   // waits for the network, so a slow link gets fewer frames
                    let rest = 1 / fps - (ProcessInfo.processInfo.systemUptime - start)
                    if rest > 0 { try? await Task.sleep(for: .seconds(rest)) }
                } else {
                    idle += 0.5   // camera paused (app in the background): wait for it to come back
                    try? await Task.sleep(for: .milliseconds(500))
                }
            }
        }
        return response
    }
}

// MARK: - One TCP connection: HTTP requests

@MainActor
final class HubConnection: HTTPStreamSink {
    private static let maxHeader = 64 * 1024
    private static let maxBody = 2 * 1024 * 1024

    private let conn: NWConnection
    private unowned let server: HubServer
    private var buffer = Data()
    private var busy = false          // an HTTP response is still being produced
    private var streaming = false     // the live view: never idle
    /// When it last received bytes or finished answering.
    private(set) var lastActivity = Date()
    /// Nothing in progress: may be closed after a while.
    var isIdle: Bool { !busy && !streaming }
    private var closed = false
    var isClosed: Bool { closed }
    let remoteIP: String?
    let isLocal: Bool
    /// Came through the relay: TLS already ended in RelayLink, so the client used https.
    let isRelayed: Bool

    init(_ conn: NWConnection, server: HubServer, relayed: Bool = false) {
        self.conn = conn
        self.server = server
        isRelayed = relayed
        if relayed {
            remoteIP = "relay"
            isLocal = false
            return
        }
        var ip: String?
        if case .hostPort(let host, _) = conn.endpoint {
            var s = "\(host)"
            if let pct = s.firstIndex(of: "%") { s = String(s[..<pct]) }     // "fe80::1%en0"
            if s.hasPrefix("::ffff:") { s = String(s.dropFirst(7)) }         // IPv4 over an IPv6 socket
            ip = s
        }
        remoteIP = ip
        isLocal = HubNetwork.isLoopback(ip)
    }

    func start() {
        conn.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                switch state {
                case .failed, .cancelled: self?.finish()
                default: break
                }
            }
        }
        conn.start(queue: .main)
        receive()
    }

    /// Over the limits: answer 503 at once and close, without reading anything.
    func refuse() {
        conn.stateUpdateHandler = nil
        conn.start(queue: .main)
        conn.send(content: HTTPResponse.text(503, "Too many connections.\n").serialized(keepAlive: false),
                  completion: .contentProcessed { [conn] _ in conn.cancel() })
    }

    func close() {
        guard !closed else { return }
        conn.cancel()
        finish()
    }

    private func finish() {
        guard !closed else { return }
        closed = true
        server.closed(self)
    }

    private func receive() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            MainActor.assumeIsolated {
                guard let self, !self.closed else { return }
                if let data, !data.isEmpty {
                    self.lastActivity = Date()
                    self.buffer.append(data)
                    self.processHTTP()
                }
                if isComplete || error != nil {
                    self.close()
                } else {
                    self.receive()
                }
            }
        }
    }

    private func write(_ data: Data, thenClose: Bool = false) {
        conn.send(content: data, completion: .contentProcessed { [weak self] error in
            MainActor.assumeIsolated {
                if thenClose || error != nil { self?.close() }
            }
        })
    }

    /// Write and wait until the bytes have left for the network. False if the connection died.
    func writeAwait(_ data: Data) async -> Bool {
        guard !closed else { return false }
        return await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            conn.send(content: data, completion: .contentProcessed { [weak self] error in
                MainActor.assumeIsolated {
                    if error != nil { self?.close() }
                    cont.resume(returning: error == nil)
                }
            })
        }
    }

    // MARK: HTTP

    private func processHTTP() {
        guard !busy, !closed else { return }
        guard let headEnd = buffer.range(of: Data("\r\n\r\n".utf8)) else {
            if buffer.count > Self.maxHeader { write(HTTPResponse.text(431, "Header too large.\n").serialized(keepAlive: false), thenClose: true) }
            return
        }
        let head = String(decoding: buffer[buffer.startIndex..<headEnd.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: true)
        guard requestLine.count >= 2 else {
            write(HTTPResponse.text(400, "Bad request.\n").serialized(keepAlive: false), thenClose: true)
            return
        }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "") ?? 0
        guard length <= Self.maxBody else {
            write(HTTPResponse.text(413, "Body too large.\n").serialized(keepAlive: false), thenClose: true)
            return
        }
        let bodyStart = headEnd.upperBound
        guard buffer.endIndex - bodyStart >= length else { return }   // wait for the rest of the body
        let body = Data(buffer[bodyStart..<(bodyStart + length)])
        buffer = Data(buffer[(bodyStart + length)...])

        let target = String(requestLine[1])
        let parts = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        var query: [String: String] = [:]
        if parts.count > 1 {
            for pair in parts[1].split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                let key = String(kv[0]).removingPercentEncoding ?? String(kv[0])
                query[key] = kv.count > 1 ? (String(kv[1]).removingPercentEncoding ?? String(kv[1])) : ""
            }
        }
        let req = HTTPRequest(method: String(requestLine[0]).uppercased(), path: String(parts.first ?? "/"),
                              query: query, headers: headers, body: body)

        let keepAlive = headers["connection"]?.lowercased() != "close"
        busy = true
        Task { [weak self] in
            guard let self else { return }
            let response = await self.server.respond(to: req, from: self)
            guard !self.closed else { return }
            if let stream = response.stream {
                self.streaming = true
                guard await self.writeAwait(response.serialized(keepAlive: false)) else { return }
                await stream(self)
                self.close()
                return
            }
            self.busy = false
            self.lastActivity = Date()
            self.write(response.serialized(keepAlive: keepAlive), thenClose: !keepAlive)
            if keepAlive { self.processHTTP() }   // a pipelined request may already be waiting
        }
    }
}
