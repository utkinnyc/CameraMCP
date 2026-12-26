import DeviceContracts
import Foundation

// One path for every action on a device, and one owner of a device's motors at a time.
//
//   phone screens ─┐
//   Watch ─────────┤                          ┌─ motion lease: person's live stick
//   Lab pages ─────┼─▶ DeviceManager ─────────┤   > person's one-shot > agent > rules/jobs
//   agents (MCP) ──┤   call / joystick / stop └─▶ the device's driver
//   rules ─────────┘
//
// Nobody drives an accessory's driver directly: the screens, the Watch, the hub's legacy Lab
// messages and agents all come through here, so the lease sees every hand on the gimbal.
// The lease is vendor-free: a control is "motion" when its ControlSpec says so, and the caller's
// rank comes from its `origin`.

/// Who may move a device right now, and until when.
struct MotionLease {
    let device: String
    let callerId: String
    let label: String
    let origin: CallerOrigin
    /// A person's hand on a live stick (outranks the same person's one-shot actions).
    let live: Bool
    /// Seconds since 1970 after which the lease lapses by itself.
    var until: Double
    /// Tells this acquisition apart from a later one by the same caller.
    let seq: Int

    /// person live 5 > person one-shot 4 > agent 2 > automation 0.
    var rank: Int { origin.rawValue * 2 + (live ? 1 : 0) }

    var json: [String: Any] {
        ["owner": label, "origin": origin.name, "live_stick": live,
         "expires_in_s": max(0, ((until - Date().timeIntervalSince1970) * 10).rounded() / 10)]
    }
}

extension DeviceManager {
    /// A live stick keeps its lease this long after its last update (the gimbal coasts, and a
    /// hand that pauses for a moment keeps it).
    static let stickHold = 0.6
    /// A motion call (move, point_at, level…) holds its lease while it runs, at most this long.
    static let callHold = 60.0

    /// Caller ids and labels for calls without a caller: the app's own screens, with no hub.
    private static let localId = "local"
    private static let localLabel = "This iPhone"

    private func who(_ caller: (any DeviceCaller)?) -> (id: String, label: String, origin: CallerOrigin) {
        guard let caller else { return (Self.localId, Self.localLabel, .person) }
        return (caller.id, caller.label, caller.origin)
    }

    /// Who is moving the device now, nil when nobody (or their lease lapsed).
    func motionOwner(_ deviceId: String) -> MotionLease? {
        guard let lease = motionLeases[deviceId], lease.until > Date().timeIntervalSince1970 else { return nil }
        return lease
    }

    /// Take the device's motors, or throw `DeviceBusy` when someone who comes first holds them.
    /// Answers true when it took them from someone who ranks lower: that caller's motion must
    /// be stopped first.
    func acquireMotion(_ deviceId: String, by caller: (any DeviceCaller)?, live: Bool, hold: Double) throws -> (seq: Int, preempted: Bool) {
        let me = who(caller)
        let now = Date().timeIntervalSince1970
        motionSeq += 1
        let mine = MotionLease(device: deviceId, callerId: me.id, label: me.label, origin: me.origin, live: live,
                               until: now + hold, seq: motionSeq)
        var preempted = false
        if let current = motionOwner(deviceId), current.callerId != me.id {
            guard mine.rank > current.rank else {
                throw DeviceBusy(device: device(deviceId)?.title ?? deviceId, owner: current.label, ownerOrigin: current.origin)
            }
            preempted = true
            hub?.note("\(me.label) took the \(deviceId) over from \(current.label).", level: "warn")
        }
        motionLeases[deviceId] = mine
        return (mine.seq, preempted)
    }

    /// Give the motors back, unless someone else took them meanwhile.
    func releaseMotion(_ deviceId: String, seq: Int) {
        if motionLeases[deviceId]?.seq == seq { motionLeases[deviceId] = nil }
    }

    /// Stop whatever the device's previous owner had it doing (without telling the device to
    /// idle: the new owner's command follows at once).
    private func interrupt(_ deviceId: String) async {
        await (device(deviceId) as? any Accessory)?.stopAll(send: false)
    }

