import CameraHub
import DeviceContracts
import XCTest
@testable import FlowLab

/// Who gets in, as the app's listener decides it. There is no shared key: an app signed in with
/// Allow (OAuth), a named token made in the app, or a browser paired by QR scan. Each is listed
/// on its own and removed on its own.
@MainActor
final class HubAccessTests: XCTestCase {
    private var hub: LabHub!
    private var server: HubServer!

    override func setUp() async throws {
        hub = LabHub()
        hub.oauth.revokeAll()
        server = HubServer(hub: hub)
    }

    override func tearDown() async throws {
        hub.oauth.revokeAll()
    }

    private func request(_ path: String = "/mcp", query: [String: String] = [:], headers: [String: String] = [:]) -> HTTPRequest {
        HTTPRequest(method: "POST", path: path, query: query, headers: headers, body: Data())
    }

    private func bearer(_ token: String) -> HTTPRequest { request(headers: ["authorization": "Bearer \(token)"]) }

    // Being on the phone proves nothing, and the old key paths are gone.
    func testNothingIsLetInForFree() {
        XCTAssertNil(server.grant(for: request(), relayed: false))
        XCTAssertNil(server.grant(for: request(query: ["k": "anything"]), relayed: false))
        XCTAssertNil(server.grant(for: request(headers: ["cookie": "flowlab=anything"]), relayed: false))
        XCTAssertNil(server.grant(for: bearer("cmcp_pt_made_up"), relayed: false))
    }

    func testANamedTokenCarriesTheAccessItWasGiven() {
        let control = hub.oauth.createToken(name: "Claude Code", access: .control)
        let reader = hub.oauth.createToken(name: "dashboard", access: .read)
        let owner = hub.oauth.createToken(name: "device-check", access: .admin)
        XCTAssertEqual(server.grant(for: bearer(control), relayed: false), Grant(scope: .control, credential: .token))
        XCTAssertEqual(server.grant(for: bearer(reader), relayed: false)?.scope, .read)
        XCTAssertEqual(server.grant(for: bearer(owner), relayed: true), Grant(scope: .admin, credential: .token, relayed: true))
        XCTAssertTrue(control.hasPrefix("cmcp_pt_"))
        XCTAssertEqual(hub.oauth.grants.map(\.kind), [.token, .token, .token])
        XCTAssertEqual(hub.oauth.grants.first?.clientName, "Claude Code")
    }

    func testAnAllowedAppGetsControlFromAnywhere() {
        let token = hub.oauth.issueForTesting()
        let r = bearer(token)
        XCTAssertEqual(server.grant(for: r, relayed: true), Grant(scope: .control, credential: .oauth, relayed: true))
        XCTAssertEqual(server.grant(for: r, relayed: false)?.scope, .control, "OAuth never gives admin")
    }

    func testRemovingOneLeavesTheOthers() {
        let a = hub.oauth.createToken(name: "a", access: .control)
        let b = hub.oauth.createToken(name: "b", access: .control)
        hub.oauth.revoke(hub.oauth.grants.first { $0.clientName == "a" }!.id)
        XCTAssertNil(server.grant(for: bearer(a), relayed: false))
        XCTAssertNotNil(server.grant(for: bearer(b), relayed: false))
    }

    func testAPairedBrowserIsListedWhileConnected() {
        var revoked: [String] = []
        hub.oauth.onRevoke = { revoked.append($0.id) }
        let id = hub.oauth.addBrowser(name: "Paired browser", site: "cameramcp.example.invalid")
        XCTAssertEqual(hub.oauth.grants.first { $0.id == id }?.kind, .browser)
        XCTAssertEqual(hub.oauth.grants.first { $0.id == id }?.access, .control)
        hub.oauth.revoke(id)
        XCTAssertEqual(revoked, [id], "removing it tells the hub, which ends the link")
        let again = hub.oauth.addBrowser(name: "Paired browser", site: "x")
        hub.oauth.browserLeft(again)
        XCTAssertFalse(hub.oauth.grants.contains { $0.id == again }, "it leaves the list when its link ends")
    }

    // Someone else's web app may call the hub from its own site: there are no cookies, so a
    // page can only act with a token it was given. It gets CORS headers for its origin.
    func testOtherSitesGetCORSButNoFreeAccess() {
        let page = request(headers: ["origin": "https://someones-app.example", "host": "abc.cameramcp.test"])
        XCTAssertEqual(HubServer.cors(page)["Access-Control-Allow-Origin"], "https://someones-app.example")
        XCTAssertTrue(HubServer.cors(page)["Access-Control-Expose-Headers"]?.contains("Mcp-Session-Id") == true)
        XCTAssertTrue(HubServer.cors(request()).isEmpty, "not a browser: no CORS headers")
        XCTAssertNil(server.grant(for: page, relayed: true), "a cross-site request still has to sign in")
    }

    func testTheNamedTokensNameIsTheCaller() {
        let token = hub.oauth.createToken(name: "device-check", access: .admin)
        XCTAssertEqual(server.signIn(bearer(token), relayed: false)?.name, "device-check")
    }

    func testSigningEveryoneOutEndsEveryGrantAndSession() async {
        let token = hub.oauth.createToken(name: "script", access: .admin)
        let app = hub.oauth.issueForTesting()
        let body = try! JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": "initialize",
                                                                "params": ["clientInfo": ["name": "claude"]]] as [String: Any])
        _ = await hub.mcp.handle(HTTPRequest(method: "POST", path: "/mcp", query: [:], headers: [:], body: body),
                                 grant: .admin, ip: nil, local: false)
        XCTAssertTrue(hub.peers.contains { $0.transport == .mcp })
        hub.signOutEveryone()
        XCTAssertNil(server.grant(for: bearer(token), relayed: false))
        XCTAssertNil(server.grant(for: bearer(app), relayed: false))
        XCTAssertTrue(hub.oauth.grants.isEmpty)
        XCTAssertFalse(hub.peers.contains { $0.transport == .mcp })
    }

    func testAddressesCarryNoSecret() {
        let info = JSONText.encode(hub.hubInfo()) + JSONText.encode(hub.statusJSON(for: .admin))
        XCTAssertFalse(info.contains("?k="))
        XCTAssertNil(UserDefaults.standard.string(forKey: "hub.token"), "the old shared key is deleted")
    }
}
