#!/usr/bin/env bash
set -uo pipefail
# NOTE: deliberately no `set -e` — doctor is a read-only diagnosis that must run
# every check to completion even when individual checks fail, and report rather
# than abort.

# ============================================================================
# doctor — read-only health & drift diagnosis for a Sovereign Stack environment
# ============================================================================
# Runs entirely against your own cluster with your own kubeconfig. It NEVER
# mutates anything (only `kubectl get`, `helm list/get`, `openssl x509`,
# anonymous HTTPS GETs, and over SSH on each node: is a reboot pending, and
# `ufw show added`), needs NO hosted control plane, and every check is
# independently guarded so a missing capability degrades to SKIP rather than an
# error.
#
# It reports drift and risk — cluster health, certificate expiry, config drift,
# backups & restore-test evidence, releases-behind, image scanning, hardening
# defaults (ArgoCD/Harbor version pins, ArgoCD admin account, private Harbor
# projects, pgweb NetworkPolicy), tailnet tags of the env's nodes, nodes waiting
# for a reboot and firewall rules nobody asked for — and prints a
# remedy path. The remedies you can act on yourself are free; the managed,
# orchestrated form of the same remedies is the commercial control plane (see
# pragmasoft.nl).
#
# Usage:
#   tools/doctor.sh <env-name> [--json] [--strict]
#
#   --json     emit findings as a JSON array (for an agent to consume)
#   --strict   exit non-zero if any check is WARN or CRIT (for CI gating; INFO,
#              e.g. an entity scope that is down between runs, does not count)
#
# The node checks use the SSH access you already have: user admin, then root, to
# the Tailscale IP of the node's env.properties, else its EXTERNAL_IP, with a host
# key you have accepted before. NODE_SSH_USER overrides the user, NODE_SSH_HOST the
# server's address. A node that does not answer is reported as "not checked".
#
# Exit code: 0 normally (diagnosis is informational); with --strict, 1 if any
# WARN/CRIT finding.
# ============================================================================

REPO_ROOT="$(cd "$(dirname "$0")"/.. && pwd)"
# shellcheck disable=SC1091
source "$REPO_ROOT/tools/provision-common.sh"

JSON=false
STRICT=false
ENV_ARG=""
for arg in "$@"; do
  case "$arg" in
    --json) JSON=true ;;
    --strict) STRICT=true ;;
    -h|--help)
      sed -n '/^# doctor —/,/^# ===.*===$/p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    -*) provision::error "unknown flag: $arg"; exit 2 ;;
    *) ENV_ARG="$arg" ;;
  esac
done

if [[ -z "$ENV_ARG" ]]; then
  cat >&2 <<EOF
Usage: $0 <env-name> [--json] [--strict]

Read-only health & drift diagnosis. Available environments:
EOF
  find "$(provision::envs_root)" -maxdepth 2 -type f -name env.properties -print 2>/dev/null | \
    sed "s#$(provision::envs_root)/##; s#/env.properties##" | sort || true
  exit 2
fi

if ! provision::load_env "$ENV_ARG"; then
  provision::error "Environment '$ENV_ARG' not found (envs/$ENV_ARG/env.properties missing)."
  exit 2
fi

command -v kubectl >/dev/null 2>&1 || { provision::error "kubectl not found"; exit 2; }
# Read-only diagnosis: a context mismatch means we'd diagnose the wrong cluster,
# so validate, but this never mutates regardless.
provision::validate_kubectl_context || exit 2

# All cluster reads go through this: read-verb only, bounded so a slow or
# unreachable cluster can never hang the diagnosis.
KC_TIMEOUT="${DOCTOR_KUBECTL_TIMEOUT:-15s}"
kc() { kubectl --request-timeout="$KC_TIMEOUT" "$@" 2>/dev/null; }
have_crd() { kc get crd "$1" >/dev/null 2>&1; }

# Is the cluster API actually reachable? Set once, up front, so downstream
# checks never mistake an unreachable API for an absent capability (a timed-out
# read looks empty otherwise). Uses a cheap authenticated liveness read.
API_OK=true
probe_api() { kubectl --request-timeout="$KC_TIMEOUT" get --raw='/livez' >/dev/null 2>&1 \
  || kubectl --request-timeout="$KC_TIMEOUT" get --raw='/healthz' >/dev/null 2>&1; }
if ! probe_api; then
  API_OK=false
  provision::warn "cluster API unreachable ($(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null)) — over Tailscale, check that your own client is connected (tailscale status). Cluster checks report UNKN."
fi
# Guard for cluster-dependent checks: emit a truthful UNKN and skip when the API
# is unreachable, rather than reporting the capability as absent.
require_api() {
  if [[ "$API_OK" != true ]]; then
    record "$1" "UNKN" "not checked — cluster API unreachable" \
      "restore API access (kubeconfig / cluster up) then re-run doctor"
    return 1
  fi
  return 0
}

# --- Findings accumulation -------------------------------------------------
# Parallel arrays: name / status / detail / remedy.
F_NAME=(); F_STATUS=(); F_DETAIL=(); F_REMEDY=()
WARN_COUNT=0
CRIT_COUNT=0

record() {
  # record <name> <status: OK|INFO|WARN|CRIT|SKIP|UNKN> <detail> <remedy> (INFO: a fact, not a fault)
  F_NAME+=("$1"); F_STATUS+=("$2"); F_DETAIL+=("$3"); F_REMEDY+=("${4:-}")
  case "$2" in
    WARN) WARN_COUNT=$((WARN_COUNT + 1)) ;;
    CRIT) CRIT_COUNT=$((CRIT_COUNT + 1)) ;;
  esac
}

# --- Check: cluster & node health -----------------------------------------
check_cluster() {
  local nodes ready total notready parked note=""
  if [[ "$API_OK" != true ]]; then
    record "cluster" "CRIT" "cluster API unreachable (kubeconfig or cluster down)" \
      "check kubeconfig / that the workload cluster is up (tools/provision-hetzner-cloud.sh)"
    return
  fi
  # The extra column is the on-demand label: a node powered on only when needed is
  # parked, not failed, while it is not Ready (docs/ALERTING.md, "On-demand nodes").
  nodes="$(kc get nodes --no-headers -L infra-skills/on-demand)"
  if [[ -z "$nodes" ]]; then
    record "cluster" "CRIT" "API reachable but no nodes returned" \
      "check node registration / RBAC for node list"
    return
  fi
  total="$(echo "$nodes" | wc -l | tr -d ' ')"
  ready="$(echo "$nodes" | awk '$2=="Ready"' | wc -l | tr -d ' ')"
  parked="$(echo "$nodes" | awk '$2 ~ /^NotReady/ && $6=="true"' | wc -l | tr -d ' ')"
  notready=$((total - ready - parked))
  [[ "$parked" -gt 0 ]] && note=" ($parked on-demand parked)"
  if [[ "$notready" -gt 0 ]]; then
    record "cluster" "CRIT" "$ready/$total nodes Ready ($notready not Ready)${note}" \
      "kubectl describe node <name>; check kubelet / network mesh"
  else
    record "cluster" "OK" "$ready/$total nodes Ready${note}" ""
  fi
}

