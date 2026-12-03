#!/bin/bash
# Attach to existing tmux session or create one with a Claude Code window

export LANG=C.utf8

SESSION="sandbox"
TMUX_CONF=/opt/sandbox/tmux.conf
workspace="${SANDBOX_WORKSPACE:-workspace}"

if ! tmux -f "$TMUX_CONF" has-session -t "$SESSION" 2>/dev/null; then
    IFS=$'\t' read -r name start_dir < <(/opt/sandbox/launcher.sh first)

    tmux -f "$TMUX_CONF" new-session -d -s "$SESSION" -c "$start_dir" \
        -n "$name" 'claude-as --dangerously-skip-permissions' \; \
        set-option status-left " ${workspace} · ${SANDBOX_ENV:-unknown} · "
fi

exec tmux -f "$TMUX_CONF" attach -t "$SESSION"
