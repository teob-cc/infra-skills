#!/usr/bin/env bash
set -euo pipefail

# ============================================================================
# K3S ScyllaDB Provisioning (Scylla Operator)
# ============================================================================
# Provisions a single-node ScyllaDB instance (Cassandra API) for the
# kafka-journal persistence stack:
# 1. Scylla operator (Helm chart scylla/scylla-operator; requires cert-manager)
# 2. Static local PV on /data/scylla (data); snapshot staging dir under
#    /data/users/scylla-backups (PV/PVC owned by the scylla-backup chart)
# 3. ScyllaCluster CR: 1 member, developerMode, PasswordAuthenticator,
#    native Prometheus metrics :9180
# 4. scylla-metrics Service for Prometheus endpoint discovery
# 5. cassandra-web UI behind Pomerium (cassandra.<env>, pgweb pattern)
#
# Usage:
#   tools/k3s/scylla.sh <env-name> [options]
#
# Options:
#   --skip-operator          Skip operator installation (use existing)
#   --skip-web               Skip cassandra-web UI installation (alias: --skip-console)
#   --force-web              Deploy cassandra-web in scope mode too (it takes cassandra.<env>)
#   --force-cleanup          Remove ScyllaCluster CR + operator before reinstalling
#   --show-credentials [app-id]  Display Cassandra credentials and exit
#   --show-resources         Display current Scylla resource usage and exit
#   --watch [kind]           Inspect a running cluster (kind: help|status|compactions|logs)
#   --provision-credentials <app-id>  Provision role + keyspace for an application
#   --snapshot-now           nodetool snapshot + tar to the staging PV (backup primitive)
#   --impl <impl>            Implementation seam: scylla (default) | k8ssandra (reserved)
#
# Sizing (cit defaults; prod overrides via env vars):
#   SCYLLA_STORAGE_SIZE=150Gi SCYLLA_MEMORY_LIMIT=5Gi tools/k3s/scylla.sh prod
#
# Topology (defaults: one member on the static PV above):
#   SCYLLA_MEMBERS=1         members of the rack
#   SCYLLA_STORAGE_CLASS=    empty: the static PV on SCYLLA_DATA_DIR pinned to SCYLLA_NODE.
#                            Set (e.g. local-path): one dynamic PVC per member of that class,
#                            no PV, no node pin; --snapshot-now (hostPath on one node) is
#                            refused. Required when SCYLLA_MEMBERS > 1.
#   SCYLLA_SCOPE=            scope mode (entity scopes, INFRA-269): the members get required
#                            node affinity infra-skills/scope=<scope>, tolerate the taint
#                            infra-skills/scope=<scope>:NoSchedule and keep one member per host
#                            (pod anti-affinity on kubernetes.io/hostname). cassandra-web is
#                            skipped unless --force-web. App credentials default to
#                            APP_NAMESPACE=NAMESPACE_SCYLLA.
#   SCYLLA_RF=1              --provision-credentials: the keyspace's replication factor
#                            (NetworkTopologyStrategy, {'<SCYLLA_DC>': RF}); at most the members
# The operator is cluster-wide (NAMESPACE_SCYLLA_OPERATOR) and installed once; each
# ScyllaCluster lives in its NAMESPACE_SCYLLA. A scope's Scylla, as tools/k3s/scope.sh runs it:
#   NAMESPACE_SCYLLA=scope-a SCYLLA_SCOPE=a SCYLLA_MEMBERS=3 SCYLLA_STORAGE_CLASS=local-path \
#     tools/k3s/scylla.sh prod --skip-console
#   NAMESPACE_SCYLLA=scope-a SCYLLA_SCOPE=a SCYLLA_RF=3 tools/k3s/scylla.sh prod --provision-credentials <app>
# Outside the namespace "scylla" the secret file is secrets.plain/<app>-cassandra-<namespace>.secret.yaml.
# ============================================================================

REPO_ROOT="$(cd "$(dirname "$0")"/../.. && pwd)"
# shellcheck disable=SC1091
source "$REPO_ROOT/tools/provision-common.sh"
ENVS_ROOT=$(provision::envs_root)

# --- Parse arguments ---
if [[ -z "${1:-}" ]]; then
  echo "Usage: $0 <env-name> [--skip-operator] [--skip-web|--skip-console] [--force-web] [--force-cleanup] [--show-credentials [app-id]] [--show-resources] [--watch [kind]] [--provision-credentials <app-id>] [--snapshot-now] [--impl <impl>]" >&2
  echo "Available environments:" >&2
  find "$(provision::envs_root)" -maxdepth 2 -type f -name env.properties -print | sed "s#$(provision::envs_root)/##; s#/env.properties##" | sort || true
  exit 1
fi

if provision::load_env "${1:-}"; then
  shift
else
  echo "ERROR: Environment '$1' not found (envs/$1/env.properties missing)." >&2
  exit 1
fi

SKIP_OPERATOR=false
SKIP_WEB=false
FORCE_WEB=false
FORCE_CLEANUP=false
SHOW_CREDENTIALS=false
SHOW_CREDENTIALS_APP_ID=""
SHOW_RESOURCES=false
WATCH=false
WATCH_KIND="help"
PROVISION_CREDENTIALS=false
APP_ID=""
SNAPSHOT_NOW=false
IMPL="scylla"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --skip-operator) SKIP_OPERATOR=true; shift ;;
    --skip-web|--skip-console) SKIP_WEB=true; shift ;;
    --force-web) FORCE_WEB=true; shift ;;
    --force-cleanup) FORCE_CLEANUP=true; shift ;;
    --show-credentials)
      SHOW_CREDENTIALS=true
      if [[ -n "${2:-}" && "${2:-}" != --* ]]; then
        SHOW_CREDENTIALS_APP_ID="$2"; shift 2
      else
        shift
      fi
      ;;
    --show-resources) SHOW_RESOURCES=true; shift ;;
    --watch)
      WATCH=true
      if [[ -n "${2:-}" && "${2:-}" != --* ]]; then
        WATCH_KIND="$2"; shift 2
      else
        WATCH_KIND="help"; shift
      fi
      ;;
    --provision-credentials)
      PROVISION_CREDENTIALS=true
      if [[ -z "${2:-}" ]]; then
        echo "ERROR: --provision-credentials requires an app-id argument" >&2
        exit 1
      fi
      APP_ID="$2"; shift 2
      ;;
    --snapshot-now) SNAPSHOT_NOW=true; shift ;;
    --impl)
      if [[ -z "${2:-}" ]]; then
        echo "ERROR: --impl requires an argument (scylla|k8ssandra)" >&2
        exit 1
      fi
      IMPL="$2"; shift 2
      ;;
    *) echo "ERROR: Unknown option: $1" >&2; exit 1 ;;
  esac
done

if [[ "$IMPL" != "scylla" ]]; then
  echo "ERROR: --impl ${IMPL} is reserved but not implemented." >&2
  echo "Only 'scylla' is supported today; 'k8ssandra' is the design fallback" >&2
  echo "(see docs/KAFKA-JOURNAL-OPS.md)." >&2
  exit 1
fi

