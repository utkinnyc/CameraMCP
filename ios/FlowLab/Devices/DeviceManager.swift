import CameraKit
import CameraHub
import Foundation
import Observation
import DeviceContracts

/// One use of a physical control on an accessory, as its driver decoded it from one packet.
/// Kept for the app's existing call sites; the contract type is `DeviceInputEvent`.
typealias GimbalInputEvent = DeviceInputEvent

/// What an input binding does with the camera.
enum CameraInputAction: String, CaseIterable {
    case shutter, zoomIn, zoomOut, nextLens

    /// A connector manifest's binding name ("shutter", "zoom_in", "zoom_out", "next_lens").
    init?(binding: String) {
        switch binding {
        case "shutter": self = .shutter
        case "zoom_in": self = .zoomIn
        case "zoom_out": self = .zoomOut
        case "next_lens": self = .nextLens
        default: return nil
        }
    }

    /// Shown briefly on the camera screen.
    var shown: String {
        switch self {
        case .shutter: "Shutter"
        case .zoomIn: "Zoom in"
        case .zoomOut: "Zoom out"
        case .nextLens: "Next lens"
        }
    }
}

/// The camera operations a physical button can reach. `CameraController` is the real one;
/// tests use a stand-in.
@MainActor
protocol CameraInputTarget: AnyObject {
    /// Photo in photo mode, start / stop in video mode: the big button's own behaviour.
    func shutterPressed()
    func zoomStep(_ direction: Int)
    func cycleLens()
}

extension CameraController: CameraInputTarget {}

/// The phone's local device directory (docs/designs/cameramcp/README.md, "Device Manager").
///
///     accessory driver ──button event──▶ DeviceManager ──binding──▶ camera
///     app screens, watch ──────────────▶ DeviceManager ──────────▶ accessories / camera / sensors
///     CameraHub (optional) ──observes──▶ DeviceManager             (MCP, browsers, Mac pages)
///
/// It owns the registered devices, their order, every accessory's on/off and lifecycle, and the
/// input bindings, for as long as the app runs. None of it needs the hub. It never names a
/// vendor: the app's composition root hands it the connectors this build ships with, and it
/// sees each one through DeviceContracts (`Accessory`, `GimbalControl`).
@MainActor
@Observable
final class DeviceManager {
    /// Every connector's accessory, in the order the app listed them, switched on or not.
    @ObservationIgnored let accessories: [any Accessory]
    /// Which accessories are on, by connector id. Observed: screens follow it.
    private(set) var enabledIds: Set<String>

    /// In listing order: the camera first, then the accessories that are on, then the sensors.
    @ObservationIgnored private(set) var devices: [HubDevice] = []
    /// The phone's own motion sensors.
    @ObservationIgnored let sensors: PhoneSensorsDevice
    /// The hub, while one runs on this phone and observes the devices.
    @ObservationIgnored private(set) weak var hub: (any HubObserver)?
    /// True between `start` and `stop`: drivers may hold hardware.
    @ObservationIgnored private(set) var isRunning = false
    /// The on/off switch in progress (see `setEnabled`).
    @ObservationIgnored private var switching: Task<Void, Never>?

    // MARK: Input bindings

    /// The "Gimbal buttons control the camera" setting. Off: accessories' controls trigger no
    /// camera action.
    @ObservationIgnored var buttonsDriveCamera = true
    /// Where camera bindings go.
    @ObservationIgnored weak var camera: (any CameraInputTarget)?
    /// The camera screen is showing: remote button presses may capture.
    @ObservationIgnored var cameraAcceptsInput: () -> Bool = { true }

    // MARK: Motion lease (DeviceManager+Motion.swift)

    /// Who moves each device, by device id.
    @ObservationIgnored var motionLeases: [String: MotionLease] = [:]
    @ObservationIgnored var motionSeq = 0
    /// Called after a binding ran, with what to show on screen.
    @ObservationIgnored var onBinding: ((String) -> Void)?
    /// The newest event handled per device.
    @ObservationIgnored private var handled: [String: Int] = [:]

    // MARK: Rules (DeviceManager+Rules.swift)

