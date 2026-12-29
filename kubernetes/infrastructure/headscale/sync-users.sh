#!/usr/bin/env bash
# Creates the Headscale users in users.json that do not exist yet, and a one-time pre-auth key (as a Secret)
# for each pod listed there that has not joined the tailnet yet. Never renames or deletes anything, and never
# prints a key. Run by kubernetes/bootstrap.sh.
# Usage: sync-users.sh [users.json]
set -euo pipefail

file="${1:-$(dirname "$0")/users.json}"
hs() { kubectl -n headscale exec deploy/headscale -c headscale -- headscale "$@" </dev/null; }

jq -e '(.users | keys) as $u | all(.pods[]; .user | IN($u[]))' "$file" >/dev/null ||
  { echo "$file: every pod's user must be in .users" >&2; exit 1; }
kubectl -n headscale rollout status deploy/headscale --timeout=120s >/dev/null

users=$(hs users list -o json)
while IFS= read -r name; do
  if jq -e --arg n "$name" 'any(.[]?; .name == $n)' <<<"$users" >/dev/null; then
    echo "ok        user: $name"
  else
    echo "create    user: $name"
    hs users create "$name" >/dev/null
  fi
done < <(jq -r '.users | keys_unsorted[]' "$file")
# Users made by hand stay; list them so they are not forgotten.
jq -r --slurpfile f "$file" '.[]? | .name | select(IN($f[0].users | keys[]) | not) | "unmanaged user: \(.)"' <<<"$users"

users=$(hs users list -o json)
nodes=$(hs nodes list -o json)
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
while IFS=$'\t' read -r node user namespace secret; do
  if jq -e --arg n "$node" 'any(.[]?; .given_name == $n)' <<<"$nodes" >/dev/null; then
    echo "ok        pod: $node"
    continue
  fi
  echo "new key   pod: $node (user $user)"
  uid=$(jq -r --arg n "$user" 'first(.[] | select(.name == $n) | .id)' <<<"$users")
  key=$(hs preauthkeys create --user "$uid" --expiration 24h -o json | jq -er .key)
  if [ -n "${GITHUB_ACTIONS:-}" ]; then echo "::add-mask::$key"; fi
  printf '%s' "$key" >"$dir/authkey"
  kubectl create namespace "$namespace" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  kubectl -n "$namespace" create secret generic "$secret" --from-file="$dir/authkey" \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null
done < <(jq -r '.pods[] | [.node, .user, .namespace, .secret] | @tsv' "$file")
