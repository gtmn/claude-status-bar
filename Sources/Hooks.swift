import Foundation

// Node-free hooks (this fork). Claude Code's hooks call this app's own binary instead of
// `node update.js` / `lifecycle.js`, and the settings.json wiring that `install.js` /
// `uninstall.js` did runs here too:
//
//   ClaudeStatusBar --hook <prompt|pre|post|notify|permreq|stop|start|end>   (hook JSON on stdin)
//   ClaudeStatusBar --install | --uninstall
//
// main.swift dispatches these before any Cocoa setup, so a hook never shows a menu bar item.
// Why: no Node.js needed (the app silently showed nothing without it), a native process starts in
// a few ms on every tool call, and no Node path is saved into settings.json to break on upgrades.
//
// Based on upstream PR #20 (jonathanleiva15: Hooks.swift, the defensive installer), brought up to
// the current state.d format, plus the lessons of PR #48 (pedrol2b: never save a version-specific
// path, POSIX-quote paths, recognise old and new hook lines). The Claude Code plugin install
// (hooks/hooks.json) still runs the .js scripts; both write the same state files.

enum SB {
    // $HOME first, like Node's os.homedir() and Claude Code itself (and so tests can point it elsewhere).
    static let home: String = {
        if let h = ProcessInfo.processInfo.environment["HOME"], !h.isEmpty { return h }
        return NSHomeDirectory()
    }()
    static let dir = (home as NSString).appendingPathComponent(".claude/statusbar")
    static let stateDir = (dir as NSString).appendingPathComponent("state.d")
    // Written by the app's Quit item; keeps the hooks' self-relaunch from undoing an explicit Quit.
    static let quitMarker = (dir as NSString).appendingPathComponent("quit-intent")
    // Written by the app at launch: the hooks check it instead of `pgrep -x ClaudeStatusBar`,
    // which would also match the hook processes themselves (they run this same binary).
    static let appPIDFile = (dir as NSString).appendingPathComponent("app.pid")
    static let settingsPath = (home as NSString).appendingPathComponent(".claude/settings.json")
    static let execName = "ClaudeStatusBar"

    static func safeID(_ s: String?) -> String {
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_.-")
        let cleaned = String((s ?? "").filter { allowed.contains($0) }.prefix(64))
        return cleaned.isEmpty ? "unknown" : cleaned
    }

    static func stateFile(_ id: String) -> String {
        (stateDir as NSString).appendingPathComponent("\(id).json")
    }

    // When a file last changed (unix seconds), nil without one. Plain stat: FileManager's
    // attributesOfItem also reads every extended attribute, too slow for something done this often.
    static func mtime(_ path: String) -> Double? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9
    }

    // Temp file + rename in the same folder, so the polling app never reads a half-written file.
    @discardableResult
    static func atomicWrite(_ data: Data, to path: String) -> Bool {
        let tmp = path + ".\(getpid()).tmp"
        guard FileManager.default.createFile(atPath: tmp, contents: data) else { return false }
        if rename(tmp, path) != 0 {
            try? FileManager.default.removeItem(atPath: tmp)
            return false
        }
        return true
    }

    static func readJSON(_ path: String) -> [String: Any] {
        guard let d = FileManager.default.contents(atPath: path),
              let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return [:] }
        return o
    }

    // Process name and parent of `pid`, from the kernel (no `ps` spawn).
    static func procInfo(_ pid: pid_t) -> (ppid: pid_t, name: String)? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let name = withUnsafeBytes(of: info.kp_proc.p_comm) { raw in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        return (info.kp_eproc.e_ppid, name)
    }

    // Is the menu bar app (not a hook process) running? The app records its pid at launch.
    static func appRunning() -> Bool {
        guard let s = try? String(contentsOfFile: appPIDFile, encoding: .utf8),
              let pid = pid_t(s.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0,
              pid != getpid(), kill(pid, 0) == 0 || errno == EPERM,
              let info = procInfo(pid) else { return false }
        return info.name == execName
    }

    // The app bundle this binary lives in: …/Claude Status Bar.app/Contents/MacOS/ClaudeStatusBar.
    static func appBundlePath(forExecutable exe: String) -> String {
        var p = exe as NSString
        for _ in 0..<3 { p = p.deletingLastPathComponent as NSString }
        return p as String
    }

    // A Homebrew Cellar path names the version (…/Cellar/<name>/<version>/…) and is deleted on the next
    // upgrade (PR #48's bug, for Node): use the stable …/opt/<name>/… link instead when it exists.
    static func stablePath(_ path: String) -> String {
        let parts = path.components(separatedBy: "/")
        guard let i = parts.firstIndex(of: "Cellar"), i + 2 < parts.count else { return path }
        let prefix = parts[..<i].joined(separator: "/")
        let rest = parts[(i + 3)...].joined(separator: "/")
        let opt = "\(prefix)/opt/\(parts[i + 1])/\(rest)"
        return FileManager.default.fileExists(atPath: opt) ? opt : path
    }

    static var executablePath: String {
        stablePath(Bundle.main.executablePath ?? CommandLine.arguments[0])
    }
}

