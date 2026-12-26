import DeviceContracts
import Foundation

// The rig reacting to itself: when an input or an event happens, run a device's control.
//
//   button press  ─┐                        ┌─ camera shutter / zoom / lens: straight to the
//                  ├─▶ rules (user > default)┤   camera engine (fast, no hub)
//   device event  ─┘                        └─ anything else: call(device, control, args),
//                                               the same path an agent's call takes
//
// Defaults come from each connector's manifest (its button bindings), so nothing changes until
// the user edits a rule. Connectors never learn about each other.

/// Where the user's rules are kept.
@MainActor
protocol RuleStore: AnyObject {
    func load() -> [Rule]
    func save(_ rules: [Rule])
}

@MainActor
final class MemoryRuleStore: RuleStore {
    private var rules: [Rule] = []
    func load() -> [Rule] { rules }
    func save(_ rules: [Rule]) { self.rules = rules }
}

/// The app's store: a versioned JSON list in UserDefaults.
@MainActor
final class DefaultsRuleStore: RuleStore {
    static let key = "rules.user.v1"
    func load() -> [Rule] {
        guard let data = UserDefaults.standard.data(forKey: Self.key) else { return [] }
        return (try? JSONDecoder().decode([Rule].self, from: data)) ?? []
    }
    func save(_ rules: [Rule]) {
        UserDefaults.standard.set(try? JSONEncoder().encode(rules), forKey: Self.key)
    }
}

/// Who a rule's action is from, in logs and "who set this" labels.
@MainActor
final class RuleCaller: DeviceCaller {
    let id: String
    var label: String { "Rule" }
    var origin: CallerOrigin { .automation }
    var att: Double?
    init(rule: String) { id = "rule:\(rule)" }
    func countCommand(_ what: String, at t: Double) {}
}

extension DeviceManager {
    /// Loop guard: more than this many rule runs inside `loopWindow` seconds pauses all rules
    /// for `loopPause` seconds (A turns B on, B's event turns A off, …).
    static let loopLimit = 8
    static let loopWindow = 2.0
    static let loopPause = 5.0

    /// The connectors' defaults: each manifest binding as a rule on its accessory (those on).
    var defaultRules: [Rule] {
        accessories.filter(\.enabled).flatMap { a in
            a.manifest.defaultBindings.sorted { $0.key < $1.key }.map { label, action in
                Rule(id: "\(a.manifest.id).\(label)",
                     trigger: .init(kind: .input, device: a.id, name: label),
                     action: .init(device: "camera", control: action))
            }
        }
    }

    /// What runs: the defaults, each replaced by the user's edit with the same id, then the
    /// user's own rules.
    var rules: [Rule] {
        let edits = Dictionary(userRules.map { ($0.id, $0) }, uniquingKeysWith: { _, b in b })
        let defaults = defaultRules
        let defaultIds = Set(defaults.map(\.id))
        return defaults.map { edits[$0.id] ?? $0 } + userRules.filter { !defaultIds.contains($0.id) }
    }

    /// Add a rule or replace the one with its id (a default edited, or switched off).
    func setRule(_ rule: Rule) {
        userRules.removeAll { $0.id == rule.id }
        userRules.append(rule)
        ruleStore.save(userRules)
    }

    /// Remove the user's rule, or put an edited default back as it was.
    func removeRule(_ id: String) {
        userRules.removeAll { $0.id == id }
        ruleStore.save(userRules)
    }

    func resetRules() {
        userRules = []
        ruleStore.save(userRules)
    }

    var rulesPaused: Bool { Date().timeIntervalSince1970 < rulesPausedUntil }

