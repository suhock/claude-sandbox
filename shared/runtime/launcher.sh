#!/bin/bash
# Open tmux windows at the sandbox's configured launch locations.
# Driven by the status bar buttons, Ctrl-b c / Ctrl-b b, and tmux-picker.sh.

SELF=/opt/sandbox/launcher.sh
CONF=/opt/sandbox/launchers.conf
MENU=/tmp/launch-menu.tmux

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
}

slug() {
    printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | tr -cs 'a-z0-9_-' '-' | sed 's/^-//; s/-$//'
}

launch_dir() {
    [ -d "$1" ] && printf '%s' "$1" || printf '%s' "$HOME"
}

open_window() {
    local i=$(( $1 - 1 ))
    [ -n "${DIRS[$i]:-}" ] || return
    local name
    name="$(slug "${LABELS[$i]}")"
    tmux new-window -c "$(launch_dir "${DIRS[$i]}")" -n "${name:-claude}" \
        'claude --dangerously-skip-permissions'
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
gen_menu() {
    if [ "${#DIRS[@]}" -le 1 ]; then
        printf "run-shell -b '%s open 1'\n" "$SELF" > "$MENU"
        return
    fi

    local i width=0
    for i in "${!LABELS[@]}"; do
        [ "${#LABELS[$i]}" -gt "$width" ] && width="${#LABELS[$i]}"
    done

    {
        printf 'display-menu -O -T " New window " -x R -y S'
        for i in "${!DIRS[@]}"; do
            printf ' \\\n    "%s  #[fg=brightblack]%s" "%s" "run-shell -b '"'"'%s open %d'"'"'"' \
                "$(esc "$(printf '%-*s' "$width" "${LABELS[$i]}")")" \
                "$(esc "${DIRS[$i]}")" "${KEYS[$i]}" "$SELF" "$(( i + 1 ))"
        done
        printf ' \\\n    "" "Bash" "b" "run-shell -b '"'"'%s bash'"'"'"\n' "$SELF"
    } > "$MENU"
}

load

case "$1" in
    gen-menu) gen_menu ;;
    bash)     open_bash ;;
    open)     open_window "$2" ;;
    # Status bar: the menu arrow only when the button opens a menu
    arrow)    [ "${#DIRS[@]}" -gt 1 ] && printf ' ▾' ;;
    # Consumed by tmux-picker.sh and the login shell to place the first window
    first)
        name="$(slug "${LABELS[0]:-claude}")"
        printf '%s\t%s\n' "${name:-claude}" "$(launch_dir "${DIRS[0]:-}")"
        ;;
esac