// MARK: - Hooks (state + lifecycle events)

enum HookRunner {
    // Same labels as update.js.
    static let toolLabels: [String: String] = [
        "Bash": "Running command", "Edit": "Editing", "Write": "Writing", "MultiEdit": "Editing",
        "NotebookEdit": "Editing", "Read": "Reading", "Grep": "Searching", "Glob": "Searching",
        "WebFetch": "Browsing web", "WebSearch": "Searching web", "Task": "Delegating",
        "TodoWrite": "Planning",
    ]

    static func run(event: String) -> Never {
        // A hook must never hang a Claude session: give up if stdin doesn't close.
        let watchdog = Thread { sleep(2); exit(0) }
        watchdog.stackSize = 64 * 1024
        watchdog.start()

        let data = FileHandle.standardInput.readDataToEndOfFile()
        let payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        try? FileManager.default.createDirectory(atPath: SB.stateDir, withIntermediateDirectories: true)
        debugLog(event: event, payload: payload)

        switch event {
        case "start": start(payload)
        case "end": try? FileManager.default.removeItem(atPath: SB.stateFile(SB.safeID(payload["session_id"] as? String)))
        default: update(event: event, payload: payload)
        }
        exit(0)
    }

    // The session's `claude` process, which the app polls with kill(pid, 0) for liveness. Hooks are run
    // through a shell; the installed hook lines `exec` this binary so the parent is claude itself, but
    // a hand-written line may not, so step over a shell parent.
    static func sessionPID() -> Int32 {
        let parent = getppid()
        if let info = SB.procInfo(parent), ["sh", "bash", "zsh", "dash"].contains(info.name), info.ppid > 1 {
            return info.ppid
        }
        return parent
    }

    static var env: [String: String] { ProcessInfo.processInfo.environment }
    static var now: Int { Int(Date().timeIntervalSince1970) }

    // SessionStart (lifecycle.js start).
    static func start(_ p: [String: Any]) {
        let id = SB.safeID(p["session_id"] as? String)
        let cwd = p["cwd"] as? String ?? ""
        // A new session voids a prior explicit Quit.
        try? FileManager.default.removeItem(atPath: SB.quitMarker)
        // App not running: leftover session files are stale (e.g. a crash), so start the count clean.
        if !SB.appRunning(), let files = try? FileManager.default.contentsOfDirectory(atPath: SB.stateDir) {
            for f in files { try? FileManager.default.removeItem(atPath: (SB.stateDir as NSString).appendingPathComponent(f)) }
        }
        // started:false: a merely opened conversation counts for launch and liveness but stays out of
        // the dropdown until it has real activity.
        write(id, [
            "state": "idle", "label": "", "tool": "", "project": cwd.isEmpty ? "" : (cwd as NSString).lastPathComponent,
            "cwd": cwd, "sessionId": id, "transcript": "", "entrypoint": env["CLAUDE_CODE_ENTRYPOINT"] ?? "",
            "term_program": env["TERM_PROGRAM"] ?? "", "pid": sessionPID(), "started": false, "startedAt": 0, "ts": now,
        ])
        launchApp()
    }

