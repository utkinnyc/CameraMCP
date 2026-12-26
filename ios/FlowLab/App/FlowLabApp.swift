import CameraKit
import DeviceContracts
import SwiftUI
import UIKit

@main
struct FlowLabApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .environment(model.hub)
                .environment(model.camera)
                .preferredColorScheme(.dark)
                .tint(Theme.accent)
        }
    }
}

/// Creates and connects the app's objects: the camera, the local device manager (which owns the
/// devices and binds the gimbal's physical buttons to the camera), the optional in-app hub, and
/// the app's controller on it.
@MainActor
@Observable
final class AppModel {
    /// Where the hub lives. Host: in this app, with the gimbal on this phone's Bluetooth.
    /// Client: this app joins the Lab running on a Mac, which holds the gimbal.
    enum Role: String { case host, client }

    let hub = HubClient()
    let camera = CameraController()
    /// This phone's devices: camera, gimbal driver, motion sensors. Lives as long as the app.
    let devices: DeviceManager
    /// The hub itself, while this phone hosts it.
    private(set) var labHub: LabHub?
    /// nil until the first-run choice is made.
    private(set) var role: Role?
    @ObservationIgnored private let keepAlive = BackgroundKeepAlive()
    /// Apple Watch remote: puts the watch on the hub as a controller, and sends it the picture.
    @ObservationIgnored private var watch: WatchBridge?

    var stayConnectedInBackground: Bool {
        didSet { UserDefaults.standard.set(stayConnectedInBackground, forKey: "stayConnected"); syncKeepAlive() }
    }
    var gimbalButtonsDriveCamera: Bool {
        didSet {
            UserDefaults.standard.set(gimbalButtonsDriveCamera, forKey: "buttonsDriveCamera")
            devices.buttonsDriveCamera = gimbalButtonsDriveCamera
        }
    }
    /// Last physical control used on the gimbal, shown briefly on screen.
    private(set) var lastGimbalButton: String?
    private(set) var keepAliveRunning = false

    /// Which add-ons are switched on (Add-ons page), by connector id. Off by default.
    private(set) var addOnsOn: Set<String>
    /// Whether a gimbal add-on is switched on, as stored.
    var gimbalAddOnSetting: Bool { !addOnsOn.isDisjoint(with: Connectors.gimbals) }
    /// Whether the gimbal shows anywhere in the app. Always on while joined to a Mac's hub:
    /// the Mac holds the gimbal, and this phone is there to use it.
    var gimbalAddOn: Bool { role == .client || gimbalAddOnSetting }
    var gimbalAddOnLocked: Bool { role == .client }
    /// Rules triggered by device events (Settings). Off: the rig doesn't react to itself.
    var automationsOn: Bool {
        didSet {
            UserDefaults.standard.set(automationsOn, forKey: "rules.automations")
            devices.automationsEnabled = automationsOn
        }
    }

    /// Every connector this build ships with, for the Add-ons page.
    var addOnCatalog: [ConnectorManifest] { Connectors.all.map(\.manifest) }
    func isAddOnOn(_ id: String) -> Bool { addOnsOn.contains(id) || (role == .client && isGimbalConnector(id)) }
    /// Gimbal add-ons are locked on while joined to a Mac's hub (the Mac holds the gimbal).
    func isAddOnLocked(_ id: String) -> Bool { role == .client && isGimbalConnector(id) }
    private func isGimbalConnector(_ id: String) -> Bool { addOnCatalog.first { $0.id == id }?.kind == "gimbal" }

    init() {
        let d = UserDefaults.standard
        // First, before anything below forgets a Mac's address: the existing-install rule reads it.
        let enabled = AddOns.enabledIds
        addOnsOn = enabled
        automationsOn = d.object(forKey: "rules.automations") as? Bool ?? true
        stayConnectedInBackground = d.object(forKey: "stayConnected") as? Bool ?? true
        gimbalButtonsDriveCamera = d.object(forKey: "buttonsDriveCamera") as? Bool ?? true
        devices = .appDefault(enabled: enabled)
        devices.ruleStore = DefaultsRuleStore()
        devices.automationsEnabled = automationsOn
        devices.buttonsDriveCamera = gimbalButtonsDriveCamera
        devices.camera = camera
        devices.cameraAcceptsInput = { [weak self] in self?.cameraWanted ?? false }
        devices.sensors.camera = camera
        devices.onBinding = { [weak self] shown in self?.flash(shown) }
        // The camera is registered while its session is idle; it reports itself not running.
        devices.registerCamera(CameraDevice(camera: camera, isReady: { [weak self] in
            guard let self, self.cameraWanted, case .running = self.camera.status else { return false }
            return true
        }))
        // Presses on a gimbal held by a Mac's Lab. (This phone's own gimbal never comes this way.)
        hub.onButton = { [weak self] label in
            guard let self, self.gimbalAddOn else { return }
            self.devices.handleForwarded(label)
        }
        // Camera actions from a Mac's Lab. (The in-app hub runs its own through the Device Manager.)
        hub.onRemote = { [weak self] action, _ in self?.remoteAction(action) }
        // Installs from before the phone could host kept a Mac's address: they stay clients.
        role = d.string(forKey: "hub.role").flatMap(Role.init) ?? (hub.address != nil ? .client : nil)
        // The first-run choice is between hosting and joining a Mac's Lab, which only the gimbal
        // add-on offers. Without it the app opens on the camera as its own hub.
        if role == nil && !gimbalAddOn {
            role = .host
            d.set(Role.host.rawValue, forKey: "hub.role")
        }
        switch role {
        case .host: startHosting()
        case .client: hub.connect()
        case nil: break
        }
        watch = WatchBridge(
            hub: hub, camera: camera, devices: devices,
            host: { [weak self] in self?.labHub },
            local: { [weak self] in self?.role == .host ? self?.devices : nil },
            cameraReady: { [weak self] in
                guard let self, self.cameraWanted, case .running = self.camera.status else { return false }
                return true
            },
            gimbalAddOn: { [weak self] in self?.gimbalAddOn ?? false },
            flash: { [weak self] shown in self?.flash(shown) })
        watch?.activate()
    }