    /// Run every enabled rule that `kind`/`device`/`name` triggers. Answers the first camera
    /// input action it ran (shutter, zoom, lens) for the screen to flash.
    func runRules(_ kind: Rule.TriggerKind, device: String, name: String) -> CameraInputAction? {
        let matching = rules.filter {
            $0.enabled && $0.trigger.kind == kind && $0.trigger.device == device && $0.trigger.name == name
        }
        guard !matching.isEmpty else { return nil }
        let now = Date().timeIntervalSince1970
        guard now >= rulesPausedUntil else { return nil }
        recentRuleRuns = recentRuleRuns.filter { now - $0 < Self.loopWindow } + [now]
        if recentRuleRuns.count > Self.loopLimit {
            pauseRules(until: now + Self.loopPause)
            recentRuleRuns = []
            hub?.note("Rules paused for \(Int(Self.loopPause)) s: they kept triggering each other.", level: "warn")
            onBinding?("Rules paused")
            return nil
        }
        var shown: CameraInputAction?
        for rule in matching {
            if let direct = runDirect(rule.action) {
                shown = shown ?? direct
            } else {
                let action = rule.action
                let caller = RuleCaller(rule: rule.id)
                Task { [weak self] in
                    guard let self else { return }
                    do {
                        _ = try await self.call(device: action.device, control: action.control,
                                                args: action.args.mapValues(\.any), peer: caller)
                        self.onBinding?(self.describe(action))
                    } catch {
                        self.hub?.note("Rule \(rule.id): \(error.localizedDescription)", level: "error")
                    }
                }
            }
        }
        return shown
    }

    /// The camera's button actions go straight to the engine, as the screen's own buttons do.
    private func runDirect(_ action: Rule.Action) -> CameraInputAction? {
        guard action.device == "camera", action.args.isEmpty, let a = CameraInputAction(binding: action.control),
              cameraInput(a, requireReady: false) else { return nil }
        onBinding?(a.shown)
        return a
    }

    // MARK: - Describing (Settings, hub_status)

    /// "Gimbal · Shutter button", "Camera · Recording started".
    func describe(_ trigger: Rule.Trigger) -> String {
        let d = device(trigger.device) ?? accessories.first { $0.id == trigger.device }
        let title = d?.title ?? trigger.device
        let label: String
        switch trigger.kind {
        case .input:
            label = (d as? any Accessory)?.manifest.inputs.first { $0.name == trigger.name }?.label ?? trigger.name
        case .event:
            label = (d as? any DeviceEventSource)?.events.first { $0.name == trigger.name }?.label ?? trigger.name
        }
        return "\(title) · \(label)"
    }

    /// "Camera · Shutter", "Demo Light · Power (on)".
    func describe(_ action: Rule.Action) -> String {
        let d = device(action.device) ?? accessories.first { $0.id == action.device }
        let label = d?.controls.first { $0.name == action.control }?.label ?? action.control
        let args = action.args.sorted { $0.key < $1.key }.map { "\($0.value.any)" }.joined(separator: ", ")
        return "\(d?.title ?? action.device) · \(label)" + (args.isEmpty ? "" : " (\(args))")
    }

    /// The rules as agents read them (hub_status), for devices on the list. Read-only for agents
    /// for now.
    var rulesJSON: [[String: Any]] {
        rules.filter { device($0.trigger.device) != nil && device($0.action.device) != nil }.map { r in
            ["id": r.id, "enabled": r.enabled, "when": describe(r.trigger), "do": describe(r.action),
             "trigger": ["kind": r.trigger.kind.rawValue, "device": r.trigger.device, "name": r.trigger.name],
             "action": ["device": r.action.device, "control": r.action.control,
                        "args": r.action.args.mapValues(\.any)] as [String: Any]]
        }
    }

    /// Every trigger the rig offers right now: accessories' inputs and every device's events.
    var availableTriggers: [(trigger: Rule.Trigger, label: String)] {
        var out: [(Rule.Trigger, String)] = []
        for a in accessories where a.enabled {
            for i in a.manifest.inputs { out.append((.init(kind: .input, device: a.id, name: i.name), "\(a.title) · \(i.label)")) }
        }
        for d in devices {
            guard let source = d as? any DeviceEventSource else { continue }
            for e in source.events { out.append((.init(kind: .event, device: d.id, name: e.name), "\(d.title) · \(e.label)")) }
        }
        return out
    }
}
