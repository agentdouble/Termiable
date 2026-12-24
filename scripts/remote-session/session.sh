#!/bin/sh
set -eu
umask 077
pane=$1
directory=$2
root="$HOME/.local/share/termish/ssh-v1"
state="$HOME/.local/state/termish"
mkdir -p "$state"
name="termish-$pane"
if ! tmux -L termish has-session -t "$name" 2>/dev/null; then
    rm -f "$state/$pane.osc"
    # Only our dedicated tmux server is configured; existing user servers are untouched.
    export TERM_PROGRAM=Mimpli COLORTERM=truecolor
    export PATH="$root/bin:$PATH"
    export TERMISH_STATUS_PATH="$state/$pane.osc"
    tmux_directory=$(printf '%s.' "$directory" | sed 's/#/##/g')
    tmux -L termish -f /dev/null set-option -g history-limit 10000 \; new-session -d -s "$name" -c "${tmux_directory%.}" \
        -e "PATH=$PATH" -e "TERM_PROGRAM=Mimpli" -e "COLORTERM=truecolor" \
        -e "TERMISH_STATUS_PATH=$TERMISH_STATUS_PATH" 'exec /bin/sh "$HOME/.local/share/termish/ssh-v1/shell.sh"'
    tmux -L termish set-option -t "$name" status off
    tmux -L termish set-option -t "$name" allow-passthrough on 2>/dev/null || true
    tmux -L termish set-option -t "$name" set-titles off
    tmux -L termish set-option -t "$name" history-limit 10000
    tmux -L termish set-option -t "$name" extended-keys on 2>/dev/null || true
    tmux -L termish set-option -t "$name" focus-events on 2>/dev/null || true
fi
# Match local terminal scroll speed (1 line per wheel step instead of tmux's default 5)
# and let the newest attached client drive dimensions even if an old pre-sleep sshd lingers.
tmux -L termish set-option -t "$name" mouse on 2>/dev/null || true
tmux -L termish set-option -t "$name" window-size latest 2>/dev/null || true
tmux -L termish bind-key -T copy-mode WheelUpPane select-pane '\;' send-keys -X -N 1 scroll-up 2>/dev/null || true
tmux -L termish bind-key -T copy-mode WheelDownPane select-pane '\;' send-keys -X -N 1 scroll-down 2>/dev/null || true
tmux -L termish bind-key -T copy-mode-vi WheelUpPane select-pane '\;' send-keys -X -N 1 scroll-up 2>/dev/null || true
tmux -L termish bind-key -T copy-mode-vi WheelDownPane select-pane '\;' send-keys -X -N 1 scroll-down 2>/dev/null || true
printf '\033]0;Mimpli remote ready\007'
# Replay after the readiness title so an active agent keeps its conversation title.
if [ -f "$state/$pane.osc" ]; then cat "$state/$pane.osc"; fi
set +e
tmux -L termish attach-session -t "$name"
status=$?
if tmux -L termish has-session -t "$name" 2>/dev/null; then
    # The session is still running after detach (e.g. sshd timeout / SIGHUP): exit non-zero
    # so the client distinguishes a dropped link from an intentional shell `exit`.
    if [ "$status" -eq 0 ]; then
        exit 75
    fi
    exit "$status"
fi
exit "$status"
