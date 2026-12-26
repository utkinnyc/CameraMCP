import CameraKit
import CameraHub
import DeviceContracts
import Foundation
import Observation
import UIKit

/// The hub as the app runs it: a thin adapter around `CameraHub` (the package that decides who
/// may do what and sends every request to the Device Manager). This class keeps what only an
/// app can do: the HTTP listener (`HubServer`), the list of who is allowed in (`HubOAuth`:
/// apps, named tokens, QR-paired browsers; there is no shared key), the relay, the WebRTC
/// browser link, the camera's frames, and the phone's own facts (UIKit).
///
///     HubServer ─┐  (who is it? → a Grant)
///     RelayLink ─┼──────────────▶ CameraHub ──▶ DeviceManager ──▶ devices
///     BrowserLink┘
///
/// Local paths never come here: the screens and the Watch call the Device Manager directly.
@MainActor
@Observable
final class LabHub {
    static let defaultPort: UInt16 = 8360

    // Observed by the app's hub screen.
    private(set) var isServing = false
    private(set) var port = Int(LabHub.defaultPort)
    private(set) var serverMessage: String?
    private(set) var reach: [HubNetwork.Reach] = []
    private(set) var controllerCount = 0

    /// The phone's devices. Shared with the app, or the hub's own (`LabHub()`, for tests).
    @ObservationIgnored let deviceManager: DeviceManager
    /// The hub made its own devices, so its lifecycle is theirs.
    @ObservationIgnored private let ownsDevices: Bool
    /// The core: peers, access policy, one command path, MCP, the HTTP API.
    @ObservationIgnored private(set) var core: CameraHub!
    @ObservationIgnored private var server: HubServer?
    /// Apps the person allowed by tapping Allow (Claude's connectors sign in this way).
    @ObservationIgnored let oauth = HubOAuth()
    /// The camera's live frames, for /camera.jpg, the live view and agents' snapshots.
    @ObservationIgnored var frames: FrameTap?
    @ObservationIgnored lazy var browser = BrowserLink(hub: self)
    /// Reach from anywhere: agents connect through the relay, end-to-end encrypted to this phone.
    @ObservationIgnored lazy var relay = RelayLink { [weak self] conn in self?.server?.adoptRelayed(conn) }
    @ObservationIgnored private var housekeeping: Task<Void, Never>?

    let hostname = UIDevice.current.name

    /// `devices`: the app's device manager. Leave out for a hub with devices of its own.
    init(devices: DeviceManager? = nil) {
        UserDefaults.standard.removeObject(forKey: "hub.token")   // the old shared key, gone
        deviceManager = devices ?? DeviceManager.appDefault()
        ownsDevices = devices == nil
        let dataDir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        core = CameraHub(directory: deviceManager, environment: self, dataDir: dataDir)
        core.onPeersChanged = { [weak self] in self?.controllerCount = self?.core.peers.count ?? 0 }
        oauth.onRevoke = { [weak self] g in
            if g.kind == .browser { self?.browser.disconnect() }
        }
    }

    // MARK: - The core, for the app's transports and screens

    var mcp: MCPEndpoint { core.mcp }
    var peers: [HubPeer] { core.peers }
    var devices: [HubDevice] { deviceManager.devices }
    func device(_ id: String) -> HubDevice? { deviceManager.device(id) }
    /// Some gimbal accessory is on. Off: no controller, agent or page can see or reach it.
    var gimbalEnabled: Bool { deviceManager.gimbalEnabled }
    /// The gimbal the phone sits on, whatever the brand (DeviceContracts' `GimbalControl`).
    var gimbal: (any GimbalControl)? { deviceManager.gimbal }
    /// The phone's own motion sensors.
    var sensors: PhoneSensorsDevice { deviceManager.sensors }
    var sessionName: String { core.sessionName }

