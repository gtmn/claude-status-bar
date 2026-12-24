# Handoff

State of this fork (gtmn/claude-status-bar) and what's open. Upstream: m1ckc3s/claude-status-bar 0.4.5.
Released through the Homebrew tap `gtmn/tap` as `claude-status-bar-native` (built from source, ad-hoc signed).

## State (2026-12-24)

| Version | What changed |
|---|---|
| 0.4.5.1 | Node-free hooks: `ClaudeStatusBar --hook <event>`, `--install`, `--uninstall` (`Sources/Hooks.swift`). |
| 0.4.5.2 | Transcript fallback for Macs that run no own hooks (`Sources/TranscriptWatcher.swift`); Homebrew `service` block. |
| 0.4.5.3 | A service copy stays running (Homebrew's `sh.brew.*` label). |
| 0.4.5.4 | Clicking a desktop session opens that session in the Claude app. |
| 0.4.5.5 | Much less CPU: macOS plays the icon, transcripts of hook sessions aren't read (see "CPU" below). |
| 0.4.5.6 | Told about session changes instead of polling: the icon reacts at once, less CPU. |

- On `main` after 0.4.5.6, not released: one pass of the transcript fallback is one step, with four fixes (see
  "The fallback's step" below).
- Tests: `./build.sh && tests/hooks.sh && tests/transcript.sh && tests/watcher.sh`, and `tests/step.sh`,
  `tests/animation.sh` and `tests/folder.sh` (need no build). All pass (2026-12-24).
- **Testing and merging:** the tests run locally (no CI). Work happens on a branch `claude/<topic>`; `main` is
  fast-forwarded, pushed and released only after the maintainer's OK.
- `brew test`, `brew audit --strict` and `brew style` pass for the formula.
- Checked live on a Mac where an organisation policy (`allowManagedHooksOnly`) runs only managed hooks: running as a
  service, the transcript fallback showed sessions busy, matched each to its `claude` process, showed the yellow
  dot for a session waiting on AskUserQuestion, and a row click opened that desktop session.

## Decisions and why

- **Hooks run the app's own binary, not Node.** Upstream needs Node.js; without it the first launch can't install
  the hooks and the icon never moves, silently. Based on upstream #20 (native hooks, defensive installer), brought
  up to the current `state.d` format; lessons of #48: no version-specific path in hook lines.
- **Hook lines:** `if [ -x '<app>/…/ClaudeStatusBar' ]; then exec '<app>/…/ClaudeStatusBar' --hook <event>; fi`.
  - `exec`: the binary's parent is the `claude` process, which the app polls for liveness.
  - `-x`: a Mac without the app stays quiet when `settings.json` is shared between Macs (dotfiles).
  - The path is Homebrew's stable `…/opt/claude-status-bar-native/…`, never the versioned Cellar one.
- **The installer** writes through a symlinked `settings.json` (PR #20 would have replaced the link with a file),
  and writes nothing when the hooks are already there, so hooks added by hand keep the file's key order.
- **The app records its pid in `~/.claude/statusbar/app.pid`.** The hooks run the same binary, so
  `pgrep -x ClaudeStatusBar` (upstream, and PR #20) also finds the hooks themselves.
- **Transcript fallback:** reads `~/.claude/projects/<folder>/<session>.jsonl` (entry types, tool names, ids,
  timestamps only) and writes the same `state.d` files the hooks do, marked `"source":"transcript"`.
  Hook-written files win.
  - A pending tool call is running or waiting for a permission answer; the transcript can't tell. The session's
    `claude` process can: a Bash command runs in a child process started after the call; a permission prompt has
    none.
  - The dot after 5 s for Bash without a new child and for pending file tools (5 s: auto mode checks a call
    before it runs); after 1 s for AskUserQuestion and ExitPlanMode.
  - Web, MCP and subagent calls show as running: they can take long, so no dot rather than a wrong one.
  - A session is matched to the `claude` that names it (`--session-id` or `--resume`), else by working folder, only
    when one `claude` is left there; the newest session goes first. By folder, a `claude` that runs inside another one
    doesn't count: Claude Code's search tool shows up as a short-lived process of that name. The Claude app passes its arguments as a JSON list
    in `CLAUDE_CODE_ARGS_FROM_ENV` (seen 2026-12-24). Other variables name *other* sessions, such as the one that
    started this one, so only the two options count.
- **The fallback's step (2026-12-24).** `Sources/TranscriptStep.swift` decides one pass: from what was known and what is
  there now to the state files to write or remove. It asks a `TranscriptWorld` for files, processes and transcript lines:
  the Mac in the app (`MacWorld` in `Sources/TranscriptWatcher.swift`), plain values in `tests/step.swift`. The bugs sat in
  what carries over between passes, which no test reached. It asks only for what it needs: sessions that hooks cover cost
  no reading and no listing.
  - Each pass reads only the lines added since the last one, so the prompt stays known however long the turn gets. First
    seen without its prompt, a session shows no timer rather than a wrong one. The summary a compaction writes isn't a prompt.
  - A session is over once a hook removes its file, until its transcript shows a newer prompt, or once its `claude` ends,
    until any newer turn entry (a process that ended writes nothing, so another one has the session). It stays
    remembered, because its transcript may be touched later and `claude` may go on without it (`/clear`).
  - A session that goes on in another project folder is followed there: the newer transcript counts.
  - First seen finished and without a `claude`: no row. The price: after an app start, a resting terminal session that
    can't be matched stays hidden until its next prompt.
  - Esc writes `idle`, not `done`: the row looks the same as with hooks, and the completion sound doesn't play.
- **CPU (2026-12-23).** On a Mac with working hooks and about 20 sessions the app used 14-18% of a core while something
  worked. Two causes, measured with `sample` and `ps -M`:
  - Setting `button.image` per frame makes AppKit redraw the item and its menu bar snapshot (about 7% of a core at
    15 fps in a bare test app, 0.02% when Core Animation plays the frames). `Sources/IconAnimation.swift` hands all
    frames to a layer above an empty image. With several displays it falls back to a timer.
  - The transcript fallback parsed transcripts of hook sessions (about 50 ms each) before it checked for a hook's file.
    It now checks first, and takes the session's pid and folder from that file.
  - Figures: [BENCHMARKS.md](BENCHMARKS.md).
- **Told about changes instead of polling (0.4.5.6, 2026-12-24).** `FolderWatch` on `state.d` runs `tick()`. A full tick
  every 2 s covers what no file change tells: Esc, an ended process, a missed change. Faster timers run only while the menu
  is open (0.4 s) or the clock shows (0.5 s).
  - Slower on purpose: Esc and a process that ends without a word wait for that 2 s tick. Figures for all three versions, and
    how they were measured: [BENCHMARKS.md](BENCHMARKS.md).
- **Service copy doesn't quit itself** (detected by `XPC_SERVICE_NAME` starting `sh.brew.` or `homebrew.mxcl.`):
  without hooks nothing would reopen it.
- **Desktop row click:** `claude://code/continue?session=local_<id>`, the link the Claude app's own Dock menu uses
  (Claude 6.28899.6); it moves the window to the session without importing a copy (upstream's `resume` link
  imports one, issue #58). `local_<id>` comes from the app's records,
  `~/Library/Application Support/Claude/claude-code-sessions/<org>/<account>/local_*.json`
  (`cliSessionId` → `sessionId`). Fallback: raise the app.
- **Updates** are read from the tap's formula (`raw.githubusercontent.com/gtmn/homebrew-tap/…`), own
  UserDefaults keys (`forkLatestVersion`), so upstream's cached versions don't count.

## Open

- **Open menu in 0.4.5.6:** its live clocks run on a new timer and weren't checked by eye.
- **Yellow dot with real hook sessions:** 0.4.5.5 was checked live (2026-12-24, about 25 hook sessions, one display):
  the icon shows and animates. Still to see there: the yellow dot at a real permission prompt, resting after the turn.
- **Several displays:** the timer fallback was only tested by forcing it on one display. Whether the layer's animation
  also shows on a second menu bar is unknown; if it does, the fallback can go.
- **Limits of the fallback:** a permission prompt on a web fetch or MCP tool shows as running; two terminal
  sessions in one folder aren't told apart (no pid, so no Bash check), and when one of them quits, it can be given the
  other's `claude`.
- **Local commands count as prompts in the fallback** (found 2026-12-24, not fixed): the output of `/model` and the like in a
  resting session's transcript shows it as working until the 15 minute cap.
- **Terminal rows** still only bring the terminal app forward (upstream #19).
- **Upstream:** the Node-free hooks could go back as a fresh PR off upstream's `main` (the maintainer asked for
  one on #20). The plugin install (`hooks/hooks.json`, `hooks/*.js`) is untouched for that reason.

## Releasing

1. Bump the default in `build.sh` (`CSB_VERSION`) and add a CHANGELOG entry; run the tests.
2. Branch, commit, fast-forward `main`, tag `vX.Y.Z.W`, push over SSH (`git push origin main <branch> <tag>`).
3. In the tap: point `url` at the new tag with a zero `sha256`, copy the formula into the tapped copy
   (`brew --repository gtmn/tap`), and run
   `HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_FROM_API=1 brew fetch --build-from-source gtmn/tap/claude-status-bar-native`;
   it prints the real checksum.
4. Set the checksum, `brew style` (not at the same time as `brew audit`; `audit` with `HOMEBREW_NO_INSTALL_FROM_API=1`
   clones all of homebrew/core, 1.5 GB), commit and push the tap; reset the tapped copy (`git checkout`, `git pull`).
5. Without `HOMEBREW_NO_INSTALL_FROM_API` (it makes `upgrade` clone all of homebrew/core too): `brew upgrade --build-from-source gtmn/tap/claude-status-bar-native`, `brew test …`,
   `brew services restart claude-status-bar-native` - only where `brew services list` shows it started; elsewhere
   quit the app and open it again (`restart` would add a login item).
