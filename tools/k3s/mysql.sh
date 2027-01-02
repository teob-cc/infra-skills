#!/usr/bin/env bash
set -euo pipefail

# ============================================================================
# K3S MySQL Provisioning (Percona Operator for MySQL - PS)
# ============================================================================
# Provisions MySQL infrastructure using Percona Operator for MySQL (PS variant):
# 1. Percona PS Operator (MySQL operator)
# 2. Single-instance MySQL server (Percona Server 8.0)
# 3. mysqld-exporter for Prometheus metrics
# 4. Adminer web management tool
# 5. Pomerium integration for Adminer access
#
# Usage:
#   tools/k3s/mysql.sh <env-name> [options]
#
# Options:
#   --skip-operator          Skip operator installation (use existing)
#   --skip-adminer           Skip Adminer installation
#   --force-cleanup          Force cleanup of existing resources before installation
#   --show-credentials [app-id]  Display MySQL credentials and exit (app-id for app-specific creds)
#   --show-resources         Display current MySQL resource usage and exit
#   --watch [kind]           Watch/inspect a running cluster (kind: help|cluster|pods|events|logs|operator-logs|sql|exporter|services|pvc)
#   --provision-credentials <app-id>  Provision database credentials for an application
#   --dump-table <table>     Dump a specific table (use --database to specify database, --output to specify file)
#   --database <dbname>      Database name for dump-table (default: app)
#   --output <file>          Output file for dump-table (default: stdout)
# ============================================================================

REPO_ROOT="$(cd "$(dirname "$0")"/../.. && pwd)"
# shellcheck disable=SC1091
source "$REPO_ROOT/tools/provision-common.sh"
ENVS_ROOT=$(provision::envs_root)

# --- Parse arguments ---
if [[ -z "${1:-}" ]]; then
  echo "Usage: $0 <env-name> [--skip-operator] [--skip-adminer] [--force-cleanup] [--show-credentials [app-id]] [--show-resources] [--watch [kind]] [--provision-credentials <app-id>] [--dump-table <table> [--database <dbname>] [--output <file>]]" >&2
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

# Parse optional flags
SKIP_OPERATOR=false
SKIP_ADMINER=false
SHOW_CREDENTIALS=false
SHOW_RESOURCES=false
FORCE_CLEANUP=false
WATCH=false
WATCH_KIND="help"
PROVISION_CREDENTIALS=false
APP_ID=""
SHOW_CREDENTIALS_APP_ID=""
DUMP_TABLE=false
DUMP_TABLE_NAME=""
DUMP_DATABASE=""
DUMP_OUTPUT=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --skip-operator) SKIP_OPERATOR=true; shift ;;
    --skip-adminer) SKIP_ADMINER=true; shift ;;
    --force-cleanup) FORCE_CLEANUP=true; shift ;;
    --show-credentials)
      SHOW_CREDENTIALS=true
      if [[ -n "${2:-}" && "${2:-}" != --* ]]; then
        SHOW_CREDENTIALS_APP_ID="$2"
        shift 2
      else
        shift
      fi
      ;;
    --show-resources) SHOW_RESOURCES=true; shift ;;
    --watch)
      WATCH=true
      if [[ -n "${2:-}" && "${2:-}" != --* ]]; then
        WATCH_KIND="$2"
        shift 2
      else
        WATCH_KIND="help"
        shift
      fi
      ;;
    --provision-credentials)
      PROVISION_CREDENTIALS=true
      if [[ -z "${2:-}" ]]; then
        echo "ERROR: --provision-credentials requires an app-id argument" >&2
        exit 1
      fi
      APP_ID="$2"
      shift 2
      ;;
    --dump-table)
      DUMP_TABLE=true
      if [[ -z "${2:-}" ]]; then
        echo "ERROR: --dump-table requires a table name argument" >&2
        exit 1
      fi
      DUMP_TABLE_NAME="$2"
      shift 2
      ;;
    --database)
      if [[ -z "${2:-}" ]]; then
        echo "ERROR: --database requires a database name argument" >&2
        exit 1
      fi
      DUMP_DATABASE="$2"
      shift 2
      ;;
    --output)
      if [[ -z "${2:-}" ]]; then
        echo "ERROR: --output requires a file path argument" >&2
        exit 1
      fi
      DUMP_OUTPUT="$2"
      shift 2
      ;;
    *) echo "ERROR: Unknown option: $1" >&2; exit 1 ;;
  esac
done

# --- Validation ---
need() { command -v "$1" >/dev/null 2>&1 || { echo "Missing $1" >&2; exit 1; }; }
need kubectl
need helm
need jq
need yq

if ! provision::require_tools; then
  exit 1
fi

# Validate kubectl context matches environment
if ! provision::validate_kubectl_context; then
  exit 1
fi

# --- Logging helpers ---
log() { echo "[mysql] $*"; }
info() { echo "[mysql:info] $*"; }
warn() { echo "[mysql:warn] $*" >&2; }
err() { echo "[mysql:error] $*" >&2; }

# --- Config defaults ---
NAMESPACE_MYSQL="${NAMESPACE_MYSQL:-mysql}"
NAMESPACE_SSO="${NAMESPACE_SSO:-sso}"
: "${INGRESS_CLASS:=traefik}"
: "${CLUSTER_ISSUER:=letsencrypt-prod}"
: "${MYSQL_STORAGE_CLASS:=local-path}"
: "${MYSQL_STORAGE_SIZE:=50Gi}"
: "${ENFORCE_POMERIUM:=true}"
: "${MYSQL_IMAGE:=percona/percona-server:8.4.6-6.1}"

# Percona PS Operator settings
PERCONA_NAMESPACE="${PERCONA_NAMESPACE:-${NAMESPACE_MYSQL}}"
PERCONA_PS_OPERATOR_VERSION="${PERCONA_PS_OPERATOR_VERSION:-1.0.0}"

# MySQL cluster name
MYSQL_CLUSTER_NAME="${MYSQL_CLUSTER_NAME:-mysql-cluster}"

# Derive hosts from HOSTNAME if not provided
if [[ -n "${HOSTNAME:-}" ]]; then
  ADMINER_HOST="${ADMINER_HOST:-adminer.${HOSTNAME}}"
  info "Service host: ADMINER_HOST=${ADMINER_HOST}"
fi

# Validate required configuration
if [[ -z "${ADMINER_HOST:-}" ]] && [[ "$SKIP_ADMINER" != "true" ]]; then
  err "ADMINER_HOST is not set. Set HOSTNAME in env.properties or ADMINER_HOST explicitly."
  exit 1
fi

if [[ -z "${EXTERNAL_IP:-}" ]]; then
  err "EXTERNAL_IP is not set in env.properties"
  exit 1
fi

# ============================================================================
# Helper: Get MySQL root password from the cluster secret
# ============================================================================
get_mysql_root_password() {
  local namespace="$NAMESPACE_MYSQL"
  local secret_name="${MYSQL_CLUSTER_NAME}-secrets"

  if ! kubectl -n "$namespace" get secret "$secret_name" >/dev/null 2>&1; then
    return 1
  fi

  kubectl -n "$namespace" get secret "$secret_name" -o jsonpath='{.data.root}' 2>/dev/null | base64 -d 2>/dev/null || return 1
}

# Helper: Get MySQL pod name
get_mysql_pod() {
  local namespace="$NAMESPACE_MYSQL"
  kubectl -n "$namespace" get pods -l "app.kubernetes.io/instance=${MYSQL_CLUSTER_NAME},app.kubernetes.io/component=database" \
    -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || echo ""
}

# Helper: Get MySQL service host
get_mysql_host() {
  echo "${MYSQL_CLUSTER_NAME}-mysql.${NAMESPACE_MYSQL}.svc.cluster.local"
}

# Helper: run the mysql client as root inside the MySQL pod.
#   mysql_root <pod> [mysql args...]     SQL on stdin (keep secrets such as a new user's
#                                        password in the SQL on stdin, not in -e)
#   mysql_root_tty <pod>                 interactive session
# The root password never leaves the pod: the operator mounts the users secret at
# /etc/mysql/mysql-users-secret, and the in-pod shell reads it into MYSQL_PWD, so it is on no
# argv (neither kubectl's here nor mysql's in the container).
# shellcheck disable=SC2016  # expanded by the pod's shell
MYSQL_ROOT_SH='f=/etc/mysql/mysql-users-secret/root
[ -r "$f" ] || { echo "mysql_root: $f not readable in the pod" >&2; exit 1; }
MYSQL_PWD=$(cat "$f") && export MYSQL_PWD && exec mysql -uroot "$@"'
mysql_root() {
  local pod="$1"
  shift
  kubectl -n "$NAMESPACE_MYSQL" exec -i "$pod" -c mysql -- sh -c "$MYSQL_ROOT_SH" mysql "$@"
}
mysql_root_tty() {
  kubectl -n "$NAMESPACE_MYSQL" exec -it "$1" -c mysql -- sh -c "$MYSQL_ROOT_SH" mysql
}

