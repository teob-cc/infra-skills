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
#      carries both pins; the Barman Cloud plugin is not installed beside an operator older than
#      1.30, and one that is there is left alone; the default operator image goes with its own chart
#      version only; a read that fails is never taken for "not installed" (operator, plugin, cluster,
#      Secrets, pods, the folders and files of saved Secrets) and a failed write fails the run;
#      a generated password survives a failed apply, and is on no command line and in no trace; from
#      a file with several objects, or a List, only the one Secret is applied, and only when it is
#      complete; a saved copy is found whatever part of it SOPS encrypted (with the real sops and a
#      throwaway age key too, when sops and age-keygen are installed), and a file with YAML that yq
#      reads in another way than kubectl (merge keys above all) stops the run;
#   3. mysql.sh: the exporter's user and Secret get one password, a re-run keeps it, a changed one
#      restarts the exporter; a failed read, SQL statement or write stops the run before the next
#      step; no password is in a trace (bash -x); one with an unsupported character is refused; the
#      user is changed only when it was there with another password (the stand-in for MySQL refuses
#      ALTER USER with the same password, as password_history=1 does);
#   4. observability.sh: the prune-dashboards init container deletes the dashboard files that the
#      values no longer list, and nothing else, also when a provider folder is a link; without the
#      whole list, or with a name that Helm could read as another one, there is no such container;
#      4b. a read that fails (a timeout, a refusal) is never taken for "not there", in this script and
#      in the smaller ones (minio, nexus, scylla, runners, join-worker, grafana-mcp-token, GPU daemon):
#      the run stops, names the object and writes nothing; an existing Secret never gets a placeholder;
#      under bash -x Grafana's secrets are neither in the trace nor in an argument;
#   5. the pins arrive in the rendered manifests: a misspelt chart value is ignored by Helm without
#      an error, so each pinned chart is rendered and its image compared with the pin;
#   6. tools/sops/apply.sh: without a private folder nothing is decrypted or applied, and a run
#      leaves no decrypted file behind.
# When a Secret is refused, the kubectl stand-ins print it in their error, as kubectl apply does with
# its patch: none of the three scripts may let that text through.
#
# Usage: tests/component-pins/run.sh        (needs bash, yq, jq, helm, openssl)
# Literal ${...} in single quotes below are code the tests look for, not expansions.
# shellcheck disable=SC2016
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
own_proxy="$(export -p | grep -iE ' (http|https|all|no)_proxy=' || true)"   # for the charts of section 5 only
# shellcheck source=tests/no-network.sh
source "$REPO/tests/no-network.sh"
for tool in yq jq helm openssl; do
  command -v "$tool" >/dev/null 2>&1 || { echo "Missing: $tool" >&2; exit 1; }
done
WORK="$(mktemp -d -t component-pins-test-XXXXXX)"
trap 'rm -rf "$WORK"' EXIT
COMMON="$REPO/tools/provision-common.sh"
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
# hidden <output>: a refused Secret was reported, without the error of the kubectl stand-in.
hidden() { [[ "$1" == *"error is not shown"* && "$1" != *"the patch:"* ]]; }
fn() { # <file> <name>: one function of a script, from `name() {` to the closing `}` line; with _name, if name
  local out # is the one-line guard around it
  out="$(sed -nE -e "/^$2\(\) \{ provision::without_xtrace _$2( .*)?; \}\$/p" -e "/^_?$2\(\) \{( #.*)?\$/,/^}\$/p" "$1")"
  [[ -n "$out" ]] || { echo "function $2 not found in $1" >&2; exit 1; }
  printf '%s\n' "$out"
}
fn_if() { # like fn, but nothing for a function the script does not have (an older script)
  awk -v name="$2" '
    !inside && (index($0, name "() ") == 1 || index($0, "_" name "() ") == 1) {
      if ($0 ~ /^[^ ]+\(\) [{(] .*[})]$/) { print; next }
      inside = 1
    }
    inside { print }
    inside && /^[})]$/ { inside = 0 }' "$1"
}
# What a stubbed kubectl read does: answer <present|absent|fail|forbidden> <output> <kubectl args...>, the way
# kubectl does it: NotFound is an error unless --ignore-not-found is given, a timeout always is one.
# shellcheck disable=SC2329
answer() {
  local state="$1" out="$2"; shift 2
  case "$state" in
    present) printf '%s' "$out" ;;
    absent) [[ "$*" == *--ignore-not-found* ]] || { echo 'Error from server (NotFound): not found' >&2; return 1; } ;;
    forbidden) echo 'Error from server (Forbidden): this user cannot get the resource' >&2; return 1 ;;
    *) echo 'Unable to connect to the server: net/http: TLS handshake timeout' >&2; return 1 ;;
  esac
}
# The state of the database cluster: CLUSTER, and CLUSTER_AFTER once the run has written something.
# shellcheck disable=SC2329
cluster_state() {
  if [[ -n "${CLUSTER_AFTER:-}" ]] && grep -qE '^kubectl .*(apply|patch)' "$CALLS"; then echo "$CLUSTER_AFTER"
  else echo "${CLUSTER:-present}"; fi
}
# base64 that does not work: fail (cannot encode), decoder (decodes, then fails), newline (encodes one
# line break more).
# shellcheck disable=SC2329
broken_base64() { # <mode> <base64 args...>
  local mode="$1"; shift
  case "$mode $*" in
    fail*-d*|newline*-d*) command base64 "$@" ;;
    fail*) return 1 ;;
    decoder*-d*) command base64 "$@"; return 1 ;;
    newline*) { cat; echo; } | command base64 "$@" ;;
    *) command base64 "$@" ;;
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
{ sed -n '/^PROVISION_GUARD_[A-Z]*=/p' "$COMMON"
  for f in provision::error provision::without_xtrace provision::xtrace_off provision::xtrace_restore provision::read_live provision::read_secret \
    provision::apply_secret_value provision::is_set provision::yaml_value provision::random_base64 provision::random_without provision::random_hex provision::_guard_add provision::_guard_drop \
    provision::_guard_clean provision::_guard_on_exit provision::_guard_on_signal; do
    grep -E "^$f\\(\\) \\{.*\\}\$" "$COMMON" || fn_if "$COMMON" "$f"
  done
  for f in provision::_read_live provision::_read_secret provision::helm_releases provision::read_helm_release \
    provision::_secret_write_error provision::_apply_secret_value provision::_is_set provision::_yaml_value provision::_random_base64 provision::_random_without provision::_random_hex provision::curl_auth_cfg provision::grafana_api provision::yaml_get; do fn_if "$COMMON" "$f"; done
} > "$WORK/xtrace.sh"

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

check "curl-test-pod.sh: its image has a tag and a digest" \
  bash -c '[[ "$1" =~ ^--image=curlimages/curl:[0-9.]+@sha256:[0-9a-f]{64}$ ]]' _ "$(grep -oE -- '--image=[^ ]*' "$REPO/tools/debug/curl-test-pod.sh")"
v="$(default_of "$PG" BARMAN_PLUGIN_CHART_VERSION)"
check "the Barman Cloud plugin's chart is 0.9.0, as the manual says" \
  bash -c '[[ "$1" == 0.9.0 ]] && grep -qF "\`BARMAN_PLUGIN_CHART_VERSION\`, default $1," "$2"' _ "$v" "$REPO/docs/POSTGRES-BACKUP.md"

while IFS=$'\t' read -r name ref; do
  check "charts/amneziawg: $name has a tag and a digest" \
    bash -c '[[ "$1" =~ ^[^\ :@]+:[0-9][^\ :@]*@sha256:[0-9a-f]{64}$ ]]' _ "$ref"
done < <(yq '.images | del(.pullPolicy) | to_entries | .[] | .key + "\t" + .value' "$REPO/charts/amneziawg/values.yaml")

# --- 2. CloudNativePG and the Barman Cloud plugin ------------------------------------------------
echo "== 2. postgres.sh: operator drift, plugin minimum"
{ cat "$WORK/xtrace.sh"
  for f in live_primary_pod yaml_objects secret_in_file saved_copy only_secret secret_manifest ensure_generated_secret pg_backup_s3_manifest \
           pg_readonly_manifest ensure_cluster_login_secret; do fn_if "$PG" "$f"; done
  for f in warn_cnpg_chart_drift install_cnpg_operator cnpg_operator_minor install_barman_plugin \
           ensure_backup_s3_secret ensure_pg_readonly_secret create_postgres_cluster pg_readonly_role_json \
           ensure_pg_readonly_role ensure_cluster_backup deploy_postgres_exporter ensure_backup_object_store \
           ensure_minio_bucket_and_user; do fn "$PG" "$f"; done
} > "$WORK/pg.sh"
# Two functions that create_postgres_cluster calls; a stub there, the real one when asked for.
for f in enable_pgvector_extension warn_pg_hba_md5; do fn "$PG" "$f" > "$WORK/$f.sh"; done
CALLS="$WORK/calls"   # every changing call, one per line
# pg <live operator chart> <live operator image> <function> -> its output and "rc=<n>". States of
# the live objects (present, absent, fail) come from OPERATOR, CRD, CERT_MANAGER, PLUGIN, CLUSTER
# and SECRET (one Secret: SUPERUSER, APP, RO), PODS; OPERATOR_FIELDS, PLUGIN_FIELDS and CLUSTER_FIELDS
# are the reads of single fields. APPLY=fail and ALTER=fail make a write fail, RO_ROLE is
# PG_READONLY_ROLE, B64 is the mode of broken_base64, TRACE=1 runs the function under set -x. What was applied is in $WORK/applied.
CLUSTER_JSON='{"spec":{"managed":{"roles":[]},"plugins":[{"name":"barman","isWALArchiver":true,"parameters":{"barmanObjectName":"store"}}]},
  "status":{"managedRolesStatus":{"byStatus":{"reconciled":["reader"]}},"conditions":[{"type":"ContinuousArchiving","status":"True"}]}}'
pg() {
  # The variables and helpers are read by the sourced functions.
  # shellcheck disable=SC2034,SC2329
  ( : > "$CALLS"; : > "$WORK/applied"
    log() { :; }; info() { echo "info $*"; }; warn() { echo "warn $*" >&2; }; err() { echo "err $*" >&2; }
    wal_archive_enabled() { true; }
    enable_pgvector_extension() { :; }; warn_pg_hba_md5() { :; }
    provision::assert_plaintext_ignored() { :; }
    sleep() { :; }
    # Another password at every call, so that a second one shows, as long as `openssl rand -base64 <bytes>` gives it.
    openssl() {
      local v p
      echo "openssl $*" >> "$CALLS"; echo x >> "$WORK/openssl"
      v="generated$(grep -c x "$WORK/openssl")$(printf 'x%.0s' {1..64})"; p="=="; echo "${v:0:($3*4+2)/3}${p:0:(3-$3%3)%3}"
    }
    # <file>.clear is the decrypted text of a file whose metadata is encrypted too. SOPS=real: sops itself.
    sops() {
      case "${SOPS:-present}" in
        real) command sops "$@" ;;
        present) if [[ -f "$2.clear" ]]; then cat "$2.clear"; else cat "$2"; fi ;;
        *) echo 'Could not decrypt value: Input string saved-value does not match' >&2; return 1 ;;
      esac
    }
    [[ "${B64:-ok}" == ok ]] || base64() { broken_base64 "$B64" "$@"; }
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
        *"get cluster"*phase*) answer "$(cluster_state)" 'Cluster in healthy state' "$@" ;;
        *"get cluster"*readyInstances*) answer "$(cluster_state)" 1 "$@" ;;
        *"get cluster"*imageName*) answer "${CLUSTER_FIELDS:-$(cluster_state)}" live-image "$@" ;;
        *"get cluster"*"-o json"|*"get cluster"*"-o json "*) answer "$(cluster_state)" "$CLUSTER_JSON" "$@" ;;
        *"get cluster"*) answer "$(cluster_state)" cluster/postgres-cluster "$@" ;;
        *"get secret postgres-cluster-superuser"*) answer "${SUPERUSER:-present}" c3VwZXJzZWNyZXQ= "$@" ;;
        *"get secret postgres-cluster-app"*) answer "${APP:-present}" secret/app "$@" ;;
        *"get secret ro "*) answer "${RO:-${SECRET:-present}}" secret/ro "$@" ;;
        *"get deploy minio"*) answer "${MINIO:-present}" deployment/minio "$@" ;;
        *"get secret s3 "*ACCESS*) answer "${S3_FIELDS:-present}" "${S3_VALUE:-bWFya2VyLXMz}" "$@" ;;
        *"get secret"*) answer "${SECRET:-present}" secret/x "$@" ;;
        *"get pod"*) answer "${PODS:-present}" postgres-cluster-1 "$@" ;;
        *"rollout status"*) ;;
        *"exec "*) echo "kubectl $*" >> "$CALLS"; [[ "$*" == *" -At "* || "${ALTER:-ok}" == ok ]] ;;
        *) echo "kubectl $*" >> "$CALLS"
           case "$*" in
             *"-f -"*) cat >> "$WORK/applied" ;;
             *"apply -f "*) cat "${!#}" >> "$WORK/applied" ;;
           esac
           [[ "${APPLY:-ok}" == ok ]] || { echo "error: the server was unable to return a response, the patch: $(cat "$WORK/applied")" >&2; return 1; } ;;
      esac
    }
    SKIP_OPERATOR=false FORCE_CLEANUP=false REPO_ROOT="${CASE_REPO:-/nonexistent}" ENVS_ROOT="$WORK/envs"
    CNPG_NAMESPACE=cnpg-system NAMESPACE_POSTGRES=postgres NAMESPACE_MINIO=minio ENV_NAME=fake
    CNPG_VERSION="$PIN_CHART" CNPG_IMAGE_TAG="${CASE_TAG-$PIN_TAG}" BARMAN_PLUGIN_CHART_VERSION=9.9.9
    BARMAN_PLUGIN_NAME=barman PG_BACKUP_OBJECTSTORE=store PG_BACKUP_SERVER_NAME='' PG_BACKUP_BUCKET=b
    PG_BACKUP_S3_SECRET=s3 PG_BACKUP_S3_USER=u PG_BACKUP_SOPS_FILE=s3.yaml
    PG_BACKUP_SCHEDULE=x PG_BACKUP_RETENTION=7d PG_BACKUP_ENDPOINT=http://minio.test
    PG_READONLY_ROLE="${RO_ROLE-}" PG_READONLY_SECRET=ro PG_READONLY_SOPS_FILE=ro.yaml PG_RECOVER_FROM=''
    barman_plugin_json() { echo '{}'; }
    # Every POSTGRES_* setting of the Cluster manifest.
    while IFS= read -r v; do printf -v "$v" x; done < <(grep -oE 'POSTGRES_[A-Z_]+' "$WORK/pg.sh" | grep -v '^POSTGRES_$' | sort -u)
    # shellcheck disable=SC1091
    source "$WORK/pg.sh"
    # shellcheck disable=SC1090
    [[ ! -f "$WORK/$3.sh" ]] || source "$WORK/$3.sh"
    set +e
    ( set -e; [[ -z "${TRACE:-}" ]] || set -x
      # COND=1: called before ||, as its callers do; set -e is off inside it then.
      if [[ -n "${COND:-}" ]]; then "$3" || exit 1; else "$3"; fi ) 2>&1; echo "rc=$?" )
}
changed_nothing() { [[ ! -s "$CALLS" ]]; }
not_called() { ! grep -q -- "$1" "$CALLS"; }
fresh_envs() { rm -rf "$WORK/envs"; mkdir -p "$WORK/envs/fake/secrets.sops"; }
IMG=registry.example.test:5000/cloudnative-pg/cloudnative-pg
out="$(pg "cloudnative-pg-$PIN_CHART" "$IMG:$PIN_TAG" warn_cnpg_chart_drift)"
check "same chart, same image -> no warning" lacks "$out" "warn "
out="$(pg "cloudnative-pg-$PIN_CHART" "$IMG:${PIN_TAG%%@*}" warn_cnpg_chart_drift)"
check "same chart, same tag without a digest -> no warning" lacks "$out" "warn "
out="$(pg "cloudnative-pg-$PIN_CHART" "$IMG:1.2.3" warn_cnpg_chart_drift)"
check "same chart, another image -> warns" contains "$out" "image tag 1.2.3; the pins are chart $PIN_CHART"
check "the command carries both pins" contains "$out" "--version $PIN_CHART --set image.tag=$PIN_TAG --reset-values"
other="${PIN_TAG%%@*}@sha256:$(printf 'ab%.0s' {1..32})"
out="$(pg "cloudnative-pg-$PIN_CHART" "$IMG:$other" warn_cnpg_chart_drift)"
check "same chart, same tag, another digest -> warns, with that digest" contains "$out" "image tag $other; the pins are chart $PIN_CHART"
out="$(CASE_TAG="${PIN_TAG%%@*}" pg "cloudnative-pg-$PIN_CHART" "$IMG:$PIN_TAG" warn_cnpg_chart_drift)"
check "same chart, same tag, a pin without a digest -> no warning" lacks "$out" "warn "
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
out="$(PLUGIN=present PLUGIN_CHART=plugin-barman-cloud-0.8.1 pg x "$IMG:1.29.4" install_barman_plugin)"
check "plugin: one that is there beside operator 1.29 -> left alone, exit 0, a warning" \
  bash -c '[[ "$1" == *"warn "*"Upgrade the"*rc=0 && ! -s "$2" ]]' _ "$out" "$CALLS"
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
fresh_envs
for f in ensure_backup_s3_secret ensure_pg_readonly_secret; do
  out="$(SECRET=fail pg x x "$f")"
  check "$f: failed read -> no new key" changed_nothing
  check "$f: failed read -> reports failure" contains "$out" "rc=1"
  out="$(SECRET=absent pg x x "$f")"
  check "$f: absent -> a key is generated" grep -q '^openssl rand' "$CALLS"
done

# A value that this script makes up once: failed writes, reruns, the SOPS copy.
mkdir -p "$WORK/repo/tools/sops"
cat > "$WORK/repo/tools/sops/encrypt.sh" <<EOF
#!/usr/bin/env bash
sed -E 's/(password|ACCESS_SECRET_KEY): .*/\1: ENC[x]/' "$WORK/envs/\$1/secrets.plain/\$2" > "$WORK/envs/\$1/secrets.sops/\$2"
EOF
mkdir -p "$WORK/repo-refuses/tools/sops"
printf '#!/bin/sh\necho "saved-value in $2 is no good" >&2; exit 1\n' > "$WORK/repo-refuses/tools/sops/encrypt.sh"
chmod +x "$WORK"/repo*/tools/sops/encrypt.sh
field() { yq -N '.stringData | (.password // .ACCESS_SECRET_KEY)' "$1"; }
applied_objects() { yq -N -o=json -I=0 '.' "$WORK/applied" | jq -r '.kind + "/" + .metadata.name' | tr '\n' ' '; }
# A throwaway key, and no key or setting of the person who runs this.
age_recipient=''
if command -v sops >/dev/null 2>&1 && command -v age-keygen >/dev/null 2>&1; then
  unset "${!SOPS_@}"
  mkdir "$WORK/home"
  export HOME="$WORK/home" XDG_CONFIG_HOME="$WORK/home" SOPS_AGE_KEY_FILE="$WORK/age.txt" SOPS_CONFIG="$WORK/sops.yaml"
  echo '{}' > "$SOPS_CONFIG"
  age-keygen -o "$SOPS_AGE_KEY_FILE" 2>/dev/null
  age_recipient="$(age-keygen -y "$SOPS_AGE_KEY_FILE")"
else
  echo "skip  the checks with the real sops: sops or age-keygen is not installed"
