import CameraKit
import CameraHub
import Foundation
import UIKit
import WatchConnectivity

/// The phone's end of the Apple Watch remote.
///
/// watchOS only allows low-level networking for audio and calling apps, so the watch can't
/// reach the hub's server. It talks to this app over WatchConnectivity instead, and this class
/// puts it on the hub as a controller of its own, next to the browser tabs and agents:
///
/// ```
/// Watch ──WatchConnectivity──▶ iPhone (CameraMCP: camera + hub) ──Bluetooth──▶ add-on gear
/// ```
///
/// - **Gimbal**: joystick, recenter, level, rotate, flip, stop. With the gimbal on this phone
///   they are its driver's own controls (through the in-app hub while it runs, called as the
///   watch). With the hub on a Mac they travel over the app's connection to it (and Level,
///   which needs the phone's sensors next to the gimbal, is not offered).
/// - **Camera**: the camera is this phone's wherever the hub lives, so those go through this
///   phone's Device Manager.
///
/// Everything goes through the Device Manager, never a driver directly: its motion lease must
/// see the watch's hand on the gimbal like every other.
/// - **Live picture**: small JPEG frames from the camera's frame tap while the watch asks.
///
/// The watch's joystick is re-sent to the gimbal at a steady 10 Hz (WatchConnectivity delivers
/// with jitter, and the gimbal driver lets go 400 ms after the last update) and released when
/// the watch goes quiet for `joyTimeout`. Messages are defined in `WatchWire.swift`.
@MainActor
final class WatchBridge: NSObject {
    private static let joyTimeout: TimeInterval = 0.6
    /// Frames keep flowing this long after the watch last asked for them.
    private static let viewTimeout: TimeInterval = 5
    /// The picture is sized for a watch screen: about 10 KB a frame.
    private static let frameSide = 400
    private static let frameRate = 8.0
    /// While the watch is steering, the joystick comes first: fewer frames share the link.
    private static let frameRateSteering = 4.0

    private let hub: HubClient
    private let camera: CameraController
    /// This phone's devices, always (the camera is here wherever the hub lives).
    private let devices: DeviceManager
    private var lastBusyToast = Date.distantPast
    /// The hub, while it runs in this app.
    private let host: () -> LabHub?
    /// This phone's devices, while it holds the gimbal itself (not joined to a Mac's Lab).
    private let local: () -> DeviceManager?
    private let cameraReady: () -> Bool
    /// The gimbal add-on is on.
    private let gimbalAddOn: () -> Bool
    /// Shows what the watch just did on the phone's screen.
    private let flash: (String) -> Void

    /// The watch as a controller on the in-app hub, while its app is open.
    private var peer: HubPeer?
    private weak var peerHub: LabHub?

    private var joy = (x: 0, y: 0)
    private var joyAt = Date.distantPast
    private var joyLoop: Task<Void, Never>?
    /// The newest joystick update and STOP handled, by the watch's own numbering.
    private var order = (launch: 0, joy: 0, stop: 0)

    private var viewUntil = Date.distantPast
    private var viewLoop: Task<Void, Never>?

    private var lastHeard = Date.distantPast
    /// When the watch app was last reachable. watchOS takes it out of reach for a few seconds
    /// at a time while it is open (on a real watch: 1–7 s, every 10–25 s), so it stays on the
    /// hub through such a gap instead of leaving and rejoining the live map.
    private var lastReachable = Date.distantPast
    private var lastState: WatchState?
    private var lastPressID: UUID?
    private var lastCaptureAt: Date?
    /// Values nothing announces (the phone's tilt, battery and heat) are polled while the watch looks.
    private var poll: Task<Void, Never>?

    init(hub: HubClient, camera: CameraController, devices: DeviceManager, host: @escaping () -> LabHub?,
         local: @escaping () -> DeviceManager?, cameraReady: @escaping () -> Bool, gimbalAddOn: @escaping () -> Bool, flash: @escaping (String) -> Void) {
        self.hub = hub
        self.camera = camera
        self.devices = devices
        self.host = host
        self.local = local
        self.cameraReady = cameraReady
        self.gimbalAddOn = gimbalAddOn
        self.flash = flash
        super.init()
    }

    func activate() {
        guard WCSession.isSupported() else { return }
        UIDevice.current.isBatteryMonitoringEnabled = true
        lastCaptureAt = camera.lastCapture?.at
        WCSession.default.delegate = self
        WCSession.default.activate()
        observe()
    }

    /// The hub moved (into this app, to a Mac, or back to the first-run choice).
    func hubChanged() {
        lastState = nil
        linkChanged()
    }

    private var reachable: Bool {
        WCSession.isSupported() && WCSession.default.activationState == .activated && WCSession.default.isReachable
    }

