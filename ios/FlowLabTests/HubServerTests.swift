import CameraHub
import Network
import XCTest
@testable import FlowLab

/// HubServer on a real socket: what answers without signing in, what doesn't, and the limits
/// that keep one client from taking the hub down.
@MainActor
final class HubServerTests: XCTestCase {
    private var hub: LabHub!
    private var server: HubServer!
    private var port: UInt16 = 0

    override func setUp() async throws {
        hub = LabHub()
        hub.oauth.revokeAll()
        server = HubServer(hub: hub)
        var ready: UInt16?
        server.onState = { serving, p, _ in if serving { ready = p } }
        server.start()
        let end = Date().addingTimeInterval(5)
        while ready == nil, Date() < end { try await Task.sleep(for: .milliseconds(50)) }
        port = try XCTUnwrap(ready, "the server didn't start")
    }

    override func tearDown() async throws {
        server.stop()
        hub.oauth.revokeAll()
    }

    private func get(_ path: String, method: String = "GET", headers: [String: String] = [:]) async throws -> (Int, [String: String], Data) {
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        req.httpMethod = method
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let (data, response) = try await URLSession.shared.data(for: req)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        let h = Dictionary(uniqueKeysWithValues: http.allHeaderFields.compactMap { k, v in (k as? String).map { ($0.lowercased(), "\(v)") } })
        return (http.statusCode, h, data)
    }

    func testHealthNeedsNoSignInButEverythingElseDoes() async throws {
        let (health, _, body) = try await get("/api/v1/health")
        XCTAssertEqual(health, 200)
        XCTAssertTrue(String(decoding: body, as: UTF8.self).contains("\"ok\":true"))
        let (status, headers, _) = try await get("/api/v1/status")
        XCTAssertEqual(status, 401)
        XCTAssertTrue(headers["www-authenticate"]?.contains("resource_metadata") == true, "tells MCP clients where to sign in")
        let (page, _, _) = try await get("/")
        XCTAssertEqual(page, 401, "no pages, and nothing without signing in")
    }

    func testATokenOpensTheAPI() async throws {
        let token = hub.oauth.createToken(name: "test", access: .read)
        let (status, _, body) = try await get("/api/v1/devices", headers: ["Authorization": "Bearer \(token)"])
        XCTAssertEqual(status, 200)
        XCTAssertTrue(String(decoding: body, as: UTF8.self).contains("\"devices\""))
        let (old, _, _) = try await get("/index.html", headers: ["Authorization": "Bearer \(token)"])
        XCTAssertEqual(old, 404, "the phone serves no web pages")
    }

    func testOtherSitesGetAPreflightAnswer() async throws {
        let (status, headers, _) = try await get("/api/v1/devices", method: "OPTIONS",
                                                 headers: ["Origin": "https://someones-app.example",
                                                           "Access-Control-Request-Method": "POST"])
        XCTAssertEqual(status, 204)
        XCTAssertEqual(headers["access-control-allow-origin"], "https://someones-app.example")
        XCTAssertTrue(headers["access-control-allow-headers"]?.contains("Authorization") == true)
    }

    func testAnAddressThatKeepsFailingIsRefusedForAWhile() async throws {
        for _ in 0..<HubServer.maxFailures {
            let (s, _, _) = try await get("/api/v1/status", headers: ["Authorization": "Bearer cmcp_pt_guess"])
            XCTAssertEqual(s, 401)
        }
        let token = hub.oauth.createToken(name: "real", access: .read)
        let (blocked, _, _) = try await get("/api/v1/status", headers: ["Authorization": "Bearer \(token)"])
        XCTAssertEqual(blocked, 429, "even a good token waits once the address is blocked")
        let (health, _, _) = try await get("/api/v1/health")
        XCTAssertEqual(health, 200, "health still answers")
    }

    func testAnIdleConnectionIsClosed() async throws {
        server.idleTimeout = 0.3
        let conn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        let closed = expectation(description: "closed by the server")
        conn.stateUpdateHandler = { _ in }
        conn.start(queue: .main)
        conn.send(content: Data("GET /api/v1/hea".utf8), completion: .idempotent)   // half a request, then nothing
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1024) { _, _, isComplete, error in
            if isComplete || error != nil { closed.fulfill() }
        }
        await fulfillment(of: [closed], timeout: 5)
        conn.cancel()
    }
}
