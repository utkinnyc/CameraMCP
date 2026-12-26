import DeviceContracts
import Foundation

/// A controller connected to the hub: a browser tab, the app's own screens, an MCP agent,
/// the Apple Watch. Carries what it may do (`grant`).
@MainActor
public final class HubPeer: DeviceCaller {
    public enum Transport: String, Sendable { case web, app, mcp, watch, api }

    public let id: String
    public let transport: Transport
    public var kind: String
    public var browser: String
    public var name: String?
    public var ip: String?
    public var local: Bool
    /// What this controller may do; checked again each time it acts.
    public var grant: Grant
    public let since = Date().timeIntervalSince1970
    public var rtt: Double?
    public var tx = 0
    public var last: String?
    public var lastT: Double?
    public var screen: String?
    /// Live-angle subscription for the 3D twin, in Hz; nil = not subscribed.
    public var att: Double?
    /// Hands one JSON text to this controller.
    public var deliver: (String) -> Void

    public init(id: String, transport: Transport, kind: String, browser: String, name: String? = nil,
                ip: String? = nil, local: Bool, grant: Grant, deliver: @escaping (String) -> Void) {
        self.id = id
        self.transport = transport
        self.kind = kind
        self.browser = browser
        self.name = name
        self.ip = ip
        self.local = local
        self.grant = grant
        self.deliver = deliver
    }

    public var label: String { name ?? "\(kind) · \(browser)" }

    /// Screens, the Watch and browser pages are people's hands; MCP clients and API callers
    /// (scripts, other apps) count as agents, so a person's stick always wins.
    public var origin: CallerOrigin { transport == .mcp || transport == .api ? .agent : .person }

    public var publicJSON: [String: Any] {
        ["id": id, "kind": kind, "browser": browser, "name": name ?? NSNull(), "ip": ip ?? NSNull(),
         "local": local, "since": since, "rtt": rtt ?? NSNull(), "tx": tx, "last": last ?? NSNull(),
         "last_t": lastT ?? NSNull(), "screen": screen ?? NSNull(), "via": transport.rawValue, "access": grant.scope.name]
    }

    public func countCommand(_ what: String, at t: Double) {
        tx += 1
        last = what
        lastT = t
    }
}
