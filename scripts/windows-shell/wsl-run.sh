#!/bin/sh
export TERM=xterm-256color
if device=$(tty 2>/dev/null); then
    case "$device" in /dev/pts/*) printf '\033]7502;%s\007' "$device";; esac
fi
if [ -z "${SHELL:-}" ]; then
    SHELL=$(getent passwd "$(id -u)" | cut -d: -f7)
fi
SHELL=${SHELL:-/bin/sh}
export SHELL
case "${SHELL##*/}" in
    bash)
        exec "$SHELL" --rcfile "$MIMPLI_SHELL_ROOT/bashrc" -i
        ;;
    zsh)
        export MIMPLI_USER_ZDOTDIR="${ZDOTDIR:-$HOME}"
        export ZDOTDIR="$MIMPLI_SHELL_ROOT/zsh"
        exec "$SHELL" -l
        ;;
    fish)
        exec "$SHELL" -ilC 'source "$MIMPLI_SHELL_ROOT/mimpli.fish"'
        ;;
    *)
        if [ -n "${MIMPLI_RESUME_THREAD:-}" ]; then
            codex -c 'tui.terminal_title=["app-name","session-id"]' resume "$MIMPLI_RESUME_THREAD" --cd "$PWD"
            unset MIMPLI_RESUME_THREAD
        fi
        exec "$SHELL" -l
        ;;
esac
