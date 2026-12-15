#!/bin/sh
# Add domains to the gateway allowlist and apply them to the running gateway.
set -e

DOMAIN_DIR=/etc/gateway/allowed-domains.d
INSTANCE_CONF="$DOMAIN_DIR/90-instance.conf"
IPSET_CONF=/etc/dnsmasq.d/ipsets.conf
RELOAD_FLAG=/run/dnsmasq-reload
DNSMASQ_PIDFILE=/run/dnsmasq.pid

usage() {
  echo "Usage: allow-domain <domain|ipv4>...  Allow domains or IPs and apply them now" >&2
  echo "       allow-domain --list           Print the effective allowlist" >&2
  echo "       allow-domain --apply          Regenerate dnsmasq config and reload" >&2
  exit 64
}

# Every *.conf in DOMAIN_DIR, comments and blanks stripped. Word-split because a
# line may hold several domains; inline comments are therefore not supported.
list_domains() {
  cat "$DOMAIN_DIR"/*.conf 2>/dev/null \
    | tr -d '\r' | grep -v '^#' | tr -s ' \t' '\n' | grep -v '^$' | sort -u
}

is_ipv4() {
  echo "$1" | awk -F. 'NF == 4 && /^[0-9.]+$/ && $1 < 256 && $2 < 256 && $3 < 256 && $4 < 256 { ok = 1 } END { exit !ok }'
}

# IPv4 entries go straight into the ipset; dnsmasq fills it for the domains.
# dnsmasq reads its config only at startup, so applying means restarting it. The
# flag tells start.sh's respawn loop that this death was intentional.
apply() {
  list_domains | grep -Ev '^[0-9.]+$' | sed 's|^|ipset=/|; s|$|/allowed_hosts|' > "$IPSET_CONF"
  for ip in $(list_domains | grep -E '^[0-9.]+$'); do
    if is_ipv4 "$ip"; then ipset add -exist allowed_hosts "$ip"; fi
  done

  [ -f "$DNSMASQ_PIDFILE" ] || return 0
  pid=$(cat "$DNSMASQ_PIDFILE")
  kill -0 "$pid" 2>/dev/null || return 0

  : > "$RELOAD_FLAG"
  kill "$pid"

  waited=0
  while [ "$waited" -lt 50 ] && ! nc -z 127.0.0.1 53 2>/dev/null; do
    sleep 0.1
    waited=$((waited + 1))
  done
}

# Tolerate pasted URLs and wildcards: https://*.example.com:8443/x -> example.com
normalize() {
  echo "$1" | tr 'A-Z' 'a-z' \
    | sed 's|^[a-z][a-z0-9+.-]*://||; s|/.*$||; s|:[0-9]*$||; s|^\*\.||; s|^\.||; s|\.$||'
}

[ $# -gt 0 ] || usage

case "$1" in
  --list)  list_domains; exit 0 ;;
  --apply) apply; exit 0 ;;
  -*)      usage ;;
esac

# Validate everything before writing anything, so a typo can't half-apply
allowed=$(list_domains)
pending=""
for arg in "$@"; do
  domain=$(normalize "$arg")
  if echo "$domain" | grep -Eq '^[0-9.]+$'; then
    if ! is_ipv4 "$domain"; then
      echo "Not a valid IPv4 address: $arg" >&2
      exit 1
    fi
  elif ! echo "$domain" \
    | grep -Eq '^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$'; then
    echo "Not a valid domain: $arg" >&2
    exit 1
  fi
  if echo "$allowed" | grep -qx "$domain"; then
    echo "Already allowed: $domain"
  else
    allowed="$allowed
$domain"
    pending="$pending $domain"
  fi
done

[ -n "$pending" ] || exit 0

# Append only — this file is a bind mount, so rewriting it would break the mount
for domain in $pending; do
  echo "$domain" >> "$INSTANCE_CONF"
done

apply

for domain in $pending; do
  if is_ipv4 "$domain"; then
    echo "Allowed: $domain"
    continue
  fi
  # Resolve through the local dnsmasq so the IPs enter the ipset now, rather
  # than on the sandbox's next lookup
  if nslookup "$domain" 127.0.0.1 >/dev/null 2>&1; then
    echo "Allowed: $domain"
  else
    echo "Allowed: $domain (warning: does not currently resolve)"
  fi
done
