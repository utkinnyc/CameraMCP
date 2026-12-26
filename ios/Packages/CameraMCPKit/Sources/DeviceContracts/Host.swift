import Foundation

// What a device may know about the app around it. Connectors see only these protocols, never
// the app's concrete classes (LabHub, HubPeer, PhoneSensorsDevice), so a connector compiles on
// its own and works with or without a hub.

/// Who is behind a caller. Decides who may move a device when two want to (the motion lease):
/// a person's hand beats an agent, and an agent beats the rig's own rules and jobs.
public enum CallerOrigin: Int, Comparable, Sendable {
    /// Rules and background jobs: the rig acting by itself.
    case automation = 0
    /// An AI agent or a script (MCP).
    case agent = 1
    /// A person: the phone's screens, the Watch, a browser page.
    case person = 2

    public static func < (a: CallerOrigin, b: CallerOrigin) -> Bool { a.rawValue < b.rawValue }

    public var name: String {
        switch self {
        case .automation: "automation"
        case .agent: "agent"
        case .person: "person"
        }
    }
}

/// Whoever sent a command: a browser tab, the app's screens, an MCP agent, the Watch.
@MainActor
public protocol DeviceCaller: AnyObject {
    var id: String { get }
    /// Shown to people, e.g. "Claude · MCP".
    var label: String { get }
    /// A person, an agent or the rig itself.
    var origin: CallerOrigin { get }
    /// The caller's live-angle subscription in Hz, nil when not subscribed.
    var att: Double? { get set }
    /// Count one command from this caller (activity lists show it).
    func countCommand(_ what: String, at t: Double)
}

/// The hub, while one runs: it relays a device's wire messages to the connected callers and
/// keeps the session log. Devices must work when there is none.
@MainActor
public protocol DeviceHost: AnyObject {
    var callers: [any DeviceCaller] { get }
    /// A session-unique id for a log record, e.g. "t42".
    func nid(_ prefix: String) -> String
    func broadcast(_ msg: [String: Any])
    func send(_ msg: [String: Any], toCallersWhere include: (any DeviceCaller) -> Bool)
    func broadcastPeers()
    func pulse(_ kind: String, src: String?, throttle: Double, extra: [String: Any])
    func note(_ msg: String, level: String)
    func record(_ rec: [String: Any])
}

extension DeviceHost {
    public func pulse(_ kind: String) { pulse(kind, src: nil, throttle: 0, extra: [:]) }
    public func pulse(_ kind: String, src: String?, throttle: Double) { pulse(kind, src: src, throttle: throttle, extra: [:]) }
}

/// Where the phone's camera really points, from its motion sensors. A gimbal uses it to level
/// the picture: its own motor angles are measured from its tilted pan axis.
public struct CameraAttitude: Sendable {
    /// Seconds since 1970, when measured.
    public var t: Double
    /// Tilt above the horizon in degrees (+ up).
    public var elevation: Double
    /// Picture rotation in degrees (+ clockwise).
    public var roll: Double
    /// Gravity along the screen's normal; near ±1 the phone lies flat and roll means nothing.
    public var gravityZ: Double

    public init(t: Double, elevation: Double, roll: Double, gravityZ: Double) {
        self.t = t; self.elevation = elevation; self.roll = roll; self.gravityZ = gravityZ
    }
}

@MainActor
public protocol MotionReference: AnyObject {
    var isAvailable: Bool { get }
    var cameraAttitude: CameraAttitude? { get }
}

/// A physical control used on an accessory (a button, a dial). Its device decodes it; the
/// Device Manager's bindings decide what it does.
public struct DeviceInputEvent: Equatable, Sendable {
    /// The device that reported it, e.g. "gimbal".
    public let device: String
    /// Counts up by one per decoded press on that device: the same press is never handled twice.
    public let seq: Int
    /// The control and gesture, e.g. "shutter_button:single_click".
    public let label: String
    public let t: Double
    /// The accessory's own firmware already acted on this press (e.g. a gimbal's wheel that rolls
    /// the phone in FPV mode), so no binding may act on it as well. The connector decides.
    public var handledByDevice = false

    public init(device: String, seq: Int, label: String, t: Double, handledByDevice: Bool = false) {
        self.device = device; self.seq = seq; self.label = label; self.t = t; self.handledByDevice = handledByDevice
    }
}

/// A device is already being moved by someone who comes first (the motion lease). The caller
/// may try again once they let go.
public struct DeviceBusy: LocalizedError, Sendable {
    public let device: String
    /// Who holds it, as shown to people: "This iPhone · CameraMCP".
    public let owner: String
    /// A person, an agent or the rig itself.
    public let ownerOrigin: CallerOrigin
    public init(device: String, owner: String, ownerOrigin: CallerOrigin) {
        self.device = device; self.owner = owner; self.ownerOrigin = ownerOrigin
    }
    public var errorDescription: String? {
        "Busy: \(owner) (\(ownerOrigin.name)) is moving the \(device) right now. Try again when they let go."
    }
    public var json: [String: Any] { ["busy": ["device": device, "owner": owner, "origin": ownerOrigin.name]] }
}
