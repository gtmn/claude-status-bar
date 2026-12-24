// Tests passes of the transcript fallback (Sources/TranscriptStep.swift) with plain values: made-up
// transcripts, state files and processes, a clock set by hand, and several passes in a row. At the end,
// how a real transcript file is read (Sources/TranscriptWatcher.swift).
import Foundation

// What a pass sees, set by the tests; also counts the expensive looks.
final class FakeWorld: TranscriptWorld {
    var files: [String: [String: Any]] = [:]          // state.d
    var alive: Set<pid_t> = []                        // besides the claudes
    var running: [ClaudeProcess] = []
    var transcripts: [String: (modified: Double, lines: [String])] = [:]
    var hookPids: Set<pid_t> = []                     // named by hook files of sessions not followed
    var window = 1000                                 // lines a first read goes back
    var listings = 0, linesRead = 0

    func stateFile(_ id: String) -> [String: Any]? { files[id] }
    func isAlive(_ pid: pid_t) -> Bool { alive.contains(pid) || running.contains { $0.pid == pid } }
    func hookedPids() -> Set<pid_t> { hookPids }
    func claudes() -> [ClaudeProcess] { listings += 1; return running }
    func modified(_ path: String) -> Double? { transcripts[path]?.modified }
    func lines(_ path: String, after: UInt64?) -> TranscriptLines {
        let all = transcripts[path]?.lines ?? []
        let new = after.map { all.dropFirst(Int($0)) } ?? all.suffix(window)
        linesRead += new.count
        return TranscriptLines(lines: new.map { Substring($0) }, end: UInt64(all.count), fromStart: after == nil)
    }
}

// One Mac over time. Times are seconds after `t0`.
final class Mac {
    let t0 = 1_800_000_000.0
    let world = FakeWorld()
    var sessions = FollowedSessions()

    func stamp(_ t: Double) -> String {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: Date(timeIntervalSince1970: t0 + t))
    }
    // Claude Code writes to a transcript, and macOS reports the file.
    func add(_ id: String, folder: String = "p", _ t: Double, _ lines: String...) {
        let path = "/projects/\(folder)/\(id).jsonl"
        world.transcripts[path, default: (0, [])].lines += lines.map { $0.replacingOccurrences(of: "@", with: stamp(t)) }
        world.transcripts[path]!.modified = t0 + t
        sessions.follow(id, path: path, world: world)
    }
    // One pass; what it writes lands in state.d. Returns the changes, short: "s1 thinking 0" (id, state, turn's start).
    @discardableResult func pass(_ t: Double) -> [String] {
        sessions.step(now: t0 + t, world: world).map(apply).sorted()
    }
    func stop() -> [String] { sessions.stop(world: world).map(apply).sorted() }
    private func apply(_ c: StateChange) -> String {
        switch c {
        case .write(let id, let s):
            world.files[id] = s
            let start = s["startedAt"] as! Int
            return "\(id) \(s["state"]!) \(start == 0 ? "-" : "\(start - Int(t0))")"
        case .remove(let id): world.files[id] = nil; return "\(id) removed"
        }
    }
    func pid(_ id: String) -> Int? { world.files[id]?["pid"] as? Int }
    func hook(_ id: String, pid: Int, cwd: String = "/work") { world.files[id] = ["state": "thinking", "sessionId": id, "cwd": cwd, "pid": pid] }
    func claude(_ pid: pid_t, _ session: String = "", nested: Bool = false) {
        world.running.append(ClaudeProcess(pid: pid, session: session, cwd: "/work", term: "ghostty", nested: nested))
    }
}