fi
RO_ROLE=reader   # the script has checked it by then
for c in "ensure_backup_s3_secret s3" "ensure_pg_readonly_secret ro"; do
  read -r f name <<< "$c"
  plain="$WORK/envs/fake/secrets.plain/$name.yaml" copy="$WORK/envs/fake/secrets.sops/$name.yaml"
  fresh_envs
  out="$(COND=1 SECRET=absent APPLY=fail pg x x "$f")"
  check "$f: failed apply -> reports failure" contains "$out" "rc=1"
  check "$f: failed apply -> kubectl's error, which can hold the value, is not shown" hidden "$out"
  before="$(field "$plain")"
  out="$(SECRET=absent pg x x "$f")"
  check "$f: the rerun applies the value of the failed run, not a second one" \
    bash -c '[[ -n "$1" && "$1" == "$2" && "$1" == "$3" && "$4" == *rc=0 ]]' _ "$before" "$(field "$WORK/applied")" "$(field "$plain")" "$out"
  check "$f: ... and generates none" not_called '^openssl'
  fresh_envs
  out="$(SECRET=absent CASE_REPO="$WORK/repo-refuses" pg x x "$f")"
  check "$f: failed encryption -> a warning that names the file, without the error; the plaintext stays" \
    bash -c '[[ "$1" == *"could not SOPS-encrypt"*"secrets.plain/$2.yaml"*"encrypt.sh fake $2.yaml"*rc=0 && "$1" != *saved-value* && -s "$3" ]]' _ "$out" "$name" "$plain"
  # A name that an earlier version of the script wrote to first, readable for everybody.
  fresh_envs; mkdir "${plain%/*}"; echo old > "$plain.tmp"; chmod 0644 "$plain.tmp"
  SECRET=absent pg x x "$f" >/dev/null
  check "$f: the plaintext has mode 0600, also beside an old .tmp file, and no other file is left" \
    bash -c '[[ -n "$(find "$1" -perm 0600)" && "$(ls -A "${1%/*}")" == "$2.yaml"$'"'\\n'"'"$2.yaml.tmp" ]]' _ "$plain" "$name"
  fresh_envs
  out="$(SECRET=absent CASE_REPO="$WORK/repo" pg x x "$f")"
  check "$f: encrypted -> the plaintext is gone, the SOPS copy is there" \
    bash -c '[[ "$1" == *"commit it in the envs repo"*rc=0 && ! -e "$2" && -s "$3" ]]' _ "$out" "$plain" "$copy"
  out="$(SECRET=absent pg x x "$f")"
  check "$f: with a SOPS copy -> applies that one, generates none" \
    bash -c '[[ "$1" == *rc=0 && -s "$2/applied" ]] && ! grep -q "^openssl" "$2/calls"' _ "$out" "$WORK"
  out="$(COND=1 SECRET=absent APPLY=fail pg x x "$f")"
  check "$f: SOPS copy, failed apply -> failure, and not 'could not decrypt'" \
    bash -c '[[ "$1" == *"Could not apply"*rc=1 && "$1" != *"not decrypt"* ]]' _ "$out"
  check "$f: ... and kubectl's error is not shown" hidden "$out"
  out="$(SECRET=absent SOPS=fail pg x x "$f")"
  check "$f: SOPS copy that cannot be decrypted -> failure, nothing applied" \
    bash -c '[[ "$1" == *"Could not decrypt"*rc=1 && ! -s "$2" ]]' _ "$out" "$WORK/applied"
  check "$f: ... and the error of sops, which can quote a value, is not shown" lacks "$out" saved-value
  printf 'kind: Secret\n  bad: [\n' > "$copy"
  out="$(SECRET=absent pg x x "$f")"
  check "$f: unreadable SOPS copy -> failure, no new value" bash -c '[[ "$1" == *rc=1 && ! -s "$2" ]]' _ "$out" "$CALLS"
  printf 'kind: Secret\nmetadata: {name: other, namespace: postgres}\n' > "$copy"
  out="$(SECRET=absent pg x x "$f")"
  check "$f: another Secret in that SOPS file -> failure, no new value" bash -c '[[ "$1" == *rc=1 && ! -s "$2" ]]' _ "$out" "$CALLS"

  # The same rules for the SOPS copy and for a plaintext that an earlier run left.
  key=password other_key=username
  [[ "$name" == ro ]] || key=ACCESS_SECRET_KEY other_key=ACCESS_KEY_ID
  mine="{apiVersion: v1, kind: Secret, metadata: {name: $name, namespace: postgres}, stringData: {$other_key: u, $key: saved-value}}"
  for file in "$copy" "$plain"; do
    fresh_envs; mkdir -p "${file%/*}"
    printf '%s\n---\n' '{apiVersion: v1, kind: ConfigMap, metadata: {name: unrelated, namespace: postgres}}' "$mine" \
      "{apiVersion: v1, kind: Secret, metadata: {name: $name, namespace: elsewhere}, stringData: {$key: z}}" > "$file"
    out="$(SECRET=absent pg x x "$f")"
    check "$f: ${file#"$WORK/envs/"} with other objects -> only this Secret is applied" \
      bash -c '[[ "$1" == *rc=0 && "$2" == "Secret/$3 " && "$4" == saved-value ]]' _ "$out" "$(applied_objects)" "$name" "$(field "$WORK/applied")"
    while IFS= read -r c; do
      printf '%s\n' "$c" > "$file"
      out="$(COND=1 SECRET=absent pg x x "$f")"
      check "$f: ${file#"$WORK/envs/"}: ${c#*postgres\}, } -> failure, nothing applied, no new value" \
        bash -c '[[ "$1" == *rc=1 && "$1" != *saved-value* && ! -s "$2" ]]' _ "$out" "$CALLS"
    done <<EOF
{kind: Secret, metadata: {name: $name, namespace: postgres}, stringData: {$other_key: u}}
{kind: Secret, metadata: {name: $name, namespace: postgres}, data: {$other_key: dQ==}}
{kind: Secret, metadata: {name: $name, namespace: postgres}, stringData: {$key: saved-value}}
{kind: Secret, metadata: {name: $name, namespace: postgres}, stringData: {$other_key: u, $key: ""}}
{kind: Secret, metadata: {name: $name, namespace: postgres}, data: {$other_key: dQ==, $key: ""}}
EOF
    printf '%s\n---\n%s\n' "$mine" "$mine" > "$file"
    out="$(COND=1 SECRET=absent pg x x "$f")"
    check "$f: ${file#"$WORK/envs/"}: the Secret twice -> failure, nothing applied" \
      bash -c '[[ "$1" == *rc=1 && ! -s "$2" ]]' _ "$out" "$CALLS"
  done

  # Where a saved copy can be: any name that the SOPS tools take, and never "none" without a look.
  for v in secrets.sops/bundle.yml secrets.sops/bundle.yaml; do
    fresh_envs; printf '%s\n' "$mine" > "$WORK/envs/fake/$v"
    out="$(SECRET=absent pg x x "$f")"
    check "$f: saved in $v -> that value is applied, none generated" \
      bash -c '[[ "$1" == *rc=0 && "$2" == saved-value ]] && ! grep -q "^openssl" "$3"' _ "$out" "$(field "$WORK/applied")" "$CALLS"
  done
  fresh_envs; v="$WORK/envs/fake/secrets.sops/bundle.yml"
  printf 'kind: ENC[x]\nmetadata: {name: "ENC[x]"}\n' > "$v"; printf '%s\n' "$mine" > "$v.clear"
  out="$(SECRET=absent pg x x "$f")"
  check "$f: saved in a file with encrypted metadata -> that value is applied" \
    bash -c '[[ "$1" == *rc=0 && "$2" == saved-value ]]' _ "$out" "$(field "$WORK/applied")"
  out="$(COND=1 SECRET=absent SOPS=fail pg x x "$f")"
  check "$f: ... that cannot be decrypted -> failure, no new value" bash -c '[[ "$1" == *rc=1 && ! -s "$2" ]]' _ "$out" "$CALLS"
  fresh_envs; mkdir "$WORK/envs/fake/secrets.plain"; printf '%s\n' "$mine" > "$WORK/envs/fake/secrets.plain/bundle.yml"
  out="$(COND=1 SECRET=absent pg x x "$f")"
  check "$f: saved only in secrets.plain/bundle.yml -> failure that names it, no new value" \
    bash -c '[[ "$1" == *"fake/secrets.plain/bundle.yml"*rc=1 && "$1" != *saved-value* && ! -s "$2" ]]' _ "$out" "$CALLS"
  # Encrypted names, and Secrets in a List.
  list="{apiVersion: v1, kind: List, items: [{apiVersion: v1, kind: ConfigMap, metadata: {name: unrelated, namespace: postgres}}, $mine]}"
  while IFS='|' read -r what text clear; do
    fresh_envs; v="$WORK/envs/fake/secrets.sops/bundle.yml"
    printf '%s\n' "$text" > "$v"; [[ -z "$clear" ]] || printf '%s\n' "$clear" > "$v.clear"
    out="$(COND=1 SECRET=absent pg x x "$f")"
    check "$f: saved with $what -> only that Secret is applied, none generated" \
      bash -c '[[ "$1" == *rc=0 && "$2" == "Secret/$3 " && "$4" == saved-value ]] && ! grep -q "^openssl" "$5"' _ "$out" "$(applied_objects)" "$name" "$(field "$WORK/applied")" "$CALLS"
    [[ -n "$clear" ]] || continue
    out="$(COND=1 SECRET=absent SOPS=fail pg x x "$f")"
    check "$f: ... not to be decrypted -> failure, no new value, nothing quoted" \
      bash -c '[[ "$1" == *rc=1 && "$1" != *saved-value* && ! -s "$2" ]]' _ "$out" "$CALLS"
  done <<EOF
a readable kind and an encrypted name|{kind: Secret, metadata: {name: "ENC[x]", namespace: postgres}}|$mine
a readable kind and an encrypted namespace|{kind: Secret, metadata: {name: $name, namespace: "ENC[x]"}}|$mine
encrypted names in a List|{kind: List, items: [{kind: ConfigMap, metadata: {name: x}}, {kind: Secret, metadata: {name: "ENC[x]"}}]}|$list
encrypted kinds in a List|{kind: List, items: [{kind: "ENC[x]", metadata: {name: $name, namespace: postgres}}]}|$list
a List|$list|
EOF
  fresh_envs; mkdir "$WORK/envs/fake/secrets.plain"; printf '%s\n' "$list" > "$WORK/envs/fake/secrets.plain/bundle.yml"
  out="$(COND=1 SECRET=absent pg x x "$f")"
  check "$f: a List only in secrets.plain/bundle.yml -> failure that names it, no new value" \
    bash -c '[[ "$1" == *"fake/secrets.plain/bundle.yml"*rc=1 && "$1" != *saved-value* && ! -s "$2" ]]' _ "$out" "$CALLS"
  fresh_envs; printf '%s\n' "{kind: SecretList, items: [${mine/kind: Secret, /}]}" > "$WORK/envs/fake/secrets.sops/bundle.yml"
  out="$(COND=1 SECRET=absent pg x x "$f")"
  check "$f: in a SecretList, without a kind of its own -> failure, no new value" \
    bash -c '[[ "$1" == *"bundle.yml"*rc=1 && ! -s "$2" ]]' _ "$out" "$CALLS"
  if [[ -n "$age_recipient" ]]; then
    for regex in '' '^(metadata|data|stringData)$' '^(data|stringData)$'; do
      for doc in "one Secret|$mine" "a List|$list"; do
        fresh_envs; v="$WORK/envs/fake/secrets.sops/bundle.yml"; printf '%s\n' "${doc#*|}" > "$WORK/clear.yaml"
        command sops --encrypt --age "$age_recipient" ${regex:+--encrypted-regex "$regex"} "$WORK/clear.yaml" > "$v"
        out="$(COND=1 SECRET=absent SOPS=real pg x x "$f")"
        check "$f: real sops, encrypted_regex '$regex', ${doc%%|*} -> only that Secret is applied, none generated" \
          bash -c '[[ "$1" == *rc=0 && "$2" == "Secret/$3 " && "$4" == saved-value ]] && ! grep -q "^openssl" "$5"' _ "$out" "$(applied_objects)" "$name" "$(field "$WORK/applied")" "$CALLS"
        out="$(COND=1 SECRET=absent SOPS=real SOPS_AGE_KEY_FILE=/dev/null pg x x "$f")"
        check "$f: ... without the age key -> failure, no new value" bash -c '[[ "$1" == *rc=1 && ! -s "$2" ]]' _ "$out" "$CALLS"
      done
    done
  fi
  # YAML that yq's JSON does not show as kubectl reads it. Each case holds the Secret; \n is a line break.
  vals="stringData: {$other_key: u, $key: saved-value}"
  while IFS='~' read -r what text; do
    for v in secrets.sops secrets.plain; do
      fresh_envs; mkdir -p "$WORK/envs/fake/$v"; printf '%b\n' "$text" > "$WORK/envs/fake/$v/bundle.yml"
      out="$(COND=1 SECRET=absent pg x x "$f")"
      check "$f: $what in $v -> failure that names the file and the reason, no new value" \
        bash -c '[[ "$1" == *"/bundle.yml"*"merge keys (<<)"*rc=1 && "$1" != *saved-value* && ! -s "$2" ]]' _ "$out" "$CALLS"
    done
    fresh_envs; v="$WORK/envs/fake/secrets.sops/bundle.yml"
    printf 'kind: ENC[x]\n' > "$v"; printf '%b\n' "$text" > "$v.clear"
    out="$(COND=1 SECRET=absent pg x x "$f")"
    check "$f: $what, seen after decryption only -> failure, no new value" \
      bash -c '[[ "$1" == *"/bundle.yml"*"merge keys (<<)"*rc=1 && ! -s "$2" ]]' _ "$out" "$CALLS"
    fresh_envs; mkdir "${plain%/*}"; printf '%b\n' "$text" > "$plain"
    out="$(COND=1 SECRET=absent pg x x "$f")"
    check "$f: $what in the plaintext of an earlier run -> failure with the reason, nothing applied" \
      bash -c '[[ "$1" == *"merge keys (<<)"*rc=1 && ! -s "$2" ]]' _ "$out" "$CALLS"
  done <<EOF
a merged name~{kind: Secret, metadata: {namespace: postgres, <<: {name: $name}}, $vals}
a merged name with the tag that SOPS writes~kind: Secret\nmetadata:\n    namespace: postgres\n    !!merge <<:\n        name: $name\n$vals
a merged namespace~{kind: Secret, metadata: {name: $name, <<: {namespace: postgres}}, $vals}
a merged name in a List~{kind: List, items: [{kind: Secret, metadata: {namespace: postgres, <<: {name: $name}}, $vals}]}
a merged name in a map with a tag~{kind: Secret, metadata: !a {namespace: postgres, <<: {name: $name}}, $vals}
a merge key in quotes~{kind: Secret, metadata: {namespace: postgres, "<<": {name: $name}}, $vals}
merged metadata, in the second document~kind: ConfigMap\n---\nkind: Secret\n<<: {metadata: {name: $name, namespace: postgres}}\n$vals
a merged name, with another document after it~{kind: Secret, metadata: {namespace: postgres, <<: {name: $name}}, $vals}\n---\nkind: ConfigMap
a name that is there twice~{kind: Secret, metadata: {name: $name, namespace: postgres, name: other}, $vals}
metadata that is there twice~{kind: Secret, metadata: {name: $name, namespace: postgres}, $vals, metadata: {labels: {a: b}}}
a !!binary name~{kind: Secret, metadata: {name: !!binary $(printf '%s' "$name" | base64), namespace: postgres}, $vals}
a name that is there twice, in a map with a tag~{kind: Secret, metadata: !a {name: $name, namespace: postgres, name: other}, $vals}
a !!binary name in a map with a tag~{kind: Secret, metadata: !a {name: !!binary $(printf '%s' "$name" | base64), namespace: postgres}, $vals}
a !!binary key~{kind: Secret, metadata: {!!binary bmFtZQ==: $name, namespace: postgres}, $vals}
EOF
  while IFS='~' read -r what text; do
    fresh_envs; printf '%b\n' "$text" > "$WORK/envs/fake/secrets.sops/bundle.yml"
    out="$(COND=1 SECRET=absent pg x x "$f")"
    check "$f: $what -> the saved value is applied, none generated" \
      bash -c '[[ "$1" == *rc=0 && "$2" == "Secret/$3 " && "$4" == saved-value ]] && ! grep -q "^openssl" "$5"' _ "$out" "$(applied_objects)" "$name" "$(field "$WORK/applied")" "$CALLS"
  done <<EOF
values and a comment with <<~# <<: {a: b}\n{kind: Secret, metadata: {name: $name, namespace: postgres, annotations: {a: "<<", b: "x\\n<<: y"}}, $vals}
another object with a key twice and a !!binary value~{kind: ConfigMap, data: {a: b, a: c}, binaryData: {d: !!binary cm8=}}\n---\n{kind: Secret, metadata: {name: $name, namespace: postgres}, $vals}
aliases for the metadata, a name and a key~m: &m {name: &n $name, namespace: postgres}\nk: &k kind\n*k : Secret\nmetadata: *m\n$vals
tags on the kind, the name and the metadata~{kind: !a Secret, metadata: !b {name: !c $name, namespace: !!str postgres}, $vals}
documents with a directive, an end mark and an empty one~%YAML 1.1\n---\n---\nkind: ConfigMap\n...\n---\n{kind: Secret, metadata: {name: $name, namespace: postgres}, $vals}\n---
EOF
  if [[ -n "$age_recipient" ]]; then
    for regex in '' '^(metadata|data|stringData)$' '^(data|stringData)$'; do
      while IFS='~' read -r what text; do
        fresh_envs; v="$WORK/envs/fake/secrets.sops/bundle.yml"; printf '%s\n' "$text" > "$WORK/clear.yaml"
        command sops --encrypt --age "$age_recipient" ${regex:+--encrypted-regex "$regex"} "$WORK/clear.yaml" > "$v"
        out="$(COND=1 SECRET=absent SOPS=real pg x x "$f")"
        check "$f: real sops, encrypted_regex '$regex', $what -> failure with the reason, no new value" \
          bash -c 'grep -qF "!!merge <<:" "$3" && [[ "$1" == *"/bundle.yml"*"merge keys (<<)"*rc=1 && ! -s "$2" ]]' _ "$out" "$CALLS" "$v"
      done <<EOF
