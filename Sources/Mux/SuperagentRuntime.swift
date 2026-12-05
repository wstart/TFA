import AppKit
import Foundation
import notify
import Observation
import SuperagentCore

/// Superagent 在 App 里的执行层：Pass 循环（每 2 秒 + `tfa` 提交后立即，单飞）执行引擎排进 effect 表的
/// 副作用——启动执行终端、把消息送进终端、把回报转给主管、中断、通知——再把结果回报给引擎。
/// 领域状态只在 `superagent.db`；这里只缓存读视图给界面用。
@MainActor
@Observable
final class SuperagentRuntime {
    // MARK: 读视图（界面）

    private(set) var views: [TicketView] = []
    /// 工作清单：打开的任务 + 最近结束的（每轮 Pass 后只在变化时发布，注意事项 F-16）。界面快照测试可直接注入。
    var tasks: [TaskView] = []
    /// 项目知识库：已完成任务总结与常驻经验卡（置顶优先，再按更新时间倒序）。
    var knowledge: [KnowledgeView] = []
    /// 尚未生成知识总结的历史已完成任务数（>0 时在知识库页提示可一键补齐）。
    private(set) var unindexedDoneCount = 0
    /// 后台正在调用模型精炼知识总结。
    var knowledgeRefining = false
    /// 今天打扰你的次数（注意事项 G-02）。
    private(set) var interruptionsToday = 0
    /// 工作流模板（内置 + 自定义）。
    private(set) var workflows: [Workflow] = Workflow.builtins
    /// 连续失败 ≥3 次的副作用（面板的「问题」列表）。
    private(set) var problems: [Effect] = []
    private(set) var decisions: [Decision] = []
    /// 研判准确率（判断正确 / 标过的，待标的「本会接单」数）。
    private(set) var policyAccuracy: (correct: Int, annotated: Int, pending: Int) = (0, 0, 0)
    private(set) var settings = Settings()
    private(set) var rules: [Rule] = []
    private(set) var mode: AcceptMode = .observe
    private(set) var policyVersion = ""
    private(set) var schedules: [Schedule] = []
    private(set) var roles: [Role] = Role.builtins
    /// 常驻角色的终端（会话名）：侧栏把它们归进「角色」分组。
    private(set) var agentSessions: Set<String> = []
    /// 最近一次后台快照看到的全部本地存活 tmux 会话名（供主线程视图 O(1) 纯内存判活，绝不在 `View.body` 里 fork 子进程）。
    private(set) var liveLocalSessions: Set<String> = []
    /// 「主管」终端的 tmux 会话名（没开 = nil）。
    var routerSession: String?
    /// 主管终端此刻是否正在思考 / 执行中（窗格活跃、`agy` 显示 `esc to cancel` 或正在送入指令）。
    private(set) var routerBusy: Bool = false
    /// 主管实时动态（一句干净的人类可读状态，展示在「我的工作」内嵌主管栏）。
    private(set) var routerActivityLine: String = "主管就绪 · 简单问题流式秒回，把握 ≥90% 的任务直接执行"
    /// 正在把「我的清单」内嵌栏的指令通过输入管道分流或送达主管。
    var sendingToRouter: Bool = false
    /// 主管对简单问题的最新原位速答（展示在「我的工作」输入舱下方，支持 Markdown 渲染与一键转为任务）。
    var lastDirectReply: DirectSupervisorReply?
    /// 无头智能分流路由使用的模型后端覆盖（单测注入假后端；生产环境为 `nil` 时自动按 `speedProfile` 与 `settings` 选择）。
    @ObservationIgnored var directRouterBackend: (any ModelBackend)?
    /// 当前正在流式执行的输入管道任务句柄（供用户点击「停止」立即中断流式推理）。
    @ObservationIgnored var activeInputTask: Task<InputPipelineOutcome, Never>?
    /// 打开数据库失败等：面板顶部显示。
    private(set) var setupError: String?
    /// 「我的清单」可用：启动时的工单 → 任务迁移成功。失败时首屏回退到旧的主管面板（注意事项 K-05）。
    private(set) var worklistAvailable = true
    /// 首个快照已到（`start()` 跑完；库打不开也算）：之前清单页什么都不画，免得空态闪一下（设计评审 2026-11-08，Pass 2）。
    var loaded = false

    var needsYou: [TicketView] {
        views.filter { $0.stage.needsPerson != nil }.sorted { ($0.stage.needsPerson!, -$0.id) < ($1.stage.needsPerson!, -$1.id) }
    }
    /// 不属于任务的需要你工单（旧工单、直接 accept 的；注意事项 B-03）：待处理和角标里单独计，不和任务重复。
    var needsYouOutsideTasks: [TicketView] { needsYou.filter { $0.ticket.taskID == nil } }
    var openTickets: [TicketView] { views.filter { $0.ticket.isOpen } }

    /// 需要你的任务：按第一件事的 `PersonAction` 顺序，再按新的在前（§4.3）。
    var tasksNeedingYou: [TaskView] {
        tasks.filter { $0.task.isOpen && !$0.needsYou.isEmpty }
            .sorted { ($0.needsYou[0], -$0.id) < ($1.needsYou[0], -$1.id) }
    }
    /// 打开的任务；组织的待领取占位行（`syncState == "claimable"`，第 3 期）还不是你的任务，不算在内（侧栏计数、依赖候选都用这个）。
    var openTasks: [TaskView] { tasks.filter { $0.task.isOpen && $0.task.syncState != "claimable" } }
    /// 待分配的任务（设计评审 2026-11-08，1A）：打开、不需要你、还有没定谁来做的项——侧栏「N 件待分配」，不着琥珀、不计打扰。
    var unassignedTasks: [TaskView] { openTasks.filter { $0.needsYou.isEmpty && $0.unassignedCount > 0 } }
    func task(_ id: Int64) -> TaskView? { tasks.first { $0.id == id } ?? (try? engine?.taskView(id)) }
    /// 某张工单所属的任务。
    func task(ofTicket id: Int64) -> TaskView? {
        tasks.first { $0.tickets.contains { $0.id == id } }
    }

    /// 某个终端（会话名）对应的工单。常驻角色的终端先后处理多张单：等人的优先，然后是打开的，最后是最近结束的。
    func ticket(forSession name: String) -> TicketView? {
        let mine = views.filter { $0.ticket.session == name && !$0.ticket.session.isEmpty }
        return mine.first { $0.stage.needsPerson != nil } ?? mine.first { $0.ticket.isOpen } ?? mine.first
    }

    /// 工单的角色（角色被删了就按「开发」）。
    func role(for t: Ticket) -> Role {
        roles.first { $0.name == t.role } ?? Role.builtins.first { $0.name == Role.developer }!
    }

    // MARK: 依赖（AppModel 注入；测试注入假的）

    @ObservationIgnored private(set) var engine: SuperagentEngine?
    @ObservationIgnored var tmux = SuperagentTmux()
    /// 新建了执行 / 主管终端 → 让侧栏出现它（不抢焦点）。
    @ObservationIgnored var onSessionCreated: ((_ name: String, _ isRouter: Bool) -> Void)?
    /// 人刚在这个终端里打过字 → 先别往里打（会和人的输入混在一起）。
    @ObservationIgnored var userTypedRecently: ((_ session: String) -> Bool)?
    /// 系统通知。`task` = 任务 × 阶段的通知带的任务号（点通知打开那张任务卡）；工单 / 主管的通知为 nil。
    @ObservationIgnored var postNotification: ((_ title: String, _ body: String, _ task: Int64?) -> Void)?
    /// 执行终端里启动 agent 的命令行（kickoff = 第一条消息）。nil = 按设置选 Claude Code 或 axis-claude。
    @ObservationIgnored var workerCommand: ((_ ticket: Ticket, _ kickoff: String) -> String)?
    /// 主管终端启动命令行；nil = 按设置选 Claude Code 或 axis-claude。
    @ObservationIgnored var routerCommand: (() -> String)?
    /// 供后台转达（`performRelay`）在主管断线时按需自动唤醒主管的工作目录提供器；`AppModel.startSuperagent()` 注入，单测默认 `nil` 不破坏既有断言。
    @ObservationIgnored var autoHealRouterDirectory: (() -> String)?
    @ObservationIgnored private var routerAutoHealAt: Double = 0
    /// 送达后等回显的时间（测试可调小）。
    @ObservationIgnored var echoWait: Double = 2.0
    /// agent 启动的最长等待。
    @ObservationIgnored var launchWait: Double = 15
    /// 内嵌主管栏等待主管窗格就绪的最长时间（秒）。
    @ObservationIgnored var routerReadyWait: Double = 15
    @ObservationIgnored var worktreeRoot = SuperagentPaths.worktreesDir
    /// 常驻角色各自的目录：`<agentsRoot>/<角色>`。
    @ObservationIgnored var agentsRoot = SuperagentPaths.agentsDir
    @ObservationIgnored var clock: () -> Double = { Date().timeIntervalSince1970 }

    @ObservationIgnored private var passing = false
    @ObservationIgnored private var again = false
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var notifyToken: Int32 = 0
    @ObservationIgnored private var lostPasses: [Int64: Int] = [:]
    @ObservationIgnored private var exitedPasses: [Int64: Int] = [:]
    /// `agy` 窗格进入空闲提示符（`? for shortcuts`）的起始时刻：弥补 `agy` 每 2 秒刷新 `window_activity` 导致无法统计静默时长的问题。
    @ObservationIgnored private var agyIdleSince: [Int64: Double] = [:]
    /// 副作用第一次撞上对话框的时间（-1 = 已经报过）。
    @ObservationIgnored private var dialogSince: [String: Double] = [:]
    /// 往已有终端里重新打启动命令的时间（按窗格）：30 秒内不叠着再打。
    @ObservationIgnored private var retypedAt: [String: Double] = [:]
    @ObservationIgnored private var routerTypedAt = Date.distantPast
    @ObservationIgnored private var routerOpening: Task<String?, Never>?
    @ObservationIgnored private var lastVersion: Int64 = -1
    @ObservationIgnored private var lastReaderVersion: Int64 = -1
    @ObservationIgnored private var passCount = 0
    /// 后台读视图用的第二个连接（WAL：只看到已提交的状态）；打不开就退回主连接（FULLMUTEX，跨线程也安全）。
    @ObservationIgnored private var reader: SuperagentEngine?
    /// 每次同步刷新 +1：后台快照回来时发现序号变了（界面操作已经同步刷新过）就丢弃，不用旧数据盖掉新的。
    @ObservationIgnored private(set) var reloadSeq = 0
    /// 诊断与单测计数：统计 `reloadInBackground()` 实际触发全量快照读取的次数。
    @ObservationIgnored private(set) var backgroundReloadCount = 0

    var readerEngine: SuperagentEngine? { reader }

    init() {}

    // MARK: - 启动

