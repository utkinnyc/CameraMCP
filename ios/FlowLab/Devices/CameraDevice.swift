import CameraKit
import AVFoundation
import Foundation
import ImageIO
import Observation
import UniformTypeIdentifiers
import DeviceContracts

/// The phone's own camera, as a device others can address: a thin adapter over
/// `CameraController`. It describes the controls and formats results; every action calls the
/// same engine methods as the camera screen, the gimbal's buttons and the Watch. It holds no
/// hub: whoever registers it sets `onStateChanged` to hear about changes.
@MainActor
final class CameraDevice: HubDevice {
    let id = "camera"
    let kind = "camera"
    let title = "iPhone camera"

    let camera: CameraController
    /// True while the camera screen is showing and the capture session runs.
    private let isReady: () -> Bool
    private var announceTask: Task<Void, Never>?
    /// Something that happened to the camera (recording started…), for the Device Manager's rules.
    var onEvent: ((DeviceEvent) -> Void)?
    /// The camera at the last look, so events report changes only.
    var lastMoment: CameraMoment?
    /// Called (at most 5 times a second) when something in `stateJSON()` changed.
    var onStateChanged: (() -> Void)?

    init(camera: CameraController, isReady: @escaping () -> Bool) {
        self.camera = camera
        self.isReady = isReady
        observe()
        lastMoment = moment()
    }

    // MARK: - State

    func stateJSON() -> [String: Any] {
        let c = camera
        func r2(_ v: Double) -> Double { (v * 100).rounded() / 100 }
        var s: [String: Any] = [
            "running": isReady(),
            "mode": c.mode.rawValue.lowercased(),
            "recording": c.isRecording,
            "facing": c.position == .front ? "front" : "back",
            "zoom": r2(Double(c.displayZoom)),
            "zoom_range": [r2(Double(c.zoomRange.lowerBound * c.displayMultiplier)), r2(Double(c.zoomRange.upperBound * c.displayMultiplier))],
            "lenses": c.lenses.map { r2(Double($0.factor * c.displayMultiplier)) },
            "exposure": c.manualExposure ? "manual" : "auto",
            "exposure_bias_ev": r2(Double(c.exposureBias)),
            "exposure_bias_range": [r2(Double(c.biasRange.lowerBound)), r2(Double(c.biasRange.upperBound))],
            "iso": Double(c.iso).rounded(),
            "iso_range": [Double(c.isoRange.lowerBound).rounded(), Double(c.isoRange.upperBound).rounded()],
            "shutter_seconds": c.shutter,
            "shutter": Self.shutterText(c.shutter),
            "focus": c.manualFocus ? "manual" : "auto",
            "focus_position": r2(Double(c.lensPosition)),
            "ae_af_locked": c.aeafLocked,
            "white_balance": c.whiteBalanceLocked ? "manual" : "auto",
            "white_balance_kelvin": Double(c.whiteBalanceKelvin.rounded()),
            "white_balance_tint": Double(c.whiteBalanceTint.rounded()),
            "shutter_angle": (c.shutterAngle * 10).rounded() / 10,
            "torch": c.torchOn,
            "has_torch": c.hasTorch,
            "video_format": c.videoFormat.rawValue,
            "video_formats": c.supportedFormats.map(\.rawValue),
            "stabilization": c.digitalStabilization,
            "landscape": c.isLandscape,
            "live_view": c.liveViewEnabled && c.frameTap.isLive,
        ]
        if let problem = c.liveViewProblem { s["live_view_problem"] = problem }
        if let last = c.lastCapture {
            var l: [String: Any] = ["result": last.message, "seconds_ago": Date().timeIntervalSince(last.at).rounded()]
            if let v = last.videoSeconds { l["video_seconds"] = v.rounded() }
            s["last_capture"] = l
        }
        s["single_lens"] = c.usingSingleLens
        // While a setting is on auto, report what the camera is actually using right now.
        if let live = c.liveReadings {
            if !c.manualExposure {
                s["iso"] = Double(live.iso).rounded()
                s["shutter_seconds"] = live.shutter
                s["shutter"] = Self.shutterText(live.shutter)
                s["shutter_angle"] = (live.shutter * Double(c.videoFormat.fps) * 3600).rounded() / 10
            }
            if !c.whiteBalanceLocked, let k = live.kelvin, let t = live.tint {
                s["white_balance_kelvin"] = Double((k / 10).rounded() * 10)
                s["white_balance_tint"] = Double(t.rounded())
            }
            if !c.manualFocus { s["focus_position"] = r2(Double(live.lensPosition)) }
        }
        s.merge(CameraOpticsControls.state(c)) { _, current in current }
        s.merge(formatState()) { _, current in current }
        s.merge(audioMetadataState()) { _, current in current }
        if let start = c.recordingStarted { s["recording_seconds"] = (Date().timeIntervalSince(start) * 10).rounded() / 10 }
        if case .unavailable(let why) = c.status { s["unavailable"] = why }
        if c.isMeasuring { s["measuring"] = true }
        return s
    }

