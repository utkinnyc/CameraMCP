import DeviceContracts
import Foundation

/// The phone's devices as the hub sees them. The app's Device Manager adopts it; tests use
/// their own. Everything a remote caller does to a device goes through `call`, `joystick`,
/// `stopMotion` and friends: the hub never touches a driver.
@MainActor
public protocol DeviceDirectory: AnyObject {
    /// In listing order: the camera first, accessories that are on, the sensors last.
    var devices: [HubDevice] { get }
    /// Every accessory this build ships with, on or off.
    var accessories: [any Accessory] { get }
    /// The gimbal the phone sits on, if any accessory is one.
    var gimbal: (any GimbalControl)? { get }
    /// Some gimbal accessory is switched on.
    var gimbalEnabled: Bool { get }
    func device(_ id: String) -> HubDevice?

    /// Run one control of one device, as `peer` (motion controls under the motion lease).
    func call(device id: String, control: String, args: [String: Any], peer: (any DeviceCaller)?) async throws -> [String: Any]
    /// A live stick on the gimbal; answers why it was refused, if it was.
    func joystick(x: Int, y: Int, by caller: (any DeviceCaller)?) -> DeviceBusy?
    /// Stop an accessory's motion at once. Always allowed.
    func stopMotion(_ deviceId: String, by caller: (any DeviceCaller)?) async
    func connectAccessory(_ deviceId: String, by caller: (any DeviceCaller)?)
    func disconnectAccessory(_ deviceId: String) async
    /// A camera button action by name ("shutter", "zoom_in", "zoom_out", "next_lens"), as a
    /// remote press. Answers false when it didn't run (unknown, or the camera isn't showing).
    func cameraButton(_ name: String, by caller: (any DeviceCaller)?) -> Bool
    /// Who is moving the device right now, for status.
    func motionOwnerJSON(_ deviceId: String) -> [String: Any]?

    // Rules: what the rig does by itself.
    var rulesJSON: [[String: Any]] { get }
    var rulesPaused: Bool { get }
    /// Every trigger the rig offers now: "when" choices for a new rule.
    var triggersJSON: [[String: Any]] { get }
    func setRule(_ rule: Rule) throws
    func removeRule(_ id: String) throws

    /// Start or stop telling `observer` about the devices (state, events, calls).
    func attach(_ observer: any HubObserver)
    func detach(_ observer: any HubObserver)
}

/// What the device directory tells the hub. The hub is also each accessory's `DeviceHost`.
@MainActor
public protocol HubObserver: DeviceHost {
    /// A call is about to run (count it, log it).
    func noteCall(device id: String, control: String, args: [String: Any], peer: (any DeviceCaller)?)
    /// A device's state changed.
    func deviceStateChanged(_ device: HubDevice)
    /// An accessory was switched on or off.
    func devicesChanged(addon on: Bool)
    /// Something happened to a device (for the log, and agents waiting for events).
    func deviceEvent(_ event: DeviceEvent)
}

/// Facts about the phone that hosts the hub. The app supplies them; the hub never imports UIKit.
@MainActor
public protocol HubEnvironment: AnyObject {
    /// The phone's name, e.g. "My iPhone".
    var hostname: String { get }
    /// How hot the phone runs and its battery.
    func phoneJSON() -> [String: Any]
    /// The hub's own address book entry (`hello.hub`, `peers.hub`): its name and addresses.
    /// Addresses grant nothing: every caller signs in.
    func hubInfo() -> [String: Any]
    /// The addresses for status: "via" and "url".
    func links() -> [[String: Any]]
    var isServing: Bool { get }
    var port: Int { get }
}
