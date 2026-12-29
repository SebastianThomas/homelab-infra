#!/usr/bin/env bash
# Writes the URLs of Better Stack heartbeats into Secrets in the namespace monitoring, for whatever pings them:
# .heartbeat_secrets in monitors.json maps each Secret to the name of its heartbeat.
# The URLs are credentials: they go to kubectl through files, are masked in GitHub Actions and are never printed.
# Problems only warn, so a Better Stack outage cannot fail a deploy.
# Usage: BETTERSTACK_API_TOKEN=<team "Incidents" token> betterstack/heartbeat-secrets.sh [monitors.json]
set -euo pipefail

API="${BETTERSTACK_API:-https://incidents.betterstack.com/api}"
file="${1:-$(dirname "$0")/monitors.json}"
if [ -z "${BETTERSTACK_API_TOKEN:-}" ]; then
  echo "::warning::BETTERSTACK_API_TOKEN not set - nothing in the cluster reports to Better Stack. See README.md#uptime-alert"
  exit 0
fi

if ! heartbeats=$(curl -sS --fail-with-body -K <(printf 'header = "Authorization: Bearer %s"\n' "$BETTERSTACK_API_TOKEN") \
  "$API/v5/heartbeats?per_page=250" | jq -c '[.data[].attributes | {name, url}]'); then
  echo "::warning::Better Stack API: listing heartbeats failed - the Secrets are left as they were."
  exit 0
fi

dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
kubectl create namespace monitoring --dry-run=client -o yaml | kubectl apply -f -
while IFS=$'\t' read -r secret name; do
  url=$(jq -r --arg n "$name" 'first(.[] | select(.name == $n) | .url) // empty' <<<"$heartbeats")
  if [ -z "$url" ]; then
    echo "::warning::Better Stack has no heartbeat \"$name\" yet. Run the betterstack workflow, then deploy again."
    continue
  fi
  if [ -n "${GITHUB_ACTIONS:-}" ]; then echo "::add-mask::$url"; fi
  printf '%s' "$url" >"$dir/heartbeat-url"
  # A request to <url>/fail opens an incident at once; its body becomes the incident's details.
  printf '%s/fail' "$url" >"$dir/heartbeat-fail-url"
  kubectl -n monitoring create secret generic "$secret" --from-file="$dir" \
    --dry-run=client -o yaml | kubectl apply -f -
done < <(jq -r '.heartbeat_secrets | to_entries[] | [.key, .value] | @tsv' "$file")