    /// The user's rules: edits of defaults (same id) and rules of their own. Observed: Settings
    /// shows them.
    var userRules: [Rule] = []
    /// Rules triggered by device events (not buttons). Off: the rig doesn't react to itself.
    @ObservationIgnored var automationsEnabled = true
    /// Where the user's rules are kept. Tests keep them in memory.
    @ObservationIgnored var ruleStore: any RuleStore = MemoryRuleStore() {
        didSet { userRules = ruleStore.load() }
    }
    /// When rules last ran, for the loop guard.
    @ObservationIgnored var recentRuleRuns: [Double] = []
    /// Rules are paused until then: they kept triggering each other.
    private(set) var rulesPausedUntil: Double = 0
    func pauseRules(until t: Double) { rulesPausedUntil = t }

    /// Connectors that wait for an explicit request, even if a driver remembers its last link.
    private let manualConnectionIDs: Set<String>

    init(connectors: [ConnectorEntry] = [], enabled: Set<String> = [], manualConnectionIDs: Set<String> = []) {
        self.manualConnectionIDs = manualConnectionIDs
        accessories = connectors.map { $0.make() }
        let known = Set(accessories.map(\.manifest.id))
        enabledIds = enabled.intersection(known)
        sensors = PhoneSensorsDevice()
        for a in accessories {
            a.enabled = enabledIds.contains(a.manifest.id)
            a.sensors = sensors
            a.onButton = { [weak self] event in self?.handle(event) }
            a.onEvent = { [weak self] event in self?.handleEvent(event) }
        }
        sensors.gimbal = gimbal
        devices = accessories.filter(\.enabled) + [sensors]
    }

    // MARK: - Accessories

    func accessory(_ connectorId: String) -> (any Accessory)? { accessories.first { $0.manifest.id == connectorId } }
    func isEnabled(_ connectorId: String) -> Bool { enabledIds.contains(connectorId) }

    /// The gimbal the phone sits on: the first one switched on, else the first one there is.
    var gimbal: (any GimbalControl)? {
        let all = accessories.compactMap { $0 as? any GimbalControl }
        return all.first(where: \.enabled) ?? all.first
    }
    /// Some gimbal is switched on.
    var gimbalEnabled: Bool { accessories.contains { $0.enabled && $0 is any GimbalControl } }

    /// The bindings of every accessory that is on, for the Settings page.
    var bindingDescriptions: [BindingDescription] {
        accessories.filter(\.enabled).flatMap(\.manifest.bindingDescriptions)
    }

    // MARK: - Directory

    /// Add a device. The camera registers itself first so it leads every listing.
    func register(_ device: HubDevice, first: Bool = false) {
        guard !devices.contains(where: { $0.id == device.id }) else { return }
        if first { devices.insert(device, at: 0) } else { devices.append(device) }
    }

    /// The phone's camera adapter: first in every listing, and its changes reach the hub.
    func registerCamera(_ device: CameraDevice) {
        device.onStateChanged = { [weak self, weak device] in
            guard let self, let device else { return }
            self.stateChanged(device)
        }
        device.onEvent = { [weak self] event in self?.handleEvent(event) }
        register(device, first: true)
    }

    func device(_ id: String) -> HubDevice? { devices.first { $0.id == id } }

    /// The device and control a call names, or why there is none. Never another device.
    func resolve(_ id: String, control: String) throws -> HubDevice {
        guard let d = device(id) else {
            throw HubError("No device \"\(id)\". Connected devices: \(devices.map(\.id).joined(separator: ", ")).")
        }
        guard d.controls.contains(where: { $0.name == control }) else {
            throw HubError("\(d.title) has no control \"\(control)\".")
        }
        return d
    }

    /// Every action on a device, from every controller: the screens, the Watch, the hub's pages
    /// and agents, rules. A control that moves the device runs under its motion lease. An
    /// attached hub counts and logs the call once.
    func call(device id: String, control: String, args: [String: Any], peer: (any DeviceCaller)?) async throws -> [String: Any] {
        let target = try resolve(id, control: control)
        if target.controls.first(where: { $0.name == control })?.motion == true {
            return try await callWithMotionLease(target, control: control, args: args, peer: peer)
        }
        hub?.noteCall(device: id, control: control, args: args, peer: peer)
        return try await target.call(control, args: args, peer: peer)
    }

    /// A device's state changed: its observers hear about it.
    func stateChanged(_ device: HubDevice) {
        hub?.deviceStateChanged(device)
    }

    // MARK: - Observers

    /// A hub on this phone starts observing the devices (and offering them to its controllers).
    func attach(_ hub: any HubObserver) {
        self.hub = hub
        for a in accessories { a.hub = hub }
        sensors.hub = hub
    }

    func detach(_ hub: any HubObserver) {
        guard self.hub === hub else { return }
        self.hub = nil
        for a in accessories { a.hub = nil }
        sensors.hub = nil
    }

