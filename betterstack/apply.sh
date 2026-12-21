#!/usr/bin/env bash
# Create or update the Better Stack items in monitors.json: monitors (matched by pronounceable_name), their
# status page entries (matched by monitor), heartbeats and Prometheus integrations (matched by name).
# Never deletes, and never prints the secret URLs Better Stack returns.
# Usage: BETTERSTACK_API_TOKEN=<team "Incidents" token> betterstack/apply.sh [--dry-run] [monitors.json]
set -euo pipefail

API="${BETTERSTACK_API:-https://incidents.betterstack.com/api}"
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

# Prints the first page (250 items) of a list.
list() {
  local out
  out=$(api GET "$1?per_page=250") || return 1
  if [ -n "$(jq -r '.pagination.next // empty' <<<"$out")" ]; then
    echo "warning: more than 250 items at $1, only the first page was compared" >&2
  fi
  printf '%s\n' "$out"
}

# Prints the values of field $2 in the file's list $1, as a JSON array.
names() {
  jq -c --arg l "$1" --arg k "$2" '[(.[$l] // [])[] | .[$k]]' "$file"
}

# A managed name used twice in Better Stack is ambiguous: stop before changing anything.
check_dups() {
  local items=$1 key=$2 managed=$3 kind=$4 dups
  dups=$(jq -r --arg k "$key" --argjson m "$managed" \
    '[.data[].attributes[$k] | select(IN($m[]))] | group_by(.) | map(select(length > 1)[0]) | .[]' <<<"$items")
  if [ -n "$dups" ]; then
    echo "Better Stack has several $kind named: $dups. Delete the extra ones in the web UI." >&2
    exit 1
  fi
}

# Prints the fields of JSON object $1 whose values differ from the attributes object $2.
changed() {
  jq -c --argjson have "$2" 'with_entries(select(.value != $have[.key]))' <<<"$1"
}

# Creates or updates each item on stdin (one JSON object per line) in the list $items at $path, matched by
# field $key; only differing fields are sent. Sets $created to {name: id} for the items it creates.
sync() {
  local path=$1 key=$2 items=$3 label=$4 want name have changes id
  created='{}'
  while IFS= read -r want; do
    name=$(jq -r --arg k "$key" '.[$k]' <<<"$want")
    have=$(jq -c --arg k "$key" --arg n "$name" 'first(.data[] | select(.attributes[$k] == $n)) // empty' <<<"$items")
    if [ -z "$have" ]; then
      echo "create    $label$name"
      if ! $dry_run; then
        id=$(api POST "$path" "$want" | jq -r .data.id)
        created=$(jq -c --arg n "$name" --arg id "$id" '. + {($n): $id}' <<<"$created")
      fi
      continue
    fi
    changes=$(changed "$want" "$(jq -c .attributes <<<"$have")")
    if [ "$changes" = "{}" ]; then
      echo "ok        $label$name"
    else
      echo "update    $label$name: $(jq -r 'keys | join(", ")' <<<"$changes")"
      $dry_run || api PATCH "$path/$(jq -r .id <<<"$have")" "$changes" >/dev/null
    fi
  done
}

# Items made by hand stay; list them so they are not forgotten.
unmanaged() {
  jq -r --arg k "$2" --argjson m "$3" --arg l "$4" \
    '.data[].attributes[$k] | select(IN($m[]) | not) | "unmanaged \($l)\(.)"' <<<"$1"
}

jq -e '.monitors | length > 0' "$file" >/dev/null ||
  { echo "$file: needs a non-empty .monitors list" >&2; exit 1; }
for l in monitors:pronounceable_name heartbeats:name prometheus_integrations:name; do
  jq -e --arg l "${l%%:*}" --arg k "${l#*:}" '[(.[$l] // [])[] | .[$k]] | all(type == "string") and length == (unique | length)' \
    "$file" >/dev/null || { echo "$file: every item in .${l%%:*} needs a unique ${l#*:}" >&2; exit 1; }
