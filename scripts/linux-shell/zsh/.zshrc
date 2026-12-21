export ZDOTDIR="$MIMPLI_USER_ZDOTDIR"
if [[ -r "$MIMPLI_USER_ZDOTDIR/.zshrc" ]]; then source "$MIMPLI_USER_ZDOTDIR/.zshrc"; fi
source "$MIMPLI_SHELL_ROOT/prompt.sh"
source "$MIMPLI_SHELL_ROOT/agents.sh"
autoload -Uz add-zsh-hook
add-zsh-hook precmd _mimpli_report_directory
export ZDOTDIR="$MIMPLI_SHELL_ROOT/zsh"
