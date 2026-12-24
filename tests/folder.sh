#!/bin/bash
# Compiles and runs tests/folder.swift; needs no build of the app.
set -euo pipefail
cd "$(dirname "$0")/.."
OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT
swiftc -parse-as-library Sources/FolderWatch.swift tests/folder.swift -o "$OUT/folder"
"$OUT/folder"
