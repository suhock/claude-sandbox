#!/bin/bash
# Attach to existing tmux session or create one with a Claude Code window

export LANG=C.utf8

SESSION="sandbox"
TMUX_CONF=/opt/sandbox/tmux.conf
workspace="${SANDBOX_WORKSPACE:-workspace}"

if ! tmux -f "$TMUX_CONF" has-session -t "$SESSION" 2>/dev/null; then
    # The entrypoint syncs host plugins in the background so it can't hold up
    # sshd; wait for it here rather than starting Claude Code against a
    # half-copied plugin directory. Bounded so a stalled copy can't trap the login.
    if [ ! -f /tmp/.plugins-synced ]; then
        printf 'Syncing plugins from the host...'
        waited=0
        while [ ! -f /tmp/.plugins-synced ] && [ "$waited" -lt 120 ]; do
            sleep 0.5
            waited=$((waited + 1))
        done
        [ -f /tmp/.plugins-synced ] && printf ' done\n' || printf ' timed out, continuing\n'
    fi

    IFS=$'\t' read -r name start_dir < <(/opt/sandbox/launcher.sh first)

    tmux -f "$TMUX_CONF" new-session -d -s "$SESSION" -c "$start_dir" \
        -n "$name" 'claude-as --dangerously-skip-permissions' \; \
        set-option status-left " ${workspace} · ${SANDBOX_ENV:-unknown} · "
fi

exec tmux -f "$TMUX_CONF" attach -t "$SESSION"