# --- Check: pods not Running/Completed -------------------------------------
check_pods() {
  require_api "workloads" || return
  local pods bad
  pods="$(kc get pods -A --no-headers)"
  if [[ -z "$pods" ]]; then
    record "workloads" "SKIP" "no pods visible" ""
    return
  fi
  bad="$(echo "$pods" | awk '$4!="Running" && $4!="Completed"' | wc -l | tr -d ' ')"
  if [[ "$bad" -gt 0 ]]; then
    record "workloads" "WARN" "$bad pod(s) not Running/Completed" \
      "kubectl get pods -A | grep -vE 'Running|Completed'"
  else
    record "workloads" "OK" "all pods Running/Completed" ""
  fi
}

# --- Check: TLS / certificate expiry ---------------------------------------
# Prefer cert-manager Certificate objects; fall back to scanning kubernetes.io/tls
# Secrets and reading notAfter via openssl. WARN < 21d, CRIT expired or < 7d.
check_certs() {
  require_api "certificates" || return
  local now soonest_days="" soonest_name="" expired=0 warned=0 checked=0
  now="$(date +%s)"
  local secrets
  secrets="$(kc get secrets -A --field-selector type=kubernetes.io/tls \
    -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{"\n"}{end}')"
  if [[ -z "$secrets" ]]; then
    record "certificates" "SKIP" "no TLS secrets found" ""
    return
  fi
  command -v openssl >/dev/null 2>&1 || { record "certificates" "SKIP" "openssl not available" ""; return; }
  local line ns name crt end_epoch days
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    ns="${line%%/*}"; name="${line##*/}"
    crt="$(kc get secret "$name" -n "$ns" -o jsonpath='{.data.tls\.crt}' | base64 -d 2>/dev/null)"
    [[ -z "$crt" ]] && continue
    end_epoch="$(echo "$crt" | openssl x509 -noout -enddate 2>/dev/null | sed 's/notAfter=//')"
    [[ -z "$end_epoch" ]] && continue
    end_epoch="$(date -j -f '%b %d %T %Y %Z' "$end_epoch" +%s 2>/dev/null || date -d "$end_epoch" +%s 2>/dev/null)"
    [[ -z "$end_epoch" ]] && continue
    checked=$((checked + 1))
    days=$(((end_epoch - now) / 86400))
    if [[ "$days" -lt 0 ]]; then expired=$((expired + 1)); fi
    if [[ "$days" -lt 21 ]]; then warned=$((warned + 1)); fi
    if [[ -z "$soonest_days" || "$days" -lt "$soonest_days" ]]; then soonest_days="$days"; soonest_name="$ns/$name"; fi
  done <<< "$secrets"
  if [[ "$checked" -eq 0 ]]; then
    record "certificates" "SKIP" "no readable certs" ""
  elif [[ "$expired" -gt 0 ]]; then
    record "certificates" "CRIT" "$expired cert(s) expired; soonest $soonest_name in ${soonest_days}d ($checked checked)" \
      "renew via cert-manager / the ingress issuer"
  elif [[ "$soonest_days" -lt 21 ]]; then
    record "certificates" "WARN" "soonest expiry $soonest_name in ${soonest_days}d ($checked checked)" \
      "confirm cert-manager auto-renewal is healthy"
  else
    record "certificates" "OK" "$checked cert(s), soonest in ${soonest_days}d" ""
  fi
}

# --- Check: config drift (GitOps) ------------------------------------------
check_drift() {
  require_api "config-drift" || return
  if ! have_crd applications.argoproj.io; then
    record "config-drift" "SKIP" "no ArgoCD (GitOps not in use here)" \
      "the paid control plane reconciles desired vs live continuously"
    return
  fi
  local apps out_of_sync degraded total
  apps="$(kc get applications.argoproj.io -A -o jsonpath='{range .items[*]}{.status.sync.status}/{.status.health.status}{"\n"}{end}')"
  if [[ -z "$apps" ]]; then
    record "config-drift" "SKIP" "ArgoCD present, no Applications" ""
    return
  fi
  total="$(echo "$apps" | grep -c . )"
  out_of_sync="$(echo "$apps" | grep -c '^OutOfSync' )"
  degraded="$(echo "$apps" | grep -c '/Degraded$' )"
  if [[ "$out_of_sync" -gt 0 || "$degraded" -gt 0 ]]; then
    record "config-drift" "WARN" "$out_of_sync/$total OutOfSync, $degraded Degraded" \
      "reconcile desired state (git) with live; argocd app sync"
  else
    record "config-drift" "OK" "$total apps Synced/Healthy" ""
  fi
}

