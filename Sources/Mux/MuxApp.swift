import AppKit
import SwiftUI
import UserNotifications

@main
struct MuxApp: App {
    @State private var appModel = AppModel()
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        // A single-instance `Window`, not a `WindowGroup`: every terminal is ONE SwiftTerm NSView, which
        // can live in only one window. A second main window (⌘N, or macOS restoring two) would steal the
        // views, leaving the other window's terminals blank and swallowing keystrokes.
        Window("TFA", id: "main") { mainContent }
            .defaultSize(width: 1260, height: 820)
            .commands {
            CommandGroup(replacing: .newItem) {
                Button("新建任务…") {
                    if !(NSApp.mainWindow?.isVisible ?? false) {
                        delegate.showMainWindow()
                    }
                    appModel.requestNewTaskFromAnywhere()
                }
                .keyboardShortcut("n", modifiers: .command)
            }
            // Replace the default File ▸ Close (⌘W):
            // 1. If the in-place peek terminal drawer is open, close it first without leaving the worklist;
            // 2. If viewing a full-screen terminal, detach that terminal;
            // 3. Disabled on pure「我的工作」or other tool pages so ⌘W never closes the workbench by mistake.
            CommandGroup(replacing: .saveItem) {
                let isPeeking = appModel.peekingSessionName != nil
                let canDetachFullScreenTerminal = !isOnNonTerminalPane && appModel.selectedConnection != nil
                Button(isPeeking ? "收起终端抽屉" : "关闭终端") {
                    if appModel.peekingSessionName != nil {
                        appModel.closePeekTerminal()
                    } else if !isOnNonTerminalPane, let c = appModel.selectedConnection {
                        appModel.detachTerminal(c)
                    }
                }
                .keyboardShortcut("w", modifiers: .command)
                .disabled(!isPeeking && !canDetachFullScreenTerminal)
            }
            // App/menu-level shortcuts: AppKit resolves these before the focused SwiftTerm view,
            // so ⌘-shortcuts are not swallowed by the shell.
            CommandMenu("工作台") {
                Button("新建任务…") {
                    appModel.requestNewTaskFromAnywhere()
                }
                .keyboardShortcut("t", modifiers: .command)

                let focusedTaskID = (appModel.worklistSelected && !appModel.worklistShowsSettings) ? appModel.worklistTaskID : nil
                Button(focusedTaskID.map { "向主管发话（关联 A-\($0)）" } ?? "向主管发话") {
                    appModel.focusSupervisorInput()
                }
                .keyboardShortcut("l", modifiers: .command)

                Button("全局快速跳转…") {
                    appModel.isShowingQuickSwitch = true
                }
                .keyboardShortcut("k", modifiers: .command)

                Divider()

                Button("需要你") {
                    appModel.selectWorklistFocus(.inbox)
                }
                .keyboardShortcut("1", modifiers: .command)

                Button("全部工作") {
                    appModel.selectWorklistFocus(.active)
                }
                .keyboardShortcut("2", modifiers: .command)

                Button("已完成归档") {
                    appModel.selectWorklistFocus(.done)
                }
                .keyboardShortcut("3", modifiers: .command)

                Button("知识库") {
                    appModel.openKnowledgeBase()
                }
                .keyboardShortcut("4", modifiers: .command)

                Button("主管对话") {
                    appModel.openRouter()
                }
                .keyboardShortcut("5", modifiers: .command)

                Button("显示 / 隐藏侧栏") {
                    appModel.toggleSidebar()
                }
                .keyboardShortcut("\\", modifiers: .command)

                // 先跳需要你的任务卡，再跳终端（注意事项 F-15）。
                Button("下一个需要你的") { appModel.selectNextUnseen() }
                    .keyboardShortcut("]", modifiers: .command)
                    .disabled(appModel.connections.isEmpty && appModel.superagent.tasksNeedingYou.isEmpty)
                Button("下一个等待回复的") { appModel.selectNextAttention() }
                    .keyboardShortcut("]", modifiers: [.command, .shift])
                    .disabled(appModel.attentionCount == 0)

                let inWorklistSearchable = appModel.worklistSelected
                    && !appModel.worklistShowsSettings
                    && appModel.worklistTaskID == nil
                    && appModel.worklistTab != .router
                Button(inWorklistSearchable
                       ? (appModel.worklistTab == .knowledge ? "搜索知识库" : "搜索清单")
                       : "搜索全部终端") {
                    if inWorklistSearchable {
                        appModel.worklistSearchTogglePulse += 1
                    } else {
                        appModel.isShowingSearch = true
                    }
                }
                .keyboardShortcut("f", modifiers: .command)

                Divider()

                Button("新建后台终端…") { appModel.newTerminal() }
                    .keyboardShortcut("t", modifiers: [.command, .shift])

                Button("下一个终端") { appModel.selectNext() }
                    .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
                Button("上一个终端") { appModel.selectPrev() }
                    .keyboardShortcut(.leftArrow, modifiers: [.command, .option])

                Button("查看终端历史…") { appModel.showHistoryViewer() }
                    .keyboardShortcut("h", modifiers: [.command, .shift])
                    .disabled((appModel.isEmbeddedRouterVisible ? appModel.routerConnection : appModel.selectedConnection) == nil)

                Button("放大字号") { appModel.incFont() }
                    .keyboardShortcut("+", modifiers: .command)
                Button("缩小字号") { appModel.decFont() }
                    .keyboardShortcut("-", modifiers: .command)
                Button("重置字号") { appModel.resetFont() }
                    .keyboardShortcut("0", modifiers: .command)
            }
        }

