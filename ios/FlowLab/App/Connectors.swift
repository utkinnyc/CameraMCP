import DeviceContracts

/// The connectors this build ships with: the one place the app names a vendor. Every other
/// layer (Device Manager, hub, screens, Watch) sees them through DeviceContracts. Adding an
/// accessory = a new package target, one line here, and a new app version (iOS doesn't allow
/// downloaded code). `tools/check_boundaries.sh` keeps vendor imports out of everywhere else.
enum Connectors {
    /// None yet: this build is the camera on its own. Add-ons appear here as connectors land.
    static let all: [ConnectorEntry] = []

    /// Connectors that wait for the person to press Connect (anything over Bluetooth: opening
    /// the camera must not start Bluetooth).
    static var manualConnection: Set<String> {
        Set(all.map(\.manifest).filter(\.needsBluetooth).map(\.id))
    }

    /// The gimbal connectors this build ships with.
    static var gimbals: Set<String> { Set(all.map(\.manifest).filter { $0.kind == "gimbal" }.map(\.id)) }
}

extension DeviceManager {
    /// The app's devices with every shipped connector, each on or off as the user left it.
    static func appDefault(enabled: Set<String> = AddOns.enabledIds) -> DeviceManager {
        DeviceManager(connectors: Connectors.all, enabled: enabled, manualConnectionIDs: Connectors.manualConnection)
    }
}

/// The iPhone labels an accessory by its role, not its product name, including in status
/// messages sent by the driver.
extension String {
    var cameraDisplayText: String {
        Connectors.all.map(\.manifest).reduce(self) { text, m in
            text.replacingOccurrences(of: m.name, with: m.kind.prefix(1).uppercased() + m.kind.dropFirst())
        }
    }
}
