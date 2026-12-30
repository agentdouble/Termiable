_mimpli_report_directory() {
    [ "${_MIMPLI_LAST_DIRECTORY:-}" != "$PWD" ] || return 0
    _MIMPLI_LAST_DIRECTORY=$PWD
    _mimpli_rest=$PWD
    _mimpli_path=""
    while [ -n "$_mimpli_rest" ]; do
        _mimpli_char=${_mimpli_rest%"${_mimpli_rest#?}"}
        _mimpli_rest=${_mimpli_rest#?}
        case "$_mimpli_char" in
            [-a-zA-Z0-9._/~])
                _mimpli_path="${_mimpli_path}${_mimpli_char}"
                ;;
            *)
                _mimpli_byte=$(LC_ALL=C printf '%d' "'$_mimpli_char" 2>/dev/null || printf '0')
                _mimpli_hex=$(LC_ALL=C printf '%02X' "$((_mimpli_byte & 255))")
                _mimpli_path="${_mimpli_path}%${_mimpli_hex}"
                ;;
        esac
    done
    unset _mimpli_rest _mimpli_char _mimpli_byte _mimpli_hex
    printf '\033]7;file://localhost%s\007' "$_mimpli_path"
    unset _mimpli_path
}

_mimpli_clear_agent() {
    if [ -t 0 ] && [ -t 1 ]; then
        printf '\033]7501;state=clear:app=%s\007' "$1"
        if [ "$1" = "claude" ]; then
            printf '\033]7501;state=clear:app=claude-code\007'
        fi
        printf '\033]0;Termiable\007'
    fi
}

_mimpli_resume_once() {
    [ "${_MIMPLI_RESUMED_ONCE:-0}" != "1" ] || return 0
    _mimpli_agent="${MIMPLI_RESUME_AGENT:-}"
    _mimpli_id="${MIMPLI_RESUME_ID:-}"
    if [ -z "$_mimpli_id" ] && [ -n "${MIMPLI_RESUME_THREAD:-}" ]; then
        _mimpli_agent="codex"
        _mimpli_id="$MIMPLI_RESUME_THREAD"
    fi
    unset MIMPLI_RESUME_AGENT MIMPLI_RESUME_ID MIMPLI_RESUME_THREAD
    if [ -z "$_mimpli_id" ]; then
        unset _mimpli_agent _mimpli_id
        return 0
    fi
    _MIMPLI_RESUMED_ONCE=1
    case "$_mimpli_agent" in
        claude|CLAUDE|claude-code|CLAUDE-CODE)
            _mimpli_run_claude --resume "$_mimpli_id"
            ;;
        agy|AGY|antigravity|ANTIGRAVITY)
            _mimpli_run_agy --resume "$_mimpli_id"
            ;;
        opencode)
            _mimpli_run_opencode --session "$_mimpli_id"
            ;;
        pi)
            _mimpli_run_pi --session "$_mimpli_id"
            ;;
        *)
            _mimpli_run_codex resume "$_mimpli_id" --cd "$PWD"
            ;;
    esac
    unset _mimpli_agent _mimpli_id
}
