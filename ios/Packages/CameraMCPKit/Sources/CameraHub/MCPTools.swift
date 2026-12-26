import DeviceContracts
import Foundation

// The agents' tools: a short, fixed list that doesn't grow with connectors.
//
//   hub_status · hub_wait_for_event · hub_rules · list_controls · device_call · job_start · job_status
//   <device>_<tool> for the built-in devices and the gimbal, one action per control:
//     camera_look, camera_capture, camera_configure, camera_format, camera_audio, camera_metadata,
//     camera_info, phone_sensors, gimbal_aim, gimbal_stop, gimbal_link
//
// Old names (`camera_take_photo`, `gimbal_move`, `call_control`…) keep working when called,
// but aren't listed: saved configs and permission lists use them.

extension MCPEndpoint {
    /// The longest `hub_wait_for_event` waits (clients give a call about 60 s to start answering).
    public static let maxWait = 50.0

    // MARK: - Instructions

    /// What an agent is told when it connects. Without a gimbal on the hub, nothing about one.
    /// `gimbalTitle`: the gimbal's name, as its connector gives it.
    public static func instructions(gimbalTitle: String?) -> String {
        let intro: String
        if let title = gimbalTitle {
            intro = """
            CameraMCP is a camera app running on an iPhone, and the hub for accessories connected to it. \
            Right now that means the phone's own camera ("camera"), its motion sensors ("phone") and, when \
            connected, an \(title) gimbal the phone is mounted on ("gimbal").
            """
        } else {
            intro = """
            CameraMCP is a camera app running on an iPhone, and the hub for what is connected to it. \
            Right now that means the phone's own camera ("camera") and its motion sensors ("phone").
            """
        }
        let camera = """
        Start with hub_status to see what is connected and its current state. Each camera_* tool takes an \
        action: camera_look (snapshot, meter, monitor…), camera_capture (take_photo, start_recording…), \
        camera_configure (exposure, white balance, focus, zoom, torch), camera_format, camera_audio, \
        camera_metadata and camera_info. They only work while the CameraMCP app is open on its camera \
        screen. camera_look with action snapshot returns a picture of what the camera sees right now: look \
        before you change something, and again after, to check the result.
        """
        let gimbal = """
        gimbal_aim moves the gimbal (actions move, point_at, level, recenter, flip, orientation, angles): \
        pan + is right, tilt + is up, and every move reports the angles it ended at, so make a short move \
        first and read the result before a long one. gimbal_stop halts everything. The gimbal's angles are \
        its own motor angles, measured from its pan axis, which usually leans: phone_sensors with action \
        motion (and the camera block in every gimbal reply) says where the camera really points and whether \
        the horizon is level, and gimbal_aim with action level uses that to make the shot truly level. When \
        a person is steering the gimbal, moves answer busy: wait for them to let go.
        """
        let phone = "phone_sensors with action motion says where the camera really points and whether the horizon is level."
        let rest = """
        hub_wait_for_event waits for something to happen (a recording stopped, a photo saved…). \
        job_start runs a long control in the background; job_status checks on it. Accessories without \
        tools of their own, and every low-level control, are reachable too: list_controls shows them all \
        and device_call runs any one by name.
        """
        return [intro, gimbalTitle == nil ? camera + " " + phone : camera, gimbalTitle == nil ? nil : gimbal, rest]
            .compactMap { $0 }.joined(separator: "\n\n")
    }

    // MARK: - The list

    /// The devices that get tools of their own: the built-in ones and the gimbal. Every other
    /// accessory is reached through `device_call`.
    private var toolDevices: [HubDevice] {
        hub.devices.filter { d in !(d is any Accessory) || (hub.gimbalEnabled && d === hub.gimbal) }
    }

    /// A device's grouped tools, in the order their first action is listed.
    private func groups(_ d: HubDevice) -> [(tool: String, controls: [ControlSpec])] {
        var order: [String] = []
        var members: [String: [ControlSpec]] = [:]
        for c in d.controls where c.agent {
            let tool = c.tool ?? c.name   // an agent control with no group: a tool of its own
            if members[tool] == nil { order.append(tool) }
            members[tool, default: []].append(c)
        }
        return order.map { ($0, members[$0] ?? []) }
    }

