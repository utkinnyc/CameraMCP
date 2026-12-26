import Foundation
import Observation
import UIKit
import WatchConnectivity
import WatchKit

/// The watch's line to the CameraMCP iPhone app, which is the camera and the hub
/// (see FlowLab/Watch/WatchBridge.swift; the messages are in FlowLab/Watch/WatchWire.swift).
@MainActor
@Observable
final class WatchLink: NSObject {
    /// A short line from the phone: how an action ended, or a button pressed on the gimbal.
    struct Toast: Equatable {
        let id = UUID()
        let text: String
        /// true = it worked, false = it didn't, nil = just news.
        let good: Bool?
    }

    private(set) var reachable = false
    /// The phone has been out of reach for longer than a blip (or never answered yet).
    /// watchOS makes the link unreachable for a few seconds at a time while the app is open
    /// (on a real watch: 1–7 s, every 10–25 s), so a short gap keeps the controls on screen.
    private(set) var away = true
    /// What the phone last reported.
    private(set) var state = WatchState()
    private(set) var heardFromPhone = false
    private(set) var toast: Toast?
    private(set) var error: String?
    /// The camera's live picture, while the phone is sending it.
    private(set) var picture: UIImage?

    @ObservationIgnored private let launch = Int.random(in: 1...Int(Int32.max))
    @ObservationIgnored private var sent = 0
    @ObservationIgnored private var joyNext: (x: Int, y: Int)?
    @ObservationIgnored private var joyInFlight: Int?
    @ObservationIgnored private var joySent = 0
    @ObservationIgnored private var pictureWatchdog: Task<Void, Never>?
    @ObservationIgnored private var toastTimer: Task<Void, Never>?
    @ObservationIgnored private var awayTimer: Task<Void, Never>?
    /// The app is in front and awake. watchOS makes it inactive whenever the screen dims (wrist
    /// down, Always On), and the phone is unreachable until it wakes: that is sleep, not "away".
    @ObservationIgnored private var active = true
    private static let blip: Duration = .seconds(8)

    /// The phone answers. (`state` alone may be a stale context from before it went away.)
    var phoneHere: Bool { heardFromPhone && !away }
    /// The gimbal can be moved.
    var ready: Bool { phoneHere && state.gimbalReady }
    /// The phone's camera can be used.
    var cameraLive: Bool { phoneHere && state.camera }

