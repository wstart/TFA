import Foundation
import SuperagentCore

// 看门狗研判用的模型调用（工作清单第 4 期）。两种后端共用一个协议，按设置选：`cli` = 本机的 `claude -p`（走用户的订阅），
// `api` = Anthropic Messages API（key 在钥匙串）。都在后台跑，不碰主线程；测试注入假后端。

/// 一问一答：system + user → 模型的文字回复（支持 `complete` 一次性返回与 `stream` 实时增量回调）。实现自己负责线程和超时。
protocol ModelBackend: Sendable {
    func complete(system: String, user: String) async throws -> String
    func stream(system: String, user: String, onDelta: @escaping @Sendable (String) -> Void) async throws -> String
}

extension ModelBackend {
    func stream(system: String, user: String, onDelta: @escaping @Sendable (String) -> Void) async throws -> String {
        let full = try await complete(system: system, user: user)
        if !full.isEmpty { onDelta(full) }
        return full
    }
}

struct ModelBackendError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

enum ModelBackends {
    /// 按设置选后端（API 的 key 走内存缓存读取，首次读钥匙串后 O(1) 命中；没有 key 调用时才报错，面板上另有提示）。
    static func make(_ s: Settings) -> ModelBackend {
        switch s.modelBackend {
        case .cli: return ClaudeCLIBackend(model: s.modelName)
        case .agy: return AgyCLIBackend(model: s.modelName)
        case .api: return AnthropicAPIBackend(model: s.modelName, apiKey: ModelAPIKeyStore.cachedLoad())
        case .axisModel: return AxisModelBackend(model: s.modelName)
        }
    }
}

/// 线程安全的可执行文件路径 60s TTL 缓存，避免 `@MainActor` 每次输入都在磁盘上扫描整条 `$PATH`。
final class CLILocatorCache: @unchecked Sendable {
    static let defaultTTL: TimeInterval = 60

    private let lock = NSLock()
    private let ttl: TimeInterval
    private var cachedPath: String?
    private var expiresAt: TimeInterval = -.infinity
    private var hasCachedValue = false
    private(set) var scanCount = 0

    init(ttl: TimeInterval = CLILocatorCache.defaultTTL) {
        self.ttl = ttl
    }

    func resolve(now: TimeInterval = ProcessInfo.processInfo.systemUptime, scanner: () -> String?) -> String? {
        lock.withLock {
            if hasCachedValue, now < expiresAt {
                return cachedPath
            }
            scanCount += 1
            let found = scanner()
            cachedPath = found
            expiresAt = now + ttl
            hasCachedValue = true
            return found
        }
    }

    func invalidate() {
        lock.withLock {
            hasCachedValue = false
            cachedPath = nil
            expiresAt = -.infinity
            scanCount = 0
        }
    }
}

extension ModelAPIKeyStore {
    private final class CacheState: @unchecked Sendable {
        let lock = NSLock()
        var populated = false
        var cachedValue: String?
        var rawLoader: @Sendable () -> String? = { ModelAPIKeyStore.load() }
        var rawSaver: @Sendable (String) -> Void = { ModelAPIKeyStore.save($0) }
        var rawDeleter: @Sendable () -> Void = { ModelAPIKeyStore.delete() }
    }

    private static let cacheState = CacheState()

    /// 线程安全内存缓存读取：首次访问后 O(1) 返回内存值（含未配置 key 的负缓存），不在 `@MainActor` 重复阻塞等待 `securityd`。
    static func cachedLoad() -> String? {
        cacheState.lock.withLock {
            if cacheState.populated {
                return cacheState.cachedValue
            }
            let raw = cacheState.rawLoader()
            let normalized = (raw?.isEmpty == true) ? nil : raw
            cacheState.cachedValue = normalized
            cacheState.populated = true
            return normalized
        }
    }

    /// 写入钥匙串并立即刷新内存缓存。
    static func cachedSave(_ key: String) {
        cacheState.lock.withLock {
            cacheState.rawSaver(key)
            cacheState.cachedValue = key.isEmpty ? nil : key
            cacheState.populated = true
        }
    }

    /// 删除钥匙串条目并立即清空内存缓存。
    static func cachedDelete() {
        cacheState.lock.withLock {
            cacheState.rawDeleter()
            cacheState.cachedValue = nil
            cacheState.populated = true
        }
    }

    /// 手动失效内存缓存，使下一次 `cachedLoad()` 重新读取底层存储。
    static func invalidateCache() {
        cacheState.lock.withLock {
            cacheState.populated = false
            cacheState.cachedValue = nil
        }
    }

    /// 单测专用钩子：在不读写宿主机真实钥匙串的前提下验证内存缓存命中与 `save` / `delete` 即时失效行为。
    static func withTestBacking<T>(
        load: @escaping @Sendable () -> String?,
        save: @escaping @Sendable (String) -> Void,
        delete: @escaping @Sendable () -> Void,
        body: () throws -> T
    ) rethrows -> T {
        let prev = cacheState.lock.withLock { () -> (
            populated: Bool,
            cachedValue: String?,
            loader: @Sendable () -> String?,
            saver: @Sendable (String) -> Void,
            deleter: @Sendable () -> Void
        ) in
            let snapshot = (
                cacheState.populated,
                cacheState.cachedValue,
                cacheState.rawLoader,
                cacheState.rawSaver,
                cacheState.rawDeleter
            )
            cacheState.populated = false
            cacheState.cachedValue = nil
            cacheState.rawLoader = load
            cacheState.rawSaver = save
            cacheState.rawDeleter = delete
            return snapshot
        }
        defer {
            cacheState.lock.withLock {
                cacheState.populated = prev.populated
                cacheState.cachedValue = prev.cachedValue
                cacheState.rawLoader = prev.loader
                cacheState.rawSaver = prev.saver
                cacheState.rawDeleter = prev.deleter
            }
        }
        return try body()
    }
}