    // Every other event (update.js).
    static func update(event: String, payload p: [String: Any]) {
        let id = SB.safeID(p["session_id"] as? String)
        let prev = SB.readJSON(SB.stateFile(id))
        let ts = now
        var startedAt = (prev["startedAt"] as? NSNumber)?.intValue ?? 0
        let state: String, label: String

        switch event {
        case "prompt":
            state = "thinking"; label = "Thinking…"; startedAt = ts
        case "pre":
            state = "tool"; label = toolLabels[p["tool_name"] as? String ?? ""] ?? "Using tool"
            if startedAt == 0 { startedAt = ts }
        case "post":
            state = "thinking"; label = "Thinking…"
            if startedAt == 0 { startedAt = ts }
        case "notify":
            // Only a permission prompt drives the icon (CLI path; the desktop app uses permreq).
            // Other notifications, such as the idle "waiting for your input", leave it resting.
            let m = (p["message"] as? String ?? "").lowercased()
            let isPerm = p["notification_type"] as? String == "permission_prompt"
                || m.contains("permission") || m.contains("approve") || m.contains("allow")
            guard isPerm else { return }
            state = "permission"; label = "Awaiting permission"; startedAt = 0
        case "permreq":
            state = "permission"; label = "Awaiting permission"; startedAt = 0
        case "stop":
            state = "done"; label = "Done"; startedAt = 0
        default:
            return
        }

        let cwd = p["cwd"] as? String ?? prev["cwd"] as? String ?? ""
        let project = (p["cwd"] as? String).map { ($0 as NSString).lastPathComponent } ?? prev["project"] as? String ?? ""
        write(id, [
            "state": state, "label": label, "tool": p["tool_name"] as? String ?? "", "project": project, "cwd": cwd,
            "sessionId": p["session_id"] as? String ?? "",
            "transcript": p["transcript_path"] as? String ?? prev["transcript"] as? String ?? "",
            "entrypoint": env["CLAUDE_CODE_ENTRYPOINT"] ?? prev["entrypoint"] as? String ?? "",
            "term_program": env["TERM_PROGRAM"] ?? prev["term_program"] as? String ?? "",
            // Any event here is real activity, so the session shows in the dropdown.
            "pid": sessionPID(), "started": true, "startedAt": startedAt, "ts": ts,
        ])

        // Self-heal: live state but no app (installed mid-session, or the app crashed): relaunch it,
        // unless the app was quit on purpose.
        if !FileManager.default.fileExists(atPath: SB.quitMarker), !SB.appRunning() { launchApp() }
    }

    static func write(_ id: String, _ obj: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.withoutEscapingSlashes]) else { return }
        SB.atomicWrite(data, to: SB.stateFile(id))
    }

    // Opens the bundle this binary belongs to (not whichever copy LaunchServices picks for the bundle id).
    static func launchApp() {
        if env["CLAUDE_STATUSBAR_NO_LAUNCH"] == "1" { return } // tests
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-g", SB.appBundlePath(forExecutable: SB.executablePath)]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
        p.waitUntilExit()
    }

    // Off by default; CLAUDE_STATUSBAR_DEBUG=1 logs every hook call to ~/.claude/statusbar/hooks.log.
    static func debugLog(event: String, payload p: [String: Any]) {
        guard env["CLAUDE_STATUSBAR_DEBUG"] == "1" else { return }
        let msg = String((p["message"] as? String ?? "").prefix(160))
        let line = "\(ISO8601DateFormatter().string(from: Date())) [\(event)] tool=\(p["tool_name"] as? String ?? "-") "
            + "mode=\(p["permission_mode"] as? String ?? "-") msg=\(msg) keys=\(p.keys.sorted().joined(separator: ","))\n"
        let log = (SB.dir as NSString).appendingPathComponent("hooks.log")
        if let h = FileHandle(forWritingAtPath: log) {
            h.seekToEndOfFile(); h.write(Data(line.utf8)); h.closeFile()
        } else {
            FileManager.default.createFile(atPath: log, contents: Data(line.utf8))
        }
    }
}

// MARK: - Installer (settings.json)

enum HookInstaller {
    // (event, needs matcher "*", hook argument)
    static let events: [(String, Bool, String)] = [
        ("UserPromptSubmit", false, "prompt"),
        ("PreToolUse", true, "pre"),
        ("PostToolUse", true, "post"),
        ("Notification", false, "notify"),
        ("PermissionRequest", true, "permreq"),
        ("Stop", false, "stop"),
        ("SessionStart", false, "start"),
        ("SessionEnd", false, "end"),
    ]

    static func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    // `exec`, so the binary's parent is the claude process (the app's liveness check); the -x test keeps
    // a Mac without the app quiet when settings.json is shared between Macs.
    static func command(_ arg: String, exe: String = SB.executablePath) -> String {
        let q = shellQuote(exe)
        return "if [ -x \(q) ]; then exec \(q) --hook \(arg); fi"
    }

    // Ours: this binary (any copy, quoted or not) or the Node scripts in ~/.claude/statusbar (old installs).
    static func isOurs(_ cmd: String) -> Bool {
        cmd.contains("/Contents/MacOS/\(SB.execName)") || cmd.contains("/.claude/statusbar/")
    }

    enum Result { case installed, unchanged, removed, failed(String) }