    /// A control call that moves the device: under the lease for as long as it runs. A built-in
    /// device (the phone's sensors tilting to see the floor) moves by moving the gimbal it sits
    /// on, so it takes the gimbal's lease.
    func callWithMotionLease(_ target: HubDevice, control: String, args: [String: Any],
                             peer: (any DeviceCaller)?) async throws -> [String: Any] {
        let moving = target is any Accessory ? target.id : (gimbal?.id ?? target.id)
        let lease = try acquireMotion(moving, by: peer, live: false, hold: Self.callHold)
        // Counted and logged only once it may run: a refused (busy) call isn't a call.
        hub?.noteCall(device: target.id, control: control, args: args, peer: peer)
        if lease.preempted { await interrupt(moving) }
        defer { releaseMotion(moving, seq: lease.seq) }
        return try await target.call(control, args: args, peer: peer)
    }

    // MARK: - The gimbal's stick, stop and link (every controller uses these)

    /// A live stick on the gimbal: the phone's joystick, the Watch's, a Lab page's. Call about
    /// 10 times a second while held; 0, 0 lets go. Answers why it was refused, if it was.
    @discardableResult
    func joystick(x: Int, y: Int, by caller: (any DeviceCaller)?) -> DeviceBusy? {
        guard let g = gimbal, g.enabled, device(g.id) != nil else { return nil }
        let me = who(caller)
        guard x != 0 || y != 0 else {
            // Letting go. Only the owner's release counts: someone else's zero must not stop them.
            if let owner = motionOwner(g.id), owner.callerId != me.id { return nil }
            g.joyUpdate(x: 0, y: 0, peer: caller)
            if var lease = motionLeases[g.id], lease.callerId == me.id {
                lease.until = Date().timeIntervalSince1970 + Self.stickHold
                motionLeases[g.id] = lease
            }
            return nil
        }
        do {
            let lease = try acquireMotion(g.id, by: caller, live: true, hold: Self.stickHold)
            if lease.preempted {
                Task {
                    await g.stopAll(send: false)
                    g.joyUpdate(x: x, y: y, peer: caller)
                }
                return nil
            }
        } catch let busy as DeviceBusy {
            return busy
        } catch {
            return nil
        }
        g.joyUpdate(x: x, y: y, peer: caller)
        return nil
    }

    /// Stop every motion of an accessory at once. Always allowed, whoever moves it: stopping is
    /// the one thing nobody needs a lease for. Ends the lease.
    func stopMotion(_ deviceId: String, by caller: (any DeviceCaller)?) async {
        motionLeases[deviceId] = nil
        guard let a = accessory(byDevice: deviceId), a.enabled else { return }
        await a.stopAll(send: true)
        hub?.note("STOP sent by \(who(caller).label).", level: "warn")
    }

    func connectAccessory(_ deviceId: String, by caller: (any DeviceCaller)?) {
        guard let a = accessory(byDevice: deviceId), a.enabled else { return }
        a.connect(by: caller)
    }

    func disconnectAccessory(_ deviceId: String) async {
        guard let a = accessory(byDevice: deviceId), a.enabled else { return }
        motionLeases[deviceId] = nil
        await a.disconnect()
    }

    /// The accessory with this device id ("gimbal"), on or off.
    func accessory(byDevice deviceId: String) -> (any Accessory)? { accessories.first { $0.id == deviceId } }

    // MARK: - The camera's button actions

    /// Shutter, zoom step or next lens, as a button does it: straight to the engine, fast.
    /// Used by rules, the Watch and the Lab's remote. `requireReady`: skip it unless the camera
    /// screen is showing (a remote press shouldn't capture from the settings page).
    @discardableResult
    func cameraInput(_ action: CameraInputAction, requireReady: Bool = true) -> Bool {
        guard let camera else { return false }
        if requireReady, !cameraAcceptsInput() { return false }
        switch action {
        case .shutter: camera.shutterPressed()
        case .zoomIn: camera.zoomStep(+1)
        case .zoomOut: camera.zoomStep(-1)
        case .nextLens: camera.cycleLens()
        }
        return true
    }
}
