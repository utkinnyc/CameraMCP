import CameraKit
import XCTest
@testable import FlowLab

final class CameraMonitoringTests: XCTestCase {
    @MainActor
    func testMonitorPreferencesSurviveRelaunchAndClear() throws {
        let suite = "monitor.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "showHistogram")
        let tools = MonitorTools(defaults: defaults)
        XCTAssertEqual(tools.mode, .histogram)
        tools.grid = true
        tools.level = true
        tools.loupe = true
        tools.center = CGPoint(x: 0.3, y: 0.7)
        tools.threshold = 0.82
        tools.sensitivity = 0
        for mode in CameraMonitorMode.allCases {
            tools.mode = mode
            XCTAssertEqual(MonitorTools(defaults: defaults).mode, mode)
        }
        let restored = MonitorTools(defaults: defaults)
        XCTAssertTrue(restored.grid && restored.level && restored.loupe)
        XCTAssertEqual(restored.center, tools.center)
        XCTAssertEqual(restored.threshold, 0.82)
        XCTAssertEqual(restored.sensitivity, 0)
        restored.clear()
        let cleared = MonitorTools(defaults: defaults)
        XCTAssertFalse(cleared.active)
        XCTAssertEqual(cleared.threshold, 0.82)
        XCTAssertEqual(cleared.sensitivity, 0)
    }
}
