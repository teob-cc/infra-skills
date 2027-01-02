#!/usr/bin/env bash
# Values of env.properties and of the pool file are read by name only.
# shellcheck disable=SC2153,SC2154
set -euo pipefail

# CI runner pools as GitHub runner scale sets (docs/CI-POOL.md): a pod per job, made when GitHub has a job for the
# pool and gone when the job is done. Nothing runs while nothing is queued, so a pool may also ask for more pods than
# the permanent nodes can hold; tools/k3s/ci-autoscaler.sh then rents a server for the pods that wait.
#
# It stands beside github-action-runner.sh, whose controller (summerwind) keeps running until the last pool has moved.
# The two never serve one label at the same time: "switch" brings the old pool to 0 first, "back" removes the scale
# set first.
#
# A pool is a committed file, envs/<env>/ci-pools/<pool>.properties. It holds no secret:
#
#   CI_ORG              GitHub organization, or CI_CONFIG_URL for one repository (https://github.com/<org>/<repo>)
#   CI_LABELS           labels the workflows ask for in runs-on, separated by spaces. They are fixed when the scale set
#                       is created; to change them, "back" and "switch" again
#   CI_APP_SECRET       <namespace>/<name> of the Secret with the organization's GitHub App (keys github_app_id,
#                       github_app_installation_id, github_app_private_key;
#                       default actions-runner-system/github-credentials)
#   CI_RUNNER_GROUP     runner group of the organization (default: its Default group). It must exist
#   CI_MAX_RUNNERS      most jobs at once, rented places included (default 2)
#   CI_BURST            true: jobs of this pool may run on a rented server (default false: permanent nodes only)
#   CI_ENV              environment of the runner from Secrets: NAME=<secret>:<key>, separated by spaces. The Secrets
#                       are copied from CI_SECRETS_NAMESPACE; every job of the pool can read them
#   CI_ENV_VALUES       more environment, not secret: NAME=<value>, separated by spaces
#   CI_BACKENDS         services in the cluster the jobs may reach, as pods: <namespace>/<name>:<port>, separated by
#                       spaces; <name> is the pods' label app.kubernetes.io/name, <port> the pod's own port (not the
#                       Service's). Everything else in the cluster stays closed (default: none)
#   CI_SECRETS_NAMESPACE  default actions-runner-system
#   CI_MAVEN_SETTINGS   true: ConfigMap maven-settings of that namespace at /root/.m2 (default false)
#   CI_CACHE_DIR        cache on the node (default /var/lib/github-runner-cache/<env>); a rented server starts empty
#   CI_RUNNER_MEMORY_REQUEST, CI_RUNNER_MEMORY_LIMIT   runner container (default 9Gi, 10Gi)
#   CI_DOCKERD_MEMORY_REQUEST, CI_DOCKERD_MEMORY_LIMIT dockerd container (default 4Gi, 6Gi)
#   CI_CPU_REQUEST      runner container (default 1)
#   CI_RUNNER_IMAGE     default RUNNER_IMAGE_REF of env.properties, else harbor.<HOSTNAME>/library/github-runner:latest
#   CI_REGISTRY_LOGIN   false: the pods get no login for harbor.<HOSTNAME>, and the cluster needs no Harbor. For an image
#                       that is public or already on the node; CI_RUNNER_IMAGE must name it (default true)
#   CI_LEGACY_POOL      <namespace>/<RunnerDeployment> this pool replaces (needed by switch and back)
#   CI_LEGACY_REPLICAS  its size when it runs (default 1)
#
# Usage: runner-scale-sets.sh <env> <command> [<pool>] [--dry-run] [--no-wait]
#
#   controller       install or update the scale-set controller (namespace arc-systems)
#   up <pool>        create or update the pool. Refuses while CI_LEGACY_POOL still has runners
#   switch <pool>    bring CI_LEGACY_POOL to 0, wait until its running jobs are done, then "up"
#   back <pool>      remove the pool and its namespace, then bring CI_LEGACY_POOL back to CI_LEGACY_REPLICAS
#   status           pools, listeners, runners
#   render <pool>    print the manifest and the chart's values; needs no cluster and shows no secret
#
#   --dry-run        say what would be done; the manifest goes through the API server's dry run
#   --no-wait        switch: do not wait for the old pool's running jobs (they still finish)

