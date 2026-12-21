export ZDOTDIR="${MIMPLI_USER_ZDOTDIR:-$HOME}"
if [[ -r "$ZDOTDIR/.zshenv" ]]; then source "$ZDOTDIR/.zshenv"; fi
export MIMPLI_USER_ZDOTDIR="${ZDOTDIR:-$HOME}"
export ZDOTDIR="$MIMPLI_SHELL_ROOT/zsh"
# Define _mimpli_resume_once and wrappers early so an early `return` in ~/.zshrc never breaks .zlogin.
source "$MIMPLI_SHELL_ROOT/prompt.sh"
source "$MIMPLI_SHELL_ROOT/agents.sh"
