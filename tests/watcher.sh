#!/bin/bash
# Tests one pass of the transcript fallback with real files and processes (Sources/TranscriptWatcher.swift),
# in a throwaway HOME, through `ClaudeStatusBar --transcript-watch` (prints "<session>|<pid>").
# What a pass decides, and several in a row: tests/step.sh.
# Run after ./build.sh:  tests/watcher.sh
set -euo pipefail
cd "$(dirname "$0")/.."

BIN="$PWD/build/Claude Status Bar.app/Contents/MacOS/ClaudeStatusBar"
[[ -x "$BIN" ]] || { echo "Build first: ./build.sh"; exit 1; }
ROOT="$(cd "$(mktemp -d)" && pwd -P)"
CLAUDE_PID=""
trap '[[ -z "$CLAUDE_PID" ]] || kill "$CLAUDE_PID" 2>/dev/null || true; rm -rf "$ROOT"' EXIT
export HOME="$ROOT/home"
STATE="$HOME/.claude/statusbar/state.d"
PROJECT="$HOME/.claude/projects/p"
mkdir -p "$STATE" "$PROJECT" "$ROOT/work"

# A process called `claude`, running in the sessions' folder. Its shell ends at once, so it doesn't count as
# nested when the tests themselves run inside Claude Code.
cp /bin/sleep "$ROOT/claude"
codesign --force --sign - "$ROOT/claude" 2>/dev/null
CLAUDE_PID="$(cd "$ROOT/work"; "$ROOT/claude" 120 >/dev/null 2>&1 & echo $!)"

transcript() { echo "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"hi\"},\"timestamp\":\"$(date -u +%Y-%m-%dT%H:%M:%S.000Z)\",\"cwd\":\"$ROOT/work\",\"entrypoint\":\"cli\"}" > "$PROJECT/$1.jsonl"; }
state() { echo "$2" > "$STATE/$1.json"; }

fails=0
expect() { if [[ "$2" == "$3" ]]; then echo "ok   $1"; else echo "FAIL $1: got '$2', want '$3'"; fails=$((fails + 1)); fi; }
line() { grep "^$1|" <<<"$OUT" || true; }
reset() { rm -f "$STATE"/* "$PROJECT"/*; }

transcript plain
OUT="$("$BIN" --transcript-watch)"
expect "no hook: the transcript is matched to its claude" "$(line plain)" "plain|$CLAUDE_PID"
expect "no hook: the watcher writes the session's state" "$(grep -c '"source":"transcript"' "$STATE/plain.json")" "1"
echo '{"source":"transcript"}' > "$STATE/plain.json"
OUT="$("$BIN" --transcript-watch)"
expect "the watcher's own state file: written again" "$(grep -c '"state":"thinking"' "$STATE/plain.json")" "1"

reset; transcript hooked
HOOK="{\"state\":\"thinking\",\"sessionId\":\"hooked\",\"cwd\":\"$ROOT/work\",\"pid\":$CLAUDE_PID}"
state hooked "$HOOK"
OUT="$("$BIN" --transcript-watch)"
expect "a hook covers the session: matched by the hook's pid" "$(line hooked)" "hooked|$CLAUDE_PID"
expect "a hook covers the session: its state file is untouched" "$(<"$STATE/hooked.json")" "$HOOK"

reset; transcript gone
state gone "{\"state\":\"thinking\",\"sessionId\":\"gone\",\"cwd\":\"$ROOT/work\",\"pid\":99999999}"
OUT="$("$BIN" --transcript-watch)"
expect "a hook session whose process ended: no longer followed" "$OUT" ""

echo
if (( fails )); then echo "$fails failed"; exit 1; fi
echo "all passed"
