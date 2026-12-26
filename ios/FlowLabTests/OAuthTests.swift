import CameraHub
import CryptoKit
import XCTest
@testable import FlowLab

/// HubOAuth as Claude's connector drives it: register, authorize, Allow on the phone, tokens,
/// refresh, revoke, and the checks that must say no.
@MainActor
final class OAuthTests: XCTestCase {
    private let base = "https://abcd.cameramcp.test"
    private var oauth: HubOAuth!

    override func setUp() async throws {
        oauth = HubOAuth(namespace: "com.example.cameramcp.oauth.test")
        oauth.wipe()
    }

    override func tearDown() async throws {
        oauth.wipe()
    }

    func testMetadataPointsAtThePhone() throws {
        let pr = try json(oauth.handle(get("/.well-known/oauth-protected-resource/mcp"), base: base))
        XCTAssertEqual(pr["resource"] as? String, base + "/mcp")
        XCTAssertEqual(pr["authorization_servers"] as? [String], [base])
        let asm = try json(oauth.handle(get("/.well-known/oauth-authorization-server"), base: base))
        XCTAssertEqual(asm["issuer"] as? String, base)
        XCTAssertEqual(asm["token_endpoint"] as? String, base + "/token")
        XCTAssertEqual(asm["code_challenge_methods_supported"] as? [String], ["S256"])
        XCTAssertTrue(HubOAuth.challenge(base: base, invalidToken: false).contains(base + "/.well-known/oauth-protected-resource/mcp"))
    }

    func testClaudeConnectsAfterAllow() throws {
        let (client, secret) = try register(method: "client_secret_post")
        let verifier = String(repeating: "v", count: 64)
        let id = try authorize(client: client, verifier: verifier)

        let request = try XCTUnwrap(oauth.pending.first)
        XCTAssertEqual(request.site, "claude.ai")
        XCTAssertEqual(request.clientName, "Claude")
        XCTAssertEqual(request.code.count, 4)
        XCTAssertEqual(try json(oauth.handle(get("/authorize/status?r=\(id)"), base: base))["status"] as? String, "waiting")

        oauth.allow(request.id)
        XCTAssertTrue(oauth.pending.isEmpty)
        let status = try json(oauth.handle(get("/authorize/status?r=\(id)"), base: base))
        XCTAssertEqual(status["status"] as? String, "allowed")
        XCTAssertNil(status["location"], "polling never hands out the code (SEC-02)")
        XCTAssertEqual(oauth.handle(get("/authorize/done?r=\(id)"), base: base).status, 403, "knowing the id is not enough")
        let location = try XCTUnwrap(URLComponents(string: try collect(id)))
        XCTAssertEqual(location.host, "claude.ai")
        XCTAssertEqual(location.queryItems?.first { $0.name == "state" }?.value, "st+ate/1")
        let code = try XCTUnwrap(location.queryItems?.first { $0.name == "code" }?.value)

        // Wrong verifier: refused, and the code is spent.
        let bad = oauth.handle(post("/token", form: ["grant_type": "authorization_code", "code": code, "client_id": client,
                                                     "client_secret": secret, "redirect_uri": Self.callback,
                                                     "code_verifier": String(repeating: "x", count: 64)]), base: base)
        XCTAssertEqual(bad.status, 400)

        // Again, properly.
        let id2 = try authorize(client: client, verifier: verifier)
        oauth.allow(try XCTUnwrap(oauth.pending.first).id)
        let loc2 = try collect(id2)
        let code2 = try XCTUnwrap(URLComponents(string: loc2)?.queryItems?.first { $0.name == "code" }?.value)
        let tokens = try json(oauth.handle(post("/token", form: ["grant_type": "authorization_code", "code": code2, "client_id": client,
                                                                 "client_secret": secret, "redirect_uri": Self.callback,
                                                                 "code_verifier": verifier]), base: base))
        let access = try XCTUnwrap(tokens["access_token"] as? String)
        let refresh = try XCTUnwrap(tokens["refresh_token"] as? String)
        XCTAssertTrue(oauth.validate(access))
        XCTAssertFalse(oauth.validate("cmcp_at_nope"))
        XCTAssertEqual(oauth.grants.count, 1)

        // The code works once.
        let replay = oauth.handle(post("/token", form: ["grant_type": "authorization_code", "code": code2, "client_id": client,
                                                        "client_secret": secret, "code_verifier": verifier]), base: base)
        XCTAssertEqual(replay.status, 400)

        // Refresh rotates both tokens.
        let fresh = try json(oauth.handle(post("/token", form: ["grant_type": "refresh_token", "refresh_token": refresh,
                                                                "client_id": client, "client_secret": secret]), base: base))
        let access2 = try XCTUnwrap(fresh["access_token"] as? String)
        XCTAssertFalse(oauth.validate(access))
        XCTAssertTrue(oauth.validate(access2))

        // Survives a restart (keychain).
        let reloaded = HubOAuth(namespace: "com.example.cameramcp.oauth.test")
        XCTAssertTrue(reloaded.validate(access2))

        // Remove in Hub: signed out at once.
        oauth.revoke(oauth.grants[0].id)
        XCTAssertFalse(oauth.validate(access2))
        let after = oauth.handle(post("/token", form: ["grant_type": "refresh_token", "refresh_token": refresh,
                                                       "client_id": client, "client_secret": secret]), base: base)
        XCTAssertEqual(after.status, 400)
    }

