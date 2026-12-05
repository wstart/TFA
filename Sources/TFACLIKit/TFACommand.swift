import Foundation
import SuperagentCore

/// `tfa` 的全部逻辑：解析参数 → 调 `SuperagentEngine`（写）或读视图 → 返回要打印的内容。
/// 不碰进程级状态（环境、cwd、stdin 由 main.swift 传入；打印、通知、退出码也由它处理），便于测试。
/// 输出给 LLM agent 读：短、中文、无歧义。
public enum TFACommand {
    public struct Outcome: Equatable {
        public var code: Int32 = 0
        public var out = ""
        public var err = ""
        /// 写入成功：main 发 Darwin 通知，App 立刻跑一轮 Pass。
        public var changed = false
    }

    /// `stdin`：管道 / heredoc 传入的文本；stdin 是终端或没有数据时返回 nil。只在缺少必需的长文本时才调用。
    public static func run(_ args: [String], env: [String: String], cwd: String, stdin: @escaping () -> String?) -> Outcome {
        let c = Context(env: env, cwd: cwd, stdin: stdin)
        do {
            return try dispatch(args[...], c)
        } catch CLIError.help(let command) {
            return Outcome(out: help(command))
        } catch CLIError.usage(let message, let command) {
            let lines = usageLines(command)
            let usage = lines.count == 1 ? "用法：\(lines[0])" : "用法：\n" + lines.map { "  " + $0 }.joined(separator: "\n")
            return Outcome(code: 2, err: "tfa: \(message)\n\(usage)\n")
        } catch let e as SuperagentError {
            return Outcome(code: 1, err: "tfa: \(e.message)\n")
        } catch {
            return Outcome(code: 1, err: "tfa: \(error)\n")
        }
    }

    struct Context {
        let env: [String: String]
        let cwd: String
        let stdin: () -> String?

        /// 每条命令开一个连接（CLI 是短进程）。`TFA_HOME` 取自传入的环境。
        func engine() throws -> SuperagentEngine {
            SuperagentEngine(store: try SuperagentStore(url: SuperagentPaths.home(environment: env).appendingPathComponent("superagent.db")))
        }

        /// 省略的长文本从 stdin 读；空白视为没有。
        func piped() -> String? {
            guard let s = stdin(), !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return s
        }

        /// 执行者命令的工单：`--ticket N`，否则 `$TFA_TICKET`；常驻角色的终端（`$TFA_AGENT`）里是它此刻在做的那张。
        func workerTicket(_ a: Args, _ command: String) throws -> Int64 {
            if let v = a.value("ticket") { return try ticketID(v, command) }
            if let agent = env["TFA_AGENT"], !agent.isEmpty, (env["TFA_TICKET"] ?? "").isEmpty {
                guard let id = try engine().currentTicket(agent: agent) else {
                    throw SuperagentError("这是常驻「\(agent)」的终端，会先后处理多张单：用 --ticket <id> 指明工单（消息开头 [TFA #id] 里的 id）")
                }
                return id
            }
            guard let v = env["TFA_TICKET"], !v.isEmpty else { throw SuperagentError("不在工单终端里（没有 TFA_TICKET）") }
            guard let id = parseTicketID(v) else { throw SuperagentError("TFA_TICKET 不是工单号：\(v)") }
            return id
        }

        /// 在执行终端里（工单终端或常驻角色的终端）。
        var inWorkerTerminal: Bool { !(env["TFA_TICKET"] ?? "").isEmpty || !(env["TFA_AGENT"] ?? "").isEmpty }

        /// 在主管终端里（App 启动主管时设 `TFA_ROLE=router`）。
        var isRouter: Bool { env["TFA_ROLE"] == "router" }

        /// 清单只由人改（注意事项 E-01 / H-01）：主管不能分配 / 勾 / 通过 / 打回 / 取消，执行终端连 task add 也不能。
        func requirePerson(_ command: String) throws {
            if isRouter { throw SuperagentError("主管不能用 tfa \(command)：谁来做由人在清单里决定，你只能在 tfa task add 里 --suggest") }
            try requireNotWorker(command)
        }

        func requireNotWorker(_ command: String) throws {
            if inWorkerTerminal { throw SuperagentError("执行终端不能用 tfa \(command)：只做自己的清单项，要新任务用 tfa handback") }
        }

