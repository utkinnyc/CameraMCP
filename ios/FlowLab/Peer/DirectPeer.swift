import CameraKit
import CoreImage
import CoreVideo
import CryptoKit
import Foundation
import WebRTC
import DeviceContracts

/// Scan-only capability. The server sees a SHA-256 room ID and two authenticated
/// ciphertexts. The random 256-bit key stays on the browser and this device.
struct BrowserInvite {
    let host: String
    let endpoint: URL
    let room: String
    let key: SymmetricKey

    /// The pairing host named by a well-formed code, whether or not this build trusts it.
    static func namedHost(_ code: String) -> String? {
        let parts = code.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: ":")
        guard parts.count == 4, parts[0] == "flowlab", parts[1] == "1", !parts[2].isEmpty else { return nil }
        return parts[2]
    }

    init?(_ code: String) {
        let parts = code.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: ":")
        guard parts.count == 4, parts[0] == "flowlab", parts[1] == "1",
              let bytes = Data(base64Encoded: parts[3]), bytes.count == 32 else { return nil }
        host = parts[2]
        if host == "cameramcp.example.invalid", !host.hasSuffix(".invalid") {
            endpoint = URL(string: "wss://\(host)/signal")!
        } else {
            // Local development uses a fixed port on an explicitly approved LAN address.
            let octets = host.split(separator: ".").compactMap { UInt8($0) }
            #if os(macOS)
            let testLoopback = host == "127.0.0.1"
            #else
            let testLoopback = false
            #endif
            guard octets.count == 4, octets.map(String.init).joined(separator: ".") == host,
                  testLoopback || octets[0] == 10 || (octets[0] == 172 && (16...31).contains(octets[1]))
                    || (octets[0] == 192 && octets[1] == 168) else { return nil }
            endpoint = URL(string: "ws://\(host):8787/signal")!
        }
        room = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        key = SymmetricKey(data: bytes)
    }
}

/// FrameTap owns capture. Never create another AVCaptureSession or encode a JPEG
/// for the WebRTC path. Output is capped at 1080p/30 and follows device rotation.
final class PeerVideo: CameraFrameSink {
    private let source: RTCVideoSource
    private let capturer: RTCVideoCapturer
    private static let supportedFormats = RTCCVPixelBuffer.supportedPixelFormats()
    private lazy var converter = CIContext()
    private var lastSize = (0, 0)

    init(source: RTCVideoSource) {
        self.source = source
        capturer = RTCVideoCapturer(delegate: source)
    }

    // Called serially by the camera frame queue (or the simulator test card).
    func push(_ buffer: CVPixelBuffer) {
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        if lastSize != (w, h) {
            lastSize = (w, h)
            let scale = min(1, 1920 / Double(max(w, h)), 1080 / Double(min(w, h)))
            source.adaptOutputFormat(toWidth: Int32(Double(w) * scale), height: Int32(Double(h) * scale), fps: 30)
        }
        // Some camera modes deliver 10-bit HDR. Convert only the remote preview
        // when the WebRTC encoder cannot consume the capture format directly.
        var preview = buffer
        if !Self.supportedFormats.contains(NSNumber(value: CVPixelBufferGetPixelFormatType(buffer))) {
            var converted: CVPixelBuffer?
            let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
            guard CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, attributes, &converted) == kCVReturnSuccess,
                  let converted else { return }
            converter.render(CIImage(cvPixelBuffer: buffer), to: converted)
            preview = converted
        }
        let frame = RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: preview), rotation: ._0,
                                  timeStampNs: Int64(DispatchTime.now().uptimeNanoseconds))
        source.capturer(capturer, didCapture: frame)
    }
}

/// One browser, one video track and one ordered control channel. No audio or TURN.
@MainActor
final class DirectPeer: NSObject {
    var onOpen: ((PeerVideo) -> Void)?
    var onMessage: ((String) -> Void)?
    var onEnd: ((String?) -> Void)?
    private var socket: URLSessionWebSocketTask?
    private var connection: RTCPeerConnection?
    private var channel: RTCDataChannel?
    private var video: PeerVideo?
    private var deadline: Task<Void, Never>?
    private var negotiation: Task<Void, Never>?
    private var opened = false
    private var ended = false
    private static let factory: RTCPeerConnectionFactory = {
        RTCInitializeSSL()
        let encoders = RTCDefaultVideoEncoderFactory()
        if let h264 = RTCDefaultVideoEncoderFactory.supportedCodecs().first(where: { $0.name == "H264" }) {
            encoders.preferredCodec = h264
        }
        return RTCPeerConnectionFactory(encoderFactory: encoders, decoderFactory: RTCDefaultVideoDecoderFactory())
    }()

