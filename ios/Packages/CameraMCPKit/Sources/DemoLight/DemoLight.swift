import DeviceContracts
import Foundation

/// A pretend light, for tests only. It exists to prove the device layer is generic: it plugs in
/// through DeviceContracts alone, and the app, the Device Manager and the hub must offer it
/// without a single line about lights. If adding it ever needs an edit outside this folder,
/// the architecture has a vendor leak.
public enum DemoLightConnector {
    public static let manifest = ConnectorManifest(
        id: "demolight", name: "Demo Light", kind: "light", summary: "Test accessory",
        needsBluetooth: false,
        defaultBindings: ["light_button:click": "shutter"],
        bindingDescriptions: [BindingDescription(control: "Light button", action: "Photo, or start / stop video")],
        inputs: [InputSpec(name: "light_button:click", label: "Light button")])

    public static let entry = ConnectorEntry(manifest: manifest) { DemoLight() }
}

@MainActor
public final class DemoLight: Accessory {
    public let id = "light"
    public let kind = "light"
    public let title = "Demo Light"
    public var manifest: ConnectorManifest { DemoLightConnector.manifest }

    public var enabled = true
    public weak var hub: (any DeviceHost)?
    public weak var sensors: (any MotionReference)?
    public var onButton: ((DeviceInputEvent) -> Void)?
    public var onEvent: ((DeviceEvent) -> Void)?
    public var events: [EventSpec] { [EventSpec(name: "turned_on", label: "Light turned on"),
                                      EventSpec(name: "turned_off", label: "Light turned off")] }
    public var observer: (([String: Any]) -> Void)?
    public private(set) var isConnected = false
    public private(set) var on = false
    public private(set) var brightness = 50
    public var countsOwnCommands: Bool { false }
    private var presses = 0

    public init() {}

    public var state: [String: Any] { ["conn": isConnected ? "connected" : "disconnected", "device": title] }
    public var statusFlags: [String: Any]? { isConnected ? ["on": on, "brightness": brightness] : nil }

    public var controls: [ControlSpec] { [
        ControlSpec(name: "set_power", group: "Light", label: "Power", desc: "Turn the light on or off.",
                    params: [.bool("on")], agent: true),
        ControlSpec(name: "set_brightness", group: "Light", label: "Brightness", desc: "Brightness in percent.",
                    params: [.int("percent", 50, 0, 100, required: true)], agent: true),
    ] }

    public func stateJSON() -> [String: Any] { ["connected": isConnected, "on": on, "brightness": brightness] }

    public func call(_ name: String, args: [String: Any], peer: (any DeviceCaller)?) async throws -> [String: Any] {
        guard enabled else { throw HubError("The Demo Light add-on is off.") }
        guard isConnected else { throw HubError("The Demo Light isn't connected.") }
        switch name {
        case "set_power":
            let was = on
            on = args.bool("on")
            if on != was { onEvent?(DeviceEvent(device: id, name: on ? "turned_on" : "turned_off")) }
        case "set_brightness":
            let p = args.int("percent", brightness)
            guard (0...100).contains(p) else { throw HubError("Brightness runs from 0 to 100 percent.") }
            brightness = p
        default: throw HubError("\(title) has no control \"\(name)\".")
        }
        observer?(["type": "state"].merging(stateJSON()) { a, _ in a })
        return stateJSON()
    }

    public func resumeIfWanted() {}
    public func connect(by peer: (any DeviceCaller)?, waitForever: Bool) { if enabled { isConnected = true } }
    public func disconnect(forget: Bool) async { isConnected = false }
    public func stopAll(send: Bool) async {}

    /// A test presses the light's button.
    public func pressButton() {
        presses += 1
        onButton?(DeviceInputEvent(device: id, seq: presses, label: "light_button:click", t: Date().timeIntervalSince1970))
    }
}
