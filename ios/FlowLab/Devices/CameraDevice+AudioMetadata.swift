import CameraKit
import Foundation
import DeviceContracts

/// Audio, slate/markers, presets and storage controls for the hub. The engine side lives in
/// CameraKit. Presets stay in the app because they replay device controls.
extension CameraDevice {
    static let audioMetadataControls: [ControlSpec] = [
        ControlSpec(
            name: "set_audio", group: "Audio", label: "Microphone",
            desc: "Choose the microphone, its gain and stereo. With no arguments it just reports the audio setup and the "
                + "inputs (audio_inputs). The microphone, stereo and Bluetooth quality can't change while recording; the gain can.",
            params: [.text("input", "", desc: "auto, built_in, wired, bluetooth, or an id from audio_inputs. Bluetooth microphones are listed once bluetooth is chosen."),
                     ParamSpec(name: "gain", kind: .number, defaultValue: nil, min: 0, max: 1, step: 0.05,
                               desc: "Input gain from 0 to 1, where iOS allows it (see audio_capabilities.input_gain). Left out: unchanged."),
                     .bool("stereo", desc: "Record stereo with the iPhone's built-in microphones.", required: false),
                     .bool("bluetooth_high_quality", desc: "iOS 26+: record AirPods-class microphones at full quality when the input is Bluetooth.", required: false)],
            agent: true),
        ControlSpec(
            name: "audio_levels", group: "Audio", label: "Audio levels",
            desc: "Read the microphone's level meters now: average, peak and held peak per channel in dBFS (0 = full scale), "
                + "and whether the current take has clipped. Cheap enough to poll a few times a second.",
            agent: true, readOnly: true),
        ControlSpec(
            name: "set_slate", group: "Metadata", label: "Slate",
            desc: "Set the slate for the next recording: title, scene, take number and notes. They are written into the movie "
                + "and into a JSON sidecar. The take number goes up by one after each recording. Arguments left out stay as they are.",
            params: [.text("title", desc: "Project or shot title."), .text("scene", desc: "Scene, e.g. 4 or 12A."),
                     ParamSpec(name: "take", kind: .integer, defaultValue: nil, min: 1, max: 9999, desc: "Take number."), .text("notes", desc: "Free notes.")],
            agent: true),
        ControlSpec(
            name: "add_marker", group: "Metadata", label: "Add marker",
            desc: "Mark this moment in the recording (saved in the take's sidecar with its time from the start). Only while recording.",
            params: [.text("label", desc: "What happened, e.g. \"good line\".")],
            agent: true),
        ControlSpec(
            name: "preset", group: "Presets", label: "Presets",
            desc: "Named looks: save the current camera setup (side, mode, format, lens, stabilization, exposure, white balance, "
                + "microphone), apply one, list them or delete one. During a recording, apply only changes what is allowed then and lists the rest as skipped.",
            params: [.choice("action", ["list", "save", "apply", "delete"]), .text("name", desc: "The preset's name (save, apply, delete).")],
            agent: true),
        ControlSpec(
            name: "storage", group: "Camera", label: "Storage and power",
            desc: "Free space, the estimated recording minutes left at the current format, battery and heat.",
            agent: true, readOnly: true),
    ]

    func audioMetadataState() -> [String: Any] {
        let c = camera
        var s = c.audio.stateJSON
        s.merge(c.takes.stateJSON) { current, _ in current }
        s.merge(CameraStorage.shared.stateJSON(format: storageFormat(c))) { current, _ in current }
        s["audio_capabilities"] = c.audio.capabilities
        s["timecode"] = ["available": false,
                         "reason":"Not supported yet: writing a timecode track needs a different recorder (AVAssetWriter) than the one the camera uses."]
        return s
    }