    func testDenySendsTheAppAway() throws {
        let (client, _) = try register(method: "none")
        let id = try authorize(client: client, verifier: String(repeating: "v", count: 64))
        oauth.deny(try XCTUnwrap(oauth.pending.first).id)
        let status = try json(oauth.handle(get("/authorize/status?r=\(id)"), base: base))
        XCTAssertEqual(status["status"] as? String, "denied")
        XCTAssertTrue(try collect(id).contains("error=access_denied"))
        XCTAssertTrue(oauth.grants.isEmpty)
    }

    func testRefusals() throws {
        // Callbacks must be https, or localhost.
        for uri in ["http://evil.example/cb", "javascript:alert(1)", "myapp://cb"] {
            XCTAssertEqual(oauth.handle(post("/register", json: ["redirect_uris": [uri]]), base: base).status, 400, uri)
        }
        XCTAssertEqual(HubOAuth.site(ofRedirect: "http://127.0.0.1:33418/callback"), "localhost")

        // An address the app didn't register: no prompt.
        let (client, _) = try register(method: "none")
        let wrong = oauth.handle(get("/authorize?response_type=code&client_id=\(client)&code_challenge=\(String(repeating: "a", count: 43))"
                                     + "&code_challenge_method=S256&redirect_uri=https%3A%2F%2Fevil.example%2Fcb"), base: base)
        XCTAssertEqual(wrong.status, 400)
        XCTAssertTrue(oauth.pending.isEmpty)

        // No PKCE: back to the app with an error, no prompt.
        let noPKCE = oauth.handle(get("/authorize?response_type=code&client_id=\(client)&redirect_uri=\(Self.encodedCallback)"), base: base)
        XCTAssertEqual(noPKCE.status, 302)
        XCTAssertTrue(oauth.pending.isEmpty)

        // At most three waiting at once.
        for _ in 0..<HubOAuth.maxPending { _ = try authorize(client: client, verifier: String(repeating: "v", count: 64)) }
        let fourth = oauth.handle(get(authorizePath(client: client, verifier: String(repeating: "v", count: 64))), base: base)
        XCTAssertEqual(fourth.status, 429)

        // Client names are shown in a web page: escaped.
        let page = String(decoding: oauth.handle(get(authorizePath(client: try register(name: "<script>x</script>").0,
                                                                   verifier: String(repeating: "v", count: 64))), base: base).body,
                          as: UTF8.self)
        XCTAssertFalse(page.contains("<script>x"))
    }

    func testInstallLinksAndOtherApps() throws {
        let link = try XCTUnwrap(AgentCard.claudeInstallURL("https://abcd.cameramcp.example.invalid/mcp")).absoluteString
        XCTAssertEqual(link, "https://claude.ai/customize/connectors?modal=add-custom-connector&connectorName=CameraMCP"
                       + "&connectorUrl=https%3A%2F%2Fabcd.cameramcp.example.invalid%2Fmcp")
        // ChatGPT's callback is accepted, and the prompt names it.
        XCTAssertEqual(HubOAuth.site(ofRedirect: "https://chatgpt.com/connector_platform_oauth_redirect"), "chatgpt.com")
    }

