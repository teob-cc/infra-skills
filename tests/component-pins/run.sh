#!/usr/bin/env bash
# Checks the version pins of the database operator, the exporters and Grafana's dashboard files.
# No cluster is contacted: kubectl and helm are functions that answer from variables, and the
# functions under test are cut out of the scripts. The charts of section 5 are fetched from their
# public repositories, so it needs the network (or COMPONENT_PINS_CHARTS=<dir with the .tgz files>).
#
# What it checks:
#   1. every *_DIGEST / *_SHA default in tools/k3s/observability.sh has the form its chart wants;
#      the exporters, the curl image and the amneziawg chart's images are pinned by tag and digest;
#   2. postgres.sh: the operator drift warning compares the chart and the image, and its command
#      carries both pins; the Barman Cloud plugin refuses an operator older than 1.30; the default
#      operator image goes with its own chart version only; a read that fails is never taken for
#      "not installed" (operator, plugin, cluster, S3 key): the run stops and changes nothing;
#   3. mysql.sh: the exporter's user and Secret get one password, a re-run keeps it, a changed one
#      restarts the exporter, and a failed read (Secret, operator, cluster) stops the run;
#   4. observability.sh: the prune-dashboards init container deletes the dashboard files that the
#      values no longer list, and nothing else;
#   5. the pins arrive in the rendered manifests: a misspelt chart value is ignored by Helm without
#      an error, so each pinned chart is rendered and its image compared with the pin.
#
# Usage: tests/component-pins/run.sh        (needs bash, yq, helm, openssl)
# Literal ${...} in single quotes below are code the tests look for, not expansions.
# shellcheck disable=SC2016
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
for tool in yq helm openssl; do
  command -v "$tool" >/dev/null 2>&1 || { echo "Missing: $tool" >&2; exit 1; }
done
WORK="$(mktemp -d -t component-pins-test-XXXXXX)"
trap 'rm -rf "$WORK"' EXIT
PG="$REPO/tools/k3s/postgres.sh" MY="$REPO/tools/k3s/mysql.sh" OBS="$REPO/tools/k3s/observability.sh"

failures=0
ok() { echo "ok    $*"; }
fail() { echo "FAIL  $*"; failures=$((failures + 1)); }
check() { # <description> <command...>
  local d="$1"; shift
  if "$@"; then ok "$d"; else fail "$d"; fi
}
contains() { [[ "$1" == *"$2"* ]]; }
lacks() { [[ "$1" != *"$2"* ]]; }
fn() { # <file> <name>: one function of a script, from `name() {` to the closing `}` line
  local out
  out="$(sed -n "/^$2() {\$/,/^}\$/p" "$1")"
  [[ -n "$out" ]] || { echo "function $2 not found in $1" >&2; exit 1; }
  printf '%s\n' "$out"
}
fn_if() { # like fn, but nothing for a function the script does not have (an older script)
  sed -n "/^$2() {\$/,/^}\$/p" "$1"
}
# What a stubbed kubectl read does: answer <present|absent|fail> <output> <kubectl args...>, the way
# kubectl does it: NotFound is an error unless --ignore-not-found is given, a timeout always is one.
# shellcheck disable=SC2329
answer() {
  local state="$1" out="$2"; shift 2
  case "$state" in
    present) printf '%s' "$out" ;;
    absent) [[ "$*" == *--ignore-not-found* ]] || { echo 'Error from server (NotFound): not found' >&2; return 1; } ;;
    *) echo 'Unable to connect to the server: net/http: TLS handshake timeout' >&2; return 1 ;;
  esac
}
default_of() { # <file> <VAR>: the default of VAR="${VAR:-default}" or "${VAR-default}"
  sed -nE "s/^$2=\"\\\$\{$2:?-([^}]*)\}\"\$/\1/p" "$1"
}

# The two settings as the script sets them, defaults included.
sed -n '/^CNPG_VERSION=/,/^$/p' "$PG" > "$WORK/cnpg-settings.sh"
cnpg_pins() { # [VAR=value...] -> "<chart> <image tag>" for these env.properties settings
  env -u CNPG_VERSION -u CNPG_IMAGE_TAG "$@" bash --norc -euc 'source "$1"; echo "$CNPG_VERSION $CNPG_IMAGE_TAG"' _ "$WORK/cnpg-settings.sh"
}
read -r PIN_CHART PIN_TAG < <(cnpg_pins)

