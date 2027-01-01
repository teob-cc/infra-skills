#!/usr/bin/env bash
set -euo pipefail
# ============================================================================
# scope — entity scopes: worker groups with their own Kafka and Scylla (INFRA-269)
# ============================================================================
# A scope is a named group of K3s worker nodes joined to an existing cluster: Hetzner Cloud VMs
# in one location (spread placement group, a private network of their own), labelled
# infra-skills/scope=<scope> (and node-restriction.kubernetes.io/scope=<scope>, which no kubelet
# can set) and tainted infra-skills/scope=<scope>:NoSchedule, so that only the scope's own
# workloads run there: a 3-broker Kafka (Strimzi), a 3-member Scylla, and the apps that join the
# scope (deployed separately, through Argo CD). docs/SCOPES.md has the design and the owner steps.
#
# Config: envs/<env>/scopes/<scope>/scope.properties (provision::load_scope). Nodes are named
# <scope>-1 .. <scope>-<NODES>; the scope's namespace is scope-<scope> (SCOPE_NAMESPACE).
#
# This script orders the work; the parts are other scripts:
#   nodes    tools/provision-hetzner-cloud.sh <env> --scope-worker <scope>-<n>   (create + join)
#            tools/provision-hetzner-cloud.sh <env> --scope-destroy <scope> --confirm <scope>
#   Kafka    tools/k3s/kafka.sh <env> --skip-console   (scope mode: NAMESPACE_KAFKA, KAFKA_SCOPE, ...)
#   Scylla   tools/k3s/scylla.sh <env> --skip-web      (scope mode: NAMESPACE_SCYLLA, SCYLLA_SCOPE, ...)
# One Strimzi operator (STRIMZI_OPERATOR_NAMESPACE, default strimzi-operator) serves every scope of
# the env: its watch list is every configured scope whose namespace exists in the cluster.
#
# Usage:
#   tools/k3s/scope.sh <env-name> <scope> <command> [options]
#
# Commands:
#   up [--nodes-only|--data-only] [--yes]
#                      preflight (context, scope file, token); create the nodes that are not Ready yet, one after the other; wait
#                      until all are Ready, labelled and tainted, with no quarantine taint; then the
#                      namespace, Kafka, Scylla and the namespace's NetworkPolicies; print a summary
#   status             nodes, pods on scope nodes that are not the scope's (exit 1 if any), Kafka,
#                      Scylla; read-only
#   measure [--duration 20s] [--count 50]
#                      ping and iperf3 between every pair of scope nodes, pod to pod (flannel over
#                      Tailscale) and node to node (hostNetwork, the private network), and the RTT to
#                      the control plane; writes envs/<env>/scopes/<scope>/measure-<UTC>.md and prints
#                      the latency gate. The pods are deleted when the run ends, however it ends
#   down [--with-apps] [--yes]
#                      tear down in reverse: the app namespaces of the scope (only with --with-apps,
#                      else it stops and lists them), Kafka/Scylla CRs, the namespace, the Strimzi
#                      watch list, then the nodes and the scope's Hetzner resources. Idempotent:
#                      what is missing only warns; exits 0 when nothing of the scope remains
#
# Options:
#   --dry-run          print what would run, run nothing that changes anything (reads still run;
#                      provision-hetzner-cloud.sh runs with --dry-run and prints its API calls)
#   --yes, -y          do not ask (up: the go to create VMs; down: typing the scope name)
#   -h, --help         show this help
#
# Environment (optional):
#   SCOPE_NODE_TIMEOUT       seconds to wait for the nodes (default 900)
#   SCOPE_DELETE_TIMEOUT     seconds to wait for each deletion in down (default 300)
#   SCOPE_POLL_INTERVAL      seconds between node polls (default 10)
#   SCOPE_MEASURE_IMAGE      the measuring image (default nicolaka/netshoot:v0.13: ping + iperf3)
#   STRIMZI_OPERATOR_NAMESPACE   the scopes' Strimzi operator (default strimzi-operator)
#   SCOPE_STRIMZI_RELEASE    its Helm release (default strimzi-cluster-operator), uninstalled by
#                            down when no scope is left
#   SCOPE_PROVISION_CLOUD, SCOPE_KAFKA_SH, SCOPE_SCYLLA_SH   the scripts called (tests stub them)
#
# Objects this script creates carry app.kubernetes.io/managed-by=infra-skills-scope and are applied
# server-side under the field manager of the same name.
# ============================================================================

REPO_ROOT="$(cd "$(dirname "$0")"/../.. && pwd)"
# shellcheck disable=SC1091
source "$REPO_ROOT/tools/provision-common.sh"

usage() { sed -n '/^# Usage:/,/^# Objects this script/p' "$0" | sed 's/^# \{0,1\}//' | sed '$d' >&2; }

log() { echo "[scope] $*" >&2; }
warn() { echo "[scope:warn] $*" >&2; }
err() { echo "[scope:error] $*" >&2; }

for a in "$@"; do case "$a" in -h|--help) usage; exit 0 ;; esac; done
if [[ $# -lt 3 ]]; then usage; exit 1; fi
if provision::load_env "$1"; then
  shift
else
  err "Environment '$1' not found (envs/$1/env.properties missing under $(provision::envs_root))."
  exit 1
fi
SCOPE="$1"; COMMAND="$2"; shift 2

DRY_RUN=false
YES=false
MODE=all
WITH_APPS=false
DURATION=20
PING_COUNT=50
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=true; shift ;;
    --yes|-y) YES=true; shift ;;
    --nodes-only) MODE=nodes; shift ;;
    --data-only) MODE=data; shift ;;
    --with-apps) WITH_APPS=true; shift ;;
    --duration) DURATION="${2:?--duration needs a value, e.g. 20s}"; shift 2 ;;
    --count) PING_COUNT="${2:?--count needs a number}"; shift 2 ;;
    *) err "Unknown option: $1"; usage; exit 1 ;;
  esac
done
case "$COMMAND" in up|status|measure|down) ;; *) err "Unknown command: $COMMAND (up, status, measure, down)"; exit 1 ;; esac
DURATION="${DURATION%s}"
[[ "$DURATION" =~ ^[1-9][0-9]{0,2}$ ]] || { err "--duration: seconds from 1 to 999, e.g. 20s"; exit 1; }
[[ "$PING_COUNT" =~ ^[1-9][0-9]{0,3}$ ]] || { err "--count: a number from 1 to 9999"; exit 1; }