        // File-manager windows, opened from a session's right-click menu via `openWindow(value:)`.
        // Each distinct root path gets its own window (same path re-focuses the existing one).
        WindowGroup("文件管理器", for: URL.self) { $url in
            if let url { FileExplorerView(root: url) }
        }

        // Standard macOS Settings window (⌘,). Shares the app model so toggles/font apply live.
        Settings {
            SettingsView()
                .environment(appModel)
        }
    }

    private var isOnNonTerminalPane: Bool {
        appModel.worklistSelected
            || appModel.superagentSelected
            || appModel.axisSelected
            || appModel.labSelected
            || appModel.skillsSelected
            || appModel.claudeMdSelected
            || appModel.tunnelsSelected
            || appModel.groupNoteSelected
    }

    private var mainContent: some View {
        RootView()
            .environment(appModel)
            .frame(minWidth: 900, minHeight: 560)
            .onAppear {
                InputComposerNotificationBridge.shared.ensureInstalled()
                delegate.appModel = appModel
                NSApplication.shared.setActivationPolicy(.regular)
                appModel.applyAppearance()
                NSApplication.shared.activate(ignoringOtherApps: true)
                NotificationManager.requestAuthorization()
                appModel.start()
                DispatchQueue.main.async { delegate.adoptMainWindow() } // 关窗驻留菜单栏(决议 #3)
            }
            .onOpenURL { url in
                handleOpenURL(url)
            }
    }

    /// 处理 `tfa://join?...`（或 `tfa://org-join?...`）一键唤起接入组织。
    private func handleOpenURL(_ url: URL) {
        guard url.scheme?.lowercased() == "tfa" else { return }
        let host = url.host?.lowercased() ?? ""
        guard host == "join" || host == "org-join" else { return }
        delegate.showMainWindow()
        if appModel.superagent.engine == nil {
            appModel.startSuperagent()
        }
        let raw = url.absoluteString
        Task { @MainActor in
            let err = await appModel.superagent.org.register(phrase: raw)
            if let err {
                appModel.lastError = "接入组织失败：\(err)"
                appModel.openWorklistSettings(.org)
            } else {
                appModel.lastError = nil
                appModel.openWorklist()
            }
        }
    }
}

extension AppModel {
    /// 全局唤起「新建任务」弹窗，兼容从非「我的工作」视图跨页挂载时的脉冲投递。
    func requestNewTaskFromAnywhere() {
        let wasMounted = worklistSelected && !worklistShowsSettings
        triggerNewTask()
        if !wasMounted, worklistAvailable {
            DispatchQueue.main.async { [weak self] in
                self?.newTaskPulse &+= 1
            }
        }
    }