// MARK: - 本机 agy

/// `agy --disable-slash-commands --settings=... --output-format=json [-model=<m>] -p=<prompt>`：
/// 复用本机 Antigravity CLI 登录态完成无头研判，并用权限 deny 禁用写文件 / 命令 / MCP 等副作用工具。
struct AgyCLIBackend: ModelBackend {
    var model: String
    /// 可执行文件；nil = 在 PATH 和常见位置里找。
    var executable: String?
    var timeout: Double = 180
    var effort: String? = nil
    var agentName: String? = nil

    static let readOnlySettings = "{\"permissions\":{\"deny\":[\"write_file(*)\",\"command(*)\",\"mcp(*)\"]}}"

    static func mapStreamModel(_ trimmedModel: String) -> String {
        switch trimmedModel {
        case "claude-sonnet-5-5": return "claude-sonnet-5-5-low"
        case "claude-opus-5-5": return "claude-opus-5-5-low"
        default: return trimmedModel
        }
    }

    func complete(system: String, user: String) async throws -> String {
        guard let exe = executable ?? Self.locate() else {
            throw ModelBackendError("找不到 agy 命令：装好 Antigravity CLI（curl -fsSL https://antigravity.google/cli/install.sh | bash），或在设置里切换模型调用方式")
        }
        let prompt = system.isEmpty ? user : "\(system)\n\n---\n\n\(user)"
        var args = ["--disable-slash-commands", "--settings=\(Self.readOnlySettings)", "--output-format=json"]
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedModel.isEmpty, trimmedModel != Settings.defaultModel {
            args.append("--model=\(trimmedModel)")
        }
        args.append("-p=\(prompt)")
        let r = try await Self.run(exe, args, timeout: timeout)
        if r.status != 0 {
            let err = (r.err.isEmpty ? r.out : r.err).trimmingCharacters(in: .whitespacesAndNewlines)
            throw ModelBackendError("agy 退出码 \(r.status)：\(String(err.prefix(300)))")
        }
        return try Self.parseOutput(r.out)
    }

    func stream(system: String, user: String, onDelta: @escaping @Sendable (String) -> Void) async throws -> String {
        try Task.checkCancellation()
        guard let exe = executable ?? Self.locate() else {
            throw ModelBackendError("找不到 agy 命令：装好 Antigravity CLI（curl -fsSL https://antigravity.google/cli/install.sh | bash），或在设置里切换模型调用方式")
        }
        let prompt = system.isEmpty ? user : "\(system)\n\n---\n\n\(user)"
        var args = ["--disable-slash-commands", "--settings=\(Self.readOnlySettings)", "--output-format=stream-json"]
        if let agentName = agentName?.trimmingCharacters(in: .whitespacesAndNewlines), !agentName.isEmpty {
            args.append("--agent=\(agentName)")
        }
        if let effort = effort?.trimmingCharacters(in: .whitespacesAndNewlines), !effort.isEmpty {
            args.append("--effort=\(effort)")
        }
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let mapped = Self.mapStreamModel(trimmedModel)
        if !trimmedModel.isEmpty, trimmedModel != Settings.defaultModel {
            args.append("--model=\(mapped)")
        }
        args.append("-p=\(prompt)")

        let accumulator = AgyStreamAccumulator(onDelta: onDelta)
        let r = try await ClaudeCLIBackend.runStreaming(exe, args, timeout: timeout, label: "agy") { line in
            accumulator.consume(line: line)
        }
        if let err = accumulator.error {
            throw err
        }
        if r.status != 0 {
            let errText = (r.err.isEmpty ? accumulator.rawTail : r.err).trimmingCharacters(in: .whitespacesAndNewlines)
            throw ModelBackendError("agy 退出码 \(r.status)：\(String(errText.prefix(300)))")
        }
        let finalText = accumulator.finalText
        guard !finalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ModelBackendError("agy 没有返回内容")
        }
        return finalText
    }

    static func parseOutput(_ out: String) throws -> String {
        let trimmed = out.trimmingCharacters(in: .whitespacesAndNewlines)
        if let obj = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)), let dict = obj as? [String: Any] {
            return try extractResult(dict)
        }
        // 若 stdout 前面夹了非致命 warning 行，尝试取最后一行 JSON 对象解析。
        if let lastBraceLine = trimmed.split(separator: "\n").last(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("{") }),
           let obj = try? JSONSerialization.jsonObject(with: Data(lastBraceLine.utf8)),
           let dict = obj as? [String: Any] {
            return try extractResult(dict)
        }
        return trimmed
    }

    private static func extractResult(_ d: [String: Any]) throws -> String {
        let status = (d["status"] as? String) ?? ""
        let isError = (d["is_error"] as? Bool == true) || (!status.isEmpty && status.uppercased() != "SUCCESS")
        let text = (d["response"] as? String) ?? (d["result"] as? String) ?? ""
        if isError {
            let errText = (d["error"] as? String) ?? text
            throw ModelBackendError("agy 报错：\(errText.isEmpty ? (status.isEmpty ? "未知" : status) : String(errText.prefix(300)))")
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ModelBackendError("agy 没有返回内容（\(status.isEmpty ? "?" : status)）")
        }
        return text
    }

    private static let locatorCache = CLILocatorCache(ttl: 60)

    static func locate() -> String? {
        locate(at: ProcessInfo.processInfo.systemUptime)
    }

    static func locate(at now: TimeInterval, scanner: (() -> String?)? = nil) -> String? {
        locatorCache.resolve(now: now) {
            if let scanner { return scanner() }
            return AgentPlatform.antigravity.executablePath
        }
    }

    static func invalidateLocateCache() {
        locatorCache.invalidate()
    }

    static func run(_ exe: String, _ args: [String], timeout: Double) async throws -> (status: Int32, out: String, err: String) {
        try await ClaudeCLIBackend.run(exe, args, timeout: timeout, label: "agy")
    }

    static func terminateAll() { ClaudeCLIBackend.terminateAll() }
}