    // MARK: - Role

    /// This phone becomes the hub: it serves the Lab pages and MCP, and owns the gimbal.
    func becomeHost() {
        guard role != .host else { return }
        hub.forget()
        setRole(.host)
        startHosting()
    }

    /// Join the Lab on a Mac instead (the Mac then holds the gimbal's Bluetooth link).
    func joinMac(_ address: HubAddress) {
        stopHosting()
        setRole(.client)
        hub.pair(with: address)
    }

    /// Back to the first-run choice.
    func resetRole() {
        stopHosting()
        hub.forget()
        setRole(nil)
        if !gimbalAddOn { becomeHost() }
    }

    /// Switch an add-on. Gimbal add-ons are locked on while joined to a Mac's hub.
    func setAddOn(_ id: String, _ on: Bool) {
        guard !isAddOnLocked(id), on != addOnsOn.contains(id) else { return }
        if on { addOnsOn.insert(id) } else { addOnsOn.remove(id) }
        AddOns.set(id, on)
        if !on, isGimbalConnector(id) { lastGimbalButton = nil }
        devices.setEnabled(id, on)
        watch?.hubChanged()
    }

    /// Every gimbal add-on's switch, for the screens that predate the catalog.
    func setGimbalAddOn(_ on: Bool) { Connectors.gimbals.forEach { setAddOn($0, on) } }

    private func setRole(_ r: Role?) {
        role = r
        UserDefaults.standard.set(r?.rawValue, forKey: "hub.role")
        watch?.hubChanged()
    }

    /// The camera and sensors start independently of optional Bluetooth connections.
    private func startLocalDevices() {
        devices.start()
        hub.useLocalDevices(devices)
    }

    /// The hub runs in this app, observing the same devices and offering them to browsers,
    /// agents and the Mac's pages.
    private func startHosting() {
        startLocalDevices()
        guard labHub == nil else { return }
        let h = LabHub(devices: devices)
        h.frames = camera.frameTap
        labHub = h
        hub.host(h)
        h.start()
        watch?.hubChanged()
    }

    /// Hand the gimbal to a Mac's Lab (or back to the first-run choice): the hub stops, and the
    /// drivers let go of the hardware.
    private func stopHosting() {
        guard labHub != nil || devices.isRunning else { return }
        let h = labHub
        hub.leaveHost()   // also stops using the local gimbal
        labHub = nil
        watch?.hubChanged()
        Task { [weak self] in
            await h?.stop()
            // Unless this phone became the host again meanwhile (`resetRole` does that at once).
            guard let self, self.role != .host else { return }
            await self.devices.stop()
        }
    }

    /// Default mapping of the gimbal's controls onto our camera (bound by `DeviceManager`).

    /// Camera actions sent by a Mac's Lab. (The watch has its own, in `WatchBridge`; the in-app
    /// hub runs its own.) Not gated by `gimbalButtonsDriveCamera`: that switch is about the
    /// handle's buttons.
    private func remoteAction(_ action: String, from source: String = "remote") {
        guard let a = CameraInputAction(binding: action), devices.cameraInput(a) else { return }
        flash("\(a.shown) · \(source)")
    }

    private func flash(_ shown: String?) {
        guard let shown else { return }
        lastGimbalButton = shown
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            if self.lastGimbalButton == shown { self.lastGimbalButton = nil }
        }
    }

    /// True while the camera screen is showing (the QR scanner needs the camera otherwise).
    var cameraWanted = false {
        didSet {
            guard cameraWanted != oldValue else { return }
            cameraWanted ? camera.start() : camera.stop()
        }
    }

    func scenePhaseChanged(_ phase: ScenePhase) {
        switch phase {
        case .active:
            // A camera on a gimbal, and a hub others rely on: never let the screen auto-lock
            // while the app is in front. (Locking pauses the camera and the live view.)
            UIApplication.shared.isIdleTimerDisabled = true
            labHub?.ensureServing()
            hub.ensureConnected()
            if cameraWanted { camera.start() }
            syncKeepAlive()
        case .background:
            labHub?.browser.disconnect()
            camera.stop()
            if !stayConnectedInBackground { hub.disconnect() }   // a hosted hub just pauses with the app
        default:
            break
        }
    }

    private func syncKeepAlive() {
        if stayConnectedInBackground { keepAlive.start() } else { keepAlive.stop() }
        keepAliveRunning = keepAlive.isRunning
    }
}