# secret_manifest <namespace> <name> <key> <value> [<key> <value> ...]: prints an Opaque Secret. The
# whole manifest is built before anything is printed, and each value is decoded again and compared:
# a failed or cut encoding must not reach the cluster as an empty or another password. Returns 1
# then, and for an empty value. printf is a builtin, so no value is on a command line.
# (postgres.sh has the same helper.)
secret_manifest() {
  local out encoded
  printf -v out 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: %s\n  namespace: %s\ntype: Opaque\ndata:' "$2" "$1"
  shift 2
  while [[ $# -ge 2 ]]; do
    encoded=$(printf '%s' "$2" | base64 | tr -d '\n') || return 1
    # The dot shows a decoder that failed, and keeps a line break that the encoder added.
    [[ -n "$2" && "$(printf '%s' "$encoded" | base64 -d && printf .)" == "$2." ]] || return 1
    out+=$'\n'"  $1: ${encoded}"
    shift 2
  done
  printf '%s\n' "$out"
}

# Helper: apply Secret NAME in NAMESPACE_MYSQL from KEY VALUE pairs. The manifest goes to kubectl
# on stdin (--from-literal would put each value on kubectl's argv). kubectl's error stays hidden: when
# the API server refuses an update, it prints the patch with the values.
#   apply_mysql_secret NAME KEY VALUE [KEY VALUE ...]
apply_mysql_secret() {
  local manifest
  manifest=$(secret_manifest "$NAMESPACE_MYSQL" "$@") || {
    err "Could not build Secret ${NAMESPACE_MYSQL}/$1 (a value is empty or could not be encoded); it was not written"
    return 1
  }
  printf '%s\n' "$manifest" | kubectl apply -f - 2>/dev/null || {
    err "Could not write Secret ${NAMESPACE_MYSQL}/$1 (kubectl's error is not shown, it can hold the values)"
    return 1
  }
}

# live_mysql_pod: the name of the MySQL pod, empty when the API server says that there is none.
# Returns 1 when the pods cannot be read (get_mysql_pod gives an empty name for that too).
live_mysql_pod() {
  local pods
  # {.items[*]} and not {.items[0]}: the latter is an error on an empty list.
  pods=$(provision::read_live "the MySQL pods in ${NAMESPACE_MYSQL}" -n "$NAMESPACE_MYSQL" get pods \
    -l "app.kubernetes.io/instance=${MYSQL_CLUSTER_NAME},app.kubernetes.io/component=database" \
    -o jsonpath='{.items[*].metadata.name}') || return 1
  printf '%s' "${pods%% *}"
}

# ============================================================================
# Show Credentials Mode
# ============================================================================
show_credentials() {
  local app_id="${1:-}"
  local namespace="$NAMESPACE_MYSQL"

  if [[ -n "$app_id" ]]; then
    # App-specific credentials from <app-id>-db secret
    local secret_name="${app_id}-db"
    local app_namespace="${APP_NAMESPACE:-default}"

    if ! kubectl -n "$app_namespace" get secret "$secret_name" >/dev/null 2>&1; then
      err "Credentials secret '${secret_name}' not found in namespace '${app_namespace}'"
      err "Provision credentials first: tools/k3s/mysql.sh ${ENV_NAME} --provision-credentials ${app_id}"
      exit 1
    fi

    local username password host port dbname
    username=$(kubectl -n "$app_namespace" get secret "$secret_name" -o jsonpath='{.data.MYSQL_USERNAME}' 2>/dev/null | base64 -d 2>/dev/null || true)
    password=$(kubectl -n "$app_namespace" get secret "$secret_name" -o jsonpath='{.data.MYSQL_PASSWORD}' 2>/dev/null | base64 -d 2>/dev/null || true)
    host=$(kubectl -n "$app_namespace" get secret "$secret_name" -o jsonpath='{.data.MYSQL_HOST}' 2>/dev/null | base64 -d 2>/dev/null || true)
    port=$(kubectl -n "$app_namespace" get secret "$secret_name" -o jsonpath='{.data.MYSQL_PORT}' 2>/dev/null | base64 -d 2>/dev/null || true)
    dbname=$(kubectl -n "$app_namespace" get secret "$secret_name" -o jsonpath='{.data.MYSQL_DATABASE}' 2>/dev/null | base64 -d 2>/dev/null || true)

    if [[ -z "$username" || -z "$password" ]]; then
      err "Failed to retrieve credentials from secret '${secret_name}' in namespace '${app_namespace}'"
      exit 1
    fi

    echo "MYSQL_HOST=${host:-$(get_mysql_host)}"
    echo "MYSQL_PORT=${port:-3306}"
    echo "MYSQL_DATABASE=${dbname:-${app_id}}"
    echo "MYSQL_USERNAME=${username}"
    echo "MYSQL_PASSWORD=${password}"
    echo ""
    echo "# Connection string:"
    echo "MYSQL_URL=mysql://${username}:${password}@${host:-$(get_mysql_host)}:${port:-3306}/${dbname:-${app_id}}"
    echo ""
    echo "# Secret: ${secret_name} (namespace: ${app_namespace})"

    exit 0
  fi

  # Generic cluster credentials (root)
  local root_pass
  root_pass=$(get_mysql_root_password) || true

  if [[ -z "$root_pass" ]]; then
    err "MySQL root credentials secret not found in namespace: $namespace"
    err "Run provisioning first: tools/k3s/mysql.sh ${ENV_NAME}"
    exit 1
  fi

  local mysql_host
  mysql_host=$(get_mysql_host)

  echo "MYSQL_HOST=${mysql_host}"
  echo "MYSQL_PORT=3306"
  echo "MYSQL_DATABASE=mysql"
  echo "MYSQL_USERNAME=root"
  echo "MYSQL_PASSWORD=${root_pass}"
  echo ""
  echo "# Connection string:"
  echo "MYSQL_URL=mysql://root:${root_pass}@${mysql_host}:3306/mysql"

  exit 0
}

if [[ "$SHOW_CREDENTIALS" == "true" ]]; then
  show_credentials "$SHOW_CREDENTIALS_APP_ID"
fi

# ============================================================================
# Show Resources Mode
# ============================================================================
show_resources() {
  local namespace="$NAMESPACE_MYSQL"

  # Check if cluster exists
  if ! kubectl -n "$namespace" get perconaservermysql "$MYSQL_CLUSTER_NAME" >/dev/null 2>&1; then
    err "MySQL cluster not found in namespace: $namespace"
    err "Run provisioning first: tools/k3s/mysql.sh ${ENV_NAME}"
    exit 1
  fi

  echo "=== MySQL Resource Usage ==="
  echo ""

  # Get cluster spec resources
  echo "--- Configured Resources (from CR spec) ---"
  kubectl -n "$namespace" get perconaservermysql "$MYSQL_CLUSTER_NAME" -o jsonpath='{.spec.mysql.resources}' 2>/dev/null | jq . 2>/dev/null || echo "Unable to retrieve spec"
  echo ""

  # Get pod resource usage via kubectl top
  echo "--- Current Resource Usage (kubectl top) ---"
  if kubectl top pods -n "$namespace" -l "app.kubernetes.io/instance=${MYSQL_CLUSTER_NAME}" 2>/dev/null; then
    :
  else
    echo "Metrics not available (metrics-server may not be installed)"
  fi
  echo ""

  # Get pod resource requests/limits
  echo "--- Pod Resource Requests/Limits ---"
  kubectl -n "$namespace" get pods -l "app.kubernetes.io/instance=${MYSQL_CLUSTER_NAME}" -o custom-columns=\
'NAME:.metadata.name,'\
'CPU_REQ:.spec.containers[0].resources.requests.cpu,'\
'CPU_LIM:.spec.containers[0].resources.limits.cpu,'\
'MEM_REQ:.spec.containers[0].resources.requests.memory,'\
'MEM_LIM:.spec.containers[0].resources.limits.memory' 2>/dev/null || echo "Unable to retrieve pod resources"
  echo ""

  # Get storage usage
  echo "--- Storage Usage ---"
  kubectl -n "$namespace" get pvc -l "app.kubernetes.io/instance=${MYSQL_CLUSTER_NAME}" -o custom-columns=\
'NAME:.metadata.name,'\
'CAPACITY:.status.capacity.storage,'\
'STORAGE_CLASS:.spec.storageClassName' 2>/dev/null || echo "Unable to retrieve PVC info"
  echo ""

  # Get cluster status
  echo "--- Cluster Status ---"
  kubectl -n "$namespace" get perconaservermysql "$MYSQL_CLUSTER_NAME" -o custom-columns=\
'NAME:.metadata.name,'\
'STATE:.status.state,'\
'READY:.status.mysql.ready' 2>/dev/null || echo "Unable to retrieve cluster status"

  exit 0
}

if [[ "$SHOW_RESOURCES" == "true" ]]; then
  show_resources
fi

# ============================================================================
# Watch/Inspect Mode (Operational Helpers)
# ============================================================================
watch_cluster() {
  local kind="${1:-help}"
  local namespace="$NAMESPACE_MYSQL"

  if [[ "$kind" != "help" && "$kind" != "--help" && "$kind" != "-h" ]]; then
    if ! kubectl -n "$namespace" get perconaservermysql "$MYSQL_CLUSTER_NAME" >/dev/null 2>&1; then
      err "MySQL cluster not found in namespace: $namespace"
      err "Run provisioning first: tools/k3s/mysql.sh ${ENV_NAME}"
      exit 1
    fi
  fi

  case "$kind" in
    help|--help|-h)
      cat <<EOF
=== MySQL Watch/Inspect Toolbox (Percona Operator) ===

Run one of:
  tools/k3s/mysql.sh ${ENV_NAME} --watch cluster         # Cluster status changes (PerconaServerMySQL CR)
  tools/k3s/mysql.sh ${ENV_NAME} --watch pods            # Pod scheduling/restarts/ready changes
  tools/k3s/mysql.sh ${ENV_NAME} --watch events          # Namespace events stream
  tools/k3s/mysql.sh ${ENV_NAME} --watch logs            # MySQL instance logs (all pods)
  tools/k3s/mysql.sh ${ENV_NAME} --watch operator-logs   # Percona operator logs
  tools/k3s/mysql.sh ${ENV_NAME} --watch sql             # Open mysql CLI into primary
  tools/k3s/mysql.sh ${ENV_NAME} --watch exporter        # Port-forward mysqld-exporter metrics (9104)
  tools/k3s/mysql.sh ${ENV_NAME} --watch services        # Show services/endpoints/PVs/PVCs (snapshot)
  tools/k3s/mysql.sh ${ENV_NAME} --watch pvc             # Watch PVC/PV binding and usage (snapshot)

Useful one-liners (run manually, in separate terminals):
  kubectl -n ${namespace} get perconaservermysql ${MYSQL_CLUSTER_NAME} -o yaml | sed -n '/^status:/,\$p'
  kubectl -n ${namespace} get pods -l app.kubernetes.io/instance=${MYSQL_CLUSTER_NAME} -o wide
  kubectl -n ${namespace} describe pod -l app.kubernetes.io/instance=${MYSQL_CLUSTER_NAME} | sed -n '1,200p'
  kubectl -n ${namespace} logs -l app.kubernetes.io/instance=${MYSQL_CLUSTER_NAME} --all-containers --tail=200

SQL snippets (inside mysql):
  SELECT version();
  SHOW DATABASES;
  SHOW PROCESSLIST;
  SHOW GLOBAL STATUS;
  SHOW GLOBAL VARIABLES LIKE '%max_connections%';
  SELECT * FROM performance_schema.replication_group_members;
EOF
      exit 0
      ;;

    cluster)
      info "Watching Percona MySQL cluster status: ${namespace}/${MYSQL_CLUSTER_NAME}"
      kubectl -n "$namespace" get perconaservermysql "$MYSQL_CLUSTER_NAME" -w
      ;;

    pods)
      info "Watching MySQL pods: app.kubernetes.io/instance=${MYSQL_CLUSTER_NAME}"
      kubectl -n "$namespace" get pods -l "app.kubernetes.io/instance=${MYSQL_CLUSTER_NAME}" -w
      ;;

    events)
      info "Watching Kubernetes events in namespace: ${namespace}"
      kubectl -n "$namespace" get events --watch
      ;;

    logs)
      info "Tailing MySQL logs (all cluster pods)..."
      kubectl -n "$namespace" logs -l "app.kubernetes.io/instance=${MYSQL_CLUSTER_NAME},app.kubernetes.io/component=mysql" -f --tail=200 --all-containers
      ;;

    operator-logs)
      info "Tailing Percona PS operator logs in namespace: ${PERCONA_NAMESPACE}"
      kubectl -n "$PERCONA_NAMESPACE" logs deploy/ps-operator -f --tail=200
      ;;

    sql)
      local mysql_pod
      mysql_pod=$(get_mysql_pod)
      if [[ -z "$mysql_pod" ]]; then
        err "No MySQL pod found in cluster"
        exit 1
      fi

      local root_pass
      provision::xtrace_off
      root_pass=$(get_mysql_root_password) || true
      provision::xtrace_restore
      if ! provision::is_set root_pass; then
        err "Failed to retrieve MySQL root password"
        exit 1
      fi

      info "Opening mysql CLI as root in pod: ${mysql_pod}"
      mysql_root_tty "$mysql_pod"
      ;;

    exporter)
      if ! kubectl -n "$namespace" get svc mysql-exporter >/dev/null 2>&1; then
        err "Service not found: ${namespace}/mysql-exporter"
        err "If you just provisioned, re-run: tools/k3s/mysql.sh ${ENV_NAME}"
        exit 1
      fi
      info "Port-forwarding mysql-exporter to localhost:9104"
      info "Open: http://127.0.0.1:9104/metrics"
      kubectl -n "$namespace" port-forward svc/mysql-exporter 9104:9104
      ;;

    services)
      echo "=== Services / Endpoints (snapshot) ==="
      kubectl -n "$namespace" get svc -o wide
      echo ""
      kubectl -n "$namespace" get endpoints -o wide || true
      echo ""
      echo "=== Percona MySQL objects (snapshot) ==="
      kubectl -n "$namespace" get perconaservermysql 2>/dev/null || true
      ;;

    pvc)
      echo "=== PVCs (snapshot) ==="
      kubectl -n "$namespace" get pvc -o wide
      echo ""
      echo "=== PVs (snapshot) ==="
      kubectl get pv | (grep -E "mysql|${namespace}" || true)
      ;;

    *)
      err "Unknown watch kind: ${kind}"
      err "Run: tools/k3s/mysql.sh ${ENV_NAME} --watch help"
      exit 1
      ;;
  esac
}