private final class AgyStreamAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private let onDelta: @Sendable (String) -> Void
    private var accumulated = ""
    private var resultResponse = ""
    private var sawDelta = false
    private var recordedError: ModelBackendError?
    private var lastNonEmptyLine = ""

    init(onDelta: @escaping @Sendable (String) -> Void) {
        self.onDelta = onDelta
    }

    func consume(line: String) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lock.withLock { lastNonEmptyLine = trimmed }
        guard trimmed.hasPrefix("{"),
              let obj = (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) as? [String: Any] else {
            return
        }
        let event = obj["event"] as? String
        if event == "step_update",
           let step = obj["step_update"] as? [String: Any],
           step["step_type"] as? String == "agent_response",
           let delta = step["text_delta"] as? String,
           !delta.isEmpty {
            lock.withLock {
                sawDelta = true
                accumulated += delta
            }
            onDelta(delta)
            return
        }

        if event == "result" || (event == nil && (obj["status"] != nil || obj["response"] != nil || obj["is_error"] != nil)) {
            let res = (obj["result"] as? [String: Any]) ?? obj
            let status = (res["status"] as? String) ?? (obj["status"] as? String) ?? ""
            let isError = (res["is_error"] as? Bool == true)
                || (obj["is_error"] as? Bool == true)
                || (!status.isEmpty && status.uppercased() != "SUCCESS")
            let response = (res["response"] as? String) ?? (res["result"] as? String) ?? ""
            if isError {
                let errText = (res["error"] as? String) ?? (obj["error"] as? String) ?? response
                let msg = errText.isEmpty ? (status.isEmpty ? "未知" : status) : String(errText.prefix(300))
                lock.withLock {
                    if recordedError == nil {
                        recordedError = ModelBackendError("agy 报错：\(msg)")
                    }
                }
                return
            }
            let fallbackDelta: String? = lock.withLock {
                resultResponse = response
                if !sawDelta, !response.isEmpty {
                    sawDelta = true
                    accumulated = response
                    return response
                }
                return nil
            }
            if let fallbackDelta {
                onDelta(fallbackDelta)
            }
            return
        }

        if event == "error" {
            let errText = (obj["error"] as? String)
                ?? ((obj["error"] as? [String: Any])?["message"] as? String)
                ?? trimmed
            lock.withLock {
                if recordedError == nil {
                    recordedError = ModelBackendError("agy 报错：\(String(errText.prefix(300)))")
                }
            }
        }
    }

    var error: ModelBackendError? { lock.withLock { recordedError } }
    var rawTail: String { lock.withLock { lastNonEmptyLine } }
    var finalText: String {
        lock.withLock { accumulated.isEmpty ? resultResponse : accumulated }
    }
}

// MARK: - 本机 claude

/// `claude -p --output-format json --model <m> --system-prompt <s> --tools "" <user>`：不开工具、不存会话；
/// 解析 JSON 结果里的 `result`。走用户自己的 Claude Code 登录（订阅或它配置的 key）。
struct ClaudeCLIBackend: ModelBackend {
    var model: String
    /// 可执行文件；nil = 在 PATH 和常见位置里找。
    var executable: String?
    var timeout: Double = 180

    func complete(system: String, user: String) async throws -> String {
        guard let exe = executable ?? Self.locate() else {
            throw ModelBackendError("找不到 claude 命令：装好 Claude Code，或在设置里把模型调用方式改成 Anthropic API")
        }
        let args = ["-p", "--output-format", "json", "--model", model, "--system-prompt", system,
                    "--tools", "", "--no-session-persistence", user]
        let r = try await Self.run(exe, args, timeout: timeout)
        if r.status != 0 {
            let err = (r.err.isEmpty ? r.out : r.err).trimmingCharacters(in: .whitespacesAndNewlines)
            throw ModelBackendError("claude 退出码 \(r.status)：\(String(err.prefix(300)))")
        }
        return try Self.parseOutput(r.out)
    }

    func stream(system: String, user: String, onDelta: @escaping @Sendable (String) -> Void) async throws -> String {
        try Task.checkCancellation()
        guard let exe = executable ?? Self.locate() else {
            throw ModelBackendError("找不到 claude 命令：装好 Claude Code，或在设置里把模型调用方式改成 Anthropic API")
        }
        let args = [
            "-p", "--output-format", "stream-json", "--verbose", "--include-partial-messages",
            "--model", model, "--system-prompt", system, "--tools", "", "--no-session-persistence", user,
        ]
        let accumulator = ClaudeStreamAccumulator(onDelta: onDelta)
        let r = try await Self.runStreaming(exe, args, timeout: timeout, label: "claude") { line in
            accumulator.consume(line: line)
        }
        if let err = accumulator.error {
            throw err
        }
        if r.status != 0 {
            let errText = (r.err.isEmpty ? accumulator.rawTail : r.err).trimmingCharacters(in: .whitespacesAndNewlines)
            throw ModelBackendError("claude 退出码 \(r.status)：\(String(errText.prefix(300)))")
        }
        let finalText = accumulator.finalText
        guard !finalText.isEmpty else {
            throw ModelBackendError("claude 没有返回内容（\(accumulator.lastSubtype ?? "?")）")
        }
        return finalText
    }