    // MARK: - Lifecycle

    private func resumeIfAutomatic(_ accessory: any Accessory) {
        guard isRunning, accessory.enabled, !manualConnectionIDs.contains(accessory.manifest.id) else { return }
        accessory.resumeIfWanted()
    }

    /// Start the sensors and resume eligible accessories. Safe to call again.
    func start() {
        guard !isRunning else { return }
        isRunning = true
        for a in accessories { resumeIfAutomatic(a) }
        sensors.start()
    }

    /// Release the hardware, as when the gimbal moves to a Mac's Lab.
    func stop() async {
        guard isRunning else { return }
        isRunning = false
        sensors.stop()
        await enqueueChange { manager in
            for a in manager.accessories where a.enabled {
                guard !manager.isRunning else { return }
                // Handing off to a Mac preserves the user's reconnect choice. Hosting
                // may resume while we are waiting for motion or a scan to finish.
                await a.disconnect(forget: false)
                manager.resumeIfAutomatic(a)
            }
        }.value
    }

    /// Switch an accessory on or off. On: it joins the device list (in the app's connector
    /// order, before the sensors) and follows its connection policy. Off: its
    /// link closes (the remembered device and the reconnect choice are kept) and it leaves the
    /// list. The app stores the setting itself.
    ///
    /// Switches run one after another, in the order asked for: switching off can wait for a
    /// moving gimbal to stop, and a quick switch back on must not overtake it (it would be left
    /// on but off the device list).
    @discardableResult
    func setEnabled(_ connectorId: String, _ on: Bool) -> Task<Void, Never> {
        enqueueChange { await $0.applySwitch(connectorId, on) }
    }

    private func enqueueChange(_ change: @escaping @MainActor (DeviceManager) async -> Void) -> Task<Void, Never> {
        let previous = switching
        let task = Task { [weak self] in
            await previous?.value
            if let self { await change(self) }
        }
        switching = task
        return task
    }

    private func applySwitch(_ connectorId: String, _ on: Bool) async {
        guard let a = accessory(connectorId), on != a.enabled else { return }
        a.enabled = on
        if on { enabledIds.insert(connectorId) } else { enabledIds.remove(connectorId) }
        if on {
            if device(a.id) == nil {
                // After the camera and the accessories listed before it; the sensors stay last.
                let order = accessories.map(\.id)
                let mine = order.firstIndex(of: a.id) ?? order.count
                let at = devices.firstIndex { d in
                    d.id == sensors.id || (order.firstIndex(of: d.id).map { $0 > mine } ?? false)
                } ?? devices.endIndex
                devices.insert(a, at: at)
            }
            resumeIfAutomatic(a)
        } else {
            await a.disconnect(forget: false)
            devices.removeAll { $0.id == a.id }
        }
        sensors.gimbal = gimbal
        hub?.devicesChanged(addon: on)
    }

    // MARK: - Input

    /// A physical control used on an accessory this phone holds. Runs its rules once: a
    /// repeated or late copy of a press already handled does nothing. Answers the camera action
    /// it ran, if any (the screen flashes it).
    @discardableResult
    func handle(_ event: DeviceInputEvent) -> CameraInputAction? {
        if let last = handled[event.device], event.seq <= last { return nil }
        handled[event.device] = event.seq
        if let owner = accessories.first(where: { $0.id == event.device }), !owner.enabled { return nil }
        if event.handledByDevice { return nil }   // one press, one action
        guard buttonsDriveCamera else { return nil }
        return runRules(.input, device: event.device, name: event.label)
    }

    /// A press on a gimbal the Mac's Lab holds, forwarded over the app's connection to it. The
    /// Mac applies no rule, so this phone does, once per message, as if its own gimbal sent it.
    @discardableResult
    func handleForwarded(_ label: String) -> CameraInputAction? {
        guard buttonsDriveCamera else { return nil }
        let device = accessories.first { $0.manifest.defaultBindings[label] != nil }?.id ?? gimbal?.id ?? "gimbal"
        return runRules(.input, device: device, name: label)
    }

    /// Something happened to a device: run the rules that react to it.
    func handleEvent(_ event: DeviceEvent) {
        hub?.deviceEvent(event)
        guard automationsEnabled else { return }
        if let owner = accessories.first(where: { $0.id == event.device }), !owner.enabled { return }
        _ = runRules(.event, device: event.device, name: event.name)
    }
}