# The platform Kafka's namespace (env.properties); scope-mode runs set NAMESPACE_KAFKA explicitly.
PLATFORM_KAFKA_NS="${NAMESPACE_KAFKA:-kafka}"
provision::load_scope "$ENV_NAME" "$SCOPE" || exit 1
: "${SCOPE_NETWORK_RANGE:=10.90.0.0/16}"
: "${STRIMZI_OPERATOR_NAMESPACE:=strimzi-operator}"
: "${SCOPE_STRIMZI_RELEASE:=strimzi-cluster-operator}"
: "${SCOPE_NODE_TIMEOUT:=900}"
: "${SCOPE_DELETE_TIMEOUT:=300}"
: "${SCOPE_POLL_INTERVAL:=10}"
# netshoot v0.13 (ping, iperf3 3.x, Alpine); pin by digest in SCOPE_MEASURE_IMAGE where policy asks for it
: "${SCOPE_MEASURE_IMAGE:=nicolaka/netshoot:v0.13}"
: "${NAMESPACE_OBSERVABILITY:=observability}"
: "${NAMESPACE_SCYLLA_OPERATOR:=scylla-operator}"
: "${KAFKA_CLUSTER_NAME:=kafka}"
: "${SCYLLA_CLUSTER_NAME:=scylla}"
PROVISION_CLOUD="${SCOPE_PROVISION_CLOUD:-$REPO_ROOT/tools/provision-hetzner-cloud.sh}"
KAFKA_SH="${SCOPE_KAFKA_SH:-$REPO_ROOT/tools/k3s/kafka.sh}"
SCYLLA_SH="${SCOPE_SCYLLA_SH:-$REPO_ROOT/tools/k3s/scylla.sh}"
MANAGER="infra-skills-scope"
QUARANTINE_TAINT="infra-skills/quarantine"
SCOPE_DIR="$(provision::envs_root)/${ENV_NAME}/scopes/${SCOPE}"
NODE_NAMES=()
while read -r n; do NODE_NAMES+=("$n"); done < <(provision::scope_node_names "$SCOPE" "$SCOPE_NODES")
# Sizing passed through to kafka.sh / scylla.sh when the scope file (or env.properties) sets them.
PASSTHROUGH_KAFKA="KAFKA_MEMORY KAFKA_HEAP KAFKA_CPU_REQUEST KAFKA_CPU_LIMIT KAFKA_STORAGE_SIZE KAFKA_VERSION KAFKA_METADATA_VERSION KAFKA_CLUSTER_NAME STRIMZI_VERSION"
PASSTHROUGH_SCYLLA="SCYLLA_MEMORY_REQUEST SCYLLA_MEMORY_LIMIT SCYLLA_CPU_REQUEST SCYLLA_SMP SCYLLA_STORAGE_SIZE SCYLLA_IMAGE_TAG SCYLLA_CLUSTER_NAME"

