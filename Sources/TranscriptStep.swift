import Foundation

// One pass of the transcript fallback (this fork; see TranscriptWatcher.swift for why it exists):
// from what was known and what is there now to the state files to write or remove. No system calls
// here: files and processes come through `TranscriptWorld`, which is the real Mac in the app and plain
// values in tests/step.swift.

// MARK: - Transcript summary (tested via --transcript-state, tests/transcript.sh)

struct TranscriptSummary {
    var ended = false            // end_turn, an interruption, or the turn's stop summary
    var promptAt: Double = 0     // last real prompt
    var pending: [(id: String, name: String, at: Double)] = []
    var lastAt: Double = 0       // last turn entry (prompt, assistant, result)
    var cwd = ""
    var entrypoint = ""
    var sawTurn = false          // any prompt/assistant/result entry in the window

    // Folds transcript lines (oldest first) into what the state needs.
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
                if d["isMeta"] as? Bool == true { continue }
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
                    ended = false
                } else if text.contains("[Request interrupted by user") {
                    ended = true; pending.removeAll()
                } else if !text.isEmpty {
                    promptAt = at; ended = false; pending.removeAll()
                }
            case "assistant":
                sawTurn = true; lastAt = max(lastAt, at)
                ended = false
                for b in msg?["content"] as? [[String: Any]] ?? [] where b["type"] as? String == "tool_use" {
                    guard let id = b["id"] as? String else { continue }
                    pending.removeAll { $0.id == id }
                    pending.append((id, b["name"] as? String ?? "", at))
                }
                if msg?["stop_reason"] as? String == "end_turn", pending.isEmpty { ended = true }
            case "system":
                if d["subtype"] as? String == "stop_hook_summary", pending.isEmpty { ended = true }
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
}

// MARK: - The world a pass looks at

// Asked only for what a pass needs: listing processes and reading transcripts are the expensive parts,
// and sessions that hooks cover need neither.
protocol TranscriptWorld {
    func stateFile(_ id: String) -> [String: Any]?      // the session's file in state.d, nil without one
    func isAlive(_ pid: pid_t) -> Bool
    func claudes() -> [ClaudeProcess]                   // every running `claude`
    func modified(_ path: String) -> Double?            // unix seconds, nil without the file
    func lines(_ path: String, after: UInt64?) -> TranscriptLines
}

struct ClaudeProcess {
    var pid: pid_t
    var session = ""                 // the session it was started for, "" when it doesn't say
    var cwd = ""
    var term = ""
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
        var modified: Double = 0
        var summary = TranscriptSummary()
        var lastWritten = ""
        var pid: pid_t = 0     // its `claude` process once matched; a session never moves to another
    }
    private(set) var sessions: [String: Session] = [:]     // session id -> transcript

    mutating func follow(_ id: String, path: String) {
        if sessions[id] == nil { sessions[id] = Session(path: path) }
    }

    static func isOwn(_ file: [String: Any]) -> Bool { file["source"] as? String == "transcript" }

    mutating func step(now: Double, world: TranscriptWorld) -> [StateChange] {
        // A hook-written file wins, and it names its process, so those are taken before anything is matched.
        var hooked: [String: [String: Any]] = [:]
        for id in sessions.keys {
            guard let file = world.stateFile(id), !Self.isOwn(file) else { continue }
            hooked[id] = file
            if let pid = file["pid"] as? Int, pid > 0 { sessions[id]?.pid = pid_t(pid) }
        }
        for (id, s) in sessions where hooked[id] != nil && s.pid > 0 && !world.isAlive(s.pid) { sessions[id] = nil }
        guard sessions.contains(where: { hooked[$0.key] == nil || $0.value.pid == 0 }) else { return [] }

        let claudes = world.claudes()
        var claimed = Set(sessions.values.map(\.pid).filter { $0 > 0 })
        var changes: [StateChange] = []
        for (id, var s) in sessions {
            if s.pid > 0, hooked[id] == nil, !claudes.contains(where: { $0.pid == s.pid }) { sessions[id] = nil; continue }
            guard let m = world.modified(s.path) else { sessions[id] = nil; continue }
            if hooked[id] == nil, m != s.modified {
                s.modified = m
                s.summary = TranscriptSummary()
                s.summary.add(world.lines(s.path, after: nil).lines)
            }
            if s.pid == 0 {
                let free = claudes.filter { !claimed.contains($0.pid) }
                if let c = free.first(where: { $0.session == id }) {
                    s.pid = c.pid
                } else {
                    let cwd = hooked[id].map { $0["cwd"] as? String ?? "" } ?? s.summary.cwd
                    let here = cwd.isEmpty ? [] : free.filter { $0.cwd == cwd }
                    if here.count == 1 { s.pid = here[0].pid }
                }
                if s.pid > 0 { claimed.insert(s.pid) }
            }
            if s.pid == 0, now - m > Self.recent { sessions[id] = nil; continue }
            sessions[id] = s
            guard hooked[id] == nil else { continue }

            let claude = claudes.first { $0.pid == s.pid }
            let pendingAt = s.summary.pending.last?.at ?? now
            let childSince = claude.map { $0.childStarts.contains { $0 >= pendingAt - 1 } }
            guard let r = Transcript.decide(s.summary, now: now, childSince: childSince) else { continue }
            let key = "\(r.state)|\(r.label)|\(r.tool)|\(Int(r.startedAt))|\(s.pid)"
            guard key != s.lastWritten else { continue }
            sessions[id]?.lastWritten = key
            let cwd = s.summary.cwd
            changes.append(.write(id: id, state: [
                "state": r.state, "label": r.label, "tool": r.tool,
                "project": cwd.isEmpty ? "" : (cwd as NSString).lastPathComponent, "cwd": cwd,
                "sessionId": id, "transcript": s.path, "entrypoint": s.summary.entrypoint,
                "term_program": claude?.term ?? "", "pid": Int(s.pid), "started": s.summary.promptAt > 0,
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
