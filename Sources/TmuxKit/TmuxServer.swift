import Foundation

/// One-shot, non-`-CC` queries against a local tmux server.
///
/// Used at launch to DISCOVER existing sessions so the app can resume them. These run a short
/// `tmux` subprocess and exit; they never hold a control-mode connection open.
public enum TmuxServer {
    private static let subprocessQueue = DispatchQueue(
        label: "com.tfa.tmuxkit.subprocess",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private final class SubprocessBox<T>: @unchecked Sendable {
        var value: T!
    }

    /// Execute a short-lived subprocess strictly off the main thread.
    ///
    /// Calling `-[NSConcreteTask waitUntilExit]` on `Thread.isMainThread` pumps `CFRunLoopGetMain()`
    /// (`_CFRunLoopRunSpecificWithOptions`), which re-enters macOS `UpdateCycle`
    /// (`UC::DriverCore::continueProcessing()`) and crashes (`EXC_BAD_ACCESS`) when triggered during
    /// AppKit/SwiftUI layout or display-cycle callbacks. Dispatching `.async` onto a worker pthread
    /// and waiting on a Mach `DispatchSemaphore` avoids spinning `CFRunLoopGetMain()` altogether.
    public static func runSubprocess(
        executable: String,
        arguments: [String],
        environment: [String: String]? = utf8Environment(),
        currentDirectory: String? = nil,
        captureStderr: Bool = false
    ) -> (status: Int32, stdout: Data, stderr: Data)? {
        let work: @Sendable () -> (status: Int32, stdout: Data, stderr: Data)? = {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            if let environment {
                process.environment = environment
            }
            if let currentDirectory {
                process.currentDirectoryURL = URL(fileURLWithPath: currentDirectory)
            }
            process.standardInput = FileHandle.nullDevice

            let stdout = Pipe()
            let stderr = Pipe()
            process.standardOutput = stdout
            process.standardError = captureStderr ? stderr : FileHandle.nullDevice

            do {
                try process.run()
            } catch {
                return nil
            }

            if captureStderr {
                let errGroup = DispatchGroup()
                errGroup.enter()
                let errBox = SubprocessBox<Data>()
                errBox.value = Data()
                let errHandle = stderr.fileHandleForReading
                subprocessQueue.async {
                    errBox.value = errHandle.readDataToEndOfFile()
                    errGroup.leave()
                }
                let outData = stdout.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                errGroup.wait()
                return (process.terminationStatus, outData, errBox.value)
            } else {
                let outData = stdout.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                return (process.terminationStatus, outData, Data())
            }
        }

        if Thread.isMainThread {
            let box = SubprocessBox<(status: Int32, stdout: Data, stderr: Data)?>()
            let sem = DispatchSemaphore(value: 0)
            subprocessQueue.async {
                box.value = work()
                sem.signal()
            }
            sem.wait()
            return box.value
        }
        return work()
    }

    /// Environment for spawned tmux processes with a UTF-8 ctype forced on.
    ///
    /// GUI apps launched from Finder/`open` inherit a minimal, often C/POSIX-locale environment.
    /// Under a C locale tmux mangles multibyte (e.g. CJK) text — `#{session_name}` for a session
    /// named `tfa主程` comes back as `tfa____`, so discovery then tries to attach a name that
    /// matches nothing. Forcing `LC_CTYPE=UTF-8` (dropping a C-valued `LC_ALL` that would otherwise
    /// override it) makes tmux and the shells it spawns handle UTF-8 regardless of how we launched.
    public static func utf8Environment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        if let all = env["LC_ALL"], all == "C" || all == "POSIX" || all.isEmpty {
            env.removeValue(forKey: "LC_ALL")
        }
        env["LC_CTYPE"] = "UTF-8"
        return env
    }

    /// List existing local tmux session names on the given socket (default socket when nil).
    ///
    /// Returns `[]` if tmux is missing, no server is running, or the command fails — an empty
    /// result always means "nothing to resume", never an error to surface.
    /// Per-session last OUTPUT-activity time (epoch seconds), as `[sessionName: epoch]`, taken from
    /// `#{window_activity}` (max across a session's windows). Unlike `session_activity`,
    /// `window_activity` updates on pane output even for DETACHED sessions — so this reflects "is
    /// this session producing output" for EVERY session, not just the ones TFA has attached.
    /// Best-effort: returns `[:]` on any failure.
    public static func localWindowActivity(tmuxPath: String? = nil, socketName: String? = nil) -> [String: Int] {
        guard let tmux = tmuxPath ?? TmuxLocator.find() else { return [:] }
        var args: [String] = []
        if let socket = socketName { args += ["-L", socket] }
        args += ["-u", "list-windows", "-a", "-F", "#{session_name}\u{1f}#{window_activity}"] // US separator

        guard let res = runSubprocess(executable: tmux, arguments: args), res.status == 0 else { return [:] }
        let data = res.stdout

        var out: [String: Int] = [:]
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            let parts = line.split(separator: "\u{1f}", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, let t = Int(parts[1]) else { continue }
            let name = String(parts[0])
            out[name] = max(out[name] ?? 0, t)
        }
        return out
    }