    /// The watch app is open. Its messages count as proof: `isReachable` can lag behind them.
    private var watchHere: Bool {
        reachable || Date().timeIntervalSince(lastHeard) < 6 || Date().timeIntervalSince(lastReachable) < 10
    }

    // MARK: - Phone → watch

    private func snapshot() -> WatchState {
        var s = WatchState()
        switch hub.link {
        case .unpaired: s.hub = "setup"
        case .connecting: s.hub = "connecting"
        case .online: s.hub = "online"
        case .offline(let why): s.hub = "offline"; s.hubMsg = why
        }
        s.host = hub.isHost
        s.gimbal = gimbalAddOn()
        s.conn = hub.gimbal.conn
        s.gimbalMsg = hub.gimbal.msg
        s.battery = hub.gimbal.battery
        s.landscape = hub.gimbal.isConnected ? hub.gimbal.landscape : nil
        if let sample = local()?.sensors.last, Date().timeIntervalSince1970 - sample.t < 2 {
            s.tilt = Int(sample.elevation.rounded())
        }

        let c = camera
        s.camera = cameraReady()
        s.mode = c.mode.rawValue
        s.recording = c.isRecording
        s.recStart = c.recordingStarted.map { ($0.timeIntervalSince1970 * 10).rounded() / 10 }
        s.zoom = CameraController.zoomLabel(c.displayZoom)
        s.front = c.position == .front
        s.torch = c.hasTorch ? c.torchOn : nil

        let d = UIDevice.current
        if d.batteryLevel >= 0 { s.phoneBattery = Int((d.batteryLevel * 100).rounded()) }
        switch ProcessInfo.processInfo.thermalState {
        case .fair: s.heat = "warm"
        case .serious: s.heat = "hot"
        case .critical: s.heat = "too hot"
        default: break
        }
        return s
    }

