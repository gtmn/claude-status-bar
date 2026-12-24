import Foundation

// One pass of the transcript fallback (this fork; see TranscriptWatcher.swift for why it exists):
// from what was known and what is there now to the state files to write or remove. No system calls
// here: files and processes come through `TranscriptWorld`, which is the real Mac in the app and plain
// values in tests/step.swift.

// MARK: - Transcript summary (tested via --transcript-state, tests/transcript.sh)

struct TranscriptSummary {
    enum Turn { case running, finished, interrupted }   // finished: end_turn or the turn's stop summary
    var turn = Turn.running
    var promptAt: Double = 0     // last real prompt, 0 when it's further back than was read
    var pending: [(id: String, name: String, at: Double)] = []
    var lastAt: Double = 0       // last turn entry (prompt, assistant, result)
    var cwd = ""
    var entrypoint = ""
    var sawTurn = false          // any prompt/assistant/result entry so far

    // Folds the next transcript lines (oldest first) into what the state needs.
    mutating func add(_ lines: [Substring]) {
        for line in lines {
            // Cheap pre-filter: skip the big bookkeeping lines without parsing them.
            guard line.contains("\"type\":\"user\"") || line.contains("\"type\":\"assistant\"")
                    || line.contains("\"type\":\"system\"") else { continue }
            guard let d = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  let type = d["type"] as? String else { continue }
            if d["isSidechain"] as? Bool == true { continue }
            let at = Transcript.time(d["timestamp"])
            if let c = d["cwd"] as? String, !c.isEmpty { cwd = c }
            if let e = d["entrypoint"] as? String, !e.isEmpty { entrypoint = e }
            let msg = d["message"] as? [String: Any]

            switch type {
            case "user":
                if d["isMeta"] as? Bool == true || d["isCompactSummary"] as? Bool == true { continue }
                let content = msg?["content"]
                var text = content as? String ?? ""
                var results: [String] = []
                for b in content as? [[String: Any]] ?? [] {
                    if b["type"] as? String == "tool_result", let id = b["tool_use_id"] as? String { results.append(id) }
                    if b["type"] as? String == "text", let t = b["text"] as? String { text += t }
                }
                sawTurn = true; lastAt = max(lastAt, at)
                if !results.isEmpty {
                    pending.removeAll { results.contains($0.id) }
                    turn = .running
                } else if text.contains("[Request interrupted by user") {
                    turn = .interrupted; pending.removeAll()
                } else if !text.isEmpty {
                    promptAt = at; turn = .running; pending.removeAll()
                }
            case "assistant":
                sawTurn = true; lastAt = max(lastAt, at)
                turn = .running
                for b in msg?["content"] as? [[String: Any]] ?? [] where b["type"] as? String == "tool_use" {
                    guard let id = b["id"] as? String else { continue }
                    pending.removeAll { $0.id == id }
                    pending.append((id, b["name"] as? String ?? "", at))
                }
                if msg?["stop_reason"] as? String == "end_turn", pending.isEmpty { turn = .finished }
            case "system":
                if d["subtype"] as? String == "stop_hook_summary", pending.isEmpty, turn == .running { turn = .finished }
            default: break
            }
        }
    }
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

    // Tools that finish at once unless a permission prompt holds them.
    static let instant: Set<String> = ["Read", "Edit", "Write", "MultiEdit", "NotebookEdit", "Glob", "Grep", "LS", "TodoWrite"]
    // Tools that wait for you by design.
    static let asking: Set<String> = ["AskUserQuestion", "ExitPlanMode"]
    // Auto mode checks a call before it runs (a few seconds), so allow that before calling it waiting.
    static let waitAfter: Double = 5

    // childSince: nil = unknown (no process matched), else whether the session's `claude` has a
    // child process started since the pending call (a running command).
    // startedAt 0 shows no timer: better than a wrong one when the prompt wasn't seen.
    static func decide(_ s: TranscriptSummary, now: Double, childSince: Bool?) -> (state: String, label: String, tool: String, startedAt: Double)? {
        guard s.sawTurn else { return nil }
        switch s.turn {
        case .finished: return ("done", "Done", "", 0)
        case .interrupted: return ("idle", "", "", 0)   // like a hook session after Esc: at rest, no completion sound
        case .running: break
        }
        guard let p = s.pending.last else { return ("thinking", "Thinking…", "", s.promptAt) }
        let age = now - p.at
        let label = HookRunner.toolLabels[p.name] ?? "Using tool"
        if asking.contains(p.name), age >= 1 { return ("permission", "Waiting for you", p.name, 0) }
        if age >= waitAfter {
            if instant.contains(p.name) { return ("permission", "Awaiting permission", p.name, 0) }
            if p.name == "Bash", childSince == false { return ("permission", "Awaiting permission", p.name, 0) }
        }
        return ("tool", label, p.name, s.promptAt)
    }
}