# --- Check: backups & restore-test evidence --------------------------------
# Two backup mechanisms count: CNPG ScheduledBackup objects, and CronJobs whose
# name contains "backup" (the pg_dump / volume-snapshot charts many envs ship).
# Counting only ScheduledBackups reported CRIT on an env whose Postgres was dumped
# hourly by a CronJob. A backup that has never been restore-tested is not a
# backup: a restore drill writes a marker ConfigMap (doctor-restore-test,
# data.lastTested) and its age is reported.
check_backups() {
  require_api "backups" || return
  local scheduled cron_total cron_stale stale_names="" now marker tested_epoch age_days
  now="$(date +%s)"
  scheduled=0
  have_crd scheduledbackups.postgresql.cnpg.io && \
    scheduled="$(kc get scheduledbackups.postgresql.cnpg.io -A --no-headers | wc -l | tr -d ' ')"
  # Active (not suspended) backup CronJobs, and how many have not succeeded in 48h.
  local cron_json
  cron_json="$(kc get cronjobs -A -o json | jq -c '[.items[] | select((.metadata.name | test("backup")) and (.spec.suspend != true))
      | {n: (.metadata.namespace + "/" + .metadata.name), last: (.status.lastSuccessfulTime // "")}]' 2>/dev/null)"
  cron_total="$(jq -r 'length' <<<"${cron_json:-[]}")"
  cron_stale=0
  if [[ "${cron_total:-0}" -gt 0 ]]; then
    while IFS=$'\t' read -r n last; do
      local last_epoch=0
      if [[ -n "$last" ]]; then
        last_epoch="$(date -j -u -f '%Y-%m-%dT%H:%M:%SZ' "$last" +%s 2>/dev/null || date -u -d "$last" +%s 2>/dev/null || echo 0)"
      fi
      if (( now - last_epoch > 172800 )); then cron_stale=$((cron_stale + 1)); stale_names="${stale_names} ${n}"; fi
    done < <(jq -r '.[] | [.n, .last] | @tsv' <<<"$cron_json")
  fi

  if [[ "${scheduled:-0}" -eq 0 && "${cron_total:-0}" -eq 0 ]]; then
    if have_crd clusters.postgresql.cnpg.io; then
      record "backups" "CRIT" "CNPG present but NO scheduled backups (no ScheduledBackup, no backup CronJob)" \
        "add a ScheduledBackup or a pg_dump CronJob for every database"
    else
      record "backups" "SKIP" "no CNPG Postgres and no backup CronJobs detected" ""
    fi
    return
  fi
  local summary="${scheduled} ScheduledBackup(s), ${cron_total} backup CronJob(s)"
  if [[ "$cron_stale" -gt 0 ]]; then
    record "backups" "WARN" "${summary}; ${cron_stale} CronJob(s) with no success in 48h:${stale_names}" \
      "kubectl -n <ns> get jobs -l ... ; check the last job's logs"
    return
  fi
  # Restore-test marker (written by a restore drill; absence = never tested).
  marker="$(kc get configmap doctor-restore-test -A -o jsonpath='{.items[0].data.lastTested}')"
  if [[ -z "$marker" ]]; then
    record "backups" "WARN" "${summary}, all fresh, but NEVER restore-tested" \
      "run a restore drill and record it (a backup you can't restore isn't a backup)"
    return
  fi
  tested_epoch="$(date -j -f '%Y-%m-%d' "$marker" +%s 2>/dev/null || date -d "$marker" +%s 2>/dev/null)"
  age_days=$(((now - ${tested_epoch:-now}) / 86400))
  if [[ "$age_days" -gt 90 ]]; then
    record "backups" "WARN" "${summary}; last restore-test ${age_days}d ago (stale)" \
      "re-run a restore drill (recommended quarterly)"
  else
    record "backups" "OK" "${summary}; restore-tested ${age_days}d ago" ""
  fi
}

# --- Check: releases behind ------------------------------------------------
# Compares live helm chart versions against an optional upstream manifest
# (envs/shared/versions.yaml: chart -> latest version). Honest about absence.
check_releases() {
  require_api "releases" || return
  command -v helm >/dev/null 2>&1 || { record "releases" "SKIP" "helm not available" ""; return; }
  local releases count
  releases="$(helm --kube-context "$(kubectl config current-context)" list -A -o json 2>/dev/null)"
  count="$(echo "$releases" | jq -r 'length' 2>/dev/null || echo 0)"
  local manifest="$(provision::envs_root)/shared/versions.yaml"
  if [[ ! -f "$manifest" ]]; then
    record "releases" "SKIP" "$count helm release(s); no upstream versions manifest to compare" \
      "the paid layer ships tested release bundles + upgrade orchestration"
    return
  fi
  local behind
  behind="$(echo "$releases" | jq --rawfile m "$manifest" '
    ($m | split("\n") | map(capture("^\\s*(?<k>[\\w.-]+)\\s*:\\s*(?<v>[\\w.+-]+)")? // empty)
         | map({key: .k, value: .v}) | from_entries) as $latest
    | [.[] | (.chart // "") as $c | ($c | sub("-[^-]*$"; "")) as $n
       | select($latest[$n] != null and ($c | endswith($latest[$n]) | not))] | length' 2>/dev/null || echo "?")"
  if [[ "$behind" == "0" ]]; then
    record "releases" "OK" "$count release(s), all at latest known version" ""
  elif [[ "$behind" == "?" ]]; then
    record "releases" "SKIP" "$count release(s); version comparison unavailable" ""
  else
    record "releases" "WARN" "$behind release(s) behind the versions manifest" \
      "review and apply updates; the paid layer orchestrates tested upgrades"
  fi
}

# --- Check: image scanning / CVEs ------------------------------------------
# We do not fabricate a CVE count. We report whether scan evidence exists.
check_scanning() {
  require_api "image-scan" || return
  if have_crd vulnerabilityreports.aquasecurity.github.io; then
    local crit
    crit="$(kc get vulnerabilityreports.aquasecurity.github.io -A \
      -o jsonpath='{range .items[*]}{.report.summary.criticalCount}{"\n"}{end}' | awk '{s+=$1} END{print s+0}')"
    if [[ "${crit:-0}" -gt 0 ]]; then
      record "image-scan" "WARN" "trivy: $crit CRITICAL vulnerabilit(ies) across images" \
        "patch/upgrade affected images"
    else
      record "image-scan" "OK" "trivy operator present, 0 critical" ""
    fi
  else
    record "image-scan" "WARN" "no image scanner detected (CVE exposure unknown)" \
      "install trivy-operator, or subscribe for managed scanning + patch bundles"
  fi
}

# --- Check: floating image tags --------------------------------------------
# A third-party image on :latest / no tag / pull-Always can change, or vanish
# from its registry, between two pod restarts (boxburn's minio/minio:latest was
# a 404 on 2026-10-21). WARN on any such image; images that carry a @sha256
# digest are immutable and never flagged. Our own Harbor images (CI-generated
# tags, pull-Always by design) are only flagged when they use :latest/no tag.
check_floating_images() {
  require_api "image-pins" || return
  local pods bad n
  pods="$(kc get pods -A -o json)"
  bad="$(echo "$pods" | jq -r '
    .items[] | .metadata as $m
    | ((.spec.initContainers // []) + .spec.containers)[]
    | select(.image | contains("@sha256:") | not)
    | (.image | split("/") | last) as $leaf
    | (.image | test("^harbor\\.[^/]+/")) as $own
    | select( ($leaf | (contains(":") | not) or endswith(":latest"))
              or (($own | not) and .imagePullPolicy == "Always") )
    | "\($m.namespace)/\($m.name) \(.image)"' 2>/dev/null | sort -u)"
  if [[ -z "$bad" ]]; then
    record "image-pins" "OK" "no floating tags (:latest / untagged / third-party pull-Always) without a digest" ""
    return
  fi
  n="$(echo "$bad" | wc -l | tr -d ' ')"
  record "image-pins" "WARN" "$n pod image(s) on a floating tag: $(echo "$bad" | head -3 | tr '\n' ';')" \
    "pin to <version>@sha256:<digest> with imagePullPolicy IfNotPresent (full list: kubectl get pods -A -o json | jq -r '.items[].spec.containers[].image' | grep -E ':latest$')"
}

# --- Check: alert delivery -------------------------------------------------
# observability.sh installs labelled placeholder Secrets when an environment has no SMTP
# relay / Telegram bot yet, so Alertmanager starts. That environment evaluates every rule
# and delivers nothing — which looks exactly like "no alerts firing".
check_alerting() {
  require_api "alerting" || return
  local placeholders
  placeholders="$(kc get secrets -A -l infra-skills/placeholder=true -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{" "}{end}')"
  if [[ -n "${placeholders// /}" ]]; then
    record "alerting" "WARN" "Alertmanager delivery unconfigured (placeholder secrets:${placeholders% })" \
      "apply the real resend-api-key / alertmanager-telegram Secrets (templates in the new-env skill), re-run tools/k3s/observability.sh"
  elif kc get secret -n observability resend-api-key >/dev/null 2>&1; then
    record "alerting" "OK" "Alertmanager delivery secrets present" ""
  else
    record "alerting" "SKIP" "no Alertmanager delivery secrets found" ""
  fi
}

# --- Check: Tailscale API key expiry ---------------------------------------
# Only needed to (re)provision or join nodes, but an expired key turns the next rebuild
# into a mystery. Tailscale caps API keys at 90 days. READ-ONLY GET of the key's own record.
# shellcheck disable=SC2329  # invoked through provision::without_xtrace
check_tailscale_key() {
  local f key id exp exp_epoch now days
  f="$(provision::envs_root)/shared/secrets.plain/tailscale-api-key.txt"
  [[ -f "$f" ]] || { record "tailscale-key" "SKIP" "no plaintext tailscale-api-key.txt (decrypt to check expiry)" ""; return; }
  key="$(head -1 "$f" | tr -d '[:space:]')"
  id="$(cut -d- -f3 <<<"$key")"
  exp="$(curl -sS -m 10 -K <(printf 'user = "%s:"\n' "$key") "https://api.tailscale.com/api/v2/tailnet/-/keys/${id}" 2>/dev/null | jq -r '.expires // empty' 2>/dev/null)"
  [[ -n "$exp" ]] || { record "tailscale-key" "UNKN" "could not read the key's expiry from the Tailscale API" "check the key is valid: tools/validate-keys.sh ${ENV_NAME}"; return; }
  exp_epoch="$(date -j -u -f '%Y-%m-%dT%H:%M:%SZ' "${exp%%.*}Z" +%s 2>/dev/null || date -u -d "$exp" +%s 2>/dev/null || echo 0)"
  now="$(date +%s)"; days=$(( (exp_epoch - now) / 86400 ))
  if (( days < 14 )); then
    record "tailscale-key" "WARN" "Tailscale API key expires in ${days} day(s) (${exp%%T*})" \
      "mint a new API key in the Tailscale admin console, update envs/shared/secrets.plain/tailscale-api-key.txt, re-encrypt"
  else
    record "tailscale-key" "OK" "Tailscale API key valid for ${days} more day(s)" ""
  fi
}

# --- Check: tailnet tags of this env's nodes --------------------------------
# The tailnet is segmented by tags: TAILSCALE_TAG in env.properties (servers, e.g. tag:env-prod;
# a worker directory's own file, e.g. tag:gpu-worker), tag:tenant-<TENANT> for a tenant worker.
# A device without its tag is user-owned: autogroup:member reach and key expiry, which is what a
# `tailscale up` without --advertise-tags or a user auth key gives a re-provisioned node. Checks
# the server (envs/<env>/env.properties) and every worker directory (envs/<env>/*/env.properties).
# A device is found by its Tailscale IPv4 (TAILSCALE_IP, or VLAN_IP when it is a 100.64.0.0/10
# address), else by hostname (HOSTNAME, its first label, or the worker directory's name).
# READ-ONLY GET of the device list.
TS_CGNAT_RE='^100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.'
# shellcheck disable=SC2329  # called by check_tailscale_tags
ts_node_address() { # <env.properties> -> "<tailscale ipv4 or empty> <HOSTNAME>", read in a subshell
  # shellcheck disable=SC1090
  (
    unset HOSTNAME TAILSCALE_IP VLAN_IP
    source "$1" >/dev/null 2>&1
    local ip="${TAILSCALE_IP:-}" v="${VLAN_IP:-}"
    v="${v%%/*}"
    if [[ -z "$ip" && "$v" =~ $TS_CGNAT_RE ]]; then ip="$v"; fi
    printf '%s %s\n' "$ip" "${HOSTNAME:-}"
  )
}
# shellcheck disable=SC2329  # invoked through provision::without_xtrace
check_tailscale_tags() {
  local f key devices root props label node ip host short expected dev name tags
  local problems=() fine=()
  command -v jq >/dev/null 2>&1 || { record "tailnet-tags" "SKIP" "jq not available" ""; return; }
  f="$(provision::envs_root)/shared/secrets.plain/tailscale-api-key.txt"
  [[ -f "$f" ]] || { record "tailnet-tags" "SKIP" "no plaintext tailscale-api-key.txt (decrypt to check device tags)" ""; return; }
  key="$(head -1 "$f" | tr -d '[:space:]')"
  devices="$(curl -sS -m 10 -K <(printf 'user = "%s:"\n' "$key") "https://api.tailscale.com/api/v2/tailnet/-/devices" 2>/dev/null)"
  if ! jq -e '.devices | type == "array"' >/dev/null 2>&1 <<<"$devices"; then
    record "tailnet-tags" "UNKN" "could not read the device list from the Tailscale API" "check the key is valid: tools/validate-keys.sh ${ENV_NAME}"
    return
  fi
  root="$(provision::envs_root)/${ENV_NAME}"
  for props in "$root/env.properties" "$root"/*/env.properties; do
    [[ -f "$props" ]] || continue
    if [[ "$props" == "$root/env.properties" ]]; then label="server"; else label="$(basename "$(dirname "$props")")"; fi
    node="$(ts_node_address "$props")"
    ip="${node%% *}"; host="${node#* }"; short="${host%%.*}"
    expected="$(provision::tailscale_expected_tag "$props")"
    dev="$(jq -c --arg ip "$ip" --arg h "$host" --arg s "$short" --arg d "$label" '
      [.devices[]] as $all
      | ([$all[] | select($ip != "" and ((.addresses // []) | index($ip)))]
         + [$all[] | select((.hostname // "") as $n | $n != "" and ($n == $h or $n == $s or $n == $d))])
      | first // empty' <<<"$devices" 2>/dev/null)"
    if [[ -z "$dev" ]]; then
      if [[ "$label" == "server" ]]; then
        problems+=("server: no device found on the tailnet (${ip:-no Tailscale IP in env.properties}, hostname ${host:-?})")
      else
        fine+=("${label}: not on the tailnet")
      fi
      continue
    fi
    name="$(jq -r '.hostname // .name // "?"' <<<"$dev")"
    tags="$(jq -r '(.tags // []) | join(",")' <<<"$dev")"
    if [[ -z "$expected" && -z "$tags" ]]; then
      problems+=("${label} (${name}): untagged, user-owned; TAILSCALE_TAG is not set")
    elif [[ -z "$expected" ]]; then
      problems+=("${label} (${name}): carries ${tags} but TAILSCALE_TAG is not set (a re-provision brings it back untagged)")
    elif [[ -z "$tags" ]]; then
      problems+=("${label} (${name}): untagged, user-owned; expected ${expected}")
    elif [[ "$tags" != "$expected" ]]; then
      problems+=("${label} (${name}): carries ${tags}; expected ${expected}")
    else
      fine+=("${label}: ${tags}")
    fi
  done
  if [[ ${#problems[@]} -gt 0 ]]; then
    local joined
    joined="$(printf "%s; " "${problems[@]}")"
    record "tailnet-tags" "WARN" "${joined%; }" \
      "set TAILSCALE_TAG=tag:<name> in the node's env.properties; retag a running device in the Tailscale admin console (Edit ACL tags) or with POST /api/v2/device/<id>/tags; provisioners mint a tagged key and pass --advertise-tags"
  elif [[ ${#fine[@]} -gt 0 ]]; then
    local joined
    joined="$(printf "%s; " "${fine[@]}")"
    record "tailnet-tags" "OK" "${joined%; }" ""
  else
    record "tailnet-tags" "SKIP" "no env.properties found under ${root}" ""
  fi
}

# --- Check: hardening defaults ---------------------------------------------
# What the provisioning scripts set up and a hand edit or an old install can lose: the ArgoCD
# and Harbor version pins (read from the scripts), the ArgoCD admin account and pgweb's
# NetworkPolicy. Harbor's private projects have their own check (check_harbor_privacy).
# Each item is only checked when its component is installed.
check_hardening() {
  require_api "hardening" || return
  local issues=() checked=0 img v pin_v
  pin() { sed -nE "s/^$1=\"\\\$\{$1:?-([^}]*)\}\"$/\1/p" "$REPO_ROOT/tools/k3s/$2" | head -1; }

  img="$(kc get deploy argocd-server -n argocd -o jsonpath='{.spec.template.spec.containers[0].image}')"
  if [[ -n "$img" ]]; then
    checked=$((checked + 1))
    img="${img%%@*}" # argocd.sh pins tag@digest; the tag is compared
    pin_v="$(pin ARGOCD_IMAGE_TAG argocd.sh)"
    [[ -n "$pin_v" && "${img##*:}" != "$pin_v" ]] && issues+=("argocd ${img##*:} (pin ${pin_v})")
    v="$(kc get cm argocd-cm -n argocd -o jsonpath='{.data.admin\.enabled}')"
    [[ "$v" != "false" ]] && issues+=("argocd admin account enabled")
  fi

  img="$(kc get deploy harbor-core -n harbor -o jsonpath='{.spec.template.spec.containers[0].image}')"
  if [[ -n "$img" ]]; then
    checked=$((checked + 1))
    pin_v="$(pin HARBOR_IMAGE_TAG harbor.sh)"
    [[ -n "$pin_v" && "${img##*:}" != "$pin_v" ]] && issues+=("harbor ${img##*:} (pin ${pin_v})")
  fi

  if kc get deploy pgweb -n postgres >/dev/null 2>&1; then
    checked=$((checked + 1))
    kc get networkpolicy pgweb-from-pomerium-only -n postgres >/dev/null 2>&1 || issues+=("pgweb has no pgweb-from-pomerium-only NetworkPolicy")
    kc get deploy pgweb -n postgres -o jsonpath='{.spec.template.spec.containers[0].env[*].name}' | grep -qw PGWEB_PASS \
      && issues+=("pgweb pod env carries PGWEB_PASS")
  fi

  if [[ "$checked" -eq 0 ]]; then
    record "hardening" "SKIP" "no ArgoCD, Harbor or pgweb installed" ""
  elif [[ ${#issues[@]} -gt 0 ]]; then
    local joined
    joined="$(printf "%s; " "${issues[@]}")"
    record "hardening" "WARN" "${joined%; }" \
      "re-run the provisioning script of each component (argocd.sh, harbor.sh, postgres.sh); see docs/GITOPS.md"
  else
    record "hardening" "OK" "pins, admin account, pgweb policy as provisioned ($checked component(s))" ""
  fi
}

# --- Check: Harbor private projects -----------------------------------------
# The environment's registry is private: library and dockerhub-proxy refuse anonymous reads and
# anonymous pulls, and the pullers that log in have their credential (harbor/harbor-node-pull for
# containerd and ArgoCD, argocd/repo-harbor-charts for the app charts). Asked anonymously from
# outside, so it needs no Harbor credential: a private project answers 401 to the API. For a
# project that answers 200, one of its repositories is pulled anonymously as evidence.
check_harbor_privacy() {
  require_api "harbor-privacy" || return
  kc get deploy harbor-core -n harbor >/dev/null 2>&1 || { record "harbor-privacy" "SKIP" "Harbor not installed" ""; return; }
  local host issues=() project code repo enc ref token mcode
  host="$(kc get ingress harbor-ingress -n harbor -o jsonpath='{.spec.rules[0].host}')"
  kc get secret harbor-node-pull -n harbor >/dev/null 2>&1 || issues+=("no harbor/harbor-node-pull credential")
  if kc get ns argocd >/dev/null 2>&1; then
    kc get secret repo-harbor-charts -n argocd >/dev/null 2>&1 || issues+=("no argocd/repo-harbor-charts credential")
  fi
  if [[ -z "$host" ]] || ! command -v curl >/dev/null 2>&1; then
    issues+=("visibility not checked (no harbor-ingress host or no curl)")
  else
    for project in library dockerhub-proxy; do
      code="$(curl -s -o /dev/null -m 10 -w '%{http_code}' "https://${host}/api/v2.0/projects/${project}" 2>/dev/null)"
      case "$code" in
        401|403)
          # A denied metadata API alone does not prove the registry pull path denies access.
          repo="${project}/library/eclipse-temurin"
          [[ "$project" != "library" ]] || repo="library/github-runner"
          token="$(curl -s -m 10 "https://${host}/service/token?service=harbor-registry&scope=repository:${repo}:pull" 2>/dev/null | jq -r '.token // empty' 2>/dev/null)"
          mcode="$(curl -s -o /dev/null -m 10 -I -w '%{http_code}' \
            -K <(printf 'header = "Authorization: Bearer %s"\n' "$token") \
            "https://${host}/v2/${repo}/manifests/latest" 2>/dev/null)"
          [[ "$mcode" == "401" || "$mcode" == "403" ]] || issues+=("${project}: anonymous manifest HEAD answered ${mcode:-no response}")
          continue ;;
        200) ;;
        *) issues+=("${project}: anonymous API read answered ${code:-no response}"); continue ;;
      esac
      repo="$(curl -s -m 10 "https://${host}/api/v2.0/projects/${project}/repositories?page_size=1" 2>/dev/null | jq -r '.[0].name // empty' 2>/dev/null)"
      if [[ -z "$repo" ]]; then
        issues+=("${project} is public")
        continue
      fi
      enc="${repo#"${project}/"}"; enc="${enc//\//%252F}"
      ref="$(curl -s -m 10 "https://${host}/api/v2.0/projects/${project}/repositories/${enc}/artifacts?page_size=1" 2>/dev/null | jq -r '.[0].digest // empty' 2>/dev/null)"
      token="$(curl -s -m 10 "https://${host}/service/token?service=harbor-registry&scope=repository:${repo}:pull" 2>/dev/null | jq -r '.token // empty' 2>/dev/null)"
      mcode="$(curl -s -o /dev/null -m 10 -I -w '%{http_code}' -K <(printf 'header = "Authorization: Bearer %s"\n' "$token") \
        -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json' \
        "https://${host}/v2/${repo}/manifests/${ref:-latest}" 2>/dev/null)"
      issues+=("${project} is public (anonymous manifest HEAD of ${repo} -> ${mcode:-no response})")
    done
  fi
  if [[ ${#issues[@]} -gt 0 ]]; then
    local joined
    joined="$(printf "%s; " "${issues[@]}")"
    record "harbor-privacy" "CRIT" "${joined%; }" \
      "tools/k3s/harbor.sh <env> --privacy-only (writes the pull credential to the nodes and ArgoCD, makes the projects private, verifies)"
  else
    record "harbor-privacy" "OK" "library and dockerhub-proxy refuse anonymous access; pull credentials present" ""
  fi
}

# --- Check: k3s server defaults --------------------------------------------
# What the server provisioners write on a new server and an older install lacks: Secrets
# encrypted at rest (k3s records its effective server flags, config.yaml included, in the
# node annotation k3s.io/node-args) and the Traefik HelmChartConfig with the HTTP->HTTPS
# redirect and HSTS (server/manifests/traefik-config.yaml, provision::k3s_traefik_config).
check_k3s_server() {
  require_api "k3s-server" || return
  local issues=() args hcc
  args="$(kc get nodes -l node-role.kubernetes.io/control-plane -o json \
    | jq -r '[.items[].metadata.annotations["k3s.io/node-args"] // empty] | first // empty')"
  if [[ -z "$args" ]]; then
    record "k3s-server" "SKIP" "no k3s server node annotation (not k3s?)" ""
    return
  fi
  jq -e 'index("--secrets-encryption") as $i | $i != null and .[$i + 1] == "true"' <<<"$args" >/dev/null 2>&1 \
    || issues+=("Secrets not encrypted at rest (no secrets-encryption in the k3s config)")
  hcc="$(kc get helmchartconfig traefik -n kube-system -o jsonpath='{.spec.valuesContent}')"
  grep -q 'redirections' <<<"$hcc" || issues+=("Traefik does not redirect HTTP to HTTPS")
  if grep -q 'kube-system-hsts@kubernetescrd' <<<"$hcc"; then
    kc get middleware.traefik.io hsts -n kube-system >/dev/null 2>&1 || issues+=("HSTS middleware kube-system/hsts missing")
  else
    issues+=("no HSTS on websecure")
  fi
  if [[ "${K3S_AUDIT_LOG:-false}" == "true" ]] && ! grep -q 'audit-log-path=' <<<"$args"; then
    issues+=("K3S_AUDIT_LOG=true, but the API server runs without an audit log")
  fi
  if [[ ${#issues[@]} -gt 0 ]]; then
    local joined
    joined="$(printf "%s; " "${issues[@]}")"
    record "k3s-server" "WARN" "${joined%; }" \
      "new servers get these from the provisioners; for a running one see the provision skill, \"k3s server defaults\" and \"Kubernetes API audit log\""
  else
    record "k3s-server" "OK" "Secrets encrypted at rest; Traefik redirects to HTTPS and sends HSTS" ""
  fi
}

# --- Check: entity scopes ---------------------------------------------------
# Each envs/<env>/scopes/<scope>/scope.properties (docs/SCOPES.md): the scope's nodes <scope>-1..NODES
# carry the labels infra-skills/scope=<scope> and node-restriction.kubernetes.io/scope=<scope> and
# the taint infra-skills/scope=<scope>:NoSchedule, no quarantine taint lingers, and no pod runs on
# them that is neither in a namespace of the scope (labelled infra-skills/scope=<scope>) nor owned
# by a DaemonSet. A scope with no node in the cluster is down between test runs: INFO, not a fault.
check_scopes() {
  local root f s nodes_n ns nodes pods nss present expected issues foreign
  root="$(provision::envs_root)/${ENV_NAME}/scopes"
  if ! compgen -G "$root/*/scope.properties" >/dev/null; then
    record "scopes" "SKIP" "no entity scopes configured (envs/${ENV_NAME}/scopes/)" ""
    return
  fi
  require_api "scopes" || return
  command -v jq >/dev/null 2>&1 || { record "scopes" "SKIP" "jq not available" ""; return; }
  nodes="$(kc get nodes -o json)"; pods="$(kc get pods -A -o json)"; nss="$(kc get ns -o json)"
  if [[ -z "$nodes" || -z "$pods" || -z "$nss" ]]; then
    record "scopes" "UNKN" "could not read nodes, pods or namespaces" "kubectl get nodes,ns; kubectl get pods -A"
    return
  fi
  for f in "$root"/*/scope.properties; do
    s="$(basename "$(dirname "$f")")"
    # shellcheck disable=SC1090
    read -r nodes_n ns < <(unset NODES SCOPE_NAMESPACE; source "$f" >/dev/null 2>&1; echo "${NODES:-3} ${SCOPE_NAMESPACE:-scope-$s}")
    expected="$(jq -nc --arg s "$s" --argjson n "${nodes_n//[^0-9]/}" '[range(1; $n + 1) | "\($s)-\(.)"]' 2>/dev/null || echo '[]')"
    # present: nodes with the scope label or a scope node name
    present="$(jq -c --arg s "$s" --argjson exp "$expected" '[.items[]
      | select(((.metadata.labels // {})["infra-skills/scope"] // "") == $s or (.metadata.name as $n | $exp | index($n)))]' <<<"$nodes")"
    if [[ "$(jq length <<<"$present")" == 0 ]]; then
      record "scope:${s}" "INFO" "down: none of $(jq -r 'join(", ")' <<<"$expected") in the cluster" ""
      continue
    fi
    issues="$(jq -r --arg s "$s" --argjson exp "$expected" '
      ([.[].metadata.name]) as $have
      | ($exp - $have | map("\(.) absent")),
        (.[] | .metadata.name as $n | (.metadata.labels // {}) as $l | (.spec.taints // []) as $t
         | (if ($l["infra-skills/scope"] // "") != $s or ($l["node-restriction.kubernetes.io/scope"] // "") != $s
            then "\($n) without the labels infra-skills/scope and node-restriction.kubernetes.io/scope = \($s)" else empty end),
           (if ($t | any(.key == "infra-skills/scope" and .value == $s and .effect == "NoSchedule")) then empty
            else "\($n) without the taint infra-skills/scope=\($s):NoSchedule" end),
           (if ($t | any(.key == "infra-skills/quarantine")) then "\($n) still quarantined (infra-skills/quarantine)" else empty end),
           (if ([.status.conditions[]? | select(.type == "Ready") | .status == "True"] | any) then empty else "\($n) not Ready" end))
      | if type == "array" then .[] else . end' <<<"$present" | paste -sd ';' - | sed 's/;/; /g')"
    foreign="$(jq -r --arg s "$s" --argjson nodes "$(jq -c '[.[].metadata.name]' <<<"$present")" --argjson ns "$nss" '
      ([$ns.items[] | select(((.metadata.labels // {})["infra-skills/scope"] // "") == $s) | .metadata.name]) as $own
      | [.items[] | select(.spec.nodeName as $n | $nodes | index($n))
        | select(.metadata.namespace as $p | $own | index($p) | not)
        | select(any(.metadata.ownerReferences[]?; .kind == "DaemonSet") | not)
        | select(.status.phase != "Succeeded" and .status.phase != "Failed")
        | "\(.metadata.namespace)/\(.metadata.name) on \(.spec.nodeName)"] | join(", ")' <<<"$pods")"
    if [[ -n "$foreign" ]]; then
      record "scope:${s}" "CRIT" "pods on scope nodes that are not the scope's: ${foreign}${issues:+; also: ${issues}}" \
        "a pod that tolerates infra-skills/scope must live in a namespace labelled infra-skills/scope=${s} (wildcard tolerations?); delete or move it"
    elif [[ -n "$issues" ]]; then
      record "scope:${s}" "WARN" "${issues}" \
        "tools/k3s/scope.sh ${ENV_NAME} ${s} up --nodes-only (re-creates missing nodes); status: tools/k3s/scope.sh ${ENV_NAME} ${s} status"
    else
      record "scope:${s}" "OK" "$(jq length <<<"$present") node(s) Ready, labelled, tainted; only the scope's pods (namespace ${ns})" ""
    fi
  done
}

# --- Check: the hosts themselves -------------------------------------------
# What the API does not show: a pending reboot (unattended-upgrades installs kernels, it does not
# start them) and the firewall rules of hosts provisioned before those ports became opt-in. A
# postinstall runs once, so a running host keeps its old rules until someone deletes them.
# shellcheck disable=SC2016  # the host expands it
HOST_PROBE='
s=""; [ "$(id -u)" = 0 ] || s="sudo -n"
echo "probe begin"
echo "kernel $(uname -r)"
if [ -e /var/run/reboot-required ]; then echo "reboot $(stat -L -c %Y /var/run/reboot-required)"; fi
if [ ! -x /usr/sbin/ufw ]; then echo "ufw absent"
elif rules=$($s /usr/sbin/ufw show added 2>/dev/null); then echo "ufw read"; printf "%s\n" "$rules"
else echo "ufw denied"; fi
echo "probe end"
'

# ConnectTimeout does not bound a connection that opens and then says nothing.
ssh_deadline() { # <seconds> <cmd...>
  if command -v timeout >/dev/null 2>&1; then timeout "$@"
  else perl -e 'alarm shift; exec @ARGV or exit 127' "$@"; fi
}

# Runs HOST_PROBE on a node. Prints its output, or on failure the reason, and returns 1.
# StrictHostKeyChecking=yes and UpdateHostKeys=no: not even your known_hosts is written.
probe_host() { # <address>
  local address="$1" user out users=(admin root)
  [[ -n "${NODE_SSH_USER:-}" ]] && users=("$NODE_SSH_USER")
  for user in "${users[@]}"; do
    out="$(ssh_deadline 25 ssh -n -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=yes \
      -o UpdateHostKeys=no -o ControlPath=none -o LogLevel=ERROR "${user}@${address}" "$HOST_PROBE" 2>&1)"
    if [[ "$out" == *"probe begin"*"probe end"* ]]; then printf '%s\n' "$out"; return 0; fi
    # Another user only helps when this one was refused.
    [[ "$out" == *"Permission denied"* ]] || break
  done
  out="$(grep -v '^[[:space:]]*$' <<<"$out" | tail -1)"
  printf '%s\n' "${out:-no answer from ssh}"
  return 1
}

check_hosts() {
  local root props label name address out issues remedies ts days kernel
  root="$(provision::envs_root)/${ENV_NAME}"
  for props in "$root/env.properties" "$root"/*/env.properties; do
    [[ -f "$props" ]] || continue
    if [[ "$props" == "$root/env.properties" ]]; then label="server"; else label="$(basename "$(dirname "$props")")"; fi
    name="host:${label}"
    address="$(ts_node_address "$props")"; address="${address%% *}"
    # shellcheck disable=SC1090
    [[ -n "$address" ]] || address="$(unset EXTERNAL_IP; source "$props" >/dev/null 2>&1; printf '%s' "${EXTERNAL_IP:-}")"
    [[ "$label" == "server" ]] && address="${NODE_SSH_HOST:-$address}"
    if [[ -z "$address" ]]; then
      record "$name" "SKIP" "not checked: no Tailscale IP or EXTERNAL_IP in its env.properties" ""; continue
    fi
    command -v ssh >/dev/null 2>&1 || { record "$name" "SKIP" "not checked: ssh not available" ""; continue; }
    if ! out="$(probe_host "$address")"; then
      record "$name" "UNKN" "reboot and firewall not checked over SSH (${address}): ${out}" \
        "needs key login as admin or root (NODE_SSH_USER, NODE_SSH_HOST) and a host key you have accepted; a node that is off is fine"
      continue
    fi
    issues=(); remedies=()
    kernel="$(awk '$1 == "kernel" {print $2; exit}' <<<"$out")"
    ts="$(awk '$1 == "reboot" {print $2; exit}' <<<"$out")"
    if [[ "$ts" =~ ^[0-9]+$ ]]; then
      days=$(( ($(date +%s) - ts) / 86400 ))
      issues+=("waits for a reboot (asked for ${days} day(s) ago; runs kernel ${kernel})")
      remedies+=("reboot it in a maintenance window")
    fi
    if grep -q '^ufw read$' <<<"$out"; then
      stale_rule "$props" "$out" 25565/tcp UFW_ALLOW_MINECRAFT
      stale_rule "$props" "$out" 81/udp UFW_ALLOW_WG1
    fi
    if [[ ${#issues[@]} -gt 0 ]]; then
      local joined how
      joined="$(printf "%s; " "${issues[@]}")"; how="$(printf "%s; " "${remedies[@]}")"
      grep -q '^ufw denied$' <<<"$out" && joined+="firewall rules not checked (needs passwordless sudo); "
      record "$name" "WARN" "${joined%; }" "${how%; } (provision skill, \"Bring an existing host to the defaults\")"
    elif grep -q '^ufw read$' <<<"$out"; then
      record "$name" "OK" "no reboot pending; no leftover firewall rules" ""
    elif grep -q '^ufw absent$' <<<"$out"; then
      record "$name" "OK" "no reboot pending; firewall rules not checked (no ufw on this host)" ""
    else
      record "$name" "UNKN" "no reboot pending; firewall rules not checked (needs passwordless sudo)" ""
    fi
  done
}

# Adds to issues/remedies of check_hosts when UFW lets a port in that the node's env.properties does not ask for.
stale_rule() { # <env.properties> <probe output> <port/proto> <switch>
  local wanted
  # shellcheck disable=SC1090
  wanted="$(unset "$4"; source "$1" >/dev/null 2>&1; printf '%s' "${!4:-false}")"
  [[ "$wanted" == "true" ]] && return
  grep -qE "^ufw allow ${3}( |\$)" <<<"$2" || return
  issues+=("UFW allows ${3} but ${4} is not true")
  remedies+=("if nothing listens there (ss -lntu): ufw delete allow ${3}; else set ${4}=true")
}

# --- Run all checks --------------------------------------------------------
check_cluster
check_pods
check_certs
check_drift
check_backups
check_alerting
# Both hold the Tailscale API key: run them with xtrace off (bash -x would print it).
provision::without_xtrace check_tailscale_key
provision::without_xtrace check_tailscale_tags
check_releases
check_scanning
check_floating_images
check_hardening
check_harbor_privacy
check_k3s_server
check_hosts
check_scopes

# --- Output ----------------------------------------------------------------
json_escape() { jq -n --arg s "$1" '$s'; }

if [[ "$JSON" == true ]]; then
  printf '{\n  "env": %s,\n  "checks": [\n' "$(json_escape "$ENV_NAME")"
  local_n=${#F_NAME[@]}
  for i in "${!F_NAME[@]}"; do
    printf '    {"check": %s, "status": %s, "detail": %s, "remedy": %s}' \
      "$(json_escape "${F_NAME[$i]}")" "$(json_escape "${F_STATUS[$i]}")" \
      "$(json_escape "${F_DETAIL[$i]}")" "$(json_escape "${F_REMEDY[$i]}")"
    [[ "$i" -lt $((local_n - 1)) ]] && printf ','
    printf '\n'
  done
  printf '  ],\n  "summary": {"warn": %d, "crit": %d}\n}\n' "$WARN_COUNT" "$CRIT_COUNT"
else
  echo ""
  echo "  doctor — $ENV_NAME  (read-only; nothing was changed)"
  echo "  ================================================================"
  for i in "${!F_NAME[@]}"; do
    printf '  [%-4s] %-14s %s\n' "${F_STATUS[$i]}" "${F_NAME[$i]}" "${F_DETAIL[$i]}"
    [[ -n "${F_REMEDY[$i]}" && "${F_STATUS[$i]}" != "OK" ]] && printf '         └─ %s\n' "${F_REMEDY[$i]}"
  done
  echo "  ================================================================"
  echo "  $WARN_COUNT warning(s), $CRIT_COUNT critical."
  if [[ "$WARN_COUNT" -gt 0 || "$CRIT_COUNT" -gt 0 ]]; then
    echo ""
    echo "  Every remedy above is yours to run — the scripts and charts are open."
    echo "  The managed form (continuous reconciliation, tested upgrade bundles,"
    echo "  restore drills, managed scanning, compliance evidence) is the"
    echo "  commercial control plane."
    echo "  See: https://pragmasoft.nl  ·  it facilitates; you stay the operator."
  fi
  echo ""
fi

if [[ "$STRICT" == true && ( "$WARN_COUNT" -gt 0 || "$CRIT_COUNT" -gt 0 ) ]]; then
  exit 1
fi
exit 0
