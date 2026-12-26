import CameraKit
import CameraHub
import CoreGraphics
import Foundation
import DeviceContracts

/// Exposure, focus and colour, as the hub offers them (MCP tools, the browser, the Lab page).
/// A thin adapter: it reads arguments and formats results; every rule, limit and error text
/// comes from the Camera Engine (`CameraController` and CameraOptics.swift).
@MainActor
enum CameraOpticsControls {
    /// An optional choice (`ParamSpec.choice` is always required).
    private static func option(_ name: String, _ values: [String], _ def: String? = nil, desc: String) -> ParamSpec {
        ParamSpec(name: name, kind: .choice(values), defaultValue: def, desc: desc, required: false)
    }

    static let controls: [ControlSpec] = {
        func c(_ name: String, _ group: String, _ label: String, _ desc: String, _ params: [ParamSpec] = [],
               agent: Bool = true, readOnly: Bool = false) -> ControlSpec {
            ControlSpec(name: name, group: group, label: label, desc: desc, params: params, agent: agent, readOnly: readOnly)
        }
        return [
            c("set_exposure", "Exposure", "Exposure",
              "Exposure mode. auto: the camera decides. manual: fixed ISO and shutter. shutter_priority: the shutter stays put and ISO "
                  + "follows the light (give shutter_angle, e.g. 180, to keep that angle when the frame rate changes). iso_priority: ISO "
                  + "stays put and the shutter follows the light, never longer than one video frame. Leaving iso or the shutter out keeps "
                  + "the current value. Every mode but auto runs on one physical lens, so switching to one isn't possible while recording "
                  + "on the multi-lens camera. exposure_mode, exposure_priority_engine and exposure_limit in the status show what it is doing.",
              [.choice("mode", CameraExposureMode.allCases.map(\.rawValue)),
               .num("iso", 100, 20, 12800, desc: "manual and iso_priority. Clamped to iso_range in the status."),
               .num("shutter_seconds", 1.0 / 60, 0.00005, 0.5, 0.0001,
                    desc: "manual and shutter_priority. Exposure time in seconds, e.g. 0.0166 for 1/60. In video, at most one frame."),
               .num("shutter_angle", 180, 1, 360, 1, unit: "°",
                    desc: "manual and shutter_priority, instead of shutter_seconds: the shutter as an angle of the frame, kept when the frame rate changes.")]),
            c("set_exposure_bias", "Exposure", "Exposure compensation",
              "Brighten or darken auto exposure (and the priority modes), in EV stops.",
              [.num("ev", 0, -8, 8, 0.1, desc: "EV, usually -2 to +2. 0 = neutral.", required: true)]),
            c("set_shutter_angle", "Exposure", "Shutter angle",
              "Set the shutter as an angle of the frame, kept when the frame rate changes. 180 gives natural motion blur for video. "
                  + "Keeps shutter priority if it is on; otherwise exposure becomes manual.",
              [.num("degrees", 180, 1, 360, 1, unit: "°", required: true)]),
            c("set_focus", "Focus", "Focus",
              "Autofocus, or manual focus at a lens position from 0 (closest) to 1 (farthest). With ramp_seconds the lens moves there "
                  + "smoothly (a focus pull) and the call returns when it arrives; anything else that touches focus interrupts it. "
                  + "To find the sharpest position, step through positions and compare measure_sharpness.",
              [.choice("mode", ["auto", "manual"]),
               .num("position", 0.5, 0, 1, 0.01, desc: "Manual only: 0 = nearest, 1 = infinity."),
               .num("ramp_seconds", 0, 0, FocusRamp.maxSeconds, 0.1, unit: "s",
                    desc: "Manual only: take this long to move to position. 0 = jump."),
               option("curve", FocusRamp.Curve.allCases.map(\.rawValue), FocusRamp.Curve.smooth.rawValue,
                      desc: "How a ramp moves: smooth eases in and out, linear keeps a constant speed."),
               option("faces", FacePriority.allCases.map(\.rawValue),
                      desc: "Face priority for autofocus and auto exposure: auto lets iOS decide, on prefers faces, off ignores them. Left out: unchanged.")]),
            c("focus_at", "Focus", "Focus on a point",
              "Tap-to-focus: point autofocus, auto exposure or both at a spot. x and y run 0–1 from the top-left corner of the picture "
                  + "that snapshot and the live view show. Use target to give focus and exposure separate points (two calls). "
                  + "focus_point, exposure_point and their owners are in the status; phone_screen_shows "
                  + "(x, y, width, height) is the part of the picture the phone's own screen shows.",
              [.num("x", 0.5, 0, 1, 0.01, required: true), .num("y", 0.5, 0, 1, 0.01, required: true),
               .bool("lock", desc: "true = keep it locked there (AE/AF lock).", required: false),
               option("target", OpticsTarget.allCases.map(\.rawValue), OpticsTarget.both.rawValue,
                      desc: "both, only the autofocus point, or only the exposure (metering) point."),
               option("space", ["frame", "preview"], "frame",
                      desc: "frame: the picture snapshots and the live view show. preview: the phone's own screen, which crops the picture to fill it.")]),
            c("unlock_ae_af", "Focus", "Unlock AE/AF", "Release an AE/AF lock and return to continuous auto."),
            c("set_white_balance", "Colour", "White balance",
              "auto; manual with a preset light source or a colour temperature and tint (manual without either locks it where auto "
                  + "had settled); or grey_card: hold a grey or white card in the middle of the picture and the camera neutralises it. "
                  + "white_balance_kelvin and white_balance_tint in the status read back the values in use.",
              [.choice("mode", ["auto", "manual", "grey_card"]),
               option("preset", WhiteBalancePreset.allCases.map(\.rawValue),
                      desc: "Manual: a light source. kelvin or tint given as well fine-tune it."),
               .num("kelvin", 5600, 2500, 10000, 50, unit: "K",
                    desc: "Manual only. Lower = bluer light (tungsten ≈ 3200), higher = warmer (shade ≈ 7000)."),
               .num("tint", 0, -100, 100, 1, desc: "Manual only. − = greener, + = more magenta."),
               .num("patch", 0.2, 0.05, 0.6, 0.05, desc: "grey_card only: size of the measured centre patch, as a share of the picture's shorter side.")]),
            c("focus_loupe", "Focus", "Focus loupe",
              "Look closely at focus: a magnified crop of the live picture around a point, returned as a picture with the sharpness "
                  + "score of that crop. Nothing is saved or changed.",
              [.num("x", 0.5, 0, 1, 0.01, desc: "Centre, 0–1 from the left of the picture snapshot shows."),
               .num("y", 0.5, 0, 1, 0.01, desc: "Centre, 0–1 from the top."),
               .num("zoom", 4, 1, 20, 0.5, unit: "×", desc: "How much closer than the whole picture."),
               .int("width", 512, 128, 1024, desc: "Picture width in pixels."),
               .bool("peaking", desc: "true = outline in-focus edges in red.", required: false)],
              readOnly: true),
            c("measure_sharpness", "Focus", "Sharpness",
              "A focus score for part of the live picture (variance of the Laplacian; higher is sharper). Only compare scores of the "
                  + "same region, framing and zoom: for a focus sweep, set_focus to a few positions, measure each, keep the best.",
              [.num("x", 0.5, 0, 1, 0.01, desc: "Region centre, 0–1 from the left."),
               .num("y", 0.5, 0, 1, 0.01, desc: "Region centre, 0–1 from the top."),
               .num("size", 0.25, 0.02, 1, 0.01, desc: "Region size, as a share of the picture's shorter side.")],
              readOnly: true),
        ]
    }()