// MARK: - The world a pass looks at

// Asked only for what a pass needs: listing processes and reading transcripts are the expensive parts,
// and sessions that hooks cover need neither.
protocol TranscriptWorld {
    func stateFile(_ id: String) -> [String: Any]?      // the session's file in state.d, nil without one
    func isAlive(_ pid: pid_t) -> Bool
    func claudes() -> [ClaudeProcess]                   // every running `claude`
    func hookedPids() -> Set<pid_t>                     // the processes all hook files in state.d name
    func modified(_ path: String) -> Double?            // unix seconds, nil without the file
    func lines(_ path: String, after: UInt64?) -> TranscriptLines
}

struct ClaudeProcess {
    var pid: pid_t
    var session = ""                 // the session it was started for, "" when it doesn't say
    var cwd = ""
    var term = ""
    var nested = false               // runs inside another `claude`: its search tool, or a `claude -p` it started
    var childStarts: [Double] = []   // when each of its child processes started
}

struct TranscriptLines {
    var lines: [Substring] = []
    var end: UInt64 = 0              // where the next read goes on
    var fromStart = true             // false: these follow the lines read before
}

enum StateChange {
    case write(id: String, state: [String: Any])
    case remove(id: String)
}

// MARK: - The step

struct FollowedSessions {
    static let recent: Double = 15 * 60   // a transcript untouched this long is no longer followed

    struct Session {
        var path: String
        var modified: Double = 0            // the transcript's, when last looked at
        var readTo: UInt64?                 // how far it was read
        var summary = TranscriptSummary()
        var lastWritten = ""
        var pid: pid_t = 0                  // its `claude` once matched; it never moves to another while that runs
        var hooked = false                  // a hook's file covered it in the last pass
        // Set once a hook removed its file or its `claude` ended. It's remembered because its transcript may
        // still be touched, and `claude` may go on without it (/clear).
        var endedAt: Double?
        var endedByHook = false

        // A newer prompt shows that it goes on. Without its `claude` any newer turn entry does: a process that
        // ended writes nothing, so another one has the session.
        var resumed: Bool { endedAt.map { summary.promptAt > $0 || (!endedByHook && summary.lastAt > $0) } ?? false }

        mutating func read(_ m: Double, _ world: TranscriptWorld) {
            guard m != modified else { return }
            let new = world.lines(path, after: readTo)
            let promptAt = summary.promptAt
            if new.fromStart { summary = TranscriptSummary() }
            summary.add(new.lines)
            if summary.promptAt == 0 { summary.promptAt = promptAt }
            (modified, readTo) = (m, new.end)
        }
        mutating func end(_ now: Double, byHook: Bool, _ world: TranscriptWorld) {
            (endedAt, endedByHook, hooked, pid, lastWritten) = (now, byHook, false, 0, "")
            modified = world.modified(path) ?? 0   // read again only once it changes
        }
    }
    private(set) var sessions: [String: Session] = [:]     // session id -> transcript

    mutating func follow(_ id: String, path: String, world: TranscriptWorld) {
        guard let s = sessions[id] else { sessions[id] = Session(path: path); return }
        // The same session in another project folder: the newer transcript counts.
        guard s.path != path, world.modified(path) ?? 0 > world.modified(s.path) ?? 0 else { return }
        (sessions[id]!.path, sessions[id]!.modified, sessions[id]!.readTo) = (path, 0, nil)
    }

    static func isOwn(_ file: [String: Any]) -> Bool { file["source"] as? String == "transcript" }