# --- 1. form of the pins ------------------------------------------------------------------------
echo "== 1. tag and digest"
while IFS= read -r v; do
  d="$(default_of "$OBS" "$v")"
  case "$v" in
    GRAFANA_IMAGE_SHA|CURL_IMAGE_SHA) check "$v: 64 hex digits, no prefix" bash -c '[[ "$1" =~ ^[0-9a-f]{64}$ ]]' _ "$d" ;;
    *) check "$v: sha256:<64 hex digits>" bash -c '[[ "$1" =~ ^sha256:[0-9a-f]{64}$ ]]' _ "$d" ;;
  esac
done < <(sed -nE 's/^([A-Z_]+_IMAGE_(DIGEST|SHA))=.*/\1/p' "$OBS")
for v in NODE_EXPORTER KUBE_STATE_METRICS BLACKBOX CURL; do
  check "${v}_IMAGE_TAG has a default" [ -n "$(default_of "$OBS" "${v}_IMAGE_TAG")" ]
done
check "CNPG_IMAGE_TAG: version@sha256:<64 hex digits>" \
  bash -c '[[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+@sha256:[0-9a-f]{64}$ ]]' _ "$PIN_TAG"
for f in "$PG" "$MY"; do
  imgs="$(grep -oE 'image: [^ ]*(postgres|mysqld)-exporter:[^ ]*' "$f" || true)"
  check "$(basename "$f"): the exporter image has a tag and a digest" \
    bash -c '[[ "$1" =~ ^image:\ [^\ ]+:v[0-9.]+@sha256:[0-9a-f]{64}$ ]]' _ "$imgs"
done

while IFS=$'\t' read -r name ref; do
  check "charts/amneziawg: $name has a tag and a digest" \
    bash -c '[[ "$1" =~ ^[^\ :@]+:[0-9][^\ :@]*@sha256:[0-9a-f]{64}$ ]]' _ "$ref"
done < <(yq '.images | del(.pullPolicy) | to_entries | .[] | .key + "\t" + .value' "$REPO/charts/amneziawg/values.yaml")