    func activate() {
        WatchLog.note("launch args=\(ProcessInfo.processInfo.arguments.dropFirst().joined(separator: " "))")
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    // MARK: - Sending

    /// Ask the phone for its current state (this also wakes the CameraMCP app if it was suspended).
    func hello() {
        #if DEBUG
        if demoing { return }
        #endif
        guard WCSession.default.activationState == .activated else {
            WatchLog.note("hello skipped: activation=\(WCSession.default.activationState.rawValue)")
            return
        }
        WatchLog.note("hello sent reachable=\(WCSession.default.isReachable)")
        WCSession.default.sendMessage(["op": WatchOp.hello.rawValue], replyHandler: { reply in
            nonisolated(unsafe) let reply = reply
            WatchLog.note("hello reply keys=\(reply.count)")
            Task { @MainActor in self.apply(reply) }
        }, errorHandler: { err in
            WatchLog.note("hello error code=\((err as NSError).code)")
            Task { @MainActor in self.failed(err) }
        })
    }

    /// -127…127 per axis, +y = up. Call ~10×/s while held and once with 0,0 on release;
    /// the phone also lets go by itself if these stop arriving.
    ///
    /// Only one update is on its way at a time: the next one leaves when the phone has answered
    /// (or after half a second without an answer), and it is always the newest. A slow link
    /// then means fewer updates, never a queue of old ones for the gimbal to keep following
    /// after you have let go.
    func joystick(x: Int, y: Int) {
        joyNext = (x, y)
        pumpJoystick()
    }

    private func pumpJoystick() {
        guard joyInFlight == nil, let next = joyNext else { return }
        joyNext = nil
        let s = WCSession.default
        guard s.activationState == .activated, s.isReachable else { return }
        joySent += 1
        let id = joySent
        joyInFlight = id
        let done: @Sendable () -> Void = {
            Task { @MainActor in
                guard self.joyInFlight == id else { return }
                self.joyInFlight = nil
                self.pumpJoystick()
            }
        }
        s.sendMessage(numbered(["op": WatchOp.joy.rawValue, "x": next.x, "y": next.y]), replyHandler: { _ in done() }, errorHandler: { _ in done() })
        Task {
            try? await Task.sleep(for: .milliseconds(500))
            done()
        }
    }

    func gimbal(_ action: WatchGimbalAction) {
        if action == .stop { joyNext = nil }   // nothing older than a STOP should follow it
        send(numbered(["op": WatchOp.gimbal.rawValue, "do": action.rawValue]))
    }

    /// Lets the phone tell which of two messages was sent first (see WatchWire.swift).
    private func numbered(_ msg: [String: Any]) -> [String: Any] {
        sent += 1
        var m = msg
        m["s"] = launch
        m["n"] = sent
        return m
    }

    func camera(_ action: WatchCameraAction) {
        send(["op": WatchOp.camera.rawValue, "do": action.rawValue])
    }

    /// Ask for live picture frames, or say we're done. Repeat `true` every couple of seconds
    /// while the picture is on screen.
    func wantPicture(_ on: Bool) {
        send(["op": WatchOp.view.rawValue, "on": on], quiet: true)
        if !on { dropPicture() }
    }

    private func send(_ msg: [String: Any], quiet: Bool = false) {
        let s = WCSession.default
        guard s.activationState == .activated else { return }
        guard s.isReachable else {
            if !quiet { WatchLog.note("send \(msg["op"] ?? "?") skipped: not reachable") }
            if !quiet { show(Toast(text: "iPhone not reachable", good: false)) }
            return
        }
        if !quiet { WatchLog.note("send \(msg["op"] ?? "?") \(msg["do"] ?? "")") }
        s.sendMessage(msg, replyHandler: nil) { err in
            WatchLog.note("send \(msg["op"] ?? "?") error code=\((err as NSError).code)")
            Task { @MainActor in if !quiet { self.failed(err) } }
        }
    }

    private func failed(_ err: Error) {
        let code = (err as NSError).code
        let text = code == WCError.notReachable.rawValue || code == WCError.messageReplyTimedOut.rawValue
            ? "Open CameraMCP on your iPhone"
            : err.localizedDescription
        error = text
        if heardFromPhone { show(Toast(text: text, good: false)) }
    }

    /// A gap shorter than `blip` is ridden out: the picture freezes and then clears by itself
    /// (`took`), actions sent meanwhile say the iPhone isn't reachable, and the joystick stops
    /// sending (the phone lets the gimbal go). A longer one shows "Open CameraMCP on your iPhone".
    private func setReachable(_ r: Bool) {
        #if DEBUG
        if demoing { reachable = true; away = false; return }   // the made-up phone never goes away
        #endif
        if r != reachable { WatchLog.note("reachable \(r) companionInstalled=\(WCSession.default.isCompanionAppInstalled)") }
        reachable = r
        awayTimer?.cancel()
        if r {
            if away { WatchLog.note("away false") }
            away = false
            return
        }
        armAway()
    }

    /// The screen woke or dimmed. Asleep, nothing counts toward "away" (a timer would only fire
    /// late, the moment the app wakes, and flash "Open CameraMCP on your iPhone" while the link
    /// comes back); awake again, the link gets a fresh `blip` to return.
    func sceneChanged(active: Bool) {
        self.active = active
        if active {
            if !reachable { armAway() }
            hello()
        } else {
            awayTimer?.cancel()
            dropPicture()
        }
    }

    private func armAway() {
        awayTimer?.cancel()
        guard active else { return }
        awayTimer = Task { [weak self] in
            try? await Task.sleep(for: Self.blip)
            guard !Task.isCancelled, let self, !self.reachable else { return }
            WatchLog.note("away true (unreachable for \(Self.blip))")
            self.away = true
            self.dropPicture()
        }
    }

    // MARK: - Receiving

    private func apply(_ m: [String: Any]) {
        #if DEBUG
        if demoing { return }
        #endif
        guard !m.isEmpty else { return }
        let new = WatchState(m)
        let old = state
        let first = !heardFromPhone
        if first || new.gimbal != old.gimbal || new.camera != old.camera || new.hub != old.hub {
            WatchLog.note("state hub=\(new.hub) gimbal=\(new.gimbal) camera=\(new.camera) conn=\(new.conn)")
        }
        heardFromPhone = true
        error = nil
        state = new
        guard !first else { return }
        // The wrist says what changed, so there's no need to look.
        let device = WKInterfaceDevice.current()
        if new.recording != old.recording {
            device.play(new.recording ? .start : .stop)
        } else if new.gimbal && new.conn == "connected" && old.conn != "connected" {
            device.play(.success)
        }
    }

    private func handle(_ m: [String: Any]) {
        switch (m["op"] as? String).flatMap(WatchOp.init) {
        case .state:
            if let s = m["state"] as? [String: Any] { apply(s) }
        case .toast:
            guard let text = m["text"] as? String else { return }
            let t = Toast(text: text, good: m["good"] as? Bool)
            if let good = t.good { WKInterfaceDevice.current().play(good ? .success : .failure) }
            show(t)
        default:
            break
        }
    }

    private func show(_ t: Toast) {
        toast = t
        toastTimer?.cancel()
        toastTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(t.text.count > 40 ? 4 : 2.5))
            guard !Task.isCancelled else { return }
            self?.toast = nil
        }
    }

    @ObservationIgnored private var frames = (count: 0, since: Date())

    private func took(_ image: UIImage) {
        frames.count += 1
        if Date().timeIntervalSince(frames.since) >= 5 {
            WatchLog.note("frames \(frames.count) in 5s")
            frames = (0, Date())
        }
        picture = image
        // A picture that stopped moving is worse than none: drop it when frames stop.
        pictureWatchdog?.cancel()
        pictureWatchdog = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled else { return }
            self?.picture = nil
        }
    }

    private func dropPicture() {
        pictureWatchdog?.cancel()
        picture = nil
    }

    #if DEBUG
    /// Set by `demo`: the real session (no phone on a Simulator) must not override the made-up one.
    @ObservationIgnored private var demoing = false

    /// A made-up phone, gimbal and camera, for looking at layouts on a Simulator with no
    /// phone behind it (`-script "demo=recording"`, see WatchScript.swift).
    func demo(_ variant: String) {
        demoing = true
        var s = WatchState()
        s.hub = "online"
        s.gimbal = variant != "noaddon"
        s.conn = variant == "nogimbal" || variant == "noaddon" ? "disconnected" : "connected"
        s.battery = 87
        s.landscape = variant == "landscape"
        s.tilt = -3
        s.camera = true
        s.torch = variant == "torch"
        s.zoom = "2.5"
        s.phoneBattery = 64
        s.heat = variant == "hot" ? "hot" : nil
        if variant == "recording" {
            s.recording = true
            s.recStart = Date().timeIntervalSince1970 - 73
        }
        if variant == "photo" { s.mode = "Photo" }
        setReachable(true)
        heardFromPhone = true
        state = s
        let size = variant == "landscape" ? CGSize(width: 400, height: 225) : CGSize(width: 225, height: 400)
        pictureWatchdog?.cancel()
        picture = variant == "nopicture" ? nil : Self.testCard(size)
        if variant == "toast" { show(Toast(text: "Camera is level", good: true)) }
    }

    private static func testCard(_ size: CGSize) -> UIImage? {
        guard let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let colors = [CGColor(red: 0.2, green: 0.7, blue: 0.75, alpha: 1), CGColor(red: 0.3, green: 0.25, blue: 0.7, alpha: 1)] as CFArray
        if let gradient = CGGradient(colorsSpace: nil, colors: colors, locations: nil) {
            ctx.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: size.width, y: size.height), options: [])
        }
        ctx.setFillColor(CGColor(gray: 1, alpha: 0.9))
        ctx.fillEllipse(in: CGRect(x: size.width / 2 - 40, y: size.height / 2 - 40, width: 80, height: 80))
        return ctx.makeImage().map { UIImage(cgImage: $0) }
    }
    #endif
}

