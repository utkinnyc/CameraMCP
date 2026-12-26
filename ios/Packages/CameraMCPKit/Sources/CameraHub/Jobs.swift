import DeviceContracts
import Foundation

/// Work that may outlast one MCP call (Claude Code gives a server about 60 s to start
/// answering, claude.ai about 240 s): an agent starts it, gets an id at once, and checks on it
/// with `job_status` or waits for its `job_finished` event.
@MainActor
public final class Jobs {
    public enum State: String { case running, done, failed }

    public struct Job {
        public let id: String
        public let label: String
        /// The caller that started it: only it (or an admin) sees it.
        public let owner: String
        public var state: State
        public var result: [String: Any]?
        public var error: String?
        public let started: Double
        public var finished: Double?

        public var json: [String: Any] {
            var j: [String: Any] = ["job": id, "what": label, "state": state.rawValue,
                                    "seconds": (((finished ?? Date().timeIntervalSince1970) - started) * 10).rounded() / 10]
            if let result { j["result"] = result }
            if let error { j["error"] = error }
            return j
        }
    }

    public static let keep = 20
    public private(set) var jobs: [Job] = []
    private var seq = 0
    /// Told when a job ends (the hub turns it into a `job_finished` event).
    var onFinish: ((Job) -> Void)?

    public init() {}

    /// Start `work` now; answers its id.
    public func start(_ label: String, owner: String, _ work: @escaping @MainActor () async throws -> [String: Any]) -> String {
        seq += 1
        let id = "job\(seq)"
        jobs.append(Job(id: id, label: label, owner: owner, state: .running, started: Date().timeIntervalSince1970))
        if jobs.count > Self.keep, let old = jobs.firstIndex(where: { $0.state != .running }) { jobs.remove(at: old) }
        Task { @MainActor [weak self] in
            do {
                let result = try await work()
                self?.finish(id, .done, result: result, error: nil)
            } catch {
                self?.finish(id, .failed, result: nil, error: error.localizedDescription)
            }
        }
        return id
    }

    private func finish(_ id: String, _ state: State, result: [String: Any]?, error: String?) {
        guard let i = jobs.firstIndex(where: { $0.id == id }) else { return }
        jobs[i].state = state
        jobs[i].result = result
        jobs[i].error = error
        jobs[i].finished = Date().timeIntervalSince1970
        onFinish?(jobs[i])
    }

    public func job(_ id: String) -> Job? { jobs.first { $0.id == id } }

    /// The jobs `caller` may see: its own, or all for an admin.
    public func visible(to caller: String, admin: Bool) -> [Job] { jobs.filter { admin || $0.owner == caller } }

    /// The job, after waiting up to `wait` seconds for it to finish.
    public func status(_ id: String, wait: Double, caller: String, admin: Bool) async throws -> Job {
        let end = Date().addingTimeInterval(max(0, wait))
        while true {
            let mine = visible(to: caller, admin: admin)
            guard let j = mine.first(where: { $0.id == id }) else {
                throw HubError("No job \"\(id)\". Your jobs: \(mine.map(\.id).joined(separator: ", ")).")
            }
            if j.state != .running || Date() >= end || Task.isCancelled { return j }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }
}
