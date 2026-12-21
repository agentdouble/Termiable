export ZDOTDIR="$MIMPLI_USER_ZDOTDIR"
if [[ -r "$MIMPLI_USER_ZDOTDIR/.zlogin" ]]; then source "$MIMPLI_USER_ZDOTDIR/.zlogin"; fi
export ZDOTDIR="$MIMPLI_USER_ZDOTDIR"
if ! typeset -f _mimpli_resume_once >/dev/null 2>&1; then
    source "$MIMPLI_SHELL_ROOT/prompt.sh"
    source "$MIMPLI_SHELL_ROOT/agents.sh"
fi
autoload -Uz add-zsh-hook
add-zsh-hook precmd _mimpli_report_directory
_mimpli_resume_once