    func start(_ invite: BrowserInvite) {
        deadline = Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            if !Task.isCancelled { self?.close("No direct connection. Try the same Wi-Fi or the local Hub link.") }
        }
        negotiation = Task { [weak self] in
            do { try await self?.answer(invite) }
            catch { self?.close("Pairing failed. Check the network and scan a fresh code.") }
        }
    }

    private func answer(_ invite: BrowserInvite) async throws {
        let ws = URLSession.shared.webSocketTask(with: invite.endpoint)
        socket = ws
        ws.maximumMessageSize = 65536
        ws.resume()
        try await ws.send(.string(JSONText.encode(["role":"phone", "room":invite.room])))
        guard case .string(let text) = try await ws.receive(),
              let box = JSONText.object(text)?["box"] as? String,
              let data = Data(base64Encoded: box) else { throw URLError(.badServerResponse) }
        let offer = try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: invite.key, authenticating: Data("offer".utf8))
        try Task.checkCancellation()
        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        if invite.endpoint.scheme == "wss" {
            config.iceServers = [RTCIceServer(urlStrings: ["stun:stun.l.google.com:19302"])]
        }
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let factory = Self.factory
        guard let pc = factory.peerConnection(with: config, constraints: constraints, delegate: self) else {
            throw URLError(.cannotConnectToHost)
        }
        connection = pc
        let source = factory.videoSource()
        video = PeerVideo(source: source)
        let track = factory.videoTrack(with: source, trackId: "camera")
        guard pc.add(track, streamIds: ["flowlab"]) != nil else { throw URLError(.cannotCreateFile) }
        try await pc.setRemoteDescription(RTCSessionDescription(type: .offer, sdp: String(decoding: offer, as: UTF8.self)))
        let answer = try await pc.answer(for: constraints)
        try await pc.setLocalDescription(answer)
        // Send a complete description in one message. A slow STUN server should
        // never prevent a same-network pairing with already available candidates.
        let start = ContinuousClock.now
        while pc.iceGatheringState != .complete, start.duration(to: .now) < .seconds(5) {
            try await Task.sleep(for: .milliseconds(50))
        }
        try Task.checkCancellation()
        guard let sdp = pc.localDescription?.sdp else { throw URLError(.badServerResponse) }
        let sealed = try AES.GCM.seal(Data(sdp.utf8), using: invite.key, authenticating: Data("answer".utf8))
        guard let answerBytes = sealed.combined else { throw URLError(.badServerResponse) }
        try await ws.send(.string(JSONText.encode(["box":answerBytes.base64EncodedString()])))
        ws.cancel(with: .normalClosure, reason: nil)
        socket = nil
    }

    func send(_ text: String) {
        guard let channel, channel.readyState == .open else { return }
        guard channel.bufferedAmount < 512 * 1024,
              channel.sendData(RTCDataBuffer(data: Data(text.utf8), isBinary: false)) else {
            Task { self.close("The browser stopped receiving updates. Pair again.") }
            return
        }
    }

    func close(_ reason: String? = nil) {
        guard !ended else { return }
        ended = true
        deadline?.cancel()
        negotiation?.cancel()
        socket?.cancel(with: .goingAway, reason: nil)
        channel?.delegate = nil
        channel?.close()
        connection?.delegate = nil
        connection?.close()
        video = nil
        onEnd?(reason)
    }

    private func updateChannel() {
        guard !ended, let channel, let video else { return }
        switch channel.readyState {
        case .open where !opened:
            opened = true
            deadline?.cancel()
            onOpen?(video)
        case .closing, .closed: close("Browser disconnected.")
        default: break
        }
    }
}

extension DirectPeer: RTCDataChannelDelegate, RTCPeerConnectionDelegate {
    nonisolated func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
        Task { @MainActor in self.updateChannel() }
    }

    nonisolated func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        guard !buffer.isBinary, buffer.data.count <= 16384, let text = String(data: buffer.data, encoding: .utf8) else { return }
        Task { @MainActor in
            if self.opened && !self.ended { self.onMessage?(text) }
        }
    }

    nonisolated func peerConnection(_ pc: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {
        Task { @MainActor in
            guard !self.ended, self.channel == nil, dataChannel.label == "flowlab" else { dataChannel.close(); return }
            self.channel = dataChannel
            dataChannel.delegate = self
            self.updateChannel()
        }
    }
    nonisolated func peerConnection(_ pc: RTCPeerConnection, didChange state: RTCIceConnectionState) {
        if state == .failed || state == .closed || state == .disconnected {
            Task { @MainActor in self.close("Direct connection lost. Scan a new code to reconnect.") }
        }
    }
    nonisolated func peerConnection(_ pc: RTCPeerConnection, didChange state: RTCIceGatheringState) {}
    nonisolated func peerConnection(_ pc: RTCPeerConnection, didChange state: RTCSignalingState) {}
    nonisolated func peerConnectionShouldNegotiate(_ pc: RTCPeerConnection) {}
    nonisolated func peerConnection(_ pc: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    nonisolated func peerConnection(_ pc: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    nonisolated func peerConnection(_ pc: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {}
    nonisolated func peerConnection(_ pc: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
}
