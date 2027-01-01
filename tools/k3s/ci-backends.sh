#!/usr/bin/env bash
# Values of the environment's files are read by name only.
# shellcheck disable=SC2153,SC2154
set -euo pipefail

# Shared backends for CI jobs (docs/CI-POOL.md): one Apache Kafka broker, one Scylla node and one PostgreSQL server
# that all jobs of the named pools use, instead of starting containers of their own. For throw-away data only:
#
#   - no logins. Network rules admit the named pools and nobody else, and let nothing out;
#   - no replicas, no backups, no waiting for the disk. A new pod starts empty;
#   - every job can read and delete what the others put there. Jobs must use names of their own.
#
# kafka.sh, scylla.sh and postgres.sh are for data that matters; this is not a small version of them.
#
# Settings, committed, no secrets: envs/<env>/ci-backends.properties
#
#   CI_BACKENDS_POOLS              pools that may connect (envs/<env>/ci-pools/<pool>.properties), separated by spaces
#   CI_BACKENDS_NODE               node they run on (kubernetes.io/hostname; default: any). With rented servers it must
#                                  be the server with the gate, the only one those reach
#   CI_BACKENDS_KAFKA_MEMORY       container limit in whole Gi (default 3Gi); half of it is the heap
#   CI_BACKENDS_SCYLLA_MEMORY      container limit in whole Gi, at most 16Gi (default 6Gi). Scylla gets 2 Gi less: it does
#                                  not start when it cannot leave 1.5 GiB and some 70 MiB per core to the system
#   CI_BACKENDS_SCYLLA_CPUS        cores Scylla uses, 1 to 7 (default 2), each with at least 1 Gi of what it gets
#   CI_BACKENDS_POSTGRES_MEMORY    container limit in whole Gi (default 2Gi)
#   CI_BACKENDS_POSTGRES_CONNECTIONS   max_connections: the connections of all jobs together (default 400)
#   CI_BACKENDS_DISK               most each may write to the node's disk, in whole Gi (default 20Gi). A backend that
#                                  needs more is evicted and starts empty
#   CI_BACKENDS_KAFKA_IMAGE, CI_BACKENDS_SCYLLA_IMAGE, CI_BACKENDS_POSTGRES_IMAGE
#   CI_BACKENDS_SWEEP_TOPICS       names of leftover topics that may be deleted: an anchored regular expression with
#                                  the time of creation as its first group, ([0-9]{10}). Default: delete none
#   CI_BACKENDS_SWEEP_NAMES        the same for Scylla keyspaces and PostgreSQL databases
#   CI_BACKENDS_SWEEP_AGE          seconds, longer than the longest job (default 25200: 7 hours). A job ends after 6
#                                  hours unless its workflow sets another timeout-minutes: then raise this too
#
# What a job finds in namespace shared-ci (the last label is the port):
#
#   kafka.shared-ci.svc.cluster.local:19092     the broker ADVERTISES 127.0.0.1:19092. A job forwards that port of its
#                                               own to the broker, so its clients see what a local container shows them
#   scylla.shared-ci.svc.cluster.local:9042     resolves to the node's own address, the one it gives to its clients
#   postgres.shared-ci.svc.cluster.local:5432   user postgres, any password
#
# Usage: ci-backends.sh <env> up|down|status|render [--dry-run]
#
#   up        create or update them and wait until they answer. A changed setting restarts its backend, empty: jobs
#             that use it fail
#   down      remove the namespace and everything in it
#   status    the pods and what the last clean-up did
#   render    print the manifest; needs no cluster

REPO_ROOT="$(cd "$(dirname "$0")"/../.. && pwd)"
# shellcheck disable=SC1091
source "$REPO_ROOT/tools/provision-common.sh"

# Not ci-*: the alerts take every namespace of that name for a pool.
NS="shared-ci"
OWNER="infra-skills-ci-backends"