    mutating func step(now: Double, world: TranscriptWorld) -> [StateChange] {
        // Hooks first: their file wins, names the session's process, and its removal ends the session.
        var hooked: [String: [String: Any]] = [:], own: Set<String> = []
        for (id, var s) in sessions {
            let file = world.stateFile(id)
            if let file, !Self.isOwn(file) {
                hooked[id] = file
                if !s.hooked { s = Session(path: s.path, pid: s.pid, hooked: true) }   // nothing read so far counts
                if let pid = file["pid"] as? Int, pid > 0 { s.pid = pid_t(pid) }
                if s.pid > 0, !world.isAlive(s.pid) { s.end(now, byHook: false, world) }
            } else {
                if file != nil { own.insert(id) }
                if s.hooked { s.end(now, byHook: true, world) }
            }
            sessions[id] = s
        }

        // Ended ones wait for a sign that they go on.
        for (id, var s) in sessions where hooked[id] == nil {
            guard let end = s.endedAt else { continue }
            guard let m = world.modified(s.path), now - max(m, end) <= Self.recent else { sessions[id] = nil; continue }
            s.read(m, world)
            if s.resumed { s.endedAt = nil }
            sessions[id] = s
        }

        // Hooks cover the rest: no need to list processes.
        guard sessions.contains(where: { $0.value.endedAt == nil && (hooked[$0.key] == nil || $0.value.pid == 0) }) else { return [] }
        let claudes = Dictionary(world.claudes().map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })

        var modified: [String: Double] = [:]
        for (id, var s) in sessions where s.endedAt == nil {
            guard let m = world.modified(s.path) else { sessions[id] = nil; continue }
            if hooked[id] == nil {
                if s.pid > 0, claudes[s.pid] == nil, !world.isAlive(s.pid) {
                    // Its `claude` ended; one started for the same session takes over.
                    if claudes.values.contains(where: { $0.session == id }) { s.pid = 0 } else { s.end(now, byHook: false, world) }
                }
                if s.endedAt == nil { s.read(m, world) }
            }
            if s.endedAt == nil { modified[id] = m }
            sessions[id] = s
        }

        // Which `claude` is whose: the one that names the session, else the only one left in its folder.
        // The newest session chooses first.
        let unmatched = modified.filter { sessions[$0.key]?.pid == 0 }.sorted { ($1.value, $0.key) < ($0.value, $1.key) }.map(\.key)
        let taken = unmatched.isEmpty ? [] : world.hookedPids().union(sessions.values.map(\.pid))
        var free = claudes.filter { !taken.contains($0.key) }
        for id in unmatched {
            guard let c = free.values.first(where: { $0.session == id }) else { continue }
            sessions[id]?.pid = c.pid; free[c.pid] = nil
        }
        for id in unmatched where sessions[id]?.pid == 0 {
            let cwd = hooked[id].map { $0["cwd"] as? String ?? "" } ?? sessions[id]?.summary.cwd ?? ""
            let here = free.values.filter { !cwd.isEmpty && $0.cwd == cwd && !$0.nested }
            if here.count == 1 { sessions[id]?.pid = here[0].pid; free[here[0].pid] = nil }
        }

        var changes: [StateChange] = []
        for (id, m) in modified {
            guard let s = sessions[id] else { continue }
            // Unmatched and quiet for a while: no longer followed (the app prunes an idle file itself).
            if s.pid == 0, now - m > Self.recent { sessions[id] = nil; continue }
            guard hooked[id] == nil else { continue }

            let claude = claudes[s.pid]
            let pendingAt = s.summary.pending.last?.at ?? now
            let childSince = claude.map { $0.childStarts.contains { $0 >= pendingAt - 1 } }
            guard let r = Transcript.decide(s.summary, now: now, childSince: childSince) else { continue }
            // At rest, without a process or a file: most likely over already, so it gets no row.
            if s.summary.turn != .running, s.pid == 0, !own.contains(id) { continue }
            let key = "\(r.state)|\(r.label)|\(r.tool)|\(Int(r.startedAt))|\(s.pid)"
            guard key != s.lastWritten else { continue }
            sessions[id]?.lastWritten = key
            let cwd = s.summary.cwd
            changes.append(.write(id: id, state: [
                "state": r.state, "label": r.label, "tool": r.tool,
                "project": cwd.isEmpty ? "" : (cwd as NSString).lastPathComponent, "cwd": cwd,
                "sessionId": id, "transcript": s.path, "entrypoint": s.summary.entrypoint,
                "term_program": claude?.term ?? "", "pid": Int(s.pid), "started": true,
                "startedAt": Int(r.startedAt), "ts": Int(s.summary.lastAt > 0 ? s.summary.lastAt : now), "source": "transcript",
            ]))
        }
        return changes
    }

    // The fallback is switched off: forget every session, and drop the files written for them.
    mutating func stop(world: TranscriptWorld) -> [StateChange] {
        defer { sessions.removeAll() }
        return sessions.keys.filter { world.stateFile($0).map(Self.isOwn) == true }.map { .remove(id: $0) }
    }
}