    /// Optics state for the hub. Only keys `CameraDevice` doesn't already report.
    static func state(_ c: CameraController) -> [String: Any] {
        func r3(_ v: CGFloat) -> Double { (Double(v) * 1000).rounded() / 1000 }
        var s: [String: Any] = [
            "exposure_mode": c.exposureMode.rawValue,
            "face_priority": c.activeFacePriority.rawValue,
        ]
        if c.exposureMode.isPriority, let engine = c.priorityEngine { s["exposure_priority_engine"] = engine.rawValue }
        if c.exposureMode.isPriority, let limit = c.exposureLimit { s["exposure_limit"] = limit }
        if c.manualExposure, c.exposureMode != .isoPriority, case .angle(let degrees) = c.shutterTarget {
            s["shutter_angle_target"] = degrees
        }
        if c.whiteBalanceManual, let preset = c.whiteBalancePresetName {
            s["white_balance_preset"] = preset
        } else {
            s["white_balance_preset"] = c.whiteBalanceManual ? "custom" : c.whiteBalanceLocked ? "locked" : "auto"
        }
        if let owner = c.focusOwner { s["focus_owner"] = owner }
        if let owner = c.exposureOwner { s["exposure_owner"] = owner }
        if let owner = c.whiteBalanceOwner { s["white_balance_owner"] = owner }
        if let p = c.focusFramePoint { s["focus_point"] = [r3(p.x), r3(p.y)] }
        if let p = c.exposureFramePoint { s["exposure_point"] = [r3(p.x), r3(p.y)] }
        if let r = c.previewVisibleRect, r.width < 0.999 || r.height < 0.999 {
            s["phone_screen_shows"] = [r3(r.minX), r3(r.minY), r3(r.width), r3(r.height)]
        }
        if let ramp = c.focusRamp { s["focus_ramp"] = ["to": Double(ramp.to), "seconds": ramp.seconds, "curve": ramp.curve.rawValue] }
        return s
    }

