import CameraHub
import Foundation
import Observation
import QuartzCore
import DeviceContracts

/// The app's own controller on the hub. It speaks the hub's JSON messages, the same ones the
/// browser pages use, over one of two transports:
///
/// - **Host** (the default): the hub runs in this app (`LabHub`) and the phone holds the
///   gimbal's Bluetooth link. Messages are handed over in memory.
/// - **Client**: the hub is the Lab on a Mac. A long-lived WebSocket over
///   Wi-Fi that stays connected and reconnects on its own.
///
/// While this phone holds the gimbal (`useLocalDevices`), its controls go through the Device
/// Manager (never straight to the driver: the motion lease must see every hand on the gimbal)
/// and its state comes straight from the driver, with or without the in-app hub. Its buttons are
/// the device manager's to bind; only presses forwarded by a Mac's Lab reach `onButton`.
@MainActor
@Observable
final class HubClient {
    enum Link: Equatable {
        case unpaired
        case connecting
        case online
        case offline(String)

        var isOnline: Bool { self == .online }
    }

    private(set) var address: HubAddress?
    private(set) var link: Link = .unpaired
    private(set) var gimbal = GimbalState()
    private(set) var peers: [Peer] = []
    private(set) var myPeerId: String?
    private(set) var catalog: [CommandSpec] = []
    private(set) var events: [HubEvent] = []
    private(set) var rtt: Double?
    private(set) var hubHostname: String?
    private(set) var statusPayload: String?
    private(set) var lastMessageAt: Date?

    /// Physical controls on a gimbal the Mac's Lab holds, e.g. "shutter_button:single_click".
    /// Never called for the gimbal on this phone's Bluetooth: `DeviceManager` binds those.
    var onButton: ((String) -> Void)?
    /// Camera actions sent from another device via the hub: shutter | zoom_in | zoom_out | next_lens.
    var onRemote: ((_ action: String, _ from: String?) -> Void)?

    /// The last physical control used on the gimbal, for the live SmartWheel.
    struct Press: Equatable {
        let id = UUID()
        let control: String   // c | shutter | switch | m | joystick | touch | zoom | trigger
        let gesture: String   // e.g. "single click"
    }
    private(set) var lastPress: Press?

    /// Hub event name → control on the handle (main_button is the Switch button per the
    /// 2026-12-09 session: its double-press rotated the phone; pb is likely M/Power).
    static let controlForEvent: [String: String] = [
        "main_button": "switch", "shutter_button": "shutter", "trigger": "trigger", "mid_button": "c",
        "joystick": "joystick", "touch_bar": "touch", "dial_wheel": "zoom", "pb": "m",
    ]

    /// Set while this phone is the hub.
    @ObservationIgnored private weak var localHub: LabHub?
    @ObservationIgnored private var localPeer: HubPeer?
    private(set) var isHost = false
    /// The gimbal driver on this phone, while this phone holds the gimbal. Read for its state
    /// only: every command goes through `localDevices`.
    @ObservationIgnored private weak var localGimbal: (any GimbalControl)?
    /// This phone's Device Manager, while this phone holds the gimbal.
    @ObservationIgnored private weak var localDevices: DeviceManager?
    /// The last "someone else is moving the gimbal" shown, so a held stick doesn't flood the log.
    @ObservationIgnored private var lastBusyNote = Date.distantPast
    private(set) var gimbalIsLocal = false

    /// The gimbal's controls can be used: it is on this phone, or the Mac's Lab is reachable.
    var gimbalReachable: Bool { gimbalIsLocal || link.isOnline }

    /// The driver's own messages: with a local gimbal they come straight from it, so copies
    /// relayed by the in-app hub are ignored.
    private static let driverMessages: Set<String> = ["state", "status", "rx", "tx"]
    private enum Source { case driver, hub, mac }

    private let session: URLSession
    private var task: URLSessionWebSocketTask?
    private var generation = 0
    private var heartbeat: Task<Void, Never>?
    private var retry: Task<Void, Never>?
    private var retryDelay: Double = 1

    private static let storeKey = "hub.address"
    static let peerName = "iPhone · CameraMCP"