if [[ "$WATCH" == "true" ]]; then
  watch_cluster "$WATCH_KIND"
fi

# ============================================================================
# Provision Credentials Mode
# ============================================================================
provision_credentials() {
  local app_id="$1"
  local namespace="$NAMESPACE_MYSQL"
  local app_namespace="${APP_NAMESPACE:-default}"

  # Validate app_id (alphanumeric and hyphens only, for safety)
  if [[ ! "$app_id" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]]; then
    err "Invalid app-id: ${app_id}"
    err "App ID must be lowercase alphanumeric with hyphens (e.g., 'my-app', 'evse')"
    exit 1
  fi

  log "=== Provisioning MySQL credentials for application: ${app_id} ==="

  # Check if cluster exists
  if ! kubectl -n "$namespace" get perconaservermysql "$MYSQL_CLUSTER_NAME" >/dev/null 2>&1; then
    err "MySQL cluster not found in namespace: $namespace"
    err "Run provisioning first: tools/k3s/mysql.sh ${ENV_NAME}"
    exit 1
  fi

  # Check cluster status
  local state
  state=$(kubectl -n "$namespace" get perconaservermysql "$MYSQL_CLUSTER_NAME" -o jsonpath='{.status.state}' 2>/dev/null || echo "Unknown")
  if [[ "$state" != "ready" ]]; then
    warn "MySQL cluster is not in ready state (state: ${state})"
    warn "Credentials provisioning may fail. Continue anyway? (y/N)"
    read -r response
    if [[ ! "$response" =~ ^[Yy]$ ]]; then
      exit 1
    fi
  fi

  # The root password itself stays in the pod (mysql_root); only its Secret has to be there.
  local root_secret
  root_secret=$(provision::read_live "Secret ${namespace}/${MYSQL_CLUSTER_NAME}-secrets" \
    -n "$namespace" get secret "${MYSQL_CLUSTER_NAME}-secrets" -o name) || exit 1
  if [[ -z "$root_secret" ]]; then
    err "MySQL root password not found"
    err "Run provisioning first: tools/k3s/mysql.sh ${ENV_NAME}"
    exit 1
  fi

  local mysql_host
  mysql_host=$(get_mysql_host)
  local mysql_port="3306"

  # Generate app credentials. No xtrace until they are in the cluster: it prints the password.
  provision::xtrace_off
  local app_username="${app_id}"
  local app_password first_password
  provision::random_base64 app_password 24 && provision::random_base64 first_password 24 || exit 1
  local app_database="${app_id}"
  # MySQL usernames are limited to 32 characters
  if [[ ${#app_username} -gt 32 ]]; then
    err "App ID '${app_id}' is too long for a MySQL username (max 32 characters)"
    exit 1
  fi

  info "Creating database user and database: ${app_username}/${app_database}"

  # Find a MySQL pod to execute commands
  local mysql_pod
  mysql_pod=$(live_mysql_pod) || exit 1

  if [[ -z "$mysql_pod" ]]; then
    err "No MySQL pod found in cluster"
    exit 1
  fi

  # The secret file is written first, under another name: a disk that is full or a folder that cannot be
  # written must not be found out after the old password stopped working. The name is this run's own (two
  # runs can work on one application) and no *.yaml; the file is removed however the run ends.
  local secrets_dir="$ENVS_ROOT/${ENV_NAME}/secrets.plain"
  local secret_file="${secrets_dir}/${app_id}-db.secret.yaml"
  local new_file

  mkdir -p "$secrets_dir" || { err "Could not create ${secrets_dir}; nothing was changed in MySQL"; exit 1; }
  local password_yaml
  password_yaml=$(provision::yaml_value app_password) || { err "Could not write the password to ${secret_file}; nothing was changed in MySQL"; exit 1; }
  [[ ! -e "$secret_file" || ( -f "$secret_file" && -w "$secret_file" ) ]] || { err "Cannot write ${secret_file}; nothing was changed in MySQL"; exit 1; }
  new_file=$(mktemp "${secrets_dir}/.${app_id}-db.XXXXXX") || { err "Could not write in ${secrets_dir}; nothing was changed in MySQL"; exit 1; }
  provision::_guard_add "$new_file"
  cat > "$new_file" <<YAML || { err "Could not write ${new_file}; nothing was changed in MySQL"; exit 1; }
apiVersion: v1
kind: Secret
metadata:
  name: ${app_id}-db
  namespace: ${app_namespace}
type: Opaque
stringData:
  # MySQL host
  MYSQL_HOST: ${mysql_host}

  # MySQL port
  MYSQL_PORT: "${mysql_port}"

  # MySQL database name
  MYSQL_DATABASE: "${app_database}"

  # MySQL username
  MYSQL_USERNAME: "${app_username}"

  # MySQL password
  MYSQL_PASSWORD: ${password_yaml}
YAML

  kubectl get ns "$app_namespace" >/dev/null 2>&1 || kubectl create ns "$app_namespace" || {
    err "No namespace ${app_namespace}; nothing was changed in MySQL"; exit 1; }

  # Create database and user
  info "Creating database '${app_database}' and user '${app_username}'..."

  # Create database if not exists
  printf '%s\n' "CREATE DATABASE IF NOT EXISTS \`${app_database}\`;" | mysql_root "$mysql_pod" || {
    err "Failed to create database"
    exit 1
  }

  # Create the user, grant, and set the password last: when the grant fails, the password that an
  # existing application uses is still the old one. A new user starts with a throwaway password: a
  # password history policy refuses ALTER USER with the one that CREATE USER has just set.
  # The new password is in the SQL, so the SQL goes in on stdin and mysql's error, which can quote it,
  # is hidden.
  printf '%s\n' "CREATE USER IF NOT EXISTS '${app_username}'@'%' IDENTIFIED BY '${first_password}'; GRANT ALL PRIVILEGES ON \`${app_database}\`.* TO '${app_username}'@'%'; FLUSH PRIVILEGES; ALTER USER '${app_username}'@'%' IDENTIFIED BY '${app_password}';" | mysql_root "$mysql_pod" 2>/dev/null || {
    err "Failed to create the database user, to grant its privileges or to set its password (mysql's error is not shown, it can quote the password)"
    err "  If the application cannot log in now (MySQL took the change, but its answer was lost), a re-run sets a new password."
    exit 1
  }

  info "Database and user created"

  # From here on the old password is gone, so a failure says so.
  local gone="MySQL has the new password of '${app_username}' already: the old one no longer works. A re-run sets a new one."
  # Copied, not moved: the file keeps the mode it has.
  cat "$new_file" > "$secret_file" || { err "Could not write ${secret_file}"; err "  ${gone}"; exit 1; }
  info "Secret file created: ${secret_file}"

  # Apply to kubectl
  info "Applying secret to Kubernetes..."
  # What this run wrote, not the secret file: another run may have replaced that by now.
  # kubectl's error can hold the password: a refused update prints the patch.
  kubectl apply -f - <"$new_file" 2>/dev/null || {
    err "Failed to apply secret ${app_namespace}/${app_id}-db to Kubernetes (kubectl's error is not shown, it can hold the password)"
    err "  ${gone}"
    exit 1
  }
  provision::_guard_drop "$new_file"

  provision::xtrace_restore

  info "Secret applied to namespace: ${app_namespace}"

  # Output summary
  echo ""
  info "=== Credentials Provisioned ==="
  info "Application ID:     ${app_id}"
  info "Database:           ${app_database}"
  info "Username:           ${app_username}"
  info "Secret name:        ${app_id}-db"
  info "Secret namespace:   ${app_namespace}"
  info "Secret file:        ${secret_file}"
  info ""
  info "Connection details:"
  info "  Host:             ${mysql_host}"
  info "  Port:             ${mysql_port}"
  info "  Database:         ${app_database}"
  info "  Username:         ${app_username}"
  info ""
  info "Secret fields:"
  info "  MYSQL_HOST"
  info "  MYSQL_PORT"
  info "  MYSQL_DATABASE"
  info "  MYSQL_USERNAME"
  info "  MYSQL_PASSWORD"
  echo ""

  exit 0
}

if [[ "$PROVISION_CREDENTIALS" == "true" ]]; then
  provision_credentials "$APP_ID"
fi

# ============================================================================
# Dump Table Mode
# ============================================================================
# Without xtrace: it prints the root password.
dump_table() { provision::without_xtrace _dump_table "$@"; }
_dump_table() {
  local table_name="$1"
  local database="${2:-app}"
  local output_file="${3:-}"
  local namespace="$NAMESPACE_MYSQL"

  log "=== Dumping MySQL table: ${database}.${table_name} ==="

  # Check if cluster exists
  if ! kubectl -n "$namespace" get perconaservermysql "$MYSQL_CLUSTER_NAME" >/dev/null 2>&1; then
    err "MySQL cluster not found in namespace: $namespace"
    err "Run provisioning first: tools/k3s/mysql.sh ${ENV_NAME}"
    exit 1
  fi

  # Find a MySQL pod
  local mysql_pod
  mysql_pod=$(get_mysql_pod)

  if [[ -z "$mysql_pod" ]]; then
    err "No MySQL pod found in cluster"
    exit 1
  fi

  # Get root credentials
  local root_pass
  root_pass=$(get_mysql_root_password) || true
  if [[ -z "$root_pass" ]]; then
    err "Failed to retrieve MySQL root password"
    exit 1
  fi

  info "Using root credentials for dump"

  # Verify table exists
  info "Verifying table exists: ${database}.${table_name}"
  if ! mysql_root "$mysql_pod" -N -e "SELECT 1 FROM information_schema.tables WHERE table_schema = '${database}' AND table_name = '${table_name}'" </dev/null | grep -q 1; then
    err "Table '${table_name}' not found in database '${database}'"
    err "Available tables:"
    mysql_root "$mysql_pod" -e "SHOW TABLES FROM \`${database}\`" </dev/null 2>/dev/null || true
    exit 1
  fi

  info "Dumping table: ${database}.${table_name}"
  info "Pod: ${mysql_pod}"

  # Password goes over stdin into MYSQL_PWD inside the pod, never on an argv (INFRA-36)
  # Perform the dump
  if [[ -n "$output_file" ]]; then
    info "Output file: ${output_file}"
    kubectl -n "$namespace" exec -i "$mysql_pod" -- sh -c 'IFS= read -r MYSQL_PWD; export MYSQL_PWD; exec mysqldump "$@"' mysqldump -uroot "$database" "$table_name" --no-create-db --skip-lock-tables <<< "$root_pass" > "$output_file" || {
      err "Failed to dump table"
      exit 1
    }
    info "Table dumped to: ${output_file}"
  else
    info "Dumping to stdout..."
    kubectl -n "$namespace" exec -i "$mysql_pod" -- sh -c 'IFS= read -r MYSQL_PWD; export MYSQL_PWD; exec mysqldump "$@"' mysqldump -uroot "$database" "$table_name" --no-create-db --skip-lock-tables <<< "$root_pass" || {
      err "Failed to dump table"
      exit 1
    }
  fi

  exit 0
}

if [[ "$DUMP_TABLE" == "true" ]]; then
  if [[ -z "$DUMP_TABLE_NAME" ]]; then
    err "--dump-table requires a table name"
    exit 1
  fi
  dump_table "$DUMP_TABLE_NAME" "${DUMP_DATABASE:-app}" "$DUMP_OUTPUT"
fi

log "Starting MySQL provisioning for environment: ${ENV_NAME}"

# ============================================================================
# Phase 0: DNS Management
# ============================================================================
ensure_dns_records() {
  log "=== Phase 0: DNS Management ==="

  if ! provision::cloudflare_read_token 2>/dev/null; then
    warn "Cloudflare API token not found. Skipping DNS record creation."
    warn "DNS records must be created manually or via other means."
    return 0
  fi

  # If wildcard exists for env, skip specific record
  if [[ -n "${HOSTNAME:-}" ]] && provision::cloudflare_check_wildcard "$HOSTNAME"; then
    info "Wildcard DNS record found: ${WILDCARD_PATTERN} -> ${WILDCARD_IP}"
    info "Wildcard covers Adminer access - skipping individual record creation"
  else
    # Create DNS record for Adminer
    if [[ -n "${ADMINER_HOST:-}" ]]; then
      provision::cloudflare_ensure_dns_record "$ADMINER_HOST" "$EXTERNAL_IP" || \
        warn "Failed to create DNS record for $ADMINER_HOST"
    fi
  fi

  info "DNS records ensured"
}

ensure_dns_records

# ============================================================================
# Phase 1: Install Percona PS Operator
# ============================================================================
install_percona_operator() {
  log "=== Phase 1: Percona PS Operator ==="

  if [[ "$SKIP_OPERATOR" == "true" ]]; then
    info "Skipping operator installation (--skip-operator)"
    return 0
  fi

  # Force cleanup if requested
  if [[ "$FORCE_CLEANUP" == "true" ]]; then
    info "Force cleanup requested - removing existing operator resources"
    # --ignore-not-found: nothing to remove is fine; a failed removal stops here (set -e).
    helm uninstall ps-operator --namespace "$PERCONA_NAMESPACE" --ignore-not-found=true
    info "Force cleanup completed"
  fi

  # Already there? The Deployment decides; the install below runs only once the API server has said
  # that there is none.
  local live_operator live_crd
  live_operator=$(provision::read_live "Deployment ${PERCONA_NAMESPACE}/ps-operator" \
    -n "$PERCONA_NAMESPACE" get deploy ps-operator -o name) || exit 1
  if [[ -n "$live_operator" ]]; then
    info "Percona PS operator already installed"
    return 0
  fi
  live_crd=$(provision::read_live "CRD perconaservermysqls.ps.percona.com" get crd perconaservermysqls.ps.percona.com -o name) || exit 1
  if [[ -n "$live_crd" ]]; then
    warn "Percona PS CRDs exist but operator deployment not found"
    warn "This might indicate an incomplete installation"
  fi

  # Add Helm repo
  if ! helm repo list 2>/dev/null | grep -q percona; then
    helm repo add percona https://percona.github.io/percona-helm-charts/
  fi
  helm repo update

  # Install Percona PS operator
  info "Installing Percona PS operator v${PERCONA_PS_OPERATOR_VERSION}..."
  # disableTelemetry: the operator otherwise reports to Percona's version service
  # (check.percona.com:443) on a loop, even with upgradeOptions unset. Changing it
  # restarts only the operator pod, not MySQL.
  helm upgrade --install ps-operator percona/ps-operator \
    --namespace "$PERCONA_NAMESPACE" \
    --create-namespace \
    --version "$PERCONA_PS_OPERATOR_VERSION" \
    --set disableTelemetry=true \
    --wait \
    --timeout 5m

  # Wait for operator to be ready
  info "Waiting for Percona PS operator to be ready..."
  kubectl -n "$PERCONA_NAMESPACE" rollout status deployment/ps-operator --timeout=120s

  info "Percona PS operator installed"
}

install_percona_operator

# ============================================================================
# Phase 2: Create MySQL Instance
# ============================================================================
# Set once the cluster was seen in state ready; the exporter phase must then succeed.
MYSQL_READY=false

create_mysql_instance() {
  log "=== Phase 2: MySQL Instance ==="

  # Create namespace
  kubectl get ns "$NAMESPACE_MYSQL" >/dev/null 2>&1 || kubectl create ns "$NAMESPACE_MYSQL"

  # Check if cluster already exists. For a new one this writes fresh passwords, unless its Secret is there.
  local live_cluster
  live_cluster=$(provision::read_live "PerconaServerMySQL ${NAMESPACE_MYSQL}/${MYSQL_CLUSTER_NAME}" \
    -n "$NAMESPACE_MYSQL" get perconaservermysql "$MYSQL_CLUSTER_NAME" -o name) || exit 1
  if [[ -n "$live_cluster" ]]; then
    info "MySQL cluster already exists"

    # Check cluster status
    local state
    state=$(kubectl -n "$NAMESPACE_MYSQL" get perconaservermysql "$MYSQL_CLUSTER_NAME" -o jsonpath='{.status.state}' 2>/dev/null || echo "Unknown")
    info "Cluster state: ${state}"

    if [[ "$state" == "ready" ]]; then
      info "MySQL cluster is ready"
      MYSQL_READY=true
      return 0
    else
      info "Waiting for cluster to become ready..."
    fi
  else
    # Generate all required passwords upfront to avoid partial internal secret
    # The operator copies these to internal-<cluster> secret on first init.
    # If only root is provided, the internal secret gets partially populated and
    # the bootstrap sidecar fails (missing operator/heartbeat keys). The operator
    # auto-generates missing keys in secretsName but does NOT re-sync to internal secret.
    # A Secret without its cluster is kept: a run that stopped between the two left it, or the cluster
    # was deleted and its volume still has these passwords. Only the names of its keys are read.
    local live_secret k missing=''
    live_secret=$(provision::read_live "Secret ${NAMESPACE_MYSQL}/${MYSQL_CLUSTER_NAME}-secrets" \
      -n "$NAMESPACE_MYSQL" get secret "${MYSQL_CLUSTER_NAME}-secrets" \
      -o go-template='{{.metadata.name}}:{{range $k, $v := .data}}{{if $v}} {{$k}}{{end}}{{end}} ') || exit 1
    if [[ -n "$live_secret" ]]; then
      for k in root operator monitor replication orchestrator heartbeat xtrabackup; do
        [[ "$live_secret" == *" $k "* ]] || missing+=" $k"
      done
      if [[ -n "$missing" ]]; then
        err "Secret ${NAMESPACE_MYSQL}/${MYSQL_CLUSTER_NAME}-secrets is there without the cluster, and lacks:${missing}"
        err "The cluster does not start with a part of them, and this script does not overwrite the others."
        err "Add the missing keys, or delete the Secret when no data needs its passwords; then re-run."
        exit 1
      fi
      info "Secret ${MYSQL_CLUSTER_NAME}-secrets is already there: the new cluster gets its passwords"
    else
      info "Generating MySQL credentials (all required keys)..."
      provision::xtrace_off
      local root_pass pass extra=()
      provision::random_base64 root_pass 24 || exit 1
      for k in operator monitor replication orchestrator heartbeat xtrabackup; do
        provision::random_base64 pass 24 || exit 1
        extra+=("$k" "$pass")
      done
      apply_mysql_secret "${MYSQL_CLUSTER_NAME}-secrets" root "$root_pass" "${extra[@]}"
      provision::xtrace_restore
    fi

    # Create the MySQL cluster
    info "Creating single-instance MySQL cluster..."
    cat <<YAML | kubectl apply -f -
apiVersion: ps.percona.com/v1
kind: PerconaServerMySQL
metadata:
  name: ${MYSQL_CLUSTER_NAME}
  namespace: ${NAMESPACE_MYSQL}
  finalizers:
    - percona.com/delete-mysql-pods-in-order
spec:
  crVersion: "${PERCONA_PS_OPERATOR_VERSION}"
  secretsName: ${MYSQL_CLUSTER_NAME}-secrets

  toolkit:
    image: percona/percona-toolkit:3.7.0-2

  unsafeFlags:
    mysqlSize: true
    proxy: true
    orchestratorSize: true

  mysql:
    clusterType: async
    autoRecovery: true
    size: 1
    image: ${MYSQL_IMAGE}
    resources:
      requests:
        memory: "1Gi"
        cpu: "500m"
      limits:
        memory: "2Gi"
        cpu: "2000m"
    volumeSpec:
      persistentVolumeClaim:
        storageClassName: ${MYSQL_STORAGE_CLASS}
        resources:
          requests:
            storage: ${MYSQL_STORAGE_SIZE}
    configuration: |
      [mysqld]
      max_connections=100
      innodb_buffer_pool_size=256M
      innodb_log_file_size=256M
      innodb_flush_log_at_trx_commit=2
      innodb_flush_method=O_DIRECT
      character-set-server=utf8mb4
      collation-server=utf8mb4_unicode_ci
      mysql-native-password=ON
      sql_mode=STRICT_TRANS_TABLES,NO_ZERO_IN_DATE,NO_ZERO_DATE,ERROR_FOR_DIVISION_BY_ZERO,NO_ENGINE_SUBSTITUTION
      slow_query_log=ON
      long_query_time=1
      gtid_mode=OFF
      enforce_gtid_consistency=OFF

  orchestrator:
    enabled: true
    size: 1
    image: percona/percona-orchestrator:3.2.6-18
    resources:
      requests:
        memory: "128Mi"
        cpu: "100m"
      limits:
        memory: "256Mi"
        cpu: "500m"

  proxy:
    haproxy:
      enabled: false
      image: percona/haproxy:2.8.12
      size: 1
    router:
      enabled: false
      image: percona/percona-mysql-router:8.4.6
      size: 1

  backup:
    enabled: false
    image: percona/percona-xtrabackup:8.4.0-3
YAML
  fi

  # Wait for cluster to be ready (1 minute timeout)
  info "Waiting for MySQL cluster to be ready (timeout: 1 minute)..."
  local ready=false
  for i in {1..6}; do
    local state
    state=$(kubectl -n "$NAMESPACE_MYSQL" get perconaservermysql "$MYSQL_CLUSTER_NAME" -o jsonpath='{.status.state}' 2>/dev/null || echo "Unknown")

    if [[ "$state" == "ready" ]]; then
      ready=true
      break
    fi

    info "  Cluster status: state=${state} (${i}0s elapsed...)"
    sleep 10
  done

  if [[ "$ready" != "true" ]]; then
    # The loop shows a failed read as "Unknown". Not ready yet may go on to Adminer; a cluster that
    # cannot be read, or is gone, may not.
    live_cluster=$(provision::read_live "PerconaServerMySQL ${NAMESPACE_MYSQL}/${MYSQL_CLUSTER_NAME}" \
      -n "$NAMESPACE_MYSQL" get perconaservermysql "$MYSQL_CLUSTER_NAME" -o name) || exit 1
    [[ -n "$live_cluster" ]] || {
      err "PerconaServerMySQL ${NAMESPACE_MYSQL}/${MYSQL_CLUSTER_NAME} is not there after it was applied"
      exit 1
    }
    warn "MySQL cluster did not become ready within 1 minute"
    warn ""
    warn "Diagnostic information:"
    warn "--- Cluster Status ---"
    kubectl -n "$NAMESPACE_MYSQL" get perconaservermysql "$MYSQL_CLUSTER_NAME" -o yaml 2>/dev/null | grep -A 20 "status:" || true
    warn ""
    warn "--- Pod Status ---"
    kubectl -n "$NAMESPACE_MYSQL" get pods -l "app.kubernetes.io/instance=${MYSQL_CLUSTER_NAME}" 2>/dev/null || true
    warn ""
    warn "--- Recent Events ---"
    kubectl -n "$NAMESPACE_MYSQL" get events --sort-by='.lastTimestamp' 2>/dev/null | tail -20 || true
    warn ""
    warn "If pod is in CrashLoopBackOff due to missing keys in internal secret, run:"
    warn "  kubectl -n $NAMESPACE_MYSQL delete secret internal-${MYSQL_CLUSTER_NAME}"
    warn "  kubectl -n $NAMESPACE_MYSQL delete pvc datadir-${MYSQL_CLUSTER_NAME}-mysql-0"
    warn "  kubectl -n $NAMESPACE_MYSQL delete pod ${MYSQL_CLUSTER_NAME}-mysql-0 --force --grace-period=0"
    warn "  kubectl -n $NAMESPACE_MYSQL delete pod ${MYSQL_CLUSTER_NAME}-orc-0"
    warn ""
    warn "Monitor with: kubectl -n $NAMESPACE_MYSQL get perconaservermysql $MYSQL_CLUSTER_NAME -w"
    # Don't return 1 - allow script to continue for Adminer setup
    return 0
  fi

  info "MySQL cluster is ready"
  MYSQL_READY=true
}

create_mysql_instance

# ============================================================================
# Phase 3: Deploy MySQL Exporter for Prometheus Metrics
# ============================================================================
# plain_password <value>: true when it means the same between quotes in SQL and bare in .my.cnf.
# The C locale keeps accented letters out of A-Z.
plain_password() {
  local LC_ALL=C
  [[ "$1" =~ ^[A-Za-z0-9+/=_.:@~-]+$ ]]
}

# exporter_login <pod>: tries the password on stdin for the MySQL user 'exporter'. Returns 0 when
# MySQL accepts it, 1 on "access denied" (another password, or no such user), and 2, after an error,
# when it cannot tell. The password is in no argument; of mysql's error only the number is shown.
exporter_login() {
  local out
  # shellcheck disable=SC2016  # expanded by the pod's shell
  out=$(kubectl -n "$NAMESPACE_MYSQL" exec -i "$1" -c mysql -- sh -c \
    'IFS= read -r MYSQL_PWD && export MYSQL_PWD && exec mysql -uexporter -e "SELECT 1"' 2>&1 >/dev/null) && return 0
  case "$out" in
    *'ERROR 1045 '*) return 1 ;;
    *'ERROR 1203 '*|*'ERROR 1226 '*) return 0 ;;   # its connections are used up: checked after the password
  esac
  [[ "$out" =~ ERROR\ [0-9]+ ]] && out="mysql: ${BASH_REMATCH[0]}" || out="no answer from mysql"
  err "Could not find out whether the MySQL user 'exporter' has the password of its Secret (${out})."
  err "ERROR 3118: the account is locked; unlock it (ALTER USER 'exporter'@'%' ACCOUNT UNLOCK) and re-run."
  err "ERROR 1862: its password has expired; delete Secret ${NAMESPACE_MYSQL}/mysql-exporter-credentials to get a new one, and re-run."
  err "Otherwise re-run when MySQL answers."
  return 2
}

deploy_mysql_exporter() {
  log "=== Phase 3: MySQL Exporter Deployment ==="

  # mysql_root needs the cluster's Secret in the pod; here it only has to be there.
  local root_secret
  root_secret=$(provision::read_live "Secret ${NAMESPACE_MYSQL}/${MYSQL_CLUSTER_NAME}-secrets" \
    -n "$NAMESPACE_MYSQL" get secret "${MYSQL_CLUSTER_NAME}-secrets" -o name) || exit 1
  if [[ -z "$root_secret" ]]; then
    warn "MySQL root credentials not found - skipping mysqld-exporter deployment"
    warn "Run provisioning again after cluster is ready"
    return 0
  fi

  local mysql_pod mysql_host my_cnf_checksum
  mysql_pod=$(live_mysql_pod) || exit 1
  if [[ -z "$mysql_pod" ]]; then
    warn "No MySQL pod found - skipping exporter user creation"
    return 0
  fi

  mysql_host=$(get_mysql_host) && [[ -n "$mysql_host" ]] || {
    err "Could not tell the host name of the MySQL service; nothing was changed"
    exit 1
  }

  # The order is user, Secret, Deployment, and a failure stops there, so a rerun converges: with a
  # Secret the user gets that password unless it has it, without one both get a new one.
  # No xtrace from here to the restore below: it prints the password.
  provision::xtrace_off
  # The Secret's password when there is a Secret; a new one only when the API server says that there
  # is none. The name comes with the field, because a missing field reads as empty too.
  local exporter_pass live_exporter login=1 sql=""
  live_exporter=$(provision::read_live "Secret ${NAMESPACE_MYSQL}/mysql-exporter-credentials" \
    -n "$NAMESPACE_MYSQL" get secret mysql-exporter-credentials \
    -o jsonpath='{.metadata.name}/{.data.MYSQL_PASSWORD}' 2>/dev/null) || {
    err "Could not read Secret ${NAMESPACE_MYSQL}/mysql-exporter-credentials (kubectl's error is not shown, it can hold the password)."
    err "Nothing was changed; re-run when the cluster answers."
    exit 1
  }
  if [[ -n "$live_exporter" ]]; then
    exporter_pass=$(printf '%s' "${live_exporter#*/}" | base64 -d) || {
      err "MYSQL_PASSWORD in Secret ${NAMESPACE_MYSQL}/mysql-exporter-credentials is not base64; nothing was changed"
      exit 1
    }
    # This script always writes the field, so someone changed the Secret. Its .my.cnf may still hold
    # the password that the running exporter uses: do not replace that behind the operator's back.
    [[ -n "$exporter_pass" ]] || {
      err "Secret ${NAMESPACE_MYSQL}/mysql-exporter-credentials is there but has no MYSQL_PASSWORD; nothing was changed"
      err "Put the exporter's password back in it (the one in its .my.cnf), or delete the Secret to get a new password, and re-run."
      exit 1
    }
    # The value goes into quoted SQL and into .my.cnf, and the shell drops a line break at its end.
    # Only a value that arrives unchanged in both is used: encoded again it must be the Secret's.
    if [[ "$(printf '%s' "$exporter_pass" | base64 | tr -d '\n')" != "${live_exporter#*/}" ]] || ! plain_password "$exporter_pass"; then
      err "MYSQL_PASSWORD in Secret ${NAMESPACE_MYSQL}/mysql-exporter-credentials has a character that this script does not support"
      err "(supported: letters, digits and + / = _ . : @ ~ -; a line break at the end counts too). Nothing was changed."
      err "Delete the Secret to get a new password, and re-run."
      exit 1
    fi
    login=0
    printf '%s\n' "$exporter_pass" | exporter_login "$mysql_pod" || login=$?
    [[ "$login" == 0 || "$login" == 1 ]] || { err "Nothing was changed."; exit 1; }
  else
    # 16 bytes in base64. openssl or tr can fail after a part of it, or give nothing.
    exporter_pass=$(openssl rand -base64 16 | tr -d '\n') && [[ "$exporter_pass" =~ ^[A-Za-z0-9+/]{22}==$ ]] || {
      err "Could not generate a password for the MySQL user 'exporter'; nothing was changed"
      exit 1
    }
  fi

  # The Secret (.my.cnf format for mysqld-exporter v0.16+) is built before any SQL, so a failure here
  # changes nothing.
  local my_cnf manifest
  my_cnf=$(cat <<EOF
[client]
user=exporter
password=${exporter_pass}
host=${mysql_host}
port=3306
EOF
)
  manifest=$(secret_manifest "$NAMESPACE_MYSQL" mysql-exporter-credentials .my.cnf "$my_cnf" MYSQL_PASSWORD "$exporter_pass") || {
    err "Could not build Secret ${NAMESPACE_MYSQL}/mysql-exporter-credentials (a value could not be encoded); nothing was changed"
    exit 1
  }
  # The exporter reads .my.cnf only at start: this checksum in the pod template restarts it when
  # the password (or host) changed, and only then. openssl reads the value on stdin.
  my_cnf_checksum=$(printf '%s' "$my_cnf" | openssl dgst -sha256 -r | cut -d' ' -f1)

  # CREATE USER IF NOT EXISTS keeps the password of a user that is already there; then, and only then,
  # the login is refused again and ALTER USER makes it the Secret's. Never for a user that has it: a
  # password history policy refuses the same one again.
  # mysql's own error stays hidden: it can quote the SQL, which has the password.
  info "Creating mysqld-exporter user..."
  local user_ok=true
  if [[ "$login" == 1 ]]; then
    printf '%s\n' "CREATE USER IF NOT EXISTS 'exporter'@'%' IDENTIFIED BY '${exporter_pass}' WITH MAX_USER_CONNECTIONS 3;" \
      | mysql_root "$mysql_pod" 2>/dev/null || user_ok=false
    if [[ "$user_ok" == true ]]; then
      login=0; printf '%s\n' "$exporter_pass" | exporter_login "$mysql_pod" || login=$?
      case "$login" in
        0) ;;
        1) sql="ALTER USER 'exporter'@'%' IDENTIFIED BY '${exporter_pass}' WITH MAX_USER_CONNECTIONS 3; " ;;
        *) user_ok=false ;;
      esac
    fi
  fi
  if [[ "$user_ok" != true ]] || ! printf '%s\n' \
    "${sql}GRANT PROCESS, REPLICATION CLIENT, SELECT ON *.* TO 'exporter'@'%'; FLUSH PRIVILEGES;" | mysql_root "$mysql_pod" 2>/dev/null; then
    if [[ -z "$live_exporter" && "${MYSQL_READY:-false}" != "true" ]]; then
      # First install, MySQL still starting (create_mysql_instance lets the run go on to Adminer).
      warn "MySQL is not ready yet, so the setup of the exporter's user did not finish - skipping mysqld-exporter deployment"
      warn "Run provisioning again after cluster is ready"
      provision::xtrace_restore
      return 0
    fi
    err "Could not create or update the MySQL user 'exporter' in pod ${NAMESPACE_MYSQL}/${mysql_pod}"
    err "(mysql's error is not shown, it can quote the password). Its Secret and Deployment were not touched; re-run when MySQL answers."
    exit 1
  fi

  printf '%s\n' "$manifest" | kubectl apply -f - 2>/dev/null || {
    err "Could not write Secret ${NAMESPACE_MYSQL}/mysql-exporter-credentials (kubectl's error is not shown, it can hold the password);"
    err "the exporter was not deployed. Re-run: the user and the Secret then get the same password."
    exit 1
  }
  provision::xtrace_restore

  # Deploy mysqld-exporter
  cat <<YAML | kubectl apply -f -
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: mysql-exporter
  namespace: ${NAMESPACE_MYSQL}
  labels:
    app: mysql-exporter
    component: monitoring
