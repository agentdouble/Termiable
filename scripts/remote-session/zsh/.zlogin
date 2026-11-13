export ZDOTDIR="$TERMISH_USER_ZDOTDIR"
if [[ -r "$ZDOTDIR/.zlogin" ]]; then source "$ZDOTDIR/.zlogin"; fi
export PATH="$TERMISH_AGENT_BIN:$PATH"
