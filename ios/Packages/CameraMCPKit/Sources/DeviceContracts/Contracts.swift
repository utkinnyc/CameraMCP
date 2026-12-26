import Foundation

/// An error whose text is shown as-is to whoever asked: the Lab page, the app, an agent.
public struct HubError: LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// One input of a control. Serialises to the Lab's catalog shape (`json`) and to a JSON
/// Schema property for MCP tools (`schema`).
public struct ParamSpec {
    public enum Kind {
        case number, integer, bool, text
        case choice([String])
    }

    public var name: String
    public var kind: Kind = .number
    public var defaultValue: Any? = 0
    public var min: Double?
    public var max: Double?
    public var step: Double = 1
    public var options: [(value: Int, label: String)]?
    public var unit = ""
    public var desc = ""
    public var required = false

    public init(name: String, kind: Kind = .number, defaultValue: Any? = 0, min: Double? = nil, max: Double? = nil,
                step: Double = 1, options: [(value: Int, label: String)]? = nil, unit: String = "", desc: String = "",
                required: Bool = false) {
        self.name = name; self.kind = kind; self.defaultValue = defaultValue; self.min = min; self.max = max
        self.step = step; self.options = options; self.unit = unit; self.desc = desc; self.required = required
    }

    public static func num(_ name: String, _ def: Double, _ lo: Double? = nil, _ hi: Double? = nil, _ step: Double = 1,
                    unit: String = "", desc: String = "", required: Bool = false) -> ParamSpec {
        ParamSpec(name: name, kind: .number, defaultValue: def, min: lo, max: hi, step: step, unit: unit, desc: desc, required: required)
    }

    public static func int(_ name: String, _ def: Int, _ lo: Double? = nil, _ hi: Double? = nil,
                    unit: String = "", desc: String = "", required: Bool = false) -> ParamSpec {
        ParamSpec(name: name, kind: .integer, defaultValue: def, min: lo, max: hi, step: 1, unit: unit, desc: desc, required: required)
    }

    public static func text(_ name: String, _ def: String = "", desc: String = "") -> ParamSpec {
        ParamSpec(name: name, kind: .text, defaultValue: def, desc: desc)
    }

    public static func bool(_ name: String, desc: String = "", required: Bool = true) -> ParamSpec {
        ParamSpec(name: name, kind: .bool, defaultValue: required ? nil : false, desc: desc, required: required)
    }

    public static func choice(_ name: String, _ values: [String], desc: String = "") -> ParamSpec {
        ParamSpec(name: name, kind: .choice(values), defaultValue: nil, desc: desc, required: true)
    }

    public static func options(_ name: String, _ def: Int, _ options: [(value: Int, label: String)]) -> ParamSpec {
        ParamSpec(name: name, kind: .integer, defaultValue: def, options: options)
    }

    private var typeName: String {
        switch kind {
        case .number: "number"
        case .integer: "integer"
        case .bool: "boolean"
        case .text: "string"
        case .choice: "choice"
        }
    }

    public var json: [String: Any] {
        var j: [String: Any] = [
            "name": name, "type": typeName, "default": defaultValue ?? NSNull(),
            "min": min ?? NSNull(), "max": max ?? NSNull(), "step": step,
            "options": options.map { $0.map { [$0.value, $0.label] as [Any] } } ?? NSNull(),
            "unit": unit, "desc": desc,
        ]
        if case .choice(let values) = kind { j["choices"] = values }
        return j
    }

    public var schema: [String: Any] {
        var s: [String: Any] = [:]
        switch kind {
        case .number: s["type"] = "number"
        case .integer: s["type"] = "integer"
        case .bool: s["type"] = "boolean"
        case .text: s["type"] = "string"
        case .choice(let values): s["type"] = "string"; s["enum"] = values
        }
        if let min { s["minimum"] = min }
        if let max { s["maximum"] = max }
        var d = desc
        if !unit.isEmpty { d += d.isEmpty ? "Unit: \(unit)." : " Unit: \(unit)." }
        if let options { d += (d.isEmpty ? "" : " ") + "Values: " + options.map { "\($0.value) = \($0.label)" }.joined(separator: ", ") + "." }
        if !required, let def = defaultValue, !(def is NSNull) { d += (d.isEmpty ? "" : " ") + "Default \(def)." }
        if !d.isEmpty { s["description"] = d }
        return s
    }
}