# --- Validation ---
need() { command -v "$1" >/dev/null 2>&1 || { echo "Missing $1" >&2; exit 1; }; }
need kubectl
need helm
need jq
need yq

if ! provision::require_tools; then
  exit 1
fi

if ! provision::validate_kubectl_context; then
  exit 1
fi

# --- Logging helpers ---
log() { echo "[scylla] $*"; }
info() { echo "[scylla:info] $*"; }
warn() { echo "[scylla:warn] $*" >&2; }
err() { echo "[scylla:error] $*" >&2; }

# --- Config defaults ---
: "${NAMESPACE_SCYLLA_OPERATOR:=scylla-operator}"
: "${NAMESPACE_SCYLLA:=scylla}"
# Operator chart version pinned 2026-07-19: helm search repo scylla/scylla-operator --versions
: "${SCYLLA_OPERATOR_VERSION:=v1.21.0}"
# Same 2025.1 line as the kafka-journal clone-platform spike; pinned to a patch
: "${SCYLLA_IMAGE_TAG:=2025.1.14}"
: "${SCYLLA_AGENT_VERSION:=3.11.2}"
: "${SCYLLA_STORAGE_SIZE:=60Gi}"              # prod: 150Gi
: "${SCYLLA_BACKUP_STORAGE_SIZE:=10Gi}"
: "${SCYLLA_SMP:=2}"                          # cpu limit → scylla --smp
: "${SCYLLA_MEMORY_REQUEST:=3Gi}"
: "${SCYLLA_MEMORY_LIMIT:=4Gi}"               # prod: 5Gi
: "${SCYLLA_CPU_REQUEST:=1}"
: "${SCYLLA_DATA_DIR:=/data/scylla}"
# Staging under /data/users so the node's 06:00 rdiff-backup → NAS cron
# (tools/backup.sh) carries snapshot tars offsite automatically
: "${SCYLLA_BACKUP_DIR:=/data/users/scylla-backups}"
: "${SCYLLA_NODE:=$ENV_NAME}"                 # kubernetes.io/hostname to pin PVs + pod
: "${SCYLLA_CLUSTER_NAME:=scylla}"
: "${SCYLLA_DC:=dc1}"
: "${SCYLLA_RACK:=rack1}"
# Topology (see the header)
: "${SCYLLA_MEMBERS:=1}"
: "${SCYLLA_STORAGE_CLASS:=}"
: "${SCYLLA_SCOPE:=}"
: "${SCYLLA_RF:=1}"
# A scope's apps run in the scope namespace; elsewhere they default to "default" as before.
if [[ -n "$SCYLLA_SCOPE" ]]; then
  : "${APP_NAMESPACE:=$NAMESPACE_SCYLLA}"
fi

for _v in SCYLLA_MEMBERS SCYLLA_RF; do
  if [[ ! "${!_v}" =~ ^[1-9][0-9]{0,2}$ ]]; then
    err "${_v}=${!_v}: not a number from 1 to 999"
    exit 1
  fi
done
unset _v
if [[ -n "$SCYLLA_SCOPE" ]] && ! provision::scope_name_valid "$SCYLLA_SCOPE"; then
  err "SCYLLA_SCOPE=${SCYLLA_SCOPE}: not a scope name (lowercase letters, digits, '-'; at most 20 chars)"
  exit 1
fi
# Provisioning only: a credentials run takes the member count from the live ScyllaCluster.
if [[ "$SHOW_CREDENTIALS" != "true" && "$SHOW_RESOURCES" != "true" && "$WATCH" != "true" && \
      "$PROVISION_CREDENTIALS" != "true" && "$SNAPSHOT_NOW" != "true" ]] && \
   (( SCYLLA_MEMBERS > 1 )) && [[ -z "$SCYLLA_STORAGE_CLASS" ]]; then
  err "SCYLLA_MEMBERS=${SCYLLA_MEMBERS} needs SCYLLA_STORAGE_CLASS (e.g. local-path): the static PV holds one member"
  exit 1
fi

# cassandra-web (interim CQL browser until the in-house journal viewer lands)
: "${CASSANDRA_WEB_IMAGE:=ipushc/cassandra-web:v1.1.6}"
NAMESPACE_SSO="${NAMESPACE_SSO:-sso}"
: "${INGRESS_CLASS:=traefik}"
: "${CLUSTER_ISSUER:=letsencrypt-prod}"
: "${ENFORCE_POMERIUM:=true}"
if [[ -n "${HOSTNAME:-}" ]]; then
  CASSANDRA_WEB_HOST="${CASSANDRA_WEB_HOST:-cassandra.${HOSTNAME}}"
fi

# Deterministic names derived from the CR
SCYLLA_POD="${SCYLLA_CLUSTER_NAME}-${SCYLLA_DC}-${SCYLLA_RACK}-0"
DATA_PVC="data-${SCYLLA_CLUSTER_NAME}-${SCYLLA_DC}-${SCYLLA_RACK}-0"
SUPERUSER_SECRET="scylla-superuser"
CONTACT_POINTS="${SCYLLA_CLUSTER_NAME}-client.${NAMESPACE_SCYLLA}.svc.cluster.local:9042"

# --- Shared helpers ---
require_cluster() {
  if ! kubectl -n "$NAMESPACE_SCYLLA" get scyllacluster "$SCYLLA_CLUSTER_NAME" >/dev/null 2>&1; then
    err "ScyllaCluster not found in namespace: $NAMESPACE_SCYLLA"
    err "Run provisioning first: tools/k3s/scylla.sh ${ENV_NAME}"
    exit 1
  fi
}

# Puts the superuser's password in the variable VAR, empty when there is none. Exactly as the Secret has
# it: $(...) would drop a line break at the end, and the check in cqlsh_stdin would not see it.
# Usage: superuser_pass VAR   (with xtrace off)
superuser_pass() {
  local _raw
  _raw=$({ kubectl -n "$NAMESPACE_SCYLLA" get secret "$SUPERUSER_SECRET" \
    -o jsonpath='{.data.password}' 2>/dev/null | base64 -d 2>/dev/null || true; } && echo .)
  printf -v "$1" '%s' "${_raw%.}"
}

has_superuser_pass() { provision::without_xtrace _has_superuser_pass; }
_has_superuser_pass() { local pass; superuser_pass pass; [[ -n "$pass" ]]; }

# One CQL statement with cqlsh as the cassandra user inside the scylla container. The password (first
# line) and the statement (the rest) go in on stdin; the container keeps them in files that only its
# user can read, and removes them also on failure. So neither is in an argument, here or there.
# Usage: cqlsh_stdin PASSWORD STATEMENT   (with xtrace off)
# Returns cqlsh's code (1: no connection or login, 2: statement refused), 3 without a place for the files,
# 4 for a password that cqlsh cannot read from a file.
cqlsh_stdin() {
  # shellcheck disable=SC2016  # expands in the container
  local script='umask 077
d=$(mktemp -d 2>/dev/null) || d=$(mktemp -d -p /dev/shm) || exit 3
trap "rm -rf \"$d\"" EXIT
trap "exit 1" HUP INT TERM
IFS= read -r p
printf "[plain_text_auth]\nusername = cassandra\npassword = %s\n" "$p" >"$d/credentials" || exit 3
cat >"$d/statement" || exit 3
cqlsh -u cassandra --credentials "$d/credentials" -f "$d/statement"
exit $?'
  case "$1" in
    *$'\n'*|[[:space:]]*|*[[:space:]]) err "The cassandra password has a line break, or a blank at an end: cqlsh cannot read it from a file"; return 4 ;;
  esac
  printf '%s\n%s\n' "$1" "$2" | kubectl -n "$NAMESPACE_SCYLLA" exec -i "$SCYLLA_POD" -c scylla -- sh -c "$script"
}

