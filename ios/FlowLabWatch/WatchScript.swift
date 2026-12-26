#if DEBUG
import Foundation

/// Drives the watch app from a launch argument, for testing on the Simulator, where nothing
/// can tap the watch for you. Debug builds only.
///
///     xcrun simctl launch <watch> com.example.FlowLab.watchkitapp \
///         -script "wait=2;gimbal=connect;wait=4;hold=60,0,1.5;page=1;gimbal=level"
///
/// Steps run in order: `page=N` shows a page (0 remote, 1 gimbal, 2 camera), `gimbal=` and
/// `camera=` send one action (the names in WatchWire.swift), `hold=x,y,seconds` holds the
/// joystick, `wait=seconds` pauses. `demo=<variant>` fakes a connected phone, gimbal and camera
/// (variants: ready, recording, photo, landscape, torch, hot, toast, nopicture, nogimbal) for checking
/// layouts on a watch Simulator that has no phone paired.
@MainActor
enum WatchScript {
    static func run(_ link: WatchLink, showPage: (Int) -> Void) async {
        guard let script = UserDefaults.standard.string(forKey: "script") else { return }
        for step in script.split(separator: ";") {
            let parts = step.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2 else { continue }
            let value = parts[1]
            switch parts[0] {
            case "page":
                showPage(Int(value) ?? 0)
            case "gimbal":
                if let action = WatchGimbalAction(rawValue: value) { link.gimbal(action) }
            case "camera":
                if let action = WatchCameraAction(rawValue: value) { link.camera(action) }
            case "hold":
                let n = value.split(separator: ",").compactMap { Double($0) }
                guard n.count == 3 else { continue }
                let end = Date().addingTimeInterval(n[2])
                while Date() < end {
                    link.joystick(x: Int(n[0]), y: Int(n[1]))
                    try? await Task.sleep(for: .milliseconds(100))
                }
                link.joystick(x: 0, y: 0)
            case "demo":
                link.demo(value)
            case "wait":
                try? await Task.sleep(for: .seconds(Double(value) ?? 1))
            default:
                break
            }
        }
    }
}
#endif