    /// `--output-format json` 的输出是一个对象（`result` 是回复，`is_error` 为真时 `result` 是错误）；老版本或别的格式就原样返回。
    static func parseOutput(_ out: String) throws -> String {
        let trimmed = out.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let obj = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)) else { return trimmed }
        if let dict = obj as? [String: Any] { return try result(dict) }
        if let list = obj as? [[String: Any]], let last = list.last(where: { $0["type"] as? String == "result" }) ?? list.last {
            return try result(last)
        }
        return trimmed
    }

    private static func result(_ d: [String: Any]) throws -> String {
        let text = d["result"] as? String ?? ""
        if d["is_error"] as? Bool == true {
            throw ModelBackendError("claude 报错：\(text.isEmpty ? (d["subtype"] as? String ?? "未知") : String(text.prefix(300)))")
        }
        guard !text.isEmpty else { throw ModelBackendError("claude 没有返回内容（\(d["subtype"] as? String ?? "?")）") }
        return text
    }

    private static let locatorCache = CLILocatorCache(ttl: 60)

    /// PATH 上的 claude 优先（用户自己的），再看常见安装位置（App 从 Finder 启动时 PATH 很短）；结果按 60s TTL 缓存。
    static func locate() -> String? {
        locate(at: ProcessInfo.processInfo.systemUptime)
    }

    static func locate(at now: TimeInterval, scanner: (() -> String?)? = nil) -> String? {
        locatorCache.resolve(now: now) {
            if let scanner { return scanner() }
            return scanExecutablePath()
        }
    }

    static func invalidateLocateCache() {
        locatorCache.invalidate()
    }

    private static func scanExecutablePath() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var candidates = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map { "\($0)/claude" }
        candidates += [home + "/.local/bin/claude", home + "/.claude/local/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// 清理传给子进程的环境变量：剥离 TFA_*、CLAUDECODE 与 ANTIGRAVITY_*。
    static func sanitizedEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        for k in env.keys where k.hasPrefix("TFA_") || k == "CLAUDECODE" || k.hasPrefix("ANTIGRAVITY_") {
            env[k] = nil
        }
        return env
    }

    /// 跑一个子进程到结束（超时就结束它），在后台队列上等。环境里去掉 TFA_*、CLAUDECODE 与 ANTIGRAVITY_*：别让子进程以为自己是某张工单或外层 Agent 会话的子执行者。
    static func run(_ exe: String, _ args: [String], timeout: Double, label: String = "claude") async throws -> (status: Int32, out: String, err: String) {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .utility).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: exe)
                p.arguments = args
                p.environment = sanitizedEnvironment()
                let out = Pipe(), err = Pipe()
                p.standardOutput = out
                p.standardError = err
                p.standardInput = FileHandle.nullDevice
                do { try p.run() } catch { return cont.resume(throwing: ModelBackendError("启动 \(exe) 失败：\(error)")) }
                running.add(p)
                let timedOut = Flag()
                let timer = DispatchWorkItem { if p.isRunning { timedOut.set(); p.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
                // 两个管道分开读：stderr 积满 64K 时 claude 会卡在写上，这边就永远读不完 stdout。
                let errBox = Box()
                let group = DispatchGroup()
                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    errBox.data = err.fileHandleForReading.readDataToEndOfFile()
                    group.leave()
                }
                let outData = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                group.wait()
                timer.cancel()
                running.remove(p)
                if timedOut.isSet { return cont.resume(throwing: ModelBackendError("\(label) 超过 \(Int(timeout)) 秒没有回复，已结束它")) }
                cont.resume(returning: (p.terminationStatus, String(decoding: outData, as: UTF8.self), String(decoding: errBox.data, as: UTF8.self)))
            }
        }
    }

    /// 实时按 `\n` 流式读取子进程 stdout，并支持 `withTaskCancellationHandler` 即时终止子进程。
    static func runStreaming(
        _ exe: String,
        _ args: [String],
        timeout: Double,
        label: String = "claude",
        onLine: @escaping @Sendable (String) -> Void
    ) async throws -> (status: Int32, err: String) {
        let controller = StreamProcessController(
            exe: exe,
            args: args,
            timeout: timeout,
            label: label,
            running: running,
            onLine: onLine
        )
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                controller.start(continuation: cont)
            }
        } onCancel: {
            controller.cancel()
        }
    }

    /// 结束所有还在跑的 claude / agy 子进程及常驻流式守护进程：App 退出 / 停循环时调（AGENTS.md：子进程要在正常退出和信号退出时回收，不留孤儿）。
    /// 被结束的那次研判报「退出码 15」，看门狗只记时间线。
    static func terminateAll() {
        running.terminateAll()
        WarmAgyStreamDaemon.shared.shutdown()
    }

    private static let running = Running()

    /// 正在跑的子进程名单（后台队列上增删，退出路径上读）。
    final class Running: @unchecked Sendable {
        private let lock = NSLock()
        private var procs: [Process] = []
        func add(_ p: Process) { lock.withLock { procs.append(p) } }
        func remove(_ p: Process) { lock.withLock { procs.removeAll { $0 === p } } }
        func terminateAll() {
            let list = lock.withLock { procs }
            for p in list where p.isRunning { p.terminate() }
        }
    }

    private final class Box: @unchecked Sendable { var data = Data() }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.withLock { value = true } }
        var isSet: Bool { lock.withLock { value } }
    }
}

