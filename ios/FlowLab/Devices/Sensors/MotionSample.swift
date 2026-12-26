import Foundation

/// One reading of the phone's motion sensors. Axes are the phone's own: x to the right of the
/// screen, y to its top edge, z out of the screen towards you.
///
/// Pure data: no hub, no CoreMotion. `PhoneSensorsDevice.Sample` is this type.
struct MotionSample {
    var t: Double
    /// Which way is down, in the phone's axes (length 1).
    var g: (x: Double, y: Double, z: Double)
    /// The phone's rotation, row by row. A direction in the room's frame (z up, x an
    /// arbitrary horizontal direction fixed when the app started) times this matrix gives
    /// the same direction in the phone's axes.
    var m: [Double]
    /// How fast the phone is turning, °/s, and how hard it is being shaken, in g.
    var turning: Double
    var shaking: Double

    /// Camera tilt above the horizon in degrees: + is up. The back camera looks along −z.
    var elevation: Double { asin(max(-1, min(1, g.z))) * 180 / .pi }
    /// How far the phone is turned about the camera's own axis, clockwise seen from behind
    /// it: 0 = upright portrait, −90 = landscape with the phone's top to the left.
    var roll: Double { atan2(g.x, -g.y) * 180 / .pi }
    /// Which way the camera points on the floor plan, in degrees, + to the right.
    /// Measured from an arbitrary direction, so only changes mean something.
    var heading: Double {
        let pointsUpOrDown = abs(g.z) > 0.94   // then the phone's top edge is the better pointer
        let (x, y) = pointsUpOrDown ? (g.z > 0 ? -m[3] : m[3], g.z > 0 ? -m[4] : m[4]) : (-m[6], -m[7])
        return -atan2(y, x) * 180 / .pi
    }

    /// Still enough to measure from. A phone on a tripod reads about 0.1 °/s and 0.002 g; a
    /// stand being adjusted, or a hand, reads well above this.
    var isStill: Bool { turning < 1.5 && shaking < 0.03 }

    /// Plain numbers for people and agents, averaged over the samples. `window` must not be empty.
    static func describe(_ window: [MotionSample]) -> [String: Any] {
        let n = Double(window.count)
        var g = (x: 0.0, y: 0.0, z: 0.0)
        for s in window { g.x += s.g.x; g.y += s.g.y; g.z += s.g.z }
        let len = max(1e-9, (g.x * g.x + g.y * g.y + g.z * g.z).squareRoot())
        g = (g.x / len, g.y / len, g.z / len)
        var mean = window[window.count - 1]
        mean.g = g
        func r(_ v: Double, _ p: Double = 100) -> Double { (v * p).rounded() / p }

        let roll = mean.roll
        let quarter = (roll / 90).rounded() * 90
        let flat = abs(g.z) > 0.94
        let turn = Int(quarter)
        let orientation = flat ? (g.z < 0 ? "camera pointing down" : "camera pointing up")
            : turn == 0 ? "portrait" : abs(turn) == 180 ? "portrait, upside down"
            : turn == -90 ? "landscape, phone's top to the left" : "landscape, phone's top to the right"
        var out: [String: Any] = [
            "available": true,
            "tilt_deg": r(mean.elevation),
            "roll_deg": r(roll),
            "heading_deg": r(mean.heading),
            "orientation": orientation,
            "turning_dps": r(window.map(\.turning).reduce(0, +) / n, 10),
            "shaking_g": r(window.map(\.shaking).reduce(0, +) / n, 1000),
            "gravity": [r(g.x, 10000), r(g.y, 10000), r(g.z, 10000)],
            "matrix": mean.m.map { r($0, 10000) },
        ]
        if !flat { out["horizon_error_deg"] = r(roll - quarter) }
        if window.count > 2 {
            let e = window.map(\.elevation), avg = e.reduce(0, +) / n
            out["tilt_jitter_deg"] = r((e.map { ($0 - avg) * ($0 - avg) }.reduce(0, +) / n).squareRoot(), 1000)
        }
        return out
    }
}