let prompt = #"{"type":"user","message":{"content":"hi"},"timestamp":"@","cwd":"/work","entrypoint":"cli"}"#
let text = #"{"type":"assistant","message":{"content":[{"type":"text","text":"so"}]},"timestamp":"@"}"#
let answer = #"{"type":"assistant","message":{"content":[{"type":"text","text":"ok"}],"stop_reason":"end_turn"},"timestamp":"@"}"#
let escape = #"{"type":"user","message":{"content":[{"type":"text","text":"[Request interrupted by user]"}]},"timestamp":"@"}"#
let stopSummary = #"{"type":"system","subtype":"stop_hook_summary","timestamp":"@"}"#
let summary = #"{"type":"user","isCompactSummary":true,"message":{"content":"This session goes on"},"timestamp":"@"}"#
let title = #"{"type":"ai-title","title":"x"}"#
func call(_ id: String, _ tool: String) -> String { #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"\#(id)","name":"\#(tool)"}]},"timestamp":"@"}"# }
func result(_ id: String) -> String { #"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"\#(id)"}]},"timestamp":"@"}"# }

@main struct Tests {
    static func main() {
        var fails = 0
        func expect<T: Equatable>(_ name: String, _ got: T, _ want: T) {
            print(got == want ? "ok   \(name)" : "FAIL \(name): got \(got), want \(want)"); if got != want { fails += 1 }
        }
        func on(_ body: (Mac) -> Void) { body(Mac()) }

        // MARK: a turn, pass by pass
        on { m in
            m.claude(10); m.add("s1", 0, prompt)
            expect("prompt: thinking, timer from the prompt", m.pass(1), ["s1 thinking 0"])
            expect("its process, terminal and folder are written", [m.pid("s1") == 10, m.world.files["s1"]?["term_program"] as? String == "ghostty", m.world.files["s1"]?["project"] as? String == "work"], [true, true, true])
            expect("nothing new: nothing written", m.pass(2), [])
            m.add("s1", 3, call("t1", "Bash"))
            expect("Bash called: running", m.pass(4), ["s1 tool 0"])
            m.world.running[0].childStarts = [m.t0 + 3]
            expect("its command runs: still running", m.pass(60), [])
            m.world.running[0].childStarts = []
            expect("no command after 5 s: waiting, though the transcript didn't change", m.pass(61), ["s1 permission -"])
            m.add("s1", 62, result("t1"))
            expect("result in: thinking, same timer", m.pass(62), ["s1 thinking 0"])
            m.add("s1", 70, answer)
            expect("answered: done", m.pass(70), ["s1 done -"])
            m.add("s1", 100, prompt)
            expect("next prompt: thinking, new timer", m.pass(100), ["s1 thinking 100"])
            expect("switched off: its file goes", m.stop(), ["s1 removed"])
        }
        on { m in
            m.claude(10); m.add("s1", 0, prompt); m.pass(1); m.add("s1", 2, escape); m.pass(2)
            expect("Esc: idle, not done (done can play the completion sound)", m.world.files["s1"]?["state"] as? String ?? "", "idle")
            m.add("s1", 3, stopSummary)
            expect("a stop summary after Esc doesn't make it done", m.pass(3), [])
        }

        // MARK: long turns
        on { m in
            m.world.window = 3; m.claude(10); m.add("s1", 0, prompt); m.pass(1)
            m.add("s1", 300, text, text, text, text)
            expect("the prompt is out of reach: the timer stays", m.pass(300), [])
            m.add("s1", 301, call("t1", "Read"))
            expect("... also with the next tool", m.pass(301), ["s1 tool 0"])
            expect("... and the session still counts as started", m.world.files["s1"]?["started"] as? Bool ?? false, true)
            m.world.linesRead = 0
            m.add("s1", 302, result("t1")); m.pass(302)
            expect("only new lines are read", m.world.linesRead, 1)
        }
        on { m in
            m.world.window = 3; m.claude(10); m.add("s1", 0, prompt, text, text); m.add("s1", 300, text)
            expect("first seen without its prompt: working, no timer", m.pass(300), ["s1 thinking -"])
            expect("... and the session counts as started", m.world.files["s1"]?["started"] as? Bool ?? false, true)
        }

        on { m in
            m.claude(10); m.add("s1", 0, prompt); m.pass(1); m.add("s1", 300, summary)
            expect("compacted in the middle of a turn: the timer stays", m.pass(300), [])
        }
        on { m in
            m.world.window = 2; m.claude(10); m.add("s1", 0, prompt); m.pass(1)
            m.add("s1", folder: "q", 50, prompt.replacingOccurrences(of: "@", with: m.stamp(0)), text, text, call("t1", "Read"))
            expect("goes on in another project folder: read there, same timer", m.pass(50), ["s1 tool 0"])
            m.sessions.follow("s1", path: "/projects/p/s1.jsonl", world: m.world)
            expect("... and the older copy doesn't take it back", m.pass(51), [])
        }

        // MARK: sessions hooks cover
        on { m in
            m.claude(10); m.add("s1", 0, prompt); m.hook("s1", pid: 10)
            expect("a hook covers the session: nothing written", m.pass(1), [])
            expect("... its transcript isn't read, processes aren't listed", [m.world.linesRead, m.world.listings], [0, 0])
            m.add("s2", 1, prompt)
            expect("its claude isn't given to another session", m.pass(2) == ["s2 thinking 1"] && m.pid("s2") == 0, true)
            expect("one session without a hook: processes are listed once a pass", m.world.listings, 1)
            expect("switched off: the hook's file stays", m.stop(), ["s2 removed"])
        }
        on { m in
            m.claude(10); m.add("s1", 0, prompt); m.pass(1); m.hook("s1", pid: 10); m.add("s1", 2, text)
            expect("a hook takes over: the fallback stops writing", m.pass(2), [])
        }
        on { m in
            m.claude(10); m.add("s1", 0, prompt); m.hook("s1", pid: 0); m.pass(1)
            expect("a hook file without a pid: matched by folder, not read", [Int(m.sessions.sessions["s1"]?.pid ?? -1), m.world.linesRead], [10, 0])
        }

        // MARK: ended sessions
        on { m in
            m.claude(10); m.add("s1", 0, prompt, answer); m.hook("s1", pid: 10); m.pass(1)
            m.world.files["s1"] = nil   // the SessionEnd hook
            expect("a hook ended the session, claude goes on (/clear): stays gone", m.pass(2), [])
            m.world.listings = 0
            m.pass(3)
            expect("... and costs nothing", [m.world.linesRead, m.world.listings], [0, 0])
            m.add("s1", 3, title)
            expect("... also when its transcript is touched again", m.pass(4), [])
            m.add("s1", 10, prompt)
            expect("a new prompt brings it back", m.pass(10), ["s1 thinking 10"])
        }
        on { m in
            m.claude(10); m.add("s1", 0, prompt, answer); m.hook("s1", pid: 10); m.pass(1)
            m.world.files["s1"] = nil; m.pass(5000); m.add("s1", 5001, title)
            expect("ended by a hook after a long rest, then touched again: stays gone", m.pass(5002), [])
            m.pass(6000)
            expect("... and is forgotten in the end", m.sessions.sessions.count, 0)
        }
        on { m in
            m.claude(10); m.add("s1", 0, prompt, answer); m.pass(1); m.world.running = []
            expect("its claude ended: nothing written", m.pass(2), [])
            m.world.files["s1"] = nil   // the app drops the row
            m.add("s1", 2, title)       // reported late
            expect("... also when the last write is reported late", m.pass(3), [])
            m.claude(11); m.add("s1", 20, prompt)
            expect("resumed in a new claude: back with that one", m.pass(20) == ["s1 thinking 20"] && m.pid("s1") == 11, true)
        }
        on { m in
            m.claude(10, "s1"); m.add("s1", 0, prompt, answer); m.pass(1)
            m.world.running = []; m.claude(11, "s1"); m.add("s1", 5, prompt)
            expect("a new claude took the session over before the next pass: it goes on", m.pass(5.9) == ["s1 thinking 5"] && m.pid("s1") == 11, true)
        }
        on { m in
            m.claude(10); m.add("s1", 0, prompt); m.pass(1); m.world.running = []; m.claude(11); m.add("s1", 2.8, prompt)
            m.pass(3); m.add("s1", 5, text)
            expect("a new claude that doesn't name it: back with its first answer", m.pass(5) == ["s1 thinking 2"] && m.pid("s1") == 11, true)
        }
        on { m in
            m.claude(10); m.add("s1", 0, prompt); m.pass(1); m.world.running = []; m.world.alive = [10]; m.pass(2); m.add("s1", 3, answer)
            expect("processes couldn't be listed: its claude still counts as running", m.pass(3), ["s1 done -"])
        }
        on { m in
            m.claude(10); m.world.hookPids = [10]; m.add("s1", 0, prompt, answer)
            expect("first seen finished, its claude is another hook session's (/clear): no row", m.pass(5), [])
        }
        on { m in
            m.hook("s1", pid: 10); m.add("s1", 0, prompt, answer); m.pass(1)
            m.world.files["s1"] = nil; m.add("s1", 1, title)
            expect("a hook session whose claude ended: stays gone after a late write", m.pass(2), [])
        }
        on { m in
            m.add("s1", 0, prompt, answer)
            expect("first seen finished, without a claude: no row", m.pass(5), [])
            m.add("s1", 10, prompt)
            expect("... until its next prompt", m.pass(10), ["s1 thinking 10"])
            m.add("s1", 20, answer)
            expect("... which then ends as usual", m.pass(20), ["s1 done -"])
        }
        on { m in
            m.claude(10); m.add("s1", 0, prompt, answer)
            expect("first seen finished, with its claude: a resting row", m.pass(5), ["s1 done -"])
        }
        on { m in
            m.world.files["s1"] = ["state": "thinking", "source": "transcript", "pid": 0]; m.add("s1", 0, prompt, answer)
            expect("a file left by an earlier run is brought up to date", m.pass(5), ["s1 done -"])
        }
        on { m in
            m.add("s1", 0, prompt); m.pass(1); m.pass(901)
            expect("no claude and quiet for 15 minutes: no longer followed", m.sessions.sessions.count, 0)
        }

        // MARK: which claude
        for _ in 1...5 {   // dictionary order varies
            on { m in
                m.claude(10, "s1"); m.claude(11, "s2"); m.add("s2", 0, prompt); m.add("s1", 0, prompt); m.pass(1)
                expect("two in one folder: matched by the session they name", [m.pid("s1"), m.pid("s2")], [10, 11])
            }
            on { m in
                m.claude(10, "s2"); m.add("s1", 0, prompt); m.add("s2", 0, prompt); m.pass(1)
                expect("a claude that names a session isn't given to another in its folder", [m.pid("s1"), m.pid("s2")], [0, 10])
            }
            on { m in
                m.claude(10); m.add("s1", 0, prompt); m.add("s2", 50, prompt); m.pass(51)
                expect("two sessions, one claude: it belongs to the newer one", [m.pid("s1"), m.pid("s2")], [0, 10])
            }
        }
        on { m in
            m.claude(10, nested: true); m.add("s1", 0, prompt); m.pass(1)
            expect("a claude inside a claude (its search tool, claude -p) isn't matched by folder", m.pid("s1"), 0)
        }
        expect("which claudes run inside another", MacWorld.nested([(1, 0, false), (10, 1, true), (11, 10, true), (12, 10, false), (13, 12, true), (20, 1, true)]
            .map { Procs.P(pid: $0.0, ppid: $0.1, name: $0.2 ? "claude" : "zsh", start: 0) }), [11, 13])
        let other = ["CLAUDE_CODE_LAUNCHED_BY_SESSION_IDS": "s9"]
        expect("the session in the arguments", Procs.session(args: ["claude", "--resume=s1"], env: other), "s1")
        expect("... as the next argument", Procs.session(args: ["claude", "--resume", "s1"], env: other), "s1")
        expect("... with the short option", Procs.session(args: ["claude", "-r", "s1"], env: other), "s1")
        expect("the session in CLAUDE_CODE_ARGS_FROM_ENV (Claude app)", Procs.session(args: ["claude", "--args-from-env"],
            env: other.merging(["CLAUDE_CODE_ARGS_FROM_ENV": #"["--verbose","--session-id=s1","--model","x"]"#]) { $1 }), "s1")
        expect("no session named: the one that started it doesn't count", Procs.session(args: ["claude"], env: other), "")
        expect("a fork gets a new id, so --resume isn't it", Procs.session(args: ["claude", "--resume", "s1", "--fork-session"], env: [:]), "")

        // MARK: reading a real file
        let file = NSTemporaryDirectory() + "step-\(getpid()).jsonl"
        defer { try? FileManager.default.removeItem(atPath: file) }
        func put(_ s: String) { FileManager.default.createFile(atPath: file, contents: Data(s.utf8)) }
        func read(_ after: UInt64?) -> [String] {
            let r = MacWorld.lines(file, after: after, window: 10)
            return r.lines.map(String.init) + ["\(r.end)", r.fromStart ? "start" : "more"]
        }
        put("one\ntwo\n")
        expect("a short file is read whole", read(nil), ["one", "two", "8", "start"])
        put("one\ntwo\nthree\nfo")
        expect("then only what was added, without the half-written line", read(8), ["three", "14", "more"])
        put("one\ntwo\nthree\nfour\n")
        expect("... which comes with the next read", read(14), ["four", "19", "more"])
        expect("nothing added: nothing read", read(19), ["19", "more"])
        expect("a long file: whole lines from its end", read(nil), ["four", "19", "start"])
        put("öööööö\nx\n")
        expect("a cut inside a letter", read(nil), ["x", "15", "start"])
        put("new\n")
        expect("a file that got shorter is read anew", read(19), ["new", "4", "start"])

        print(fails == 0 ? "\nall passed" : "\n\(fails) failed")
        exit(fails == 0 ? 0 : 1)
    }
}
