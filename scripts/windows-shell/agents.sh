_mimpli_exec_control() {
    if [ -z "${MIMPLI_CONTROL_EXE:-}" ]; then
        echo "Termiable control CLI is not configured in this shell." >&2
        return 1
    fi
    _mimpli_explicit=0
    for _mimpli_arg in "$@"; do
        case "$_mimpli_arg" in
            --dev|--prod|--config) _mimpli_explicit=1 ;;
        esac
    done
    export WSLENV="${WSLENV:+$WSLENV:}MIMPLI_BROWSER_TOKEN:MIMPLI_PANE_ID"
    if [ "$_mimpli_explicit" -eq 0 ] && [ -n "${MIMPLI_CONTROL_CONFIG:-}" ]; then
        unset _mimpli_explicit _mimpli_arg
        case "$MIMPLI_CONTROL_EXE" in
            *.dll) dotnet "$MIMPLI_CONTROL_EXE" --config "$MIMPLI_CONTROL_CONFIG" "$@" ;;
            *) "$MIMPLI_CONTROL_EXE" --config "$MIMPLI_CONTROL_CONFIG" "$@" ;;
        esac
        return $?
    fi
    unset _mimpli_explicit _mimpli_arg
    case "$MIMPLI_CONTROL_EXE" in
        *.dll) dotnet "$MIMPLI_CONTROL_EXE" "$@" ;;
        *) "$MIMPLI_CONTROL_EXE" "$@" ;;
    esac
}

mimpli() {
    _mimpli_exec_control "$@"
}

