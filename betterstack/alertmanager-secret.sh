#!/usr/bin/env bash
# Writes the Better Stack URLs Alertmanager posts to into the Secret monitoring/alertmanager-betterstack
# (read by kubernetes/infrastructure/monitoring/vmalertmanagerconfig-betterstack.yaml). The URLs are
# credentials: they go to kubectl through files, are masked in GitHub Actions and are never printed.
# Problems only warn, so a Better Stack outage cannot fail a deploy.
# Usage: BETTERSTACK_API_TOKEN=<team "Incidents" token> betterstack/alertmanager-secret.sh [monitors.json]
set -euo pipefail

API="${BETTERSTACK_API:-https://incidents.betterstack.com/api}"
file="${1:-$(dirname "$0")/monitors.json}"
if [ -z "${BETTERSTACK_API_TOKEN:-}" ]; then
  echo "::warning::BETTERSTACK_API_TOKEN not set - Alertmanager sends nothing to Better Stack. See README.md#uptime-alert"
  exit 0
fi

dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
failed=false

# Saves attribute $4 of the item named $3 in the list at $2 as the Secret key $1.
add() {
  local key=$1 path=$2 name=$3 attr=$4 url
  if ! url=$(curl -sS --fail-with-body -K <(printf 'header = "Authorization: Bearer %s"\n' "$BETTERSTACK_API_TOKEN") \
    "$API$path?per_page=250" | jq -r --arg n "$name" --arg a "$attr" 'first(.data[] | select(.attributes.name == $n) | .attributes[$a]) // empty'); then
    echo "::warning::Better Stack API: GET $path failed - the Secret is left as it was."
    failed=true
    return 0
  fi
  if [ -z "$url" ]; then
    echo "::warning::Better Stack has no item \"$name\" at $path yet. Run the betterstack workflow, then deploy again."
    return 0
  fi
  if [ -n "${GITHUB_ACTIONS:-}" ]; then echo "::add-mask::$url"; fi
  printf '%s' "$url" >"$dir/$key"
}

add heartbeat-url /v5/heartbeats "$(jq -r .alertmanager.heartbeat "$file")" url
add incidents-url /v3/prometheus-integrations "$(jq -r .alertmanager.incidents "$file")" webhook_url

if $failed || { [ ! -s "$dir/heartbeat-url" ] && [ ! -s "$dir/incidents-url" ]; }; then
  exit 0
fi
kubectl create namespace monitoring --dry-run=client -o yaml | kubectl apply -f -
kubectl -n monitoring create secret generic alertmanager-betterstack --from-file="$dir" \
  --dry-run=client -o yaml | kubectl apply -f -
