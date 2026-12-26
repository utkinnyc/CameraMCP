import Foundation
import Network
import Observation
import DeviceContracts

/// Where the relay is. Production is the hosted studio; tests point at a local server.
struct RelayConfig {
    var base: URL       // ws(s)://host — the phone's sockets go to <base>/relay and <base>/relay/stream
    var domain: String  // phones are <id>.<domain>

    var isConfigured: Bool { !domain.lowercased().hasSuffix(".invalid") }

    static let production = RelayConfig(base: URL(string: "wss://cameramcp.example.invalid")!, domain: "cameramcp.example.invalid")
}

/// Makes the hub reachable from anywhere through the relay, without the relay reading anything.
///
///     agent ──TLS──▶ relay ──WebSocket (opened by us)──▶ RelayStream ──loopback──▶ TLS listener ──▶ hub
///
/// The relay only copies ciphertext. TLS ends here, in `listener`, with a certificate whose key
/// never leaves the phone (`RelayIdentity`); decrypted connections are handed to `accept`
/// (the hub server, which still asks for the hub key like any other remote client).
@MainActor
@Observable
final class RelayLink {
    enum Status: Equatable {
        case off, connecting, certifying, online
        case failed(String)
    }

    private(set) var status: Status = .off
    /// "<id>.<domain>" once the relay has said hello.
    private(set) var host: String?
    private(set) var port = 443  // the relay says which in its "ready" message
    private(set) var enabled: Bool

    @ObservationIgnored let config: RelayConfig
    @ObservationIgnored let identity: RelayIdentity
    @ObservationIgnored private let accept: (NWConnection) -> Void
    @ObservationIgnored private let enabledKey: String
    @ObservationIgnored private var control: URLSessionWebSocketTask?
    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private var listenerPort: NWEndpoint.Port?
    @ObservationIgnored private var streams: [ObjectIdentifier: RelayStream] = [:]
    @ObservationIgnored private var retry: Task<Void, Never>?
    @ObservationIgnored private var backoff: Double = 1
    @ObservationIgnored private var running = false
    @ObservationIgnored private var requestedCertificate = false

    /// Renew when less than this is left; Let's Encrypt certificates last 90 days.
    private static let renewWithin: TimeInterval = 30 * 24 * 3600

    init(config: RelayConfig = .production, identity: RelayIdentity = RelayIdentity(),
         enabledKey: String = "relay.enabled", accept: @escaping (NWConnection) -> Void) {
        self.config = config
        self.identity = identity
        self.accept = accept
        self.enabledKey = enabledKey
        enabled = config.isConfigured && UserDefaults.standard.bool(forKey: enabledKey)
    }

    /// The plain MCP address, without the key: what a Claude connector is given. It signs in
    /// through HubOAuth (the person taps Allow on the phone).
    var connectorURL: String? {
        guard let host, status == .online else { return nil }
        return "https://\(host)\(port == 443 ? "" : ":\(port)")/mcp"
    }

    func setEnabled(_ on: Bool) {
        guard config.isConfigured else { return }
        enabled = on
        UserDefaults.standard.set(on, forKey: enabledKey)
        on ? start() : stop()
    }

    /// Start if the user turned the relay on. Safe to call again (e.g. back from background).
    func start() {
        guard enabled else { return }
        running = true
        if control == nil { connect() }
        if listener == nil || listenerPort == nil { startListener() }
    }

    func stop() {
        running = false
        retry?.cancel()
        retry = nil
        teardown()
        listener?.cancel()
        listener = nil
        listenerPort = nil
        status = .off
    }

    // MARK: Control socket

    private func connect() {
        guard running else { return }
        let secret: String
        do { secret = try identity.secret() } catch { fail(error.localizedDescription); return }
        status = identity.identity() == nil ? .connecting : status == .online ? .online : .connecting
        let ws = URLSession.shared.webSocketTask(with: config.base.appending(path: "relay"))
        control = ws
        ws.resume()
        ws.send(.string(JSONText.encode(["secret": secret]))) { _ in }
        receive(ws)
    }

    private func receive(_ ws: URLSessionWebSocketTask) {
        ws.receive { [weak self] result in
            Task { @MainActor in
                guard let self, self.control === ws else { return }
                switch result {
                case .success(.string(let text)):
                    if let m = JSONText.object(text) { self.handle(m) }
                    self.receive(ws)
                case .success:
                    self.receive(ws)
                case .failure:
                    self.lost()
                }
            }
        }
    }

    private func handle(_ m: [String: Any]) {
        switch m.str("type") {
        case "ready":
            host = m.str("host")
            if let p = m["port"] as? Int { port = p }
            backoff = 1
            requestedCertificate = false
            if identity.identity() != nil { status = .online }
            renewIfNeeded()
        case "cert":
            if let chain = m["chain"] as? String, let t = m["not_after"] as? Double {
                do {
                    try identity.store(chainPEM: chain, notAfter: Date(timeIntervalSince1970: t))
                    restartListener()
                    status = .online
                } catch {
                    fail(error.localizedDescription)
                }
            } else if identity.identity() == nil {
                fail(m.str("error").isEmpty ? "The relay couldn't issue a certificate." : m.str("error"))
            }
        case "open":
            openStream(m.str("stream"))
        default:
            break
        }
    }

