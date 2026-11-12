#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

app="$(./scripts/build-app.sh --universal)"
# LaunchServices also inherits its caller's environment; omit log-capture overrides at startup.
env -u NO_COLOR swift scripts/restart-dev.swift "$app"
