import DeviceContracts
import Foundation

// Who may do what through the hub. Every remote caller gets a grant when it proves who it is
// (the transport decides how), and every action is checked against it when it runs.
//
//   read     status, snapshots, meters, angles: anything that changes nothing
//   control  camera and accessory controls, the gimbal's stick, rules' effects
//   admin    keys, rules, add-ons, pairing: changing how the rig itself behaves
//
// Local paths (the phone's screens, the Watch) never go through the hub at all.

/// How much a caller may do. Each level includes the ones below it.
public enum Scope: Int, Comparable, Sendable, CaseIterable {
    case read = 0, control = 1, admin = 2

    public static func < (a: Scope, b: Scope) -> Bool { a.rawValue < b.rawValue }

    public var name: String {
        switch self {
        case .read: "read"
        case .control: "control"
        case .admin: "admin"
        }
    }

    public init?(name: String) {
        guard let s = Scope.allCases.first(where: { $0.name == name }) else { return nil }
        self = s
    }
}

/// How a caller proved who it is.
public enum Credential: String, Sendable {
    /// The app's own screens, in memory.
    case app
    /// The Apple Watch, over WatchConnectivity.
    case watch
    /// A named token made in the app (Hub → Create token), for scripts and Claude Code on the
    /// Wi-Fi: `Authorization: Bearer cmcp_pt_…`.
    case token
    /// An OAuth access token from an app the person allowed on the phone (Claude's connectors).
    case oauth
    /// A browser paired over WebRTC by scanning the phone's QR code.
    case webrtc
}

/// What one caller may do, decided when it connected.
public struct Grant: Sendable, Equatable {
    public var scope: Scope
    public var credential: Credential
    /// Came through the relay (from the internet).
    public var relayed: Bool

    public init(scope: Scope, credential: Credential, relayed: Bool = false) {
        self.scope = scope; self.credential = credential; self.relayed = relayed
    }

    public static let app = Grant(scope: .admin, credential: .app)
    public static let watch = Grant(scope: .control, credential: .watch)
    /// A browser paired by QR: a camera remote, not the owner.
    public static let webrtc = Grant(scope: .control, credential: .webrtc)
    /// A token given full access when it was made (the owner's own scripts).
    public static let admin = Grant(scope: .admin, credential: .token)

    public func allows(_ needed: Scope) -> Bool { scope >= needed }
}

/// Refused: the caller's grant doesn't reach this far.
public struct AccessDenied: LocalizedError, Sendable {
    public let action: String
    public let needed: Scope
    public let has: Scope
    public init(action: String, needed: Scope, has: Scope) { self.action = action; self.needed = needed; self.has = has }
    public var errorDescription: String? {
        "Not allowed: \(action) needs \(needed.name) access, and this connection has \(has.name)."
    }
}

/// The one place that says what each action needs.
public enum AccessPolicy {
    /// A device's control: reading needs `read`, a raw protocol command `admin`, anything else
    /// `control`.
    public static func scope(for control: ControlSpec?) -> Scope {
        if control?.raw == true { return .admin }
        return control?.readOnly == true ? .read : .control
    }

    /// The Lab pages' WebSocket messages.
    public static func scope(forOp op: String) -> Scope {
        switch op {
        case "ping", "whoami", "attitude", "readings": .read
        case "set_rule", "remove_rule", "regenerate_key", "addon": .admin
        default: .control   // call (re-checked per control), cmd, joy, stop, connect, disconnect, remote, label, note, preview…
        }
    }

    /// Throws `AccessDenied` unless `grant` reaches `needed`.
    public static func check(_ grant: Grant, _ needed: Scope, _ action: String) throws {
        guard grant.allows(needed) else { throw AccessDenied(action: action, needed: needed, has: grant.scope) }
    }
}
