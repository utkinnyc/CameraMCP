import CameraKit
import Foundation
import DeviceContracts

/// Video format, photo format and stabilization controls, and `list_formats`. The engine side
/// (solver, format tables) is in CameraKit’s CameraFormats.swift and CameraController's Formats section.
extension CameraDevice {
    /// An optional choice: "keep" (first, so the Lab page's select sends nothing new) or a value.
    private static func pick(_ name: String, _ values: [String], _ desc: String) -> ParamSpec {
        ParamSpec(name: name, kind: .choice(["keep"] + values), defaultValue: nil, desc: desc)
    }

    static let formatControls: [ControlSpec] = [
        ControlSpec(
            name: "set_video_format", group: "Video", label: "Video format",
            desc: "Video resolution, frame rate, colour, codec and aspect. Give only what should change; the rest stays. "
                + "Refused with the reason when this lens can't do it (see list_formats). Not possible while recording.",
            params: [
                .text("format", desc: "Shorthand for resolution and frame rate, e.g. \"4K 30\", \"HD 120\", \"4K 120\"."),
                pick("resolution", VideoResolution.allCases.map(\.rawValue), "Frame size."),
                ParamSpec(name: "fps", kind: .integer, defaultValue: nil, min: 1, max: 240,
                          desc: "Frames per second: 24, 25, 30, 60, or 120/240 for slow motion."),
                pick("color", VideoColor.allCases.map(\.rawValue),
                     "sdr; hdr = 10-bit HLG; log = Apple Log (turns photos off in video mode); log2 = Apple Log 2 (iOS 26)."),
                pick("codec", VideoCodec.allCases.map(\.rawValue), "hevc (default), h264 (8-bit, SDR only) or ProRes (large files)."),
                pick("aspect", VideoAspect.allCases.map(\.rawValue), "16:9, or 4:3 for the full sensor (open gate)."),
            ],
            agent: true),
        ControlSpec(
            name: "set_photo_format", group: "Photo", label: "Photo format",
            desc: "Photo file type, size and processing priority. Photo mode uses a photo format of its own, so the size doesn't depend on the video format.",
            params: [
                pick("format", PhotoFileFormat.allCases.map(\.rawValue), "heif, jpeg, proraw (Apple ProRAW DNG) or raw (Bayer RAW DNG, single lens, no zoom)."),
                ParamSpec(name: "megapixels", kind: .integer, defaultValue: nil, min: 0, max: 48,
                          desc: "12, 24 or 48. 0 = the largest this lens offers."),
                pick("quality", PhotoQuality.allCases.map(\.rawValue),
                     "speed, balanced or quality. quality falls back to balanced while exposure is manual, since it can override ISO and shutter."),
            ],
            agent: true),
        ControlSpec(
            name: "set_stabilization", group: "Video", label: "Stabilization",
            desc: "Video stabilization for recordings. on = standard. Modes depend on the video format; list_formats shows them.",
            params: [
                .bool("on", desc: "Old switch: true = standard, false = off. Ignored when mode is given.", required: false),
                pick("mode", StabilizationMode.allCases.map(\.rawValue), "off, standard, cinematic, cinematic_extended, cinematic_extended_enhanced, low_latency (iOS 26)."),
            ],
            agent: true),
        ControlSpec(
            name: "list_formats", group: "Video", label: "Formats",
            desc: "What this lens can record: frame rates per size in SDR, HDR, Log and ProRes; photo types and sizes; stabilization modes; "
                + "and what is unavailable, with the reason.",
            agent: true, readOnly: true),
        ControlSpec(
            name: "dump_formats", group: "Video", label: "Camera format dump",
            desc: "Every camera on this iPhone and every format iOS reports for each, unfiltered (large). "
                + "For the public iphone-camera-formats dataset and the app's tests; agents want list_formats.",
            agent: false, lab: false, readOnly: true),
    ]

