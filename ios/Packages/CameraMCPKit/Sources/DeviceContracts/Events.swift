import Foundation

// Device events and rules: how the rig reacts to itself.
//
//   a button press (DeviceInputEvent) ─┐
//                                      ├─▶ Device Manager's rules ─▶ call(device, control, args)
//   a device event (DeviceEvent) ──────┘
//
// Devices only report what happened. They never act on another device: the Device Manager
// applies the rules the user set (or a connector's defaults), through the same `call` agents use.

/// Something that happened to a device, whoever caused it: "the camera started recording",
/// "the gimbal disconnected". Not a button press (that is a `DeviceInputEvent`).
public struct DeviceEvent: Equatable, Sendable {
    /// The device it happened to, e.g. "camera", "gimbal".
    public let device: String
    /// One of the names the device declares in `events`, e.g. "recording_started".
    public let name: String
    /// Small facts about it, e.g. ["mode": "FPV"].
    public let details: [String: String]
    public let t: Double

    public init(device: String, name: String, details: [String: String] = [:], t: Double = Date().timeIntervalSince1970) {
        self.device = device; self.name = name; self.details = details; self.t = t
    }
}

/// An event a device can report, for rule pickers and agents.
public struct EventSpec: Equatable, Sendable {
    public let name: String
    /// Shown to people: "Recording started".
    public let label: String
    public init(name: String, label: String) { self.name = name; self.label = label }
}

/// A physical control on an accessory, for rule pickers: "shutter_button:single_click".
public struct InputSpec: Equatable, Sendable {
    public let name: String
    public let label: String
    public init(name: String, label: String) { self.name = name; self.label = label }
}

/// A device that reports events. The camera, the sensors and accessories can all be one.
@MainActor
public protocol DeviceEventSource: AnyObject {
    /// The events it can report.
    var events: [EventSpec] { get }
    /// Set by the Device Manager; the device calls it once per event.
    var onEvent: ((DeviceEvent) -> Void)? { get set }
}

// MARK: - Rules

/// When something happens, do something: "when the camera starts recording, turn the light on".
public struct Rule: Codable, Equatable, Sendable, Identifiable {
    public enum TriggerKind: String, Codable, Sendable { case input, event }

    public struct Trigger: Codable, Equatable, Sendable {
        public var kind: TriggerKind
        /// The device that reports it (a device id: "gimbal", "camera").
        public var device: String
        /// The input's or the event's name.
        public var name: String
        public init(kind: TriggerKind, device: String, name: String) { self.kind = kind; self.device = device; self.name = name }
    }

    public struct Action: Codable, Equatable, Sendable {
        /// The device to call and its control, exactly as an agent would.
        public var device: String
        public var control: String
        public var args: [String: RuleValue]
        public init(device: String, control: String, args: [String: RuleValue] = [:]) {
            self.device = device; self.control = control; self.args = args
        }
    }

    /// Stable: defaults are "<connector>.<input>"; user rules get a fresh one.
    public var id: String
    public var trigger: Trigger
    public var action: Action
    public var enabled: Bool

    public init(id: String, trigger: Trigger, action: Action, enabled: Bool = true) {
        self.id = id; self.trigger = trigger; self.action = action; self.enabled = enabled
    }
}

/// A JSON-safe argument value for a rule's action.
public enum RuleValue: Codable, Equatable, Sendable {
    case bool(Bool), number(Double), text(String)

    public var any: Any {
        switch self {
        case .bool(let b): b
        case .number(let n): n
        case .text(let s): s
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else { self = .text(try c.decode(String.self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .bool(let b): try c.encode(b)
        case .number(let n): try c.encode(n)
        case .text(let s): try c.encode(s)
        }
    }
}
