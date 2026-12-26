import Foundation

// The small HTTP types the hub's endpoints speak. The listener that parses and writes them
// lives in the app (Network.framework); the hub only answers requests.

public struct HTTPRequest {
    public var method: String
    public var path: String
    public var query: [String: String]
    public var headers: [String: String]   // lower-cased names
    public var body: Data

    public init(method: String, path: String, query: [String: String], headers: [String: String], body: Data) {
        self.method = method; self.path = path; self.query = query; self.headers = headers; self.body = body
    }
}

/// A connection a long response writes to (the live view).
@MainActor
public protocol HTTPStreamSink: AnyObject {
    var isClosed: Bool { get }
    /// Write and wait until the bytes have left. False if the connection died.
    func writeAwait(_ data: Data) async -> Bool
}

public struct HTTPResponse {
    public var status: Int
    public var headers: [String: String] = [:]
    public var body = Data()
    /// For a response that keeps going (the live view): called after the headers are sent, and
    /// the connection closes when it returns.
    public var stream: ((any HTTPStreamSink) async -> Void)?

    public init(status: Int, headers: [String: String] = [:], body: Data = Data(),
                stream: ((any HTTPStreamSink) async -> Void)? = nil) {
        self.status = status; self.headers = headers; self.body = body; self.stream = stream
    }

    public static func text(_ status: Int, _ text: String) -> HTTPResponse {
        HTTPResponse(status: status, headers: ["Content-Type": "text/plain; charset=utf-8"], body: Data(text.utf8))
    }

    public static func json(_ object: Any, status: Int = 200, headers: [String: String] = [:]) -> HTTPResponse {
        var h = headers
        h["Content-Type"] = "application/json"
        h["Cache-Control"] = "no-store"
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
        return HTTPResponse(status: status, headers: h, body: data)
    }

    private static let reasons = [101: "Switching Protocols", 200: "OK", 201: "Created", 202: "Accepted", 204: "No Content",
                                  302: "Found", 400: "Bad Request", 401: "Unauthorized", 429: "Too Many Requests",
                                  403: "Forbidden", 404: "Not Found", 405: "Method Not Allowed", 413: "Payload Too Large", 503: "Service Unavailable",
                                  431: "Request Header Fields Too Large", 500: "Internal Server Error"]

    public func serialized(keepAlive: Bool) -> Data {
        var head = "HTTP/1.1 \(status) \(Self.reasons[status] ?? "OK")\r\n"
        var h = headers
        if stream != nil {
            h["Connection"] = "close"
        } else if status != 101 {
            h["Content-Length"] = String(body.count)
            h["Connection"] = keepAlive ? "keep-alive" : "close"
        }
        for (k, v) in h { head += "\(k): \(v)\r\n" }
        head += "\r\n"
        return Data(head.utf8) + body
    }
}