private final class ClaudeStreamAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private let onDelta: @Sendable (String) -> Void
    private var accumulated = ""
    private var resultText = ""
    private var sawDelta = false
    private var recordedError: ModelBackendError?
    private var subtype: String?
    private var lastNonEmptyLine = ""

    init(onDelta: @escaping @Sendable (String) -> Void) {
        self.onDelta = onDelta
    }

    func consume(line: String) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lock.withLock { lastNonEmptyLine = trimmed }
        guard trimmed.hasPrefix("{"),
              let obj = (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) as? [String: Any],
              let type = obj["type"] as? String else {
            return
        }

        if type == "stream_event", let event = obj["event"] as? [String: Any] {
            let eventType = event["type"] as? String
            if eventType == "content_block_start",
               let block = event["content_block"] as? [String: Any],
               block["type"] as? String == "text",
               let text = block["text"] as? String,
               !text.isEmpty {
                lock.withLock {
                    sawDelta = true
                    accumulated += text
                }
                onDelta(text)
            } else if eventType == "content_block_delta",
                      let delta = event["delta"] as? [String: Any],
                      delta["type"] as? String == "text_delta",
                      let text = delta["text"] as? String,
                      !text.isEmpty {
                lock.withLock {
                    sawDelta = true
                    accumulated += text
                }
                onDelta(text)
            }
            return
        }

        if type == "result" {
            let text = obj["result"] as? String ?? ""
            let sub = obj["subtype"] as? String
            if obj["is_error"] as? Bool == true {
                let msg = text.isEmpty ? (sub ?? "未知") : String(text.prefix(300))
                lock.withLock {
                    subtype = sub
                    if recordedError == nil {
                        recordedError = ModelBackendError("claude 报错：\(msg)")
                    }
                }
                return
            }
            let fallbackDelta: String? = lock.withLock {
                subtype = sub
                resultText = text
                if !sawDelta, !text.isEmpty {
                    sawDelta = true
                    accumulated = text
                    return text
                }
                return nil
            }
            if let fallbackDelta {
                onDelta(fallbackDelta)
            }
        }
    }

    var error: ModelBackendError? { lock.withLock { recordedError } }
    var lastSubtype: String? { lock.withLock { subtype } }
    var rawTail: String { lock.withLock { lastNonEmptyLine } }
    var finalText: String {
        lock.withLock { accumulated.isEmpty ? resultText : accumulated }
    }
}

/// 驱动 `Pipe + readabilityHandler` 实时切分 UTF-8 `\n` 行，并在取消或超时时立即 `terminate()` 子进程。
private final class StreamProcessController: @unchecked Sendable {
    private let exe: String
    private let args: [String]
    private let timeout: Double
    private let label: String
    private let running: ClaudeCLIBackend.Running
    private let onLine: @Sendable (String) -> Void

    private let lock = NSLock()
    private var continuation: CheckedContinuation<(status: Int32, err: String), Error>?
    private var earlyFailure: Error?
    private var finished = false
    private var cancelled = false
    private var process: Process?
    private var outReadHandle: FileHandle?
    private var timeoutItem: DispatchWorkItem?
    private var lineBuffer = Data()
    private let outGroup = DispatchGroup()
    private var outGroupEntered = false
    private var outGroupLeft = false

    init(
        exe: String,
        args: [String],
        timeout: Double,
        label: String,
        running: ClaudeCLIBackend.Running,
        onLine: @escaping @Sendable (String) -> Void
    ) {
        self.exe = exe
        self.args = args
        self.timeout = timeout
        self.label = label
        self.running = running
        self.onLine = onLine
    }

    func start(continuation cont: CheckedContinuation<(status: Int32, err: String), Error>) {
        let preCancelled: Error? = lock.withLock {
            if let earlyFailure {
                return earlyFailure
            }
            if cancelled {
                return CancellationError()
            }
            self.continuation = cont
            return nil
        }
        if let preCancelled {
            cont.resume(throwing: preCancelled)
            return
        }

        DispatchQueue.global(qos: .userInitiated).async {
            if self.isCancelled { return }

            let p = Process()
            p.executableURL = URL(fileURLWithPath: self.exe)
            p.arguments = self.args
            p.environment = ClaudeCLIBackend.sanitizedEnvironment()
            let outPipe = Pipe()
            let errPipe = Pipe()
            p.standardOutput = outPipe
            p.standardError = errPipe
            p.standardInput = FileHandle.nullDevice

            do {
                try p.run()
            } catch {
                self.finish(with: .failure(ModelBackendError("启动 \(self.exe) 失败：\(error)")))
                return
            }

            let outHandle = outPipe.fileHandleForReading
            let registered = self.lock.withLock { () -> Bool in
                if self.cancelled || self.finished {
                    return false
                }
                self.process = p
                self.outReadHandle = outHandle
                self.outGroup.enter()
                self.outGroupEntered = true
                return true
            }

            guard registered else {
                if p.isRunning { p.terminate() }
                p.waitUntilExit()
                return
            }

            self.running.add(p)

            let timer = DispatchWorkItem {
                self.handleTimeout()
            }
            self.lock.withLock {
                if !self.finished {
                    self.timeoutItem = timer
                }
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + self.timeout, execute: timer)

            // stderr 独立排空，避免子进程阻塞在 64KB 管道缓冲上。
            let errGroup = DispatchGroup()
            errGroup.enter()
            let errDataBox = ErrBufferBox()
            let errHandle = errPipe.fileHandleForReading
            DispatchQueue.global(qos: .utility).async {
                errDataBox.data = errHandle.readDataToEndOfFile()
                errGroup.leave()
            }

            outHandle.readabilityHandler = { handle in
                let chunk = handle.availableData
                if chunk.isEmpty {
                    handle.readabilityHandler = nil
                    self.flushRemainingAndCloseOut()
                    return
                }
                self.appendStdoutChunk(chunk)
            }

            p.waitUntilExit()
            self.outGroup.wait()
            errGroup.wait()
            timer.cancel()
            self.running.remove(p)

            let errString = String(decoding: errDataBox.data, as: UTF8.self)
            self.finish(with: .success((status: p.terminationStatus, err: errString)))
        }
    }

    func cancel() {
        abort(with: CancellationError(), markCancelled: true)
    }

    private func handleTimeout() {
        abort(
            with: ModelBackendError("\(label) 超过 \(Int(timeout)) 秒没有回复，已结束它"),
            markCancelled: false
        )
    }

