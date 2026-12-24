import Foundation
import CoreServices

// Transcript fallback (this fork): for Macs where Claude Code doesn't run your own hooks (an
// organisation policy such as `allowManagedHooksOnly`), the app reads the session transcripts
// Claude Code writes anyway (~/.claude/projects/<folder>/<session>.jsonl) and writes the same
// state.d files the hooks would. Everything downstream (icon, menu, timer, sound, liveness) is
// unchanged. Hooks win: a session whose state file came from a hook is never touched.
//
// What a transcript says: a prompt, each tool call (written before the tool runs), each result
// (after), and `end_turn`. A pending tool call is either running or waiting for a permission
// answer; the transcript can't tell. The session's `claude` process can: a Bash command runs in a
// child process started after the call, and a permission prompt has none. File tools finish at
// once, so one pending for seconds is waiting too. Tools that can run long without a child
// (web, MCP, subagents) stay "running": no dot rather than a wrong one.
//
// Only entry types, tool names, ids and timestamps are read; nothing is kept or sent.

// MARK: - Transcript summary (pure, tested via --transcript-state)

struct TranscriptSummary {
    var ended = false            // end_turn, an interruption, or the turn's stop summary
    var promptAt: Double = 0     // last real prompt
    var pending: [(id: String, name: String, at: Double)] = []
    var lastAt: Double = 0       // last turn entry (prompt, assistant, result)
    var cwd = ""
    var entrypoint = ""
    var sawTurn = false          // any prompt/assistant/result entry in the window
}

enum Transcript {
    static let isoFrac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f
    }()
    static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]; return f
    }()
    static func time(_ s: Any?) -> Double {
        guard let s = s as? String else { return 0 }
        return (isoFrac.date(from: s) ?? iso.date(from: s))?.timeIntervalSince1970 ?? 0
    }

    // Folds transcript lines (oldest first) into what the state needs.
    static func summarize(_ lines: [Substring]) -> TranscriptSummary {
        var s = TranscriptSummary()
        var pending: [String: (name: String, at: Double)] = [:]
        var order: [String] = []
        for line in lines {
            // Cheap pre-filter: skip the big bookkeeping lines without parsing them.
            guard line.contains("\"type\":\"user\"") || line.contains("\"type\":\"assistant\"")
                    || line.contains("\"type\":\"system\"") else { continue }
            guard let d = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  let type = d["type"] as? String else { continue }
            if d["isSidechain"] as? Bool == true { continue }
            let at = time(d["timestamp"])
            if let c = d["cwd"] as? String, !c.isEmpty { s.cwd = c }
            if let e = d["entrypoint"] as? String, !e.isEmpty { s.entrypoint = e }
            let msg = d["message"] as? [String: Any]

            switch type {
            case "user":
                if d["isMeta"] as? Bool == true { continue }
                let content = msg?["content"]
                var text = content as? String ?? ""
                var results: [String] = []
                for b in content as? [[String: Any]] ?? [] {
                    if b["type"] as? String == "tool_result", let id = b["tool_use_id"] as? String { results.append(id) }
                    if b["type"] as? String == "text", let t = b["text"] as? String { text += t }
                }
                s.sawTurn = true; s.lastAt = max(s.lastAt, at)
                if !results.isEmpty {
                    for id in results { pending[id] = nil }
                    s.ended = false
                } else if text.contains("[Request interrupted by user") {
                    s.ended = true; pending.removeAll()
                } else if !text.isEmpty {
                    s.promptAt = at; s.ended = false; pending.removeAll()
                }
            case "assistant":
                s.sawTurn = true; s.lastAt = max(s.lastAt, at)
                s.ended = false
                for b in msg?["content"] as? [[String: Any]] ?? [] where b["type"] as? String == "tool_use" {
                    if let id = b["id"] as? String {
                        pending[id] = (b["name"] as? String ?? "", at); order.append(id)
                    }
                }
                if msg?["stop_reason"] as? String == "end_turn", pending.isEmpty { s.ended = true }
            case "system":
                if d["subtype"] as? String == "stop_hook_summary", pending.isEmpty { s.ended = true }
            default: break
            }
        }
        s.pending = order.compactMap { id in pending[id].map { (id, $0.name, $0.at) } }
        return s
    }

    // Tools that finish at once unless a permission prompt holds them.
    static let instant: Set<String> = ["Read", "Edit", "Write", "MultiEdit", "NotebookEdit", "Glob", "Grep", "LS", "TodoWrite"]
    // Tools that wait for you by design.
    static let asking: Set<String> = ["AskUserQuestion", "ExitPlanMode"]
    // Auto mode checks a call before it runs (a few seconds), so allow that before calling it waiting.
    static let waitAfter: Double = 5

    // childSince: nil = unknown (no process matched), else whether the session's `claude` has a
    // child process started since the pending call (a running command).
    static func decide(_ s: TranscriptSummary, now: Double, childSince: Bool?) -> (state: String, label: String, tool: String, startedAt: Double)? {
        guard s.sawTurn else { return nil }
        if s.ended { return ("done", "Done", "", 0) }
        let startedAt = s.promptAt > 0 ? s.promptAt : s.lastAt
        guard let p = s.pending.last else { return ("thinking", "Thinking…", "", startedAt) }
        let age = now - p.at
        let label = HookRunner.toolLabels[p.name] ?? "Using tool"
        if asking.contains(p.name), age >= 1 { return ("permission", "Waiting for you", p.name, 0) }
        if age >= waitAfter {
            if instant.contains(p.name) { return ("permission", "Awaiting permission", p.name, 0) }
            if p.name == "Bash", childSince == false { return ("permission", "Awaiting permission", p.name, 0) }
        }
        return ("tool", label, p.name, startedAt)
    }

    // The end of a (possibly multi-MB) transcript: whole lines from the last `bytes`.
    static func tailLines(_ path: String, bytes: Int = 512 * 1024) -> [Substring] {
        guard let h = FileHandle(forReadingAtPath: path) else { return [] }
        defer { h.closeFile() }
        let size = h.seekToEndOfFile()
        let start = size > UInt64(bytes) ? size - UInt64(bytes) : 0
        h.seek(toFileOffset: start)
        let data = h.readDataToEndOfFile()
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data.dropFirst(min(3, data.count)), encoding: .utf8) else { return [] }
        var lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        if start > 0, !lines.isEmpty { lines.removeFirst() } // partial first line
        return lines
    }

    // `--transcript-state <file> <now> <yes|no|unknown>`: the decision for one file, for tests.
    static func runCLI(_ args: [String]) -> Never {
        guard args.count >= 5 else { print("usage: --transcript-state <file> <now> <yes|no|unknown>"); exit(2) }
        let s = summarize(tailLines(args[2]))
        let child: Bool? = args[4] == "yes" ? true : args[4] == "no" ? false : nil
        if let r = decide(s, now: Double(args[3]) ?? Date().timeIntervalSince1970, childSince: child) {
            print("\(r.state)|\(r.label)|\(r.tool)|\(Int(r.startedAt))|\(s.cwd)|\(s.entrypoint)")
        } else {
            print("none")
        }
        exit(0)
    }
}

