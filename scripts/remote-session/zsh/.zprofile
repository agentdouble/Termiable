export ZDOTDIR="$TERMISH_USER_ZDOTDIR"
if [[ -r "$ZDOTDIR/.zprofile" ]]; then source "$ZDOTDIR/.zprofile"; fi
export TERMISH_USER_ZDOTDIR="${ZDOTDIR:-$HOME}"
export ZDOTDIR="$TERMISH_SHELL_ROOT/zsh"
export PATH="$TERMISH_AGENT_BIN:$PATH"
