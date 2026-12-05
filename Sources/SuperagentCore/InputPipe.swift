import Foundation

/// 上游输入管道与下游工单文件信箱共享契约（`SuperagentCore` 零 UI 依赖，供 `Mux` 与 `TFACLIKit` 共用）。
public struct InputAttachment: Codable, Equatable, Sendable, Identifiable {
    public enum Kind: String, Codable, Equatable, Sendable {
        case image
        case file
        case directory
        case snippet

        public var label: String {
            switch self {
            case .image: return "截图"
            case .file: return "文件"
            case .directory: return "目录"
            case .snippet: return "片段"
            }
        }
    }

    public var id: String
    public var name: String
    public var path: String
    public var kind: Kind
    public var byteCount: Int64

    public init(
        id: String = UUID().uuidString,
        name: String,
        path: String,
        kind: Kind,
        byteCount: Int64 = 0
    ) {
        self.id = id
        self.name = name
        self.path = path
        self.kind = kind
        self.byteCount = byteCount
    }
}

/// 输入分流模式：默认 `.smart`（简单问题快速回答，复杂问题拆成任务），也可由用户显式指定。
public enum InputRouteMode: String, Codable, Equatable, Sendable, CaseIterable {
    case smart
    case quickAnswer
    case splitTask
    case terminal

    public var label: String {
        switch self {
        case .smart: return "智能分流"
        case .quickAnswer: return "仅快速回答"
        case .splitTask: return "拆成任务"
        case .terminal: return "发往主管终端"
        }
    }
}

/// 输入分流引擎速度档位（仅作用于输入舱分流与速答，不影响工单执行 Agent 的重度模型）。
public enum InputSpeedProfile: String, Codable, Equatable, Sendable, CaseIterable {
    /// 默认：常驻预热 `agy` 极速流式守护进程（`gemini-4-hydrogen-low` + `--effort=low` + 零工具轻量 Agent）。
    case fastAgy
    /// 本机常驻 `axis-model`（`127.0.0.1:1234` SSE 毫秒级首字流式）。
    case localAxis
    /// 跟随全局看门狗/模型设置（`settings.modelBackend` + `settings.modelName` 流式调用）。
    case globalModel

    public var label: String {
        switch self {
        case .fastAgy: return "预热极速"
        case .localAxis: return "本机 Axis"
        case .globalModel: return "跟随全局模型"
        }
    }

    public var shortBadge: String {
        switch self {
        case .fastAgy: return "极速"
        case .localAxis: return "本机 Axis"
        case .globalModel: return "全局模型"
        }
    }
}

/// 结构化多模态输入信封：保留原始多行 Markdown、显式项目目录、引用任务/知识卡与落盘附件，绝不压平换行。
public struct InputEnvelope: Equatable, Sendable {
    public var text: String
    public var scope: String
    public var referencedTasks: [Int64]
    public var referencedKnowledge: [KnowledgeRef]
    public var attachments: [InputAttachment]
    public var autoAssign: Bool
    public var mode: InputRouteMode
    public var speedProfile: InputSpeedProfile

    public init(
        text: String,
        scope: String = "",
        referencedTasks: [Int64] = [],
        referencedKnowledge: [KnowledgeRef] = [],
        attachments: [InputAttachment] = [],
        autoAssign: Bool = false,
        mode: InputRouteMode = .smart,
        speedProfile: InputSpeedProfile = .fastAgy
    ) {
        self.text = text
        self.scope = scope
        self.referencedTasks = referencedTasks
        self.referencedKnowledge = referencedKnowledge
        self.attachments = attachments
        self.autoAssign = autoAssign
        self.mode = mode
        self.speedProfile = speedProfile
    }

