#!/bin/bash
# Tests which transcripts the watcher (Sources/TranscriptWatcher.swift) reads, in a throwaway HOME,
# through `ClaudeStatusBar --transcript-watch` (one pass; prints "<session>|<times parsed>|<pid>"
# and "processes|<times all processes were listed>").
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

# A process called `claude`, running in the sessions' folder.
cp /bin/sleep "$ROOT/claude"
codesign --force --sign - "$ROOT/claude" 2>/dev/null
( cd "$ROOT/work" && exec "$ROOT/claude" 120 ) &
CLAUDE_PID=$!

transcript() { echo "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"hi\"},\"timestamp\":\"$(date -u +%Y-%m-%dT%H:%M:%S.000Z)\",\"cwd\":\"$ROOT/work\",\"entrypoint\":\"cli\"}" > "$PROJECT/$1.jsonl"; }
state() { echo "$2" > "$STATE/$1.json"; }

fails=0
expect() { if [[ "$2" == "$3" ]]; then echo "ok   $1"; else echo "FAIL $1: got '$2', want '$3'"; fails=$((fails + 1)); fi; }
line() { grep "^$1|" <<<"$OUT" || true; }
reset() { rm -f "$STATE"/* "$PROJECT"/*; }

transcript plain
OUT="$("$BIN" --transcript-watch)"
expect "no hook: the transcript is read and matched to its claude" "$(line plain)" "plain|1|$CLAUDE_PID"
expect "no hook: the watcher writes the session's state" "$(grep -c '"source":"transcript"' "$STATE/plain.json")" "1"
OUT="$("$BIN" --transcript-watch)"
expect "the watcher's own state file: still read" "$(line plain)" "plain|1|$CLAUDE_PID"

reset; transcript hooked
HOOK="{\"state\":\"thinking\",\"sessionId\":\"hooked\",\"cwd\":\"$ROOT/work\",\"pid\":$CLAUDE_PID}"
state hooked "$HOOK"
OUT="$("$BIN" --transcript-watch)"
expect "a hook covers the session: its transcript isn't read" "$(line hooked)" "hooked|0|$CLAUDE_PID"
expect "hooks cover every session: processes aren't listed" "$(line processes)" "processes|0"
expect "a hook covers the session: its state file is untouched" "$(<"$STATE/hooked.json")" "$HOOK"

# Both run in the same folder; the one claude there is the hook session's. Dictionary order varies
# between runs, so look a few times.
transcript other; got=""
for _ in 1 2 3 4 5; do rm -f "$STATE/other.json"; OUT="$("$BIN" --transcript-watch)"; got+="$(line other) "; done
expect "a hook session's claude isn't given to another session" "$got" "other|1|0 other|1|0 other|1|0 other|1|0 other|1|0 "

reset; transcript nopid
state nopid "{\"state\":\"thinking\",\"sessionId\":\"nopid\",\"cwd\":\"$ROOT/work\",\"pid\":0}"
OUT="$("$BIN" --transcript-watch)"
expect "a hook file without a pid: matched by folder, still not read" "$(line nopid)" "nopid|0|$CLAUDE_PID"

reset; transcript gone
state gone "{\"state\":\"thinking\",\"sessionId\":\"gone\",\"cwd\":\"$ROOT/work\",\"pid\":99999999}"
OUT="$("$BIN" --transcript-watch)"
expect "a hook session whose process ended: no longer followed" "$OUT" "processes|0"

reset; transcript hooked; state hooked "$HOOK"; transcript other
OUT="$("$BIN" --transcript-watch)"
expect "one session without a hook: processes are listed once" "$(line processes)" "processes|1"

echo
if (( fails )); then echo "$fails failed"; exit 1; fi
echo "all passed"