/// One thing a device can do. Defined once, then offered everywhere: the Lab page's command
/// list, the phone's own screens, and (when `agent` is set) as its own MCP tool.
public struct ControlSpec {
    public var name: String
    public var group: String
    public var label: String
    public var desc = ""
    public var params: [ParamSpec] = []
    /// The Lab asks "what did it physically do?" after sending it.
    public var observe = false
    /// Re-sent every 100 ms for `duration` seconds.
    public var repeats = false
    /// Offered to agents as its own tool, named `<device>_<name>`.
    public var agent = false
    /// Listed in the Lab page's command catalog.
    public var lab = true
    /// Reads state without changing anything.
    public var readOnly = false
    /// Physically moves the device (a gimbal's motors), or, for a built-in device such as the
    /// phone's sensors, the gimbal it sits on. One caller at a time may move a device: the
    /// Device Manager's motion lease decides who, a person before an agent.
    public var motion = false
    /// A low-level device command (raw frames, stored settings, protocol queries): for the
    /// owner's own protocol work, never for remotes or agents with ordinary access.
    public var raw = false
    /// The agents' tool this control is one action of, e.g. "configure" → `camera_configure`.
    /// Related controls share one tool, so the tool list stays short. nil: no grouped tool
    /// (still reachable with `device_call`).
    public var tool: String?

    public init(name: String, group: String, label: String, desc: String = "", params: [ParamSpec] = [],
                observe: Bool = false, repeats: Bool = false, agent: Bool = false, lab: Bool = true, readOnly: Bool = false,
                motion: Bool = false, raw: Bool = false) {
        self.name = name; self.group = group; self.label = label; self.desc = desc; self.params = params
        self.observe = observe; self.repeats = repeats; self.agent = agent; self.lab = lab; self.readOnly = readOnly
        self.motion = motion
        self.raw = raw
    }

    public var json: [String: Any] {
        var j: [String: Any] = ["name": name, "group": group, "label": label, "desc": desc,
                                "observe": observe, "agent": agent, "read_only": readOnly]
        if !params.isEmpty { j["params"] = params.map(\.json) }
        if repeats { j["repeat"] = true }
        if motion { j["motion"] = true }
        if raw { j["raw"] = true }
        if let tool { j["tool"] = tool }
        return j
    }

    /// The same control as one action of the agents' `tool`.
    public func inTool(_ tool: String?) -> ControlSpec {
        var c = self
        c.tool = tool
        return c
    }

    public var inputSchema: [String: Any] {
        var schema: [String: Any] = [
            "type": "object",
            "properties": Dictionary(uniqueKeysWithValues: params.map { ($0.name, $0.schema) }),
        ]
        let required = params.filter(\.required).map(\.name)
        if !required.isEmpty { schema["required"] = required }
        return schema
    }
}

/// Something the hub can control: the phone's camera, a gimbal, a light… Built-in devices and
/// every connector implement it; nothing here names a vendor.
/// A driver lists its controls once; the hub exposes them to every connected controller.
@MainActor
public protocol HubDevice: AnyObject {
    /// Stable id, also the prefix of its MCP tools: "camera", "gimbal".
    var id: String { get }
    var kind: String { get }
    var title: String { get }
    var controls: [ControlSpec] { get }
    /// Everything worth knowing right now, JSON-safe.
    func stateJSON() -> [String: Any]
    func call(_ name: String, args: [String: Any], peer: (any DeviceCaller)?) async throws -> [String: Any]
}

extension HubDevice {
    public var descriptorJSON: [String: Any] {
        ["id": id, "kind": kind, "title": title, "controls": controls.map(\.json), "state": stateJSON()]
    }
}

// MARK: - Reading loosely typed arguments (JSON from a page, the app or an agent)

extension Dictionary where Key == String, Value == Any {
    public func num(_ key: String, _ fallback: Double = 0) -> Double {
        switch self[key] {
        case let n as NSNumber: n.doubleValue.isFinite ? n.doubleValue : fallback
        case let s as String: Double(s.trimmingCharacters(in: .whitespaces)) ?? fallback
        default: fallback
        }
    }

    public func int(_ key: String, _ fallback: Int = 0) -> Int {
        let v = num(key, Double(fallback)).rounded()
        return Int(Swift.max(-2_000_000_000, Swift.min(2_000_000_000, v)))
    }

    public func bool(_ key: String, _ fallback: Bool = false) -> Bool {
        switch self[key] {
        case let n as NSNumber: n.boolValue
        case let s as String: ["1", "true", "on", "yes"].contains(s.lowercased())
        default: fallback
        }
    }

    public func str(_ key: String, _ fallback: String = "") -> String {
        switch self[key] {
        case let s as String: s
        case let n as NSNumber: n.stringValue
        default: fallback
        }
    }

    public func has(_ key: String) -> Bool {
        guard let v = self[key] else { return false }
        return !(v is NSNull)
    }
}

/// A control can return a picture next to its JSON: it puts the JPEG bytes under this key.
/// MCP sends it as an image; other transports replace it with a URL.
public enum HubImage {
    public static let key = "_jpeg"
}

public enum JSONText {
    public static func encode(_ object: Any, pretty: Bool = false) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object,
                                                     options: pretty ? [.prettyPrinted, .sortedKeys] : [.sortedKeys]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    public static func object(_ text: String) -> [String: Any]? {
        guard let data = text.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}
