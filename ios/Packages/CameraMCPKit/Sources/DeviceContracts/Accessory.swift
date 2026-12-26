import Foundation

// Accessories: optional gear a connector adds to the camera (a gimbal, a light, a mic). The
// app ships with a list of connectors and switches each on or off; the Device Manager, the
// hub and the screens see only these protocols, never a vendor's driver.

/// What a connector is, before anything is switched on.
public struct ConnectorManifest: Sendable {
    /// Stable id, also the add-on's saved on/off key and its key in the hub's `addons` map,
    /// e.g. "demolight".
    public let id: String
    /// Shown to people: "Demo Light".
    public let name: String
    /// What it is: "gimbal", "light", "microphone"…
    public let kind: String
    /// One line under the name on the Add-ons page.
    public let summary: String
    /// Connecting asks for Bluetooth.
    public let needsBluetooth: Bool
    /// What its physical controls do by default: control label → camera action
    /// ("shutter", "zoom_in", "zoom_out", "next_lens").
    public let defaultBindings: [String: String]
    /// The same, for people: (control, what it does), in the order the Settings page lists them.
    public let bindingDescriptions: [BindingDescription]
    /// Its physical controls, for rule pickers ("shutter_button:single_click" → "Shutter button").
    public let inputs: [InputSpec]

    public init(id: String, name: String, kind: String, summary: String, needsBluetooth: Bool,
                defaultBindings: [String: String] = [:], bindingDescriptions: [BindingDescription] = [],
                inputs: [InputSpec] = []) {
        self.id = id; self.name = name; self.kind = kind; self.summary = summary
        self.needsBluetooth = needsBluetooth; self.defaultBindings = defaultBindings
        self.bindingDescriptions = bindingDescriptions; self.inputs = inputs
    }
}

public struct BindingDescription: Sendable, Equatable {
    public let control: String
    public let action: String
    public init(control: String, action: String) { self.control = control; self.action = action }
}

/// A connector as the app's composition root lists it: its manifest and how to make its
/// accessory. Making one must not touch hardware (no Bluetooth until `connect`).
public struct ConnectorEntry: Sendable {
    public let manifest: ConnectorManifest
    public let make: @MainActor @Sendable () -> any Accessory

    public init(manifest: ConnectorManifest, make: @escaping @MainActor @Sendable () -> any Accessory) {
        self.manifest = manifest
        self.make = make
    }
}

/// A device a connector adds. Exists while the app runs; does nothing while switched off.
@MainActor
public protocol Accessory: HubDevice, DeviceEventSource {
    var manifest: ConnectorManifest { get }
    /// Off: it can't connect and its controls do nothing.
    var enabled: Bool { get set }
    /// The hub, while one runs on this phone. Accessories must work without one.
    var hub: (any DeviceHost)? { get set }
    /// Where the phone's camera really points, for accessories that move or aim it.
    var sensors: (any MotionReference)? { get set }
    /// A physical control used on it, decoded once per press.
    var onButton: ((DeviceInputEvent) -> Void)? { get set }
    /// Every wire message it produces, for the app's own screens.
    var observer: (([String: Any]) -> Void)? { get set }
    var isConnected: Bool { get }
    /// The link, in the shape of the Lab's `state` message ("conn", "device", "battery"…).
    var state: [String: Any] { get }
    /// What the device itself reports (mode, battery, limits…), nil before it said anything.
    var statusFlags: [String: Any]? { get }
    /// True when it counts callers' commands itself (the hub then doesn't count them again).
    var countsOwnCommands: Bool { get }
    /// Reconnect if it was connected last time.
    func resumeIfWanted()
    func connect(by peer: (any DeviceCaller)?, waitForever: Bool)
    /// `forget: false` keeps the remembered device and the reconnect choice.
    func disconnect(forget: Bool) async
    /// Stop anything it is doing, at once (motors, light ramps…). `send`: also tell the device.
    func stopAll(send: Bool) async
}

extension Accessory {
    public func connect(by peer: (any DeviceCaller)?) { connect(by: peer, waitForever: false) }
    public func disconnect() async { await disconnect(forget: true) }
}

/// A gimbal: anything that can aim the phone. The hub's Lab pages, the Watch, measurements and
/// agents use this, whatever the brand.
@MainActor
public protocol GimbalControl: Accessory {
    /// The live-angle stream's ceiling, in Hz.
    var attitudeMaxHz: Double { get }
    /// Hold the joystick at x, y (each -127…127); 0, 0 lets go.
    func joyUpdate(x: Int, y: Int, peer: (any DeviceCaller)?)
    /// Turn to absolute angles (nil keeps that axis) and answer where it ended.
    func pointAt(yaw: Double?, pitch: Double?, timeout: Double, peer: (any DeviceCaller)?) async throws -> [String: Any]
    /// Motor angles in degrees, nil if it didn't answer.
    func readAngles() async -> (roll: Double, pitch: Double, yaw: Double)?
    /// A caller's live-angle subscription (the 3D twin).
    func setAttitudeSubscription(peer: any DeviceCaller, on: Bool, hz: Double)
}

/// Optional: the device's own wire commands, for the Lab's protocol pages.
@MainActor
public protocol RawCommandDevice: AnyObject {
    /// The commands the Lab page lists.
    var labCatalog: [[String: Any]] { get }
    /// Send one by name; answers the transmission id.
    func runCommand(_ name: String, args: [String: Any], peer: (any DeviceCaller)?) async throws -> String?
}
