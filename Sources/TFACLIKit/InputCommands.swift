import Foundation
import SuperagentCore

/// `tfa in …`：外部 Unix 管道直通「我的工作」或已有工单（保留多行换行、代码块与落盘附件）。
extension TFACommand {
    /// 管道标准输入内联阈值：小于等于该字符数时零截断写入正文；超出时完整落盘至 `~/.tfa/inbox/` 并在正文保留前部摘要与路径。
    static let maxInlinePipeChars = 4_000
    private static let pipePreviewChars = 1_200

    static func inputPipe(_ args: ArraySlice<String>, _ c: Context) throws -> Outcome {
        let cmd = "in"
        let a = try parse(
            args,
            cmd,
            values: ["title", "scope", "file", "item", "relate", "attach", "to", "priority"],
            flags: ["auto"],
            repeatable: ["file", "item", "relate"]
        )
        try c.requireNotWorker(cmd)

        let priority = try a.value("priority").map { try parseInputPriority($0, cmd) } ?? TaskPriority.medium
        let related = try parseKnowledgeRefs(a.values["relate"] ?? [], cmd, flag: "--relate")
        let attachTarget = try a.value("attach").map { try parseAttachTarget($0, cmd) }

        let inlineText = a.positional.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitTitle = a.value("title")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rawPiped = c.piped()
        let rawFiles = a.values["file"] ?? []

        if inlineText.isEmpty && explicitTitle.isEmpty && rawPiped == nil && rawFiles.isEmpty {
            throw CLIError.usage(
                "请提供说明文字、--file 附件，或通过管道传入内容（如 cat err.log | tfa in \"修报错\"）",
                command: cmd
            )
        }

        var attachments: [InputAttachment] = []
        for rawPath in rawFiles {
            guard let resolved = resolve(rawPath, cwd: c.cwd) else {
                throw SuperagentError("文件或目录不存在：\(rawPath)")
            }
            let att = try InputPipeStore.stageFileURL(URL(fileURLWithPath: resolved), environment: c.env)
            attachments.append(att)
        }

        let cleanPiped = rawPiped.map(trimOuterNewlines)
        let leadText: String = {
            if !inlineText.isEmpty { return inlineText }
            if cleanPiped == nil && !explicitTitle.isEmpty { return explicitTitle }
            return ""
        }()

        let bodyText: String
        if let rawPiped, let cleanPiped, !cleanPiped.isEmpty {
            if cleanPiped.count > maxInlinePipeChars {
                let staged = try InputPipeStore.stageData(
                    Data(rawPiped.utf8),
                    preferredName: "stdin-pipe.md",
                    kind: .snippet,
                    environment: c.env
                )
                attachments.append(staged)
                let excerpt = String(cleanPiped.prefix(pipePreviewChars))
                let formattedExcerpt = excerpt.contains("```") ? "\(excerpt)\n…" : "```\n\(excerpt)\n…\n```"
                let notice = "管道输入较长（共 \(rawPiped.count) 字符），完整无损原文已落盘至 `\(staged.path)`，前部摘要如下：\n\n\(formattedExcerpt)"
                bodyText = leadText.isEmpty ? notice : "\(leadText)\n\n\(notice)"
            } else if leadText.isEmpty {
                bodyText = cleanPiped
            } else if cleanPiped.contains("```") || cleanPiped.hasPrefix("#") {
                bodyText = "\(leadText)\n\n\(cleanPiped)"
            } else {
                bodyText = "\(leadText)\n\n```\n\(cleanPiped)\n```"
            }
        } else {
            bodyText = leadText
        }

        let by = c.isRouter ? "主管" : "你"

        // 模式 A：挂接到已有工单或任务（--attach）
        if let attachTarget {
            let explicitScope = try a.value("scope").map(c.directory) ?? ""
            let envelope = InputEnvelope(
                text: bodyText,
                scope: explicitScope,
                referencedKnowledge: related,
                attachments: attachments
            )
            let markdown = envelope.composedRequestMarkdown()
            let engine = try c.engine()
            let resolvedTarget: ResolvedAttachTarget
            switch attachTarget {
            case .ticket(let id):
                resolvedTarget = .ticket(id)
            case .task(let id):
                resolvedTarget = .task(id)
            case .last:
                let searchScope = resolveAttachSearchScope(explicitScope: explicitScope, c: c)
                resolvedTarget = try resolveLastAttachTarget(engine: engine, targetScope: searchScope)
            }
            switch resolvedTarget {
            case .ticket(let ticketID):
                try engine.attach(ticketID, text: markdown, by: by)
                let ticketTitle = try engine.store.ticket(ticketID)?.title ?? ""
                return Outcome(out: "已通过输入管道补充给 #\(ticketID)「\(ticketTitle)」：会无损送达执行终端。\n", changed: true)
            case .task(let taskID):
                guard let task = try engine.store.task(taskID) else {
                    throw SuperagentError("任务 A-\(taskID) 不存在")
                }
                let candidates = try engine.store.tickets(task: taskID).filter { $0.reviewOf == nil && $0.status != .stopped }
                let latestOpen = candidates.filter(\.isOpen).max { ($0.updatedAt, $0.id) < ($1.updatedAt, $1.id) }
                let latestDelivered = candidates.max { ($0.reportAt ?? $0.updatedAt, $0.id) < ($1.reportAt ?? $1.updatedAt, $1.id) }
                if let targetTicket = latestOpen ?? latestDelivered {
                    try engine.attach(targetTicket.id, text: markdown, by: by)
                    let ticketTitle = try engine.store.ticket(targetTicket.id)?.title ?? targetTicket.title
                    return Outcome(out: "已通过输入管道补充给 #\(targetTicket.id)「\(ticketTitle)」：会无损送达执行终端。\n", changed: true)
                }
                let fallbackItem = try makeFallbackTaskItemText(
                    markdown: markdown,
                    inlineText: inlineText,
                    explicitTitle: explicitTitle,
                    environment: c.env
                )
                let added = try engine.addItems(taskID, [fallbackItem], by: by)
                let ord = added.first?.ord ?? 1
                return Outcome(out: "任务 \(task.label)「\(task.title)」尚无工单，已通过输入管道追加为第 \(ord) 项清单。\n", changed: true)
            }
        }

        // 模式 B：直接投入「我的工作」新建任务（默认）
        let scope = try resolveInputScope(explicitScope: a.value("scope"), c: c)
        let title = deriveInputTitle(
            explicitTitle: explicitTitle,
            inlineText: inlineText,
            pipedText: cleanPiped,
            attachments: attachments
        )
        let explicitItems = a.values["item"] ?? []
        let itemPreviewTexts = explicitItems.isEmpty ? [title] : explicitItems
        let engine = try c.engine()

        let explicitTo = try a.value("to").map { try resolveInputAssignee(engine, $0, flag: "--to") }
        if let (_, role) = explicitTo, let role, role.edits, scope.isEmpty {
            throw SuperagentError("角色「\(role.name)」需要项目目录：请在 git 仓库目录下运行，或用 --scope 指定项目目录")
        }

        let isAuto = a.flags.contains("auto")
        var suggestions: [Int: String] = [:]
        for (idx, itemText) in itemPreviewTexts.enumerated() {
            let inferred = inferInputRole(
                itemText: itemText,
                leadText: inlineText.isEmpty ? explicitTitle : inlineText,
                pipedText: cleanPiped,
                attachments: attachments,
                scope: scope
            )
            if try engine.store.role(inferred) != nil {
                suggestions[idx + 1] = inferred
            }
        }

        let effectiveRelated: [KnowledgeRef]
        if related.isEmpty, !scope.isEmpty {
            let pinnedViews = (try? engine.knowledgeViews(scope: scope, pinnedOnly: true, limit: 5)) ?? []
            var autoRefs: [KnowledgeRef] = []
            for v in pinnedViews.prefix(5) {
                let ref: KnowledgeRef = v.entry.taskID.map(KnowledgeRef.task) ?? .knowledge(v.entry.id)
                if !autoRefs.contains(ref) {
                    autoRefs.append(ref)
                }
            }
            effectiveRelated = autoRefs
        } else {
            effectiveRelated = related
        }

        let envelope = InputEnvelope(
            text: bodyText,
            scope: scope,
            referencedKnowledge: effectiveRelated,
            attachments: attachments,
            autoAssign: isAuto || explicitTo != nil,
            mode: .splitTask
        )
        let requestMarkdown = envelope.composedRequestMarkdown()

        let task = try engine.createTask(
            .init(
                title: title,
                request: requestMarkdown,
                source: c.isRouter ? .router : .manual,
                scope: scope,
                items: explicitItems,
                suggestions: (explicitTo == nil && !isAuto) ? suggestions : [:],
                priority: priority,
                related: effectiveRelated,
                by: by
            )
        )

        let createdItems = try engine.store.items(task.id)
        var out = "已加入「我的工作」：\(task.label)「\(task.title)」，\(createdItems.count) 项"
        if !attachments.isEmpty {
            out += "（附带 \(attachments.count) 份材料）"
        }
        if !effectiveRelated.isEmpty {
            out += "（已关联经验 \(effectiveRelated.map(\.label).joined(separator: "、"))）"
        }

        if let (to, role) = explicitTo {
            let allocations = createdItems.map { SuperagentEngine.Allocation(ord: $0.ord, to: to) }
            let tickets = try engine.assign(task.id, allocations, oneTicket: true, by: by)
            if to == .you {
                out += "，全部标为你的。\n"
            } else {
                out += "，已交给「\(to.label)」：\(formatInputTicketsPhrase(tickets, role: role))。\n"
            }
        } else if isAuto {
            var allocations: [SuperagentEngine.Allocation] = []
            for item in createdItems {
                let preferred = suggestions[item.ord] ?? Role.assistant
                let roleName: String
                if try engine.store.role(preferred) != nil {
                    roleName = preferred
                } else if !scope.isEmpty, try engine.store.role(Role.developer) != nil {
                    roleName = Role.developer
                } else {
                    roleName = try engine.store.roles().first(where: { !$0.edits || !scope.isEmpty })?.name ?? Role.assistant
                }
                allocations.append(.init(ord: item.ord, to: .agent(role: roleName)))
            }
            let tickets = try engine.assign(task.id, allocations, oneTicket: true, by: by)
            out += "，已自动派单：\(try formatAutoTicketsPhrase(tickets, engine: engine))。\n"
        } else {
            out += "，去定谁来做。\n"
        }
        return Outcome(out: out, changed: true)
    }