    public func tools() -> [[String: Any]] {
        // The example device for the fixed tools: the gimbal when it is on; otherwise the phone.
        let other = hub.gimbalEnabled ? "gimbal" : "phone"
        let deviceParam: [String: Any] = ["type": "string", "description": "Device id, e.g. \"camera\" or \"\(other)\"."]
        var out: [[String: Any]] = [
            Self.tool("hub_status", "Hub status",
                      "Everything at a glance: the devices on the hub (camera, \(other)) with their current state, which controllers are "
                        + "connected, who is moving what, the rules the rig follows, and the newest event number for hub_wait_for_event.",
                      ["type": "object", "properties": [String: Any]()], readOnly: true),
            Self.tool("hub_wait_for_event", "Wait for an event",
                      "Wait until something happens on the rig, up to \(Int(Self.maxWait)) s: the camera starts or stops recording, a photo "
                        + "or video is saved, the mode changes, storage runs low, the phone runs hot, an accessory connects or disconnects, a "
                        + "job finishes. Returns the events after `after` (pass back the `cursor` it returns to wait for the next ones).",
                      ["type": "object", "properties": [
                        "after": ["type": "integer", "description": "Only events after this number. Leave out to wait for the next new one."],
                        "device": ["type": "string", "description": "Only this device's events, e.g. \"camera\"."],
                        "name": ["type": "string", "description": "Only this event, e.g. \"recording_stopped\"."],
                        "timeout": ["type": "number", "minimum": 0, "maximum": Self.maxWait,
                                    "description": "Seconds to wait. Default 30."]]], readOnly: true),
            Self.tool("hub_rules", "Rules",
                      "What the rig does by itself: when an input (a button) or an event happens, run a device's control. "
                        + "list shows the rules; triggers shows what can start one; set adds a rule or replaces the one with its id "
                        + "(owner access only); remove deletes one, or puts an edited default back.",
                      ["type": "object", "properties": [
                        "action": ["type": "string", "enum": ["list", "triggers", "set", "remove"]],
                        "id": ["type": "string", "description": "set: the rule to replace (leave out for a new one). remove: the rule."],
                        "when": ["type": "object", "description": "set: {kind: \"input\" or \"event\", device, name}, one of triggers.",
                                 "properties": ["kind": ["type": "string", "enum": ["input", "event"]],
                                                "device": ["type": "string"], "name": ["type": "string"]]],
                        "do": ["type": "object", "description": "set: {device, control, args}: any control, as device_call takes it.",
                               "properties": ["device": ["type": "string"], "control": ["type": "string"], "args": ["type": "object"]]],
                        "enabled": ["type": "boolean", "description": "set: false keeps the rule but turns it off. Default true."]],
                       "required": ["action"]], readOnly: false),
            Self.tool("list_controls", "List controls",
                      "List every control of every device (or of one device), with its parameters. Includes the accessories and "
                        + "low-level controls that have no tool of their own.",
                      ["type": "object", "properties": ["device": ["type": "string", "description": "Device id, e.g. \"camera\" or \"\(other)\". Leave out for all."]]],
                      readOnly: true),
            Self.tool("device_call", "Call a control",
                      "Run any control from list_controls by name, on any device.",
                      ["type": "object",
                       "properties": ["device": deviceParam,
                                      "control": ["type": "string", "description": "Control name from list_controls."],
                                      "args": ["type": "object", "description": "The control's parameters, by name."]],
                       "required": ["device", "control"]], readOnly: false),
            Self.tool("job_start", "Start a job",
                      "Run a control in the background and answer at once with a job id: for work that may take longer than one call "
                        + "should (a long point_at or level, measuring height). Check it with job_status, or wait for its job_finished "
                        + "event with hub_wait_for_event.",
                      ["type": "object",
                       "properties": ["device": deviceParam,
                                      "control": ["type": "string", "description": "Control name from list_controls."],
                                      "args": ["type": "object", "description": "The control's parameters, by name."]],
                       "required": ["device", "control"]], readOnly: false),
            Self.tool("job_status", "Job status",
                      "A job's state (running, done, failed) and its result once done. Can wait for it to finish.",
                      ["type": "object",
                       "properties": ["job": ["type": "string", "description": "The id job_start gave. Leave out to list the recent jobs."],
                                      "wait": ["type": "number", "minimum": 0, "maximum": Self.maxWait,
                                               "description": "Seconds to wait for it to finish. Default 0."]]], readOnly: true),
        ]
        for d in toolDevices {
            for g in groups(d) { out.append(Self.groupedTool(d, g.tool, g.controls)) }
        }
        return out
    }