a merged name~{kind: Secret, metadata: {namespace: postgres, <<: {name: $name}}, $vals}
a merged namespace~{kind: Secret, metadata: {name: $name, <<: {namespace: postgres}}, $vals}
a merged name in a List~{kind: List, items: [{kind: Secret, metadata: {namespace: postgres, <<: {name: $name}}, $vals}]}
EOF
    done
  fi
  # base64 with line breaks: the API server takes it, and gets it as it was saved.
  for b in '"c2F2ZWQt\ndmFsdWU=\n"' '"c2F2ZWQt\r\ndmFsdWU="'; do
    for file in "$copy" "$plain"; do
      fresh_envs; mkdir -p "${file%/*}"
      printf '{kind: Secret, metadata: {name: %s, namespace: postgres}, data: {%s: dQ==, %s: %s}}\n' "$name" "$other_key" "$key" "$b" > "$file"
      out="$(COND=1 SECRET=absent pg x x "$f")"
      check "$f: ${file#"$WORK/envs/"} with line breaks in its base64 ($b) -> applied as it is" \
        bash -c '[[ "$1" == *rc=0 && "$2" == "$3" ]]' _ "$out" "$(yq -N -o=json '.' "$WORK/applied" | jq -c ".data.$key")" "$b"
    done
  done
  fresh_envs
  printf 'kind: Secret\nmetadata: {name: %s, namespace: postgres}\ndata:\n  %s: dQ==\n  %s: |\n    c2F2ZWQt\n    dmFsdWU=\n' "$name" "$other_key" "$key" > "$copy"
  out="$(COND=1 SECRET=absent pg x x "$f")"
  check "$f: a block of base64 -> applied as it is" \
    bash -c '[[ "$1" == *rc=0 && "$2" == "\"c2F2ZWQt\\ndmFsdWU=\\n\"" ]]' _ "$out" "$(yq -N -o=json '.' "$WORK/applied" | jq -c ".data.$key")"
  for v in secrets.sops secrets.plain; do
    fresh_envs; mkdir -p "$WORK/envs/fake/$v"; ln -s /nonexistent/file "$WORK/envs/fake/$v/bundle.yaml"
    out="$(COND=1 SECRET=absent pg x x "$f")"
    check "$f: a dangling link in $v -> failure, no new value" bash -c '[[ "$1" == *rc=1 && ! -s "$2" ]]' _ "$out" "$CALLS"
    fresh_envs; rm -rf "$WORK/envs/fake/$v"; ln -s /nonexistent/folder "$WORK/envs/fake/$v"
    out="$(COND=1 SECRET=absent pg x x "$f")"
    check "$f: $v is a dangling link -> failure, no new value" bash -c '[[ "$1" == *rc=1 && ! -s "$2" ]]' _ "$out" "$CALLS"
    # Root can read everything, so there is nothing to see as root.
    [[ "$(id -u)" != 0 ]] || continue
    for mode in "0600 $v" "0300 $v" "0000 $v" "0000 $v/bundle.yml" "0600"; do
      fresh_envs; mkdir -p "$WORK/envs/fake/$v"; printf '%s\n' "$mine" > "$WORK/envs/fake/$v/bundle.yml"
      file="$WORK/envs/fake"; [[ "$mode" != *" "* ]] || file="$file/${mode#* }"
      chmod "${mode%% *}" "$file"
      out="$(COND=1 SECRET=absent pg x x "$f")"
      chmod 0700 "$file"
      check "$f: copy in $v, mode ${mode%% *} on fake${file#"$WORK/envs/fake"} -> failure, no new value" bash -c '[[ "$1" == *rc=1 && ! -s "$2" ]]' _ "$out" "$CALLS"
    done
  done
  fresh_envs; printf -- '- a list\n' > "$WORK/envs/fake/secrets.sops/list.yaml"; : > "$WORK/envs/fake/secrets.sops/empty.yml"
  out="$(SECRET=absent pg x x "$f")"
  check "$f: files without any object are no copy and no failure" \
    bash -c '[[ "$1" == *rc=0 && "$2" == generated* ]]' _ "$out" "$(field "$WORK/applied")"
  rm -rf "$WORK/envs"; mkdir -p "$WORK/envs/fake"
  out="$(SECRET=absent pg x x "$f")"
  check "$f: a new environment without those folders -> a value is generated" \
    bash -c '[[ "$1" == *rc=0 && "$2" == generated* ]]' _ "$out" "$(field "$WORK/applied")"
  # Line breaks at the end of the value, which is the last thing in the file.
  fresh_envs
  printf 'kind: Secret\nmetadata: {name: %s, namespace: postgres}\nstringData:\n  %s: u\n  %s: |+\n    saved-value\n\n\n' "$name" "$other_key" "$key" > "$copy"
  out="$(SECRET=absent pg x x "$f")"
  check "$f: line breaks at the end of the saved value arrive" \
    [ "$(yq -N -o=json '.' "$WORK/applied" | jq -c ".stringData.$key")" = '"saved-value\n\n\n"' ]

  fresh_envs
  out="$(SECRET=absent TRACE=1 pg x x "$f")"
  check "$f: bash -x does not print the value" bash -c '[[ "$1" == *"+ "* && "$1" != *generated[0-9]* ]]' _ "$out"
done
unset RO_ROLE

# The login Secrets of an existing cluster.
for c in "SUPERUSER postgres-cluster-superuser" "APP postgres-cluster-app"; do
  read -r v name <<< "$c"
  out="$(export "$v=fail"; pg x x create_postgres_cluster)"
  check "$name: failed read -> no Secret made" changed_nothing
  check "$name: failed read -> exit 1" contains "$out" "rc=1"
  out="$(export "$v=absent" TRACE=1; pg x x create_postgres_cluster)"
  check "$name: absent -> created with a new password" \
    bash -c '[[ "$1" == generated[0-9]* ]]' _ "$(yq -N 'select(.metadata.name == "'"$name"'") | .data.password | @base64d' "$WORK/applied")"
  check "$name: the password is not in kubectl's arguments" bash -c 'grep -q "create" "$1" && ! grep -q "generated" "$1"' _ "$CALLS"
  check "$name: bash -x does not print it" bash -c '[[ "$1" != *generated[0-9]* ]]' _ "$out"
  out="$(export "$v=absent"; APPLY=fail pg x x create_postgres_cluster)"
  check "$name: failed write -> exit 1" contains "$out" "rc=1"
  check "$name: failed write -> kubectl's error, which can hold the password, is not shown" hidden "$out"
  for b in fail decoder newline; do
    out="$(export "$v=absent"; B64="$b" pg x x create_postgres_cluster)"
    check "$name: base64 is broken ($b) -> exit 1, no Secret with an empty or another password" \
      bash -c '[[ "$1" == *rc=1 && ! -s "$2" ]]' _ "$out" "$WORK/applied"
  done
done
SUPERUSER=absent APP=absent pg x x create_postgres_cluster >/dev/null
check "postgres-cluster-app: user, host, port, dbname" \
  [ "$(yq -N 'select(.metadata.name == "postgres-cluster-app") | .data | [.username, .host, .port, .dbname] | map(@base64d) | join(" ")' "$WORK/applied")" = \
    "app postgres-cluster-rw.postgres.svc.cluster.local 5432 app" ]

# The read-only login: unreadable is not "not configured".
fresh_envs
out="$(CLUSTER=absent RO_ROLE=reader RO=fail pg x x create_postgres_cluster)"
check "new cluster: unreadable read-only Secret -> no Cluster manifest" changed_nothing
check "new cluster: unreadable read-only Secret -> exit 1" contains "$out" "rc=1"
out="$(CLUSTER=absent RO_ROLE=reader RO=absent APPLY=fail pg x x create_postgres_cluster)"
check "new cluster: read-only Secret not written -> no Cluster manifest, exit 1" \
  bash -c '[[ "$1" == *rc=1 ]] && ! grep -q "^kind: Cluster" "$2"' _ "$out" "$WORK/applied"
out="$(CLUSTER=absent CLUSTER_AFTER=present RO_ROLE=reader pg x x create_postgres_cluster)"
check "new cluster: with the Secret -> the manifest has the role and its password Secret" \
  [ "$(yq -N 'select(.kind == "Cluster") | .spec.managed.roles[0] | .name + " " + .passwordSecret.name' "$WORK/applied")" = "reader ro" ]
out="$(CLUSTER=absent CLUSTER_AFTER=fail pg x x create_postgres_cluster)"
check "new cluster: unreadable after the wait -> exit 1" contains "$out" "rc=1"
out="$(RO=fail CLUSTER=fail pg x x ensure_pg_readonly_role)"
check "read-only role: not configured -> a skip, no failure" bash -c '[[ "$1" == rc=0 && ! -s "$2" ]]' _ "$out" "$CALLS"
out="$(RO_ROLE=reader pg x x ensure_pg_readonly_role)"
check "read-only role: added, and its session settings set" \
  bash -c '[[ "$1" == *rc=0 ]] && grep -q "patch cluster" "$2" && grep -q "exec .* -q " "$2"' _ "$out" "$CALLS"
for c in "RO=fail" "CLUSTER=fail" "CLUSTER_AFTER=fail" "PODS=fail" "ALTER=fail"; do
  # shellcheck disable=SC2163
  out="$(export "$c"; RO_ROLE=reader pg x x ensure_pg_readonly_role)"
  check "read-only role: $c -> exit 1" contains "$out" "rc=1"
done
out="$(RO_ROLE=reader CLUSTER=absent pg x x ensure_pg_readonly_role)"
check "read-only role: no cluster -> a skip" contains "$out" "rc=0"

# The other steps of a run.
out="$(PODS=fail pg x x enable_pgvector_extension)"
check "pgvector: unreadable pods -> exit 1" contains "$out" "rc=1"
out="$(PODS=absent pg x x enable_pgvector_extension)"
check "pgvector: no pod -> a skip" contains "$out" "rc=0"
out="$(pg x x enable_pgvector_extension)"
check "pgvector: enabled in both databases" [ "$(grep -c 'CREATE EXTENSION' "$CALLS")" = 2 ]
check "pgvector: the superuser password is not in kubectl's arguments" not_called supersecret
out="$(CLUSTER=fail pg x x warn_pg_hba_md5)"
check "pg_hba check: unreadable cluster -> exit 1" contains "$out" "rc=1"
out="$(CLUSTER=fail pg x x ensure_cluster_backup)"
check "scheduled backup: unreadable cluster -> exit 1" contains "$out" "rc=1"
out="$(pg x x ensure_cluster_backup)"
check "scheduled backup: applied" grep -q '^kind: ScheduledBackup' "$WORK/applied"
out="$(APP=fail pg x x deploy_postgres_exporter)"
check "PostgreSQL exporter: unreadable Secret -> exit 1" contains "$out" "rc=1"
out="$(APP=absent pg x x deploy_postgres_exporter)"
check "PostgreSQL exporter: no Secret -> a skip" bash -c '[[ "$1" == *rc=0 && ! -s "$2" ]]' _ "$out" "$CALLS"

for st in fail forbidden; do
  out="$(MINIO=$st pg x x ensure_backup_object_store)"
  check "MinIO: unreadable Deployment ($st) -> exit 1, names it, not 'no MinIO', nothing changed" \
    bash -c '[[ "$1" == *"Could not read Deployment minio/minio"*rc=1 && "$1" != *"there is no MinIO"* && ! -s "$2" ]]' _ "$out" "$CALLS"
  out="$(S3_FIELDS=$st COND=1 pg x x ensure_minio_bucket_and_user)"
  check "MinIO: the plugin's key cannot be read ($st) -> exit 1, names the Secret, no MinIO user" \
    bash -c '[[ "$1" == *"Could not read Secret postgres/s3"*rc=1 && "$1" != *lacks* && ! -s "$2" ]]' _ "$out" "$CALLS"
done
out="$(S3_VALUE=bWFya2VyLXMzCg== COND=1 pg x x ensure_minio_bucket_and_user)"
check "MinIO: a line break in the plugin's key -> exit 1, names the Secret, no MinIO user" \
  bash -c '[[ "$1" == *"Secret postgres/s3: "*"has a line break"*rc=1 && ! -s "$2" ]]' _ "$out" "$CALLS"
out="$(MINIO=absent pg x x ensure_backup_object_store)"
check "MinIO: absent -> exit 1, says that there is none" bash -c '[[ "$1" == *"there is no MinIO"*rc=1 && ! -s "$2" ]]' _ "$out" "$CALLS"
out="$(pg x x ensure_backup_object_store)"
check "MinIO: present -> bucket, user and ObjectStore" \
  bash -c '[[ "$1" == *rc=0 ]] && grep -q "exec -i deploy/minio" "$2" && grep -q "^kind: ObjectStore" "$3"' _ "$out" "$CALLS" "$WORK/applied"
check "MinIO: the plugin's key is not in kubectl's arguments" not_called marker-s3

# --- 3. the MySQL exporter's password --------------------------------------------------------------
echo "== 3. mysql.sh: exporter user and Secret carry the same password"
{ cat "$WORK/xtrace.sh"
  sed -n "/^MYSQL_ROOT_SH='/,/'\$/p" "$MY"
  for f in live_mysql_pod get_mysql_root_password get_mysql_pod get_mysql_host secret_manifest plain_password exporter_login; do fn_if "$MY" "$f"; done
  for f in mysql_root apply_mysql_secret; do fn "$MY" "$f"; done
  for f in install_percona_operator create_mysql_instance deploy_mysql_exporter provision_credentials; do fn "$MY" "$f"; done
  # Its dashboard JSON has a lone } too, so this one is cut up to the line that calls it.
  sed -n '/^deploy_mysql_dashboard() {$/,/^deploy_mysql_dashboard$/p' "$MY" | sed '$d'
} > "$WORK/my.sh"
# The pod: kubectl exec runs the script's own command here, with this mysql and this mounted Secret.
mkdir -p "$WORK/bin" "$WORK/users-secret"; printf rootpw > "$WORK/users-secret/root"
cat > "$WORK/bin/mysql" <<EOF
#!/bin/sh
users="$WORK/users"   # one file for each user, with its password
if [ "\$1" = -uexporter ]; then
  [ -z "\$LOGIN_ERROR" ] || { echo "\$LOGIN_ERROR" >&2; exit 1; }
  [ -n "\$MYSQL_PWD" ] && [ -f "\$users/exporter" ] && [ "\$MYSQL_PWD" = "\$(cat "\$users/exporter")" ] && exit 0
  echo "ERROR 1045 (28000): Access denied for user 'exporter'@'localhost' (using password: YES)" >&2; exit 1
fi
[ "\$1 \$MYSQL_PWD" = "-uroot rootpw" ] || exit 1
sql="\$(cat)"
printf '%s\n' "\$sql" >> "$WORK/sql"
[ -n "\$sql" ] || exit 1
[ -z "\$FAIL_SQL" ] || case "\$sql" in *"\$FAIL_SQL"*) echo "ERROR 1064 (42000): near '\$sql'" >&2; exit 1 ;; esac
printf '%s\n' "\$sql" | tr ';' '\n' | while read -r s; do
  case "\$s" in "CREATE USER IF NOT EXISTS '"*|"ALTER USER '"*) ;; *) continue ;; esac
  user="\${s#*\'}"; user="\${user%%\'*}"; pw="\${s#*IDENTIFIED BY \'}"; pw="\${pw%%\'*}"
  case "\$s" in
    CREATE*) [ -f "\$users/\$user" ] || printf '%s' "\$pw" > "\$users/\$user" ;;
    *) [ -f "\$users/\$user" ] || { echo "ERROR 1396 (HY000): no such user" >&2; exit 1; }
       [ "\$(cat "\$users/\$user")" != "\$pw" ] || { echo "ERROR 3638 (HY000): the password history policy" >&2; exit 1; }
       printf '%s' "\$pw" > "\$users/\$user" ;;
  esac
done
EOF
chmod +x "$WORK/bin/mysql"
# my <password in the live Secret> [function] -> output and "rc=<n>"; EXPORTER_SECRET, OPERATOR, CRD
# CLUSTER, ROOT_SECRET, PODS and OBS_NS are the states of the live objects, STATE is the cluster's status.
# USER_PW is the password that the user exporter has in MySQL (none: there is no such user), LOGIN_ERROR
# what its login says instead; HOST=fail|empty: get_mysql_host; RAND=fail|short: openssl rand.
# SQL=<text>: the statement with that text fails; SECRET_WRITE=fail, APPLY=fail, HELM=fail; B64: the mode
# of broken_base64; TRACE=1: set -x. CLUSTER_SECRET: the Secret of a cluster that is absent, SECRET_KEYS its keys. A Secret that kubectl got is in secret.yaml, its values, encoded and
# decoded, in secret-values; every other manifest is in exporter.yaml.
# shellcheck disable=SC2329  # helpers of the sourced function
my() {
( for f in "$CALLS" "$WORK"/{sql,exec-args,secret-password,secret-values,secret.yaml,exporter.yaml}; do : > "$f"; done
  rm -rf "$WORK/users"; mkdir "$WORK/users"
  [[ -z "${USER_PW:-}" ]] || printf '%s' "$USER_PW" > "$WORK/users/exporter"
  [[ -z "${SHOP_PW:-}" ]] || printf '%s' "$SHOP_PW" > "$WORK/users/shop"
  log() { :; }; info() { :; }; warn() { echo "warn $*" >&2; }; err() { echo "err $*" >&2; }
  pod_exec() { # -n mysql exec [-i] <pod> -c mysql -- sh -c <script> <args...>
    printf '%s\n' "$*" >> "$WORK/exec-args"
    [[ "$*" == *-uexporter* ]] || echo "mysql_root" >> "$CALLS"   # a login changes nothing
    [[ "$*" == "-n mysql exec -i mysql-0 -c mysql -- sh -c "* ]] || return 1
    shift 10
    local script="${1//\/etc\/mysql\/mysql-users-secret/$WORK/users-secret}"; shift
    PATH="$WORK/bin:$PATH" FAIL_SQL="${SQL:-}" LOGIN_ERROR="${LOGIN_ERROR:-}" sh -c "$script" "$@"
  }
  got_manifest() { # stdin
    cat > "$WORK/got.yaml"
    [[ "$(yq -N .kind "$WORK/got.yaml")" == Secret ]] || { echo "kubectl $*" >> "$CALLS"; mv "$WORK/got.yaml" "$WORK/exporter.yaml"; [[ "${APPLY:-ok}" == ok ]]; return; }
    if [[ "$(yq -N '.stringData.MYSQL_PASSWORD // ""' "$WORK/got.yaml")" != "" ]]; then   # an application's Secret
      echo "kubectl $*" >> "$CALLS"; mv "$WORK/got.yaml" "$WORK/app-secret.yaml"
      [[ "${APPLY:-ok}" == ok ]] || { echo "error: refused, the patch: $(cat "$WORK/app-secret.yaml")" >&2; return 1; }; return 0
    fi
    echo "secret $(yq -N .metadata.name "$WORK/got.yaml")" >> "$CALLS"; [[ "${SECRET_WRITE:-ok}" == ok ]] || { echo "error: refused, the patch: $(cat "$WORK/got.yaml")" >&2; return 1; }
    mv "$WORK/got.yaml" "$WORK/secret.yaml"
    yq -N '.data.MYSQL_PASSWORD // "" | @base64d' "$WORK/secret.yaml" | tr -d '\n' > "$WORK/secret-password"
    yq -N '.data[] | (., @base64d)' "$WORK/secret.yaml" > "$WORK/secret-values"
  }
  # shellcheck disable=SC2120  # the script calls it with -d
  [[ "${B64:-ok}" == ok ]] || base64() { broken_base64 "$B64" "$@"; }
  helm() { echo "helm $*" >> "$CALLS"; [[ "${HELM:-ok}" == ok ]]; }
  both() { MYSQL_READY=false; create_mysql_instance; deploy_mysql_exporter; }
  sleep() { :; }
  live="$1"
  kubectl() {
    case "$*" in
      *" exec "*) pod_exec "$@" ;;
      *"get secret mysql-exporter-credentials"*)
        local name=''; [[ "$*" != *'{.metadata.name}/'* ]] || name=mysql-exporter-credentials/
        answer "${EXPORTER_SECRET:-present}" "$name$(printf '%s' "$live" | command base64)" "$@" ;;
      *"get secret mysql-secrets"*go-template*) answer "${CLUSTER_SECRET:-absent}" "mysql-secrets:${SECRET_KEYS- heartbeat monitor operator orchestrator replication root xtrabackup} " "$@" ;;
      *"get secret"*) answer "${ROOT_SECRET:-present}" cm9vdHB3 "$@" ;;
      *"get pods"*) answer "${PODS:-present}" mysql-0 "$@" ;;
      *"get ns observability"*) answer "${OBS_NS:-present}" ns "$@" ;;
      *"get crd"*) answer "${CRD:-present}" crd/x "$@" ;;
      *"get ns"*) answer present ns "$@" ;;
      *"get deploy ps-operator"*) answer "${OPERATOR:-present}" deployment/ps-operator "$@" ;;
      *"get perconaservermysql"*state*) answer "$(cluster_state)" "${STATE:-ready}" "$@" ;;
      *"get perconaservermysql"*) answer "$(cluster_state)" ps/mysql "$@" ;;
      *"rollout status"*) ;;
      *"apply -f -"*) got_manifest "$@" ;;
      *"apply"*) echo "kubectl $*" >> "$CALLS"; [[ "${APPLY:-ok}" == ok ]] || { echo "error: refused, the patch: $(cat "${!#}")" >&2; return 1; } ;;
    esac
  }
  # shellcheck disable=SC2034
  NAMESPACE_MYSQL=mysql PERCONA_NAMESPACE=percona PERCONA_PS_OPERATOR_VERSION=1 SKIP_OPERATOR=false FORCE_CLEANUP="${CLEANUP:-false}"
  # shellcheck disable=SC2034
  ENV_NAME=fake ENVS_ROOT="$WORK/envs" APP_ID=shop MYSQL_READY=true NAMESPACE_OBSERVABILITY=observability
  # shellcheck disable=SC2034
  MYSQL_CLUSTER_NAME=mysql MYSQL_IMAGE=x MYSQL_STORAGE_CLASS=x MYSQL_STORAGE_SIZE=1Gi
  # shellcheck disable=SC1091
  source "$WORK/my.sh"
  case "${HOST:-}" in
    fail) get_mysql_host() { return 1; } ;;
    empty) get_mysql_host() { :; } ;;
  esac
  case "${RAND:-}" in
    fail) openssl() { [[ "$1" != rand ]] || return 1; command openssl "$@"; } ;;
    short) openssl() { if [[ "$1" == rand ]]; then echo c2hvcnQ=; else command openssl "$@"; fi; } ;;
  esac
  set +e
  # shellcheck disable=SC2086  # a function and its argument
  ( set -e; [[ -z "${TRACE:-}" ]] || set -x; ${2:-deploy_mysql_exporter} ) 2>&1; echo "rc=$?" )
}
template() { yq 'select(.kind == "Deployment") | .spec.template' "$WORK/exporter.yaml"; }
EXPORTER_SECRET=absent my "" >/dev/null
pw="$(cat "$WORK/secret-password")"
sql="$(cat "$WORK/sql")"
check "a password was generated" [ -n "$pw" ]
check "the order is user, Secret, Deployment" \
  [ "$(uniq "$CALLS" | tr '\n' ' ')" = "mysql_root secret mysql-exporter-credentials kubectl apply -f - " ]
