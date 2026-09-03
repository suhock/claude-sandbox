#!/bin/bash
# Interactive sandbox picker — discovers running/stopped sandboxes, starts and connects

export LANG=C.utf8
[ -f ~/.sandbox_env ] && . ~/.sandbox_env

# A TUI needs a real terminal — without one stty fails and the mouse reports the
# menu is driven by never arrive. A remote ssh command gets pipes unless -t is passed.
if [ ! -t 0 ] || [ ! -t 1 ]; then
    echo "The picker needs an interactive terminal. Over SSH, request a TTY: ssh -t <host> ..." >&2
    exit 1
fi

# Target host for sandbox SSH. Inside the picker container this is set to
# host.docker.internal via ~/.sandbox_env. The bare-host default is an IPv4
# literal, not "localhost", which resolves to ::1 first — Docker Desktop's [::]
# port bindings black-hole the SYN, stalling every connect until TCP gives up.
SSH_HOST="${PICKER_SSH_HOST:-127.0.0.1}"

# Color palette
C_RESET='\033[0m'
C_BOLD='\033[1m'
C_DIM='\033[2m'
C_PRIMARY='\033[38;5;223m'   # pale yellow
C_SECONDARY='\033[38;5;174m' # claude code pink
C_TERTIARY='\033[38;5;246m'  # neutral gray
C_STOPPED='\033[38;5;240m'   # dark gray
C_HOVER='\033[48;5;237m'     # hovered row background
C_FG='\033[39m'              # default foreground, leaves the background intact

# echo with clear-to-end-of-line, tracking which terminal row comes next.
# The erase runs before the reset so a row that set a background paints it
# across the full width; the reset then keeps it from bleeding into the next.
cur_row=1
echo_line() { echo -e "$@\033[K\033[0m"; cur_row=$((cur_row + 1)); }

# Alternate screen buffer — keeps the picker's menu out of the client's
# scrollback. Drop to the normal screen around nested SSH calls so connection
# output and errors accumulate there and can be reviewed after the fact.
enter_alt() { printf '\033[?1049h'; }
exit_alt()  { printf '\033[?1049l'; }

# Mouse reporting: 1000 for clicks, 1003 to also report bare motion (so rows
# can highlight under the pointer), 1006 for SGR-encoded coordinates. Turn it
# off around nested SSH so the remote session owns the mouse.
enable_mouse()  { printf '\033[?1000h\033[?1003h\033[?1006h'; }
disable_mouse() { printf '\033[?1006l\033[?1003l\033[?1000l'; }

# Screen rows of the clickable entries, filled in by show_menu
item_rows=()
quit_row=0
prompt_row=0
hover_kind=""   # "item" | "quit" | "" (nothing hovered)
hover_idx=-1

discover_sandboxes() {
    sandbox_names=()
    sandbox_ports=()
    sandbox_envs=()
    sandbox_workspaces=()
    sandbox_running=()

    # Running sandboxes (have port mappings)
    while IFS=$'\t' read -r name ports env workspace; do
        local port=$(echo "$ports" | sed -n 's/.*:\([0-9]*\)->22\/tcp.*/\1/p' | head -1)
        [ -z "$port" ] && continue

        sandbox_names+=("$name")
        sandbox_ports+=("$port")
        sandbox_envs+=("$env")
        sandbox_workspaces+=("$workspace")
        sandbox_running+=(1)
    done < <(sudo docker ps --filter "label=sandbox.env" \
        --format '{{.Names}}\t{{.Ports}}\t{{.Label "sandbox.env"}}\t{{.Label "sandbox.workspace"}}' 2>/dev/null)

    # Stopped sandboxes
    while IFS=$'\t' read -r name env workspace project; do
        # Skip if we already have this project in the running list
        local already_listed=0

        for running_name in "${sandbox_names[@]}"; do
            if [[ "$running_name" == *"$project"* ]]; then
                already_listed=1
                break
            fi
        done

        [ $already_listed -eq 1 ] && continue

        sandbox_names+=("$name")
        sandbox_ports+=("")
        sandbox_envs+=("$env")
        sandbox_workspaces+=("$workspace")
        sandbox_running+=(0)
    done < <(sudo docker ps -a --filter "label=sandbox.env" --filter "status=exited" \
        --format '{{.Names}}\t{{.Label "sandbox.env"}}\t{{.Label "sandbox.workspace"}}\t{{.Label "com.docker.compose.project"}}' 2>/dev/null)

    # Sort by workspace+env for stable ordering regardless of state
    local indices=($(for i in "${!sandbox_names[@]}"; do
        echo "$i ${sandbox_workspaces[$i]} ${sandbox_envs[$i]}"
    done | sort -k2,3 | awk '{print $1}'))

    local tmp_names=() tmp_ports=() tmp_envs=() tmp_workspaces=() tmp_running=()

    for i in "${indices[@]}"; do
        tmp_names+=("${sandbox_names[$i]}")
        tmp_ports+=("${sandbox_ports[$i]}")
        tmp_envs+=("${sandbox_envs[$i]}")
        tmp_workspaces+=("${sandbox_workspaces[$i]}")
        tmp_running+=("${sandbox_running[$i]}")
    done

    sandbox_names=("${tmp_names[@]}")
    sandbox_ports=("${tmp_ports[@]}")
    sandbox_envs=("${tmp_envs[@]}")
    sandbox_workspaces=("${tmp_workspaces[@]}")
    sandbox_running=("${tmp_running[@]}")
}

