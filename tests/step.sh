#!/bin/bash
# Compiles and runs tests/step.swift; needs no build of the app.
set -euo pipefail
cd "$(dirname "$0")/.."
OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT
swiftc -parse-as-library Sources/TranscriptStep.swift Sources/TranscriptWatcher.swift Sources/Hooks.swift tests/step.swift -o "$OUT/step"
"$OUT/step"
