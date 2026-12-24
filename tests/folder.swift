// Tests that a change in the session folder is noticed at once (Sources/FolderWatch.swift).
import Foundation

@main struct Tests {
    static func main() {
        var fails = 0
        func check(_ name: String, _ ok: Bool) { print(ok ? "ok   \(name)" : "FAIL \(name)"); if !ok { fails += 1 } }
        func wait(_ s: Double) { RunLoop.main.run(until: Date(timeIntervalSinceNow: s)) }

        let fm = FileManager.default
        let root = NSTemporaryDirectory() + "folderwatch-\(getpid())", dir = root + "/state.d", file = dir + "/a.json"
        try! fm.createDirectory(atPath: root, withIntermediateDirectories: true)

        func makeDir() { try! fm.createDirectory(atPath: dir, withIntermediateDirectories: true) }
        // Like the hooks: a temp file, renamed over the session's file.
        func write(_ s: String) {
            fm.createFile(atPath: file + ".tmp", contents: Data(s.utf8))
            _ = rename(file + ".tmp", file)
        }

        var calls = 0, seen: String? = nil
        let watch = FolderWatch(dir) {
            calls += 1
            seen = fm.contents(atPath: file).map { String(decoding: $0, as: UTF8.self) }
        }
        func changed(_ act: () -> Void) -> Int { wait(0.3); let before = calls; act(); wait(0.3); return calls - before }

        check("no folder yet: nothing happens", calls == 0)
        makeDir(); watch.check()
        check("a new file is noticed", changed { write("1") } > 0 && seen == "1")
        check("a replaced file is noticed", changed { write("2") } > 0 && seen == "2")
        check("a removed file is noticed", changed { try? fm.removeItem(atPath: file) } > 0 && seen == nil)
        check("a quiet folder makes no calls", changed {} == 0)
        check("checking an unchanged folder makes no calls", changed { watch.check() } == 0)

        let burst = changed { for i in 1...100 { write("\(i)"); wait(0.005) } }
        check("a burst is bundled, and its last write is seen (\(burst) calls)", (1...25).contains(burst) && seen == "100")

        try! fm.removeItem(atPath: dir); wait(0.2); makeDir(); watch.check()
        check("a folder made anew is watched again", changed { write("new") } > 0 && seen == "new")

        print(fails == 0 ? "\nall passed" : "\n\(fails) failed")
        try? fm.removeItem(atPath: root)
        exit(fails == 0 ? 0 : 1)
    }
}