    static func install() -> Result {
        guard var settings = loadSettings() else { return .failed("settings.json is not valid JSON; left it untouched") }
        let hooks = settings["hooks"] as? [String: Any] ?? [:]
        if isInstalled(hooks) { return .unchanged }
        var out = hooks
        for (evt, matched, arg) in events {
            var arr = stripOurs(hooks[evt] as? [[String: Any]] ?? [])
            var entry: [String: Any] = ["hooks": [["type": "command", "command": command(arg)]]]
            if matched { entry["matcher"] = "*" }
            arr.append(entry)
            out[evt] = arr
        }
        settings["hooks"] = out
        guard save(settings) else { return .failed("could not write \(SB.settingsPath)") }
        removeNodeScripts()
        return .installed
    }

    static func uninstall() -> Result {
        guard FileManager.default.fileExists(atPath: SB.settingsPath) else { return .unchanged }
        guard var settings = loadSettings() else { return .failed("settings.json is not valid JSON; left it untouched") }
        let hooks = settings["hooks"] as? [String: Any] ?? [:]
        var out = hooks
        for (evt, value) in hooks {
            guard let arr = value as? [[String: Any]] else { continue }
            let cleaned = stripOurs(arr)
            if cleaned.isEmpty { out.removeValue(forKey: evt) } else { out[evt] = cleaned }
        }
        if (out as NSDictionary).isEqual(to: hooks) { removeNodeScripts(); return .unchanged }
        if out.isEmpty { settings.removeValue(forKey: "hooks") } else { settings["hooks"] = out }
        guard save(settings) else { return .failed("could not write \(SB.settingsPath)") }
        removeNodeScripts()
        return .removed
    }

    // Already wired up, e.g. by hand in a dotfiles copy of settings.json: each event has our exact
    // command once and no other line of ours. Then nothing is written, so the file keeps its key order.
    static func isInstalled(_ hooks: [String: Any]) -> Bool {
        events.allSatisfy { evt, _, arg in
            let cmds = (hooks[evt] as? [[String: Any]] ?? [])
                .flatMap { $0["hooks"] as? [[String: Any]] ?? [] }
                .compactMap { $0["command"] as? String }
                .filter(isOurs)
            return cmds == [command(arg)]
        }
    }

    static func stripOurs(_ arr: [[String: Any]]) -> [[String: Any]] {
        arr.compactMap { entry in
            let inner = (entry["hooks"] as? [[String: Any]] ?? []).filter { !isOurs($0["command"] as? String ?? "") }
            if inner.isEmpty { return nil }
            var e = entry
            e["hooks"] = inner
            return e
        }
    }

    // nil only when the file exists but isn't valid JSON: never overwrite someone's config then.
    static func loadSettings() -> [String: Any]? {
        guard let d = FileManager.default.contents(atPath: SB.settingsPath), !d.isEmpty else { return [:] }
        return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
    }

    // Writes through a symlink (settings.json is often linked from a dotfiles repo; replacing it with a
    // plain file would cut that link), after a one-time backup of the contents.
    static func save(_ settings: [String: Any]) -> Bool {
        let target = URL(fileURLWithPath: SB.settingsPath).resolvingSymlinksInPath().path
        let fm = FileManager.default
        try? fm.createDirectory(atPath: (target as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let bak = SB.settingsPath + ".bak-statusbar"
        if let old = fm.contents(atPath: target), !fm.fileExists(atPath: bak) {
            fm.createFile(atPath: bak, contents: old)
        }
        guard var data = try? JSONSerialization.data(withJSONObject: settings,
                                                     options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else { return false }
        data.append(0x0A)
        return SB.atomicWrite(data, to: target)
    }

    // The Node-era copies in ~/.claude/statusbar; state.d and the markers stay.
    static func removeNodeScripts() {
        for s in ["update.js", "lifecycle.js", "watcher.sh"] {
            try? FileManager.default.removeItem(atPath: (SB.dir as NSString).appendingPathComponent(s))
        }
    }

    // `--install` / `--uninstall` from a terminal.
    static func runCLI(_ flag: String) -> Never {
        let r = flag == "--install" ? install() : uninstall()
        switch r {
        case .installed: print("Installed the status bar hooks into \(SB.settingsPath)")
        case .unchanged: print(flag == "--install" ? "Hooks already installed in \(SB.settingsPath); nothing changed"
                                                   : "No status bar hooks in \(SB.settingsPath); nothing changed")
        case .removed: print("Removed the status bar hooks from \(SB.settingsPath)")
        case .failed(let why): FileHandle.standardError.write(Data("ClaudeStatusBar: \(why)\n".utf8)); exit(1)
        }
        exit(0)
    }
}
