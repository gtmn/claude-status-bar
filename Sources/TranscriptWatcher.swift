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
// What to write is decided in TranscriptStep.swift; this file is the part that touches the Mac.
// Only entry types, tool names, ids and timestamps are read; nothing is kept or sent.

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

    // The session a `claude` was started for: `--session-id` or `--resume` with the id. The Claude app passes
    // the arguments as a JSON list in CLAUDE_CODE_ARGS_FROM_ENV; other variables name other sessions, such as the
    // one that started this one.
    static func session(args: [String], env: [String: String]) -> String {
        let more = env["CLAUDE_CODE_ARGS_FROM_ENV"].flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) } as? [Any]
        let args = args + (more ?? []).map { $0 as? String ?? "" }
        for flag in args.contains("--fork-session") ? ["--session-id"] : ["--session-id", "--resume", "-r"] {   // a fork gets a new id
            for (i, a) in args.enumerated() {
                if a.hasPrefix(flag + "=") { return String(a.dropFirst(flag.count + 1)) }
                if a == flag, i + 1 < args.count { return args[i + 1] }
            }
        }
        return ""
    }

    static func cwd(_ pid: pid_t) -> String {
        var info = proc_vnodepathinfo()
        let n = proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, Int32(MemoryLayout<proc_vnodepathinfo>.size))
        guard n == Int32(MemoryLayout<proc_vnodepathinfo>.size) else { return "" }
        return withUnsafeBytes(of: info.pvi_cdir.vip_path) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
    }
}

// MARK: - The Mac, as a pass sees it

final class MacWorld: TranscriptWorld {
    private var procCache: [pid_t: ClaudeProcess] = [:]    // arguments and folder are read once per process
    private var files: [String: (mtime: Double, state: [String: Any])] = [:]   // read again only when changed

    func stateFile(_ id: String) -> [String: Any]? {
        let path = SB.stateFile(id)
        guard let m = SB.mtime(path) else { files[id] = nil; return nil }
        let state = files[id].flatMap { $0.mtime == m ? $0.state : nil } ?? SB.readJSON(path)
        files[id] = (m, state)
        return state
    }

    func isAlive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 || errno != ESRCH }

    func claudes() -> [ClaudeProcess] {
        let procs = Procs.all()
        var found: [pid_t: ClaudeProcess] = [:]
        let nested = procs.contains { $0.name == "claude" && procCache[$0.pid] == nil } ? Self.nested(procs) : []
        for p in procs where p.name == "claude" {
            found[p.pid] = procCache[p.pid] ?? {
                let (args, env) = Procs.argsAndEnv(p.pid)
                return ClaudeProcess(pid: p.pid, session: Procs.session(args: args, env: env), cwd: Procs.cwd(p.pid), term: env["TERM_PROGRAM"] ?? "", nested: nested.contains(p.pid))
            }()
        }
        procCache = found
        for p in procs { found[p.ppid]?.childStarts.append(p.start) }
        return Array(found.values)
    }

    // The `claude` processes with a `claude` above them.
    static func nested(_ procs: [Procs.P]) -> Set<pid_t> {
        let byPid = Dictionary(procs.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        return Set(procs.filter { p in
            var (parent, steps) = (byPid[p.ppid], 0)
            while let above = parent, above.name != "claude", steps < 50 { (parent, steps) = (byPid[above.ppid], steps + 1) }
            return p.name == "claude" && parent?.name == "claude"
        }.map(\.pid))
    }

    func hookedPids() -> Set<pid_t> {
        let ids = ((try? FileManager.default.contentsOfDirectory(atPath: SB.stateDir)) ?? []).filter { $0.hasSuffix(".json") }
        let hooks = ids.compactMap { stateFile(String($0.dropLast(5))) }.filter { !FollowedSessions.isOwn($0) }
        return Set(hooks.compactMap { $0["pid"] as? Int }.filter { $0 > 0 }.map { pid_t($0) })
    }

    func modified(_ path: String) -> Double? { SB.mtime(path) }

    // Whole lines only: a line still being written comes with the next read. The first read takes the last
    // `window` bytes of a (possibly multi-MB) transcript, later ones what was added since.
    func lines(_ path: String, after: UInt64?) -> TranscriptLines { Self.lines(path, after: after) }
    static func lines(_ path: String, after: UInt64?, window: UInt64 = 512 * 1024) -> TranscriptLines {
        guard let h = FileHandle(forReadingAtPath: path) else { return TranscriptLines(end: after ?? 0, fromStart: after == nil) }
        defer { h.closeFile() }
        let size = h.seekToEndOfFile()
        let more = after.map { $0 <= size } ?? false   // shorter than before: a new file, read anew
        var start = more ? after! : size > window ? size - window : 0
        h.seek(toFileOffset: start)
        var data = h.readDataToEndOfFile()
        let newline = UInt8(ascii: "\n")
        if !more, start > 0 {   // cut inside a line: go on after it
            let cut = data.firstIndex(of: newline).map { $0 + 1 } ?? data.endIndex
            start += UInt64(cut); data = data[cut...]
        }
        data = data[..<(data.lastIndex(of: newline).map { $0 + 1 } ?? data.startIndex)]
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
        return TranscriptLines(lines: lines, end: start + UInt64(data.count), fromStart: !more)
    }

    // A hook may have written since the pass looked: its file stays.
    func apply(_ changes: [StateChange]) {
        for change in changes {
            switch change {
            case .write(let id, let state):
                guard isFreeOrOwn(id), let data = try? JSONSerialization.data(withJSONObject: state, options: [.withoutEscapingSlashes]) else { continue }
                try? FileManager.default.createDirectory(atPath: SB.stateDir, withIntermediateDirectories: true)
                SB.atomicWrite(data, to: SB.stateFile(id))
            case .remove(let id):
                if isFreeOrOwn(id) { try? FileManager.default.removeItem(atPath: SB.stateFile(id)) }
            }
        }
    }
    private func isFreeOrOwn(_ id: String) -> Bool { stateFile(id).map(FollowedSessions.isOwn) ?? true }
}