    /// Nil when `name` isn't one of these controls.
    func callAudioMetadata(_ name: String, args: [String: Any]) async throws -> [String: Any]? {
        let c = camera
        switch name {
        case "set_audio":
            try audio { a in
                // Route first (it can reset what the input supports), then stereo, then gain.
                if args.has("bluetooth_high_quality") { try a.setBluetoothHighQuality(args.bool("bluetooth_high_quality")) }
                if args.has("input") { try a.setInput(args.str("input")) }
                if args.has("stereo") { try a.setStereo(args.bool("stereo")) }
                if args.has("gain") { try a.setGain(args.num("gain", -1)) }
            }
            var answer = c.audio.stateJSON
            answer["ok"] = true
            answer["audio_capabilities"] = c.audio.capabilities
            return answer
        case "audio_levels":
            return try audio { try $0.readLevels() }
        case "set_slate":
            let take: Int? = args.has("take") ? args.int("take") : nil
            do {
                try c.takes.setSlate(title: args.has("title") ? args.str("title") : nil,
                                     scene: args.has("scene") ? args.str("scene") : nil,
                                     take: take, notes: args.has("notes") ? args.str("notes") : nil)
            } catch { throw HubError(error.localizedDescription) }
            var answer: [String: Any] = ["ok": true, "slate": c.takes.slate.json]
            if c.isRecording { answer["note"] = "Recording now: the sidecar gets the new slate; the movie keeps the slate it started with." }
            return answer
        case "add_marker":
            guard c.isRecording else { throw HubError(TakeError.notRecording.localizedDescription) }
            do {
                let m = try c.takes.addMarker(args.str("label"))
                return ["ok": true, "seconds": m.seconds, "label": m.label]
            } catch { throw HubError(error.localizedDescription) }
        case "preset":
            return try await preset(args)
        case "storage":
            let seconds = c.recordingStarted.map { Date().timeIntervalSince($0) }
            return CameraStorage.shared.report(format: storageFormat(c), recordingSeconds: seconds)
        default:
            return nil
        }
    }

    private func audio<T>(_ op: (CameraAudio) throws -> T) throws -> T {
        do { return try op(camera.audio) } catch let e as CameraAudioError { throw HubError(e.localizedDescription) }
    }

    private func preset(_ args: [String: Any]) async throws -> [String: Any] {
        let store = CameraPresetStore.standard
        let name = args.str("name").trimmingCharacters(in: .whitespacesAndNewlines)
        func needName() throws {
            if name.isEmpty { throw HubError("Give the preset a name, e.g. {\"action\": \"\(args.str("action"))\", \"name\": \"Interview\"}.") }
        }
        switch args.str("action", "list") {
        case "list":
            return ["presets": store.all().map(\.json)]
        case "save":
            try needName()
            let p = CameraPreset(name: name, created: Date(), calls: PresetTable.capture(stateJSON()))
            try store.save(p)
            return ["ok": true, "saved": p.json]
        case "apply":
            try needName()
            guard let p = store.named(name) else {
                let names = store.all().map(\.name)
                throw HubError("No preset called \"\(name)\"." + (names.isEmpty ? " There are none yet: save one first." : " Presets: \(names.joined(separator: ", "))."))
            }
            let report = await PresetRunner.apply(p, to: self)
            var answer = report.json
            answer["ok"] = report.failed.isEmpty
            answer["preset"] = p.name
            if !report.skipped.isEmpty { answer["note"] = "Recording now: the skipped settings can't change mid-take. Apply the preset again after stopping." }
            return answer
        case "delete":
            try needName()
            guard store.delete(name) else { throw HubError("No preset called \"\(name)\".") }
            return ["ok": true, "deleted": name]
        default:
            throw HubError("action must be list, save, apply or delete.")
        }
    }
}

extension CameraDevice {
    /// The format text the storage estimate reads, with the codec, so ProRes and H.264 aren't
    /// costed as HEVC.
    func storageFormat(_ c: CameraController) -> String {
        "\(c.videoFormat.rawValue) \(c.videoRequest.codec.label)"
    }
}