check "a new user is created with that password, then granted, and never altered" \
  bash -c '[[ "$1" == "CREATE USER IF NOT EXISTS '"'exporter'@'%'"' IDENTIFIED BY '"'"'$2'"'"' WITH MAX_USER_CONNECTIONS 3;"*GRANT* && "$1" != *"ALTER USER"* ]]' _ "$sql" "$pw"
EXPORTER_SECRET=absent USER_PW=other-pw my "" >/dev/null
check "no Secret, but the user is there -> both get one new password" \
  bash -c '[[ -n "$1" && "$1" != other-pw && "$1" == "$2" ]]' _ "$(cat "$WORK/secret-password")" "$(cat "$WORK/users/exporter")"
for c in "ERROR 3118 (HY000): Access denied. Account is locked." "ERROR 2002 (HY000): x"; do
  out="$(EXPORTER_SECRET=absent LOGIN_ERROR="$c" my "")"
  check "the new user's login fails with '${c%%:*}' -> exit 1, no ALTER USER, no Secret, no Deployment, and not 'nothing was changed'" \
    bash -c '[[ "$1" == *rc=1 && "$1" != *"othing was changed"* && "$(sort -u "$2")" == mysql_root ]] && ! grep -q "ALTER USER" "$3"' _ "$out" "$CALLS" "$WORK/sql"
done
USER_PW=other-pw my "already-there" >/dev/null
check "a re-run keeps the Secret's password" [ "$(cat "$WORK/secret-password")" = "already-there" ]
check "... and sets it on a user that has another one" contains "$(cat "$WORK/sql")" "ALTER USER 'exporter'@'%' IDENTIFIED BY 'already-there'"
for c in "USER_PW=already-there" "LOGIN_ERROR=ERROR 1226 (42000): User 'exporter' has exceeded the 'max_user_connections' resource" \
         "LOGIN_ERROR=ERROR 1203 (42000): User exporter already has more than 'max_user_connections' active connections"; do
  # shellcheck disable=SC2163  # an assignment
  out="$(export "$c"; SQL='IDENTIFIED BY' my "already-there")"
  check "the user has the Secret's password (${c:0:22}) -> its account is not changed, only the grant, exit 0" \
    bash -c '[[ "$1" == *rc=0 && "$(cat "$2")" == "GRANT PROCESS, REPLICATION CLIENT, SELECT ON *.* TO "* && "$3" == already-there ]]' _ "$out" "$WORK/sql" "$(cat "$WORK/secret-password")"
done
check "the login's password is not in kubectl's arguments" bash -c 'grep -q -- -uexporter "$1" && ! grep -q already-there "$1"' _ "$WORK/exec-args"
for c in "ERROR 2002 (HY000): Can't connect to local MySQL server" "ERROR 1862 (HY000): already-there" \
         "ERROR 3118 (HY000): Access denied for user 'exporter'. Account is locked. already-there" "error: unable to upgrade connection: already-there"; do
  out="$(LOGIN_ERROR="$c" my "already-there")"
  check "the login fails with '${c%%:*}' -> exit 1, nothing changed, the error text is not shown" \
    bash -c '[[ "$1" == *"Could not find out"*"Nothing was changed"*rc=1 && "$1" != *already-there* && ! -s "$2" ]]' _ "$out" "$CALLS"
done
out="$(LOGIN_ERROR="ERROR 3118 (HY000): Account is locked." my "already-there")"
check "a locked account -> the advice is to unlock it" \
  bash -c '[[ "$1" == *"(mysql: ERROR 3118)"*"ERROR 3118: the account is locked; unlock it"*"ACCOUNT UNLOCK"* ]]' _ "$out"
check "... and deleting the Secret is the advice for an expired password only" \
  [ "$(grep 'delete Secret' <<< "$out" | grep -vc 'ERROR 1862: its password has expired')" = 0 ]
for c in HOST=fail HOST=empty; do
  # shellcheck disable=SC2163
  out="$(export "$c"; my "already-there")"
  check "MySQL's host name: $c -> exit 1, nothing changed" bash -c '[[ "$1" == *rc=1 && ! -s "$2" ]]' _ "$out" "$CALLS"
done
for c in RAND=fail RAND=short; do
  # shellcheck disable=SC2163
  out="$(export "$c"; EXPORTER_SECRET=absent my "")"
  check "new password: $c -> exit 1 before any SQL" bash -c '[[ "$1" == *"Could not generate"*rc=1 && ! -s "$2" ]]' _ "$out" "$CALLS"
done
my "already-there" >/dev/null
first="$(template)"
my "already-there" >/dev/null
check "the same password -> the same pod template, no restart" [ "$first" = "$(template)" ]
my "changed" >/dev/null
check "a changed password -> another pod template, so the exporter restarts" [ "$first" != "$(template)" ]
check "the password itself is not in the manifest" lacks "$(cat "$WORK/exporter.yaml")" "changed"
out="$(EXPORTER_SECRET=fail my "already-there")"
check "failed Secret read -> no ALTER USER, no new Secret, no Deployment" changed_nothing
check "failed Secret read -> exit 1, names the Secret, without kubectl's error" \
  bash -c '[[ "$1" == *"mysql-exporter-credentials (kubectl"*"error is not shown"*rc=1 && "$1" != *"TLS handshake"* ]]' _ "$out"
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

for c in 'CREATE USER' 'ALTER USER' GRANT; do
  out="$(SQL="$c" USER_PW=other-pw my "already-there")"
  check "failed $c, Secret there -> exit 1, no Secret and no Deployment applied, no password shown" \
    bash -c '[[ "$1" == *rc=1 && "$1" != *already-there* && "$(sort -u "$2")" == mysql_root ]]' _ "$out" "$CALLS"
done
for c in 'CREATE USER' GRANT; do
  out="$(SQL="$c" EXPORTER_SECRET=absent my "")"
  check "failed $c, no Secret, MySQL ready -> exit 1, nothing applied" \
    bash -c '[[ "$1" == *rc=1 && "$(sort -u "$2")" == mysql_root ]]' _ "$out" "$CALLS"
  out="$(SQL="$c" EXPORTER_SECRET=absent STATE=initializing my "" both)"
  check "failed $c, no Secret, MySQL still starting (first install) -> skipped, nothing applied" \
    bash -c '[[ "$1" == *"not ready yet"*"user did not finish"*rc=0 && "$1" != *"not be created"* && "$(sort -u "$2")" == mysql_root ]]' _ "$out" "$CALLS"
  out="$(SQL="$c" EXPORTER_SECRET=absent my "" both)"
  check "failed $c, no Secret, MySQL seen ready in this run -> exit 1" contains "$out" "rc=1"
done
out="$(EXPORTER_SECRET=absent SECRET_WRITE=fail my "")"
check "Secret not written -> kubectl's error, which can hold the password, is not shown" hidden "$out"
check "SQL done, Secret not written -> exit 1, no Deployment" \
  bash -c '[[ "$1" == *rc=1 ]] && ! grep -q "^kubectl" "$2"' _ "$out" "$CALLS"
EXPORTER_SECRET=absent USER_PW="$(cat "$WORK/users/exporter")" my "" >/dev/null
pw="$(cat "$WORK/secret-password")"
check "... the rerun converges: user, MYSQL_PASSWORD and .my.cnf have one password" \
  bash -c '[[ -n "$1" && "$1" == "$(cat "$2/users/exporter")" ]] && grep -qxF "password=$1" "$2/secret-values"' _ "$pw" "$WORK"
out="$(APPLY=fail my "already-there")"
check "failed Deployment apply -> exit 1" contains "$out" "rc=1"
out="$(my "")"
check "Secret there without MYSQL_PASSWORD -> no new password, nothing applied" changed_nothing
check "Secret there without MYSQL_PASSWORD -> exit 1, says so" \
  bash -c '[[ "$1" == *"has no MYSQL_PASSWORD"*rc=1 ]]' _ "$out"
# A password that would not arrive unchanged in the SQL, in .my.cnf and in the Secret.
for v in $'live-secret-pw\n' $'live-secret\npw' "live-secret'pw" 'live-secret\pw' 'live-secret pw' 'live-secret#pw' 'live-secret"pw' 'live-secret-pé'; do
  out="$(my "$v")"
  check "exporter password $(printf %q "$v"): refused before any SQL, not shown" \
    bash -c '[[ "$1" == *"does not support"*"Delete the Secret to get a new password"*rc=1 && "$1" != *live-secret* && ! -s "$2" ]]' _ "$out" "$CALLS"
done
my 'aZ09+/=_.:@~-' >/dev/null
check "every supported character arrives unchanged" [ "$(cat "$WORK/secret-password")" = 'aZ09+/=_.:@~-' ]
for b in fail decoder newline; do
  out="$(EXPORTER_SECRET=absent B64="$b" my "")"
  check "base64 is broken ($b), new password -> exit 1, nothing changed, not even the user" \
    bash -c '[[ "$1" == *"nothing was changed"*rc=1 && ! -s "$2" ]]' _ "$out" "$CALLS"
done
out="$(B64=fail my "already-there")"
check "failed base64, Secret there -> exit 1, nothing changed" bash -c '[[ "$1" == *rc=1 && ! -s "$2" ]]' _ "$out" "$CALLS"
out="$(CLUSTER=absent CLUSTER_AFTER=present B64=fail my "" create_mysql_instance)"
check "MySQL cluster: failed base64 -> exit 1, no Secret, no cluster" bash -c '[[ "$1" == *rc=1 && ! -s "$2" ]]' _ "$out" "$CALLS"
out="$(CLUSTER=absent CLUSTER_AFTER=present SECRET_WRITE=fail my "" create_mysql_instance)"
check "MySQL cluster: Secret not written -> exit 1, no cluster" \
  bash -c '[[ "$1" == *rc=1 && "$(cat "$2")" == "secret mysql-secrets" ]]' _ "$out" "$CALLS"
check "MySQL cluster: ... and kubectl's error is not shown" hidden "$out"
for c in ROOT_SECRET=fail PODS=fail; do
  # shellcheck disable=SC2163
  out="$(export "$c"; my "already-there")"
  check "exporter: $c -> exit 1, nothing changed" bash -c '[[ "$1" == *rc=1 && ! -s "$2" ]]' _ "$out" "$CALLS"
done
out="$(TRACE=1 my "live-secret-pw")"
check "bash -x: neither the password nor .my.cnf is in the trace" \
  bash -c '[[ "$1" == *"+ "* && "$1" != *live-secret-pw* && "$1" != *"$2"* && "$1" != *"[client]"* ]]' _ "$out" "$(printf live-secret-pw | base64)"
check "bash -x: tracing is on again for the Deployment" contains "${out##*xtrace_restore}" "+ kubectl apply"
out="$(EXPORTER_SECRET=absent TRACE=1 my "")"
check "bash -x: a new password is not in the trace either" lacks "$out" "$(cat "$WORK/secret-password")"
out="$(CLUSTER=absent CLUSTER_AFTER=present TRACE=1 my "" create_mysql_instance)"
leaked=no
while IFS= read -r v; do
  [[ ${#v} -lt 20 || "$out" != *"$v"* ]] || leaked=yes
done < "$WORK/secret-values"
check "bash -x: a new cluster's passwords are not in the trace" [ "$leaked" = no ]
check "MySQL cluster: its Secret has seven different passwords, and comes before the cluster" \
  bash -c '[[ "$1" == "mysql-secrets heartbeat monitor operator orchestrator replication root xtrabackup 7" && "$(head -1 "$2")" == "secret mysql-secrets" && "$(sed -n 2p "$2")" == "kubectl apply -f -"* ]]' _ \
  "$(yq -o=json "$WORK/secret.yaml" | jq -r '[.metadata.name] + (.data | keys) + [.data | map(@base64d | select(length == 32)) | unique | length] | join(" ")')" "$CALLS"
for st in fail forbidden; do
  out="$(CLUSTER=absent CLUSTER_AFTER=present CLUSTER_SECRET=$st my "" create_mysql_instance)"
  check "MySQL cluster absent, its Secret cannot be read ($st) -> exit 1, names it, nothing written" \
    bash -c '[[ "$1" == *"Could not read Secret mysql/mysql-secrets"*rc=1 && ! -s "$2" ]]' _ "$out" "$CALLS"
done
out="$(CLUSTER=absent CLUSTER_AFTER=present CLUSTER_SECRET=present my "" create_mysql_instance)"
check "MySQL cluster absent, its Secret is there -> the Secret is kept, the cluster is made" \
  bash -c '[[ "$1" == *rc=0 && "$(cat "$2")" == "kubectl apply -f -" ]]' _ "$out" "$CALLS"
out="$(CLUSTER=absent CLUSTER_AFTER=present CLUSTER_SECRET=present SECRET_KEYS=' root operator' my "" create_mysql_instance)"
check "MySQL cluster absent, its Secret has a part of the keys -> exit 1, names the others, nothing written" \
  bash -c '[[ "$1" == *"lacks: monitor replication orchestrator heartbeat xtrabackup"*rc=1 && ! -s "$2" ]]' _ "$out" "$CALLS"
out="$(CLUSTER=absent CLUSTER_AFTER=fail my "" create_mysql_instance)"
check "MySQL cluster: unreadable after the wait -> exit 1" contains "$out" "rc=1"
out="$(CLEANUP=true HELM=fail my "" install_percona_operator)"
check "MySQL --force-cleanup: a failed uninstall stops the run" \
  bash -c '[[ "$1" == *rc=1 && "$(cat "$2")" == "helm uninstall"* && "$(grep -c . "$2")" == 1 ]]' _ "$out" "$CALLS"
check "MySQL --force-cleanup: nothing to remove is no failure (--ignore-not-found)" grep -q '^helm uninstall .*--ignore-not-found' "$CALLS"
out="$(OBS_NS=fail my "" deploy_mysql_dashboard)"
check "MySQL dashboard: unreadable namespace -> exit 1, not 'not found'" contains "$out" "rc=1"
out="$(OBS_NS=absent my "" deploy_mysql_dashboard)"
check "MySQL dashboard: no observability -> a skip" bash -c '[[ "$1" == *rc=0 && ! -s "$2" ]]' _ "$out" "$CALLS"

out="$(SQL='GRANT' my "" "provision_credentials shop")"
check "app credentials: failed GRANT -> exit 1, no Secret" \
  bash -c '[[ "$1" == *rc=1 ]] && ! grep -q "^kubectl" "$2"' _ "$out" "$CALLS"
check "app credentials: the password is set after the grant" contains "$(sed '/GRANT/!d; s/.*GRANT//' "$WORK/sql")" "ALTER USER"
out="$(TRACE=1 my "" "provision_credentials shop")"
pw="$(yq -r '.stringData.MYSQL_PASSWORD // ""' "$WORK/envs/fake/secrets.plain/shop-db.secret.yaml" 2>/dev/null || true)"
check "app credentials: applied" bash -c '[[ "$1" == *rc=0 ]] && grep -q "^kubectl apply -f " "$2" && [[ "$(yq .stringData.MYSQL_PASSWORD "$3")" == "$4" ]]' _ "$out" "$CALLS" "$WORK/app-secret.yaml" "$pw"
check "app credentials: bash -x does not print the password" bash -c '[[ -n "$1" && "$2" != *"$1"* ]]' _ "$pw" "$out"
check "app credentials: a new user has the password of the Secret" [ "$pw" = "$(cat "$WORK/users/shop")" ]
SHOP_PW=other-pw my "" "provision_credentials shop" >/dev/null
check "app credentials: an existing user gets it too" \
  [ "$(yq -r '.stringData.MYSQL_PASSWORD' "$WORK/envs/fake/secrets.plain/shop-db.secret.yaml" 2>/dev/null)" = "$(cat "$WORK/users/shop")" ]
out="$(SQL='ALTER USER' my "" "provision_credentials shop")"
check "app credentials: failed SQL -> exit 1, without mysql's error, which can quote the password" \
  bash -c '[[ "$1" == *"error is not shown"*rc=1 && "$1" != *"IDENTIFIED BY"* ]]' _ "$out"
out="$(APPLY=fail my "" "provision_credentials shop")"
check "app credentials: Secret refused -> exit 1" contains "$out" "rc=1"
check "app credentials: ... and kubectl's error is not shown" hidden "$out"

my "already-there" >/dev/null
check "MySQL exporter: its only argument is --config.my-cnf with the mounted file" \
  [ "$(template | yq '.spec.containers[0].args | join(" ")')" = "--config.my-cnf=/etc/mysql-exporter/.my.cnf" ]
check "MySQL exporter: that file is the .my.cnf of the Secret that was written, with user, password, host and port" \
  bash -c '[[ "$1" == "$2" && "$3" == "$4" ]]' _ \
  "$(template | yq -o=json | jq -r '.spec as $s | $s.containers[0].volumeMounts[] | . as $m | $s.volumes[] | select(.name == $m.name) | .secret | .secretName + " " + .items[0].key + " " + $m.mountPath + "/" + .items[0].path')" \
  "$(yq .metadata.name "$WORK/secret.yaml") .my.cnf $(template | yq '.spec.containers[0].args[0] | sub("--config.my-cnf=", "")')" \
  "$(yq '.data[".my.cnf"] | @base64d' "$WORK/secret.yaml")" \
  $'[client]\nuser=exporter\npassword=already-there\nhost=mysql-mysql.mysql.svc.cluster.local\nport=3306'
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
D="$(cd "$WORK" && pwd -P)/dashboards"   # the script compares real paths; $TMPDIR is behind a link on macOS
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
check "a missing dashboards folder -> exit 0" sh -c 'sed "s#$2#/nonexistent-dir#" "$1" | sh 2>/dev/null' _ "$WORK/prune.sh" "$D"
# Links and paths that lead out of the provider's own folder.
rm -rf "$D"; mkdir -p "$D/default" "$D/shared" "$WORK/outside/up"
D="$(cd "$D" && pwd -P)"
for f in "$D/default/logs" "$D/default/old" "$D/shared/mine" "$WORK/outside/theirs" "$WORK/up"; do echo '{}' > "$f.json"; done
ln -s default "$D/kubernetes"; ln -s "$WORK/outside" "$D/postgresql"
sh "$WORK/prune.sh" > "$WORK/prune.out" 2>&1
check "a linked provider folder: a dashboard that another provider lists stays" [ -e "$D/default/logs.json" ]
check "a linked provider folder: files outside the dashboards stay" [ -e "$WORK/outside/theirs.json" ]
check "a linked provider folder is skipped, and says so" [ "$(grep -c '^skipping ' "$WORK/prune.out")" = 2 ]
check "... the real folder is still cleaned" [ ! -e "$D/default/old.json" ]
rm "$D/postgresql" "$D/kubernetes"; mv "$D" "$D.real"; ln -s "$D.real" "$D"; echo '{}' > "$D.real/default/old.json"
sh "$WORK/prune.sh" > "$WORK/prune.out" 2>&1
check "the dashboards folder itself is a link -> nothing is deleted" [ -e "$D.real/default/old.json" ]
printf 'dashboards: {}\n' > "$WORK/none.yaml"
out="$(prune "$WORK/none.yaml" 2>&1)"
check "no dashboards in the values -> no container that would delete everything" lacks "$out" "extraInitContainers"
check "... and a warning" contains "$out" "warn No dashboards"
printf 'adminPassword: x\n' > "$WORK/nokey.yaml"
out="$(prune "$WORK/nokey.yaml" 2>&1 || true)"
check "no dashboards key -> no container either" lacks "$out" "extraInitContainers"
# The step of the script itself, from the call to the line before the values are used.
sed -n '/^  grafana_prune_block=/,/^  grafana_values_guard "\$grafana_values"$/p' "$OBS" | sed '$d' > "$WORK/prune-step.sh"
# shellcheck disable=SC2030,SC2034,SC2329  # read by the pieces of the script
prune_step() { # <values file>: adds the block to the file, as a run does; FAIL=<yq|jq|tr|block>,
# or a list that is short without a failure: FAIL=<yq-short|jq-short|jq-cut|jq-end>, or an unknown count: FAIL=count
  ( set +e
    ( set -e
      warn() { echo "warn $*" >&2; }
      CURL_IMAGE_TAG=1.2.3 CURL_IMAGE_SHA=abc grafana_values="$1"
      # shellcheck disable=SC1091
      source "$WORK/prune-fn.sh"
      # Part of the output, then a failure.
      case "${FAIL:-}" in
        yq) yq() { command yq -o=yaml "${@/-o=json/}" 2>/dev/null | head -n 1; return 1; } ;;
        jq) jq() { command jq "$@" | cut -d' ' -f1; return 1; } ;;
        tr) tr() { command tr "$@" | cut -d' ' -f1; return 1; } ;;
        yq-short) yq() { if [[ "$*" == *-o=json* ]]; then command yq "$@" | command jq -c 'del(.kubernetes.nodes)'; else command yq "$@"; fi; } ;;
        jq-short) jq() { command jq "$@" | sed 's/ [^ ]*$//'; } ;;
        jq-cut) jq() { command jq "$@" | sed 's/........$//'; } ;;   # inside the last word: the count is right
        jq-end) jq() { command jq "$@" | sed 's/.$//'; } ;;
        count) yq() { [[ "$*" != *length* ]] || return 1; command yq "$@"; } ;;
        block) grafana_prune_init_container() { printf 'extraInitContainers:\n  - name: prune-dashboards\n'; return 1; } ;;
      esac
      # shellcheck disable=SC1091
      source "$WORK/prune-step.sh" ) 2>&1; echo "rc=$?" )
}
cp "$WORK/values.yaml" "$WORK/step.yaml"; out="$(prune_step "$WORK/step.yaml")"
check "the script adds the container to the Grafana values" \
  [ "$(yq '.extraInitContainers | map(.name) | join(" ")' "$WORK/step.yaml") $out" = "prune-dashboards rc=0" ]
