#!/usr/bin/env bash

set -uo pipefail
IFS=$'\n\t'

SESSION=default
AGENT="gui/$(id -u)/local.tmux-default"

env tmux -2 attach-session -t $SESSION
if [ $? != 0 ]; then
    # No session: create it. Prefer having launchd start it, so the tmux server
    # belongs to launchd and survives a force-quit of this terminal app (see
    # bin/tmux-init-session). Fall back to creating it here when the
    # LaunchAgent is not installed or does not produce the session in time.
    if launchctl print "$AGENT" >/dev/null 2>&1; then
        echo "starting $SESSION session via launchd..."
        launchctl kickstart "$AGENT"
        for attempt in $(seq 1 50); do
            env tmux has-session -t "=$SESSION" 2>/dev/null && break
            sleep 0.1
        done
    fi
    if ! env tmux has-session -t "=$SESSION" 2>/dev/null; then
        "$HOME/.dotfiles/bin/tmux-init-session"
    fi

    env tmux -2 attach-session -t $SESSION
fi
