if [[ -r "$MIMPLI_USER_ZDOTDIR/.zlogin" ]]; then source "$MIMPLI_USER_ZDOTDIR/.zlogin"; fi
export ZDOTDIR="$MIMPLI_USER_ZDOTDIR"
_mimpli_resume_once
