import Foundation
import Observation
import AppKit
import SwiftUI
import SuperagentCore
import TmuxKit

/// Top-level app state.
///
/// Model: **one terminal = one tmux session**, each backed by its own `tmux -CC` connection
/// (so every terminal streams live and independently — switching just changes which one is
/// shown, no `switch-client` needed). The sidebar is a flat list of these terminals.
@MainActor
@Observable
final class AppModel {
    /// Each connection is one terminal (one session, one window/pane).
    var connections: [ConnectionSession] = []

    /// The on-screen terminal. Single choke point for "which terminal is being viewed" — the
    /// sidebar `List` binding, ⌘1–9, ⌘K, and next/prev all funnel through here, so updating the
    /// per-terminal viewing/activity state in `didSet` covers every selection path.
    /// True when the Lab (experiments) pane is shown in the detail area instead of a terminal.
    var labSelected = false
    /// True when the Skills manager is shown in the detail area instead of a terminal.
    var skillsSelected = false
    /// True when the global CLAUDE.md rules editor is shown in the detail area instead of a terminal.
    var claudeMdSelected = false
    /// True when the axis-model (local LLM backend) panel is shown in the detail area instead of a terminal.
    var axisSelected = false
    /// True when the SSH reverse-tunnel manager is shown in the detail area instead of a terminal.
    var tunnelsSelected = false
    /// True when the「主管」panel (Super-agent tickets / needs-you / rules) is shown in the detail area.
    var superagentSelected = false
    /// True when「我的工作」(tasks / embedded router / knowledge) is shown in the detail area; `worklistTaskID` = the task card pushed
    /// inside it (nil = the tab view), `worklistShowsSettings` = the settings sub-page is pushed instead of the tab view
    /// (`WorklistSettingsPage`; back / Esc clear it).
    var worklistSelected = false
    var worklistTaskID: Int64?
    var worklistShowsSettings = false
    /// 「我的工作」顶部三栏：清单 / 主管（内嵌实时终端）/ 知识库。
    enum WorklistTab: String, CaseIterable, Hashable {
        case tasks
        case router
        case knowledge
    }

    /// 左侧「我的工作」主导航聚焦分区：收件箱（需要你）/ 全部推进中（默认）/ 已完成归档。
    enum WorklistNavFocus: String, CaseIterable, Hashable {
        case inbox
        case active
        case done

        var title: String {
            switch self {
            case .inbox: return "需要你"
            case .active: return "全部工作"
            case .done: return "已完成"
            }
        }
    }

    struct NewTaskSeed: Identifiable, Equatable {
        let id = UUID()
        var scope: String = ""
        var relatedRefs: [KnowledgeRef] = []
        var relatedBadges: [(ref: KnowledgeRef, title: String)] = []

        static func == (lhs: NewTaskSeed, rhs: NewTaskSeed) -> Bool {
            lhs.id == rhs.id
        }
    }

    struct TicketArchiveRequest: Identifiable, Equatable {
        let ticketID: Int64
        var id: Int64 { ticketID }
    }

    var worklistTab: WorklistTab = .tasks
    var worklistNavFocus: WorklistNavFocus = .active
    var worklistProjectFilter: String? = nil
    var worklistFocusedKnowledgeID: Int64?
    var newTaskSeed: NewTaskSeed?
    /// 触发「新建任务」弹窗的脉冲信号（供侧栏按钮、⌘N / ⌘T、菜单栏从任意位置拉起新建任务）。
    var newTaskPulse: Int = 0
    /// 原位终端窥视抽屉当前正在查看的本地 tmux 会话名（nil = 收起；不离开当前「我的工作」任务上下文）。
    var peekingSessionName: String? = nil
    /// 供 ⌘F 在「我的工作」（清单 / 知识库）内就地开关或聚焦搜索框。
    var worklistSearchTogglePulse: Int = 0
    /// 供 ⌘L 在「我的工作 · 清单」直接聚焦顶部主管发话框。
    var routerInputFocusPulse: Int = 0