start_sandbox() {
    local name=$1
    local project=$(sudo docker inspect --format '{{index .Config.Labels "com.docker.compose.project"}}' "$name" 2>/dev/null)
    [ -z "$project" ] && return 1

    # Find all containers in this project and start them (gateway first)
    local containers=$(sudo docker ps -a --filter "label=com.docker.compose.project=$project" --format '{{.Names}}\t{{.Label "com.docker.compose.service"}}' 2>/dev/null)

    # Start gateway first
    echo "$containers" | while IFS=$'\t' read -r cname service; do
        [ "$service" = "gateway" ] && sudo docker start "$cname" >/dev/null 2>&1
    done

    # Then start the rest
    echo "$containers" | while IFS=$'\t' read -r cname service; do
        [ "$service" != "gateway" ] && sudo docker start "$cname" >/dev/null 2>&1
    done

    # Get the SSH port
    local port=$(sudo docker port "${project}-gateway-1" 22 2>/dev/null | sed -n 's/.*:\([0-9]*\)/\1/p' | head -1)
    [ -z "$port" ] && return 1

    # Wait for sshd to actually be serving. A plain TCP connect is not enough
    # on Docker Desktop: the host-side port proxy accepts connections the
    # moment Docker publishes the port, so the probe succeeds well before
    # the gateway's socat (and the claude container's sshd) are up. Instead,
    # read the first bytes from the socket and confirm they are an SSH banner
    # ("SSH-..."). Only then is the sandbox actually ready to take logins.
    local retries=0
    while [ $retries -lt 60 ]; do
        if test_ssh_ready "$SSH_HOST" "$port"; then
            echo "$port"
            return 0
        fi

        sleep 0.5
        retries=$((retries + 1))
    done

    return 1
}

