import Foundation
import DeviceContracts

// Presets ("looks"): a named, ordered list of hub control calls, captured from the camera's
// state and applied by calling the camera device's controls one by one. Working at the level
// of control names keeps presets independent of how each control is implemented, so new
// controls join by adding one rule to `PresetTable.rules`.

/// Any JSON value, so control arguments can be stored as Codable.
enum JSONValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(_ any: Any?) {
        switch any {
        case nil, is NSNull: self = .null
        case let n as NSNumber:
            self = CFGetTypeID(n) == CFBooleanGetTypeID() ? .bool(n.boolValue) : .number(n.doubleValue)
        case let s as String: self = .string(s)
        case let a as [Any]: self = .array(a.map { JSONValue($0) })
        case let o as [String: Any]: self = .object(o.mapValues { JSONValue($0) })
        default: self = .string(String(describing: any!))
        }
    }

    var any: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let b): return b
        case .number(let n): return n
        case .string(let s): return s
        case .array(let a): return a.map(\.any)
        case .object(let o): return o.mapValues(\.any)
        }
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .number(let n): try c.encode(n)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }
}

struct PresetCall: Codable, Equatable, Sendable {
    var control: String
    var args: [String: JSONValue]

    init(_ control: String, _ args: [String: Any]) {
        self.control = control
        self.args = args.mapValues { JSONValue($0) }
    }

    var anyArgs: [String: Any] { args.mapValues(\.any) }
}

struct CameraPreset: Codable, Equatable, Sendable {
    static let currentVersion = 1
    var version = Self.currentVersion
    var name: String
    var created: Date
    var calls: [PresetCall]

    var json: [String: Any] {
        ["name": name, "created": ISO8601DateFormatter().string(from: created),
         "calls": calls.map { ["control": $0.control, "args": $0.anyArgs] }]
    }
}

/// One entry of the capture table: the control, the arguments it produces, how to read them
/// back from the camera's state, and whether it may run during a recording.
struct PresetRule {
    let control: String
    let keys: Set<String>
    let whileRecording: Bool
    /// Returns nil when the state doesn't have what this control needs.
    let capture: ([String: Any]) -> [String: Any]?

    init(_ control: String, keys: Set<String>, whileRecording: Bool,
         _ capture: @escaping ([String: Any]) -> [String: Any]?) {
        self.control = control
        self.keys = keys
        self.whileRecording = whileRecording
        self.capture = capture
    }
}

enum PresetTable {
    /// In the order they are applied: the camera side and format first (they reset the lens),
    /// then the lens and the rest. To add a control, add a rule here.
    static let rules: [PresetRule] = [
        PresetRule("flip_camera", keys: ["to"], whileRecording: false) { s in (s["facing"] as? String).map { ["to": $0] } },
        PresetRule("set_mode", keys: ["mode"], whileRecording: false) { s in (s["mode"] as? String).map { ["mode": $0] } },
        PresetRule("set_video_format", keys: ["format"], whileRecording: false) { s in
            (s["video_format"] as? String).map { ["format": $0] }
        },
        PresetRule("set_stabilization", keys: ["on"], whileRecording: true) { s in (s["stabilization"] as? Bool).map { ["on": $0] } },
        PresetRule("set_zoom", keys: ["zoom"], whileRecording: true) { s in (s["zoom"] as? Double).map { ["zoom": $0] } },
        PresetRule("set_exposure", keys: ["mode", "iso", "shutter_seconds"], whileRecording: false) { s in
            guard let mode = s["exposure"] as? String else { return nil }
            guard mode == "manual", let iso = s["iso"] as? Double, let t = s["shutter_seconds"] as? Double else { return ["mode": "auto"] }
            return ["mode": "manual", "iso": iso, "shutter_seconds": t]
        },
        PresetRule("set_exposure_bias", keys: ["ev"], whileRecording: true) { s in
            (s["exposure_bias_ev"] as? Double).map { ["ev": $0] }
        },
        PresetRule("set_white_balance", keys: ["mode", "kelvin", "tint"], whileRecording: false) { s in
            guard let mode = s["white_balance"] as? String else { return nil }
            guard mode == "manual", let k = s["white_balance_kelvin"] as? Double, let t = s["white_balance_tint"] as? Double else {
                return ["mode": "auto"]
            }
            return ["mode": "manual", "kelvin": k, "tint": t]
        },
        // The microphone route can't change mid-take; the gain can.
        PresetRule("set_audio", keys: ["input", "stereo"], whileRecording: false) { s in
            guard let input = s["audio_input_choice"] as? String else { return nil }
            var a: [String: Any] = ["input": input]
            if let stereo = s["audio_stereo"] as? Bool { a["stereo"] = stereo }
            return a
        },
        PresetRule("set_audio", keys: ["gain"], whileRecording: true) { s in (s["audio_gain"] as? Double).map { ["gain": $0] } },
    ]