# --- 2. CloudNativePG and the Barman Cloud plugin ------------------------------------------------
echo "== 2. postgres.sh: operator drift, plugin minimum"
{ fn_if "$PG" read_live
  for f in warn_cnpg_chart_drift install_cnpg_operator cnpg_operator_minor install_barman_plugin \
           ensure_backup_s3_secret ensure_pg_readonly_secret create_postgres_cluster; do fn "$PG" "$f"; done
} > "$WORK/pg.sh"
CALLS="$WORK/calls"   # every changing call, one per line
# pg <live operator chart> <live operator image> <function> -> its output and "rc=<n>". States of
# the live objects (present, absent, fail) come from OPERATOR, CRD, CERT_MANAGER, PLUGIN, CLUSTER
# and SECRET; OPERATOR_FIELDS, PLUGIN_FIELDS and CLUSTER_FIELDS are the reads of single fields.
pg() {
  # The variables and helpers are read by the sourced functions.
  # shellcheck disable=SC2034,SC2329
  ( : > "$CALLS"
    log() { :; }; info() { echo "info $*"; }; warn() { echo "warn $*" >&2; }; err() { echo "err $*" >&2; }
    wal_archive_enabled() { true; }
    enable_pgvector_extension() { :; }; warn_pg_hba_md5() { :; }
    provision::assert_plaintext_ignored() { :; }
    sleep() { :; }
    openssl() { echo "openssl $*" >> "$CALLS"; echo generated; }
    helm() { echo "helm $*"; echo "helm $*" >> "$CALLS"; }
    live_chart_label="$1" live_operator_image="$2"
    kubectl() {
      case "$*" in
        *"get crd certificates"*) answer "${CERT_MANAGER:-present}" crd/certificates "$@" ;;
        *"get crd"*) answer "${CRD:-present}" crd/clusters "$@" ;;
        *"get ns"*) answer present ns "$@" ;;
        *"get deploy plugin-barman-cloud"*jsonpath*)
          case "${PLUGIN:-absent}" in
            present) answer "${PLUGIN_FIELDS:-present}" "${PLUGIN_CHART-}" "$@" ;;
            *) answer "${PLUGIN:-absent}" '' "$@" ;;
          esac ;;
        *"get deploy plugin-barman-cloud"*) answer "${PLUGIN:-absent}" deployment/plugin "$@" ;;
        *"get deploy cnpg"*helm*chart*) answer "${OPERATOR_FIELDS:-${OPERATOR:-present}}" "$live_chart_label" "$@" ;;
        *"get deploy cnpg"*image*) answer "${OPERATOR_FIELDS:-${OPERATOR:-present}}" "$live_operator_image" "$@" ;;
        *"get deploy cnpg"*) answer "${OPERATOR:-present}" deployment/operator "$@" ;;
        *"get cluster"*phase*) answer "${CLUSTER:-present}" 'Cluster in healthy state' "$@" ;;
        *"get cluster"*readyInstances*) answer "${CLUSTER:-present}" 1 "$@" ;;
        *"get cluster"*imageName*) answer "${CLUSTER_FIELDS:-${CLUSTER:-present}}" live-image "$@" ;;
        *"get cluster"*) answer "${CLUSTER:-present}" cluster/postgres-cluster "$@" ;;
        *"get secret"*) answer "${SECRET:-present}" secret/x "$@" ;;
        *"rollout status"*) ;;
        *) echo "kubectl $*" >> "$CALLS"; [[ "$*" != *"-f -"* ]] || cat >/dev/null ;;
      esac
    }
    SKIP_OPERATOR=false FORCE_CLEANUP=false REPO_ROOT=/nonexistent ENVS_ROOT="$WORK/envs"
    CNPG_NAMESPACE=cnpg-system NAMESPACE_POSTGRES=postgres ENV_NAME=fake
    CNPG_VERSION="$PIN_CHART" CNPG_IMAGE_TAG="${CASE_TAG-$PIN_TAG}" BARMAN_PLUGIN_CHART_VERSION=9.9.9
    BARMAN_PLUGIN_NAME=barman PG_BACKUP_OBJECTSTORE=store PG_BACKUP_SERVER_NAME='' PG_BACKUP_BUCKET=b
    PG_BACKUP_S3_SECRET=s3 PG_BACKUP_S3_USER=u PG_BACKUP_SOPS_FILE=s3.yaml
    PG_READONLY_ROLE='' PG_READONLY_SECRET=ro PG_READONLY_SOPS_FILE=ro.yaml PG_RECOVER_FROM=''
    barman_plugin_json() { echo '{}'; }
    # Every POSTGRES_* setting of the Cluster manifest.
    while IFS= read -r v; do printf -v "$v" x; done < <(grep -oE 'POSTGRES_[A-Z_]+' "$WORK/pg.sh" | grep -v '^POSTGRES_$' | sort -u)
    # shellcheck disable=SC1091
    source "$WORK/pg.sh"
    set +e
    ( set -e; "$3" ) 2>&1; echo "rc=$?" )
}
changed_nothing() { [[ ! -s "$CALLS" ]]; }
IMG=registry.example.test:5000/cloudnative-pg/cloudnative-pg
out="$(pg "cloudnative-pg-$PIN_CHART" "$IMG:$PIN_TAG" warn_cnpg_chart_drift)"
check "same chart, same image -> no warning" lacks "$out" "warn "
out="$(pg "cloudnative-pg-$PIN_CHART" "$IMG:${PIN_TAG%%@*}" warn_cnpg_chart_drift)"
check "same chart, same tag without a digest -> no warning" lacks "$out" "warn "
out="$(pg "cloudnative-pg-$PIN_CHART" "$IMG:1.2.3" warn_cnpg_chart_drift)"
check "same chart, another image -> warns" contains "$out" "image tag 1.2.3; the pins are chart $PIN_CHART"
check "the command carries both pins" contains "$out" "--version $PIN_CHART --set image.tag=$PIN_TAG --reset-values"
out="$(pg cloudnative-pg-0.1.0 "$IMG:$PIN_TAG" warn_cnpg_chart_drift)"
check "another chart -> warns" contains "$out" "runs cloudnative-pg-0.1.0"
out="$(CASE_TAG='' pg "cloudnative-pg-$PIN_CHART" "$IMG:1.2.3" warn_cnpg_chart_drift)"
check "empty CNPG_IMAGE_TAG -> only the chart counts" lacks "$out" "warn "
out="$(pg cloudnative-pg-0.1.0 "" warn_cnpg_chart_drift)"
check "image unreadable -> still warns about the chart" contains "$out" "image tag unknown"
out="$(OPERATOR_FIELDS=fail pg "cloudnative-pg-$PIN_CHART" "$IMG:1.2.3" warn_cnpg_chart_drift)"
check "drift: a failed read stops the run instead of hiding the difference" contains "$out" "rc=1"