    /// The formats in use, described from what the device really took.
    func formatState() -> [String: Any] {
        let c = camera
        let video = c.activeFormat.flatMap { $0.forPhotos ? nil : $0 }
        let codec = c.isRecording ? (c.recordingCodec ?? c.videoRequest.codec) : c.videoRequest.codec
        var s: [String: Any] = [
            "video_color": (video?.colorSpace.color ?? c.videoRequest.color).rawValue,
            "video_codec": codec.rawValue,
            "video_aspect": (video?.info.aspect ?? c.videoRequest.aspect).rawValue,
            "stabilization_mode": c.stabilizationMode.rawValue,
            "photo_format": c.photoRequest.format.rawValue,
            "photo_quality": c.photoQualityInUse.rawValue,
        ]
        if c.photoQualityInUse != c.photoRequest.quality,
           let why = PhotoSolver.quality(c.photoRequest.quality, format: c.photoRequest.format, manualExposure: c.manualExposure).1 {
            s["photo_quality_note"] = why   // e.g. quality falls back to balanced while exposure is manual
        }
        if let size = c.photoSize { s["photo_megapixels"] = size.megapixelsLabel }
        if let note = c.formatNote { s["format_note"] = note }
        if let a = c.activeFormat {
            var d: [String: Any] = ["for": a.forPhotos ? "photo" : "video", "lens": a.lens, "width": a.info.width, "height": a.info.height,
                                    "fps": a.fps, "pixel_format": a.info.pixelFormatName, "bit_depth": a.info.bitDepth,
                                    "color_space": a.colorSpace.name, "binned": a.info.binned]
            if let size = c.photoSize { d["photo_size"] = "\(size.width)×\(size.height)" }
            if let active = c.stabilizationActive { d["stabilization_active"] = active.rawValue }
            if a.fps >= FormatSolver.highFrameRate { d["slow_motion"] = true }
            s["format_detail"] = d
        }
        return s
    }

    func callFormat(_ name: String, args: [String: Any]) async throws -> [String: Any] {
        let c = camera
        func opt(_ key: String) -> String? {
            let v = args.str(key).trimmingCharacters(in: .whitespaces)
            return v.isEmpty || v.lowercased() == "keep" ? nil : v
        }
        do {
            switch name {
            case "list_formats":
                var out = c.formatCatalog()
                var now = formatState()
                now["video_format"] = c.videoFormat.rawValue
                out["current"] = now
                return out
            case "set_video_format":
                let changes = VideoRequest.Changes(format: opt("format"), resolution: opt("resolution"),
                                                   fps: args.has("fps") ? args.int("fps") : nil,
                                                   color: opt("color"), codec: opt("codec"), aspect: opt("aspect"))
                guard changes != VideoRequest.Changes() else {
                    throw HubError("Say what to change: format (like \"4K 30\"), or resolution, fps, color, codec or aspect.")
                }
                let (request, notes) = try c.videoRequest.applying(changes)
                let more = try c.setVideoRequest(request)
                try? await Task.sleep(for: .milliseconds(300))   // the new format reaches the preview
                return formatAnswer(notes + more)
            case "set_photo_format":
                var p = c.photoRequest
                if let f = opt("format") {
                    guard let v = PhotoFileFormat(parsing: f) else { throw HubError("format must be heif, jpeg, proraw or raw.") }
                    p.format = v
                }
                if args.has("megapixels") {
                    let mp = args.int("megapixels")
                    p.megapixels = mp <= 0 ? nil : mp
                }
                if let q = opt("quality") {
                    guard let v = PhotoQuality(rawValue: q.lowercased()) else { throw HubError("quality must be speed, balanced or quality.") }
                    p.quality = v
                }
                return formatAnswer(try c.setPhotoRequest(p))
            case "set_stabilization":
                let mode: StabilizationMode
                if let m = opt("mode") {
                    guard let v = StabilizationMode(parsing: m) else {
                        throw HubError("mode must be one of: \(StabilizationMode.allCases.map(\.rawValue).joined(separator: ", ")).")
                    }
                    mode = v
                } else if args.has("on") {
                    mode = StabilizationSolver.legacy(on: args.bool("on"), available: c.videoStabilizationModes)
                } else {
                    throw HubError("Give a mode (off, standard, cinematic…) or on: true/false.")
                }
                return formatAnswer(try c.setStabilization(mode))
            default:
                throw HubError("The camera has no control \"\(name)\".")
            }
        } catch let e as FormatRefusal {
            throw HubError(e.reason)
        } catch let e as CameraOperationError {
            throw HubError(e.localizedDescription)
        }
    }

    private func formatAnswer(_ notes: [String]) -> [String: Any] {
        var answer: [String: Any] = ["ok": true, "video_format": camera.videoFormat.rawValue, "stabilization": camera.digitalStabilization]
        answer.merge(formatState()) { _, new in new }
        if !notes.isEmpty { answer["notes"] = notes }
        return answer
    }
}