    // MARK: - 内部辅助

    private enum AttachTarget: Equatable {
        case ticket(Int64)
        case task(Int64)
        case last
    }

    private enum ResolvedAttachTarget: Equatable {
        case ticket(Int64)
        case task(Int64)
    }

    private static func parseAttachTarget(_ raw: String, _ command: String) throws -> AttachTarget {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else {
            throw CLIError.usage("--attach 要写工单号（如 #35 或 35）、任务号（如 A-28）或 last", command: command)
        }
        let lower = s.lowercased()
        if lower == "last" || lower == "latest" || lower == "@last" || lower == "@latest" {
            return .last
        }
        if lower.hasPrefix("a") {
            guard let id = WorkTask.parseID(s) else {
                throw CLIError.usage("--attach 任务号要写成 A-28 或 a28：\(raw)", command: command)
            }
            return .task(id)
        }
        guard let id = parseTicketID(s) else {
            throw CLIError.usage("--attach 要写工单号（如 #35 或 35）、任务号（如 A-28）或 last：\(raw)", command: command)
        }
        return .ticket(id)
    }

    private static func resolveAttachSearchScope(explicitScope: String, c: Context) -> String {
        if !explicitScope.isEmpty { return explicitScope }
        guard let resolvedCwd = resolve(c.cwd, cwd: "/") else { return "" }
        let rawHome = FileManager.default.homeDirectoryForCurrentUser.path
        let home = resolve(rawHome, cwd: "/") ?? URL(fileURLWithPath: rawHome).standardizedFileURL.path
        if resolvedCwd == "/" || resolvedCwd == home { return "" }
        let rawTfaHome = SuperagentPaths.home(environment: c.env).path
        let tfaHome = resolve(rawTfaHome, cwd: "/") ?? URL(fileURLWithPath: rawTfaHome).standardizedFileURL.path
        let defaultDotTfa = home + "/.tfa"
        for excluded in [tfaHome, defaultDotTfa] where !excluded.isEmpty {
            if resolvedCwd == excluded || resolvedCwd.hasPrefix(excluded + "/") {
                return ""
            }
        }
        return resolvedCwd
    }