    /// Push the state whenever something the watch shows changes.
    private func observe() {
        withObservationTracking {
            _ = snapshot()
            _ = hub.lastPress
            _ = camera.lastCapture?.at
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.pushState()
                self.observe()
            }
        }
        pushState()
    }

    private func pushState() {
        let session = WCSession.default
        guard WCSession.isSupported(), session.activationState == .activated, session.isPaired,
              session.isWatchAppInstalled else { return }
        let state = snapshot()
        if state != lastState {
            lastState = state
            // The context is what the watch finds when it opens later; the message is for now.
            try? session.updateApplicationContext(state.dict)
            if session.isReachable {
                session.sendMessage(["op": WatchOp.state.rawValue, "state": state.dict], replyHandler: nil)
            }
        }
        // A button pressed on the gimbal's handle: news for the wrist, never queued. (Its
        // joystick, wheel and touch ring would be a stream of them, so those are left out.)
        if let p = hub.lastPress, p.id != lastPressID {
            lastPressID = p.id
            if let name = Self.buttonNames[p.control] { toast("\(name) · \(p.gesture)") }
        }
        // How a photo or a recording ended ("Video saved", or why it failed).
        if let last = camera.lastCapture, last.at != lastCaptureAt {
            lastCaptureAt = last.at
            toast(last.message, good: last.message.localizedCaseInsensitiveContains("saved"))
        }
    }

    private static let buttonNames = ["c": "C button", "shutter": "Shutter button", "switch": "Switch button",
                                      "m": "M button", "trigger": "Trigger"]

    private func toast(_ text: String, good: Bool? = nil) {
        guard watchHere else { return }
        var m: [String: Any] = ["op": WatchOp.toast.rawValue, "text": text]
        if let good { m["good"] = good }
        WCSession.default.sendMessage(m, replyHandler: nil)
    }

    /// The watch app came to the front, or went away.
    private func linkChanged() {
        if reachable { lastReachable = Date() }
        syncPeer()
        if reachable {
            lastState = nil
            pushState()
        } else if joyLoop != nil {
            stopJoystick()
        }
        watchWhileHere()
    }

    /// While the watch app is open: keep its state fresh, and notice when it has gone.
    private func watchWhileHere() {
        guard poll == nil, watchHere else { return }
        poll = Task { [weak self] in
            while !Task.isCancelled, let self, self.watchHere {
                try? await Task.sleep(for: .milliseconds(500))
                if self.reachable { self.lastReachable = Date() }
                self.pushState()
            }
            guard let self else { return }
            self.poll = nil
            self.syncPeer()
            if self.joyLoop != nil { self.stopJoystick() }
            self.viewUntil = .distantPast
        }
    }

    /// The watch shows on the hub's live map, and its commands are logged as its own, for as
    /// long as its app is open.
    private func syncPeer() {
        let lab = watchHere ? host() : nil
        if let peer, peerHub !== lab {
            peerHub?.removePeer(peer)
            self.peer = nil
            peerHub = nil
        }
        if let lab, peer == nil {
            let p = HubPeer(id: lab.nid("d"), transport: .watch, kind: "Apple Watch", browser: "CameraMCP watch app",
                            name: "Apple Watch", local: true, grant: .watch) { _ in }   // it hears from us, in `WatchState`
            peer = p
            peerHub = lab
            lab.addPeer(p)
        }
    }

    // MARK: - Watch → phone

    private func handle(_ m: [String: Any]) -> [String: Any]? {
        guard let op = (m["op"] as? String).flatMap(WatchOp.init) else { return nil }
        lastHeard = Date()
        syncPeer()
        watchWhileHere()
        switch op {
        case .hello:
            return snapshot().dict
        case .joy:
            guard gimbalAddOn(), inOrder(m) else { break }
            let x = Self.clamp(m["x"]), y = Self.clamp(m["y"])
            joy = (x, y)
            joyAt = Date()
            if x == 0 && y == 0 {
                stopJoystick()
            } else if joyLoop == nil {
                startJoystick()
            }
        case .gimbal:
            guard gimbalAddOn(), let action = (m["do"] as? String).flatMap(WatchGimbalAction.init) else { break }
            if action == .stop { _ = inOrder(m, stop: true) }
            gimbal(action)
        case .camera:
            if let action = (m["do"] as? String).flatMap(WatchCameraAction.init) { cameraDo(action) }
        case .view:
            if m["on"] as? Bool ?? true {
                viewUntil = Date().addingTimeInterval(Self.viewTimeout)
                startView()
            } else {
                viewUntil = .distantPast
            }
        case .state, .toast:
            break
        }
        return nil
    }

    /// Messages can arrive late. A joystick update is dropped if a newer one, or a STOP sent
    /// after it, has already been handled: the gimbal must not start moving again after STOP.
    private func inOrder(_ m: [String: Any], stop: Bool = false) -> Bool {
        guard let s = m["s"] as? Int, let n = m["n"] as? Int else { return true }
        if s != order.launch { order = (s, 0, 0) }   // the watch app restarted: its counter did too
        if stop {
            order.stop = max(order.stop, n)
            return true
        }
        guard n > order.joy, n > order.stop else { return false }
        order.joy = n
        return true
    }

    // MARK: Gimbal

    private func gimbal(_ action: WatchGimbalAction) {
        if action == .stop { stopJoystick() }
        guard let devices = local() else { return gimbalViaMac(action) }
        let peer = peer
        Task {
            do {
                switch action {
                case .connect:
                    if let g = devices.gimbal { devices.connectAccessory(g.id, by: peer) }
                case .stop:
                    if let g = devices.gimbal { await devices.stopMotion(g.id, by: peer) }
                case .recenter:
                    _ = try await devices.call(device: "gimbal", control: "recenter", args: [:], peer: peer)
                case .rotate:
                    _ = try await devices.call(device: "gimbal", control: "orientation", args: ["to": "toggle"], peer: peer)
                case .flip:
                    _ = try await devices.call(device: "gimbal", control: "flip", args: [:], peer: peer)
                case .level:
                    let result = try await devices.call(device: "gimbal", control: "level", args: ["tilt": 0], peer: peer)
                    if result["level"] as? Bool == true {
                        self.toast("Camera is level", good: true)
                    } else {
                        self.toast(result["note"] as? String ?? "Couldn't get it level", good: false)
                    }
                }
            } catch {
                self.toast(error.localizedDescription, good: false)
            }
        }
    }

    /// The hub is the Lab on a Mac: the same moves, as the Lab's own commands.
    private func gimbalViaMac(_ action: WatchGimbalAction) {
        hub.ensureConnected()
        switch action {
        case .connect: hub.connectGimbal()
        case .stop: hub.stopAll()
        case .recenter: hub.command("back_center")
        case .rotate: hub.command("toggle_vh")
        case .flip: hub.command("flip_180")
        case .level: toast("Level needs the hub on this iPhone", good: false)
        }
    }

    private func sendJoystick(x: Int, y: Int) {
        if let devices = local() {
            guard devices.gimbalEnabled else { return }
            if let busy = devices.joystick(x: x, y: y, by: peer), Date().timeIntervalSince(lastBusyToast) > 2 {
                lastBusyToast = Date()
                toast(busy.localizedDescription, good: false)
            }
        } else {
            hub.joystick(x: x, y: y)
        }
    }

    private func startJoystick() {
        joyLoop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if Date().timeIntervalSince(self.joyAt) > Self.joyTimeout {
                    // The watch went quiet (dropped link, wrist down): let go.
                    self.stopJoystick()
                    return
                }
                self.sendJoystick(x: self.joy.x, y: self.joy.y)
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    private func stopJoystick() {
        joyLoop?.cancel()
        joyLoop = nil
        joy = (0, 0)
        sendJoystick(x: 0, y: 0)
    }

    private static func clamp(_ v: Any?) -> Int {
        max(-127, min(127, (v as? NSNumber)?.intValue ?? 0))
    }

    // MARK: Camera

    private func cameraDo(_ action: WatchCameraAction) {
        guard cameraReady() else {
            toast("Open the camera in CameraMCP on your iPhone", good: false)
            return
        }
        let c = camera
        let shown: String
        // The engine's own button actions: the same path the gimbal's buttons take.
        func button(_ a: CameraInputAction) -> String {
            devices.cameraInput(a, requireReady: false)
            return a.shown
        }
        switch action {
        case .shutter: shown = button(.shutter)
        case .zoomIn: shown = button(.zoomIn)
        case .zoomOut: shown = button(.zoomOut)
        case .nextLens: shown = button(.nextLens)
        case .photo, .video:
            guard !c.isRecording else { return toast("Stop the recording first", good: false) }
            let mode = action == .photo ? "photo" : "video"
            return cameraCall("set_mode", ["mode": mode]) { [c] in c.mode.rawValue }
        case .flipCamera:
            guard !c.isRecording else { return toast("Can't switch cameras while recording", good: false) }
            return cameraCall("flip_camera", ["to": "toggle"]) { [c] in c.position == .front ? "Front camera" : "Back camera" }
        case .torch:
            guard c.hasTorch else { return toast("This camera has no light", good: false) }
            return cameraCall("set_torch", ["on": !c.torchOn]) { [c] in c.torchOn ? "Light on" : "Light off" }
        }
        flash("\(shown) · Watch")
        if let peer, let peerHub { peerHub.noteActivity(of: peer, "camera \(action.rawValue)") }
    }

    /// A camera control through the Device Manager, as the watch; shows what it did.
    private func cameraCall(_ control: String, _ args: [String: Any], shown: @escaping () -> String) {
        let peer = peer
        Task {
            do {
                _ = try await devices.call(device: "camera", control: control, args: args, peer: peer)
                self.flash("\(shown()) · Watch")
            } catch {
                self.toast(error.localizedDescription, good: false)
            }
        }
    }

    // MARK: Live picture

    private func startView() {
        guard viewLoop == nil else { return }
        viewLoop = Task { [weak self] in
            while !Task.isCancelled, let self, Date() < self.viewUntil, self.watchHere {
                let start = ProcessInfo.processInfo.systemUptime
                var sent = false
                if self.camera.liveViewEnabled,
                   let shot = await self.camera.frameTap.jpeg(maxWidth: Self.frameSide, maxHeight: Self.frameSide, quality: 0.45) {
                    sent = await Self.send(frame: shot.data)
                }
                // No picture, or the watch didn't take it: don't spin.
                let rate = self.joyLoop == nil ? Self.frameRate : Self.frameRateSteering
                let rest = sent ? 1 / rate - (ProcessInfo.processInfo.systemUptime - start) : 0.5
                if rest > 0 { try? await Task.sleep(for: .seconds(rest)) }
            }
            self?.viewLoop = nil
        }
    }

    /// One frame, and wait until the watch has it: a slow link gets fewer frames, not a queue.
    private nonisolated static func send(frame: Data) async -> Bool {
        await withCheckedContinuation { cont in
            let answer = FirstAnswer(cont)
            WCSession.default.sendMessageData(frame, replyHandler: { _ in answer.give(true) },
                                              errorHandler: { _ in answer.give(false) })
            // WatchConnectivity's own timeout is minutes long.
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) { answer.give(false) }
        }
    }
}

/// WatchConnectivity may report on one message more than once (an answer, and then an error
/// when the watch app closes), or after a very long time. Only the first report counts.
private final class FirstAnswer: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?

    init(_ continuation: CheckedContinuation<Bool, Never>) {
        self.continuation = continuation
    }

    func give(_ value: Bool) {
        lock.lock()
        let c = continuation
        continuation = nil
        lock.unlock()
        c?.resume(returning: value)
    }
}

extension WatchBridge: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {
        Task { @MainActor in self.linkChanged() }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        // Switched to another watch: reactivate for the new one.
        session.activate()
    }

    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        Task { @MainActor in self.linkChanged() }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        Task { @MainActor in self.linkChanged() }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        nonisolated(unsafe) let m = message
        Task { @MainActor in _ = self.handle(m) }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any],
                             replyHandler: @escaping ([String: Any]) -> Void) {
        nonisolated(unsafe) let m = message
        nonisolated(unsafe) let reply = replyHandler
        Task { @MainActor in reply(self.handle(m) ?? [:]) }
    }
}
