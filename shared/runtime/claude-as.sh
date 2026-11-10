#!/bin/bash
# Run Claude Code as one of the sandbox's accounts: claude-as [<account>] [claude args...]
# Each account is a `claude setup-token` token in /opt/sandbox/accounts/<name>.token,
# written by `claude-sandbox -AddAccount`. With no account named it asks, unless
# there is only one; with none configured it falls back to the shared /login.

ACCOUNTS=/opt/sandbox/accounts

list_accounts() {
    local f
    for f in "$ACCOUNTS"/*.token; do
        [ -s "$f" ] && basename "$f" .token
    done
}

mapfile -t names < <(list_accounts)

account=""
if [ $# -gt 0 ] && [ "${1#-}" = "$1" ]; then
    account="$1"
    shift
elif [ "${#names[@]}" -eq 1 ]; then
    account="${names[0]}"
elif [ "${#names[@]}" -gt 1 ]; then
    for i in "${!names[@]}"; do
        printf '  %d) %s\n' "$(( i + 1 ))" "${names[$i]}"
    done
    while [ -z "$account" ]; do
        read -r -p "Account: " reply || exit 1
        if [[ "$reply" =~ ^[0-9]+$ ]] && [ "$reply" -ge 1 ] && [ "$reply" -le "${#names[@]}" ]; then
            account="${names[$(( reply - 1 ))]}"
        else
            for n in "${names[@]}"; do [ "$n" = "$reply" ] && account="$n"; done
        fi
    done
fi

if [ -z "$account" ]; then
    exec claude "$@"
fi

if [ ! -s "$ACCOUNTS/$account.token" ]; then
    echo "claude-as: no account named '$account' (have: ${names[*]:-none})" >&2
    exit 1
fi

# Tag the window so several accounts' Claude windows stay tellable apart
if [ -n "$TMUX" ]; then
    name="$(tmux display-message -p '#W')"
    [ "${name%@*}" = "$name" ] && tmux rename-window "$name@$account"
fi

CLAUDE_CODE_OAUTH_TOKEN="$(tr -d '\r\n' < "$ACCOUNTS/$account.token")" exec claude "$@"