spec:
  replicas: 1
  selector:
    matchLabels:
      app: mysql-exporter
  template:
    metadata:
      labels:
        app: mysql-exporter
        component: monitoring
      annotations:
        checksum/my-cnf: "${my_cnf_checksum}"
    spec:
      containers:
      - name: mysqld-exporter
        image: prom/mysqld-exporter:v0.21.0@sha256:afad0c59a154fea24ca5ea0e6f95f2b0b168601b111266963dc8a347715b5318
        imagePullPolicy: IfNotPresent
        args:
        - --config.my-cnf=/etc/mysql-exporter/.my.cnf
        ports:
        - containerPort: 9104
          name: metrics
        volumeMounts:
        - name: my-cnf
          mountPath: /etc/mysql-exporter
          readOnly: true
        resources:
          requests:
            memory: "64Mi"
            cpu: "50m"
          limits:
            memory: "128Mi"
            cpu: "200m"
        livenessProbe:
          httpGet:
            path: /
            port: 9104
          initialDelaySeconds: 30
          periodSeconds: 30
        readinessProbe:
          httpGet:
            path: /
            port: 9104
          initialDelaySeconds: 10
          periodSeconds: 10
      volumes:
      - name: my-cnf
        secret:
          secretName: mysql-exporter-credentials
          items:
          - key: .my.cnf
            path: .my.cnf