    /// The latest non-empty visible line of a session's active pane (`capture-pane -p`), cleaned of
    /// control chars and clamped. Works for ANY session (no attach needed). nil on failure / blank.
    public static func lastOutputLine(session: String, tmuxPath: String? = nil, socketName: String? = nil) -> String? {
        lastOutputLines(session: session, max: 1, tmuxPath: tmuxPath, socketName: socketName).last
    }

    /// The last `max` non-empty visible lines of a session's active pane (`capture-pane -p`), cleaned
    /// of control chars and clamped per line, oldest→newest. Works for ANY session (no attach needed).
    /// Returns `[]` on failure / blank. Used by the office mini-terminal to show what a session is
    /// currently printing.
    public static func lastOutputLines(session: String, max: Int = 3, tmuxPath: String? = nil, socketName: String? = nil) -> [String] {
        guard let tmux = tmuxPath ?? TmuxLocator.find() else { return [] }
        var args: [String] = []
        if let socket = socketName { args += ["-L", socket] }
        args += ["-u", "capture-pane", "-p", "-t", session]

        guard let res = runSubprocess(executable: tmux, arguments: args), res.status == 0 else { return [] }
        let data = res.stdout

        var picked: [String] = []
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false).reversed() {
            let cleaned = String(line.unicodeScalars.filter { $0.value >= 0x20 }).trimmingCharacters(in: .whitespaces)
            if cleaned.isEmpty { continue }
            picked.append(cleaned.count > 60 ? String(cleaned.prefix(60)) + "…" : cleaned)
            if picked.count >= max { break }
        }
        return picked.reversed() // oldest → newest
    }

    /// The latest non-empty visible line of EACH session's active pane, in ONE tmux invocation
    /// (`capture-pane` chained with `;`, a marker printed before each), cleaned and clamped like
    /// `lastOutputLine`. Sessions with no visible text are absent. The activity poller calls this
    /// every tick — one fork instead of one per busy session.
    public static func lastOutputLines(sessions: [String], tmuxPath: String? = nil, socketName: String? = nil) -> [String: String] {
        guard !sessions.isEmpty, let tmux = tmuxPath ?? TmuxLocator.find() else { return [:] }
        let marker = "\u{1}TFA-CAP\u{1}"
        var args: [String] = []
        if let socket = socketName { args += ["-L", socket] }
        args += ["-u"]
        for (i, name) in sessions.enumerated() {
            if i > 0 { args.append(";") }
            args += ["display-message", "-p", marker + "\(i)", ";", "capture-pane", "-p", "-t", name]
        }

        guard let res = runSubprocess(executable: tmux, arguments: args) else { return [:] }
        let data = res.stdout

        // Walk the output; each marker line starts the next session's capture. (A session that
        // vanished mid-tick ends the chain early — the rest simply show up next tick.)
        var result: [String: String] = [:]
        var current: Int?
        var last: String?
        func flush() { if let i = current, let l = last { result[sessions[i]] = l } }
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix(marker), let i = Int(line.dropFirst(marker.count)), sessions.indices.contains(i) {
                flush(); current = i; last = nil
                continue
            }
            let cleaned = String(line.unicodeScalars.filter { $0.value >= 0x20 }).trimmingCharacters(in: .whitespaces)
            if !cleaned.isEmpty { last = cleaned.count > 60 ? String(cleaned.prefix(60)) + "…" : cleaned }
        }
        flush()
        return result
    }

    public static func listLocalSessions(tmuxPath: String? = nil,
                                         socketName: String? = nil) -> [String] {
        guard let tmux = tmuxPath ?? TmuxLocator.find() else { return [] }

        var args: [String] = []
        if let socket = socketName { args += ["-L", socket] }
        // `-u` forces UTF-8 so multibyte session names aren't mangled under a C-locale launch.
        args += ["-u", "list-sessions", "-F", "#{session_name}"]

        guard let res = runSubprocess(executable: tmux, arguments: args), res.status == 0 else { return [] }
        return parseSessionNames(res.stdout)
    }

    /// List existing tmux session names on a REMOTE host over ssh, as a ONE-SHOT (NOT `-CC`) query.
    ///
    /// Used when the user switches the active host so the app can discover and load that host's
    /// sessions. It runs `ssh <ControlMaster opts> <args> <host> tmux list-sessions …`, sharing the
    /// EXACT ControlMaster options every interactive terminal uses — so if a connection to the host
    /// is already up, this reuses its authenticated master and never re-prompts. When no master is up
    /// yet, a supplied `password` is fed via SSH_ASKPASS (same mechanism as `TmuxConnection`).
    ///
    /// Returns `[]` on ANY failure (ssh refused, auth failed, no tmux server, timeout) — discovery is
    /// best-effort and must never throw to the UI. `ConnectTimeout=8` guards against hanging.
    public static func listRemoteSessions(host: String,
                                          args: [String] = [],
                                          password: String? = nil) async -> [String] {
        // Hop off the main actor: Process spawning + blocking pipe reads must not block the UI.
        await Task.detached(priority: .utility) { () -> [String] in
            var argv: [String] = []
            // Same ControlMaster options as interactive terminals → reuse the authenticated master.
            argv += TmuxConnection.sshControlMasterArgs()
            // Bound the attempt so a dead/filtered host can't hang discovery. BatchMode is NOT used:
            // we need ssh to invoke SSH_ASKPASS to authenticate when the master isn't up.
            argv += ["-o", "ConnectTimeout=8"]
            // With an auto-supplied password, keep the host-key + prompt handling non-interactive so
            // the askpass-provided password is what answers (mirrors resolvedArgv()).
            if let pw = password, !pw.isEmpty {
                argv += ["-o", "StrictHostKeyChecking=accept-new", "-o", "NumberOfPasswordPrompts=1"]
            }
            argv += args
            // The remote command must be ONE pre-quoted token: ssh joins everything after the host
            // with spaces and hands it to the remote LOGIN shell, which re-parses it. An unquoted
            // `#{session_name}` would be read as a shell comment (a `#` starting a word), eating the
            // `-F` argument. Single-quoting the format keeps it intact through that re-parse. The
            // `env PATH=…` prefix makes `tmux` resolvable on macOS (Homebrew) remotes — see remotePATH.
            argv += ["--", host, "env PATH=\(TmuxConnection.remotePATH) tmux -u list-sessions -F '#{session_name}'"]

            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            process.arguments = argv
            var env = utf8Environment()
            if let askpass = TmuxConnection.askpassEnv(password: password) {
                for (k, v) in askpass { env[k] = v }
            }
            process.environment = env

            let stdout = Pipe()
            process.standardOutput = stdout
            process.standardError = Pipe() // swallow ssh/tmux diagnostics

            do {
                try process.run()
            } catch {
                return []
            }

            // Read BEFORE waitUntilExit to avoid a full-pipe-buffer deadlock.
            let data = stdout.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()

            guard process.terminationStatus == 0 else { return [] }
            return parseSessionNames(data)
        }.value
    }

    /// One session's active pane: where it is and what it runs.
    public struct PaneMetadata: Sendable, Equatable {
        public let session: String
        public let path: String
        public let command: String
    }

    /// Working directory + running command of EVERY local session's active pane, in one
    /// `list-panes -a` call — including sessions TFA never attached. Lets the app remember where each
    /// terminal lives before the server can lose it. Best-effort: `[]` on any failure.
    public static func localPaneMetadata(tmuxPath: String? = nil, socketName: String? = nil) -> [PaneMetadata] {
        guard let tmux = tmuxPath ?? TmuxLocator.find() else { return [] }
        var args: [String] = []
        if let socket = socketName { args += ["-L", socket] }
        // US-separated; path LAST so nothing it contains can shift the earlier fields.
        args += ["-u", "list-panes", "-a", "-F",
                 "#{window_active}#{pane_active}\u{1f}#{session_name}\u{1f}#{pane_current_command}\u{1f}#{pane_current_path}"]

        guard let res = runSubprocess(executable: tmux, arguments: args), res.status == 0 else { return [] }
        let data = res.stdout

        var out: [PaneMetadata] = []
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            let f = line.split(separator: "\u{1f}", maxSplits: 3, omittingEmptySubsequences: false)
            guard f.count == 4, f[0] == "11" else { continue } // the active pane of the active window
            out.append(PaneMetadata(session: String(f[1]), path: String(f[3]), command: String(f[2])))
        }
        return out
    }

    /// Split a `#{session_name}`-per-line tmux output blob into trimmed, non-empty names.
    private static func parseSessionNames(_ data: Data) -> [String] {
        String(decoding: data, as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: true) // names may contain spaces
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }
}