    /// 是否有可提交的实质内容（文本或附件至少有一项）。
    public var hasContent: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty
    }

    /// 组装无损完整 Markdown 原文（保留所有换行、代码块、引用上下文与附件绝对路径，供拆单、建任务或挂接工单使用）。
    public func composedRequestMarkdown() -> String {
        var sections: [String] = []
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedText.isEmpty {
            sections.append(trimmedText)
        } else if !attachments.isEmpty {
            let names = attachments.map(\.name).joined(separator: "、")
            sections.append("请查看并处理附带内容：\(names)")
        }

        var contextLines: [String] = []
        let cleanScope = scope.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanScope.isEmpty {
            contextLines.append("- 目标项目目录：`\(cleanScope)`")
        }
        if !referencedTasks.isEmpty {
            let labels = referencedTasks.map { "A-\($0)" }.joined(separator: "、")
            contextLines.append("- 关联任务：\(labels)")
        }
        if !referencedKnowledge.isEmpty {
            let labels = referencedKnowledge.map(\.label).joined(separator: "、")
            contextLines.append("- 参考经验：\(labels)")
        }
        if !contextLines.isEmpty {
            sections.append("### 上下文标记\n" + contextLines.joined(separator: "\n"))
        }

        if !attachments.isEmpty {
            let lines = attachments.map { att -> String in
                let sizeText = Self.formatByteCount(att.byteCount)
                let meta = sizeText.isEmpty ? att.kind.label : "\(att.kind.label) · \(sizeText)"
                return "- [\(att.name)](file://\(att.path))（\(meta)，本地路径：`\(att.path)`）"
            }
            sections.append("### 附带材料\n" + lines.joined(separator: "\n"))
        }

        return sections.joined(separator: "\n\n")
    }

    public static func formatByteCount(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "" }
        if bytes < 1024 { return "\(bytes) B" }
        let kb = Double(bytes) / 1024.0
        if kb < 1024 { return String(format: "%.1f KB", kb) }
        let mb = kb / 1024.0
        return String(format: "%.1f MB", mb)
    }
}

/// 主管速答结果（简单问题不建任务，直接在「我的工作」输入舱下方实时流式渲染 Markdown 速答卡，并支持一键转为清单任务）。
public struct DirectSupervisorReply: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var question: String
    public var answerMarkdown: String
    public var suggestedTitle: String
    public var suggestedItems: [String]
    public var scope: String
    public var createdAt: Double
    public var isStreaming: Bool

    public init(
        id: String = UUID().uuidString,
        question: String,
        answerMarkdown: String,
        suggestedTitle: String = "",
        suggestedItems: [String] = [],
        scope: String = "",
        createdAt: Double = Date().timeIntervalSince1970,
        isStreaming: Bool = false
    ) {
        self.id = id
        self.question = question
        self.answerMarkdown = answerMarkdown
        self.suggestedTitle = suggestedTitle
        self.suggestedItems = suggestedItems
        self.scope = scope
        self.createdAt = createdAt
        self.isStreaming = isStreaming
    }
}

/// 输入管道统一处理结果（供 macOS 原生视图、Web 工作台与测试共同消费）。
public struct InputPipelineOutcome: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case orgJoined
        case quickAnswer(DirectSupervisorReply)
        case tasksCreated([Int64], autoAssigned: Bool)
        case attachedTicket(Int64)
        case sentToTerminal
        case failed
    }

    public var ok: Bool
    public var kind: Kind
    public var message: String

    public init(ok: Bool, kind: Kind, message: String) {
        self.ok = ok
        self.kind = kind
        self.message = message
    }
}

/// 上游输入暂存与下游工单无损文件信箱工具。
public enum InputPipeStore {
    /// 将二进制数据（如粘贴的截图 PNG 或上传的附件）落盘到 `~/.tfa/inbox/`，返回 `InputAttachment`。
    public static func stageData(
        _ data: Data,
        preferredName: String,
        kind: InputAttachment.Kind,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        now: Date = Date()
    ) throws -> InputAttachment {
        let dir = SuperagentPaths.inboxDir(environment: environment)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let safeName = sanitizeFilename(preferredName, fallback: kind == .image ? "paste.png" : "input.txt")
        let stamp = Int(now.timeIntervalSince1970)
        let short = String(UUID().uuidString.prefix(6)).lowercased()
        let fileURL = dir.appendingPathComponent("\(stamp)-\(short)-\(safeName)")
        try data.write(to: fileURL, options: .atomic)
        return InputAttachment(
            name: safeName,
            path: fileURL.path,
            kind: kind,
            byteCount: Int64(data.count)
        )
    }

    /// 将本地已有文件或目录引用登记为 `InputAttachment`（图片或临时文件可按需复制到 inbox，普通工程文件保留原路径零拷贝）。
    public static func stageFileURL(
        _ url: URL,
        copyIntoInbox: Bool = false,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        now: Date = Date()
    ) throws -> InputAttachment {
        let standardized = url.standardizedFileURL
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: standardized.path, isDirectory: &isDir) else {
            throw SuperagentError("文件不存在：\(standardized.path)")
        }
        if isDir.boolValue {
            return InputAttachment(
                name: standardized.lastPathComponent,
                path: standardized.path,
                kind: .directory,
                byteCount: 0
            )
        }
        let attrs = try? FileManager.default.attributesOfItem(atPath: standardized.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let ext = standardized.pathExtension.lowercased()
        let isImage = ["png", "jpg", "jpeg", "gif", "webp", "heic", "tiff", "bmp", "svg"].contains(ext)
        let kind: InputAttachment.Kind = isImage ? .image : .file
        if copyIntoInbox {
            let data = try Data(contentsOf: standardized)
            return try stageData(data, preferredName: standardized.lastPathComponent, kind: kind, environment: environment, now: now)
        }
        return InputAttachment(
            name: standardized.lastPathComponent,
            path: standardized.path,
            kind: kind,
            byteCount: size
        )
    }

