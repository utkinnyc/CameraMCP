import AVFoundation
import Foundation

/// Everything iOS reports about this phone's cameras, as plain JSON: every camera (single lenses,
/// the multi-lens cameras, front and depth cameras) and every format each one offers. Nothing
/// is chosen or filtered, so the file describes the phone, not CameraMCP.
///
/// These dumps are published because Apple keeps no
/// per-model list and the app is tested against them in the Simulator. They hold no personal
/// data: the model identifier and the iOS version, never the phone's name or serial number.
///
/// Self-contained (AVFoundation only) so the same file is published for other apps to use:
/// `JSONSerialization.data(withJSONObject: CameraFormatDump.make(appVersion: "MyApp 1.0"))`.
enum CameraFormatDump {
    static let schema = "iphone-camera-formats/1"

    static let deviceTypes: [AVCaptureDevice.DeviceType] = [
        .builtInWideAngleCamera, .builtInUltraWideCamera, .builtInTelephotoCamera,
        .builtInDualCamera, .builtInDualWideCamera, .builtInTripleCamera,
        .builtInTrueDepthCamera, .builtInLiDARDepthCamera,
    ]

    static func make(appVersion: String) -> [String: Any] {
        let cameras = AVCaptureDevice.DiscoverySession(deviceTypes: deviceTypes, mediaType: .video, position: .unspecified).devices
        let v = ProcessInfo.processInfo.operatingSystemVersion
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withFullDate]
        return [
            "schema": schema,
            "captured": iso.string(from: Date()),
            "device": ["model_identifier": modelIdentifier(), "system": "iOS \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"],
            "tool": "CameraMCP \(appVersion)",
            "cameras": cameras.map(describe),
        ]
    }

    /// "iPhone14,5". The marketing name ("iPhone 13") isn't available on the phone itself.
    static func modelIdentifier() -> String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    static func describe(_ d: AVCaptureDevice) -> [String: Any] {
        var out: [String: Any] = [
            "device_type": shortType(d.deviceType),
            "position": d.position == .front ? "front" : d.position == .back ? "back" : "unspecified",
            "name": d.localizedName,
            "virtual": d.isVirtualDevice,
            "min_zoom": d.minAvailableVideoZoomFactor,
            "max_zoom": d.maxAvailableVideoZoomFactor,
            "lens_aperture": d.lensAperture,
            "has_torch": d.hasTorch,
            "has_flash": d.hasFlash,
            "formats": d.formats.map(describe),
        ]
        if d.isVirtualDevice {
            out["constituents"] = d.constituentDevices.map { shortType($0.deviceType) }
            out["switch_over_zoom_factors"] = d.virtualDeviceSwitchOverVideoZoomFactors.map(\.doubleValue)
        }
        if #available(iOS 18.0, *) { out["display_zoom_multiplier"] = d.displayVideoZoomFactorMultiplier }
        return out
    }

    static func describe(_ f: AVCaptureDevice.Format) -> [String: Any] {
        let dims = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
        return [
            "width": Int(dims.width),
            "height": Int(dims.height),
            "pixel_format": fourCC(CMFormatDescriptionGetMediaSubType(f.formatDescription)),
            "fps_ranges": f.videoSupportedFrameRateRanges.map { [$0.minFrameRate, $0.maxFrameRate] },
            "color_spaces": f.supportedColorSpaces.map(colorSpaceName),
            "video_hdr": f.isVideoHDRSupported,
            "binned": f.isVideoBinned,
            "fov": f.videoFieldOfView,
            "fov_distortion_corrected": f.geometricDistortionCorrectedVideoFieldOfView,
            "max_zoom": f.videoMaxZoomFactor,
            "zoom_upscale_threshold": f.videoZoomFactorUpscaleThreshold,
            "secondary_native_zoom_factors": f.secondaryNativeResolutionZoomFactors,
            "iso": [f.minISO, f.maxISO],
            "exposure_seconds": [f.minExposureDuration.seconds, f.maxExposureDuration.seconds],
            "autofocus": f.autoFocusSystem == .phaseDetection ? "phase" : f.autoFocusSystem == .contrastDetection ? "contrast" : "none",
            "max_photo_dimensions": f.supportedMaxPhotoDimensions.map { [Int($0.width), Int($0.height)] },
            "high_photo_quality": f.isHighPhotoQualitySupported,
            "highest_photo_quality": f.isHighestPhotoQualitySupported,
            "stabilization": stabilizationModes(f),
            "multicam": f.isMultiCamSupported,
            "global_tone_mapping": f.isGlobalToneMappingSupported,
            "center_stage": f.isCenterStageSupported,
            "portrait_effect": f.isPortraitEffectSupported,
            "depth_formats": f.supportedDepthDataFormats.count,
        ]
    }

    static func stabilizationModes(_ f: AVCaptureDevice.Format) -> [String] {
        var modes: [(String, AVCaptureVideoStabilizationMode)] = [
            ("standard", .standard), ("cinematic", .cinematic), ("cinematic_extended", .cinematicExtended),
            ("cinematic_extended_enhanced", .cinematicExtendedEnhanced), ("auto", .auto),
        ]
        if #available(iOS 26.0, *) { modes.append(("low_latency", .lowLatency)) }
        return modes.filter { f.isVideoStabilizationModeSupported($0.1) }.map(\.0)
    }

    static func colorSpaceName(_ c: AVCaptureColorSpace) -> String {
        switch c.rawValue {
        case 0: "sRGB"
        case 1: "P3_D65"
        case 2: "HLG_BT2020"
        case 3: "AppleLog"
        case 4: "AppleLog2"
        default: "raw:\(c.rawValue)"
        }
    }

    static func fourCC(_ code: FourCharCode) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8((code >> $0) & 0xFF) }
        return bytes.allSatisfy({ $0 >= 32 && $0 < 127 }) ? String(decoding: bytes, as: UTF8.self) : String(code)
    }

    /// "AVCaptureDeviceTypeBuiltInTripleCamera" → "builtInTripleCamera", as in Swift.
    static func shortType(_ t: AVCaptureDevice.DeviceType) -> String {
        let raw = t.rawValue.replacingOccurrences(of: "AVCaptureDeviceType", with: "")
        return raw.prefix(1).lowercased() + raw.dropFirst()
    }
}
