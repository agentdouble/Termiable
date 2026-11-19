_mimpli_report_directory() {
    [ "${_MIMPLI_LAST_DIRECTORY:-}" != "$PWD" ] || return 0
    _MIMPLI_LAST_DIRECTORY=$PWD
    local LC_ALL=C rest=$PWD path= char hex byte
    while [ -n "$rest" ]; do
        char=${rest%"${rest#?}"}
        rest=${rest#?}
        case "$char" in
            [-a-zA-Z0-9._/~]) path=$path$char ;;
            *)
                printf -v byte '%d' "'$char"
                printf -v hex '%02X' "$((byte & 255))"
                path=$path%$hex
                ;;
        esac
    done
    printf '\033]7;file://localhost%s\007' "$path"
}

_mimpli_clear_agent() {
    printf '\033]7501;state=clear:app=%s\007' "$1"
    [ "$1" != claude ] || printf '\033]7501;state=clear:app=claude-code\007'
    printf '\033]0;Mimpli\007'
}

_mimpli_resume_once() {
    [ -n "${MIMPLI_RESUME_THREAD:-}" ] || return 0
    local saved=$MIMPLI_RESUME_THREAD
    unset MIMPLI_RESUME_THREAD
    mimpli-codex resume "$saved" --cd "$PWD"
}