for v in yq jq tr block yq-short jq-short jq-cut jq-end count; do
  cp "$WORK/values.yaml" "$WORK/step.yaml"; out="$(FAIL=$v prune_step "$WORK/step.yaml")"
  # The script has no tr here any more; when it does not fail, the container has the whole list.
  if [[ "$out" == *warn* || "$v" != tr ]]; then
    check "a list cut short ($v fails) -> no container, the values stay whole, a warning" \
      bash -c '[[ "$1" == *"not cleaned up in this run"*rc=0 && "$(yq ". | keys | join(\" \")" "$2")" == dashboards ]]' _ "$out" "$WORK/step.yaml"
  else
    check "a failing tr cuts nothing from the list" grep -q 'keep=" default/logs.json kubernetes/empty-today.json kubernetes/nodes.json "' "$WORK/step.yaml"
  fi
done
while IFS= read -r v; do
  printf 'dashboards:\n  default: {logs: {}}\n  %s\n' "$v" > "$WORK/step.yaml"
  out="$(prune_step "$WORK/step.yaml")"
  check "refused, no container: $v" \
    bash -c '[[ "$1" == *"not cleaned up in this run"*rc=0 && "$(yq .extraInitContainers "$2")" == null ]]' _ "$out" "$WORK/step.yaml"
done <<'EOF'
two words: {x: {}}
"..": {x: {}}
../dashboards/shared: {x: {}}
"*": {x: {}}
"": {x: {}}
"line\nbreak": {x: {}}
"end\n": {x: {}}
kubernetes: {two words: {}}
kubernetes: {"line\nbreak": {}}
kubernetes: {"end\n": {}}
kubernetes: {"$(id)": {}}
kubernetes: {a/b: {}}
kubernetes: [x]
kubernetes: {on: {}}
kubernetes: {No: {}}
kubernetes: {y: {}}
kubernetes: {TRUE: {}}
kubernetes: {null: {}}
kubernetes: {1e3: {}}
kubernetes: {0x10: {}}
kubernetes: {2001-01-01: {}}
off: {x: {}}
EOF
printf 'dashboards:\n  default: {on-call: {}, node: {}, _yes: {}}\n' > "$WORK/step.yaml"; prune_step "$WORK/step.yaml" >/dev/null
check "a name that only starts like such a word is fine" \
  grep -qF 'keep=" default/_yes.json default/node.json default/on-call.json "' "$WORK/step.yaml"

# The Secrets of observability.sh, when the API server refuses them. The functions and, for the code
# between them, the lines from <1> to the last one before <2> (both regular expressions).
{ cat "$WORK/xtrace.sh"
  for f in ensure_grafana_pg_readonly prometheus_export_secret_object prometheus_export_store_secret prometheus_export_ensure_secret; do fn "$OBS" "$f"; done
  for f in opaque_secret_object write_grafana_dex_secret mirror_resend_key; do fn_if "$OBS" "$f"; done
} > "$WORK/obs-fn.sh"
obs_piece() { sed -n "/$1/,/$2/p" "$OBS" | sed '$d'; }
{ obs_piece 'create secret generic alertmanager-deadman ' '^    fi$'
  sed -n '/^ *provision::apply_secret_value .* alertmanager-deadman /p' "$OBS"; } > "$WORK/deadman.sh"
echo 'mirror_resend_key || exit 1' > "$WORK/resend.sh"
echo 'write_grafana_dex_secret || exit 1' > "$WORK/dex.sh"
# shellcheck disable=SC2034,SC2329  # read by the pieces of the script
refused() { # <piece or function>: every apply fails, every value is saved-value
  ( set +e
    ( set -e
      log() { :; }; info() { :; }; warn() { echo "warn $*" >&2; }; err() { echo "err $*" >&2; }
      provision::assert_plaintext_ignored() { :; }
      sops() { cat "$2"; echo 'Input string saved-value does not match' >&2; }
      kubectl() {
        case "$*" in
          *"create secret "*) echo "{kind: Secret, stringData: {x: saved-value}}" ;;
          *" get secret resend-api-key "*) echo '{"apiVersion": "v1", "kind": "Secret", "type": "Opaque", "data": {"api_key": "c2F2ZWQtdmFsdWU="}}' ;;
          *" get pod "*) echo pod ;;
          *" get "*|*" exec "*) ;;
          *apply*|*"create -f -") echo "error: refused, the patch: $(cat "${!#}" 2>/dev/null || cat)" >&2; return 1 ;;
        esac
      }
      ENVS_ROOT="$WORK/envs" ENV_NAME=fake REPO_ROOT=/nonexistent NAMESPACE_OBSERVABILITY=observability
      PROMETHEUS_EXPORT_SECRET=export PROMETHEUS_EXPORT_USER=u ALERTMANAGER_DEADMAN_URL=saved-value DEX_CLIENT_SECRET_GRAFANA=saved-value
      UCE_GRAFANA_PG_SECRET=uce UCE_GRAFANA_PG_PASSWORD=saved-value UCE_PG_DATABASE=d UCE_PG_RO_ROLE=r UCE_PG_DATASOURCE_READY=''
      # shellcheck disable=SC1091
      source "$WORK/obs-fn.sh"
      case "$1" in
        *.sh)
          # shellcheck disable=SC1090
          source "$WORK/$1" ;;
        store) echo '{"kind": "Secret", "data": {"password": "saved-value"}}' | prometheus_export_store_secret true ;;
        restore) prometheus_export_ensure_secret ;;
        # Called as the script calls it.
        grafana) ensure_grafana_pg_readonly || exit 1; echo "datasource=$UCE_PG_DATASOURCE_READY" ;;
      esac ) 2>&1; echo "rc=$?" )
}
fresh_envs; echo '{kind: Secret, stringData: {x: saved-value}}' > "$WORK/envs/fake/secrets.sops/export.yaml"
for c in deadman.sh resend.sh dex.sh store restore; do
  out="$(refused "$c")"
  check "a refused Secret (${c%.sh}) -> exit 1, reported without the value" \
    bash -c '[[ "$1" == *"not shown"*rc=1 && "$1" != *saved-value* && "$1" != *"the patch:"* ]]' _ "$out"
done
out="$(refused grafana)"
check "a refused Secret (Grafana's PostgreSQL login) -> a warning without the value, no datasource, the run goes on" \
  bash -c '[[ "$1" == *"warn "*"not shown"*datasource=false*rc=0 && "$1" != *saved-value* && "$1" != *"the patch:"* ]]' _ "$out"

# --- 4b. a failed read is not an answer --------------------------------------------------------------
# One piece of a script at a time, cut out like above. STATE says what the read under test does (see
# answer); every other read finds nothing. $CALLS gets each call, a write with what it has on stdin.
echo "== 4b. the other scripts: a failed read is not \"not there\""
K3S="$REPO/tools/k3s"
between() { # <file> <from> <before>: the lines from <from> to the last one before <before>
  sed -n "/$2/,/$3/p" "$K3S/$1" | sed '$d'
}
{ for f in ensure_grafana_pg_readonly grafana_values_guard prometheus_export_secret_object prometheus_export_store_secret \
    prometheus_export_ensure_secret; do fn "$OBS" "$f"; done
  for f in opaque_secret_object create_placeholder_secret resolve_grafana_admin_password write_grafana_dex_secret \
    register_dex_grafana_client resend_key_state mirror_resend_key; do fn_if "$OBS" "$f"; done
} > "$WORK/reads-fn.sh"
between observability.sh 'A dry run writes nothing' 'Merge env-provided alert groups' > "$WORK/receivers.sh"
between observability.sh 'generated, on first install only' '^  ensure_grafana_pg_readonly' > "$WORK/admin.sh"
{ sed -n '/^  ensure_grafana_pg_readonly/p' "$OBS"; echo 'echo "datasource=$UCE_PG_DATASOURCE_READY"'; } > "$WORK/grafana-pg.sh"
{ between observability.sh '^  GRAFANA_VIA_POMERIUM=false' '^  elif .*GRAFANA_HOST'; echo 'fi; echo "behind-pomerium=$GRAFANA_VIA_POMERIUM"'; } > "$WORK/via.sh"
{ between observability.sh 'Note: We install CRDs separately' 'log "Installing Prometheus Operator CRDs'; echo 'echo installs-crds; fi'; } > "$WORK/crds.sh"
{ between observability.sh 'Going back from Alloy' 'err "LOG_SHIPPER=promtail but'; echo 'echo two-shippers; else echo one-shipper; fi'; } > "$WORK/alloy.sh"
{ between observability.sh 'on shutdown and Alloy picks them up' 'log "Uninstalling the promtail'; echo 'echo two-shippers; else echo one-shipper; fi'; } > "$WORK/promtail.sh"
echo 'grafana_values_guard "$WORK/new-values.yaml"; echo upgrades' > "$WORK/guard.sh"
echo 'prometheus_export_ensure_secret' > "$WORK/export.sh"
{ fn_if "$K3S/minio.sh" create_root_secret
  between minio.sh '^# Root credentials: generate once' '^kubectl -n "\$NS" apply -f - <<EOF'; } > "$WORK/minio.sh"
{ echo 'volume() {'; between nexus.sh '^  # Determine PVC behavior' '^  # Build temporary values'; echo 'echo "claim=${existing_pvc:-new}"; }; volume'; } > "$WORK/nexus-pvc.sh"
{ fn "$K3S/nexus.sh" store_admin_password; echo 'store_admin_password'; } > "$WORK/nexus-admin.sh"
{ fn_if "$K3S/scylla.sh" cqlsh_stdin; fn "$K3S/scylla.sh" ensure_superuser_secret; echo 'ensure_superuser_secret'; } > "$WORK/scylla.sh"
{ fn "$K3S/grafana-mcp-token.sh" cluster_token_valid; sed -n '/^case "\$MODE" in/,/^esac/p' "$K3S/grafana-mcp-token.sh"; } > "$WORK/mcp.sh"
between setup-gpu-controld.sh '^# --- Token' '^# --- Install daemon' > "$WORK/gpu.sh"
# ... and with the steps that send the token to the machine (with the lines around it, when they are about the trace)
# and to the cluster.
{ cat "$WORK/gpu.sh"; grep -B1 -A1 '^printf .*"\$TOKEN" | ssh ' "$K3S/setup-gpu-controld.sh" | grep '^printf \|^provision::xtrace_'
  sed -n -e '/^kubectl .*create secret generic "\$SECRET_NAME"/,/apply -f -/p' -e '/^provision::apply_secret_value /p' "$K3S/setup-gpu-controld.sh"; } > "$WORK/gpu-token.sh"
between observability.sh "^  # Dead-man's switch (see" '^  if .*"\$DEADMAN_ENABLED" == "true"' > "$WORK/deadman-step.sh"
# grafana-mcp-token.sh from the new token to its Secret; the stand-in of encrypt.sh writes SOPS_FILE.
{ echo 'MODE=--rotate FILE=mcp-grafana-token.yaml'
  echo 'PLAIN="$ENVS_ROOT/fake/secrets.plain/$FILE" SOPS_FILE="$ENVS_ROOT/fake/secrets.sops/$FILE"'
  grep '^extract_token() {.*}$' "$K3S/grafana-mcp-token.sh"
  for f in mint_token store_token; do fn "$K3S/grafana-mcp-token.sh" "$f"; done
  sed -n '/^TOKEN=""/,/^esac/p' "$K3S/grafana-mcp-token.sh"; } > "$WORK/mcp-token.sh"
{ between join-worker.sh '^# --- Check if already joined' '^  NODE_STATUS='; echo 'echo already-joined; else echo installs-agent; fi'; } > "$WORK/join.sh"
RUNNERS_SH="$K3S/github-action-runner.sh"
{ echo 'regular_runner_replicas() { echo 2; }'; fn "$RUNNERS_SH" create_runner_deployment; echo create_runner_deployment; } > "$WORK/runner.sh"
{ fn_if "$RUNNERS_SH" runner_image_in_harbor; fn "$RUNNERS_SH" detect_custom_runner_image
  echo 'detect_custom_runner_image; echo "custom=$CUSTOM_RUNNER_IMAGE"; echo "kept=${KEPT_RUNNER_IMAGE:-} ${KEPT_RUNNER_PULL_POLICY:-}"'; } > "$WORK/image.sh"
{ for f in apply_runner_secret github_app_values secret_values copy_nexus_credentials copy_postgres_credentials; do fn_if "$RUNNERS_SH" "$f"; done
  fn "$RUNNERS_SH" apply_github_credentials; echo apply_github_credentials; } > "$WORK/app.sh"
{ fn "$RUNNERS_SH" github_api; fn "$RUNNERS_SH" restrict_runner_group; echo 'RUNNER_GROUP_NAME=Default ALLOW_RUNNER_REPO_REMOVAL=false'
  sed -n '/restrict_runner_group ||/p' "$RUNNERS_SH"; } > "$WORK/group.sh"
{ echo 'set -- $FLAGS'; between observability.sh '^# Parse flags' '^# --- Validation ---'; echo 'echo accepted'; } > "$WORK/flags.sh"
between observability.sh '^# Create namespace' '^# Sync dashboards-only mode' > "$WORK/namespace.sh"
{ fn "$OBS" prometheus_export_manifests; fn "$OBS" ensure_prometheus_export; between observability.sh '^if .*"\$EXPORT_ONLY" == "true" ]]; then' '^ensure_dns_records'; echo 'echo not-only'; } > "$WORK/export-only.sh"
{ fn "$OBS" prometheus_export_manifests; fn "$OBS" ensure_prometheus_export; sed -n '/^    ensure_prometheus_export/p' "$OBS"; echo 'echo the-other-steps'; sed -n '/^if .*EXPORT_FAILED/,/^fi/p' "$OBS"; } > "$WORK/export-full.sh"
{ fn "$OBS" ensure_grafana_admin_login; echo 'ensure_grafana_admin_login; echo goes-on'; } > "$WORK/login.sh"

RELEASES='[{"name": "grafana", "namespace": "observability", "chart": "grafana-1", "status": "deployed"},
  {"name": "alloy", "namespace": "observability", "chart": "alloy-1", "status": "failed"},
  {"name": "promtail", "namespace": "observability", "chart": "promtail-1", "status": "deployed"}]'