TMPD=$(mktemp -d "${TMPDIR:-/tmp}/scope.XXXXXX")
CLEANUP_CMDS=()
cleanup() {
  local c
  for c in ${CLEANUP_CMDS[@]+"${CLEANUP_CMDS[@]}"}; do eval "$c" || true; done
  rm -rf "$TMPD"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# --- Helpers -------------------------------------------------------------------
quote() { # shell-quote only the words that need it, so a plan stays readable
  local a out=""
  for a in "$@"; do
    if [[ "$a" =~ ^[A-Za-z0-9_./:=,@+%-]+$ ]]; then out+="$a "; else out+="$(printf '%q' "$a") "; fi
  done
  echo "${out% }"
}
# run <cmd...>: run it, or under --dry-run print it (stdout, so a plan can be captured)
run() {
  if [[ "$DRY_RUN" == true ]]; then echo "[scope] dry-run: $(quote "$@")"; return 0; fi
  "$@"
}
# apply_json <what> <file>: server-side apply of a JSON List, or print it under --dry-run
apply_json() {
  if [[ "$DRY_RUN" == true ]]; then
    echo "[scope] dry-run: kubectl apply --server-side --field-manager=${MANAGER} -f - ($1: $(jq -r '[.items[] | .kind + "/" + .metadata.name] | join(", ")' "$2"))"
    return 0
  fi
  kubectl apply --server-side --force-conflicts --field-manager="$MANAGER" -f "$2" >&2
}
# kread <what> <kubectl args...>: stdout of a read; an API error stops the run
kread() {
  local what=$1; shift
  if ! kubectl "$@" >"$TMPD/kread.out" 2>"$TMPD/kread.err"; then
    err "could not read ${what}: $(tr '\n' ' ' <"$TMPD/kread.err")"
    return 1
  fi
  cat "$TMPD/kread.out"
}
confirm() { # confirm <question> <expected answer>
  local ans=""
  [[ "$YES" == true || "$DRY_RUN" == true ]] && return 0
  if [[ ! -t 0 ]]; then err "no terminal to ask: pass --yes once the go is given"; return 1; fi
  read -r -p "[scope] $1 " ans || ans=""
  [[ "$ans" == "$2" ]] || { err "not confirmed (expected '$2'); nothing changed"; return 1; }
}
is_ipv4() { [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; }
ip2int() { local IFS=.; local a b c d; read -r a b c d <<<"$1"; echo $(( (a << 24) | (b << 16) | (c << 8) | d )); }
cidr_contains() { # cidr_contains <cidr> <ip>
  local len=${1#*/} m
  (( len == 0 )) && return 0
  m=$(( (0xFFFFFFFF << (32 - len)) & 0xFFFFFFFF ))
  (( ($(ip2int "${1%/*}") & m) == ($(ip2int "$2") & m) ))
}

nodes_json() { kread "the nodes" get nodes -o json; }
ns_json() { kread "the namespaces" get ns -o json; }
# node_report <nodes json>: one line per expected node:
#   <name> <present> <ready> <labelled> <tainted> <quarantined> <internal ip>
node_report() {
  jq -r --arg s "$SCOPE" --arg lk "$SCOPE_LABEL_KEY" --arg rk "$SCOPE_RESTRICTED_LABEL_KEY" --arg q "$QUARANTINE_TAINT" \
    --argjson names "$(printf '%s\n' "${NODE_NAMES[@]}" | jq -R . | jq -sc .)" '
    (.items | map({key: .metadata.name, value: .}) | from_entries) as $by
    | $names[] as $n | $by[$n] as $o
    | if $o == null then "\($n) false false false false false -"
      else ($o.metadata.labels // {}) as $l | ($o.spec.taints // []) as $t
        | [$n, "true",
           ([$o.status.conditions[]? | select(.type == "Ready") | .status == "True"] | any | tostring),
           (($l[$lk] // "") == $s and ($l[$rk] // "") == $s | tostring),
           ($t | any(.key == $lk and .value == $s and .effect == "NoSchedule") | tostring),
           ($t | any(.key == $q) | tostring),
           ([$o.status.addresses[]? | select(.type == "InternalIP") | .address][0] // "-")] | join(" ")
      end' <<<"$1"
}
# scope_nodes_present <nodes json>: names of the nodes that carry the scope label or a scope node name
scope_nodes_present() {
  jq -r --arg s "$SCOPE" --arg lk "$SCOPE_LABEL_KEY" '.items[] | .metadata.name as $n
    | select(((.metadata.labels // {})[$lk] // "") == $s or ($n | test("^" + $s + "-[0-9]+$"))) | $n' <<<"$1"
}
# app_namespaces <ns json>: namespaces labelled with the scope, other than the scope's own
app_namespaces() {
  jq -r --arg s "$SCOPE" --arg lk "$SCOPE_LABEL_KEY" --arg own "$SCOPE_NAMESPACE" \
    '.items[] | select(((.metadata.labels // {})[$lk] // "") == $s and .metadata.name != $own) | .metadata.name' <<<"$1"
}
ns_exists() { jq -e --arg n "$2" 'any(.items[]; .metadata.name == $n)' <<<"$1" >/dev/null; }
# scope_namespaces_in_cluster <ns json> [exclude-scope]: the namespaces of the env's configured scopes
# that exist in the cluster (one per line)
scope_namespaces_in_cluster() {
  local f s ns
  for f in "$(provision::envs_root)/${ENV_NAME}/scopes"/*/scope.properties; do
    [[ -f "$f" ]] || continue
    s=$(basename "$(dirname "$f")")
    [[ "$s" == "${2:-}" ]] && continue
    # shellcheck disable=SC1090
    ns=$(unset SCOPE_NAMESPACE; source "$f" >/dev/null 2>&1; echo "${SCOPE_NAMESPACE:-scope-$s}")
    ns_exists "$1" "$ns" && echo "$ns"
  done
  return 0
}
passthrough() { # passthrough <var names>: VAR=value for each one that is set
  local v
  for v in $1; do [[ -n "${!v:-}" ]] && printf '%s\n' "$v=${!v}"; done
  return 0
}
kafka_env() { # kafka_env <watch list>: the env of a scope-mode kafka.sh run for the loaded scope
  printf '%s\n' "NAMESPACE_KAFKA=${SCOPE_NAMESPACE}" "KAFKA_SCOPE=${SCOPE_NAME}" "KAFKA_REPLICAS=${KAFKA_REPLICAS}" \
    "KAFKA_RF=${KAFKA_RF}" "KAFKA_MIN_ISR=${KAFKA_MIN_ISR}" "KAFKA_STORAGE_CLASS=${SCOPE_STORAGE_CLASS}" \
    "STRIMZI_OPERATOR_NAMESPACE=${STRIMZI_OPERATOR_NAMESPACE}" "STRIMZI_WATCH_NAMESPACES=$1"
  passthrough "$PASSTHROUGH_KAFKA"
}
scylla_env() {
  printf '%s\n' "NAMESPACE_SCYLLA=${SCOPE_NAMESPACE}" "SCYLLA_SCOPE=${SCOPE_NAME}" "SCYLLA_MEMBERS=${SCYLLA_MEMBERS}" \
    "SCYLLA_RF=${SCYLLA_RF}" "SCYLLA_STORAGE_CLASS=${SCOPE_STORAGE_CLASS}"
  passthrough "$PASSTHROUGH_SCYLLA"
}
# with_env <env lines> <run|command> <cmd...>: run <cmd> with those variables set (run: not under --dry-run)
with_env() {
  local lines=$1 runner=$2 e=() l; shift 2
  while read -r l; do [[ -n "$l" ]] && e+=("$l"); done <<<"$lines"
  "$runner" env ${e[@]+"${e[@]}"} "$@"
}
oneline() { tr '\n' ' ' <<<"${1:-}" | sed 's/ *$//'; }

# --- Checks shared by the commands -----------------------------------------------
check_config() {
  local ok=true
  if [[ ! "$SCOPE_NODES" =~ ^[1-9][0-9]?$ ]] || (( SCOPE_NODES > 10 )); then
    err "NODES=${SCOPE_NODES}: 1 to 10 (a spread placement group holds at most 10 servers)"; ok=false
  fi
  for v in KAFKA_REPLICAS KAFKA_RF KAFKA_MIN_ISR SCYLLA_MEMBERS SCYLLA_RF; do
    [[ "${!v}" =~ ^[1-9][0-9]*$ ]] || { err "$v=${!v}: not a positive number"; ok=false; }
  done
  if [[ "$ok" == true ]]; then
    (( KAFKA_REPLICAS <= SCOPE_NODES )) || { err "KAFKA_REPLICAS=${KAFKA_REPLICAS} > NODES=${SCOPE_NODES}: two brokers would share a node"; ok=false; }
    (( SCYLLA_MEMBERS <= SCOPE_NODES )) || { err "SCYLLA_MEMBERS=${SCYLLA_MEMBERS} > NODES=${SCOPE_NODES}"; ok=false; }
    (( KAFKA_RF <= KAFKA_REPLICAS && KAFKA_MIN_ISR < KAFKA_RF )) \
      || { err "Kafka: need MIN_ISR < RF <= REPLICAS (now ${KAFKA_MIN_ISR} / ${KAFKA_RF} / ${KAFKA_REPLICAS})"; ok=false; }
    (( SCYLLA_RF <= SCYLLA_MEMBERS )) || { err "SCYLLA_RF=${SCYLLA_RF} > SCYLLA_MEMBERS=${SCYLLA_MEMBERS}"; ok=false; }
  fi
  [[ "$SCOPE_NETWORK_RANGE" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$ ]] \
    || { err "SCOPE_NETWORK_RANGE=${SCOPE_NETWORK_RANGE}: not an IPv4 CIDR"; ok=false; }
  [[ "$ok" == true ]]
}

# The Hetzner Cloud token of the ops project: names only, never the value.
check_token() {
  local root f sops
  root="$(provision::envs_root)"
  if [[ -n "${HCLOUD_TOKEN_FILE:-}" ]]; then
    if [[ "$HCLOUD_TOKEN_FILE" == /* ]]; then f="$HCLOUD_TOKEN_FILE"; else f="$root/$HCLOUD_TOKEN_FILE"; fi
  else
    f="$root/shared/secrets.plain/hetzner-cloud-token.txt"
  fi
  sops="${f/\/secrets.plain\//\/secrets.sops\/}"
  if [[ -s "$f" ]] || [[ "$sops" != "$f" && -s "$sops" ]]; then
    log "Hetzner Cloud token: $(basename "$f") present"
    return 0
  fi
  err "Hetzner Cloud token not found: $f (nor its sops copy). docs/SCOPES.md, \"Owner actions\""
  return 1
}

preflight() {
  check_config || exit 1
  if [[ "$DRY_RUN" == true ]]; then
    provision::validate_kubectl_context || warn "dry-run: kubectl context does not match ${ENV_NAME}; reads may show another cluster"
  else
    provision::validate_kubectl_context || exit 1
  fi
}

# --- up ---------------------------------------------------------------------------
nodes_all_ok() { # nodes_all_ok <nodes json>: every expected node Ready, labelled, tainted, not quarantined
  ! node_report "$1" | awk '$2 != "true" || $3 != "true" || $4 != "true" || $5 != "true" || $6 != "false" { bad = 1 } END { exit !bad }'
}
print_nodes() {
  printf '  %-16s %-8s %-6s %-9s %-8s %-11s %s\n' NODE PRESENT READY LABELLED TAINTED QUARANTINE INTERNAL-IP >&2
  node_report "$1" | while read -r n p r l t q ip; do
    printf '  %-16s %-8s %-6s %-9s %-8s %-11s %s\n' "$n" "$p" "$r" "$l" "$t" "$q" "$ip" >&2
  done
}
wait_nodes() {
  local deadline nodes
  deadline=$(( $(date +%s) + SCOPE_NODE_TIMEOUT ))
  while :; do
    nodes=$(nodes_json) || nodes='{"items":[]}'
    if nodes_all_ok "$nodes"; then log "all ${SCOPE_NODES} nodes Ready, labelled and tainted"; print_nodes "$nodes"; return 0; fi
    if (( $(date +%s) >= deadline )); then
      err "nodes not ready after ${SCOPE_NODE_TIMEOUT}s:"; print_nodes "$nodes"; return 1
    fi
    sleep "$SCOPE_POLL_INTERVAL"
  done
}

up_nodes() {
  local nodes n present ready labelled rest dry=()
  [[ "$DRY_RUN" == true ]] && dry=(--dry-run)
  nodes=$(nodes_json) || exit 1
  for n in "${NODE_NAMES[@]}"; do
    read -r _ present ready labelled rest <<<"$(node_report "$nodes" | awk -v n="$n" '$1 == n')"
    if [[ "$present" == true && "$ready" == true && "$labelled" == true ]]; then
      log "${n}: already Ready with the scope label; skipped"
      continue
    fi
    log "${n}: creating and joining (provision-hetzner-cloud.sh --scope-worker ${n})"
    if ! "$PROVISION_CLOUD" "$ENV_NAME" --scope-worker "$n" ${dry[@]+"${dry[@]}"}; then
      err "${n}: provision-hetzner-cloud.sh failed; re-run 'up' to resume (Ready nodes are skipped)"
      exit 1
    fi
  done
  if [[ "$DRY_RUN" == true ]]; then
    echo "[scope] dry-run: wait up to ${SCOPE_NODE_TIMEOUT}s for ${NODE_NAMES[*]}: Ready, ${SCOPE_LABELS}, taint ${SCOPE_TAINT}, no ${QUARANTINE_TAINT}"
    return 0
  fi
  wait_nodes || exit 1
}

render_namespace() {
  jq -nc --arg ns "$SCOPE_NAMESPACE" --arg s "$SCOPE" --arg lk "$SCOPE_LABEL_KEY" --arg mgr "$MANAGER" '
    {apiVersion: "v1", kind: "Namespace",
     metadata: {name: $ns, labels: {($lk): $s, "app.kubernetes.io/managed-by": $mgr}}}'
}

# NetworkPolicies of the scope namespace, after the platform pattern of tools/k3s/network-policies.sh
# (default-deny ingress, then explicit allows; the Prometheus peer is the same). Own names and an
# own managed-by label: network-policies.sh prunes the policies it manages, never these.
render_network_policies() {
  local prometheus
  prometheus=$(jq -nc --arg ns "$NAMESPACE_OBSERVABILITY" \
    '{namespaceSelector: {matchLabels: {"kubernetes.io/metadata.name": $ns}}, podSelector: {matchLabels: {"app.kubernetes.io/name": "prometheus"}}}')
  # policy <name> <purpose> <spec>
  policy() {
    jq -nc --arg ns "$SCOPE_NAMESPACE" --arg name "$1" --arg why "$2" --arg mgr "$MANAGER" --arg s "$SCOPE" --argjson spec "$3" '{
      apiVersion: "networking.k8s.io/v1", kind: "NetworkPolicy",
      metadata: {name: $name, namespace: $ns,
                 labels: {"app.kubernetes.io/managed-by": $mgr, "app.kubernetes.io/part-of": "scope-\($s)"},
                 annotations: {"infra-skills/purpose": $why}},
      spec: $spec}'
  }
  from() { jq -nc --argjson f "$1" '{podSelector: {}, policyTypes: ["Ingress"], ingress: [{from: $f}]}'; }
  policy scope-default-deny-ingress "deny all ingress that no other policy allows" '{"podSelector": {}, "policyTypes": ["Ingress"]}'
  policy scope-allow-same-namespace "brokers, controllers, Scylla members and the entity operator talk to each other" \
    "$(from '[{"podSelector": {}}]')"
  policy scope-allow-from-scope-apps "the scope's app namespaces (labelled ${SCOPE_LABEL_KEY}=${SCOPE}) -> Kafka and Scylla" \
    "$(from "$(jq -nc --arg lk "$SCOPE_LABEL_KEY" --arg s "$SCOPE" '[{namespaceSelector: {matchLabels: {($lk): $s}}}]')")"
  policy scope-allow-from-prometheus "Prometheus scrapes metrics" "$(from "[$prometheus]")"
  # The operators manage the pods over the network: Strimzi (Kafka admin API, replication-port
  # control plane, KRaft), the Scylla operator (the members' API through their sidecar).
  policy scope-allow-from-operators "the Strimzi operator and the Scylla operator reach the pods they manage" \
    "$(from "$(jq -nc --arg a "$STRIMZI_OPERATOR_NAMESPACE" --arg b "$NAMESPACE_SCYLLA_OPERATOR" \
      '[{namespaceSelector: {matchLabels: {"kubernetes.io/metadata.name": $a}}}, {namespaceSelector: {matchLabels: {"kubernetes.io/metadata.name": $b}}}]')")"
}

up_data() {
  local nodes nss watch
  if [[ "$MODE" == data && "$DRY_RUN" != true ]]; then
    nodes=$(nodes_json) || exit 1
    nodes_all_ok "$nodes" || { err "not every scope node is Ready, labelled and tainted; run: tools/k3s/scope.sh ${ENV_NAME} ${SCOPE} up --nodes-only"; print_nodes "$nodes"; exit 1; }
  fi
  render_namespace | jq -s '{apiVersion: "v1", kind: "List", items: .}' >"$TMPD/ns.json"
  apply_json "namespace" "$TMPD/ns.json"
  nss=$(ns_json) || exit 1
  watch=$({ scope_namespaces_in_cluster "$nss"; echo "$SCOPE_NAMESPACE"; } | sort -u | paste -sd, -)
  log "Kafka in ${SCOPE_NAMESPACE}: ${KAFKA_REPLICAS} brokers, RF ${KAFKA_RF}, min ISR ${KAFKA_MIN_ISR}; Strimzi watches ${watch}"
  with_env "$(kafka_env "$watch")" run "$KAFKA_SH" "$ENV_NAME" --skip-console || { err "kafka.sh failed"; exit 1; }
  log "Scylla in ${SCOPE_NAMESPACE}: ${SCYLLA_MEMBERS} members, RF ${SCYLLA_RF}"
  with_env "$(scylla_env)" run "$SCYLLA_SH" "$ENV_NAME" --skip-web || { err "scylla.sh failed"; exit 1; }
  render_network_policies | jq -s '{apiVersion: "v1", kind: "List", items: .}' >"$TMPD/netpol.json"
  apply_json "network policies" "$TMPD/netpol.json"
}

summary() {
  cat >&2 <<EOF

[scope] ${SCOPE} on ${ENV_NAME}: ${SCOPE_NODES} nodes (${NODE_NAMES[*]}), namespace ${SCOPE_NAMESPACE}
  Kafka bootstrap   ${KAFKA_CLUSTER_NAME}-kafka-bootstrap.${SCOPE_NAMESPACE}.svc.cluster.local:9093 (SASL SCRAM-SHA-512)
  Scylla contact    ${SCYLLA_CLUSTER_NAME}-client.${SCOPE_NAMESPACE}.svc.cluster.local:9042
  Credentials       NAMESPACE_KAFKA=${SCOPE_NAMESPACE} KAFKA_SCOPE=${SCOPE} KAFKA_TXN_PREFIX=<prefix> tools/k3s/kafka.sh ${ENV_NAME} --provision-credentials <app>
                    NAMESPACE_SCYLLA=${SCOPE_NAMESPACE} SCYLLA_SCOPE=${SCOPE} SCYLLA_RF=${SCYLLA_RF} tools/k3s/scylla.sh ${ENV_NAME} --provision-credentials <app>
  An app namespace joins the scope:
    kubectl label namespace <app-ns> ${SCOPE_LABEL_KEY}=${SCOPE}
    and its pods carry
      nodeSelector: {${SCOPE_RESTRICTED_LABEL_KEY}: ${SCOPE}}
      tolerations:  [{key: ${SCOPE_LABEL_KEY}, operator: Equal, value: ${SCOPE}, effect: NoSchedule}]
  Next: tools/k3s/scope.sh ${ENV_NAME} ${SCOPE} status; tools/k3s/scope.sh ${ENV_NAME} ${SCOPE} measure; tools/doctor.sh ${ENV_NAME}
EOF
}

# The scopes' Strimzi operator is one Helm release in STRIMZI_OPERATOR_NAMESPACE. Strimzi's chart
# creates cluster-scoped roles, so a second release elsewhere (kafka.sh's default Kafka keeps its
# operator in its own namespace, e.g. `kafka` on test) collides with it: stop before anything is made.
check_strimzi_releases() {
  local releases others
  releases=$(helm list -A -o json) || {
    err "could not read the Helm releases (Helm's error is above), so this cannot tell whether a Strimzi operator"
    err "  already runs outside ${STRIMZI_OPERATOR_NAMESPACE}; nothing was installed, re-run when the cluster answers"
    return 1
  }
  others=$(jq -r --arg ns "$STRIMZI_OPERATOR_NAMESPACE" \
    '[.[]? | select((.chart // "") | startswith("strimzi-kafka-operator")) | select(.namespace != $ns) | "\(.namespace)/\(.name)"] | join(", ")' \
    <<<"$releases" 2>/dev/null || true)
  if [[ -n "$others" ]]; then
    err "a Strimzi operator release already runs outside ${STRIMZI_OPERATOR_NAMESPACE}: ${others}"
    err "  its cluster-scoped roles would collide with the scopes' operator; scopes need an env without"
    err "  kafka.sh's default Kafka, or STRIMZI_OPERATOR_NAMESPACE set to that release's namespace (docs/SCOPES.md)"
    return 1
  fi
}

cmd_up() {
  preflight
  if [[ "$MODE" != nodes ]]; then
    if [[ "$DRY_RUN" == true ]]; then
      check_strimzi_releases || warn "dry-run: the data layer would stop here"
    else
      check_strimzi_releases || exit 1
    fi
  fi
  if [[ "$MODE" != data ]]; then
    check_token || exit 1
    [[ -n "${HCLOUD_SERVER_TYPE:-}" ]] || { err "HCLOUD_SERVER_TYPE is not set in ${SCOPE_DIR}/scope.properties"; exit 1; }
    log "env ${ENV_NAME}, scope ${SCOPE}: ${SCOPE_NODES} x ${HCLOUD_SERVER_TYPE} in ${HCLOUD_LOCATION} (${NODE_NAMES[*]}), hourly billing"
    confirm "Create the Hetzner Cloud servers ${NODE_NAMES[*]} and join them to ${ENV_NAME}? [y/N]" y || exit 1
    up_nodes
  fi
  [[ "$MODE" == nodes ]] && { log "nodes done (--nodes-only)"; return 0; }
  up_data
  summary
}

# --- status ------------------------------------------------------------------------
# foreign_pods <pods json> <ns json> <node names...>: pods on those nodes that are neither in a
# namespace of the scope nor owned by a DaemonSet, as "<ns>/<pod> on <node>"
foreign_pods() {
  local pods=$1 nss=$2; shift 2
  jq -r --arg s "$SCOPE" --arg lk "$SCOPE_LABEL_KEY" --argjson ns "$nss" \
    --argjson nodes "$(printf '%s\n' "$@" | sed '/^$/d' | jq -R . | jq -sc .)" '
    ([$ns.items[] | select(((.metadata.labels // {})[$lk] // "") == $s) | .metadata.name]) as $own
    | .items[] | select(.spec.nodeName as $n | $nodes | index($n))
    | select(.metadata.namespace as $p | $own | index($p) | not)
    | select(any(.metadata.ownerReferences[]?; .kind == "DaemonSet") | not)
    | select(.status.phase != "Succeeded" and .status.phase != "Failed")
    | "\(.metadata.namespace)/\(.metadata.name) on \(.spec.nodeName)"' <<<"$pods"
}

cmd_status() {
  local nodes nss pods present foreign kafka out un l
  provision::validate_kubectl_context || exit 1
  nodes=$(nodes_json) || exit 1
  nss=$(ns_json) || exit 1
  echo "== scope ${SCOPE} on ${ENV_NAME}: nodes (${SCOPE_LABELS}; taint ${SCOPE_TAINT})" >&2
  print_nodes "$nodes"
  present=$(scope_nodes_present "$nodes")
  if [[ -z "$present" ]]; then log "no scope nodes in the cluster: the scope is down"; return 0; fi
  pods=$(kread "the pods" get pods -A -o json) || exit 1
  # shellcheck disable=SC2086  # node names
  foreign=$(foreign_pods "$pods" "$nss" $present)
  echo "== pods on scope nodes that are not the scope's (expected: none)" >&2
  if [[ -n "$foreign" ]]; then
    while read -r l; do echo "  FOREIGN $l" >&2; done <<<"$foreign"
  else
    echo "  none" >&2
  fi
  echo "== Kafka (${SCOPE_NAMESPACE}/${KAFKA_CLUSTER_NAME})" >&2
  if ns_exists "$nss" "$SCOPE_NAMESPACE" && kafka=$(kubectl -n "$SCOPE_NAMESPACE" get kafkas.kafka.strimzi.io "$KAFKA_CLUSTER_NAME" -o json 2>/dev/null); then
    jq -r '"  Ready: \([.status.conditions[]? | select(.type == "Ready") | .status][0] // "unknown")",
      "  config: " + ((.spec.kafka.config // {}) | with_entries(select(.key | test("replication.factor|min.isr|insync"))) | to_entries | map("\(.key)=\(.value)") | join(" "))' <<<"$kafka" >&2
    kubectl -n "$SCOPE_NAMESPACE" get pods -l "strimzi.io/cluster=${KAFKA_CLUSTER_NAME},strimzi.io/kind=Kafka" -o json 2>/dev/null \
      | jq -r '"  broker pods ready: \([.items[] | select(all(.status.containerStatuses[]?; .ready))] | length)/\(.items | length)"' >&2 || true
    with_env "$(kafka_env "")" command "$KAFKA_SH" "$ENV_NAME" --watch health >&2 || warn "kafka.sh --watch health failed"
  else
    echo "  no Kafka ${KAFKA_CLUSTER_NAME} in ${SCOPE_NAMESPACE}" >&2
  fi
  echo "== Scylla (${SCOPE_NAMESPACE}/${SCYLLA_CLUSTER_NAME})" >&2
  if ns_exists "$nss" "$SCOPE_NAMESPACE" && kubectl -n "$SCOPE_NAMESPACE" get scyllaclusters.scylla.scylladb.com "$SCYLLA_CLUSTER_NAME" >/dev/null 2>&1; then
    out=$(with_env "$(scylla_env)" command "$SCYLLA_SH" "$ENV_NAME" --watch status 2>&1) || warn "scylla.sh --watch status failed"
    echo "  ${out//$'\n'/$'\n'  }" >&2
    un=$(grep -c '^UN ' <<<"$out" || true)
    echo "  members UN: ${un}/${SCYLLA_MEMBERS}" >&2
  else
    echo "  no ScyllaCluster ${SCYLLA_CLUSTER_NAME} in ${SCOPE_NAMESPACE}" >&2
  fi
  [[ -z "$foreign" ]]
}

# --- measure ------------------------------------------------------------------------
# ping_stats: ping output on stdin -> "<min> <avg> <p99> <max> <loss%>" in ms (p99: nearest rank)
ping_stats() {
  awk '
    /time[=<][0-9.]+/ { match($0, /time[=<][0-9.]+/); t[++n] = substr($0, RSTART + 5, RLENGTH - 5) + 0 }
    /packet loss/ { for (i = 1; i <= NF; i++) if ($i ~ /%$/) { loss = $i; sub(/%/, "", loss) } }
    END {
      if (n == 0) { printf "- - - - %s\n", (loss == "" ? 100 : loss); exit }
      for (i = 1; i <= n; i++) for (j = i + 1; j <= n; j++) if (t[j] < t[i]) { x = t[i]; t[i] = t[j]; t[j] = x }
      for (i = 1; i <= n; i++) s += t[i]
      k = int(0.99 * n); if (k < 0.99 * n) k++; if (k < 1) k = 1
      printf "%.3f %.3f %.3f %.3f %s\n", t[1], s / n, t[k], t[n], (loss == "" ? 0 : loss)
    }'
}
# iperf_mbps: iperf3 -J output on stdin -> received Mbit/s, or "-"
iperf_mbps() { jq -r '(.end.sum_received.bits_per_second // .end.sum.bits_per_second // empty) / 1e6 | . * 10 | round / 10' 2>/dev/null | grep . || echo "-"; }
# gate <pod p99 ms> <private p99 ms or ->: the latency gate verdict (one line)
gate() {
  awk -v p="$1" -v q="$2" 'BEGIN {
    if (p == "-" || p == "") { print "GATE: unknown (no pod-to-pod RTT measured)"; exit }
    over1 = (p + 0 > 1.0); over2 = (q != "-" && q != "" && p + 0 > 2 * (q + 0))
    if (over1 || over2)
      printf "GATE: consider hostNetwork on the private network (follow-up) -- pod RTT p99 %s ms%s%s\n", p,
        (over1 ? " > 1 ms" : ""), (over2 ? sprintf(" > 2x private-network p99 %s ms", q) : "")
    else
      printf "GATE: pass -- pod RTT p99 %s ms <= 1 ms%s\n", p, (q != "-" && q != "" ? sprintf(" and <= 2x private-network p99 %s ms", q) : "")
  }'
}
max_of() { awk 'BEGIN { m = "-" } $1 != "-" && (m == "-" || $1 + 0 > m + 0) { m = $1 } END { print m }'; }

# private_ip <node name> <nodes json>: the node's address in SCOPE_NETWORK_RANGE, from its addresses
# or annotations, else SCOPE_PRIVATE_IP (or PRIVATE_IP) of the node's generated env.properties
# (envs/<env>/<node>/, written by provision-hetzner-cloud.sh --scope-worker; scopes/<scope>/<node>/ too)
private_ip() {
  local ip f
  for ip in $(jq -r --arg n "$1" '.items[] | select(.metadata.name == $n)
      | ([.status.addresses[]?.address] + [(.metadata.annotations // {}) | to_entries[] | .value | strings | split(",")[]]) | .[]' <<<"$2" \
      | tr -d ' "' | grep -E '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || true); do
    cidr_contains "$SCOPE_NETWORK_RANGE" "$ip" && { echo "$ip"; return 0; }
  done
  for f in "$SCOPE_DIR/$1/env.properties" "$(provision::envs_root)/${ENV_NAME}/$1/env.properties"; do
    [[ -f "$f" ]] || continue
    # shellcheck disable=SC1090
    ip=$(unset SCOPE_PRIVATE_IP PRIVATE_IP; source "$f" >/dev/null 2>&1; echo "${SCOPE_PRIVATE_IP:-${PRIVATE_IP:-}}")
    ip="${ip%%/*}"
    if [[ -n "$ip" ]] && is_ipv4 "$ip" && cidr_contains "$SCOPE_NETWORK_RANGE" "$ip"; then echo "$ip"; return 0; fi
  done
  return 0
}

measure_pod() { # measure_pod <name> <node> <hostNetwork true|false> <bind ip or "">
  jq -nc --arg name "$1" --arg node "$2" --argjson host "$3" --arg bind "$4" --arg ns "$SCOPE_NAMESPACE" \
    --arg img "$SCOPE_MEASURE_IMAGE" --arg s "$SCOPE" --arg lk "$SCOPE_LABEL_KEY" --arg rk "$SCOPE_RESTRICTED_LABEL_KEY" \
    --arg run "$RUN_ID" --arg mgr "$MANAGER" '
    {apiVersion: "v1", kind: "Pod",
     metadata: {name: $name, namespace: $ns, labels: {"infra-skills/scope-measure": $run, "app.kubernetes.io/managed-by": $mgr}},
     spec: {nodeName: $node, hostNetwork: $host, restartPolicy: "Never", terminationGracePeriodSeconds: 0,
            activeDeadlineSeconds: 1800, automountServiceAccountToken: false,
            nodeSelector: {($rk): $s},
            tolerations: [{key: $lk, operator: "Equal", value: $s, effect: "NoSchedule"}],
            containers: [{name: "net", image: $img,
                          command: (["iperf3", "-s"] + (if $bind != "" then ["-B", $bind] else [] end)),
                          resources: {requests: {cpu: "100m", memory: "64Mi"}, limits: {memory: "256Mi"}}}]}}'
}

cmd_measure() {
  local nodes nss ready=() n i j ip cp_name cp_ip pods ts report
  provision::validate_kubectl_context || exit 1
  nodes=$(nodes_json) || exit 1
  while read -r n _ r _ _ _ _; do [[ "$r" == true ]] && ready+=("$n"); done < <(node_report "$nodes")
  (( ${#ready[@]} >= 2 )) || { err "measure needs at least 2 Ready scope nodes (found ${#ready[@]})"; exit 1; }
  read -r cp_name cp_ip < <(jq -r '[.items[] | select((.metadata.labels // {}) | has("node-role.kubernetes.io/control-plane"))][0]
    | "\(.metadata.name // "-") \([.status.addresses[]? | select(.type == "InternalIP") | .address][0] // "-")"' <<<"$nodes")
  RUN_ID="m$(date -u +%Y%m%d%H%M%S)"
  local priv=() pod_names=() host_names=()
  for i in "${!ready[@]}"; do
    ip=$(private_ip "${ready[$i]}" "$nodes")
    priv+=("${ip:--}")
    pod_names+=("scope-measure-$((i + 1))")
    host_names+=("$([[ -n "$ip" ]] && echo "scope-measure-host-$((i + 1))" || echo -)")
  done
  { render_namespace
    for i in "${!ready[@]}"; do
      measure_pod "${pod_names[$i]}" "${ready[$i]}" false ""
      [[ "${priv[$i]}" != - ]] && measure_pod "${host_names[$i]}" "${ready[$i]}" true "${priv[$i]}"
    done
  } | jq -s '{apiVersion: "v1", kind: "List", items: .}' >"$TMPD/measure.json"
  if [[ "$DRY_RUN" == true ]]; then
    apply_json "measure pods (image ${SCOPE_MEASURE_IMAGE})" "$TMPD/measure.json"
    echo "[scope] dry-run: ping -c ${PING_COUNT} and iperf3 -t ${DURATION} between ${ready[*]}; report to ${SCOPE_DIR}/measure-<UTC>.md"
    return 0
  fi
  CLEANUP_CMDS+=("kubectl -n $(printf '%q' "$SCOPE_NAMESPACE") delete pods -l infra-skills/scope-measure=${RUN_ID} --ignore-not-found --wait=false >&2")
  apply_json "measure pods" "$TMPD/measure.json"
  kubectl -n "$SCOPE_NAMESPACE" wait --for=condition=Ready pod -l "infra-skills/scope-measure=${RUN_ID}" --timeout=300s >&2 \
    || { err "measure pods not Ready (image ${SCOPE_MEASURE_IMAGE} pulled? kubectl -n ${SCOPE_NAMESPACE} get pods -l infra-skills/scope-measure=${RUN_ID})"; exit 1; }
  pods=$(kread "the measure pods" -n "$SCOPE_NAMESPACE" get pods -l "infra-skills/scope-measure=${RUN_ID}" -o json) || exit 1
  local pod_ip=()
  for i in "${!ready[@]}"; do
    pod_ip+=("$(jq -r --arg n "${pod_names[$i]}" '.items[] | select(.metadata.name == $n) | .status.podIP // "-"' <<<"$pods")")
  done
  xping() { kubectl -n "$SCOPE_NAMESPACE" exec "$1" -- ping -n -c "$PING_COUNT" -i 0.2 "$2" 2>&1 | ping_stats; }
  xiperf() { kubectl -n "$SCOPE_NAMESPACE" exec "$1" -- iperf3 -c "$2" -t "$DURATION" -J 2>/dev/null | iperf_mbps; }
  ts=$(date -u +%Y%m%dT%H%M%SZ)
  report="$SCOPE_DIR/measure-${ts}.md"
  local pod_rows="" priv_rows="" cp_rows="" pod_p99s="" priv_p99s="" st mb
  for i in "${!ready[@]}"; do
    for j in "${!ready[@]}"; do
      (( j > i )) || continue
      log "pod ${ready[$i]} -> ${ready[$j]} (${pod_ip[$j]})"
      st=$(xping "${pod_names[$i]}" "${pod_ip[$j]}"); mb=$(xiperf "${pod_names[$i]}" "${pod_ip[$j]}")
      pod_rows+="| ${ready[$i]} | ${ready[$j]} | $(tr ' ' '|' <<<"$st" | sed 's/|/ | /g') | ${mb} |"$'\n'
      pod_p99s+="$(awk '{ print $3 }' <<<"$st")"$'\n'
      if [[ "${priv[$i]}" != - && "${priv[$j]}" != - ]]; then
        log "private ${ready[$i]} -> ${ready[$j]} (${priv[$j]})"
        st=$(xping "${host_names[$i]}" "${priv[$j]}"); mb=$(xiperf "${host_names[$i]}" "${priv[$j]}")
        priv_rows+="| ${ready[$i]} | ${ready[$j]} | $(tr ' ' '|' <<<"$st" | sed 's/|/ | /g') | ${mb} |"$'\n'
        priv_p99s+="$(awk '{ print $3 }' <<<"$st")"$'\n'
      fi
    done
    if [[ "$cp_ip" != - ]]; then
      st=$(xping "${pod_names[$i]}" "$cp_ip")
      cp_rows+="| ${ready[$i]} | pod | $(tr ' ' '|' <<<"$st" | sed 's/|/ | /g') |"$'\n'
      if [[ "${host_names[$i]}" != - ]]; then
        st=$(xping "${host_names[$i]}" "$cp_ip")
        cp_rows+="| ${ready[$i]} | node | $(tr ' ' '|' <<<"$st" | sed 's/|/ | /g') |"$'\n'
      fi
    fi
  done
  local pod_p99 priv_p99 verdict
  pod_p99=$(printf '%s' "$pod_p99s" | max_of)
  priv_p99=$(printf '%s' "$priv_p99s" | max_of)
  verdict=$(gate "$pod_p99" "$priv_p99")
  mkdir -p "$SCOPE_DIR"
  {
    echo "# Scope ${SCOPE} on ${ENV_NAME}: network measurement ${ts}"
    echo
    echo "Nodes: ${ready[*]}. Image ${SCOPE_MEASURE_IMAGE}; ping -c ${PING_COUNT} -i 0.2 (p99 = nearest rank), iperf3 -t ${DURATION}s, one direction per pair."
    echo
    echo "## Pod to pod (flannel over Tailscale)"
    echo
    echo "| from | to | min ms | avg ms | p99 ms | max ms | loss % | iperf3 Mbit/s |"
    echo "| --- | --- | --- | --- | --- | --- | --- | --- |"
    printf '%s' "$pod_rows"
    echo
    echo "## Node to node (private network ${SCOPE_NETWORK_RANGE}, hostNetwork)"
    echo
    if [[ -n "$priv_rows" ]]; then
      echo "| from | to | min ms | avg ms | p99 ms | max ms | loss % | iperf3 Mbit/s |"
      echo "| --- | --- | --- | --- | --- | --- | --- | --- |"
      printf '%s' "$priv_rows"
    else
      echo "Not measured: no node address in ${SCOPE_NETWORK_RANGE} found (node addresses, annotations, SCOPE_PRIVATE_IP)."
    fi
    echo
    echo "## RTT to the control plane (${cp_name} ${cp_ip})"
    echo
    echo "| from | path | min ms | avg ms | p99 ms | max ms | loss % |"
    echo "| --- | --- | --- | --- | --- | --- | --- |"
    printf '%s' "$cp_rows"
    echo
    echo "## Latency gate"
    echo
    echo "Pod RTT p99 (worst pair) ${pod_p99} ms; private-network RTT p99 (worst pair) ${priv_p99} ms."
    echo "The gate trips when the pod p99 is above 1 ms or above twice the private-network p99."
    echo
    echo "$verdict"
  } >"$report"
  log "report: ${report}"
  echo "$verdict"
}

# --- down -----------------------------------------------------------------------------
delete_crs() { # delete_crs <resource list>: delete every object of those kinds in the scope namespace
  run kubectl -n "$SCOPE_NAMESPACE" delete "$1" --all --ignore-not-found --wait=true --timeout="${SCOPE_DELETE_TIMEOUT}s" >&2 \
    || warn "deleting $1 in ${SCOPE_NAMESPACE} failed or timed out (CRD absent? an operator gone? kubectl -n ${SCOPE_NAMESPACE} get $1 -o yaml)"
}

# The Strimzi operator of the env's scopes watches every scope namespace that exists: re-point it at
# the ones left (a kafka.sh run for one of them), or uninstall it when none is left.
update_strimzi_watch() {
  local nss remaining first f s ns
  if [[ "$DRY_RUN" == true ]] && nss=$(ns_json 2>/dev/null); then
    nss=$(jq -c --arg n "$SCOPE_NAMESPACE" '.items |= map(select(.metadata.name != $n))' <<<"$nss")
  else
    nss=$(ns_json) || { warn "Strimzi watch list not updated: namespaces unreadable"; return 0; }
  fi
  remaining=$(scope_namespaces_in_cluster "$nss" "$SCOPE" | sort -u | paste -sd, -)
  if [[ -n "$remaining" ]]; then
    first=""
    for f in "$(provision::envs_root)/${ENV_NAME}/scopes"/*/scope.properties; do
      s=$(basename "$(dirname "$f")")
      [[ "$s" == "$SCOPE" ]] && continue
      # shellcheck disable=SC1090
      ns=$(unset SCOPE_NAMESPACE; source "$f" >/dev/null 2>&1; echo "${SCOPE_NAMESPACE:-scope-$s}")
      [[ ",$remaining," == *",$ns,"* ]] && { first="$s"; break; }
    done
    log "Strimzi operator: watch list now ${remaining} (kafka.sh for scope ${first}, which re-applies its Kafka unchanged)"
    (
      # shellcheck disable=SC2086
      unset $PASSTHROUGH_KAFKA SCOPE_NAMESPACE KAFKA_REPLICAS KAFKA_RF KAFKA_MIN_ISR SCOPE_STORAGE_CLASS NODES
      provision::load_scope "$ENV_NAME" "$first" || exit 1
      with_env "$(kafka_env "$remaining")" run "$KAFKA_SH" "$ENV_NAME" --skip-console
    ) || warn "kafka.sh for scope ${first} failed: the Strimzi operator may still list ${SCOPE_NAMESPACE}"
  else
    if [[ "$STRIMZI_OPERATOR_NAMESPACE" == "$PLATFORM_KAFKA_NS" ]]; then
      warn "STRIMZI_OPERATOR_NAMESPACE is the platform Kafka's namespace: the operator is left alone"
      return 0
    fi
    if helm -n "$STRIMZI_OPERATOR_NAMESPACE" status "$SCOPE_STRIMZI_RELEASE" >/dev/null 2>&1; then
      log "no scope left: uninstalling the scopes' Strimzi operator (${STRIMZI_OPERATOR_NAMESPACE}/${SCOPE_STRIMZI_RELEASE}; CRDs stay)"
      run helm -n "$STRIMZI_OPERATOR_NAMESPACE" uninstall "$SCOPE_STRIMZI_RELEASE" >&2 || warn "helm uninstall failed"
    else
      log "no scope left and no Strimzi release ${STRIMZI_OPERATOR_NAMESPACE}/${SCOPE_STRIMZI_RELEASE}: nothing to update"
    fi
  fi
}

cmd_down() {
  local nodes nss present apps n dry=() left=()
  [[ "$DRY_RUN" == true ]] && dry=(--dry-run)
  preflight
  nodes=$(nodes_json) || exit 1
  nss=$(ns_json) || exit 1
  present=$(scope_nodes_present "$nodes")
  apps=$(app_namespaces "$nss")
  log "env ${ENV_NAME}, scope ${SCOPE}: tear down"
  log "  nodes (config):  ${NODE_NAMES[*]}"
  log "  nodes (cluster): $(oneline "${present:-none}")"
  log "  namespace:       ${SCOPE_NAMESPACE} ($(ns_exists "$nss" "$SCOPE_NAMESPACE" && echo present || echo absent))"
  log "  app namespaces:  $(oneline "${apps:-none}")"
  log "  Hetzner:         every server, firewall, placement group and network labelled scope=${SCOPE}"
  if [[ -n "$apps" && "$WITH_APPS" != true ]]; then
    err "the scope still has app namespaces: $(oneline "$apps"). Move or delete them, or re-run with --with-apps to delete them too"
    exit 1
  fi
  confirm "This deletes the servers, the data of Kafka and Scylla, and $([[ -n "$apps" ]] && echo "the app namespaces $(oneline "$apps")" || echo "no app namespace"). Type the scope name (${SCOPE}) to go on:" "$SCOPE" || exit 1

  for n in $apps; do
    log "deleting app namespace ${n}"
    run kubectl delete namespace "$n" --ignore-not-found --wait=true --timeout="${SCOPE_DELETE_TIMEOUT}s" >&2 || warn "namespace ${n} not gone yet"
  done
  if ns_exists "$nss" "$SCOPE_NAMESPACE"; then
    # Topics and users first, while the entity operator still runs to clear their finalizers;
    # then the clusters, so the operators remove what they made; then the namespace.
    delete_crs kafkatopics.kafka.strimzi.io,kafkausers.kafka.strimzi.io
    delete_crs kafkas.kafka.strimzi.io,kafkanodepools.kafka.strimzi.io
    delete_crs scyllaclusters.scylla.scylladb.com
    run kubectl -n "$SCOPE_NAMESPACE" wait --for=delete pod --all --timeout="${SCOPE_DELETE_TIMEOUT}s" >&2 \
      || warn "pods in ${SCOPE_NAMESPACE} still terminating"
    log "deleting namespace ${SCOPE_NAMESPACE}"
    run kubectl delete namespace "$SCOPE_NAMESPACE" --ignore-not-found --wait=true --timeout="${SCOPE_DELETE_TIMEOUT}s" >&2 \
      || warn "namespace ${SCOPE_NAMESPACE} not gone yet (kubectl get ns ${SCOPE_NAMESPACE} -o yaml: finalizers?)"
  else
    warn "namespace ${SCOPE_NAMESPACE} absent"
  fi
  update_strimzi_watch
  [[ -z "$present" ]] && warn "no scope nodes in the cluster"
  log "destroying the scope's servers and Hetzner resources (provision-hetzner-cloud.sh --scope-destroy ${SCOPE})"
  "$PROVISION_CLOUD" "$ENV_NAME" --scope-destroy "$SCOPE" --confirm "$SCOPE" ${dry[@]+"${dry[@]}"} \
    || warn "provision-hetzner-cloud.sh --scope-destroy ${SCOPE} failed; re-run down"
  if [[ "$DRY_RUN" == true ]]; then log "dry-run: nothing was changed"; return 0; fi

  nodes=$(nodes_json) || exit 1
  nss=$(ns_json) || exit 1
  for n in $(scope_nodes_present "$nodes"); do left+=("node ${n}"); done
  ns_exists "$nss" "$SCOPE_NAMESPACE" && left+=("namespace ${SCOPE_NAMESPACE}")
  for n in $(app_namespaces "$nss"); do left+=("namespace ${n}"); done
  if [[ ${#left[@]} -gt 0 ]]; then
    err "still there: ${left[*]}. Re-run: tools/k3s/scope.sh ${ENV_NAME} ${SCOPE} down"
    exit 1
  fi
  log "nothing of scope ${SCOPE} remains in the cluster; check Hetzner and the tailnet (docs/SCOPES.md, \"Teardown check\")"
}

case "$COMMAND" in
  up) cmd_up ;;
  status) cmd_status ;;
  measure) cmd_measure ;;
  down) cmd_down ;;
esac
