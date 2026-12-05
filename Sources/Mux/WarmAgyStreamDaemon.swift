import Darwin
import Foundation
import SuperagentCore

/// 常驻预热 `agy` `stream-json` 极速流式守护进程：
/// 通过 `--input-format=stream-json --output-format=stream-json` 保持单进程长连接，
/// 消除每次 ~3.4s 的 CLI 冷启动并跨轮复用 system prompt KV 缓存。
final class WarmAgyStreamDaemon: @unchecked Sendable {
    static let shared = WarmAgyStreamDaemon()
    static let defaultFastModel = "gemini-4-hydrogen-low"

    let executableOverride: String?
    let model: String
    let maxTurnsBeforeRotate: Int
    let turnTimeout: Double
    let fallbackOnFailure: Bool
    let idleTimeout: TimeInterval

    private let stateLock = NSLock()
    private var session: DaemonSession?
    private var prewarmSystemPrompt: String?
    private var epoch: UInt64 = 0
    private var rewarmScheduled = false
    private var idleTimer: DispatchWorkItem?
    private var idleGeneration: UInt64 = 0
    private var activeGateHolders: Int = 0
    private let gate = TurnGate()

    init(
        executableOverride: String? = nil,
        model: String = defaultFastModel,
        maxTurnsBeforeRotate: Int = 6,
        turnTimeout: Double = 45,
        fallbackOnFailure: Bool = true,
        idleTimeout: TimeInterval = 600
    ) {
        self.executableOverride = executableOverride
        self.model = model
        self.maxTurnsBeforeRotate = max(1, maxTurnsBeforeRotate)
        self.turnTimeout = turnTimeout
        self.fallbackOnFailure = fallbackOnFailure
        self.idleTimeout = idleTimeout
    }

    deinit {
        shutdown()
    }

    /// 当前存活守护进程的 PID（供诊断与单测校验零重启复用）。
    var currentPID: Int32? {
        stateLock.withLock {
            guard let s = session, s.isUsable else { return nil }
            return s.pid
        }
    }

    /// 后台异步拉起守护进程并静默完成首轮系统规则预热，使后续 `streamTurn` 免传重复 `system` 并命中缓存。
    func prewarm(systemPrompt: String) {
        let targetEpoch: UInt64 = stateLock.withLock {
            prewarmSystemPrompt = systemPrompt
            return epoch
        }
        let weakSelf = DaemonWeakBox(self)
        Task.detached(priority: .userInitiated) {
            guard let daemon = weakSelf.value else { return }
            await daemon.performPrewarm(systemPrompt: systemPrompt, expectedEpoch: targetEpoch)
        }
    }

    /// 立即中断当前正在进行的用户流式轮次（及排队中的用户请求），并在后台拉起新预热进程备战下一轮。
    func interruptCurrentTurn() {
        gate.cancelUserWaiters()
        let activeSession: DaemonSession? = stateLock.withLock { session }
        guard let activeSession else { return }
        if activeSession.interruptActiveUserTurn() {
            clearSessionIfMatching(activeSession)
            scheduleBackgroundRewarm()
        }
    }

    /// 关闭常驻守护进程并清理全部等待队列（App 退出 / `terminateAll()` 时调用，不触发自动重启）。
    func shutdown() {
        let (oldSession, oldTimer): (DaemonSession?, DispatchWorkItem?) = stateLock.withLock {
            epoch &+= 1
            idleGeneration &+= 1
            let t = idleTimer
            idleTimer = nil
            rewarmScheduled = false
            let s = session
            session = nil
            return (s, t)
        }
        oldTimer?.cancel()
        gate.cancelAllWaiters()
        oldSession?.destroy(withError: CancellationError())
    }