    /// Reads the preset's calls from a camera state.
    static func capture(_ state: [String: Any], rules: [PresetRule] = rules) -> [PresetCall] {
        rules.compactMap { rule in rule.capture(state).map { PresetCall(rule.control, $0) } }
    }

    /// Whether a stored call may run during a recording: some rule for that control allows it
    /// and covers all of its arguments. Calls the table doesn't know (from a newer or older
    /// app) are held back while recording, to be safe.
    static func allowedWhileRecording(_ call: PresetCall, rules: [PresetRule] = rules) -> Bool {
        let keys = Set(call.args.keys)
        return rules.contains { $0.control == call.control && $0.whileRecording && keys.isSubset(of: $0.keys) }
    }

    /// How a call is named in reports: with its arguments when one control has several rules.
    static func label(_ call: PresetCall, rules: [PresetRule] = rules) -> String {
        rules.filter { $0.control == call.control }.count > 1
            ? "\(call.control)(\(call.args.keys.sorted().joined(separator: ",")))" : call.control
    }
}


/// What applying a preset did.
struct PresetApplyReport: Equatable, Sendable {
    var applied: [String] = []
    var skipped: [String] = []
    var failed: [String: String] = [:]

    var json: [String: Any] {
        var j: [String: Any] = ["applied": applied, "skipped": skipped]
        if !failed.isEmpty { j["failed"] = failed }
        return j
    }
}

@MainActor
enum PresetRunner {
    /// Calls each control in order, through the device, the same way a client would. During a
    /// recording only the calls allowed then run; the others are reported as skipped.
    static func apply(_ preset: CameraPreset, to device: HubDevice, caller: (any DeviceCaller)? = nil) async -> PresetApplyReport {
        let recording = device.stateJSON()["recording"] as? Bool ?? false
        var report = PresetApplyReport()
        for call in preset.calls {
            let label = PresetTable.label(call)
            if recording, !PresetTable.allowedWhileRecording(call) {
                report.skipped.append(label)
                continue
            }
            do {
                _ = try await device.call(call.control, args: call.anyArgs, peer: caller)
                report.applied.append(label)
            } catch {
                report.failed[label] = error.localizedDescription
            }
        }
        return report
    }
}

/// Named presets, kept in UserDefaults.
final class CameraPresetStore: @unchecked Sendable {
    static let standard = CameraPresetStore(defaults: .standard)
    static let maxCount = 50

    private let defaults: UserDefaults
    private let key: String

    init(defaults: UserDefaults, key: String = "cameraPresets") {
        self.defaults = defaults
        self.key = key
    }

    func all() -> [CameraPreset] {
        guard let data = defaults.data(forKey: key),
              let list = try? JSONDecoder().decode([CameraPreset].self, from: data) else { return [] }
        return list.filter { $0.version <= CameraPreset.currentVersion }
    }

    func named(_ name: String) -> CameraPreset? {
        all().first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    /// Saves (or replaces, by name regardless of case).
    func save(_ preset: CameraPreset) throws {
        let name = preset.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 60 else { throw HubError("A preset needs a name of 1 to 60 characters.") }
        var list = all().filter { $0.name.caseInsensitiveCompare(name) != .orderedSame }
        guard list.count < Self.maxCount else { throw HubError("There are already \(Self.maxCount) presets. Delete one first.") }
        var p = preset
        p.name = name
        list.append(p)
        write(list)
    }

    @discardableResult
    func delete(_ name: String) -> Bool {
        let list = all()
        let kept = list.filter { $0.name.caseInsensitiveCompare(name) != .orderedSame }
        guard kept.count != list.count else { return false }
        write(kept)
        return true
    }

    private func write(_ list: [CameraPreset]) {
        if let data = try? JSONEncoder().encode(list) { defaults.set(data, forKey: key) }
    }
}