done
jq -e '[.monitors[] | select(has("status_page"))] as $shown
  | (($shown | length) == 0 or (.status_page.id | type == "string"))
  and all($shown[]; .status_page.public_name | type == "string")
  and ($shown | map(.status_page.public_name) | length == (unique | length))' "$file" >/dev/null ||
  { echo "$file: a monitor's status_page needs a unique public_name, and .status_page.id must be set" >&2; exit 1; }

# Read everything first, so a problem stops the run before the first change.
monitors=$(list /v6/monitors)
check_dups "$monitors" pronounceable_name "$(names monitors pronounceable_name)" monitors
heartbeats='{"data":[]}'
if jq -e 'has("heartbeats")' "$file" >/dev/null; then
  heartbeats=$(list /v5/heartbeats)
  check_dups "$heartbeats" name "$(names heartbeats name)" heartbeats
fi
integrations='{"data":[]}'
if jq -e 'has("prometheus_integrations")' "$file" >/dev/null; then
  integrations=$(list /v3/prometheus-integrations)
  check_dups "$integrations" name "$(names prometheus_integrations name)" "Prometheus integrations"
fi
page=$(jq -r '.status_page.id // empty' "$file")
resources='{"data":[]}'
if [ -n "$page" ]; then
  resources=$(list "/v6/status-pages/$page/resources")
  # A public name already on the page for something else would show twice.
  clash=$(jq -r --slurpfile f "$file" --argjson mons "$monitors" '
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
sync /v6/monitors pronounceable_name "$monitors" "" \
  < <(jq -c '.defaults as $d | .monitors[] | $d + . | del(.status_page)' "$file")
monitor_ids=$created
unmanaged "$monitors" pronounceable_name "$(names monitors pronounceable_name)" ""

if [ -n "$page" ]; then
  seen=" "
  while IFS= read -r want; do
    name=$(jq -r .monitor <<<"$want")
    want=$(jq -c 'del(.monitor)' <<<"$want")
    pub=$(jq -r .public_name <<<"$want")
    mid=$(jq -r --arg n "$name" --argjson c "$monitor_ids" \
      '$c[$n] // first(.data[] | select(.attributes.pronounceable_name == $n) | .id) // empty' <<<"$monitors")
    have=""
    if [ -n "$mid" ]; then
      have=$(jq -c --arg id "$mid" 'first(.data[]
        | select(.attributes.resource_type == "Monitor" and (.attributes.resource_id | tostring) == $id)) // empty' <<<"$resources")
    fi
    if [ -z "$have" ]; then
      echo "create    status page: $pub"
      $dry_run || api POST "/v6/status-pages/$page/resources" \
        "$(jq -c --arg id "$mid" '{resource_type: "Monitor", resource_id: $id} + .' <<<"$want")" >/dev/null
      continue
    fi
    seen+="$(jq -r .id <<<"$have") "
    changes=$(changed "$want" "$(jq -c .attributes <<<"$have")")
    if [ "$changes" = "{}" ]; then
      echo "ok        status page: $pub"
    else
      echo "update    status page: $pub: $(jq -r 'keys | join(", ")' <<<"$changes")"
      $dry_run || api PATCH "/v6/status-pages/$page/resources/$(jq -r .id <<<"$have")" "$changes" >/dev/null
    fi
  done < <(jq -c '(.status_page.resource_defaults // {}) as $d
    | .monitors[] | select(has("status_page")) | $d + .status_page + {monitor: .pronounceable_name}' "$file")
  jq -r --arg seen "$seen" '.data[] | select(.id as $id | $seen | contains(" \($id) ") | not)
    | "unmanaged status page: \(.attributes.public_name)"' <<<"$resources"
fi

if jq -e 'has("heartbeats")' "$file" >/dev/null; then
  sync /v5/heartbeats name "$heartbeats" "heartbeat: " < <(jq -c '.heartbeats[]' "$file")
  unmanaged "$heartbeats" name "$(names heartbeats name)" "heartbeat: "
fi
if jq -e 'has("prometheus_integrations")' "$file" >/dev/null; then
  sync /v3/prometheus-integrations name "$integrations" "integration: " < <(jq -c '.prometheus_integrations[]' "$file")
  unmanaged "$integrations" name "$(names prometheus_integrations name)" "integration: "
fi
