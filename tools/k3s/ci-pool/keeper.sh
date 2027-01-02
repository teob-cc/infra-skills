#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

# The keeper of the rented CI servers (docs/CI-POOL.md). ci-autoscaler.sh installs it on the server that runs both
# the k3s server and the gate, where a systemd timer runs it as root every minute. It stands outside the cluster
# because it makes join tokens and tunnel keys: no pod may be able to.
#
# Each run:
#   1. asks Hetzner for the servers with this environment's pool label. Others are never read or touched
#   2. adds their hours to the ledger; at the monthly limit no new server is rented (running jobs finish)
#   3. lifts the quarantine of a node that is one of those servers, and of no other
#   4. deletes the Node of a server that is gone, and a server that has had no node for too long
#   5. renews the tunnel keys and the join token once a day, with the autoscaler stopped meanwhile
#   6. puts the current public keys on the gate, and the limits on the autoscaler
#   7. writes metrics for node-exporter
#
# Usage: keeper.sh run | keeper.sh status

ETC="${KEEPER_ETC:-/etc/infra-ci-keeper}"         # config.json, hcloud-token, paused
VAR="${KEEPER_VAR:-/var/lib/infra-ci-keeper}"     # keys/, state.json, ledger.json, prices.json
METRICS_DIR="${KEEPER_METRICS:-/var/lib/node_exporter/textfile}"
LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
API="https://api.hetzner.cloud/v1"
NOW="${KEEPER_NOW:-$(date +%s)}"

ORPHAN_SERVER_SECONDS=1800  # the autoscaler gives up on a server after 15 minutes; this is for when it did not
KEY_SECONDS=86400
TOKEN_TTL=48h
JOB_HOURS=6                 # kept free under the monthly limit: the longest a running job still goes on

log() { echo "[ci-keeper] $*"; }
err() { echo "[ci-keeper:error] $*" >&2; PROBLEMS=$((PROBLEMS + 1)); }
die() { echo "[ci-keeper:error] $*" >&2; exit 1; }
kc() { k3s kubectl "$@"; }
PROBLEMS=0
# Runs a function with the trace (bash -x) off, for one that handles a credential. Its arguments are traced.
untraced() {
  local _xt=0 _rc
  case $- in *x*) _xt=1 ;; esac
  { set +x; } 2>/dev/null
  "$@"
  _rc=$?
  if [[ $_xt == 1 ]]; then set -x; fi
  return $_rc
}

cfg() { jq -er "$1" "$ETC/config.json"; }
save() { # <file>: stdin to it, whole or not at all
  local tmp="$1.new"
  (umask 077; cat >"$tmp")
  jq -e . "$tmp" >/dev/null || die "Not writing $1: not JSON"
  mv "$tmp" "$1"
}