    private static func shutterText(_ seconds: Double) -> String {
        seconds >= 1 ? String(format: "%.1f s", seconds) : "1/\(Int((1 / seconds).rounded()))"
    }

    /// Values that drift by themselves while their setting is on auto. They are left out of
    /// "what changed" answers so a real change stands out.
    /// Controls that only read the live picture, so they work on the Simulator's test card.
    private static let frameReads: Set<String> = ["snapshot", "meter", "monitor", "focus_loupe", "measure_sharpness"]

    private func driftingKeys(_ s: [String: Any]) -> Set<String> {
        var keys: Set<String> = ["recording_seconds", "last_capture", "storage_free_gb", "record_minutes_left",
                                 "battery_pct", "battery_state", "thermal_state"]
        // Priority modes let the camera move the other half of the exposure on its own.
        if let mode = s["exposure_mode"] as? String, mode.hasSuffix("_priority") {
            keys.formUnion(["iso", "shutter", "shutter_seconds", "shutter_angle"])
        }
        if s["exposure"] as? String == "auto" { keys.formUnion(["iso", "shutter", "shutter_seconds", "shutter_angle"]) }
        if s["white_balance"] as? String == "auto" { keys.formUnion(["white_balance_kelvin", "white_balance_tint"]) }
        if s["focus"] as? String == "auto" { keys.insert("focus_position") }
        return keys
    }