    func streamTurn(
        system: String,
        user: String,
        onDelta: @escaping @Sendable (String) -> Void
    ) async throws -> String {
        try Task.checkCancellation()
        try await gate.acquire(isUserWaiter: true)
        beginGateWork()

        var shouldFallback = false
        do {
            defer {
                endGateWork()
                gate.release()
            }
            try Task.checkCancellation()

            let myEpoch = currentEpoch()
            let activeSession: DaemonSession
            do {
                activeSession = try ensureSessionLaunched(expectedEpoch: myEpoch)
            } catch {
                if fallbackOnFailure, !Task.isCancelled {
                    shouldFallback = true
                }
                throw error
            }

            let promptToSend: String
            if activeSession.primedSystemHash == system.hashValue {
                promptToSend = user
            } else if system.isEmpty {
                promptToSend = user
            } else {
                promptToSend = "\(system)\n\n---\n\n\(user)"
            }

            let sawDeltaFlag = AtomicBoolBox()
            let wrappedOnDelta: @Sendable (String) -> Void = { delta in
                sawDeltaFlag.setTrue()
                onDelta(delta)
            }

            do {
                let response = try await activeSession.runTurn(
                    prompt: promptToSend,
                    isPrewarm: false,
                    timeout: turnTimeout,
                    daemon: self,
                    onDelta: wrappedOnDelta
                )
                guard !response.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw ModelBackendError("agy 没有返回内容")
                }
                if !system.isEmpty {
                    activeSession.primedSystemHash = system.hashValue
                }

                let turnCount = activeSession.incrementUserTurnCount()
                if turnCount >= maxTurnsBeforeRotate {
                    clearSessionIfMatching(activeSession)
                    DispatchQueue.global(qos: .utility).async {
                        activeSession.destroy(withError: nil)
                    }
                    scheduleBackgroundRewarm()
                }
                return response
            } catch is CancellationError {
                activeSession.destroy(withError: CancellationError())
                clearSessionIfMatching(activeSession)
                scheduleBackgroundRewarm()
                throw CancellationError()
            } catch let timeoutErr as DaemonTurnTimeoutError {
                activeSession.destroy(withError: timeoutErr)
                clearSessionIfMatching(activeSession)
                scheduleBackgroundRewarm()
                throw ModelBackendError("agy 流式守护进程超过 \(timeoutErr.seconds) 秒没有回复，已销毁旧进程并重连")
            } catch let backendErr as ModelBackendError {
                if !activeSession.isUsable {
                    clearSessionIfMatching(activeSession)
                    scheduleBackgroundRewarm()
                }
                throw backendErr
            } catch let brokenErr as DaemonBrokenError {
                activeSession.destroy(withError: brokenErr)
                clearSessionIfMatching(activeSession)
                scheduleBackgroundRewarm()
                if fallbackOnFailure, !sawDeltaFlag.value, !Task.isCancelled {
                    shouldFallback = true
                }
                throw ModelBackendError(brokenErr.description)
            } catch {
                if Task.isCancelled {
                    activeSession.destroy(withError: CancellationError())
                    clearSessionIfMatching(activeSession)
                    scheduleBackgroundRewarm()
                    throw CancellationError()
                }
                activeSession.destroy(withError: error)
                clearSessionIfMatching(activeSession)
                scheduleBackgroundRewarm()
                if fallbackOnFailure, !sawDeltaFlag.value {
                    shouldFallback = true
                }
                throw error
            }
        } catch {
            if error is CancellationError || Task.isCancelled {
                throw CancellationError()
            }
            if shouldFallback {
                let fallback = AgyCLIBackend(
                    model: model,
                    executable: executableOverride,
                    timeout: turnTimeout,
                    effort: "low",
                    agentName: Self.resolveFastRouterAgentName()
                )
                return try await fallback.stream(system: system, user: user, onDelta: onDelta)
            }
            throw error
        }
    }

    // MARK: - Internal Session Management

    private func currentEpoch() -> UInt64 {
        stateLock.withLock { epoch }
    }

    private func clearRewarmScheduled() {
        stateLock.withLock { rewarmScheduled = false }
    }

    private func snapshotState(expectedEpoch: UInt64) -> (valid: Bool, existing: DaemonSession?) {
        stateLock.withLock { (epoch == expectedEpoch, session) }
    }

    fileprivate func handleSessionAborted(_ aborted: DaemonSession) {
        clearSessionIfMatching(aborted)
        scheduleBackgroundRewarm()
    }

    private func clearSessionIfMatching(_ candidate: DaemonSession) {
        stateLock.withLock {
            if session === candidate {
                session = nil
            }
        }
    }

    private func scheduleBackgroundRewarm() {
        let info: (shouldSpawn: Bool, prompt: String?, targetEpoch: UInt64) = stateLock.withLock {
            if rewarmScheduled {
                return (false, nil, epoch)
            }
            rewarmScheduled = true
            return (true, prewarmSystemPrompt, epoch)
        }
        guard info.shouldSpawn else { return }

        let weakSelf = DaemonWeakBox(self)
        let targetEpoch = info.targetEpoch
        let savedPrompt = info.prompt
        Task.detached(priority: .utility) {
            guard let daemon = weakSelf.value else { return }
            await daemon.performBackgroundRewarm(savedPrompt: savedPrompt, expectedEpoch: targetEpoch)
        }
    }

    private func performBackgroundRewarm(savedPrompt: String?, expectedEpoch: UInt64) async {
        do {
            try await gate.acquire(isUserWaiter: false)
        } catch {
            clearRewarmScheduled()
            return
        }
        beginGateWork()
        defer {
            clearRewarmScheduled()
            endGateWork()
            gate.release()
        }

        let current = snapshotState(expectedEpoch: expectedEpoch)
        guard current.valid, !Task.isCancelled else { return }

        if let existing = current.existing, existing.isUsable {
            if let savedPrompt, existing.primedSystemHash == nil {
                try? await runPrewarmTurn(on: existing, systemPrompt: savedPrompt)
            }
            return
        }

        guard let launched = try? ensureSessionLaunched(expectedEpoch: expectedEpoch) else {
            return
        }
        if let savedPrompt {
            do {
                try await runPrewarmTurn(on: launched, systemPrompt: savedPrompt)
            } catch {
                launched.destroy(withError: error)
                clearSessionIfMatching(launched)
            }
        }
    }

    private func performPrewarm(systemPrompt: String, expectedEpoch: UInt64) async {
        do {
            try await gate.acquire(isUserWaiter: false)
        } catch {
            return
        }
        beginGateWork()
        defer {
            endGateWork()
            gate.release()
        }

        let currentState = snapshotState(expectedEpoch: expectedEpoch)
        guard currentState.valid, !Task.isCancelled else { return }

        let targetHash = systemPrompt.hashValue
        if let existing = currentState.existing, existing.isUsable {
            if existing.primedSystemHash == targetHash {
                return
            }
            if existing.primedSystemHash != nil {
                clearSessionIfMatching(existing)
                existing.destroy(withError: nil)
            }
        }

        guard let activeSession = try? ensureSessionLaunched(expectedEpoch: expectedEpoch) else {
            return
        }
        do {
            try await runPrewarmTurn(on: activeSession, systemPrompt: systemPrompt)
        } catch {
            activeSession.destroy(withError: error)
            clearSessionIfMatching(activeSession)
        }
    }

    private func runPrewarmTurn(on activeSession: DaemonSession, systemPrompt: String) async throws {
        let warmPrompt = "【系统常驻规则】在后续每轮对话中请严格遵守以下规则，本轮仅回复 OK 两个字母即可：\n\n" + systemPrompt
        _ = try await activeSession.runTurn(
            prompt: warmPrompt,
            isPrewarm: true,
            timeout: turnTimeout,
            daemon: self,
            onDelta: { _ in }
        )
        activeSession.primedSystemHash = systemPrompt.hashValue
    }

    private func ensureSessionLaunched(expectedEpoch: UInt64) throws -> DaemonSession {
        if let existing = stateLock.withLock({ session }), existing.isUsable {
            return existing
        }
        guard let exe = executableOverride ?? AgyCLIBackend.locate() else {
            throw ModelBackendError("找不到 agy 命令：装好 Antigravity CLI（curl -fsSL https://antigravity.google/cli/install.sh | bash），或在设置里切换模型调用方式")
        }

        var args = ["--disable-slash-commands"]
        if let fastAgent = Self.resolveFastRouterAgentName() {
            args.append("--agent=\(fastAgent)")
        }
        args.append("--effort=low")
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedModel.isEmpty {
            args.append("--model=\(AgyCLIBackend.mapStreamModel(trimmedModel))")
        }
        args.append("--input-format=stream-json")
        args.append("--output-format=stream-json")
        args.append("--settings=\(AgyCLIBackend.readOnlySettings)")

        let launched = try DaemonSession.launch(executable: exe, arguments: args)
        let installed: Bool = stateLock.withLock {
            guard epoch == expectedEpoch else { return false }
            session = launched
            return true
        }
        if !installed {
            launched.destroy(withError: CancellationError())
            throw CancellationError()
        }
        return launched
    }

    private static func resolveFastRouterAgentName() -> String? {
        let env = ProcessInfo.processInfo.environment
        let hasPrivateTFAHome = !(env["TFA_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        guard !hasPrivateTFAHome else { return nil }
        let fastRouterURL = SuperagentPaths.agyFastRouterAgent
        if !FileManager.default.fileExists(atPath: fastRouterURL.path) {
            try? SuperagentPrompts.installAgyAgents(acceptance: false)
        }
        guard FileManager.default.fileExists(atPath: fastRouterURL.path) else {
            return nil
        }
        return SuperagentPrompts.agyFastRouterAgentName
    }

    private func beginGateWork() {
        let oldTimer: DispatchWorkItem? = stateLock.withLock {
            activeGateHolders += 1
            idleGeneration &+= 1
            let t = idleTimer
            idleTimer = nil
            return t
        }
        oldTimer?.cancel()
    }

    private func endGateWork() {
        let scheduleInfo: (gen: UInt64, delay: TimeInterval)? = stateLock.withLock {
            activeGateHolders = max(0, activeGateHolders - 1)
            guard activeGateHolders == 0,
                  idleTimeout > 0,
                  let s = session,
                  s.isUsable else {
                return nil
            }
            idleGeneration &+= 1
            idleTimer?.cancel()
            idleTimer = nil
            return (idleGeneration, idleTimeout)
        }
        guard let info = scheduleInfo else { return }
        let weakSelf = DaemonWeakBox(self)
        let item = DispatchWorkItem {
            weakSelf.value?.reapIdleSessionIfNeeded(expectedGeneration: info.gen)
        }
        let installed: Bool = stateLock.withLock {
            guard idleGeneration == info.gen, activeGateHolders == 0, session != nil else {
                return false
            }
            idleTimer = item
            return true
        }
        if installed {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + info.delay, execute: item)
        } else {
            item.cancel()
        }
    }

    private func reapIdleSessionIfNeeded(expectedGeneration: UInt64) {
        let sessionToDestroy: DaemonSession? = stateLock.withLock {
            guard idleGeneration == expectedGeneration, activeGateHolders == 0 else {
                return nil
            }
            idleTimer = nil
            guard let s = session else { return nil }
            session = nil
            return s
        }
        guard let sessionToDestroy else { return }
        sessionToDestroy.destroy(withError: nil)
    }

    /// NDJSON 单遍游标行切分缓冲器：避免每行 `removeSubrange(0...nl)` 导致 O(N^2) 搬移，并对无换行单行施加 2MB 硬上限防止 OOM。
    struct LineBuffer: Sendable {
        static let defaultMaxLineBytes = 2 * 1024 * 1024

        let maxLineBytes: Int
        private(set) var buffer = Data()
        private(set) var discardingOversizedLine = false

        init(maxLineBytes: Int = Self.defaultMaxLineBytes) {
            self.maxLineBytes = max(1, maxLineBytes)
        }

        mutating func append(_ chunk: Data) -> [String] {
            guard !chunk.isEmpty else { return [] }

            if !discardingOversizedLine, buffer.count + chunk.count <= maxLineBytes {
                buffer.append(chunk)
                var extracted: [String] = []
                var cursor = buffer.startIndex
                while let nl = buffer[cursor...].firstIndex(of: 0x0A) {
                    let lineSlice = buffer[cursor..<nl]
                    var line = String(decoding: lineSlice, as: UTF8.self)
                    if line.hasSuffix("\r") { line.removeLast() }
                    extracted.append(line)
                    cursor = buffer.index(after: nl)
                }
                if cursor > buffer.startIndex {
                    buffer.removeSubrange(buffer.startIndex..<cursor)
                }
                return extracted
            }

            var extracted: [String] = []
            var chunkCursor = chunk.startIndex
            while let nl = chunk[chunkCursor...].firstIndex(of: 0x0A) {
                let segment = chunk[chunkCursor..<nl]
                if discardingOversizedLine {
                    discardingOversizedLine = false
                    buffer.removeAll(keepingCapacity: false)
                } else if buffer.count + segment.count <= maxLineBytes {
                    var line: String
                    if buffer.isEmpty {
                        line = String(decoding: segment, as: UTF8.self)
                    } else {
                        buffer.append(segment)
                        line = String(decoding: buffer, as: UTF8.self)
                        buffer.removeAll(keepingCapacity: false)
                    }
                    if line.hasSuffix("\r") { line.removeLast() }
                    extracted.append(line)
                } else {
                    buffer.removeAll(keepingCapacity: false)
                }
                chunkCursor = chunk.index(after: nl)
            }

            let rem = chunk[chunkCursor...]
            if !rem.isEmpty, !discardingOversizedLine {
                if buffer.count + rem.count <= maxLineBytes {
                    buffer.append(rem)
                } else {
                    buffer.removeAll(keepingCapacity: false)
                    discardingOversizedLine = true
                }
            }
            return extracted
        }

        mutating func flushEOF() -> String? {
            defer {
                buffer.removeAll(keepingCapacity: false)
                discardingOversizedLine = false
            }
            guard !discardingOversizedLine, !buffer.isEmpty else { return nil }
            var line = String(decoding: buffer, as: UTF8.self)
            if line.hasSuffix("\r") { line.removeLast() }
            return line.isEmpty ? nil : line
        }
    }
}