# cqlsh as the cassandra superuser inside the scylla container
cql() { provision::without_xtrace _cql "$1"; }
_cql() {
  local pass
  superuser_pass pass
  if [[ -z "$pass" ]]; then
    pass="cassandra"
  fi
  cqlsh_stdin "$pass" "$1"
}

# The same for a statement that holds a password: cqlsh's error can quote the statement
# Usage: cql_private STATEMENT   (with xtrace off)
cql_private() {
  local rc=0
  _cql "$1" 2>/dev/null || rc=$?
  (( rc == 0 )) || err "cqlsh failed with code ${rc} (1: no connection or login, 2: statement refused; its error is not shown, it can hold the password)"
  return "$rc"
}

# ============================================================================
# Show Credentials Mode
# ============================================================================
show_credentials() {
  local app_id="${1:-}"

  if [[ -n "$app_id" ]]; then
    local secret_name="${app_id}-cassandra"
    local app_namespace="${APP_NAMESPACE:-default}"

    if ! kubectl -n "$app_namespace" get secret "$secret_name" >/dev/null 2>&1; then
      err "Credentials secret '${secret_name}' not found in namespace '${app_namespace}'"
      err "Provision credentials first: tools/k3s/scylla.sh ${ENV_NAME} --provision-credentials ${app_id}"
      exit 1
    fi

    local points username password keyspace
    points=$(kubectl -n "$app_namespace" get secret "$secret_name" -o jsonpath='{.data.CASSANDRA_CONTACT_POINTS}' 2>/dev/null | base64 -d 2>/dev/null || true)
    username=$(kubectl -n "$app_namespace" get secret "$secret_name" -o jsonpath='{.data.CASSANDRA_USERNAME}' 2>/dev/null | base64 -d 2>/dev/null || true)
    password=$(kubectl -n "$app_namespace" get secret "$secret_name" -o jsonpath='{.data.CASSANDRA_PASSWORD}' 2>/dev/null | base64 -d 2>/dev/null || true)
    keyspace=$(kubectl -n "$app_namespace" get secret "$secret_name" -o jsonpath='{.data.CASSANDRA_KEYSPACE}' 2>/dev/null | base64 -d 2>/dev/null || true)

    if [[ -z "$username" || -z "$password" ]]; then
      err "Failed to retrieve credentials from secret '${secret_name}' in namespace '${app_namespace}'"
      exit 1
    fi

    echo "CASSANDRA_CONTACT_POINTS=${points:-$CONTACT_POINTS}"
    echo "CASSANDRA_USERNAME=${username}"
    echo "CASSANDRA_PASSWORD=${password}"
    echo "CASSANDRA_KEYSPACE=${keyspace}"
    echo ""
    echo "# Secret: ${secret_name} (namespace: ${app_namespace})"
    exit 0
  fi

  local pass
  superuser_pass pass
  if [[ -z "$pass" ]]; then
    err "Superuser secret ${SUPERUSER_SECRET} not found in namespace: $NAMESPACE_SCYLLA"
    err "Run provisioning first: tools/k3s/scylla.sh ${ENV_NAME}"
    exit 1
  fi
  echo "CASSANDRA_CONTACT_POINTS=${CONTACT_POINTS}"
  echo "CASSANDRA_USERNAME=cassandra"
  echo "CASSANDRA_PASSWORD=${pass}"
  echo ""
  echo "# Superuser. Secret: ${SUPERUSER_SECRET} (namespace: ${NAMESPACE_SCYLLA})"
  exit 0
}

if [[ "$SHOW_CREDENTIALS" == "true" ]]; then
  show_credentials "$SHOW_CREDENTIALS_APP_ID"
fi

# ============================================================================
# Show Resources Mode
# ============================================================================
show_resources() {
  require_cluster

  echo "=== ScyllaDB Resource Usage ==="
  echo ""
  echo "--- ScyllaCluster status ---"
  kubectl -n "$NAMESPACE_SCYLLA" get scyllacluster "$SCYLLA_CLUSTER_NAME" -o custom-columns=\
'NAME:.metadata.name,'\
'VERSION:.spec.version,'\
"MEMBERS:.status.racks.${SCYLLA_RACK}.members,"\
"READY:.status.racks.${SCYLLA_RACK}.readyMembers" 2>/dev/null || true
  echo ""
  echo "--- Current Resource Usage (kubectl top) ---"
  kubectl top pods -n "$NAMESPACE_SCYLLA" 2>/dev/null || echo "Metrics not available"
  echo ""
  echo "--- Pod Resource Requests/Limits ---"
  kubectl -n "$NAMESPACE_SCYLLA" get pods -l "scylla/cluster=${SCYLLA_CLUSTER_NAME}" -o custom-columns=\
'NAME:.metadata.name,'\
'CPU_REQ:.spec.containers[0].resources.requests.cpu,'\
'CPU_LIM:.spec.containers[0].resources.limits.cpu,'\
'MEM_REQ:.spec.containers[0].resources.requests.memory,'\
'MEM_LIM:.spec.containers[0].resources.limits.memory' 2>/dev/null || true
  echo ""
  echo "--- Storage ---"
  kubectl -n "$NAMESPACE_SCYLLA" get pvc -o wide 2>/dev/null || true
  kubectl get pv scylla-data-pv 2>/dev/null || true
  echo ""
  echo "--- Disk usage (nodetool) ---"
  kubectl -n "$NAMESPACE_SCYLLA" exec "$SCYLLA_POD" -c scylla -- nodetool status 2>/dev/null || true
  exit 0
}

if [[ "$SHOW_RESOURCES" == "true" ]]; then
  show_resources
fi

# ============================================================================
# Watch/Inspect Mode
# ============================================================================
watch_cluster() {
  local kind="${1:-help}"
  require_cluster

  case "$kind" in
    help|--help|-h)
      cat <<EOF
=== ScyllaDB Watch/Inspect Toolbox ===

Run one of:
  tools/k3s/scylla.sh ${ENV_NAME} --watch status       # nodetool status + info
  tools/k3s/scylla.sh ${ENV_NAME} --watch compactions  # nodetool compactionstats
  tools/k3s/scylla.sh ${ENV_NAME} --watch logs         # scylla logs (follow)

Useful one-liners:
  kubectl -n ${NAMESPACE_SCYLLA} get scyllacluster ${SCYLLA_CLUSTER_NAME} -o yaml | sed -n '/^status:/,\$p'
  kubectl -n ${NAMESPACE_SCYLLA} get pods -o wide
  kubectl -n ${NAMESPACE_SCYLLA} exec -it ${SCYLLA_POD} -c scylla -- cqlsh -u cassandra   # asks for the password
  Metrics endpoint:
    kubectl -n ${NAMESPACE_SCYLLA} exec ${SCYLLA_POD} -c scylla -- curl -s localhost:9180/metrics | head