---
apiVersion: v1
kind: Service
metadata:
  name: mysql-exporter
  namespace: ${NAMESPACE_MYSQL}
  labels:
    app: mysql-exporter
    component: monitoring
spec:
  selector:
    app: mysql-exporter
  ports:
  - port: 9104
    targetPort: 9104
    name: metrics
YAML

  info "  Note: Prometheus will auto-discover this service via kubernetes_sd_configs"
  info "  (configured in observability.sh extraScrapeConfigs)"

  info "MySQL Exporter deployed"
  info "  Metrics endpoint: http://mysql-exporter.${NAMESPACE_MYSQL}.svc.cluster.local:9104/metrics"
}

deploy_mysql_exporter

# ============================================================================
# Phase 3.5: Deploy Grafana Dashboard (ConfigMap sidecar)
# ============================================================================
deploy_mysql_dashboard() {
  log "=== Phase 3.5: MySQL Grafana Dashboard ==="

  local namespace="${NAMESPACE_OBSERVABILITY:-observability}"

  # Check if Grafana is deployed (skip if observability stack not present)
  local live_ns
  live_ns=$(provision::read_live "namespace ${namespace}" get ns "$namespace" -o name) || exit 1
  if [[ -z "$live_ns" ]]; then
    info "Observability namespace '${namespace}' not found - skipping dashboard deployment"
    info "Deploy observability stack first: tools/k3s/observability.sh ${ENV_NAME}"
    return 0
  fi

  info "Deploying MySQL operational dashboard to namespace: ${namespace}"

  # Create a custom MySQL operational dashboard as a ConfigMap
  # The Grafana sidecar picks up ConfigMaps labeled grafana_dashboard=1
  cat <<'DASHBOARD_JSON' | kubectl -n "$namespace" create configmap grafana-dashboard-mysql-operational \
    --from-file=mysql-operational.json=/dev/stdin \
    --dry-run=client -o yaml | \
    yq eval '.metadata.labels.grafana_dashboard = "1"' - | \
    kubectl apply -f -
{
  "annotations": { "list": [] },
  "description": "MySQL Operational Overview — connections, queries, InnoDB, replication, slow queries",
  "editable": true,
  "graphTooltip": 1,
  "schemaVersion": 39,
  "tags": ["mysql", "percona", "database"],
  "title": "MySQL Operational Overview",
  "uid": "mysql-operational-overview",
  "version": 1,
  "time": { "from": "now-1h", "to": "now" },
  "refresh": "30s",
  "templating": {
    "list": [
      {
        "current": {},
        "datasource": { "type": "prometheus", "uid": "${DS_PROMETHEUS}" },
        "definition": "label_values(mysql_up, instance)",
        "name": "instance",
        "query": "label_values(mysql_up, instance)",
        "refresh": 2,
        "type": "query"
      }
    ]
  },
  "panels": [
    {
      "title": "MySQL Up",
      "type": "stat",
      "gridPos": { "h": 4, "w": 3, "x": 0, "y": 0 },
      "datasource": { "type": "prometheus" },
      "targets": [{ "expr": "mysql_up{instance=~\"$instance\"}", "legendFormat": "{{instance}}" }],
      "fieldConfig": { "defaults": { "mappings": [{ "options": { "0": { "text": "DOWN", "color": "red" }, "1": { "text": "UP", "color": "green" } }, "type": "value" }], "thresholds": { "steps": [{ "color": "red", "value": null }, { "color": "green", "value": 1 }] } } }
    },
    {
      "title": "Uptime",
      "type": "stat",
      "gridPos": { "h": 4, "w": 3, "x": 3, "y": 0 },
      "datasource": { "type": "prometheus" },
      "targets": [{ "expr": "mysql_global_status_uptime{instance=~\"$instance\"}", "legendFormat": "" }],
      "fieldConfig": { "defaults": { "unit": "s" } }
    },
    {
      "title": "Current Connections",
      "type": "stat",
      "gridPos": { "h": 4, "w": 3, "x": 6, "y": 0 },
      "datasource": { "type": "prometheus" },
      "targets": [{ "expr": "mysql_global_status_threads_connected{instance=~\"$instance\"}", "legendFormat": "" }],
      "fieldConfig": { "defaults": { "thresholds": { "steps": [{ "color": "green", "value": null }, { "color": "yellow", "value": 50 }, { "color": "red", "value": 90 }] } } }
    },
    {
      "title": "Max Connections",
      "type": "stat",
      "gridPos": { "h": 4, "w": 3, "x": 9, "y": 0 },
      "datasource": { "type": "prometheus" },
      "targets": [{ "expr": "mysql_global_variables_max_connections{instance=~\"$instance\"}", "legendFormat": "" }]
    },
    {
      "title": "Threads Running",
      "type": "stat",
      "gridPos": { "h": 4, "w": 3, "x": 12, "y": 0 },
      "datasource": { "type": "prometheus" },
      "targets": [{ "expr": "mysql_global_status_threads_running{instance=~\"$instance\"}", "legendFormat": "" }],
      "fieldConfig": { "defaults": { "thresholds": { "steps": [{ "color": "green", "value": null }, { "color": "yellow", "value": 10 }, { "color": "red", "value": 30 }] } } }
    },
    {
      "title": "Questions / sec",
      "type": "stat",
      "gridPos": { "h": 4, "w": 3, "x": 15, "y": 0 },
      "datasource": { "type": "prometheus" },
      "targets": [{ "expr": "rate(mysql_global_status_questions{instance=~\"$instance\"}[5m])", "legendFormat": "" }],
      "fieldConfig": { "defaults": { "unit": "ops", "decimals": 1 } }
    },
    {
      "title": "Slow Queries / sec",
      "type": "stat",
      "gridPos": { "h": 4, "w": 3, "x": 18, "y": 0 },
      "datasource": { "type": "prometheus" },
      "targets": [{ "expr": "rate(mysql_global_status_slow_queries{instance=~\"$instance\"}[5m])", "legendFormat": "" }],
      "fieldConfig": { "defaults": { "unit": "ops", "decimals": 2, "thresholds": { "steps": [{ "color": "green", "value": null }, { "color": "yellow", "value": 0.1 }, { "color": "red", "value": 1 }] } } }
    },
    {
      "title": "Aborted Connections / sec",
      "type": "stat",
      "gridPos": { "h": 4, "w": 3, "x": 21, "y": 0 },
      "datasource": { "type": "prometheus" },
      "targets": [{ "expr": "rate(mysql_global_status_aborted_connects{instance=~\"$instance\"}[5m])", "legendFormat": "" }],
      "fieldConfig": { "defaults": { "unit": "ops", "decimals": 2, "thresholds": { "steps": [{ "color": "green", "value": null }, { "color": "yellow", "value": 0.5 }, { "color": "red", "value": 5 }] } } }
    },
    {
      "title": "Query Throughput",
      "type": "timeseries",
      "gridPos": { "h": 8, "w": 12, "x": 0, "y": 4 },
      "datasource": { "type": "prometheus" },
      "targets": [
        { "expr": "rate(mysql_global_status_commands_total{command=~\"select|insert|update|delete\",instance=~\"$instance\"}[5m])", "legendFormat": "{{command}}" }
      ],
      "fieldConfig": { "defaults": { "unit": "ops", "custom": { "fillOpacity": 10, "stacking": { "mode": "none" } } } }
    },
    {
      "title": "Connections",
      "type": "timeseries",
      "gridPos": { "h": 8, "w": 12, "x": 12, "y": 4 },
      "datasource": { "type": "prometheus" },
      "targets": [
        { "expr": "mysql_global_status_threads_connected{instance=~\"$instance\"}", "legendFormat": "Connected" },
        { "expr": "mysql_global_status_threads_running{instance=~\"$instance\"}", "legendFormat": "Running" },
        { "expr": "mysql_global_variables_max_connections{instance=~\"$instance\"}", "legendFormat": "Max Allowed" }
      ],
      "fieldConfig": { "defaults": { "custom": { "fillOpacity": 10 } } }
    },
    {
      "title": "InnoDB Buffer Pool",
      "type": "timeseries",
      "gridPos": { "h": 8, "w": 12, "x": 0, "y": 12 },
      "datasource": { "type": "prometheus" },
      "targets": [
        { "expr": "mysql_global_status_innodb_buffer_pool_bytes_data{instance=~\"$instance\"}", "legendFormat": "Data" },
        { "expr": "mysql_global_status_innodb_buffer_pool_bytes_dirty{instance=~\"$instance\"}", "legendFormat": "Dirty" },
        { "expr": "mysql_global_variables_innodb_buffer_pool_size{instance=~\"$instance\"}", "legendFormat": "Pool Size" }
      ],
      "fieldConfig": { "defaults": { "unit": "bytes", "custom": { "fillOpacity": 10 } } }
    },
    {
      "title": "InnoDB Row Operations",
      "type": "timeseries",
      "gridPos": { "h": 8, "w": 12, "x": 12, "y": 12 },
      "datasource": { "type": "prometheus" },
      "targets": [
        { "expr": "rate(mysql_global_status_innodb_row_ops_total{instance=~\"$instance\"}[5m])", "legendFormat": "{{operation}}" }
      ],
      "fieldConfig": { "defaults": { "unit": "ops", "custom": { "fillOpacity": 10 } } }
    },
    {
      "title": "InnoDB I/O",
      "type": "timeseries",
      "gridPos": { "h": 8, "w": 12, "x": 0, "y": 20 },
      "datasource": { "type": "prometheus" },
      "targets": [
        { "expr": "rate(mysql_global_status_innodb_data_reads{instance=~\"$instance\"}[5m])", "legendFormat": "Reads" },
        { "expr": "rate(mysql_global_status_innodb_data_writes{instance=~\"$instance\"}[5m])", "legendFormat": "Writes" },
        { "expr": "rate(mysql_global_status_innodb_data_fsyncs{instance=~\"$instance\"}[5m])", "legendFormat": "Fsyncs" }
      ],
      "fieldConfig": { "defaults": { "unit": "ops", "custom": { "fillOpacity": 10 } } }
    },
    {
      "title": "Network Traffic",
      "type": "timeseries",
      "gridPos": { "h": 8, "w": 12, "x": 12, "y": 20 },
      "datasource": { "type": "prometheus" },
      "targets": [
        { "expr": "rate(mysql_global_status_bytes_received{instance=~\"$instance\"}[5m])", "legendFormat": "Received" },
        { "expr": "rate(mysql_global_status_bytes_sent{instance=~\"$instance\"}[5m])", "legendFormat": "Sent" }
      ],
      "fieldConfig": { "defaults": { "unit": "Bps", "custom": { "fillOpacity": 10 } } }
    },
    {
      "title": "Table Locks",
      "type": "timeseries",
      "gridPos": { "h": 8, "w": 12, "x": 0, "y": 28 },
      "datasource": { "type": "prometheus" },
      "targets": [
        { "expr": "rate(mysql_global_status_table_locks_immediate{instance=~\"$instance\"}[5m])", "legendFormat": "Immediate" },
        { "expr": "rate(mysql_global_status_table_locks_waited{instance=~\"$instance\"}[5m])", "legendFormat": "Waited" }
      ],
      "fieldConfig": { "defaults": { "unit": "ops", "custom": { "fillOpacity": 10 } } }
    },
    {
      "title": "Temporary Objects",
      "type": "timeseries",
      "gridPos": { "h": 8, "w": 12, "x": 12, "y": 28 },
      "datasource": { "type": "prometheus" },
      "targets": [
        { "expr": "rate(mysql_global_status_created_tmp_tables{instance=~\"$instance\"}[5m])", "legendFormat": "Tmp Tables" },
        { "expr": "rate(mysql_global_status_created_tmp_disk_tables{instance=~\"$instance\"}[5m])", "legendFormat": "Tmp Disk Tables" },
        { "expr": "rate(mysql_global_status_created_tmp_files{instance=~\"$instance\"}[5m])", "legendFormat": "Tmp Files" }
      ],
      "fieldConfig": { "defaults": { "unit": "ops", "custom": { "fillOpacity": 10 } } }
    }
  ]
}
DASHBOARD_JSON

  info "MySQL operational dashboard deployed (ConfigMap: grafana-dashboard-mysql-operational)"
  info "  Dashboard will appear in Grafana under 'Shared' folder"
}