struct WarmAgyBackend: ModelBackend {
    static let shared = WarmAgyBackend()
    var daemon: WarmAgyStreamDaemon = .shared

    func complete(system: String, user: String) async throws -> String {
        try await stream(system: system, user: user, onDelta: { _ in })
    }

    func stream(
        system: String,
        user: String,
        onDelta: @escaping @Sendable (String) -> Void
    ) async throws -> String {
        try await daemon.streamTurn(system: system, user: user, onDelta: onDelta)
    }
}

// MARK: - Internal Helpers & Session State

private struct DaemonBrokenError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

private struct DaemonTurnTimeoutError: Error {
    let seconds: Int
}

private final class DaemonWeakBox<T: AnyObject>: @unchecked Sendable {
    weak var value: T?
    init(_ value: T) { self.value = value }
}

private final class AtomicBoolBox: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func setTrue() { lock.withLock { flag = true } }
    var value: Bool { lock.withLock { flag } }
}

/// 串行化预热与多轮 `streamTurn` 请求的异步 FIFO 门控，支持等待期间响应 `Task.cancel()`。
private final class TurnGate: @unchecked Sendable {
    private struct Waiter {
        let id: UUID
        let isUserWaiter: Bool
        let continuation: CheckedContinuation<Void, Error>
    }