check "chart $PIN_CHART gets the image pin" bash -c '[[ "$1" == 1.30.3@sha256:* ]]' _ "$PIN_TAG"
for v in 0.28.0 0.30.0; do
  check "CNPG_VERSION=$v alone -> the chart's own image" [ "$(cnpg_pins CNPG_VERSION=$v)" = "$v " ]
done
check "an explicit image goes with any chart" [ "$(cnpg_pins CNPG_VERSION=0.28.0 CNPG_IMAGE_TAG=1.29.1)" = "0.28.0 1.29.1" ]
check "an explicit empty image -> the chart's own" [ "$(cnpg_pins CNPG_IMAGE_TAG=)" = "$PIN_CHART " ]

out="$(OPERATOR=absent CRD=absent pg "" "" install_cnpg_operator)"
check "operator: absent -> installed with both pins" contains "$out" "helm upgrade --install cnpg cnpg/cloudnative-pg --namespace cnpg-system --create-namespace --version $PIN_CHART --set image.tag=$PIN_TAG"
out="$(OPERATOR=absent pg "" "" install_cnpg_operator)"
check "operator: absent, CRDs there -> says that instances restart, installs" \
  bash -c '[[ "$1" == *"restarts the instances"*"helm upgrade --install cnpg"* ]]' _ "$out"
out="$(pg cloudnative-pg-0.1.0 "$IMG:1.2.3" install_cnpg_operator)"
check "operator: another version runs -> warns" contains "$out" "restarts every instance"
check "operator: ... and is left alone" changed_nothing
for c in "OPERATOR=fail" "OPERATOR=fail CRD=fail" "OPERATOR=absent CRD=fail"; do
  # shellcheck disable=SC2163  # the words are assignments
  out="$(for w in $c; do export "$w"; done; pg "cloudnative-pg-0.1.0" "$IMG:1.2.3" install_cnpg_operator)"
  check "operator: $c -> no helm call" changed_nothing
  check "operator: $c -> exit 1" contains "$out" "rc=1"
done

out="$(pg x "$IMG:1.29.4" install_barman_plugin)"
check "plugin: operator 1.29 is refused" contains "$out" "CloudNativePG operator 1.29 is too old"
check "plugin: refused before any helm call" lacks "$out" "helm "
check "plugin: refused with exit 1" contains "$out" "rc=1"
out="$(pg x "$IMG:1.30.0@sha256:abc" install_barman_plugin)"
check "plugin: operator 1.30 is accepted" contains "$out" "helm upgrade --install plugin-barman-cloud"
out="$(PLUGIN=fail pg x "$IMG:1.30.3" install_barman_plugin)"
check "plugin: failed Deployment read -> no helm call" changed_nothing
check "plugin: failed Deployment read -> exit 1, says why" bash -c '[[ "$1" == *"Could not read Deployment cnpg-system/plugin-barman-cloud"*rc=1 ]]' _ "$out"
out="$(PLUGIN=present PLUGIN_FIELDS=fail pg x "$IMG:1.30.3" install_barman_plugin)"
check "plugin: failed label read -> no helm call" changed_nothing
check "plugin: failed label read -> exit 1" contains "$out" "rc=1"
out="$(PLUGIN=present PLUGIN_CHART='' pg x "$IMG:1.30.3" install_barman_plugin)"
check "plugin: a Deployment without a chart label is not upgraded" changed_nothing
check "plugin: ... and the difference is reported" contains "$out" "runs an unknown chart"
out="$(PLUGIN=present PLUGIN_CHART=plugin-barman-cloud-0.8.0 pg x "$IMG:1.30.3" install_barman_plugin)"
check "plugin: an older one is left alone" changed_nothing
check "plugin: ... with the restart warning" contains "$out" "so every instance restarts"
out="$(OPERATOR=fail pg x "$IMG:1.30.3" install_barman_plugin)"
check "plugin: operator version unreadable -> no helm call" changed_nothing
check "plugin: operator version unreadable -> exit 1" contains "$out" "rc=1"
out="$(CERT_MANAGER=fail pg x "$IMG:1.30.3" install_barman_plugin)"
check "plugin: failed cert-manager read is not 'not installed'" lacks "$out" "cert-manager is not installed"
check "plugin: failed cert-manager read -> exit 1" contains "$out" "rc=1"
out="$(CERT_MANAGER=absent pg x "$IMG:1.30.3" install_barman_plugin)"
check "plugin: cert-manager absent -> says so" contains "$out" "cert-manager is not installed"