deploy_mysql_dashboard

# ============================================================================
# Phase 4: Deploy Adminer
# ============================================================================
deploy_adminer() {
  log "=== Phase 4: Adminer Deployment ==="

  if [[ "$SKIP_ADMINER" == "true" ]]; then
    info "Skipping Adminer installation (--skip-adminer)"
    return 0
  fi

  local mysql_host
  mysql_host=$(get_mysql_host)

  # Clean up any existing Adminer deployment and service
  kubectl -n "$NAMESPACE_MYSQL" delete deployment adminer --ignore-not-found=true
  kubectl -n "$NAMESPACE_MYSQL" delete service adminer --ignore-not-found=true

  # Deploy Adminer
  cat <<YAML | kubectl apply -f -
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: adminer
  namespace: ${NAMESPACE_MYSQL}
  labels:
    app: adminer
spec:
  replicas: 1
  selector:
    matchLabels:
      app: adminer
  template:
    metadata:
      labels:
        app: adminer
    spec:
      containers:
      - name: adminer
        image: adminer:6.1.2@sha256:251295c1cd51d3889f1c42ffa4864b24eeab51f0caf395cfe5bf4726c5ec9a2a
        imagePullPolicy: IfNotPresent
        ports:
        - containerPort: 8080
          name: http
        env:
        - name: ADMINER_DEFAULT_SERVER
          value: "${mysql_host}"
        - name: ADMINER_DESIGN
          value: "pepa-linha-dark"
        resources:
          requests:
            memory: "64Mi"
            cpu: "50m"
          limits:
            memory: "128Mi"
            cpu: "200m"
        livenessProbe:
          httpGet:
            path: /
            port: 8080
          initialDelaySeconds: 10
          periodSeconds: 30
        readinessProbe:
          httpGet:
            path: /
            port: 8080
          initialDelaySeconds: 5
          periodSeconds: 10
---
apiVersion: v1
kind: Service
metadata:
  name: adminer
  namespace: ${NAMESPACE_MYSQL}
spec:
  selector:
    app: adminer
  ports:
  - port: 8080
    targetPort: 8080
    name: http
YAML

  # Wait for Adminer to be ready
  info "Waiting for Adminer deployment to be ready..."
  kubectl -n "$NAMESPACE_MYSQL" rollout status deployment/adminer --timeout=300s || true

  info "Adminer deployed"
  info "  Default server: ${mysql_host}"
}