    private enum EnqueueAction {
        case cancelled
        case acquiredImmediately
        case enqueued
    }

    private let lock = NSLock()
    private var isLocked = false
    private var waiters: [Waiter] = []
    private var preCancelledIDs: Set<UUID> = []

    func acquire(isUserWaiter: Bool) async throws {
        try Task.checkCancellation()
        if tryAcquireFast() { return }

        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                switch self.enqueueWaiter(id: waiterID, isUserWaiter: isUserWaiter, continuation: cont) {
                case .cancelled:
                    cont.resume(throwing: CancellationError())
                case .acquiredImmediately:
                    cont.resume(returning: ())
                case .enqueued:
                    break
                }
            }
        } onCancel: {
            self.cancelWaiter(id: waiterID)
        }
    }

    private func tryAcquireFast() -> Bool {
        lock.withLock {
            if !isLocked, waiters.isEmpty {
                isLocked = true
                return true
            }
            return false
        }
    }

    private func enqueueWaiter(
        id: UUID,
        isUserWaiter: Bool,
        continuation: CheckedContinuation<Void, Error>
    ) -> EnqueueAction {
        lock.withLock {
            if preCancelledIDs.remove(id) != nil {
                return .cancelled
            }
            if !isLocked, waiters.isEmpty {
                isLocked = true
                return .acquiredImmediately
            }
            waiters.append(Waiter(id: id, isUserWaiter: isUserWaiter, continuation: continuation))
            return .enqueued
        }
    }

    func release() {
        let next: CheckedContinuation<Void, Error>? = lock.withLock {
            if !waiters.isEmpty {
                let w = waiters.removeFirst()
                isLocked = true
                return w.continuation
            }
            isLocked = false
            return nil
        }
        next?.resume(returning: ())
    }

    func cancelUserWaiters() {
        let removed: [CheckedContinuation<Void, Error>] = lock.withLock {
            var toCancel: [CheckedContinuation<Void, Error>] = []
            waiters.removeAll { w in
                if w.isUserWaiter {
                    toCancel.append(w.continuation)
                    return true
                }
                return false
            }
            return toCancel
        }
        for cont in removed {
            cont.resume(throwing: CancellationError())
        }
    }

    func cancelAllWaiters() {
        let removed: [CheckedContinuation<Void, Error>] = lock.withLock {
            let all = waiters.map(\.continuation)
            waiters.removeAll()
            return all
        }
        for cont in removed {
            cont.resume(throwing: CancellationError())
        }
    }

    private func cancelWaiter(id: UUID) {
        let cont: CheckedContinuation<Void, Error>? = lock.withLock {
            if let idx = waiters.firstIndex(where: { $0.id == id }) {
                return waiters.remove(at: idx).continuation
            }
            preCancelledIDs.insert(id)
            return nil
        }
        cont?.resume(throwing: CancellationError())
    }
}