test_ssh_ready() {
    local host=$1 port=$2
    local banner

    # Open a TCP socket via bash's /dev/tcp, then read 4 bytes with a 1s timeout.
    # `timeout` (busybox/coreutils) bounds the whole probe in case the proxy
    # accepts the connection but the in-container service never sends data.
    banner=$(timeout 2 bash -c "
        exec 3<>/dev/tcp/$host/$port 2>/dev/null || exit 1
        head -c 4 <&3
        exec 3<&-
    " 2>/dev/null) || return 1

    [ "$banner" = "SSH-" ]
}

# Row renderers. Two constraints shape these:
#   - they compose into $LINE rather than echoing, because reading them back
#     with $(...) would fork twice per hover repaint (0.63ms each in the picker
#     container) and motion reports arrive far too fast to pay that;
#   - no mid-line resets: a reset would drop the hover background before the
#     trailing erase-to-end-of-line paints it across the row.
LINE=""

compose_item() {
    local i=$1
    local key=$(( (i + 1) % 10 ))
    local env="${sandbox_envs[$i]:-unknown}"
    local workspace="${sandbox_workspaces[$i]:-workspace}"
    local bg="" mark="  " stopped="$C_STOPPED"

    if [ "$hover_kind" = "item" ] && [ "$hover_idx" -eq "$i" ]; then
        bg="$C_HOVER"
        mark="${C_PRIMARY}▸ "
        stopped="$C_TERTIARY"
    fi

    if [ "${sandbox_running[$i]}" -eq 1 ]; then
        LINE="${bg}${mark}${C_PRIMARY}${key}${C_SECONDARY}  ${workspace} (${env})${C_TERTIARY} :${sandbox_ports[$i]}"
    else
        LINE="${bg}${mark}${C_PRIMARY}${key}${stopped}  ${workspace} (${env})"
    fi
}

compose_quit() {
    local bg="" mark="  "

    if [ "$hover_kind" = "quit" ]; then
        bg="$C_HOVER"
        mark="${C_PRIMARY}▸ "
    fi

    LINE="${bg}${mark}${C_PRIMARY}Q${C_FG}  Quit"
}

show_menu() {
    # Print the terminal title
    printf '\033]0;🟨 %s\007' "${HOST_HOSTNAME:-$(hostname)}"

    printf '\033[?25l\033[H'
    cur_row=1
    item_rows=()

    # The hovered sandbox may have disappeared since the last draw
    if [ "$hover_kind" = "item" ] && [ "$hover_idx" -ge ${#sandbox_names[@]} ]; then
        hover_kind=""
        hover_idx=-1
    fi

    echo_line ""
    echo_line "${C_PRIMARY} ▖▖▖ ▟▙ ▗▗▗ ${C_RESET}"
    echo_line "${C_PRIMARY} ██▙▟▛▜▙▟██ ${C_RESET} ${C_BOLD}Claude Sandbox${C_RESET}"
    local host="${HOST_HOSTNAME:-$(hostname)}"
    printf "${C_TERTIARY}…${C_PRIMARY}████  ████${C_TERTIARY}… %s " "$host"
    local fill=$(( $(tput cols) - 14 - ${#host} ))
    [ $fill -gt 0 ] && printf '…%.0s' $(seq 1 $fill)
    printf "${C_RESET}\n"
    cur_row=$((cur_row + 1))
    echo_line ""

    if [ ${#sandbox_names[@]} -eq 0 ]; then
        echo_line "  ${C_TERTIARY}No sandboxes found${C_RESET}"
    else
        echo_line "  ${C_TERTIARY}Sandbox Instances${C_RESET}"
        echo_line ""

        for i in "${!sandbox_names[@]}"; do
            item_rows[$i]=$cur_row
            compose_item "$i"
            echo_line "$LINE"
        done
    fi

    echo_line ""
    quit_row=$cur_row
    compose_quit
    echo_line "$LINE"
    echo_line ""

    prompt_row=$cur_row
    printf "  ${C_TERTIARY}>${C_RESET} \033[J\033[?25h"
}

# Repaint a single row in place, then park the cursor back on the prompt
redraw_row() {
    printf '\033[%d;1H%b\033[K\033[0m' "$1" "$2"
}

set_hover() {
    local kind=$1 idx=$2

    [ "$kind" = "$hover_kind" ] && [ "$idx" -eq "$hover_idx" ] && return

    local old_kind=$hover_kind old_idx=$hover_idx
    hover_kind=$kind
    hover_idx=$idx

    printf '\033[?25l'

    case "$old_kind" in
        item) if [ -n "${item_rows[$old_idx]}" ]; then compose_item "$old_idx"; redraw_row "${item_rows[$old_idx]}" "$LINE"; fi ;;
        quit) compose_quit; redraw_row "$quit_row" "$LINE" ;;
    esac

    case "$hover_kind" in
        item) if [ -n "${item_rows[$idx]}" ]; then compose_item "$idx"; redraw_row "${item_rows[$idx]}" "$LINE"; fi ;;
        quit) compose_quit; redraw_row "$quit_row" "$LINE" ;;
    esac

    printf '\033[%d;5H\033[?25h' "$prompt_row"
}

# Which entry (if any) sits on terminal row $1 — sets hit_kind/hit_idx
hit_test() {
    hit_kind=""
    hit_idx=-1

    local i

    for i in "${!item_rows[@]}"; do
        if [ "${item_rows[$i]}" -eq "$1" ]; then
            hit_kind="item"
            hit_idx=$i
            return
        fi
    done

    [ "$1" -eq "$quit_row" ] && hit_kind="quit"
}

connect_to_sandbox() {
    local port=$1
    ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
        -o ConnectTimeout=3 -p "$port" claude@"$SSH_HOST"
}

# Start (if needed) and connect to the sandbox at index $1
activate_item() {
    local idx=$1
    local rc=0 port

    stty echo
    disable_mouse
    # Drop to the normal screen so connection output lands in scrollback
    exit_alt

    if [ "${sandbox_running[$idx]}" -eq 1 ]; then
        printf "  ${C_TERTIARY}Connecting...${C_RESET}\n"
        read -rsd '' -t 0.01 _ 2>/dev/null || true
        connect_to_sandbox "${sandbox_ports[$idx]}" || rc=$?
    else
        printf "  ${C_TERTIARY}Starting...${C_RESET}\n"
        port=$(start_sandbox "${sandbox_names[$idx]}")

        if [ -n "$port" ]; then
            read -rsd '' -t 0.01 _ 2>/dev/null || true
            connect_to_sandbox "$port" || rc=$?
        else
            rc=1
        fi
    fi

    if [ $rc -ne 0 ]; then
        printf "\n  ${C_SECONDARY}Press any key to continue...${C_RESET}"
        read -rsn1
    fi

    enter_alt
    enable_mouse
    stty -echo
    # The pointer has been out of our hands for the whole session
    hover_kind=""
    hover_idx=-1
    read -rsd '' -t 0.01 _ 2>/dev/null || true
}

# Parse the remainder of an SGR mouse report (ESC [ < b ; x ; y M|m) and act on it
handle_mouse() {
    local seq="" c final=""
    local b y rest

    while IFS= read -rsn1 -t 0.05 c; do
        case "$c" in
            M|m) final=$c; break ;;
            [0-9]|';') seq="$seq$c" ;;
            # Truncated report — the tty dropped bytes. Resync on the next final
            # byte instead of returning, or the leftovers land on the menu as
            # keystrokes and a stray digit connects to a sandbox.
            *) while IFS= read -rsn1 -t 0.05 c; do
                   [[ "$c" =~ ^[@-~]$ ]] && break
               done
               return ;;
        esac
    done

    [ -z "$final" ] && return

    # Split "b;x;y" with parameter expansion, not a here-string: bash backs a
    # here-string with a temp file, and that is per-report overhead we can't afford
    case "$seq" in
        *';'*';'*) ;;
        *) return ;;
    esac

    b=${seq%%;*}
    rest=${seq#*;}
    y=${rest##*;}

    case "$b" in ''|*[!0-9]*) return ;; esac
    case "$y" in ''|*[!0-9]*) return ;; esac

    # Wheel and extra buttons (bits 6-7) never select
    [ $(( b & 192 )) -ne 0 ] && return

    hit_test "$y"

    # Motion (bit 5) and releases only move the highlight
    if [ $(( b & 32 )) -ne 0 ] || [ "$final" = "m" ]; then
        set_hover "$hit_kind" "$hit_idx"
        return
    fi

    # Left button press on an entry
    if [ $(( b & 3 )) -eq 0 ]; then
        case "$hit_kind" in
            item) activate_item "$hit_idx"; REDRAW=1 ;;
            quit) QUIT=1 ;;
        esac
    fi
}