    func register(_ device: HubDevice, first: Bool = false) { deviceManager.register(device, first: first) }
    func nid(_ prefix: String) -> String { core.nid(prefix) }
    func addPeer(_ peer: HubPeer) { core.addPeer(peer) }
    func removePeer(_ peer: HubPeer) { core.removePeer(peer) }
    func receive(_ msg: [String: Any], from peer: HubPeer) async { await core.receive(msg, from: peer) }
    func broadcast(_ msg: [String: Any]) { core.broadcast(msg) }
    func note(_ msg: String, level: String = "info") { core.note(msg, level: level) }
    func noteActivity(of peer: HubPeer, _ what: String) { core.noteActivity(of: peer, what) }
    func record(_ rec: [String: Any]) { core.record(rec) }
    func statusJSON(for grant: Grant? = nil) -> [String: Any] { core.statusJSON(for: grant) }
    /// A call as `peer` (checked against its grant), or as the app itself.
    func call(device id: String, control: String, args: [String: Any], peer: HubPeer? = nil) async throws -> [String: Any] {
        try await core.call(device: id, control: control, args: args, peer: peer)
    }

    // MARK: - Serving

    func start() {
        refreshReach()
        if server == nil {
            let s = HubServer(hub: self)
            s.onState = { [weak self] serving, port, message in
                guard let self else { return }
                self.isServing = serving
                if let port { self.port = Int(port) }
                self.serverMessage = message
                self.refreshReach()
                self.core.broadcastPeers()
            }
            server = s
        }
        server?.start()
        relay.start()
        deviceManager.attach(core)
        deviceManager.start()   // already running when the app owns the devices
        if housekeeping == nil {
            housekeeping = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(15))
                    self?.core.mcp.pruneIdle()
                    self?.refreshReach()
                }
            }
        }
    }

    /// The listener can die while the app is suspended; call this when it comes back.
    func ensureServing() {
        refreshReach()
        server?.start()
        relay.start()
    }

    func stop() async {
        browser.disconnect()
        relay.stop()
        housekeeping?.cancel()
        housekeeping = nil
        // The app's devices outlive the hub: it only stops observing them.
        if ownsDevices { await deviceManager.stop() }
        deviceManager.detach(core)
        server?.stop()
        isServing = false
    }

    /// Sign everyone out: every app, token and paired browser must be allowed again, and open
    /// connections close at once.
    func signOutEveryone() {
        browser.disconnect()
        oauth.revokeAll()
        core.mcp.endAll()
        server?.dropRemoteControllers()
        core.broadcastPeers()
    }

    private func refreshReach() {
        let r = HubNetwork.reachable()
        if r != reach {
            reach = r
            core?.broadcastPeers()
        }
    }

    /// This hub's address on one network. An address grants nothing: callers sign in.
    func url(for ip: String, path: String = "/") -> String { "http://\(ip):\(port)\(path)" }

    /// The MCP address per way of reaching the phone, for the app's Hub screen.
    var addresses: [(reach: HubNetwork.Reach, mcp: String)] {
        reach.map { ($0, url(for: $0.ip, path: "/mcp")) }
    }

    /// The phone itself: how hot it is running and its battery. Long sessions depend on both.
    func phoneJSON() -> [String: Any] {
        let d = UIDevice.current
        d.isBatteryMonitoringEnabled = true
        let thermal: String = switch ProcessInfo.processInfo.thermalState {
        case .nominal: "normal"
        case .fair: "warm"
        case .serious: "hot"
        case .critical: "too hot"
        @unknown default: "unknown"
        }
        var p: [String: Any] = ["thermal": thermal, "low_power_mode": ProcessInfo.processInfo.isLowPowerModeEnabled]
        if d.batteryLevel >= 0 { p["battery_pct"] = Int((d.batteryLevel * 100).rounded()) }
        p["charging"] = d.batteryState == .charging || d.batteryState == .full
        return p
    }
}

// The phone's facts, as the core needs them.
extension LabHub: HubEnvironment {
    func hubInfo() -> [String: Any] {
        ["kind": "iPhone", "hostname": hostname, "ip": reach.first?.ip ?? NSNull(), "port": port,
         "links": addresses.map { ["via": $0.reach.label, "hint": $0.reach.hint, "mcp": $0.mcp] }]
    }

    func links() -> [[String: Any]] {
        addresses.map { ["via": $0.reach.label, "url": $0.mcp] }
    }
}

extension DeviceManager {
    /// The hub on this phone starts or stops observing the devices.
    func attach(_ hub: LabHub) { attach(hub.core) }
    func detach(_ hub: LabHub) { detach(hub.core) }
}
