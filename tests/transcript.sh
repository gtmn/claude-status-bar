#!/bin/bash
# Tests the transcript fallback's state logic (Sources/TranscriptWatcher.swift) on made-up
# transcripts, through `ClaudeStatusBar --transcript-state <file> <now> <yes|no|unknown>`
# (the last argument: does the session's claude have a child process started since the call).
# Run after ./build.sh:  tests/transcript.sh
set -euo pipefail
cd "$(dirname "$0")/.."

BIN="$PWD/build/Claude Status Bar.app/Contents/MacOS/ClaudeStatusBar"
[[ -x "$BIN" ]] || { echo "Build first: ./build.sh"; exit 1; }
DIR="$(mktemp -d)"
trap 'rm -rf "$DIR"' EXIT
F="$DIR/s.jsonl"

T0=1800000000                     # the prompt
ts() { date -u -r $((T0 + $1)) +%Y-%m-%dT%H:%M:%S.123Z; }
prompt() { echo "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"$2\"},\"timestamp\":\"$(ts $1)\",\"cwd\":\"/tmp/proj\",\"entrypoint\":\"cli\",\"isSidechain\":false}"; }
tooluse() { echo "{\"type\":\"assistant\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"tool_use\",\"id\":\"$2\",\"name\":\"$3\",\"input\":{}}],\"stop_reason\":\"tool_use\"},\"timestamp\":\"$(ts $1)\",\"isSidechain\":${4:-false}}"; }
result() { echo "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"$2\",\"content\":\"x\"}]},\"timestamp\":\"$(ts $1)\",\"isSidechain\":false}"; }
answer() { echo "{\"type\":\"assistant\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"ok\"}],\"stop_reason\":\"end_turn\"},\"timestamp\":\"$(ts $1)\",\"isSidechain\":false}"; }
meta() { echo "{\"type\":\"last-prompt\",\"lastPrompt\":\"x\",\"sessionId\":\"s\"}"; }

fails=0
# expect <name> <seconds after the prompt> <child yes|no|unknown> <expected "state|label|tool|startedAt">
expect() {
  local got; got=$("$BIN" --transcript-state "$F" $((T0 + $2)) "$3" | cut -d'|' -f1-4)
  if [[ "$got" == "$4" ]]; then echo "ok   $1"; else echo "FAIL $1: got '$got', want '$4'"; fails=$((fails + 1)); fi
}

{ meta; } > "$F"
expect "only bookkeeping lines: nothing to show" 1 unknown "none"

{ prompt 0 "hi"; meta; } > "$F"
expect "prompt: thinking, timer from the prompt" 3 unknown "thinking|Thinking…||$T0"

{ prompt 0 "hi"; tooluse 1 t1 Bash; } > "$F"
expect "Bash just called: running" 3 no "tool|Running command|Bash|$T0"
expect "Bash with a child process: running" 60 yes "tool|Running command|Bash|$T0"
expect "Bash, no child after 5 s: awaiting permission" 7 no "permission|Awaiting permission|Bash|0"
expect "Bash, process unknown: running (no guess)" 60 unknown "tool|Running command|Bash|$T0"

{ prompt 0 "hi"; tooluse 1 t1 Edit; } > "$F"
expect "Edit pending briefly: running" 3 unknown "tool|Editing|Edit|$T0"
expect "Edit pending 5 s: awaiting permission" 7 unknown "permission|Awaiting permission|Edit|0"

{ prompt 0 "hi"; tooluse 1 t1 AskUserQuestion; } > "$F"
expect "AskUserQuestion: waiting for you" 3 unknown "permission|Waiting for you|AskUserQuestion|0"

{ prompt 0 "hi"; tooluse 1 t1 WebFetch; } > "$F"
expect "WebFetch pending long, no child: still running" 120 no "tool|Browsing web|WebFetch|$T0"

{ prompt 0 "hi"; tooluse 1 t1 Bash; result 4 t1; meta; } > "$F"
expect "result in: thinking again" 9 no "thinking|Thinking…||$T0"

{ prompt 0 "hi"; tooluse 1 t1 Read; tooluse 1 t2 Bash; result 2 t1; } > "$F"
expect "two calls, one answered: the other is pending" 9 no "permission|Awaiting permission|Bash|0"

{ prompt 0 "hi"; tooluse 1 t1 Bash; result 4 t1; answer 6; meta; meta; } > "$F"
expect "end_turn: done" 30 no "done|Done||0"

{ prompt 0 "hi"; tooluse 1 t1 Bash; echo "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"[Request interrupted by user for tool use]\"}]},\"timestamp\":\"$(ts 5)\",\"isSidechain\":false}"; } > "$F"
expect "interrupted: done" 30 no "done|Done||0"

{ prompt 0 "hi"; tooluse 1 t1 Bash; result 2 t1; tooluse 3 s1 Edit true; } > "$F"
expect "subagent (sidechain) lines are ignored" 30 unknown "thinking|Thinking…||$T0"

{ prompt 0 "first"; answer 2; prompt 100 "second"; } > "$F"
expect "a new prompt after a finished turn: thinking, new timer" 103 unknown "thinking|Thinking…||$((T0 + 100))"

# A multi-MB transcript: only the end is read, and a line cut by the window is skipped.
{ prompt 0 "old"; /usr/bin/python3 -c 'print("{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"" + "x" * 3000000 + "\"}]}}")'; prompt 50 "new"; tooluse 51 t9 Grep; } > "$F"
expect "big file: the end is read" 53 unknown "tool|Searching|Grep|$((T0 + 50))"

echo '{"type":"user", broken' > "$F"; prompt 0 "hi" >> "$F"
expect "a broken line is skipped" 2 unknown "thinking|Thinking…||$T0"

echo
if (( fails )); then echo "$fails failed"; exit 1; fi
echo "all passed"