MARK='marker-Zq7/+x' MARK64="$(printf '%s' 'marker-Zq7/+x' | base64)"
# shellcheck disable=SC2034,SC2329  # read and called by the pieces
piece() { # <piece> [<the read under test: a part of its arguments>] [<what it prints>] -> output, rc=<status>
  : > "$CALLS"
  ( set +e
    ( set -euo pipefail
      PIECE="$1" TARGET="${2:-}" PRINTS="${3:-found}"   # not names that a function of the script has
      log() { echo "$*"; }; info() { echo "$*"; }; ok() { echo "$*"; }
      warn() { echo "warn $*" >&2; }; err() { echo "err $*" >&2; }
      provision::assert_plaintext_ignored() { :; }
      provision::dex_register_client() { printf '%s' "$MARK"; }
      provision::grafana_pod() { echo grafana-0; }
      provision::curl_user_cfg() { :; }
      curl() {
        local a last=""
        for a in "$@"; do [[ "$last" != -K ]] || cat "$a" > "$WORK/curl.cfg"; last="$a"; done
        echo "curl ${*//$'\n'/ }" >> "$CALLS"; printf '%b' "${HARBOR_SAYS:-}"
      }
      jq() { echo "jq ${*//$'\n'/ }" >> "$CALLS"; command jq "$@"; }
      yq() { echo "yq ${*//$'\n'/ }" >> "$CALLS"; command yq "$@"; }
      provision::github_get_installation_token() { printf '%s' "$MARK"; }
      sops() { return 1; }
      # GENERATED is the answer in base64 or, when it is hex, in hex; the other kind is a real one.
      openssl() {
        if [[ "$2" == -hex && ! "${GENERATED:-}" =~ ^[0-9a-f]+$ || -z "${GENERATED:-}" ]]; then command openssl "$@"; else printf '%s\n' "$GENERATED"; fi
      }
      ssh() { { echo "ssh $*"; echo "on ssh's stdin: $(cat)"; } >> "$CALLS"; }
      ensure_account() { echo 7; }
      mint_token() { echo minted; }
      store_token() { echo "WRITE token" >> "$CALLS"; }
      kubectl() {
        local a=" $* " key
        key="${a##* --from-file=}"; key="${key%%=*}"   # the key that gets the value on stdin
        echo "kubectl ${*//$'\n'/ }" >> "$CALLS"
        case "$a" in
          *" exec "*"admin.password"*) echo "${GENERATED:-initial}"; return 0 ;;
          *" exec "*wget*) cat > /dev/null; printf '%s' "${GRAFANA_SAYS-accepted}"; return 0 ;;
          # Asking whether a password works (a SELECT on stdin, after the password) is no change.
          *" exec "*cqlsh*) a=$([[ "$a" != *" -i "* ]] || cat); [[ "$a" == *$'\n'SELECT\ * ]] || echo WRITE >> "$CALLS"
            printf '%s\n' "$a" >> "$CALLS"; return 0 ;;
          *" exec "*) { echo WRITE; cat; } >> "$CALLS"; return 0 ;;
          *" get ns "*) answer "${NS_STATE:-present}" namespace/x "$@"; return ;;
          *" get pod"*) echo pod-0; return 0 ;;
          *" rollout "*) return 0 ;;
          *" label --local "*) cat; return 0 ;;
          *" create secret "*=/dev/stdin*" --dry-run=client "*) printf '{kind: Secret, args: "%s", value: %s}\n' "$*" "$(base64 | tr -d '\n')"; return 0 ;;
          *" create secret "*" --dry-run=client "*) echo "{kind: Secret, args: \"$*\"}"; return 0 ;;
          *" create secret "*=/dev/stdin" "*) { echo "WRITE $*"; echo "$key=$(cat)"; } >> "$CALLS"; return 0 ;;
          *" apply -f /"*) { echo "WRITE $*"; cat "${!#}"; } >> "$CALLS"; return 0 ;;
          *" apply "*|*" create -f - "*|*" replace -f - "*) { echo "WRITE $*"; cat; } >> "$CALLS"; return 0 ;;
          *" create "*) echo "WRITE $*" >> "$CALLS"; return 0 ;;
        esac
        if [[ -n "$TARGET" && "$a" == *"$TARGET "* ]]; then answer "$STATE" "$PRINTS" "$@"
        elif [[ -n "${ALSO:-}" && "$a" == *"$ALSO "* ]]; then answer present "${ALSO_PRINTS:-found}" "$@"   # a second thing that is there
        else answer absent "" "$@"; fi
      }
      helm() {
        echo "helm $*" >> "$CALLS"
        case "$1" in
          list) case "$STATE" in fail|forbidden) answer "$STATE" "" ;; absent) echo '[]' ;;
                  *) "$REPO/tests/stub-helm-list.sh" "$RELEASES" "$@" ;; esac ;;
          status) [[ "$STATE" == present ]] || { echo 'Error: no answer' >&2; return 1; } ;;
          get) case "$STATE" in present) printf '%s' "${HELM_VALUES:-null}" ;; absent) echo 'Error: release: not found' >&2; return 1 ;;
                 *) answer "${STATE#values-}" "" ;; esac ;;
        esac
      }
      NAMESPACE_OBSERVABILITY=observability NAMESPACE_SSO=sso NAMESPACE_NEXUS=nexus NAMESPACE_SCYLLA=scylla NAMESPACE_RUNNER=runners
      NS=minio NAMESPACE=gpu SECRET_NAME=gpu-token SUPERUSER_SECRET=scylla-superuser SCYLLA_POD=scylla-0 NODE_NAME=w1
      ENV_NAME=fake ENVS_ROOT="$WORK/envs" REPO_ROOT="$WORK/repo" HOSTNAME=example.com NEXUS_HOST=nexus.example.com GRAFANA_HOST=grafana.example.com
      DRY_RUN="${DRY_RUN:-false}" SKIP_SSO=false MODE=--ensure SECRET=mcp-grafana-token ns=observability ACCOUNT=mcp SOPS_FILE=/nonexistent
      BOOTSTRAP_MODE=false CUSTOM_RUNNER_IMAGE=false KEPT_RUNNER_IMAGE='' KEPT_RUNNER_PULL_POLICY='' EXPORT_ONLY="${EXPORT_ONLY:-false}" EXPORT_FAILED=false RULES_ONLY=false
      PROMETHEUS_EXPORT_ALLOWED_CIDRS="${CIDRS-10.0.0.0/8}" PROMETHEUS_EXPORT_HOST=prometheus.example.com GRAFANA_REMOTE_PROMETHEUS_SECRET=remote
      PROMETHEUS_EXPORT_SECRET=export PROMETHEUS_EXPORT_USER=u UCE_GRAFANA_PG_SECRET=uce UCE_PG_DATABASE=d UCE_PG_RO_ROLE=r UCE_PG_DATASOURCE_READY=''
      CLUSTER_ISSUER=letsencrypt INGRESS_CLASS=traefik ALERTMANAGER_DEADMAN_URL="${DEADMAN:-}" SSH_OPTS=(-o BatchMode=yes) SSH_TARGET=box
      # shellcheck disable=SC1091
      source "$WORK/xtrace.sh"
      # shellcheck disable=SC1091
      source "$WORK/reads-fn.sh"
      [[ -z "${DEX_MARK:-}" ]] || DEX_CLIENT_SECRET_GRAFANA="$DEX_MARK"
      [[ -z "${TRACE:-}" ]] || set -x
      # shellcheck disable=SC1090
      source "$WORK/$PIECE" ) 2>&1 < /dev/null; echo "rc=$?" )
}
stops() { # <output> <object>: the run stopped with a message that names the object, and wrote nothing
  [[ "$1" == *"Could not read "*"$2"*"rc=1" ]] && ! grep -q '^WRITE' "$CALLS"
}
went() { # <output> <text>: the run went on, and printed or wrote the text
  [[ "$1" == *rc=0 ]] && { [[ "$1" == *"$2"* ]] || grep -qF -e "$2" "$CALLS"; }
}
kept() { # <output>: the run went on and wrote nothing
  [[ "$1" == *rc=0 ]] && ! grep -q '^WRITE' "$CALLS"
}
export_json="$(jq -nc --arg p "$MARK64" '{kind: "Secret", type: "kubernetes.io/basic-auth", data: {username: "dQ==", password: $p}}')"
fresh_envs; mkdir -p "$WORK/repo/tools/sops"   # an encrypt.sh that writes what the script checks for
cat > "$WORK/repo/tools/sops/encrypt.sh" <<EOF
#!/bin/sh
printf '%s\n' 'data: {password: "ENC[x]"}' 'token: ENC[x]' > "$WORK/envs/\$1/secrets.sops/\$2"
EOF
chmod +x "$WORK/repo/tools/sops/encrypt.sh"
mkdir -p "$WORK/envs/fake/secrets.plain"
printf 'stringData:\n  githubOrg: example\n' > "$WORK/envs/fake/secrets.plain/github-oauth-credentials.yaml"
mkdir -p "$WORK/envs/shared/secrets.plain"
printf 'stringData:\n  githubAppID: 12\n  githubAppInstallationID: 34\n  githubAppPrivateKey: "%s"\n' "$MARK" > "$WORK/envs/shared/secrets.plain/github-app-credentials.yaml"
resend_json="$(jq -nc --arg k "$MARK64" '{apiVersion: "v1", kind: "Secret", type: "Opaque", data: {api_key: $k}}')"
robot_json='{"kind":"Secret","data":{"username":"eA==","password":"eA=="}}'
n=0
# What is read; the piece; the read; what it prints; the run when it is not there; the run when it is.
while IFS='|' read -r what file target out absent present; do
  n=$((n + 1))
  HARBOR_SAYS=''; [[ "$file" != image.sh ]] || HARBOR_SAYS='[{"digest": "x"}]\n200'
  for STATE in fail forbidden; do
    got="$(piece "$file" "$target" "$out")"
    check "$what cannot be read ($STATE) -> the run stops and nothing is written" stops "$got" "${target##* }"
  done
  STATE=absent; got="$(piece "$file" "$target" "$out")"
  check "$what is not there -> $absent" went "$got" "$absent"
  STATE=present; got="$(piece "$file" "$target" "$out")"
  if [[ "$present" == kept ]]; then check "$what is there -> nothing is written" kept "$got"
  else check "$what is there -> $present" went "$got" "$present"; fi
done <<EOF
resend-api-key in default|receivers.sh|-n default get secret resend-api-key|$resend_json|api_key=unconfigured|Mirrored resend-api-key
Grafana's admin password|admin.sh|get secret grafana|$MARK64|generated one|reusing the one
Grafana's PostgreSQL login|grafana-pg.sh|get secret uce|$MARK64|Generated a r password|datasource=true
the export credential|export.sh|get secret export|$export_json|Generating the export credential|kept
pomerium-proxy|via.sh|get svc pomerium-proxy|service/x|behind-pomerium=false|behind-pomerium=true
the ServiceMonitor CRD|crds.sh|get crd servicemonitors.monitoring.coreos.com|crd/x|installs-crds|kept
MinIO's root login|minio.sh|get secret minio-root|secret/x|MINIO_ROOT_PASSWORD|kept
Nexus' volume|nexus-pvc.sh|get pvc nexus-data|pvc/x|claim=new|claim=nexus-data
Nexus' volume, second name|nexus-pvc.sh|get pvc nexus-nexus-data|pvc/x|claim=new|claim=nexus-nexus-data
Nexus' admin login|nexus-admin.sh|get secret nexus-admin-credentials|secret/x|password=initial|kept
Scylla's superuser|scylla.sh|get secret scylla-superuser|secret/x|ALTER ROLE|kept
the GPU daemon's token|gpu.sh|get secret gpu-token|$MARK64|Minted a new|Reusing existing
the worker node|join.sh|get node w1|node/w1|installs-agent|already-joined
mcp-grafana's token|mcp.sh|get secret mcp-grafana-token|token|Token minted|nothing to do
the runners' Nexus login|runner.sh|get secret nexus-credentials|secret/x|kind: RunnerDeployment|name: NEXUS_PASSWORD
the runners' PostgreSQL login|runner.sh|get secret postgres-credentials|secret/x|kind: RunnerDeployment|name: POSTGRES_PASSWORD
the bootstrap runners|runner.sh|get runnerdeployment fake-bootstrap-runners|found|kind: RunnerDeployment|delete runnerdeployment fake-bootstrap-runners
the runners' Harbor login|image.sh|get secret harbor-robot-runner|$robot_json|custom=false|custom=true
EOF
check "all 18 reads were tried" [ "$n" = 18 ]
HARBOR_SAYS=''

# The two Secrets that Alertmanager mounts: a placeholder only where there is none, never applied.
for v in alertmanager-telegram:bot_token resend-api-key:api_key; do
  name="${v%%:*}" key="${v#*:}" read_it="-n observability get secret ${v%%:*}" there=secret/x
  [[ "$name" != resend-api-key ]] || there="$resend_json"
  for STATE in fail forbidden; do
    got="$(piece receivers.sh "$read_it")"
    check "$name cannot be read ($STATE) -> the run stops and no placeholder is written" stops "$got" "$name"
    got="$(DRY_RUN=true piece receivers.sh "$read_it")"
    check "$name cannot be read ($STATE), dry run -> stops, not reported as missing" stops "$got" "$name"
  done
  STATE=absent; got="$(piece receivers.sh "$read_it")"
  check "$name is not there -> a placeholder, with kubectl create" \
    bash -c '[[ "$1" == *rc=0 ]] && grep -q "$2=unconfigured" "$3" && ! grep -q "^WRITE.*apply" "$3"' _ "$got" "$key" "$CALLS"
  STATE=present; got="$(piece receivers.sh "$read_it" "$there")"
  check "$name is there -> nothing writes it" \
    bash -c '[[ "$1" == *rc=0 ]] && ! grep -q "$2=unconfigured" "$3"' _ "$got" "$key" "$CALLS"
done

# A later run puts the key in place of the placeholder that an earlier run made, and of nothing else.
in_observability() { # <jq filter on the placeholder>: what namespace observability has
  jq -nc '{apiVersion: "v1", kind: "Secret", type: "Opaque", data: {api_key: ("unconfigured" | @base64)},
    metadata: {name: "resend-api-key", resourceVersion: "41", labels: {"infra-skills/placeholder": "true"}}} | '"$1"
}
read_it='-n observability get secret resend-api-key' ALSO='-n default get secret resend-api-key' ALSO_PRINTS="$resend_json"
STATE=present; got="$(piece receivers.sh "$read_it" "$(in_observability .)")"
check "resend-api-key is the script's placeholder, the real one is there -> replaced, and only as it was read" \
  bash -c '[[ "$1" == *"Mirrored resend-api-key"*rc=0 ]] && grep -q "^WRITE.* replace -f -" "$2" && grep "\"resourceVersion\":\"41\"" "$2" | grep -qF "$3"' _ "$got" "$CALLS" "$MARK64"
for c in 'a real key under the label|.data.api_key = ("real" | @base64)' 'a second key under the label|.data.other = "eA=="' \
  'no label|del(.metadata.labels)' 'another label value|.metadata.labels["infra-skills/placeholder"] = "false"'; do
  got="$(piece receivers.sh "$read_it" "$(in_observability "${c#*|}")")"
  check "resend-api-key has ${c%%|*} -> it stays" bash -c '[[ "$1" == *rc=0 ]] && ! grep -q "^WRITE.*resend\|^WRITE.*replace" "$2"' _ "$got" "$CALLS"
done
got="$(DRY_RUN=true piece receivers.sh "$read_it" "$(in_observability .)")"
check "resend-api-key is the placeholder, dry run -> said, nothing written" \
  bash -c '[[ "$1" == *"is a placeholder; a real run replaces it"*rc=0 ]] && ! grep -q "^WRITE" "$2"' _ "$got" "$CALLS"
got="$(TRACE=1 piece receivers.sh "$read_it" "$(in_observability .)")"
check "bash -x: the key is not shown when it is copied" \
  bash -c '[[ "$1" == *"+ "*rc=0 && "$1" != *"$2"* ]]' _ "$got" "$MARK64"
for c in 'no api_key|{"other":"eA=="}' 'an empty api_key|{"api_key":""}' 'an api_key that is not base64|{"api_key":"!!!"}' 'no data|null'; do
  ALSO_PRINTS="$(jq -nc --argjson d "${c#*|}" '{apiVersion: "v1", kind: "Secret", type: "Opaque", data: $d}')"
  got="$(piece receivers.sh "$read_it" "$(in_observability .)")"
  check "resend-api-key is the placeholder, the one in default has ${c%%|*} -> stops and says so, the placeholder stays" \
    bash -c '[[ "$1" == *"default/resend-api-key"*"no usable value for: api_key"*rc=1 ]] && ! grep -q "^WRITE.*resend\|^WRITE.*replace" "$2"' _ "$got" "$CALLS"
done
ALSO='' ALSO_PRINTS=''
got="$(piece receivers.sh "$read_it" "$(in_observability .)")"
check "resend-api-key is the placeholder and there is no real one -> the placeholder stays, with a warning" \
  bash -c '[[ "$1" == *"has a PLACEHOLDER"*rc=0 ]] && ! grep -q "^WRITE.*resend" "$2"' _ "$got" "$CALLS"

# A dry run writes nothing, and no mode that changes one thing takes a flag that asks for another.
for FLAGS in '--sync-dashboards --dry-run' '--dry-run --sync-dashboards' '--sync-dashboards --rules-only' '--sync-dashboards --export-only' \
  '--export-only --dry-run' '--export-only --rules-only'; do
  check "observability.sh $FLAGS -> refused" bash -c '[[ "$1" == *"contradict each other"*rc=1 && "$1" != *accepted* ]]' _ "$(piece flags.sh)"
done
for FLAGS in '' --dry-run --rules-only --sync-dashboards --export-only '--rules-only --skip-loki' '--sync-dashboards --skip-dns'; do
  check "observability.sh ${FLAGS:-without flags} -> accepted" went "$(piece flags.sh)" accepted
done
STATE=absent
got="$(NS_STATE=absent DRY_RUN=true piece namespace.sh)"
check "the namespace is missing, dry run -> said, not created" bash -c '[[ "$1" == *"is missing"*rc=0 ]] && ! grep -q "^WRITE" "$2"' _ "$got" "$CALLS"
got="$(NS_STATE=fail DRY_RUN=true piece namespace.sh)"; check "the namespace cannot be read, dry run -> stops" stops "$got" observability
for c in fail forbidden; do
  got="$(NS_STATE="$c" piece namespace.sh)"; check "the namespace cannot be read ($c) -> stops, not created" stops "$got" observability
done
got="$(NS_STATE=absent piece namespace.sh)"; check "the namespace is missing -> created" went "$got" "create ns observability"
got="$(NS_STATE=present piece namespace.sh)"; check "the namespace is there -> not created" kept "$got"

# The export: a failure is an exit code, also of the run that goes on with the other steps.
for STATE in fail forbidden; do
  got="$(EXPORT_ONLY=true piece export-only.sh 'get secret export')"
  check "--export-only, the credential cannot be read ($STATE) -> exit 1, nothing written" stops "$got" export
  got="$(piece export-full.sh 'get secret export')"
  check "a full run, the credential cannot be read ($STATE) -> the other steps are done, exit 1" \
    bash -c '[[ "$1" == *"Could not read "*the-other-steps*rc=1 ]]' _ "$got"
  got="$(CIDRS='' EXPORT_ONLY=true piece export-only.sh 'delete ingress prometheus-export --ignore-not-found')"
  check "--export-only, the export cannot be taken down ($STATE) -> exit 1" bash -c '[[ "$1" == *"Could not remove the Prometheus export"*rc=1 ]]' _ "$got"
done
STATE=absent
got="$(CIDRS='' EXPORT_ONLY=true piece export-only.sh)"; check "--export-only without an export -> exit 0" kept "$got"
STATE=present
got="$(EXPORT_ONLY=true piece export-only.sh 'get secret export' "$export_json")"
check "--export-only, all well -> the export is put up, exit 0" bash -c '[[ "$1" == *rc=0 ]] && grep -q "kind: Ingress$" "$2"' _ "$got" "$CALLS"
got="$(piece export-full.sh 'get secret export' "$export_json")"; check "a full run, all well -> exit 0" went "$got" the-other-steps

# Grafana's stored admin password: reset when Grafana answers 401 to the configured one, and only then.
# shellcheck disable=SC2016
sed 's/^ensure_grafana_admin_login; /kubectl() { echo "kubectl ${*\/\/$'"'\\\\n'"'\/ }" >> "$CALLS"; grafana_exec "$*"; }; &/' "$WORK/login.sh" > "$WORK/login2.sh"
# shellcheck disable=SC2329  # called by the piece
grafana_exec() { # what kubectl exec prints for the wget in Grafana's pod
  case "$1" in *reset-admin-password*) GRAFANA_HTTP=200; return 0 ;; esac
  case "$GRAFANA_HTTP" in
    200) echo '{"login":"admin"}'; return 0 ;;
    timeout) echo 'wget: download timed out' >&2 ;;
    api) echo 'Unable to connect to the server: net/http: TLS handshake timeout' >&2; return 1 ;;
    exec-401) echo 'error: unable to upgrade connection: HTTP/1.1 401 Unauthorized' >&2; return 1 ;;   # about the exec, not Grafana
    *) echo "wget: server returned error: HTTP/1.1 $GRAFANA_HTTP Some Words" >&2 ;;
  esac
  echo 'command terminated with exit code 1' >&2; return 1
}
for GRAFANA_HTTP in timeout api exec-401 500 503 403; do
  got="$(piece login2.sh)"
  check "Grafana answers the admin login with $GRAFANA_HTTP -> the password is not reset" \
    bash -c '[[ "$1" == *"not reset"*goes-on*rc=0 ]] && ! grep -q reset-admin-password "$2"' _ "$got" "$CALLS"