    /// 切回「我的工作 · 清单」并聚焦顶部主管发话输入框（若当前正在查看任务卡，自动挂接该任务并返回清单）。
    func focusSupervisorInput() {
        InputComposerNotificationBridge.shared.ensureInstalled()
        guard worklistAvailable else {
            openSuperagent()
            return
        }
        let attachedTaskID: Int64? = (worklistSelected && !worklistShowsSettings) ? worklistTaskID : nil
        peekingSessionName = nil
        if attachedTaskID != nil {
            worklistTaskID = nil
        }
        if !worklistSelected || worklistShowsSettings || worklistTaskID != nil {
            openWorklist()
        }
        if worklistTab != .tasks {
            worklistTab = .tasks
        }
        syncEmbeddedRouterViewing()
        if let tid = attachedTaskID {
            NotificationCenter.default.post(
                name: InputComposerNotificationBridge.attachTaskNotification,
                object: nil,
                userInfo: ["taskID": tid]
            )
        }
        routerInputFocusPulse &+= 1
        DispatchQueue.main.async { [weak self] in
            self?.routerInputFocusPulse &+= 1
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, UNUserNotificationCenterDelegate, NSMenuDelegate {
    var appModel: AppModel?
    private var signalSources: [DispatchSourceSignal] = []
    private var statusItem: NSStatusItem?
    private weak var mainWindow: NSWindow?

    // MARK: - 关窗驻留菜单栏(决议 #3)
    // tmux 里的 agent 7×24 跑,调度器(派发队列/attention)住在本进程 — 关掉窗口不能等于关掉
    // 调度。关闭主窗口时不销毁它:窗口隐藏、Dock 图标收起(accessory)、菜单栏留一个图标,
    // 心跳照跳;点图标(或 Dock 重开)恢复窗口。⌘Q 仍然是真正的退出(回收全部 tmux 子进程)。

    /// Find and adopt the main TFA window once it exists (called after the first frame).
    func adoptMainWindow() {
        guard mainWindow == nil else { return }
        guard let window = NSApp.windows.first(where: { $0.title == "TFA" && $0.canBecomeMain }) ?? NSApp.mainWindow
        else { return }
        mainWindow = window
        window.delegate = self
        if statusItem == nil { installStatusItem() }
        // Retain native macOS full-screen capability via the green traffic-light button without
        // forcing an isolated full-screen Space on launch.
        window.collectionBehavior.insert(.fullScreenPrimary)
        let autosaveName = "TFAMainWindow"
        let restored = window.setFrameUsingName(autosaveName)
        if !restored || window.frame.width < 900 || window.frame.height < 560 {
            var defaultSize = NSSize(width: 1260, height: 820)
            if let visible = (window.screen ?? NSScreen.main)?.visibleFrame {
                defaultSize.width = max(900, min(defaultSize.width, visible.width))
                defaultSize.height = max(560, min(defaultSize.height, visible.height))
            }
            window.setContentSize(defaultSize)
            window.center()
        }
        _ = window.setFrameAutosaveName(autosaveName)
    }

    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let icon = NSImage(systemSymbolName: "checklist", accessibilityDescription: "TFA 工作台")
        icon?.isTemplate = true
        item.button?.image = icon
        let menu = NSMenu()
        menu.delegate = self
        rebuildStatusMenu(menu)
        item.menu = menu
        statusItem = item
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        rebuildStatusMenu(menu)
    }

    private func rebuildStatusMenu(_ menu: NSMenu) {
        menu.removeAllItems()

        let needCount = MainActor.assumeIsolated { appModel?.superagent.tasksNeedingYou.count ?? 0 }
        if needCount > 0 {
            let inboxItem = NSMenuItem(
                title: "需要你处理：\(needCount) 件",
                action: #selector(statusOpenInbox),
                keyEquivalent: ""
            )
            inboxItem.target = self
            menu.addItem(inboxItem)
        } else {
            let openItem = NSMenuItem(
                title: "打开我的工作",
                action: #selector(statusOpenWorklist),
                keyEquivalent: ""
            )
            openItem.target = self
            menu.addItem(openItem)
        }

        let newTaskItem = NSMenuItem(
            title: "新建任务…",
            action: #selector(statusCreateNewTask),
            keyEquivalent: ""
        )
        newTaskItem.target = self
        menu.addItem(newTaskItem)

        let speakItem = NSMenuItem(
            title: "向主管发话…",
            action: #selector(statusSpeakToSupervisor),
            keyEquivalent: ""
        )
        speakItem.target = self
        menu.addItem(speakItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: "退出 TFA",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        quitItem.keyEquivalentModifierMask = [.command]
        menu.addItem(quitItem)
    }

    @objc private func statusOpenInbox() {
        showMainWindow()
        MainActor.assumeIsolated {
            appModel?.selectWorklistFocus(.inbox)
        }
    }

    @objc private func statusOpenWorklist() {
        showMainWindow()
        MainActor.assumeIsolated {
            appModel?.openWorklist()
        }
    }

    @objc private func statusCreateNewTask() {
        showMainWindow()
        MainActor.assumeIsolated {
            appModel?.requestNewTaskFromAnywhere()
        }
    }

    @objc private func statusSpeakToSupervisor() {
        showMainWindow()
        MainActor.assumeIsolated {
            appModel?.focusSupervisorInput()
        }
    }

    /// Closing the main window hides it instead — the app drops to a menu-bar accessory and the
    /// scheduler (activity, attention, session snapshots) keeps running. Other windows (file
    /// manager, settings) close normally.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender === mainWindow else { return true }
        sender.orderOut(nil)
        // Only vanish from the Dock when no other regular window is left visible.
        if !NSApp.windows.contains(where: { $0 !== sender && $0.isVisible && $0.canBecomeMain }) {
            NSApp.setActivationPolicy(.accessory)
        }
        return false
    }

    @objc func showMainWindow() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        if let mainWindow {
            mainWindow.makeKeyAndOrderFront(nil)
        } else {
            EnvironmentValues().openWindow(id: "main")
        }
    }

    /// Clicking the Dock icon (when still regular) with the window hidden brings it back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showMainWindow() }
        return true
    }