    init() {
        let cfg = URLSessionConfiguration.default
        cfg.waitsForConnectivity = false
        cfg.timeoutIntervalForRequest = 8
        session = URLSession(configuration: cfg)
        if let data = UserDefaults.standard.data(forKey: Self.storeKey),
           let saved = try? JSONDecoder().decode(HubAddress.self, from: data) {
            address = saved
            link = .offline("Not connected yet")
        }
    }

    // MARK: - Hosting (the hub runs in this app)

    /// Join the in-app hub as its first controller.
    func host(_ hub: LabHub) {
        disconnect()
        address = nil
        UserDefaults.standard.removeObject(forKey: Self.storeKey)
        localHub = hub
        isHost = true
        link = .online
        rtt = nil
        let peer = HubPeer(id: hub.nid("d"), transport: .app, kind: "iPhone", browser: "Flow Lab app",
                           name: "This iPhone · CameraMCP", local: true, grant: .app) { [weak self] text in self?.handle(text, from: .hub) }
        localPeer = peer
        hub.addPeer(peer)
    }

    func leaveHost() {
        if let localPeer { localHub?.removePeer(localPeer) }
        localPeer = nil
        localHub = nil
        isHost = false
        useLocalDevices(nil)
        gimbal = GimbalState()
        peers = []
        link = address == nil ? .unpaired : .offline("Not connected yet")
    }

    /// This phone holds its devices (nil: it doesn't, or not any more).
    func useLocalDevices(_ devices: DeviceManager?) {
        localDevices = devices
        useLocalGimbal(devices?.gimbal)
    }

    private func useLocalGimbal(_ driver: (any GimbalControl)?) {
        guard driver !== localGimbal else { return }
        localGimbal?.observer = nil
        localGimbal = driver
        gimbalIsLocal = driver != nil
        guard let driver else { return }
        driver.observer = { [weak self] m in self?.handle(m, from: .driver) }
        gimbal = GimbalState()
        gimbal.apply(driver.state)
        if let flags = driver.statusFlags { gimbal.apply(["flags": flags]) }
    }

    // MARK: - Pairing

    func pair(with newAddress: HubAddress) {
        address = newAddress
        if let data = try? JSONEncoder().encode(newAddress) {
            UserDefaults.standard.set(data, forKey: Self.storeKey)
        }
        connect()
    }

    func forget() {
        disconnect()
        address = nil
        UserDefaults.standard.removeObject(forKey: Self.storeKey)
        link = .unpaired
    }

    // MARK: - Connection lifecycle

    func connect() {
        guard !isHost else { return }
        guard let address, let url = address.wsURL else { link = .unpaired; return }
        retry?.cancel()
        generation += 1
        let gen = generation
        task?.cancel(with: .goingAway, reason: nil)
        link = .connecting

        var req = URLRequest(url: url)
        req.timeoutInterval = 6
        // The hub guesses the device from the User-Agent until our whoami arrives.
        req.setValue("FlowLab/1 (iPhone; native app)", forHTTPHeaderField: "User-Agent")
        let t = session.webSocketTask(with: req)
        task = t
        t.resume()
        receive(on: t, gen: gen)
        send(["op": "whoami", "name": Self.peerName, "kind": "iPhone", "browser": "Flow Lab app"])
        startHeartbeat(gen: gen)
    }

    /// Reconnect only if we are not already up (cheap to call on every foreground).
    func ensureConnected() {
        guard !isHost, address != nil else { return }
        switch link {
        case .online, .connecting:
            // A socket can die silently while suspended; the heartbeat will notice,
            // but if nothing arrived for a while, don't wait for it.
            if let last = lastMessageAt, Date().timeIntervalSince(last) > 6 { connect() }
        default:
            connect()
        }
    }

    func disconnect() {
        guard !isHost else { return }
        generation += 1
        retry?.cancel()
        heartbeat?.cancel()
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
        if address != nil { link = .offline("Disconnected") }
    }