    /// Returns false when `name` isn't an optics control.
    static func apply(_ name: String, args: [String: Any], camera c: CameraController) async throws -> Bool {
        var ignored: [String: Any] = [:]
        return try await apply(name, args: args, camera: c, peer: nil, outcome: &ignored)
    }

    /// Runs an optics control for `peer`. Puts what the call produced (a loupe picture, a score,
    /// whose setting it took over) in `outcome`. Returns false when `name` isn't an optics control.
    static func apply(_ name: String, args: [String: Any], camera c: CameraController, peer: (any DeviceCaller)?,
                      outcome: inout [String: Any]) async throws -> Bool {
        let me = OpticsOwner.of(peer)
        let area: CameraController.OpticsArea?
        switch name {
        case "set_exposure", "set_exposure_bias", "set_shutter_angle": area = .exposure
        case "set_focus", "unlock_ae_af": area = .focus
        case "focus_at": area = args.str("target", "both") == "exposure" ? .exposure : .focus
        case "set_white_balance": area = .whiteBalance
        case "focus_loupe", "measure_sharpness": area = nil
        default: return false
        }
        let prior = area.flatMap(c.recentOwner)
        do {
            let settle = try await run(name, args: args, camera: c, owner: me, outcome: &outcome)
            if settle > 0 { try? await Task.sleep(for: .milliseconds(settle)) }
        } catch let e as OpticsError {
            throw HubError(e.localizedDescription)
        }
        // Say so when this call overrode what someone else set a moment ago.
        if let prior, prior.owner != me, prior.seconds < 120 {
            outcome["took_over_from"] = "\(prior.owner), who changed it \(Int(prior.seconds.rounded())) s ago"
        }
        return true
    }

