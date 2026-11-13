#!/bin/sh
set -eu
export TERMISH_SHELL_ROOT="$HOME/.local/share/termish/ssh-v1"
export TERMISH_AGENT_BIN="$TERMISH_SHELL_ROOT/bin"
case "${SHELL##*/}" in
    zsh)
        export TERMISH_USER_ZDOTDIR="${ZDOTDIR:-$HOME}"
        export ZDOTDIR="$TERMISH_SHELL_ROOT/zsh"
        exec "$SHELL" -l
        ;;
    bash)
        exec "$SHELL" --rcfile "$TERMISH_SHELL_ROOT/bashrc" -i
        ;;
    fish)
        exec "$SHELL" -l -C 'set -gx PATH "$TERMISH_AGENT_BIN" $PATH'
        ;;
    *)
        export TERMISH_USER_ENV="${ENV:-}"
        export ENV="$TERMISH_SHELL_ROOT/shrc"
        exec "${SHELL:-/bin/sh}" -l
        ;;
esac
