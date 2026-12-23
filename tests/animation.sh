#!/bin/bash
# Compiles and runs tests/animation.swift; needs no build of the app.
set -euo pipefail
cd "$(dirname "$0")/.."
OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT
swiftc -parse-as-library Sources/IconAnimation.swift tests/animation.swift -o "$OUT/animation" -framework Cocoa
"$OUT/animation"