    /// 打开数据库、安装 prompt 与 `tfa` 命令、开始 Pass 循环。
    func start(store: SuperagentStore? = nil, installTools: Bool = true, interval: Double = 2) {
        guard engine == nil else { return }
        do {
            engine = SuperagentEngine(store: try store ?? SuperagentStore())
        } catch {
            setupError = "工单数据库打不开：\(error)"
            loaded = true
            return
        }
        migrateTasks()
        _ = try? engine?.backfillItemSummariesIfNeeded()
        reader = (try? SuperagentStore(url: engine!.store.url)).map { SuperagentEngine(store: $0) }
        reload()
        if installTools { installSupport() }
        loaded = true
        let name = SuperagentPaths.changedNotification
        notify_register_dispatch(name, &notifyToken, DispatchQueue.main) { [weak self] (_: Int32) in
            MainActor.assumeIsolated { self?.kick() }
        }
        loop = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                await self?.pass()
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            }
        }
        startWatchdog()
        startKnowledgeWorker()
        startOrgSync()
        if installTools {
            prewarmInputPipelineIfNeeded()
            schedulePeriodicMaintenance()
        }
    }

    private func schedulePeriodicMaintenance() {
        let storeBox = engine.map(EngineBox.init)
        Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            guard !Task.isCancelled, let store = storeBox?.engine.store else { return }
            let openIDs = Set(((try? store.tickets(endedLimit: 0)) ?? []).map(\.id))
            _ = InputPipeStore.pruneStaleFiles(activeTicketIDs: openIDs)
            _ = try? store.pruneHistoricalData()
        }
    }

    func stopLoop() {
        activeInputTask?.cancel()
        activeInputTask = nil
        loop?.cancel()
        loop = nil
        watchdogLoop?.cancel()
        watchdogLoop = nil
        knowledgeLoop?.cancel()
        knowledgeLoop = nil
        ClaudeCLIBackend.terminateAll() // 研判与常驻流式子进程：App 退出时一并结束，不留孤儿
        org.stop()
        if notifyToken != 0 { notify_cancel(notifyToken); notifyToken = 0 }
    }

    /// 首次启动把现有工单迁成任务（注意事项 B-01 / K-05）：先整库备份，再由引擎在一个事务里迁（它迁完写
    /// `kv.migrated.tasks = 1`，之后不再跑）。任何一步失败都不让 App 起不来：面板顶部显示真实错误，首屏回退到旧的主管面板。
    private func migrateTasks() {
        guard let engine else { return }
        do {
            guard try engine.store.kv("migrated.tasks") != "1" else { return }
            try engine.store.backup()
            try engine.migrateTicketsToTasks()
        } catch {
            setupError = "工作清单迁移失败：\(error)（已回退到旧首屏）"
            worklistAvailable = false
        }
    }

    /// prompt 文件 + `~/.tfa/bin/tfa` → App 包里的 `tfa`（开发构建：和 Mux 同目录）。
    private func installSupport() {
        let acceptance = settings.acceptance, roles = roles
        Task.detached(priority: .utility) {
            SuperagentPrompts.install(acceptance: acceptance, roles: roles)
            Self.installCLI()
        }
    }

    nonisolated static func installCLI() {
        removeLegacyTaskSkill()
        if let exe = bundledCLI() {
            installSymlink(name: "tfa", target: exe)
        }
        if let axis = AxisClaude.bundledExecutableURL {
            installSymlink(name: "axis-claude", target: axis)
        }
        if let agy = AgentPlatform.antigravity.executablePath {
            installSymlink(name: "agy", target: URL(fileURLWithPath: agy))
        }
    }

    nonisolated private static func installSymlink(name: String, target: URL) {
        let fm = FileManager.default
        let link = SuperagentPaths.binDir.appendingPathComponent(name)
        try? fm.createDirectory(at: SuperagentPaths.binDir, withIntermediateDirectories: true)
        if let dest = try? fm.destinationOfSymbolicLink(atPath: link.path), dest == target.path { return }
        try? fm.removeItem(at: link)
        try? fm.createSymbolicLink(at: link, withDestinationURL: target)
    }

    /// 旧看板留下的 `~/.claude/skills/tfa-task/` 和 `~/.tfa/bin/tfa-task`（注意事项 K-01）：名字和新的 `tfa task` 太像，
    /// Agent 会读到旧 skill。安装 CLI 时顺手清掉：skill 目录进废纸篓（进不了就直接删），旧命令直接删。
    nonisolated static func removeLegacyTaskSkill() {
        let fm = FileManager.default
        let skill = fm.homeDirectoryForCurrentUser.appendingPathComponent(".claude/skills/tfa-task", isDirectory: true)
        if fm.fileExists(atPath: skill.path) {
            do { try fm.trashItem(at: skill, resultingItemURL: nil) } catch { try? fm.removeItem(at: skill) }
        }
        try? fm.removeItem(at: SuperagentPaths.binDir.appendingPathComponent("tfa-task"))
    }

    /// App 包里是 `Contents/Helpers/tfa`；开发构建（swift run）在 Mux 旁边。磁盘默认不区分大小写，
    /// `Contents/MacOS/tfa` 就是 App 自己（TFA）——绝不能把它当成命令行链出去。
    nonisolated static func bundledCLI() -> URL? {
        let fm = FileManager.default
        let app = Bundle.main.executableURL?.resolvingSymlinksInPath().path.lowercased()
        let candidates = [Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/tfa"),
                          Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("tfa")].compactMap { $0 }
        return candidates.first {
            fm.isExecutableFile(atPath: $0.path) && $0.resolvingSymlinksInPath().path.lowercased() != app
        }
    }

    /// 立刻跑一轮（`tfa` 提交、界面操作之后；同时检查外部 `tfa org join / leave` 带来的组织连接变更）。
    func kick() {
        org.reloadFromStore()
        Task { @MainActor in await self.pass() }
    }

    // MARK: - 人的操作（界面）

    /// 通过：有工单分支就先把它合并进主仓库当前分支，合并成功才结单；合并不了工单留在「待评审」，
    /// 原因放进 `mergeError`。返回的 Task 给测试等结果。
    @discardableResult
    func approve(_ id: Int64) -> Task<Void, Never> {
        Task { @MainActor in
            guard let engine = self.engine, !self.merging.contains(id), let t = try? engine.store.ticket(id), t.isOpen else { return }
            let task = self.task(ofTicket: id)?.id
            guard !t.branch.isEmpty else {
                if self.act(task: task, { try $0.approve(id) }), let task { self.noteEcho(task, "已通过 · 工单 #\(id)") }
                return
            }
            self.merging.insert(id)
            let message = "Merge \(t.branch) (#\(id) \(t.title))"
            let result = await Task.detached(priority: .userInitiated) {
                Result { try SuperagentTmux.mergeBranch(repo: t.repo, branch: t.branch, dir: t.dir, message: message) }
            }.value
            self.merging.remove(id)
            switch result {
            case .success(let note):
                if self.act(task: task, { try $0.approve(id, merged: note) }), let task { self.noteEcho(task, "已通过 · 工单 #\(id)，\(note)") }
            case .failure(let e): self.mergeError = "工单 #\(id) 仍在待评审：\(e)"
            }
        }
    }
    /// 回答 / 打回 / 补充：送成功就记下时刻（清单行显示「已发送 / 已送达」直到执行者回应）。
    func feedback(_ id: Int64, _ text: String) {
        guard act({ try $0.feedback(id, text: text) }) else { return }
        followUps[id] = clock()
        if let task = task(ofTicket: id)?.id { noteEcho(task, "已发送 · 工单 #\(id)") }
    }
    func stop(_ id: Int64) { act(task: task(ofTicket: id)?.id) { try $0.stop(id, by: "你") } }
    func retry(_ id: Int64, force: Bool = true) {
        let task = task(ofTicket: id)?.id
        agyIdleSince[id] = nil
        archiveCheckedTicketIDs.remove(id)
        if act(task: task, { try $0.retry(id, force: force) }), let task { noteEcho(task, "已重试 · 工单 #\(id)") }
    }
    /// 任务级一键重试：断网、卡住或工单中断时一键恢复该任务名下的执行工单。
    func retryTask(_ id: Int64) {
        var ids: [Int64] = []
        if act(task: id, { ids = try $0.retryTask(id) }) {
            for tid in ids {
                agyIdleSince[tid] = nil
                archiveCheckedTicketIDs.remove(tid)
            }
            let suffix = ids.isEmpty ? "" : " · 工单 " + ids.map { "#\($0)" }.joined(separator: "、")
            noteEcho(id, "已重试\(suffix)")
        }
    }
    func setRules(_ r: [Rule]) { act { try $0.setRules(r) } }
    func setMode(_ m: AcceptMode) { act { try $0.setMode(m) } }
    func setSchedules(_ s: [Schedule]) { act { try $0.setSchedules(s) } }
    func saveSettings(_ s: Settings) {
        let needsPromptSync = s.acceptance != settings.acceptance || s.codingAgent != settings.codingAgent
        let kbDirChanged = s.knowledgeSyncDir != settings.knowledgeSyncDir
        act { try $0.store.saveSettings(s) }
        let roles = roles
        if needsPromptSync { Task.detached(priority: .utility) { SuperagentPrompts.install(acceptance: s.acceptance, roles: roles) } }
        if kbDirChanged {
            mdSyncedStamp.removeAll()
            kickKnowledge()
        }
    }

    /// 某个角色当前的实时负载：正在运行的工单数与排队等待中的工单数。
    func roleLoad(for roleName: String) -> (running: Int, queued: Int) {
        var running = 0
        var queued = 0
        for v in views where v.ticket.role == roleName && v.ticket.isOpen {
            let t = v.ticket
            if v.assignment?.state == .running && t.attention == nil && t.deliveryError == nil
                && (t.reportState == nil || t.reportState == .progress) {
                running += 1
            } else if v.stage == .working(queued: true) {
                queued += 1
            }
        }
        return (running, queued)
    }

    /// 热重载常驻角色的空闲终端：同步最新提示词后，关闭当前未在跑工单的常驻终端（不打断正在跑工单的实例），
    /// 让下次或立即拉起时加载最新角色提示词与模型配置。
    func reloadIdleStandingTerminals(role roleName: String) {
        guard let role = roles.first(where: { $0.name == roleName }), role.standing else { return }
        let acceptance = settings.acceptance
        let busySessions = (try? engine?.busySessions(role: roleName)) ?? []
        let tmux = self.tmux
        Task { @MainActor in
            let killed = await Task.detached(priority: .userInitiated) { () -> [String] in
                _ = try? SuperagentPrompts.installRole(role, acceptance: acceptance)
                let snap = tmux.snapshot() ?? []
                let idle = snap.filter { $0.agent == roleName && !busySessions.contains($0.session) }
                for p in idle {
                    _ = tmux.run(["kill-session", "-t", "=\(p.session)"])
                }
                return idle.map(\.session)
            }.value
            if !killed.isEmpty {
                agentSessions.subtract(killed)
                liveLocalSessions.subtract(killed)
            }
            kick()
        }
    }

    /// 新建 / 更新 / 删除角色（面板）。
    func setRole(_ r: Role) {
        let acceptance = settings.acceptance
        if act({ _ = try $0.setRole(r) }) {
            Task.detached(priority: .utility) { _ = try? SuperagentPrompts.installRole(r, acceptance: acceptance) }
        }
    }
    func deleteRole(_ name: String) {
        if act({ try $0.deleteRole(name) }) {
            Task.detached(priority: .utility) { SuperagentPrompts.removeRole(name) }
        }
    }

    // MARK: 工作清单（界面 → 引擎）

    /// 建任务；返回新任务的 id（界面随即打开任务卡 / 谁来做）。
    @discardableResult
    func createTask(_ d: SuperagentEngine.TaskDraft) -> Int64? {
        var id: Int64?
        act { id = try $0.createTask(d).id }
        return id
    }
    func updateTask(_ id: Int64, title: String? = nil, scope: String? = nil, priority: TaskPriority? = nil, due: Double?? = nil, deps: [Int64]? = nil) {
        act { try $0.updateTask(id, title: title, scope: scope, priority: priority, due: due, deps: deps) }
    }
    func addItems(_ taskID: Int64, _ texts: [String]) { act { _ = try $0.addItems(taskID, texts) } }
    func editItem(_ taskID: Int64, ord: Int, text: String) { act { try $0.editItem(taskID, ord: ord, text: text) } }
    func removeItem(_ taskID: Int64, ord: Int) { act { try $0.removeItem(taskID, ord: ord) } }
    func assign(_ taskID: Int64, _ allocations: [SuperagentEngine.Allocation], oneTicket: Bool = true) {
        if act({ _ = try $0.assign(taskID, allocations, oneTicket: oneTicket) }) { noteEcho(taskID, WorklistEchoText.assigned(allocations)) }
    }
    func setItemDone(_ taskID: Int64, ord: Int, done: Bool) { act { try $0.setItemDone(taskID, ord: ord, done: done) } }

    /// 通过任务：先把名下交付了的开发工单（角色能改文件、有分支）按工单号顺序逐个合并进主仓库当前分支，全部成功才结束任务；
    /// 有一张合不了就不结束，原因放进 `mergeError`，任务留在待评审（同 `approve`）。重开后再通过时，已合并的分支
    /// `mergeBranch` 会报「没有新提交」，不碍事。返回的 Task 给测试等结果。
    @discardableResult
    func approveTask(_ id: Int64) -> Task<Void, Never> {
        Task { @MainActor in
            guard let engine = self.engine, !self.mergingTasks.contains(id), let task = try? engine.store.task(id), task.isOpen else { return }
            // 合并不可逆：只在待评审阶段做（点通过和合并之间任务可能被打回 / 加项回到进行中）。
            guard task.stageKind == .review else { self.act(task: id) { try $0.approveTask(id) }; return }
            // 交付了的开发工单（含迁移进来、还开着等通过的旧工单）：有分支、角色能改文件；评审工单（`reviewOf`）只审不改，不合并。
            let tickets = ((try? engine.store.tickets(task: id)) ?? [])
                .filter { ($0.status == .done || ($0.isOpen && $0.reportState == .ready)) && !$0.branch.isEmpty && $0.reviewOf == nil && self.role(for: $0).edits }
            guard !tickets.isEmpty else {
                if self.act(task: id, { try $0.approveTask(id) }) { self.noteEcho(id, "已完成") }
                return
            }
            self.mergingTasks.insert(id)
            let result = await Task.detached(priority: .userInitiated) {
                Result {
                    try tickets.map { t in
                        "#\(t.id) " + (try SuperagentTmux.mergeBranch(repo: t.repo, branch: t.branch, dir: t.dir,
                                                                         message: "Merge \(t.branch) (#\(t.id) \(t.title))"))
                    }
                }
            }.value
            self.mergingTasks.remove(id)
            switch result {
            case .success(let notes):
                let merged = notes.joined(separator: "；")
                if self.act(task: id, { try $0.approveTask(id, merged: merged) }) { self.noteEcho(id, "已完成 · \(merged)") }
            case .failure(let e): self.mergeError = "任务 A-\(id) 仍在待评审：\(e)"
            }
        }
    }
    /// 打回任务：意见只送到目标清单项对应的工单（未传 `itemOrds` 时默认仅定位最近交付工单），未勾选的已完成工单保持不动。
    func rejectTask(_ id: Int64, _ text: String, itemOrds: [Int]? = nil) {
        guard act({ try $0.rejectTask(id, text: text, itemOrds: itemOrds) }) else { return }
        let at = clock()
        for t in task(id)?.tickets ?? [] where t.ticket.isOpen && t.pendingInputs > 0 { followUps[t.id] = at }
        noteEcho(id, "已打回")
    }
    func cancelTask(_ id: Int64) { act(task: id) { try $0.cancelTask(id) } }
    func annotateDecision(_ id: Int64, verdict: String?) { act { try $0.annotateDecision(id, verdict: verdict) } }
    func setWorkflow(_ w: Workflow) { act { try $0.setWorkflow(w) } }
    func deleteWorkflow(_ id: String) { act { try $0.deleteWorkflow(id) } }
    /// 任务的活动时间线（打开任务卡时读，上限 80 条；注意事项 F-17）。
    func taskEvents(_ id: Int64) -> [TimelineEvent] { (try? engine?.store.events(taskID: id, limit: 80)) ?? [] }
    /// 任务的实时因果探索图谱（包含内部生命周期节点、跨任务只读溯源与自动 Cold-Digest 冷分支摘要）。
    func taskExplorationGraph(_ id: Int64) -> TaskExplorationGraph? {
        guard let engine else { return nil }
        return try? engine.taskExplorationGraph(for: id)
    }

    /// 最近一次操作的错误（界面弹出后清掉）。
    var actionError: String?
    /// 正在合并工单分支的工单（「通过」按钮显示「合并中…」）。
    private(set) var merging: Set<Int64> = []
    /// 正在合并名下工单分支的任务（任务卡的「通过」显示「合并中…」）。和 `merging` 分开：任务号和工单号会撞号。
    private(set) var mergingTasks: Set<Int64> = []
    /// 点「通过」却没能合并的原因（根视图弹窗显示，关掉后清空）。
    var mergeError: String?

    // MARK: 行内回声与按任务的错误（设计评审 2026-11-08，3A）

    /// 按任务记的操作错误（清单行下方的砖红小字）。只有没有表单的动作写它——通过 / 重试 / 停止 / 取消 / 放弃；
    /// 表单里的动作仍走 `actionError`（`attempt` 拿它给表单显示）。该任务下一次动作成功就清。
    var actionErrors: [Int64: String] = [:]
    /// 行内回声：任务 id → 一句话（「已完成 · 已把 tfa/12 合并到 main」），`echoSeconds` 后自动清。清单页读到新的回声就把那行原地停住，
    /// 任务卡也显示它。动作调用方给文案；再调一次就覆盖并重新计时。
    private(set) var actionEchoes: [Int64: String] = [:]
    @ObservationIgnored var echoSeconds: Double = 6
    @ObservationIgnored private var echoGeneration: [Int64: Int] = [:]
    /// 人发出的跟进（回答 / 打回 / 补充）：工单 id → 时刻。执行者回报 / 提问、工单结束就清；清单行据此显示「已发送 / 已送达」。
    private(set) var followUps: [Int64: Double] = [:]

    func noteEcho(_ taskID: Int64, _ text: String) {
        actionEchoes[taskID] = text
        let gen = (echoGeneration[taskID] ?? 0) + 1
        echoGeneration[taskID] = gen
        let wait = echoSeconds
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(wait, 0) * 1_000_000_000))
            guard let self, self.echoGeneration[taskID] == gen else { return }
            self.actionEchoes[taskID] = nil
            self.echoGeneration[taskID] = nil
        }
    }

    /// 执行者回应了（新回报、提问、结单、工单没了）→ 不再显示「已送达」。
    private func pruneFollowUps() {
        for (id, at) in followUps {
            let v = views.first { $0.id == id }
            let waiting = v.map { $0.ticket.isOpen && $0.stage.needsPerson == nil && ($0.ticket.reportAt ?? 0) <= at } ?? false
            if !waiting { followUps[id] = nil }
        }
    }

    /// 跑一个写库操作。`task` 给了就把错误记到那个任务名下（行下方），否则记到 `actionError`（页顶 / 表单）。返回有没有成功。
    @discardableResult
    func act(task: Int64? = nil, _ body: (SuperagentEngine) throws -> Void) -> Bool {
        guard let engine else { return false }
        var ok = true
        do { try body(engine) } catch {
            ok = false
            if let task { actionErrors[task] = "\(error)" } else { actionError = "\(error)" }
        }
        if ok, let task { actionErrors[task] = nil }
        reload()
        kick()
        return ok
    }

    /// 终端事件 → 候选（附最后几行输出）。
    func terminalEvent(session: String, title: String, what: String, repo: String) {
        guard let engine, !repo.isEmpty else { return }
        let tmux = self.tmux
        Task { @MainActor in
            let tail = await Task.detached(priority: .utility) { tmux.tail("=\(session):", lines: 8) }.value
            let text = "终端「\(title)」\(what)。最后输出：\(tail.replacingOccurrences(of: "\n", with: " ⏎ "))"
            _ = try? engine.candidate(source: "terminal:\(session)", text: text, repo: repo)
            self.reload()
            self.kick()
        }
    }

    func events(_ id: Int64) -> [TimelineEvent] { (try? engine?.store.events(ticketID: id, limit: 80)) ?? [] }
    func inputs(_ id: Int64) -> [TicketInput] { (try? engine?.store.inputs(id)) ?? [] }

    // MARK: - 主管终端

    /// 打开（或建）「主管」终端：Claude Code / axis-claude / Antigravity，只允许 `tfa` 命令、禁用编辑。返回会话名。
    /// `forceRetype == true` 时把退回 Shell 后的重拉冷却从 30s 放宽到 5s（供用户主动切页/发话或断线自愈立即拉起）。
    func openRouter(dir: String, forceRetype: Bool = false) async -> String? {
        // 连点两下：第二次等第一次的结果，不并发建两个（同名会话会建失败）。
        if let inFlight = routerOpening { return await inFlight.value }
        let task = Task { @MainActor in await self.openRouterOnce(dir: dir, forceRetype: forceRetype) }
        routerOpening = task
        defer { routerOpening = nil }
        return await task.value
    }

    private func openRouterOnce(dir: String, forceRetype: Bool) async -> String? {
        let tmux = self.tmux
        if routerCommand == nil, settings.codingAgent == .antigravity {
            let acceptance = settings.acceptance, roles = roles
            await Task.detached(priority: .userInitiated) { _ = SuperagentPrompts.install(acceptance: acceptance, roles: roles) }.value
        }
        let command = routerCommand?() ?? defaultRouterCommand(trustedDir: dir)
        let cooldown: Double = forceRetype ? 5 : 30
        let mayRetype = Date().timeIntervalSince(routerTypedAt) > cooldown
        let made = await Task.detached(priority: .userInitiated) { Self.makeRouter(tmux, dir: dir, command: command, mayRetype: mayRetype) }.value
        switch made {
        case .success(let (name, launched)):
            if launched {
                routerTypedAt = Date()
                if !sendingToRouter {
                    routerBusy = true
                    routerActivityLine = "主管终端启动中（\(settings.codingAgent.label)）…"
                }
            }
            if routerSession != name { routerSession = name }
            noteSessionAlive(name)
            onSessionCreated?(name, true)
            return name
        case .failure(let e):
            actionError = "\(e)"
            return nil
        }
    }

    /// 重启「主管」终端：关掉旧的主管 tmux 会话并用当前配置的 `codingAgent` 重新拉起（切换 Claude / axis-claude / Antigravity 后立即生效）。
    func restartRouter(dir: String) async -> String? {
        if let inFlight = routerOpening { _ = await inFlight.value }
        let task = Task { @MainActor () -> String? in
            let tmux = self.tmux
            self.routerBusy = true
            self.routerActivityLine = "正在重启主管终端（\(self.settings.codingAgent.label)）…"
            if self.routerCommand == nil, self.settings.codingAgent == .antigravity {
                let acceptance = self.settings.acceptance, roles = self.roles
                await Task.detached(priority: .userInitiated) { _ = SuperagentPrompts.install(acceptance: acceptance, roles: roles) }.value
            }
            let command = self.routerCommand?() ?? self.defaultRouterCommand(trustedDir: dir)
            let remade = await Task.detached(priority: .userInitiated) { () -> Result<String, Error> in
                for p in (tmux.snapshot() ?? []) where p.isRouter {
                    tmux.run(["kill-session", "-t", "=\(p.session)"])
                }
                let snap = tmux.snapshot() ?? []
                let name = SuperagentTmux.sessionName("主管", taken: Set(snap.map(\.session)))
                do {
                    _ = try tmux.newSession(name: name, dir: dir, router: true, command: command)
                    return .success(name)
                } catch { return .failure(error) }
            }.value
            switch remade {
            case .success(let name):
                self.routerTypedAt = Date()
                if let prev = self.routerSession, prev != name {
                    self.noteSessionEnded(prev)
                }
                self.routerSession = name
                self.noteSessionAlive(name)
                self.onSessionCreated?(name, true)
                return name
            case .failure(let e):
                self.routerBusy = false
                self.routerActivityLine = "主管重启失败：\(e)"
                self.actionError = "\(e)"
                return nil
            }
        }
        routerOpening = task
        defer { routerOpening = nil }
        return await task.value
    }

    func seedLiveLocalSessions(_ names: Set<String>) {
        if names != liveLocalSessions { liveLocalSessions = names }
    }

    func noteSessionAlive(_ name: String) {
        guard !name.isEmpty, !liveLocalSessions.contains(name) else { return }
        liveLocalSessions.insert(name)
    }

    func noteSessionEnded(_ name: String) {
        guard liveLocalSessions.contains(name) else { return }
        liveLocalSessions.remove(name)
    }

    func setRouterBusyState(_ busy: Bool, line: String? = nil) {
        if routerBusy != busy { routerBusy = busy }
        if let line, routerActivityLine != line { routerActivityLine = line }
    }

    func dismissDirectReply() {
        if lastDirectReply?.isStreaming == true {
            cancelInputPipeline()
        }
        lastDirectReply = nil
    }

    /// 立即中断当前正在进行的输入管道流式回答或拆单（若已流出部分速答文字则保留在卡片上并结束流式状态）。
    func cancelInputPipeline() {
        activeInputTask?.cancel()
        activeInputTask = nil
        if var reply = lastDirectReply, reply.isStreaming {
            reply.isStreaming = false
            if reply.answerMarkdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                lastDirectReply = nil
            } else {
                lastDirectReply = reply
            }
        }
        sendingToRouter = false
        setRouterBusyState(false, line: "已停止生成 · 可继续追问或转为清单任务")
    }

    /// 后台静默预热常驻极速流式守护进程（仅当输入速度档位为 `.fastAgy` 默认极速档时预热，避免非极速档无谓拉起子进程）。
    func prewarmInputPipelineIfNeeded(defaults: UserDefaults = .standard) {
        guard InputSpeedProfile.current(in: defaults) == .fastAgy else { return }
        performPrewarmInputPipeline()
    }

    /// 将「主管速答卡」一键升级为清单任务（可选直接自动按建议派单）。
    @discardableResult
    func promoteDirectReplyToTask(_ reply: DirectSupervisorReply, autoAssign: Bool = false) -> Int64? {
        let rawTitle = reply.suggestedTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let firstLine = reply.question
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? "跟进事项"
        let finalTitle = String((rawTitle.isEmpty ? firstLine : rawTitle).prefix(WorkTask.maxTitle))
        let requestMD = """
        \(reply.question)

        ---
        ### 主管前期速答参考
        \(reply.answerMarkdown)
        """
        guard let taskID = createTask(.init(
            title: finalTitle,
            request: requestMD,
            source: .router,
            scope: reply.scope,
            items: reply.suggestedItems,
            by: "主管"
        )) else { return nil }

        if autoAssign, let tv = task(taskID) {
            let allocations: [SuperagentEngine.Allocation] = tv.items.map { item in
                var to = AssignHeuristic.suggest(item.text)
                if let role = to.role, !roles.contains(where: { $0.name == role }) { to = .you }
                return SuperagentEngine.Allocation(ord: item.ord, to: to)
            }
            let needsDir = AssignPreview.needsDirectory(
                changes: allocations.map { ($0.ord, $0.to) },
                roles: roles,
                scope: reply.scope
            )
            if !allocations.isEmpty, !needsDir {
                assign(taskID, allocations, oneTicket: true)
                noteEcho(taskID, WorklistEchoText.assigned(allocations))
            }
        }
        lastDirectReply = nil
        return taskID
    }

    /// 统一无损输入管道入口（供原生富输入舱、Web 工作台等共同调用）：
    /// - 简单问题 / 查进度 → 主管 1~3 秒无头直答（写入 `lastDirectReply`）；
    /// - 追问已有工单 / 任务 → 无损挂接并通过文件信箱投递；
    /// - 复杂任务 → 自动拆解清单项、匹配目录与历史经验卡，按 `envelope.autoAssign` 决定待确认或直接派单；
    /// - 无法无头处理或指定 `.terminal` 时 → 将多行内容落盘后无缝回退后台主管终端。
    @MainActor
    func submitInputPipeline(
        _ envelope: InputEnvelope,
        routerDir: String,
        knownProjects: [(name: String, path: String)] = []
    ) async -> InputPipelineOutcome {
        if sendingToRouter {
            return InputPipelineOutcome(ok: false, kind: .failed, message: "上一条指令正在处理，请稍候或点「停止」中断…")
        }
        let task = Task { @MainActor in
            await self.performSubmitInputPipeline(envelope, routerDir: routerDir, knownProjects: knownProjects)
        }
        activeInputTask = task
        let outcome = await task.value
        if activeInputTask == task {
            activeInputTask = nil
        }
        return outcome
    }

    /// 在「我的清单」内嵌栏直接向主管发送一句话（不切走当前工作清单视图！）：
    /// 1. 若匹配 `OrgJoinSpec.parse(trimmed)`（线上组织接入链接/口令），直接调用 `await org.register(phrase: trimmed)` 秒级接入组织，返回成功提示或错误原因；
    /// 2. 否则，确保主管终端已启动（若 `routerSession == nil` 或会话不在 tmux 中，自动调用 `await openRouter(dir: routerDir)` 并在侧栏静默收养 `onSessionCreated`，不切换用户的当前选中页面）；
    /// 3. 轮询等待主管窗格就绪（无对话框且进入空闲输入态，最多等 15 秒，刚新建启动时等 Agent 提示符出现），然后将用户的原话送入主管窗格执行，更新 `routerActivityLine` 并返回回声提示。
    @MainActor
    func sendToEmbeddedRouter(_ text: String, routerDir: String) async -> (ok: Bool, message: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return (false, "请先输入一句话指令或线上组织接入口令")
        }
        guard !sendingToRouter else {
            return (false, "上一条指令正在送达主管，请稍候…")
        }

        sendingToRouter = true
        routerBusy = true
        routerActivityLine = "正在把指令送达主管终端…"
        defer { sendingToRouter = false }

        // 1. 线上组织接入口令/链接：秒级直连注册，不经过终端
        if OrgJoinSpec.parse(trimmed) != nil {
            routerActivityLine = "正在识别并接入线上组织…"
            if let err = await org.register(phrase: trimmed) {
                sendingToRouter = false
                routerBusy = false
                await refreshRouterActivityOnce()
                return (false, "接入线上组织失败：\(err)")
            }
            reload()
            kick()
            let workspace = org.settings.workspace.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = workspace.isEmpty ? org.settings.serverURL : workspace
            sendingToRouter = false
            routerBusy = false
            await refreshRouterActivityOnce()
            return (true, "已接入「\(label)」，正在同步组织任务…")
        }

        // 2. 确保主管终端已启动且匹配当前配置的 Agent（静默拉起/自愈并通过 onSessionCreated 收养，不切走当前页面）
        let tmux = self.tmux
        let initialSnap = await Task.detached(priority: .userInitiated) { tmux.snapshot() }.value
        let existingRouter = initialSnap?.first(where: \.isRouter)
        let agentMismatch = existingRouter != nil
            && existingRouter?.isPlainShell == false
            && routerCommand == nil
            && !existingRouter!.matches(codingAgent: settings.codingAgent)
        let needsLaunch = agentMismatch || (routerSession == nil) || (existingRouter == nil) || (existingRouter?.isPlainShell == true)
        if agentMismatch {
            routerActivityLine = "正在切换主管 Agent（\(settings.codingAgent.label)）…"
            let prevError = actionError
            actionError = nil
            guard let name = await restartRouter(dir: routerDir) else {
                let reason = actionError ?? "无法重启主管终端"
                if actionError == nil { actionError = prevError }
                routerBusy = false
                routerActivityLine = "主管启动失败：\(reason)"
                return (false, "切换主管 Agent 失败：\(reason)")
            }
            if actionError == nil { actionError = prevError }
            if routerSession != name { routerSession = name }
        } else if needsLaunch {
            routerActivityLine = "主管未连接，正在为你自动拉起 \(settings.codingAgent.label)…"
            let prevError = actionError
            actionError = nil
            guard let name = await openRouter(dir: routerDir, forceRetype: true) else {
                let reason = actionError ?? "无法启动主管终端"
                if actionError == nil { actionError = prevError }
                routerBusy = false
                routerActivityLine = "主管启动失败：\(reason)"
                return (false, "唤醒主管终端失败：\(reason)")
            }
            if actionError == nil { actionError = prevError }
            if routerSession != name { routerSession = name }
        }

        // 3. 轮询等待主管窗格就绪（冷启动自适应给足 35s，单测自定义短超时不受影响）后送入用户原话
        let effectiveWait = (needsLaunch && routerReadyWait >= 15) ? 35.0 : routerReadyWait
        routerActivityLine = needsLaunch ? "等待主管终端就绪…" : "正在把指令送达主管终端…"
        var outcome = await waitForRouterAndSend(trimmed, routerDir: routerDir, timeout: effectiveWait)

        // 4. 一次自愈重连兜底：若原本在跑的主管会话在发话瞬间断线或退回 Shell，自动重启恢复并重发一次
        if outcome == .notStarted, !needsLaunch {
            routerActivityLine = "主管刚才断开了，正在重连并补发这句话…"
            let prevError = actionError
            actionError = nil
            if let name = await restartRouter(dir: routerDir) {
                if actionError == nil { actionError = prevError }
                if routerSession != name { routerSession = name }
                let retryWait = routerReadyWait >= 15 ? 35.0 : routerReadyWait
                routerActivityLine = "主管刚才断开了，正在重连并补发这句话…"
                outcome = await waitForRouterAndSend(trimmed, routerDir: routerDir, timeout: retryWait)
            } else if actionError == nil {
                actionError = prevError
            }
        }

        switch outcome {
        case .delivered:
            routerBusy = true
            routerActivityLine = "主管已收到，正在拆解任务…"
            kick()
            return (true, "已发给主管，拆好后会自动出现在清单里")
        case .dialog:
            routerBusy = false
            routerActivityLine = "主管正等你确认弹窗 · 点右侧「打开主管终端」处理"
            return (false, "主管正等你确认弹窗，请点右侧「打开主管终端」处理后再发")
        case .busy:
            routerBusy = true
            routerActivityLine = "主管正在处理上一条指令，暂时忙碌…"
            return (false, "主管正在处理上一条指令，可稍后再试或点右侧「打开主管终端」直接接手")
        case .notStarted:
            routerBusy = false
            routerActivityLine = "主管终端尚未就绪 · 点右侧「打开主管终端」查看"
            return (false, "等待主管终端就绪超时，请稍后重试或点右侧「打开主管终端」查看")
        }
    }

    private enum EmbeddedSendOutcome: Sendable {
        case delivered
        case dialog
        case busy
        case notStarted
    }

    private func waitForRouterAndSend(_ text: String, routerDir: String, timeout: Double) async -> EmbeddedSendOutcome {
        let tmux = self.tmux
        let deadline = Date().addingTimeInterval(max(timeout, 1))
        var lastOutcome: EmbeddedSendOutcome = .notStarted

        while true {
            let step = await Task.detached(priority: .userInitiated) { () -> EmbeddedSendOutcome? in
                guard let snap = tmux.snapshot(), let pane = snap.first(where: \.isRouter) else {
                    return nil
                }
                guard let state = tmux.paneState(pane.pane), !SuperagentPane.isShell(state.command) else {
                    return nil
                }
                let screen = tmux.capture(pane.pane, lines: 40)
                if let keys = SuperagentTmux.trustDialogKeys(screen, for: routerDir) {
                    for (idx, key) in keys.enumerated() {
                        if idx > 0 { try? await Task.sleep(nanoseconds: 200_000_000) }
                        tmux.sendKey(pane.pane, key)
                    }
                    try? await Task.sleep(nanoseconds: 800_000_000)
                    return nil
                }
                if SuperagentTmux.showsDialog(screen) {
                    return .dialog
                }
                let lowerCmd = state.command.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
                let isAgy = lowerCmd == "agy" || lowerCmd.hasPrefix("agy ") || lowerCmd.hasSuffix("/agy")
                if isAgy {
                    if !SuperagentTmux.isAgyIdle(screen) {
                        return screen.lowercased().contains("esc to cancel") ? .busy : nil
                    }
                } else {
                    let tailLower = screen.split(separator: "\n")
                        .map { $0.trimmingCharacters(in: .whitespaces) }
                        .filter { !$0.isEmpty }
                        .suffix(12)
                        .joined(separator: "\n")
                        .lowercased()
                    let quiet = Date().timeIntervalSince1970 - Double(state.activity)
                    let streaming = tailLower.contains("esc to cancel") || tailLower.contains("esc to interrupt")
                    if streaming { return .busy }
                    let promptVisible = Self.hasInteractivePrompt(screen)
                    if quiet < Self.busyWindow && !(quiet >= 1.5 && promptVisible) {
                        return promptVisible ? .busy : nil
                    }
                }
                tmux.type(pane.pane, text)
                try? await Task.sleep(nanoseconds: 350_000_000)
                if let after = tmux.paneState(pane.pane), !SuperagentPane.isShell(after.command) {
                    return .delivered
                }
                return .notStarted
            }.value

            if let step {
                switch step {
                case .delivered: return .delivered
                case .dialog: return .dialog
                case .busy: lastOutcome = .busy
                case .notStarted: lastOutcome = .notStarted
                }
            } else {
                lastOutcome = .notStarted
            }

            if Date() >= deadline {
                return lastOutcome
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
    }

    private func refreshRouterActivityOnce() async {
        let tmux = self.tmux
        let snap = await Task.detached(priority: .utility) { tmux.snapshot() }.value
        if let snap {
            let pane = snap.first(where: \.isRouter)
            if pane?.session != routerSession { routerSession = pane?.session }
            await updateRouterActivity(pane: pane)
        } else if routerSession == nil {
            let idle = "主管就绪 · 简单问题流式秒回，把握 ≥90% 的任务直接执行"
            if routerActivityLine != idle { routerActivityLine = idle }
        }
    }

    /// 根据最新 tmux 快照轻量抓取主管窗格底部 25 行（全程在后台线程，不阻塞主线程），更新 `routerBusy` 与 `routerActivityLine`。
    private func updateRouterActivity(pane: SuperagentPane?) async {
        if sendingToRouter {
            if !routerBusy { routerBusy = true }
            return
        }
        guard let pane else {
            if routerBusy { routerBusy = false }
            let idle = "主管就绪 · 简单问题流式秒回，把握 ≥90% 的任务直接执行"
            if routerActivityLine != idle { routerActivityLine = idle }
            return
        }
        let agentLabel = settings.codingAgent.label
        let recentlyTyped = Date().timeIntervalSince(routerTypedAt) < 12
        if pane.isPlainShell {
            let busy = recentlyTyped
            let line = busy
                ? "主管终端正在启动（\(agentLabel)）…"
                : "主管已退回命令行 · 发话或切去终端时会自动恢复"
            if routerBusy != busy { routerBusy = busy }
            if routerActivityLine != line { routerActivityLine = line }
            return
        }
        if !sendingToRouter, !routerBusy, let app = NSApp, !app.occlusionState.contains(.visible) {
            return
        }
        let tmux = self.tmux
        let now = clock()
        let isAgy = pane.matches(codingAgent: .antigravity)
        let target = pane.pane
        let activity = pane.activity
        let (busy, line) = await Task.detached(priority: .utility) { () -> (Bool, String) in
            let screen = tmux.capture(target, lines: 25)
            return Self.evaluateRouterScreen(
                screen,
                isAgy: isAgy,
                activity: activity,
                now: now,
                recentlyTyped: recentlyTyped,
                agentLabel: agentLabel
            )
        }.value
        guard !sendingToRouter else { return }
        if routerBusy != busy { routerBusy = busy }
        if routerActivityLine != line { routerActivityLine = line }
    }

    nonisolated static func evaluateRouterScreen(
        _ screen: String,
        isAgy: Bool,
        activity: Int,
        now: Double,
        recentlyTyped: Bool,
        agentLabel: String
    ) -> (busy: Bool, line: String) {
        if SuperagentTmux.showsDialog(screen) {
            return (false, "主管正等你确认弹窗 · 点右侧「打开主管终端」处理")
        }
        let nonEmpty = screen.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let tailLower = nonEmpty.suffix(12).joined(separator: "\n").lowercased()
        let busy: Bool
        if isAgy {
            if tailLower.contains("esc to cancel") {
                busy = true
            } else if SuperagentTmux.isAgyIdle(screen) {
                busy = false
            } else {
                busy = recentlyTyped || (now - Double(activity) < busyWindow)
            }
        } else {
            if tailLower.contains("esc to cancel") || tailLower.contains("esc to interrupt") {
                busy = true
            } else {
                busy = now - Double(activity) < busyWindow
            }
        }
        let line = extractRouterActivityLine(screen: screen, isBusy: busy, agentLabel: agentLabel)
        return (busy, line)
    }

    /// 从主管窗格底部提炼一句干净的人类可读动态（过滤横线、底栏提示、Auto mode、ASCII logo 等装饰噪点）。
    nonisolated static func extractRouterActivityLine(screen: String, isBusy: Bool, agentLabel: String) -> String {
        let rawLines = screen.split(separator: "\n", omittingEmptySubsequences: false)
        for raw in rawLines.reversed() {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if !isBusy && isPromptInputLine(trimmed) { continue }
            if let cleaned = cleanRouterLine(trimmed) {
                return cleaned
            }
        }
        if isBusy {
            return "主管正在分析拆解你的指令…"
        }
        return "主管在线就绪（\(agentLabel)）· 可随时发话或切去终端"
    }

    nonisolated private static func hasInteractivePrompt(_ screen: String) -> Bool {
        let lines = screen.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .suffix(8)
        return lines.contains { line in
            let lower = line.lowercased()
            return line.hasPrefix("❯") || line.hasPrefix(">") || lower.contains("? for shortcuts") || lower.contains("try \"")
        }
    }

    nonisolated private static func isPromptInputLine(_ line: String) -> Bool {
        let stripped = line.trimmingCharacters(in: CharacterSet(charactersIn: "│┃║ \t"))
        return stripped.hasPrefix("❯") || stripped.hasPrefix(">") || stripped.hasPrefix("›")
            || stripped.hasPrefix("»") || stripped.hasPrefix("$ ") || stripped.hasPrefix("% ")
    }

    nonisolated private static func cleanRouterLine(_ raw: String) -> String? {
        // 去掉两侧竖框线
        var s = raw.trimmingCharacters(in: CharacterSet(charactersIn: "│┃║ \t"))
        guard !s.isEmpty else { return nil }

        // 过滤包含块状 ASCII logo / 框角字符的行
        let artScalars = CharacterSet(charactersIn: "█▀▄▌▐░▒▓╔╗╚╝╭╮╰╯┌┐└┘├┤┬┴┼═━─┄┈")
        let artCount = s.unicodeScalars.filter { artScalars.contains($0) }.count
        if artCount >= 2 { return nil }
        if s.unicodeScalars.allSatisfy({ CharacterSet(charactersIn: "─━═┄┈-=_*~·•.…|/\\+`^ \t").contains($0) }) {
            return nil
        }

        let lower = s.lowercased()
        let noiseMarkers = [
            "? for shortcuts", "esc to cancel", "esc to interrupt",
            "auto mode:", "auto mode", "shift+tab", "tab to toggle",
            "ctrl+", "cmd+", "enter to send", "enter to submit",
            "bypass permissions", "permission mode", "dontask", "plan mode", "accept edits",
            "context left", "context window", "tokens used",
            "welcome to claude", "welcome to antigravity", "tips for getting started",
            "claude code v", "antigravity v", "/help for", "type /help",
            "type your message", "ask anything", "message claude", "try \"",
            "[tfa·r",
        ]
        if noiseMarkers.contains(where: { lower.contains($0) }) { return nil }

        // 去掉前缀图标/旋转指示符
        let leadingNoise = CharacterSet(charactersIn: "●•⏺◆◇▸▹↳⎿✻✳✶✢✓✔⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏❯>›» \t")
        while let first = s.unicodeScalars.first, leadingNoise.contains(first) {
            s.unicodeScalars.removeFirst()
        }
        s = s.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        guard !s.isEmpty else { return nil }

        let cleanedLower = s.lowercased()
        if cleanedLower == "thinking" || cleanedLower == "thinking..." || cleanedLower == "thinking…"
            || cleanedLower == "working" || cleanedLower == "working..." || cleanedLower == "working…" {
            return nil
        }

        // 过滤仅含路径或仅含 1 个字符的碎行
        if s.hasPrefix("~/") || s.hasPrefix("/Users/") || s.hasPrefix("/private/") {
            if !s.contains(" ") { return nil }
        }
        let meaningfulCount = s.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || $0.value >= 0x4E00 }.count
        guard meaningfulCount >= 2 else { return nil }

        if s.count > 100 {
            return String(s.prefix(100)) + "…"
        }
        return s
    }

    // MARK: - Pass

    func pass() async {
        if passing { again = true; return }
        passing = true
        defer { passing = false }
        repeat {
            again = false
            await passOnce()
        } while again
    }

    private func passOnce() async {
        guard let engine else { return }
        let store = engine.store
        let fired = !((try? engine.fireSchedules(at: Date(timeIntervalSince1970: clock()))) ?? []).isEmpty
        let expired = ((try? engine.expireCandidates()) ?? 0) > 0
        var didMutate = fired || expired
        let open = (try? store.tickets(endedLimit: 0)) ?? []
        let due = (try? store.dueEffects(now: clock())) ?? []
        passCount &+= 1
        let shouldCheckRouter = routerSession != nil && (sendingToRouter || routerBusy || passCount % 5 == 1)
        // 没有打开的工单、没有到期的副作用且无需轮询主管：一次轻量检查就结束，不 fork tmux（空闲主管每 ~10s 查一次，完全空闲每 ~30s 兜底查一次）。
        guard !open.isEmpty || !due.isEmpty || shouldCheckRouter || passCount % 15 == 1 else {
            if routerSession == nil, !sendingToRouter, routerBusy { routerBusy = false }
            if didMutate {
                await reloadInBackground()
            } else {
                await reloadIfChanged()
            }
            return
        }
        let tmux = self.tmux
        let snap = await Task.detached(priority: .utility) { tmux.snapshot() }.value
        if let snap {
            seedLiveLocalSessions(Set(snap.map(\.session)))
            let routerPane = snap.first(where: \.isRouter)
            let router = routerPane?.session
            if router != routerSession { routerSession = router }
            let agents = Set(snap.filter { $0.agent != nil }.map(\.session))
            if agents != agentSessions { agentSessions = agents }
            await updateRouterActivity(pane: routerPane)
        }
        if await reconcile(open: open, snap: snap) {
            didMutate = true
        }
        // 先通知 / 中断 / 转达 / 送达，最后才启动新的（唤醒优先于新建）。
        let order: [EffectKind] = [.notify, .stop, .relay, .deliver, .launch]
        let ready = ((try? store.dueEffects(now: clock())) ?? []).sorted {
            (order.firstIndex(of: $0.kind)!, $0.createdAt) < (order.firstIndex(of: $1.kind)!, $1.createdAt)
        }
        var spawnedMore = false
        for e in ready {
            didMutate = true
            let outcome = await perform(e, snap: snap)
            switch outcome {
            case .done:
                try? store.completeEffect(e)
                if e.kind == .launch || e.kind == .stop { spawnedMore = true }
            case .later(let s): try? store.deferEffect(e, until: clock() + s)
            case .failed(let msg):
                if let n = try? store.failEffect(e, error: msg, now: clock()) { try? engine.effectFailed(e, error: msg, attempts: n) }
            }
        }
        if spawnedMore, !((try? store.dueEffects(now: clock())) ?? []).isEmpty {
            again = true
        }
        if didMutate {
            await reloadInBackground()
        } else {
            await reloadIfChanged()
        }
    }

    /// 与 tmux 对账：会话没了 → sessionLost；agent 退出 → agentExited；停下没回报 → workerIdle。
    /// 都要连续两轮看到才算（避开启动瞬间和一次性的查询失败）。返回是否产生了写库变更。
    @discardableResult
    private func reconcile(open: [Ticket], snap: [SuperagentPane]?) async -> Bool {
        guard let engine, let snap else { return false }
        var mutated = false
        let now = clock()
        let launching = Set(((try? engine.store.effects()) ?? []).filter { $0.kind == .launch }.compactMap { Int64($0.key) })
        for t in open {
            guard let view = try? engine.view(t), let a = view.assignment, a.state == .running, !launching.contains(t.id) else {
                lostPasses[t.id] = nil; exitedPasses[t.id] = nil; agyIdleSince[t.id] = nil
                continue
            }
            guard let pane = pane(for: t, in: snap) else {
                lostPasses[t.id, default: 0] += 1
                if lostPasses[t.id]! >= 2 {
                    lostPasses[t.id] = nil
                    agyIdleSince[t.id] = nil
                    try? engine.sessionLost(t.id)
                    mutated = true
                }
                continue
            }
            lostPasses[t.id] = nil
            if pane.isPlainShell {
                exitedPasses[t.id, default: 0] += 1
                if exitedPasses[t.id]! >= 2 {
                    exitedPasses[t.id] = nil
                    agyIdleSince[t.id] = nil
                    let tail = await tailOf(pane.pane)
                    try? engine.agentExited(t.id, lastOutput: tail)
                    mutated = true
                }
                continue
            }
            exitedPasses[t.id] = nil
            guard view.stage == .working(queued: false), view.pendingInputs == 0 else {
                agyIdleSince[t.id] = nil
                continue
            }
            let sinceTurn = now - (t.turnAt ?? a.startedAt ?? now)
            if pane.matches(codingAgent: .antigravity) {
                let tmux = self.tmux
                let screen = await Task.detached(priority: .utility) { tmux.capture(pane.pane, lines: 24) }.value
                guard SuperagentTmux.isAgyIdle(screen) else {
                    agyIdleSince[t.id] = nil
                    continue
                }
                let start = agyIdleSince[t.id] ?? { agyIdleSince[t.id] = now; return now }()
                let quiet = now - start
                let threshold = SuperagentTmux.hasNetworkError(screen) ? min(15, settings.idleSeconds) : settings.idleSeconds
                if quiet >= threshold, sinceTurn >= min(15, settings.idleSeconds) {
                    agyIdleSince[t.id] = nil
                    let tail = await tailOf(pane.pane)
                    try? engine.workerIdle(t.id, lastOutput: tail)
                    mutated = true
                }
                continue
            }
            let quiet = now - Double(pane.activity)
            if quiet >= settings.idleSeconds, sinceTurn >= settings.idleSeconds {
                let tail = await tailOf(pane.pane)
                try? engine.workerIdle(t.id, lastOutput: tail)
                mutated = true
            }
        }
        return mutated
    }

    private func tailOf(_ target: String) async -> String {
        let tmux = self.tmux
        return await Task.detached(priority: .utility) { tmux.tail(target) }.value
    }

    // MARK: - 副作用

    enum Outcome: Equatable {
        case done
        /// 稍后再试（不计失败），秒。
        case later(Double)
        case failed(String)
    }

    private func perform(_ e: Effect, snap: [SuperagentPane]?) async -> Outcome {
        guard let engine else { return .later(5) }
        switch e.kind {
        case .notify:
            // 任务 × 阶段的通知 key 是 `A-<id>`（工单的仍是纯数字）：点通知打开任务卡，所以带上任务号。
            if e.key.hasPrefix("A-") {
                if let id = Int64(e.key.dropFirst(2)), let n = try? engine.takeTaskNotification(id) { postNotification?(n.title, n.body, id) }
            } else if let id = Int64(e.key), let n = try? engine.takeNotification(id) {
                postNotification?(n.title, n.body, nil)
            }
            return .done
        case .stop:
            // 快照偶尔失败：停止命令不能丢，稍后再来。
            guard let snap else { return .later(3) }
            guard let id = Int64(e.key), let t = try? engine.store.ticket(id), let pane = pane(for: t, in: snap) else { return .done }
            // 常驻 Agent 已经在做别的单了：不打断它。
            if role(for: t).standing {
                let busySessions = (try? engine.busySessions(role: t.role, excluding: id)) ?? []
                if busySessions.contains(pane.session) { return .done }
            }
            let tmux = self.tmux
            await Task.detached { Self.interrupt(tmux, pane.pane) }.value
            return .done
        case .relay:
            return await performRelay(e, snap: snap)
        case .deliver:
            guard let id = Int64(e.key) else { return .done }
            return await performDeliver(e, id, snap: snap)
        case .launch:
            guard let id = Int64(e.key) else { return .done }
            return await performLaunch(id, snap: snap)
        }
    }

    /// 终端能不能落键：agent 在跑、此刻没输出、人最近没在里面打字。
    /// `agy` 空闲时每 ~2 秒刷新心跳使 `window_activity` 持续变化，因此对 `agy` 跳过此处的 `busyWindow` 预筛，由 `typeAndCheck` 读屏幕底栏精确判断。
    private func gate(_ pane: SuperagentPane) -> Outcome? {
        if pane.isPlainShell { return .later(5) }
        if !pane.matches(codingAgent: .antigravity), clock() - Double(pane.activity) < Self.busyWindow { return .later(2) }
        if userTypedRecently?(pane.session) == true { return .later(5) }
        return nil
    }

    /// 最近这么多秒内有输出 = 忙（agent 正在出字，打进去会被吞或打断）。
    nonisolated static let busyWindow: Double = 4
    /// 对话框持续这么久没人处理：不再默默等，进「需要你」/ 通知人。
    static let dialogPatience: Double = 180

    private func performLaunch(_ id: Int64, snap: [SuperagentPane]?) async -> Outcome {
        guard let engine, let snap else { return .later(3) }
        guard let t = try? engine.store.ticket(id), t.isOpen else { return .done }
        guard let a = try? engine.store.latestAssignment(id), a.state == .pending else { return .done }
        // 槽位：默认 3 个并发；人的跟进 / 重试 / 恢复额外 +1。
        let wake = a.reason != "accepted"
        let busy = (try? engine.busyCount(excluding: id)) ?? 0
        if busy >= settings.slots + (wake ? 1 : 0) { return .later(3) }
        let role = role(for: t)
        // 每次启动前写好角色的 prompt：角色可能刚由主管新建，或被人改过。
        if workerCommand == nil { _ = try? SuperagentPrompts.installRole(role, acceptance: settings.acceptance) }
        if role.standing { return await performStandingLaunch(t, a, role, snap: snap) }
        let roleRunning = (try? engine.runningCount(role: role.name, excluding: id)) ?? 0
        let roleCap = min(settings.slots, role.maxConcurrency) + (wake ? 1 : 0)
        if roleRunning >= roleCap { return .later(3) }

        let tmux = self.tmux
        let root = worktreeRoot
        let existing = snap.first { $0.ticket == id }
        let kickoff: String
        if let task = t.taskID, t.request.count > 1500 {
            // 属于任务的工单请求文本很长（清单项多）：开场只打一行，让它自己读全部（注意事项 D-07）。
            kickoff = "[TFA #\(id)] 任务 A-\(task)「\(t.title)」，tfa read ticket \(id) 读全部。"
        } else {
            let task = t.taskID.map { "（任务 A-\($0)）" } ?? ""
            kickoff = "[TFA #\(id)] 你负责工单 #\(id)「\(t.title)」\(task)。先运行 tfa read ticket 读取请求原文和全部消息，然后开始。"
        }
        let customCmd = workerCommand?(t, kickoff)
        let codingAgent = settings.codingAgent
        let makeCommand: @Sendable (String) -> String = { preparedDir in
            customCmd ?? Self.defaultWorkerCommand(for: codingAgent, t, role: role, kickoff: kickoff, trustedDir: preparedDir)
        }
        let wait = launchWait
        let taken = Set(snap.map(\.session))
        let sentAt = clock()
        let key = existing?.pane ?? ""
        let mayRetype = key.isEmpty || clock() - (retypedAt[key] ?? 0) > 30
        if existing?.isPlainShell == true {
            guard mayRetype else { return .later(10) } // 上一次打的启动命令还没跑起来
            retypedAt[key] = clock()
        }
        let result = await Task.detached(priority: .userInitiated) {
            Self.launch(tmux, ticket: t, existing: existing, taken: taken, root: root, makeCommand: makeCommand, wait: wait, mayRetype: mayRetype)
        }.value
        switch result {
        case .success(let r):
            do { try engine.launched(id, session: r.session, dir: r.dir, branch: r.branch, agentStarted: r.started, sentAt: sentAt) }
            catch { return .failed("\(error)") }
            if r.created { onSessionCreated?(r.session, false) }
            return .done
        case .failure(let e):
            return .failed("\(e)")
        }
    }

    /// 常驻角色：一个终端先后处理这个角色的所有单，一次一张。终端没有（或 agent 退出了）就按角色定义
    /// 生成它；它在跑就把新单的开场白打进去。同一终端里已经知道的单（跟进 / 重试）交给 deliver。
    private func performStandingLaunch(_ t: Ticket, _ a: Assignment, _ role: Role, snap: [SuperagentPane]) async -> Outcome {
        guard let engine else { return .later(3) }
        let id = t.id
        if (try? engine.agentBusy(role.name, excluding: id)) ?? true { return .later(3) }
        // 快照可能是这一轮开头的：同一轮里前一张单也许刚建了这个角色的终端。
        let tmux = self.tmux
        let live = await Task.detached(priority: .userInitiated) { tmux.snapshot() }.value ?? snap
        let busySessions = (try? engine.busySessions(role: role.name, excluding: id)) ?? []
        let idlePanes = live.filter { $0.agent == role.name && !busySessions.contains($0.session) }
        var existing: SuperagentPane?
        if a.reason != "accepted", !t.session.isEmpty {
            existing = idlePanes.first { $0.session == t.session }
        }
        if existing == nil {
            let alive = idlePanes.filter { !$0.isPlainShell }
            let preferred = workerCommand == nil ? alive.first { $0.matches(codingAgent: settings.codingAgent) } : nil
            existing = preferred ?? alive.first ?? idlePanes.first
        }
        var taken = Set(live.map(\.session))
        // 若用户在设置里切换了执行 Agent（如 Claude ↔ Antigravity），而常驻角色空闲会话里仍跑着旧 Agent，
        // 在接新单前回收旧会话并用新 Agent 重建，确保所有角色统一运行在当前设置的 Agent 上。
        if let pane = existing, !pane.isPlainShell, workerCommand == nil, a.reason == "accepted",
           !pane.matches(codingAgent: settings.codingAgent) {
            await Task.detached(priority: .userInitiated) { _ = tmux.run(["kill-session", "-t", "=\(pane.session)"]) }.value
            taken.remove(pane.session)
            existing = nil
        }
        let kickoff: String
        if let task = t.taskID, t.request.count > 1500 {
            // 同每单一个终端的角色：请求文本太长只打一行（注意事项 D-07）。
            kickoff = "[TFA #\(id)·a\(a.id)] 任务 A-\(task)「\(t.title)」交给你（\(role.name)），tfa read ticket \(id) 读全部；本单的 tfa 命令都带 --ticket \(id)。"
        } else {
            let task = t.taskID.map { "（任务 A-\($0)）" } ?? ""
            kickoff = "[TFA #\(id)·a\(a.id)] 新工单 #\(id)「\(t.title)」\(task)交给你（\(role.name)）。先运行 tfa read ticket \(id) 读取请求原文和全部消息，然后开始；本单的 tfa 命令都带 --ticket \(id)。"
        }
        let dir = agentsRoot.appendingPathComponent(role.name, isDirectory: true).path
        let sentAt = clock()
        if let pane = existing, !pane.isPlainShell {
            // 同一会话里已经交给过它的单：排队的消息走 deliver（开头带工单号）。
            if a.reason != "accepted", pane.session == t.session {
                do { try engine.launched(id, session: pane.session, dir: dir, branch: "", agentStarted: false, sentAt: sentAt) }
                catch { return .failed("\(error)") }
                return .done
            }
            if let wait = gate(pane) { return wait }
            switch await typeAndVerify(pane.pane, kickoff, marker: "#\(id)·a\(a.id)") {
            case .dialog:
                if dialogStuck(key: EffectKind.launch.rawValue + String(id)) {
                    try? engine.deliveryBlocked(id, reason: "「\(role.name)」的终端在等人确认一个对话框，新工单送不进去")
                }
                return .later(5)
            case .notReady: return .later(3)
            case .notEchoed: return .failed("没有在「\(role.name)」的终端 \(pane.session) 里看到新工单的开场白")
            case .delivered: break
            }
            dialogSince[EffectKind.launch.rawValue + String(id)] = nil
            do { try engine.launched(id, session: pane.session, dir: dir, branch: "", agentStarted: true, sentAt: sentAt) }
            catch { return .failed("\(error)") }
            return .done
        }
        // 还没有这个角色的终端（或里面的 agent 退出了）：按角色定义生成。
        let customCmd = workerCommand?(t, kickoff)
        let codingAgent = settings.codingAgent
        let makeCommand: @Sendable (String) -> String = { preparedDir in
            customCmd ?? Self.defaultWorkerCommand(for: codingAgent, t, role: role, kickoff: kickoff, trustedDir: preparedDir)
        }
        let wait = launchWait
        let key = existing?.pane ?? ""
        let mayRetype = key.isEmpty || clock() - (retypedAt[key] ?? 0) > 30
        if existing != nil {
            guard mayRetype else { return .later(10) }
            retypedAt[key] = clock()
        }
        let name = role.name
        let snapExisting = existing
        let snapTaken = taken
        let result = await Task.detached(priority: .userInitiated) {
            Self.launch(tmux, ticket: t, existing: snapExisting, taken: snapTaken, root: URL(fileURLWithPath: dir),
                        makeCommand: makeCommand, wait: wait, mayRetype: mayRetype, agent: name)
        }.value
        switch result {
        case .success(let r):
            do { try engine.launched(id, session: r.session, dir: r.dir, branch: "", agentStarted: r.started, sentAt: sentAt) }
            catch { return .failed("\(error)") }
            if r.created {
                agentSessions.insert(r.session)
                onSessionCreated?(r.session, false)
            }
            return .done
        case .failure(let e):
            return .failed("\(e)")
        }
    }

    private func performDeliver(_ e: Effect, _ id: Int64, snap: [SuperagentPane]?) async -> Outcome {
        guard let engine, let snap else { return .later(3) }
        guard let t = try? engine.store.ticket(id), t.isOpen else { return .done }
        let pending = (try? engine.store.undelivered(id)) ?? []
        guard let last = pending.last else { return .done }
        guard let pane = pane(for: t, in: snap) else { return .later(5) }
        // 常驻 Agent 在做别的单：跟进等它这一轮结束再送，且不打断同一会话里正在跑的另一张单。
        if role(for: t).standing {
            if (try? engine.agentBusy(t.role, excluding: id)) ?? true { return .later(3) }
            let busySessions = (try? engine.busySessions(role: t.role, excluding: id)) ?? []
            if busySessions.contains(pane.session) { return .later(3) }
        }
        if let wait = gate(pane) { return wait }
        // 唤醒一个已经停下（交付 / 受阻 / 失败 / 未回报）的工单：占一个槽，人的跟进可以多用 1 个。
        if [.ready, .blocked, .failed, .waiting].contains(t.reportState),
           ((try? engine.busyCount(excluding: id)) ?? 0) >= settings.slots + 1 { return .later(3) }
        let payloadURL = try? InputPipeStore.writeTicketInputPayload(ticketID: id, inputs: pending)
        let wakeLine = InputPipeStore.makeTicketWakeLine(ticketID: id, inputs: pending, payloadURL: payloadURL)
        let sentAt = clock()
        switch await typeAndVerify(pane.pane, wakeLine, marker: "#\(id)·i\(last.id)") {
        case .dialog:
            if dialogStuck(e) { try? engine.deliveryBlocked(id, reason: "执行终端在等人确认一个对话框，消息送不进去") }
            return .later(5)
        case .notReady: return .later(3)
        case .notEchoed: return .failed("没有在执行终端 \(pane.session) 里看到送达的消息")
        case .delivered: break
        }
        dialogSince[e.kind.rawValue + e.key] = nil
        try? engine.delivered(id, inputIDs: pending.map(\.id), sentAt: sentAt)
        return .done
    }

    private func performRelay(_ e: Effect, snap: [SuperagentPane]?) async -> Outcome {
        guard let engine, let snap else { return .later(3) }
        let relays = (try? engine.store.pendingRelays()) ?? []
        guard let last = relays.last else { return .done }
        let pane = snap.first(where: \.isRouter)
        // 主管断线或退回 Shell：若注入了自愈目录提供器（生产环境）且不在 20s 冷却内，按需自动唤醒主管并在下轮 Pass 送达。
        if pane == nil || pane?.isPlainShell == true {
            if let dirProvider = autoHealRouterDirectory, clock() - routerAutoHealAt >= 20 {
                routerAutoHealAt = clock()
                let dir = dirProvider()
                _ = await openRouter(dir: dir, forceRetype: true)
                return .later(3)
            }
            guard let pane else { return .later(10) }
            if let wait = gate(pane) { return wait }
        }
        guard let pane else { return .later(10) }
        if let wait = gate(pane) { return wait }
        // 每批一个唯一标记：同一工单的几种回报开头一样，只看开头会把上一批的回显当成这一批。
        let marker = "[TFA·r\(last.id)]"
        var text = marker + " " + relays.map(\.text).joined(separator: " ｜ ")
        if text.count > 3000 { text = String(text.prefix(3000)) + "…（用 tfa read 查看全部）" }
        switch await typeAndVerify(pane.pane, text, marker: marker) {
        case .dialog:
            if dialogStuck(e) { postNotification?("主管在等你确认", "主管终端里有一个对话框，工单的回报暂时送不进去。", nil) }
            return .later(5)
        case .notReady: return .later(3)
        case .notEchoed: return .failed("没有在主管终端里看到转达的消息")
        case .delivered: break
        }
        dialogSince[e.kind.rawValue + e.key] = nil
        try? engine.relayed(relays.map(\.id))
        return .done
    }

    /// 同一个副作用连续撞上对话框超过 `dialogPatience`：只报一次。
    private func dialogStuck(_ e: Effect) -> Bool { dialogStuck(key: e.kind.rawValue + e.key) }

    private func dialogStuck(key: String) -> Bool {
        guard let since = dialogSince[key] else { dialogSince[key] = clock(); return false }
        guard since > 0, clock() - since >= Self.dialogPatience else { return false }
        dialogSince[key] = -1 // 报过了；送达后清掉
        return true
    }

    /// 打字送入并核验：稍等后在窗格里找标记（「已发送」≠「已送达」）。
    private func typeAndVerify(_ target: String, _ text: String, marker: String) async -> Typed {
        let tmux = self.tmux
        let wait = echoWait
        return await Task.detached(priority: .userInitiated) {
            Self.typeAndCheck(tmux, target, text: text, marker: marker, wait: wait)
        }.value
    }

    // 阻塞的 tmux 步骤（在后台线程上跑）。

    nonisolated static func makeRouter(_ tmux: SuperagentTmux, dir: String, command: String, mayRetype: Bool) -> Result<(String, Bool), Error> {
        let snap = tmux.snapshot() ?? []
        if let existing = snap.first(where: \.isRouter) {
            // 主管终端还在，但里面的 Agent 已经退出（回到 shell）：重新启动当前配置的 Agent。
            if existing.isPlainShell, mayRetype {
                tmux.type(existing.pane, "cd \(SuperagentTmux.quote(dir)) && \(command)")
                return .success((existing.session, true))
            }
            return .success((existing.session, false))
        }
        let name = SuperagentTmux.sessionName("主管", taken: Set(snap.map(\.session)))
        do {
            _ = try tmux.newSession(name: name, dir: dir, router: true, command: command)
            return .success((name, true))
        } catch { return .failure(error) }
    }

    enum Typed { case delivered, notEchoed, dialog, notReady }

    nonisolated static func typeAndCheck(_ tmux: SuperagentTmux, _ target: String, text: String, marker: String, wait: Double) -> Typed {
        // 快照可能是十几秒前的：落键前再确认一次 agent 还在、此刻没在出字。
        guard let state = tmux.paneState(target), !SuperagentPane.isShell(state.command) else { return .notReady }
        let screen = tmux.capture(target, lines: 40)
        let lowerCmd = state.command.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let isAgy = lowerCmd == "agy" || lowerCmd.hasPrefix("agy ") || lowerCmd.hasSuffix("/agy")
        if isAgy {
            guard SuperagentTmux.isAgyIdle(screen) else { return .notReady }
        } else {
            guard Date().timeIntervalSince1970 - Double(state.activity) >= busyWindow else { return .notReady }
        }
        // 对话框（信任文件夹 / 权限确认）开着：打字 + 回车会替人选项，等人处理完。
        if SuperagentTmux.showsDialog(screen) { return .dialog }
        tmux.type(target, text)
        Thread.sleep(forTimeInterval: wait)
        return tmux.capture(target, lines: 400).contains(marker) ? .delivered : .notEchoed
    }

    nonisolated static func interrupt(_ tmux: SuperagentTmux, _ target: String) {
        guard let cmd = tmux.paneState(target)?.command, !SuperagentPane.isShell(cmd) else { return }
        if cmd.lowercased().contains("axis-claude") {
            tmux.sendKey(target, "C-c")
            return
        }
        tmux.sendKey(target, "Escape")
        Thread.sleep(forTimeInterval: 0.3)
        tmux.sendKey(target, "Escape")
        Thread.sleep(forTimeInterval: 0.4)
    }

    typealias Launched = (session: String, dir: String, branch: String, started: Bool, created: Bool)

    /// 准备目录 → 找到或建执行终端 → 前台是 shell 就打入 agent 命令并等它起来。
    /// `agent` = 常驻角色的名字：终端以角色命名、打上 `@tfa_agent`，目录就是 `root`（角色自己的目录）。
    nonisolated static func launch(_ tmux: SuperagentTmux, ticket t: Ticket, existing: SuperagentPane?, taken: Set<String>,
                                   root: URL, makeCommand: (String) -> String, wait: Double, mayRetype: Bool = true,
                                   agent: String? = nil) -> Result<Launched, Error> {
        do {
            var dir = t.dir, branch = t.branch
            if agent != nil {
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                (dir, branch) = (root.path, "")
            } else if dir.isEmpty || !FileManager.default.fileExists(atPath: dir) {
                (dir, branch) = try SuperagentTmux.prepareDirectory(repo: t.repo, ticket: t.id, worktree: t.worktree, root: root,
                                                                    fresh: t.dir.isEmpty)
            }
            let commandLine = makeCommand(dir)
            var session = existing?.session ?? ""
            var target = existing?.pane ?? ""
            var created = false
            if existing == nil {
                session = SuperagentTmux.sessionName(agent ?? "工单\(t.id)·\(t.title.prefix(14))", taken: taken)
                target = try tmux.newSession(name: session, dir: dir, ticket: agent == nil ? t.id : nil, agent: agent, command: commandLine)
                created = true
            }
            if let p = existing, !p.isPlainShell { return .success((session, dir, branch, false, false)) }
            if !created {
                // 已有终端回到了 shell：在里面重新启动 agent。上一次打的命令可能还没执行完——不叠着再打。
                guard mayRetype else { throw SuperagentTmux.Failure(description: "刚打过启动命令，等它起来") }
                tmux.run(["send-keys", "-t", target, "-X", "cancel"]) // 在 copy-mode 里就先退出
                tmux.type(target, "cd \(SuperagentTmux.quote(dir)) && \(commandLine)")
            }
            let deadline = Date().addingTimeInterval(wait)
            var startedAt: Date?
            while Date() < deadline {
                Thread.sleep(forTimeInterval: 0.5)
                if startedAt == nil, let state = tmux.paneState(target), !SuperagentPane.isShell(state.command) {
                    startedAt = Date()
                }
                guard let since = startedAt else { continue }
                // Claude Code / Antigravity CLI 对新建工单目录可能弹「是否信任此文件夹」：只确认说的正是 `dir` 的信任框，
                // 并按当前光标项发送对应按键（agy 默认光标在 Yes 直接 Enter；旧版 Claude Code 默认在 No 需 Down + Enter）。
                let screen = tmux.capture(target, lines: 40)
                if let keys = SuperagentTmux.trustDialogKeys(screen, for: dir) {
                    for (idx, key) in keys.enumerated() {
                        if idx > 0 { Thread.sleep(forTimeInterval: 0.2) }
                        tmux.sendKey(target, key)
                    }
                    Thread.sleep(forTimeInterval: 1)
                    continue
                }
                // 起来了、没有挡路的对话框：再观察几秒（信任框在启动后才画出来），然后交给 Pass。
                if Date().timeIntervalSince(since) >= 5 { return .success((session, dir, branch, true, created)) }
            }
            if startedAt != nil { return .success((session, dir, branch, true, created)) }
            throw SuperagentTmux.Failure(description: "agent 没有启动（\(session) 前台仍是 shell）：\(tmux.tail(target, lines: 3))")
        } catch { return .failure(error) }
    }


    // MARK: - 读视图

    /// 一轮读到的全部视图。后台线程读，主线程只拿快照赋值；每一项都先比较、没变不发布（注意事项 F-16 / F-17）。
    private struct Snapshot: Sendable {
        var views: [TicketView] = []
        var problems: [Effect] = []
        var decisions: [Decision] = []
        var settings = Settings()
        var rules: [Rule] = []
        var mode: AcceptMode = .observe
        var policyVersion = ""
        var schedules: [Schedule] = []
        var roles: [Role] = Role.builtins
        var tasks: [TaskView] = []
        var knowledge: [KnowledgeView] = []
        var unindexedDoneCount = 0
        var interruptionsToday = 0
        var workflows: [Workflow] = Workflow.builtins
        var accuracy: (correct: Int, annotated: Int, pending: Int) = (0, 0, 0)
    }

    /// 引擎本身不是 Sendable；读视图只查库，连接以 FULLMUTEX 打开，跨线程查询是安全的。
    private struct EngineBox: @unchecked Sendable { let engine: SuperagentEngine }

    nonisolated private static func snapshot(_ engine: SuperagentEngine) -> Snapshot {
        let store = engine.store
        var s = Snapshot()
        s.views = (try? engine.views()) ?? []
        s.problems = ((try? store.effects()) ?? []).filter(\.isProblem)
        s.decisions = (try? store.decisions(limit: 40)) ?? []
        s.settings = (try? store.settings()) ?? Settings()
        s.rules = (try? store.rules()) ?? []
        s.mode = (try? store.acceptMode()) ?? .observe
        s.policyVersion = SuperagentStore.computePolicyVersion(rules: s.rules, mode: s.mode)
        s.schedules = (try? store.schedules()) ?? []
        s.roles = (try? store.roles()) ?? Role.builtins
        s.tasks = (try? engine.taskViews()) ?? []
        s.knowledge = (try? engine.knowledgeViews()) ?? []
        s.unindexedDoneCount = ((try? store.unindexedDoneTaskIDs(limit: 200)) ?? []).count
        s.interruptionsToday = (try? engine.interruptionsToday()) ?? 0
        s.workflows = (try? store.workflows()) ?? Workflow.builtins
        s.accuracy = (try? engine.policyAccuracy()) ?? (0, 0, 0)
        return s
    }

    private func apply(_ s: Snapshot) {
        if s.views != views { views = s.views }
        if s.problems != problems { problems = s.problems }
        if s.decisions != decisions { decisions = s.decisions }
        if s.settings != settings { settings = s.settings }
        if s.rules != rules { rules = s.rules }
        if s.mode != mode { mode = s.mode }
        if s.policyVersion != policyVersion { policyVersion = s.policyVersion }
        if s.schedules != schedules { schedules = s.schedules }
        if s.roles != roles { roles = s.roles }
        if s.tasks != tasks { tasks = s.tasks }
        let kbChanged = s.knowledge != knowledge
        if kbChanged { knowledge = s.knowledge }
        if s.unindexedDoneCount != unindexedDoneCount { unindexedDoneCount = s.unindexedDoneCount }
        if s.interruptionsToday != interruptionsToday { interruptionsToday = s.interruptionsToday }
        if s.workflows != workflows { workflows = s.workflows }
        if s.accuracy != policyAccuracy { policyAccuracy = s.accuracy }
        if !followUps.isEmpty { pruneFollowUps() }
        if kbChanged || s.knowledge.contains(where: { $0.entry.needsRefine || $0.entry.mdPath.isEmpty }) {
            kickKnowledge()
        }
    }

    /// 同步刷新：界面操作（`act`）之后立刻可见；测试也直接调。
    func reload() {
        guard let engine else { return }
        reloadSeq &+= 1
        lastVersion = engine.store.dataVersion
        lastReaderVersion = reader?.store.dataVersion ?? -1
        apply(Self.snapshot(engine))
    }

    /// Pass 之后的刷新：库在后台线程读（第二个连接），主线程只赋值。读的期间若有同步刷新插队，这份快照已经过时，丢弃。
    private func reloadInBackground() async {
        guard let engine else { return }
        // 第二个连接打不开：在主线程同步读（主连接不是线程安全的，不能拿到后台线程）。
        guard let reader else { reload(); return }
        backgroundReloadCount &+= 1
        let seq = reloadSeq
        let engVer = engine.store.dataVersion
        let box = EngineBox(engine: reader)
        let (snap, rdrVer) = await Task.detached(priority: .utility) {
            let v = box.engine.store.dataVersion
            return (Self.snapshot(box.engine), v)
        }.value
        guard seq == reloadSeq else { return }
        lastVersion = engVer
        lastReaderVersion = rdrVer
        apply(snap)
    }

    private func reloadIfChanged() async {
        guard let engine else { return }
        let readerChanged = reader.map { $0.store.dataVersion != lastReaderVersion } ?? false
        guard engine.store.dataVersion != lastVersion || readerChanged else { return }
        await reloadInBackground()
    }

    /// 工单的 agent 窗格：每单角色认 `@tfa_ticket`；常驻角色优先精确匹配 `t.session`，只有 `t.session` 为空时才按 `@tfa_agent` 回退。
    func pane(for t: Ticket, in snap: [SuperagentPane]) -> SuperagentPane? {
        if role(for: t).standing {
            if !t.session.isEmpty { return snap.first { $0.session == t.session } }
            return snap.first { $0.agent == t.role }
        }
        return snap.first { $0.ticket == t.id }
    }

    func defaultWorkerCommand(_ t: Ticket, role: Role, kickoff: String, trustedDir: String? = nil) -> String {
        Self.defaultWorkerCommand(for: settings.codingAgent, t, role: role, kickoff: kickoff, trustedDir: trustedDir)
    }

    nonisolated static func defaultWorkerCommand(for kind: CodingAgentKind, _ t: Ticket, role: Role, kickoff: String,
                                                 trustedDir: String? = nil) -> String {
        switch kind {
        case .claude: return claudeWorkerCommand(t, role: role, kickoff: kickoff)
        case .axisClaude: return axisWorkerCommand(t, role: role, kickoff: kickoff)
        case .antigravity: return agyWorkerCommand(t, role: role, kickoff: kickoff, trustedDir: trustedDir)
        }
    }

    func defaultRouterCommand(trustedDir: String? = nil) -> String {
        switch settings.codingAgent {
        case .claude: return Self.claudeRouterCommand()
        case .axisClaude: return Self.axisRouterCommand()
        case .antigravity: return Self.agyRouterCommand(trustedDir: trustedDir)
        }
    }

    // MARK: - 命令行

    /// 打进终端的环境前缀：`tfa` 在 PATH 最前；私有实例（`TFA_HOME`）一并传下去。
    nonisolated static var envPrefix: String {
        var p = "PATH=\(SuperagentTmux.quote(SuperagentPaths.binDir.path)):\"$PATH\""
        if let home = ProcessInfo.processInfo.environment["TFA_HOME"], !home.isEmpty {
            p = "TFA_HOME=\(SuperagentTmux.quote(home)) " + p
        }
        return p
    }

    /// 执行终端：Claude Code，附加角色的执行者 prompt，不弹权限确认；只读的角色禁用编辑类工具。
    /// `tfa` 在 PATH 上；每单角色用 TFA_TICKET 指明工单，常驻角色用 TFA_AGENT 指明角色（工单号写在每条消息里）。
    nonisolated static func claudeWorkerCommand(_ t: Ticket, role: Role, kickoff: String) -> String {
        let who = role.standing ? "TFA_AGENT=\(SuperagentTmux.quote(role.name))" : "TFA_TICKET=\(t.id)"
        let readOnly = role.edits ? "" : "--disallowedTools 'Edit,Write,NotebookEdit' "
        return "\(envPrefix) \(who) claude --dangerously-skip-permissions "
            + "--settings '{\"skipDangerousModePermissionPrompt\":true}' \(readOnly)"
            + "--append-system-prompt-file \(SuperagentTmux.quote(SuperagentPaths.rolePrompt(role.name).path)) \(SuperagentTmux.quote(kickoff))"
    }

    /// 主管：Claude Code，只放行 `tfa` 命令（dontAsk：其余一律拒绝、不弹确认，也不继承人的默认 auto 模式），
    /// 禁用编辑类工具——物理上碰不到代码。
    nonisolated static func claudeRouterCommand() -> String {
        "\(envPrefix) TFA_ROLE=router claude --append-system-prompt-file \(SuperagentTmux.quote(SuperagentPaths.routerPrompt.path)) "
            + "--permission-mode dontAsk --allowedTools 'Bash(tfa *)' --disallowedTools 'Edit,Write,NotebookEdit'"
    }

    /// 执行终端：内置 `axis-claude`（走本机 axis-model），附加角色执行者 prompt，首条消息跑完后留在交互 REPL 等后续跟进。
    nonisolated static func axisWorkerCommand(_ t: Ticket, role: Role, kickoff: String,
                                              executable: String? = AxisClaude.executablePath) -> String {
        let exe = executable.map(SuperagentTmux.quote) ?? "axis-claude"
        let who = role.standing ? "TFA_AGENT=\(SuperagentTmux.quote(role.name))" : "TFA_TICKET=\(t.id)"
        let readOnly = role.edits ? "" : "--disallowedTools 'Edit,Write,NotebookEdit' "
        return "\(envPrefix) \(who) \(exe) --dangerously-skip-permissions \(readOnly)"
            + "--append-system-prompt-file \(SuperagentTmux.quote(SuperagentPaths.rolePrompt(role.name).path)) -- \(SuperagentTmux.quote(kickoff))"
    }

    /// 主管：内置 `axis-claude`，同样只放行 `Bash(tfa *)`、禁用编辑类工具。
    nonisolated static func axisRouterCommand(executable: String? = AxisClaude.executablePath) -> String {
        let exe = executable.map(SuperagentTmux.quote) ?? "axis-claude"
        return "\(envPrefix) TFA_ROLE=router \(exe) --append-system-prompt-file \(SuperagentTmux.quote(SuperagentPaths.routerPrompt.path)) "
            + "--permission-mode dontAsk --allowedTools 'Bash(tfa *)' --disallowedTools 'Edit,Write,NotebookEdit'"
    }

    /// 执行终端：Antigravity CLI（`agy`），通过 `~/.gemini/config/agents/tfa-role-<slug>.md` 加载角色执行者 prompt 与工具白名单，
    /// `-i=<kickoff>` 跑完首轮工单后停留在交互 TUI 里接收后续跟进。
    /// 注意：不能传 `--mode=plan`（会剥掉 `run_command` 导致无法运行 `tfa`）；只读角色由 `.md` frontmatter 物理移除
    /// `write_file` / `edit_file`，并在 `--settings.permissions.deny` 双重硬拒绝写入；`trustedWorkspaces` 预授权工单/角色目录避免弹信任框。
    nonisolated static func agyWorkerCommand(_ t: Ticket, role: Role, kickoff: String,
                                             trustedDir: String? = nil,
                                             executable: String? = AgentPlatform.antigravity.executablePath) -> String {
        let exe = executable.map(SuperagentTmux.quote) ?? "agy"
        let who = role.standing ? "TFA_AGENT=\(SuperagentTmux.quote(role.name))" : "TFA_TICKET=\(t.id)"
        let agentName = SuperagentPrompts.agyRoleAgentName(role.name)
        var settings: [String: Any] = [
            "toolPermission": "always-proceed",
            "allowNonWorkspaceAccess": true,
            "artifactReviewPolicy": "always-proceed",
        ]
        if !role.edits {
            settings["permissions"] = ["deny": ["write_file(*)", "edit_file(*)"]]
        }
        let dirs = agyTrustedDirs([trustedDir, t.dir, t.repo])
        if !dirs.isEmpty { settings["trustedWorkspaces"] = dirs }
        let settingsJSON = encodeSettingsJSON(settings)
        return "\(envPrefix) \(who) \(exe) --agent=\(SuperagentTmux.quote(agentName)) --dangerously-skip-permissions "
            + "--settings=\(SuperagentTmux.quote(settingsJSON)) -i=\(SuperagentTmux.quote(kickoff))"
    }

    /// 主管：Antigravity CLI（`agy`），加载只暴露 `run_command` 的 `tfa-router` Agent，放行 `command(tfa)` 并硬拒绝文件写入。
    nonisolated static func agyRouterCommand(trustedDir: String? = nil,
                                             executable: String? = AgentPlatform.antigravity.executablePath) -> String {
        let exe = executable.map(SuperagentTmux.quote) ?? "agy"
        var settings: [String: Any] = [
            "toolPermission": "request-review",
            "allowNonWorkspaceAccess": true,
            "artifactReviewPolicy": "always-proceed",
            "permissions": [
                "allow": ["command(tfa)"],
                "deny": ["write_file(*)", "edit_file(*)"],
            ],
        ]
        let dirs = agyTrustedDirs([trustedDir])
        if !dirs.isEmpty { settings["trustedWorkspaces"] = dirs }
        let settingsJSON = encodeSettingsJSON(settings)
        return "\(envPrefix) TFA_ROLE=router \(exe) --agent=\(SuperagentPrompts.agyRouterAgentName) --settings=\(SuperagentTmux.quote(settingsJSON))"
    }

    nonisolated private static func agyTrustedDirs(_ raw: [String?]) -> [String] {
        var out: [String] = []
        func add(_ p: String) {
            guard !p.isEmpty, !out.contains(p) else { return }
            out.append(p)
        }
        for item in raw {
            guard let p = item?.trimmingCharacters(in: .whitespacesAndNewlines), !p.isEmpty else { continue }
            add(p)
            let resolved = URL(fileURLWithPath: p).resolvingSymlinksInPath().path
            add(resolved)
        }
        return out
    }

    nonisolated private static func encodeSettingsJSON(_ dict: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys, .withoutEscapingSlashes]),
              let s = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return s
    }

    // MARK: - 看门狗（工作清单第 4 期；候选、判定和两步升级在引擎的 Watchdog.swift）

    /// 研判用的模型后端；nil = 按设置选（本机 claude / Anthropic API）。测试注入假后端。
    @ObservationIgnored var modelBackend: ModelBackend?
    /// 看门狗循环的节拍（秒）：每拍问引擎有没有到期的候选，有就逐张研判。间隔本身是设置里的分钟数。
    @ObservationIgnored var watchdogTick: Double = 60
    @ObservationIgnored private var watchdogLoop: Task<Void, Never>?
    @ObservationIgnored private var watchdogBusy = false
    @ObservationIgnored var knowledgeLoop: Task<Void, Never>?
    @ObservationIgnored var knowledgeBusy = false
    @ObservationIgnored var mdSyncedStamp: [Int64: Double] = [:]
    @ObservationIgnored var archiveCheckedTicketIDs: Set<Int64> = []
    @ObservationIgnored var lastKnowledgeVersion: Int64 = -1
    @ObservationIgnored var lastKnowledgeReaderVersion: Int64 = -1
    @ObservationIgnored var lastKnowledgeReloadSeq: Int = -1
    @ObservationIgnored var knowledgeSyncQueryCount = 0

    /// Pass 之外独立定时：模型调用慢（几秒到一分钟），不能拖住每 2 秒一次的 Pass。
    private func startWatchdog() {
        watchdogLoop = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64((self?.watchdogTick ?? 60) * 1_000_000_000))
                await self?.watchdogPass()
            }
        }
    }

    /// 一轮看门狗：关着就什么都不做；到期的候选逐张（串行）取终端最近的输出 → 后台调模型 → 判定落库。
    /// 模型调不通 / 输出解析不了只记时间线，不通知人。测试直接调它。
    func watchdogPass() async {
        guard let engine, settings.watchdogEnabled, !watchdogBusy else { return }
        let candidates = (try? engine.watchdogCandidates()) ?? []
        guard !candidates.isEmpty else { return }
        watchdogBusy = true
        defer { watchdogBusy = false }
        let backend = modelBackend ?? ModelBackends.make(settings)
        let tmux = self.tmux
        let snap = await Task.detached(priority: .utility) { tmux.snapshot() }.value ?? []
        for c in candidates {
            var tail = ""
            if let target = pane(for: c.ticket, in: snap)?.pane {
                tail = await Task.detached(priority: .utility) { tmux.capture(target, lines: 80) }.value
            }
            let prompt = SuperagentEngine.watchdogPrompt(c, tail: tail, now: clock())
            do {
                let text = try await backend.complete(system: prompt.system, user: prompt.user)
                let v = try SuperagentEngine.parseWatchdogVerdict(text)
                try engine.watchdogVerdict(ticketID: c.ticket.id, onTrack: v.onTrack, reason: v.reason, question: v.question)
            } catch {
                try? engine.watchdogFailed(ticketID: c.ticket.id, error: "\(error)")
            }
        }
        reload()
        kick()
    }

    /// 任务卡的「已放弃？」（注意事项 D-04）。
    func dropTask(_ id: Int64) { act(task: id) { try $0.dropTask(id) } }

    // MARK: - 组织同步（工作清单第 3 期；协议和循环在 OrgSync.swift，引擎侧在 EngineOrg.swift）

    /// 节点同步：注册过才跑（心跳、长轮询、兜底拉取、outbox 重放）；没注册什么都不做。
    let org = OrgSync()

    private func startOrgSync() {
        guard let engine else { return }
        org.attach(engine: engine)
        org.roles = { [weak self] in (self?.roles ?? Role.builtins).map(\.name) }
        org.slots = { [weak self] in self?.settings.slots ?? 3 }
        org.openTickets = { [weak self] in self?.openTickets.count ?? 0 }
        org.onChanged = { [weak self] in self?.reload(); self?.kick() }
        org.start()
    }
}

extension InputSpeedProfile {
    static let defaultsKey = "inputPipeSpeedProfile"

    static var current: InputSpeedProfile {
        current(in: .standard)
    }

    static func current(in defaults: UserDefaults) -> InputSpeedProfile {
        let raw = defaults.string(forKey: defaultsKey) ?? ""
        return InputComposerContextBuilder.resolveSpeedProfile(raw)
    }
}
