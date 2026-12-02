#!/bin/bash
# Tests the native hooks (Sources/Hooks.swift) against a throwaway HOME: each hook event writes
# the session file the app reads, and --install / --uninstall merge settings.json safely.
# Run after ./build.sh:  tests/hooks.sh
set -euo pipefail
cd "$(dirname "$0")/.."

BIN="$PWD/build/Claude Status Bar.app/Contents/MacOS/ClaudeStatusBar"
[[ -x "$BIN" ]] || { echo "Build first: ./build.sh"; exit 1; }

# A HOME with a space and quotes in it, like PR #48's test, to catch quoting mistakes.
ROOT="$(mktemp -d)"
trap 'rm -rf "$ROOT"' EXIT
export HOME="$ROOT/home \$\`\"' test"
mkdir -p "$HOME/.claude"
export CLAUDE_STATUSBAR_NO_LAUNCH=1
SETTINGS="$HOME/.claude/settings.json"
STATE="$HOME/.claude/statusbar/state.d"

fails=0
pass() { echo "ok   $1"; }
fail() { echo "FAIL $1"; fails=$((fails + 1)); }
check() { if eval "$2"; then pass "$1"; else fail "$1"; fi; }
# json <file> <python expression on d>
json() { /usr/bin/python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print($2)" "$1"; }
hook() { echo "$2" | "$BIN" --hook "$1"; }

# --- hook events -------------------------------------------------------------------------------

P='{"session_id":"abc/../123","cwd":"/tmp/My Project","tool_name":"Bash","transcript_path":"/tmp/t.jsonl"}'
F="$STATE/abc..123.json"   # the id is sanitised before it becomes a file name

hook start "$P"
check "start seeds an idle, not-yet-started session" \
  '[[ "$(json "$F" "d[\"state\"], d[\"started\"], d[\"project\"]")" == "idle False My Project" ]]'

TERM_PROGRAM=iTerm.app CLAUDE_CODE_ENTRYPOINT=cli hook prompt "$P"
check "prompt: thinking, started, timer running" \
  '[[ "$(json "$F" "d[\"state\"], d[\"label\"], d[\"started\"], d[\"startedAt\"] > 0")" == "thinking Thinking… True True" ]]'
check "prompt: terminal and entrypoint recorded" \
  '[[ "$(json "$F" "d[\"term_program\"], d[\"entrypoint\"], d[\"transcript\"]")" == "iTerm.app cli /tmp/t.jsonl" ]]'
started=$(json "$F" 'd["startedAt"]')

hook pre "$P"
check "pre: tool label, timer kept" \
  '[[ "$(json "$F" "d[\"state\"], d[\"label\"], d[\"tool\"], d[\"startedAt\"]")" == "tool Running command Bash $started" ]]'
check "pre: terminal carried over from the earlier event" '[[ "$(json "$F" "d[\"term_program\"]")" == "iTerm.app" ]]'

hook notify '{"session_id":"abc/../123","message":"Claude is waiting for your input","notification_type":"idle_prompt"}'
check "notify (idle): ignored" '[[ "$(json "$F" "d[\"state\"]")" == "tool" ]]'

hook notify '{"session_id":"abc/../123","message":"Claude needs your permission to use Bash"}'
check "notify (permission): awaiting permission, timer stopped" \
  '[[ "$(json "$F" "d[\"state\"], d[\"label\"], d[\"startedAt\"]")" == "permission Awaiting permission 0" ]]'
check "notify without cwd keeps the project" '[[ "$(json "$F" "d[\"project\"]")" == "My Project" ]]'

hook post "$P"; hook permreq "$P"
check "permreq: awaiting permission" '[[ "$(json "$F" "d[\"state\"]")" == "permission" ]]'

hook stop "$P"
check "stop: done" '[[ "$(json "$F" "d[\"state\"], d[\"label\"]")" == "done Done" ]]'

# The pid is the hook's parent, stepping over a shell: here that's this test script (bash, so
# its parent), and with `exec` (the installed lines) it's the caller itself.
check "pid steps over a shell parent" '[[ "$(json "$F" "d[\"pid\"]")" == "$PPID" ]]'
sh -c "echo '$P' | exec \"\$0\" --hook stop" "$BIN"
check "pid is the caller when exec'd" '[[ "$(json "$F" "d[\"pid\"]")" == "$$" || "$(json "$F" "d[\"pid\"]")" == "$PPID" ]]'

hook bogus '{"session_id":"other"}'
check "unknown event writes nothing" '[[ ! -e "$STATE/other.json" ]]'
check "bad JSON on stdin: no crash" 'echo "not json" | "$BIN" --hook prompt'
check "no state file left half-written" '[[ -z "$(ls "$STATE" | grep "\.tmp$" || true)" ]]'

hook end "$P"
check "end removes the session file" '[[ ! -e "$F" ]]'

# --- installer ---------------------------------------------------------------------------------

# Someone else's hooks, a stale Node-era hook of ours (PR #48's case) and a hand-written key order.
/usr/bin/python3 - "$SETTINGS" <<'EOF'
import json, os, sys
node = "/opt/homebrew/Cellar/node/26.5.0/bin/node '%s/.claude/statusbar/update.js' pre" % os.environ["HOME"]
d = {
    "zeta": 1,
    "alpha": {"keep": "me / slash"},
    "hooks": {
        "PreToolUse": [
            {"matcher": "Bash", "hooks": [{"type": "command", "command": "other-tool check"}]},
            {"matcher": "*", "hooks": [{"type": "command", "command": node}]},
        ],
        "Stop": [{"hooks": [{"type": "command", "command": "other-tool stop"}]}],
    },
}
open(sys.argv[1], "w").write(json.dumps(d, indent=2) + "\n")
EOF
cp "$SETTINGS" "$ROOT/original.json"
mkdir -p "$HOME/.claude/statusbar"; touch "$HOME/.claude/statusbar/update.js"

"$BIN" --install >/dev/null
check "install keeps other settings" '[[ "$(json "$SETTINGS" "d[\"zeta\"], d[\"alpha\"][\"keep\"]")" == "1 me / slash" ]]'
check "install keeps other hooks" \
  '[[ "$(json "$SETTINGS" "\",\".join(h[\"command\"] for e in d[\"hooks\"][\"PreToolUse\"] + d[\"hooks\"][\"Stop\"] for h in e[\"hooks\"] if \"other-tool\" in h[\"command\"])")" == "other-tool check,other-tool stop" ]]'
check "install replaces the Node hook" '! grep -q "bin/node" "$SETTINGS"'
check "install adds all 8 events once" \
  '[[ "$(json "$SETTINGS" "sum(\"--hook\" in h[\"command\"] for v in d[\"hooks\"].values() for e in v for h in e[\"hooks\"])")" == 8 ]]'
check "install backs up the original once" 'cmp -s "$SETTINGS.bak-statusbar" "$ROOT/original.json"'
check "install removes the Node scripts" '[[ ! -e "$HOME/.claude/statusbar/update.js" ]]'

# The installed command runs, with this odd HOME (quoting) and from sh (as Claude Code runs it).
cmd=$(json "$SETTINGS" 'd["hooks"]["SessionStart"][0]["hooks"][0]["command"]')
echo '{"session_id":"viaShell","cwd":"/x"}' | sh -c "$cmd"
check "installed command runs from sh" '[[ "$(json "$STATE/viaShell.json" "d[\"state\"]")" == "idle" ]]'
# Claude Code (not a shell) runs the line through sh: thanks to `exec`, the binary's parent is the
# caller itself, which the app polls for liveness. A Python parent stands in for claude here.
caller=$(/usr/bin/python3 -c 'import os,subprocess,sys; subprocess.run(["sh","-c",sys.argv[1]], input=b"{\"session_id\":\"viaPy\"}"); print(os.getpid())' "$cmd")
check "installed command: pid is the caller (exec)" '[[ "$(json "$STATE/viaPy.json" "d[\"pid\"]")" == "$caller" ]]'
gone="${cmd//$BIN/\/nowhere\/Claude Status Bar.app\/Contents\/MacOS\/ClaudeStatusBar}"
check "a Mac without the app: the hook line exits 0, quietly" '[[ -z "$(echo "{}" | sh -c "$gone" 2>&1)" ]]'

before=$(stat -f %m%z "$SETTINGS"); sleep 1
check "install again: nothing to do" '[[ "$("$BIN" --install)" == *"nothing changed"* ]]'
check "install again: file untouched" '[[ "$(stat -f %m%z "$SETTINGS")" == "$before" ]]'

# settings.json linked from a dotfiles repo stays a link, and the real file gets the hooks.
mkdir -p "$ROOT/dotfiles"; mv "$SETTINGS" "$ROOT/dotfiles/settings.json"; ln -s "$ROOT/dotfiles/settings.json" "$SETTINGS"
"$BIN" --uninstall >/dev/null
check "uninstall keeps the link" '[[ -L "$SETTINGS" ]]'
check "uninstall removes only ours" \
  '[[ "$(json "$SETTINGS" "\",\".join(sorted(d[\"hooks\"])), any(\"--hook\" in h[\"command\"] for v in d[\"hooks\"].values() for e in v for h in e[\"hooks\"])")" == "PreToolUse,Stop False" ]]'
"$BIN" --install >/dev/null
check "install through the link keeps the link" '[[ -L "$SETTINGS" ]]'
check "install through the link writes the real file" 'grep -q -- "--hook prompt" "$ROOT/dotfiles/settings.json"'

# Hooks added by hand (a dotfiles copy, own key order): recognised, nothing rewritten.
cp "$ROOT/dotfiles/settings.json" "$ROOT/handmade.json"
/usr/bin/python3 - "$ROOT/handmade.json" <<'EOF'
import json, sys
p = sys.argv[1]; d = json.load(open(p))
d = {"zeta": d["zeta"], "hooks": d["hooks"], "alpha": d["alpha"]}   # not sorted
open(p, "w").write(json.dumps(d, indent=2, ensure_ascii=False) + "\n")
EOF
cp "$ROOT/handmade.json" "$ROOT/dotfiles/settings.json"
"$BIN" --install >/dev/null
check "hand-made hooks: file left exactly as it was" 'cmp -s "$ROOT/dotfiles/settings.json" "$ROOT/handmade.json"'

echo '{ broken' > "$ROOT/dotfiles/settings.json"
check "malformed settings.json: install fails" '! "$BIN" --install 2>/dev/null'
check "malformed settings.json: left untouched" '[[ "$(cat "$ROOT/dotfiles/settings.json")" == "{ broken" ]]'

rm "$SETTINGS"
"$BIN" --install >/dev/null
check "no settings.json yet: created with the hooks" 'grep -q -- "--hook stop" "$SETTINGS"'

echo
if (( fails )); then echo "$fails failed"; exit 1; fi
echo "all passed"