log() { echo "[ci-backends] $*"; }
die() { echo "[ci-backends:error] $*" >&2; exit 1; }
usage() { echo "Usage: $0 <env> up|down|status|render [--dry-run]" >&2; exit 1; }

[[ -n "${1:-}" && -n "${2:-}" ]] || usage
provision::load_env "$1" || die "Environment '$1' not found"
COMMAND="$2"
DRY_RUN=false
case "${3:-}" in "") ;; --dry-run) DRY_RUN=true ;; *) usage ;; esac
[[ $# -le 3 ]] || usage
case "$COMMAND" in up | down | status | render) ;; *) usage ;; esac
command -v jq >/dev/null 2>&1 || die "jq not found"

gi() { # <setting> <default> <least>: prints the number
  local v="${!1:-$2}"
  [[ "$v" =~ ^[1-9][0-9]{0,2}Gi$ && "${v%Gi}" -ge "$3" ]] || die "$1 must be whole Gi, at least ${3}Gi: ${v}"
  echo "${v%Gi}"
}
number() { # <setting> <default> <least>
  local v="${!1:-$2}"
  [[ "$v" =~ ^[1-9][0-9]{0,6}$ && "$v" -ge "$3" ]] || die "$1 must be a number, at least ${3}: ${v}"
  echo "$v"
}
pattern() { # <setting>: a pattern without anchors or time would delete what a running job uses
  local v="${!1:-}" status=0
  [[ -n "$v" ]] || return 0
  [[ "$v" == ^*'$' && "$v" == *'([0-9]{10})'* && "${v%%'([0-9]{10})'*}" != *'('* && "$v" != *'|'* ]] ||
    die "$1 must start with ^, end with \$, hold no | and have ([0-9]{10}), the time of creation, as its first group"
  [[ "" =~ $v ]] || status=$?
  ((status < 2)) || die "$1 is not a regular expression"
  printf '%s' "$v"
}

