#!/bin/bash
# Compiles the argument builder with the Swift command line tools (no Xcode needed) and runs the checks.
set -e
cd "$(dirname "$0")/.."
OUT="$(mktemp -d)"
cp Tests/ArgsTests.swift "$OUT/main.swift"
swiftc -o "$OUT/argtests" "$OUT/main.swift" Grabby/Services/YTDLPService.swift \
  Grabby/Models/DownloadJob.swift Grabby/Models/VideoInfo.swift 2>&1 | grep -E 'error' || true
"$OUT/argtests" "$@"
