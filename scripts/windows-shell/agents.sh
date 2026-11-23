mimpli() {
    "$MIMPLI_CONTROL_EXE" "$@"
}

mimpli-codex() {
    local result literal
    if [ -n "${MIMPLI_BROWSER_TOKEN:-}" ] && command -v python3 >/dev/null 2>&1; then
        literal=$(python3 -c 'import json,sys; print(json.dumps(sys.argv[1], ensure_ascii=False))' "$MIMPLI_CONTROL_EXE")
        command codex -c 'tui.terminal_title=["app-name","session-id"]' \
            -c "mcp_servers.mimpli_browser.command=$literal" \
            -c 'mcp_servers.mimpli_browser.args=["browser-mcp"]' \
            -c 'mcp_servers.mimpli_browser.enabled=true' "$@"
        result=$?
    else
        command codex -c 'tui.terminal_title=["app-name","session-id"]' "$@"
        result=$?
    fi
    _mimpli_clear_agent codex
    return "$result"
}

mimpli-claude() {
    local result config
    if [ -n "${MIMPLI_BROWSER_TOKEN:-}" ] && command -v python3 >/dev/null 2>&1; then
        config=$(python3 -c 'import json,sys; print(json.dumps({"mcpServers":{"mimpli_browser":{"type":"stdio","command":sys.argv[1],"args":["browser-mcp"]}}}, ensure_ascii=False))' "$MIMPLI_CONTROL_EXE")
        command claude --plugin-dir "$MIMPLI_SHELL_ROOT/../RemoteSession/ClaudeCode" --no-chrome --mcp-config "$config" "$@"
        result=$?
    else
        command claude --plugin-dir "$MIMPLI_SHELL_ROOT/../RemoteSession/ClaudeCode" "$@"
        result=$?
    fi
    _mimpli_clear_agent claude
    return "$result"
}

mimpli-agy() {
    local result
    command agy "$@"
    result=$?
    if [ -t 0 ] && [ -t 1 ]; then _mimpli_clear_agent antigravity; fi
    return "$result"
}

if ! alias codex >/dev/null 2>&1 && ! typeset -f codex >/dev/null 2>&1; then
    codex() { mimpli-codex "$@"; }
fi
if ! alias claude >/dev/null 2>&1 && ! typeset -f claude >/dev/null 2>&1; then
    claude() { mimpli-claude "$@"; }
fi
if ! alias agy >/dev/null 2>&1 && ! typeset -f agy >/dev/null 2>&1; then
    agy() { mimpli-agy "$@"; }
fi