out="$(CLUSTER=fail pg x x create_postgres_cluster)"
check "cluster: failed read -> the manifest is not applied" changed_nothing
check "cluster: failed read -> exit 1" contains "$out" "rc=1"
out="$(CLUSTER_FIELDS=fail pg x x create_postgres_cluster)"
check "cluster: failed image read -> exit 1, not 'no difference'" contains "$out" "rc=1"
out="$(pg x x create_postgres_cluster)"
check "cluster: another image runs -> warns, changes nothing" \
  bash -c '[[ "$1" == *"runs live-image"*rc=0 && ! -s "$2" ]]' _ "$out" "$CALLS"
out="$(CLUSTER=absent pg x x create_postgres_cluster)"
check "cluster: absent -> created" grep -q '^kubectl apply' "$CALLS"
for f in ensure_backup_s3_secret ensure_pg_readonly_secret; do
  out="$(SECRET=fail pg x x "$f")"
  check "$f: failed read -> no new key" changed_nothing
  check "$f: failed read -> reports failure" contains "$out" "rc=1"
  out="$(SECRET=absent pg x x "$f")"
  check "$f: absent -> a key is generated" grep -q '^openssl rand' "$CALLS"
done

# --- 3. the MySQL exporter's password --------------------------------------------------------------
echo "== 3. mysql.sh: exporter user and Secret carry the same password"
{ fn_if "$MY" read_live
  for f in install_percona_operator create_mysql_instance deploy_mysql_exporter; do fn "$MY" "$f"; done
} > "$WORK/my.sh"
# my <password in the live Secret> [function] -> output and "rc=<n>"; EXPORTER_SECRET, OPERATOR, CRD
# and CLUSTER are the states of the live objects.
# shellcheck disable=SC2329  # helpers of the sourced function
my() {
( : > "$CALLS"; rm -f "$WORK/sql" "$WORK/secret-password"
  log() { :; }; info() { :; }; warn() { echo "warn $*" >&2; }; err() { echo "err $*" >&2; }
  get_mysql_root_password() { echo rootpw; }; get_mysql_pod() { echo mysql-0; }; get_mysql_host() { echo mysql; }
  mysql_root() { cat > "$WORK/sql"; echo "mysql_root" >> "$CALLS"; }
  apply_mysql_secret() { printf '%s' "$5" > "$WORK/secret-password"; echo "secret $1" >> "$CALLS"; }
  helm() { echo "helm $*" >> "$CALLS"; }
  sleep() { :; }
  live="$1"
  kubectl() {
    case "$*" in
      *"get secret mysql-exporter-credentials"*)
        answer "${EXPORTER_SECRET:-present}" "$(printf '%s' "$live" | base64)" "$@" ;;
      *"get crd"*) answer "${CRD:-present}" crd/x "$@" ;;
      *"get ns"*) answer present ns "$@" ;;
      *"get deploy ps-operator"*) answer "${OPERATOR:-present}" deployment/ps-operator "$@" ;;
      *"get perconaservermysql"*state*) answer "${CLUSTER:-present}" ready "$@" ;;
      *"get perconaservermysql"*) answer "${CLUSTER:-present}" ps/mysql "$@" ;;
      *"rollout status"*) ;;
      *"apply"*) echo "kubectl $*" >> "$CALLS"; cat > "$WORK/exporter.yaml" ;;
    esac
  }
  # shellcheck disable=SC2034
  NAMESPACE_MYSQL=mysql PERCONA_NAMESPACE=percona PERCONA_PS_OPERATOR_VERSION=1 SKIP_OPERATOR=false FORCE_CLEANUP=false
  # shellcheck disable=SC2034
  MYSQL_CLUSTER_NAME=mysql MYSQL_IMAGE=x MYSQL_STORAGE_CLASS=x MYSQL_STORAGE_SIZE=1Gi
  # shellcheck disable=SC1091
  source "$WORK/my.sh"
  set +e
  ( set -e; "${2:-deploy_mysql_exporter}" ) 2>&1; echo "rc=$?" )
}
template() { yq 'select(.kind == "Deployment") | .spec.template' "$WORK/exporter.yaml"; }
EXPORTER_SECRET=absent my "" >/dev/null
pw="$(cat "$WORK/secret-password")"
sql="$(cat "$WORK/sql")"
check "a password was generated" [ -n "$pw" ]
check "an existing user gets the Secret's password" contains "$sql" "ALTER USER 'exporter'@'%' IDENTIFIED BY '${pw}' WITH MAX_USER_CONNECTIONS 3;"
check "the user is created first" contains "${sql%%ALTER USER*}" "CREATE USER IF NOT EXISTS 'exporter'@'%' IDENTIFIED BY '${pw}'"
my "already-there" >/dev/null
check "a re-run keeps the Secret's password" [ "$(cat "$WORK/secret-password")" = "already-there" ]
check "... and sets it on the user" contains "$(cat "$WORK/sql")" "ALTER USER 'exporter'@'%' IDENTIFIED BY 'already-there'"
first="$(template)"
my "already-there" >/dev/null
check "the same password -> the same pod template, no restart" [ "$first" = "$(template)" ]
my "changed" >/dev/null
check "a changed password -> another pod template, so the exporter restarts" [ "$first" != "$(template)" ]
check "the password itself is not in the manifest" lacks "$(cat "$WORK/exporter.yaml")" "changed"
out="$(EXPORTER_SECRET=fail my "already-there")"
check "failed Secret read -> no ALTER USER, no new Secret, no Deployment" changed_nothing
check "failed Secret read -> exit 1" contains "$out" "rc=1"
for c in "OPERATOR=fail" "OPERATOR=fail CRD=fail"; do
  # shellcheck disable=SC2163
  out="$(for w in $c; do export "$w"; done; my "" install_percona_operator)"
  check "MySQL operator: $c -> no helm call" changed_nothing
  check "MySQL operator: $c -> exit 1" contains "$out" "rc=1"
