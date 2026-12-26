import Foundation

/// Optional gear the camera can control: one switch per connector in `Connectors.all`, off by
/// default. Off, an accessory is nowhere a person or an agent can see, and iOS never asks for
/// Bluetooth for it.
enum AddOns {
    /// The saved switch of a connector.
    static func key(_ id: String) -> String { "addon.\(id)" }

    /// A connector's switch. Unset, it starts off.
    static func isOn(_ id: String) -> Bool {
        UserDefaults.standard.object(forKey: key(id)) as? Bool ?? false
    }

    static func set(_ id: String, _ on: Bool) { UserDefaults.standard.set(on, forKey: key(id)) }

    /// The connectors switched on, for the Device Manager.
    static var enabledIds: Set<String> { Set(Connectors.all.map(\.manifest.id).filter(isOn)) }

    /// Whether any gimbal add-on is switched on.
    static var anyGimbalOn: Bool { Connectors.gimbals.contains(where: isOn) }
}
