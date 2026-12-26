import CameraKit
import CameraHub
import CoreVideo
import XCTest
@testable import FlowLab
import DeviceContracts

/// Exercise the same MCP handler as the HTTP listener, without opening a port or
/// requesting camera access. The local controller and MCP must see the same device.
@MainActor
final class LocalDeviceIntegrationTests: XCTestCase {
    private func invoke(_ tool: String, on hub: LabHub) async throws -> [String: Any] {
        let message: [String: Any] = [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": ["name": tool, "arguments": [String: Any]()] as [String: Any]
        ]
        let request = HTTPRequest(method: "POST", path: "/mcp", query: [:], headers: [:],
                                  body: try JSONSerialization.data(withJSONObject: message))
        let response = await hub.mcp.handle(request, grant: .admin, ip: nil, local: true)
        XCTAssertEqual(response.status, 200)
        let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        return try XCTUnwrap(envelope["result"] as? [String: Any])
    }

    func testMCPSeesLocalStateAndRejectsCaptureWhenCameraIsIdle() async throws {
        let camera = CameraController()
        let adapter = CameraDevice(camera: camera, isReady: { false })
        let devices = DeviceManager(gimbalEnabled: false)
        devices.registerCamera(adapter)
        let hub = LabHub(devices: devices)
        let tools = hub.mcp.tools().compactMap { $0["name"] as? String }
        for name in ["camera_info", "camera_capture", "phone_sensors"] {
            XCTAssertEqual(tools.filter { $0 == name }.count, 1, name)
        }
        // The old per-control names aren't listed, but still work (below).
        XCTAssertFalse(tools.contains("camera_take_photo"))
        for mode in [CameraController.Mode.photo, .video] {
            camera.mode = mode
            let result = try await invoke("camera_status", on: hub)
            let content = try XCTUnwrap(result["content"] as? [[String: Any]])
            let text = try XCTUnwrap(content.first?["text"] as? String)
            let status = try XCTUnwrap(JSONText.object(text))
            XCTAssertEqual(status["mode"] as? String, mode.rawValue.lowercased())
            XCTAssertEqual(status["running"] as? Bool, false)
        }
        let response = try await invoke("camera_take_photo", on: hub)
        XCTAssertEqual(response["isError"] as? Bool, true)
        XCTAssertNil(camera.lastCapture)
        await hub.stop()
        XCTAssertNil(devices.hub)
        XCTAssertTrue(devices.device("camera") === adapter)
        let local = try await devices.call(device: "camera", control: "status", args: [:], peer: nil)
        XCTAssertEqual(local["mode"] as? String, "video")
    }

    func testMCPSnapshotUsesFrameFromLocalEngine() async throws {
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: "liveView")
        defer { defaults.set(previous, forKey: "liveView") }
        defaults.set(true, forKey: "liveView")
        let camera = CameraController()
        let devices = DeviceManager(gimbalEnabled: false)
        devices.registerCamera(CameraDevice(camera: camera, isReady: { false }))
        let hub = LabHub(devices: devices)
        var pixels: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, 96, 64, kCVPixelFormatType_32BGRA, nil, &pixels)
        XCTAssertEqual(status, kCVReturnSuccess)
        let frame = try XCTUnwrap(pixels)
        CVPixelBufferLockBaseAddress(frame, [])
        memset(CVPixelBufferGetBaseAddress(frame), 0, CVPixelBufferGetDataSize(frame))
        CVPixelBufferUnlockBaseAddress(frame, [])
        camera.frameTap.inject(frame)
        let result = try await invoke("camera_snapshot", on: hub)
        XCTAssertEqual(result["isError"] as? Bool, false)
        let content = try XCTUnwrap(result["content"] as? [[String: Any]])
        let image = try XCTUnwrap(content.first { $0["type"] as? String == "image" })
        XCTAssertEqual(image["mimeType"] as? String, "image/jpeg")
        let encoded = try XCTUnwrap(image["data"] as? String)
        let bytes = try XCTUnwrap(Data(base64Encoded: encoded))
        XCTAssertTrue(bytes.starts(with: [0xff, 0xd8]))
    }
}