    private static func pathMatchesScope(_ candidatePath: String, scope: String) -> Bool {
        guard !candidatePath.isEmpty, !scope.isEmpty else { return false }
        return candidatePath == scope || scope.hasPrefix(candidatePath + "/") || candidatePath.hasPrefix(scope + "/")
    }

    private static func resolveLastAttachTarget(engine: SuperagentEngine, targetScope: String) throws -> ResolvedAttachTarget {
        let openTickets = try engine.store.tickets(endedLimit: 0).filter { $0.isOpen && $0.reviewOf == nil }
        if !targetScope.isEmpty {
            let scopedTickets = openTickets.filter {
                pathMatchesScope($0.repo, scope: targetScope) || pathMatchesScope($0.dir, scope: targetScope)
            }
            if let best = scopedTickets.max(by: { ($0.updatedAt, $0.id) < ($1.updatedAt, $1.id) }) {
                return .ticket(best.id)
            }
        }
        if let globalBestTicket = openTickets.max(by: { ($0.updatedAt, $0.id) < ($1.updatedAt, $1.id) }) {
            return .ticket(globalBestTicket.id)
        }

        let openTasks = try engine.store.tasks(endedLimit: 0).filter { $0.isOpen && $0.syncState != "claimable" }
        if !targetScope.isEmpty {
            let scopedTasks = openTasks.filter { pathMatchesScope($0.scope, scope: targetScope) }
            if let bestTask = scopedTasks.max(by: { ($0.updatedAt, $0.id) < ($1.updatedAt, $1.id) }) {
                return .task(bestTask.id)
            }
        }
        if let globalBestTask = openTasks.max(by: { ($0.updatedAt, $0.id) < ($1.updatedAt, $1.id) }) {
            return .task(globalBestTask.id)
        }

        throw SuperagentError("当前没有可追投的活跃工单或任务")
    }