cta() {
    if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
        cat <<'EOF'
Usage: cta [--split|-s] [--tab|-t] [agy|claude|codex|opencode|pi] [prompt...]

Open a Chatable agent chat tab in Termiable for the current directory.
  --split, -s       Split the Chatable tab beside the current terminal
  --tab, -t         Open Chatable as a tab in the current dock group
  agy|claude|codex|opencode|pi  Select the initial agent (default: AGY)
EOF
        return 0
    fi

    _cta_split=0
    _cta_agent=""
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --split|-s) _cta_split=1; shift ;;
            --tab|-t) _cta_split=0; shift ;;
            --) shift; break ;;
            agy|claude|codex|opencode|pi)
                if [ -z "$_cta_agent" ]; then
                    _cta_agent="$1"
                    shift
                else
                    break
                fi
                ;;
            *) break ;;
        esac
    done

    _cta_prompt="$*"
    _cta_cwd=$(pwd -P 2>/dev/null || pwd)
    _cta_pane="${MIMPLI_PANE_ID:-}"

    if command -v python3 >/dev/null 2>&1; then
        _cta_ctrl_json=$(python3 -c '
import json, re, sys
cwd, pane, agent, prompt, split = sys.argv[1:6]
obj = {"directory": cwd}
if pane and re.fullmatch(r"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}", pane):
    obj["pane_id"] = pane
if agent: obj["agent"] = agent
if prompt.strip(): obj["prompt"] = prompt.strip()
if split == "1": obj["split"] = True
print(json.dumps(obj, ensure_ascii=False))
' "$_cta_cwd" "$_cta_pane" "$_cta_agent" "$_cta_prompt" "$_cta_split")
    else
        _cta_esc_cwd=$(printf '%s' "$_cta_cwd" | sed 's/\\/\\\\/g; s/"/\\"/g')
        _cta_ctrl_json="{\"directory\":\"$_cta_esc_cwd\""
        if [ -n "$_cta_agent" ]; then _cta_ctrl_json="$_cta_ctrl_json,\"agent\":\"$_cta_agent\""; fi
        if [ "$_cta_split" = "1" ]; then _cta_ctrl_json="$_cta_ctrl_json,\"split\":true"; fi
        _cta_ctrl_json="$_cta_ctrl_json}"
        unset _cta_esc_cwd
    fi

    if [ -n "${MIMPLI_CONTROL_CONFIG:-}" ] && [ -n "${MIMPLI_CONTROL_EXE:-}" ] && [ -r "${MIMPLI_CONTROL_EXE}" ]; then
        if _mimpli_exec_control --config "$MIMPLI_CONTROL_CONFIG" call chatable_open "$_cta_ctrl_json" >/dev/null 2>&1; then
            unset _cta_split _cta_agent _cta_prompt _cta_cwd _cta_pane _cta_ctrl_json
            return 0
        fi
    fi

    if command -v python3 >/dev/null 2>&1; then
        _cta_b64=$(python3 -c '
import base64, json, sys
cwd, agent, prompt, split = sys.argv[1:5]
obj = {"cwd": cwd, "directory": cwd}
if agent: obj["agent"] = agent
if prompt.strip(): obj["prompt"] = prompt.strip()
if split == "1": obj["split"] = True
print(base64.b64encode(json.dumps(obj, ensure_ascii=False).encode("utf-8")).decode("ascii"), end="")
' "$_cta_cwd" "$_cta_agent" "$_cta_prompt" "$_cta_split")
    else
        _cta_b64=$(printf '%s' "$_cta_ctrl_json" | base64 | tr -d '\r\n')
    fi

    unset _cta_split _cta_agent _cta_prompt _cta_cwd _cta_pane _cta_ctrl_json

    if [ -t 1 ]; then
        if [ -n "${TMUX:-}" ]; then
            printf '\033Ptmux;\033\033]7503;%s\007\033\\' "$_cta_b64"
        else
            printf '\033]7503;%s\007' "$_cta_b64"
        fi
        unset _cta_b64
        return 0
    elif [ -w /dev/tty ]; then
        if [ -n "${TMUX:-}" ]; then
            printf '\033Ptmux;\033\033]7503;%s\007\033\\' "$_cta_b64" >/dev/tty
        else
            printf '\033]7503;%s\007' "$_cta_b64" >/dev/tty
        fi
        unset _cta_b64
        return 0
    fi

    unset _cta_b64
    echo "cta must be run inside a Termiable terminal." >&2
    return 1
}

_mimpli_run_codex() {
    if [ -n "${MIMPLI_BROWSER_TOKEN:-}" ] && [ -n "${MIMPLI_CONTROL_EXE:-}" ] && command -v python3 >/dev/null 2>&1; then
        export WSLENV="${WSLENV:+$WSLENV:}MIMPLI_BROWSER_TOKEN:MIMPLI_PANE_ID"
        _mc_cmd=$(python3 -c 'import json,sys; print(json.dumps(sys.argv[1], ensure_ascii=False))' "$MIMPLI_CONTROL_EXE")
        if [ -n "${MIMPLI_CONTROL_CONFIG:-}" ]; then
            _mc_args=$(python3 -c 'import json,sys; print(json.dumps(["--config", sys.argv[1], "browser-mcp"], ensure_ascii=False))' "$MIMPLI_CONTROL_CONFIG")
        else
            _mc_args='["browser-mcp"]'
        fi
        command codex -c 'tui.terminal_title=["app-name","session-id"]' \
            -c "mcp_servers.mimpli_browser.command=$_mc_cmd" \
            -c "mcp_servers.mimpli_browser.args=$_mc_args" \
            -c 'mcp_servers.mimpli_browser.enabled=true' "$@"
        _mc_res=$?
        unset _mc_cmd _mc_args
    else
        command codex -c 'tui.terminal_title=["app-name","session-id"]' "$@"
        _mc_res=$?
    fi
    _mimpli_clear_agent codex
    return "$_mc_res"
}

_mimpli_run_claude() {
    _mcl_plugin=""
    for _mcl_cand in "${MIMPLI_CLAUDE_PLUGIN_DIR:-}" "$MIMPLI_SHELL_ROOT/../RemoteSession/ClaudeCode" "$MIMPLI_SHELL_ROOT/../ClaudeCode" "$MIMPLI_SHELL_ROOT/../claude-code"; do
        if [ -n "$_mcl_cand" ] && [ -d "$_mcl_cand" ]; then
            _mcl_plugin="$_mcl_cand"
            break
        fi
    done
    unset _mcl_cand

    _mcl_skip=0
    for _mcl_arg in "$@"; do
        case "$_mcl_arg" in
            --help|-h|--version|-v) _mcl_skip=1 ;;
        esac
    done
    unset _mcl_arg

    if [ "$_mcl_skip" -eq 0 ] && [ -n "${MIMPLI_BROWSER_TOKEN:-}" ] && [ -n "${MIMPLI_CONTROL_EXE:-}" ] && command -v python3 >/dev/null 2>&1; then
        export WSLENV="${WSLENV:+$WSLENV:}MIMPLI_BROWSER_TOKEN:MIMPLI_PANE_ID"
        _mcl_cfg=$(python3 -c '
import json, sys
exe, cfg = sys.argv[1], sys.argv[2]
args = ["--config", cfg, "browser-mcp"] if cfg else ["browser-mcp"]
print(json.dumps({"mcpServers":{"mimpli_browser":{"type":"stdio","command":exe,"args":args}}}, ensure_ascii=False))
' "$MIMPLI_CONTROL_EXE" "${MIMPLI_CONTROL_CONFIG:-}")
        if [ -n "$_mcl_plugin" ]; then
            command claude --plugin-dir "$_mcl_plugin" --no-chrome --mcp-config "$_mcl_cfg" "$@"
        else
            command claude --no-chrome --mcp-config "$_mcl_cfg" "$@"
        fi
        _mcl_res=$?
        unset _mcl_cfg
    else
        if [ -n "$_mcl_plugin" ]; then
            command claude --plugin-dir "$_mcl_plugin" "$@"
        else
            command claude "$@"
        fi
        _mcl_res=$?
    fi
    unset _mcl_plugin _mcl_skip
    _mimpli_clear_agent claude
    return "$_mcl_res"
}

_mimpli_should_inject_agy_browser() {
    [ -n "${MIMPLI_AGY_BROWSER_DIR:-}" ] && [ -d "${MIMPLI_AGY_BROWSER_DIR}" ] || return 1
    case "${1:-}" in
        acp|agent|agents|auth|changelog|conversations|help|install|login|logout|mcp|mic-serve|models|plugin|plugins|remote-control|update|usage|version)
            return 1
            ;;
    esac
    for _magy_arg in "$@"; do
        case "$_magy_arg" in
            --help|-h|--version|-v|-V|--mcp-config|--mcp-config=*)
                unset _magy_arg
                return 1
                ;;
        esac
    done
    unset _magy_arg
    return 0
}

