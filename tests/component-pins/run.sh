#!/usr/bin/env bash
# Checks the version pins of the database operator, the exporters and Grafana's dashboard files.
# Nothing leaves the machine: kubectl is a function that answers from variables, and the functions
# under test are cut out of the scripts.
#
# What it checks:
#   1. every *_DIGEST / *_SHA default in tools/k3s/observability.sh has the form its chart wants;
#      the exporters, the curl image and the amneziawg chart's images are pinned by tag and digest;
#   2. postgres.sh: the operator drift warning compares the chart and the image, and its command
#      carries both pins; the Barman Cloud plugin refuses an operator older than 1.30;
#   3. mysql.sh: the exporter's user and Secret get one password, and a re-run keeps it;
#   4. observability.sh: the prune-dashboards init container deletes the dashboard files that the
#      values no longer list, and nothing else.
#
# Usage: tests/component-pins/run.sh        (needs bash, yq)
# Literal ${...} in single quotes below are code the tests look for, not expansions.
# shellcheck disable=SC2016
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
command -v yq >/dev/null 2>&1 || { echo "Missing: yq" >&2; exit 1; }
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
default_of() { # <file> <VAR>: the default of VAR="${VAR:-default}" or "${VAR-default}"
  sed -nE "s/^$2=\"\\\$\{$2:?-([^}]*)\}\"\$/\1/p" "$1"
}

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
  bash -c '[[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+@sha256:[0-9a-f]{64}$ ]]' _ "$(default_of "$PG" CNPG_IMAGE_TAG)"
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
{ fn "$PG" warn_cnpg_chart_drift; fn "$PG" cnpg_operator_minor; fn "$PG" install_barman_plugin; } > "$WORK/pg.sh"
PIN_CHART="$(default_of "$PG" CNPG_VERSION)" PIN_TAG="$(default_of "$PG" CNPG_IMAGE_TAG)"
pg() { # <live operator chart> <live operator image> <function> -> its output and "rc=<n>"
  # The variables and helpers are read by the sourced functions.
  # shellcheck disable=SC2034,SC2329
  ( set +e
    log() { :; }; info() { echo "info $*"; }; warn() { echo "warn $*"; }; err() { echo "err $*"; }
    wal_archive_enabled() { true; }
    helm() { echo "helm $*"; }
    live_chart_label="$1" live_operator_image="$2"
    kubectl() {
      case "$*" in
        *"get crd"*) return 0 ;;
        *plugin-barman-cloud*jsonpath*) printf '' ;;
        *helm*chart*) printf '%s' "$live_chart_label" ;;
        *image*) printf '%s' "$live_operator_image" ;;
      esac
    }
    CNPG_NAMESPACE=cnpg-system ENV_NAME=fake
    CNPG_VERSION="$PIN_CHART" CNPG_IMAGE_TAG="${CASE_TAG-$PIN_TAG}" BARMAN_PLUGIN_CHART_VERSION=9.9.9
    # shellcheck disable=SC1091
    source "$WORK/pg.sh"
    ( "$3" ); echo "rc=$?" )
}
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
check "the install passes the image tag" grep -qF -- '--set "image.tag=${CNPG_IMAGE_TAG}"' "$PG"
out="$(pg x "$IMG:1.29.4" install_barman_plugin)"
check "plugin: operator 1.29 is refused" contains "$out" "CloudNativePG operator 1.29 is too old"
check "plugin: refused before any helm call" lacks "$out" "helm "
check "plugin: refused with exit 1" contains "$out" "rc=1"
out="$(pg x "$IMG:1.30.0@sha256:abc" install_barman_plugin)"
check "plugin: operator 1.30 is accepted" contains "$out" "helm upgrade --install plugin-barman-cloud"

# --- 3. the MySQL exporter's password --------------------------------------------------------------
echo "== 3. mysql.sh: exporter user and Secret carry the same password"
fn "$MY" deploy_mysql_exporter > "$WORK/my.sh"
# shellcheck disable=SC2329  # helpers of the sourced function
my() { # <password in the live Secret, or empty>
( log() { :; }; info() { :; }; warn() { echo "warn $*"; }
  get_mysql_root_password() { echo rootpw; }; get_mysql_pod() { echo mysql-0; }; get_mysql_host() { echo mysql; }
  mysql_root() { cat > "$WORK/sql"; }
  apply_mysql_secret() { printf '%s' "$5" > "$WORK/secret-password"; }
  live="$1"
  kubectl() {
    case "$*" in
      *"get secret mysql-exporter-credentials"*) [[ -n "$live" ]] && printf '%s' "$live" | base64 ;;
      *apply*) cat > "$WORK/exporter.yaml" ;;
    esac
  }
  # shellcheck disable=SC2034
  NAMESPACE_MYSQL=mysql
  # shellcheck disable=SC1091
  source "$WORK/my.sh"
  deploy_mysql_exporter )
}
my ""
pw="$(cat "$WORK/secret-password")"
sql="$(cat "$WORK/sql")"
check "a password was generated" [ -n "$pw" ]
check "an existing user gets the Secret's password" contains "$sql" "ALTER USER 'exporter'@'%' IDENTIFIED BY '${pw}' WITH MAX_USER_CONNECTIONS 3;"
check "the user is created first" contains "${sql%%ALTER USER*}" "CREATE USER IF NOT EXISTS 'exporter'@'%' IDENTIFIED BY '${pw}'"
my "already-there"
check "a re-run keeps the Secret's password" [ "$(cat "$WORK/secret-password")" = "already-there" ]
check "... and sets it on the user" contains "$(cat "$WORK/sql")" "ALTER USER 'exporter'@'%' IDENTIFIED BY 'already-there'"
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

echo
if (( failures > 0 )); then echo "$failures check(s) failed"; exit 1; fi
echo "all checks passed"