done
GRAFANA_HTTP=401; got="$(piece login2.sh)"
check "Grafana refuses the admin login (401) -> the password is reset" \
  bash -c '[[ "$1" == *"admin password reset"*goes-on*rc=0 ]] && grep -q reset-admin-password "$2"' _ "$got" "$CALLS"
GRAFANA_HTTP=200; got="$(piece login2.sh)"
check "Grafana accepts the admin login -> nothing is reset" bash -c '[[ "$1" == *accepts*rc=0 ]] && ! grep -q reset-admin-password "$2"' _ "$got" "$CALLS"

# The values of the live Grafana release, before an upgrade that could drop something.
echo 'a: 1' > "$WORK/new-values.yaml"; HELM_VALUES='{"envFromSecret": "grafana-dex-secret"}'
for STATE in fail forbidden values-fail values-forbidden; do
  got="$(piece guard.sh)"
  check "the live Grafana release cannot be read ($STATE) -> no upgrade" \
    bash -c '[[ "$1" == *"Could not read "*rc=1 && "$1" != *upgrades* ]]' _ "$got"
done
STATE=absent; got="$(piece guard.sh)"; check "no Grafana release -> the installation goes on" went "$got" upgrades
STATE=present; got="$(piece guard.sh)"
check "a live Grafana release would lose its SSO Secret -> no upgrade" \
  bash -c '[[ "$1" == *"envFromSecret grafana-dex-secret"*rc=1 ]]' _ "$got"
echo 'envFromSecret: grafana-dex-secret' > "$WORK/new-values.yaml"; got="$(piece guard.sh)"
check "a live Grafana release keeps what it has -> the upgrade goes on" went "$got" upgrades
for c in alloy promtail; do
  for STATE in fail forbidden; do
    got="$(piece "$c.sh")"; check "the other log shipper ($c) cannot be read ($STATE) -> stops" stops "$got" observability
  done
  STATE=absent; got="$(piece "$c.sh")"; check "no $c release -> goes on" went "$got" one-shipper
  STATE=present; got="$(piece "$c.sh")"; check "a $c release is seen" went "$got" two-shippers
done

# mcp-grafana's token: replaced only when Grafana refuses it, not when it gives no answer.
STATE=present
for v in "accepted:nothing to do" "refused:Token minted"; do
  got="$(GRAFANA_SAYS="${v%%:*}" piece mcp.sh 'get secret mcp-grafana-token' "$MARK64")"
  check "Grafana has ${v%%:*} the token -> ${v#*:}" went "$got" "${v#*:}"
done

got="$(GRAFANA_SAYS='' piece mcp.sh 'get secret mcp-grafana-token' "$MARK64")"
check "Grafana gives no answer about the token -> stops, the token stays" \
  bash -c '[[ "$1" == *"mcp-grafana-token"*rc=1 ]] && ! grep -q "^WRITE" "$2"' _ "$got" "$CALLS"

# Harbor gives no answer about the runner image: runners that are there keep the one they have, and
# without runners the run stops before it changes anything.
STATE=present
no_image() { # <output>: stopped with the two ways on, nothing written or deleted
  [[ "$1" == *"Harbor (harbor.example.com) did not say"*"run this again"*"--custom-runner"*rc=1 ]] &&
    ! grep -q '^WRITE\|delete runnerdeployment' "$CALLS"
}
got="$(HARBOR_SAYS='\n503' piece image.sh 'get secret harbor-robot-runner' "$robot_json")"
check "no answer from Harbor, no runners yet -> stops, with the two ways on" no_image "$got"
for c in fail forbidden; do
  sed "s/^detect_custom_runner_image;/eval \"base_\$(declare -f kubectl)\"; kubectl() { case \" \$* \" in *\" get crd \"*) answer $c '' \"\$@\" ;; *) base_kubectl \"\$@\" ;; esac; }; &/" \
    "$WORK/image.sh" > "$WORK/image-crd.sh"
  got="$(HARBOR_SAYS='[]\n200' piece image-crd.sh 'get secret harbor-robot-runner' "$robot_json")"
  check "ARC's CRD cannot be read ($c) -> stops" stops "$got" runnerdeployments.actions.summerwind.dev
done
# shellcheck disable=SC2016
sed 's/^detect_custom_runner_image;/kubectl() { case "$*" in *" crd "*|"get crd "*) answer present crd\/x "$@" ;; *imagePullPolicy*) answer "$RUNNERS" "$RUN_NOW Always" "$@" ;; *runnerdeployment*) answer "$RUNNERS" "$RUN_NOW" "$@" ;; *" -o json "*|*" -o json") echo "$robot_json" ;; *) echo eA== ;; esac; }; &/' "$WORK/image.sh" > "$WORK/image2.sh"
RUN_NOW=harbor.example.com/library/github-runner:latest
got="$(RUNNERS=present HARBOR_SAYS='\n503' piece image2.sh)"
check "no answer from Harbor, the runners use the custom image -> they keep it" went "$got" "kept=$RUN_NOW Always"
for RUNNERS in fail forbidden; do
  got="$(RUNNERS="$RUNNERS" HARBOR_SAYS='\n503' piece image2.sh)"
  check "no answer from Harbor or about the runners ($RUNNERS) -> stops" stops "$got" fake-runners
  for c in 'has the image|[{"digest": "x"}]' 'does not have the image|[]'; do
    got="$(RUNNERS="$RUNNERS" HARBOR_SAYS="${c#*|}\n200" piece image2.sh)"
    check "Harbor ${c%%|*}, no answer about the runners ($RUNNERS) -> stops" stops "$got" fake-runners
  done
done
for c in '<html>maintenance</html>' '' '{"errors": []}' '[{"digest"' '[null]' '[{}]' '["x"]'; do
  got="$(RUNNERS=present HARBOR_SAYS="$c\n200" piece image2.sh)"
  check "HTTP 200 without a list of artifacts (${c:-empty}), the runners use the custom image -> they keep it" went "$got" "kept=$RUN_NOW Always"
done
got="$(RUNNERS=present HARBOR_SAYS='[]\n200' piece image2.sh)"; check "Harbor does not have the image -> the vanilla image" went "$got" custom=false
got="$(RUNNERS=absent HARBOR_SAYS='[{"digest": "x"}]\n200' piece image2.sh)"; check "Harbor has the image, no runners yet -> the custom image" went "$got" custom=true
got="$(RUNNERS=present RUN_NOW=example.com/own:1 HARBOR_SAYS='[{"digest": "x"}]\n200' piece image2.sh)"
check "Harbor has the image, the runners use another one -> they keep it" went "$got" "kept=example.com/own:1 Always"
# The same through the script's own calls, in its own order.
{ for f in apply_runner_secret github_app_values secret_values copy_nexus_credentials copy_postgres_credentials runner_image_in_harbor; do fn_if "$RUNNERS_SH" "$f"; done
  echo 'regular_runner_replicas() { echo 2; }'
  for f in apply_github_credentials detect_custom_runner_image create_runner_deployment; do fn "$RUNNERS_SH" "$f"; done
  cat <<'EOF'
eval "base_$(declare -f kubectl)"
kubectl() {
  case " $* " in
    *" get crd runnerdeployments.actions.summerwind.dev "*) answer "${ARC_CRD:-present}" crd/x "$@" ;;
    *" get runnerdeployment fake-runners "*imagePullPolicy*) answer "$RUNNERS" "$RUN_NOW" "$@" ;;
    *" get runnerdeployment fake-runners "*) answer "$RUNNERS" "${RUN_NOW% *}" "$@" ;;
    *) base_kubectl "$@" ;;
  esac
}
CUSTOM_RUNNER_IMAGE="${CUSTOM_FLAG:-false}"
EOF
  grep -E '^(apply_github_credentials|detect_custom_runner_image|create_runner_deployment)$' "$RUNNERS_SH"
} > "$WORK/in-order.sh"
check "the three steps of the runner script are found" [ "$(tail -3 "$WORK/in-order.sh" | grep -c '^[a-z_]*$')" = 3 ]
in_order() { piece in-order.sh 'get secret harbor-robot-runner' "$robot_json"; }
written_image() { # <image> [<pull policy>]: what the RunnerDeployment was written with
  [[ "$(grep -A1 '^      image: ' "$CALLS" | tr -s ' ' | sed 's/^ //' | grep '^image')" == "image: $1${2:+$'\n'imagePullPolicy: $2}" ]]
}
ALSO='get runnerdeployment fake-bootstrap-runners'
for c in 503 401 000; do
  got="$(RUNNERS=absent HARBOR_SAYS="\n$c" in_order)"
  check "no answer from Harbor ($c), only bootstrap runners -> stops before anything is changed, they stay" no_image "$got"
done
got="$(RUNNERS=absent HARBOR_SAYS='[null]\n200' in_order)"
check "a list from Harbor without an artifact, only bootstrap runners -> stops the same way" no_image "$got"
got="$(ARC_CRD=absent RUNNERS=fail HARBOR_SAYS='\n503' in_order)"
check "no answer from Harbor, ARC is not installed -> stops the same way" no_image "$got"
got="$(CUSTOM_FLAG=true RUNNERS=absent HARBOR_SAYS='\n503' in_order)"
check "no answer from Harbor, --custom-runner -> the custom image" \
  eval '[[ "$got" == *rc=0 ]] && written_image harbor.example.com/library/github-runner:latest Always'
for RUN_NOW in 'harbor.example.com/library/github-runner:latest IfNotPresent' 'harbor.example.com/library/github-runner:latest Never' \
    'harbor.example.com/library/github-runner:2026-12-01 IfNotPresent' 'example.com/own@sha256:12 ' 'summerwind/actions-runner:v1 '; do
  got="$(RUNNERS=present RUN_NOW="$RUN_NOW" HARBOR_SAYS='\n503' in_order)"
  check "no answer from Harbor, the runners have ${RUN_NOW% *} -> they keep it, with its pull policy" \
    eval '[[ "$got" == *rc=0 ]] && written_image $RUN_NOW'
done
# Nor does Harbor's answer about the standard image, or the lack of its robot, say anything about another image.
VANILLA=summerwind/actions-runner:v2.336.0-ubuntu-24.04
for RUN_NOW in 'harbor.example.com/library/github-runner:2026-12-01 IfNotPresent' 'example.com/own@sha256:12 Never'; do
  for c in 'has|[{"digest": "x"}]' 'does not have|[]'; do
    got="$(RUNNERS=present RUN_NOW="$RUN_NOW" HARBOR_SAYS="${c#*|}\n200" in_order)"
    check "Harbor ${c%%|*} the standard image, the runners have ${RUN_NOW% *} -> they keep it, with its pull policy" \
      eval '[[ "$got" == *rc=0 ]] && written_image $RUN_NOW'
  done
done
for RUN_NOW in 'harbor.example.com/library/github-runner:latest IfNotPresent' 'example.com/own:1 Never'; do
  got="$(STATE=absent RUNNERS=present RUN_NOW="$RUN_NOW" HARBOR_SAYS='\n000' in_order)"
  check "no Harbor robot, the runners have ${RUN_NOW% *} -> they keep it, with its pull policy" \
    eval '[[ "$got" == *rc=0 ]] && written_image $RUN_NOW'
done
got="$(STATE=absent RUNNERS=fail HARBOR_SAYS='\n000' in_order)"
check "no Harbor robot, no answer about the runners -> stops" stops "$got" fake-runners
got="$(STATE=absent RUNNERS=present RUN_NOW='summerwind/actions-runner:v1 Always' HARBOR_SAYS='\n000' in_order)"
check "no Harbor robot, the runners have an older vanilla image -> the current vanilla image" \
  eval '[[ "$got" == *rc=0 ]] && written_image $VANILLA'
got="$(CUSTOM_FLAG=true STATE=absent RUNNERS=present RUN_NOW='example.com/own:1 Never' HARBOR_SAYS='\n000' in_order)"
check "no Harbor robot, --custom-runner -> the standard custom image" \
  eval '[[ "$got" == *rc=0 ]] && written_image harbor.example.com/library/github-runner:latest Always'
got="$(RUNNERS=present RUN_NOW='summerwind/actions-runner:v1 ' HARBOR_SAYS='[{"digest": "x"}]\n200' in_order)"
check "Harbor has the image, the runners have the vanilla one -> the custom image" \
  eval '[[ "$got" == *rc=0 ]] && written_image harbor.example.com/library/github-runner:latest Always'
RUN_NOW=''
got="$(ARC_CRD=absent RUNNERS=fail HARBOR_SAYS='[]\n200' in_order)"
check "a first installation, Harbor does not have the image -> the vanilla image" \
  eval '[[ "$got" == *rc=0 ]] && written_image summerwind/actions-runner:v2.336.0-ubuntu-24.04'
STATE=absent; got="$(ARC_CRD=absent RUNNERS=fail HARBOR_SAYS='\n000' in_order)"
check "a first installation without Harbor or its robot -> the vanilla image" \
  eval '[[ "$got" == *rc=0 ]] && written_image summerwind/actions-runner:v2.336.0-ubuntu-24.04'
STATE=present ALSO=''

# The bootstrap runners go when the regular ones are there, not before the reads that can stop the run.
ALSO='get runnerdeployment fake-bootstrap-runners'
for c in nexus-credentials postgres-credentials; do
  for STATE in fail forbidden; do
    got="$(piece runner.sh "get secret $c")"
    check "$c cannot be read ($STATE) -> the bootstrap runners stay" \
      bash -c '[[ "$1" == *"Could not read "*rc=1 ]] && ! grep -q "delete runnerdeployment" "$2"' _ "$got" "$CALLS"
  done
done
STATE=absent; got="$(piece runner.sh 'get secret nexus-credentials')"
check "the bootstrap runners are deleted after the regular ones are applied" \
  bash -c '[[ "$1" == *rc=0 ]] && [[ "$(grep -n "^WRITE apply" "$2" | cut -d: -f1)" -lt "$(grep -n "delete runnerdeployment fake-bootstrap-runners" "$2" | cut -d: -f1)" ]]' _ "$got" "$CALLS"
ALSO=''

# The runners' copy of the PostgreSQL login, by the script and by the job in the cluster. One read of
# many fails (number PG_BAD): then nothing is written, or what the Secret says, never a default.
export PG_DIR="$WORK/pg" CALLS; mkdir -p "$PG_DIR/bin"
cat > "$PG_DIR/bin/kubectl" <<'EOF'
#!/bin/bash
a=" $* " doc=""
echo "kubectl $*" >> "$CALLS"
case "$a" in
  *" get secret "*)
    echo x >> "$PG_DIR/reads"
    if [[ "$(wc -l < "$PG_DIR/reads" | tr -d ' ')" == "${PG_BAD:-0}" ]]; then
      echo 'Unable to connect to the server: net/http: TLS handshake timeout' >&2; exit 1
    fi
    case "$a" in *" postgres-cluster-app "*) doc="$PG_DIR/source.json" ;; *" postgres-credentials "*) doc="$PG_DIR/copy.json" ;; esac
    if [[ ! -s "$doc" ]]; then
      [[ "$a" != *" --ignore-not-found "* ]] || exit 0
      echo 'Error from server (NotFound): not found' >&2; exit 1
    fi
    case "$a" in
      *" -o json "*) cat "$doc" ;;
      *" -o go-template="*) jq -r '.data | to_entries[] | "\(.key)=\(.value)"' "$doc" ;;
      *" -o jsonpath="*) k="${a#*.data.}"; jq -rj --arg k "${k%%\}*}" '.data[$k] // ""' "$doc" ;;
      *) echo secret/x ;;
    esac ;;
  *" create secret "*)
    for v in "$@"; do [[ "$v" != --from-literal=* ]] || printf '%s\n' "${v#--from-literal=}"; done |
      jq -Rnc --arg name "$(printf '%s' "$a" | sed 's/.* generic \([^ ]*\) .*/\1/')" '{kind: "Secret", metadata: {name: $name},
        data: ([inputs | capture("^(?<key>[^=]*)=(?<value>.*)$") | .value |= @base64] | from_entries)}' ;;
  *" apply "*)
    doc="$(cat)"
    if [[ -n "${PG_REFUSE:-}" ]]; then echo "error: refused, the patch: $doc" >&2; exit 1; fi
    printf '%s' "$doc" | jq -c 'select(.metadata.name == "postgres-credentials")' >> "$PG_DIR/written" ;;
  *" get pods "*) echo pod/runner-1 ;;
  *" exec "*) exit 1 ;;
esac
EOF
chmod +x "$PG_DIR/bin/kubectl"
pg_secret() { # <file> <key=value...>
  local out="$1"; shift
  printf '%s\n' "$@" | jq -Rnc '{kind: "Secret", data: ([inputs | capture("^(?<key>[^=]*)=(?<value>.*)$") | .value |= @base64] | from_entries)}' > "$PG_DIR/$out"
}
sed 's/^apply_github_credentials$/kubectl() { "$PG_DIR\/bin\/kubectl" "$@"; }; &/' "$WORK/app.sh" > "$WORK/app2.sh"
sed -n '/^                - |$/,/^SYNCEOF$/p' "$RUNNERS_SH" | sed -e '1d;$d' -e 's/^ \{18\}//' > "$WORK/sync.sh"
pg_run() { # <script|job>
  rm -f "$PG_DIR/reads" "$PG_DIR/written"
  if [[ "$1" == script ]]; then NAMESPACE_POSTGRES=postgres piece app2.sh
  else
    : > "$CALLS"
    ( PATH="$PG_DIR/bin:$PATH" SRC_NS=postgres SRC_SECRET=postgres-cluster-app DST_NS=runners DST_SECRET=postgres-credentials \
        RUNNER_POD_SELECTOR=x /bin/sh -ec "$(cat "$WORK/sync.sh")" 2>&1; echo "rc=$?" )
  fi
}
pg_written() { # the copy that was written, decoded
  [[ -s "$PG_DIR/written" ]] && jq -r '[.data | .host, .port, .username, .password, .database, .url | @base64d] | join(" ")' "$PG_DIR/written"
}
PG_ALL="db.example.com 6432 u $MARK shop postgresql://u:$MARK@db.example.com:6432/shop"
pg_secret copy.json host=db.example.com port=6432 username=u "password=$MARK" database=shop
for c in script job; do
  pg_secret source.json host=db.example.com port=6432 username=u "password=$MARK" dbname=shop
  wrong=""
  for n in 1 2 3 4 5 6 7 8 9; do
    got="$(PG_BAD=$n pg_run "$c")"; now="$(pg_written || true)"
    [[ -z "$now" || "$now" == "$PG_ALL" ]] || wrong+=" $n"
    [[ "$n" -gt 1 || "$c" == script || "$got" == *rc=1 ]] || wrong+=" $n-succeeds"
  done
  check "PostgreSQL login, $c: no failed read writes a default over the copy${wrong:+ (wrong: read$wrong)}" [ -z "$wrong" ]
  pg_secret source.json username=u "password=$MARK"
  got="$(pg_run "$c")"
  check "PostgreSQL login, $c: a Secret without host, port and database gets the defaults" \
    [ "$(pg_written)" = "postgres-cluster-rw.postgres.svc.cluster.local 5432 u $MARK app postgresql://u:$MARK@postgres-cluster-rw.postgres.svc.cluster.local:5432/app" ]
  got="$(PG_REFUSE=1 pg_run "$c")"
  check "PostgreSQL login, $c: a refused write is an error, without the values" \
    bash -c '[[ "$1" == *rc=1 && "$1" != *"the patch:"* && "$1" != *"$2"* ]]' _ "$got" "$MARK"
  rm "$PG_DIR/source.json"; got="$(pg_run "$c")"
  check "PostgreSQL login, $c: no Secret to copy -> nothing is written" [ ! -s "$PG_DIR/written" ]