deploy_adminer

# ============================================================================
# Phase 5: Create Pomerium-routing Ingress for Adminer
# ============================================================================
create_pomerium_ingress() {
  log "=== Phase 5: Pomerium-routing Ingress ==="

  if [[ "$SKIP_ADMINER" == "true" ]]; then
    info "Skipping Pomerium ingress (Adminer not installed)"
    return 0
  fi

  if [[ "${ENFORCE_POMERIUM}" != "true" ]]; then
    info "Pomerium enforcement disabled - creating direct ingress"
    # Create direct ingress without Pomerium
    cat <<YAML | kubectl apply -f -
---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: adminer
  namespace: ${NAMESPACE_MYSQL}
  annotations:
    cert-manager.io/cluster-issuer: ${CLUSTER_ISSUER}
spec:
  ingressClassName: ${INGRESS_CLASS}
  tls:
  - hosts:
    - ${ADMINER_HOST}
    secretName: adminer-tls
  rules:
  - host: ${ADMINER_HOST}
    http:
      paths:
      - path: /
        pathType: Prefix
        backend:
          service:
            name: adminer
            port:
              number: 8080
YAML
    return 0
  fi

  # Create Pomerium-routing Ingress (routes through Pomerium proxy in sso namespace)
  cat <<YAML | kubectl apply -f -
---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: adminer-pomerium
  namespace: ${NAMESPACE_SSO}
  annotations:
    cert-manager.io/cluster-issuer: ${CLUSTER_ISSUER}
    cert-manager.io/common-name: ${ADMINER_HOST}
spec:
  ingressClassName: ${INGRESS_CLASS}
  tls:
  - hosts:
    - ${ADMINER_HOST}
    secretName: adminer-pomerium-tls
  rules:
  - host: ${ADMINER_HOST}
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

  info "Pomerium-routing Ingress created for Adminer"
}