    private static func parseInputPriority(_ s: String, _ command: String) throws -> TaskPriority {
        switch s {
        case "高", "high": return .high
        case "中", "medium": return .medium
        case "低", "low": return .low
        default: throw CLIError.usage("--priority 只能是 高|中|低：\(s)", command: command)
        }
    }

    private static func resolveInputAssignee(_ engine: SuperagentEngine, _ name: String, flag: String) throws -> (Assignee, Role?) {
        if name == "你" { return (.you, nil) }
        guard let role = try engine.store.role(name) else {
            throw SuperagentError("\(flag) 里没有角色「\(name)」：写「你」或下面的角色名。\n" + (try Views.roles(engine)).trimmingCharacters(in: .newlines))
        }
        return (.agent(role: role.name), role)
    }

    /// 去除首尾纯换行符，保留每行缩进与全部内部换行。
    private static func trimOuterNewlines(_ text: String) -> String {
        var start = text.startIndex
        var end = text.endIndex
        while start < end && text[start].isNewline {
            start = text.index(after: start)
        }
        while end > start && text[text.index(before: end)].isNewline {
            end = text.index(before: end)
        }
        return String(text[start..<end])
    }

    /// 智能标题推导：优先 `--title` → `inlineText` 首行 → `pipedText` 首行有效文字 → 第一个附件名。
    private static func deriveInputTitle(
        explicitTitle: String,
        inlineText: String,
        pipedText: String?,
        attachments: [InputAttachment]
    ) -> String {
        if !explicitTitle.isEmpty {
            return clipTitle(firstMeaningfulLine(explicitTitle) ?? explicitTitle)
        }
        if !inlineText.isEmpty, let first = firstMeaningfulLine(inlineText) {
            return clipTitle(first)
        }
        if let pipedText, let first = firstMeaningfulLine(pipedText) {
            return clipTitle(first)
        }
        if let firstFile = attachments.first {
            return clipTitle("处理 \(firstFile.name)")
        }
        return "处理管道输入"
    }

    private static func firstMeaningfulLine(_ text: String) -> String? {
        for rawLine in text.split(whereSeparator: \.isNewline) {
            var s = rawLine.trimmingCharacters(in: .whitespaces)
            if s.isEmpty || s.hasPrefix("```") { continue }
            if let r = s.range(of: #"^(#{1,6}\s+|[-*•]\s+|\d+[.、)]\s*)"#, options: .regularExpression) {
                s.removeSubrange(r)
            }
            s = s.trimmingCharacters(in: .whitespaces)
            if !s.isEmpty { return s }
        }
        return nil
    }

    private static func clipTitle(_ raw: String) -> String {
        let one = raw.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        if one.count <= WorkTask.maxTitle { return one }
        return String(one.prefix(WorkTask.maxTitle - 1)) + "…"
    }