// MARK: - Watcher

final class TranscriptWatcher {
    static let projectsDir = (SB.home as NSString).appendingPathComponent(".claude/projects")

    private let queue = DispatchQueue(label: "transcript-watcher")
    private var stream: FSEventStreamRef?
    private var timer: DispatchSourceTimer?
    private var sessions = FollowedSessions()
    private let world = MacWorld()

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
            t.setEventHandler { [weak self] in self?.pass() }
            t.resume()
            timer = t
            pass()
        }
    }

    func stop() {
        queue.async { [self] in
            timer?.cancel(); timer = nil
            if let s = stream { FSEventStreamStop(s); FSEventStreamInvalidate(s); FSEventStreamRelease(s); stream = nil }
            world.apply(sessions.stop(world: world))
        }
    }

    private func pass() { world.apply(sessions.step(now: Date().timeIntervalSince1970, world: world)) }

    // Transcripts changed recently: ~/.claude/projects/<folder>/<session>.jsonl (not subagents/).
    private func initialScan() {
        let fm = FileManager.default
        let now = Date().timeIntervalSince1970
        for folder in (try? fm.contentsOfDirectory(atPath: Self.projectsDir)) ?? [] {
            let dir = (Self.projectsDir as NSString).appendingPathComponent(folder)
            for f in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where f.hasSuffix(".jsonl") {
                let path = (dir as NSString).appendingPathComponent(f)
                if let m = SB.mtime(path), now - m < FollowedSessions.recent { follow(path) }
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
        sessions.follow(SB.safeID(((path as NSString).lastPathComponent as NSString).deletingPathExtension), path: path, world: world)
    }

    // `--transcript-watch`: one pass over $HOME's transcripts, then "<session>|<pid>" for each one
    // followed, for tests.
    static func runCLI() -> Never {
        let w = TranscriptWatcher()
        w.initialScan()
        w.pass()
        for (id, s) in w.sessions.sessions.sorted(by: { $0.key < $1.key }) where s.endedAt == nil { print("\(id)|\(s.pid)") }
        exit(0)
    }
}

extension Transcript {
    // `--transcript-state <file> <now> <yes|no|unknown>`: the decision for one file, for tests.
    static func runCLI(_ args: [String]) -> Never {
        guard args.count >= 5 else { print("usage: --transcript-state <file> <now> <yes|no|unknown>"); exit(2) }
        var s = TranscriptSummary()
        s.add(MacWorld.lines(args[2], after: nil).lines)
        let child: Bool? = args[4] == "yes" ? true : args[4] == "no" ? false : nil
        if let r = Transcript.decide(s, now: Double(args[3]) ?? Date().timeIntervalSince1970, childSince: child) {
            print("\(r.state)|\(r.label)|\(r.tool)|\(Int(r.startedAt))|\(s.cwd)|\(s.entrypoint)")
        } else {
            print("none")
        }
        exit(0)
    }
}