EOF
      exit 0
      ;;
    status)
      kubectl -n "$NAMESPACE_SCYLLA" exec "$SCYLLA_POD" -c scylla -- nodetool status
      echo ""
      kubectl -n "$NAMESPACE_SCYLLA" exec "$SCYLLA_POD" -c scylla -- nodetool info || true
      ;;
    compactions)
      kubectl -n "$NAMESPACE_SCYLLA" exec "$SCYLLA_POD" -c scylla -- nodetool compactionstats
      ;;
    logs)
      kubectl -n "$NAMESPACE_SCYLLA" logs "$SCYLLA_POD" -c scylla -f --tail=200
      ;;
    *)
      err "Unknown watch kind: ${kind}"
      err "Run: tools/k3s/scylla.sh ${ENV_NAME} --watch help"
      exit 1
      ;;
  esac
  exit 0
}

if [[ "$WATCH" == "true" ]]; then
  watch_cluster "$WATCH_KIND"
fi

# ============================================================================
# Snapshot-Now Mode (backup primitive — called by the scylla-backup CronJob)
# ============================================================================
snapshot_now() {
  if [[ -n "$SCYLLA_STORAGE_CLASS" ]]; then
    err "--snapshot-now archives ${SCYLLA_DATA_DIR} on node ${SCYLLA_NODE} (the static PV);"
    err "with SCYLLA_STORAGE_CLASS=${SCYLLA_STORAGE_CLASS} the members' data is elsewhere. Use a per-member backup instead."
    exit 1
  fi
  require_cluster
  local tag
  tag="snap-$(date +%Y%m%d-%H%M%S)"

  log "=== Taking Scylla snapshot: ${tag} ==="

  info "nodetool snapshot -t ${tag}..."
  kubectl -n "$NAMESPACE_SCYLLA" exec "$SCYLLA_POD" -c scylla -- nodetool snapshot -t "$tag" || {
    err "nodetool snapshot failed"
    exit 1
  }

  # Tar the snapshot dirs from the host data dir to the staging dir. Snapshot
  # hardlinks live under <data>/data/<keyspace>/<table>/snapshots/<tag>/ on the
  # node's local PV, so a node-pinned Job with both hostPaths can archive them.
  info "Archiving snapshot to ${SCYLLA_BACKUP_DIR}/scylla-${tag}.tar.gz..."
  kubectl -n "$NAMESPACE_SCYLLA" delete job scylla-snapshot-archive --ignore-not-found=true >/dev/null 2>&1
  cat <<YAML | kubectl apply -f -
apiVersion: batch/v1
kind: Job
metadata:
  name: scylla-snapshot-archive
  namespace: ${NAMESPACE_SCYLLA}
spec:
  ttlSecondsAfterFinished: 3600
  template:
    spec:
      restartPolicy: Never
      nodeSelector:
        kubernetes.io/hostname: ${SCYLLA_NODE}
      containers:
        - name: archive
          image: alpine:3.20
          command:
            - sh
            - -c
            - |
              set -e
              cd /host/data
              dirs=\$(find . -type d -path '*/snapshots/${tag}')
              if [ -z "\$dirs" ]; then
                echo "No snapshot dirs found for tag ${tag}" >&2
                exit 1
              fi
              tar -czf /host/backups/scylla-${tag}.tar.gz \$dirs
              ls -lh /host/backups/scylla-${tag}.tar.gz
          securityContext:
            runAsUser: 0
          volumeMounts:
            - name: data
              mountPath: /host/data
              readOnly: true
            - name: backups
              mountPath: /host/backups
      volumes:
        - name: data
          hostPath:
            path: ${SCYLLA_DATA_DIR}
            type: Directory
        - name: backups
          hostPath:
            path: ${SCYLLA_BACKUP_DIR}
            type: DirectoryOrCreate
YAML
  if ! kubectl -n "$NAMESPACE_SCYLLA" wait --for=condition=complete job/scylla-snapshot-archive --timeout=600s; then
    err "Snapshot archive job did not complete; snapshot ${tag} left in place for inspection"
    kubectl -n "$NAMESPACE_SCYLLA" logs job/scylla-snapshot-archive --tail=50 || true
    exit 1
  fi
  kubectl -n "$NAMESPACE_SCYLLA" logs job/scylla-snapshot-archive --tail=5 || true

  info "Clearing on-disk snapshot ${tag}..."
  kubectl -n "$NAMESPACE_SCYLLA" exec "$SCYLLA_POD" -c scylla -- nodetool clearsnapshot -t "$tag" || \
    warn "clearsnapshot failed — clean up manually: nodetool clearsnapshot -t ${tag}"

  info "✓ Snapshot archived: ${SCYLLA_BACKUP_DIR}/scylla-${tag}.tar.gz (on node ${SCYLLA_NODE})"
  exit 0
}

if [[ "$SNAPSHOT_NOW" == "true" ]]; then
  snapshot_now
fi

