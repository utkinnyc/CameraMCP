import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

/// Where other devices can reach this phone, and QR codes for those links.
enum HubNetwork {
    struct Reach: Equatable, Identifiable {
        enum Kind: String { case wifi, tailscale, hotspot, other }
        let kind: Kind
        let ip: String
        var id: String { ip }

        var label: String {
            switch kind {
            case .wifi: "Wi-Fi"
            case .tailscale: "Tailscale"
            case .hotspot: "Personal Hotspot"
            case .other: "Network"
            }
        }

        var hint: String {
            switch kind {
            case .wifi: "Devices on the same Wi-Fi"
            case .tailscale: "Your devices anywhere, over the internet"
            case .hotspot: "Devices joined to this phone's hotspot"
            case .other: "Devices on this network"
            }
        }
    }

    /// IPv4 addresses other devices can use, best first.
    static func reachable() -> [Reach] {
        var out: [Reach] = []
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = p.pointee
            guard let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
                  (Int32(ifa.ifa_flags) & IFF_UP) != 0, (Int32(ifa.ifa_flags) & IFF_LOOPBACK) == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host)
            let name = String(cString: ifa.ifa_name)
            let kind: Reach.Kind
            if isTailscale(ip) {
                kind = .tailscale
            } else if name.hasPrefix("bridge") {
                kind = .hotspot
            } else if name.hasPrefix("en") {
                kind = .wifi
            } else {
                continue   // cellular (pdp_ip), AirDrop (awdl), other tunnels: nobody can dial in there
            }
            if ip.hasPrefix("169.254.") || out.contains(where: { $0.ip == ip }) { continue }
            out.append(Reach(kind: kind, ip: ip))
        }
        let order: [Reach.Kind] = [.wifi, .hotspot, .tailscale, .other]
        return out.sorted { order.firstIndex(of: $0.kind)! < order.firstIndex(of: $1.kind)! }
    }

    /// Tailscale hands out addresses in 100.64.0.0/10.
    static func isTailscale(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".").compactMap { Int($0) }
        return parts.count == 4 && parts[0] == 100 && (64...127).contains(parts[1])
    }

    static func isLoopback(_ ip: String?) -> Bool {
        guard let ip else { return false }
        return ip == "::1" || ip.hasPrefix("127.")
    }

    // MARK: - QR codes

    /// The QR code for `text` as rows of dark/light modules (no quiet zone).
    static func qrModules(_ text: String) -> [[Bool]]? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let image = filter.outputImage else { return nil }
        let w = Int(image.extent.width), h = Int(image.extent.height)
        guard w > 0, h > 0 else { return nil }
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        CIContext(options: [.workingColorSpace: NSNull()])
            .render(image, toBitmap: &pixels, rowBytes: w * 4, bounds: image.extent, format: .RGBA8, colorSpace: nil)
        return (0..<h).map { y in (0..<w).map { x in pixels[(y * w + x) * 4] < 128 } }
    }

    static func qrSVG(_ text: String) -> String? {
        guard let m = qrModules(text) else { return nil }
        let n = m.count, border = 2, size = n + border * 2
        var path = ""
        for (y, row) in m.enumerated() {
            for (x, dark) in row.enumerated() where dark { path += "M\(x + border) \(y + border)h1v1h-1z" }
        }
        return "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 \(size) \(size)\" shape-rendering=\"crispEdges\">"
            + "<rect width=\"\(size)\" height=\"\(size)\" fill=\"#fff\"/><path d=\"\(path)\" fill=\"#0b1430\"/></svg>"
    }
}
