#!/usr/bin/env bash
# The bash -c snippets get their values from the environment; single quotes are meant.
# shellcheck disable=SC2016
set -euo pipefail
# shellcheck disable=SC1091
source "$(dirname "$0")/lib.sh"
SETS="$REPO/tools/k3s/runner-scale-sets.sh"
export POOL_WAIT_TRIES=2 POOL_WAIT_SECONDS=0 POOL_DRAIN_TRIES=5 POOL_DRAIN_SECONDS=0
reset() { # <legacy runners wanted> <still there>
  rm -rf "$STUB_STATE"; mkdir -p "$STUB_STATE"; : >"$STUB_LOG"
  echo "$1" >"$STUB_STATE/legacy"; echo "$2" >"$STUB_STATE/busy"
  : >"$STUB_STATE/controller"; : >"$STUB_STATE/listener"
}
pool() { "$SETS" fake "$@"; }

reset 2 0
pool render acme >"$WORK/acme.json"
pool render fixed >"$WORK/fixed.json"
check "render asks no cluster" bash -c '! grep -q " get " "$STUB_LOG"'
check "no idle runner, ever" q '.values.minRunners == 0' "$WORK/acme.json"
check "a bursting pool tolerates its own environment's rented nodes" q '.values.template.spec.tolerations == [{key: "infra-skills/ci-pool", operator: "Equal", value: "fake", effect: "NoSchedule"}]' "$WORK/acme.json"
check "a pool that does not burst cannot land on a rented node" q '.values.template.spec | has("tolerations") | not' "$WORK/fixed.json"
check "a job's pod is never evicted by the autoscaler" q '.values.template.metadata.annotations["cluster-autoscaler.kubernetes.io/safe-to-evict"] == "false"' "$WORK/acme.json"
check "the pod asks for 13Gi: it fits a 16 GB server, and two do not" q '[.values.template.spec | (.containers + .initContainers)[] | .resources.requests.memory // empty] | sort == ["4Gi", "9Gi"]' "$WORK/acme.json"
check "the runner has no service account token" q '.values.template.spec.automountServiceAccountToken == false' "$WORK/acme.json"
check "dockerd is a sidecar" q '.values.template.spec.initContainers[] | select(.name == "docker") | .restartPolicy == "Always"' "$WORK/acme.json"
check "secret environment comes by reference" q '.values.template.spec.containers[0].env[] | select(.name == "NEXUS_PASSWORD") | .valueFrom.secretKeyRef == {name: "nexus-credentials", key: "password"}' "$WORK/acme.json"
check "plain environment keeps its value" q '.values.template.spec.containers[0].env[] | select(.name == "NEXUS_URL") | .value == "https://nexus-api.fake.example.com"' "$WORK/acme.json"
check "a runner group is passed on" q '.values.runnerGroup == "trusted"' "$WORK/fixed.json"
check "maven settings are mounted when asked for" q '.values.template.spec.volumes | any(.name == "maven-settings")' "$WORK/fixed.json"
check "no traffic into the runners" q '.manifest.items[1].spec | .ingress == [] and .podSelector == {}' "$WORK/acme.json"
check "a pool without backends reaches only DNS, Traefik and the Internet" q '.manifest.items[1].spec.egress | length == 3 and (.[-1].to[0] | has("ipBlock"))' "$WORK/acme.json"
check "a backend is opened by namespace, name and port, and nothing else" q '.manifest.items[1].spec.egress | length == 5 and .[2:4] == [["kafka", 19092], ["scylla", 9042] | {to: [{namespaceSelector: {matchLabels: {"kubernetes.io/metadata.name": "ci-backends"}}, podSelector: {matchLabels: {"app.kubernetes.io/name": .[0]}}}], ports: [{port: .[1], protocol: "TCP"}]}]' "$WORK/fixed.json"

pool up fixed >/dev/null
check "node addresses are blocked, the public one too" q 'select(.kind == "NetworkPolicy") | .spec.egress[-1].to[0].ipBlock.except | contains(["203.0.113.7/32", "10.0.0.0/8", "169.254.0.0/16"])' "$STUB_STATE/applied.jsonl"
check "the image login is made for the pool" q 'select(.metadata.name == "registry-pull") | .data[".dockerconfigjson"] | @base64d | fromjson | .auths["harbor.fake.example.com"].username == "robot"' "$STUB_STATE/applied.jsonl"
check "no secret value on a command line" bash -c '! grep -qE "stub-secret-value|stub-robot-password|$(printf stub-secret-value | base64)" "$STUB_LOG"'

reset 2 0
refuses "up refuses while the old pool wants runners" "still wants 2 runner(s)" pool up acme
check "... and creates nothing" bash -c '[[ ! -f "$STUB_STATE/release" && ! -f "$STUB_STATE/applied.jsonl" ]]'