/// 单轮问答状态（绑定 continuation、超时定时器与流式增量回调）。
private final class DaemonTurnContext: @unchecked Sendable {
    let isPrewarm: Bool
    private let onDelta: @Sendable (String) -> Void
    private let lock = NSLock()
    private var continuation: CheckedContinuation<String, Error>?
    private var timeoutItem: DispatchWorkItem?
    private var earlyResult: Result<String, Error>?
    private var completed = false
    private var sawDelta = false
    private var accumulated = ""

    init(isPrewarm: Bool, onDelta: @escaping @Sendable (String) -> Void) {
        self.isPrewarm = isPrewarm
        self.onDelta = onDelta
    }

    func attach(continuation cont: CheckedContinuation<String, Error>, timeoutItem timer: DispatchWorkItem) -> Bool {
        let immediate: Result<String, Error>? = lock.withLock {
            if completed {
                return earlyResult ?? .failure(CancellationError())
            }
            self.continuation = cont
            self.timeoutItem = timer
            return nil
        }
        if let immediate {
            timer.cancel()
            cont.resume(with: immediate)
            return false
        }
        return true
    }

    func receiveDelta(_ delta: String) {
        guard !delta.isEmpty else { return }
        let accepted: Bool = lock.withLock {
            guard !completed else { return false }
            sawDelta = true
            accumulated += delta
            return true
        }
        if accepted {
            onDelta(delta)
        }
    }