done
OPERATOR=absent CRD=absent my "" install_percona_operator >/dev/null
check "MySQL operator: absent -> installed" grep -q '^helm upgrade --install ps-operator' "$CALLS"
out="$(CLUSTER=fail my "" create_mysql_instance)"
check "MySQL cluster: failed read -> no new root password, no manifest" changed_nothing
check "MySQL cluster: failed read -> exit 1" contains "$out" "rc=1"
my "already-there" >/dev/null
check "the manifest parses" bash -c 'yq eval -e "select(.kind == \"Deployment\")" "$1" >/dev/null' _ "$WORK/exporter.yaml"

# --- 4. dashboard files that the values no longer list -----------------------------------------------
echo "== 4. observability.sh: prune-dashboards"
fn "$OBS" grafana_prune_init_container > "$WORK/prune-fn.sh"
cat > "$WORK/values.yaml" <<'YAML'
dashboards:
  default:
    logs: {gnetId: 1}
  kubernetes:
    # a comment
    nodes: {gnetId: 2}
    empty-today: {gnetId: 3}
  postgresql: {}
YAML
# shellcheck disable=SC2034,SC2329
prune() { # <values file> -> the rendered block
  ( warn() { echo "warn $*" >&2; }
    # shellcheck disable=SC2030  # only for this subshell
    CURL_IMAGE_TAG=1.2.3 CURL_IMAGE_SHA=abc
    # shellcheck disable=SC1091
    source "$WORK/prune-fn.sh"
    grafana_prune_init_container "$1" )
}
prune "$WORK/values.yaml" > "$WORK/block.yaml"
check "one init container, same image as the download" \
  [ "$(yq '.extraInitContainers | length' "$WORK/block.yaml") $(yq '.extraInitContainers[0].image' "$WORK/block.yaml")" = "1 docker.io/curlimages/curl:1.2.3@sha256:abc" ]