# --- Hetzner ----------------------------------------------------------------------------------------------------------
HTTP=""
api() { untraced _api "$@"; } # <method> <path> <file for the answer>; the status is in HTTP
_api() {
  # The token goes through a file descriptor: it is in no process list.
  HTTP=$(curl -sS -X "$1" --max-time 30 -o "$3" -w '%{http_code}' \
    -K <(printf 'header = "Authorization: Bearer %s"\n' "$(cat "$ETC/hcloud-token")") "$API$2") || HTTP=000
}
list_servers() { # to servers.json: [{id, name, type, group, created, ipv4}]
  local page=1
  echo '[]' >"$RUN/servers.json"
  while [[ "$page" != null ]]; do
    api GET "/servers?per_page=50&page=$page&label_selector=infra-skills%2Fci-pool%3D$ENV_NAME" "$RUN/page.json"
    [[ "$HTTP" == 200 ]] || die "Hetzner does not list the servers (HTTP $HTTP)"
    # The label again, from the answer: a selector that was ignored must not hand us somebody else's servers.
    jq -s --arg env "$ENV_NAME" '.[0] + [.[1].servers[] | select(.labels["infra-skills/ci-pool"] == $env) | {
        id, name, type: .server_type.name, group: (.labels["hcloud/node-group"] // ""), ipv4: (.public_net.ipv4 != null),
        created: (.created | sub("\\+00:00$"; "Z") | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601)}]' \
      "$RUN/servers.json" "$RUN/page.json" >"$RUN/servers.new"
    mv "$RUN/servers.new" "$RUN/servers.json"
    page=$(jq -r '.meta.pagination.next_page' "$RUN/page.json")
  done
}
prices() { # prices.json, once a day: {types: {<type>: <net per hour>}, ipv4: <net per hour>}
  if [[ -f "$VAR/prices.json" ]] && jq -e --argjson now "$NOW" '.at > $now - 86400' "$VAR/prices.json" >/dev/null; then return; fi
  api GET /pricing "$RUN/pricing.json"
  if [[ "$HTTP" != 200 ]]; then
    [[ -f "$VAR/prices.json" ]] || die "Hetzner gives no prices (HTTP $HTTP)"
    err "Hetzner gives no prices (HTTP $HTTP); using the old ones"
    return
  fi
  jq --arg loc "$(cfg .location)" --argjson now "$NOW" '.pricing | {at: $now,
      types: ([.server_types[] | {key: .name, value: (.prices[] | select(.location == $loc) | .price_hourly.net | tonumber)}] | from_entries),
      ipv4: ([.primary_ips[] | select(.type == "ipv4") | .prices[] | select(.location == $loc) | .price_hourly.net | tonumber][0])}' \
    "$RUN/pricing.json" | save "$VAR/prices.json"
  jq -e --slurpfile c "$ETC/config.json" '. as $p | .ipv4 != null and all($c[0].groups[].type; $p.types[.] != null)' "$VAR/prices.json" >/dev/null || {
    rm -f "$VAR/prices.json"; die "Hetzner gives no price for one of the server types in $(cfg .location)"; }
}