    /// 把工单待送达的跟进输入无损写入 `~/.tfa/pipes/ticket-<id>/input-<lastID>.md`（零截断、保留全部换行与代码块）。
    public static func writeTicketInputPayload(
        ticketID: Int64,
        inputs: [TicketInput],
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> URL {
        guard let last = inputs.last else {
            throw SuperagentError("没有待写入信箱的工单输入")
        }
        let dir = SuperagentPaths.ticketPipeDir(ticketID, environment: environment)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fileURL = dir.appendingPathComponent("input-\(last.id).md")

        var md = "# 工单 #\(ticketID) 跟进输入（批次 i\(last.id)）\n\n"
        for (idx, item) in inputs.enumerated() {
            if inputs.count > 1 {
                md += "## 消息 \(idx + 1) · \(item.kind.rawValue)（#i\(item.id)）\n\n"
            }
            md += item.text.trimmingCharacters(in: .newlines) + "\n\n"
        }
        try Data(md.utf8).write(to: fileURL, options: .atomic)
        return fileURL
    }

    /// 生成发往执行终端的单行确定性唤醒信标（以 `[TFA #<id>·i<lastID>]` 开头，确保 `typeAndCheck` 回显校验 100% 稳定，同时杜绝多行压扁或 1500 字截断）。
    public static func makeTicketWakeLine(
        ticketID: Int64,
        inputs: [TicketInput],
        payloadURL: URL?
    ) -> String {
        guard let last = inputs.last else { return "[TFA #\(ticketID)]" }
        let marker = "[TFA #\(ticketID)·i\(last.id)]"
        let combined = inputs.map(\.text).joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
        let hasNewline = combined.contains("\n") || combined.contains("\r")
        let hasBacktick = combined.contains("`")

        // 短单行纯文本：直接内联原文并附信箱路径兜底，兼顾零延迟阅读与现有测试兼容。
        if !hasNewline && !hasBacktick && combined.count <= 240 && inputs.count == 1 {
            if let payloadURL {
                return "\(marker) \(combined)（完整信箱备份：\(payloadURL.path)）"
            }
            return "\(marker) \(combined)"
        }

        // 多行 Markdown、含反引号代码块或长文本：只发单行轻量信标 + 摘要预览，引导 Agent 读信箱文件拿 100% 原文。
        let firstLine = combined
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? "收到新的多行跟进内容"
        let preview = firstLine.count > 72 ? String(firstLine.prefix(72)) + "…" : firstLine
        if let payloadURL {
            return "\(marker) 收到新的跟进内容（共 \(combined.count) 字，首行：「\(preview)」）。完整多行 Markdown 与附件路径已无损写入 \(payloadURL.path) —— 请立即读取该文件（或运行 tfa read ticket \(ticketID)）获取全文后处理。"
        }
        let fallback = combined.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
        let clipped = fallback.count > 1200 ? String(fallback.prefix(1200)) + "…（完整内容：tfa read ticket \(ticketID)）" : fallback
        return "\(marker) \(clipped)"
    }

    /// 多行主管终端回退信封：当必须发往交互式主管 TUI 且内容含多行或附件时，先把完整原文写入 `~/.tfa/inbox/router-<ts>.md`，返回单行指令让主管直接读取，不丢格式。
    public static func prepareRouterTerminalLine(
        envelope: InputEnvelope,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        now: Date = Date()
    ) -> String {
        let full = envelope.composedRequestMarkdown().trimmingCharacters(in: .whitespacesAndNewlines)
        let isSimpleSingleLine = !full.contains("\n") && !full.contains("\r") && envelope.attachments.isEmpty && full.count <= 300
        if isSimpleSingleLine {
            return full
        }
        if let att = try? stageData(Data(full.utf8), preferredName: "router-request.md", kind: .snippet, environment: environment, now: now) {
            let firstLine = full.split(whereSeparator: \.isNewline).first.map(String.init) ?? "新请求"
            let preview = firstLine.count > 64 ? String(firstLine.prefix(64)) + "…" : firstLine
            let autoHint = envelope.autoAssign ? "（用户已开启「直接让 Agent 做」，请用 --assign-all 分配建议角色）" : ""
            return "请读取用户刚刚提交的完整需求文件 \(att.path)（首行：「\(preview)」）并按主管规则处理\(autoHint)。"
        }
        return full.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
    }

    public static func sanitizeFilename(_ raw: String, fallback: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return fallback }
        let invalid = CharacterSet(charactersIn: "/\\:?%*|\"<>")
        let cleaned = trimmed.components(separatedBy: invalid).joined(separator: "_")
        let limited = cleaned.count > 80 ? String(cleaned.suffix(80)) : cleaned
        return limited.isEmpty ? fallback : limited
    }

