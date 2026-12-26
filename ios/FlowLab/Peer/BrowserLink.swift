import CameraKit
import CameraHub
import Foundation
import Observation
import DeviceContracts

/// A browser paired by scanning its QR code, over WebRTC. The scan grants a remote
/// (`Grant.webrtc`: control, never admin), listed under "Connected" while the link lasts and
/// removable there. What it may do and see
/// is decided by the hub's access policy, like every other controller: no list of its own.
@MainActor
@Observable
final class BrowserLink {
    @ObservationIgnored private unowned let hub: LabHub
    @ObservationIgnored private var connection: DirectPeer?
    @ObservationIgnored private var peer: HubPeer?
    @ObservationIgnored private var video: PeerVideo?
    /// Its entry in the hub's list of who is allowed in.
    @ObservationIgnored private var grantID: String?
    @ObservationIgnored private var pairedVia: String?
    private(set) var connecting = false
    private(set) var connected = false
    private(set) var message: String?

    init(hub: LabHub) { self.hub = hub }

    func pair(_ invite: BrowserInvite) {
        disconnect()
        pairedVia = invite.host
        let link = DirectPeer()
        connection = link
        connecting = true
        message = nil
        link.onOpen = { [weak self] video in self?.attach(video) }
        link.onMessage = { [weak self] text in self?.receive(text) }
        link.onEnd = { [weak self] reason in self?.detach(reason) }
        link.start(invite)
    }

    func dismissMessage() { message = nil }

    func disconnect() { connection?.close() }

    private func attach(_ video: PeerVideo) {
        self.video = video
        connecting = false
        connected = true
        let controller = HubPeer(id: hub.nid("d"), transport: .web, kind: "Browser", browser: "WebRTC",
                                 name: "Paired browser", ip: nil, local: false, grant: .webrtc) { [weak self] text in
            self?.deliver(text)
        }
        peer = controller
        hub.addPeer(controller)
        grantID = hub.oauth.addBrowser(name: "Paired browser", site: pairedVia ?? "WebRTC")
    }

    private func detach(_ reason: String?) {
        hub.frames?.setFrameSink(nil)
        video = nil
        connection = nil
        if let peer {
            hub.removePeer(peer)
            self.peer = nil
        }
        if let grantID { hub.oauth.browserLeft(grantID) }
        grantID = nil
        connected = false
        connecting = false
        message = reason
    }

    /// Everything the hub sends this controller (already shaped to its grant: no key, no other
    /// controllers, no Lab findings).
    private func deliver(_ text: String) {
        connection?.send(text)
    }

    private func receive(_ text: String) {
        guard let peer, let m = JSONText.object(text) else { return }
        switch m.str("op") {
        case "preview":
            // The picture over this WebRTC link: a transport matter, not a device's.
            hub.frames?.setFrameSink(m.bool("on") ? video : nil)
        case "readings":
            connection?.send(JSONText.encode(["type": "device", "id": "camera",
                "state": hub.device("camera")?.stateJSON() ?? [:], "phone": hub.phoneJSON()]))
        default:
            Task { [weak self] in
                guard let self, self.peer === peer else { return }
                await self.hub.receive(m, from: peer)
            }
        }
    }
}