    /// The control itself. Returns how long to let the camera settle before reading the state back.
    private static func run(_ name: String, args: [String: Any], camera c: CameraController, owner me: String,
                            outcome: inout [String: Any]) async throws -> Int {
        switch name {
        case "set_exposure":
            let modes = CameraExposureMode.allCases.map(\.rawValue)
            guard let mode = CameraExposureMode(rawValue: args.str("mode", c.exposureMode.rawValue)) else {
                throw HubError("mode must be one of: \(modes.joined(separator: ", ")).")
            }
            var shutter: CameraShutter?
            if args.has("shutter_angle") {
                shutter = .angle(args.num("shutter_angle", 180))
            } else if args.has("shutter_seconds") {
                shutter = .seconds(args.num("shutter_seconds"))
            }
            if mode == .isoPriority, shutter != nil {
                throw HubError("In iso_priority the shutter follows the light. Leave out shutter_seconds and shutter_angle, or use manual or shutter_priority.")
            }
            if mode == .shutterPriority, args.has("iso") {
                throw HubError("In shutter_priority ISO follows the light. Leave out iso, or use manual or iso_priority.")
            }
            if mode == .auto {
                try c.setExposure(.auto, by: me)   // ISO and shutter are the camera's to choose
                return 500
            }
            try c.setExposure(mode, iso: args.has("iso") ? Float(args.num("iso")) : nil, shutter: shutter, by: me)
            if mode.isPriority, let engine = c.priorityEngine {
                outcome["priority_note"] = engine.note
                if engine == .loop, let why = c.nativePriorityRefusal { outcome["native_priority_refused"] = why }
            }
            return 500
        case "set_exposure_bias":
            c.setExposureBias(Float(args.num("ev")), by: me)
            return 0
        case "set_shutter_angle":
            try c.setShutterAngle(args.num("degrees", 180), by: me)
            return 500
        case "set_focus":
            let mode = args.str("mode", c.manualFocus ? "manual" : "auto")
            guard mode == "manual" || mode == "auto" else { throw HubError("mode must be auto or manual.") }
            if args.has("faces") {
                guard let faces = FacePriority(rawValue: args.str("faces")) else { throw HubError("faces must be auto, on or off.") }
                try c.setFacePriority(faces, by: me)
            }
            if mode == "auto" {
                if c.manualFocus || !args.has("faces") { try c.setFocus(manual: false, by: me) }
                return 500
            }
            let ramp = args.num("ramp_seconds", 0)
            if ramp > 0 {
                guard args.has("position") else { throw HubError("A focus ramp needs a position to move to.") }
                guard let curve = FocusRamp.Curve(rawValue: args.str("curve", FocusRamp.Curve.smooth.rawValue)) else {
                    throw HubError("curve must be smooth or linear.")
                }
                let start = c.manualFocus ? c.lensPosition : nil
                try await c.rampFocus(to: Float(args.num("position")), seconds: ramp, curve: curve, by: me)
                var done: [String: Any] = ["seconds": ramp, "curve": curve.rawValue]
                if let start { done["from"] = (Double(start) * 1000).rounded() / 1000 }
                outcome["ramp"] = done
                return 150
            }
            try c.setFocus(manual: true, position: args.has("position") ? Float(args.num("position")) : nil, by: me)
            return 500
        case "focus_at":
            guard let target = OpticsTarget(rawValue: args.str("target", "both")) else {
                throw HubError("target must be both, focus or exposure.")
            }
            let x = min(max(args.num("x", 0.5), 0), 1), y = min(max(args.num("y", 0.5), 0), 1)
            let p: CGPoint
            switch args.str("space", "frame") {
            case "frame": p = c.devicePoint(fromFrame: CGPoint(x: x, y: y))
            case "preview": p = try c.devicePoint(fromPreview: CGPoint(x: x, y: y))
            default: throw HubError("space must be frame or preview.")
            }
            try c.setPointOfInterest(p, target: target, lock: args.bool("lock"), by: me)
            return 0
        case "unlock_ae_af":
            c.unlockAEAF(by: me)
            return 0
        case "set_white_balance":
            switch args.str("mode", "manual") {
            case "auto":
                c.setWhiteBalanceLocked(false, by: me)
                return 0
            case "grey_card":
                let result = try await c.setWhiteBalanceFromGreyCard(patch: args.num("patch", 0.2), by: me)
                outcome["kelvin"] = Double(result.kelvin.rounded())
                outcome["tint"] = Double(result.tint.rounded())
                return 150
            case "manual":
                if args.has("preset") {
                    guard let preset = WhiteBalancePreset(rawValue: args.str("preset")) else {
                        throw HubError("preset must be one of: \(WhiteBalancePreset.allCases.map(\.rawValue).joined(separator: ", ")).")
                    }
                    try c.setWhiteBalance(preset: preset, by: me)
                    outcome["preset_values"] = CameraController.whiteBalanceValues(preset).apple
                        ? "Apple's own values for this light source (iOS 26 and later)."
                        : preset == .flash ? "The app's table (iOS has no flash preset)." : "The app's table (Apple's presets need iOS 26)."

                    if args.has("kelvin") || args.has("tint") {
                        try c.setWhiteBalance(kelvin: Float(args.num("kelvin", Double(c.whiteBalanceKelvin))),
                                              tint: Float(args.num("tint", Double(c.whiteBalanceTint))), by: me)
                    }
                    return 500
                }
                if args.has("kelvin") || args.has("tint") {
                    if !c.whiteBalanceLocked { c.setWhiteBalanceLocked(true, by: me) }   // reads the current values first
                    try c.setWhiteBalance(kelvin: Float(args.num("kelvin", Double(c.whiteBalanceKelvin))),
                                          tint: Float(args.num("tint", Double(c.whiteBalanceTint))), by: me)
                    return 500
                }
                c.setWhiteBalanceLocked(true, by: me)
                return 0
            default:
                throw HubError("mode must be auto, manual or grey_card.")
            }
        case "focus_loupe":
            let loupe = try await c.focusLoupe(at: CGPoint(x: args.num("x", 0.5), y: args.num("y", 0.5)), zoom: args.num("zoom", 4),
                                               width: args.int("width", 512), peaking: args.bool("peaking"))
            outcome[HubImage.key] = loupe.jpeg.data
            outcome["width"] = loupe.jpeg.width
            outcome["height"] = loupe.jpeg.height
            outcome["sharpness"] = (loupe.sharpness * 100).rounded() / 100
            outcome["lens_position"] = (Double(c.liveReadings?.lensPosition ?? c.lensPosition) * 1000).rounded() / 1000
            return 0
        case "measure_sharpness":
            let score = try await c.sharpness(at: CGPoint(x: args.num("x", 0.5), y: args.num("y", 0.5)), size: args.num("size", 0.25))
            outcome["sharpness"] = (score * 100).rounded() / 100
            outcome["lens_position"] = (Double(c.liveReadings?.lensPosition ?? c.lensPosition) * 1000).rounded() / 1000
            outcome["focus"] = c.manualFocus ? "manual" : "auto"
            return 0
        default:
            return 0
        }
    }
}

extension OpticsOwner {
    @MainActor
    static func of(_ caller: (any DeviceCaller)?) -> String {
        guard let caller else { return remote }
        // Callers are the app's own peers; anything else is named by its label.
        guard let peer = caller as? HubPeer else { return caller.label }
        let role: String
        switch peer.transport {
        case .mcp, .api: role = "agent"
        case .web: role = "browser"
        case .watch: role = "watch"
        case .app: role = "app"
        }
        return peer.name.map { "\(role): \($0)" } ?? role
    }
}