load_settings() {
  local file var pool
  file="$(provision::envs_root)/${ENV_NAME}/ci-backends.properties"
  [[ -f "$file" ]] || die "No settings ${file}"
  # The backends are what the file says, never what the operator's shell happens to hold.
  for var in $(compgen -v CI_BACKENDS); do unset "$var"; done
  # shellcheck disable=SC1090
  source "$file"
  POOLS_J='[]'
  for pool in ${CI_BACKENDS_POOLS:-}; do
    [[ "$pool" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ && ${#pool} -le 20 ]] || die "CI_BACKENDS_POOLS: not a pool's name: ${pool}"
    POOLS_J=$(jq -c --arg p "$pool" '. + [$p] | unique' <<<"$POOLS_J")
  done
  [[ "$POOLS_J" != "[]" ]] || die "CI_BACKENDS_POOLS is empty in ${file}"
  NODE="${CI_BACKENDS_NODE:-}"
  [[ -z "$NODE" || "$NODE" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] || die "CI_BACKENDS_NODE is not a node's name: ${NODE}"
  KAFKA_GI=$(gi CI_BACKENDS_KAFKA_MEMORY 3Gi 1)
  SCYLLA_GI=$(gi CI_BACKENDS_SCYLLA_MEMORY 6Gi 3)
  POSTGRES_GI=$(gi CI_BACKENDS_POSTGRES_MEMORY 2Gi 1)
  DISK_GI=$(gi CI_BACKENDS_DISK 20Gi 1)
  SCYLLA_CPUS=$(number CI_BACKENDS_SCYLLA_CPUS 2 1)
  ((SCYLLA_GI <= 16 && SCYLLA_CPUS <= 7 && SCYLLA_GI - 2 >= SCYLLA_CPUS)) ||
    die "Scylla: at most 16Gi and 7 cores, and CI_BACKENDS_SCYLLA_MEMORY must be 2Gi plus 1Gi per core or more"
  CONNECTIONS=$(number CI_BACKENDS_POSTGRES_CONNECTIONS 400 20)
  SWEEP_AGE=$(number CI_BACKENDS_SWEEP_AGE 25200 3600)
  SWEEP_TOPICS=$(pattern CI_BACKENDS_SWEEP_TOPICS)
  SWEEP_NAMES=$(pattern CI_BACKENDS_SWEEP_NAMES)
  KAFKA_IMAGE="${CI_BACKENDS_KAFKA_IMAGE:-docker.io/apache/kafka:4.3.2}"
  SCYLLA_IMAGE="${CI_BACKENDS_SCYLLA_IMAGE:-docker.io/scylladb/scylla:2025.1}"
  POSTGRES_IMAGE="${CI_BACKENDS_POSTGRES_IMAGE:-docker.io/library/postgres:17}"
  for var in "$KAFKA_IMAGE" "$SCYLLA_IMAGE" "$POSTGRES_IMAGE"; do
    [[ "$var" =~ ^[a-z0-9][A-Za-z0-9./:@_-]+$ ]] || die "Not an image: ${var}"
  done
}

render() {
  jq -n --arg ns "$NS" --arg owner "$OWNER" --argjson pools "$POOLS_J" --arg node "$NODE" \
    --rawfile sweep "$REPO_ROOT/tools/k3s/ci-pool/sweep.sh" --arg age "$SWEEP_AGE" \
    --arg topics "$SWEEP_TOPICS" --arg names "$SWEEP_NAMES" --argjson disk "$DISK_GI" \
    --arg ki "$KAFKA_IMAGE" --arg si "$SCYLLA_IMAGE" --arg pi "$POSTGRES_IMAGE" \
    --argjson kg "$KAFKA_GI" --argjson sg "$SCYLLA_GI" --argjson pg "$POSTGRES_GI" \
    --argjson cpus "$SCYLLA_CPUS" --arg connections "$CONNECTIONS" '
    {"app.kubernetes.io/managed-by": $owner} as $l
    | def env: to_entries | map({name: .key, value: .value});
    def closed: {allowPrivilegeEscalation: false, capabilities: {drop: ["ALL"]}};
    # One backend: its pod with the clean-up beside it, a Service that resolves to the pod, a rule for its port.
    def backend($name; $port; $image; $gi; $user; $pattern; $container; $volumes):
      ($l + {"app.kubernetes.io/name": $name}) as $labels
      | {apiVersion: "apps/v1", kind: "Deployment", metadata: {name: $name, namespace: $ns, labels: $labels},
         spec: {replicas: 1, strategy: {type: "Recreate"}, selector: {matchLabels: {"app.kubernetes.io/name": $name}},
           template: {metadata: {labels: $labels}, spec: ({
             # Without this a Service named kafka puts KAFKA_PORT into the pods, and the image takes it for a setting.
             enableServiceLinks: false, automountServiceAccountToken: false, terminationGracePeriodSeconds: 15,
             containers: ([
               ({name: $name, image: $image, ports: [{containerPort: $port}],
                 readinessProbe: {tcpSocket: {port: $port}, periodSeconds: 5},
                 # After five minutes without an answer. The image of Scylla stays up when Scylla itself has given up.
                 livenessProbe: {tcpSocket: {port: $port}, periodSeconds: 30, failureThreshold: 10},
                 resources: {requests: {cpu: "500m", memory: "\($gi)Gi"}, limits: {memory: "\($gi)Gi"}},
                 volumeMounts: ([{name: "data", mountPath: $container.data}] + ($container.mounts // []))}
                + ($container | del(.data, .mounts)))]
               + (if $pattern == "" then [] else [
                 {name: "sweep", image: $image, command: ["bash", "-c", $sweep, "sweep", $name],
                  env: ({SWEEP_PATTERN: $pattern, SWEEP_AGE: $age, SWEEP_EVERY: "3600", KAFKA_HEAP_OPTS: "-Xmx128m"} | env),
                  securityContext: closed,
                  resources: {requests: {cpu: "10m", memory: "64Mi"}, limits: {memory: "512Mi"}}}] end)),
             volumes: ([{name: "data", emptyDir: {sizeLimit: "\($disk)Gi"}}] + $volumes)}
             + (if $user == null then {} else {securityContext: {runAsNonRoot: true, runAsUser: $user, runAsGroup: $user,
                 fsGroup: $user, seccompProfile: {type: "RuntimeDefault"}}} end)
             + (if $node == "" then {} else {nodeSelector: {"kubernetes.io/hostname": $node}} end))}}},
        {apiVersion: "v1", kind: "Service", metadata: {name: $name, namespace: $ns, labels: $labels},
         spec: {clusterIP: "None", selector: {"app.kubernetes.io/name": $name}, ports: [{port: $port, targetPort: $port}]}},
        {apiVersion: "networking.k8s.io/v1", kind: "NetworkPolicy",
         metadata: {name: $name, namespace: $ns, labels: $labels},
         spec: {podSelector: {matchLabels: {"app.kubernetes.io/name": $name}}, policyTypes: ["Ingress"],
           ingress: [{from: [{namespaceSelector: {matchExpressions: [{key: "kubernetes.io/metadata.name", operator: "In",
             values: ($pools | map("ci-" + .))}]}}], ports: [{port: $port, protocol: "TCP"}]}]}};
    {apiVersion: "v1", kind: "List", items: [
      {apiVersion: "v1", kind: "Namespace", metadata: {name: $ns, labels: ($l + {
        "pod-security.kubernetes.io/enforce": "baseline"})}},
      {apiVersion: "networking.k8s.io/v1", kind: "NetworkPolicy", metadata: {name: "closed", namespace: $ns, labels: $l},
       spec: {podSelector: {}, policyTypes: ["Ingress", "Egress"], ingress: [], egress: []}},
      backend("kafka"; 19092; $ki; $kg; 1000; $topics; {
        data: "/var/lib/kafka/data", securityContext: closed,
        # One broker: internal topics have one replica, or transactions never start. No topic is made on first use.
        env: ({KAFKA_NODE_ID: "1", KAFKA_PROCESS_ROLES: "broker,controller",
          KAFKA_LISTENERS: "PLAINTEXT://:19092,CONTROLLER://127.0.0.1:9093",
          KAFKA_ADVERTISED_LISTENERS: "PLAINTEXT://127.0.0.1:19092",
          KAFKA_LISTENER_SECURITY_PROTOCOL_MAP: "CONTROLLER:PLAINTEXT,PLAINTEXT:PLAINTEXT",
          KAFKA_CONTROLLER_LISTENER_NAMES: "CONTROLLER", KAFKA_INTER_BROKER_LISTENER_NAME: "PLAINTEXT",
          KAFKA_CONTROLLER_QUORUM_VOTERS: "1@127.0.0.1:9093", KAFKA_LOG_DIRS: "/var/lib/kafka/data/logs",
          KAFKA_AUTO_CREATE_TOPICS_ENABLE: "false", KAFKA_OFFSETS_TOPIC_REPLICATION_FACTOR: "1",
          KAFKA_TRANSACTION_STATE_LOG_REPLICATION_FACTOR: "1", KAFKA_TRANSACTION_STATE_LOG_MIN_ISR: "1",
          KAFKA_SHARE_COORDINATOR_STATE_TOPIC_REPLICATION_FACTOR: "1",
          KAFKA_SHARE_COORDINATOR_STATE_TOPIC_MIN_ISR: "1", KAFKA_GROUP_INITIAL_REBALANCE_DELAY_MS: "0",
          KAFKA_HEAP_OPTS: "-Xms256m -Xmx\($kg * 512)m"} | env)}; []),
      # The image starts as root and sets the node up; it takes its address from the pod.
      backend("scylla"; 9042; $si; $sg; null; $names; {
        data: "/var/lib/scylla",
        # 1000 of the 65536 AIO slots of the host, so that another Scylla on the node can start too.
        args: ["--smp", "\($cpus)", "--memory", "\($sg - 2)G", "--overprovisioned", "1", "--developer-mode", "1",
          "--max-networking-io-control-blocks", "1000", "--auto-snapshot", "0", "--unsafe-bypass-fsync", "1"]}; []),
      backend("postgres"; 5432; $pi; $pg; 999; $names; {
        data: "/var/lib/postgresql/data", mounts: [{name: "shm", mountPath: "/dev/shm"}], securityContext: closed,
        args: ["postgres", "-c", "max_connections=\($connections)", "-c", "fsync=off", "-c", "synchronous_commit=off",
          "-c", "full_page_writes=off"],
        env: ({POSTGRES_HOST_AUTH_METHOD: "trust", PGDATA: "/var/lib/postgresql/data/pgdata"} | env)};
        [{name: "shm", emptyDir: {medium: "Memory", sizeLimit: "256Mi"}}])]}'
}

# Dies when the API server gives no answer, and when the namespace is somebody else's.
namespace_exists() {
  local found
  found=$(kubectl get namespace "$NS" --ignore-not-found -o json) || die "Cannot read namespace ${NS}"
  [[ -n "$found" ]] || return 1
  [[ $(jq -r '.metadata.labels["app.kubernetes.io/managed-by"] // ""' <<<"$found") == "$OWNER" ]] ||
    die "Namespace ${NS} exists and was not made by this script"
}

do_up() {
  local name manifest flags=(--server-side "--field-manager=$OWNER" --force-conflicts) exists=true
  manifest=$(render)
  namespace_exists || exists=false
  if $DRY_RUN; then
    flags+=(--dry-run=server)
    # Nothing can be tried inside a namespace that is not there.
    $exists || manifest=$(jq '.items[0]' <<<"$manifest")
  fi
  kubectl apply "${flags[@]}" -f - >/dev/null <<<"$manifest"
  if $DRY_RUN; then log "Accepted by the API server (dry run)$($exists || echo ', the namespace only: the rest needs it')"; return; fi
  # Not "wait --for=condition=Available": after a changed setting that may still be true of the old pod.
  for name in kafka scylla postgres; do
    kubectl -n "$NS" rollout status "deployment/$name" --timeout="${BACKENDS_WAIT:-10m}" >/dev/null ||
      die "${name} does not answer. Look at: $0 ${ENV_NAME} status"
  done
  log "Kafka, Scylla and PostgreSQL answer in ${NS}. For the pool files of $(jq -r 'join(", ")' <<<"$POOLS_J"):"
  log "  CI_BACKENDS=\"${NS}/kafka:19092 ${NS}/scylla:9042 ${NS}/postgres:5432\""
}

do_down() {
  namespace_exists || { log "Nothing to remove"; return; }
  if $DRY_RUN; then log "Would remove namespace ${NS}; jobs that use it fail"; return; fi
  kubectl delete namespace "$NS" --timeout=5m >/dev/null
  log "Namespace ${NS} is gone"
}

do_status() {
  local name
  namespace_exists || { log "Not installed"; return; }
  kubectl -n "$NS" get pods -o json | jq -r 'if (.items | length) == 0 then "No pods" else .items[]
    | "\(.metadata.labels["app.kubernetes.io/name"]): \(if any(.status.conditions[]?; .type == "Ready" and .status == "True")
        then "ready" else "NOT READY (\(.status.reason // .status.phase))" end), started \(.status.startTime // "-"), restarts \([.status.containerStatuses[]?.restartCount] | add // 0)" end'
  for name in kafka scylla postgres; do
    kubectl -n "$NS" logs "deployment/$name" -c sweep --tail=1 2>/dev/null || true
  done
}

[[ "$COMMAND" == down || "$COMMAND" == status ]] || load_settings
if [[ "$COMMAND" == render ]]; then render; exit; fi
provision::validate_kubectl_context || exit 1
provision::require_tools || exit 1
"do_$COMMAND"