    private var isCancelled: Bool {
        lock.withLock { cancelled || finished }
    }

    private func appendStdoutChunk(_ chunk: Data) {
        let lines: [String] = lock.withLock {
            if cancelled || finished { return [] }
            lineBuffer.append(chunk)
            var extracted: [String] = []
            while let nl = lineBuffer.firstIndex(of: 0x0A) {
                let lineData = lineBuffer.subdata(in: 0..<nl)
                lineBuffer.removeSubrange(0...nl)
                var text = String(decoding: lineData, as: UTF8.self)
                if text.hasSuffix("\r") { text.removeLast() }
                extracted.append(text)
            }
            return extracted
        }
        for line in lines {
            onLine(line)
        }
    }

    private func flushRemainingAndCloseOut() {
        let trailing: String? = lock.withLock {
            var rem: String?
            if !cancelled, !finished, !lineBuffer.isEmpty {
                var text = String(decoding: lineBuffer, as: UTF8.self)
                if text.hasSuffix("\r") { text.removeLast() }
                rem = text
            }
            lineBuffer.removeAll()
            return rem
        }
        if let trailing, !trailing.isEmpty {
            onLine(trailing)
        }
        leaveOutGroupIfNeeded()
    }

    private func leaveOutGroupIfNeeded() {
        let shouldLeave = lock.withLock { () -> Bool in
            guard outGroupEntered, !outGroupLeft else { return false }
            outGroupLeft = true
            return true
        }
        if shouldLeave {
            outGroup.leave()
        }
    }

    private func abort(with error: Error, markCancelled: Bool) {
        let state = lock.withLock { () -> (CheckedContinuation<(status: Int32, err: String), Error>?, Process?, FileHandle?, DispatchWorkItem?) in
            if markCancelled { cancelled = true }
            guard !finished else { return (nil, nil, nil, nil) }
            finished = true
            earlyFailure = error
            let c = continuation
            continuation = nil
            let p = process
            let h = outReadHandle
            outReadHandle = nil
            let t = timeoutItem
            timeoutItem = nil
            return (c, p, h, t)
        }
        state.3?.cancel()
        state.2?.readabilityHandler = nil
        leaveOutGroupIfNeeded()
        if let p = state.1 {
            if p.isRunning { p.terminate() }
            running.remove(p)
        }
        state.0?.resume(throwing: error)
    }

    private func finish(with result: Result<(status: Int32, err: String), Error>) {
        let state = lock.withLock { () -> (CheckedContinuation<(status: Int32, err: String), Error>?, DispatchWorkItem?) in
            guard !finished else { return (nil, nil) }
            finished = true
            if case .failure(let err) = result {
                earlyFailure = err
            }
            let c = continuation
            continuation = nil
            let t = timeoutItem
            timeoutItem = nil
            return (c, t)
        }
        state.1?.cancel()
        state.0?.resume(with: result)
    }

    private final class ErrBufferBox: @unchecked Sendable {
        var data = Data()
    }
}

// MARK: - Anthropic API

/// `POST /v1/messages`（anthropic-version 2026-10-21）：system + 一条 user 消息，取回复里的文本块。
/// 不带 thinking / effort 参数：按模型默认，兼容用户填的任何模型名。
struct AnthropicAPIBackend: ModelBackend {
    var model: String
    var apiKey: String?
    var endpoint = URL(string: "https://api.anthropic.com/v1/messages")!
    var session: URLSession = .shared
    var timeout: Double = 120
    var maxTokens = 1024

    func complete(system: String, user: String) async throws -> String {
        guard let apiKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !apiKey.isEmpty else {
            throw ModelBackendError("没有 Anthropic API key：在设置里填入并保存到钥匙串，或把模型调用方式改回本机 claude")
        }
        var req = URLRequest(url: endpoint, timeoutInterval: timeout)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
        let body: [String: Any] = ["model": model, "max_tokens": maxTokens, "system": system,
                                   "messages": [["role": "user", "content": user]]]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await session.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard (200..<300).contains(status) else {
            let message = (obj?["error"] as? [String: Any])?["message"] as? String ?? String(decoding: data.prefix(300), as: UTF8.self)
            throw ModelBackendError("Anthropic API \(status)：\(message)")
        }
        guard let obj else { throw ModelBackendError("Anthropic API 返回的不是 JSON") }
        if obj["stop_reason"] as? String == "refusal" { throw ModelBackendError("模型拒绝了这次研判（refusal）") }
        let text = ((obj["content"] as? [[String: Any]]) ?? [])
            .compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined()
        guard !text.isEmpty else { throw ModelBackendError("Anthropic API 没有返回文本（stop_reason \(obj["stop_reason"] as? String ?? "?")）") }
        return text
    }

