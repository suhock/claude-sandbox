#!/bin/sh
set -e

RELOAD_FLAG=/run/dnsmasq-reload
DNSMASQ_PIDFILE=/run/dnsmasq.pid

# --- Allowed domains ---
# Copy environment-specific domains if present
ENV_DOMAINS="/etc/gateway/environments/${SANDBOX_ENV}/allowed-domains.conf"
if [ -f "$ENV_DOMAINS" ]; then
  cp "$ENV_DOMAINS" /etc/gateway/allowed-domains.d/10-env.conf
fi

# ipset for allowed destination IPs: filled by dnsmasq for allowed domains, and
# by allow-domain --apply for allowed IPv4 addresses, so it must exist first.
ipset create allowed_hosts hash:ip 2>/dev/null || ipset flush allowed_hosts

# Turn every allowlist file into dnsmasq ipset directives. Clear the pidfile
# first: a container restart keeps /run, and a stale pid could be reused.
rm -f "$RELOAD_FLAG" "$DNSMASQ_PIDFILE"
allow-domain --apply

# --- DNS ---
# Respawn dnsmasq when allow-domain restarts it to pick up a new allowlist; any
# other exit falls through to the supervision loop below.
run_dnsmasq() {
  while :; do
    dnsmasq -k -C /etc/dnsmasq.conf &
    child=$!
    echo "$child" > "$DNSMASQ_PIDFILE"
    status=0
    wait "$child" || status=$?
    if [ -f "$RELOAD_FLAG" ]; then
      rm -f "$RELOAD_FLAG"
      echo "Restarting dnsmasq with updated allowlist"
      continue
    fi
    echo "dnsmasq exited (status $status)" >&2
    return "$status"
  done
}

run_dnsmasq &
DNSMASQ_PID=$!

# --- iptables ---
# Start from a clean slate so a container restart (which keeps the network
# namespace) doesn't stack duplicates behind the REJECT rules
iptables -F FORWARD
iptables -t nat -F POSTROUTING

# Find the outbound (default network) interface
OUTBOUND_IF=$(ip route | awk '/default/{print $5}')

# NAT outbound traffic
iptables -t nat -A POSTROUTING -o "$OUTBOUND_IF" -j MASQUERADE

# Allow established/related connections
iptables -A FORWARD -m state --state ESTABLISHED,RELATED -j ACCEPT

# Allow traffic to IPs that dnsmasq has resolved for allowed domains
iptables -A FORWARD -m set --match-set allowed_hosts dst -j ACCEPT

# Extra Docker networks the gateway was attached to (-Network). Joining one is
# the opt-in, so the whole subnet is reachable. Matching on the destination
# subnet avoids having to work out which interface Docker gave each network.
for subnet in ${SANDBOX_EXTRA_SUBNETS:-}; do
  echo "Allowing attached network $subnet"
  iptables -A FORWARD -d "$subnet" -j ACCEPT
  iptables -t nat -A POSTROUTING -d "$subnet" -j MASQUERADE
done

# Reject everything else
iptables -A FORWARD -p tcp -j REJECT --reject-with tcp-reset
iptables -A FORWARD -j REJECT --reject-with icmp-port-unreachable

# --- SSH forwarding ---
# Wait for claude container's sshd to be reachable before accepting connections.
# `nc -z claude 22` is not a usable gate: busybox nc exits 0 when the name fails
# to resolve, and Docker's embedded DNS forwards unknown names upstream, where a
# search-domain wildcard can answer with an unrelated internet host that also
# serves SSH. So resolve first, require a directly-connected route (no "via",
# i.e. one of our own Docker networks), and only then check for the banner.
claude_addr() {
  addr=$(getent ahostsv4 claude 2>/dev/null | awk '$2 == "STREAM" { print $1; exit }')
  [ -n "$addr" ] || return 1
  ip route get "$addr" 2>/dev/null | head -1 | grep -q ' via ' && return 1
  echo "$addr"
}

echo "Waiting for claude container SSH..."
while :; do
  CLAUDE_ADDR=$(claude_addr) || { sleep 0.5; continue; }
  [ "$(nc -n -w 2 "$CLAUDE_ADDR" 22 </dev/null 2>/dev/null | head -c 4)" = "SSH-" ] && break
  sleep 0.5
done
echo "Claude container SSH is ready at $CLAUDE_ADDR"

# Forward SSH with retry so connections during brief sshd restarts don't fail
socat TCP-LISTEN:22,fork TCP:claude:22 &
SOCAT_PID=$!

# Supervise both critical processes — exit if either dies so Docker restarts us
while kill -0 $DNSMASQ_PID 2>/dev/null && kill -0 $SOCAT_PID 2>/dev/null; do
  sleep 2
done
echo "Critical process exited, shutting down" >&2
kill $DNSMASQ_PID $SOCAT_PID "$(cat "$DNSMASQ_PIDFILE" 2>/dev/null)" 2>/dev/null || true
wait
exit 1
