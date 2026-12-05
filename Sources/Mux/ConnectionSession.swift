import Foundation
import Observation
import TmuxKit

/// Wraps ONE `TmuxController` plus its OWN pane registry, and keeps that terminal alive across
/// transient connection drops by transparently reconnecting (the whole point of tmux: detach-safe).
///
/// Pane ids (`%2`) are only unique per tmux server, so the registry MUST be per-connection;
/// it is never shared across connections.
@MainActor
@Observable
final class ConnectionSession: Identifiable {
    let id = UUID()

    /// The live controller. Swapped for a fresh one on reconnect, so it is a `var` (observed) —
    /// the rest of the app reads `state`/`primaryPane`/`title` through it and re-renders on swap.
    private(set) var controller: TmuxController

    /// The connection we were originally asked to open. Reconnects derive an attach-only variant
    /// of this (same endpoint/socket, current — possibly renamed — session name).
    private let baseConnection: TmuxConnection

    /// Per-connection terminal registry, keyed by pane id.
    @ObservationIgnored private var terminals: [TmuxPaneID: PaneTerminal] = [:]

    /// Non-nil if this connection failed to connect / has been given up on (e.g. tmux not found,
    /// ssh refused, session gone). Drives the failure banner + Retry button.
    var connectError: String?

    /// Set when the underlying connection closes for good (server died, session killed, gave up).
    var isClosed = false

    /// True while a reconnect loop is actively retrying after an unexpected drop. Drives the
    /// "Reconnecting…" UI.
    var isReconnecting = false
    /// 1-based attempt number currently being tried (for the "Reconnecting… (attempt N)" label).
    var reconnectAttempt = 0

    /// Bumped on every successful (re)connect so the terminal view is rebuilt and re-hydrated from
    /// the freshly-attached pane (pane ids survive on the server, but the engine must re-snapshot).
    private(set) var generation = 0

    /// LAZY ATTACH: true until this terminal is first asked to connect. A discovered session shows as
    /// a sidebar placeholder (status = Idle) and only spawns its `tmux -CC` when the user selects it —
    /// so launching / switching host with many sessions stays instant and cheap.
    private(set) var isDormant = true

    /// RECOVERABLE RECORD: this terminal's tmux session is gone (crashed server, killed, rebooted) but
    /// TFA kept the row — in its group, with its folder — so the user can find it and restore it.
    /// Unlike a plain dormant placeholder, selecting it does NOT recreate the session; only an
    /// explicit 恢复 does (AppModel.restoreEnded). Always dormant while set.
    var isEnded = false
    /// When the session was last known alive (the record's timestamp) — shown on the ended page.
    var endedAt: Date?
    /// The tail of its saved history, previewed on the ended page so the user recognises it.
    var endedPreview: String?
    /// The folder this terminal was last in, for rows with no live pane to ask (ended / restored).
    var savedPath: String?
    /// The pane's text as rendered locally, captured the moment the connection dropped for good — the
    /// tmux side is already gone then, so this is the only copy of what was on screen.
    @ObservationIgnored private(set) var finalScrollback: String?

    /// True when a NON-foreground terminal has produced output the user hasn't seen yet — drives the
    /// sidebar activity dot. Cleared when the terminal becomes the one being viewed.
    var hasUnseenOutput = false
    /// Set by AppModel for the currently-shown terminal: its output is "seen", so don't flag it.
    @ObservationIgnored private var isViewing = false

    /// True when a background terminal EXPLICITLY asked for the user's attention — an agent finished its
    /// turn and is waiting (terminal bell or an OSC 9/777/99 notification). Stronger than `hasUnseenOutput`
    /// (which is any output): this is "it stopped and wants you". Cleared when the terminal is viewed.
    var needsAttention = false
    /// The text of the last attention ping (OSC notification body), shown in the sidebar / notification.
    var attentionMessage: String?
    /// Invoked on the main actor when a background terminal first raises attention, with the message.
    @ObservationIgnored var onNeedsAttention: ((_ message: String?) -> Void)?
    /// True when the previous output chunk ended INSIDE an OSC sequence whose terminator (BEL / ST)
    /// hadn't arrived yet — so the next chunk swallows the remainder instead of mistaking that
    /// terminating BEL for a standalone bell.
    @ObservationIgnored private var attnPendingOSC = false
    /// Up to one trailing ESC carried over, so an `ESC ]` introducer split across two chunks still parses.
    @ObservationIgnored private var attnCarry: [UInt8] = []

