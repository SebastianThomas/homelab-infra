#!/usr/bin/env bash
# Create or update the Better Stack monitors in monitors.json, matched by pronounceable_name,
# and their entries on the status page, matched by monitor. Never deletes.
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

# Prints the JSON keys of $1 whose values differ from the attributes object $2.
changed() {
  jq -c --argjson have "$2" 'with_entries(select(.value != $have[.key]))' <<<"$1"
}

jq -e '.monitors | length > 0 and ([.[].pronounceable_name] | length == (unique | length))' "$file" >/dev/null ||
  { echo "$file: needs a non-empty .monitors list with unique pronounceable_name values" >&2; exit 1; }
jq -e '[.monitors[] | select(has("status_page"))] as $shown
  | (($shown | length) == 0 or (.status_page.id | type == "string"))
  and all($shown[]; .status_page.public_name | type == "string")
  and ($shown | map(.status_page.public_name) | length == (unique | length))' "$file" >/dev/null ||
  { echo "$file: a monitor's status_page needs a unique public_name, and .status_page.id must be set" >&2; exit 1; }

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

page=$(jq -r '.status_page.id // empty' "$file")
resources='{"data":[]}'
if [ -n "$page" ]; then
  resources=$(api GET "/status-pages/$page/resources?per_page=250")
  # A public name already on the page for something else would show twice: stop before changing anything.
  clash=$(jq -r --slurpfile f "$file" --argjson mons "$existing" '
    ($mons.data | map({key: .attributes.pronounceable_name, value: .id}) | from_entries) as $ids
    | [.data[].attributes] as $have
    | $f[0].monitors[] | select(has("status_page")) | . as $w
    | select(any($have[]; .public_name == $w.status_page.public_name
        and (.resource_type != "Monitor" or (.resource_id | tostring) != ($ids[$w.pronounceable_name] // ""))))
    | $w.status_page.public_name' <<<"$resources")
  if [ -n "$clash" ]; then
    echo "The status page already shows something else as: $clash. Rename or remove it in the web UI." >&2
    exit 1
  fi
fi

if $dry_run; then echo "Dry run: nothing is changed."; fi
created='{}'
while IFS= read -r want; do
  name=$(jq -r .pronounceable_name <<<"$want")
  have=$(jq -c --arg n "$name" 'first(.data[] | select(.attributes.pronounceable_name == $n)) // empty' <<<"$existing")
  if [ -z "$have" ]; then
    echo "create    $name"
    if ! $dry_run; then
      id=$(api POST /monitors "$want" | jq -r .data.id)
      created=$(jq -c --arg n "$name" --arg id "$id" '. + {($n): $id}' <<<"$created")
    fi
    continue
  fi
  # Only the fields that differ from what Better Stack reports are sent.
  changes=$(changed "$want" "$(jq -c .attributes <<<"$have")")
  if [ "$changes" = "{}" ]; then
    echo "ok        $name"
  else
    echo "update    $name: $(jq -r 'keys | join(", ")' <<<"$changes")"
    $dry_run || api PATCH "/monitors/$(jq -r .id <<<"$have")" "$changes" >/dev/null
  fi
done < <(jq -c '.defaults as $d | .monitors[] | $d + . | del(.status_page)' "$file")

# Monitors made by hand stay; list them so they are not forgotten.
jq -r --slurpfile f "$file" '($f[0].monitors | map(.pronounceable_name)) as $managed
  | .data[].attributes.pronounceable_name | select(IN($managed[]) | not) | "unmanaged \(.)"' <<<"$existing"

[ -n "$page" ] || exit 0
seen=" "
while IFS= read -r want; do
  name=$(jq -r .monitor <<<"$want")
  want=$(jq -c 'del(.monitor)' <<<"$want")
  pub=$(jq -r .public_name <<<"$want")
  mid=$(jq -r --arg n "$name" --argjson c "$created" \
    '$c[$n] // first(.data[] | select(.attributes.pronounceable_name == $n) | .id) // empty' <<<"$existing")
  have=""
  if [ -n "$mid" ]; then
    have=$(jq -c --arg id "$mid" 'first(.data[]
      | select(.attributes.resource_type == "Monitor" and (.attributes.resource_id | tostring) == $id)) // empty' <<<"$resources")
  fi
  if [ -z "$have" ]; then
    echo "create    status page: $pub"
    $dry_run || api POST "/status-pages/$page/resources" \
      "$(jq -c --arg id "$mid" '{resource_type: "Monitor", resource_id: $id} + .' <<<"$want")" >/dev/null
    continue
  fi
  seen+="$(jq -r .id <<<"$have") "
  changes=$(changed "$want" "$(jq -c .attributes <<<"$have")")
  if [ "$changes" = "{}" ]; then
    echo "ok        status page: $pub"
  else
    echo "update    status page: $pub: $(jq -r 'keys | join(", ")' <<<"$changes")"
    $dry_run || api PATCH "/status-pages/$page/resources/$(jq -r .id <<<"$have")" "$changes" >/dev/null
  fi
done < <(jq -c '(.status_page.resource_defaults // {}) as $d
  | .monitors[] | select(has("status_page")) | $d + .status_page + {monitor: .pronounceable_name}' "$file")

# Entries added in the web UI stay as well.
jq -r --arg seen "$seen" '.data[] | select(.id as $id | $seen | contains(" \($id) ") | not)
  | "unmanaged status page: \(.attributes.public_name)"' <<<"$resources"
