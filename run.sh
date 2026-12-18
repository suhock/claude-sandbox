#!/usr/bin/env bash
set -euo pipefail

# --- Configuration ---

command -v jq >/dev/null 2>&1 || { echo "jq is required. Install it with: sudo apt install jq" >&2; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SANDBOX_DIR="$HOME/.claude-sandbox"
mkdir -p "$SANDBOX_DIR"
AUTHORIZED_KEYS_FILE="$SANDBOX_DIR/authorized_keys"

VALID_ENVIRONMENTS=()
for dir in "$SCRIPT_DIR/environments"/*/; do
    [ -d "$dir" ] && VALID_ENVIRONMENTS+=("$(basename "$dir")")
done

# --- Defaults ---

WORKDIR="$(pwd)"
SSH_PORT=0
ENVIRONMENT=""
ACTION=""
SANDBOX_DEV=false
NO_CACHE=false
ALLOW_DOMAINS=()
MOUNTS=()
REMOVE_MOUNTS=()
MOUNTS_CHANGED=false
MOUNTS_FILE=""
NETWORKS=()
REMOVE_NETWORKS=()
NETWORKS_CHANGED=false
NETWORKS_FILE=""
LAUNCHERS=()
REMOVE_LAUNCHERS=()
ADD_ACCOUNT=""
REMOVE_ACCOUNTS=()

# Menu keys handed out to launchers that do not pin one; 'b' is the Bash entry.
LAUNCHER_KEY_POOL=(1 2 3 4 5 6 7 8 9 a c d e f g h i j k l m n o p q r s t u v w x y z)

# Container paths the sandbox itself mounts; --mount must not shadow them.
# /workspace is deliberately absent - it is an ordinary mount, seeded from --workdir.
RESERVED_MOUNT_TARGETS="/home/claude /home/claude/.claude /home/claude/.claude.json /host-ssh-keys /host-ssh-keys/authorized_keys /etc/ssh/keys /opt/sandbox /opt/sandbox/accounts /init.sh /entrypoint.sh"

# --- Argument parsing ---

while [ $# -gt 0 ]; do
    case "$1" in
        --start)       ACTION="start"; shift ;;
        --rebuild)     ACTION="rebuild"; shift ;;
        --restart)     ACTION="restart"; shift ;;
        --connect)     ACTION="connect"; shift ;;
        --update-claude) ACTION="update-claude"; shift ;;
        --allow-domain)
            IFS=',' read -ra _domains <<< "$2"
            ALLOW_DOMAINS+=("${_domains[@]}")
            ACTION="allow-domain"
            shift 2
            ;;
        --list-domains) ACTION="list-domains"; shift ;;
        --mount)         MOUNTS+=("$2"); shift 2 ;;
        --remove-mount)  REMOVE_MOUNTS+=("$2"); shift 2 ;;
        --list-mounts)   ACTION="list-mounts"; shift ;;
        --network)         NETWORKS+=("$2"); shift 2 ;;
        --remove-network)  REMOVE_NETWORKS+=("$2"); shift 2 ;;
        --list-networks)   ACTION="list-networks"; shift ;;
        --launcher)        LAUNCHERS+=("$2"); shift 2 ;;
        --remove-launcher) REMOVE_LAUNCHERS+=("$2"); shift 2 ;;
        --list-launchers)  ACTION="list-launchers"; shift ;;
        --add-account)     ADD_ACCOUNT="$2"; ACTION="add-account"; shift 2 ;;
        --remove-account)  REMOVE_ACCOUNTS+=("$2"); ACTION="remove-account"; shift 2 ;;
        --list-accounts)   ACTION="list-accounts"; shift ;;
        --picker)      ACTION="picker"; shift ;;
        --copy-ssh-keys) ACTION="copy-ssh-keys"; shift ;;
        --sandbox-dev) SANDBOX_DEV=true; shift ;;
        --no-cache)    NO_CACHE=true; shift ;;
        --environment) ENVIRONMENT="$2"; shift 2 ;;
        --workdir)     WORKDIR="$2"; shift 2 ;;
        --ssh-port)    SSH_PORT="$2"; shift 2 ;;
        *)
            echo "Unknown argument: $1" >&2
            exit 1
            ;;
    esac
done

# Default action
[ -z "$ACTION" ] && ACTION="start"

# Absolute before anything hashes it, or a relative --workdir names a different instance
WORKDIR="$(realpath -m "$WORKDIR")"

# --- Color helpers ---

yellow() { echo -e "\033[33m$*\033[0m"; }
red()    { echo -e "\033[31m$*\033[0m"; }

# --- Functions ---

get_instance_name() {
    local env_name="$1"
    local normalized
    normalized="$(echo "$WORKDIR" | sed 's:/*$::' | tr '[:upper:]' '[:lower:]')"
    local workdir_name
    workdir_name="$(basename "$normalized")"
    local hash
    hash="$(echo -n "${normalized}:${env_name}" | sha256sum | cut -c1-8)"
    # Compose project names allow only [a-z0-9_-], so slug the basename. The hash
    # is over the raw path, so names that collapse together (foo.git / foo-git)
    # still get distinct instances.
    local slug
    slug="$(printf '%s' "$workdir_name" | sed 's/[^a-z0-9_-][^a-z0-9_-]*/-/g; s/^-//; s/-$//')"
    [ -n "$slug" ] || slug="workspace"
    echo "${slug}-${env_name}-${hash}"
}

