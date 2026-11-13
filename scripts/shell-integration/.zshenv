# Restore the user's normal dotfile location before zsh loads their profile and
# rc files. Nothing is written to their home directory.
if [[ "$TERMISH_ORIGINAL_ZDOTDIR_SET" == 1 ]]; then
    export ZDOTDIR="$TERMISH_ORIGINAL_ZDOTDIR"
else
    unset ZDOTDIR
fi
unset TERMISH_ORIGINAL_ZDOTDIR TERMISH_ORIGINAL_ZDOTDIR_SET
if [[ -r "${ZDOTDIR-$HOME}/.zshenv" ]]; then
    source "${ZDOTDIR-$HOME}/.zshenv"
fi

# Homebrew and user rc files can reorder PATH. Apply the app's wrappers once,
# after those files and before the first interactive prompt.
function __termish_agent_path_ready() {
    if [[ -d "$TERMISH_AGENT_COMMANDS" ]]; then
        path=("$TERMISH_AGENT_COMMANDS" "${(@)path:#$TERMISH_AGENT_COMMANDS}")
        export PATH
    fi
    precmd_functions=("${(@)precmd_functions:#__termish_agent_path_ready}")
    unfunction __termish_agent_path_ready
}
precmd_functions+=(__termish_agent_path_ready)