done

# The secret values under `bash -x`: in no trace, in no argument, in what the script writes only.
echo 'register_dex_grafana_client' > "$WORK/register.sh"
between observability.sh 'Create a secret for the Dex client secret' 'cat >> "\$grafana_values" <<EOF$' > "$WORK/dex-secret.sh"
fn "$OBS" register_dex_grafana_client >> "$WORK/reads-fn.sh"
unseen() { # <output>: the trace is there, without the value, and no call has it as an argument
  [[ "$1" == *"+ "*rc=0 && "$1" != *"$MARK"* && "$1" != *"$MARK64"* ]] && ! grep -E '^(kubectl|helm|WRITE|curl|jq|yq|ssh) ' "$CALLS" | grep -qF -e "$MARK" -e "$MARK64"
}
STATE=present
got="$(TRACE=1 piece register.sh)"; check "bash -x: the Dex client secret of Grafana is not shown when it is registered" unseen "$got"
got="$(TRACE=1 DEX_MARK="$MARK" piece dex-secret.sh)"
check "bash -x: nor when it is written" unseen "$got"
check "... and the Secret has it" grep -qF "$MARK64" "$CALLS"
got="$(TRACE=1 piece admin.sh 'get secret grafana' "$MARK64")"; check "bash -x: Grafana's admin password is not shown" unseen "$got"
got="$(TRACE=1 piece grafana-pg.sh 'get secret uce' "$MARK64")"; check "bash -x: nor its PostgreSQL password" unseen "$got"
check "... and the Secret has it" grep -qF "$MARK64" "$CALLS"
got="$(TRACE=1 piece export.sh 'get secret export' "$export_json")"; check "bash -x: nor the export credential" unseen "$got"

STATE=absent; got="$(TRACE=1 piece app.sh)"; check "bash -x: nor the GitHub App key of the runners, and no argument has it" unseen "$got"
check "... and both Secrets have it" [ "$(grep -cF "$MARK64" "$CALLS")" = 2 ]
got="$(TRACE=1 HARBOR_SAYS='{"runner_groups": [{"id": 1, "name": "Default", "visibility": "all", "allows_public_repositories": false}]}\n200' piece group.sh)"
check "bash -x: nor the GitHub installation token, and no argument has it" unseen "$got"
check "... and curl gets it" grep -qF "Bearer $MARK" "$WORK/curl.cfg"

# The values that go to a Secret on stdin: neither in the trace nor in an argument, and the Secret has them.
# One with the characters that a shell, JSON or a curl file could change; minio.sh and scylla.sh make theirs
# without "/" and "+".
URL_MARK="https://hc.example.com/marker-Zq7?a=\$b&c=\"d\\e\" f+é"
MARK='marker-Zq7/+x'; got="$(TRACE=1 GENERATED="$MARK" piece nexus-admin.sh)"
check "bash -x: nor Nexus' first admin password, and no argument has it" unseen "$got"
check "... and the Secret has it" grep -qxF "password=$MARK" "$CALLS"
MARK=0123abcd4567ef890123abcd4567ef890123abcd4567ef890123abcd4567ef89; MARK64="$(printf '%s' "$MARK" | base64 | tr -d '\n')"   # 32 bytes in hex
got="$(TRACE=1 GENERATED="$MARK" piece gpu-token.sh)"
check "bash -x: nor the new token of the GPU daemon, and no argument has it" unseen "$got"
check "... and the machine and the Secret have it" \
  bash -c 'grep -qxF "on ssh'"'"'s stdin: $1" "$3" && grep -qF "value: $2}" "$3"' _ "$MARK" "$MARK64" "$CALLS"
STATE=present; got="$(TRACE=1 piece gpu-token.sh 'get secret gpu-token' "$MARK64")"
check "bash -x: nor the token that is kept, and no argument has it" unseen "$got"
check "... and the Secret keeps it" grep -qF "value: $MARK64}" "$CALLS"
# The scripts take only what that many random bytes in base64 look like: 36 for minio.sh, 24 for scylla.sh.
for v in "minio.sh|markerZq7/+xmarkerZq7/+xmarkerZq7/+xmarkerZq7/+x|MINIO_ROOT_PASSWORD=markerZq7xmarkerZq7xmarkerZq7xmarkerZq7x|MinIO's root password" \
         "scylla.sh|markerZq7/+xmarkerZq7/+xmarkerZq|password=markerZq7_-xmarkerZq7_-xmarkerZq|the new password of Scylla's superuser"; do
  IFS='|' read -r file made want what <<< "$v"
  STATE=absent MARK="${want#*=}"; MARK64="$(printf '%s' "$MARK" | base64 | tr -d '\n')"
  got="$(TRACE=1 GENERATED="$made" piece "$file")"
  check "bash -x: nor $what, and no argument has it" unseen "$got"
  check "... and the Secret has it" grep -qxF "$want" "$CALLS"
done
check "... and cqlsh gets it in the statement" grep -qxF "ALTER ROLE cassandra WITH PASSWORD = '$MARK';" "$CALLS"
MARK="$URL_MARK" MARK64="$(printf '%s' "$URL_MARK" | base64 | tr -d '\n')"
got="$(TRACE=1 DEADMAN="$URL_MARK" piece deadman-step.sh)"
check "bash -x: nor the URL of the dead-man's switch, and no argument has it" unseen "$got"
check "... nor a part of it" bash -c '[[ "$1" != *marker-Zq7* ]] && ! grep -q "^[a-zA-Z]* .*marker-Zq7" "$2"' _ "$got" "$CALLS"
check "... and the Secret has it" grep -qF "value: $MARK64}" "$CALLS"
MARK="glsa_marker0Zq7marker0Zq7marker0Zq7_0123abcd"; MARK64="$(printf '%s' "$MARK" | base64 | tr -d '\n')"
got="$(TRACE=1 GRAFANA_SAYS="{\"id\": 1, \"key\": \"$MARK\"}" piece mcp-token.sh)"
check "bash -x: nor mcp-grafana's new token, and no argument has it" unseen "$got"
check "... and the Secret has it" grep -qxF "  token: \"$MARK\"" "$CALLS"
check "... and no plain file is left" test ! -e "$WORK/envs/fake/secrets.plain/mcp-grafana-token.yaml"
MARK='marker-Zq7/+x' MARK64="$(printf '%s' 'marker-Zq7/+x' | base64)"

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
    ( unset http_proxy https_proxy HTTPS_PROXY ALL_PROXY; eval "$own_proxy"
      helm pull "$c" --version "$v" --repo "$r" -d "$CHARTS" >/dev/null 2>"$WORK/pull-$c.err" ) &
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
GRAFANA_ADMIN_PASSWORD=x admin_password_yaml=x
values_piece '^kube-state-metrics:$' '^EOF$' > "$WORK/exporters.yaml"
got="$(render prometheus "$PROMETHEUS_CHART_VERSION" -f "$WORK/exporters.yaml" | images)"
check "kube-state-metrics runs the pinned tag and digest" has_image "$got" \
  "registry.k8s.io/kube-state-metrics/kube-state-metrics:${KUBE_STATE_METRICS_IMAGE_TAG}@${KUBE_STATE_METRICS_IMAGE_DIGEST}"
check "node-exporter runs the pinned tag and digest" has_image "$got" \
  "quay.io/prometheus/node-exporter:${NODE_EXPORTER_IMAGE_TAG}@${NODE_EXPORTER_IMAGE_DIGEST}"

values_piece '^adminPassword: ' '^\${grafana_env_value_from}$' > "$WORK/grafana.yaml"
got="$(render grafana "$GRAFANA_CHART_VERSION" -f "$WORK/grafana.yaml" --set dashboards.default.x.gnetId=1 | images)"
check "Grafana runs the pinned tag and digest" has_image "$got" "docker.io/grafana/grafana:${GRAFANA_IMAGE_TAG}@sha256:${GRAFANA_IMAGE_SHA}"
check "its dashboard download runs the pinned curl" has_image "$got" "docker.io/curlimages/curl:${CURL_IMAGE_TAG}@sha256:${CURL_IMAGE_SHA}"

# The whole values file and the script's prune step, through the chart: the container runs after the
# download, on the same volume, and keeps exactly the files that the download writes.
grafana_env_value_from='envValueFrom: {}' grafana_extra_datasources='' GRAFANA_STORAGE_CLASS=x GRAFANA_STORAGE_SIZE=1Gi
NAMESPACE_OBSERVABILITY=observability
values_piece '^adminPassword: ' '^EOF$' > "$WORK/grafana-full.yaml"
out="$(prune_step "$WORK/grafana-full.yaml")"
render grafana "$GRAFANA_CHART_VERSION" -f "$WORK/grafana-full.yaml" > "$WORK/grafana-out.yaml"
gf() { yq -N -o=json 'select(.kind == "Deployment")' "$WORK/grafana-out.yaml" | jq -r ".spec.template.spec | $1"; }
check "Grafana: the prune container comes after the download, on the storage volume" \
  [ "$(gf '[.initContainers[].name] | join(" ") | sub(".*download-dashboards"; "download-dashboards")') $(gf '.initContainers[] | select(.name == "prune-dashboards") | .volumeMounts[0] | .name + ":" + .mountPath')" = \
    "download-dashboards prune-dashboards storage:/var/lib/grafana" ]
downloads="$(yq -N 'select(.kind == "ConfigMap") | .data["download_dashboards.sh"] | select(. != null)' "$WORK/grafana-out.yaml" | grep -oE '/var/lib/grafana/dashboards/[^" ]+\.json' | sed 's#.*/dashboards/##' | sort -u)"
keeps="$(gf '.initContainers[] | select(.name == "prune-dashboards") | .args[0]' | sed -n 's/^keep="\(.*\)"$/\1/p' | xargs -n1 | sort -u)"
check "Grafana: it keeps exactly the $(grep -c . <<< "$downloads") files that the download writes" bash -c '[[ -n "$1" && "$1" == "$2" ]]' _ "$downloads" "$keeps"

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

{ cat "$WORK/xtrace.sh"; fn "$PG" deploy_postgres_exporter; } > "$WORK/pgexp.sh"
# shellcheck disable=SC2034,SC2329
( log() { :; }; info() { :; }; warn() { :; }
  kubectl() { if [[ "$*" == "apply -f -" ]]; then cat > "$WORK/pgexp.yaml"; elif [[ "$*" == *" get "* ]]; then echo found; fi; }
  NAMESPACE_POSTGRES=postgres
  # shellcheck disable=SC1091
  source "$WORK/pgexp.sh"
  deploy_postgres_exporter )
pgexp() { yq -N "select(.kind == \"Deployment\") | .spec.template.spec.containers[0] | $1" "$WORK/pgexp.yaml"; }
# The flag of postgres_exporter >= 0.21; the exporter refuses to start with an unknown one.
check "PostgreSQL exporter: its only argument is --datasource.uri with host, database, sslmode" \
  [ "$(pgexp '.args | join(" ")')" = "--datasource.uri=postgres-cluster-rw.postgres.svc.cluster.local:5432/postgres?sslmode=disable" ]
check "PostgreSQL exporter: user and password come from the Secret" \
  [ "$(pgexp '[.env[] | .name + "=" + .valueFrom.secretKeyRef.name + "/" + .valueFrom.secretKeyRef.key] | join(" ")')" = \
    "DATA_SOURCE_USER=postgres-cluster-app/username DATA_SOURCE_PASS=postgres-cluster-app/password" ]

echo "== 6. sops/apply.sh: no private folder, no decrypted file"
APPLY_ROOT="$WORK/apply"; mkdir -p "$APPLY_ROOT/bin" "$APPLY_ROOT/envs/fake/secrets.sops" "$APPLY_ROOT/envs/fake/secrets.plain"
REAL_MKTEMP="$(command -v mktemp)"
cat > "$APPLY_ROOT/bin/mktemp" <<'EOF'
#!/bin/bash
[[ "$1" == -d ]] || exec "$REAL_MKTEMP" "$@"   # decrypt.sh makes its files with it, in the folder it got
echo x >> "$APPLY_ROOT/mktemp.calls"
if (( $(wc -l < "$APPLY_ROOT/mktemp.calls") >= ${MKTEMP_BAD_CALL:-99} )); then
  case "$MKTEMP_HOW" in
    empty) exit 0 ;;
    no-folder) "$REAL_MKTEMP" -t not-a-folder-XXXXXX; exit ;;
    gone) d="$("$REAL_MKTEMP" "$@")"; rmdir "$d"; echo "$d"; exit ;;
  esac
  echo "mktemp: mkdtemp failed: No space left on device" >&2; exit 1
fi
d="$("$REAL_MKTEMP" "$@")" || exit 1
/bin/chmod "${MKTEMP_MODE:-700}" "$d"
echo "$d" | tee -a "$APPLY_ROOT/folders"
EOF
cat > "$APPLY_ROOT/bin/chmod" <<'EOF'
#!/bin/bash
[[ "${CHMOD_FAILS:-}" != 1 ]] || { echo "chmod: Operation not permitted" >&2; exit 1; }
exec /bin/chmod "$@"
EOF
cat > "$APPLY_ROOT/bin/sops" <<'EOF'
#!/bin/bash
# The "encrypted" files of this test are plain text: print the last argument's file, or write it to --output.
out="" file=""
while (( $# )); do case "$1" in --output|-o) out="$2"; shift ;; *) file="$1" ;; esac; shift; done
if [[ -n "$out" ]]; then cat "$file" > "$out"; else cat "$file"; fi
EOF
cat > "$APPLY_ROOT/bin/kubectl" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$APPLY_ROOT/kubectl.calls"
if [[ -n "${APPLY_SAYS:-}" && "$1" == apply ]]; then printf "${APPLY_SAYS//FOLDER/${@: -1}}\n" >&2; exit "${APPLY_EXIT:-1}"; fi
[[ "$1" == apply ]] && { cat "${@: -1}"/* >> "$APPLY_ROOT/applied"; while read -r d; do ls -ld "$d"; done < "$APPLY_ROOT/folders" > "$APPLY_ROOT/modes"; }
exit 0
EOF
chmod +x "$APPLY_ROOT/bin/"*
printf 'apiVersion: v1\nkind: Secret\nmetadata: {name: one}\nstringData: {key: committed}\n' > "$APPLY_ROOT/envs/fake/secrets.sops/one.yaml"
printf 'apiVersion: v1\nkind: Secret\nmetadata: {name: one}\nstringData: {key: working-copy}\n' > "$APPLY_ROOT/envs/fake/secrets.plain/one.yaml"
sops_apply() { # <arguments of apply.sh>: output in $APPLY_ROOT/out, exit code in APPLY_RC
  rm -f "$APPLY_ROOT/mktemp.calls" "$APPLY_ROOT/folders" "$APPLY_ROOT/kubectl.calls" "$APPLY_ROOT/applied"
  touch "$APPLY_ROOT/folders" "$APPLY_ROOT/kubectl.calls" "$APPLY_ROOT/applied"
  APPLY_RC=0
  ( cd "$APPLY_ROOT" && APPLY_ROOT="$APPLY_ROOT" REAL_MKTEMP="$REAL_MKTEMP" PATH="$APPLY_ROOT/bin:$PATH" \
      HOME="$APPLY_ROOT" SOPS_AGE_KEY=not-a-key INFRA_ENVS_ROOT="$APPLY_ROOT/envs" \
      bash "$REPO/tools/sops/apply.sh" "$@" ) > "$APPLY_ROOT/out" 2>&1 < /dev/null || APPLY_RC=$?
}
nothing_applied() {
  [[ "$APPLY_RC" != 0 ]] && ! grep -q '^apply' "$APPLY_ROOT/kubectl.calls" \
    && grep -qF "could not make a private folder" "$APPLY_ROOT/out" \
    && grep -q working-copy "$APPLY_ROOT/envs/fake/secrets.plain/one.yaml"
}
none_left() {
  local d
  while IFS= read -r d; do [[ ! -e "$d" ]] || return 1; done < "$APPLY_ROOT/folders"
}
for MKTEMP_HOW in fails empty no-folder gone; do
  export MKTEMP_HOW
  MKTEMP_BAD_CALL=1 sops_apply fake
  check "mktemp $MKTEMP_HOW -> nothing decrypted into secrets.plain, nothing applied" nothing_applied
  MKTEMP_BAD_CALL=2 sops_apply fake
  check "the second mktemp $MKTEMP_HOW -> nothing applied" nothing_applied
  check "the second mktemp $MKTEMP_HOW -> no decrypted file is left" none_left
done
CHMOD_FAILS=1 sops_apply fake
check "the folder cannot be made private -> nothing applied" nothing_applied
check "the folder cannot be made private -> no decrypted file is left" bash -c '! grep -rqs "committed\|working-copy" $(cat "$1")' _ "$APPLY_ROOT/folders"
MKTEMP_MODE=755 sops_apply fake
check "mktemp makes a folder that others can read -> it is closed before anything is in it" \
  bash -c '[[ "$1" == 0 && "$(grep -c "^drwx------" "$2")" == 2 ]]' _ "$APPLY_RC" "$APPLY_ROOT/modes"
sops_apply fake
check "a good run applies the committed value" \
  bash -c '[[ "$1" == 0 ]] && grep -q committed "$2" && ! grep -q working-copy "$2"' _ "$APPLY_RC" "$APPLY_ROOT/applied"
check "a good run used two private folders, and leaves neither" \
  bash -c '[[ "$(wc -l < "$1" | tr -d " ")" == 2 ]]' _ "$APPLY_ROOT/folders"
check "a good run leaves no decrypted file" none_left

# What kubectl says about a refused Secret can hold the Secret.
says() { # <what> <text of the report>: kubectl refuses with $APPLY_SAYS -> exit 1, the report, no value
  sops_apply fake
  check "kubectl apply fails, $1: exit 1, says $2" bash -c '[[ "$1" == 1 ]] && grep -qF -e "$3" "$2" && ! grep -q "^Secrets applied" "$2"' _ "$APPLY_RC" "$APPLY_ROOT/out" "$2"
  check "kubectl apply fails, $1: no value in the output" \
    bash -c '! grep -qE "committed|Y29tbWl0dGVk" "$1"' _ "$APPLY_ROOT/out"
  check "kubectl apply fails, $1: no decrypted file is left" none_left
}
export APPLY_SAYS
APPLY_SAYS='Error from server (Forbidden): error when applying patch:\n{"stringData":{"key":"committed"}}\nto:\nResource: "/v1, Resource=secrets", GroupVersionKind: "/v1, Kind=Secret"\nName: "one", Namespace: "default"\nfor: "FOLDER/one.yaml": error when patching "FOLDER/one.yaml": quota'
says "a refused patch" "Object(s):  default/one"
says "a refused patch, the file" "File(s):    one.yaml"
says "a refused patch, the kind" "not allowed (Forbidden)"
APPLY_SAYS='The Secret "one" is invalid: data[key]: Invalid value: "committed": no'
says "an invalid field" "Object(s):  Secret one"
APPLY_SAYS='Error from server (BadRequest): error when creating "FOLDER/one.yaml": Secret in version "v1" cannot be handled as a Secret: illegal base64 data at input byte 4, error found in #10 byte of ...|"committed"|...'
says "no base64" "a value under 'data' is not base64"
APPLY_SAYS='error: something new about committed'
says "a message that is not known" "Kind:       not recognised"
APPLY_SAYS='Warning: something about committed' APPLY_EXIT=0 sops_apply fake
check "kubectl apply succeeds with a message: exit 0, says that there was one, without its text" \
  bash -c '[[ "$1" == 0 ]] && grep -q "message that is not shown" "$2" && ! grep -q committed "$2"' _ "$APPLY_RC" "$APPLY_ROOT/out"
unset APPLY_SAYS

echo
if (( failures > 0 )); then echo "$failures check(s) failed"; exit 1; fi
echo "all checks passed"