reserved_ports() {
    [ -d "$SANDBOX_DIR" ] || return 0
    for cfg in "$SANDBOX_DIR"/*/.claude-sandbox.json; do
        [ -f "$cfg" ] && jq -r '.port // empty' "$cfg" 2>/dev/null
    done
    return 0
}

find_available_port() {
    local used
    used="$(ss -tlnH 2>/dev/null | awk '{print $4}' | grep -oE '[0-9]+$')"
    # A stopped sandbox owns its port without listening on it, so honour every
    # port already persisted in the state dirs too.
    used="$used
$(reserved_ports)"
    for p in $(seq 22001 22999); do
        if ! echo "$used" | grep -qx "$p"; then
            echo "$p"
            return
        fi
    done
    echo "No available port in range 22001-22999" >&2
    exit 1
}

get_ssh_port() {
    local instance_name="$1"
    if [ "$SSH_PORT" -ne 0 ]; then
        echo "$SSH_PORT"
        return
    fi
    local config_file="$SANDBOX_DIR/$instance_name/.claude-sandbox.json"
    if [ -f "$config_file" ]; then
        local port
        port="$(jq -r '.port // empty' "$config_file")"
        if [ -n "$port" ]; then
            echo "$port"
            return
        fi
    fi
    echo 0
}

instance_config_file() {
    echo "$SANDBOX_DIR/$1/.claude-sandbox.json"
}

# Splits <host-path>:<container-path>[:ro] into MOUNT_SOURCE/MOUNT_TARGET/MOUNT_RO
parse_mount() {
    local spec="$1"
    local s="$spec"

    MOUNT_RO=false
    if [[ "$s" =~ ^(.+):(ro|rw)$ ]]; then
        [ "${BASH_REMATCH[2]}" = "ro" ] && MOUNT_RO=true
        s="${BASH_REMATCH[1]}"
    fi

    if [[ ! "$s" =~ ^(.+):(/.*)$ ]]; then
        echo "Invalid mount '$spec'. Expected <host-path>:<container-path>[:ro]" >&2
        return 1
    fi

    local src="${BASH_REMATCH[1]}"
    local tgt="${BASH_REMATCH[2]}"
    while [ "${tgt%/}" != "$tgt" ]; do tgt="${tgt%/}"; done

    if [ ! -e "$src" ]; then
        echo "Mount source does not exist: $src" >&2
        return 1
    fi

    if [ -z "$tgt" ]; then
        echo "Invalid mount '$spec'. The container path must be absolute and not '/'" >&2
        return 1
    fi

    local reserved
    for reserved in $RESERVED_MOUNT_TARGETS; do
        if [ "$tgt" = "$reserved" ]; then
            echo "Cannot mount over $tgt - it is used by the sandbox itself" >&2
            return 1
        fi
    done

    MOUNT_SOURCE="$(realpath "$src")"
    MOUNT_TARGET="$tgt"
}

update_instance_mounts() {
    local instance_name="$1"
    local config
    config="$(instance_config_file "$instance_name")"
    [ -f "$config" ] || echo '{}' > "$config"

    # First run for this instance: --workdir becomes an ordinary /workspace mount.
    # Seeding does not set MOUNTS_CHANGED - it must not recreate a running container.
    if [ "$(jq 'has("mounts")' "$config")" = "false" ]; then
        if [ ! -d "$WORKDIR" ]; then
            echo "Workspace directory does not exist: $WORKDIR" >&2
            exit 1
        fi
        jq --arg s "$(realpath "$WORKDIR")" \
            '.mounts = [{source: $s, target: "/workspace", readOnly: false}]' "$config" > "$config.tmp"
        mv "$config.tmp" "$config"
    fi

    local spec
    if [ ${#REMOVE_MOUNTS[@]} -gt 0 ]; then
        for spec in "${REMOVE_MOUNTS[@]}"; do
            local tgt="/${spec#/}"
            while [ "${tgt%/}" != "$tgt" ]; do tgt="${tgt%/}"; done
            local before after
            before="$(jq '(.mounts // []) | length' "$config")"
            jq --arg t "$tgt" '.mounts = ((.mounts // []) | map(select(.target != $t)))' "$config" > "$config.tmp"
            mv "$config.tmp" "$config"
            after="$(jq '(.mounts // []) | length' "$config")"
            if [ "$before" = "$after" ]; then
                echo "No mount at $tgt"
            else
                echo "Removed mount: $tgt"
                MOUNTS_CHANGED=true
            fi
        done
    fi

    if [ ${#MOUNTS[@]} -gt 0 ]; then
        for spec in "${MOUNTS[@]}"; do
            parse_mount "$spec" || exit 1
            local matched
            matched="$(jq --arg s "$MOUNT_SOURCE" --arg t "$MOUNT_TARGET" --argjson ro "$MOUNT_RO" \
                '(.mounts // []) | map(select(.source == $s and .target == $t and .readOnly == $ro)) | length' "$config")"
            if [ "$matched" != "0" ]; then
                continue
            fi
            jq --arg s "$MOUNT_SOURCE" --arg t "$MOUNT_TARGET" --argjson ro "$MOUNT_RO" \
                '.mounts = ((.mounts // []) | map(select(.target != $t)) + [{source: $s, target: $t, readOnly: $ro}])' \
                "$config" > "$config.tmp"
            mv "$config.tmp" "$config"
            MOUNTS_CHANGED=true
            if [ "$MOUNT_RO" = true ]; then
                echo "Mounting $MOUNT_SOURCE -> $MOUNT_TARGET (read-only)"
            else
                echo "Mounting $MOUNT_SOURCE -> $MOUNT_TARGET"
            fi
        done
    fi

    write_mounts_override "$instance_name"
}

write_mounts_override() {
    local config
    config="$(instance_config_file "$1")"
    local file="$CLAUDE_STATE_DIR/mounts.compose.yml"

    if [ "$(jq '(.mounts // []) | length' "$config")" -eq 0 ]; then
        rm -f "$file"
        MOUNTS_FILE=""
        return
    fi

    local src
    while IFS= read -r src; do
        [ -e "$src" ] || yellow "WARNING: mount source no longer exists: $src"
    done < <(jq -r '(.mounts // [])[] | .source' "$config")

    # Long syntax avoids colon-splitting; create_host_path must be explicit or compose
    # falls back to legacy Binds, which silently create a missing source as an empty dir
    {
        echo "services:"
        echo "  claude:"
        echo "    volumes:"
        jq -r '(.mounts // [])[] |
            "      - type: bind\n        source: \(.source | @json)\n        target: \(.target | @json)" +
            (if .readOnly then "\n        read_only: true" else "" end) +
            "\n        bind:\n          create_host_path: false"' "$config"
    } > "$file"

    MOUNTS_FILE="$file"
}

show_mounts() {
    local config
    config="$(instance_config_file "$1")"

    echo ""
    echo "[$1] mounts:"
    if [ ! -f "$config" ] || [ "$(jq '(.mounts // []) | length' "$config")" -eq 0 ]; then
        echo "  (none)"
    else
        jq -r '(.mounts // [])[] | "  \(.source) -> \(.target)" + (if .readOnly then " (read-only)" else "" end)' "$config"
    fi
    echo ""
}

check_network_name() {
    if [[ ! "$1" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]]; then
        echo "Invalid network '$1'. Expected a Docker network name" >&2
        return 1
    fi
}

# IPv4 only: the gateway's rules for these subnets are iptables, not ip6tables
network_subnets() {
    docker network inspect "$1" --format '{{range .IPAM.Config}}{{println .Subnet}}{{end}}' 2>/dev/null \
        | grep -v ':' | grep -v '^[[:space:]]*$' || true
}

update_instance_networks() {
    local instance_name="$1"
    local config name
    config="$(instance_config_file "$instance_name")"

    if [ ${#REMOVE_NETWORKS[@]} -gt 0 ]; then
        for name in "${REMOVE_NETWORKS[@]}"; do
            local before after
            before="$(jq '(.networks // []) | length' "$config")"
            jq --arg n "$name" '.networks = ((.networks // []) | map(select(. != $n)))' "$config" > "$config.tmp"
            mv "$config.tmp" "$config"
            after="$(jq '(.networks // []) | length' "$config")"
            if [ "$before" = "$after" ]; then
                echo "Not attached to network $name"
            else
                echo "Detached from network: $name"
                NETWORKS_CHANGED=true
            fi
        done
    fi

    if [ ${#NETWORKS[@]} -gt 0 ]; then
        for name in "${NETWORKS[@]}"; do
            local matched
            matched="$(jq --arg n "$name" '(.networks // []) | map(select(. == $n)) | length' "$config")"
            if [ "$matched" -gt 0 ]; then
                continue
            fi
            jq --arg n "$name" '.networks = ((.networks // []) + [$n])' "$config" > "$config.tmp"
            mv "$config.tmp" "$config"
            NETWORKS_CHANGED=true
            echo "Attaching the gateway to network: $name"
        done
    fi

    write_networks_override "$instance_name"
}

write_networks_override() {
    local config
    config="$(instance_config_file "$1")"
    local file="$CLAUDE_STATE_DIR/networks.compose.yml"

    if [ "$(jq '(.networks // []) | length' "$config")" -eq 0 ]; then
        rm -f "$file"
        NETWORKS_FILE=""
        export SANDBOX_EXTRA_SUBNETS=""
        return
    fi

    local subnets="" name found
    while IFS= read -r name; do
        found="$(network_subnets "$name" | tr '\n' ' ')"
        [ -n "$found" ] || yellow "WARNING: network not found or has no IPv4 subnet: $name"
        subnets="$subnets$found"
    done < <(jq -r '(.networks // [])[]' "$config")

    {
        echo "networks:"
        jq -r '(.networks // [])[] | "  \(. | @json):\n    external: true"' "$config"
        echo "services:"
        echo "  gateway:"
        echo "    networks:"
        jq -r '(.networks // [])[] | "      \(. | @json):"' "$config"
    } > "$file"

    NETWORKS_FILE="$file"
    # Read by the gateway's start.sh to open the FORWARD/MASQUERADE rules
    export SANDBOX_EXTRA_SUBNETS="${subnets%% }"
}

show_networks() {
    local config
    config="$(instance_config_file "$1")"

    echo ""
    echo "[$1] attached networks:"
    if [ ! -f "$config" ] || [ "$(jq '(.networks // []) | length' "$config")" -eq 0 ]; then
        echo "  (none)"
    else
        local name found
        while IFS= read -r name; do
            found="$(network_subnets "$name" | tr '\n' ' ')"
            found="${found% }"
            [ -n "$found" ] || found="not found"
            echo "  $name ($found)"
        done < <(jq -r '(.networks // [])[]' "$config")
    fi
    echo ""
}

# Splits <label>=<container-path>[:key=<k>] into LAUNCHER_LABEL/LAUNCHER_CWD/LAUNCHER_KEY
parse_launcher() {
    local spec="$1"
    local s="$spec"

    LAUNCHER_KEY=""
    if [[ "$s" =~ ^(.*):key=(.)$ ]]; then
        LAUNCHER_KEY="${BASH_REMATCH[2]}"
        s="${BASH_REMATCH[1]}"
    fi

    if [[ ! "$s" =~ ^([^=]+)=(/.*)$ ]]; then
        echo "Invalid launcher '$spec'. Expected <label>=<container-path>[:key=<k>]" >&2
        return 1
    fi

    local label="${BASH_REMATCH[1]}"
    local cwd="${BASH_REMATCH[2]}"
    while [ "${#cwd}" -gt 1 ] && [ "${cwd%/}" != "$cwd" ]; do cwd="${cwd%/}"; done

    if [[ -z "$label" || "$label" == *$'\t'* ]]; then
        echo "Invalid launcher '$spec'. The label must be non-empty and tab-free" >&2
        return 1
    fi

    if [ "$LAUNCHER_KEY" = "b" ]; then
        echo "Invalid launcher '$spec'. The key 'b' is reserved for the Bash entry" >&2
        return 1
    fi

    LAUNCHER_LABEL="$label"
    LAUNCHER_CWD="$cwd"
}

# The list the sandbox actually gets, as key<TAB>label<TAB>cwd: the explicit one
# if set, otherwise one entry per mount, otherwise a bare /workspace entry.
resolve_launchers() {
    local config json='{}'
    config="$(instance_config_file "$1")"
    # Read-only: --list-launchers must work before the state directory exists
    if [ -f "$config" ]; then
        json="$(cat "$config")"
    fi

    # Fields are tab-separated and never empty: `read` treats a tab as IFS
    # whitespace, so an empty field would collapse and shift the rest along.
    # An unassigned key is therefore "-", which launcher.sh reads back as none.
    jq -r '
        def deflabel: sub("^.*/"; "") | if . == "" then "Root" else (.[0:1] | ascii_upcase) + .[1:] end;
        def key: if (. // "") == "" then "-" else . end;
        (if ((.launchers // []) | length) > 0 then
            [.launchers[] | {label, cwd, key: (.key | key)}]
         elif ((.mounts // []) | length) > 0 then
            [.mounts[] | {label: (.target | deflabel), cwd: .target, key: "-"}]
         else
            [{label: "Claude", cwd: "/workspace", key: "-"}]
         end)[] | [.key, .label, .cwd] | @tsv
    ' <<< "$json" | assign_launcher_keys
}

assign_launcher_keys() {
    local keys=() labels=() cwds=() used=" b " k l c i p
    while IFS=$'\t' read -r k l c; do
        keys+=("$k"); labels+=("$l"); cwds+=("$c")
        if [ "$k" != "-" ]; then used="$used$k "; fi
    done

    for i in "${!keys[@]}"; do
        if [ "${keys[$i]}" = "-" ]; then
            for p in "${LAUNCHER_KEY_POOL[@]}"; do
                case "$used" in *" $p "*) continue ;; esac
                keys[$i]="$p"; used="$used$p "; break
            done
        fi
        # Past the pool the entry stays "-": still in the menu, just mouse-only
        printf '%s\t%s\t%s\n' "${keys[$i]}" "${labels[$i]}" "${cwds[$i]}"
    done
}

update_instance_launchers() {
    local instance_name="$1"
    local config
    config="$(instance_config_file "$instance_name")"
    [ -f "$config" ] || echo '{}' > "$config"

    local explicit
    explicit="$([ "$(jq '(.launchers // []) | length' "$config")" -gt 0 ] && echo true || echo false)"

    # --remove-launcher against a derived list has to freeze it first, or the
    # removal would simply be re-derived on the next launch.
    if [ "$explicit" = false ] && [ ${#REMOVE_LAUNCHERS[@]} -gt 0 ]; then
        local derived
        derived="$(resolve_launchers "$instance_name" |
            jq -Rn '[inputs | split("\t") | {label: .[1], cwd: .[2], key: ""}]')"
        jq --argjson l "$derived" '.launchers = $l' "$config" > "$config.tmp"
        mv "$config.tmp" "$config"
        explicit=true
    fi

    if [ ${#REMOVE_LAUNCHERS[@]} -gt 0 ]; then
        local label before after
        for label in "${REMOVE_LAUNCHERS[@]}"; do
            before="$(jq '(.launchers // []) | length' "$config")"
            jq --arg n "$label" '.launchers = ((.launchers // []) | map(select(.label != $n)))' "$config" > "$config.tmp"
            mv "$config.tmp" "$config"
            after="$(jq '(.launchers // []) | length' "$config")"
            if [ "$before" = "$after" ]; then
                echo "No launcher named $label"
            else
                echo "Removed launcher: $label"
            fi
        done
    fi

    # The first --launcher on an instance replaces the derived list outright
    if [ ${#LAUNCHERS[@]} -gt 0 ]; then
        if [ "$explicit" = false ]; then
            jq '.launchers = []' "$config" > "$config.tmp"
            mv "$config.tmp" "$config"
        fi
        local spec
        for spec in "${LAUNCHERS[@]}"; do
            parse_launcher "$spec" || exit 1
            jq --arg n "$LAUNCHER_LABEL" --arg c "$LAUNCHER_CWD" --arg k "$LAUNCHER_KEY" \
                '.launchers = ((.launchers // []) | map(select(.label != $n)) + [{label: $n, cwd: $c, key: $k}])' \
                "$config" > "$config.tmp"
            mv "$config.tmp" "$config"
            echo "Launcher: $LAUNCHER_LABEL -> $LAUNCHER_CWD"
        done
    fi

    write_launchers_file "$instance_name"
}

write_launchers_file() {
    local file="$CLAUDE_STATE_DIR/launchers.conf"
    if [ -d "$file" ]; then
        rm -rf "$file"
    fi
    # Truncated in place so the container's bind mount keeps tracking it
    resolve_launchers "$1" > "$file"
}

show_launchers() {
    echo ""
    echo "[$1] launchers:"
    local config
    config="$(instance_config_file "$1")"
    if [ ! -f "$config" ] || [ "$(jq '(.launchers // []) | length' "$config")" -eq 0 ]; then
        echo "  (derived from the mount list)"
    fi
    resolve_launchers "$1" | while IFS=$'\t' read -r k l c; do
        printf '  %s  %s -> %s\n' "$k" "$l" "$c"
    done
    echo "  b  Bash"
    echo ""
}

# Account names become token file names, menu labels and tmux window suffixes
check_account_name() {
    if ! [[ "$1" =~ ^[a-z0-9][a-z0-9_-]*$ ]]; then
        echo "Invalid account name '$1'. Use lowercase letters, digits, '-' and '_'" >&2
        return 1
    fi
}

accounts_dir() {
    echo "$SANDBOX_DIR/$1/accounts"
}

read_account_token() {
    local token
    read -rs -p "Token: " token
    echo "" >&2
    printf '%s' "$token" | tr -d '[:space:]'
}

do_add_account() {
    local name="$1" token
    echo ""
    echo "Paste a token from 'claude setup-token', or press Enter to run it in the sandbox now."
    token="$(read_account_token)"
    if [ -z "$token" ]; then
        init_compose_env "$instance_name"
        local compose_args
        read -ra compose_args <<< "$(get_compose_args)"
        if ! test_sandbox_running "${compose_args[@]}"; then
            echo "Sandbox not running; starting it to sign in..."
            sandbox_up "$ALLOCATED_PORT" "$instance_name"
        fi
        echo ""
        echo "Sign in to the account for '$name'; the token is printed at the end."
        docker compose "${compose_args[@]}" exec -u claude claude bash -lc 'claude setup-token' || true
        echo ""
        echo "Paste the token printed above."
        token="$(read_account_token)"
    fi
    if [[ "$token" != sk-ant-* ]]; then
        echo "That is not a Claude token (expected sk-ant-...); nothing was saved" >&2
        exit 1
    fi

    local dir path
    dir="$(accounts_dir "$instance_name")"
    mkdir -p "$dir"
    path="$dir/$name.token"
    # Swapped in by rename rather than rewritten, so the container never reads a
    # half-written token through the directory mount
    (umask 077; printf '%s' "$token" > "$path.tmp")
    mv -f "$path.tmp" "$path"
    echo "Saved account: $name"

    # Containers created before accounts existed lack the mount
    local container="claude-$instance_name-claude-1"
    if [ -n "$(docker ps -q --filter "name=^$container\$" 2>/dev/null)" ] &&
        ! docker exec "$container" test -x /usr/local/bin/claude-as -a -d /opt/sandbox/accounts 2>/dev/null; then
        echo "This sandbox predates accounts; --rebuild it to make them available."
    fi
}

do_remove_accounts() {
    local dir name
    dir="$(accounts_dir "$instance_name")"
    for name in "${REMOVE_ACCOUNTS[@]}"; do
        if [ -f "$dir/$name.token" ]; then
            rm -f "$dir/$name.token"
            echo "Removed account: $name"
        else
            echo "No account named $name"
        fi
    done
}

show_accounts() {
    local dir f any=false
    dir="$(accounts_dir "$1")"
    echo ""
    echo "[$1] accounts:"
    for f in "$dir"/*.token; do
        [ -s "$f" ] || continue
        echo "  $(basename "$f" .token)"
        any=true
    done
    [ "$any" = true ] || echo "  (none - Claude uses the sandbox's own /login)"
    echo ""
}

resolve_environment() {
    local matched=()
    for env_ in "${VALID_ENVIRONMENTS[@]}"; do
        local candidate="$SANDBOX_DIR/$(get_instance_name "$env_")"
        if [ -d "$candidate" ]; then
            matched+=("$env_")
        fi
    done

    if [ ${#matched[@]} -eq 1 ]; then
        ENVIRONMENT="${matched[0]}"
        echo "Using environment: $ENVIRONMENT (inferred from previous use)"
    elif [ ${#matched[@]} -gt 1 ]; then
        echo ""
        echo "Multiple environments found for this directory: ${matched[*]}"
        echo "Please specify one with --environment <name>"
        echo ""
        exit 1
    fi
}

show_usage() {
    echo ""
    echo "Usage:"
    echo "  claude-sandbox [--start] --environment <name> [--workdir <path>]"
    echo "                 [--ssh-port <port>] [--mount <spec>]"
    echo "  claude-sandbox --restart --environment <name> [--workdir <path>]"
    echo "                 [--ssh-port <port>]"
    echo "  claude-sandbox --rebuild [--no-cache] --environment <name> [--workdir <path>]"
    echo "                 [--ssh-port <port>]"
    echo "  claude-sandbox --connect --environment <name>"
    echo "  claude-sandbox --update-claude --environment <name>"
    echo "  claude-sandbox --allow-domain <domain>[,<domain>...] --environment <name>"
    echo "  claude-sandbox --list-domains --environment <name>"
    echo "  claude-sandbox --remove-mount <container-path> --environment <name>"
    echo "  claude-sandbox --list-mounts --environment <name>"
    echo "  claude-sandbox --network <name> --environment <name>"
    echo "  claude-sandbox --remove-network <name> --environment <name>"
    echo "  claude-sandbox --list-networks --environment <name>"
    echo "  claude-sandbox --launcher <spec> --environment <name>"
    echo "  claude-sandbox --remove-launcher <label> --environment <name>"
    echo "  claude-sandbox --list-launchers --environment <name>"
    echo "  claude-sandbox --add-account <name> --environment <name>"
    echo "  claude-sandbox --remove-account <name> --environment <name>"
    echo "  claude-sandbox --list-accounts --environment <name>"
    echo "  claude-sandbox --picker"
    echo "  claude-sandbox --copy-ssh-keys"
    echo ""
    echo "Environments: ${VALID_ENVIRONMENTS[*]}"
    echo ""
    echo "Commands (default: --start):"
    echo "  --start            Start the sandbox (build if necessary)"
    echo "  --restart          Stop and restart the container"
    echo "  --rebuild          Force rebuild the container image"
    echo "  --no-cache         With --rebuild, build without using the Docker layer cache"
    echo "  --connect          SSH into the container"
    echo "  --update-claude    Update Claude Code in the persistent home volume (no rebuild)"
    echo "  --allow-domain     Allow domains or IPv4 addresses through the gateway now (no rebuild, persists)"
    echo "  --list-domains     List the domains the gateway currently allows"
    echo "  --list-mounts      List the directories mounted into the sandbox"
    echo "  --list-networks    List the external Docker networks the gateway is attached to"
    echo "  --list-launchers   List the tmux status bar launch targets"
    echo "  --add-account      Add a Claude account to launch under (claude setup-token)"
    echo "  --remove-account   Remove an account by name (repeatable)"
    echo "  --list-accounts    List the accounts Claude can be launched under"
    echo "  --picker           Open the native sandbox picker (interactive menu)"
    echo "  --copy-ssh-keys    Populate ~/.claude-sandbox/authorized_keys from ~/.ssh"
    echo ""
    echo "Options:"
    echo "  --environment  Runtime environment (inferred if only one exists for directory)"
    echo "  --workdir      Workspace directory, mounted at /workspace on first launch"
    echo "                 (default: current directory)"
    echo "  --ssh-port     SSH port (default: auto-assigned)"
    echo "  --mount        Directory to mount: <host-path>:<container-path>[:ro] (repeatable)"
    echo "  --remove-mount Drop a mount by its container path, /workspace included (repeatable)"
    echo "  --network      External Docker network to attach the gateway to (repeatable)"
    echo "  --remove-network Detach the gateway from a network by name (repeatable)"
    echo "  --launcher     Status bar launch target: <label>=<container-path>[:key=<k>]"
    echo "                 (repeatable; defaults to one per mount)"
    echo "  --remove-launcher Drop a launch target by its label (repeatable)"
    echo "  --sandbox-dev  Bind-mount runtime scripts for live iteration"
    echo ""
}

copy_ssh_keys() {
    # Remove authorized_keys if it's a directory (Docker creates one when mounting a missing file)
    if [ -d "$AUTHORIZED_KEYS_FILE" ]; then
        rm -rf "$AUTHORIZED_KEYS_FILE"
    fi

    local user_ssh_dir="$HOME/.ssh"
    local keys=()

    # Fetch all public keys
    if compgen -G "$user_ssh_dir/*.pub" > /dev/null 2>&1; then
        while IFS= read -r line; do
            keys+=("$line")
        done < <(cat "$user_ssh_dir"/*.pub)
    fi

    # Fetch authorized_keys
    if [ -f "$user_ssh_dir/authorized_keys" ]; then
        while IFS= read -r line; do
            keys+=("$line")
        done < "$user_ssh_dir/authorized_keys"
    fi

    if [ ${#keys[@]} -eq 0 ]; then
        echo "No public keys found in $user_ssh_dir" >&2
        return 1
    fi

    # Preserve the picker's key if it exists in the current file
    if [ -f "$AUTHORIZED_KEYS_FILE" ]; then
        while IFS= read -r line; do
            if [[ "$line" == *claude-sandbox-picker ]]; then
                keys+=("$line")
            fi
        done < "$AUTHORIZED_KEYS_FILE"
    fi

    # Write unique keys
    printf '%s\n' "${keys[@]}" | sort -u > "$AUTHORIZED_KEYS_FILE"

    local count
    count="$(wc -l < "$AUTHORIZED_KEYS_FILE")"
    echo ""
    echo "Wrote $count key(s) to $AUTHORIZED_KEYS_FILE"
    echo ""

    if ! compgen -G "$user_ssh_dir/*.pub" > /dev/null 2>&1; then
        yellow "WARNING: No SSH key pair found on this machine."
        yellow "  You will not be able to connect from this machine without one."
        yellow "  Generate a key pair with: ssh-keygen -t ed25519"
        echo ""
    fi

    return 0
}

do_connect() {
    local instance_name
    instance_name="$(get_instance_name "$ENVIRONMENT")"
    local port
    port="$(get_ssh_port "$instance_name")"
    if [ "$port" -eq 0 ]; then
        echo "No sandbox found for this environment. Start one first." >&2
        exit 1
    fi
    ssh -o StrictHostKeyChecking=no -p "$port" claude@127.0.0.1
}

do_update_claude() {
    init_compose_env "$instance_name"
    local compose_args
    read -ra compose_args <<< "$(get_compose_args)"

    # The install lives in the persistent home volume, so the update sticks.
    # Bring the stack up first if needed (compose builds the image if missing).
    if ! test_sandbox_running "${compose_args[@]}"; then
        echo "Sandbox not running; starting it to apply the update..."
        sandbox_up "$ALLOCATED_PORT" "$instance_name"
    fi

    echo ""
    echo "Updating Claude Code in [$instance_name]..."

    # Unset DISABLE_AUTOUPDATER (set for the running session) so the explicit
    # update is never suppressed.
    docker compose "${compose_args[@]}" exec -T -u claude claude env -u DISABLE_AUTOUPDATER bash -lc 'claude update; echo; claude --version'
}

do_gateway_domains() {
    init_compose_env "$instance_name"
    local compose_args
    read -ra compose_args <<< "$(get_compose_args)"

    if ! test_sandbox_running "${compose_args[@]}"; then
        echo "Sandbox not running. Start it first, or edit $CLAUDE_STATE_DIR/allowed-domains.conf and start." >&2
        return 1
    fi

    docker compose "${compose_args[@]}" exec -T gateway allow-domain "$@"
}

do_picker() {
    exec bash "$SCRIPT_DIR/picker/picker.sh"
}

stop_picker() {
    local picker_compose="$SCRIPT_DIR/picker/compose.yml"
    export SANDBOX_AUTHORIZED_KEYS="$AUTHORIZED_KEYS_FILE"
    docker compose -f "$picker_compose" -p claude-picker down 2>/dev/null || true
}

ensure_picker() {
    local picker_compose_args=("-f" "$SCRIPT_DIR/picker/compose.yml")
    if [ "$SANDBOX_DEV" = true ]; then
        picker_compose_args+=("-f" "$SCRIPT_DIR/picker/dev.compose.yml")
    fi

    # Ensure authorized keys file exists
    if [ ! -f "$AUTHORIZED_KEYS_FILE" ]; then
        touch "$AUTHORIZED_KEYS_FILE"
    fi

    export SANDBOX_AUTHORIZED_KEYS="$AUTHORIZED_KEYS_FILE"
    export HOST_HOSTNAME="$(hostname)"

    local port="${PICKER_SSH_PORT:-22000}"

    local running
    running="$(docker compose "${picker_compose_args[@]}" -p claude-picker ps --status running --format '{{.Name}}' 2>/dev/null || true)"
    if ! echo "$running" | grep -q "picker"; then
        docker compose "${picker_compose_args[@]}" -p claude-picker up -d --build
        # Both forms: we connect via 127.0.0.1, but older entries used localhost
        ssh-keygen -R "[127.0.0.1]:$port" 2>/dev/null || true
        ssh-keygen -R "[localhost]:$port" 2>/dev/null || true
    fi
}

test_sandbox_running() {
    local compose_args=("$@")
    local running
    running="$(docker compose "${compose_args[@]}" ps --status running --format '{{.Name}}' 2>/dev/null || true)"
    echo "$running" | grep -q "$ENVIRONMENT"
}

init_compose_env() {
    local instance_name="$1"

    # Per-instance state directory
    export CLAUDE_STATE_DIR="$SANDBOX_DIR/$instance_name"
    mkdir -p "$CLAUDE_STATE_DIR/.claude"

    # Seed the sandbox's Claude Code settings. Transcripts are pruned after
    # cleanupPeriodDays (default 30); keep roughly ten years instead.
    local settings_file="$CLAUDE_STATE_DIR/.claude/settings.json"
    if [ ! -f "$settings_file" ]; then
        echo '{ "cleanupPeriodDays": 3650 }' > "$settings_file"
    fi

    # Per-instance gateway allowlist; must exist so Docker mounts a file, not a directory
    local domains_file="$CLAUDE_STATE_DIR/allowed-domains.conf"
    if [ -d "$domains_file" ]; then
        rm -rf "$domains_file"
    fi
    if [ ! -f "$domains_file" ]; then
        touch "$domains_file"
    fi

    # Account tokens for claude-as; must exist so Docker mounts our directory
    local accounts="$CLAUDE_STATE_DIR/accounts"
    [ -f "$accounts" ] && rm -f "$accounts"
    mkdir -p "$accounts"

    # Resolve or allocate SSH port
    local port
    port="$(get_ssh_port "$instance_name")"
    if [ "$port" -eq 0 ]; then
        port="$(find_available_port)"
    fi
    local config_file="$CLAUDE_STATE_DIR/.claude-sandbox.json"
    if [ -f "$config_file" ]; then
        jq --argjson v "$port" '.port = $v' "$config_file" > "$config_file.tmp"
        mv "$config_file.tmp" "$config_file"
    else
        echo "{\"port\": $port}" > "$config_file"
    fi

    export COMPOSE_PROJECT_NAME="claude-$instance_name"
    export SANDBOX_ROOT="$SCRIPT_DIR"
    export SANDBOX_ENV="$ENVIRONMENT"
    export SANDBOX_WORKSPACE="$(basename "$WORKDIR")"
    export HOME="$HOME"
    export CLAUDE_SSH_PORT="$port"

    # SSH authorized keys file
    export SANDBOX_AUTHORIZED_KEYS="$AUTHORIZED_KEYS_FILE"

    if [ -d "$SANDBOX_AUTHORIZED_KEYS" ]; then
        rm -rf "$SANDBOX_AUTHORIZED_KEYS"
    fi

    if [ ! -f "$SANDBOX_AUTHORIZED_KEYS" ]; then
        touch "$SANDBOX_AUTHORIZED_KEYS"
    fi

    ALLOCATED_PORT="$port"

    # Applies --network/--remove-network, and exports the subnets the gateway opens up
    update_instance_networks "$instance_name"

    # Applies --mount/--remove-mount and regenerates the override from the persisted set
    update_instance_mounts "$instance_name"

    # Applies --launcher/--remove-launcher and regenerates launchers.conf, which the
    # container re-reads per click — no recreate needed, unlike a mount change
    update_instance_launchers "$instance_name"
}

get_compose_args() {
    local args=("-f" "$SCRIPT_DIR/docker-compose.yml" "-f" "$SCRIPT_DIR/environments/$ENVIRONMENT/compose.yml")
    if [ "$SANDBOX_DEV" = true ]; then
        args+=("-f" "$SCRIPT_DIR/dev.compose.yml")
    fi
    if [ -n "$NETWORKS_FILE" ]; then
        args+=("-f" "$NETWORKS_FILE")
    fi
    if [ -n "$MOUNTS_FILE" ]; then
        args+=("-f" "$MOUNTS_FILE")
    fi
    echo "${args[@]}"
}

init_state_dir() {
    # Ensure .claude.json exists in state dir
    local claude_json="$CLAUDE_STATE_DIR/.claude.json"
    if [ ! -f "$claude_json" ]; then
        echo '{}' > "$claude_json"
    fi

    # Fix ownership so container's claude user (UID 1000) can read/write
    docker run --rm -v "$CLAUDE_STATE_DIR/.claude:/state" alpine chown -R 1000:1000 /state
    docker run --rm -v "$claude_json:/state/.claude.json" alpine chown 1000:1000 /state/.claude.json

    # Remove stale SSH host key for this port (both forms — older entries used localhost)
    ssh-keygen -R "[127.0.0.1]:$CLAUDE_SSH_PORT" 2>/dev/null || true
    ssh-keygen -R "[localhost]:$CLAUDE_SSH_PORT" 2>/dev/null || true
}

sandbox_build() {
    local compose_args
    read -ra compose_args <<< "$(get_compose_args)"
    local build_args=()
    if [ "$NO_CACHE" = true ]; then
        build_args+=("--no-cache")
    fi
    docker compose "${compose_args[@]}" build "${build_args[@]}"
    init_state_dir
}

sandbox_up() {
    local compose_args
    read -ra compose_args <<< "$(get_compose_args)"
    ensure_picker
    docker compose "${compose_args[@]}" up -d
    wait_for_sshd "$1"
    show_connection_info "$2" "$1"
}

wait_for_sshd() {
    local port="$1"
    local retries=0

    while [ $retries -lt 15 ]; do
        local result
        result="$(ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o ConnectTimeout=1 -p "$port" claude@127.0.0.1 echo ok 2>&1 || true)"
        if [ "$result" = "ok" ]; then
            break
        fi
        sleep 0.5
        retries=$(( retries + 1 ))
    done
}

show_connection_info() {
    local instance_name="$1"
    local port="$2"
    local picker_port="${PICKER_SSH_PORT:-22000}"

    echo ""
    echo "[$instance_name] ($ENVIRONMENT)"

    local config
    config="$(instance_config_file "$instance_name")"
    if [ ! -f "$config" ] || [ "$(jq '(.mounts // []) | length' "$config")" -eq 0 ]; then
        echo "  mount: (none)"
    else
        jq -r '(.mounts // [])[] | "  mount: \(.source) -> \(.target)" + (if .readOnly then " (read-only)" else "" end)' "$config"
    fi

    resolve_launchers "$instance_name" | while IFS=$'\t' read -r k l c; do
        printf '  launch: %s  %s -> %s\n' "$k" "$l" "$c"
    done

    echo ""
    echo "  Connect directly to the sandbox:"
    echo "      ssh -p $port claude@127.0.0.1"
    echo ""
    echo "  Connect through the sandbox picker:"
    echo "      ssh -p $picker_port claude@127.0.0.1"
    echo ""

    show_ssh_warnings
}

show_ssh_warnings() {
    local has_keys=false
    if [ -f "$SANDBOX_AUTHORIZED_KEYS" ] && [ -s "$SANDBOX_AUTHORIZED_KEYS" ]; then
        has_keys=true
    fi

    if [ "$has_keys" = false ]; then
        yellow "WARNING: No SSH keys configured. You will not be able to connect."
        echo ""
        yellow "  Add public keys to: $AUTHORIZED_KEYS_FILE"
        yellow "  Or re-run with --copy-ssh-keys to import from ~/.ssh"
        echo ""
    fi

    if ! compgen -G "$HOME/.ssh/*.pub" > /dev/null 2>&1; then
        yellow "WARNING: No SSH key pair found on this machine."
        yellow "  You will not be able to connect from this machine without one."
        yellow "  Generate a key pair with: ssh-keygen -t ed25519"
        echo ""
    fi
}

# --- Validation ---

# Check exclusive flags
NON_BUILD_ACTIONS="^(connect|picker|copy-ssh-keys|update-claude|allow-domain|list-domains|list-mounts|list-networks|list-launchers|add-account|remove-account|list-accounts)$"

if [ "$SANDBOX_DEV" = true ] && [[ "$ACTION" =~ $NON_BUILD_ACTIONS ]] && [ "$ACTION" != "picker" ]; then
    echo "--sandbox-dev can only be used with --start, --rebuild, --restart, or --picker" >&2
    exit 1
fi

if { [ ${#MOUNTS[@]} -gt 0 ] || [ ${#REMOVE_MOUNTS[@]} -gt 0 ]; } && [[ "$ACTION" =~ $NON_BUILD_ACTIONS ]]; then
    echo "--mount/--remove-mount can only be used with --start, --rebuild, or --restart" >&2
    exit 1
fi

if { [ ${#NETWORKS[@]} -gt 0 ] || [ ${#REMOVE_NETWORKS[@]} -gt 0 ]; } && [[ "$ACTION" =~ $NON_BUILD_ACTIONS ]]; then
    echo "--network/--remove-network can only be used with --start, --rebuild, or --restart" >&2
    exit 1
fi

if { [ ${#LAUNCHERS[@]} -gt 0 ] || [ ${#REMOVE_LAUNCHERS[@]} -gt 0 ]; } && [[ "$ACTION" =~ $NON_BUILD_ACTIONS ]]; then
    echo "--launcher/--remove-launcher can only be used with --start, --rebuild, or --restart" >&2
    exit 1
fi

# Reject bad specs before any state directory or port is claimed
if [ -n "$ADD_ACCOUNT" ]; then
    check_account_name "$ADD_ACCOUNT" || exit 1
fi

if [ ${#MOUNTS[@]} -gt 0 ]; then
    for spec in "${MOUNTS[@]}"; do
        parse_mount "$spec" || exit 1
    done
fi

if [ ${#LAUNCHERS[@]} -gt 0 ]; then
    for spec in "${LAUNCHERS[@]}"; do
        parse_launcher "$spec" || exit 1
    done
fi

if [ ${#NETWORKS[@]} -gt 0 ]; then
    for spec in "${NETWORKS[@]}"; do
        check_network_name "$spec" || exit 1
        if ! docker network inspect "$spec" --format '{{.Name}}' >/dev/null 2>&1; then
            echo "No such Docker network: $spec" >&2
            exit 1
        fi
    done
fi

if [ ${#REMOVE_NETWORKS[@]} -gt 0 ]; then
    for spec in "${REMOVE_NETWORKS[@]}"; do
        check_network_name "$spec" || exit 1
    done
fi

if [ "$NO_CACHE" = true ] && [ "$ACTION" != "rebuild" ]; then
    echo "--no-cache can only be used with --rebuild" >&2
    exit 1
fi

# Handle actions that don't need an environment
if [ "$ACTION" = "copy-ssh-keys" ]; then
    copy_ssh_keys
    exit $?
fi

if [ "$ACTION" = "picker" ]; then
    do_picker
    exit $?
fi

# Resolve environment if not specified
if [ -z "$ENVIRONMENT" ]; then
    resolve_environment
fi

if [ -z "$ENVIRONMENT" ]; then
    echo ""
    echo "No sandbox exists for $WORKDIR yet; specify one with --environment <name>"
    show_usage
    exit 0
fi

# Validate environment
valid=false
for env_ in "${VALID_ENVIRONMENTS[@]}"; do
    if [ "$env_" = "$ENVIRONMENT" ]; then
        valid=true
        break
    fi
done

if [ "$valid" = false ]; then
    echo "" >&2
    echo "Unknown environment: $ENVIRONMENT. Valid options: ${VALID_ENVIRONMENTS[*]}" >&2
    echo "" >&2
    exit 1
fi

# --- Actions ---

instance_name="$(get_instance_name "$ENVIRONMENT")"

case "$ACTION" in
    connect)
        do_connect
        ;;
    update-claude)
        do_update_claude
        ;;
    allow-domain)
        do_gateway_domains "${ALLOW_DOMAINS[@]}"
        ;;
    list-domains)
        do_gateway_domains --list
        ;;
    list-mounts)
        show_mounts "$instance_name"
        ;;
    list-networks)
        show_networks "$instance_name"
        ;;
    list-launchers)
        show_launchers "$instance_name"
        ;;
    add-account)
        do_add_account "$ADD_ACCOUNT"
        ;;
    remove-account)
        do_remove_accounts
        ;;
    list-accounts)
        show_accounts "$instance_name"
        ;;
    restart)
        init_compose_env "$instance_name"
        read -ra compose_args <<< "$(get_compose_args)"
        if test_sandbox_running "${compose_args[@]}"; then
            docker compose "${compose_args[@]}" down
        fi
        sandbox_up "$ALLOCATED_PORT" "$instance_name"
        ;;
    rebuild)
        init_compose_env "$instance_name"
        read -ra compose_args <<< "$(get_compose_args)"
        if test_sandbox_running "${compose_args[@]}"; then
            docker compose "${compose_args[@]}" down
        fi
        stop_picker
        sandbox_build
        sandbox_up "$ALLOCATED_PORT" "$instance_name"
        ;;
    start|*)
        init_compose_env "$instance_name"
        read -ra compose_args <<< "$(get_compose_args)"
        if test_sandbox_running "${compose_args[@]}"; then
            if [ "$NETWORKS_CHANGED" = true ]; then
                # Only the gateway changes, but the claude container resolved its gateway
                # IP once at init, so the whole stack goes down rather than risk a stale route
                echo ""
                echo "Restarting the sandbox to apply the network change (tmux sessions are lost)..."
                docker compose "${compose_args[@]}" down
                sandbox_up "$ALLOCATED_PORT" "$instance_name"
            elif [ "$MOUNTS_CHANGED" = true ]; then
                # Mounts are fixed at container creation, so compose has to replace it
                echo ""
                echo "Recreating the sandbox container to apply the mount change (tmux sessions are lost)..."
                sandbox_up "$ALLOCATED_PORT" "$instance_name"
            else
                show_connection_info "$instance_name" "$ALLOCATED_PORT"
            fi
        else
            sandbox_build
            sandbox_up "$ALLOCATED_PORT" "$instance_name"
        fi
        ;;
esac