_mimpli_run_agy() {
    if _mimpli_should_inject_agy_browser "$@"; then
        export WSLENV="${WSLENV:+$WSLENV:}MIMPLI_BROWSER_TOKEN:MIMPLI_PANE_ID"
        command agy --add-dir "$MIMPLI_AGY_BROWSER_DIR" "$@"
        _magy_res=$?
    else
        command agy "$@"
        _magy_res=$?
    fi
    _mimpli_clear_agent antigravity
    return "$_magy_res"
}

_mimpli_should_inject_pi_browser() {
    [ -n "${MIMPLI_PI_BROWSER_EXT:-}" ] && [ -f "${MIMPLI_PI_BROWSER_EXT}" ] || return 1
    case "${1:-}" in
        auth|config|help|install|list|mcp|remove|uninstall|update|version)
            return 1
            ;;
    esac
    for _mpi_arg in "$@"; do
        case "$_mpi_arg" in
            --help|-h|--version|-v|--list-models|--no-mcp)
                unset _mpi_arg
                return 1
                ;;
        esac
    done
    unset _mpi_arg
    return 0
}

_mimpli_run_pi() {
    if _mimpli_should_inject_pi_browser "$@"; then
        export WSLENV="${WSLENV:+$WSLENV:}MIMPLI_BROWSER_TOKEN:MIMPLI_PANE_ID"
        command pi -e "$MIMPLI_PI_BROWSER_EXT" "$@"
        _mpi_res=$?
    else
        command pi "$@"
        _mpi_res=$?
    fi
    _mimpli_clear_agent pi
    return "$_mpi_res"
}

