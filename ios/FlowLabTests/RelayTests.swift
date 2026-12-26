import CameraHub
import Network
import Security
import XCTest
@testable import FlowLab

/// The phone half of the relay, for real: keychain identity, certificate request, the loopback
/// TLS listener and the hub's own HTTP + MCP server, against the Go relay running on the Mac
/// with a private test CA (tools/relay_test.sh). The test plays the agent, checking the
/// certificate the way Claude would.
@MainActor
final class RelayTests: XCTestCase {
    func testPlaceholderHostCannotStartRelayOrPair() {
        let key = "relay.test.placeholder"
        UserDefaults.standard.set(true, forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let config = RelayConfig(base: URL(string: "wss://studio.invalid")!, domain: "studio.invalid")
        let relay = RelayLink(config: config, enabledKey: key) { _ in XCTFail("Unexpected relay connection") }
        relay.setEnabled(true)
        XCTAssertFalse(relay.enabled)
        XCTAssertEqual(relay.status, .off)
        let code = Data(repeating: 0, count: 32).base64EncodedString()
        XCTAssertNil(BrowserInvite("flowlab:1:cameramcp.example.invalid:\(code)"))
        XCTAssertNotNil(BrowserInvite("flowlab:1:192.168.1.2:\(code)"))
    }

    func testIDMatchesTheServer() {
        // Same vector as TestRelayIDVector in signal/relay_test.go.
        XCTAssertEqual(RelayIdentity.id(forSecret: RelayIdentity.base64url(Data(count: 32))), "amxp6khanvgeui5g")
    }

    func testAgentReachesTheHubThroughTheRelay() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let base = env["RELAY_BASE"].flatMap(URL.init(string:)), let tlsPort = env["RELAY_TLS_PORT"].flatMap(UInt16.init),
              let caData = env["RELAY_CA"].flatMap({ Data(base64Encoded: $0) }),
              let ca = SecCertificateCreateWithData(nil, caData as CFData) else {
            throw XCTSkip("Run tools/relay_test.sh, which starts the dev relay.")
        }
        let identity = RelayIdentity(namespace: "com.example.cameramcp.relay.test")
        identity.reset()
        defer { identity.reset() }

        let hub = LabHub()
        let server = HubServer(hub: hub)
        let config = RelayConfig(base: base, domain: "cameramcp.test")
        var link: RelayLink? = RelayLink(config: config, identity: identity, enabledKey: "relay.test.enabled") { server.adoptRelayed($0) }
        link?.setEnabled(true)
        try await waitFor("online with a certificate") { link?.status == .online }
        let host = try XCTUnwrap(link?.host)
        XCTAssertTrue(host.hasSuffix(".cameramcp.test"))
        let url = try XCTUnwrap(link?.connectorURL)
        XCTAssertTrue(url.hasPrefix("https://\(host):"), url)

        // MCP clients discover the phone's sign-in endpoint through the relay.
        let refused = try await agent(host: host, port: tlsPort, ca: ca, request: "GET /mcp HTTP/1.1\r\nHost: \(host)\r\nConnection: close\r\n\r\n")
        let challenge = "WWW-Authenticate: " + HubOAuth.challenge(base: "https://\(host)", invalidToken: false)
        XCTAssertTrue(refused.hasPrefix("HTTP/1.1 401"), refused)
        XCTAssertTrue(refused.contains(challenge), refused)

        let body = #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"relay-test"}}}"#

        // Signed in: a real MCP handshake.
        let token = hub.oauth.issueForTesting(clientName: "relay-test")
        defer { hub.oauth.revokeAll() }
        let initialize = try await agent(host: host, port: tlsPort, ca: ca, request:
            "POST /mcp HTTP/1.1\r\nHost: \(host)\r\nAuthorization: Bearer \(token)\r\nContent-Type: application/json\r\n"
            + "Accept: application/json, text/event-stream\r\n"
            + "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)")
        XCTAssertTrue(initialize.hasPrefix("HTTP/1.1 200"), initialize)
        XCTAssertTrue(initialize.contains(#""name":"cameramcp""#), initialize)

        // A client that doesn't trust the issuer refuses the phone: the relay can't swap in its own.
        let stranger = SecCertificateCreateWithData(nil, try XCTUnwrap(RelayIdentity.certificates(fromPEM: Self.unrelatedCA).first) as CFData)!
        do {
            _ = try await agent(host: host, port: tlsPort, ca: stranger, request: "GET / HTTP/1.1\r\n\r\n")
            XCTFail("an untrusted certificate was accepted")
        } catch {}

        // Coming back (app relaunched): same name, online without asking for a new certificate.
        link?.stop()
        link = nil
        let again = RelayLink(config: config, identity: identity, enabledKey: "relay.test.enabled") { server.adoptRelayed($0) }
        again.start()
        try await waitFor("online again") { again.status == .online && again.host == host }
        let second = try await agent(host: host, port: tlsPort, ca: ca, request: "GET /mcp HTTP/1.1\r\nHost: \(host)\r\nConnection: close\r\n\r\n")
        XCTAssertTrue(second.hasPrefix("HTTP/1.1 401"), second)
        XCTAssertTrue(second.contains(challenge), second)
        again.setEnabled(false)
        server.stop()
    }

    // MARK: Helpers

    private func waitFor(_ what: String, timeout: Double = 30, _ condition: () -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > end { XCTFail("timed out waiting: \(what)"); throw CancellationError() }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Connect to the relay as an agent would: TLS with the phone's name, trusting only `ca`.
    private func agent(host: String, port: UInt16, ca: SecCertificate, request: String) async throws -> String {
        let tls = NWProtocolTLS.Options()
        let sp = tls.securityProtocolOptions
        sec_protocol_options_set_tls_server_name(sp, host)
        sec_protocol_options_add_tls_application_protocol(sp, "http/1.1")
        sec_protocol_options_set_verify_block(sp, { _, trust, complete in
            let t = sec_trust_copy_ref(trust).takeRetainedValue()
            SecTrustSetPolicies(t, SecPolicyCreateSSL(true, host as CFString))
            SecTrustSetAnchorCertificates(t, [ca] as CFArray)
            SecTrustSetAnchorCertificatesOnly(t, true)
            complete(SecTrustEvaluateWithError(t, nil))
        }, .main)
        let conn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: NWParameters(tls: tls))
        defer { conn.cancel() }
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<String, Error>) in
            var done = false
            func finish(_ r: Result<String, Error>) { if !done { done = true; cont.resume(with: r) } }
            var received = Data()
            func read() {
                conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
                    if let data { received.append(data) }
                    if isComplete || error != nil {
                        received.isEmpty ? finish(.failure(error ?? URLError(.zeroByteResource))) : finish(.success(String(decoding: received, as: UTF8.self)))
                    } else { read() }
                }
            }
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    conn.send(content: Data(request.utf8), completion: .contentProcessed { _ in read() })
                case .failed(let e), .waiting(let e): finish(.failure(e))
                default: break
                }
            }
            conn.start(queue: .main)
            DispatchQueue.main.asyncAfter(deadline: .now() + 15) { finish(.failure(URLError(.timedOut))) }
        }
    }

    /// Any CA that didn't issue the phone's certificate (a throwaway self-signed one).
    private static let unrelatedCA = """
    -----BEGIN CERTIFICATE-----
    MIIBazCCARKgAwIBAgIUA+rRBEjj9dQlA9bpFu7isQRJxC0wCgYIKoZIzj0EAwIw
    HDEaMBgGA1UEAwwRVW5yZWxhdGVkIHRlc3QgQ0EwHhcNMjYxMjEyMDI0OTU0WhcN
    MzYxMjA5MDI0OTU0WjAcMRowGAYDVQQDDBFVbnJlbGF0ZWQgdGVzdCBDQTBZMBMG
    ByqGSM49AgEGCCqGSM49AwEHA0IABKL35/T98451ZqvBTeaqQ5gV5We+nenJOMaW
    PLg9r4ZpjVcqku8Sr+AGEmH6JoszJvSY+UFAHjEAsSUlIqYrcmejMjAwMB0GA1Ud
    DgQWBBQKmGCpogoLRVAnhZCZUazRoOZzsDAPBgNVHRMBAf8EBTADAQH/MAoGCCqG
    SM49BAMCA0cAMEQCIBSwDsWPE53SAYU+DEwAP0UehCSYlEki/tYe6ye0rIcnAiBt
    9gns7e/nTYKmnGm0pvxXfFpTqH8hzM4jGWaYQhUCzw==
    -----END CERTIFICATE-----
    """
}