    /// Report when something about the camera changes, at most 5 times a second.
    private func observe() {
        withObservationTracking {
            _ = stateJSON()
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.observe()
                self.reportEvents()
                guard self.announceTask == nil else { return }
                self.announceTask = Task {
                    try? await Task.sleep(for: .milliseconds(200))
                    self.announceTask = nil
                    self.onStateChanged?()
                }
            }
        }
    }

    // MARK: - Controls

    var controls: [ControlSpec] {
        (Self.baseControls + CameraOpticsControls.controls + Self.formatControls + [Self.monitorControl] + Self.audioMetadataControls)
            .map { $0.inTool(Self.agentTools[$0.name]) }
    }

    /// Which agents' tool each control belongs to (`camera_<tool>`, one action each). Seven
    /// tools instead of one per control: agents pick better from a short list.
    static let agentTools: [String: String] = {
        let groups: [String: [String]] = [
            "look": ["snapshot", "meter", "monitor", "focus_loupe", "measure_sharpness"],
            "info": ["status", "storage", "list_formats"],
            "capture": ["take_photo", "shutter", "start_recording", "stop_recording"],
            "configure": ["set_exposure", "set_exposure_bias", "set_shutter_angle", "set_white_balance", "set_focus", "focus_at",
                          "unlock_ae_af", "set_zoom", "set_torch"],
            "format": ["set_mode", "set_video_format", "set_photo_format", "set_stabilization", "flip_camera"],
            "audio": ["set_audio", "audio_levels"],
            "metadata": ["set_slate", "add_marker", "preset"],
        ]
        var out: [String: String] = [:]
        for (tool, names) in groups { for n in names { out[n] = tool } }
        return out
    }()

    private static let monitorControl = ControlSpec(
        name: "monitor", group: "Monitoring", label: "Inspect live view",
        desc: "Render a monitoring aid on the latest preview frame. Returns a JPEG and never alters the recorded image.",
        params: [.choice("mode", CameraMonitorMode.allCases.map(\.rawValue)),
                 .int("width", 720, 64, 1280),
                 .num("zebra_threshold", 0.95, 0, 1, 0.01, desc: "Highlight pixels at or above this brightness."),
                 .num("peaking_sensitivity", 0.5, 0, 1, 0.01, desc: "Higher values show weaker edges.")],
        agent: true, readOnly: true)

    static let baseControls: [ControlSpec] = {
        func c(_ name: String, _ group: String, _ label: String, _ desc: String, _ params: [ParamSpec] = [],
               agent: Bool = true, readOnly: Bool = false) -> ControlSpec {
            ControlSpec(name: name, group: group, label: label, desc: desc, params: params, agent: agent, readOnly: readOnly)
        }
        return [
            c("snapshot", "Camera", "Snapshot",
              "See what the camera sees right now: returns the current live frame as a picture (nothing is saved on the phone). "
                  + "Use it to look around, frame a shot, and check the result of a move or a setting.",
              [.int("width", 1024, 256, 1920, desc: "Picture width in pixels. Smaller is faster.")], readOnly: true),
            c("status", "Camera", "Status", "The camera's current settings: mode, zoom, lenses, exposure, focus, format, whether it is recording.",
              readOnly: true),
            c("shutter", "Capture", "Shutter", "Press the shutter button: takes a photo in photo mode; starts or stops recording in video mode."),
            c("take_photo", "Capture", "Take photo",
              "Take a photo now (saved to the phone's Photos at full quality), whichever mode is selected. "
                  + "Returns the photo itself, resized, so you can check the shot.",
              [.int("width", 1280, 256, 2048, desc: "Width of the returned copy in pixels (the saved photo is always full size)."),
               .bool("skip_image", desc: "True: just take the photo, without sending a copy back.", required: false)]),
            c("start_recording", "Capture", "Start recording", "Switch to video mode if needed and start recording."),
            c("stop_recording", "Capture", "Stop recording", "Stop the recording. The video is saved to the phone's Photos."),
            c("set_mode", "Capture", "Mode", "Switch between photo and video mode.", [.choice("mode", ["photo", "video"])]),
            c("set_zoom", "Lens", "Zoom",
              "Set the zoom, as the number the Camera app shows: 0.5 = ultra-wide, 1 = main, 2 and above = tele or digital. "
                  + "See zoom_range and lenses in the status.",
              [.num("zoom", 1, 0.5, 25, 0.1, desc: "Zoom factor, e.g. 0.5, 1, 2, 5.", required: true)]),
            c("zoom_in", "Lens", "Zoom in", "One step in (about 12%).", agent: false),
            c("zoom_out", "Lens", "Zoom out", "One step out (about 12%).", agent: false),
            c("next_lens", "Lens", "Next lens", "Jump to the next lens (0.5× → 1× → 2× → tele).", agent: false),
            c("flip_camera", "Lens", "Front / back", "Choose the back or the front (selfie) camera. Not possible while recording.",
              [.choice("to", ["back", "front", "toggle"])]),
            c("meter", "Exposure", "Light meter",
              "Measure the live picture's brightness: the average, how much is crushed to black or clipped to white, and a 16-band histogram. "
                  + "Use it to judge exposure without looking at a snapshot.", readOnly: true),
            c("set_torch", "Light", "Torch", "Turn the phone's LED light on or off (back camera only).", [.bool("on")]),
        ]
    }()

    /// Takes the photo, waits for the file, and answers with a resized copy of that exact photo,
    /// so an agent sees what it shot rather than the live view a moment later.
    private func takePhoto(_ args: [String: Any]) async throws -> [String: Any] {
        let photo = try await engine { try await camera.capturePhoto() }
        let data = photo.data
        var answer: [String: Any] = ["ok": true, "saved": photo.message, "saved_to_photos": photo.save.isSaved]
        if args.bool("skip_image") { return answer }
        let width = args.int("width", 1280)
        // Decoding a 48 MP photo takes a moment: off the main thread, so the preview keeps running.
        guard let copy = await Task.detached(priority: .userInitiated, operation: { Self.resizedJPEG(data, width: width) }).value else {
            answer["note"] = "The photo was taken, but a copy couldn't be made to send back."
            return answer
        }
        answer[HubImage.key] = copy.jpeg
        answer["width"] = copy.width
        answer["height"] = copy.height
        answer["photo_width"] = copy.fullWidth
        answer["photo_height"] = copy.fullHeight
        answer["note"] = photo.save.isSaved
            ? "This picture is the photo just taken, resized. The full-size original is in the phone's Photos."
            : "This picture is the photo just taken, resized. The full-size original was not saved to Photos."
        return answer
    }

    /// A JPEG copy of a photo file (HEIC or JPEG) `width` pixels wide, upright.
    nonisolated static func resizedJPEG(_ data: Data, width: Int) -> (jpeg: Data, width: Int, height: Int, fullWidth: Int, fullHeight: Int)? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              var fw = props[kCGImagePropertyPixelWidth] as? Int, var fh = props[kCGImagePropertyPixelHeight] as? Int, fw > 0, fh > 0
        else { return nil }
        if let o = props[kCGImagePropertyOrientation] as? UInt32, (5...8).contains(o) { swap(&fw, &fh) }   // stored sideways
        let w = max(64, min(width, fw))
        let longEdge = max(w, Int((Double(w) * Double(fh) / Double(fw)).rounded()))
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                     kCGImageSourceThumbnailMaxPixelSize: longEdge]
        guard let thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, thumb, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return (out as Data, thumb.width, thumb.height, fw, fh)
    }

    /// Runs an engine operation, turning its refusal or failure into the text the caller sees.
    private func engine<T>(_ op: () async throws -> T) async throws -> T {
        do { return try await op() } catch let e as CameraOperationError { throw HubError(e.localizedDescription) }
    }

    private func require(_ op: CameraOperation) throws {
        if let refusal = camera.check(op) { throw HubError(refusal.localizedDescription) }
    }

    func call(_ name: String, args: [String: Any], peer: (any DeviceCaller)?) async throws -> [String: Any] {
        let c = camera
        if name == "status" { return stateJSON() }
        // Reads only what iOS reports about the cameras: no running session needed.
        if name == "dump_formats" {
            let info = Bundle.main.infoDictionary
            return CameraFormatDump.make(appVersion: "\(info?["CFBundleShortVersionString"] ?? "?") (\(info?["CFBundleVersion"] ?? "?"))")
        }
        if c.isMeasuring { throw HubError(CameraOperationError.measuring.localizedDescription) }
        // (the Simulator has no camera but does have a test card to look at)
        guard isReady() || (Self.frameReads.contains(name) && c.frameTap.isLive) else {
            throw HubError("The camera isn't running. Open the CameraMCP app on the iPhone and leave it on the camera screen.")
        }
        if Self.frameReads.contains(name), !c.liveViewEnabled {
            throw HubError("Live view is turned off in the CameraMCP app's settings (Connection → Live view).")
        }
        if name == "monitor" {
            guard let mode = CameraMonitorMode(rawValue: args.str("mode")) else { throw HubError("Unknown monitor mode.") }
            let threshold = args.num("zebra_threshold", 0.95)
            let sensitivity = args.num("peaking_sensitivity", 0.5)
            guard (0...1).contains(threshold), (0...1).contains(sensitivity) else {
                throw HubError("The zebra threshold and peaking sensitivity must be between 0 and 1.")
            }
            guard let image = await c.frameTap.monitor(mode, maxWidth: args.int("width", 720),
                                                       zebraThreshold: threshold, peakingSensitivity: sensitivity),
                  c.liveViewEnabled else { throw HubError(c.liveViewProblem ?? "No live picture available.") }
            return [HubImage.key: image.data, "mode": mode.rawValue, "width": image.width, "height": image.height]
        }
        if name == "meter" {
            guard let m = await c.frameTap.meter(bins: 16) else { throw HubError(c.liveViewProblem ?? "No live frame arrived from the camera.") }
            func pct(_ v: Float) -> Double { (Double(v) * 1000).rounded() / 10 }
            return ["average_brightness_pct": pct(m.mean), "crushed_shadows_pct": pct(m.shadows), "clipped_highlights_pct": pct(m.highlights),
                    "histogram_pct": m.histogram.map(pct), "histogram_note": "16 bands, darkest first",
                    "exposure": c.manualExposure ? "manual" : "auto", "iso": Double(c.iso).rounded(), "shutter": Self.shutterText(c.shutter),
                    "exposure_bias_ev": Double(c.exposureBias)]
        }
        if name == "snapshot" {
            // A frame can take a moment right after the camera starts or switches lens.
            for _ in 0..<15 where !c.frameTap.isLive { try await Task.sleep(for: .milliseconds(100)) }
            guard let shot = await c.frameTap.jpeg(maxWidth: args.int("width", 1024)) else {
                throw HubError(c.liveViewProblem ?? "No live frame arrived from the camera.")
            }
            return [HubImage.key: shot.data, "width": shot.width, "height": shot.height,
                    "zoom": Double(c.displayZoom), "facing": c.position == .front ? "front" : "back",
                    "orientation": shot.width > shot.height ? "landscape" : "portrait"]
        }
        let before = stateJSON()
        var settle = 150   // ms before reading the result back
        var outcome: [String: Any] = [:]   // what a capture really produced
        switch name {
        case "shutter":
            switch try await engine({ try await c.pressShutter() }) {
            case .photo(let photo):
                outcome = ["saved": photo.message, "saved_to_photos": photo.save.isSaved,
                           "note": "Photo taken. take_photo also sends it back."]
            case .recordingStarted:
                break
            case .recordingFinished(let video):
                outcome = Self.describe(video)
            }
        case "take_photo":
            return try await takePhoto(args)
        case "start_recording":
            if c.isRecording { break }
            try require(.startRecording)
            c.mode = .video
            try await engine { try await c.beginRecording() }
        case "stop_recording":
            if c.isRecording { outcome = Self.describe(try await engine { try await c.finishRecording() }) }
        case "set_mode":
            guard let mode = CameraController.Mode(rawValue: args.str("mode").capitalized) else { throw HubError("mode must be photo or video.") }
            try require(.changeMode)
            c.mode = mode
        case "set_zoom":
            guard args.has("zoom") else { throw HubError("set_zoom needs a zoom number, e.g. 1 or 2.") }
            c.setZoom(CGFloat(args.num("zoom", 1)) / c.displayMultiplier, animated: true)
            // Wait for the zoom (and a possible lens change) to finish, so a snapshot right after shows it.
            for _ in 0..<20 where c.isZooming { try await Task.sleep(for: .milliseconds(100)) }
            settle = 450
        case "zoom_in":
            c.zoomStep(+1)
        case "zoom_out":
            c.zoomStep(-1)
        case "next_lens":
            c.cycleLens()
        case "flip_camera":
            try require(.flip)
            let want = args.str("to", "toggle")
            let isFront = c.position == .front
            if want == "toggle" || (want == "front") != isFront { c.flipCamera() }
        case "set_torch":
            guard c.hasTorch else { throw HubError("This camera has no torch (the front camera has none).") }
            c.setTorch(args.bool("on"))
        default:
            if let r = try await callAudioMetadata(name, args: args) { return r }
            if Self.formatControls.contains(where: { $0.name == name }) {
                return try await callFormat(name, args: args)
            }
            guard try await CameraOpticsControls.apply(name, args: args, camera: c, peer: peer, outcome: &outcome) else {
                throw HubError("The camera has no control \"\(name)\".")
            }
            settle = 0
        }
        // Capture and lens changes land a moment later. Answer with just what changed.
        try? await Task.sleep(for: .milliseconds(name == "flip_camera" ? 700 : settle))
        let after = stateJSON()
        let ignore = driftingKeys(after)
        var changed: [String: Any] = [:]
        for (key, value) in after where !ignore.contains(key) {
            if before[key].map({ JSONText.encode(["v": $0]) }) != JSONText.encode(["v": value]) { changed[key] = value }
        }
        var answer: [String: Any] = ["ok": true, "changed": changed]
        if changed.isEmpty, outcome.isEmpty, !["shutter", "unlock_ae_af", "focus_at", "zoom_in", "zoom_out", "next_lens"].contains(name) {
            answer["note"] = "Nothing changed: the camera was already set this way."
        }
        answer.merge(outcome) { _, new in new }
        return answer
    }

    /// A finished recording as the caller sees it.
    private static func describe(_ video: RecordingResult) -> [String: Any] {
        var out: [String: Any] = ["saved": video.message, "saved_to_photos": video.save.isSaved]
        if let s = video.seconds { out["video_seconds"] = (s * 10).rounded() / 10 }
        if let why = video.endedEarly { out["ended_early"] = why }
        return out
    }
}