    /// 项目目录自动推导：优先显式 `--scope`；未传时若 `c.cwd` 在 git 仓库内且不在家目录 / 根目录 / `~/.tfa` 内，默认使用 `c.cwd`。
    private static func resolveInputScope(explicitScope: String?, c: Context) throws -> String {
        if let explicitScope {
            let trimmed = explicitScope.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return "" }
            return try c.directory(trimmed)
        }
        guard let resolvedCwd = resolve(c.cwd, cwd: "/") else { return "" }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolvedCwd, isDirectory: &isDir), isDir.boolValue else {
            return ""
        }
        let rawHome = FileManager.default.homeDirectoryForCurrentUser.path
        let home = resolve(rawHome, cwd: "/") ?? URL(fileURLWithPath: rawHome).standardizedFileURL.path
        if resolvedCwd == "/" || resolvedCwd == home {
            return ""
        }
        let rawTfaHome = SuperagentPaths.home(environment: c.env).path
        let tfaHome = resolve(rawTfaHome, cwd: "/") ?? URL(fileURLWithPath: rawTfaHome).standardizedFileURL.path
        let defaultDotTfa = home + "/.tfa"
        for excluded in [tfaHome, defaultDotTfa] where !excluded.isEmpty {
            if resolvedCwd == excluded || resolvedCwd.hasPrefix(excluded + "/") {
                return ""
            }
        }
        return KnownProjects.gitRoot(resolvedCwd) ? resolvedCwd : ""
    }

    /// 角色启发式：没有合法项目目录时一律交给常驻「助理」；有项目目录时按修改/修复/报错/diff/代码附件信号区分「开发」与「助理」。
    private static func inferInputRole(
        itemText: String,
        leadText: String,
        pipedText: String?,
        attachments: [InputAttachment],
        scope: String
    ) -> String {
        guard !scope.isEmpty else { return Role.assistant }

        let primary = (itemText + " " + leadText).lowercased()
        let editVerbs = [
            "修改", "改一下", "改成", "修复", "修一下", "修报错", "修bug", "修 bug",
            "实现", "新增", "添加", "加上", "补上", "重构", "删除", "移除", "升级", "迁移", "适配",
            "fix", "implement", "refactor"
        ]
        if editVerbs.contains(where: { primary.contains($0) }) {
            return Role.developer
        }

        let readOnlyHints = [
            "查一下", "查查", "调研", "竞品", "搜索", "总结", "汇总", "解释", "是什么", "审查", "review", "只读"
        ]
        if readOnlyHints.contains(where: { primary.contains($0) }) {
            return Role.assistant
        }

        let fullSample = (primary + "\n" + String((pipedText ?? "").prefix(2_000))).lowercased()
        let errorOrDiffSignals = [
            "报错", "崩溃", "异常", "失败", "编译", "构建", "单测",
            "traceback", "exception", "panic", "crash", "diff --git", "@@ -", "pytest", "xctest", "error:"
        ]
        if errorOrDiffSignals.contains(where: { fullSample.contains($0) }) {
            return Role.developer
        }

        let codeExts: Set<String> = [
            "swift", "py", "js", "ts", "tsx", "jsx", "go", "rs", "java", "kt", "c", "cpp", "h",
            "rb", "php", "sql", "sh", "html", "css", "patch", "diff"
        ]
        if attachments.contains(where: { codeExts.contains(URL(fileURLWithPath: $0.path).pathExtension.lowercased()) }) {
            return Role.developer
        }

        return Role.assistant
    }

    /// 当 `--attach A-N` 指向尚无工单的任务时，生成符合 `Item.maxText`（200 字）的清单项；若含多行或超长内容先落盘 inbox 零丢失。
    private static func makeFallbackTaskItemText(
        markdown: String,
        inlineText: String,
        explicitTitle: String,
        environment: [String: String]
    ) throws -> String {
        let singleLine = !markdown.contains("\n") && !markdown.contains("\r")
        if singleLine && markdown.count <= Item.maxText {
            return markdown
        }
        let att = try InputPipeStore.stageData(
            Data(markdown.utf8),
            preferredName: "task-followup.md",
            kind: .snippet,
            environment: environment
        )
        let head = firstMeaningfulLine(inlineText) ?? firstMeaningfulLine(explicitTitle) ?? firstMeaningfulLine(markdown) ?? "处理补充内容"
        let prefix = String(head.prefix(60))
        let composed = "\(prefix)（详见 \(att.path)）"
        return composed.count <= Item.maxText ? composed : String(composed.prefix(Item.maxText))
    }

    private static func formatInputTicketsPhrase(_ tickets: [Ticket], role: Role?) -> String {
        guard !tickets.isEmpty else { return "没有建工单" }
        let ids = tickets.map { "#\($0.id)" }.joined(separator: "、")
        let target = role?.standing == true ? "交给常驻「\(role!.name)」，它空闲时送达" : "执行终端即将启动"
        return "工单 \(ids)，\(target)"
    }

    private static func formatAutoTicketsPhrase(_ tickets: [Ticket], engine: SuperagentEngine) throws -> String {
        guard !tickets.isEmpty else { return "没有建工单" }
        var parts: [String] = []
        for t in tickets {
            let role = try engine.store.role(t.role)
            let mode = role?.standing == true ? "常驻「\(t.role)」" : "「\(t.role)」执行终端即将启动"
            parts.append("#\(t.id)（\(mode)）")
        }
        return "工单 " + parts.joined(separator: "、")
    }
}
