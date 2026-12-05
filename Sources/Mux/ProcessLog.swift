import Foundation

/// 终端过程记录(dsh 的核心思想搬到 TFA 的现实):TFA 能**观察到的事实**按时间追加进
/// 每终端一个的 JSONL 文件(`~/.tfa/process-log/<tfa_id>.jsonl`)——命令开始/结束(文本、
/// 退出码、耗时,来自 OSC 133/7770 shell 集成)、attention、连接/断开。永不改写旧行,
/// 只追加;UI(历史查看器的「过程」页)是它的只读投影。
///
/// 刻意不记录的:终端原始输出(那是 scrollback/快照的事)、agent 的自述(那在看板时间线,
/// 来源不同不能混,dsh: report ≠ settlement)。
struct ProcessEvent: Codable, Identifiable, Equatable, Sendable {
    var at: Date
    var kind: String        // "command" | "attention" | "connected" | "closed"
    var text: String?       // command line / attention message
    var exit: Int?          // command exit code (when known)
    var seconds: Double?    // command duration

    var id: Double { at.timeIntervalSince1970 } // display identity (collisions harmless for UI)
}

enum ProcessLog {
    private static let ioQueue = DispatchQueue(label: "com.tfa.processlog.io", qos: .utility)
    private static let defaultDir: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".tfa/process-log", isDirectory: true)
    private static var overrideDir: URL?

    static var dir: URL {
        ioQueue.sync { overrideDir ?? defaultDir }
    }

    /// Point ProcessLog at an isolated temp directory in unit tests; pass `nil` to restore default.
    static func setDirectoryForTesting(_ url: URL?) {
        ioQueue.sync { overrideDir = url }
    }

    /// Drain all queued asynchronous appends/compactions (for deterministic testing).
    static func flushForTesting() {
        ioQueue.sync {}
    }

    /// Rewrite threshold: past this size the file is compacted to the newest `keepLines`.
    static let maxBytes = 512 * 1024
    static let keepLines = 1500

    private static func fileURL(_ stableID: String, in baseDir: URL) -> URL {
        // stableID is a UUID/tmux-id (filename-safe by construction); guard anyway.
        let safe = stableID.replacingOccurrences(of: "/", with: "_")
        return baseDir.appendingPathComponent("\(safe).jsonl")
    }

    // Accessed exclusively on `ioQueue`.
    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .secondsSince1970
        return e
    }()
    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .secondsSince1970
        return d
    }()

    /// Append one event asynchronously on `ioQueue` (creates dir/file on first use) so `@MainActor`
    /// never blocks on `FileHandle` writes or 512KB compaction rewrites. Failures are silent by design.
    static func append(_ stableID: String, _ event: ProcessEvent) {
        guard !stableID.isEmpty else { return }
        ioQueue.async {
            guard var line = try? encoder.encode(event) else { return }
            line.append(0x0A)
            let fm = FileManager.default
            let baseDir = overrideDir ?? defaultDir
            let u = fileURL(stableID, in: baseDir)
            try? fm.createDirectory(at: baseDir, withIntermediateDirectories: true)
            if !fm.fileExists(atPath: u.path) { fm.createFile(atPath: u.path, contents: nil) }
            guard let h = try? FileHandle(forWritingTo: u) else { return }
            defer { try? h.close() }
            guard let endOffset = try? h.seekToEnd() else { return }
            try? h.write(contentsOf: line)
            // Compaction: append-only until the file is big, then keep the newest tail. Checked after
            // the write so the just-appended event is never lost.
            if Int(endOffset) + line.count > maxBytes {
                compact(u)
            }
        }
    }

    /// All events for a terminal, oldest → newest. Synchronized through `ioQueue` so callers always
    /// observe every previously queued `append` without races. Bad lines are skipped.
    static func load(_ stableID: String) -> [ProcessEvent] {
        guard !stableID.isEmpty else { return [] }
        return ioQueue.sync {
            let u = fileURL(stableID, in: overrideDir ?? defaultDir)
            guard let data = try? Data(contentsOf: u) else { return [] }
            return data.split(separator: 0x0A).compactMap { try? decoder.decode(ProcessEvent.self, from: $0) }
        }
    }

    private static func compact(_ u: URL) {
        guard let data = try? Data(contentsOf: u) else { return }
        let lines = data.split(separator: 0x0A)
        guard lines.count > keepLines else { return }
        var out = Data()
        for l in lines.suffix(keepLines) { out.append(l); out.append(0x0A) }
        try? out.write(to: u, options: .atomic)
    }
}