    func finishSuccess(resultResponse: String) -> Bool {
        let outcome: (done: Bool, fallbackDelta: String?, cont: CheckedContinuation<String, Error>?, timer: DispatchWorkItem?, finalText: String) = lock.withLock {
            guard !completed else { return (false, nil, nil, nil, "") }
            completed = true
            var fb: String?
            if !sawDelta, !resultResponse.isEmpty {
                sawDelta = true
                accumulated = resultResponse
                fb = resultResponse
            }
            let text = accumulated.isEmpty ? resultResponse : accumulated
            earlyResult = .success(text)
            let c = continuation
            continuation = nil
            let t = timeoutItem
            timeoutItem = nil
            return (true, fb, c, t, text)
        }
        guard outcome.done else { return false }
        outcome.timer?.cancel()
        if let fb = outcome.fallbackDelta {
            onDelta(fb)
        }
        outcome.cont?.resume(returning: outcome.finalText)
        return true
    }

    @discardableResult
    func finishFailure(_ error: Error) -> Bool {
        let outcome: (done: Bool, cont: CheckedContinuation<String, Error>?, timer: DispatchWorkItem?) = lock.withLock {
            guard !completed else { return (false, nil, nil) }
            completed = true
            earlyResult = .failure(error)
            let c = continuation
            continuation = nil
            let t = timeoutItem
            timeoutItem = nil
            return (true, c, t)
        }
        guard outcome.done else { return false }
        outcome.timer?.cancel()
        outcome.cont?.resume(throwing: error)
        return true
    }
}

/// 单个常驻 `agy` 子进程会话（维护 stdin / stdout / stderr 管道、NDJSON 行缓冲与当前活跃轮次）。
private final class DaemonSession: @unchecked Sendable {
    private let process: Process
    private let stdinWrite: FileHandle
    private let stdoutRead: FileHandle
    private let stderrRead: FileHandle

    private let lock = NSLock()
    private var closed = false
    private var hashStorage: Int?
    private var userTurns = 0
    private var activeTurn: DaemonTurnContext?
    private var stdoutLineBuffer = WarmAgyStreamDaemon.LineBuffer()
    private var stderrBuffer = Data()

    private init(process: Process, stdinWrite: FileHandle, stdoutRead: FileHandle, stderrRead: FileHandle) {
        self.process = process
        self.stdinWrite = stdinWrite
        self.stdoutRead = stdoutRead
        self.stderrRead = stderrRead
    }

