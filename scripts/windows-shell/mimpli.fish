function mimpli
    if test -z "$MIMPLI_CONTROL_EXE"
        echo "Termiable control CLI is not configured in this shell." >&2
        return 1
    end
    set -l explicit 0
    for arg in $argv
        switch "$arg"
            case --dev --prod --config
                set explicit 1
        end
    end
    set -lx WSLENV (string join : $WSLENV MIMPLI_BROWSER_TOKEN MIMPLI_PANE_ID | string trim -c :)
    set -l prefix
    if test $explicit -eq 0; and test -n "$MIMPLI_CONTROL_CONFIG"
        set prefix --config "$MIMPLI_CONTROL_CONFIG"
    end
    if string match -qi '*.dll' -- "$MIMPLI_CONTROL_EXE"
        dotnet "$MIMPLI_CONTROL_EXE" $prefix $argv
    else
        "$MIMPLI_CONTROL_EXE" $prefix $argv
    end
end

function cta
    if test (count $argv) -gt 0; and contains -- $argv[1] -h --help
        echo "Usage: cta [--split|-s] [--tab|-t] [agy|claude|codex|opencode|pi] [prompt...]"
        echo ""
        echo "Open a Chatable agent chat tab in Termiable for the current directory."
        echo "  --split, -s       Split the Chatable tab beside the current terminal"
        echo "  --tab, -t         Open Chatable as a tab in the current dock group"
        echo "  agy|claude|codex|opencode|pi  Select the initial agent (default: AGY)"
        return 0
    end

    set -l split 0
    set -l agent ""
    set -l idx 1
    set -l total (count $argv)
    while test $idx -le $total
        set -l tok $argv[$idx]
        switch "$tok"
            case --split -s
                set split 1
                set idx (math $idx + 1)
            case --tab -t
                set split 0
                set idx (math $idx + 1)
            case --
                set idx (math $idx + 1)
                break
            case agy claude codex opencode pi
                if test -z "$agent"
                    set agent "$tok"
                    set idx (math $idx + 1)
                else
                    break
                end
            case '*'
                break
        end
    end

    set -l prompt_parts
    if test $idx -le $total
        set prompt_parts $argv[$idx..-1]
    end
    set -l prompt_text (string trim -- (string join ' ' -- $prompt_parts))
    set -l cwd (pwd -P 2>/dev/null; or pwd)

    if test -n "$MIMPLI_CONTROL_CONFIG"; and test -n "$MIMPLI_CONTROL_EXE"; and command -q python3
        set -l json (python3 -c '
import json, re, sys
cwd, pane, agent, prompt, split = sys.argv[1:6]
obj = {"directory": cwd}
if pane and re.fullmatch(r"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}", pane):
    obj["pane_id"] = pane
if agent: obj["agent"] = agent
if prompt: obj["prompt"] = prompt
if split == "1": obj["split"] = True
print(json.dumps(obj, ensure_ascii=False))
' "$cwd" "$MIMPLI_PANE_ID" "$agent" "$prompt_text" "$split")
        if mimpli --config "$MIMPLI_CONTROL_CONFIG" call chatable_open "$json" >/dev/null 2>&1
            return 0
        end
    end

    set -l b64 (python3 -c '
import base64, json, sys
cwd, agent, prompt, split = sys.argv[1:5]
obj = {"cwd": cwd, "directory": cwd}
if agent: obj["agent"] = agent
if prompt: obj["prompt"] = prompt
if split == "1": obj["split"] = True
print(base64.b64encode(json.dumps(obj, ensure_ascii=False).encode("utf-8")).decode("ascii"), end="")
' "$cwd" "$agent" "$prompt_text" "$split")
    if isatty stdout
        if set -q TMUX; and test -n "$TMUX"
            printf '\033Ptmux;\033\033]7503;%s\007\033\\' "$b64"
        else
            printf '\033]7503;%s\007' "$b64"
        end
    else if test -w /dev/tty
        if set -q TMUX; and test -n "$TMUX"
            printf '\033Ptmux;\033\033]7503;%s\007\033\\' "$b64" >/dev/tty
        else
            printf '\033]7503;%s\007' "$b64" >/dev/tty
        end
    else
        echo "cta must be run inside a Termiable terminal." >&2
        return 1
    end
end

function _mimpli_fish_pwd --on-event fish_prompt
    if test "$PWD" != "$_MIMPLI_LAST_DIRECTORY"
        set -g _MIMPLI_LAST_DIRECTORY "$PWD"
        printf '\033]7;file://localhost%s\007' (string escape --style=url -- "$PWD" | string replace -a %2F /)
    end
end

function mimpli-codex
    if test -n "$MIMPLI_BROWSER_TOKEN"; and test -n "$MIMPLI_CONTROL_EXE"; and command -q python3
        set -lx WSLENV (string join : $WSLENV MIMPLI_BROWSER_TOKEN MIMPLI_PANE_ID | string trim -c :)
        set -l cmd_json (python3 -c 'import json,sys;print(json.dumps(sys.argv[1],ensure_ascii=False))' "$MIMPLI_CONTROL_EXE")
        set -l args_json '["browser-mcp"]'
        if test -n "$MIMPLI_CONTROL_CONFIG"
            set args_json (python3 -c 'import json,sys;print(json.dumps(["--config",sys.argv[1],"browser-mcp"],ensure_ascii=False))' "$MIMPLI_CONTROL_CONFIG")
        end
        command codex -c 'tui.terminal_title=["app-name","session-id"]' \
            -c "mcp_servers.mimpli_browser.command=$cmd_json" \
            -c "mcp_servers.mimpli_browser.args=$args_json" \
            -c 'mcp_servers.mimpli_browser.enabled=true' $argv
    else
        command codex -c 'tui.terminal_title=["app-name","session-id"]' $argv
    end
    set -l result $status
    if isatty stdin; and isatty stdout
        printf '\033]7501;state=clear:app=codex\007\033]0;Termiable\007'
    end
    return $result
end

function mimpli-claude
    set -l plugin_args
    for cand in "$MIMPLI_CLAUDE_PLUGIN_DIR" "$MIMPLI_SHELL_ROOT/../RemoteSession/ClaudeCode" "$MIMPLI_SHELL_ROOT/../ClaudeCode" "$MIMPLI_SHELL_ROOT/../claude-code"
        if test -n "$cand"; and test -d "$cand"
            set plugin_args --plugin-dir "$cand"
            break
        end
    end
    set -l skip 0
    for arg in $argv
        if contains -- "$arg" --help -h --version -v
            set skip 1
        end
    end
    if test $skip -eq 0; and test -n "$MIMPLI_BROWSER_TOKEN"; and test -n "$MIMPLI_CONTROL_EXE"; and command -q python3
        set -lx WSLENV (string join : $WSLENV MIMPLI_BROWSER_TOKEN MIMPLI_PANE_ID | string trim -c :)
        set -l config (python3 -c '
import json, sys
exe, cfg = sys.argv[1], sys.argv[2]
args = ["--config", cfg, "browser-mcp"] if cfg else ["browser-mcp"]
print(json.dumps({"mcpServers":{"mimpli_browser":{"type":"stdio","command":exe,"args":args}}}, ensure_ascii=False))
' "$MIMPLI_CONTROL_EXE" "$MIMPLI_CONTROL_CONFIG")
        command claude $plugin_args --no-chrome --mcp-config "$config" $argv
    else
        command claude $plugin_args $argv
    end
    set -l result $status
    if isatty stdin; and isatty stdout
        printf '\033]7501;state=clear:app=claude\007\033]7501;state=clear:app=claude-code\007\033]0;Termiable\007'
    end
    return $result
end

function mimpli-agy
    set -l inject 0
    if test -n "$MIMPLI_AGY_BROWSER_DIR"; and test -d "$MIMPLI_AGY_BROWSER_DIR"
        set inject 1
        if test (count $argv) -gt 0
            if contains -- $argv[1] acp agent agents auth changelog conversations help install login logout mcp mic-serve models plugin plugins remote-control update usage version
                set inject 0
            end
        end
        for arg in $argv
            if contains -- "$arg" --help -h --version -v -V --mcp-config; or string match -q '--mcp-config=*' -- "$arg"
                set inject 0
            end
        end
    end
    if test $inject -eq 1
        set -lx WSLENV (string join : $WSLENV MIMPLI_BROWSER_TOKEN MIMPLI_PANE_ID | string trim -c :)
        command agy --add-dir "$MIMPLI_AGY_BROWSER_DIR" $argv
    else
        command agy $argv
    end
    set -l result $status
    if isatty stdin; and isatty stdout
        printf '\033]7501;state=clear:app=antigravity\007\033]0;Termiable\007'
    end
    return $result
end

function mimpli-pi
    set -l inject 0
    if test -n "$MIMPLI_PI_BROWSER_EXT"; and test -f "$MIMPLI_PI_BROWSER_EXT"
        set inject 1
        if test (count $argv) -gt 0
            if contains -- $argv[1] auth config help install list mcp remove uninstall update version
                set inject 0
            end
        end
        for arg in $argv
            if contains -- "$arg" --help -h --version -v --list-models --no-mcp
                set inject 0
            end
        end
    end
    if test $inject -eq 1
        set -lx WSLENV (string join : $WSLENV MIMPLI_BROWSER_TOKEN MIMPLI_PANE_ID | string trim -c :)
        command pi -e "$MIMPLI_PI_BROWSER_EXT" $argv
    else
        command pi $argv
    end
    set -l result $status
    if isatty stdin; and isatty stdout
        printf '\033]7501;state=clear:app=pi\007\033]0;Termiable\007'
    end
    return $result
end

function mimpli-opencode
    command opencode $argv
    set -l result $status
    if isatty stdin; and isatty stdout
        printf '\033]7501;state=clear:app=opencode\007\033]0;Termiable\007'
    end
    return $result
end

functions -q termia; or functions -c mimpli termia
functions -q termish; or functions -c mimpli termish
for name in codex claude agy pi opencode
    functions -q $name; or functions -c mimpli-$name $name
    functions -q termia-$name; or functions -c mimpli-$name termia-$name
    functions -q termish-$name; or functions -c mimpli-$name termish-$name
end

set -l resume_agent "$MIMPLI_RESUME_AGENT"
set -l resume_id "$MIMPLI_RESUME_ID"
if test -z "$resume_id"; and test -n "$MIMPLI_RESUME_THREAD"
    set resume_agent codex
    set resume_id "$MIMPLI_RESUME_THREAD"
end
set -e MIMPLI_RESUME_AGENT
set -e MIMPLI_RESUME_ID
set -e MIMPLI_RESUME_THREAD

if test -n "$resume_id"
    switch (string lower -- "$resume_agent")
        case claude claude-code
            mimpli-claude --resume "$resume_id"
        case agy antigravity
            mimpli-agy --resume "$resume_id"
        case opencode
            mimpli-opencode --session "$resume_id"
        case pi
            mimpli-pi --session "$resume_id"
        case '*'
            mimpli-codex resume "$resume_id" --cd "$PWD"
    end
end
