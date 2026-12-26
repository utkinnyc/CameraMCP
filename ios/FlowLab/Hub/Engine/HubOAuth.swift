import CameraHub
import CryptoKit
import Foundation
import Observation
import Security

/// Sign-in for agents, served by the phone itself (OAuth 2.1, as the MCP spec and Claude's
/// custom connectors expect). Nothing runs on a server: the relay only carries the bytes, still
/// encrypted. Someone pastes the phone's plain URL into Claude, Claude asks to connect, and the
/// person taps Allow on the phone.
///
///     Claude ─ POST /mcp ─────────────────────▶ 401 + where to sign in
///     Claude ─ GET  /.well-known/… ───────────▶ the endpoints below
///     Claude ─ POST /register ────────────────▶ a client id
///     browser ─ GET /authorize ────────────────▶ "Code 4817: tap Allow on the iPhone"  ⇢  Allow prompt
///     browser ─ GET /authorize/status (polls) ─▶ "allowed" (the state only, never the code)
///     browser ─ GET /authorize/done (+cookie) ─▶ 302 back to Claude with a one-time code
///     Claude ─ POST /token (code + PKCE) ─────▶ access + refresh tokens
///     Claude ─ POST /mcp, Authorization: Bearer ▶ the hub
///
/// Tokens are random and kept only as SHA-256 hashes, in the keychain. The Allow tap is the
/// security check, so any client may register, but only https callbacks (or localhost, for
/// apps on a computer) are accepted and the prompt names the site the code goes back to.
///
/// It is also the one list of everyone allowed in ("Connected" on the phone): apps signed in
/// with OAuth, named tokens made in the app for scripts and Claude Code on the Wi-Fi, and
/// browsers paired by QR. Each has its own access level and is removed on its own. There is no
/// shared key.
@MainActor
@Observable
final class HubOAuth {
    /// A sign-in waiting for the person on the phone.
    struct Request: Identifiable, Equatable {
        let id: String              // also the browser page's handle on it: random, unguessable
        let clientName: String
        let site: String            // where the code goes: "claude.ai", "localhost"
        let code: String            // four digits, shown in the browser and on the phone
        let created: Date
        fileprivate let clientID: String
        fileprivate let redirectURI: String
        fileprivate let challenge: String
        fileprivate let state: String?
        fileprivate let scope: String?
    }

    /// Someone allowed in: an app, a token or a browser. Removing it ends its access at once.
    struct Grant: Codable, Identifiable, Equatable {
        enum Kind: String, Codable { case app, token, browser }

        let id: String
        let clientID: String
        let clientName: String
        let site: String
        let created: Date
        var lastUsed: Date
        var scope: String?
        /// nil in grants saved before tokens and browsers joined the list: an app.
        var kindValue: Kind?
        /// "read", "control" or "admin"; nil in older grants: control.
        var accessValue: String?

        var kind: Kind { kindValue ?? .app }
        var access: Scope { accessValue.flatMap(Scope.init(name:)) ?? .control }
        fileprivate var accessHash: String
        fileprivate var accessExpires: Date
        fileprivate var refreshHash: String
        fileprivate var refreshExpires: Date
        /// The refresh token this one replaced, still accepted until the new pair is used, so
        /// a reply lost on the way back to the client doesn't sign it out.
        fileprivate var previousRefreshHash: String?
    }

    fileprivate struct Client: Codable {
        let id: String
        let name: String
        let redirectURIs: [String]
        let secretHash: String?
        let created: Date
    }

    private struct Stored: Codable {
        var clients: [Client] = []
        var grants: [Grant] = []
    }

    private struct IssuedCode {
        let clientID: String
        let redirectURI: String
        let challenge: String
        let scope: String?
        let site: String
        let clientName: String
        let expires: Date
    }

    private enum Decision { case waiting, allowed(String), denied(String) }

    // Observed by the app: the Allow prompt and the list of connected apps.
    private(set) var pending: [Request] = []
    private(set) var grants: [Grant] = []
    /// Told when a grant is removed, so its live connections end too (a paired browser).
    @ObservationIgnored var onRevoke: ((Grant) -> Void)?