    static func launch(executable: String, arguments: [String]) throws -> DaemonSession {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = arguments
        p.environment = ClaudeCLIBackend.sanitizedEnvironment()

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = errPipe

        let inWrite = inPipe.fileHandleForWriting
        _ = fcntl(inWrite.fileDescriptor, F_SETNOSIGPIPE, 1)

        do {
            try p.run()
        } catch {
            throw DaemonBrokenError("启动 agy 常驻流式守护进程失败：\(error)")
        }

        let session = DaemonSession(
            process: p,
            stdinWrite: inWrite,
            stdoutRead: outPipe.fileHandleForReading,
            stderrRead: errPipe.fileHandleForReading
        )
        session.installHandlers()
        return session
    }

    var pid: Int32 { process.processIdentifier }

    var isUsable: Bool {
        lock.withLock { !closed && process.isRunning }
    }

    var primedSystemHash: Int? {
        get { lock.withLock { hashStorage } }
        set { lock.withLock { hashStorage = newValue } }
    }

    func incrementUserTurnCount() -> Int {
        lock.withLock {
            userTurns += 1
            return userTurns
        }
    }

    func interruptActiveUserTurn() -> Bool {
        let turn: DaemonTurnContext? = lock.withLock {
            guard let t = activeTurn, !t.isPrewarm else { return nil }
            activeTurn = nil
            return t
        }
        guard let turn else { return false }
        let didCancel = turn.finishFailure(CancellationError())
        destroy(withError: CancellationError())
        return didCancel
    }