# --- cost -------------------------------------------------------------------------------------------------------------
COST=0
BUDGET_STOP=false
ledger() {
  [[ -f "$VAR/ledger.json" ]] || echo '{}' | save "$VAR/ledger.json"
  # Hetzner bills started hours. A server is entered with the price of the day it was first seen.
  jq --slurpfile s "$RUN/servers.json" --slurpfile p "$VAR/prices.json" --argjson now "$NOW" '
    reduce $s[0][] as $v (.; .["\($v.id)"] |= ((. // {type: $v.type, created: $v.created,
      hourly: (($p[0].types[$v.type] // ($p[0].types | max)) + (if $v.ipv4 then $p[0].ipv4 else 0 end))}) + {seen: $now}))
    | with_entries(select(.value.seen > $now - 5184000))' "$VAR/ledger.json" >"$RUN/ledger.json"
  save "$VAR/ledger.json" <"$RUN/ledger.json"
  COST=$(jq --argjson now "$NOW" '($now | strftime("%Y-%m-01T00:00:00Z") | fromdateiso8601) as $from
    | [.[] | select(.seen >= $from) | ((.seen - ([.created, $from] | max)) / 3600 | ceil | if . < 1 then 1 else . end) * .hourly]
    | (add // 0) * 100 | round / 100' "$VAR/ledger.json")
  BUDGET_STOP=$(jq -n --slurpfile c "$ETC/config.json" --slurpfile p "$VAR/prices.json" --argjson cost "$COST" --argjson h "$JOB_HOURS" '
    ([$c[0].groups[].type as $t | $p[0].types[$t]] | max + $p[0].ipv4) as $dearest
    | $cost >= $c[0].monthlyLimit - $c[0].maxServers * $dearest * $h')
}

# --- nodes and servers ------------------------------------------------------------------------------------------------
list_nodes() { # to nodes.json, all nodes: [{name, provider, ip, quarantined, control}]
  kc get nodes -o json >"$RUN/nodes.raw" || die "The cluster does not list its nodes"
  jq '[.items[] | {name: .metadata.name, provider: (.spec.providerID // ""),
      ip: ([.status.addresses[]? | select(.type == "InternalIP") | .address][0] // ""),
      quarantined: any(.spec.taints[]?; .key == "infra-skills/quarantine"),
      control: ((.metadata.labels // {}) | has("node-role.kubernetes.io/control-plane"))}]' "$RUN/nodes.raw" >"$RUN/nodes.json"
}
QUARANTINED=0
admit_nodes() {
  local name verdict
  # A node is a server of ours when name, provider id and tunnel address are all the ones that server must have.
  jq -r --slurpfile s "$RUN/servers.json" --slurpfile c "$ETC/config.json" --arg p "ci-$ENV_NAME-" '.[]
    | select((.name | startswith($p)) and .quarantined and (.control | not)) as $n
    | ([$s[0][] | select(.name == $n.name)][0]) as $v
    | ([$c[0].groups[] | select(.name == ($v.group // ""))][0]) as $g
    | [$n.name, (if $v == null then "no server has this name"
        elif $n.provider != "hcloud://\($v.id)" then "its provider id is not that of the server"
        elif $g == null then "its server belongs to no known group"
        elif $n.ip != $g.address then "its address is not that of its group"
        else "ok" end)] | @tsv' "$RUN/nodes.json" >"$RUN/verdicts"
  while IFS=$'\t' read -r name verdict; do
    if [[ "$verdict" == ok ]]; then
      if kc taint node "$name" infra-skills/quarantine:NoExecute- >/dev/null; then log "$name joined"; else err "Cannot lift the quarantine of $name"; fi
    else
      QUARANTINED=$((QUARANTINED + 1))
      err "$name stays in quarantine: $verdict"
    fi
  done <"$RUN/verdicts"
}
NODES_WITHOUT_SERVER=0
delete_nodes() {
  local name id
  jq -r --slurpfile s "$RUN/servers.json" --arg p "ci-$ENV_NAME-" '.[]
    | select((.name | startswith($p)) and (.control | not) and (.provider | test("^hcloud://[0-9]+$")))
    | (.provider | ltrimstr("hcloud://")) as $id | select(any($s[0][]; "\(.id)" == $id) | not) | [.name, $id] | @tsv' \
    "$RUN/nodes.json" >"$RUN/gone"
  while IFS=$'\t' read -r name id; do
    # Not in the list is not enough: only when Hetzner says that this server does not exist.
    api GET "/servers/$id" "$RUN/one.json"
    if [[ "$HTTP" == 404 ]] && kc delete node "$name" --wait=false >/dev/null; then
      log "Node $name deleted: its server is gone"
    else
      NODES_WITHOUT_SERVER=$((NODES_WITHOUT_SERVER + 1))
      err "Node $name has no server in the list, and was not deleted (HTTP $HTTP for the server)"
    fi
  done <"$RUN/gone"
}
SERVERS_WITHOUT_NODE=0
delete_servers() {
  local id name
  SERVERS_WITHOUT_NODE=$(jq --slurpfile n "$RUN/nodes.json" '[.[] | select(.name as $x | any($n[0][]; .name == $x) | not)] | length' "$RUN/servers.json")
  jq -r --slurpfile n "$RUN/nodes.json" --argjson before "$((NOW - ORPHAN_SERVER_SECONDS))" '.[]
    | select(.created < $before) | select(.name as $x | any($n[0][]; .name == $x) | not) | [.id, .name] | @tsv' "$RUN/servers.json" >"$RUN/orphans"
  while IFS=$'\t' read -r id name; do
    api DELETE "/servers/$id" "$RUN/one.json"
    case "$HTTP" in
      200|204|404) log "Server $name deleted: it has had no node for $((ORPHAN_SERVER_SECONDS / 60)) minutes" ;;
      *) err "Server $name has no node and cannot be deleted (HTTP $HTTP). It costs money until it is" ;;
    esac
  done <"$RUN/orphans"
}

# --- keys, token, user data -------------------------------------------------------------------------------------------
rotation_due() { # a group without a key, or an old key that no server uses, or an old token
  jq -e --slurpfile c "$ETC/config.json" --slurpfile s "$RUN/servers.json" --argjson old "$((NOW - KEY_SECONDS))" --arg digest "$DIGEST" '
    .groups as $k | .tokenAt < $old or .digest != $digest or any($c[0].groups[].name; . as $g
      | $k[$g] == null or ($k[$g].at < $old and (any($s[0][]; .group == $g) | not)))' "$VAR/state.json" >/dev/null
}
scale() { kc -n "$NAMESPACE" scale deployment "$DEPLOYMENT" --replicas="$1" >/dev/null; }
stop_autoscaler() {
  local tries=0
  scale 0 || return 1
  until [[ -z "$(kc -n "$NAMESPACE" get pods -l "app=$DEPLOYMENT" -o name)" ]]; do
    tries=$((tries + 1))
    ((tries < ${KEEPER_STOP_TRIES:-60})) || return 1
    sleep "${KEEPER_STOP_SECONDS:-2}"
  done
}
user_data() { untraced _user_data "$@"; } # <group> <address>: to stdout
# shellcheck disable=SC2034  # read by name
_user_data() {
  local names v
  local ENV_NAME="$ENV_NAME" GROUP="$1" ADDRESS="$2" GATE_SERVER GATE_ENDPOINT GATE_PUBLIC_KEY GATE_PARAMS GATE_MTU
  local PRIVATE_KEY JOIN_TOKEN="$TOKEN" K3S_VERSION NAT_IPS AWG_GO_URL AWG_GO_SHA256 AWG_URL AWG_SHA256
  names="ENV_NAME GROUP ADDRESS GATE_SERVER GATE_ENDPOINT GATE_PUBLIC_KEY GATE_PARAMS GATE_MTU PRIVATE_KEY JOIN_TOKEN K3S_VERSION NAT_IPS AWG_GO_URL AWG_GO_SHA256 AWG_URL AWG_SHA256"
  GATE_SERVER=$(cfg .gate.server) && GATE_ENDPOINT=$(cfg .gate.endpoint) && GATE_MTU=$(cfg .gate.mtu) || return 1
  GATE_PUBLIC_KEY=$(awg show "$GATE_IFACE" public-key) || return 1
  # The obfuscation settings are the gate's own, so they cannot differ from them.
  GATE_PARAMS=$(awk '/^\[Peer\]/ { exit } /^(Jc|Jmin|Jmax|S[1-4]|H[1-4]|I[1-5])[ =]/' "$GATE_CONF") || return 1
  PRIVATE_KEY=$(cat "$VAR/keys/$1") || return 1
  K3S_VERSION=$(cfg .k3sVersion) && NAT_IPS=$(cfg '.natIps | join(" ")') || return 1
  AWG_GO_URL=$(cfg .awg.goUrl) && AWG_GO_SHA256=$(cfg .awg.goSha256) && AWG_URL=$(cfg .awg.url) && AWG_SHA256=$(cfg .awg.sha256) || return 1
  echo '#!/bin/bash'
  for v in $names; do printf '%s=%q\n' "$v" "${!v}"; done
  # Comments only cost space: Hetzner takes 32 KiB.
  grep -v '^#' "$LIB/node-init.sh"
}
join_token() { # to TOKEN
  TOKEN=$(k3s token create --ttl "$TOKEN_TTL" --description "CI pool of $ENV_NAME") || { err "No join token"; return 1; }
  [[ "$TOKEN" =~ ^[A-Za-z0-9:.]+$ ]] || { err "k3s gave no usable join token"; return 1; }
}
rotate() {
  local group address size
  log "Renewing the keys and the join token"
  stop_autoscaler || { err "The autoscaler does not stop; keys not renewed"; return 1; }
  # It may have rented a server since the first look. With it stopped, this list stays true.
  list_servers
  untraced join_token || return 1
  cp "$VAR/state.json" "$RUN/state.json"
  echo '{}' >"$RUN/nodeconfigs.json"
  jq -r '.groups[] | [.name, .address] | @tsv' "$ETC/config.json" >"$RUN/groups"
  while IFS=$'\t' read -r group address; do
    # The key of a running server stays: a new one on the gate would cut it off.
    if [[ ! -s "$VAR/keys/$group" ]] || ! jq -e --arg g "$group" 'any(.[]; .group == $g)' "$RUN/servers.json" >/dev/null; then
      (umask 077; awg genkey >"$VAR/keys/$group.new") || { err "No new key for $group"; return 1; }
      mv "$VAR/keys/$group.new" "$VAR/keys/$group"
      jq --arg g "$group" --arg k "$(awg pubkey <"$VAR/keys/$group")" --argjson now "$NOW" '.groups[$g] = {publicKey: $k, at: $now}' "$RUN/state.json" >"$RUN/state.new"
      mv "$RUN/state.new" "$RUN/state.json"
    fi
    user_data "$group" "$address" >"$RUN/user-data" || { err "No user data for $group"; return 1; }
    size=$(wc -c <"$RUN/user-data")
    ((size <= 32768)) || { err "The user data of $group is too large: $size bytes"; return 1; }
    jq --arg g "$group" --arg env "$ENV_NAME" --rawfile init "$RUN/user-data" '.[$g] = {cloudInit: $init,
        labels: {"infra-skills/ci-pool": $env}, serverLabels: {"infra-skills/ci-pool": $env},
        taints: [{key: "infra-skills/ci-pool", value: $env, effect: "NoSchedule"}]}' "$RUN/nodeconfigs.json" >"$RUN/nodeconfigs.new"
    mv "$RUN/nodeconfigs.new" "$RUN/nodeconfigs.json"
  done <"$RUN/groups"
  # The keys are on disk now. If the rest fails the digest is empty, and the next run starts over.
  jq '.digest = ""' "$RUN/state.json" | save "$VAR/state.json"
  jq -n --arg ns "$NAMESPACE" --arg name "$DEPLOYMENT-nodes" --arg image "$(cfg .image)" --slurpfile n "$RUN/nodeconfigs.json" '{
      apiVersion: "v1", kind: "Secret", metadata: {name: $name, namespace: $ns}, type: "Opaque",
      stringData: {"cluster.json": ({imagesForArch: {amd64: $image}, nodeConfigs: $n[0]} | tojson)}}' |
    kc apply --server-side --force-conflicts --field-manager=infra-ci-keeper -f - >/dev/null 2>&1 || {
    err "Cannot write the autoscaler's node settings, Secret $NAMESPACE/$DEPLOYMENT-nodes (kubectl's error is not shown, it can hold the nodes' keys)"; return 1; }
  jq --arg d "$DIGEST" --argjson now "$NOW" '.digest = $d | .tokenAt = $now' "$RUN/state.json" | save "$VAR/state.json"
}

# --- gate and autoscaler ----------------------------------------------------------------------------------------------
sync_gate() {
  local address want have
  awg show "$GATE_IFACE" allowed-ips >"$RUN/peers" || { err "The gate does not run"; return; }
  jq -r --slurpfile k "$VAR/state.json" '.groups[] | [.address, ($k[0].groups[.name].publicKey // "")] | @tsv' "$ETC/config.json" >"$RUN/want"
  while IFS=$'\t' read -r address want; do
    [[ -n "$want" ]] || continue
    have=$(awk -v a="$address/32" '$2 == a && NF == 2 { print $1 }' "$RUN/peers")
    [[ "$have" != "$want" ]] || continue
    # Only the peer that holds this one address goes: a line of the peers file or yesterday's key.
    if [[ -n "$have" ]]; then awg set "$GATE_IFACE" peer "$have" remove || { err "Cannot remove the old key of $address"; continue; }; fi
    awg set "$GATE_IFACE" peer "$want" allowed-ips "$address/32" || err "Cannot set the key of $address"
  done <"$RUN/want"
}
set_autoscaler() {
  local others max have
  # The autoscaler counts every node of the cluster. 0 would mean no limit; there is always the node this runs on.
  others=$(jq --arg p "ci-$ENV_NAME-" '[.[] | select(.name | startswith($p) | not)] | length' "$RUN/nodes.json")
  ((others > 0)) || { err "No permanent node in the list; autoscaler left alone"; return; }
  max="$others"
  $BUDGET_STOP || max=$((others + $(cfg .maxServers)))
  have=$(kc -n "$NAMESPACE" get deployment "$DEPLOYMENT" -o json | jq -r '"\(.spec.replicas) \([.spec.template.spec.containers[0].env[]? | select(.name == "MAX_NODES_TOTAL") | .value][0])"') || { err "No autoscaler deployment"; return; }
  if [[ "${have#* }" != "$max" ]]; then
    kc -n "$NAMESPACE" set env deployment "$DEPLOYMENT" "MAX_NODES_TOTAL=$max" >/dev/null || { err "Cannot set the autoscaler's limit"; scale 0; return; }
  fi
  if [[ "${have%% *}" != "$1" ]]; then scale "$1" || err "Cannot scale the autoscaler to $1"; fi
}

# --- metrics ----------------------------------------------------------------------------------------------------------
metrics() {
  local f="$METRICS_DIR/ci-pool.prom"
  mkdir -p "$METRICS_DIR"
  {
    metric() { printf '# TYPE infra_ci_pool_%s gauge\ninfra_ci_pool_%s{env="%s"} %s\n' "$1" "$1" "$ENV_NAME" "$2"; }
    metric servers "$(jq length "$RUN/servers.json")"
    metric servers_without_node "$SERVERS_WITHOUT_NODE"
    metric nodes_without_server "$NODES_WITHOUT_SERVER"
    metric nodes_quarantined "$QUARANTINED"
    metric oldest_server_seconds "$(jq --argjson now "$NOW" '[$now - .[].created] | max // 0' "$RUN/servers.json")"
    metric join_token_age_seconds "$(jq --argjson now "$NOW" '$now - .tokenAt' "$VAR/state.json")"
    metric month_cost_euros "$COST"
    metric month_limit_euros "$(cfg .monthlyLimit)"
    metric budget_stop "$($BUDGET_STOP && echo 1 || echo 0)"
    metric paused "$([[ -e "$ETC/paused" ]] && echo 1 || echo 0)"
    metric problems "$PROBLEMS"
    metric last_run_seconds "$NOW"
  } >"$f.new"
  chmod 0644 "$f.new"
  mv "$f.new" "$f"
}

# --- commands ---------------------------------------------------------------------------------------------------------
[[ -r "$ETC/config.json" ]] || die "No $ETC/config.json (ci-autoscaler.sh writes it)"
ENV_NAME=$(cfg .env); NAMESPACE=$(cfg .namespace); DEPLOYMENT=$(cfg .deployment)
GATE_IFACE=$(cfg .gate.iface); GATE_CONF=$(cfg .gate.conf)
[[ "$ENV_NAME" =~ ^[a-z0-9-]+$ ]] || die "Not an environment name: $ENV_NAME"

do_run() {
  local wanted=1
  mkdir -p "$VAR/keys"
  chmod 0700 "$VAR" "$VAR/keys"
  # One run at a time; a run that takes longer than a minute is not a problem.
  exec 9>"$VAR/lock"
  if command -v flock >/dev/null 2>&1; then flock -n 9 || { log "Another run is at work"; exit 0; }; fi
  RUN=$(umask 077; mktemp -d "$VAR/run.XXXXXX")
  trap 'rm -rf "$RUN"' EXIT
  [[ -f "$VAR/state.json" ]] || echo '{"groups": {}, "tokenAt": 0, "digest": ""}' | save "$VAR/state.json"
  # New settings, a new gate key or a new first-start script reach the servers at once, not a day later.
  DIGEST=$({ cat "$ETC/config.json" "$LIB/node-init.sh"; awg show "$GATE_IFACE" public-key; } | sha256sum | cut -d' ' -f1)
  [[ ! -e "$ETC/paused" ]] || wanted=0
  prices
  list_servers
  ledger
  list_nodes
  admit_nodes
  delete_nodes
  delete_servers
  if rotation_due && ! rotate; then wanted=0; fi
  sync_gate
  set_autoscaler "$wanted"
  metrics
  ((PROBLEMS == 0)) || exit 1
}
do_status() {
  local f="$METRICS_DIR/ci-pool.prom"
  if [[ -f "$f" ]]; then sed -n 's/^infra_ci_pool_\([a-z_]*\){[^}]*} /\1 /p' "$f"; else echo "The keeper has not finished a run yet"; fi
}
case "${1:-}" in
  run) do_run ;;
  status) do_status ;;
  *) die "Usage: $0 run|status" ;;
esac
