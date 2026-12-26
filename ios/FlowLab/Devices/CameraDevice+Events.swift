import DeviceContracts
import Foundation

/// The moments of the camera's state the rig can react to (rules), whoever caused them: the
/// screen, a gimbal button, the Watch, an agent.
struct CameraMoment: Equatable {
    var recording = false
    var mode = "video"
    var facing = "back"
    /// When the last photo or video finished saving, and whether it was a video.
    var captureAt: Date?
    var captureWasVideo = false
    var minutesLeft: Double?
    var thermal = "nominal"

    /// Under this many minutes of recording space, the camera reports `storage_low`.
    static let lowMinutes = 5.0

    /// What happened between two moments.
    static func events(from old: CameraMoment?, to new: CameraMoment) -> [(name: String, details: [String: String])] {
        guard let old else { return [] }   // the first look describes, it doesn't change
        var out: [(String, [String: String])] = []
        if new.recording != old.recording { out.append((new.recording ? "recording_started" : "recording_stopped", [:])) }
        if let at = new.captureAt, at != old.captureAt {
            out.append((new.captureWasVideo ? "video_saved" : "photo_saved", [:]))
        }
        if new.mode != old.mode { out.append(("mode_changed", ["mode": new.mode])) }
        if new.facing != old.facing { out.append(("camera_flipped", ["facing": new.facing])) }
        if let m = new.minutesLeft, m < lowMinutes, (old.minutesLeft ?? .infinity) >= lowMinutes {
            out.append(("storage_low", ["minutes_left": String(Int(m))]))
        }
        let hot: Set<String> = ["serious", "critical"]
        if hot.contains(new.thermal), !hot.contains(old.thermal) { out.append(("too_hot", ["thermal_state": new.thermal])) }
        return out
    }
}

extension CameraDevice: DeviceEventSource {
    var events: [EventSpec] { Self.eventSpecs }

    static let eventSpecs = [
        EventSpec(name: "recording_started", label: "Recording started"),
        EventSpec(name: "recording_stopped", label: "Recording stopped"),
        EventSpec(name: "photo_saved", label: "Photo saved"),
        EventSpec(name: "video_saved", label: "Video saved"),
        EventSpec(name: "mode_changed", label: "Photo / video mode changed"),
        EventSpec(name: "camera_flipped", label: "Front / back camera switched"),
        EventSpec(name: "storage_low", label: "Under 5 minutes of space left"),
        EventSpec(name: "too_hot", label: "Phone running hot"),
    ]

    /// The camera now, for `CameraMoment.events`.
    func moment() -> CameraMoment {
        let c = camera
        let s = audioMetadataState()
        return CameraMoment(recording: c.isRecording, mode: c.mode.rawValue.lowercased(),
                            facing: c.position == .front ? "front" : "back",
                            captureAt: c.lastCapture?.at, captureWasVideo: c.lastCapture?.videoSeconds != nil,
                            minutesLeft: s["record_minutes_left"] as? Double,
                            thermal: s["thermal_state"] as? String ?? "nominal")
    }

    /// Called on every observed change: reports what happened since the last look.
    func reportEvents() {
        let now = moment()
        for e in CameraMoment.events(from: lastMoment, to: now) {
            onEvent?(DeviceEvent(device: id, name: e.name, details: e.details))
        }
        lastMoment = now
    }
}