    /// Output activity phase driving the sidebar effect: idle → streaming (output flowing) →
    /// justFinished (a burst just ended) → idle. A burst is "finished" after `outputIdleGap` seconds
    /// with no new %output, so a continuous stream (`tail -f`) never false-finishes.
    enum OutputPhase: Equatable { case idle, streaming, justFinished }
    private(set) var outputPhase: OutputPhase = .idle
    /// Invoked on the main actor when an output burst finishes, with whether the terminal was being
    /// VIEWED at the time (so AppModel can post a system notification only for background terminals).
    @ObservationIgnored var onOutputFinished: ((_ wasViewing: Bool) -> Void)?
    @ObservationIgnored private var outputIdleTask: Task<Void, Never>?
    @ObservationIgnored private var finishedResetTask: Task<Void, Never>?
    @ObservationIgnored private var lastOutputUptime: TimeInterval = 0
    @ObservationIgnored private(set) var outputIdleTaskSpawnCount = 0
    var hasActiveOutputIdleTask: Bool { outputIdleTask != nil }
    /// Seconds of no %output after which an output burst counts as finished.
    static let outputIdleGap: Double = 1.2
    /// When the current output burst began — burst-finished notifications require a minimum duration
    /// so a short prompt echo doesn't ping the user.
    @ObservationIgnored private var burstStartedAt: Date?
    /// The dsh-style "reported" bit: a background terminal posts at most ONE completion notification
    /// until the user views it again (cleared in `markViewed`), so a chatty agent that pauses between
    /// bursts can't spam Notification Center.
    @ObservationIgnored private(set) var notifiedSinceViewed = false
    /// A burst shorter than this never posts a system notification (still plays the sidebar effect).
    static let notifyMinBurstSeconds: Double = 5

    // MARK: Shell integration (OSC 133)

    /// The shell's integration-reported phase (`~/.tfa/shell-integration.sh`): precise at-prompt /
    /// running signal, replacing the activity heuristic when known. `.unknown` without integration.
    private(set) var shellPhase: ShellPhase = .unknown
    /// Exit code of the last finished foreground command (integration shells only).
    private(set) var lastCommandExit: Int?
    /// The command line reported by the private 7770 mark (zsh preexec) — pairs with the next D.
    @ObservationIgnored private var lastCommandText: String?
    /// Invoked when an integration shell finishes a foreground command — with its exit code (when
    /// parseable), duration, and whether the terminal was being viewed. AppModel notifies for long
    /// background commands.
    @ObservationIgnored var onCommandFinished: ((_ exit: Int?, _ seconds: Double, _ wasViewing: Bool) -> Void)?
    @ObservationIgnored private var shellScanner = ShellIntegrationScanner()

    /// Invoked on the main actor ONLY when the connection is finalized as gone (set by AppModel) —
    /// i.e. after reconnect was either impossible or exhausted. Drives sidebar removal + the toast.
    @ObservationIgnored var onClosed: (() -> Void)?
    /// Invoked on the main actor when tmux reports an external `%session-renamed` on this terminal.
    @ObservationIgnored var onSessionRenamed: ((_ oldGroupKey: String, _ newGroupKey: String) -> Void)?
    /// Timestamp of the most recent `%output` chunk from the primary pane (used for shell-ready detection).
    @ObservationIgnored private var lastOutputReceivedAt: Date?

    /// Interactive terminal for the ssh login phase (nil for local). Persists across reconnects.
    @ObservationIgnored private(set) var loginTerminal: LoginTerminal?

    /// True while waiting on the remote ssh login (password / host-key / 2FA) before tmux control mode.
    var isAuthenticating: Bool { controller.state.authenticating }

    /// True once the user asked us to go away (Close/Kill) — suppresses any reconnect.
    @ObservationIgnored private var intentionalClose = false
    /// True once we have connected at least once — distinguishes "first connect failed" (retry the
    /// create-or-attach as given) from "dropped after attaching" (reconnect attach-only).
    @ObservationIgnored private var hasEverConnected = false
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    /// A close is being evaluated (server queried off-main) — see `handleUnderlyingClose`.
    @ObservationIgnored private var closeDecisionPending = false

    /// Up to ~23s of backoff (0.5, 1, 2, 4, 8, 8s) before declaring the terminal gone.
    static let maxReconnectAttempts = 6

    var state: TmuxState { controller.state }
    var displayName: String { controller.connection.displayName }

    /// The single pane shown for this terminal (one session = one terminal).
    var primaryPane: TmuxPane? { controller.primaryPane }