    func stream(system: String, user: String, onDelta: @escaping @Sendable (String) -> Void) async throws -> String {
        try Task.checkCancellation()
        guard let apiKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !apiKey.isEmpty else {
            throw ModelBackendError("没有 Anthropic API key：在设置里填入并保存到钥匙串，或把模型调用方式改回本机 claude")
        }
        var req = URLRequest(url: endpoint, timeoutInterval: timeout)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
        let body: [String: Any] = [
            "model": model,
            "max_tokens": maxTokens,
            "system": system,
            "messages": [["role": "user", "content": user]],
            "stream": true,
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await session.bytes(for: req)
        } catch is CancellationError {
            throw CancellationError()
        } catch let u as URLError where u.code == .cancelled || Task.isCancelled {
            throw CancellationError()
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw error
        }

        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            var errData = Data()
            do {
                for try await b in bytes {
                    errData.append(b)
                    if errData.count >= 4096 { break }
                }
            } catch {
                if Task.isCancelled { throw CancellationError() }
            }
            let obj = (try? JSONSerialization.jsonObject(with: errData)) as? [String: Any]
            let message = (obj?["error"] as? [String: Any])?["message"] as? String
                ?? String(decoding: errData.prefix(300), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw ModelBackendError("Anthropic API \(status)：\(message)")
        }

        var accumulated = ""
        var stopReason: String?
        do {
            for try await rawLine in bytes.lines {
                try Task.checkCancellation()
                let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty { continue }

                if trimmed.hasPrefix("data:") {
                    let payload = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
                    if payload.isEmpty || payload == "[DONE]" { continue }
                    guard let event = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any],
                          let type = event["type"] as? String else { continue }
                    switch type {
                    case "error":
                        let msg = (event["error"] as? [String: Any])?["message"] as? String ?? payload
                        throw ModelBackendError("Anthropic API 报错：\(msg)")
                    case "content_block_start":
                        if let block = event["content_block"] as? [String: Any],
                           block["type"] as? String == "text",
                           let chunk = block["text"] as? String,
                           !chunk.isEmpty {
                            accumulated += chunk
                            onDelta(chunk)
                        }
                    case "content_block_delta":
                        if let delta = event["delta"] as? [String: Any],
                           (delta["type"] as? String == nil || delta["type"] as? String == "text_delta"),
                           let chunk = delta["text"] as? String,
                           !chunk.isEmpty {
                            accumulated += chunk
                            onDelta(chunk)
                        }
                    case "message_delta":
                        if let delta = event["delta"] as? [String: Any],
                           let sr = delta["stop_reason"] as? String {
                            stopReason = sr
                            if sr == "refusal" {
                                throw ModelBackendError("模型拒绝了这次研判（refusal）")
                            }
                        }
                    default:
                        break
                    }
                } else if trimmed.hasPrefix("{"),
                          let obj = (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) as? [String: Any] {
                    if let errMsg = (obj["error"] as? [String: Any])?["message"] as? String {
                        throw ModelBackendError("Anthropic API 报错：\(errMsg)")
                    }
                    if obj["stop_reason"] as? String == "refusal" {
                        throw ModelBackendError("模型拒绝了这次研判（refusal）")
                    }
                    let chunk = ((obj["content"] as? [[String: Any]]) ?? [])
                        .compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined()
                    if !chunk.isEmpty {
                        accumulated += chunk
                        onDelta(chunk)
                    }
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let u as URLError where u.code == .cancelled || Task.isCancelled {
            throw CancellationError()
        } catch let e as ModelBackendError {
            throw e
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw error
        }

        try Task.checkCancellation()
        guard !accumulated.isEmpty else {
            throw ModelBackendError("Anthropic API 没有返回文本（stop_reason \(stopReason ?? "?")）")
        }
        return accumulated
    }
}

// MARK: - 本机 axis-model

/// `POST /v1/messages`（默认 `http://127.0.0.1:1234`）：复用本机 axis-model 服务做看门狗研判。
/// 兼容 SSE 流式响应（`axis-model` 默认 `stream: true`）与普通 JSON 响应。
struct AxisModelBackend: ModelBackend {
    var model: String
    var baseURL: URL?
    var authToken: String?
    var session: URLSession = .shared
    var timeout: Double = 120
    var maxTokens = 1024

    private func makeMessagesRequest(system: String, user: String) throws -> (request: URLRequest, resolvedBase: URL) {
        let env = ProcessInfo.processInfo.environment
        let resolvedBase: URL = {
            if let baseURL { return baseURL }
            let raw = [env["AXIS_BASE_URL"], env["ANTHROPIC_BASE_URL"]]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty } ?? "http://127.0.0.1:1234"
            return URL(string: raw) ?? URL(string: "http://127.0.0.1:1234")!
        }()
        let token = authToken
            ?? [env["AXIS_AUTH_TOKEN"], env["ANTHROPIC_AUTH_TOKEN"]]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty }
            ?? "dummy"
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveModel: String = {
            if trimmedModel.isEmpty || trimmedModel == Settings.defaultModel {
                if let envModel = env["AXIS_MODEL"]?.trimmingCharacters(in: .whitespacesAndNewlines), !envModel.isEmpty {
                    return envModel
                }
                return "axis_model"
            }
            return trimmedModel
        }()

        let endpoint = resolvedBase.path.hasSuffix("/v1/messages")
            ? resolvedBase
            : resolvedBase.appendingPathComponent("v1/messages")
        var req = URLRequest(url: endpoint, timeoutInterval: timeout)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream, application/json", forHTTPHeaderField: "Accept")
        req.setValue(token, forHTTPHeaderField: "x-api-key")
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        let body: [String: Any] = [
            "model": effectiveModel,
            "max_tokens": maxTokens,
            "system": system,
            "messages": [["role": "user", "content": user]],
            "stream": true,
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        return (req, resolvedBase)
    }

    private static func mapConnectionError(_ error: Error, resolvedBase: URL) -> Error {
        if error is CancellationError || Task.isCancelled {
            return CancellationError()
        }
        if let u = error as? URLError {
            switch u.code {
            case .cancelled:
                return CancellationError()
            case .cannotConnectToHost, .cannotFindHost, .notConnectedToInternet,
                 .networkConnectionLost, .dnsLookupFailed, .timedOut:
                return ModelBackendError("无法连接 axis-model（\(resolvedBase.absoluteString)）— 请在「模型」面板启动服务并加载模型")
            default:
                return ModelBackendError("连接 axis-model 失败：\(u.localizedDescription)")
            }
        }
        return ModelBackendError("连接 axis-model 失败：\(error.localizedDescription)")
    }

    func complete(system: String, user: String) async throws -> String {
        let (req, resolvedBase) = try makeMessagesRequest(system: system, user: user)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: req)
        } catch {
            throw Self.mapConnectionError(error, resolvedBase: resolvedBase)
        }

        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let msg = (obj?["error"] as? [String: Any])?["message"] as? String
                ?? String(decoding: data.prefix(300), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw ModelBackendError("axis-model HTTP \(status)：\(msg)")
        }