check "no Helm template markers (the chart runs the block through tpl)" lacks "$(cat "$WORK/block.yaml")" "{{"
D="$WORK/dashboards"
mkdir -p "$D/default" "$D/kubernetes" "$D/postgresql" "$D/shared" "$D/other"
for f in default/logs kubernetes/nodes kubernetes/pods postgresql/old shared/mine other/mine; do echo '{}' > "$D/$f.json"; done
: > "$D/kubernetes/empty-today.json"; : > "$D/kubernetes/gone upstream.json"; echo x > "$D/kubernetes/notes.txt"
yq '.extraInitContainers[0].args[0]' "$WORK/block.yaml" | sed "s#/var/lib/grafana/dashboards#$D#" > "$WORK/prune.sh"
check "the script exits 0" bash -c 'sh "$1" > "$2"' _ "$WORK/prune.sh" "$WORK/prune.out"
left="$(cd "$D" && find . -type f | sort | tr '\n' ' ')"
check "only the unlisted dashboards of those folders are gone ($left)" [ "$left" = \
  "./default/logs.json ./kubernetes/empty-today.json ./kubernetes/nodes.json ./kubernetes/notes.txt ./other/mine.json ./shared/mine.json " ]
check "a listed but empty file is reported" grep -q 'WARNING: kubernetes/empty-today.json is empty' "$WORK/prune.out"
check "each removal is logged" [ "$(grep -c '^removing ' "$WORK/prune.out")" = 3 ]
check "a missing dashboards folder -> exit 0" sh -c 'sed "s#^ *cd .* ||#cd /nonexistent-dir 2>/dev/null ||#" "$1" | sh' _ "$WORK/prune.sh"
printf 'dashboards: {}\n' > "$WORK/none.yaml"
out="$(prune "$WORK/none.yaml" 2>&1)"
check "no dashboards in the values -> no container that would delete everything" lacks "$out" "extraInitContainers"
check "... and a warning" contains "$out" "warn No dashboards"
printf 'adminPassword: x\n' > "$WORK/nokey.yaml"
out="$(prune "$WORK/nokey.yaml" 2>&1 || true)"
check "no dashboards key -> no container either" lacks "$out" "extraInitContainers"

# --- 5. the pins in the rendered manifests -------------------------------------------------------------
echo "== 5. rendered manifests"
CHARTS="${COMPONENT_PINS_CHARTS:-$WORK/charts}"
PROM_REPO=https://prometheus-community.github.io/helm-charts
want=("prometheus $(default_of "$OBS" PROMETHEUS_CHART_VERSION) $PROM_REPO"
      "prometheus-blackbox-exporter $(default_of "$OBS" BLACKBOX_CHART_VERSION) $PROM_REPO"
      "grafana $(default_of "$OBS" GRAFANA_CHART_VERSION) https://grafana.github.io/helm-charts"
      "cloudnative-pg $PIN_CHART https://cloudnative-pg.github.io/charts")
if [[ -z "${COMPONENT_PINS_CHARTS:-}" ]]; then
  mkdir -p "$CHARTS"
  for w in "${want[@]}"; do
    read -r c v r <<< "$w"
    helm pull "$c" --version "$v" --repo "$r" -d "$CHARTS" >/dev/null 2>"$WORK/pull-$c.err" &
  done
  wait
fi
for w in "${want[@]}"; do
  read -r c v r <<< "$w"
  [[ -f "$CHARTS/$c-$v.tgz" ]] || { echo "chart $c $v not available: $(cat "$WORK/pull-$c.err" 2>/dev/null)" >&2; exit 1; }
done
REAL_HELM="$(command -v helm)"
render() { # <chart> <version> <helm template args...>
  local chart="$CHARTS/$1-$2.tgz"; shift 2
  # An error is shown and leaves nothing to compare, so the check after it fails.
  "$REAL_HELM" template t "$chart" "$@" 2>"$WORK/render.err" || cat "$WORK/render.err" >&2
}
images() { yq -N '.. | select(has("image")) | .image | select(tag == "!!str")' | sort -u; }
has_image() { grep -qxF -- "$2" <<< "$1"; }
while IFS= read -r v; do
  printf -v "$v" '%s' "$(default_of "$OBS" "$v")"