    /// 点系统通知：带任务号的（任务 × 阶段的「需要你」）打开那张任务卡，而不是终端（注意事项 G-04）；
    /// 其余只把窗口带回来，和没有 delegate 时一样。
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let task = NotificationManager.task(in: response)
        DispatchQueue.main.async {
            self.showMainWindow()
            if let task { MainActor.assumeIsolated { self.appModel?.openWorklist(task: task) } }
            completionHandler()
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated { NotificationManager.install(delegate: self) }
        // Ensure the single-instance "main" window always materializes on launch even if macOS saved
        // scene state when the window was hidden (`orderOut`) or suppressed alongside `WindowGroup(for:)`.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.mainWindow == nil,
                  !NSApp.windows.contains(where: { $0.title == "TFA" && $0.canBecomeMain }) else { return }
            EnvironmentValues().openWindow(id: "main")
        }
        // A raw SIGTERM (`pkill TFA`, a crash-reporter kill) or SIGINT does NOT run
        // applicationWillTerminate — so our spawned `tmux -CC` children (each a setsid session
        // leader holding a pty) would orphan to launchd and accumulate across restarts until the
        // system pty limit is hit and no terminal can open. Trap those signals and run the same
        // clean shutdown (which SIGTERMs every child) before exiting. SIGKILL is uncatchable —
        // the Lab's PTY monitor cleans up any that still slip through.
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN) // ignore default disposition; the dispatch source handles it instead
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { [weak self] in
                MainActor.assumeIsolated { self?.appModel?.shutdown() }
                exit(0)
            }
            src.resume()
            signalSources.append(src)
        }
    }

    /// Graceful quit (⌘Q / menu): take a FULL session snapshot (scrollback included) before exiting,
    /// so "save on quit" really saves the conversation, not just metadata. Bounded so quit never hangs;
    /// SIGTERM/`pkill` skip this (they exit immediately, relying on the hourly/baseline snapshot).
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        for url in Array(EditorSafety.drafts.keys) {
            if !EditorSafety.mayLeave(url) { return .terminateCancel }
        }
        guard let appModel else { return .terminateNow }
        Task { @MainActor in
            await appModel.snapshotSessionsOnQuit()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { appModel?.shutdown() }
    }
}