        return try Self.parseResponse(data)
    }

    func stream(system: String, user: String, onDelta: @escaping @Sendable (String) -> Void) async throws -> String {
        try Task.checkCancellation()
        let (req, resolvedBase) = try makeMessagesRequest(system: system, user: user)

        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await session.bytes(for: req)
        } catch {
            throw Self.mapConnectionError(error, resolvedBase: resolvedBase)
        }

        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            var errData = Data()
            do {
                for try await b in bytes {
                    errData.append(b)
                    if errData.count >= 4096 { break }
                }
            } catch {
                if Task.isCancelled { throw CancellationError() }
            }
            let obj = (try? JSONSerialization.jsonObject(with: errData)) as? [String: Any]
            let msg = (obj?["error"] as? [String: Any])?["message"] as? String
                ?? String(decoding: errData.prefix(300), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw ModelBackendError("axis-model HTTP \(status)：\(msg)")
        }

        var accumulated = ""
        var sawEvent = false
        var nonSSELines: [String] = []

        do {
            for try await rawLine in bytes.lines {
                try Task.checkCancellation()
                let clean = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : rawLine
                let trimmed = clean.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty { continue }

                if clean.hasPrefix("data:") || trimmed.hasPrefix("data:") {
                    let source = clean.hasPrefix("data:") ? clean : trimmed
                    let payload = source.dropFirst(5).trimmingCharacters(in: .whitespaces)
                    if payload.isEmpty || payload == "[DONE]" {
                        if payload == "[DONE]" { sawEvent = true }
                        continue
                    }
                    guard let event = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any],
                          let type = event["type"] as? String else { continue }
                    sawEvent = true
                    switch type {
                    case "error":
                        let msg = (event["error"] as? [String: Any])?["message"] as? String ?? payload
                        throw ModelBackendError("axis-model 推理出错：\(msg)")
                    case "content_block_start":
                        if let block = event["content_block"] as? [String: Any],
                           block["type"] as? String == "text",
                           let chunk = block["text"] as? String,
                           !chunk.isEmpty {
                            accumulated += chunk
                            onDelta(chunk)
                        }
                    case "content_block_delta":
                        if let delta = event["delta"] as? [String: Any],
                           (delta["type"] as? String == nil || delta["type"] as? String == "text_delta"),
                           let chunk = delta["text"] as? String,
                           !chunk.isEmpty {
                            accumulated += chunk
                            onDelta(chunk)
                        }
                    default:
                        break
                    }
                } else if trimmed.hasPrefix("event:") || trimmed.hasPrefix(":") {
                    continue
                } else if trimmed.hasPrefix("{"),
                          let obj = (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) as? [String: Any] {
                    sawEvent = true
                    if let err = (obj["error"] as? [String: Any])?["message"] as? String {
                        throw ModelBackendError("axis-model 推理出错：\(err)")
                    }
                    let chunk = ((obj["content"] as? [[String: Any]]) ?? [])
                        .compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined()
                    guard !chunk.isEmpty else {
                        throw ModelBackendError("axis-model 没有返回文本")
                    }
                    accumulated += chunk
                    onDelta(chunk)
                } else {
                    nonSSELines.append(clean)
                }
            }
        } catch let e as ModelBackendError {
            throw e
        } catch {
            throw Self.mapConnectionError(error, resolvedBase: resolvedBase)
        }

        try Task.checkCancellation()

        if !sawEvent, !nonSSELines.isEmpty {
            let fallbackText = try Self.parseResponse(Data(nonSSELines.joined(separator: "\n").utf8))
            if !fallbackText.isEmpty {
                onDelta(fallbackText)
            }
            return fallbackText
        }

        guard sawEvent else { throw ModelBackendError("无法解析 axis-model 响应") }
        guard !accumulated.isEmpty else { throw ModelBackendError("axis-model 没有返回文本") }
        return accumulated
    }

    static func parseResponse(_ data: Data) throws -> String {
        let raw = String(decoding: data, as: UTF8.self)
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{"), let obj = (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) as? [String: Any] {
            if let err = (obj["error"] as? [String: Any])?["message"] as? String {
                throw ModelBackendError("axis-model 推理出错：\(err)")
            }
            let text = ((obj["content"] as? [[String: Any]]) ?? [])
                .compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined()
            guard !text.isEmpty else { throw ModelBackendError("axis-model 没有返回文本") }
            return text
        }

        var text = ""
        var sawEvent = false
        for line in raw.components(separatedBy: "\n") {
            let clean = line.hasSuffix("\r") ? String(line.dropLast()) : line
            guard clean.hasPrefix("data:") else { continue }
            let payload = clean.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload.isEmpty || payload == "[DONE]" { continue }
            guard let event = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any],
                  let type = event["type"] as? String else { continue }
            sawEvent = true
            switch type {
            case "error":
                let msg = (event["error"] as? [String: Any])?["message"] as? String ?? payload
                throw ModelBackendError("axis-model 推理出错：\(msg)")
            case "content_block_start":
                if let block = event["content_block"] as? [String: Any],
                   block["type"] as? String == "text",
                   let t = block["text"] as? String {
                    text += t
                }
            case "content_block_delta":
                if let delta = event["delta"] as? [String: Any],
                   delta["type"] as? String == "text_delta",
                   let t = delta["text"] as? String {
                    text += t
                }
            default:
                break
            }
        }
        guard sawEvent else { throw ModelBackendError("无法解析 axis-model 响应") }
        guard !text.isEmpty else { throw ModelBackendError("axis-model 没有返回文本") }
        return text
    }
}
