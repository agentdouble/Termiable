#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

scratch="$(mktemp -d "${TMPDIR:-/tmp}/termish-workspace-benchmark.XXXXXXXX")"
trap 'rm -rf "$scratch"' EXIT
swiftc -O Sources/Termia/WorkspaceName.swift Sources/Termia/SessionAgent.swift Sources/Termia/WorkspaceStore.swift \
    Sources/BrowserModel/ChromiumTab.swift \
    Sources/Termia/SSHConnection.swift Sources/Termia/RemoteTerminalTab.swift \
    Sources/Termia/SessionDockLayout.swift \
    Sources/Termia/LocalTerminalState.swift Sources/Termia/ArchivedWorktree.swift \
    Sources/Termia/WorkspaceSessionIndex.swift Sources/Termia/GitWorktree.swift \
    Benchmarks/Workspace/main.swift -o "$scratch/benchmark"
"$scratch/benchmark"