    func runTurn(
        prompt: String,
        isPrewarm: Bool,
        timeout: Double,
        daemon: WarmAgyStreamDaemon,
        onDelta: @escaping @Sendable (String) -> Void
    ) async throws -> String {
        try Task.checkCancellation()
        guard isUsable else {
            throw DaemonBrokenError("agy 常驻流式守护进程已退出")
        }

        let payloadObject: [String: Any] = [
            "event": "user",
            "message": ["content": prompt],
        ]
        var payloadData = try JSONSerialization.data(withJSONObject: payloadObject)
        payloadData.append(0x0A)

        let turn = DaemonTurnContext(isPrewarm: isPrewarm, onDelta: onDelta)
        let installed: Bool = lock.withLock {
            guard !closed, process.isRunning else { return false }
            activeTurn = turn
            return true
        }
        guard installed else {
            throw DaemonBrokenError("agy 常驻流式守护进程已关闭")
        }

        let weakDaemon = DaemonWeakBox(daemon)
        let weakSession = DaemonWeakBox(self)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<String, Error>) in
                let timer = DispatchWorkItem {
                    let err = DaemonTurnTimeoutError(seconds: Int(timeout))
                    if turn.finishFailure(err), let s = weakSession.value {
                        s.clearActiveTurnIfMatching(turn)
                        s.destroy(withError: err)
                        weakDaemon.value?.handleSessionAborted(s)
                    }
                }
                guard turn.attach(continuation: cont, timeoutItem: timer) else {
                    clearActiveTurnIfMatching(turn)
                    return
                }
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeout, execute: timer)

                do {
                    try self.stdinWrite.write(contentsOf: payloadData)
                    try? self.stdinWrite.synchronize()
                } catch {
                    let broken = DaemonBrokenError("写入 agy 常驻管道失败：\(error.localizedDescription)")
                    if turn.finishFailure(broken) {
                        self.clearActiveTurnIfMatching(turn)
                        self.destroy(withError: broken)
                    }
                }
            }
        } onCancel: {
            if turn.finishFailure(CancellationError()), let s = weakSession.value {
                s.clearActiveTurnIfMatching(turn)
                s.destroy(withError: CancellationError())
                weakDaemon.value?.handleSessionAborted(s)
            }
        }
    }

    func destroy(withError error: Error?) {
        let turnToFail: DaemonTurnContext? = lock.withLock {
            if closed { return nil }
            closed = true
            let t = activeTurn
            activeTurn = nil
            return t
        }
        stdoutRead.readabilityHandler = nil
        stderrRead.readabilityHandler = nil
        process.terminationHandler = nil
        try? stdinWrite.close()
        if process.isRunning {
            process.terminate()
        }
        if let turnToFail {
            turnToFail.finishFailure(error ?? DaemonBrokenError("agy 常驻守护进程已关闭"))
        }
    }

    // MARK: - Pipe Handlers

    private func installHandlers() {
        let weakSelf = DaemonWeakBox(self)

        stderrRead.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            weakSelf.value?.appendStderr(chunk)
        }

        stdoutRead.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                weakSelf.value?.handleStdoutEOF()
                return
            }
            weakSelf.value?.appendStdout(chunk)
        }

        process.terminationHandler = { proc in
            let status = proc.terminationStatus
            // 留出极短窗口让 stdoutRead 排空最后一行 `result` NDJSON，若仍未完成则兜底唤醒防止死锁。
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.08) {
                weakSelf.value?.handleProcessExitedAfterGrace(status: status)
            }
        }
    }

    private func appendStderr(_ chunk: Data) {
        lock.withLock {
            guard !closed else { return }
            stderrBuffer.append(chunk)
            if stderrBuffer.count > 4096 {
                stderrBuffer.removeFirst(stderrBuffer.count - 4096)
            }
        }
    }

    private func appendStdout(_ chunk: Data) {
        let lines: [String] = lock.withLock {
            guard !closed else { return [] }
            return stdoutLineBuffer.append(chunk)
        }
        for line in lines {
            processStdoutLine(line)
        }
    }

    private func handleStdoutEOF() {
        let trailing: String? = lock.withLock {
            guard !closed else { return nil }
            return stdoutLineBuffer.flushEOF()
        }
        if let trailing, !trailing.isEmpty {
            processStdoutLine(trailing)
        }

        let unfinishedTurnAndErr: (DaemonTurnContext?, String) = lock.withLock {
            closed = true
            let t = activeTurn
            activeTurn = nil
            let errText = String(decoding: stderrBuffer, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return (t, errText)
        }
        if let turn = unfinishedTurnAndErr.0 {
            let detail = unfinishedTurnAndErr.1.isEmpty ? "stdout 已关闭" : String(unfinishedTurnAndErr.1.prefix(300))
            turn.finishFailure(DaemonBrokenError("agy 常驻流式守护进程意外退出：\(detail)"))
        }
    }

    private func handleProcessExitedAfterGrace(status: Int32) {
        let unfinishedTurnAndErr: (DaemonTurnContext?, String) = lock.withLock {
            closed = true
            let t = activeTurn
            activeTurn = nil
            let errText = String(decoding: stderrBuffer, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return (t, errText)
        }
        stdoutRead.readabilityHandler = nil
        stderrRead.readabilityHandler = nil
        if let turn = unfinishedTurnAndErr.0 {
            let suffix = unfinishedTurnAndErr.1.isEmpty ? "" : "：\(String(unfinishedTurnAndErr.1.prefix(300)))"
            turn.finishFailure(DaemonBrokenError("agy 常驻流式守护进程意外退出（退出码 \(status)）\(suffix)"))
        }
    }

    private func processStdoutLine(_ line: String) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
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
            let turn = lock.withLock { activeTurn }
            turn?.receiveDelta(delta)
            return
        }

        if event == "result" || (event == nil && (obj["status"] != nil || obj["response"] != nil || obj["is_error"] != nil)) {
            let res = (obj["result"] as? [String: Any]) ?? obj
            let status = (res["status"] as? String) ?? (obj["status"] as? String) ?? ""
            let isError = (res["is_error"] as? Bool == true)
                || (obj["is_error"] as? Bool == true)
                || (!status.isEmpty && status.uppercased() != "SUCCESS")
            let response = (res["response"] as? String) ?? (res["result"] as? String) ?? ""

            let turn: DaemonTurnContext? = lock.withLock {
                let t = activeTurn
                activeTurn = nil
                return t
            }
            guard let turn else { return }

            if isError {
                let errText = (res["error"] as? String) ?? (obj["error"] as? String) ?? response
                let msg = errText.isEmpty ? (status.isEmpty ? "未知" : status) : String(errText.prefix(300))
                turn.finishFailure(ModelBackendError("agy 报错：\(msg)"))
            } else {
                _ = turn.finishSuccess(resultResponse: response)
            }
            return
        }

        if event == "error" {
            let errText = (obj["error"] as? String)
                ?? ((obj["error"] as? [String: Any])?["message"] as? String)
                ?? trimmed
            let turn: DaemonTurnContext? = lock.withLock {
                let t = activeTurn
                activeTurn = nil
                return t
            }
            turn?.finishFailure(ModelBackendError("agy 报错：\(String(errText.prefix(300)))"))
        }
    }

    private func clearActiveTurnIfMatching(_ candidate: DaemonTurnContext) {
        lock.withLock {
            if activeTurn === candidate {
                activeTurn = nil
            }
        }
    }
}