// MARK: - Processes

enum Procs {
    struct P { let pid: pid_t; let ppid: pid_t; let name: String; let start: Double }

    static func all() -> [P] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        guard sysctl(&mib, 4, nil, &size, nil, 0) == 0, size > 0 else { return [] }
        let count = size / MemoryLayout<kinfo_proc>.stride + 16
        var buf = [kinfo_proc](repeating: kinfo_proc(), count: count)
        size = count * MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, 4, &buf, &size, nil, 0) == 0 else { return [] }
        return buf.prefix(size / MemoryLayout<kinfo_proc>.stride).map { k in
            let name = withUnsafeBytes(of: k.kp_proc.p_comm) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
            let t = k.kp_proc.p_un.__p_starttime
            return P(pid: k.kp_proc.p_pid, ppid: k.kp_eproc.e_ppid, name: name, start: Double(t.tv_sec) + Double(t.tv_usec) / 1e6)
        }
    }

    // Arguments and environment of a process (KERN_PROCARGS2: argc, exec path, argv, envp).
    static func argsAndEnv(_ pid: pid_t) -> (args: [String], env: [String: String]) {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return ([], [:]) }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > 4 else { return ([], [:]) }
        let argc = Int(buf.withUnsafeBytes { $0.load(as: Int32.self) })
        var i = 4
        while i < size, buf[i] != 0 { i += 1 }   // exec path
        while i < size, buf[i] == 0 { i += 1 }   // padding
        var strings: [String] = []
        while i < size {
            let s = i
            while i < size, buf[i] != 0 { i += 1 }
            if i > s { strings.append(String(decoding: buf[s..<i], as: UTF8.self)) } else if strings.count >= argc { break }
            i += 1
        }
        let args = Array(strings.prefix(argc))
        var env: [String: String] = [:]
        for kv in strings.dropFirst(argc) {
            guard let eq = kv.firstIndex(of: "=") else { continue }
            env[String(kv[..<eq])] = String(kv[kv.index(after: eq)...])
        }
        return (args, env)
    }

    static func cwd(_ pid: pid_t) -> String {
        var info = proc_vnodepathinfo()
        let n = proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, Int32(MemoryLayout<proc_vnodepathinfo>.size))
        guard n == Int32(MemoryLayout<proc_vnodepathinfo>.size) else { return "" }
        return withUnsafeBytes(of: info.pvi_cdir.vip_path) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
    }
}

