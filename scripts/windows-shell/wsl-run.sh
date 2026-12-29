#!/bin/sh
export TERM="${TERM:-xterm-256color}"
export COLORTERM="${COLORTERM:-truecolor}"
export TERM_PROGRAM="${TERM_PROGRAM:-Termiable}"

for _termiable_dir in "$HOME/.local/bin" "$HOME/.npm-global/bin" "$HOME/.volta/bin" "$HOME/.bun/bin" "$HOME/.cargo/bin" /usr/local/bin; do
    if [ -d "$_termiable_dir" ]; then
        case ":$PATH:" in
            *":$_termiable_dir:"*) ;;
            *) PATH="$_termiable_dir:$PATH" ;;
        esac
    fi
done
export PATH

if [ -z "${MIMPLI_SHELL_ROOT:-}" ]; then
    MIMPLI_SHELL_ROOT=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
    export MIMPLI_SHELL_ROOT
fi

if device=$(tty 2>/dev/null); then
    case "$device" in
        /dev/pts/*) printf '\033]7502;%s\007' "$device" ;;
    esac
fi

if [ -z "${SHELL:-}" ]; then
    SHELL=$(getent passwd "$(id -u)" 2>/dev/null | cut -d: -f7)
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
        . "$MIMPLI_SHELL_ROOT/prompt.sh"
        . "$MIMPLI_SHELL_ROOT/agents.sh"
        _mimpli_resume_once
        exec "$SHELL" -l
        ;;
esac
