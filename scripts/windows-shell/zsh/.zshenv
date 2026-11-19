export ZDOTDIR="$MIMPLI_USER_ZDOTDIR"
if [[ -r "$ZDOTDIR/.zshenv" ]]; then source "$ZDOTDIR/.zshenv"; fi
export MIMPLI_USER_ZDOTDIR="${ZDOTDIR:-$HOME}"
export ZDOTDIR="$MIMPLI_SHELL_ROOT/zsh"