    /// One tool for a group of a device's controls: an `action` picks the control, and its
    /// parameters sit next to it. A group of one is that control's own schema.
    static func groupedTool(_ d: HubDevice, _ tool: String, _ controls: [ControlSpec]) -> [String: Any] {
        let name = "\(d.id)_\(tool)"
        let readOnly = controls.allSatisfy(\.readOnly)
        if controls.count == 1, let c = controls.first {
            return Self.tool(name, "\(d.title): \(c.label)", c.desc.isEmpty ? c.label : c.desc, c.inputSchema, readOnly: readOnly)
        }
        var properties: [String: Any] = [
            "action": ["type": "string", "enum": controls.map(\.name), "description": "What to do; see the list in the description."],
        ]
        var order: [String] = []
        var uses: [String: [(action: String, param: ParamSpec)]] = [:]
        for c in controls {
            for p in c.params {
                if uses[p.name] == nil { order.append(p.name) }
                uses[p.name, default: []].append((c.name, p))
            }
        }
        for pname in order {
            let list = uses[pname] ?? []
            var schema = list[0].param.schema
            let sameShape = list.allSatisfy { NSDictionary(dictionary: $0.param.schema.filter { $0.key != "description" })
                .isEqual(to: list[0].param.schema.filter { $0.key != "description" }) }
            let texts = list.map { u -> String in
                let d = u.param.schema["description"] as? String ?? ""
                return d.isEmpty ? u.action : "\(u.action): \(d)"
            }
            if !sameShape { schema = [:] }   // types differ by action: the description says which
            schema["description"] = (Set(list.map { $0.param.schema["description"] as? String ?? "" }).count == 1 && sameShape)
                ? "For \(list.map(\.action).joined(separator: ", "))." + ((list[0].param.schema["description"] as? String).map { " " + $0 } ?? "")
                : texts.joined(separator: " · ")
            properties[pname] = schema
        }
        let actions = controls.map { c -> String in
            let required = c.params.filter(\.required).map(\.name)
            return "- \(c.name)" + (required.isEmpty ? "" : " (needs \(required.joined(separator: ", ")))")
                + ": " + (c.desc.isEmpty ? c.label : c.desc)
        }.joined(separator: "\n")
        let description = "\(d.title): \(controls.map { $0.label.lowercased() }.joined(separator: ", ")). Actions:\n" + actions
        return Self.tool(name, "\(d.title): \(tool)", description,
                         ["type": "object", "properties": properties, "required": ["action"]], readOnly: readOnly)
    }

    static func tool(_ name: String, _ title: String, _ description: String, _ schema: [String: Any], readOnly: Bool) -> [String: Any] {
        ["name": name, "title": title, "description": description, "inputSchema": schema,
         "annotations": ["title": title, "readOnlyHint": readOnly]]
    }

    // MARK: - Running one

    func run(_ name: String, _ args: [String: Any], peer: HubPeer) async throws -> [String: Any] {
        switch name {
        case "hub_status":
            try AccessPolicy.check(peer.grant, .read, name)
            var s = hub.statusJSON(for: peer.grant)
            s["events_cursor"] = hub.events.cursor
            return s
        case "hub_wait_for_event":
            try AccessPolicy.check(peer.grant, .read, name)
            return await waitForEvent(args)
        case "hub_rules":
            return try rules(args, peer: peer)
        case "list_controls":
            try AccessPolicy.check(peer.grant, .read, name)
            let only = args.str("device")
            let chosen = hub.devices.filter { only.isEmpty || $0.id == only }
            guard !chosen.isEmpty else { throw HubError("No device \"\(only)\". Devices: \(hub.devices.map(\.id).joined(separator: ", ")).") }
            return ["devices": chosen.map { ["id": $0.id, "title": $0.title, "controls": $0.controls.map(\.json)] }]
        case "device_call", "call_control":   // call_control: the old name
            return try await hub.call(device: args.str("device"), control: args.str("control"),
                                      args: args["args"] as? [String: Any] ?? [:], peer: peer)
        case "job_start":
            return try startJob(args, peer: peer)
        case "job_status":
            try AccessPolicy.check(peer.grant, .read, name)
            let admin = peer.grant.scope == .admin
            guard args.has("job") else { return ["jobs": jobs.visible(to: peer.id, admin: admin).reversed().map(\.json)] }
            let job = try await jobs.status(args.str("job"), wait: min(Self.maxWait, args.num("wait", 0)), caller: peer.id, admin: admin)
            var out = job.json
            if var result = out["result"] as? [String: Any], let image = result.removeValue(forKey: HubImage.key) {
                out["result"] = result
                out[HubImage.key] = image
            }
            return out
        default:
            break
        }
        // A grouped tool: the action names the control.
        for d in toolDevices {
            for g in groups(d) where "\(d.id)_\(g.tool)" == name {
                let action = g.controls.count == 1 ? g.controls[0].name : args.str("action")
                guard g.controls.contains(where: { $0.name == action }) else {
                    throw HubError("\(name) needs an action: one of \(g.controls.map(\.name).joined(separator: ", ")).")
                }
                var rest = args
                rest.removeValue(forKey: "action")
                return try await hub.call(device: d.id, control: action, args: rest, peer: peer)
            }
        }
        // An old name, `<device>_<control>`: still works, for saved configs.
        for d in hub.devices where name.hasPrefix(d.id + "_") {
            let control = String(name.dropFirst(d.id.count + 1))
            if d.controls.contains(where: { $0.name == control && $0.agent }) {
                return try await hub.call(device: d.id, control: control, args: args, peer: peer)
            }
        }
        throw HubError("Unknown tool \"\(name)\".")
    }