    /// Friendly title for the sidebar: the session name, plus host for ssh terminals.
    var title: String {
        let name = controller.attachedSession?.name ?? controller.connection.sessionName
        switch controller.connection.endpoint {
        case .local: return name
        case .ssh(let host, _): return "\(name) @ \(host)"
        }
    }

    /// The current command running in the terminal's pane (for a subtitle).
    var subtitle: String { controller.primaryPane?.currentCommand ?? "" }

    /// The active pane's current working directory (nil until known) — shown in the header.
    var currentPath: String? {
        let p = controller.primaryPane?.currentPath ?? ""
        return p.isEmpty ? savedPath : p
    }

    /// The primary pane's shell pid (nil until known) — used to find this terminal's listening ports.
    var panePID: Int? {
        let pid = controller.primaryPane?.pid ?? 0
        return pid > 0 ? pid : nil
    }

    /// Re-read the pane's REAL working directory (and pid / command / title) from tmux now. tmux emits
    /// no event when a shell `cd`s, so the cached `currentPath` can lag — this forces a refresh so the
    /// header, sidebar git/port chips, and file manager all snap to where the terminal actually is.
    func syncCurrentFolder() {
        guard state.connected else { return }
        Task { @MainActor in try? await controller.refreshAll() }
    }

    /// Type a line into the active pane and SUBMIT it — used to dispatch a task into an agent's
    /// session. The Enter is sent SEPARATELY a beat later: agent TUIs (Claude Code / Codex) treat a
    /// single "text + CR" blob as a multiline paste (inserting a newline instead of submitting), so a
    /// distinct, slightly-delayed Enter keystroke is what reliably submits.
    func sendLine(_ s: String) {
        guard state.connected, let pane = controller.primaryPane?.id else { return }
        controller.sendKeys(to: pane, text: s)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 250_000_000)
            controller.sendEnter(to: pane)
        }
    }

    /// The ssh host for remote terminals (nil for local) — header context.
    var host: String? {
        if case .ssh(let h, _) = controller.connection.endpoint { return h }
        return nil
    }

    /// The active pane's most recent text (visible screen + a little history) — dispatch uses it to
    /// verify a sent line actually echoed in the terminal. Empty when not connected.
    func recentText(lines: Int = 40) async -> String {
        guard let pane = controller.primaryPane?.id else { return "" }
        return await controller.capturePaneText(pane, historyLines: lines)
    }

    /// Launch-stable key for persisting group membership across relaunch (session name, plus host
    /// for ssh). Used by `AppModel`'s session groups.
    var groupKey: String {
        let name = controller.connection.sessionName
        switch controller.connection.endpoint {
        case .local: return name
        case .ssh(let h, _): return "\(name)@\(h)"
        }
    }

    /// The terminal's PERMANENT identity (a UUID string) — assigned by AppModel's identity store and
    /// mirrored into the tmux session env as `@tfa_id`. All persisted state (env, groups, board
    /// assignments) is keyed by THIS, never by the name: renaming a session never moves data again.
    var stableID: String = ""

    // MARK: - Restore (session persistence across reboot / tmux restart)
    /// Saved scrollback to paint as a dimmed "history before the restart" preamble the first time a
    /// RESTORED terminal's pane hydrates. Consumed once (set to nil after the first pane is built).
    var restorePreamble: Data?
    /// A command to run once after a RESTORED terminal first connects — e.g. `claude --continue` to
    /// resume an AI agent's actual conversation (not just replay text). Sent once.
    var restoreCommand: String?
    @ObservationIgnored private var restoreCommandSent = false

    /// The pane's current grid size in cells (nil until known) — header context.
    var grid: (cols: Int, rows: Int)? {
        guard let p = controller.primaryPane, p.width > 0, p.height > 0 else { return nil }
        return (p.width, p.height)
    }

    init(connection: TmuxConnection) throws {
        self.baseConnection = connection
        self.controller = try TmuxController(connection: connection)
        if connection.isRemote {
            // The login terminal persists across reconnects; its input always targets the CURRENT
            // controller (swapped on reconnect), so re-auth after a drop works too.
            self.loginTerminal = LoginTerminal(onInput: { [weak self] data in
                self?.controller.sendLoginInput(data)
            })
        }
        wire(controller)
    }

    /// Wire output/removal/close callbacks for a (possibly freshly created) controller.
    private func wire(_ controller: TmuxController) {
        controller.onPaneOutput = { [weak self] paneID, data in
            // Already on the main actor (TmuxController is @MainActor).
            guard let self else { return }
            self.terminals[paneID]?.feed(data)
            // Flag background activity (idempotent — only mutate on a real change to avoid churn).
            if !self.isViewing, !self.hasUnseenOutput { self.hasUnseenOutput = true }
            self.scanForAttention(data) // bell / OSC 9·777·99 → "needs you" (background only)
            self.scanShellMarks(data)   // OSC 133 → precise at-prompt/running + command exit codes
            self.lastOutputReceivedAt = Date()
            self.noteOutputActivity()
        }
        controller.onPaneRemoved = { [weak self] paneID in
            self?.terminals.removeValue(forKey: paneID)
        }
        controller.onConnectionClosed = { [weak self] in
            self?.handleUnderlyingClose()
        }
        controller.onSessionRenamed = { [weak self] oldName, _ in
            guard let self else { return }
            let oldKey: String
            switch self.controller.connection.endpoint {
            case .local: oldKey = oldName
            case .ssh(let h, _): oldKey = "\(oldName)@\(h)"
            }
            self.onSessionRenamed?(oldKey, self.groupKey)
        }
        controller.onLoginData = { [weak self] data in
            self?.loginTerminal?.feed(data)
        }
    }

    // MARK: - Activity / viewing state

    /// Mark this terminal as the one on screen: its output is "seen" and the activity dot clears.
    func markViewed() {
        isViewing = true
        if hasUnseenOutput { hasUnseenOutput = false }
        if needsAttention { needsAttention = false; attentionMessage = nil } // looking at it = handled
        notifiedSinceViewed = false // viewing re-arms the (at most one) completion notification
    }

    /// Consume shell-integration marks from a raw output chunk (always on — unlike the attention
    /// scanner this must track phase even while viewed, since dispatch reads it). Finished commands
    /// are appended to the terminal's ProcessLog (its「过程记录」timeline).
    private func scanShellMarks(_ data: Data) {
        for event in shellScanner.scan(data) {
            switch event {
            case .prompt:
                shellPhase = .atPrompt
            case .commandStart:
                shellPhase = .running(since: Date())
                lastCommandText = nil // the 7770 text for THIS command follows immediately
            case .commandText(let text):
                lastCommandText = text
            case .commandEnd(let exit):
                lastCommandExit = exit
                if case .running(let since) = shellPhase {
                    let seconds = Date().timeIntervalSince(since)
                    ProcessLog.append(stableID, ProcessEvent(
                        at: Date(), kind: "command", text: lastCommandText, exit: exit, seconds: seconds))
                    onCommandFinished?(exit, seconds, isViewing)
                }
                // The A mark that follows settles the phase at the prompt.
            }
        }
    }

    /// Mark that a completion notification was posted — suppresses further ones until viewed.
    func noteNotified() { notifiedSinceViewed = true }

    /// Scan a chunk of raw pane output for an attention signal: a terminal BELL (0x07) or an
    /// OSC 9 / OSC 777 / OSC 99 notification (`ESC ] <code> ; … (BEL|ST)`). Agents (Claude Code, Codex,
    /// …) emit these when they finish a turn and want you. Only flags BACKGROUND terminals (if you're
    /// already viewing it, you can see it) and only RAISES the flag (cleared on view), so a chatty pane
    /// can't toggle it.
    ///
    /// Crucially, ANY `ESC ]` OSC is consumed up to its BEL/ST terminator — including window-title
    /// sequences (OSC 0/1/2), which shells/agents emit constantly and which are ALSO BEL-terminated.
    /// Without that, the title's terminating BEL would be miscounted as a bell and falsely raise
    /// attention. OSC `9;4` (ConEmu/Windows-Terminal PROGRESS) is likewise recognized and ignored.
    private func scanForAttention(_ data: Data) {
        guard !isViewing else { attnPendingOSC = false; attnCarry = []; return }
        if needsAttention { return } // already raised — nothing to do until it's viewed/cleared
        var bytes = attnCarry; attnCarry = []
        bytes.append(contentsOf: data)
        guard !bytes.isEmpty else { return }
        let n = bytes.count
        var i = 0
        var hit = false
        var message: String?

        // Continuation: previous chunk ended mid-OSC → swallow up to (and including) its terminator.
        if attnPendingOSC {
            while i < n {
                if bytes[i] == 0x07 { i += 1; attnPendingOSC = false; break }
                if bytes[i] == 0x1B, i + 1 < n, bytes[i + 1] == 0x5C { i += 2; attnPendingOSC = false; break }
                i += 1
            }
            if attnPendingOSC { return } // still no terminator — wait for more
        }

        while i < n {
            let b = bytes[i]
            if b == 0x1B {
                guard i + 1 < n else { attnCarry = [0x1B]; break }   // lone trailing ESC → carry it
                if bytes[i + 1] == 0x5D {                            // ESC ] → an OSC (any code)
                    var j = i + 2, code = 0, digits = 0
                    while j < n, bytes[j] >= 0x30, bytes[j] <= 0x39 { code = code * 10 + Int(bytes[j] - 0x30); j += 1; digits += 1 }
                    guard j < n, bytes[j] == 0x3B else { i += 1; continue } // not a `code;` OSC → skip ESC
                    // Read params up to BEL or ST (or end-of-buffer).
                    var k = j + 1
                    var params: [UInt8] = []
                    var terminated = false
                    while k < n {
                        if bytes[k] == 0x07 { terminated = true; break }
                        if bytes[k] == 0x1B, k + 1 < n, bytes[k + 1] == 0x5C { terminated = true; break }
                        if params.count < 256 { params.append(bytes[k]) }
                        k += 1
                    }
                    // Only the notification codes raise — and OSC 9;4 (progress) does not.
                    if (code == 9 || code == 99 || code == 777),
                       !(code == 9 && Self.isProgressOSC9(params)), digits > 0 {
                        hit = true
                        if let m = Self.attentionMessage(code: code, params: params) { message = m }
                    }
                    if terminated { i = (bytes[k] == 0x07) ? k + 1 : k + 2 }
                    else { attnPendingOSC = true; break } // swallow remainder next chunk
                    continue
                }
                i += 1; continue
            }
            if b == 0x07 { hit = true; i += 1; continue } // a real bell, NOT an OSC terminator
            i += 1
        }

        if hit {
            attnPendingOSC = false; attnCarry = []
            needsAttention = true
            attentionMessage = message
            ProcessLog.append(stableID, ProcessEvent(at: Date(), kind: "attention", text: message))
            onNeedsAttention?(message)
        }
    }

    /// OSC `9` is overloaded: `ESC ] 9 ; <text> BEL` is an iTerm2 notification, but
    /// `ESC ] 9 ; 4 ; <state> ; <pct> BEL` is a ConEmu/Windows-Terminal PROGRESS update. The progress
    /// form's first `;`-segment is exactly "4" — recognize it so a build/download progress bar in a
    /// background pane doesn't masquerade as "needs you".
    private static func isProgressOSC9(_ params: [UInt8]) -> Bool {
        let s = String(decoding: params, as: UTF8.self)
        return s.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) == "4"
    }

    /// Pull a human-readable message out of an OSC notification's parameters. OSC 777 is
    /// `notify;<title>;<body>`, OSC 9 is `<text>`, OSC 99 is `<metadata>;<text>` — in all cases the
    /// last non-empty `;`-segment is the human part. nil when there's nothing meaningful.
    private static func attentionMessage(code: Int, params: [UInt8]) -> String? {
        let s = String(decoding: params, as: UTF8.self)
        let segs = s.split(separator: ";", omittingEmptySubsequences: false).map(String.init)
        let text = segs.last(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })?
            .trimmingCharacters(in: .whitespaces)
        guard let text, !text.isEmpty, text.lowercased() != "notify" else { return nil }
        return text.count > 120 ? String(text.prefix(120)) + "…" : text
    }

    /// This terminal is no longer on screen — future output flags activity.
    func resignViewing() { isViewing = false }

    /// Raise the "needs you" signal from OUTSIDE the output scanner (e.g. a board task entering
    /// ask/blocked), so the sidebar amber + ⌘⇧] + system notification all treat it identically.
    /// No-op if already raised or currently viewed.
    func raiseAttention(message: String?) {
        guard !isViewing, !needsAttention else { return }
        needsAttention = true
        attentionMessage = message
        ProcessLog.append(stableID, ProcessEvent(at: Date(), kind: "attention", text: message))
        onNeedsAttention?(message)
    }

    /// Called for every %output batch: enter the streaming phase and arm a single coalesced idle timer
    /// per burst (O(1) Task allocation regardless of chunk frequency). When `outputIdleGap` elapses
    /// since `lastOutputUptime` with no new output, the burst is finished → effect + notification hook.
    func noteOutputActivity() {
        lastOutputUptime = ProcessInfo.processInfo.systemUptime
        if outputPhase != .streaming {
            outputPhase = .streaming
            burstStartedAt = Date()
        }
        if finishedResetTask != nil {
            finishedResetTask?.cancel()
            finishedResetTask = nil
        }
        guard outputIdleTask == nil else { return }
        outputIdleTaskSpawnCount &+= 1
        outputIdleTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let remaining = Self.outputIdleGap - (ProcessInfo.processInfo.systemUptime - self.lastOutputUptime)
                if remaining > 0.01 {
                    try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                } else {
                    break
                }
            }
            guard let self, !Task.isCancelled else { return }
            self.outputIdleTask = nil
            self.outputFinished()
        }
    }

    /// Seconds the just-finished (or current) burst has been running; 0 when none.
    var burstSeconds: Double { burstStartedAt.map { Date().timeIntervalSince($0) } ?? 0 }

    private func outputFinished() {
        guard outputPhase == .streaming, !intentionalClose else { return }
        outputPhase = .justFinished
        onOutputFinished?(isViewing)              // AppModel decides whether to post a system notification
        finishedResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000) // let the finish effect play, then settle
            guard let self, !Task.isCancelled else { return }
            self.finishedResetTask = nil
            if self.outputPhase == .justFinished { self.outputPhase = .idle }
        }
    }

    /// Flip out of the dormant (placeholder) state — synchronous, so the sidebar/header switch to a
    /// "connecting" state the instant the user selects the terminal, before the async `connect` runs.
    func beginConnecting() { isDormant = false }

    func connect() async {
        isDormant = false
        let freshCreate = !hasEverConnected && !baseConnection.attachOnly
        do {
            try await controller.connect()
            connectError = nil
            isClosed = false
            await applyEnvironment(freshCreate: freshCreate)
            hasEverConnected = true
            ProcessLog.append(stableID, ProcessEvent(at: Date(), kind: "connected"))
            // Restored AI session / setup command: wait until the fresh shell actually reaches its
            // prompt (via OSC 133 or output settle) instead of racing a fixed 600ms sleep.
            if freshCreate, let cmd = restoreCommand, !restoreCommandSent {
                restoreCommandSent = true
                Task { @MainActor in
                    await self.waitForShellReady()
                    guard self.state.connected, !self.intentionalClose else { return }
                    self.sendLine(cmd)
                }
            }
        } catch {
            connectError = Self.describe(error)
        }
    }

    /// Pure readiness predicate for dispatching `restoreCommand` into a newly spawned shell:
    /// 1. With TFA shell integration (OSC 133), `.atPrompt` is authoritative immediately.
    /// 2. Without OSC 133, wait until the shell has printed something (its prompt / startup banner)
    ///    AND output has stayed quiet for ≥ 350ms (with a 400ms minimum elapsed guard so a mid-rc
    ///    pause doesn't fire early). Silent slow `.zshrc` startups (`quietSeconds == nil`) keep
    ///    waiting until prompt output arrives or `maxWait` expires.
    /// 3. Bounded by `maxWait` so an integration-less shell with an empty `PS1` never hangs forever.
    nonisolated static func isShellReady(
        shellPhase: ShellPhase,
        elapsed: TimeInterval,
        quietSeconds: TimeInterval?,
        maxWait: TimeInterval = 4.0
    ) -> Bool {
        if case .atPrompt = shellPhase { return true }
        if elapsed >= maxWait { return true }
        if let quiet = quietSeconds, elapsed >= 0.40, quiet >= 0.35 {
            return true
        }
        return false
    }

    /// Wait until the fresh shell in the primary pane is ready to accept input, bounded by `maxWait`.
    private func waitForShellReady(maxWait: TimeInterval = 4.0) async {
        let start = Date()
        while state.connected && !intentionalClose && !Task.isCancelled {
            let now = Date()
            let elapsed = now.timeIntervalSince(start)
            let quiet = lastOutputReceivedAt.map { now.timeIntervalSince($0) }
            if Self.isShellReady(shellPhase: shellPhase, elapsed: elapsed, quietSeconds: quiet, maxWait: maxWait) {
                // Give readline/zle one brief beat after printing `133;A` / prompt bytes to arm raw input.
                try? await Task.sleep(nanoseconds: 50_000_000)
                return
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    /// Inject this connection's per-session environment after attach. On a fresh create (first
    /// connect of a non-attach-only session) also respawn the initial shell so it picks them up; on
    /// reconnect / launch-resume we never respawn — that would kill whatever the user is running.
    private func applyEnvironment(freshCreate: Bool) async {
        let env = baseConnection.environment
        guard !env.isEmpty else { return }
        controller.applySessionEnvironment(env)
        if freshCreate {
            await controller.respawnPrimaryPaneAndWait()
            // Discard any prompt/output state emitted by the pre-respawn shell before `respawn-pane -k`.
            shellPhase = .unknown
            shellScanner = ShellIntegrationScanner()
            lastOutputReceivedAt = nil
        }
    }

    // MARK: - Reconnection

    /// The underlying control connection dropped. Either the user asked for it (quiet teardown),
    /// or it's an unexpected drop → try to reconnect, and only give up (toast + sidebar removal)
    /// once the session is provably gone or retries are exhausted.
    private func handleUnderlyingClose() {
        if !intentionalClose { finalScrollback = localScrollbackText() } // before the panes are dropped
        terminals.removeAll() // every PaneTerminal referenced the now-dead controller

        if intentionalClose {
            isClosed = true
            isReconnecting = false
            return // AppModel already removed us on the user's action — no toast, no onClosed.
        }
        guard reconnectTask == nil, !closeDecisionPending else { return } // already handling it

        // Ask the tmux server OFF the main thread (a hung server must not freeze the UI), then
        // decide once: reconnect, or finalize (exactly once) when the session is provably gone.
        closeDecisionPending = true
        Task { @MainActor in
            let alive = await self.canAttemptReconnect()
            self.closeDecisionPending = false
            guard !self.intentionalClose, self.reconnectTask == nil, !self.isClosed else { return }
            if alive { self.startReconnectLoop() } else { self.finalizeClosed() }
        }
    }

    /// The primary pane's normal-screen text (scrollback + screen) from the LOCAL SwiftTerm buffer,
    /// trailing blank lines trimmed, newest `maxLines` kept. nil when there's no pane or no text.
    private func localScrollbackText(maxLines: Int = 3000) -> String? {
        guard let pane = controller.primaryPane?.id, let term = terminals[pane] else { return nil }
        term.flushPendingOutput()
        let data = term.view.getTerminal().getBufferAsData(kind: .normal)
        var lines = String(decoding: data, as: UTF8.self).components(separatedBy: "\n")
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
        return lines.isEmpty ? nil : lines.suffix(maxLines).joined(separator: "\n")
    }

    /// Reconnect is worth attempting only if the session might still be there. For local we can
    /// cheaply check the server; for ssh we can't, so we attempt (bounded) — ssh jitter is exactly
    /// the case reconnect exists for.
    private func canAttemptReconnect() async -> Bool {
        switch baseConnection.endpoint {
        case .local:
            let (path, socket, name) = (baseConnection.tmuxPath, baseConnection.socketName, currentSessionName)
            return await Task.detached(priority: .userInitiated) {
                TmuxServer.listLocalSessions(tmuxPath: path, socketName: socket).contains(name)
            }.value
        case .ssh:
            return true
        }
    }

    private func startReconnectLoop() {
        isReconnecting = true
        connectError = nil
        reconnectTask = Task { @MainActor in
            defer { self.reconnectTask = nil }
            var attempt = 0
            while attempt < Self.maxReconnectAttempts {
                if self.intentionalClose || Task.isCancelled { return }
                guard await self.canAttemptReconnect() else { break } // session disappeared mid-backoff
                self.reconnectAttempt = attempt + 1
                let delay = Self.backoffDelay(attempt: attempt)
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                if self.intentionalClose || Task.isCancelled { return }
                if await self.tryReconnectOnce() {
                    self.applyReconnectSuccess()
                    return
                }
                attempt += 1
            }
            self.finalizeClosed()
        }
    }

    /// One reconnect attempt: build a fresh controller attached to the (possibly renamed) session,
    /// wire it, and connect. Returns whether it succeeded.
    private func tryReconnectOnce() async -> Bool {
        do {
            let fresh = try TmuxController(connection: reconnectConnection())
            wire(fresh)
            controller = fresh
            try await fresh.connect()
            hasEverConnected = true
            return true
        } catch {
            connectError = Self.describe(error)
            return false
        }
    }

    /// Shared success-path bookkeeping after a (re)connect lands: clear the reconnecting/failure UI
    /// and bump `generation` so the terminal view rebuilds and re-hydrates from the freshly-attached
    /// pane. Used by BOTH the automatic backoff loop and the manual Retry button so they can't drift.
    private func applyReconnectSuccess() {
        isReconnecting = false
        reconnectAttempt = 0
        connectError = nil
        isClosed = false
        generation &+= 1
    }

    /// Finalize as gone: surface a reason and ask AppModel to remove + toast.
    private func finalizeClosed() {
        isReconnecting = false
        reconnectAttempt = 0
        isClosed = true
        if connectError == nil {
            connectError = "Disconnected — the tmux session ended or is unreachable."
        }
        ProcessLog.append(stableID, ProcessEvent(at: Date(), kind: "closed"))
        onClosed?()
    }

    /// An attach-only variant of the original connection, targeting the live session name. Before
    /// we have ever connected, reuse the original create-or-attach semantics (the session may not
    /// exist yet, so attach-session would fail).
    private func reconnectConnection() -> TmuxConnection {
        var c = baseConnection
        if hasEverConnected {
            c.attachOnly = true
            c.sessionName = currentSessionName
        }
        return c
    }

    /// The session's current (possibly renamed) name, falling back to the requested name.
    private var currentSessionName: String {
        controller.attachedSession?.name ?? baseConnection.sessionName
    }

    /// Backoff before the Nth (0-based) reconnect attempt: 0.5, 1, 2, 4, 8, then capped at 8s.
    static func backoffDelay(attempt: Int) -> Double {
        let capped = min(max(attempt, 0), 4)
        return min(0.5 * Double(1 << capped), 8.0)
    }

    /// User-initiated retry from the failure banner: reset and try once immediately (no backoff).
    func retry() {
        guard reconnectTask == nil else { return }
        intentionalClose = false
        isClosed = false
        connectError = nil
        terminals.removeAll()
        isReconnecting = true
        reconnectAttempt = 1
        reconnectTask = Task { @MainActor in
            defer { self.reconnectTask = nil }
            if await self.tryReconnectOnce() {
                self.applyReconnectSuccess()
            } else if self.connectError == nil {
                self.connectError = "Reconnect failed."
            }
            self.isReconnecting = false
            self.reconnectAttempt = 0
        }
    }

    // MARK: - Lifecycle (user-initiated)

    func disconnect() {
        intentionalClose = true
        reconnectTask?.cancel(); reconnectTask = nil
        outputIdleTask?.cancel(); outputIdleTask = nil
        finishedResetTask?.cancel(); finishedResetTask = nil
        outputPhase = .idle
        isReconnecting = false
        controller.disconnect()
        terminals.removeAll()
    }

    /// Kill this terminal's tmux session and tear down the connection.
    func close() {
        intentionalClose = true
        reconnectTask?.cancel(); reconnectTask = nil
        outputIdleTask?.cancel(); outputIdleTask = nil
        finishedResetTask?.cancel(); finishedResetTask = nil
        outputPhase = .idle
        isReconnecting = false
        controller.killAttachedSession()
        controller.disconnect()
        terminals.removeAll()
    }

    /// Respawn the primary pane's shell so it picks up updated session environment immediately.
    /// Destructive to whatever runs in that pane — invoked only on explicit user request (the env
    /// editor's "保存并重启 shell").
    func restartShell() { controller.respawnPrimaryPane() }

    // MARK: - Terminals

    /// Lazily create (and hydrate) the SwiftTerm-backed terminal for a pane. Identity is stable:
    /// repeated calls return the same `PaneTerminal`.
    /// When the user last typed into any of this terminal's panes (nil = not since launch).
    var lastUserInputAt: Date? { terminals.values.compactMap(\.lastUserInputAt).max() }

    func terminal(for paneID: TmuxPaneID) -> PaneTerminal {
        if let existing = terminals[paneID] {
            return existing
        }
        // A restored terminal paints its saved scrollback as a one-shot history preamble on the
        // first pane it builds (single-pane model), then clears it so reconnects don't re-show it.
        let preamble = restorePreamble
        restorePreamble = nil
        let term = PaneTerminal(paneID: paneID, controller: controller, historyPreamble: preamble)
        terminals[paneID] = term
        return term
    }

    /// Apply a new font size to every live pane in this connection's registry. Each `setFont`
    /// re-pins the engine to tmux's paneSize and re-syncs the cursor (preserves the invariant).
    func applyFont(size: Double) {
        for term in terminals.values { term.setFont(size: size) }
    }

    static func describe(_ error: Error) -> String {
        if let tmuxError = error as? TmuxError {
            switch tmuxError {
            case .tmuxNotFound:
                return "tmux executable not found. Install tmux (e.g. `brew install tmux`)."
            default:
                return String(describing: tmuxError)
            }
        }
        return error.localizedDescription
    }
}
