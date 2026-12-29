#!/bin/sh
# Opens a website through the exit node every 5 minutes. The address the website sees must be the home
# connection's (its DynDNS name); only then is the Better Stack heartbeat pinged. After REPORT_AFTER seconds
# of failures it reports the reason, which opens an incident. See README.md#exit-node-check.
set -u

ts() { timeout 20 tailscale --socket=/tmp/tailscaled.sock "$@" 2>&1; }

# Prints why the exit node is not usable, or nothing if it is. The reason goes to Better Stack, so the
# home connection's name and address only go to the pod's log (stderr).
problem() {
  # On every run: an exit node that registered again has a new ID.
  out=$(ts set --exit-node="$EXIT_NODE") || { echo "cannot use $EXIT_NODE as exit node: $out"; return; }
  home_dns=$(cat /config/home-dns 2>/dev/null) || { echo "the home DNS name is not set (EXIT_NODE_HOME_DNS)"; return; }
  home=$(nslookup -type=a "$home_dns." | awk '/^Name/ { n = 1 } n && /^Address/ { print $2; exit }')
  [ -n "$home" ] || { echo "the home DNS name does not resolve"; return; }
  seen=
  for url in $ECHO_URLS; do
    seen=$(http_proxy=http://127.0.0.1:1055 timeout 30 wget -T 20 -qO- "$url" 2>/dev/null | head -c 64 | tr -d '[:space:]')
    [ -z "$seen" ] || break
  done
  [ -n "$seen" ] || { echo "no website answers through $EXIT_NODE"; return; }
  if [ "$seen" != "$home" ]; then
    echo "websites see $seen, but $home_dns is $home" >&2
    echo "traffic through $EXIT_NODE does not leave from the address in the home DNS name"
    return
  fi
  # A private path is the cluster's own link: a phone on the road cannot use it, so it proves nothing.
  if ts status | awk -v n="$EXIT_NODE" '$2 == n' | grep -qE 'direct (10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.|100\.|\[f[cd])'; then
    echo "$EXIT_NODE was reached over a private address (is the NetworkPolicy in place?)"
  fi
}

# send [/fail reason]; the URL is a credential, so it is never printed.
send() {
  url=$(cat /config/heartbeat-url 2>/dev/null) || { echo "no heartbeat URL yet (run the deploy workflow)"; return 1; }
  timeout 30 wget -T 20 -qO /dev/null --post-data="${2:-}" "$url${1:-}" 2>/dev/null || { echo "could not reach Better Stack"; return 1; }
}

trap 'exit 0' TERM INT
failing_since=
reported=
while :; do
  reason=$(problem)
  now=$(date +%s)
  if [ -z "$reason" ]; then
    echo "ok"
    failing_since=
    reported=
    send
    pause=300
  else
    echo "failed: $reason"
    : "${failing_since:=$now}"
    # Once per outage; Better Stack closes the incident at the next successful ping.
    if [ -z "$reported" ] && [ $((now - failing_since)) -ge "$REPORT_AFTER" ]; then
      send /fail "$reason" && reported=1
    fi
    pause=60
  fi
  sleep "$pause" &
  wait $!
done
