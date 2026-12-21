#!/usr/bin/env bash
# Writes the URLs of the Better Stack heartbeat Alertmanager posts to into the Secret
# monitoring/alertmanager-betterstack (read by kubernetes/infrastructure/monitoring/vmalertmanagerconfig-betterstack.yaml).
# The URLs are credentials: they go to kubectl through files, are masked in GitHub Actions and are never printed.
# Problems only warn, so a Better Stack outage cannot fail a deploy.
# Usage: BETTERSTACK_API_TOKEN=<team "Incidents" token> betterstack/alertmanager-secret.sh [monitors.json]
set -euo pipefail

API="${BETTERSTACK_API:-https://incidents.betterstack.com/api}"
file="${1:-$(dirname "$0")/monitors.json}"
if [ -z "${BETTERSTACK_API_TOKEN:-}" ]; then
  echo "::warning::BETTERSTACK_API_TOKEN not set - Alertmanager sends nothing to Better Stack. See README.md#uptime-alert"
  exit 0
fi

name=$(jq -r .alertmanager.heartbeat "$file")
if ! url=$(curl -sS --fail-with-body -K <(printf 'header = "Authorization: Bearer %s"\n' "$BETTERSTACK_API_TOKEN") \
  "$API/v5/heartbeats?per_page=250" | jq -r --arg n "$name" 'first(.data[] | select(.attributes.name == $n) | .attributes.url) // empty'); then
  echo "::warning::Better Stack API: listing heartbeats failed - the Secret is left as it was."
  exit 0
fi
if [ -z "$url" ]; then
  echo "::warning::Better Stack has no heartbeat \"$name\" yet. Run the betterstack workflow, then deploy again."
  exit 0
fi
if [ -n "${GITHUB_ACTIONS:-}" ]; then echo "::add-mask::$url"; fi

dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
printf '%s' "$url" >"$dir/heartbeat-url"
# A request to <url>/fail opens an incident at once; its body becomes the incident's details.
printf '%s/fail' "$url" >"$dir/heartbeat-fail-url"
kubectl create namespace monitoring --dry-run=client -o yaml | kubectl apply -f -
kubectl -n monitoring create secret generic alertmanager-betterstack --from-file="$dir" \
  --dry-run=client -o yaml | kubectl apply -f -