REPO_ROOT="$(cd "$(dirname "$0")"/../.. && pwd)"
# shellcheck disable=SC1091
source "$REPO_ROOT/tools/provision-common.sh"

# Controller and pools must be one version: the controller refuses scale sets of another.
ARC_VERSION="0.15.1"
ARC_CHARTS="oci://ghcr.io/actions/actions-runner-controller-charts"
ARC_NAMESPACE="arc-systems"
ARC_RELEASE="arc"
DIND_IMAGE="docker:29.10.2-dind@sha256:ea4198646b458d9ba65d6d44df09d10552b16f0daf72d19444efbaa0f1c5728e"
INIT_IMAGE="busybox:1.37"

log() { echo "[scale-sets] $*"; }
err() { echo "[scale-sets:error] $*" >&2; }
die() { err "$*"; exit 1; }
usage() { echo "Usage: $0 <env> controller|up|switch|back|status|render [<pool>] [--dry-run] [--no-wait]" >&2; exit 1; }

[[ -n "${1:-}" && -n "${2:-}" ]] || usage
provision::load_env "$1" || die "Environment '$1' not found"
COMMAND="$2"
shift 2
POOL=""
DRY_RUN=false
WAIT=true
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=true ;;
    --no-wait) WAIT=false ;;
    -*) die "Unknown option: $1" ;;
    *) [[ -z "$POOL" ]] || usage; POOL="$1" ;;
  esac
  shift
done
case "$COMMAND" in
  controller | status) ;;
  up | switch | back | render) [[ -n "$POOL" ]] || usage ;;
  *) usage ;;
esac

command -v jq >/dev/null 2>&1 || die "jq not found"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

name_ok() { [[ "$1" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]]; }
ref_ok() { [[ "$1" =~ ^[a-z0-9-]+/[a-z0-9.-]+$ ]]; }
quantity_ok() { [[ "$1" =~ ^[1-9][0-9]*(Mi|Gi)$ ]]; }
one_of_bool() { [[ "$1" == true || "$1" == false ]]; }