create_pomerium_ingress

# ============================================================================
# Phase 6: Register Pomerium Route
# ============================================================================
register_pomerium_route() {
  log "=== Phase 6: Register Pomerium Route ==="

  if [[ "$SKIP_ADMINER" == "true" ]]; then
    info "Skipping Pomerium route (Adminer not installed)"
    return 0
  fi

  if [[ "${ENFORCE_POMERIUM}" != "true" ]]; then
    info "Pomerium enforcement disabled - skipping route registration"
    return 0
  fi

  local from_url="https://${ADMINER_HOST}"
  local to_url="http://adminer.${NAMESPACE_MYSQL}.svc.cluster.local:8080"

  if provision::pomerium_routes_add "$from_url" "$to_url" "${NAMESPACE_SSO}" true true true; then
    info "Pomerium route ensured: ${from_url} -> ${to_url}"
  else
    warn "Failed to ensure Pomerium route for ${from_url}"
  fi
}

register_pomerium_route || true

# ============================================================================
# Phase 7: Validation
# ============================================================================
validate_deployment() {
  log "=== Phase 7: Validation ==="

  local failed=false

  # Check Percona PS operator
  if kubectl -n "$PERCONA_NAMESPACE" get deploy ps-operator >/dev/null 2>&1; then
    local operator_ready
    operator_ready=$(kubectl -n "$PERCONA_NAMESPACE" get deploy ps-operator -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo "0")
    if [[ "${operator_ready:-0}" -ge 1 ]]; then
      info "  Percona PS operator is running"
    else
      warn "  Percona PS operator not ready"
      failed=true
    fi
  else
    warn "  Percona PS operator not found"
    failed=true
  fi

  # Check MySQL cluster
  if kubectl -n "$NAMESPACE_MYSQL" get perconaservermysql "$MYSQL_CLUSTER_NAME" >/dev/null 2>&1; then
    local cluster_state
    cluster_state=$(kubectl -n "$NAMESPACE_MYSQL" get perconaservermysql "$MYSQL_CLUSTER_NAME" -o jsonpath='{.status.state}' 2>/dev/null || echo "Unknown")
    if [[ "$cluster_state" == "ready" ]]; then
      info "  MySQL cluster is ready"
    else
      warn "  MySQL cluster state: ${cluster_state}"
    fi
  else
    warn "  MySQL cluster not found"
    failed=true
  fi

  # Check Adminer (if not skipped)
  if [[ "$SKIP_ADMINER" != "true" ]]; then
    if kubectl -n "$NAMESPACE_MYSQL" get deploy adminer >/dev/null 2>&1; then
      local adminer_ready
      adminer_ready=$(kubectl -n "$NAMESPACE_MYSQL" get deploy adminer -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo "0")
      if [[ "${adminer_ready:-0}" -ge 1 ]]; then
        info "  Adminer is running"
      else
        warn "  Adminer not ready yet"
      fi
    else
      warn "  Adminer deployment not found"
      failed=true
    fi

    # Check Ingress
    local ingress_found=false
    if [[ "${ENFORCE_POMERIUM}" == "true" ]] && kubectl -n "${NAMESPACE_SSO}" get ingress adminer-pomerium >/dev/null 2>&1; then
      info "  Pomerium-routing Ingress exists"
      ingress_found=true
    elif kubectl -n "$NAMESPACE_MYSQL" get ingress adminer >/dev/null 2>&1; then
      info "  Direct Ingress exists"
      ingress_found=true
    fi
    if [[ "$ingress_found" != "true" ]]; then
      warn "  No Ingress found for Adminer"
    fi
  fi

  if [[ "$failed" == "true" ]]; then
    return 1
  fi
  return 0
}

validate_deployment || true

# ============================================================================
# Summary
# ============================================================================
log "=== MySQL provisioning completed for environment: ${ENV_NAME} ==="
info ""
info "Namespaces:"
info "  Operator:   ${PERCONA_NAMESPACE}"
info "  Database:   ${NAMESPACE_MYSQL}"
info ""
info "MySQL Cluster:"
info "  Name:       ${MYSQL_CLUSTER_NAME}"
info "  Image:      ${MYSQL_IMAGE}"
info "  Instances:  1 (single instance, async mode)"
info "  Storage:    ${MYSQL_STORAGE_SIZE} (${MYSQL_STORAGE_CLASS})"
info ""
info "Internal Connection (cluster):"
info "  Host:       $(get_mysql_host)"
info "  Port:       3306"
info ""
info "Credentials:"
info "  Root:       kubectl -n ${NAMESPACE_MYSQL} get secret ${MYSQL_CLUSTER_NAME}-secrets -o jsonpath='{.data.root}' | base64 -d"
info ""

if [[ "$SKIP_ADMINER" != "true" ]]; then
  info "Adminer Web Interface:"
  if [[ "${ENFORCE_POMERIUM}" == "true" ]]; then
    info "  URL:        https://${ADMINER_HOST} (requires GitHub OAuth via Pomerium)"
  else
    info "  URL:        https://${ADMINER_HOST}"
  fi
  info "  System:     MySQL"
  info "  Server:     $(get_mysql_host) (pre-filled)"
  info "  Username:   root"
  provision::xtrace_off
  root_pass=$(get_mysql_root_password) || true
  provision::xtrace_restore
  if provision::is_set root_pass; then
    info "  Password:   shown by tools/k3s/mysql.sh ${ENV_NAME} --show-credentials"
  else
    info "  Password:   (not yet available — cluster still initializing)"
  fi
  info "  Database:   (leave empty for all databases)"
  info ""
fi

info "Quick commands:"
info "  Show credentials:  tools/k3s/mysql.sh ${ENV_NAME} --show-credentials"
info "  Cluster status:    kubectl -n ${NAMESPACE_MYSQL} get perconaservermysql ${MYSQL_CLUSTER_NAME}"
info "  Connect via mysql: tools/k3s/mysql.sh ${ENV_NAME} --watch sql"
info ""

# Where to connect, and where the password is. The password itself is not in the output of a normal run.
info "=== Admin Credentials ==="
provision::xtrace_off
root_pass=$(get_mysql_root_password) || true
provision::xtrace_restore
if provision::is_set root_pass; then
  mysql_host=$(get_mysql_host)
  echo "MYSQL_HOST=${mysql_host}"
  echo "MYSQL_PORT=3306"
  echo "MYSQL_USERNAME=root"
  info "Password: Secret ${NAMESPACE_MYSQL}/${MYSQL_CLUSTER_NAME}-secrets, key root"
  info "Show it, with a connection string: tools/k3s/mysql.sh ${ENV_NAME} --show-credentials"
else
  info "MySQL root credentials not yet available"
fi

if [[ "$SKIP_ADMINER" != "true" ]]; then
  echo ""
  echo "ADMINER_URL=https://${ADMINER_HOST}"
fi