    private func renewIfNeeded() {
        guard let host, !requestedCertificate else { return }
        let fresh = identity.identity() != nil && (identity.notAfter?.timeIntervalSinceNow ?? 0) > Self.renewWithin
        guard !fresh else { return }
        do {
            let csr = try identity.certificateRequest(host: host)
            requestedCertificate = true
            if identity.identity() == nil { status = .certifying }
            control?.send(.string(JSONText.encode(["type": "cert", "csr": csr.base64EncodedString()]))) { _ in }
        } catch {
            fail(error.localizedDescription)
        }
    }

    private func lost() {
        teardown()
        guard running else { return }
        if case .failed = status {} else { status = .connecting }
        scheduleRetry()
    }

    private func fail(_ message: String) {
        status = .failed(message)
        teardown()
        if running { scheduleRetry(after: 300) }
    }

    private func scheduleRetry(after delay: Double? = nil) {
        retry?.cancel()
        let wait = delay ?? backoff
        backoff = min(backoff * 2, 60)
        retry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled, let self, self.running, self.control == nil else { return }
            self.connect()
        }
    }

    private func teardown() {
        control?.cancel(with: .goingAway, reason: nil)
        control = nil
        for s in streams.values { s.close() }
        streams.removeAll()
    }

    // MARK: TLS listener (loopback only)

    private func restartListener() {
        listener?.cancel()
        listener = nil
        listenerPort = nil
        startListener()
    }

    private func startListener() {
        guard let (secIdentity, intermediates) = identity.identity(),
              let tlsIdentity = sec_identity_create_with_certificates(secIdentity, intermediates as CFArray) else { return }
        let tls = NWProtocolTLS.Options()
        let sp = tls.securityProtocolOptions
        sec_protocol_options_set_local_identity(sp, tlsIdentity)
        sec_protocol_options_set_min_tls_protocol_version(sp, .TLSv12)
        sec_protocol_options_add_tls_application_protocol(sp, "http/1.1")   // the hub speaks HTTP/1.1
        let params = NWParameters(tls: tls)
        params.requiredInterfaceType = .loopback
        params.allowLocalEndpointReuse = true
        guard let l = try? NWListener(using: params) else { return }
        l.stateUpdateHandler = { [weak self, weak l] state in
            MainActor.assumeIsolated {
                guard let self, let l, self.listener === l else { return }
                switch state {
                case .ready: self.listenerPort = l.port
                case .failed, .cancelled:
                    self.listener = nil
                    self.listenerPort = nil
                default: break
                }
            }
        }
        l.newConnectionHandler = { [weak self] conn in
            MainActor.assumeIsolated { self?.accept(conn) }
        }
        listener = l
        l.start(queue: .main)
    }

    // MARK: Streams

    private func openStream(_ token: String) {
        guard !token.isEmpty, let port = listenerPort, let secret = try? identity.secret() else { return }
        let stream = RelayStream(url: config.base.appending(path: "relay/stream"), secret: secret, token: token, localPort: port)
        let key = ObjectIdentifier(stream)
        streams[key] = stream
        stream.onClose = { [weak self] in self?.streams[key] = nil }
        stream.start()
    }
}

/// One agent connection: the relay's data socket on one side, the loopback TLS listener on the
/// other. Bytes are copied as they are (still encrypted); each side waits for the other's write
/// to finish before reading more, so a slow side slows the fast one down.
@MainActor
final class RelayStream {
    var onClose: (() -> Void)?
    private let ws: URLSessionWebSocketTask
    private let local: NWConnection
    private let hello: String
    private var closed = false

    init(url: URL, secret: String, token: String, localPort: NWEndpoint.Port) {
        ws = URLSession.shared.webSocketTask(with: url)
        ws.maximumMessageSize = 1 << 20
        local = NWConnection(host: "127.0.0.1", port: localPort, using: .tcp)
        hello = JSONText.encode(["secret": secret, "stream": token])
    }

    func start() {
        ws.resume()
        ws.send(.string(hello)) { [weak self] error in
            Task { @MainActor in if error != nil { self?.close() } }
        }
        local.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                switch state {
                case .failed, .cancelled: self?.close()
                default: break
                }
            }
        }
        local.start(queue: .main)
        fromRelay()
        fromHub()
    }

    private func fromRelay() {
        ws.receive { [weak self] result in
            Task { @MainActor in
                guard let self, !self.closed else { return }
                guard case .success(let message) = result else { self.close(); return }
                guard case .data(let data) = message else { self.fromRelay(); return }
                self.local.send(content: data, completion: .contentProcessed { [weak self] error in
                    MainActor.assumeIsolated { error == nil ? self?.fromRelay() : self?.close() }
                })
            }
        }
    }

    private func fromHub() {
        local.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            MainActor.assumeIsolated {
                guard let self, !self.closed else { return }
                if let data, !data.isEmpty {
                    self.ws.send(.data(data)) { [weak self] error in
                        Task { @MainActor in
                            guard let self else { return }
                            if error != nil { self.close() } else if isComplete { self.close() } else { self.fromHub() }
                        }
                    }
                } else if isComplete || error != nil {
                    self.close()
                } else {
                    self.fromHub()
                }
            }
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        ws.cancel(with: .normalClosure, reason: nil)
        local.cancel()
        onClose?()
    }
}
