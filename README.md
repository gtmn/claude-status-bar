

A tiny macOS menu bar app that shows **Claude Code's live status**: an animated Claude icon while it's thinking or running a tool, a yellow dot when it's awaiting your permission, and the elapsed time of the current turn. Lightweight, no window, no dock icon, no usage dashboards.

Built so you can tab away during a long "thinking" stretch and still see, at a glance, whether Claude is working, waiting on you, or done.

<img width="480" height="383" alt="Screen Recording 2026-07-10 at 12 32 23 AM" src="https://github.com/user-attachments/assets/f5d77b7c-f41d-4276-b28f-e1cf655fd323" />

> [!WARNING]
> **Mostly written with AI.** This fork's changes were built largely with AI coding tools and
> reviewed lightly, with no security audit. It adds hooks to `~/.claude/settings.json` that run
> its binary on every Claude Code event; `--uninstall` removes them.

> [!NOTE]
> **This is a fork** of [m1ckc3s/claude-status-bar](https://github.com/m1ckc3s/claude-status-bar) with **Node-free hooks**: Claude Code's hooks call the app's own binary (`ClaudeStatusBar --hook <event>`) instead of `node update.js`, and the app wires them into `~/.claude/settings.json` itself (`--install` / `--uninstall`). Upstream needs Node.js; without it, the first launch can't install the hooks and the icon silently never moves. Everything else is upstream 0.4.5. Built on upstream [#20](https://github.com/m1ckc3s/claude-status-bar/pull/20) (native hooks) and the lessons of [#48](https://github.com/m1ckc3s/claude-status-bar/pull/48) (no version-specific paths in hook lines); see [Fork notes](#fork-notes).
>
> ```bash
> brew uninstall --cask claude-status-bar   # if you have upstream's cask
> brew install gtmn/tap/claude-status-bar-native
> open "$(brew --prefix)/opt/claude-status-bar-native/Claude Status Bar.app"
> ```

## Install

### Homebrew (recommended)

```bash
brew install --cask claude-status-bar && open -a "Claude Status Bar"
```

The one launch at the end matters: it wires up the Claude Code hooks automatically. After that it starts itself whenever Claude Code runs.

**Already using the app from the DMG?** The same command switches you to Homebrew. Your settings and hooks carry over, and the old copy cleans itself up on first launch. Full details, edge cases, and the tested upgrade matrix: **[HOMEBREW.md](HOMEBREW.md)**.

> [!IMPORTANT]
> **Updated (or installed) mid-session?** Sessions already open appear the next time they do something (a prompt or a tool call). Starting a new `claude` session also works.

### DMG

*Signed and notarized by Apple*

1. Download the latest `ClaudeStatusBar.dmg` from [Releases](../../releases).
2. Open it and drag **Claude Status Bar** into Applications.
3. Launch it once. On first launch it wires up the Claude Code hooks for you automatically.
4. Start a new Claude Code session, the icon appears whenever Claude Code is running.

## Updating

The menu tells you when an update is ready. Installed via brew, it shows **Update via brew** with a copy button (paste the command in your terminal); it appears once Homebrew can actually deliver the new version, which can lag a release by up to a day. Installed via DMG, **Update available** opens the releases page, plus a one-click **Switch to Homebrew** option.

Or just run `brew upgrade --cask claude-status-bar` (brew), or download the latest DMG and drag it into Applications (manual). Hooks refresh themselves on the next launch; nothing to run by hand. **Upgrading from 0.3.x via DMG? Launch the app once after dragging**, that's what retires the old-named copy ([details](HOMEBREW.md#faq--troubleshooting)).

## What it shows

- **Thinking / working** — the icon animates, with a live `1m 1s` timer.
- **Running a tool** — a short label (`Editing`, `Reading`, `Running command`, `Using tool`, …).
- **Awaiting permission** — a paused yellow dot, in both the CLI and the Desktop app.
- **Idle / done** — rests on the Claude logo.

Everything is controlled from the menu:

- **Show timer:** toggle the elapsed `1m 1s` clock.
- **Show text:** show the status label next to the icon (`Manifesting…`, `Percolating…`, `Editing`, `Running command`), or turn it off for an icon-only menu bar (on by default).
- **Animation style:**
  - **Spark**, the web/chat "morph" spark
  - **Unicode**, the terminal glyph spinner
  - **Clawd™**, a pixel-art Clawd crab that scuttles while Claude works
  - **Orbit**, three dots that orbit, merge and breathe
- **Icon color:** **Orange** or **System** (adaptive black/white). All four styles follow this setting: in System mode Clawd™ renders as a shaded monochrome silhouette that matches the menu bar.
- **Version and update:** the menu shows your current version and tells you when an update is ready (see [Updating](#updating)).

### Where it works

| Surface | Tracked? |
|---|---|
| Claude Code CLI (terminal) | ✅ |
| Claude Code Desktop — **Code** tab | ✅ |
| Cursor (Claude Code extension) | ✅ |
| Claude Desktop — **Chat/Cowork** tab | ❌ |

**Multi-session support.** When several Claude Code sessions run at once (multiple terminals, or a terminal plus the desktop app), the menu bar surfaces the highest-priority one: a session awaiting your permission is never hidden behind one that's thinking. The dropdown lists every live session. Precise per-tab focus is in progress: **[issue #19 →](https://github.com/m1ckc3s/claude-status-bar/issues/19)**.

## How it works

> [!NOTE]
> You don't open this app; it opens itself when a Claude Code session starts, and quits when none is running. The only manual launch is the very first one after install, to set up the hooks. Opened by hand with no session active, it quits again after a few seconds. That's normal.

The app is stateless. Claude Code fires hooks as it works; the app polls those updates and aggregates them across every live session into a single icon, a permission dot if one needs you, animating if any session is working, resting when all are idle. It launches itself when Claude Code opens and quits when nothing's running, so there's nothing to manage.

The installer merges its hooks into `~/.claude/settings.json` (backing it up first), and the app's only network activity is a once-a-day update check against GitHub's and Homebrew's public APIs ([details](PRIVACY.md)).

## Requirements

- macOS 12+, [Claude Code](https://claude.com/claude-code) (CLI or the Desktop app); Node.js only for the Claude Code plugin install

## Troubleshooting

See [Troubleshooting](TROUBLESHOOTING.md)

## Uninstall

```bash
node "/Applications/Claude Status Bar.app/Contents/Resources/uninstall.js"   # removes only our hooks
brew uninstall --zap claude-status-bar                                       # removes the app + every file it created
```

Installed manually instead of via brew? Skip the second line and drag the app to the Trash.

## Fork notes

- **Hook lines** look like `if [ -x '<app>/Contents/MacOS/ClaudeStatusBar' ]; then exec '<app>/Contents/MacOS/ClaudeStatusBar' --hook pre; fi`. `exec` makes the binary's parent the `claude` process (the app's liveness check); the `-x` test keeps a Mac without the app quiet when `settings.json` is shared between Macs (dotfiles). A Homebrew copy writes its stable `…/opt/claude-status-bar-native/…` path, never the versioned Cellar one.
- **The installer** keeps other tools' hooks, replaces upstream's Node hook lines, refuses to touch a `settings.json` that isn't valid JSON, backs it up once (`settings.json.bak-statusbar`), writes through a symlinked `settings.json` instead of replacing the link, and writes nothing when the hooks are already there, so hooks added by hand keep the file exactly as it is. When it does write, keys come out sorted.
- **The app records its pid** in `~/.claude/statusbar/app.pid`: the hooks run the same binary, so `pgrep -x ClaudeStatusBar` would find the hooks themselves.
- **Updates** come from the `gtmn/tap` formula (built from source, ad-hoc signed); the menu offers `brew upgrade gtmn/tap/claude-status-bar-native` once the formula has a newer version.
- **Uninstall:** `"$(brew --prefix)/opt/claude-status-bar-native/Claude Status Bar.app/Contents/MacOS/ClaudeStatusBar" --uninstall`, then `brew uninstall claude-status-bar-native`.
- **Without hooks** (an organisation policy such as `allowManagedHooksOnly` runs only managed hooks): the app reads the transcripts Claude Code writes anyway (`~/.claude/projects/<folder>/<session>.jsonl`, only entry types, tool names and timestamps; nothing kept or sent) and writes the same session files the hooks would. Menu switch **Watch transcripts**, on by default; a session a hook writes for is left to the hook. A pending tool call is running or waiting for your permission answer; the transcript can't tell, so the app checks the session's `claude` process: a Bash command runs in a child process, a permission prompt has none (yellow dot after 5 s, the time auto mode takes to check a call). File tools pending 5 s and AskUserQuestion / ExitPlanMode also show the dot. Not covered: a permission prompt on a web fetch or MCP tool (shown as running), and two terminal sessions in one folder (matched only when one `claude` runs there; desktop sessions name theirs).
- **Clicking a desktop session** opens that session in the Claude app (its own `claude://code/continue?session=local_<id>` link, the id looked up in `~/Library/Application Support/Claude/claude-code-sessions/`), not just the app. Terminal sessions still raise their terminal app.
- **Run it as a service** where hooks don't run (nothing else opens it there): `brew services start claude-status-bar-native` starts it now and at every login, and a service copy doesn't quit itself.
- **CPU:** about 0.6% of one core with 10 of 25 sessions working, 0.13% while they rest (0.4.5.4: 21% and 3%). How that was measured: [BENCHMARKS.md](BENCHMARKS.md).
- **Tests:** `./build.sh && tests/hooks.sh && tests/transcript.sh && tests/watcher.sh`, and `tests/step.sh`, `tests/animation.sh` and `tests/folder.sh` (need no build).

## Acknowledgements

I built this for myself, then open-sourced it because other people might find it handy too, and I'm genuinely thrilled that so many of you do. An extra thank-you to everyone who went the extra mile and contributed code, fixes, and ideas.

**[See the contributors →](ACKNOWLEDGEMENTS.md)**

## Trademark / Not Affiliated

This is an unofficial, open-source side project. **It is not affiliated with, endorsed by, or sponsored by Anthropic.** "Claude" and the Claude spark logo are trademarks of Anthropic, used here nominatively. This project is MIT licensed, but that covers the source code only and conveys no rights to Anthropic's trademarks or brand.

If I'm violating or impeding your trademark, Contact me on X ([@mickces](https://x.com/mickces))
This is a free side project; I'm not monetizing it.

## License

MIT 