    // MARK: - Helpers

    private static let callback = "https://claude.ai/api/mcp/auth_callback"
    private static let encodedCallback = "https%3A%2F%2Fclaude.ai%2Fapi%2Fmcp%2Fauth_callback"

    private func register(method: String = "none", name: String = "Claude") throws -> (String, String) {
        var meta: [String: Any] = ["client_name": name, "redirect_uris": [Self.callback], "token_endpoint_auth_method": method]
        if method == "none" { meta["token_endpoint_auth_method"] = "none" }
        let r = oauth.handle(post("/register", json: meta), base: base)
        XCTAssertEqual(r.status, 201)
        let j = try json(r)
        return (try XCTUnwrap(j["client_id"] as? String), j["client_secret"] as? String ?? "")
    }

    private func authorizePath(client: String, verifier: String) -> String {
        let challenge = HubOAuth.base64url(Data(SHA256.hash(data: Data(verifier.utf8))))
        return "/authorize?response_type=code&client_id=\(client)&redirect_uri=\(Self.encodedCallback)"
            + "&code_challenge=\(challenge)&code_challenge_method=S256&state=st%2Bate%2F1&scope=camera"
            + "&resource=https%3A%2F%2Fabcd.cameramcp.test%2Fmcp"
    }

    /// The browser cookie each approval page set, by request id.
    private var cookies: [String: String] = [:]

    /// Opens the approval page; returns its request id (what the page polls with).
    private func authorize(client: String, verifier: String) throws -> String {
        let r = oauth.handle(get(authorizePath(client: client, verifier: verifier)), base: base)
        XCTAssertEqual(r.status, 200)
        let setCookie = try XCTUnwrap(r.headers["Set-Cookie"])
        XCTAssertTrue(setCookie.contains("HttpOnly") && setCookie.contains("Secure"), setCookie)
        let html = String(decoding: r.body, as: UTF8.self)
        let marker = "/authorize/status?r="
        let start = try XCTUnwrap(html.range(of: marker)).upperBound
        let id = String(html[start...].prefix { $0 != "'" })
        cookies[id] = String(setCookie.prefix { $0 != ";" })
        return id
    }

    /// What the approval page's browser does once decided: follow /authorize/done with its
    /// cookie, and get sent back to the app. Answers where it was sent.
    private func collect(_ id: String) throws -> String {
        var req = get("/authorize/done?r=\(id)")
        req.headers["cookie"] = try XCTUnwrap(cookies[id])
        let r = oauth.handle(req, base: base)
        XCTAssertEqual(r.status, 302)
        return try XCTUnwrap(r.headers["Location"])
    }

    private func get(_ target: String) -> HTTPRequest {
        let parts = target.split(separator: "?", maxSplits: 1)
        var query: [String: String] = [:]
        if parts.count > 1 {
            for pair in parts[1].split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                query[String(kv[0])] = kv.count > 1 ? (String(kv[1]).removingPercentEncoding ?? "") : ""
            }
        }
        return HTTPRequest(method: "GET", path: String(parts[0]), query: query, headers: [:], body: Data())
    }

    private func post(_ path: String, form: [String: String]) -> HTTPRequest {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        let body = form.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }.joined(separator: "&")
        return HTTPRequest(method: "POST", path: path, query: [:], headers: ["content-type": "application/x-www-form-urlencoded"],
                           body: Data(body.utf8))
    }

    private func post(_ path: String, json: [String: Any]) -> HTTPRequest {
        HTTPRequest(method: "POST", path: path, query: [:], headers: ["content-type": "application/json"],
                    body: (try? JSONSerialization.data(withJSONObject: json)) ?? Data())
    }

    private func json(_ r: HTTPResponse) throws -> [String: Any] {
        try XCTUnwrap((try? JSONSerialization.jsonObject(with: r.body)) as? [String: Any], "status \(r.status): \(String(decoding: r.body, as: UTF8.self))")
    }
}
