#!/bin/bash
# Open tmux windows at the sandbox's configured launch locations.
# Driven by the status bar buttons, Ctrl-b c / Ctrl-b b, and tmux-picker.sh.

SELF=/opt/sandbox/launcher.sh
CONF=/opt/sandbox/launchers.conf
ACCOUNTS=/opt/sandbox/accounts
MENU=/tmp/launch-menu.tmux
ACCOUNT_MENU=/tmp/account-menu.tmux
KEY_POOL=(1 2 3 4 5 6 7 8 9 a c d e f g h i j k l m n o p q r s t u v w x y z)

# key<TAB>label<TAB>cwd, written by the host CLI. No field is ever empty — `read`
# treats a tab as IFS whitespace, so an empty one would collapse and shift the
# rest along — hence "-" for a launcher with no menu key. The fallback covers a
# container started before launchers existed and one whose mount list is empty.
read_launchers() {
    if [ -s "$CONF" ]; then
        cat "$CONF"
    elif [ -d /workspace ]; then
        printf '1\tClaude\t/workspace\n'
    else
        printf '1\tClaude\t%s\n' "$HOME"
    fi
}

load() {
    KEYS=(); LABELS=(); DIRS=()
    local k l c
    while IFS=$'\t' read -r k l c; do
        [ -n "$c" ] || continue
        [ "$k" = "-" ] && k=""
        KEYS+=("$k"); LABELS+=("$l"); DIRS+=("$c")
    done < <(read_launchers)

    ACCTS=()
    local f
    for f in "$ACCOUNTS"/*.token; do
        [ -s "$f" ] && ACCTS+=("$(basename "$f" .token)")
    done
}

slug() {
    printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | tr -cs 'a-z0-9_-' '-' | sed 's/^-//; s/-$//'
}

launch_dir() {
    [ -d "$1" ] && printf '%s' "$1" || printf '%s' "$HOME"
}

# open <launcher> [<account>], both 1-based. With no account claude-as picks
# the only one, or the shared /login when there are none.
open_window() {
    local i=$(( $1 - 1 )) account=""
    [ -n "${DIRS[$i]:-}" ] || return
    [ -n "${2:-}" ] && account="${ACCTS[$(( $2 - 1 ))]:-}"
    local name
    name="$(slug "${LABELS[$i]}")"
    # claude-as tags the window with the account it runs under
    tmux new-window -c "$(launch_dir "${DIRS[$i]}")" -n "${name:-claude}" \
        "claude-as $account --dangerously-skip-permissions"
}

open_bash() {
    tmux new-window -c "$(launch_dir "${DIRS[0]:-}")" -n bash
}

# Escape a label for a double-quoted tmux argument. tmux expands $VAR inside
# double quotes, so '$' has to go too — '#' must not, it is what makes the
# '#[fg=...]' below a style rather than literal text.
esc() { printf '%s' "$1" | sed 's/[\\"$]/\\&/g'; }

# Writes the menu as tmux commands for the caller to source-file rather than
# running `tmux display-menu` here: display-menu sets MENU_NOMOUSE whenever its
# command queue has no mouse event, and a run-shell subprocess is a fresh
# client that never has one — the menu would open on a click and then ignore
# every click inside it. source-file from the key binding keeps the event.
#
# -O (MENU_STAYOPEN) is what makes the menu usable with a mouse at all. tmux
# reads a bare motion as SGR button 35, and MOUSE_RELEASE is (b & 3) == 3, so
# motion looks exactly like a button release: without -O the first mouse move
# closes the menu (outside it) or picks whatever row it passed over (inside).
# One launcher means the menu would only ever have one answer, so it collapses
# to the launch itself and the single-mount sandbox stays a one-click affair.
# With several accounts a pick is followed by the account menu instead.
gen_menu() {
    if [ "${#DIRS[@]}" -le 1 ]; then
        gen_account_menu 1 0 > "$MENU"
        return
    fi

    local i width=0 w total=12 cmd
    for i in "${!LABELS[@]}"; do
        [ "${#LABELS[$i]}" -gt "$width" ] && width="${#LABELS[$i]}"
    done

    # This menu's width as menu.c measures it, for the account menu to sit
    # beside: the widest of the title (12) and the entries, where a key adds
    # " (k)", plus 4 for the border and padding
    for i in "${!DIRS[@]}"; do
        w=$(( width + 2 + ${#DIRS[$i]} ))
        [ -n "${KEYS[$i]}" ] && w=$(( w + 3 + ${#KEYS[$i]} ))
        [ "$w" -gt "$total" ] && total="$w"
    done
    total=$(( total + 4 ))

    {
        printf 'display-menu -O -T " New window " -x R -y S'
        for i in "${!DIRS[@]}"; do
            if [ "${#ACCTS[@]}" -gt 1 ]; then
                cmd="run-shell '$SELF accounts $(( i + 1 )) $total' ; source-file -q $ACCOUNT_MENU"
            else
                cmd="run-shell -b '$SELF open $(( i + 1 ))'"
            fi
            printf ' \\\n    "%s  #[fg=brightblack]%s" "%s" "%s"' \
                "$(esc "$(printf '%-*s' "$width" "${LABELS[$i]}")")" \
                "$(esc "${DIRS[$i]}")" "${KEYS[$i]}" "$(esc "$cmd")"
        done
        printf ' \\\n    "" "Bash" "b" "run-shell -b '"'"'%s bash'"'"'"\n' "$SELF"
    } > "$MENU"
}

# The account step for launcher $1, as tmux commands like gen_menu's. It opens
# $2 columns left of the right edge, beside the launcher menu rather than over
# it: that menu picks on the press, and the release that follows would land on
# this one and pick (or dismiss) whatever was under the pointer. Sourced from
# the launcher menu's command queue, it inherits the original status bar
# click, so unlike a run-shell'd display-menu its entries stay clickable.
gen_account_menu() {
    local n="$1" offset="$2" i
    if [ "${#ACCTS[@]}" -le 1 ]; then
        printf "run-shell -b '%s open %d'\n" "$SELF" "$n"
        return
    fi

    printf 'display-menu -O -T " Account for %s " -x "#{e|-:#{popup_pane_right},%d}" -y S' \
        "$(esc "${LABELS[$(( n - 1 ))]}")" "$offset"
    for i in "${!ACCTS[@]}"; do
        printf ' \\\n    "%s" "%s" "run-shell -b '"'"'%s open %d %d'"'"'"' \
            "$(esc "${ACCTS[$i]}")" "${KEY_POOL[$i]:-}" "$SELF" "$n" "$(( i + 1 ))"
    done
    printf '\n'
}

load

case "$1" in
    gen-menu) gen_menu ;;
    bash)     open_bash ;;
    open)     open_window "$2" "${3:-}" ;;
    accounts) gen_account_menu "$2" "$3" > "$ACCOUNT_MENU" ;;
    # Status bar: the menu arrow only when the button opens a menu
    arrow)    { [ "${#DIRS[@]}" -gt 1 ] || [ "${#ACCTS[@]}" -gt 1 ]; } && printf ' ▾' ;;
    # Consumed by tmux-picker.sh and the login shell to place the first window
    first)
        name="$(slug "${LABELS[0]:-claude}")"
        printf '%s\t%s\n' "${name:-claude}" "$(launch_dir "${DIRS[0]:-}")"
        ;;
esac