_mimpli_run_opencode() {
    command opencode "$@"
    _mopencode_res=$?
    _mimpli_clear_agent opencode
    return "$_mopencode_res"
}

_mimpli_supports_hyphen_funcs=0
if [ -n "${ZSH_VERSION:-}" ]; then
    _mimpli_supports_hyphen_funcs=1
elif [ -n "${BASH_VERSION:-}" ] && ! shopt -oq posix 2>/dev/null; then
    _mimpli_supports_hyphen_funcs=1
fi

if [ "$_mimpli_supports_hyphen_funcs" -eq 1 ]; then
    eval '
    mimpli-codex() { _mimpli_run_codex "$@"; }
    mimpli-claude() { _mimpli_run_claude "$@"; }
    mimpli-agy() { _mimpli_run_agy "$@"; }
    mimpli-pi() { _mimpli_run_pi "$@"; }
    mimpli-opencode() { _mimpli_run_opencode "$@"; }
    termia-codex() { _mimpli_run_codex "$@"; }
    termia-claude() { _mimpli_run_claude "$@"; }
    termia-agy() { _mimpli_run_agy "$@"; }
    termia-pi() { _mimpli_run_pi "$@"; }
    termia-opencode() { _mimpli_run_opencode "$@"; }
    termish-codex() { _mimpli_run_codex "$@"; }
    termish-claude() { _mimpli_run_claude "$@"; }
    termish-agy() { _mimpli_run_agy "$@"; }
    termish-pi() { _mimpli_run_pi "$@"; }
    termish-opencode() { _mimpli_run_opencode "$@"; }
    '
else
    alias mimpli-codex='_mimpli_run_codex'
    alias mimpli-claude='_mimpli_run_claude'
    alias mimpli-agy='_mimpli_run_agy'
    alias mimpli-pi='_mimpli_run_pi'
    alias mimpli-opencode='_mimpli_run_opencode'
    alias termia-codex='_mimpli_run_codex'
    alias termia-claude='_mimpli_run_claude'
    alias termia-agy='_mimpli_run_agy'
    alias termia-pi='_mimpli_run_pi'
    alias termia-opencode='_mimpli_run_opencode'
    alias termish-codex='_mimpli_run_codex'
    alias termish-claude='_mimpli_run_claude'
    alias termish-agy='_mimpli_run_agy'
    alias termish-pi='_mimpli_run_pi'
    alias termish-opencode='_mimpli_run_opencode'
fi
unset _mimpli_supports_hyphen_funcs

if ! alias termia >/dev/null 2>&1 && ! command -v termia >/dev/null 2>&1; then
    alias termia='mimpli'
fi
if ! alias termish >/dev/null 2>&1 && ! command -v termish >/dev/null 2>&1; then
    alias termish='mimpli'
fi
if ! alias codex >/dev/null 2>&1 && ! typeset -f codex >/dev/null 2>&1; then
    codex() { _mimpli_run_codex "$@"; }
fi
if ! alias claude >/dev/null 2>&1 && ! typeset -f claude >/dev/null 2>&1; then
    claude() { _mimpli_run_claude "$@"; }
fi
if ! alias agy >/dev/null 2>&1 && ! typeset -f agy >/dev/null 2>&1; then
    agy() { _mimpli_run_agy "$@"; }
fi
if ! alias pi >/dev/null 2>&1 && ! typeset -f pi >/dev/null 2>&1; then
    pi() { _mimpli_run_pi "$@"; }
fi
if ! alias opencode >/dev/null 2>&1 && ! typeset -f opencode >/dev/null 2>&1; then
    opencode() { _mimpli_run_opencode "$@"; }
fi