    @ObservationIgnored private var clients: [String: Client] = [:]
    @ObservationIgnored private var decisions: [String: Decision] = [:]   // request id → outcome, for the browser page
    /// Request id → hash of the secret cookie given to the browser that asked. Only that
    /// browser can collect the code (SEC-02): knowing the request id is not enough.
    @ObservationIgnored private var browserSecrets: [String: (hash: String, created: Date)] = [:]
    @ObservationIgnored private var codes: [String: IssuedCode] = [:]     // hash of a one-time code
    @ObservationIgnored private var lastSaved = Date.distantPast
    @ObservationIgnored private let namespace: String

    static let accessLifetime: TimeInterval = 24 * 3600
    static let refreshLifetime: TimeInterval = 365 * 24 * 3600
    static let requestLifetime: TimeInterval = 5 * 60
    static let codeLifetime: TimeInterval = 5 * 60
    static let maxPending = 3
    static let maxClients = 50

    init(namespace: String = "com.example.cameramcp.oauth") {
        self.namespace = namespace
        if let stored = load() {
            clients = Dictionary(stored.clients.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            grants = stored.grants.filter { $0.refreshExpires > Date() }
        }
    }

    // MARK: - The person on the phone

    func allow(_ id: String) { decide(id, allowed: true) }
    func deny(_ id: String) { decide(id, allowed: false) }

    func revoke(_ grantID: String) {
        let gone = grants.filter { $0.id == grantID }
        grants.removeAll { $0.id == grantID }
        save()
        for g in gone { onRevoke?(g) }
    }

    /// Sign everyone out: apps, tokens and browsers.
    func revokeAll() {
        let gone = grants
        grants.removeAll()
        save()
        for g in gone { onRevoke?(g) }
    }

    // MARK: - Named tokens and paired browsers

    /// A token for a script or Claude Code on the Wi-Fi, made in the app. Answers the token,
    /// shown once: only its hash is kept.
    func createToken(name: String, access: Scope) -> String {
        let token = Self.randomToken("cmcp_pt_")
        let now = Date()
        let clean = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))
        grants.append(Grant(id: Self.randomToken(""), clientID: "token", clientName: clean.isEmpty ? "Token" : clean,
                            site: "token", created: now, lastUsed: now, scope: nil,
                            kindValue: .token, accessValue: access.name, accessHash: Self.hash(token),
                            accessExpires: .distantFuture, refreshHash: Self.hash(Self.randomToken("")),
                            refreshExpires: .distantFuture))
        save()
        return token
    }

    /// A browser paired by QR scan, listed while it is connected. Answers the grant's id.
    func addBrowser(name: String, site: String) -> String {
        let now = Date()
        let g = Grant(id: Self.randomToken(""), clientID: "browser", clientName: name, site: site, created: now,
                      lastUsed: now, scope: nil, kindValue: .browser, accessValue: Scope.control.name,
                      accessHash: Self.hash(Self.randomToken("")), accessExpires: .distantFuture,
                      refreshHash: Self.hash(Self.randomToken("")), refreshExpires: .distantFuture)
        grants.append(g)   // not saved: a browser's pairing ends with its link
        return g.id
    }

    /// The browser's link ended: it leaves the list (it pairs again by scanning).
    func browserLeft(_ grantID: String) {
        grants.removeAll { $0.id == grantID && $0.kind == .browser }
    }

    private func decide(_ id: String, allowed: Bool) {
        guard let r = pending.first(where: { $0.id == id }) else { return }
        pending.removeAll { $0.id == id }
        if !allowed {
            decisions[id] = .denied(Self.redirect(r.redirectURI, ["error": "access_denied", "state": r.state]))
            return
        }
        let code = Self.randomToken("cmcp_code_")
        codes[Self.hash(code)] = IssuedCode(clientID: r.clientID, redirectURI: r.redirectURI, challenge: r.challenge,
                                            scope: r.scope, site: r.site, clientName: r.clientName,
                                            expires: Date().addingTimeInterval(Self.codeLifetime))
        decisions[id] = .allowed(Self.redirect(r.redirectURI, ["code": code, "state": r.state]))
    }

    // MARK: - Checking a request's token

    /// True if `token` is a live access token or named token.
    func validate(_ token: String) -> Bool { authenticate(token) != nil }

    /// The grant a bearer token belongs to (an app's access token, or a named token), if it is
    /// live; notes when it was last used.
    func authenticate(_ token: String) -> Grant? {
        guard token.hasPrefix("cmcp_at_") || token.hasPrefix("cmcp_pt_") else { return nil }
        let h = Self.hash(token)
        let now = Date()
        guard let i = grants.firstIndex(where: { $0.kind != .browser && Self.same($0.accessHash, h) }),
              grants[i].accessExpires > now else { return nil }
        if grants[i].previousRefreshHash != nil { grants[i].previousRefreshHash = nil }   // the new pair arrived
        if now.timeIntervalSince(grants[i].lastUsed) > 60 { grants[i].lastUsed = now }
        if now.timeIntervalSince(lastSaved) > 600 { save() }
        return grants[i]
    }

    // MARK: - HTTP

    static func isOAuthPath(_ path: String) -> Bool {
        path.hasPrefix("/.well-known/oauth-") || path == "/.well-known/openid-configuration"
            || ["/register", "/authorize", "/authorize/status", "/authorize/done", "/token", "/revoke"].contains(path)
    }

    /// The `WWW-Authenticate` header a 401 from /mcp carries, so a client knows where to sign in.
    static func challenge(base: String, invalidToken: Bool) -> String {
        "Bearer resource_metadata=\"\(base)/.well-known/oauth-protected-resource/mcp\""
            + (invalidToken ? ", error=\"invalid_token\"" : "")
    }

    /// `base` is the address the client used, such as https://<id>.cameramcp.example.invalid.
    func handle(_ req: HTTPRequest, base: String) -> HTTPResponse {
        expire()
        switch (req.method, req.path) {
        case ("GET", let p) where p.hasPrefix("/.well-known/oauth-protected-resource"):
            return .json(["resource": base + "/mcp", "authorization_servers": [base], "bearer_methods_supported": ["header"],
                          "resource_name": "CameraMCP", "scopes_supported": ["camera"]], headers: Self.cors)
        case ("GET", let p) where p.hasPrefix("/.well-known/oauth-authorization-server") || p == "/.well-known/openid-configuration":
            return .json(metadata(base), headers: Self.cors)
        case ("POST", "/register"):
            return register(req)
        case ("GET", "/authorize"):
            return authorize(req.query, secure: base.hasPrefix("https://"))
        case ("GET", "/authorize/status"):
            return status(req.query["r"] ?? "")
        case ("GET", "/authorize/done"):
            return done(req)
        case ("POST", "/token"):
            return token(req)
        case ("POST", "/revoke"):
            let form = Self.form(req.body)
            if let t = form["token"] {
                let h = Self.hash(t)
                grants.removeAll { Self.same($0.accessHash, h) || Self.same($0.refreshHash, h) }
                save()
            }
            return HTTPResponse(status: 200, headers: Self.cors)
        case ("OPTIONS", _):
            var h = Self.cors
            h["Access-Control-Allow-Methods"] = "GET, POST, OPTIONS"
            h["Access-Control-Allow-Headers"] = "Content-Type, Authorization, MCP-Protocol-Version"
            return HTTPResponse(status: 204, headers: h)
        default:
            return .text(405, "Method not allowed.\n")
        }
    }

    private static let cors = ["Access-Control-Allow-Origin": "*"]

    private func metadata(_ base: String) -> [String: Any] {
        ["issuer": base,
         "authorization_endpoint": base + "/authorize",
         "token_endpoint": base + "/token",
         "registration_endpoint": base + "/register",
         "revocation_endpoint": base + "/revoke",
         "response_types_supported": ["code"],
         "grant_types_supported": ["authorization_code", "refresh_token"],
         "code_challenge_methods_supported": ["S256"],
         "token_endpoint_auth_methods_supported": ["none", "client_secret_post", "client_secret_basic"],
         "scopes_supported": ["camera"]]
    }

    // MARK: Dynamic client registration (RFC 7591)

    private func register(_ req: HTTPRequest) -> HTTPResponse {
        guard let body = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any] else {
            return Self.oauthError(400, "invalid_client_metadata", "The body must be JSON.")
        }
        let uris = (body["redirect_uris"] as? [String]) ?? []
        guard !uris.isEmpty, uris.count <= 10, uris.allSatisfy({ Self.site(ofRedirect: $0) != nil }) else {
            return Self.oauthError(400, "invalid_redirect_uri", "Use https:// callback addresses, or http://localhost for an app on a computer.")
        }
        let method = (body["token_endpoint_auth_method"] as? String) ?? "client_secret_basic"
        guard ["none", "client_secret_post", "client_secret_basic"].contains(method) else {
            return Self.oauthError(400, "invalid_client_metadata", "Unsupported token_endpoint_auth_method.")
        }
        let raw = (body["client_name"] as? String) ?? ""
        let name = String(raw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))
        let secret = method == "none" ? nil : Self.randomToken("cmcp_cs_")
        let client = Client(id: Self.randomToken("cmcp_client_"), name: name.isEmpty ? (Self.site(ofRedirect: uris[0]) ?? "An app") : name,
                            redirectURIs: uris, secretHash: secret.map(Self.hash), created: Date())
        pruneClients()
        clients[client.id] = client
        save()
        var out: [String: Any] = ["client_id": client.id, "client_id_issued_at": Int(client.created.timeIntervalSince1970),
                                  "client_name": client.name, "redirect_uris": uris, "token_endpoint_auth_method": method,
                                  "grant_types": ["authorization_code", "refresh_token"], "response_types": ["code"]]
        if let secret {
            out["client_secret"] = secret
            out["client_secret_expires_at"] = 0
        }
        return .json(out, status: 201, headers: Self.cors)
    }

    /// Registrations nobody finished are dropped first, so strangers can't fill the list.
    private func pruneClients() {
        guard clients.count >= Self.maxClients else { return }
        let inUse = Set(grants.map(\.clientID))
        let spare = clients.values.filter { !inUse.contains($0.id) }.sorted { $0.created < $1.created }
        for c in spare.prefix(clients.count - Self.maxClients + 1) { clients[c.id] = nil }
    }

    // MARK: Authorization

    private func authorize(_ q: [String: String], secure: Bool) -> HTTPResponse {
        guard let client = q["client_id"].flatMap({ clients[$0] }) else {
            return Self.page(400, "Unknown app", "This sign-in link is out of date. Start connecting again from the app you were using.")
        }
        let redirect = q["redirect_uri"] ?? (client.redirectURIs.count == 1 ? client.redirectURIs[0] : "")
        guard client.redirectURIs.contains(redirect), let site = Self.site(ofRedirect: redirect) else {
            return Self.page(400, "Unexpected address", "The app asked to return to an address it didn't register.")
        }
        // From here on, problems go back to the app.
        guard q["response_type"] == "code" else {
            return Self.redirectResponse(Self.redirect(redirect, ["error": "unsupported_response_type", "state": q["state"]]))
        }
        guard let challenge = q["code_challenge"], challenge.count >= 43, (q["code_challenge_method"] ?? "S256") == "S256" else {
            return Self.redirectResponse(Self.redirect(redirect, ["error": "invalid_request",
                                                                  "error_description": "PKCE with S256 is required", "state": q["state"]]))
        }
        guard pending.count < Self.maxPending else {
            return Self.page(429, "Too many requests", "Other sign-ins are waiting on the iPhone. Answer or wait for them, then try again.")
        }
        let r = Request(id: Self.randomToken(""), clientName: client.name, site: site,
                        code: String(format: "%04d", Int.random(in: 0...9999)), created: Date(),
                        clientID: client.id, redirectURI: redirect, challenge: challenge, state: q["state"], scope: q["scope"])
        pending.append(r)
        decisions[r.id] = .waiting
        let secret = Self.randomToken("")
        browserSecrets[r.id] = (Self.hash(secret), Date())
        var page = Self.approvalPage(r)
        page.headers["Set-Cookie"] = "\(Self.cookieName(r.id))=\(secret); Path=/authorize; Max-Age=\(Int(Self.requestLifetime) + 60); "
            + "HttpOnly; SameSite=Lax" + (secure ? "; Secure" : "")
        return page
    }

    private static func cookieName(_ requestID: String) -> String { "cmcp_r_" + String(requestID.prefix(16)) }

    /// What the approval page polls: the state only. The code never travels here.
    private func status(_ id: String) -> HTTPResponse {
        switch decisions[id] {
        case .waiting?: .json(["status": "waiting"])
        case .allowed?: .json(["status": "allowed"])
        case .denied?: .json(["status": "denied"])
        case nil: .json(["status": "expired"])
        }
    }

    /// The approval page's browser, once decided: back to the app, with the code (or the
    /// refusal). Only the browser holding the request's cookie gets it.
    private func done(_ req: HTTPRequest) -> HTTPResponse {
        let id = req.query["r"] ?? ""
        guard let expected = browserSecrets[id],
              let given = Self.cookie(Self.cookieName(id), in: req.headers["cookie"]), Self.same(Self.hash(given), expected.hash) else {
            return Self.page(403, "Not this browser", "Finish signing in from the browser window that started it.")
        }
        switch decisions[id] {
        case .allowed(let location)?, .denied(let location)?:
            decisions[id] = nil
            browserSecrets[id] = nil
            return Self.redirectResponse(location)
        case .waiting?:
            return Self.page(409, "Still waiting", "Tap Allow on the iPhone first.")
        case nil:
            browserSecrets[id] = nil
            return Self.page(410, "Expired", "This request expired. Start connecting again.")
        }
    }

    private static func cookie(_ name: String, in header: String?) -> String? {
        guard let header else { return nil }
        for part in header.split(separator: ";") {
            let kv = part.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1)
            if kv.count == 2, kv[0] == name { return String(kv[1]) }
        }
        return nil
    }

    // MARK: Tokens

    private func token(_ req: HTTPRequest) -> HTTPResponse {
        var form = Self.form(req.body)
        if let auth = req.headers["authorization"], auth.lowercased().hasPrefix("basic "),
           let decoded = Data(base64Encoded: String(auth.dropFirst(6)).trimmingCharacters(in: .whitespaces)),
           let pair = String(data: decoded, encoding: .utf8), let colon = pair.firstIndex(of: ":") {
            form["client_id"] = String(pair[..<colon]).removingPercentEncoding
            form["client_secret"] = String(pair[pair.index(after: colon)...]).removingPercentEncoding
        }
        guard let client = form["client_id"].flatMap({ clients[$0] }) else {
            return Self.oauthError(401, "invalid_client", "Unknown client.")
        }
        if let secretHash = client.secretHash {
            guard let s = form["client_secret"], Self.same(Self.hash(s), secretHash) else {
                return Self.oauthError(401, "invalid_client", "Wrong client secret.")
            }
        }
        switch form["grant_type"] {
        case "authorization_code":
            guard let code = form["code"], let issued = codes.removeValue(forKey: Self.hash(code)), issued.expires > Date(),
                  issued.clientID == client.id else {
                return Self.oauthError(400, "invalid_grant", "The code is unknown, used or expired.")
            }
            guard (form["redirect_uri"] ?? issued.redirectURI) == issued.redirectURI else {
                return Self.oauthError(400, "invalid_grant", "redirect_uri doesn't match.")
            }
            guard let verifier = form["code_verifier"],
                  Self.base64url(Data(SHA256.hash(data: Data(verifier.utf8)))) == issued.challenge else {
                return Self.oauthError(400, "invalid_grant", "PKCE check failed.")
            }
            let access = Self.randomToken("cmcp_at_"), refresh = Self.randomToken("cmcp_rt_")
            let now = Date()
            grants.append(Grant(id: Self.randomToken(""), clientID: client.id, clientName: issued.clientName, site: issued.site,
                                created: now, lastUsed: now, scope: issued.scope, kindValue: .app, accessValue: Scope.control.name,
                                accessHash: Self.hash(access), accessExpires: now.addingTimeInterval(Self.accessLifetime),
                                refreshHash: Self.hash(refresh), refreshExpires: now.addingTimeInterval(Self.refreshLifetime)))
            save()
            return tokens(access: access, refresh: refresh, scope: issued.scope)
        case "refresh_token":
            guard let refresh = form["refresh_token"] else { return Self.oauthError(400, "invalid_request", "refresh_token is missing.") }
            let h = Self.hash(refresh)
            guard let i = grants.firstIndex(where: {
                $0.clientID == client.id && (Self.same($0.refreshHash, h) || $0.previousRefreshHash.map { Self.same($0, h) } == true)
            }), grants[i].refreshExpires > Date() else {
                return Self.oauthError(400, "invalid_grant", "This app was disconnected on the iPhone. Connect again.")
            }
            let access = Self.randomToken("cmcp_at_"), newRefresh = Self.randomToken("cmcp_rt_")
            let now = Date()
            if Self.same(grants[i].refreshHash, h) { grants[i].previousRefreshHash = h }
            grants[i].accessHash = Self.hash(access)
            grants[i].accessExpires = now.addingTimeInterval(Self.accessLifetime)
            grants[i].refreshHash = Self.hash(newRefresh)
            grants[i].refreshExpires = now.addingTimeInterval(Self.refreshLifetime)
            grants[i].lastUsed = now
            save()
            return tokens(access: access, refresh: newRefresh, scope: grants[i].scope)
        default:
            return Self.oauthError(400, "unsupported_grant_type", "Use authorization_code or refresh_token.")
        }
    }

    private func tokens(access: String, refresh: String, scope: String?) -> HTTPResponse {
        var out: [String: Any] = ["access_token": access, "token_type": "Bearer", "expires_in": Int(Self.accessLifetime),
                                  "refresh_token": refresh]
        if let scope { out["scope"] = scope }
        var h = Self.cors
        h["Pragma"] = "no-cache"
        return .json(out, headers: h)
    }

    private func expire() {
        let now = Date()
        let stale = pending.filter { now.timeIntervalSince($0.created) > Self.requestLifetime }.map(\.id)
        if !stale.isEmpty {
            pending.removeAll { stale.contains($0.id) }
            for id in stale { decisions[id] = nil }
        }
        codes = codes.filter { $0.value.expires > now }
        browserSecrets = browserSecrets.filter { now.timeIntervalSince($0.value.created) < Self.requestLifetime + 60 }
    }

    // MARK: - Storage (one keychain item)

    private func load() -> Stored? {
        let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: namespace,
                                      kSecAttrAccount: "state", kSecReturnData: true]
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return try? Self.decoder.decode(Stored.self, from: data)
    }

    private func save() {
        lastSaved = Date()
        let kept = grants.filter { $0.kind != .browser }
        guard let data = try? Self.encoder.encode(Stored(clients: Array(clients.values), grants: kept)) else { return }
        let match: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: namespace, kSecAttrAccount: "state"]
        if SecItemUpdate(match as CFDictionary, [kSecValueData: data] as CFDictionary) == errSecItemNotFound {
            var add = match
            add[kSecValueData] = data
            add[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            SecItemAdd(add as CFDictionary, nil)
        }
    }

    #if DEBUG
    /// A token as if the person had allowed `clientName` (tests that need a signed-in agent).
    func issueForTesting(clientName: String = "Test") -> String {
        let access = Self.randomToken("cmcp_at_")
        let now = Date()
        grants.append(Grant(id: Self.randomToken(""), clientID: "test", clientName: clientName, site: "localhost",
                            created: now, lastUsed: now, scope: nil, kindValue: .app, accessValue: Scope.control.name,
                            accessHash: Self.hash(access),
                            accessExpires: now.addingTimeInterval(Self.accessLifetime),
                            refreshHash: Self.hash(Self.randomToken("cmcp_rt_")), refreshExpires: now.addingTimeInterval(Self.refreshLifetime)))
        return access
    }
    #endif

    /// Forget every app and registration (tests, and a full reset).
    func wipe() {
        SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: namespace] as CFDictionary)
        clients.removeAll()
        grants.removeAll()
        pending.removeAll()
        decisions.removeAll()
        codes.removeAll()
        browserSecrets.removeAll()
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .secondsSince1970
        return e
    }()
    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .secondsSince1970
        return d
    }()

    // MARK: - Helpers

    /// "claude.ai" for https://claude.ai/api/mcp/auth_callback; nil for addresses we refuse.
    static func site(ofRedirect uri: String) -> String? {
        guard let c = URLComponents(string: uri), c.fragment == nil, let host = c.host?.lowercased(), !host.isEmpty else { return nil }
        switch c.scheme?.lowercased() {
        case "https": return host
        case "http" where ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host): return "localhost"
        default: return nil
        }
    }

    private static func redirect(_ uri: String, _ params: [String: String?]) -> String {
        guard var c = URLComponents(string: uri) else { return uri }
        var items = c.queryItems ?? []
        for (k, v) in params.sorted(by: { $0.key < $1.key }) { if let v { items.append(URLQueryItem(name: k, value: v)) } }
        c.queryItems = items
        // URLComponents leaves "+" alone, which a form decoder would read as a space.
        c.percentEncodedQuery = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return c.string ?? uri
    }

    private static func redirectResponse(_ location: String) -> HTTPResponse {
        HTTPResponse(status: 302, headers: ["Location": location, "Cache-Control": "no-store"])
    }

    private static func oauthError(_ status: Int, _ code: String, _ description: String) -> HTTPResponse {
        var h = cors
        if status == 401 { h["WWW-Authenticate"] = "Basic realm=\"CameraMCP\"" }
        return .json(["error": code, "error_description": description], status: status, headers: h)
    }

    static func form(_ body: Data) -> [String: String] {
        var out: [String: String] = [:]
        for pair in String(decoding: body, as: UTF8.self).split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            func decode(_ s: Substring) -> String {
                let spaced = s.replacingOccurrences(of: "+", with: " ")
                return spaced.removingPercentEncoding ?? spaced
            }
            out[decode(kv[0])] = kv.count > 1 ? decode(kv[1]) : ""
        }
        return out
    }

    static func hash(_ s: String) -> String {
        SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func base64url(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func randomToken(_ prefix: String) -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return prefix + base64url(Data(bytes))
    }

    private static func same(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        return zip(x, y).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    private static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    private static let style = """
    body{font:17px/1.5 system-ui,-apple-system,sans-serif;margin:0;padding:40px 20px;background:#0e1116;color:#e6eaf2}
    main{max-width:440px;margin:auto}h1{font-size:22px;margin:0 0 12px}p{color:#aab3c5}b{color:#e6eaf2}
    .code{font:600 44px/1 ui-monospace,SFMono-Regular,Menlo,monospace;letter-spacing:.18em;color:#7aa2ff;margin:24px 0}
    .dot{display:inline-block;width:8px;height:8px;border-radius:50%;background:#7aa2ff;margin-right:8px;animation:p 1.2s infinite}
    @keyframes p{50%{opacity:.25}}
    """

    private static func page(_ status: Int, _ title: String, _ text: String) -> HTTPResponse {
        let html = """
        <!doctype html><meta charset=utf-8><meta name=viewport content="width=device-width,initial-scale=1">
        <title>CameraMCP · \(escape(title))</title><style>\(style)</style>
        <main><h1>\(escape(title))</h1><p>\(escape(text))</p></main>
        """
        return HTTPResponse(status: status, headers: ["Content-Type": "text/html; charset=utf-8", "Cache-Control": "no-store"],
                            body: Data(html.utf8))
    }

    private static func approvalPage(_ r: Request) -> HTTPResponse {
        let html = """
        <!doctype html><meta charset=utf-8><meta name=viewport content="width=device-width,initial-scale=1">
        <title>CameraMCP · approve on your iPhone</title><style>\(style)</style>
        <main><h1>Approve on your iPhone</h1>
        <p><b>\(escape(r.clientName))</b> wants to control the \(AddOns.anyGimbalOn ? "camera and gimbal" : "camera"). Open <b>CameraMCP</b> on the iPhone,
        check it shows this code, and tap <b>Allow</b>.</p>
        <div class=code>\(r.code)</div>
        <p id=s><span class=dot></span>Waiting for the iPhone…</p></main>
        <script>
        const s=document.getElementById('s');
        async function poll(){
          try{
            const r=await fetch('/authorize/status?r=\(r.id)',{cache:'no-store'});const j=await r.json();
            if(j.status==='allowed'){s.textContent='Allowed. Returning to the app…';location.replace('/authorize/done?r=\(r.id)');return}
            if(j.status==='denied'){s.textContent='Declined on the iPhone.';location.replace('/authorize/done?r=\(r.id)');return}
            if(j.status==='expired'){s.textContent='This request expired. Start connecting again.';return}
          }catch(e){s.textContent='Lost the iPhone. Is CameraMCP open? Retrying…'}
          setTimeout(poll,1000)
        }
        poll()
        </script>
        """
        return HTTPResponse(status: 200, headers: ["Content-Type": "text/html; charset=utf-8", "Cache-Control": "no-store",
                                                   "Referrer-Policy": "no-referrer", "X-Frame-Options": "DENY"],
                            body: Data(html.utf8))
    }
}