extension WatchLink: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {
        let reachable = session.isReachable
        WatchLog.note("activated state=\(state.rawValue) reachable=\(reachable) error=\(error.map { "\(($0 as NSError).code)" } ?? "none")")
        nonisolated(unsafe) let context = session.receivedApplicationContext
        Task { @MainActor in
            #if DEBUG
            if self.demoing { return }   // keep the made-up state, not a stale one from a real phone
            #endif
            self.setReachable(reachable)
            // Shown until the phone answers; `phoneHere` stays false until it does.
            if !context.isEmpty { self.state = WatchState(context) }
            self.hello()
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        let reachable = session.isReachable
        Task { @MainActor in
            self.setReachable(reachable)
            if reachable { self.hello() }
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        nonisolated(unsafe) let m = applicationContext
        Task { @MainActor in self.apply(m) }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        nonisolated(unsafe) let m = message
        Task { @MainActor in self.handle(m) }
    }

    /// A live picture frame. Answering it is what lets the phone send the next one.
    nonisolated func session(_ session: WCSession, didReceiveMessageData messageData: Data,
                             replyHandler: @escaping (Data) -> Void) {
        replyHandler(Data())
        guard let image = UIImage(data: messageData) else { return }
        Task { @MainActor in self.took(image) }
    }
}