done < <(sed -nE 's/^([A-Z_]+_(IMAGE_(TAG|DIGEST|SHA)|CHART_VERSION))="\$\{.*/\1/p' "$OBS")
# A piece of a values heredoc, from line <1> to before line <2> (both regular expressions), expanded.
values_piece() { eval "cat <<EOF
$(sed -n "/$1/,/$2/p" "$OBS" | sed '$d')
EOF"; }

# shellcheck disable=SC2031,SC2034,SC2153  # set by the loop above; read by the pieces of the script
{
GRAFANA_ADMIN_PASSWORD=x
values_piece '^kube-state-metrics:$' '^EOF$' > "$WORK/exporters.yaml"
got="$(render prometheus "$PROMETHEUS_CHART_VERSION" -f "$WORK/exporters.yaml" | images)"
check "kube-state-metrics runs the pinned tag and digest" has_image "$got" \
  "registry.k8s.io/kube-state-metrics/kube-state-metrics:${KUBE_STATE_METRICS_IMAGE_TAG}@${KUBE_STATE_METRICS_IMAGE_DIGEST}"
check "node-exporter runs the pinned tag and digest" has_image "$got" \
  "quay.io/prometheus/node-exporter:${NODE_EXPORTER_IMAGE_TAG}@${NODE_EXPORTER_IMAGE_DIGEST}"

values_piece '^adminPassword: \${GRAFANA_ADMIN_PASSWORD}$' '^\${grafana_env_value_from}$' > "$WORK/grafana.yaml"
got="$(render grafana "$GRAFANA_CHART_VERSION" -f "$WORK/grafana.yaml" --set dashboards.default.x.gnetId=1 | images)"
check "Grafana runs the pinned tag and digest" has_image "$got" "docker.io/grafana/grafana:${GRAFANA_IMAGE_TAG}@sha256:${GRAFANA_IMAGE_SHA}"
check "its dashboard download runs the pinned curl" has_image "$got" "docker.io/curlimages/curl:${CURL_IMAGE_TAG}@sha256:${CURL_IMAGE_SHA}"

# The script's own helm command, with helm rendering instead of installing.
sed -n '/^ *helm upgrade --install prometheus-blackbox-exporter /,/-f "\$blackbox_values"$/p' "$OBS" > "$WORK/blackbox-cmd.sh"
# shellcheck disable=SC2329  # helm: called by the piece of the script
blackbox() (
  helm() {
    local args=()
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --set|-f) args+=("$1" "$2"); shift 2 ;;
        *) shift ;;
      esac
    done
    render prometheus-blackbox-exporter "$BLACKBOX_CHART_VERSION" "${args[@]}"
  }
  NAMESPACE_OBSERVABILITY=observability blackbox_values=/dev/null
  # shellcheck disable=SC1091
  source "$WORK/blackbox-cmd.sh"
)
got="$(blackbox | images)"
check "blackbox exporter runs the pinned tag and digest" has_image "$got" \
  "quay.io/prometheus/blackbox-exporter:${BLACKBOX_IMAGE_TAG}@${BLACKBOX_IMAGE_DIGEST}"
}

OPERATOR=absent CRD=absent pg "" "" install_cnpg_operator >/dev/null
set_arg="$(sed -nE 's/^helm upgrade --install cnpg .* --set ([^ ]+).*/\1/p' "$CALLS")"
got="$(render cloudnative-pg "$PIN_CHART" --set "$set_arg" | yq -N 'select(.kind == "Deployment") | .spec.template.spec.containers[0].image')"
check "the CNPG operator runs the pinned tag and digest" [ "$got" = "ghcr.io/cloudnative-pg/cloudnative-pg:$PIN_TAG" ]

fn "$PG" deploy_postgres_exporter > "$WORK/pgexp.sh"
# shellcheck disable=SC2034,SC2329
( log() { :; }; info() { :; }; warn() { :; }
  kubectl() { [[ "$*" != "apply -f -" ]] || cat > "$WORK/pgexp.yaml"; }
  NAMESPACE_POSTGRES=postgres
  # shellcheck disable=SC1091
  source "$WORK/pgexp.sh"
  deploy_postgres_exporter )
pgexp() { yq -N "select(.kind == \"Deployment\") | .spec.template.spec.containers[0] | $1" "$WORK/pgexp.yaml"; }
# The flag of postgres_exporter >= 0.21; the exporter refuses to start with an unknown one.
check "PostgreSQL exporter: its only argument is --datasource.uri with host, database, sslmode" \
  [ "$(pgexp '.args | join(" ")')" = "--datasource.uri=postgres-cluster-rw.postgres.svc.cluster.local:5432/postgres?sslmode=disable" ]
check "PostgreSQL exporter: user and password come from the Secret" \
  [ "$(pgexp '[.env[] | .name + "=" + .valueFrom.secretKeyRef.key] | join(" ")')" = "DATA_SOURCE_USER=username DATA_SOURCE_PASS=password" ]

echo
if (( failures > 0 )); then echo "$failures check(s) failed"; exit 1; fi
echo "all checks passed"
