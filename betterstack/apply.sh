#!/usr/bin/env bash
# Create or update the Better Stack monitors in monitors.json, matched by pronounceable_name. Never deletes.
# Usage: BETTERSTACK_API_TOKEN=<team "Incidents" token> betterstack/apply.sh [--dry-run] [monitors.json]
set -euo pipefail

API="${BETTERSTACK_API:-https://incidents.betterstack.com/api/v6}"
dry_run=false
if [ "${1:-}" = --dry-run ]; then
  dry_run=true
  shift
fi
file="${1:-$(dirname "$0")/monitors.json}"
: "${BETTERSTACK_API_TOKEN:?set BETTERSTACK_API_TOKEN to a team-based Incidents API token}"

# One API call; prints the response body, or the error body on stderr and fails.
api() {
  local method=$1 path=$2 out
  local args=(-sS --fail-with-body -X "$method" -H "Content-Type: application/json")
  if [ $# -ge 3 ]; then args+=(--data "$3"); fi
  # The token reaches curl as a config file on a pipe, so it never shows up in the process list.
  if ! out=$(curl "${args[@]}" -K <(printf 'header = "Authorization: Bearer %s"\n' "$BETTERSTACK_API_TOKEN") "$API$path"); then
    echo "Better Stack API: $method $path failed: $out" >&2
    return 1
  fi
  printf '%s\n' "$out"
}

jq -e '.monitors | length > 0 and ([.[].pronounceable_name] | length == (unique | length))' "$file" >/dev/null ||
  { echo "$file: needs a non-empty .monitors list with unique pronounceable_name values" >&2; exit 1; }

existing=$(api GET "/monitors?per_page=250")
if [ -n "$(jq -r '.pagination.next // empty' <<<"$existing")" ]; then
  echo "warning: more than 250 monitors, only the first page was compared" >&2
fi

# A managed name used twice in Better Stack is ambiguous: stop before changing anything.
dups=$(jq -r --slurpfile f "$file" '($f[0].monitors | map(.pronounceable_name)) as $managed
  | [.data[].attributes.pronounceable_name | select(IN($managed[]))] | group_by(.) | map(select(length > 1)[0]) | .[]' <<<"$existing")
if [ -n "$dups" ]; then
  echo "Better Stack has several monitors named: $dups. Delete the extra ones in the web UI." >&2
  exit 1
fi

if $dry_run; then echo "Dry run: nothing is changed."; fi
while IFS= read -r want; do
  name=$(jq -r .pronounceable_name <<<"$want")
  have=$(jq -c --arg n "$name" 'first(.data[] | select(.attributes.pronounceable_name == $n)) // empty' <<<"$existing")
  if [ -z "$have" ]; then
    echo "create    $name"
    $dry_run || api POST /monitors "$want" >/dev/null
    continue
  fi
  # Only the fields that differ from what Better Stack reports are sent.
  changes=$(jq -c --argjson have "$have" 'with_entries(select(.value != $have.attributes[.key]))' <<<"$want")
  if [ "$changes" = "{}" ]; then
    echo "ok        $name"
  else
    echo "update    $name: $(jq -r 'keys | join(", ")' <<<"$changes")"
    $dry_run || api PATCH "/monitors/$(jq -r .id <<<"$have")" "$changes" >/dev/null
  fi
done < <(jq -c '.defaults as $d | .monitors[] | $d + .' "$file")

# Monitors made by hand stay; list them so they are not forgotten.
jq -r --slurpfile f "$file" '($f[0].monitors | map(.pronounceable_name)) as $managed
  | .data[].attributes.pronounceable_name | select(IN($managed[]) | not) | "unmanaged \(.)"' <<<"$existing"