    private func dropped(_ reason: String, gen: Int) {
        guard gen == generation else { return }
        heartbeat?.cancel()
        task = nil
        link = .offline(reason)
        retry?.cancel()
        let delay = retryDelay
        retryDelay = min(retryDelay * 1.6, 8)
        retry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.connect()
        }
    }

    private func startHeartbeat(gen: Int) {
        heartbeat?.cancel()
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let self, gen == self.generation else { return }
                var ping: [String: Any] = ["op": "ping", "t": CACurrentMediaTime() * 1000]
                if let rtt = self.rtt { ping["rtt"] = rtt }
                self.send(ping)
                if let last = self.lastMessageAt, Date().timeIntervalSince(last) > 7 {
                    self.dropped("Hub stopped answering", gen: gen)
                    return
                }
            }
        }
    }

    private func receive(on t: URLSessionWebSocketTask, gen: Int) {
        t.receive { [weak self] result in
            Task { @MainActor in
                guard let self, gen == self.generation else { return }
                switch result {
                case .failure(let error):
                    self.dropped(Self.describe(error), gen: gen)
                case .success(let message):
                    switch message {
                    case .string(let s): self.handle(s, from: .mac)
                    case .data(let d): if let s = String(data: d, encoding: .utf8) { self.handle(s, from: .mac) }
                    @unknown default: break
                    }
                    self.receive(on: t, gen: gen)
                }
            }
        }
    }

    private static func describe(_ error: Error) -> String {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorCannotConnectToHost, NSURLErrorTimedOut:
                return "Can't reach the Lab — is it running on the Mac?"
            case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost:
                return "No Wi-Fi connection to the Mac"
            case NSURLErrorBadServerResponse:
                return "The Lab refused the pairing key — scan its QR code again"
            default: break
            }
        }
        return error.localizedDescription
    }

    // MARK: - Sending

    func send(_ msg: [String: Any]) {
        if let localHub, let localPeer {
            Task { await localHub.receive(msg, from: localPeer) }
            return
        }
        guard let task,
              JSONSerialization.isValidJSONObject(msg),
              let data = try? JSONSerialization.data(withJSONObject: msg),
              let text = String(data: data, encoding: .utf8) else { return }
        task.send(.string(text)) { _ in }
    }

    /// One of the gimbal's controls by name (`back_center`, `flip_180`…), as the Lab lists them.
    func command(_ name: String, _ args: [String: Any] = [:]) {
        guard let g = localGimbal, let dm = localDevices else { return send(["op": "cmd", "name": name, "args": args]) }
        guard g.enabled else { return addOnOff() }
        let peer = localPeer
        Task {
            do { _ = try await dm.call(device: g.id, control: name, args: args, peer: peer) } catch { self.problem(error.localizedDescription) }
        }
    }

    /// Virtual joystick, -127…127 each axis (+y = up). The driver streams it to the gimbal at
    /// 10 Hz and stops on its own 400 ms after the last update, so call this ~10×/s while held.
    func joystick(x: Int, y: Int) {
        guard let g = localGimbal, let dm = localDevices else { return send(["op": "joy", "x": x, "y": y]) }
        guard g.enabled else { return }   // a stream: one message when it starts is enough
        if let busy = dm.joystick(x: x, y: y, by: localPeer), Date().timeIntervalSince(lastBusyNote) > 2 {
            lastBusyNote = Date()
            problem(busy.localizedDescription)
        }
    }

    func stopAll() {
        guard let g = localGimbal, let dm = localDevices else { return send(["op": "stop"]) }
        guard g.enabled else { return addOnOff() }
        let peer = localPeer
        Task {
            await dm.stopMotion(g.id, by: peer)
            if localHub == nil { self.note(.note, "STOP sent (joystick 0,0 + run-control idle).") }
        }
    }

    func connectGimbal() {
        guard let g = localGimbal, let dm = localDevices else { return send(["op": "connect"]) }
        guard g.enabled else { return addOnOff() }
        dm.connectAccessory(g.id, by: localPeer)
    }

    func disconnectGimbal() {
        guard let g = localGimbal, let dm = localDevices else { return send(["op": "disconnect"]) }
        guard g.enabled else { return addOnOff() }
        Task { await dm.disconnectAccessory(g.id) }
    }

    private func addOnOff() { note(.error, "No gimbal add-on is on.") }

    /// A failed local gimbal command: told to every controller while the hub runs (as before),
    /// otherwise only here.
    private func problem(_ msg: String) {
        if let localHub { localHub.note(msg, level: "error") } else { note(.error, msg) }
    }

    // MARK: - Receiving

    private func handle(_ text: String, from source: Source) {
        guard let data = text.data(using: .utf8),
              let m = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        handle(m, from: source)
    }

    private func handle(_ m: [String: Any], from source: Source) {
        guard let type = m["type"] as? String else { return }
        if source == .hub, gimbalIsLocal, Self.driverMessages.contains(type) { return }   // already had it from the driver
        if source != .driver { lastMessageAt = Date() }

        switch type {
        case "hello":
            link = .online
            retryDelay = 1
            myPeerId = m["you"] as? String
            catalog = (m["catalog"] as? [[String: Any]] ?? []).compactMap(CommandSpec.init)
            gimbal.apply(m)
            applyPeers(m)
            note(.note, isHost ? "Hub running on this iPhone" : "Joined the hub at \(address?.display ?? "?")")
        case "state":
            let before = gimbal.conn
            gimbal.apply(m)
            if before != gimbal.conn { note(.note, "Gimbal \(gimbal.conn)", detail: gimbal.msg) }
        case "peers":
            applyPeers(m)
        case "status":
            if let b = m["battery"] as? Int, b != gimbal.battery { gimbal.battery = b }
            if let flags = m["flags"] as? [String: Any], let v = flags["landscape"] as? Bool, v != gimbal.landscape { gimbal.landscape = v }
            statusPayload = m["payload"] as? String
        case "pong":
            if let t = m["t"] as? Double { rtt = (CACurrentMediaTime() * 1000 - t).rounded() }
        case "tx":
            let who = m["src_label"] as? String ?? "hub"
            note(.sent, "\(m["name"] as? String ?? "?") · \(who)", detail: m["hex"] as? String)
        case "rx":
            let kind = m["kind"] as? String
            if kind == "button", let label = m["label"] as? String {
                if !label.hasPrefix("touch_bar:touch_") && !label.hasPrefix("joystick:rc_src") {
                    note(.button, label.replacingOccurrences(of: "_", with: " "))
                }
                let parts = label.split(separator: ":", maxSplits: 1).map(String.init)
                // touch_start/end fire alongside most wheel presses; don't let them hide the real button.
                let incidental = label == "touch_bar:touch_start" || label == "touch_bar:touch_end"
                if let control = Self.controlForEvent[parts[0]], !incidental {
                    lastPress = Press(control: control,
                                      gesture: (parts.count > 1 ? parts[1] : "").replacingOccurrences(of: "_", with: " "))
                }
                // A local press was bound once by the device manager; only a Mac's are ours to forward.
                if source == .mac { onButton?(label) }
            } else if kind == "reply" {
                note(.reply, "reply \(m["ack"] as? String ?? "")", detail: m["hex"] as? String)
            }
        case "remote":
            if let action = m["action"] as? String {
                let from = m["src_label"] as? String
                note(.button, "remote \(action.replacingOccurrences(of: "_", with: " "))", detail: from.map { "from \($0)" })
                // The in-app hub already ran it through the Device Manager; a Mac's Lab can't.
                if !isHost { onRemote?(action, from) }
            }
        case "log":
            let level = m["level"] as? String
            note(level == "error" ? .error : .note, m["msg"] as? String ?? "")
        default:
            break // pulse, mapping: only the web map uses them
        }
    }

    private func applyPeers(_ m: [String: Any]) {
        if let list = m["peers"] as? [[String: Any]] { peers = list.compactMap(Peer.init) }
        if let hub = m["hub"] as? [String: Any] { hubHostname = hub["hostname"] as? String }
    }

    private func note(_ kind: HubEvent.Kind, _ text: String, detail: String? = nil) {
        events.insert(HubEvent(time: Date(), kind: kind, text: text, detail: detail), at: 0)
        if events.count > 200 { events.removeLast(events.count - 200) }
    }
}
