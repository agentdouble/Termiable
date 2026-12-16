#!/bin/sh
set -eu
export TERMISH_SHELL_ROOT="$HOME/.local/share/termish/ssh-v1"
export TERMISH_AGENT_BIN="$TERMISH_SHELL_ROOT/bin"
shell_bin="${SHELL:-/bin/sh}"
case "${shell_bin##*/}" in
    zsh)
        export TERMISH_USER_ZDOTDIR="${ZDOTDIR:-$HOME}"
        export ZDOTDIR="$TERMISH_SHELL_ROOT/zsh"
        exec "$shell_bin" -l
        ;;
    bash)
        exec "$shell_bin" --rcfile "$TERMISH_SHELL_ROOT/bashrc" -i
        ;;
    fish)
        exec "$shell_bin" -l -C 'set -gx PATH "$TERMISH_AGENT_BIN" $PATH'
        ;;
    *)
        export TERMISH_USER_ENV="${ENV:-}"
        export ENV="$TERMISH_SHELL_ROOT/shrc"
        exec "$shell_bin" -l
        ;;
esac