# An escape byte arrived: mouse report, or a key sequence to swallow
handle_escape() {
    local c1 c2 c n=0

    # 50ms per byte: enough slack for a report that arrives split over a slow link
    IFS= read -rsn1 -t 0.05 c1 || return 0

    # A lone Esc, or an SS3 key — nothing here drives the menu
    [ "$c1" != "[" ] && return 0

    IFS= read -rsn1 -t 0.05 c2 || return 0

    if [ "$c2" = "<" ]; then
        handle_mouse
        return 0
    fi

    # Arrow keys and friends: discard through the sequence's final byte (0x40-0x7e)
    # rather than a fixed count, so the keystroke after it survives.
    [[ "$c2" =~ ^[@-~]$ ]] && return 0

    while [ $n -lt 16 ]; do
        IFS= read -rsn1 -t 0.05 c || return 0
        [[ "$c" =~ ^[@-~]$ ]] && return 0
        n=$((n + 1))
    done

    return 0
}

# Main loop
REDRAW=1
LAST_DRAW=0
REFRESH_INTERVAL=2
MENU_STATE=""
QUIT=0

trap 'REDRAW=1' WINCH
stty -echo
enter_alt
enable_mouse
trap 'disable_mouse; exit_alt; stty echo' EXIT

while true; do
    # $EPOCHSECONDS avoids forking `date` on every mouse motion event
    now=${EPOCHSECONDS:-$(date +%s)}

    # The periodic refresh waits for a quiet input queue — its two `docker ps`
    # calls block for ~130ms, and mouse reports pile up behind them, which is
    # what makes hover feel laggy. A forced redraw is never deferred, or a user
    # who keeps the mouse moving would never get a menu at all.
    if [ $REDRAW -eq 1 ] ||
       { [ $(( now - LAST_DRAW )) -ge $REFRESH_INTERVAL ] && ! read -t 0 2>/dev/null; }; then
        prev_state="$MENU_STATE"
        discover_sandboxes
        MENU_STATE=$(printf '%s\n' "${sandbox_names[@]}" "${sandbox_running[@]}")

        if [ $REDRAW -eq 1 ] || [ "$MENU_STATE" != "$prev_state" ]; then
            show_menu
        fi

        REDRAW=0
        LAST_DRAW=$now
    fi

    read -rsn1 -t 0.25 choice || continue
    [ -z "$choice" ] && continue

    if [[ "$choice" == $'\033' ]]; then
        handle_escape
        [ $QUIT -eq 1 ] && break
        continue
    fi

    if [ "$choice" = "Q" ] || [ "$choice" = "q" ]; then
        stty echo
        printf "%s\n" "$choice"
        break
    fi

    # Ignore anything that isn't a valid menu key
    if [[ ! "$choice" =~ ^[0-9]$ ]]; then
        continue
    fi

    idx=$(( (choice + 9) % 10 ))
    if [ $idx -lt ${#sandbox_names[@]} ]; then
        activate_item "$idx"
    fi

    REDRAW=1
done
