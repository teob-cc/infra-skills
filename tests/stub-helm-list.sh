#!/usr/bin/env bash
# What `helm list` prints for these releases, for the helm stand-ins of the test suites. As Helm 4.3 does,
# the status flags restrict the list to the states they name (none: every state), -n to one namespace
# (none: "default", -A: all), and no more than --max releases are shown (256; 0: all).
# A record whose status Helm does not have, or a text that is no JSON list, is printed as it is.
#
# Usage: tests/stub-helm-list.sh '<JSON list>' <the arguments of helm>
set -euo pipefail
list=$1 ns=default max=256 states=()
shift
while [[ $# -gt 0 ]]; do
  case "$1" in
    -A|--all-namespaces) ns="" ;;
    -n|--namespace) ns=$2; shift ;;
    --max) max=$2; shift ;;
    --deployed|--failed|--superseded|--uninstalled|--uninstalling) states+=("${1#--}") ;;
    --pending) states+=(pending-install pending-upgrade pending-rollback) ;;
  esac
  shift
done
jq -e 'type == "array"' >/dev/null 2>&1 <<<"$list" || { printf '%s\n' "$list"; exit 0; }
jq -c --arg ns "$ns" --argjson max "$max" --arg states "${states[*]-}" '
  ["deployed", "failed", "superseded", "uninstalled", "uninstalling", "pending-install", "pending-upgrade", "pending-rollback"] as $known
  | ($states | split(" ")) as $want
  | map(select($ns == "" or (has("namespace") | not) or .namespace == $ns)
      | select($want == [] or ((.status // "") as $s | ($known | index([$s]) | not) or ($want | index([$s])))))
  | if $max > 0 then .[:$max] else . end' <<<"$list"
