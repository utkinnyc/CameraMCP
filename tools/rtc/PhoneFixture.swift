// Native integration fixture for macOS. Real QR decoding, negotiation, video
// encoder and browser link. Substitute only the hardware and iOS-specific hub.
import CameraHub
import CameraKit
import DeviceContracts
import Foundation
import CoreImage
import CoreVideo

@MainActor final class FakeCamera: HubDevice {
    let id = "camera", kind = "camera", title = "Fixture"
    let controls = [ControlSpec(name:"shutter", group:"Camera", label:"Shutter")]
    var shots = 0
    func stateJSON() -> [String: Any] {
        ["running":true, "live_view":true, "mode":"photo", "zoom":1, "lenses":[1,2], "zoom_range":[1,2],
         "iso":100, "iso_range":[25,800], "shutter_seconds":0.01, "white_balance_kelvin":5200,
         "white_balance_tint":0, "focus_position":0.5, "exposure_bias_ev":0, "exposure":"auto",
         "white_balance":"auto", "focus":"auto", "video_format":"HD 30"]
    }
    func call(_ name: String, args: [String:Any], peer: (any DeviceCaller)?) async throws -> [String:Any] { [:] }
}

@MainActor final class LabHub {
    struct BrowserGrants {
        func addBrowser(name: String, site: String) -> String { "fixture" }
        func browserLeft(_ id: String) {}
    }

    let oauth = BrowserGrants()
    let camera = FakeCamera()
    var frames: FrameTap? = FrameTap()
    var client: HubPeer?
    func nid(_ prefix: String) -> String { "fixture" }
    func device(_ id: String) -> HubDevice? { camera }
    func phoneJSON() -> [String:Any] { ["battery_pct":88] }
    func addPeer(_ peer: HubPeer) {
        client = peer
        peer.deliver(JSONText.encode(["type":"hello","conn":"connected","hub":["links":["PRIVATE"]]]))
    }
    func receive(_ msg: [String:Any], from peer: HubPeer) async {
        if msg.str("op") == "call" && msg.str("name") == "shutter" {
            camera.shots += 1
            peer.deliver(JSONText.encode(["type":"result","id":msg.int("id"),"ok":true]))
            peer.deliver(JSONText.encode(["type":"state","conn":"connected","device":"Shutter received"]))
        } else if msg.str("op") == "cmd", msg.str("name") == "back_center" {
            peer.deliver(JSONText.encode(["type":"state","conn":"connected","device":"Gimbal centered"]))
        }
    }
    func removePeer(_ peer: HubPeer) { client = nil }
}

@main struct Fixture {
    @MainActor static func main() async throws {
        guard let image = CIImage(contentsOf: URL(fileURLWithPath:CommandLine.arguments[1])),
              let qr = CIDetector(ofType: CIDetectorTypeQRCode, context:nil, options:nil)?.features(in:image).first as? CIQRCodeFeature,
              let code = qr.messageString, let invite = BrowserInvite(code), invite.host == "127.0.0.1"
        else { fatalError("Expected a loopback pairing QR") }
        let hub = LabHub()
        let link = BrowserLink(hub:hub)
        link.pair(invite)
        for count in 0..<900 {
            if let reason = link.message {
                if hub.camera.shots != 1 { fatalError(reason) }
                return
            }
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil,640,360,kCVPixelFormatType_32BGRA,nil,&buffer)
            if let buffer {
                CVPixelBufferLockBaseAddress(buffer,[])
                memset(CVPixelBufferGetBaseAddress(buffer),Int32((count*4)%200+30),CVPixelBufferGetDataSize(buffer))
                CVPixelBufferUnlockBaseAddress(buffer,[])
                hub.frames?.inject(buffer)
            }
            try await Task.sleep(for:.milliseconds(40))
        }
        fatalError("Timed out")
    }
}