    /// 安全移除暂存附件：仅当附件的标准化父目录位于 `SuperagentPaths.inboxDir` 内时才删除，绝不删除用户在外部目录的原始文件。
    public static func removeStagedAttachment(_ attachment: InputAttachment) {
        removeStagedAttachment(attachment, environment: ProcessInfo.processInfo.environment)
    }

    public static func removeStagedAttachment(
        _ attachment: InputAttachment,
        environment: [String: String]
    ) {
        let rawPath = attachment.path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawPath.isEmpty else { return }
        let fm = FileManager.default
        let inboxURL = SuperagentPaths.inboxDir(environment: environment)
        var inboxIsDir: ObjCBool = false
        guard fm.fileExists(atPath: inboxURL.path, isDirectory: &inboxIsDir), inboxIsDir.boolValue else { return }

        let inboxRoot = canonicalPath(inboxURL)
        guard !inboxRoot.isEmpty, inboxRoot != "/" else { return }

        let fileURL = URL(fileURLWithPath: rawPath).standardizedFileURL
        let parentCanonical = canonicalPath(fileURL.deletingLastPathComponent())
        guard parentCanonical == inboxRoot || parentCanonical.hasPrefix(inboxRoot + "/") else { return }
        guard let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
              (attrs[.type] as? FileAttributeType) == .typeRegular else { return }
        try? fm.removeItem(at: fileURL)
    }

    /// 清理 `~/.tfa/inbox` 中超龄且未被引用的暂存文件，以及 `~/.tfa/pipes/ticket-<id>` 中非活跃且超龄的工单信箱目录。
    @discardableResult
    public static func pruneStaleFiles(
        activeTicketIDs: Set<Int64>,
        referencedPaths: Set<String> = [],
        maxAge: TimeInterval = 7 * 86400,
        now: Date = Date(),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Int {
        let fm = FileManager.default
        var normalizedRefs = Set<String>()
        for raw in referencedPaths where !raw.isEmpty {
            let u = URL(fileURLWithPath: raw)
            normalizedRefs.insert(u.standardizedFileURL.path)
            normalizedRefs.insert(canonicalPath(u))
        }

        func isReferenced(_ url: URL) -> Bool {
            normalizedRefs.contains(url.standardizedFileURL.path) || normalizedRefs.contains(canonicalPath(url))
        }

        func modificationDate(of url: URL) -> Date? {
            if let v = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate {
                return v
            }
            return (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        }

        var removed = 0

        let inboxDir = SuperagentPaths.inboxDir(environment: environment)
        if let entries = try? fm.contentsOfDirectory(
            at: inboxDir,
            includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            for entry in entries {
                let isDir = (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                guard !isDir, !isReferenced(entry) else { continue }
                guard let mtime = modificationDate(of: entry), now.timeIntervalSince(mtime) > maxAge else { continue }
                if (try? fm.removeItem(at: entry)) != nil {
                    removed += 1
                }
            }
        }

        let pipesDir = SuperagentPaths.pipesDir(environment: environment)
        if let pipeDirs = try? fm.contentsOfDirectory(
            at: pipesDir,
            includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            let prefix = "ticket-"
            for dirURL in pipeDirs {
                let name = dirURL.lastPathComponent
                guard name.hasPrefix(prefix), let ticketID = Int64(name.dropFirst(prefix.count)) else { continue }
                guard !activeTicketIDs.contains(ticketID) else { continue }
                let isDir = (try? dirURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                guard isDir else { continue }

                var newest = modificationDate(of: dirURL)
                var hasReferencedChild = isReferenced(dirURL)
                if let children = try? fm.contentsOfDirectory(
                    at: dirURL,
                    includingPropertiesForKeys: [.contentModificationDateKey],
                    options: []
                ) {
                    for child in children {
                        if isReferenced(child) { hasReferencedChild = true }
                        if let childMtime = modificationDate(of: child) {
                            if let cur = newest {
                                if childMtime > cur { newest = childMtime }
                            } else {
                                newest = childMtime
                            }
                        }
                    }
                }
                guard !hasReferencedChild, let latestMtime = newest, now.timeIntervalSince(latestMtime) > maxAge else { continue }
                if (try? fm.removeItem(at: dirURL)) != nil {
                    removed += 1
                }
            }
        }

        return removed
    }

    private static func canonicalPath(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL.path
    }
}
