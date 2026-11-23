function mimpli
    "$MIMPLI_CONTROL_EXE" $argv
end

function _mimpli_fish_pwd --on-event fish_prompt
    if test "$PWD" != "$_MIMPLI_LAST_DIRECTORY"
        set -g _MIMPLI_LAST_DIRECTORY "$PWD"
        printf '\033]7;file://localhost%s\007' (string escape --style=url -- "$PWD" | string replace -a %2F /)
    end
end

function mimpli-codex
    if test -n "$MIMPLI_BROWSER_TOKEN"; and command -q python3
        set -l path (python3 -c 'import json,sys;print(json.dumps(sys.argv[1],ensure_ascii=False))' "$MIMPLI_CONTROL_EXE")
        command codex -c 'tui.terminal_title=["app-name","session-id"]' -c "mcp_servers.mimpli_browser.command=$path" \
            -c 'mcp_servers.mimpli_browser.args=["browser-mcp"]' $argv
    else
        command codex -c 'tui.terminal_title=["app-name","session-id"]' $argv
    end
    set -l result $status
    printf '\033]7501;state=clear:app=codex\007\033]0;Mimpli\007'
    return $result
end

function mimpli-claude
    if test -n "$MIMPLI_BROWSER_TOKEN"; and command -q python3
        set -l config (python3 -c 'import json,sys;print(json.dumps({"mcpServers":{"mimpli_browser":{"type":"stdio","command":sys.argv[1],"args":["browser-mcp"]}}}))' "$MIMPLI_CONTROL_EXE")
        command claude --no-chrome --mcp-config "$config" $argv
    else
        command claude $argv
    end
    set -l result $status
    printf '\033]7501;state=clear:app=claude\007\033]7501;state=clear:app=claude-code\007\033]0;Mimpli\007'
    return $result
end

function mimpli-agy
    command agy $argv
    set -l result $status
    if isatty stdin; and isatty stdout
        printf '\033]7501;state=clear:app=antigravity\007'
    end
    return $result
end

functions -q codex; or functions -c mimpli-codex codex
functions -q claude; or functions -c mimpli-claude claude
functions -q agy; or functions -c mimpli-agy agy
if test -n "$MIMPLI_RESUME_THREAD"
    set -l id "$MIMPLI_RESUME_THREAD"
    set -e MIMPLI_RESUME_THREAD
    mimpli-codex resume "$id" --cd "$PWD"
end