    private func waitForEvent(_ args: [String: Any]) async -> [String: Any] {
        let after = args.has("after") ? args.int("after") : hub.events.cursor
        let device = args.str("device"), name = args.str("name")
        let timeout = max(0, min(Self.maxWait, args.num("timeout", 30)))
        let found = await hub.events.wait(after: after, timeout: timeout) { e in
            (device.isEmpty || e.device == device) && (name.isEmpty || e.name == name)
        }
        return ["events": found.map(\.json), "cursor": found.last?.seq ?? max(after, 0), "timed_out": found.isEmpty]
    }

    private func rules(_ args: [String: Any], peer: HubPeer) throws -> [String: Any] {
        let action = args.str("action", "list")
        let directory = hub.directory
        switch action {
        case "list":
            try AccessPolicy.check(peer.grant, .read, "hub_rules list")
            return ["rules": directory.rulesJSON, "paused": directory.rulesPaused]
        case "triggers":
            try AccessPolicy.check(peer.grant, .read, "hub_rules triggers")
            return ["triggers": directory.triggersJSON]
        case "set":
            try AccessPolicy.check(peer.grant, .admin, "hub_rules set")
            let rule = try Self.rule(from: args, directory: directory)
            try directory.setRule(rule)
            hub.note("\(peer.label) set rule \(rule.id).")
            return ["set": rule.id, "rules": directory.rulesJSON]
        case "remove":
            try AccessPolicy.check(peer.grant, .admin, "hub_rules remove")
            let id = args.str("id")
            guard !id.isEmpty else { throw HubError("remove needs the rule's id (see list).") }
            try directory.removeRule(id)
            hub.note("\(peer.label) removed rule \(id).")
            return ["removed": id, "rules": directory.rulesJSON]
        default:
            throw HubError("hub_rules action is one of list, triggers, set, remove.")
        }
    }

    /// A rule from an agent's arguments, checked against what the rig really offers.
    static func rule(from args: [String: Any], directory: any DeviceDirectory) throws -> Rule {
        let when = args["when"] as? [String: Any] ?? [:]
        let todo = args["do"] as? [String: Any] ?? [:]
        guard let kind = Rule.TriggerKind(rawValue: when.str("kind")) else {
            throw HubError("when.kind is \"input\" (a button) or \"event\". See hub_rules triggers.")
        }
        let trigger = Rule.Trigger(kind: kind, device: when.str("device"), name: when.str("name"))
        guard directory.triggersJSON.contains(where: {
            $0.str("kind") == kind.rawValue && $0.str("device") == trigger.device && $0.str("name") == trigger.name
        }) else {
            throw HubError("No trigger \(kind.rawValue) \"\(trigger.device)\" \"\(trigger.name)\". See hub_rules triggers.")
        }
        let device = todo.str("device"), control = todo.str("control")
        guard let d = directory.device(device), d.controls.contains(where: { $0.name == control }) else {
            throw HubError("No control \"\(control)\" on \"\(device)\". See list_controls.")
        }
        var ruleArgs: [String: RuleValue] = [:]
        for (k, v) in todo["args"] as? [String: Any] ?? [:] {
            switch v {
            case let n as NSNumber where CFGetTypeID(n) == CFBooleanGetTypeID(): ruleArgs[k] = .bool(n.boolValue)
            case let n as NSNumber: ruleArgs[k] = .number(n.doubleValue)
            case let s as String: ruleArgs[k] = .text(s)
            default: throw HubError("Rule arguments are numbers, true/false or text (\(k) isn't).")
            }
        }
        let id = args.str("id").isEmpty ? "agent.\(UUID().uuidString.prefix(8).lowercased())" : args.str("id")
        return Rule(id: id, trigger: trigger, action: .init(device: device, control: control, args: ruleArgs),
                    enabled: args.has("enabled") ? args.bool("enabled") : true)
    }

    private func startJob(_ args: [String: Any], peer: HubPeer) throws -> [String: Any] {
        let device = args.str("device"), control = args.str("control")
        guard let d = hub.device(device), let spec = d.controls.first(where: { $0.name == control }) else {
            throw HubError("No control \"\(control)\" on \"\(device)\". See list_controls.")
        }
        // Refused now rather than later; checked again when it runs.
        try AccessPolicy.check(peer.grant, AccessPolicy.scope(for: spec), "\(device) \(control)")
        let callArgs = args["args"] as? [String: Any] ?? [:]
        let hub = self.hub
        let id = jobs.start("\(device) \(control)", owner: peer.id) {
            try await hub.call(device: device, control: control, args: callArgs, peer: peer)
        }
        return ["job": id, "state": "running", "events_cursor": hub.events.cursor,
                "note": "Check it with job_status, or wait for its job_finished event with hub_wait_for_event."]
    }
}
