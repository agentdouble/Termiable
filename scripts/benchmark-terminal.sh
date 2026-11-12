#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

# Compile the engine as a separate module, just as the app uses it.
scratch="$(mktemp -d "${TMPDIR:-/tmp}/termish-benchmark.XXXXXXXX")"
trap 'rm -rf "$scratch"' EXIT
swiftc -O -whole-module-optimization -parse-as-library -module-name TerminalCore \
    -emit-module -emit-module-path "$scratch/TerminalCore.swiftmodule" \
    -emit-object Sources/TerminalCore/*.swift -o "$scratch/TerminalCore.o"
swiftc -O -I "$scratch" Benchmarks/Terminal/main.swift "$scratch/TerminalCore.o" \
    -o "$scratch/benchmark"
if [[ "${1:-}" == --measure-memory ]]; then
    shift
    /usr/bin/time -l "$scratch/benchmark" "$@"
else
    "$scratch/benchmark" "$@"
fi