load_pool() {
  if ! name_ok "$POOL" || ((${#POOL} > 20)); then die "Pool name must be a DNS label of at most 20 characters: $POOL"; fi
  local file var
  file="$(provision::envs_root)/${ENV_NAME}/ci-pools/${POOL}.properties"
  [[ -f "$file" ]] || die "No pool file ${file}"
  # A pool is what its file says, never what the operator's shell happens to hold.
  for var in $(compgen -v CI_); do unset "$var"; done
  # shellcheck disable=SC1090
  source "$file"

  NS="ci-${POOL}"
  RELEASE="ci-${POOL}"
  SCALE_SET="${ENV_NAME}-ci-${POOL}"
  ((${#SCALE_SET} <= 45)) || die "Scale set name ${SCALE_SET} is longer than the 45 characters the chart allows"
  CONFIG_URL="${CI_CONFIG_URL:-}"
  if [[ -z "$CONFIG_URL" ]]; then
    [[ "${CI_ORG:-}" =~ ^[A-Za-z0-9-]+$ ]] || die "CI_ORG is missing or not an organization's name in ${file}"
    CONFIG_URL="https://github.com/${CI_ORG}"
  fi
  [[ "$CONFIG_URL" =~ ^https://[A-Za-z0-9./_-]+$ ]] || die "CI_CONFIG_URL is not a URL: ${CONFIG_URL}"
  LABELS_J=$(tr ', ' '\n' <<<"${CI_LABELS:-}" | jq -Rsc 'split("\n") | map(select(. != "")) | unique')
  [[ "$LABELS_J" != "[]" ]] || die "CI_LABELS is empty in ${file}"
  SECRETS_NS="${CI_SECRETS_NAMESPACE:-actions-runner-system}"
  name_ok "$SECRETS_NS" || die "CI_SECRETS_NAMESPACE is not a namespace: ${SECRETS_NS}"
  APP_SECRET="${CI_APP_SECRET:-${SECRETS_NS}/github-credentials}"
  ref_ok "$APP_SECRET" || die "CI_APP_SECRET must be <namespace>/<name>: ${APP_SECRET}"
  MAX="${CI_MAX_RUNNERS:-2}"
  [[ "$MAX" =~ ^[1-9][0-9]?$ ]] || die "CI_MAX_RUNNERS must be 1-99: ${MAX}"
  BURST="${CI_BURST:-false}"
  MAVEN="${CI_MAVEN_SETTINGS:-false}"
  one_of_bool "$BURST" || die "CI_BURST must be true or false"
  one_of_bool "$MAVEN" || die "CI_MAVEN_SETTINGS must be true or false"
  RUNNER_REQ="${CI_RUNNER_MEMORY_REQUEST:-9Gi}" RUNNER_LIM="${CI_RUNNER_MEMORY_LIMIT:-10Gi}"
  DOCKERD_REQ="${CI_DOCKERD_MEMORY_REQUEST:-4Gi}" DOCKERD_LIM="${CI_DOCKERD_MEMORY_LIMIT:-6Gi}"
  local q
  for q in "$RUNNER_REQ" "$RUNNER_LIM" "$DOCKERD_REQ" "$DOCKERD_LIM"; do
    quantity_ok "$q" || die "Memory must be written like 9Gi or 900Mi: ${q}"
  done
  CPU_REQ="${CI_CPU_REQUEST:-1}"
  [[ "$CPU_REQ" =~ ^[1-9][0-9]*m?$ ]] || die "CI_CPU_REQUEST must be like 1 or 500m: ${CPU_REQ}"
  REGISTRY_LOGIN="${CI_REGISTRY_LOGIN:-true}"
  one_of_bool "$REGISTRY_LOGIN" || die "CI_REGISTRY_LOGIN must be true or false"
  [[ "$REGISTRY_LOGIN" == true || -n "${CI_RUNNER_IMAGE:-}" ]] ||
    die "CI_REGISTRY_LOGIN=false needs CI_RUNNER_IMAGE: the default image is in this environment's Harbor"
  IMAGE="${CI_RUNNER_IMAGE:-${RUNNER_IMAGE_REF:-harbor.${HOSTNAME}/library/github-runner:latest}}"
  CACHE_DIR="${CI_CACHE_DIR:-/var/lib/github-runner-cache/${ENV_NAME}}"
  [[ "$CACHE_DIR" =~ ^/[A-Za-z0-9/._-]+$ && "$CACHE_DIR" != *..* ]] || die "CI_CACHE_DIR is not an absolute path"
  LEGACY="${CI_LEGACY_POOL:-}"
  [[ -z "$LEGACY" ]] || ref_ok "$LEGACY" || die "CI_LEGACY_POOL must be <namespace>/<name>: ${LEGACY}"
  LEGACY_REPLICAS="${CI_LEGACY_REPLICAS:-1}"
  [[ "$LEGACY_REPLICAS" =~ ^[1-9][0-9]?$ ]] || die "CI_LEGACY_REPLICAS must be 1-99: ${LEGACY_REPLICAS}"

  local entry ns name port
  ENV_J='[]'
  for entry in ${CI_ENV:-}; do
    [[ "$entry" =~ ^([A-Za-z_][A-Za-z0-9_]*)=([a-z0-9.-]+):([A-Za-z0-9._-]+)$ ]] ||
      die "CI_ENV entries are NAME=<secret>:<key>; this one is not: ${entry%%=*}"
    ENV_J=$(jq -c --arg n "${BASH_REMATCH[1]}" --arg s "${BASH_REMATCH[2]}" --arg k "${BASH_REMATCH[3]}" \
      '. + [{name: $n, valueFrom: {secretKeyRef: {name: $s, key: $k}}}]' <<<"$ENV_J")
  done
  for entry in ${CI_ENV_VALUES:-}; do
    [[ "$entry" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.+)$ ]] || die "CI_ENV_VALUES entries are NAME=<value>: ${entry%%=*}"
    ENV_J=$(jq -c --arg n "${BASH_REMATCH[1]}" --arg v "${BASH_REMATCH[2]}" '. + [{name: $n, value: $v}]' <<<"$ENV_J")
  done
  BACKENDS_J='[]'
  for entry in ${CI_BACKENDS:-}; do
    ns="${entry%%/*}" name="${entry#*/}" port="${entry##*:}"
    name="${name%:*}"
    # As strict as the API server on label values: "switch" stops the old pool before it applies the rules.
    if [[ "$entry" != "$ns/$name:$port" || ! "$port" =~ ^[1-9][0-9]{0,4}$ ]] || ((port > 65535)) ||
      ! name_ok "$ns" || ((${#ns} > 63 || ${#name} > 63)) || ! [[ "$name" =~ ^[A-Za-z0-9]([A-Za-z0-9._-]*[A-Za-z0-9])?$ ]]; then
      die "CI_BACKENDS entries are <namespace>/<name>:<port>: ${entry}"
    fi
    BACKENDS_J=$(jq -c --arg ns "$ns" --arg n "$name" --argjson p "$port" \
      '. + [{ns: $ns, name: $n, port: $p}]' <<<"$BACKENDS_J")
  done
}

# Private ranges and every address of a node: the API server and the kubelets answer there. The environment's public
# hostnames still work, their traffic goes to Traefik.
blocked_ranges() {
  local nodes='{"items": []}'
  [[ "$COMMAND" == render ]] || nodes=$(kubectl get nodes -o json)
  jq -c '["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "100.64.0.0/10", "169.254.0.0/16"] +
    ([.items[].status.addresses[]? | select(.type == "InternalIP" or .type == "ExternalIP") | .address
      | select(test("^[0-9.]+$")) + "/32"] | unique)' <<<"$nodes"
}

# Namespace and network policies. No Secret here.
render_manifest() {
  jq -n --arg ns "$NS" --arg pool "$POOL" --argjson blocked "$(blocked_ranges)" --argjson backends "$BACKENDS_J" '
    {"app.kubernetes.io/managed-by": "infra-skills-ci-pool", "infra-skills/ci-runner-pool": $pool} as $l
    | def pods($name): {namespaceSelector: {matchLabels: {"kubernetes.io/metadata.name": "kube-system"}},
        podSelector: {matchLabels: $name}};
    {apiVersion: "v1", kind: "List", items: [
      {apiVersion: "v1", kind: "Namespace", metadata: {name: $ns, labels: ($l + {
        "pod-security.kubernetes.io/enforce": "privileged"})}},
      {apiVersion: "networking.k8s.io/v1", kind: "NetworkPolicy",
       metadata: {name: "ci-runners", namespace: $ns, labels: $l},
       spec: {podSelector: {}, policyTypes: ["Ingress", "Egress"], ingress: [], egress: ([
         {to: [pods({"k8s-app": "kube-dns"})], ports: [{port: 53, protocol: "UDP"}, {port: 53, protocol: "TCP"}]},
         {to: [pods({"app.kubernetes.io/name": "traefik"}), pods({"svccontroller.k3s.cattle.io/svcname": "traefik"})]}]
         + ($backends | map({to: [{namespaceSelector: {matchLabels: {"kubernetes.io/metadata.name": .ns}},
             podSelector: {matchLabels: {"app.kubernetes.io/name": .name}}}], ports: [{port: .port, protocol: "TCP"}]}))
         + [{to: [{ipBlock: {cidr: "0.0.0.0/0", except: $blocked}}]}])}}]}'
}

# The pod keeps the layout of the summerwind pool: the runner lives in /runner and works in /runner/_work, dockerd
# has the same paths, and the image is the same. So a workflow sees no difference between the two pools.
render_values() {
  local start dockerd_start ready
  # The image carries the runner in /runnertmp, its externals under a name of their own.
  # shellcheck disable=SC2016
  start='set -eu
cp -a /runnertmp/. /runner/
[ ! -d /runner/externalstmp ] || { rm -rf /runner/externals; mv /runner/externalstmp /runner/externals; }
cd /runner
exec ./run.sh'
  # The MTU is read on the node the pod lands on: a rented node reaches the others through a second tunnel.
  # shellcheck disable=SC2016
  dockerd_start='exec dockerd-entrypoint.sh dockerd --host=unix:///run/docker.sock --group=1001 --mtu "$(cat /sys/class/net/eth0/mtu)"'
  # "docker info" alone misses a dead containerd socket, see github-action-runner.sh.
  ready='test -S /run/docker/containerd/containerd.sock &&
timeout 8 ctr --address /run/docker/containerd/containerd.sock version >/dev/null &&
timeout 8 docker info >/dev/null'
  jq -n --arg url "$CONFIG_URL" --arg name "$SCALE_SET" --argjson labels "$LABELS_J" --arg group "${CI_RUNNER_GROUP:-}" \
    --argjson max "$MAX" --argjson burst "$BURST" --argjson maven "$MAVEN" --argjson env "$ENV_J" --arg pool "$POOL" \
    --argjson login "$REGISTRY_LOGIN" \
    --arg image "$IMAGE" --arg dind "$DIND_IMAGE" --arg init "$INIT_IMAGE" --arg cache "$CACHE_DIR" \
    --arg start "$start" --arg dockerd "$dockerd_start" --arg ready "$ready" --arg cpu "$CPU_REQ" \
    --arg rr "$RUNNER_REQ" --arg rl "$RUNNER_LIM" --arg dr "$DOCKERD_REQ" --arg dl "$DOCKERD_LIM" \
    --arg cns "$ARC_NAMESPACE" --arg csa "${ARC_RELEASE}-gha-rs-controller" --arg envname "$ENV_NAME" '
    def probe($cmd; $delay): {exec: {command: ["sh", "-c", $cmd]}, initialDelaySeconds: $delay, periodSeconds: 30,
      timeoutSeconds: 20, failureThreshold: 3};
    [{name: "runner-home", mountPath: "/runner"}, {name: "work", mountPath: "/runner/_work"},
     {name: "var-run", mountPath: "/run"}] as $shared
    | {
      githubConfigUrl: $url, githubConfigSecret: "github-app", runnerScaleSetName: $name, scaleSetLabels: $labels,
      # Never above 0: an idle runner would keep a rented server, or make the autoscaler rent one.
      minRunners: 0, maxRunners: $max,
      controllerServiceAccount: {namespace: $cns, name: $csa},
      template: {
        metadata: {
          labels: {"actions-runner": "", "infra-skills/ci-runner-pool": $pool},
          annotations: {"cluster-autoscaler.kubernetes.io/safe-to-evict": "false"}},
        spec: ({
          restartPolicy: "Never", automountServiceAccountToken: false, enableServiceLinks: false,
          terminationGracePeriodSeconds: 300,
          # The permanent nodes first: they cost nothing extra and have warm caches.
          affinity: {nodeAffinity: {preferredDuringSchedulingIgnoredDuringExecution: [
            {weight: 100, preference: {matchExpressions: [
              {key: "infra-skills/ci-pool", operator: "DoesNotExist"}]}}]}},
          initContainers: [
            {name: "cache-permissions", image: $init,
             command: ["sh", "-c", "chown 1001:1001 /buildx /coursier /cargo /runner /work"],
             securityContext: {runAsUser: 0},
             volumeMounts: [{name: "buildx-cache", mountPath: "/buildx"}, {name: "coursier-cache", mountPath: "/coursier"},
               {name: "cargo-cache", mountPath: "/cargo"}, {name: "runner-home", mountPath: "/runner"},
               {name: "work", mountPath: "/work"}]},
            # A sidecar: it is up before the runner takes the job, and the pod ends when the runner does.
            {name: "docker", image: $dind, restartPolicy: "Always", command: ["sh", "-c", $dockerd],
             securityContext: {privileged: true},
             startupProbe: {exec: {command: ["sh", "-c", $ready]}, periodSeconds: 3, timeoutSeconds: 20,
               failureThreshold: 40},
             livenessProbe: probe($ready; 30),
             resources: {requests: {cpu: "500m", memory: $dr}, limits: {memory: $dl}},
             volumeMounts: ($shared + [{name: "docker-store", mountPath: "/var/lib/docker"}])}],
          containers: [
            {name: "runner", image: $image, command: ["bash", "-c", $start],
             env: ([{name: "DOCKER_HOST", value: "unix:///run/docker.sock"},
               {name: "RUNNER_WORKDIR", value: "/runner/_work"},
               {name: "JAVA_TOOL_OPTIONS", value: "-XX:MaxRAMPercentage=85.0 -Dcats.effect.tracing.mode=none -XX:+UseParallelGC -XX:GCTimeRatio=4 -XX:AdaptiveSizePolicyWeight=90 -XX:+UseStringDeduplication"}]
               + $env),
             livenessProbe: probe("sudo -n test -S /run/docker/containerd/containerd.sock && timeout 15 docker info >/dev/null"; 60),
             resources: {requests: {cpu: $cpu, memory: $rr}, limits: {memory: $rl}},
             volumeMounts: ($shared + [{name: "buildx-cache", mountPath: "/tmp/.buildx-cache"},
               {name: "coursier-cache", mountPath: "/home/runner/.cache/coursier"},
               {name: "cargo-cache", mountPath: "/home/runner/.cache/cargo-build"}]
               + (if $maven then [{name: "maven-settings", mountPath: "/root/.m2", readOnly: true}] else [] end))}],
          volumes: ([{name: "runner-home", emptyDir: {}}, {name: "work", emptyDir: {}},
            {name: "docker-store", emptyDir: {}}, {name: "var-run", emptyDir: {medium: "Memory", sizeLimit: "1Gi"}},
            {name: "buildx-cache", hostPath: {path: ($cache + "/buildx"), type: "DirectoryOrCreate"}},
            {name: "coursier-cache", hostPath: {path: ($cache + "/coursier"), type: "DirectoryOrCreate"}},
            {name: "cargo-cache", hostPath: {path: ($cache + "/cargo-build"), type: "DirectoryOrCreate"}}]
            + (if $maven then [{name: "maven-settings", configMap: {name: "maven-settings"}}] else [] end))}
          # Rented nodes carry a taint that only the pods of a bursting pool tolerate.
          + (if $burst then {tolerations: [{key: "infra-skills/ci-pool", operator: "Equal", value: $envname,
              effect: "NoSchedule"}]} else {} end)
          + (if $login then {imagePullSecrets: [{name: "registry-pull"}]} else {} end))}}
    + (if $group == "" then {} else {runnerGroup: $group} end)'
}

apply() { # stdin: a manifest
  local flags=(--server-side --field-manager=infra-skills-ci-pool --force-conflicts)
  $DRY_RUN && flags+=(--dry-run=server)
  kubectl apply "${flags[@]}" -f - >/dev/null
}

# <namespace> <name> <kind> <new name>: the object's data in the pool's namespace. Read and applied through pipes, so
# no value is on a command line, in a file, or in an annotation.
copy() {
  local object
  object=$(kubectl -n "$1" get "$3" "$2" -o json 2>/dev/null) || die "No $3 $1/$2"
  printf '%s' "$object" | jq -c --arg ns "$NS" --arg n "$4" '{apiVersion, kind, type, data,
    metadata: {name: $n, namespace: $ns, labels: {"app.kubernetes.io/managed-by": "infra-skills-ci-pool"}}}
    | with_entries(select(.value != null))' | apply
}

copy_credentials() {
  local s
  copy "${APP_SECRET%%/*}" "${APP_SECRET#*/}" secret github-app
  for s in $(jq -r '[.[].valueFrom.secretKeyRef.name // empty] | unique[]' <<<"$ENV_J"); do copy "$SECRETS_NS" "$s" secret "$s"; done
  if [[ "$MAVEN" == true ]]; then copy "$SECRETS_NS" maven-settings configmap maven-settings; fi
  [[ "$REGISTRY_LOGIN" == true ]] || return 0
  # A rented server gets no registry login of its own: the pod brings the pull-only robot.
  local robot
  robot=$(kubectl -n "${NAMESPACE_HARBOR:-harbor}" get secret harbor-robot-runner -o json 2>/dev/null) ||
    die "No secret harbor-robot-runner: harbor.sh ${ENV_NAME} makes it. Without a Harbor: CI_REGISTRY_LOGIN=false"
  printf '%s' "$robot" | jq -c --arg ns "$NS" --arg host "harbor.${HOSTNAME}" '
    (.data.username | @base64d) as $u | (.data.password | @base64d) as $p
    | {apiVersion: "v1", kind: "Secret", type: "kubernetes.io/dockerconfigjson",
       metadata: {name: "registry-pull", namespace: $ns, labels: {"app.kubernetes.io/managed-by": "infra-skills-ci-pool"}},
       data: {".dockerconfigjson": ({auths: {($host): {username: $u, password: $p, auth: ("\($u):\($p)" | @base64)}}}
         | tojson | @base64)}}' | apply
}

legacy_size() { # runners the old pool wants, and those it still has. Dies when the API server gives no answer
  local crd want have
  crd=$(kubectl get crd runnerdeployments.actions.summerwind.dev --ignore-not-found -o name) || die "Cannot read the old pools"
  [[ -n "$crd" ]] || { echo "0 0"; return; }
  want=$(kubectl -n "${LEGACY%%/*}" get runnerdeployments.actions.summerwind.dev "${LEGACY#*/}" \
    --ignore-not-found -o json) || die "Cannot read ${LEGACY}"
  have=$(kubectl -n "${LEGACY%%/*}" get runners.actions.summerwind.dev \
    -l "runner-deployment-name=${LEGACY#*/}" -o json) || die "Cannot read the runners of ${LEGACY}"
  echo "$(jq -s '.[0] | if . == null then 0 else .spec.replicas // 1 end' <<<"$want") $(jq '.items | length' <<<"$have")"
}

legacy_scale() { # <replicas>
  if $DRY_RUN; then log "Would set ${LEGACY} to $1 runners"; return; fi
  kubectl -n "${LEGACY%%/*}" patch runnerdeployments.actions.summerwind.dev "${LEGACY#*/}" --type merge \
    -p "{\"spec\":{\"replicas\":$1}}" >/dev/null
  log "${LEGACY}: $1 runners wanted"
}

listener_ready() {
  kubectl -n "$ARC_NAMESPACE" get pods -l "actions.github.com/scale-set-name=${SCALE_SET}" -o json |
    jq -e '[.items[] | select(.metadata.name | endswith("-listener"))
      | select(any(.status.conditions[]?; .type == "Ready" and .status == "True"))] | length > 0' >/dev/null
}

do_controller() {
  local args=(upgrade --install "$ARC_RELEASE" "${ARC_CHARTS}/gha-runner-scale-set-controller" --version "$ARC_VERSION"
    --namespace "$ARC_NAMESPACE" --create-namespace --set flags.logLevel=info
    --set resources.requests.cpu=20m --set resources.requests.memory=64Mi --set resources.limits.memory=256Mi)
  if $DRY_RUN; then args+=(--dry-run=server); else args+=(--wait --timeout 5m); fi
  helm "${args[@]}" >/dev/null
  log "Controller ${ARC_VERSION} in ${ARC_NAMESPACE}$($DRY_RUN && echo ' accepted (dry run)')"
}

do_up() {
  local sizes want have
  if [[ -n "$LEGACY" ]]; then
    sizes=$(legacy_size)
    read -r want have <<<"$sizes"
    if ((want > 0)) && ! $DRY_RUN; then
      die "${LEGACY} still wants ${want} runner(s); two pools must not serve one label. Use: switch ${POOL}"
    fi
    ((have == 0)) || log "${LEGACY} still has ${have} runner(s) finishing their jobs"
  fi
  $DRY_RUN || kubectl -n "$ARC_NAMESPACE" get deployment "${ARC_RELEASE}-gha-rs-controller" >/dev/null 2>&1 ||
    die "The controller is not installed: $0 ${ENV_NAME} controller"
  render_manifest >"$TMP/manifest.json"
  render_values >"$TMP/values.json"
  if $DRY_RUN && ! kubectl get namespace "$NS" >/dev/null 2>&1; then
    # Nothing can be tried inside a namespace that is not there.
    jq '.items[0]' "$TMP/manifest.json" | apply
    log "Would create namespace ${NS} (accepted by the API server), its policies, Secrets and scale set ${SCALE_SET}"
    return
  fi
  apply <"$TMP/manifest.json"
  copy_credentials
  local args=(upgrade --install "$RELEASE" "${ARC_CHARTS}/gha-runner-scale-set" --version "$ARC_VERSION"
    --namespace "$NS" -f "$TMP/values.json")
  if $DRY_RUN; then args+=(--dry-run=server); fi
  helm "${args[@]}" >/dev/null
  if $DRY_RUN; then log "Scale set ${SCALE_SET} accepted (dry run)"; return; fi
  local i
  for ((i = 0; i < ${POOL_WAIT_TRIES:-60}; i++)); do
    if listener_ready; then
      log "Pool ${POOL} is up: labels $(jq -r 'join(", ")' <<<"$LABELS_J"), at most ${MAX} jobs"
      return
    fi
    sleep "${POOL_WAIT_SECONDS:-3}"
  done
  err "The listener of ${SCALE_SET} did not get ready, so no job reaches the pool. Look at its pod and at the"
  err "controller's log in ${ARC_NAMESPACE}. To return to the old pool: $0 ${ENV_NAME} back ${POOL}"
  exit 1
}

do_switch() {
  [[ -n "$LEGACY" ]] || die "CI_LEGACY_POOL is not set for ${POOL}; nothing to switch from. Use: up ${POOL}"
  $DRY_RUN || kubectl -n "$ARC_NAMESPACE" get deployment "${ARC_RELEASE}-gha-rs-controller" >/dev/null 2>&1 ||
    die "The controller is not installed: $0 ${ENV_NAME} controller"
  legacy_scale 0
  if $WAIT && ! $DRY_RUN; then
    local i sizes have
    for ((i = 0; ; i++)); do
      sizes=$(legacy_size)
      read -r _ have <<<"$sizes"
      ((have > 0)) || break
      if ((i >= ${POOL_DRAIN_TRIES:-360})); then
        die "${LEGACY} still has ${have} runner(s). Run switch again later, or back ${POOL} to return"
      fi
      ((i % 30 != 0)) || log "Waiting for ${have} runner(s) of ${LEGACY} to finish; new jobs wait in GitHub's queue"
      sleep "${POOL_DRAIN_SECONDS:-10}"
    done
  fi
  do_up
}

do_back() {
  [[ -n "$LEGACY" ]] || die "CI_LEGACY_POOL is not set for ${POOL}; there is no pool to go back to"
  if $DRY_RUN; then
    log "Would remove scale set ${SCALE_SET} and namespace ${NS}; jobs that run in it are stopped"
  else
    # The controller removes the scale set from GitHub; it needs the App's Secret for that, so the namespace goes last.
    if helm -n "$NS" status "$RELEASE" >/dev/null 2>&1; then
      helm -n "$NS" uninstall "$RELEASE" --wait --timeout 10m >/dev/null
    fi
    kubectl delete namespace "$NS" --ignore-not-found --timeout=5m >/dev/null
    log "Scale set ${SCALE_SET} and namespace ${NS} are gone"
  fi
  legacy_scale "$LEGACY_REPLICAS"
}

do_status() {
  kubectl get autoscalingrunnersets.actions.github.com -A -o json 2>/dev/null | jq -r '
    if (.items | length) == 0 then "No scale sets" else .items[]
      | "\(.metadata.namespace): \(.spec.runnerScaleSetName) max \(.spec.maxRunners), running \(.status.runningEphemeralRunners // 0), waiting \(.status.pendingEphemeralRunners // 0)" end' ||
    log "The scale-set controller is not installed"
  kubectl -n "$ARC_NAMESPACE" get pods -o json 2>/dev/null | jq -r '.items[]
    | "\(.metadata.name): \(if any(.status.conditions[]?; .type == "Ready" and .status == "True") then "ready" else "NOT READY" end)"'
}

if [[ -n "$POOL" ]]; then load_pool; fi
if [[ "$COMMAND" != render ]]; then
  provision::validate_kubectl_context || exit 1
  provision::require_tools || exit 1
  [[ "$COMMAND" == status ]] || command -v helm >/dev/null 2>&1 || die "helm not found"
fi
case "$COMMAND" in
  controller) do_controller ;;
  up) do_up ;;
  switch) do_switch ;;
  back) do_back ;;
  status) do_status ;;
  render) jq -n --slurpfile m <(render_manifest) --slurpfile v <(render_values) '{manifest: $m[0], values: $v[0]}' ;;
esac
