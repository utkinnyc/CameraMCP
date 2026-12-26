import CameraHub
import XCTest
@testable import FlowLab
import DeviceContracts

/// A gimbal add-on. On: every MCP text is exactly what
/// it was before add-ons existed. Off: no text an agent sees mentions a gimbal.
@MainActor
final class AddOnTests: XCTestCase {
    /// A hub whose Device Manager has the stand-in gimbal, on or off.
    private func hub(gimbal: Bool) -> LabHub { LabHub(devices: DeviceManager(gimbalEnabled: gimbal)) }

    // The grouped tools (CameraHub step 5). Changing what agents are told is deliberate: update this.
    static let instructions = #"CameraMCP is a camera app running on an iPhone, and the hub for accessories connected to it. Right now that means the phone's own camera ("camera"), its motion sensors ("phone") and, when connected, an Fake Gimbal gimbal the phone is mounted on ("gimbal").\#n\#nStart with hub_status to see what is connected and its current state. Each camera_* tool takes an action: camera_look (snapshot, meter, monitor…), camera_capture (take_photo, start_recording…), camera_configure (exposure, white balance, focus, zoom, torch), camera_format, camera_audio, camera_metadata and camera_info. They only work while the CameraMCP app is open on its camera screen. camera_look with action snapshot returns a picture of what the camera sees right now: look before you change something, and again after, to check the result.\#n\#ngimbal_aim moves the gimbal (actions move, point_at, level, recenter, flip, orientation, angles): pan + is right, tilt + is up, and every move reports the angles it ended at, so make a short move first and read the result before a long one. gimbal_stop halts everything. The gimbal's angles are its own motor angles, measured from its pan axis, which usually leans: phone_sensors with action motion (and the camera block in every gimbal reply) says where the camera really points and whether the horizon is level, and gimbal_aim with action level uses that to make the shot truly level. When a person is steering the gimbal, moves answer busy: wait for them to let go.\#n\#nhub_wait_for_event waits for something to happen (a recording stopped, a photo saved…). job_start runs a long control in the background; job_status checks on it. Accessories without tools of their own, and every low-level control, are reachable too: list_controls shows them all and device_call runs any one by name."#
    static let motion = #"Where the phone really points, from its own motion sensors, independent of the gimbal. tilt_deg is the camera's tilt above the horizon (+ up) and roll_deg how far the phone is turned about the camera's axis (0 = upright portrait, ±90 = landscape); both come from gravity and are accurate to a fraction of a degree, so horizon_error_deg shows a crooked horizon. heading_deg is which way the camera points left to right (+ right), from the gyroscope only: it starts at an arbitrary value and drifts slowly, so compare two readings taken close together. Averages over `seconds`."#
    static let height = #"Measure how high the camera is above the floor, with the phone's LiDAR. Takes about 6 seconds: the gimbal tilts the camera down so the floor is in view, the live view pauses while the LiDAR reads, then both return to where they were. It waits for the phone to stand still first; if it never does, the reply says moving: true and the number may be a few centimetres off. camera_m is the lens's height above the lowest flat surface in view (the floor, if it is within about 5 m); surfaces lists every flat surface found, such as a table top, as metres below the camera; ahead_m is the distance to whatever was in the centre of the picture. Not while recording."#

    func testOnTextsAreTodays() async throws {
        XCTAssertEqual(MCPEndpoint.instructions(gimbalTitle: "Fake Gimbal"), Self.instructions)
        let phone = PhoneSensorsDevice.controls(gimbal: true)
        XCTAssertEqual(phone.first { $0.name == "motion" }?.desc, Self.motion)
        XCTAssertEqual(phone.first { $0.name == "measure_height" }?.desc, Self.height)

        let hub = hub(gimbal: true)
        XCTAssertTrue(hub.gimbalEnabled)
        let tools = hub.mcp.tools()
        XCTAssertEqual(description(tools, "hub_status"),
                       "Everything at a glance: the devices on the hub (camera, gimbal) with their current state, which controllers are "
                        + "connected, who is moving what, the rules the rig follows, and the newest event number for hub_wait_for_event.")
        XCTAssertEqual(param(tools, "list_controls", "device"), #"Device id, e.g. "camera" or "gimbal". Leave out for all."#)
        XCTAssertEqual(param(tools, "device_call", "device"), #"Device id, e.g. "camera" or "gimbal"."#)
        XCTAssertTrue(tools.contains { ($0["name"] as? String) == "gimbal_aim" })
        XCTAssertLessThanOrEqual(tools.count, 26, "a short list: agents choose badly past ~30")
    }

    func testOffNeverMentionsTheGimbal() async throws {
        let hub = hub(gimbal: false)
        XCTAssertFalse(hub.gimbalEnabled)
        XCTAssertNil(hub.device("gimbal"))
        let tools = hub.mcp.tools()
        XCTAssertFalse(tools.contains { ($0["name"] as? String ?? "").hasPrefix("gimbal_") })
        let seen = MCPEndpoint.instructions(gimbalTitle: nil) + JSONText.encode(["tools": tools])
            + JSONText.encode(hub.statusJSON())
        assertNoGimbal(seen)
        do {
            _ = try await hub.call(device: "gimbal", control: "stop", args: [:], peer: nil)
            XCTFail("the gimbal is not on the hub")
        } catch {
            XCTAssertTrue(error.localizedDescription.hasPrefix("No device"))
        }
    }

    func testSwitchingRegistersAndUnregisters() async throws {
        let hub = hub(gimbal: false)
        await hub.switchGimbal(true).value
        XCTAssertNotNil(hub.device("gimbal"))
        XCTAssertEqual(hub.devices.map(\.id), ["gimbal", "phone"])
        await hub.switchGimbal(false).value
        XCTAssertNil(hub.device("gimbal"))
        assertNoGimbal(JSONText.encode(["tools": hub.mcp.tools()]))
    }

    /// Quick flips, none awaited: they apply in order and end consistent (the add-on on means the
    /// gimbal is on the device list). This doesn't force the slow path where switching off waits
    /// for a moving gimbal; serializing the switches is what covers that.
    func testQuickFlipsApplyInOrder() async throws {
        let hub = hub(gimbal: true)
        hub.switchGimbal(false)
        hub.switchGimbal(true)
        hub.switchGimbal(false)
        await hub.switchGimbal(true).value
        XCTAssertTrue(hub.gimbalEnabled)
        XCTAssertNotNil(hub.device("gimbal"))
        await hub.switchGimbal(false).value
        XCTAssertFalse(hub.gimbalEnabled)
        XCTAssertNil(hub.device("gimbal"))
    }

    private func assertNoGimbal(_ text: String, file: StaticString = #filePath, line: UInt = #line) {
        for word in ["gimbal", "Fake Gimbal"] {
            XCTAssertNil(text.range(of: word, options: .caseInsensitive), "found \"\(word)\"", file: file, line: line)
        }
    }

    private func description(_ tools: [[String: Any]], _ name: String) -> String? {
        tools.first { ($0["name"] as? String) == name }?["description"] as? String
    }

    private func param(_ tools: [[String: Any]], _ name: String, _ p: String) -> String? {
        let schema = tools.first { ($0["name"] as? String) == name }?["inputSchema"] as? [String: Any]
        return ((schema?["properties"] as? [String: Any])?[p] as? [String: Any])?["description"] as? String
    }
}