        /// 绝对、解析过符号链接的已有目录。
        func directory(_ path: String) throws -> String {
            guard let p = resolve(path, cwd: cwd) else { throw SuperagentError("目录不存在：\(path)") }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: p, isDirectory: &isDir), isDir.boolValue else {
                throw SuperagentError("不是目录：\(path)")
            }
            return p
        }
    }

    enum CLIError: Error {
        /// 命令行本身不成立（未知命令 / 参数、缺参数、取值不合法）→ 退出码 2，附该子命令的用法。
        case usage(String, command: String)
        case help(String)
    }

    // MARK: - 分发

    private static func dispatch(_ args: ArraySlice<String>, _ c: Context) throws -> Outcome {
        guard let head = args.first else { return Outcome(out: help("")) }
        let rest = args.dropFirst()
        switch head {
        case "help", "-h", "--help": return Outcome(out: help(""))
        case "read": return try read(rest, c)
        case "route":
            guard let sub = rest.first else { throw CLIError.usage("缺少子命令（accept / attach / stop / ignore）", command: "route") }
            let more = rest.dropFirst()
            switch sub {
            case "accept": return try accept(more, c)
            case "attach": return try attach(more, c)
            case "stop": return try stop(more, c)
            case "ignore": return try ignore(more, c)
            case "-h", "--help": throw CLIError.help("route")
            default: throw CLIError.usage("未知的子命令 route \(sub)", command: "route")
            }
        case "request-status": return try requestStatus(rest, c)
        case "retry": return try retry(rest, c)
        case "eval":
            guard let sub = rest.first else { throw CLIError.usage("缺少子命令 decide", command: "eval") }
            switch sub {
            case "decide": return try decide(rest.dropFirst(), c)
            case "-h", "--help": throw CLIError.help("eval")
            default: throw CLIError.usage("未知的子命令 eval \(sub)", command: "eval")
            }
        case "role":
            guard let sub = rest.first else { throw CLIError.usage("缺少子命令 set", command: "role") }
            switch sub {
            case "set": return try setRole(rest.dropFirst(), c)
            case "-h", "--help": throw CLIError.help("role")
            default: throw CLIError.usage("未知的子命令 role \(sub)", command: "role")
            }
        case "ack": return try ack(rest, c)
        case "report": return try report(rest, c)
        case "handback": return try handback(rest, c)
        case "in": return try inputPipe(rest, c)
        case "task": return try task(rest, c)
        case "kb": return try kb(rest, c)
        case "org": return try org(rest, c)
        default:
            return Outcome(code: 2, err: "tfa: 未知命令 \(head)\n\n" + help(""))
        }
    }

    // MARK: - 读

    private static func read(_ args: ArraySlice<String>, _ c: Context) throws -> Outcome {
        let a = try parse(args, "read", values: ["ticket"])
        let resource = a.positional.first
        if resource != "ticket", a.positional.count > 1 { throw CLIError.usage("多余的参数：\(a.positional.dropFirst().joined(separator: " "))", command: "read") }
        switch resource {
        case nil:
            // 执行终端里读本工单；主管读概览。
            if a.value("ticket") != nil || c.inWorkerTerminal {
                return Outcome(out: try Views.ticket(c.engine(), c.workerTicket(a, "read"), env: c.env))
            }
            return Outcome(out: try Views.overview(c.engine()))
        case "ticket":
            guard a.positional.count <= 2 else { throw CLIError.usage("多余的参数：\(a.positional.dropFirst(2).joined(separator: " "))", command: "read") }
            let id: Int64
            if a.positional.count == 2 {
                id = try ticketID(a.positional[1], "read")
            } else if a.value("ticket") != nil || c.inWorkerTerminal {
                id = try c.workerTicket(a, "read")
            } else {
                throw CLIError.usage("缺少工单号", command: "read")
            }
            return Outcome(out: try Views.ticket(c.engine(), id, env: c.env))
        case "candidates": return Outcome(out: try Views.candidates(c.engine()))
        case "rules": return Outcome(out: try Views.rules(c.engine()))
        case "roles": return Outcome(out: try Views.roles(c.engine()))
        case "projects": return Outcome(out: KnownProjects.render(KnownProjects.list(env: c.env)))
        default:
            throw CLIError.usage("未知的资源 \(resource!)（可用：ticket、candidates、rules、roles、projects）", command: "read")
        }
    }

    // MARK: - 主管

    private static func accept(_ args: ArraySlice<String>, _ c: Context) throws -> Outcome {
        let cmd = "route accept"
        let a = try parse(args, cmd, values: ["title", "request", "dir", "note", "trigger", "role"], flags: ["no-worktree"])
        try noPositional(a, cmd)
        guard let title = a.value("title") else { throw CLIError.usage("缺少 --title（工单标题）", command: cmd) }
        let trigger = a.value("trigger").map(triggerID)
        // 接候选时请求原文和目录可以省略（沿用候选的）。
        let request = a.value("request") ?? (trigger == nil ? c.piped() : nil)
        guard request != nil || trigger != nil else { throw CLIError.usage("缺少 --request（请求原文；也可从 stdin 传入）", command: cmd) }
        let engine = try c.engine()
        // 没写 --role 是旧用法：按「开发」接。
        let role = try a.value("role").map { name -> Role in
            guard let r = try engine.store.role(name) else {
                throw SuperagentError("没有角色「\(name)」。\n" + (try Views.roles(engine)).trimmingCharacters(in: .newlines))
            }
            return r
        }
        let repo: String
        if role?.standing == true {
            // 常驻角色在自己的目录里干活：--dir 只说明问的是哪个项目，可以不给。
            repo = try a.value("dir").map(c.directory) ?? ""
        } else {
            repo = try a.value("dir").map(c.directory) ?? (trigger == nil ? c.directory(c.cwd) : "")
            // 执行者全部放行：家目录 / 根目录不是项目。直接把 TFA 已知的项目目录给主管，让它按名字选。
            let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
            if repo == home || repo == "/" {
                var message = "不能在\(repo == "/" ? "根目录" : "家目录")开工单：用 --dir 指定项目目录。"
                if role == nil { message += "不改文件的事（查资料、问答）交给常驻角色：--role \(Role.assistant)，不需要目录。" }
                throw SuperagentError(message + "\n" + KnownProjects.render(KnownProjects.list(env: c.env)).trimmingCharacters(in: .newlines))
            }
        }
        let existed = try trigger.flatMap { try engine.store.trigger($0)?.ticketID } != nil
        let t = try engine.accept(.init(title: title, request: request ?? "", repo: repo, role: role?.name ?? Role.developer,
                                        note: a.value("note") ?? "", worktree: a.flags.contains("no-worktree") ? false : nil,
                                        triggerID: trigger))
        if existed, let trigger { return Outcome(out: "候选 \(trigger) 已经接过单：#\(t.id)「\(t.title)」，没有重复建单。\n") }
        let target = role?.standing == true ? "交给常驻「\(t.role)」，它空闲时送达" : "执行终端即将启动"
        let who = t.role == Role.developer ? "" : "（\(t.role)）"
        return Outcome(out: "已接单 #\(t.id)「\(t.title)」\(who)：\(target)。\n", changed: true)
    }

    private static func attach(_ args: ArraySlice<String>, _ c: Context) throws -> Outcome {
        let cmd = "route attach"
        let a = try parse(args, cmd, values: ["request"])
        let id = try ticketID(onePositional(a, cmd, "工单号"), cmd)
        guard let text = a.value("request") ?? c.piped() else { throw CLIError.usage("缺少 --request（要转达的原文；也可从 stdin 传入）", command: cmd) }
        let engine = try c.engine()
        let wasOpen = try engine.store.ticket(id)?.isOpen ?? true
        try engine.attach(id, text: text)
        return Outcome(out: "已转达给 \(try name(engine, id))\(wasOpen ? "" : "（工单已重新打开）")：会送进它的执行终端。\n", changed: true)
    }

    private static func stop(_ args: ArraySlice<String>, _ c: Context) throws -> Outcome {
        let cmd = "route stop"
        let a = try parse(args, cmd, values: ["reason"])
        let id = try ticketID(onePositional(a, cmd, "工单号"), cmd)
        let engine = try c.engine()
        try engine.stop(id, by: "主管", reason: a.value("reason") ?? "")
        return Outcome(out: "已停止 \(try name(engine, id))。\n", changed: true)
    }

    private static func ignore(_ args: ArraySlice<String>, _ c: Context) throws -> Outcome {
        let cmd = "route ignore"
        let a = try parse(args, cmd, values: ["trigger", "reason"])
        try noPositional(a, cmd)
        guard let trigger = a.value("trigger").map(triggerID) else { throw CLIError.usage("缺少 --trigger（候选号，如 t3）", command: cmd) }
        guard let reason = a.value("reason") else { throw CLIError.usage("缺少 --reason（不接的原因）", command: cmd) }
        try c.engine().ignore(trigger: trigger, reason: reason)
        return Outcome(out: "已忽略候选 \(trigger)。\n", changed: true)
    }

    private static func requestStatus(_ args: ArraySlice<String>, _ c: Context) throws -> Outcome {
        let cmd = "request-status"
        let a = try parse(args, cmd)
        let id = try ticketID(onePositional(a, cmd, "工单号"), cmd)
        let engine = try c.engine()
        try engine.requestStatus(id)
        return Outcome(out: "已请 \(try name(engine, id))回报状态。\n", changed: true)
    }

    private static func retry(_ args: ArraySlice<String>, _ c: Context) throws -> Outcome {
        let cmd = "retry"
        let a = try parse(args, cmd, flags: ["force"])
        let id = try ticketID(onePositional(a, cmd, "工单号"), cmd)
        let engine = try c.engine()
        try engine.retry(id, by: "主管", force: a.flags.contains("force"))
        return Outcome(out: "已重试 \(try name(engine, id))：会重新派给执行终端。\n", changed: true)
    }

    private static func decide(_ args: ArraySlice<String>, _ c: Context) throws -> Outcome {
        let cmd = "eval decide"
        let a = try parse(args, cmd, values: ["trigger", "version", "rule", "decision", "title", "reason"], repeatable: ["rule"])
        try noPositional(a, cmd)
        guard let trigger = a.value("trigger").map(triggerID) else { throw CLIError.usage("缺少 --trigger（候选号，如 t3）", command: cmd) }
        guard let version = a.value("version") else { throw CLIError.usage("缺少 --version（tfa read rules 里的规则版本）", command: cmd) }
        var verdicts: [String: RuleVerdict] = [:]
        for raw in a.values["rule"] ?? [] {
            let parts = raw.split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2, !parts[0].isEmpty, let v = RuleVerdict(rawValue: parts[1]) else {
                throw CLIError.usage("--rule 要写成 规则id=match|no_match|requires_design_decision：\(raw)", command: cmd)
            }
            guard verdicts.updateValue(v, forKey: parts[0]) == nil else { throw CLIError.usage("规则 \(parts[0]) 判断了两次", command: cmd) }
        }
        let accept: Bool
        switch a.value("decision") {
        case "accept": accept = true
        case "ignore": accept = false
        case nil: throw CLIError.usage("缺少 --decision accept|ignore", command: cmd)
        case let d?: throw CLIError.usage("--decision 只能是 accept 或 ignore：\(d)", command: cmd)
        }
        guard let reason = a.value("reason") else { throw CLIError.usage("缺少 --reason（一句研判理由）", command: cmd) }
        let engine = try c.engine()
        let ticket = try engine.decide(.init(triggerID: trigger, version: version, verdicts: verdicts, accept: accept,
                                             title: a.value("title") ?? "", reason: reason))
        guard accept else { return Outcome(out: "已忽略候选 \(trigger)。\n", changed: true) }
        // 研判通过（第 2 期）：自动接单 → 建任务并把清单项交给规则的角色；只观察 → 只记「本会接单」，人在清单设置里标注。
        // 任务号在决定记录里（工单建不出时也有）。
        let decision = try engine.store.decisions().first { $0.triggerID == trigger }
        if let t = ticket {
            guard let taskID = t.taskID else { return Outcome(out: "已接单 #\(t.id)「\(t.title)」（规则研判通过）：执行终端即将启动。\n", changed: true) }
            return Outcome(out: "已接单：任务 A-\(taskID) 已加入清单，清单项交给「\(t.role)」（工单 #\(t.id)）。\n", changed: true)
        }
        // 工单没建成（角色要目录而候选目录不合法）：任务已建、清单项留在待分配。
        if let taskID = try decision?.taskID ?? engine.store.tasks(endedLimit: 0).first(where: { $0.sourceRef == trigger })?.id {
            return Outcome(out: "任务 A-\(taskID) 已加入清单，等人定谁来做（工单没建成，原因见 tfa task show A-\(taskID)）。\n", changed: true)
        }
        let ref = decision.map { "决定 d\($0.id)" } ?? "候选 \(trigger)"
        return Outcome(out: "只观察：记为「本会接单」（\(ref)），不执行；人在清单设置里标注判断是否正确。\n", changed: true)
    }

    private static func setRole(_ args: ArraySlice<String>, _ c: Context) throws -> Outcome {
        let cmd = "role set"
        let a = try parse(args, cmd, values: ["name", "scope", "behavior"], flags: ["per-ticket", "edits", "review"])
        try noPositional(a, cmd)
        guard let name = a.value("name") else { throw CLIError.usage("缺少 --name（角色名称）", command: cmd) }
        guard let scope = a.value("scope") else { throw CLIError.usage("缺少 --scope（一句话：这个角色接什么任务）", command: cmd) }
        guard let behavior = a.value("behavior") ?? c.piped() else {
            throw CLIError.usage("缺少 --behavior（主要行为；也可从 stdin 传入）", command: cmd)
        }
        let role = Role(name: name, scope: scope, behavior: behavior, standing: !a.flags.contains("per-ticket"),
                        edits: a.flags.contains("edits"), review: a.flags.contains("review"))
        let r = try c.engine().setRole(role, by: "主管")
        return Outcome(out: "已\(r.created ? "新建" : "更新")角色「\(r.role.name)」（\(r.role.traits)）。接单用 tfa route accept --role \(r.role.name) …\n",
                       changed: true)
    }

    // MARK: - 执行者

    private static func ack(_ args: ArraySlice<String>, _ c: Context) throws -> Outcome {
        let a = try parse(args, "ack", values: ["ticket"])
        let text = a.positional.joined(separator: " ")
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CLIError.usage("缺少确认内容：一句话说清在改什么、预期结果", command: "ack")
        }
        let id = try c.workerTicket(a, "ack")
        let first = try c.engine().ack(id, text: text)
        return first ? Outcome(out: "已确认。\n", changed: true) : Outcome(out: "已确认过，不再重复。\n")
    }

    private static func report(_ args: ArraySlice<String>, _ c: Context) throws -> Outcome {
        let cmd = "report"
        let a = try parse(args, cmd, values: ["ticket", "state", "summary", "ask", "report", "item"])
        try noPositional(a, cmd)
        guard let raw = a.value("state") else { throw CLIError.usage("缺少 --state", command: cmd) }
        guard let state = ReportState(rawValue: raw) else {
            throw CLIError.usage("--state 只能是 progress|ready|blocked|failed|dropped：\(raw)", command: cmd)
        }
        guard let rawSummary = a.value("summary") ?? c.piped(),
              !rawSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CLIError.usage("缺少 --summary（摘要结果；多行 Markdown 也可省略 --summary 用 <<'EOF' 从标准输入传入）", command: cmd)
        }
        let summary: String
        if a.value("summary") != nil {
            summary = rawSummary
        } else if rawSummary.hasSuffix("\r\n") {
            summary = String(rawSummary.dropLast(2))
        } else if rawSummary.hasSuffix("\n") {
            summary = String(rawSummary.dropLast())
        } else {
            summary = rawSummary
        }
        // 工作清单：勾掉任务里的第 n 项（`Item.ord`）；项不归这张工单时由引擎报错（注意事项 D-01）。
        let item = try a.value("item").map { v -> Int in
            guard let n = Int(v), n > 0 else { throw CLIError.usage("--item 要写清单项序号（整数，从 1 起）：\(v)", command: cmd) }
            return n
        }
        let id = try c.workerTicket(a, cmd)
        let path = try a.value("report").map { p -> String in
            guard let r = resolve(p, cwd: c.cwd) else { throw SuperagentError("报告文件不存在：\(p)") }
            return r
        }
        let ask = a.value("ask")
        let engine = try c.engine()
        try engine.report(id, .init(state: state, summary: summary, ask: ask, reportPath: path, item: item))
        let asked = !(ask ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let tail = state == .dropped ? "：工单已结束，停止工作。" : asked ? "，问题会转给人。" : "。"
        var out = "已回报 \(state.rawValue)\(item.map { "（第 \($0) 项）" } ?? "")\(tail)"
        if state != .dropped {
            let pending = (try? engine.store.undelivered(id)) ?? []
            if !pending.isEmpty {
                let payloadURL = (try? InputPipeStore.writeTicketInputPayload(ticketID: id, inputs: pending, environment: c.env))
                    ?? SuperagentPaths.ticketPipeDir(id, environment: c.env).appendingPathComponent("input-\(pending.last!.id).md")
                out += "\n注意：本工单有 \(pending.count) 条新跟进消息待处理（完整内容：\(payloadURL.path)），请立即读取并继续处理后再提交最终回报。"
            }
        }
        return Outcome(out: out + "\n", changed: true)
    }

    private static func handback(_ args: ArraySlice<String>, _ c: Context) throws -> Outcome {
        let cmd = "handback"
        let a = try parse(args, cmd, values: ["ticket", "reason", "request", "item"])
        try noPositional(a, cmd)
        guard let reason = a.value("reason") else { throw CLIError.usage("缺少 --reason（一句退回原因）", command: cmd) }
        guard let request = a.value("request") ?? c.piped() else {
            throw CLIError.usage("缺少 --request（要退回的请求原文；也可从 stdin 传入）", command: cmd)
        }
        // 工作清单 4A：退回绑定本工单的第 n 项（只剩一项没完成时可省略）；项不归这张工单时由引擎报错。
        let item = try a.value("item").map { v -> Int in
            guard let n = Int(v), n > 0 else { throw CLIError.usage("--item 要写清单项序号（整数，从 1 起）：\(v)", command: cmd) }
            return n
        }
        let id = try c.workerTicket(a, cmd)
        // 属于任务的工单退回 → 新任务 A-N 等人分配（注意事项 C-08）；其余 → 主管的候选 tN。
        let r = try c.engine().handback(id, request: request, reason: reason, item: item)
        guard r.ref.hasPrefix("A-") else { return Outcome(out: "已退回：候选 \(r.ref)，由主管决定是否接单；不要在本工单里做它。\n", changed: true) }
        guard let ord = r.itemOrd else { return Outcome(out: "已退回：成为新任务 \(r.ref)，等人定谁来做；不要在本工单里做它。\n", changed: true) }
        var out = "已退回：成为新任务 \(r.ref)，等人定谁来做；第 \(ord) 项等它完成后自动勾掉，不要在本工单里做它。"
        out += r.ticketEnded ? "本工单没有剩下的项，已结束，停止工作。\n" : "你剩下的是\(SuperagentEngine.ordLabel(r.remaining))，继续做。\n"
        return Outcome(out: out, changed: true)
    }

    // MARK: - 参数

    struct Args {
        var positional: [String] = []
        var values: [String: [String]] = [:]
        var flags: Set<String> = []
        func value(_ name: String) -> String? { values[name]?.last }
    }

    /// `--flag 值` 和 `--flag=值`；值总是取下一个参数（可以以 - 开头）；`--` 之后全是位置参数。
    static func parse(_ args: ArraySlice<String>, _ command: String, values valued: Set<String> = [],
                      flags: Set<String> = [], repeatable: Set<String> = []) throws -> Args {
        var a = Args()
        var i = args.startIndex
        var positionalOnly = false
        while i < args.endIndex {
            let arg = args[i]
            i += 1
            if positionalOnly || (!arg.hasPrefix("--") && arg != "-h") { a.positional.append(arg); continue }
            if arg == "--" { positionalOnly = true; continue }
            if arg == "-h" || arg == "--help" { throw CLIError.help(command) }
            var name = String(arg.dropFirst(2))
            var inline: String?
            if let eq = name.firstIndex(of: "=") {
                inline = String(name[name.index(after: eq)...])
                name = String(name[..<eq])
            }
            if flags.contains(name) {
                guard inline == nil else { throw CLIError.usage("--\(name) 不带值", command: command) }
                a.flags.insert(name)
            } else if valued.contains(name) {
                let value: String
                if let inline {
                    value = inline
                } else {
                    guard i < args.endIndex else { throw CLIError.usage("--\(name) 缺少值", command: command) }
                    value = args[i]
                    i += 1
                }
                if a.values[name] != nil, !repeatable.contains(name) { throw CLIError.usage("--\(name) 只能给一次", command: command) }
                a.values[name, default: []].append(value)
            } else {
                throw CLIError.usage("未知参数 --\(name)", command: command)
            }
        }
        return a
    }

    static func noPositional(_ a: Args, _ command: String) throws {
        guard a.positional.isEmpty else { throw CLIError.usage("多余的参数：\(a.positional.joined(separator: " "))", command: command) }
    }

    static func onePositional(_ a: Args, _ command: String, _ what: String) throws -> String {
        guard let first = a.positional.first else { throw CLIError.usage("缺少\(what)", command: command) }
        guard a.positional.count == 1 else { throw CLIError.usage("多余的参数：\(a.positional.dropFirst().joined(separator: " "))", command: command) }
        return first
    }

    /// `12` 或 `#12`。
    static func parseTicketID(_ s: String) -> Int64? {
        let digits = s.hasPrefix("#") ? String(s.dropFirst()) : s
        guard let id = Int64(digits), id > 0 else { return nil }
        return id
    }

    private static func ticketID(_ s: String, _ command: String) throws -> Int64 {
        guard let id = parseTicketID(s) else { throw CLIError.usage("工单号要写成数字：\(s)", command: command) }
        return id
    }

    /// `t3`；只写数字时补上 t。
    static func triggerID(_ s: String) -> String {
        !s.isEmpty && s.allSatisfy(\.isNumber) ? "t" + s : s
    }

    /// 绝对、解析过符号链接的路径；不存在 → nil。相对路径按 `cwd` 解析。
    static func resolve(_ path: String, cwd: String) -> String? {
        let expanded = (path as NSString).expandingTildeInPath
        let absolute = expanded.hasPrefix("/") ? expanded : (cwd as NSString).appendingPathComponent(expanded)
        guard let p = realpath(absolute, nil) else { return nil }
        defer { free(p) }
        return String(cString: p)
    }

    private static func name(_ engine: SuperagentEngine, _ id: Int64) throws -> String {
        "#\(id)「\(try engine.store.ticket(id)?.title ?? "")」"
    }

    // MARK: - 用法

    private struct Entry {
        let command: String
        let usage: String
        let about: String
        let worker: Bool
        /// 只给人（清单里的决定）：主管终端和执行终端里会被拒绝（注意事项 E-01）。
        var person = false
    }

    private static let entries: [Entry] = [
        Entry(command: "read", usage: "tfa read", about: "概览：任务（需要你 / 进行中 / 待分配）→ 需要你的工单 → 其他打开的工单 → 待决定的候选", worker: false),
        Entry(command: "read ticket", usage: "tfa read ticket [<id>]", about: "工单详情：原始请求、所属任务和它负责的清单项、全部消息、最新回报、时间线", worker: false),
        Entry(command: "read candidates", usage: "tfa read candidates", about: "待决定的候选（退回 / 定时 / 推断），附接单或研判命令", worker: false),
        Entry(command: "read rules", usage: "tfa read rules", about: "接单模式、规则版本、启用的规则", worker: false),
        Entry(command: "read roles", usage: "tfa read roles", about: "现有角色：各自接什么、运行方式、主要行为。接单前按它选 --role", worker: false),
        Entry(command: "read projects", usage: "tfa read projects", about: "TFA 已知的项目目录（各终端所在目录 + 工作区项目），人没说目录时按名字选", worker: false),
        Entry(command: "route accept",
              usage: "tfa route accept --title T --role 角色 [--request 原文] [--dir 目录] [--note 备注] [--no-worktree] [--trigger tN]",
              about: "按角色接单：常驻角色交给它的终端（--dir 可省略）；每单角色启动新的执行终端（--dir 默认当前目录）。接候选（--trigger）时可省略 --request / --dir", worker: false),
        Entry(command: "route attach", usage: "tfa route attach <id> [--request 原文]", about: "把人的明确请求转达给已有工单", worker: false),
        Entry(command: "route stop", usage: "tfa route stop <id> [--reason 原因]", about: "停止工单（只在人明确要求时）", worker: false),
        Entry(command: "route ignore", usage: "tfa route ignore --trigger tN --reason 原因", about: "不接一个候选", worker: false),
        Entry(command: "request-status", usage: "tfa request-status <id>", about: "请停下没回报的执行者回报状态", worker: false),
        Entry(command: "retry", usage: "tfa retry <id>", about: "重试受阻 / 失败 / 送达失败 / 停下未回报 / 空闲的工单", worker: false),
        Entry(command: "role set",
              usage: "tfa role set --name 名称 --scope 接什么 [--behavior 主要行为] [--per-ticket] [--edits] [--review]",
              about: "和人对焦后新建或更新角色。默认常驻、只读、直接交付；--per-ticket 每单一个终端，--edits 能改文件，--review 交付后待评审。主要行为可从 stdin 传入", worker: false),
        Entry(command: "eval decide",
              usage: "tfa eval decide --trigger tN --version V --rule id=match|no_match|requires_design_decision [--rule …] --decision accept|ignore [--title T] --reason 原因",
              about: "研判推断出的候选：每条启用的规则判断一次；方向不明确就 requires_design_decision 并 ignore。通过后 TFA 自己建任务（自动接单）或只记「本会接单」（只观察），不用再 accept", worker: false),
        Entry(command: "in",
              usage: "tfa in [<一句话标题或说明>...] [--title T] [--scope 目录] [--file 路径]... [--item 清单项]... [--relate A-12,K-3] [--attach <#工单号|A-任务号|last>] [--to 角色] [--auto] [--priority 高|中|低]",
              about: "外部 Unix 管道直通「我的工作」或已有工单：保留多行换行与代码块，超长 stdin 自动落盘 ~/.tfa/inbox/；--attach 无损补充给工单/任务（支持 last 智能追投），--auto 智能派单",
              worker: false),
        Entry(command: "task add",
              usage: "tfa task add --title T [--request 原文] [--scope 目录] [--item 一项]... [--items -] [--suggest 1=助理,2=开发] [--assign-all 角色] [--priority 高|中|低] [--due YYYY-MM-DD] [--dep A-11] [--relate A-12,K-3] [--note 备注]",
              about: "把新工作加进人的清单，不建工单。原文可从 stdin 传入；--item 写可验证的结果（2–5 条），--items - 从 stdin 一行一项；--suggest 给每项建议的角色（只是默认值）；--relate 关联历史已完成任务或经验卡供执行者参考；人明确说直接让 Agent 做才 --assign-all",
              worker: false),
        Entry(command: "task relate",
              usage: "tfa task relate A-20 A-12 [K-3 ...] [--remove]",
              about: "为任务关联或移除历史任务总结 / 知识卡；派发工单时自动向执行者注入精简经验与避坑提示",
              worker: false),
        Entry(command: "kb list",
              usage: "tfa kb list [--scope 目录] [--tag 标签] [--pinned] [--limit N]",
              about: "列出项目知识库（已完成任务沉淀的总结与置顶常驻经验）",
              worker: false),
        Entry(command: "kb search",
              usage: "tfa kb search <关键词> [--scope 目录] [--tag 标签] [--limit N]",
              about: "检索相关的历史任务总结、关键文件与踩坑记录；建新任务前可查一下并用 --relate 挂上",
              worker: false),
        Entry(command: "kb show",
              usage: "tfa kb show <A-12 | K-3>",
              about: "查看某条历史任务总结或知识经验卡的完整复盘（结论、交付要点、踩坑决策、涉及文件与后续关联）",
              worker: false),
        Entry(command: "kb add",
              usage: "tfa kb add --title T --tldr 结论 [--scope 目录] [--outcome 要点]... [--pitfall 避坑]... [--file 路径]... [--tag 标签]... [--pin]",
              about: "手动向知识库沉淀一条可复用的项目经验或避坑指南（加 --pin 置顶为该项目常驻参考）",
              worker: false),
        Entry(command: "kb summarize",
              usage: "tfa kb summarize A-12 [--force]",
              about: "为指定任务生成或重新提炼知识库总结卡片",
              worker: false),
        Entry(command: "org join",
              usage: "tfa org join \"<接入链接或原话>\"",
              about: "用一句话或单链接接入公司组织（支持 .../join/<code>、tfa://join?... 或自然语言；省略参数时从 stdin 读）",
              worker: false),
        Entry(command: "org status",
              usage: "tfa org status",
              about: "查看当前本机接入组织的状态（工作区、服务器地址、邮箱、节点 ID）",
              worker: false),
        Entry(command: "org leave",
              usage: "tfa org leave",
              about: "断开本机组织连接（清除本地节点凭据，保留历史任务）",
              worker: false),
        Entry(command: "task list", usage: "tfa task list [--needs-you] [--scope 目录] [--stage 阶段名]",
              about: "清单：需要你 → 进行中 → 待分配，每行 A-12 [状态] 标题 · 完成/总数 · 执行者", worker: false),
        Entry(command: "task show", usage: "tfa task show A-12",
              about: "任务详情：原文、清单（序号即清单项号）、挂的工单、最近活动。问进度按它答；要 attach 时从这里找工单号", worker: false),
        Entry(command: "task assign", usage: "tfa task assign A-12 --item 3,4 --to 开发|助理|你 [--one-ticket|--per-item]",
              about: "谁来做：交给角色就为这些项建工单（同一角色默认合成一张，--per-item 每项一张）；--to 你 只是标记，不建终端",
              worker: false, person: true),
        Entry(command: "task done", usage: "tfa task done A-12 --item 4 [--undo]",
              about: "勾掉你自己的清单项（Agent 的项由回报推进）；当前阶段的项全勾完，任务自动进下一阶段", worker: false, person: true),
        Entry(command: "task approve", usage: "tfa task approve A-12 [--no-merge]",
              about: "通过待评审的任务 → 先安全合并工单分支再完成（加 --no-merge 跳过合并）", worker: false, person: true),
        Entry(command: "task reject", usage: "tfa task reject A-12 [--reason 意见]",
              about: "打回 → 回到进行中：意见送给原工单，没有工单时成为新清单项；意见可从 stdin 传入", worker: false, person: true),
        Entry(command: "task cancel", usage: "tfa task cancel A-12", about: "取消任务，名下打开的工单一并停止", worker: false, person: true),
        Entry(command: "read", usage: "tfa read", about: "读本工单（同 tfa read ticket）：开工前先读；所属任务和你负责的清单项也在这里", worker: true),
        Entry(command: "ack", usage: "tfa ack \"<在改什么，预期结果>\"", about: "开始实质工作前确认一次", worker: true),
        Entry(command: "report",
              usage: "tfa report --state progress|ready|blocked|failed|dropped [--summary 摘要] [--ask 一个问题] [--report 文件] [--item n]",
              about: "结构化回报（支持精炼 GFM Markdown；多行或含反引号可省略 --summary 用 <<'EOF' 从 stdin 传入）；要人决定就加 --ask（ready / dropped 不能带）。属于任务的工单做完一项可加 --item n 勾掉第 n 项（可选），ready 勾掉全部",
              worker: true),
        Entry(command: "handback", usage: "tfa handback --reason 原因 [--request 原文] [--item n]",
              about: "退回超出本工单范围、要先由别人做的请求：属于任务的工单退成新任务等人分配，你的第 n 项（只剩一项没完成时可省略）停下等它，新任务完成后自动勾掉；没有剩下的项时本工单结束。不属于任务的工单成为主管的新候选",
              worker: true),
    ]

    private static func matches(_ e: Entry, _ command: String) -> Bool {
        command.isEmpty || e.command == command || e.command.hasPrefix(command + " ")
    }

    static func usageLines(_ command: String) -> [String] {
        var seen = Set<String>()
        return entries.filter { matches($0, command) }.map(\.usage).filter { seen.insert($0).inserted }
    }

    static func help(_ command: String) -> String {
        func section(_ list: [Entry]) -> String {
            list.map { "  \($0.usage)\n      \($0.about)\n" }.joined()
        }
        let picked = entries.filter { matches($0, command) }
        let router = picked.filter { !$0.worker && !$0.person }, person = picked.filter(\.person), worker = picked.filter(\.worker)
        var s = command.isEmpty ? "tfa — 主管、执行终端和人与 TFA 交互的命令行\n\n" : ""
        if !router.isEmpty { s += "主管（人也能用；执行终端里 task add 会被拒绝）：\n" + section(router) }
        if !person.isEmpty { s += (s.isEmpty ? "" : "\n") + "只给人（在清单里定谁来做；主管终端和执行终端里会被拒绝）：\n" + section(person) }
        if !worker.isEmpty {
            s += (s.isEmpty ? "" : "\n") + "执行者（工单号取 --ticket N，否则 $TFA_TICKET；常驻角色的终端里写 --ticket N。任务只看 tfa read ticket 里自己负责的清单项，tfa task … 一律不给执行终端用）：\n" + section(worker)
        }
        if command.isEmpty {
            s += "\n长文本用 --flag 值 或 --flag=值；省略 --request / --summary 时从 stdin 读（可用 heredoc）。工单号写 12 或 \"#12\"，任务号写 A-12 或 12。\n"
            s += "出错退出码 1，用法错误退出码 2。\n"
        }
        return s
    }
}
