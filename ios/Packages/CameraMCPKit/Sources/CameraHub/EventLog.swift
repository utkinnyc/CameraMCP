import DeviceContracts
import Foundation

/// The newest device events, numbered, so an agent can ask "what happened since #41?" and wait
/// for the next one. A ring: the oldest fall off after `capacity`.
@MainActor
public final class EventLog {
    public struct Entry {
        public let seq: Int
        public let event: DeviceEvent

        public var json: [String: Any] {
            ["seq": seq, "device": event.device, "name": event.name, "details": event.details,
             "t": (event.t * 1000).rounded() / 1000]
        }
    }

    public static let capacity = 200
    public private(set) var entries: [Entry] = []
    private var nextSeq = 1

    public init() {}

    /// The newest event's number (0 before the first). Pass it back to wait for what comes after.
    public var cursor: Int { nextSeq - 1 }

    public func append(_ event: DeviceEvent) {
        entries.append(Entry(seq: nextSeq, event: event))
        nextSeq += 1
        if entries.count > Self.capacity { entries.removeFirst(entries.count - Self.capacity) }
    }

    /// Events after `cursor` that `include` accepts, oldest first.
    public func since(_ cursor: Int, where include: (DeviceEvent) -> Bool = { _ in true }) -> [Entry] {
        entries.filter { $0.seq > cursor && include($0.event) }
    }

    /// The events after `cursor` that `include` accepts, waiting up to `timeout` seconds for
    /// the first one. Empty if none came.
    public func wait(after cursor: Int, timeout: Double, where include: @escaping (DeviceEvent) -> Bool = { _ in true }) async -> [Entry] {
        let end = Date().addingTimeInterval(max(0, timeout))
        while true {
            let found = since(cursor, where: include)
            if !found.isEmpty || Date() >= end || Task.isCancelled { return found }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }
}