# ============================================================================
# Provision Credentials Mode
# ============================================================================
ensure_superuser_secret() { provision::without_xtrace _ensure_superuser_secret; }
_ensure_superuser_secret() {
  # Rotate the default cassandra/cassandra superuser password into a secret. The Secret first, then the
  # role, and the Secret is never deleted: a change of the role can arrive late, after Scylla said that the
  # default password still works. So whatever fails or stops in between, the role has the default password
  # or the one in the Secret, and a re-run finishes the change.
  local secret="Secret ${NAMESPACE_SCYLLA}/${SUPERUSER_SECRET}" probe="SELECT release_version FROM system.local;"
  local live pass rc=0 quote="'"
  live=$(provision::read_live "$secret" -n "$NAMESPACE_SCYLLA" get secret "$SUPERUSER_SECRET" -o name) || exit 1

  if [[ -n "$live" ]]; then
    live=$(provision::read_live "$secret" -n "$NAMESPACE_SCYLLA" get secret "$SUPERUSER_SECRET" -o jsonpath='{.data.password}') || exit 1
    # The dot keeps a line break at the end, which cqlsh_stdin refuses.
    pass=$(printf '%s' "$live" | base64 -d 2>/dev/null && echo .) || pass="."
    pass=${pass%.}
    [[ -n "$pass" ]] || { err "${secret} has no readable password; nothing was changed in Scylla"; exit 1; }
    cqlsh_stdin "$pass" "$probe" >/dev/null 2>&1 || rc=$?
    (( rc != 0 )) || return 0
    if (( rc == 4 )); then
      err "The password in ${secret} has a line break, or a blank at an end: cqlsh cannot read it from a file. Nothing was changed in Scylla."
      exit 1
    fi
    cqlsh_stdin cassandra "$probe" >/dev/null 2>&1 || {
      err "Cannot log in to Scylla as cassandra, neither with the password in ${secret} nor with the default one; nothing was changed."
      err "  Re-run when Scylla answers. If it does, cassandra has a password that is not in the Secret: put the right one there."
      exit 1
    }
    info "cassandra still has the default password: giving it the one in ${secret}..."
  else
    info "Rotating default cassandra superuser password..."
    provision::random_base64 pass 24 || exit 1
    pass=${pass//\//_}; pass=${pass//+/-}
    cqlsh_stdin cassandra "$probe" >/dev/null 2>&1 || {
      err "Failed to rotate cassandra password (is PasswordAuthenticator active and the default password still in place?)"
      exit 1
    }
    printf '%s' "$pass" | kubectl -n "$NAMESPACE_SCYLLA" create secret generic "$SUPERUSER_SECRET" \
      --from-literal=username=cassandra --from-file=password=/dev/stdin 2>/dev/null || {
      err "Could not create ${secret} (kubectl's error is not shown, it can hold the password)"
      err "The password of cassandra was not changed: it is still the default one."
      exit 1
    }
  fi

  # A failed ALTER ROLE can still have arrived (a lost connection), so ask whether the new password works.
  if ! cqlsh_stdin cassandra "ALTER ROLE cassandra WITH PASSWORD = '${pass//$quote/$quote$quote}';" 2>/dev/null &&
     ! cqlsh_stdin "$pass" "$probe" >/dev/null 2>&1; then
    err "Failed to rotate cassandra password (cqlsh's error is not shown, it can hold the password)"
    err "  cassandra still has the default password, or already the one in ${secret}. Keep the Secret: a re-run finishes the change."
    exit 1
  fi
  info "✓ Superuser password rotated and stored in secret ${SUPERUSER_SECRET}"
}

provision_credentials() { provision::without_xtrace _provision_credentials "$@"; }
_provision_credentials() {
  local app_id="$1"
  local app_namespace="${APP_NAMESPACE:-default}"

  if [[ ! "$app_id" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]]; then
    err "Invalid app-id: ${app_id}"
    err "App ID must be lowercase alphanumeric with hyphens (e.g., 'myapp')"
    exit 1
  fi
  if [[ "$app_id" == cassandra ]]; then
    err "Invalid app-id: cassandra is the superuser, an application cannot have that role"
    exit 1
  fi

  log "=== Provisioning Cassandra credentials for application: ${app_id} ==="
  require_cluster

  # The keyspace cannot have more replicas than the datacenter has members: the live
  # ScyllaCluster's count (SCYLLA_MEMBERS when it cannot be read).
  local members=0 m
  for m in $(kubectl -n "$NAMESPACE_SCYLLA" get scyllacluster "$SCYLLA_CLUSTER_NAME" \
      -o jsonpath='{.spec.datacenter.racks[*].members}' 2>/dev/null || true); do
    [[ "$m" =~ ^[0-9]+$ ]] && members=$((members + m))
  done
  (( members > 0 )) || members="$SCYLLA_MEMBERS"
  if (( SCYLLA_RF > members )); then
    err "SCYLLA_RF=${SCYLLA_RF} is more than the ${members} member(s) of ScyllaCluster ${NAMESPACE_SCYLLA}/${SCYLLA_CLUSTER_NAME}"
    exit 1
  fi
  local app_username="${app_id//-/_}"
  local app_keyspace="${app_id//-/_}_journal"
  local app_password
  provision::random_base64 app_password 24 || exit 1
  app_password=${app_password//\//_}; app_password=${app_password//+/-}
  ensure_superuser_secret

  # The secret file is written first, under another name: a disk that is full or a folder that cannot be
  # written must not be found out after the old password stopped working. The name is this run's own (two
  # runs can work on one application) and no *.yaml; the file is removed however the run ends.
  local secrets_dir="$ENVS_ROOT/${ENV_NAME}/secrets.plain"
  # Outside the default namespace the file name carries the namespace: the same app id may
  # have credentials in several scopes' Scyllas.
  local secret_base="${app_id}-cassandra"
  if [[ "$NAMESPACE_SCYLLA" != "scylla" ]]; then
    secret_base="${app_id}-cassandra-${NAMESPACE_SCYLLA}"
  fi
  local secret_file="${secrets_dir}/${secret_base}.secret.yaml"
  local new_file
  local unchanged="nothing was changed for role '${app_username}' in Scylla"
  mkdir -p "$secrets_dir" || { err "Could not create ${secrets_dir}; ${unchanged}"; exit 1; }
  local password_yaml
  password_yaml=$(provision::yaml_value app_password) || { err "Could not write the password to ${secret_file}; ${unchanged}"; exit 1; }
  [[ ! -e "$secret_file" || ( -f "$secret_file" && -w "$secret_file" ) ]] || { err "Cannot write ${secret_file}; ${unchanged}"; exit 1; }
  new_file=$(mktemp "${secrets_dir}/.${secret_base}.XXXXXX") || { err "Could not write in ${secrets_dir}; ${unchanged}"; exit 1; }
  provision::_guard_add "$new_file"
  cat > "$new_file" <<YAML || { err "Could not write ${new_file}; ${unchanged}"; exit 1; }
apiVersion: v1
kind: Secret
metadata:
  name: ${app_id}-cassandra
  namespace: ${app_namespace}
type: Opaque
stringData:
  # Cassandra/Scylla contact points (in-cluster client service)
  CASSANDRA_CONTACT_POINTS: ${CONTACT_POINTS}

  # Cassandra role
  CASSANDRA_USERNAME: "${app_username}"

  # Cassandra password
  CASSANDRA_PASSWORD: ${password_yaml}

  # Journal keyspace (pre-created, NetworkTopologyStrategy rf=${SCYLLA_RF})
  CASSANDRA_KEYSPACE: ${app_keyspace}
YAML

  kubectl get ns "$app_namespace" >/dev/null 2>&1 || kubectl create ns "$app_namespace" || {
    err "No namespace ${app_namespace}; ${unchanged}"; exit 1; }

  # The role, the keyspace and the grant first, the password of a role that exists last: when one of them
  # fails, the password that the application uses is still the old one.
  info "Creating role '${app_username}' and keyspace '${app_keyspace}'..."
  local kept="The password of a role that existed is as it was, and so are the secret file and the Secret."
  cql_private "CREATE ROLE IF NOT EXISTS ${app_username} WITH PASSWORD = '${app_password}' AND LOGIN = true;" || {
    err "Failed to create role '${app_username}'. ${kept}"
    exit 1
  }

  # Explicit keyspace creation — do not rely on kafka-journal auto-create defaults.
  # Tablets are disabled: the 2025.1 tablets default drops LWT support, and the
  # kafka-journal clone-platform spike was validated against non-tablets keyspaces.
  # Replication per datacenter by name (SCYLLA_RF). An existing keyspace keeps its replication:
  # IF NOT EXISTS changes nothing (raising it needs ALTER KEYSPACE and a repair).
  cql "CREATE KEYSPACE IF NOT EXISTS ${app_keyspace} WITH replication = {'class': 'NetworkTopologyStrategy', '${SCYLLA_DC}': ${SCYLLA_RF}} AND TABLETS = {'enabled': false};" || {
    err "Failed to create keyspace '${app_keyspace}'. ${kept}"
    exit 1
  }
  cql "GRANT ALL PERMISSIONS ON KEYSPACE ${app_keyspace} TO ${app_username};" || {
    err "Failed to grant permissions on '${app_keyspace}' to '${app_username}'. ${kept}"
    exit 1
  }
  cql_private "ALTER ROLE ${app_username} WITH PASSWORD = '${app_password}';" || {
    err "Failed to set the password of role '${app_username}'. Nothing was written: the secret file and the Secret are as they were."
    err "  If the application cannot log in now (Scylla took the change, but its answer was lost), a re-run sets a new password."
    exit 1
  }

  info "✓ Role and keyspace created"

  # From here on the old password is gone, so a failure says so.
  local gone="Scylla has the new password of '${app_username}' already: the old one no longer works. A re-run sets a new one."
  # Copied, not moved: the file keeps the mode it has.
  cat "$new_file" > "$secret_file" || { err "Could not write ${secret_file}"; err "  ${gone}"; exit 1; }
  info "✓ Secret file created: ${secret_file}"

  info "Applying secret to Kubernetes..."
  # What this run wrote, not the secret file: another run may have replaced that by now.
  kubectl apply -f - <"$new_file" 2>/dev/null || {
    err "Failed to apply secret ${app_namespace}/${app_id}-cassandra to Kubernetes (kubectl's error is not shown, it can hold the password)"
    err "  ${gone}"
    exit 1
  }
  provision::_guard_drop "$new_file"
  info "✓ Secret applied to namespace: ${app_namespace}"

  echo ""
  info "=== Credentials Provisioned ==="
  info "Application ID:     ${app_id}"
  info "Role:               ${app_username}"
  info "Keyspace:           ${app_keyspace}"
  info "Secret name:        ${app_id}-cassandra"
  info "Secret namespace:   ${app_namespace}"
  info "Secret file:        ${secret_file}"
  info ""
  info "Contact points:     ${CONTACT_POINTS}"
  info ""
  info "Encrypt for git:    tools/sops/encrypt.sh ${ENV_NAME} ${secret_base}.secret.yaml"
  echo ""
  exit 0
}

if [[ "$PROVISION_CREDENTIALS" == "true" ]]; then
  provision_credentials "$APP_ID"
fi

log "Starting ScyllaDB provisioning for environment: ${ENV_NAME}"

# ============================================================================
# Phase 1: Scylla Operator
# ============================================================================
install_operator() {
  log "=== Phase 1: Scylla Operator ==="

  if [[ "$SKIP_OPERATOR" == "true" ]]; then
    info "Skipping operator installation (--skip-operator)"
    return 0
  fi

  # The operator's webhook needs cert-manager (installed by identity.sh)
  if ! kubectl get crd certificates.cert-manager.io >/dev/null 2>&1; then
    err "cert-manager CRDs not found — the Scylla operator webhook requires cert-manager."
    err "Run tools/k3s/identity.sh ${ENV_NAME} first."
    exit 1
  fi

  if [[ "$FORCE_CLEANUP" == "true" ]]; then
    info "Force cleanup requested - removing ScyllaCluster CR and operator"
    kubectl -n "$NAMESPACE_SCYLLA" delete scyllacluster "$SCYLLA_CLUSTER_NAME" --ignore-not-found=true --timeout=180s || true
    helm uninstall scylla-operator --namespace "$NAMESPACE_SCYLLA_OPERATOR" --ignore-not-found=true
    info "✓ Force cleanup completed"
  fi

  # CRD-existence guard for idempotency. A failed read must not lead to an upgrade.
  local crd operator
  crd=$(provision::read_live "CRD scyllaclusters.scylla.scylladb.com" get crd scyllaclusters.scylla.scylladb.com -o name) || exit 1
  operator=$(provision::read_live "Deployment ${NAMESPACE_SCYLLA_OPERATOR}/scylla-operator" \
    -n "$NAMESPACE_SCYLLA_OPERATOR" get deploy scylla-operator -o name) || exit 1
  if [[ -n "$crd" && -n "$operator" ]]; then
    info "Scylla operator already installed and CRDs present"
    return 0
  fi

  if ! helm repo list 2>/dev/null | grep -q '^scylla'; then
    helm repo add scylla https://scylla-operator-charts.storage.googleapis.com/stable
  fi
  helm repo update scylla >/dev/null

  info "Installing Scylla operator (chart ${SCYLLA_OPERATOR_VERSION})..."
  # replicas=1: single-node envs don't need operator HA, and the default of 2
  # wastes a pod on the pinned node
  helm upgrade --install scylla-operator scylla/scylla-operator \
    --namespace "$NAMESPACE_SCYLLA_OPERATOR" \
    --create-namespace \
    --version "$SCYLLA_OPERATOR_VERSION" \
    --set replicas=1 \
    --wait \
    --timeout 5m

  info "✓ Scylla operator installed"
}

install_operator

# ============================================================================
# Phase 2: Storage (static local PVs on the pinned node)
# ============================================================================
prepare_storage() {
  log "=== Phase 2: Storage ==="

  kubectl get ns "$NAMESPACE_SCYLLA" >/dev/null 2>&1 || kubectl create ns "$NAMESPACE_SCYLLA"

  # A storage class provisions one PVC per member: no host dirs, no StorageClass, no PV here.
  if [[ -n "$SCYLLA_STORAGE_CLASS" ]]; then
    info "Member volumes: PVCs of class ${SCYLLA_STORAGE_CLASS} (${SCYLLA_STORAGE_SIZE} each, SCYLLA_STORAGE_CLASS); no static PV"
    return 0
  fi

  # One-shot Job: create data + backup staging dirs on the target node
  info "Ensuring ${SCYLLA_DATA_DIR} and ${SCYLLA_BACKUP_DIR} exist on node ${SCYLLA_NODE}..."
  kubectl -n "$NAMESPACE_SCYLLA" delete job scylla-storage-init --ignore-not-found=true >/dev/null 2>&1
  cat <<YAML | kubectl apply -f -
apiVersion: batch/v1
kind: Job
metadata:
  name: scylla-storage-init
  namespace: ${NAMESPACE_SCYLLA}
spec:
  ttlSecondsAfterFinished: 600
  template:
    spec:
      restartPolicy: Never
      nodeSelector:
        kubernetes.io/hostname: ${SCYLLA_NODE}
      containers:
        - name: init
          image: busybox:1.36
          command: ["sh", "-c", "mkdir -p /host/data /host/backups && chown -R 999:999 /host/data && chmod 0770 /host/data && chmod 0770 /host/backups"]
          securityContext:
            runAsUser: 0
          volumeMounts:
            - name: host-data
              mountPath: /host/data
            - name: host-backups
              mountPath: /host/backups
      volumes:
        - name: host-data
          hostPath:
            path: ${SCYLLA_DATA_DIR}
            type: DirectoryOrCreate
        - name: host-backups
          hostPath:
            path: ${SCYLLA_BACKUP_DIR}
            type: DirectoryOrCreate
YAML
  kubectl -n "$NAMESPACE_SCYLLA" wait --for=condition=complete job/scylla-storage-init --timeout=120s || {
    err "Storage init job did not complete; check: kubectl -n ${NAMESPACE_SCYLLA} logs job/scylla-storage-init"
    exit 1
  }
  info "✓ Directories ready"

  # StorageClass + static PV (wan-models-pv pattern). claimRef pins the data PV
  # to the operator's deterministic PVC name so it cannot bind to another claim.
  # The snapshot staging PV/PVC is owned by the scylla-backup chart (storeback
  # pattern); --snapshot-now writes to the staging dir via hostPath directly.
  info "Applying StorageClass local-storage + PV scylla-data-pv..."
  cat <<YAML | kubectl apply -f -
---
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: local-storage
provisioner: kubernetes.io/no-provisioner
volumeBindingMode: WaitForFirstConsumer
reclaimPolicy: Retain
---
apiVersion: v1
kind: PersistentVolume
metadata:
  name: scylla-data-pv
spec:
  capacity:
    storage: ${SCYLLA_STORAGE_SIZE}
  accessModes:
    - ReadWriteOnce
  persistentVolumeReclaimPolicy: Retain
  storageClassName: local-storage
  claimRef:
    namespace: ${NAMESPACE_SCYLLA}
    name: ${DATA_PVC}
  local:
    path: ${SCYLLA_DATA_DIR}
  nodeAffinity:
    required:
      nodeSelectorTerms:
        - matchExpressions:
            - key: kubernetes.io/hostname
              operator: In
              values:
                - ${SCYLLA_NODE}
YAML
  info "✓ Static PV applied"
}

prepare_storage

# ============================================================================
# Phase 3: ScyllaCluster CR (single member)
# ============================================================================
create_scylla_cluster() {
  log "=== Phase 3: ScyllaCluster ==="

  # Storage and placement: the static PV pins the member to SCYLLA_NODE, a storage class
  # does not; in scope mode the members go to the scope's nodes, one per host.
  local rack_class="${SCYLLA_STORAGE_CLASS:-local-storage}" pin_node="" placement=""
  if [[ -z "$SCYLLA_STORAGE_CLASS" ]]; then
    pin_node="$SCYLLA_NODE"
  fi
  if [[ -n "$pin_node" || -n "$SCYLLA_SCOPE" ]]; then
    local anti=""
    if [[ -n "$SCYLLA_SCOPE" ]]; then
      anti="scylla/cluster=${SCYLLA_CLUSTER_NAME}"
    fi
    placement=$'\n'"        placement:"$'\n'"$(provision::scope_affinity_yaml 10 "$pin_node" "$SCYLLA_SCOPE" "$anti")"
    if [[ -n "$SCYLLA_SCOPE" ]]; then
      placement+=$'\n'"$(provision::scope_tolerations_yaml 10 "$SCYLLA_SCOPE")"
    fi
  fi

  info "Applying ScyllaCluster CR (${SCYLLA_IMAGE_TAG}, smp=${SCYLLA_SMP}, mem limit=${SCYLLA_MEMORY_LIMIT}, ${SCYLLA_MEMBERS} member(s))..."
  cat <<YAML | kubectl apply -f -
apiVersion: scylla.scylladb.com/v1
kind: ScyllaCluster
metadata:
  name: ${SCYLLA_CLUSTER_NAME}
  namespace: ${NAMESPACE_SCYLLA}
spec:
  version: ${SCYLLA_IMAGE_TAG}
  agentVersion: ${SCYLLA_AGENT_VERSION}
  repository: docker.io/scylladb/scylla
  developerMode: true
  # PasswordAuthenticator for per-app roles (see --provision-credentials)
  scyllaArgs: "--authenticator PasswordAuthenticator --authorizer CassandraAuthorizer"
  datacenter:
    name: ${SCYLLA_DC}
    racks:
      - name: ${SCYLLA_RACK}
        members: ${SCYLLA_MEMBERS}
        storage:
          storageClassName: ${rack_class}
          capacity: ${SCYLLA_STORAGE_SIZE}
        resources:
          requests:
            cpu: ${SCYLLA_CPU_REQUEST}
            memory: ${SCYLLA_MEMORY_REQUEST}
          limits:
            cpu: ${SCYLLA_SMP}
            memory: ${SCYLLA_MEMORY_LIMIT}${placement}
YAML

  info "Waiting for ScyllaCluster to be ready (timeout: 15 minutes)..."
  local ready=false
  for i in {1..90}; do
    local ready_members
    ready_members=$(kubectl -n "$NAMESPACE_SCYLLA" get scyllacluster "$SCYLLA_CLUSTER_NAME" \
      -o jsonpath="{.status.racks.${SCYLLA_RACK}.readyMembers}" 2>/dev/null || echo "0")
    if [[ "${ready_members:-0}" -ge "$SCYLLA_MEMBERS" ]]; then
      ready=true
      break
    fi
    if (( i % 3 == 0 )); then
      info "  readyMembers=${ready_members:-0} (${i}0s elapsed...)"
    fi
    sleep 10
  done

  if [[ "$ready" != "true" ]]; then
    warn "ScyllaCluster did not report ${SCYLLA_MEMBERS} ready member(s) in time"
    warn "Diagnostics:"
    kubectl -n "$NAMESPACE_SCYLLA" get scyllacluster "$SCYLLA_CLUSTER_NAME" -o yaml 2>/dev/null | sed -n '/^status:/,$p' || true
    kubectl -n "$NAMESPACE_SCYLLA" get pods 2>/dev/null || true
    kubectl -n "$NAMESPACE_SCYLLA" get events --sort-by='.lastTimestamp' 2>/dev/null | tail -15 || true
    warn "Continuing; the node may still be initializing."
    return 0
  fi

  info "✓ ScyllaCluster ready"
  kubectl -n "$NAMESPACE_SCYLLA" exec "$SCYLLA_POD" -c scylla -- nodetool status 2>/dev/null || true
}

create_scylla_cluster

# ============================================================================
# Phase 4: Metrics Service (Prometheus endpoint discovery)
# ============================================================================
create_metrics_service() {
  log "=== Phase 4: Metrics Service ==="

  # Plain Service with a named 'metrics' port — the discovery target for the
  # 'scylla' job in observability.sh extraScrapeConfigs (native Prometheus :9180).
  cat <<YAML | kubectl apply -f -
apiVersion: v1
kind: Service
metadata:
  name: scylla-metrics
  namespace: ${NAMESPACE_SCYLLA}
  labels:
    app: scylla-metrics
    component: monitoring
spec:
  selector:
    scylla/cluster: ${SCYLLA_CLUSTER_NAME}
  ports:
    - port: 9180
      targetPort: 9180
      name: metrics
YAML

  info "✓ scylla-metrics Service applied"
  info "  Metrics: http://scylla-metrics.${NAMESPACE_SCYLLA}.svc.cluster.local:9180/metrics"
  info "  (scraped by the 'scylla' job in observability.sh — rerun observability.sh after first install)"
}

create_metrics_service

# ============================================================================
# Phase 5: cassandra-web (interim CQL browser, pgweb pattern)
# ============================================================================
deploy_cassandra_web() {
  log "=== Phase 5: cassandra-web ==="

  if [[ "$SKIP_WEB" == "true" ]]; then
    info "Skipping cassandra-web installation (--skip-web)"
    return 0
  fi

  # One cassandra-web host per environment: a scope's Scylla would take it from the platform's.
  if [[ -n "$SCYLLA_SCOPE" && "$FORCE_WEB" != "true" ]]; then
    info "Scope ${SCYLLA_SCOPE}: skipping cassandra-web (it would take ${CASSANDRA_WEB_HOST:-cassandra.<env>}); --force-web deploys it"
    SKIP_WEB=true
    return 0
  fi

  if [[ -z "${CASSANDRA_WEB_HOST:-}" ]]; then
    warn "CASSANDRA_WEB_HOST not set (no HOSTNAME in env.properties) - skipping cassandra-web"
    return 0
  fi

  # Connects with the cassandra superuser (like pgweb) so all keyspaces are visible.
  # The secret exists once --provision-credentials has rotated the default password.
  if ! has_superuser_pass; then
    warn "Superuser secret ${SUPERUSER_SECRET} not found - run --provision-credentials once first; skipping cassandra-web"
    return 0
  fi

  cat <<YAML | kubectl apply -f -
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: cassandra-web
  namespace: ${NAMESPACE_SCYLLA}
  labels:
    app: cassandra-web
spec:
  replicas: 1
  selector:
    matchLabels:
      app: cassandra-web
  template:
    metadata:
      labels:
        app: cassandra-web
    spec:
      containers:
      - name: cassandra-web
        image: ${CASSANDRA_WEB_IMAGE}
        ports:
        - containerPort: 8083
          name: http
        env:
        - name: CASSANDRA_HOST
          value: "${SCYLLA_CLUSTER_NAME}-client.${NAMESPACE_SCYLLA}.svc.cluster.local"
        - name: CASSANDRA_PORT
          value: "9042"
        - name: CASSANDRA_USERNAME
          valueFrom:
            secretKeyRef:
              name: ${SUPERUSER_SECRET}
              key: username
        - name: CASSANDRA_PASSWORD
          valueFrom:
            secretKeyRef:
              name: ${SUPERUSER_SECRET}
              key: password
        - name: HOST_PORT
          value: ":8083"
        resources:
          requests:
            memory: "64Mi"
            cpu: "25m"
          limits:
            memory: "256Mi"
            cpu: "250m"
        readinessProbe:
          httpGet:
            path: /
            port: 8083
          initialDelaySeconds: 5
          periodSeconds: 10
---
apiVersion: v1
kind: Service
metadata:
  name: cassandra-web
  namespace: ${NAMESPACE_SCYLLA}
spec:
  selector:
    app: cassandra-web
  ports:
  - port: 8083
    targetPort: 8083
    name: http
YAML

  info "Waiting for cassandra-web deployment to be ready..."
  kubectl -n "$NAMESPACE_SCYLLA" rollout status deployment/cassandra-web --timeout=180s || true
  info "✓ cassandra-web deployed"
}

deploy_cassandra_web

# ============================================================================
# Phase 6: Pomerium ingress + route for cassandra-web
# ============================================================================
expose_cassandra_web() {
  log "=== Phase 6: cassandra-web ingress (Pomerium) ==="

  if [[ "$SKIP_WEB" == "true" || -z "${CASSANDRA_WEB_HOST:-}" ]]; then
    info "Skipping cassandra-web ingress"
    return 0
  fi

  if provision::cloudflare_read_token 2>/dev/null; then
    if provision::cloudflare_check_wildcard "$HOSTNAME" 2>/dev/null; then
      info "Wildcard DNS covers ${CASSANDRA_WEB_HOST}"
    else
      provision::cloudflare_ensure_dns_record "$CASSANDRA_WEB_HOST" "$EXTERNAL_IP" || \
        warn "Failed to create DNS record for ${CASSANDRA_WEB_HOST} (wildcard may cover it)"
    fi
  fi

  if [[ "${ENFORCE_POMERIUM}" != "true" ]]; then
    warn "ENFORCE_POMERIUM != true - refusing to expose cassandra-web without auth"
    return 0
  fi

  cat <<YAML | kubectl apply -f -
---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: cassandra-web-pomerium
  namespace: ${NAMESPACE_SSO}
  annotations:
    cert-manager.io/cluster-issuer: ${CLUSTER_ISSUER}
    cert-manager.io/common-name: ${CASSANDRA_WEB_HOST}
spec:
  ingressClassName: ${INGRESS_CLASS}
  tls:
  - hosts:
    - ${CASSANDRA_WEB_HOST}
    secretName: cassandra-web-pomerium-tls
  rules:
  - host: ${CASSANDRA_WEB_HOST}
    http:
      paths:
      - path: /
        pathType: Prefix
        backend:
          service:
            name: pomerium-proxy
            port:
              number: 80
YAML

  local from_url="https://${CASSANDRA_WEB_HOST}"
  local to_url="http://cassandra-web.${NAMESPACE_SCYLLA}.svc.cluster.local:8083"
  if provision::pomerium_routes_add "$from_url" "$to_url" "${NAMESPACE_SSO}" true true true; then
    info "✓ Pomerium route ensured: ${from_url} -> ${to_url}"
  else
    warn "Failed to ensure Pomerium route for ${from_url}"
  fi
}

expose_cassandra_web || true

# ============================================================================
# Summary
# ============================================================================
log "=== ScyllaDB provisioning complete ==="
info "Namespace:          ${NAMESPACE_SCYLLA}"
if (( SCYLLA_MEMBERS > 1 )); then
  info "Members:            ${SCYLLA_MEMBERS} (${SCYLLA_POD} ...; ${SCYLLA_IMAGE_TAG}, developerMode, smp=${SCYLLA_SMP})"
else
  info "Member:             ${SCYLLA_POD} (${SCYLLA_IMAGE_TAG}, developerMode, smp=${SCYLLA_SMP})"
fi
info "Contact points:     ${CONTACT_POINTS}"
if [[ -n "$SCYLLA_STORAGE_CLASS" ]]; then
  info "Data:               one PVC per member, class ${SCYLLA_STORAGE_CLASS}, ${SCYLLA_STORAGE_SIZE} (no --snapshot-now)"
else
  info "Data dir:           ${SCYLLA_DATA_DIR} on ${SCYLLA_NODE} (PV scylla-data-pv, ${SCYLLA_STORAGE_SIZE})"
  info "Backup staging:     ${SCYLLA_BACKUP_DIR} (rdiff→NAS via the 06:00 node cron)"
fi
if [[ -n "$SCYLLA_SCOPE" ]]; then
  info "Scope:              ${SCYLLA_SCOPE} (members on nodes ${SCOPE_LABEL_KEY}=${SCYLLA_SCOPE}, one per host)"
fi
if [[ "$SKIP_WEB" != "true" && -n "${CASSANDRA_WEB_HOST:-}" ]]; then
  info "cassandra-web:      https://${CASSANDRA_WEB_HOST} (GitHub OAuth via Pomerium)"
fi
info ""
info "Next steps:"
info "  tools/k3s/scylla.sh ${ENV_NAME} --watch status"
info "  tools/k3s/scylla.sh ${ENV_NAME} --provision-credentials <app-id>"
info "  tools/k3s/scylla.sh ${ENV_NAME} --snapshot-now"
info "  tools/k3s/observability.sh ${ENV_NAME}   # load scylla scrape job + kafka-journal alerts"
