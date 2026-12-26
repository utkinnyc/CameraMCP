import Foundation

/// Where the Lab hub lives. Parsed from the pairing link the Lab shows as a QR code,
/// e.g. `http://192.0.2.1:8360/?k=<key>`.
struct HubAddress: Codable, Equatable {
    var host: String
    var port: Int
    var key: String?

    var wsURL: URL? {
        var c = URLComponents()
        c.scheme = "ws"
        c.host = host
        c.port = port
        c.path = "/ws"
        if let key, !key.isEmpty { c.queryItems = [URLQueryItem(name: "k", value: key)] }
        return c.url
    }

    var display: String { "\(host):\(port)" }

    /// Accepts the full pairing link, a ws:// URL, or a bare `host[:port]`.
    static func parse(_ text: String) -> HubAddress? {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        if !t.contains("://") { t = "http://" + t }
        guard let c = URLComponents(string: t), let host = c.host, !host.isEmpty else { return nil }
        let key = c.queryItems?.first(where: { $0.name == "k" })?.value
        return HubAddress(host: host, port: c.port ?? 8360, key: key)
    }
}

/// The gimbal's Bluetooth link as the hub reports it (`state` messages).
struct GimbalState: Equatable {
    var conn: String = "disconnected"   // disconnected | scanning | connecting | connected
    var device: String?
    var battery: Int?
    var msg: String = ""
    var rssi: Int?
    var linkBy: String?
    var since: Date?
    /// The gimbal holds the phone in landscape. nil until its first status report.
    var landscape: Bool?

    var isConnected: Bool { conn == "connected" }
    var isBusy: Bool { conn == "scanning" || conn == "connecting" }

    mutating func apply(_ m: [String: Any]) {
        if let v = m["conn"] as? String { conn = v }
        if m.keys.contains("device") { device = m["device"] as? String }
        if let v = m["battery"] as? Int { battery = v }
        if let v = m["msg"] as? String { msg = v }
        if m.keys.contains("rssi") { rssi = m["rssi"] as? Int }
        if m.keys.contains("link_by") { linkBy = m["link_by"] as? String }
        if let flags = m["flags"] as? [String: Any], let v = flags["landscape"] as? Bool, v != landscape { landscape = v }
        if conn != "connected", landscape != nil { landscape = nil }
        if m.keys.contains("since") { since = (m["since"] as? Double).map { Date(timeIntervalSince1970: $0) } }
    }
}

/// Another device that has the Lab open (a browser, this app, a script).
struct Peer: Identifiable, Equatable {
    let id: String
    var kind: String
    var browser: String
    var name: String?
    var ip: String?
    var local: Bool
    var rtt: Double?
    var tx: Int
    var last: String?

    var label: String { name ?? "\(kind) · \(browser)" }

    init?(_ m: [String: Any]) {
        guard let id = m["id"] as? String else { return nil }
        self.id = id
        kind = m["kind"] as? String ?? "Device"
        browser = m["browser"] as? String ?? "browser"
        name = m["name"] as? String
        ip = m["ip"] as? String
        local = m["local"] as? Bool ?? false
        rtt = m["rtt"] as? Double
        tx = m["tx"] as? Int ?? 0
        last = m["last"] as? String
    }
}

/// One entry of the hub's command catalog (`hello.catalog`), mirrored from webapp.COMMANDS.
struct CommandSpec: Identifiable, Hashable {
    struct Param: Hashable {
        let name: String
        let defaultNumber: Double?
        let defaultText: String?
        let min: Double?
        let max: Double?
        let step: Double
        let options: [Option]
        let unit: String

        struct Option: Hashable { let value: Int; let label: String }

        var isText: Bool { defaultText != nil }
    }

    var id: String { name }
    let name: String
    let group: String
    let label: String
    let desc: String
    let params: [Param]

    init?(_ m: [String: Any]) {
        guard let name = m["name"] as? String else { return nil }
        self.name = name
        group = m["group"] as? String ?? "Other"
        label = m["label"] as? String ?? name
        desc = m["desc"] as? String ?? ""
        params = (m["params"] as? [[String: Any]] ?? []).compactMap { p in
            guard let n = p["name"] as? String else { return nil }
            let opts = (p["options"] as? [[Any]] ?? []).compactMap { o -> Param.Option? in
                guard o.count == 2, let v = o[0] as? Int, let l = o[1] as? String else { return nil }
                return Param.Option(value: v, label: l)
            }
            return Param(name: n,
                         defaultNumber: (p["default"] as? NSNumber)?.doubleValue,
                         defaultText: p["default"] as? String,
                         min: (p["min"] as? NSNumber)?.doubleValue,
                         max: (p["max"] as? NSNumber)?.doubleValue,
                         step: (p["step"] as? NSNumber)?.doubleValue ?? 1,
                         options: opts,
                         unit: p["unit"] as? String ?? "")
        }
    }
}

/// A line in the live event log.
struct HubEvent: Identifiable {
    enum Kind { case sent, reply, button, status, note, error }
    let id = UUID()
    let time: Date
    let kind: Kind
    let text: String
    var detail: String? = nil
}
