import DeviceContracts
import SwiftUI

/// Settings › Buttons & automations: what each accessory's controls do, and what the rig does by
/// itself. Plain on purpose (the design pass comes later). Rules come from the Device Manager:
/// the connectors' defaults plus the user's edits.
struct RulesSection: View {
    @Environment(AppModel.self) private var model
    @State private var adding = false

    var body: some View {
        @Bindable var model = model
        let dm = model.devices
        Section {
            if !dm.accessories.filter(\.enabled).isEmpty {
                Toggle("Accessory buttons control the camera", isOn: $model.gimbalButtonsDriveCamera)
            }
            Toggle("Automations", isOn: $model.automationsOn)
            ForEach(dm.rules) { rule in
                RuleRow(rule: rule, edited: dm.userRules.contains { $0.id == rule.id },
                        isDefault: dm.defaultRules.contains { $0.id == rule.id })
            }
            Button("Add a rule…") { adding = true }
        } header: { Text("Buttons & automations") } footer: {
            Text(dm.rulesPaused ? "Rules are paused for a few seconds: they kept triggering each other."
                 : "A rule runs a device's control when a button is pressed or something happens, e.g. turn a light on when recording starts. Swipe to remove or reset one.")
        }
        .sheet(isPresented: $adding) { RuleEditor().environment(model) }
    }
}

private struct RuleRow: View {
    @Environment(AppModel.self) private var model
    let rule: Rule
    let edited: Bool
    let isDefault: Bool

    var body: some View {
        let dm = model.devices
        Toggle(isOn: Binding(get: { rule.enabled }, set: { on in
            var r = rule
            r.enabled = on
            dm.setRule(r)
        })) {
            VStack(alignment: .leading, spacing: 2) {
                Text(dm.describe(rule.trigger).cameraDisplayText).font(.callout)
                Text("→ " + dm.describe(rule.action).cameraDisplayText).font(.footnote).foregroundStyle(Theme.muted)
            }
        }
        .swipeActions {
            if edited {
                Button(isDefault ? "Reset" : "Remove", role: isDefault ? nil : .destructive) { dm.removeRule(rule.id) }
            }
        }
    }
}

/// Pick a trigger, a device and one of its controls (and its arguments).
private struct RuleEditor: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var triggerIndex = 0
    @State private var deviceId = "camera"
    @State private var controlName = ""
    @State private var args: [String: RuleValue] = [:]

    var body: some View {
        let dm = model.devices
        let triggers = dm.availableTriggers
        let targets = dm.devices.filter { !actionControls($0).isEmpty }
        let target = dm.device(deviceId)
        let controls = target.map(actionControls) ?? []
        let control = controls.first { $0.name == controlName }
        NavigationStack {
            Form {
                Section("When") {
                    Picker("Trigger", selection: $triggerIndex) {
                        ForEach(triggers.indices, id: \.self) { i in Text(triggers[i].label.cameraDisplayText).tag(i) }
                    }
                }
                Section("Do") {
                    Picker("Device", selection: $deviceId) {
                        ForEach(targets, id: \.id) { d in Text(d.title.cameraDisplayText).tag(d.id) }
                    }
                    Picker("Control", selection: $controlName) {
                        ForEach(controls, id: \.name) { c in Text(c.label).tag(c.name) }
                    }
                    if let control {
                        ForEach(control.params, id: \.name) { p in ParamField(param: p, value: $args[p.name]) }
                    }
                }
            }
            .navigationTitle("New rule")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        guard triggers.indices.contains(triggerIndex), let control else { return }
                        dm.setRule(Rule(id: "user.\(UUID().uuidString.prefix(8))", trigger: triggers[triggerIndex].trigger,
                                        action: .init(device: deviceId, control: control.name, args: args)))
                        dismiss()
                    }
                    .disabled(control == nil || triggers.isEmpty)
                }
            }
            .onChange(of: deviceId) { controlName = ""; args = [:] }
        }
    }

    /// Controls a rule can run: ones that act (not read-only), whose arguments are simple values.
    private func actionControls(_ d: HubDevice) -> [ControlSpec] {
        d.controls.filter { c in
            !c.readOnly && c.params.allSatisfy {
                switch $0.kind { case .number, .integer, .bool, .choice: true; case .text: !$0.required }
            }
        }
    }
}

private struct ParamField: View {
    let param: ParamSpec
    @Binding var value: RuleValue?

    var body: some View {
        switch param.kind {
        case .bool:
            Toggle(param.name, isOn: Binding(get: { if case .bool(let b) = value { b } else { false } },
                                             set: { value = .bool($0) }))
        case .choice(let options):
            Picker(param.name, selection: Binding(get: { if case .text(let s) = value { s } else { options.first ?? "" } },
                                                  set: { value = .text($0) })) {
                ForEach(options, id: \.self) { Text($0).tag($0) }
            }
        case .number, .integer:
            HStack {
                Text(param.name)
                TextField(param.unit, value: Binding(get: { if case .number(let n) = value { n } else { param.defaultValue as? Double ?? 0 } },
                                                     set: { value = .number($0) }), format: .number)
                    .multilineTextAlignment(.trailing).keyboardType(.decimalPad)
            }
        case .text:
            TextField(param.name, text: Binding(get: { if case .text(let s) = value { s } else { "" } },
                                                set: { value = .text($0) }))
        }
    }
}
