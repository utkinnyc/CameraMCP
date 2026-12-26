import Foundation

/// A diagnostic log of the watch's link to the phone, in Debug builds only: timestamped lines in
/// Library/Caches/watchlog.txt, read from the Mac with
///
///     xcrun devicectl device copy from --device <watch> --domain-type appDataContainer \
///         --domain-identifier com.example.FlowLab.watchkitapp \
///         --source Library/Caches/watchlog.txt --destination watchlog.txt
///
/// Release builds log nothing.
enum WatchLog {
    #if DEBUG
    private static let queue = DispatchQueue(label: "watchlog")
    private static let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("watchlog.txt")
    private static let keep = 2000
    nonisolated(unsafe) private static var written = 0
    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()
    #endif

    static func note(_ text: @autoclosure () -> String) {
        #if DEBUG
        let line = "\(stamp.string(from: Date())) \(text())\n"
        queue.async {
            if let h = try? FileHandle(forWritingTo: url) {
                h.seekToEndOfFile()
                h.write(Data(line.utf8))
                try? h.close()
            } else {
                try? Data(line.utf8).write(to: url)
            }
            written += 1
            guard written % 200 == 0, let all = try? String(contentsOf: url, encoding: .utf8) else { return }
            let lines = all.split(separator: "\n", omittingEmptySubsequences: false)
            if lines.count > keep + 200 {
                try? (lines.suffix(keep).joined(separator: "\n")).write(to: url, atomically: true, encoding: .utf8)
            }
        }
        #endif
    }
}