reset 2 2
pool switch acme >/dev/null
check "switch brings the old pool to 0" grep -qx 0 "$STUB_STATE/legacy"
check "switch waits for the old pool before it creates the new one" bash -c '[[ $(grep -n "upgrade --install" "$STUB_LOG" | cut -d: -f1) -gt $(grep -n " get runners" "$STUB_LOG" | sed -n 3p | cut -d: -f1) ]]'
check "the values reach helm" q '.scaleSetLabels == ["fake", "linux", "self-hosted", "x64"]' "$STUB_STATE/values.json"

reset 2 99
refuses "switch gives up when jobs do not end" "Run switch again later" pool switch acme
check "... without a second pool on the label" bash -c '[[ ! -f "$STUB_STATE/release" ]]'

reset 2 0; : >"$STUB_STATE/down"
refuses "an API server that does not answer is not an empty pool" "Cannot read the old pools" pool up acme
reset 2 0; rm "$STUB_STATE/controller"
refuses "switch leaves the old pool alone without a controller" "controller is not installed" pool switch acme
check "... at its size" grep -qx 2 "$STUB_STATE/legacy"
reset 0 0; rm "$STUB_STATE/listener"
refuses "a listener that does not start is reported, with the way back" "back acme" pool up acme

reset 0 0; : >"$STUB_STATE/release"; : >"$STUB_STATE/ns"
pool back acme >/dev/null
check "back removes the scale set and its namespace first" bash -c '[[ ! -f "$STUB_STATE/release" && ! -f "$STUB_STATE/ns" ]] && [[ $(grep -n uninstall "$STUB_LOG" | cut -d: -f1) -lt $(grep -n " patch " "$STUB_LOG" | cut -d: -f1) ]]'
check "back brings the old pool to its size" grep -qx 2 "$STUB_STATE/legacy"

for c in "switch acme" "back acme" "up acme"; do
  reset 2 0; : >"$STUB_STATE/ns"; : >"$STUB_STATE/release"
  # shellcheck disable=SC2086
  pool $c --dry-run >/dev/null
  check "$c --dry-run changes nothing" bash -c 'grep -qx 2 "$STUB_STATE/legacy" && [[ -f "$STUB_STATE/ns" && -f "$STUB_STATE/release" ]] && ! grep -E " patch | delete | uninstall " "$STUB_LOG" && ! grep -E " apply |upgrade" "$STUB_LOG" | grep -v dry-run'
done

bad() { cp "$WORK/envs/fake/ci-pools/acme.properties" "$WORK/envs/fake/ci-pools/bad.properties"; echo "$1" >>"$WORK/envs/fake/ci-pools/bad.properties"; }
bad 'CI_LABELS=""'; refuses "no labels" "CI_LABELS is empty" pool render bad
bad 'CI_RUNNER_MEMORY_REQUEST=9G'; refuses "memory in another unit" "Memory must be written" pool render bad
bad 'CI_ENV="TOKEN=abc"'; refuses "a value where a Secret belongs, without repeating it" "this one is not: TOKEN" pool render bad
bad 'CI_BURST=yes'; refuses "burst is true or false" "CI_BURST must be" pool render bad
bad 'CI_REGISTRY_LOGIN=no'; refuses "the registry login is true or false" "CI_REGISTRY_LOGIN must be" pool render bad
bad 'CI_REGISTRY_LOGIN=false'; refuses "no login and no image of its own" "needs CI_RUNNER_IMAGE" pool render bad
check "a pool logs in at Harbor by default" q '.values.template.spec.imagePullSecrets == [{name: "registry-pull"}]' "$WORK/acme.json"
bad $'CI_LEGACY_POOL=\nCI_REGISTRY_LOGIN=false\nCI_RUNNER_IMAGE=localhost/github-runner:1'
pool render bad >"$WORK/nologin.json"
check "without a login the pod names no pull Secret" q '.values.template.spec | (has("imagePullSecrets") | not) and .containers[0].image == "localhost/github-runner:1"' "$WORK/nologin.json"
reset 0 0; : >"$STUB_STATE/noharbor"
refuses "no robot account, and the way without one" "CI_REGISTRY_LOGIN=false" pool up acme
reset 0 0; : >"$STUB_STATE/noharbor"
check "a pool without a login comes up on a cluster without Harbor" pool up bad
check "... with the GitHub App, and no login" jq -es 'map(.metadata.name) | index("github-app") != null and index("registry-pull") == null' "$STUB_STATE/applied.jsonl"
long=$(printf 'a%.0s' {1..64})
for entry in ci-backends/kafka kafka:19092 /kafka:1 ns/:1 ns/kafka: ns/kafka:0 ns/kafka:65536 ns/kafka:1/UDP ns/kafka:1:2 \
  ns/a/b:1 ns/kafka-:1 ns/.kafka:1 'ns/ka*:1' -ns/kafka:1 Ns/kafka:1 "ns/$long:1" "$long/kafka:1"; do
  bad "CI_BACKENDS='$entry'"; refuses "no such backend: ${entry:0:30}" "CI_BACKENDS entries are" pool render bad
done
bad "CI_BACKENDS='${long:1}/${long:1}:65535 n/K.a_f-1:1'"
check "names of 63 characters and the last port are fine" pool render bad
refuses "an unknown pool" "No pool file" pool render nope
finish