// MARK: - Watcher

final class TranscriptWatcher {
    static let projectsDir = (SB.home as NSString).appendingPathComponent(".claude/projects")
    static let recent: Double = 15 * 60   // a transcript untouched this long is no longer followed

    private let queue = DispatchQueue(label: "transcript-watcher")
    private var stream: FSEventStreamRef?
    private var timer: DispatchSourceTimer?

    private struct Tracked {
        var path: String
        var mtime: Double = 0
        var summary = TranscriptSummary()
        var lastWritten = ""
        var pid: pid_t = 0     // its `claude` process once matched; a session never moves to another
        var reads = 0          // times its transcript was parsed (the expensive part; see runCLI)
    }
    private var tracked: [String: Tracked] = [:]           // session id -> transcript
    private struct ClaudeProc { let args: [String]; let term: String; let cwd: String }
    private var procCache: [pid_t: ClaudeProc] = [:]
    private var hookFiles: [String: (mtime: Double, state: [String: Any])] = [:]   // read again only when changed
    private var listings = 0   // times all processes were listed (see runCLI)

    var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "watchTranscripts") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "watchTranscripts"); newValue ? start() : stop() }
    }

    func start() {
        queue.async { [self] in
            guard enabled, timer == nil else { return }
            initialScan()
            startStream()
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(200))
            t.setEventHandler { [weak self] in self?.evaluate() }
            t.resume()
            timer = t
            evaluate()
        }
    }

    func stop() {
        queue.async { [self] in
            timer?.cancel(); timer = nil
            if let s = stream { FSEventStreamStop(s); FSEventStreamInvalidate(s); FSEventStreamRelease(s); stream = nil }
            // Drop only the files this watcher wrote.
            for (id, _) in tracked where ownsOrFree(id) { try? FileManager.default.removeItem(atPath: SB.stateFile(id)) }
            tracked.removeAll()
        }
    }

    // Transcripts changed recently: ~/.claude/projects/<folder>/<session>.jsonl (not subagents/).
    private func initialScan() {
        let fm = FileManager.default
        let now = Date().timeIntervalSince1970
        for folder in (try? fm.contentsOfDirectory(atPath: Self.projectsDir)) ?? [] {
            let dir = (Self.projectsDir as NSString).appendingPathComponent(folder)
            for f in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where f.hasSuffix(".jsonl") {
                let path = (dir as NSString).appendingPathComponent(f)
                if let m = mtime(path), now - m < Self.recent { follow(path) }
            }
        }
    }

    private func startStream() {
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let cb: FSEventStreamCallback = { _, info, count, paths, _, _ in
            guard let info else { return }
            let me = Unmanaged<TranscriptWatcher>.fromOpaque(info).takeUnretainedValue()
            let list = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
            for p in list.prefix(count) where p.hasSuffix(".jsonl") && !p.contains("/subagents/") { me.follow(p) }
        }
        let flags = UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer)
        guard let s = FSEventStreamCreate(nil, cb, &ctx, [Self.projectsDir] as CFArray,
                                          FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.3, flags) else { return }
        FSEventStreamSetDispatchQueue(s, queue)
        FSEventStreamStart(s)
        stream = s
    }

    // Called on `queue` (stream callback, scan).
    private func follow(_ path: String) {
        // Only <projects>/<folder>/<session>.jsonl
        let rel = path.hasPrefix(Self.projectsDir + "/") ? String(path.dropFirst(Self.projectsDir.count + 1)) : ""
        guard rel.split(separator: "/").count == 2 else { return }
        let id = SB.safeID(((path as NSString).lastPathComponent as NSString).deletingPathExtension)
        if tracked[id] == nil { tracked[id] = Tracked(path: path) }
    }

    private func mtime(_ path: String) -> Double? { SB.mtime(path) }

    // The session's hook-written state file (empty if unreadable), or nil when there's none: no file,
    // or one this watcher wrote. A hook-written file wins, so only without one may the watcher write.
    private func hookState(_ id: String) -> [String: Any]? {
        let path = SB.stateFile(id)
        guard let m = SB.mtime(path) else { hookFiles[id] = nil; return nil }
        let state = hookFiles[id].flatMap { $0.mtime == m ? $0.state : nil } ?? SB.readJSON(path)
        hookFiles[id] = (m, state)
        return state["source"] as? String == "transcript" ? nil : state
    }
    private func ownsOrFree(_ id: String) -> Bool { hookState(id) == nil }

    private func evaluate() {
        let now = Date().timeIntervalSince1970
        // A hook's file names its process, so those are taken before anything is matched.
        var hooked: [String: [String: Any]] = [:]
        for id in tracked.keys {
            guard let state = hookState(id) else { continue }
            hooked[id] = state
            if let pid = state["pid"] as? Int, pid > 0 { tracked[id]?.pid = pid_t(pid) }
        }
        // Hooks cover these fully: only follow them while their process lives. Listing all processes is
        // for the others.
        for (id, t) in tracked where hooked[id] != nil && t.pid > 0 {
            if kill(t.pid, 0) != 0, errno == ESRCH { tracked[id] = nil }
        }
        guard tracked.contains(where: { hooked[$0.key] == nil || $0.value.pid == 0 }) else { return }
        listings += 1
        let procs = Procs.all()
        let claudes = procs.filter { $0.name == "claude" }
        let alive = Set(procs.map(\.pid))
        procCache = procCache.filter { alive.contains($0.key) }
        for c in claudes where procCache[c.pid] == nil {
            let (args, env) = Procs.argsAndEnv(c.pid)
            procCache[c.pid] = ClaudeProc(args: args, term: env["TERM_PROGRAM"] ?? "", cwd: Procs.cwd(c.pid))
        }
        // Desktop sessions name their session in the arguments (--resume=<id>); terminal sessions are
        // matched by folder, only when exactly one unclaimed `claude` runs there.
        var claimed = Set(tracked.values.map(\.pid).filter { $0 > 0 })
        for (id, var t) in tracked {
            if t.pid > 0, !alive.contains(t.pid) {
                // Its process ended: the app reaps the file; stop following so it isn't written again.
                tracked[id] = nil; continue
            }
            guard let m = mtime(t.path) else { tracked[id] = nil; continue }
            // Parsing is the expensive part (up to 512 KB, about 50 ms), and nothing of it is used while a
            // hook covers the session. `mtime` stays as it was, so it's read once the hook's file is gone.
            if hooked[id] == nil, m != t.mtime {
                t.mtime = m
                t.summary = Transcript.summarize(Transcript.tailLines(t.path))
                t.reads += 1
            }
            if t.pid == 0 {
                let free = claudes.filter { !claimed.contains($0.pid) }
                if let c = free.first(where: { c in procCache[c.pid]?.args.contains(where: { $0.contains(id) }) == true }) {
                    t.pid = c.pid
                } else {
                    let cwd = hooked[id].map { $0["cwd"] as? String ?? "" } ?? t.summary.cwd
                    let here = cwd.isEmpty ? [] : free.filter { procCache[$0.pid]?.cwd == cwd }
                    if here.count == 1 { t.pid = here[0].pid }
                }
                if t.pid > 0 { claimed.insert(t.pid) }
            }
            // Unmatched and quiet for a while: no longer followed (the app prunes an idle file itself).
            if t.pid == 0, now - m > Self.recent { tracked[id] = nil; continue }
            tracked[id] = t
            guard hooked[id] == nil else { continue }

            let pendingAt = t.summary.pending.last?.at ?? now
            let childSince: Bool? = t.pid == 0 ? nil
                : procs.contains { $0.ppid == t.pid && $0.start >= pendingAt - 1 }
            guard let r = Transcript.decide(t.summary, now: now, childSince: childSince) else { continue }

            let key = "\(r.state)|\(r.label)|\(r.tool)|\(Int(r.startedAt))|\(t.pid)"
            guard key != t.lastWritten, ownsOrFree(id) else { continue }   // a hook may have written meanwhile
            let cwd = t.summary.cwd
            let obj: [String: Any] = [
                "state": r.state, "label": r.label, "tool": r.tool,
                "project": cwd.isEmpty ? "" : (cwd as NSString).lastPathComponent, "cwd": cwd,
                "sessionId": id, "transcript": t.path, "entrypoint": t.summary.entrypoint,
                "term_program": procCache[t.pid]?.term ?? "", "pid": Int(t.pid), "started": t.summary.promptAt > 0,
                "startedAt": Int(r.startedAt), "ts": Int(t.summary.lastAt > 0 ? t.summary.lastAt : now), "source": "transcript",
            ]
            if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.withoutEscapingSlashes]) {
                try? FileManager.default.createDirectory(atPath: SB.stateDir, withIntermediateDirectories: true)
                SB.atomicWrite(data, to: SB.stateFile(id))
            }
            tracked[id]?.lastWritten = key
        }
    }

    // `--transcript-watch`: one pass over $HOME's transcripts, then "<session>|<times parsed>|<pid>"
    // for each one followed and "processes|<times all were listed>", for tests.
    static func runCLI() -> Never {
        let w = TranscriptWatcher()
        w.initialScan()
        w.evaluate()
        for (id, t) in w.tracked.sorted(by: { $0.key < $1.key }) { print("\(id)|\(t.reads)|\(t.pid)") }
        print("processes|\(w.listings)")
        exit(0)
    }
}