    /// 四级智能项目目录推导（显式传入工作区参数，纯函数可测）：
    /// ① `explicit` 有效非家目录 → ② `ScopeGuess.directory(in: text)` → ③ `selectedWorkspace` 有效非家目录 →
    /// ④ `allWorkspaces` 仅 1 个有效非家目录 → ⑤ `fallbackDir` 有效非家目录 → `""`。
    static func inferProjectDirectory(
        explicit: String = "",
        text: String = "",
        selectedWorkspace: String?,
        allWorkspaces: [String] = [],
        fallbackDir: String = "",
        isDirectory: (String) -> Bool = ScopeGuess.isDirectory
    ) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        func normalizeValid(_ raw: String?) -> String? {
            guard let raw else { return nil }
            var p = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !p.isEmpty else { return nil }
            if p.hasPrefix("~") {
                p = home + String(p.dropFirst())
            }
            while p.count > 1, p.hasSuffix("/") { p.removeLast() }
            guard p != home, p != "/", isDirectory(p) else { return nil }
            return p
        }
        if let p = normalizeValid(explicit) { return p }
        if !text.isEmpty, let guessed = ScopeGuess.directory(in: text, isDirectory: isDirectory) { return guessed }
        if let p = normalizeValid(selectedWorkspace) { return p }
        let validWorkspaces = Array(Set(allWorkspaces.compactMap(normalizeValid)))
        if validWorkspaces.count == 1, let only = validWorkspaces.first { return only }
        if let p = normalizeValid(fallbackDir) { return p }
        return ""
    }

    /// 便捷重载：未传 `selectedWorkspace` 时仅按传入的 `allWorkspaces` 列表推导。
    static func inferProjectDirectory(
        explicit: String = "",
        text: String = "",
        allWorkspaces: [String],
        fallbackDir: String = "",
        isDirectory: (String) -> Bool = ScopeGuess.isDirectory
    ) -> String {
        inferProjectDirectory(
            explicit: explicit,
            text: text,
            selectedWorkspace: nil,
            allWorkspaces: allWorkspaces,
            fallbackDir: fallbackDir,
            isDirectory: isDirectory
        )
    }

    /// 便捷重载：自动读取当前 `WorkspaceStore.shared` 的选中项目与全部项目列表。
    static func inferProjectDirectory(
        explicit: String = "",
        text: String = "",
        fallbackDir: String = "",
        isDirectory: (String) -> Bool = ScopeGuess.isDirectory
    ) -> String {
        inferProjectDirectory(
            explicit: explicit,
            text: text,
            selectedWorkspace: WorkspaceStore.shared.selected?.path,
            allWorkspaces: WorkspaceStore.shared.projects.map(\.path),
            fallbackDir: fallbackDir,
            isDirectory: isDirectory
        )
    }
    var inspectingTicket: TicketArchiveRequest?
    var worklistDiffTicketID: Int64?
    /// 设置子页当前的段（设计评审 2026-11-08，2A）；`openWorklistSettings` 不给段就保持上次的。
    var worklistSettingsSegment: WorklistSettingsSegment = .router
    /// The task-level follow-up being written (打回任务) — the sheet is hosted at the root.
    var taskFeedback: TaskFeedbackRequest?
    /// The follow-up being written for a ticket (打回 / 回答 / 补充) — the sheet is hosted at the root.
    var ticketFeedback: TicketFeedbackRequest?
    /// True when a group's Markdown note is shown in the detail area (which group = `groupNoteID`).
    var groupNoteSelected = false
    var groupNoteID: UUID?

    var selectedConnectionID: UUID? {
        didSet {
            guard oldValue != selectedConnectionID else { return }
            clearToolPanes() // a terminal leaves the tool panes
            // Single-terminal view: the selected one is "viewed" (its output is seen); everything else
            // resigns viewing so the sidebar can keep flagging its activity.
            for c in connections {
                if c.id == selectedConnectionID { c.markViewed() } else { c.resignViewing() }
            }
            if let id = selectedConnectionID { ensureConnected(id) } // lazy attach on first view
            // Remember which terminal was active so the next launch restores it (by permanent
            // stableID, since UUIDs are per-run). Nil / empty stableID → leave the last value.
            if let id = selectedConnectionID, let c = connection(id), !c.stableID.isEmpty {
                UserDefaults.standard.set(c.stableID, forKey: Self.lastActiveStableIDKey)
            }
        }
    }

    /// UserDefaults key for the stableID of the last-active terminal (restored on launch).
    static let lastActiveStableIDKey = "lastActiveStableID"

    /// Last surfaced error (e.g. tmux not found, ssh failed). Shown as a banner in the UI.
    var lastError: String?

    /// Live per-session output activity (working? + latest line), polled from the tmux server even for
    /// sessions this app hasn't attached. Drives the sidebar's real-time activity effects.
    let activity = TerminalActivityMonitor()

    /// Session persistence (~/.tfa/sessions.db) — a disk snapshot of each local terminal so sessions
    /// (and AI conversations) survive a reboot / `tmux kill-server`, which wipe the in-memory server.
    var sessionStore = SessionStore()

    /// Super-agent execution layer (主管 + 工单): runs the effects the engine queues in superagent.db.
    let superagent = SuperagentRuntime()

    /// 上次触发内嵌主管自动自愈的时刻（用于 3s 冷却防抖，防止极端配置错误下死循环）。
    @ObservationIgnored var lastRouterAutoHealAt: Date = .distantPast
    /// 延迟执行的主管自愈任务句柄。
    @ObservationIgnored var routerAutoHealTask: Task<Void, Never>?

    static func isRouterSessionName(_ name: String) -> Bool {
        name == "主管" || name.hasPrefix("主管-")
    }

    func isRouterConnection(_ conn: ConnectionSession) -> Bool {
        conn.host == nil && (conn.id == routerConnection?.id || Self.isRouterSessionName(conn.controller.connection.sessionName))
    }

    /// Per-session right-click menu state — shared by the sidebar row and the terminal area so both
    /// surfaces offer the same actions; its sheets/alerts are hosted once at the root.
    let sessionMenu = SessionMenu()

    /// True when no `tmux` binary was found — drives a friendly "install tmux" banner instead of
    /// letting the user hit a connection-failure page on their first New Terminal. Checked async.
    var tmuxMissing = false

    // Search state lives here so the sheet and results survive view churn.
    var searchQuery: String = ""
    var searchResults: [SearchResult] = []
    var isSearching: Bool = false

    /// Drives the search sheet from AppModel so a menu command (⌘F) can open it.
    var isShowingSearch: Bool = false

    /// Drives the ⌘K quick-switch palette.
    var isShowingQuickSwitch: Bool = false

    /// The connection whose scrollback history is shown in the read-only history viewer (⌘⇧H), or nil
    /// when it's closed. Lets the user scroll back through a pane that's on the alternate screen
    /// (claude / vim / less), which has no scrollback of its own.
    var historyViewer: ConnectionSession?

    /// What the「新建会话」sheet launches inside the fresh tmux session.
    enum NewSessionLaunchKind: Equatable {
        case shell
        case axisClaude
        case antigravity
    }

    /// Drives the「新建会话」sheet — a LOCAL new terminal is named + folder-bound there before it's
    /// created (instead of auto-spawning mux-N).
    var isShowingNewSession = false
    var newSessionLaunchKind: NewSessionLaunchKind = .shell
    var newSessionLaunchesAxisClaude: Bool {
        get { newSessionLaunchKind == .axisClaude }
        set { newSessionLaunchKind = newValue ? .axisClaude : .shell }
    }

    /// Appearance mode: follow macOS system dark/light, or pin to paper-light or calm-dark.
    enum AppearanceMode: String, CaseIterable, Identifiable {
        case system = "system"
        case light = "light"
        case dark = "dark"
        var id: String { rawValue }
        var label: String {
            switch self {
            case .system: return "跟随系统"
            case .light: return "纸面浅色"
            case .dark: return "静谧深色"
            }
        }
    }

    var appearanceMode: AppearanceMode = AppearanceMode(rawValue: UserDefaults.standard.string(forKey: "appearanceMode") ?? "") ?? .system {
        didSet {
            UserDefaults.standard.set(appearanceMode.rawValue, forKey: "appearanceMode")
            applyAppearance()
        }
    }

    var preferredColorScheme: ColorScheme? {
        switch appearanceMode {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    func applyAppearance() {
        switch appearanceMode {
        case .system: NSApplication.shared.appearance = nil
        case .light: NSApplication.shared.appearance = NSAppearance(named: .aqua)
        case .dark: NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
        }
    }

    /// Whether the playful per-keystroke typing-combo effect is shown. Persisted; toggled in Settings.
    var typingEffectsEnabled: Bool = (UserDefaults.standard.object(forKey: "typingEffectsEnabled") as? Bool) ?? false {
        didSet { UserDefaults.standard.set(typingEffectsEnabled, forKey: "typingEffectsEnabled") }
    }

    /// Whether the left sidebar is collapsed (hidden). Toggled by the header button / ⌘\, persisted.
    var sidebarCollapsed: Bool = UserDefaults.standard.bool(forKey: "sidebarCollapsed") {
        didSet {
            UserDefaults.standard.set(sidebarCollapsed, forKey: "sidebarCollapsed")
            // Sidebar hidden → its live activity isn't shown, so skip the per-session capture-pane forks
            // (the cheap window_activity poll still runs, keeping `isWorking` correct for dispatch).
            activity.captureEnabled = !sidebarCollapsed
        }
    }
    func toggleSidebar() { sidebarCollapsed.toggle() }

    /// Playful per-keystroke combo effect for the active terminal (rebuild.md #5).
    let typingCombo = TypingCombo()

    // MARK: - Terminal font size

    static let defaultFontSize: Double = 13
    static let minFontSize: Double = 9
    static let maxFontSize: Double = 28
    static let fontSizeKey = "terminalFontSize"

    /// Plain observed property mirrored to UserDefaults in didSet (NOT @AppStorage, which is a
    /// View/App property wrapper unsuitable for an @Observable model).
    var fontSize: Double = {
        let s = UserDefaults.standard.double(forKey: AppModel.fontSizeKey)
        return s == 0 ? AppModel.defaultFontSize : s
    }() {
        didSet { UserDefaults.standard.set(fontSize, forKey: AppModel.fontSizeKey) }
    }

    func connection(_ id: UUID) -> ConnectionSession? {
        connections.first { $0.id == id }
    }

    var selectedConnection: ConnectionSession? {
        selectedConnectionID.flatMap(connection)
    }

    // MARK: - Launch

    /// On launch, DISCOVER existing local tmux sessions and open one terminal per session
    /// (attaching, so they resume live). If the server has none, create one default session.
    func start() {
        loadIdentities()
        loadGroups()
        loadTunnels()
        loadCloudflaredTunnels()
        webWorkbench.attach(appModel: self)
        tunnelRunner.passwordFor = { [weak self] (id: UUID) in self?.hostPasswords["tunnel:\(id.uuidString)"] }
        loadHosts()
        loadEnvironments()
        migrateLegacyKeysIfNeeded() // one-time: name-keyed env/groups/assignees → UUID keys
        startScheduler() // ONE heartbeat: activity sampling + session snapshots
        startSuperagent()
        // 首屏是「我的工作」（迁移失败时回退到旧的主管面板）。不再自动选中上次的终端：它仍记在
        // lastActiveStableID 里，点它时照常连接。
        openWorklist()
        // The script 设置「安装 Shell 集成」sources (off main; writes only when it changed).
        Task.detached(priority: .utility) { ShellIntegrationScript.install() }
        activity.captureEnabled = !sidebarCollapsed
        Task { @MainActor in self.tmuxMissing = await Task.detached(priority: .utility) { TmuxLocator.find() == nil }.value }
        // Discover existing local tmux sessions OFF the main thread: `tmux list-sessions` is a
        // synchronous subprocess (fork/exec + waitUntilExit) that would otherwise block the first
        // frame. The window shows instantly; dormant placeholder rows appear a beat later (they don't
        // spawn `-CC` until selected, so there's no functional cost to populating them async).
        guard connections.isEmpty else { return }
        Task { @MainActor in
            let existing = await Task.detached(priority: .userInitiated) { TmuxServer.listLocalSessions() }.value
            let existingSet = Set(existing)
            self.activity.seedLiveSessions(existingSet)
            self.superagent.seedLiveLocalSessions(existingSet)
            guard self.connections.isEmpty else { return } // user may have created one while we waited
            for name in existing {
                self.openLocal(sessionName: name, attachOnly: true, connect: false)
            }
            // Recreate sessions the live server lost to a reboot / kill-server (dormant placeholders).
            self.restoreMissingSessions(liveLocalNames: Set(existing))
            if self.connections.isEmpty {
                self.openLocal(sessionName: "main")          // nothing live, nothing to restore → fresh default
            }
            // No terminal is selected at launch: the work list is the first screen. The last-active
            // terminal stays recorded (lastActiveStableID) and attaches when clicked.
        }
    }

    // MARK: - Creating terminals

    /// In-memory password per ssh host (`user@host`), so "+ new terminal" and reconnects on a remote
    /// host don't re-prompt. Combined with ssh ControlMaster, only the FIRST connection authenticates.
    @ObservationIgnored private var hostPasswords: [String: String] = [:]
    /// Persistence sink for the aggregated secret map (hosts + tunnels + Web Workbench secrets).
    /// Overridable in unit tests so test runs never touch the user's real Keychain or encrypted backup.
    @ObservationIgnored var persistHostPasswords: ([String: String]) -> Void = SSHPasswordStore.persist

    /// New terminal on the CURRENTLY-SELECTED host (rebuild.md #2): local → a fresh local session;
    /// ssh → a fresh session on that host (reusing the host's authenticated ssh master).
    func newTerminal(launch: NewSessionLaunchKind = .shell) {
        switch currentHost {
        case .local:
            // Local terminals are named + folder-bound in the「新建会话」sheet before they're created.
            newSessionLaunchKind = launch
            isShowingNewSession = true
        case .ssh(let host, let args):
            open(TmuxConnection(endpoint: .ssh(host: host, sshArgs: args),
                                sessionName: nextSSHName(host: host),
                                password: hostPasswords[host]))
        }
    }

    func newTerminal(axisClaude: Bool) {
        newTerminal(launch: axisClaude ? .axisClaude : .shell)
    }

    /// Create a LOCAL session with a user-chosen name, starting in `startDirectory` (`new-session -c`).
    /// Called by the「新建会话」sheet once the name is validated. `command` runs once the fresh shell
    /// is up (e.g. axis-claude).
    func createLocalSession(name: String, startDirectory: String?, command: String? = nil) {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty else { return }
        let connection = TmuxConnection(endpoint: .local, sessionName: n, startDirectory: startDirectory)
        guard let session = open(connection, connect: false) else { return }
        session.restoreCommand = command
        WorkspaceStore.shared.associate(session.stableID)
        selectedConnectionID = session.id
    }

    /// Run a setup command (axis-model install / update) in a NEW visible terminal in the home folder,
    /// so its progress and any error are right there. Named `name`, or `name-2`… if taken.
    func runSetupCommand(name: String, _ command: String) {
        let taken = takenLocalSessionNames()
        var n = name, i = 2
        while taken.contains(n) { n = "\(name)-\(i)"; i += 1 }
        createLocalSession(name: n, startDirectory: FileManager.default.homeDirectoryForCurrentUser.path, command: command)
    }

    /// The default name proposed in the「新建会话」sheet (lowest unused "mux-N").
    func suggestedLocalSessionName() -> String { Self.lowestUnusedName(taken: takenLocalSessionNames()) }

    /// Session names already in use (this app's terminals + live local tmux sessions) — the sheet
    /// uses it to reject a duplicate name before creating.
    func takenLocalSessionNames() -> Set<String> {
        var taken = Set(connections.map { $0.controller.connection.sessionName })
        taken.formUnion(activity.liveSessions)
        taken.formUnion(superagent.liveLocalSessions)
        if let router = superagent.routerSession { taken.insert(router) }
        taken.formUnion(superagent.agentSessions)
        return taken
    }

    /// Lowest unused "mux-N" given current terminals and live server sessions.
    private func nextLocalSessionName() -> String { Self.lowestUnusedName(taken: takenLocalSessionNames()) }

    /// Lowest unused "`prefix`N" (N ≥ 1) not present in `taken`. Pure → unit-tested.
    static func lowestUnusedName(prefix: String = "mux-", taken: Set<String>) -> String {
        var n = 1
        while taken.contains("\(prefix)\(n)") { n += 1 }
        return "\(prefix)\(n)"
    }

    /// New terminal on a remote host — kept for compatibility; routes through `addHost`.
    func addSSH(host: String, args: [String]) {
        addHost(host: host, args: args)
    }

    /// Clone a terminal's CONFIG into a brand-new tmux session: same endpoint (local / ssh host +
    /// args), socket, tmux path, password, and saved per-session environment — only the session name
    /// is fresh. Always created (never attach-only), so it behaves identically from the first shell.
    func cloneTerminal(_ conn: ConnectionSession) {
        var clone = conn.controller.connection
        clone.attachOnly = false
        switch clone.endpoint {
        case .local:           clone.sessionName = nextLocalSessionName()
        case .ssh(let host, _): clone.sessionName = nextSSHName(host: host)
        }
        // Carry the source's saved environment over to the clone's (new) identity before opening,
        // so `open` injects it just like the original.
        if let srcEnv = sessionEnvironments[conn.stableID], !srcEnv.isEmpty {
            sessionEnvironments[identity(for: envLookupKey(clone))] = srcEnv
            persistEnvironments()
        }
        open(clone)
    }

    /// A session name unused among this host's live connections (we can't list remote sessions, so
    /// this is best-effort: "main", then "mux-N").
    private func nextSSHName(host: String) -> String {
        let taken = Set(connections.compactMap { conn -> String? in
            if case .ssh(let h, _) = conn.controller.connection.endpoint, h == host {
                return conn.controller.connection.sessionName
            }
            return nil
        })
        return taken.contains("main") ? Self.lowestUnusedName(taken: taken) : "main"
    }

    /// Add a session that already exists on the local server (made outside the sheet — e.g. a ticket
    /// terminal) as a dormant row: attached only when selected, so it never steals focus.
    @discardableResult
    func openDiscovered(sessionName: String) -> ConnectionSession? {
        open(TmuxConnection(endpoint: .local, sessionName: sessionName, attachOnly: true), connect: false)
    }

    private func openLocal(sessionName: String, attachOnly: Bool = false, connect: Bool = true,
                           startDirectory: String? = nil) {
        open(TmuxConnection(endpoint: .local, sessionName: sessionName, attachOnly: attachOnly,
                            startDirectory: startDirectory),
             connect: connect)
    }

    /// Register a terminal. When `connect` is true (new terminal / explicit open) it is selected,
    /// which lazily triggers its attach via `selectedConnectionID`'s didSet → `ensureConnected`.
    /// When false (a session discovered at launch / host-switch) it stays a dormant placeholder
    /// until the user selects it — so no `tmux -CC` is spawned for sessions you never open.
    @discardableResult
    private func open(_ connection: TmuxConnection, connect: Bool = true) -> ConnectionSession? {
        var connection = connection
        let stableID = identity(for: envLookupKey(connection)) // permanent UUID (created on first sight)
        connection.environment = sessionEnvironments[stableID] ?? [:] // inject saved env
        do {
            let conn = try ConnectionSession(connection: connection)
            conn.stableID = stableID
            conn.onClosed = { [weak self, weak conn] in
                guard let self, let conn else { return }
                self.handleConnectionClosed(conn)
            }
            conn.onSessionRenamed = { [weak self] oldKey, newKey in
                self?.renameIdentity(from: oldKey, to: newKey)
            }
            // Output-finished system notification — BACKGROUND terminals only (if you're viewing it,
            // you're already watching, so we don't interrupt). The in-app row effect fires for all.
            // Two gates (dsh lessons): a minimum burst duration, so a short prompt echo never pings;
            // and at most ONE notification until the terminal is viewed again (`notifiedSinceViewed`),
            // so an agent that pauses between output bursts can't spam Notification Center.
            conn.onOutputFinished = { [weak conn] wasViewing in
                guard let conn, !wasViewing, !conn.notifiedSinceViewed,
                      conn.burstSeconds >= ConnectionSession.notifyMinBurstSeconds else { return }
                conn.noteNotified()
                NotificationManager.outputFinished(terminal: conn.title)
            }
            // Shell integration (OSC 133): a long foreground command in a BACKGROUND shell finished —
            // notify with its exit code. Shares the same once-until-viewed bit as the burst path
            // (whichever fires first wins; the other stays quiet).
            conn.onCommandFinished = { [weak self, weak conn] exit, seconds, wasViewing in
                if let self, let conn, let exit, exit != 0, seconds >= Self.commandNotifyMinSeconds {
                    self.superagentTerminalEvent(conn, "命令失败（exit \(exit)，用时 \(Int(seconds)) 秒）")
                }
                guard let conn, !wasViewing, !conn.notifiedSinceViewed,
                      seconds >= Self.commandNotifyMinSeconds else { return }
                conn.noteNotified()
                NotificationManager.commandFinished(terminal: conn.title, exit: exit, seconds: seconds)
            }
            // An agent explicitly pinged (bell / OSC notification) while in the background → a stronger,
            // separate system notification carrying the message, so "it needs you" stands out from the
            // routine "output finished".
            conn.onNeedsAttention = { [weak self, weak conn] message in
                guard let conn else { return }
                self?.superagentTerminalEvent(conn, "agent 请求关注：\(message ?? "（无消息）")")
                NotificationManager.needsAttention(terminal: conn.title, message: message)
            }
            connections.append(conn)
            if connect { selectedConnectionID = conn.id } // didSet → ensureConnected spawns it
            return conn
        } catch {
            lastError = ConnectionSession.describe(error)
            return nil
        }
    }

    /// LAZY ATTACH: if the given terminal is still a dormant placeholder, spawn its connection now.
    /// Called whenever a terminal becomes selected (sidebar / ⌘K / ⌘1–9 / reveal all funnel through
    /// `selectedConnectionID`). Idempotent — already connecting/connected terminals are skipped.
    func ensureConnected(_ id: UUID) {
        // An ended record is restored only by an explicit 恢复 (restoreEnded) — never by selection.
        guard let conn = connection(id), conn.isDormant, !conn.isEnded else { return }
        conn.beginConnecting() // synchronous → the UI shows a connecting state immediately
        Task { @MainActor in
            // A discovered placeholder whose session vanished meanwhile (tmux server crashed) would
            // only fail to attach — show it as a recoverable ended record instead.
            if conn.host == nil, conn.controller.connection.attachOnly {
                let name = conn.controller.connection.sessionName
                let alive = await Task.detached(priority: .userInitiated) { TmuxServer.listLocalSessions().contains(name) }.value
                if !alive { self.convertToEnded(conn); return }
            }
            await conn.connect()
            if let err = conn.connectError { self.lastError = "\(conn.title): \(err)" }
            await self.reconcileIdentity(conn) // adopt/stamp @tfa_id in the session env
        }
    }

    // MARK: - Selecting / renaming / closing

    func select(_ conn: ConnectionSession) {
        activateTerminal(conn.id)
    }

    /// Show a terminal in the detail area (sidebar click / ⌘K / ⌘1–9). Robust to the "same id" case:
    /// while a tool pane (任务/隧道/Lab/…) is open, `selectedConnectionID` is preserved underneath, so
    /// re-selecting the SAME terminal wouldn't trip `selectedConnectionID.didSet` (its `guard oldValue
    /// != …` short-circuits) — and we'd stay stuck on the tool pane. Detect that and leave the tool
    /// pane + re-show the terminal explicitly.
    func activateTerminal(_ id: UUID) {
        if let rid = routerConnection?.id, id == rid, worklistAvailable {
            openRouter()
            return
        }
        if selectedConnectionID == id {
            let onTool = axisSelected || labSelected || skillsSelected || claudeMdSelected
                || tunnelsSelected || groupNoteSelected || superagentSelected || worklistSelected
            clearToolPanes()
            if onTool, let c = connection(id) { c.markViewed() } // returning to it counts as viewed again
            ensureConnected(id)
        } else {
            selectedConnectionID = id // didSet clears tool flags + markViewed/resign + ensureConnected
        }
    }

    /// Show the Lab (experiments) pane in the detail area. Keeps `selectedConnectionID` so returning
    /// to a terminal restores the last one — this just flips the detail area over to the Lab.
    /// Clear every tool-pane flag in ONE place — so adding a pane (like the group note) can't leave a
    /// stale flag set behind the newly-opened one. Each `open*` calls this, then sets its own flag.
    func clearToolPanes() {
        axisSelected = false; labSelected = false; skillsSelected = false
        claudeMdSelected = false; tunnelsSelected = false; groupNoteSelected = false
        superagentSelected = false; worklistSelected = false
        peekingSessionName = nil
    }

    /// 切换「我的工作」左侧一级导航焦点（需要你 / 全部工作 / 已完成）。
    func selectWorklistFocus(_ focus: WorklistNavFocus) {
        guard worklistAvailable else { return openSuperagent() }
        clearToolPanes()
        worklistSelected = true
        worklistShowsSettings = false
        worklistTaskID = nil
        worklistTab = .tasks
        worklistNavFocus = focus
        syncEmbeddedRouterViewing()
    }

    /// 在左侧栏直接按项目路径过滤「我的工作」（传 nil 表示全部项目）。
    func selectWorklistProject(_ path: String?) {
        worklistProjectFilter = path
        if !worklistSelected || worklistShowsSettings || (worklistTab != .tasks && worklistTab != .knowledge) {
            openWorklist()
            worklistTab = .tasks
        } else if worklistTaskID != nil {
            worklistTaskID = nil
        }
    }

    /// 全局触发新建任务（切回「我的工作 · 清单」并弹出新建任务窗口）。
    func triggerNewTask() {
        guard worklistAvailable else { return openSuperagent() }
        peekingSessionName = nil
        if !worklistSelected || worklistShowsSettings {
            openWorklist()
        }
        if worklistTab == .router {
            worklistTab = .tasks
        }
        worklistTaskID = nil
        syncEmbeddedRouterViewing()
        newTaskPulse += 1
    }

    /// 「我的工作」可用：启动时的工单 → 任务迁移成功。失败时回退到旧的主管面板（注意事项 K-05）。
    var worklistAvailable: Bool { superagent.worklistAvailable }

    /// 当前是否正在「我的工作 · 主管」标签内直接展示实时主管终端。
    var isEmbeddedRouterVisible: Bool {
        worklistSelected && !worklistShowsSettings && worklistTaskID == nil && worklistTab == .router
    }

    /// 同步内嵌主管终端或原位窥视抽屉的可见/连接/焦点状态：
    /// - 在原位窥视抽屉打开时：连接并激活被窥视的终端；
    /// - 在「我的工作 · 主管」可见时：仅主管终端标为正在浏览并懒连接；
    /// - 切到「清单 / 知识库 / 任务卡 / 设置」且无窥视抽屉时：调用 `leaveTerminals()` 立即释放终端焦点，不吞键盘输入。
    func syncEmbeddedRouterViewing() {
        if let peekName = peekingSessionName, worklistSelected, let conn = localConnection(named: peekName) {
            if isEmbeddedRouterVisible && isRouterConnection(conn) {
                peekingSessionName = nil
            } else {
                for c in connections {
                    if c.id == conn.id { c.markViewed() } else { c.resignViewing() }
                }
                ensureConnected(conn.id)
                return
            }
        }
        if isEmbeddedRouterVisible {
            let rid = routerConnection?.id
            for c in connections {
                if c.id == rid { c.markViewed() } else { c.resignViewing() }
            }
            if let conn = routerConnection {
                ensureConnected(conn.id)
            }
        } else if worklistSelected {
            leaveTerminals()
        }
    }

    /// 打开「我的工作」设置子页（2A）：工具栏「主管」给 `.router`，页头齿轮不给段、回到上次看的那段。
    func openWorklistSettings(_ segment: WorklistSettingsSegment? = nil) {
        if let segment { worklistSettingsSegment = segment }
        openWorklist(settings: true)
    }

    /// 工具栏「主管」格高亮：设置子页在屏幕上，或回退的主管面板在屏幕上。
    var superagentToolSelected: Bool { superagentSelected || (worklistSelected && worklistShowsSettings) }

    /// Show「我的工作」: the tabs (list / router / knowledge), or one task's card (`task`), or the settings sub-page (`settings`).
    func openWorklist(task: Int64? = nil, settings: Bool = false) {
        guard worklistAvailable else { return openSuperagent() }
        clearToolPanes(); worklistSelected = true
        if worklistTaskID != task { worklistDiffTicketID = nil }
        worklistTaskID = task
        if task != nil { worklistTab = .tasks }
        worklistShowsSettings = settings
        syncEmbeddedRouterViewing()
    }

    /// 打开「我的工作 · 知识库」子视图，可选自动展开某张知识卡片。
    func openKnowledgeBase(entryID: Int64? = nil) {
        guard worklistAvailable else { return openSuperagent() }
        clearToolPanes(); worklistSelected = true
        worklistShowsSettings = false
        worklistTaskID = nil
        worklistTab = .knowledge
        worklistFocusedKnowledgeID = entryID
        leaveTerminals()
    }

    /// 从某张已完成任务或知识卡一键「接着做…」衍生新任务：自动继承项目目录并挂上原任务经验关联。
    func startDerivedTask(scope: String, ref: KnowledgeRef, refTitle: String) {
        openWorklist()
        worklistTab = .tasks
        syncEmbeddedRouterViewing()
        newTaskSeed = NewTaskSeed(scope: scope, relatedRefs: [ref], relatedBadges: [(ref: ref, title: refTitle)])
    }

    /// Show the「主管」panel. Mutually exclusive with the other tool panes / a terminal.
    func openSuperagent() {
        clearToolPanes(); superagentSelected = true
        leaveTerminals()
    }

    func openLab() {
        clearToolPanes(); labSelected = true
        leaveTerminals() // no terminal is on screen while the Lab shows
    }

    /// Show the Skills manager in the detail area. Mutually exclusive with the other tool panes / a terminal.
    func openSkills() {
        clearToolPanes(); skillsSelected = true
        leaveTerminals()
    }

    /// Show the global CLAUDE.md rules editor. Mutually exclusive with the other tool panes / a terminal.
    func openClaudeMd() {
        clearToolPanes(); claudeMdSelected = true
        leaveTerminals()
    }

    /// Show the axis-model panel. Mutually exclusive with the other tool panes / a terminal.
    func openAxis() {
        clearToolPanes(); axisSelected = true
        leaveTerminals()
    }

    /// Show the SSH reverse-tunnel manager. Mutually exclusive with the other tool panes / a terminal.
    func openTunnels() {
        clearToolPanes(); tunnelsSelected = true
        leaveTerminals()
    }

    /// Show a group's Markdown note (its "what this group / each session does" doc) in the detail area.
    func openGroupNote(_ group: TerminalGroup) {
        clearToolPanes(); groupNoteSelected = true; groupNoteID = group.id
        leaveTerminals()
    }

    /// Read a group's note (creating a starter template the first time). Stored at
    /// `~/.tfa/group-notes/<groupID>.md` — one Markdown file per group.
    func groupNote(_ id: UUID) -> String {
        let url = Self.groupNoteURL(id)
        if let s = try? String(contentsOf: url, encoding: .utf8) { return s }
        let name = groups.first { $0.id == id }?.name ?? "分组"
        return "# \(name)\n\n> 这个分组是做什么的？\n\n## 各终端（session）职责\n- \n"
    }

    func saveGroupNote(_ id: UUID, _ text: String) {
        let url = Self.groupNoteURL(id)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }

    private static func groupNoteURL(_ id: UUID) -> URL {
        SessionStore.dir.appendingPathComponent("group-notes", isDirectory: true)
            .appendingPathComponent("\(id.uuidString).md")
    }

    /// Open the read-only history viewer for the active terminal (no-op without a live pane). Lets the
    /// user scroll back through scrollback even when the live pane is on the alternate screen.
    func showHistoryViewer() {
        let target = isEmbeddedRouterVisible ? routerConnection : selectedConnection
        guard let c = target, c.primaryPane != nil else { return }
        historyViewer = c
    }

    func closeHistoryViewer() { historyViewer = nil }

    /// Leave whatever tool pane is open and land on a terminal (the selected one, or the first).
    /// Selection may be UNCHANGED, so the didSet that normally clears the tool flags won't fire —
    /// clear them explicitly and re-mark the terminal as viewed.
    private func backToTerminal() {
        clearToolPanes()
        if selectedConnectionID == nil { selectedConnectionID = connections.first?.id }
        if let id = selectedConnectionID, let c = connection(id) {
            c.markViewed()
            ensureConnected(id)
        }
    }

    /// Jump straight into a terminal from outside the sidebar (the 待处理 center).
    func goToTerminal(_ id: UUID) {
        clearToolPanes()
        reveal(id) // switches host if needed; the didSet marks viewed when the id changes
        if let c = connection(id) { c.markViewed() } // and when it doesn't, mark it here
        ensureConnected(id)
    }

    /// True while a (local) terminal is actively producing output — sending keystrokes then would be
    /// swallowed; idle (sitting at a prompt / agent awaiting input) is safe to dispatch into. Single
    /// source of truth shared by the sidebar effects, the board cards, and dispatch.
    /// A background shell command must run at least this long for its finish to notify (OSC 133 path).
    static let commandNotifyMinSeconds: Double = 10

    func isWorking(_ conn: ConnectionSession) -> Bool {
        // Shell integration (OSC 133) gives PRECISE answers where the activity heuristic guesses:
        // at-prompt = idle even if output flowed seconds ago; a running non-AI foreground command =
        // busy even while silent (a quiet compile must not get dispatch keystrokes). A running AI
        // TUI (claude/codex) still falls through to the heuristic — the tool being open doesn't
        // mean it's mid-turn (its own prompt accepts input).
        switch conn.shellPhase {
        case .atPrompt:
            return false
        case .running:
            if !isAITerminal(command: conn.subtitle, cwd: nil) { return true }
        case .unknown:
            break
        }
        if conn.host == nil { return activity.isWorking(name: conn.groupKey) || conn.outputPhase == .streaming }
        return conn.outputPhase == .streaming
    }

    @ObservationIgnored private var schedulerTask: Task<Void, Never>?

    /// THE app heartbeat (决议 #5): one loop drives all periodic work in a guaranteed order —
    /// ① sample activity (tmux poll, skipped while occluded) → ② session snapshots. One timer instead
    /// of several: fewer wakeups.
    private func startScheduler() {
        schedulerTask?.cancel()
        schedulerTask = Task { @MainActor in
            var n = 0
            while !Task.isCancelled {
                await activity.tick()
                if n == 40 || (n > 0 && n % 2400 == 0) { await snapshotSessions() } // baseline ~1 min, then hourly
                else if n % 40 == 20 { await snapshotLiveMetadata() } // name + folder of every session, ~each minute
                n &+= 1
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            }
        }
    }

    // MARK: - Session persistence (恢复对话 across reboot)

    /// Full snapshot of every CONNECTED local terminal — metadata + scrollback — to `sessions.db`.
    /// Async (it runs `capture-pane` per terminal); driven by the heartbeat every ~10 min. Upsert-only,
    /// so dormant/restored rows we haven't reconnected to are preserved.
    private func snapshotSessions() async {
        var records: [SessionRecord] = []
        var metas: [(tfaID: String, name: String, cwd: String, command: String, isAI: Bool)] = []
        for conn in connections where conn.host == nil && conn.state.connected {
            if isRouterConnection(conn) { continue }
            guard let pane = conn.primaryPane?.id else { continue }
            let name = conn.controller.connection.sessionName
            let cwd = conn.currentPath ?? ""
            let ai = isAITerminal(command: conn.subtitle, cwd: conn.currentPath)
            let text = await conn.controller.capturePaneText(pane, historyLines: 3000)
            if text.isEmpty {
                // Transient capture failure → keep the previously saved scrollback, refresh metadata.
                metas.append((tfaID: conn.stableID, name: name, cwd: cwd, command: conn.subtitle, isAI: ai))
            } else {
                records.append(SessionRecord(
                    tfaID: conn.stableID, name: name, cwd: cwd, command: conn.subtitle,
                    isAI: ai, scrollback: text, updatedAt: 0))
            }
        }
        if !records.isEmpty { sessionStore.upsertBatch(records) }
        if !metas.isEmpty { sessionStore.upsertMetaBatch(metas) }
    }

    /// Full snapshot on graceful quit (scrollback included), bounded by a ~2.5s deadline so quitting
    /// never hangs on a stuck `capture-pane`. Falls back to synchronous metadata if it times out.
    func snapshotSessionsOnQuit() async {
        let full = Task { @MainActor in await self.snapshotSessions() }
        let timeout = Task { try? await Task.sleep(nanoseconds: 2_500_000_000) }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await full.value }
            group.addTask { await timeout.value }
            await group.next()       // whichever finishes first
            group.cancelAll()
        }
        snapshotMetadataNow()        // guarantee at least fresh metadata even if capture was slow
    }

    /// Best-effort SYNCHRONOUS metadata snapshot for clean quit (⌘Q / SIGTERM) — no async capture
    /// (the exit path can't await), but it freshens cwd/command and keeps the last scrollback row.
    private func snapshotMetadataNow() {
        var metas: [(tfaID: String, name: String, cwd: String, command: String, isAI: Bool)] = []
        for conn in connections where conn.host == nil && conn.state.connected {
            if isRouterConnection(conn) { continue }
            metas.append((
                tfaID: conn.stableID, name: conn.controller.connection.sessionName,
                cwd: conn.currentPath ?? "", command: conn.subtitle,
                isAI: isAITerminal(command: conn.subtitle, cwd: conn.currentPath)))
        }
        if !metas.isEmpty { sessionStore.upsertMetaBatch(metas) }
    }

    /// On launch, recreate local sessions the live tmux server no longer has (lost to a reboot /
    /// `tmux kill-server`). Each is recreated as a DORMANT placeholder under its saved name → same
    /// `@tfa_id` → its env / group / board assignments reconnect automatically. Opening it connects
    /// a fresh session in the saved cwd, then replays history (or resumes the AI conversation).
    ///
    /// No age cutoff: a lost terminal stays findable until the user removes it. Each comes back as an
    /// ENDED record (not auto-recreated on selection), so a reboot never mass-launches agents.
    func restoreMissingSessions(liveLocalNames: Set<String>) {
        var existing = Set(connections.compactMap { $0.host == nil ? $0.controller.connection.sessionName : nil })
        for r in sessionStore.roster() {
            if Self.isRouterSessionName(r.name) {
                sessionStore.remove(tfaID: r.tfaID)
                continue
            }
            guard !liveLocalNames.contains(r.name) && !existing.contains(r.name) else { continue }
            existing.insert(r.name) // roster is newest-first: an older row reusing a name stays hidden
            makeEndedPlaceholder(from: r)
        }
    }

    /// An ENDED record for a saved roster row: a dormant placeholder that, once explicitly restored,
    /// creates its session in the saved folder (home if the folder is gone) and resumes the AI
    /// conversation or replays the saved history. Appended to `connections`.
    @discardableResult
    private func makeEndedPlaceholder(from r: SessionRecord) -> ConnectionSession? {
        seedIdentity(name: r.name, id: r.tfaID) // ensure the placeholder keeps its UUID
        var isDir: ObjCBool = false
        let folderExists = !r.cwd.isEmpty && FileManager.default.fileExists(atPath: r.cwd, isDirectory: &isDir) && isDir.boolValue
        let conn = TmuxConnection(endpoint: .local, sessionName: r.name,
                                  attachOnly: false,            // create-or-attach on restore
                                  startDirectory: folderExists ? r.cwd : nil)
        guard let session = open(conn, connect: false) else { return nil }
        session.isEnded = true
        session.savedPath = r.cwd.isEmpty ? nil : r.cwd
        session.endedAt = r.updatedAt > 0 ? Date(timeIntervalSince1970: r.updatedAt) : nil
        if !r.scrollback.isEmpty {
            session.endedPreview = r.scrollback.split(separator: "\n", omittingEmptySubsequences: false)
                .suffix(12).joined(separator: "\n")
        }
        if r.isAI || isAITerminal(command: r.command, cwd: nil) {
            // Restore an explicitly bound Codex UUID, otherwise let the user select a session.
            session.restoreCommand = AgentPlatform.recoveryCommand(command: r.command, stableID: r.tfaID)
        } else if !r.scrollback.isEmpty {
            session.restorePreamble = Data(r.scrollback.utf8)
        }
        return session
    }

    /// A terminal is an AI agent session if it's (was) running claude/codex. Detection is by the
    /// RUNNING COMMAND NAME only — deliberately NO filesystem probe of `~/.claude/projects`: reading
    /// another app's data dir trips macOS Sequoia's "access other apps' data" prompt, and the hourly
    /// snapshot would re-raise it. The tradeoff is tiny — a terminal whose command momentarily reads
    /// as something else just falls back to scrollback replay instead of `claude --continue`.
    private func isAITerminal(command: String, cwd: String?) -> Bool {
        let c = command.lowercased()
        return c.contains("claude") || c.contains("codex") || AgentPlatform.isAgyCommand(c) || Self.isClaudeVersionTitle(c)
    }

    /// Claude Code retitles its process to its bare VERSION (e.g. `2.1.289`), so tmux's
    /// `pane_current_command` reports that instead of "claude".
    static func isClaudeVersionTitle(_ command: String) -> Bool {
        command.range(of: #"^\d+\.\d+\.\d+$"#, options: .regularExpression) != nil
    }

    /// Cheap metadata-only snapshot of EVERY live local session — attached or not — so a terminal's
    /// name + folder are on disk within a minute of it existing, before a server crash can take it.
    /// One `list-panes -a` off the main actor; scrollback stays with the hourly full snapshot.
    private func snapshotLiveMetadata() async {
        let rows = await Task.detached(priority: .utility) { TmuxServer.localPaneMetadata() }.value
        guard !rows.isEmpty else { return }
        let byName = Dictionary(rows.map { ($0.session, $0) }, uniquingKeysWith: { a, _ in a })
        var metas: [(tfaID: String, name: String, cwd: String, command: String, isAI: Bool)] = []
        for conn in connections where conn.host == nil && !conn.isEnded && !conn.stableID.isEmpty {
            if isRouterConnection(conn) { continue }
            let name = conn.controller.connection.sessionName
            guard let m = byName[name] else { continue }
            metas.append((tfaID: conn.stableID, name: name, cwd: m.path, command: m.command,
                          isAI: isAITerminal(command: m.command, cwd: nil)))
        }
        if !metas.isEmpty { sessionStore.upsertMetaBatch(metas) }
    }

    /// Switching to a tool pane (Lab / Skills / CLAUDE.md): no terminal is on screen, so stop flagging
    /// their output as "seen" AND surrender the keyboard focus the SwiftTerm view grabbed — otherwise
    /// the hidden session keeps a focused (blinking) cursor and could still swallow keystrokes.
    private func leaveTerminals() {
        for c in connections { c.resignViewing() }
        DispatchQueue.main.async {
            if let window = NSApp.keyWindow ?? NSApp.mainWindow { window.makeFirstResponder(nil) }
        }
    }

    /// The terminals the sidebar actually shows for the current host, in sidebar order (each group in
    /// order, then ungrouped). Keyboard navigation (⌘1–9, ⌘⌥←→, ⌘]) walks THIS — never the global
    /// `connections` — so the keys always match what the eye sees and never jump to a terminal hidden
    /// on another host. (Live filter text lives in the sidebar view, so it's not reflected here.)
    var visibleConnections: [ConnectionSession] {
        let routerID = routerConnection?.id
        var out: [ConnectionSession] = []
        for g in currentGroups { out.append(contentsOf: visibleTerminals(in: g)) }
        out.append(contentsOf: visibleUngroupedTerminals)
        out.append(contentsOf: visibleEndedUngroupedTerminals)
        if let routerID {
            out.removeAll { $0.id == routerID }
        }
        return out
    }

    /// The host a terminal lives on (for `reveal` and host-scoped grouping).
    func hostTarget(of conn: ConnectionSession) -> HostTarget {
        switch conn.controller.connection.endpoint {
        case .local: return .local
        case .ssh(let h, let args): return .ssh(host: h, args: args)
        }
    }

    /// Reveal a terminal in the sidebar — switching the active host if it lives on another one — and
    /// select it. ⌘K quick-switch and global search jump through here so a jump can never land on a
    /// terminal the host-scoped sidebar is currently hiding (you'd see the detail change but lose
    /// track of where you are in the list).
    func reveal(_ id: UUID) {
        guard let conn = connection(id) else { return }
        let target = hostTarget(of: conn)
        if currentHost != target { currentHost = target }
        activateTerminal(id)
    }

    /// Select the Nth terminal (1-based, for ⌘1…⌘9) among the CURRENTLY VISIBLE ones.
    func selectIndex(_ i1: Int) {
        let i = i1 - 1
        let vis = visibleConnections
        guard vis.indices.contains(i) else { return }
        activateTerminal(vis[i].id)
    }

    /// Select the next visible terminal, wrapping around (⌘⌥→).
    func selectNext() { step(by: +1) }
    /// Select the previous visible terminal, wrapping around (⌘⌥←).
    func selectPrev() { step(by: -1) }

    private func step(by delta: Int) {
        let vis = visibleConnections
        guard !vis.isEmpty else { return }
        guard let id = selectedConnectionID,
              let cur = vis.firstIndex(where: { $0.id == id }) else {
            if let to = (delta > 0 ? vis.first : vis.last)?.id { activateTerminal(to) }
            return
        }
        let n = vis.count
        activateTerminal(vis[((cur + delta) % n + n) % n].id)
    }

    /// ⌘]: jump to the next thing that needs eyes. Tasks that need you come first (their cards, in
    /// `tasksNeedingYou` order), then a terminal explicitly WAITING for you (bell / agent ask), then one that
    /// merely has unseen output — one key patrols everything, most urgent first (注意事项 F-15). No-op when
    /// nothing is pending.
    func selectNextUnseen() {
        patrolTasks { wrap in
            self.selectNextTerminal(wrap: wrap) { $0.needsAttention } || self.selectNextTerminal(wrap: wrap) { $0.hasUnseenOutput }
        }
    }

    /// Number of things explicitly waiting for the user: terminals that pinged in the background + tasks that need you.
    var attentionCount: Int { connections.filter { $0.needsAttention }.count + superagent.tasksNeedingYou.count }

    /// ⌘⇧]: the next task card that needs you, then the next terminal explicitly waiting for you (bell / OSC
    /// notification). Selecting a terminal clears its flag (markViewed).
    func selectNextAttention() {
        patrolTasks { wrap in self.selectNextTerminal(wrap: wrap) { $0.needsAttention } }
    }

    /// One patrol order: task card 1 → … → task card N → the terminals → back to task card 1. `terminals(wrap)`
    /// moves to the next qualifying terminal (true when it found one); without tasks it's the old terminal-only cycle.
    private func patrolTasks(thenTerminals terminals: (_ wrap: Bool) -> Bool) {
        let tasks = worklistAvailable ? superagent.tasksNeedingYou : []
        guard !tasks.isEmpty else { _ = terminals(true); return }
        if worklistSelected, let current = worklistTaskID, let i = tasks.firstIndex(where: { $0.id == current }) {
            if i + 1 < tasks.count { openWorklist(task: tasks[i + 1].id) }      // the next card
            else if !terminals(true) { openWorklist(task: tasks[0].id) }         // cards done: the terminals, else wrap
            return
        }
        // On a terminal: finish the terminals after it first, then back to the first card. Elsewhere: the first card.
        if !worklistSelected, selectedConnectionID != nil, terminals(false) { return }
        openWorklist(task: tasks[0].id)
    }

    /// Select the first visible terminal after the current one that matches; `wrap` = continue from the top
    /// after the last. False when none matched.
    @discardableResult
    private func selectNextTerminal(wrap: Bool, where match: (ConnectionSession) -> Bool) -> Bool {
        let vis = visibleConnections
        guard !vis.isEmpty else { return false }
        let start = vis.firstIndex { $0.id == selectedConnectionID } ?? -1
        let span = wrap ? vis.count : vis.count - 1 - start
        guard span > 0 else { return false }
        for off in 1...span where match(vis[(start + off) % vis.count]) {
            activateTerminal(vis[(start + off) % vis.count].id)
            return true
        }
        return false
    }

    /// Restart a session's shell so it reloads the latest saved environment. Re-pushes the stored
    /// per-session env via `set-environment`, then respawns the primary pane (the new shell inherits
    /// it). DESTRUCTIVE to whatever is running in that pane — invoked only on explicit user request.
    func restartSession(_ conn: ConnectionSession) {
        let env = sessionEnvironments[conn.stableID] ?? [:]
        if !env.isEmpty { conn.controller.applySessionEnvironment(env) }
        conn.restartShell()
    }

    func renameTerminal(_ conn: ConnectionSession, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        let oldKey = conn.groupKey
        conn.controller.renameAttachedSession(to: trimmed) // updates connection.sessionName synchronously
        // Data is keyed by the permanent @tfa_id, so NOTHING migrates — only the name→UUID
        // bootstrap entry moves, and the board shows the new title.
        renameIdentity(from: oldKey, to: conn.groupKey)
    }

    /// Non-destructive close: detach from the tmux session (it SURVIVES and resumes on next
    /// launch) and remove the terminal from the app. This is what ⌘W and the row's primary
    /// "Close" do. Surfaces a toast (with Undo) so detach reads differently from Kill (destroy).
    func detachTerminal(_ conn: ConnectionSession) {
        guard !conn.isEnded else { return } // nothing attached; an ended record leaves only via 移除
        // Remember how to re-attach (the session is still alive) so the toast can offer Undo.
        var reattach = conn.controller.connection
        reattach.attachOnly = true
        reattach.sessionName = conn.controller.attachedSession?.name ?? reattach.sessionName
        lastDetached = reattach
        detachedNotice = "已分离「\(conn.title)」— 会话保活,可恢复"
        conn.disconnect()
        removeConnection(conn)
    }

    /// Re-attach config + human notice for the most recently detached terminal, driving a
    /// non-blocking toast with an Undo affordance. detach (unlike Kill) leaves the tmux session
    /// alive, so re-attaching fully restores it.
    @ObservationIgnored private var lastDetached: TmuxConnection?
    var detachedNotice: String?

    /// Re-open the most recently detached terminal (the toast's Undo).
    func undoDetach() {
        guard let c = lastDetached else { return }
        lastDetached = nil
        detachedNotice = nil
        open(c)
    }
    /// Dismiss the detach toast without undoing.
    func dismissDetachNotice() { detachedNotice = nil; lastDetached = nil }

    /// Destructive: kill the terminal's tmux session and remove it from the app.
    func closeTerminal(_ conn: ConnectionSession) {
        sessionStore.remove(tfaID: conn.stableID) // user explicitly destroyed it → don't ever restore it
        if conn.isEnded {
            removeConnection(conn) // nothing is running — just forget the record
            return
        }
        if conn.isDormant {
            // A never-connected placeholder has no live -CC client to send `kill-session` on, so
            // briefly connect, then kill. The sidebar row is removed immediately regardless.
            conn.beginConnecting()
            Task { @MainActor in
                await conn.connect()
                conn.close()
            }
        } else {
            conn.close()
        }
        removeConnection(conn)
    }

    /// A connection finalized as gone (reconnect was impossible or exhausted). A LOCAL terminal is
    /// never dropped: its folder, command and last screen are saved, and the row stays in place (same
    /// group) as a recoverable ended record. Remote terminals keep the old toast + removal.
    func handleConnectionClosed(_ conn: ConnectionSession) {
        if isRouterConnection(conn) {
            let wasViewingEmbeddedRouter = isEmbeddedRouterVisible
            if !conn.stableID.isEmpty {
                sessionStore.remove(tfaID: conn.stableID)
            }
            let sessionName = conn.controller.attachedSession?.name ?? conn.controller.connection.sessionName
            conn.disconnect()
            if worklistSelected && selectedConnectionID == conn.id {
                connections.removeAll { $0.id == conn.id }
            } else {
                removeConnection(conn)
            }
            if superagent.routerSession == sessionName || superagent.routerSession == conn.controller.connection.sessionName {
                superagent.routerSession = nil
            }
            if wasViewingEmbeddedRouter {
                scheduleRouterAutoHeal()
            }
            return
        }
        guard conn.host == nil, !conn.stableID.isEmpty else {
            if let err = conn.connectError { lastError = "\(conn.title): \(err)" }
            removeConnection(conn)
            return
        }
        let name = conn.controller.attachedSession?.name ?? conn.controller.connection.sessionName
        let cwd = conn.currentPath ?? ""
        let ai = isAITerminal(command: conn.subtitle, cwd: nil)
        if let text = conn.finalScrollback, !text.isEmpty {
            sessionStore.upsert(SessionRecord(tfaID: conn.stableID, name: name, cwd: cwd, command: conn.subtitle,
                                              isAI: ai, scrollback: text, updatedAt: 0))
        } else {
            sessionStore.upsertMeta(tfaID: conn.stableID, name: name, cwd: cwd, command: conn.subtitle, isAI: ai)
        }
        lastError = "「\(conn.title)」的会话已断开 — 已移到「已断开」，可随时恢复"
        convertToEnded(conn)
    }

    /// Swap a terminal for an ended record built from its saved row, IN PLACE (same slot, same
    /// @tfa_id → same group / env / board assignee), keeping it selected if it was. Falls back to
    /// removal only if there's no record to rebuild from.
    func convertToEnded(_ conn: ConnectionSession) {
        guard let record = sessionStore.record(tfaID: conn.stableID) else {
            removeConnection(conn); return
        }
        conn.disconnect() // quiet teardown of whatever is left (idempotent on a dead connection)
        guard let placeholder = makeEndedPlaceholder(from: record) else { removeConnection(conn); return }
        replace(conn, with: placeholder)
    }

    /// Put `new` (just appended by `open`) into `old`'s slot and drop `old`, carrying the selection.
    private func replace(_ old: ConnectionSession, with new: ConnectionSession) {
        connections.removeAll { $0.id == new.id }
        guard let index = connections.firstIndex(where: { $0.id == old.id }) else {
            connections.append(new); return
        }
        let wasSelected = selectedConnectionID == old.id
        connections[index] = new
        if wasSelected { selectedConnectionID = new.id } // didSet: ended → shows its page, no reconnect
    }

    /// Restore an ended record: if its tmux session is somehow alive again, just attach to it (never
    /// re-run a resume command or respawn the pane inside a live session); otherwise create it in the
    /// saved folder and replay its history / resume its AI conversation.
    func restoreEnded(_ conn: ConnectionSession) {
        guard conn.isEnded else { return }
        let name = conn.controller.connection.sessionName
        Task { @MainActor in
            let alive = await Task.detached(priority: .userInitiated) { TmuxServer.listLocalSessions().contains(name) }.value
            guard self.connection(conn.id) != nil else { return } // removed while we checked
            if alive {
                guard let live = self.open(TmuxConnection(endpoint: .local, sessionName: name, attachOnly: true),
                                           connect: false) else { return }
                self.replace(conn, with: live)
                self.activateTerminal(live.id)
            } else {
                conn.isEnded = false
                self.activateTerminal(conn.id) // → ensureConnected → create-or-attach in the saved folder
            }
        }
    }

    /// Restore every ended record on the current host (the「已断开」section's bulk restore) — after a
    /// tmux server loss that is every terminal. Sessions still alive are just re-attached; the rest
    /// are recreated in their saved folders. One at a time with a short gap: N login shells starting
    /// at once contend for shell-init locks (e.g. `pyenv rehash`) and can stall each other.
    func restoreAllEnded() {
        let ended = connections.filter { $0.isEnded && $0.host == nil && matchesCurrentHost($0) }
        guard !ended.isEmpty else { return }
        Task { @MainActor in
            let live = await Task.detached(priority: .userInitiated) { Set(TmuxServer.listLocalSessions()) }.value
            for conn in ended where self.connection(conn.id) != nil && conn.isEnded {
                let name = conn.controller.connection.sessionName
                if live.contains(name) {
                    guard let attached = self.open(TmuxConnection(endpoint: .local, sessionName: name, attachOnly: true),
                                                   connect: false) else { continue }
                    self.replace(conn, with: attached)
                    continue
                }
                conn.isEnded = false
                conn.beginConnecting()
                await conn.connect()
                if let err = conn.connectError { self.lastError = "\(conn.title): \(err)" }
                await self.reconcileIdentity(conn)
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
        }
    }

    /// Forget every ended record on the current host (the「已断开」section's bulk remove).
    func removeAllEnded() {
        for conn in connections where conn.isEnded && matchesCurrentHost(conn) { closeTerminal(conn) }
    }

    /// Remove a terminal and reselect the first remaining one if it was selected. Idempotent:
    /// removing an already-absent connection is a no-op.
    private func removeConnection(_ conn: ConnectionSession) {
        connections.removeAll { $0.id == conn.id }
        if selectedConnectionID == conn.id {
            selectedConnectionID = connections.first?.id
        }
    }

    // MARK: - Hosts (rebuild.md #2)

    /// A target a new terminal can open on: this machine, or an ssh host.
    enum HostTarget: Hashable, Codable {
        case local
        case ssh(host: String, args: [String])

        var label: String {
            switch self { case .local: return "Local"; case .ssh(let h, _): return h }
        }
        var icon: String {
            switch self { case .local: return "desktopcomputer"; case .ssh: return "network" }
        }
        /// Stable key that ties groups (and other per-host state) to this host.
        var persistKey: String {
            switch self { case .local: return "local"; case .ssh(let h, _): return "ssh:\(h)" }
        }
    }

    /// Hosts the user can switch between (Local always present). The ssh hosts are persisted across
    /// launches (UserDefaults; passwords live in the Keychain) so you never re-enter a server.
    private(set) var knownHosts: [HostTarget] = [.local] {
        didSet { persistHosts() }
    }
    /// The active host. The sidebar shows ONLY this host's terminals, and `newTerminal()` opens here.
    var currentHost: HostTarget = .local

    /// True while `selectHost` is discovering a host's sessions in the background — drives a brief
    /// "finding sessions…" hint so switching to a remote host doesn't look like an empty void.
    private(set) var isDiscoveringSessions = false

    private static let knownHostsKey = "knownHosts.v1"

    /// Restore persisted ssh hosts + their Keychain passwords (called at launch).
    func loadHosts() {
        let ssh: [HostTarget]
        if let data = UserDefaults.standard.data(forKey: Self.knownHostsKey),
           let decoded = try? JSONDecoder().decode([HostTarget].self, from: data) {
            ssh = decoded
            knownHosts = [.local] + ssh // host menu is ready immediately (UserDefaults only)
        } else {
            ssh = []
        }
        // Keychain read is OFF the main thread: on a re-signed / reinstalled app `SecItemCopyMatching`
        // can pop a modal ACL prompt that would FREEZE the first frame. Passwords & Web Workbench
        // secrets load in the background and assign back on main.
        let sshHosts = ssh
        Task { @MainActor in
            let kc = await Task.detached(priority: .utility) { SSHPasswordStore.loadKeychain() }.value
            if let map = kc, !map.isEmpty {
                for (k, v) in map where self.hostPasswords[k] == nil {
                    self.hostPasswords[k] = v
                }
            } else if kc != nil, !sshHosts.isEmpty {
                let hosts = sshHosts.compactMap { (t: HostTarget) -> String? in if case .ssh(let h, _) = t { return h }; return nil }
                let legacy = await Task.detached(priority: .utility) { SSHPasswordStore.migrateLegacy(hosts: hosts) }.value
                if !legacy.isEmpty {
                    for (k, v) in legacy where self.hostPasswords[k] == nil {
                        self.hostPasswords[k] = v
                    }
                    self.persistHostPasswords(self.hostPasswords)
                }
            } else if kc == nil {
                let backup = await Task.detached(priority: .utility) { SSHPasswordStore.loadBackup() }.value
                if let backup, !backup.isEmpty { self.pendingBackup = backup; self.keychainRecoveryNeeded = true }
            }
            self.autoStartTunnels() // passwords are loaded now → bring up enabled tunnels
            self.webWorkbench.reloadSecretsFromHostStore(autoStartIfConfigured: true)
        }
    }

    // MARK: - SSH reverse tunnels (ssh -R)

    /// Reverse tunnels (`ssh -N -R`). Config persisted in UserDefaults; passwords in the Keychain
    /// (same aggregated item as host passwords, under a `tunnel:<id>` key). The runner owns the
    /// processes + auto-reconnect; the UI observes `sshTunnels` + `tunnelRunner.states`.
    let tunnelRunner = TunnelRunner()
    private static let tunnelsKey = "sshTunnels.v1"
    private(set) var sshTunnels: [SSHTunnel] = [] {
        didSet { persistTunnels() }
    }

    private func loadTunnels() {
        guard let data = UserDefaults.standard.data(forKey: Self.tunnelsKey),
              let decoded = try? JSONDecoder().decode([SSHTunnel].self, from: data) else { return }
        sshTunnels = decoded
    }
    private func persistTunnels() {
        if let data = try? JSONEncoder().encode(sshTunnels) {
            UserDefaults.standard.set(data, forKey: Self.tunnelsKey)
        }
    }

    private func tunnelPasswordKey(_ id: UUID) -> String { "tunnel:\(id.uuidString)" }
    /// The saved password for a tunnel (for the editor's initial value).
    func tunnelPassword(_ t: SSHTunnel) -> String { hostPasswords[tunnelPasswordKey(t.id)] ?? "" }

    private func setTunnelPassword(_ id: UUID, _ password: String) {
        if password.isEmpty { hostPasswords[tunnelPasswordKey(id)] = nil }
        else { hostPasswords[tunnelPasswordKey(id)] = password }
        persistHostPasswords(hostPasswords) // whole aggregated map (hosts + tunnels)
    }

    /// Create + (since new tunnels default enabled) immediately start a tunnel.
    func addTunnel(name: String, serverIP: String, account: String, password: String,
                   loginPort: Int, remotePort: Int, localPort: Int, gatewayPorts: Bool) {
        let t = SSHTunnel(name: name, serverIP: serverIP, account: account,
                          loginPort: loginPort, remotePort: remotePort, localPort: localPort,
                          enabled: true, gatewayPorts: gatewayPorts)
        setTunnelPassword(t.id, password)
        sshTunnels.append(t)
        ensureWebWorkbenchRunningForTunnelIfNeeded(t)
        if t.enabled { tunnelRunner.start(t) }
    }

    /// Apply edits to an existing tunnel; `password == nil` keeps the saved one. Restarts if enabled.
    func updateTunnel(_ t: SSHTunnel, password: String?) {
        guard let i = sshTunnels.firstIndex(where: { $0.id == t.id }) else { return }
        sshTunnels[i] = t
        if let pw = password { setTunnelPassword(t.id, pw) }
        ensureWebWorkbenchRunningForTunnelIfNeeded(t)
        if t.enabled { tunnelRunner.restart(t) } else { tunnelRunner.stop(t.id) }
    }

    func removeTunnel(_ t: SSHTunnel) {
        tunnelRunner.stop(t.id)
        sshTunnels.removeAll { $0.id == t.id }
        setTunnelPassword(t.id, "") // clears the key + persists
    }

    /// Flip a tunnel's remembered on/off switch and start/stop it accordingly.
    func setTunnelEnabled(_ t: SSHTunnel, _ on: Bool) {
        guard let i = sshTunnels.firstIndex(where: { $0.id == t.id }) else { return }
        sshTunnels[i].enabled = on
        ensureWebWorkbenchRunningForTunnelIfNeeded(sshTunnels[i])
        if on { tunnelRunner.start(sshTunnels[i]) } else { tunnelRunner.stop(t.id) }
    }

    /// 若某条已启用的 SSH 反向隧道指向内置工作台端口且本地服务尚未启动，则自动拉起本地工作台避免 Connection refused。
    private func ensureWebWorkbenchRunningForTunnelIfNeeded(_ t: SSHTunnel) {
        guard t.enabled, !webWorkbench.isRunning else { return }
        if t.localPort == webWorkbench.preferredPort || (webWorkbench.localPort > 0 && t.localPort == webWorkbench.localPort) {
            webWorkbench.start()
        }
    }

    /// 已保存的远程 SSH 服务器端点（去重汇总现有 SSH 反向隧道与终端 SSH 主机），供新建转发时一键复用。
    struct SavedSSHEndpoint: Identifiable, Equatable {
        var id: String
        var label: String
        var serverIP: String
        var account: String
        var loginPort: Int
        var password: String
    }

    var savedSSHEndpoints: [SavedSSHEndpoint] {
        var list: [SavedSSHEndpoint] = []
        var indexByKey: [String: Int] = [:]

        func upsert(serverIP rawIP: String, account rawAcc: String, loginPort: Int, password: String) {
            let ip = rawIP.trimmingCharacters(in: .whitespacesAndNewlines)
            let acc = rawAcc.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !ip.isEmpty, !acc.isEmpty, (1...65535).contains(loginPort) else { return }
            let key = "\(acc.lowercased())@\(ip.lowercased()):\(loginPort)"
            if let existingIdx = indexByKey[key] {
                if list[existingIdx].password.isEmpty && !password.isEmpty {
                    list[existingIdx].password = password
                }
                return
            }
            let portSuffix = loginPort == 22 ? "" : ":\(loginPort)"
            let item = SavedSSHEndpoint(
                id: key,
                label: "\(acc)@\(ip)\(portSuffix)",
                serverIP: ip,
                account: acc,
                loginPort: loginPort,
                password: password
            )
            indexByKey[key] = list.count
            list.append(item)
        }

        for t in sshTunnels {
            upsert(serverIP: t.serverIP, account: t.account, loginPort: t.loginPort, password: tunnelPassword(t))
        }

        for host in knownHosts {
            guard case .ssh(let dest, let args) = host else { continue }
            let trimmed = dest.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let account: String
            let serverIP: String
            if let at = trimmed.lastIndex(of: "@") {
                account = String(trimmed[..<at])
                serverIP = String(trimmed[trimmed.index(after: at)...])
            } else {
                account = NSUserName()
                serverIP = trimmed
            }
            let loginPort = Self.parseSSHPort(from: args) ?? 22
            upsert(serverIP: serverIP, account: account, loginPort: loginPort, password: hostPasswords[dest] ?? "")
        }

        return list
    }

    private static func parseSSHPort(from args: [String]) -> Int? {
        var i = 0
        while i < args.count {
            let arg = args[i]
            if arg == "-p", i + 1 < args.count, let port = Int(args[i + 1]), (1...65535).contains(port) {
                return port
            }
            if arg.hasPrefix("-p"), arg.count > 2,
               let port = Int(arg.dropFirst(2)), (1...65535).contains(port) {
                return port
            }
            i += 1
        }
        return nil
    }

    /// Launch-time: bring up every tunnel whose switch was left on. Called after Keychain passwords
    /// have loaded (askpass needs them; cloudflared needs nothing but shares the timing).
    private func autoStartTunnels() {
        for t in sshTunnels where t.enabled { tunnelRunner.start(t) }
        for t in cloudflaredTunnels where t.enabled { cloudflaredRunner.start(t) }
    }

    // MARK: - Cloudflare 公网隧道(cloudflared quick tunnel)

    /// 公网隧道(`cloudflared tunnel --url`)。配置持久化在 UserDefaults(无凭据);runner 管
    /// 进程 + 重连 + 从日志解析公网地址;UI 观察 `cloudflaredTunnels` + `cloudflaredRunner`。
    let cloudflaredRunner = CloudflaredRunner()
    private static let cfTunnelsKey = "cloudflaredTunnels.v1"
    private(set) var cloudflaredTunnels: [CloudflaredTunnel] = [] {
        didSet { persistCloudflaredTunnels() }
    }

    func loadCloudflaredTunnels() {
        guard let data = UserDefaults.standard.data(forKey: Self.cfTunnelsKey),
              let decoded = try? JSONDecoder().decode([CloudflaredTunnel].self, from: data) else { return }
        cloudflaredTunnels = decoded
    }
    private func persistCloudflaredTunnels() {
        if let data = try? JSONEncoder().encode(cloudflaredTunnels) {
            UserDefaults.standard.set(data, forKey: Self.cfTunnelsKey)
        }
    }

    /// Create + (new tunnels default enabled) immediately start a public tunnel.
    func addCloudflaredTunnel(name: String, localPort: Int) {
        let t = CloudflaredTunnel(name: name, localPort: localPort, enabled: true)
        cloudflaredTunnels.append(t)
        cloudflaredRunner.start(t)
    }

    /// Apply edits; restarts if enabled (the public URL changes on restart).
    func updateCloudflaredTunnel(_ t: CloudflaredTunnel) {
        guard let i = cloudflaredTunnels.firstIndex(where: { $0.id == t.id }) else { return }
        cloudflaredTunnels[i] = t
        if t.enabled { cloudflaredRunner.restart(t) } else { cloudflaredRunner.stop(t.id) }
    }

    func removeCloudflaredTunnel(_ t: CloudflaredTunnel) {
        cloudflaredRunner.stop(t.id)
        cloudflaredTunnels.removeAll { $0.id == t.id }
    }

    /// Flip a public tunnel's remembered on/off switch and start/stop it accordingly.
    func setCloudflaredEnabled(_ t: CloudflaredTunnel, _ on: Bool) {
        guard let i = cloudflaredTunnels.firstIndex(where: { $0.id == t.id }) else { return }
        cloudflaredTunnels[i].enabled = on
        if on { cloudflaredRunner.start(cloudflaredTunnels[i]) } else { cloudflaredRunner.stop(t.id) }
    }

    // MARK: - 内置远程 Web 工作台

    /// 「我的工作」内置远程 Web 工作台（本地 127.0.0.1 HTTP 服务 + 独立 cloudflared 快速隧道 + TOTP 2FA）。
    let webWorkbench = WebWorkbenchController()

    /// 读取存入聚合密钥库（单条 Keychain + 加密备份）的远程工作台密钥 JSON。
    func webWorkbenchSecretsJSON() -> String? {
        hostPasswords[WebWorkbenchController.secretsStorageKey]
    }

    /// 持久化远程工作台密钥 JSON，复用 `SSHPasswordStore` 避免增加新的钥匙串授权项。
    func saveWebWorkbenchSecretsJSON(_ json: String) {
        hostPasswords[WebWorkbenchController.secretsStorageKey] = json
        persistHostPasswords(hostPasswords)
    }

    /// Set when the Keychain read failed but an encrypted local backup is available — drives a
    /// one-shot recovery prompt (RootView) offering to restore saved ssh passwords from the backup.
    var keychainRecoveryNeeded = false
    @ObservationIgnored private var pendingBackup: [String: String]?

    /// Number of passwords the backup would restore (for the prompt message).
    var backupPasswordCount: Int { pendingBackup?.count ?? 0 }

    /// Restore ssh passwords from the encrypted backup and write them back to BOTH stores (so the
    /// Keychain item is re-created under the current signature and next launch reads cleanly).
    func recoverPasswordsFromBackup() {
        if let b = pendingBackup {
            for (k, v) in b where hostPasswords[k] == nil {
                hostPasswords[k] = v
            }
            persistHostPasswords(hostPasswords)
        }
        pendingBackup = nil
        keychainRecoveryNeeded = false
        autoStartTunnels() // passwords just recovered → enabled tunnels can connect now
        webWorkbench.reloadSecretsFromHostStore(autoStartIfConfigured: true)
    }

    func dismissKeychainRecovery() {
        pendingBackup = nil
        keychainRecoveryNeeded = false
    }
    private func persistHosts() {
        let ssh = knownHosts.filter { if case .ssh = $0 { return true }; return false }
        if let data = try? JSONEncoder().encode(ssh) {
            UserDefaults.standard.set(data, forKey: Self.knownHostsKey)
        }
    }

    /// Forget a saved ssh host: drop it from the menu, its cached password, and its Keychain entry.
    /// Does NOT close its live terminals. Falls back to Local if it was current.
    func forgetHost(_ host: HostTarget) {
        guard case .ssh(let h, _) = host else { return }
        knownHosts.removeAll { $0 == host }
        hostPasswords[h] = nil
        persistHostPasswords(hostPasswords) // keep A + C in sync
        if currentHost == host { selectHost(.local) }
    }

    /// Whether a connection belongs to the currently-selected host (drives the host-scoped sidebar).
    func matchesCurrentHost(_ conn: ConnectionSession) -> Bool {
        switch (currentHost, conn.controller.connection.endpoint) {
        case (.local, .local): return true
        case let (.ssh(h, _), .ssh(ch, _)): return h == ch
        default: return false
        }
    }

    /// Switch the active host: SHOW that host's terminals (the sidebar is host-scoped) and discover
    /// any of its sessions not yet open, attaching them. Selection moves to one of the host's terminals.
    func selectHost(_ host: HostTarget) {
        currentHost = host
        // Immediately show an already-open terminal of this host (or clear until discovery loads one).
        selectedConnectionID = connections.first { matchesCurrentHost($0) }?.id
        Task { @MainActor in
            isDiscoveringSessions = true
            await loadSessions(for: host)
            isDiscoveringSessions = false
            if selectedConnection == nil || !matchesCurrentHost(selectedConnection!) {
                selectedConnectionID = connections.first { matchesCurrentHost($0) }?.id
            }
        }
    }

    /// Discover the sessions on `host` and open an attach-only terminal for each one not already
    /// shown for that host. Compares by (host, session name) so re-switching never duplicates rows.
    func loadSessions(for host: HostTarget) async {
        let names: [String]
        switch host {
        case .local:
            names = await Task.detached(priority: .userInitiated) { TmuxServer.listLocalSessions() }.value // off main
        case .ssh(let h, let args):
            names = await TmuxServer.listRemoteSessions(host: h, args: args, password: hostPasswords[h])
        }
        guard !names.isEmpty else { return }

        let existing = openSessionNames(on: host)
        for name in names where !existing.contains(name) {
            switch host {
            case .local:
                openLocal(sessionName: name, attachOnly: true, connect: false) // dormant placeholder
            case .ssh(let h, let args):
                open(TmuxConnection(endpoint: .ssh(host: h, sshArgs: args),
                                    sessionName: name,
                                    attachOnly: true,
                                    password: hostPasswords[h]),
                     connect: false) // dormant placeholder — attaches when selected
            }
        }
    }

    /// The session names currently open (as terminals) for a given host. Used to avoid re-opening a
    /// session that's already on screen. ssh hosts match on `host` so two hosts can share names.
    /// Internal (not private) so the dedup contract can be unit-tested.
    func openSessionNames(on host: HostTarget) -> Set<String> {
        Set(connections.compactMap { conn -> String? in
            let endpoint = conn.controller.connection.endpoint
            switch (host, endpoint) {
            case (.local, .local):
                // Match the live (possibly renamed) name as well as the originally-opened one.
                return conn.controller.attachedSession?.name ?? conn.controller.connection.sessionName
            case let (.ssh(h, _), .ssh(connHost, _)) where h == connHost:
                return conn.controller.attachedSession?.name ?? conn.controller.connection.sessionName
            default:
                return nil
            }
        })
    }

    /// Add (or re-select) an ssh host from the Add-Host form, make it current, and open a terminal on
    /// it. `username` is folded into `user@host`; `password` (if given) is auto-supplied at the ssh
    /// password prompt — otherwise you type it in the login terminal.
    func addHost(host: String, username: String = "", password: String = "", args: [String] = []) {
        let h = host.trimmingCharacters(in: .whitespaces)
        guard !h.isEmpty else { return }
        let user = username.trimmingCharacters(in: .whitespaces)
        let dest = (user.isEmpty || h.contains("@")) ? h : "\(user)@\(h)"

        let target = HostTarget.ssh(host: dest, args: args)
        if !knownHosts.contains(target) { knownHosts.append(target) } // persisted via didSet
        currentHost = target
        if !password.isEmpty {
            hostPasswords[dest] = password            // remembered for "+" / reconnect
            persistHostPasswords(hostPasswords)   // persisted to Keychain (A) + encrypted backup (C)
        }
        open(TmuxConnection(endpoint: .ssh(host: dest, sshArgs: args),
                            sessionName: nextSSHName(host: dest),
                            password: hostPasswords[dest]))
    }

    // MARK: - Terminal identity (@tfa_id)

    /// groupKey (name-based, host-scoped) → permanent UUID. The name side exists ONLY to bootstrap:
    /// at discovery (and after a reboot wiped the tmux env) a session is recognised by name once and
    /// handed its UUID back. All persisted data is keyed by the UUID, so renames never migrate data.
    private static let identityStoreKey = "terminalIdentities.v1"
    @ObservationIgnored private var identityMap: [String: String] = [:]

    private func loadIdentities() {
        guard let data = UserDefaults.standard.data(forKey: Self.identityStoreKey),
              let decoded = try? JSONDecoder().decode([String: String].self, from: data) else { return }
        identityMap = decoded
    }
    private func persistIdentities() {
        if let data = try? JSONEncoder().encode(identityMap) {
            UserDefaults.standard.set(data, forKey: Self.identityStoreKey)
        }
    }

    /// The permanent UUID for a (possibly not-yet-opened) terminal, creating one on first sight.
    private func identity(for groupKey: String) -> String {
        if let id = identityMap[groupKey] { return id }
        let id = UUID().uuidString.lowercased()
        identityMap[groupKey] = id
        persistIdentities()
        return id
    }

    /// Force a name→UUID mapping (session restore: the roster row carries the permanent id, so the
    /// recreated placeholder must adopt it rather than mint a new one).
    private func seedIdentity(name: String, id: String) {
        guard identityMap[name] != id else { return }
        identityMap[name] = id
        persistIdentities()
    }

    /// Rename: the UUID (and all data) stays put — only the name→UUID bootstrap entry moves.
    private func renameIdentity(from old: String, to new: String) {
        guard old != new, let id = identityMap.removeValue(forKey: old) else { return }
        identityMap[new] = id // a stale entry under the new name is overwritten — the live session wins
        persistIdentities()
    }

    /// Last-known display name for a terminal UUID (reverse bootstrap lookup) — used to label board
    /// assignees whose terminal is gone.
    func displayName(forIdentity id: String) -> String? {
        identityMap.first { $0.value == id }?.key
    }

    /// A human-readable label for a board agent id ("tfa:<uuid>"), degrading gracefully:
    /// live terminal title → last-known name (+ 终端已关闭) → legacy ext: → raw id.
    func assigneeLabel(_ agentID: String) -> String {
        if agentID.hasPrefix("tfa:") {
            let key = String(agentID.dropFirst(4))
            if let conn = connections.first(where: { $0.stableID == key }) { return conn.title }
            if let name = displayName(forIdentity: key) { return "\(name)（终端已关闭）" }
            return "\(String(key.prefix(8)))（终端已关闭）"
        }
        if agentID.hasPrefix("ext:") { return "\(String(agentID.dropFirst(4)))（外部 agent，已失联）" }
        return agentID
    }

    /// ONE-TIME migration of name-keyed data (pre-@tfa_id) to UUID keys: env store, group members,
    /// and board assignees. Idempotent (guarded by a defaults flag; non-UUID keys simply disappear
    /// after conversion).
    private func migrateLegacyKeysIfNeeded() {
        let flag = "identityMigration.v1.done"
        guard !UserDefaults.standard.bool(forKey: flag) else { return }
        func isUUID(_ s: String) -> Bool { UUID(uuidString: s) != nil }
        for (key, env) in sessionEnvironments where !isUUID(key) {
            sessionEnvironments[identity(for: key)] = env
            sessionEnvironments[key] = nil
        }
        persistEnvironments()
        for i in groups.indices {
            groups[i].memberKeys = Set(groups[i].memberKeys.map { isUUID($0) ? $0 : identity(for: $0) })
        }
        UserDefaults.standard.set(true, forKey: flag)
    }

    /// After a terminal connects: reconcile its identity with the `@tfa_id` stored in the tmux
    /// session env. tmux WINS when it has a valid id (it survives TFA reinstalls and out-of-band
    /// renames); otherwise we stamp ours in. Cheap, runs once per connect.
    private func reconcileIdentity(_ conn: ConnectionSession) async {
        guard conn.state.connected else { return }
        if let tmuxID = await conn.controller.sessionVariable("@tfa_id"),
           UUID(uuidString: tmuxID) != nil {
            if tmuxID.lowercased() != conn.stableID {
                identityMap[conn.groupKey] = tmuxID.lowercased()
                persistIdentities()
                conn.stableID = tmuxID.lowercased()
            }
        } else {
            conn.controller.setSessionVariable("@tfa_id", conn.stableID)
        }
    }

    // MARK: - Session groups (rebuild.md #6)

    /// A named folder of terminals. Membership is stored by a launch-stable key (session name, plus
    /// host for ssh) so it survives relaunch and reattach. Deleting a group only RELEASES its
    /// members back to "Ungrouped" — it never kills a session.
    struct TerminalGroup: Identifiable, Codable, Hashable {
        var id = UUID()
        var name: String
        /// Which host this group belongs to (`HostTarget.persistKey`). Groups are per-server, so
        /// switching the active host shows that host's groups.
        var hostKey: String = HostTarget.local.persistKey
        var memberKeys: Set<String> = []

        init(id: UUID = UUID(), name: String, hostKey: String, memberKeys: Set<String> = []) {
            self.id = id; self.name = name; self.hostKey = hostKey; self.memberKeys = memberKeys
        }
        // Tolerant decode so groups saved before host-binding still load (default to the local host).
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
            name = try c.decode(String.self, forKey: .name)
            hostKey = try c.decodeIfPresent(String.self, forKey: .hostKey) ?? HostTarget.local.persistKey
            memberKeys = try c.decodeIfPresent(Set<String>.self, forKey: .memberKeys) ?? []
        }
    }

    private static let groupsKey = "terminalGroups"

    var groups: [TerminalGroup] = [] {
        didSet { persistGroups() }
    }

    private func loadGroups() {
        guard let data = UserDefaults.standard.data(forKey: Self.groupsKey),
              let decoded = try? JSONDecoder().decode([TerminalGroup].self, from: data) else { return }
        groups = decoded
    }
    private func persistGroups() {
        if let data = try? JSONEncoder().encode(groups) {
            UserDefaults.standard.set(data, forKey: Self.groupsKey)
        }
    }

    /// Groups belonging to the currently-active host (the only ones the sidebar shows).
    var currentGroups: [TerminalGroup] {
        groups.filter { $0.hostKey == currentHost.persistKey }
    }

    func newGroup(name: String) {
        let n = name.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty else { return }
        groups.append(TerminalGroup(name: n, hostKey: currentHost.persistKey)) // bound to the active host
    }
    func renameGroup(_ id: UUID, to name: String) {
        let n = name.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty, let i = groups.firstIndex(where: { $0.id == id }) else { return }
        groups[i].name = n
    }
    /// Delete a group, releasing its terminals back to Ungrouped (sessions are NOT killed).
    func deleteGroup(_ id: UUID) {
        groups.removeAll { $0.id == id }
    }
    /// Reorder folders: move group `id` to sit just before `targetID` among the CURRENT host's groups
    /// (or to the end when `targetID` is nil). Only the active host's slots are reordered — other
    /// hosts' groups keep their positions in the backing array. Persisted via `groups`' didSet.
    func moveGroup(_ id: UUID, before targetID: UUID?) {
        guard id != targetID else { return }
        var order = currentGroups.map(\.id)
        guard let from = order.firstIndex(of: id) else { return }
        order.remove(at: from)
        if let t = targetID, let to = order.firstIndex(of: t) { order.insert(id, at: to) }
        else { order.append(id) } // dropped past the last folder → move to the end
        let hostKey = currentHost.persistKey
        let byID = Dictionary(uniqueKeysWithValues: groups.map { ($0.id, $0) })
        var next = order.compactMap { byID[$0] }.makeIterator()
        groups = groups.map { $0.hostKey == hostKey ? (next.next() ?? $0) : $0 }
    }
    /// Move a terminal into a group (a terminal belongs to at most one group). Membership is keyed
    /// by the permanent @tfa_id, so renames never strand it.
    func assign(_ conn: ConnectionSession, toGroup id: UUID) {
        let key = conn.stableID
        for i in groups.indices { groups[i].memberKeys.remove(key) }
        if let i = groups.firstIndex(where: { $0.id == id }) { groups[i].memberKeys.insert(key) }
    }
    func removeFromGroups(_ conn: ConnectionSession) {
        let key = conn.stableID
        for i in groups.indices { groups[i].memberKeys.remove(key) }
    }
    func group(for conn: ConnectionSession) -> TerminalGroup? {
        groups.first { $0.memberKeys.contains(conn.stableID) }
    }
    /// Live terminals in a group, in sidebar order.
    func terminals(in group: TerminalGroup) -> [ConnectionSession] {
        connections.filter { group.memberKeys.contains($0.stableID) }
    }
    /// Terminals not in any group.
    var ungroupedTerminals: [ConnectionSession] {
        let grouped = Set(groups.flatMap { $0.memberKeys })
        return connections.filter { !grouped.contains($0.stableID) }
    }

    // Host-scoped variants: the sidebar shows only the CURRENT host's terminals.
    func visibleTerminals(in group: TerminalGroup) -> [ConnectionSession] {
        terminals(in: group).filter { matchesCurrentHost($0) }
    }
    var visibleUngroupedTerminals: [ConnectionSession] {
        ungroupedTerminals.filter { matchesCurrentHost($0) && !$0.isEnded }
    }
    /// Ungrouped ended records — listed in their own「已断开」section below the live terminals.
    /// (Grouped ones stay inside their folder.)
    var visibleEndedUngroupedTerminals: [ConnectionSession] {
        ungroupedTerminals.filter { matchesCurrentHost($0) && $0.isEnded }
    }

    // MARK: - Per-session environment variables (方案 A: tmux set-environment)

    private static let envStoreKey = "sessionEnvironments.v1"
    /// Per-session env vars keyed by launch-stable groupKey (sessionName, or sessionName@host).
    /// Persisted; injected on (re)connect via `set-environment`.
    private(set) var sessionEnvironments: [String: [String: String]] = [:]

    private func loadEnvironments() {
        guard let data = UserDefaults.standard.data(forKey: Self.envStoreKey),
              let decoded = try? JSONDecoder().decode([String: [String: String]].self, from: data) else { return }
        sessionEnvironments = decoded
    }
    private func persistEnvironments() {
        if let data = try? JSONEncoder().encode(sessionEnvironments) {
            UserDefaults.standard.set(data, forKey: Self.envStoreKey)
        }
    }

    /// The groupKey a (not-yet-opened) connection will have — for looking up its saved environment.
    private func envLookupKey(_ c: TmuxConnection) -> String {
        switch c.endpoint {
        case .local: return c.sessionName
        case .ssh(let h, _): return "\(c.sessionName)@\(h)"
        }
    }

    /// The saved environment for a terminal (for the editor's initial values).
    func environment(for conn: ConnectionSession) -> [String: String] {
        sessionEnvironments[conn.stableID] ?? [:]
    }

    /// Persist a terminal's per-session environment and apply it live to the running session. Note:
    /// already-running shells keep their old environment until a new window opens (or the shell is
    /// respawned); new windows pick it up immediately.
    func setEnvironment(_ env: [String: String], for conn: ConnectionSession) {
        let key = conn.stableID
        if env.isEmpty { sessionEnvironments.removeValue(forKey: key) } else { sessionEnvironments[key] = env }
        persistEnvironments()
        conn.controller.applySessionEnvironment(env)
    }

    /// Copy a session's saved environment to the system clipboard as `KEY=VALUE` lines (sorted),
    /// so it can be pasted into another session — or anywhere (a `.env` file, the shell, etc.).
    func copyEnvironment(_ conn: ConnectionSession) {
        let env = sessionEnvironments[conn.stableID] ?? [:]
        let text = env.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "\n")
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    /// Merge `KEY=VALUE` lines from the system clipboard into a session's env (same-named keys are
    /// overwritten, others kept), persist, and apply. Returns how many vars were merged (0 if the
    /// clipboard had nothing parseable). The new env takes effect in new shells / after restart.
    @discardableResult
    func pasteEnvironment(into conn: ConnectionSession) -> Int {
        guard let text = NSPasteboard.general.string(forType: .string) else { return 0 }
        let parsed = Self.parseEnvText(text)
        guard !parsed.isEmpty else { return 0 }
        var env = sessionEnvironments[conn.stableID] ?? [:]
        for (k, v) in parsed { env[k] = v }
        setEnvironment(env, for: conn) // persists + applies
        return parsed.count
    }

    /// Parse clipboard text into an env dict, accepting BOTH formats:
    /// - JSON: `{"env": {"K": "V", …}}` (Claude Code settings.json shape) or a flat `{"K": "V", …}`
    ///   object. Number/bool values are stringified; nested objects are ignored.
    /// - Plain `KEY=VALUE` lines (`.env` style) as a fallback for non-JSON text.
    /// Pure → testable.
    static func parseEnvText(_ text: String) -> [String: String] {
        // Try JSON first: a pasted settings.json (or its "env" block) imports in one go.
        if let data = text.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let dict = (obj["env"] as? [String: Any]) ?? obj
            var out: [String: String] = [:]
            for (key, value) in dict {
                let valid = !key.isEmpty && (key.first!.isLetter || key.first! == "_")
                    && key.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
                guard valid else { continue }
                switch value {
                case let s as String: out[key] = s
                case let n as NSNumber:
                    // JSON bools arrive as CFBoolean-backed NSNumbers; plain 0/1 must stay numeric
                    // (`as Bool` would wrongly match them), so distinguish by the CF type.
                    out[key] = CFGetTypeID(n) == CFBooleanGetTypeID() ? (n.boolValue ? "true" : "false")
                                                                     : n.stringValue
                default: continue // nested objects/arrays are not env values
                }
            }
            if !out.isEmpty { return out }
        }
        return parseEnvLines(text)
    }

    /// Parse `KEY=VALUE` lines (one per line) into an env dict. Tolerates `export ` prefixes, blank
    /// lines, `#` comments, surrounding single/double quotes, and `=` in the value. Pure → testable.
    static func parseEnvLines(_ text: String) -> [String: String] {
        var out: [String: String] = [:]
        for raw in text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("export ") { line = String(line.dropFirst("export ".count)).trimmingCharacters(in: .whitespaces) }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
            var val = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if val.count >= 2,
               (val.hasPrefix("\"") && val.hasSuffix("\"")) || (val.hasPrefix("'") && val.hasSuffix("'")) {
                val = String(val.dropFirst().dropLast())
            }
            // Valid POSIX-ish env name: starts with a letter/underscore, then letters/digits/underscores.
            let valid = !key.isEmpty && (key.first!.isLetter || key.first! == "_")
                && key.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
            if valid { out[key] = val }
        }
        return out
    }

    // MARK: - Font size

    func incFont() { setFont(fontSize + 1) }
    func decFont() { setFont(fontSize - 1) }
    func resetFont() { setFont(Self.defaultFontSize) }

    /// Bumped on every applied font-size keystroke so the UI can flash a brief "13 pt" HUD — even at
    /// the 9–28 clamp boundary (so ⌘+ held at the max still gives "you're at 28" feedback).
    private(set) var fontPulse = 0

    /// Clamp, persist, and broadcast the new font size to every live pane. Each pane re-pins its
    /// engine to tmux's paneSize and re-syncs the cursor (see the cursor-fix invariant).
    private func setFont(_ n: Double) {
        let c = min(max(n, Self.minFontSize), Self.maxFontSize)
        fontPulse &+= 1 // flash the HUD on every press, including a no-op at the clamp boundary
        guard c != fontSize else { return }
        fontSize = c
        for conn in connections { conn.applyFont(size: c) }
    }

    /// Cleanly tear down every live connection on app quit.
    /// Detach only — never kill sessions here, so they can be resumed on next launch.
    func shutdown() {
        schedulerTask?.cancel(); schedulerTask = nil
        superagent.stopLoop()
        snapshotMetadataNow() // freshen the roster (cwd/command) so a clean quit restores accurately
        tunnelRunner.stopAll() // terminate ssh -R children so they don't orphan
        cloudflaredRunner.stopAll() // …and cloudflared children likewise
        webWorkbench.shutdown() // stop built-in Web Workbench server + its dedicated tunnel
        for conn in connections { conn.disconnect() }
        connections.removeAll()
    }
}

/// 清单设置子页的段（设计评审 2026-11-08，2A）：一次只显示一组。
enum WorklistSettingsSegment: String, CaseIterable, Identifiable {
    case router = "主管", org = "组织", workflow = "工作流", roles = "角色", rules = "规则", schedules = "定时", other = "其它", records = "记录"
    var id: String { rawValue }
}
