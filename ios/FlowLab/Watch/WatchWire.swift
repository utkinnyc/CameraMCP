import Foundation

// The messages between the watch app and the iPhone app. This file is compiled into both
// (see project.yml), so the two ends can't drift apart.
//
// WatchConnectivity carries property-list dictionaries. The watch sends `["op": …]` requests.
// The phone answers `hello` with its state, pushes the state again whenever it changes, and
// sends short `toast` lines (how an action ended). Live picture frames travel as raw JPEG
// data, one at a time: the watch's reply to a frame is what releases the next one.
//
// Joystick and gimbal messages also carry `s` (a number the watch app picks when it starts)
// and `n` (a counter). Messages can arrive late or out of order, and the phone uses the pair
// to drop a joystick update that is older than one it already has, or older than a STOP.

enum WatchOp: String {
    /// watch → phone: "what is your state?" The reply is a `WatchState`.
    case hello
    /// watch → phone: `x`, `y` in −127…127, + y = up. Sent about 10 times a second while held.
    case joy
    /// watch → phone: `do` = a `WatchGimbalAction`.
    case gimbal
    /// watch → phone: `do` = a `WatchCameraAction`.
    case camera
    /// watch → phone: `on` = send live picture frames, when there are any. Repeated every few
    /// seconds while the picture page is showing; the phone stops by itself when these stop.
    case view
    /// phone → watch: `state` = a `WatchState`.
    case state
    /// phone → watch: `text`, and `good` (true = it worked, false = it didn't, absent = just news).
    case toast
}

enum WatchGimbalAction: String {
    case connect, recenter, level, rotate, flip, stop
}

enum WatchCameraAction: String {
    case shutter, zoomIn, zoomOut, nextLens, photo, video, flipCamera, torch
}

/// Everything the watch shows about the phone, the gimbal and the camera.
struct WatchState: Equatable {
    /// The phone's hub: setup (first-run choice not made yet) | connecting | online | offline.
    var hub = "unknown"
    var hubMsg: String?
    /// The hub runs in the iPhone app. False: the phone has joined the Lab on a Mac.
    var host = true

    /// The gimbal add-on is on. Off: the watch is a camera remote only. (Older phones don't
    /// send it, and always had the gimbal.)
    var gimbal = true
    /// The gimbal's Bluetooth link: disconnected | scanning | connecting | connected.
    var conn = "disconnected"
    var gimbalMsg = ""
    var battery: Int?
    var landscape: Bool?
    /// The camera's real tilt above the horizon in whole degrees, from the phone's sensors.
    var tilt: Int?

    /// The phone's camera screen is open and the camera is running.
    var camera = false
    var mode = "Video"
    var recording = false
    /// When the recording started, as seconds since 1970.
    var recStart: Double?
    var zoom = "1"
    var front = false
    /// nil = this camera has no light.
    var torch: Bool?

    var phoneBattery: Int?
    /// warm | hot | too hot. nil = normal.
    var heat: String?

    var hubOnline: Bool { hub == "online" }
    var gimbalReady: Bool { hubOnline && gimbal && conn == "connected" }
    var gimbalBusy: Bool { conn == "scanning" || conn == "connecting" }

    init() {}

    init(_ m: [String: Any]) {
        hub = m["hub"] as? String ?? "unknown"
        hubMsg = m["hubMsg"] as? String
        host = m["host"] as? Bool ?? true
        gimbal = m["gimbal"] as? Bool ?? true
        conn = m["conn"] as? String ?? "disconnected"
        gimbalMsg = m["gimbalMsg"] as? String ?? ""
        battery = m["battery"] as? Int
        landscape = m["landscape"] as? Bool
        tilt = m["tilt"] as? Int
        camera = m["camera"] as? Bool ?? false
        mode = m["mode"] as? String ?? "Video"
        recording = m["recording"] as? Bool ?? false
        recStart = m["recStart"] as? Double
        zoom = m["zoom"] as? String ?? "1"
        front = m["front"] as? Bool ?? false
        torch = m["torch"] as? Bool
        phoneBattery = m["phoneBattery"] as? Int
        heat = m["heat"] as? String
    }

    /// Property-list types only, with absent values left out.
    var dict: [String: Any] {
        var m: [String: Any] = ["hub": hub, "host": host, "gimbal": gimbal, "conn": conn, "gimbalMsg": gimbalMsg, "camera": camera,
                                "mode": mode, "recording": recording, "zoom": zoom, "front": front]
        m["hubMsg"] = hubMsg
        m["battery"] = battery
        m["landscape"] = landscape
        m["tilt"] = tilt
        m["recStart"] = recStart
        m["torch"] = torch
        m["phoneBattery"] = phoneBattery
        m["heat"] = heat
        return m
    }
}
