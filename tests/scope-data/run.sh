#!/usr/bin/env bash
# Checks the data layer of an entity scope (INFRA-269): tools/k3s/kafka.sh and tools/k3s/scylla.sh
# with the topology parameters, run end to end without a cluster. kubectl and helm are stand-ins
# (stubs/): every call is logged, every manifest kubectl would apply is captured, reads get canned
# answers. The environment is a fake (envs/fake), copied afresh for every run.
#
# What it checks:
#   1. defaults are unchanged: the manifests (stream of everything applied) and the kubectl/helm
#      calls of a default kafka.sh run, a default kafka.sh --provision-credentials run and a
#      default scylla.sh run equal golden/, recorded from origin/main fd7a8d8, byte for byte
#      (the app credentials in it are quoted strings since INFRA-315)
#      (the write of pomerium-config, a step of provision-common.sh, is as INFRA-263 made it; the
#      reads that tell "not there" from a failure are as INFRA-315 made them);
#   2. kafka.sh scope mode (NAMESPACE_KAFKA=scope-a KAFKA_SCOPE=a, 3 brokers, RF 3, min ISR 2,
#      local-path): the pool's replicas, persistent-claim volumes of the class, no static PV and
#      no storage Job; every RF / min-ISR setting; required scope node affinity, the scope's
#      toleration and hostname anti-affinity among the brokers; entity operator and exporter on
#      scope nodes; metrics Services and the cluster-id ConfigMap in the scope namespace; no
#      Kafbat UI unless --force-console;
#   3. the shared Strimzi operator: release in STRIMZI_OPERATOR_NAMESPACE watching
#      STRIMZI_WATCH_NAMESPACES (missing namespaces created), the release's current list kept,
#      no upgrade when nothing changes; the readiness wait counts every broker;
#   4. kafka.sh --provision-credentials in a scope: per-namespace KafkaUser and secret files, the
#      KAFKA_TXN_PREFIX transactionalId ACL, the app Secret in the scope namespace; a run re-applies
#      only its own namespace's users;
#   5. scylla.sh scope mode: 3 members, the storage class, no static PV, the scope's placement
#      (node affinity, toleration, anti-affinity), metrics Service in the scope namespace, no
#      cassandra-web unless --force-web, --snapshot-now refused; credentials with SCYLLA_RF per
#      datacenter and a per-namespace secret file;
#      A failed read (timeout, forbidden) of the cluster ID, the Kafka CR, the operator's release
#      and values, an app's password or Scylla's superuser stops the run before it writes over them;
#   6. validation stops a run before any call that changes something: KAFKA_MIN_ISR > KAFKA_RF,
#      KAFKA_RF > KAFKA_REPLICAS, KAFKA_REPLICAS > 1 without KAFKA_STORAGE_CLASS, an operator
#      namespace without a watch list, a bad KAFKA_TXN_PREFIX, SCYLLA_MEMBERS > 1 without
#      SCYLLA_STORAGE_CLASS, SCYLLA_RF above the live member count.
#
# Usage: tests/scope-data/run.sh   (needs bash, jq, yq v4, openssl, shasum)
#   SD_KAFKA_SCRIPT=<path> SD_SCYLLA_SCRIPT=<path> run other copies of the scripts (each must sit
#   at <root>/tools/k3s/ next to <root>/tools/provision-common.sh and tools/k3s/kafka/).
#   SD_RECORD=1 writes the renders of check 1 to golden/ and stops (how golden/ was recorded,
#   with the origin/main scripts).
# The bash -c snippets below get their values as arguments; $1 in single quotes is meant.
# shellcheck disable=SC2016
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
# shellcheck source=tests/no-network.sh
source "$REPO/tests/no-network.sh"
KAFKA_SCRIPT="${SD_KAFKA_SCRIPT:-$REPO/tools/k3s/kafka.sh}"
SCYLLA_SCRIPT="${SD_SCYLLA_SCRIPT:-$REPO/tools/k3s/scylla.sh}"
for t in jq yq openssl shasum; do command -v "$t" >/dev/null 2>&1 || { echo "Missing: $t" >&2; exit 1; }; done
WORK="$(mktemp -d -t scope-data-test-XXXX)"
mkdir -p "$WORK/home"
export HOME="$WORK/home" KUBECONFIG=/dev/null PATH="$HERE/stubs:$PATH"
# Nothing from the caller's shell may change a render.
unset NAMESPACE_KAFKA NAMESPACE_SCYLLA NAMESPACE_SCYLLA_OPERATOR APP_NAMESPACE KAFKA_ACL_PREFIX \
      KAFKA_REPLICAS KAFKA_RF KAFKA_MIN_ISR KAFKA_STORAGE_CLASS KAFKA_SCOPE KAFKA_TXN_PREFIX \
      KAFKA_NODE KAFKA_CLUSTER_ID KAFKA_CONSOLE_HOST STRIMZI_OPERATOR_NAMESPACE STRIMZI_WATCH_NAMESPACES \
      SCYLLA_MEMBERS SCYLLA_STORAGE_CLASS SCYLLA_SCOPE SCYLLA_RF SCYLLA_NODE CASSANDRA_WEB_HOST \
      STUB_MISSING_NS STUB_READY_PODS STUB_READY_MEMBERS STUB_SCYLLA_MEMBERS STUB_CLUSTER_ID \
      STUB_READ STUB_READ_IS STUB_NO_KAFKA_CRD STUB_RECORDED_ID \
      STUB_DEPLOYS_FOUND STUB_HELM_LIST STUB_HELM_VALUES STUB_CONTEXT INFRA_ENVS_ROOT

failures=0
ok() { echo "ok    $*"; }
fail() { echo "FAIL  $*"; failures=$((failures + 1)); }
check() { # <description> <command...>
  local d="$1"; shift
  if "$@"; then ok "$d"; else fail "$d"; fi
}

# run <name> <script> [VAR=value ...] [-- <options>]: a fresh copy of ENVS_SRC (default envs/),
# then <script> fake <options>. Leaves $WORK/<name>.{calls,applied,out,err,rc} and the envs copy
# in $WORK/envs-<name>.
run() {
  local name=$1 script=$2 rc=0 vars=(); shift 2
  while (( $# > 0 )) && [[ "$1" != -- ]]; do vars+=("$1"); shift; done
  [[ "${1:-}" == -- ]] && shift
  rm -rf "$WORK/envs-$name"; mkdir -p "$WORK/envs-$name"
  cp -R "${ENVS_SRC:-$HERE/envs}/." "$WORK/envs-$name/"
  : >"$WORK/$name.calls"; : >"$WORK/$name.applied"
  env INFRA_ENVS_ROOT="$WORK/envs-$name" STUB_LOG="$WORK/$name.calls" STUB_APPLIED="$WORK/$name.applied" \
    ${vars[@]+"${vars[@]}"} bash "$script" fake "$@" >"$WORK/$name.out" 2>"$WORK/$name.err" || rc=$?
  echo "$rc" >"$WORK/$name.rc"
}
rc_is() { [[ "$(cat "$WORK/$1.rc")" == "$2" ]]; }
# objs <run> <kind> [<namespace>]: the applied objects of <kind> (in <namespace>), a JSON array
objs() {
  KIND="$2" NS="${3:-}" yq ea -o=json -I=0 \
    '[select(.kind == strenv(KIND) and (strenv(NS) == "" or .metadata.namespace == strenv(NS)))]' "$WORK/$1.applied"
}
q() { # q <run> <kind>[/<name>] <namespace> <jq expression>: jq -e over the one applied object
  local kind=${2%%/*} name="" obj
  [[ "$2" == */* ]] && name=${2#*/}
  obj=$(objs "$1" "$kind" "$3" | jq -c --arg n "$name" '[.[] | select($n == "" or .metadata.name == $n)]')
  [[ "$(jq length <<<"$obj")" == 1 ]] || return 1
  jq -e ".[0] | $4" <<<"$obj" >/dev/null
}
none_of() { [[ "$(objs "$1" "$2")" == "[]" ]]; }  # none_of <run> <kind>: nothing of <kind> applied
names() { objs "$1" "$2" "$3" | jq -c '[.[].metadata.name] | sort'; }  # names <run> <kind> <namespace>
called() { grep -qF -- "$2" "$WORK/$1.calls"; }
in_err() { grep -qF -- "$2" "$WORK/$1.err"; }
stopped() { # <run> <text>: non-zero exit, <text> in stderr, nothing applied, created, deleted or installed
  ! rc_is "$1" 0 && in_err "$1" "$2" && [[ ! -s "$WORK/$1.applied" ]] &&
    ! grep -qE '^kubectl .*( create | delete | exec | patch | annotate )|^helm (upgrade|install|uninstall)' "$WORK/$1.calls"
}

# same_calls <log> <golden>: the same calls in the same order, but for the two ends of a pipe into
# `kubectl apply -f -` (helm show crds, kubectl create --dry-run=client), which both log and of which
# either may come first: in a row of such calls the writing ends are put before the reading ones.
ordered() {
  awk '
    / --dry-run=client / || /^helm show crds / { from = from $0 "\n"; next }
    /^kubectl .*apply .*-f -$/ { to = to $0 "\n"; next }
    { printf "%s%s", from, to; from = to = ""; print }
    END { printf "%s%s", from, to }' "$1"
}
same_calls() { cmp -s <(ordered "$1") <(ordered "$2"); }
differ() { ! same_calls "$1" "$2"; }

# --- 1. defaults unchanged ---------------------------------------------------------------------
run kafka-default "$KAFKA_SCRIPT"
run kafka-credentials "$KAFKA_SCRIPT" -- --provision-credentials app
run scylla-default "$SCYLLA_SCRIPT"
if [[ "${SD_RECORD:-}" == 1 ]]; then
  for r in kafka-default kafka-credentials scylla-default; do
    rc_is "$r" 0 || { echo "$r failed:" >&2; cat "$WORK/$r.err" >&2; exit 1; }
    cp "$WORK/$r.applied" "$HERE/golden/$r.applied.yaml"
    cp "$WORK/$r.calls" "$HERE/golden/$r.calls.log"
  done
  echo "recorded golden/ from $KAFKA_SCRIPT and $SCYLLA_SCRIPT"
  rm -rf "$WORK"
  exit 0
fi
for r in kafka-default kafka-credentials scylla-default; do
  check "defaults: $r ran" rc_is "$r" 0
  check "defaults: $r applies exactly golden/$r.applied.yaml (origin/main)" \
    cmp -s "$WORK/$r.applied" "$HERE/golden/$r.applied.yaml"
  check "defaults: $r makes exactly the kubectl and helm calls of golden/$r.calls.log" \
    same_calls "$WORK/$r.calls" "$HERE/golden/$r.calls.log"
done
G="$HERE/golden/kafka-default.calls.log"
# swapped <log> <ERE>: the first line that matches it and the line after it change places
swapped() { awk -v re="$2" 'h != "" { print; print h; h = ""; done = 1; next } !done && $0 ~ re { h = $0; next } { print }' "$1"; }
ends='^(helm show crds |kubectl apply .*strimzi-crds )'
swapped "$G" "$ends" >"$WORK/pipe"
check "calls: the ends of helm show crds | kubectl apply in the other order are the same" \
  bash -c '! cmp -s "$1" "$2"' _ "$WORK/pipe" "$G"
check "calls: ... and the comparison takes them as the same" same_calls "$WORK/pipe" "$G"
swapped "$G" '^kubectl -n kafka delete job ' >"$WORK/kafka-order"; check "calls: another order is noticed (Kafka)" differ "$WORK/kafka-order" "$G"
sed '1!G;h;$!d' "$HERE/golden/scylla-default.calls.log" >"$WORK/scylla-order"
check "calls: another order is noticed (Scylla)" differ "$WORK/scylla-order" "$HERE/golden/scylla-default.calls.log"
sed 1d "$G" >"$WORK/missing"; check "calls: a missing one is noticed" differ "$WORK/missing" "$G"
sed p "$G" >"$WORK/twice"; check "calls: one more of each is noticed" differ "$WORK/twice" "$G"
sed '1s/$/ --more/' "$G" >"$WORK/changed"; check "calls: a changed one is noticed" differ "$WORK/changed" "$G"
check "defaults: the KafkaUser file stays at kafka-users/app.yaml" test -f "$WORK/envs-kafka-credentials/fake/kafka-users/app.yaml"

# --- 2. kafka.sh scope mode --------------------------------------------------------------------
# shellcheck disable=SC2054  # the comma is inside one value (a namespace list)
SCOPE_KAFKA=(NAMESPACE_KAFKA=scope-a KAFKA_SCOPE=a KAFKA_REPLICAS=3 KAFKA_RF=3 KAFKA_MIN_ISR=2
             KAFKA_STORAGE_CLASS=local-path STRIMZI_OPERATOR_NAMESPACE=strimzi-operator
             STRIMZI_WATCH_NAMESPACES=scope-a,scope-b)
run kafka-scope "$KAFKA_SCRIPT" "${SCOPE_KAFKA[@]}" STUB_MISSING_NS="strimzi-operator scope-b" STUB_CLUSTER_ID=stub-cluster-id -- --skip-console
check "kafka scope: ran" rc_is kafka-scope 0
check "kafka scope: KafkaNodePool replicas 3" q kafka-scope KafkaNodePool scope-a '.spec.replicas == 3'
check "kafka scope: broker volumes are persistent-claim, class local-path, 25Gi, deleteClaim false" \
  q kafka-scope KafkaNodePool scope-a '.spec.storage.volumes == [{id: 0, type: "persistent-claim", size: "25Gi", class: "local-path", deleteClaim: false, kraftMetadata: "shared"}]'
SCOPE_NODE_AFF='{requiredDuringSchedulingIgnoredDuringExecution: {nodeSelectorTerms: [{matchExpressions: [{key: "infra-skills/scope", operator: "In", values: ["a"]}]}]}}'
SCOPE_TOL='[{key: "infra-skills/scope", operator: "Equal", value: "a", effect: "NoSchedule"}]'
check "kafka scope: brokers require nodes infra-skills/scope=a (no hostname pin)" \
  q kafka-scope KafkaNodePool scope-a ".spec.template.pod.affinity.nodeAffinity == $SCOPE_NODE_AFF"
check "kafka scope: brokers tolerate infra-skills/scope=a:NoSchedule" \
  q kafka-scope KafkaNodePool scope-a ".spec.template.pod.tolerations == $SCOPE_TOL"
check "kafka scope: brokers keep one per host (required anti-affinity on the pool's pods)" \
  q kafka-scope KafkaNodePool scope-a '.spec.template.pod.affinity.podAntiAffinity == {requiredDuringSchedulingIgnoredDuringExecution: [{labelSelector: {matchLabels: {"strimzi.io/cluster": "kafka", "strimzi.io/pool-name": "dual-role"}}, topologyKey: "kubernetes.io/hostname"}]}'
check "kafka scope: the listener admits only the scope namespace and the scope's app namespaces" \
  q kafka-scope Kafka scope-a '.spec.kafka.listeners[0].networkPolicyPeers == [{podSelector: {}}, {namespaceSelector: {matchLabels: {"infra-skills/scope": "a"}}}]'
check "kafka default: the listener keeps no networkPolicyPeers" \
  q kafka-default Kafka kafka '.spec.kafka.listeners[0] | has("networkPolicyPeers") | not'
check "kafka scope: RF 3 and min ISR 2 in every replication setting" \
  q kafka-scope Kafka scope-a '.spec.kafka.config | ."offsets.topic.replication.factor" == 3 and ."transaction.state.log.replication.factor" == 3
    and ."transaction.state.log.min.isr" == 2 and ."share.coordinator.state.topic.replication.factor" == 3
    and ."share.coordinator.state.topic.min.isr" == 2 and ."default.replication.factor" == 3 and ."min.insync.replicas" == 2'
check "kafka scope: entity operator on scope nodes, tolerating the taint" \
  q kafka-scope Kafka scope-a ".spec.entityOperator.template.pod == {affinity: {nodeAffinity: $SCOPE_NODE_AFF}, tolerations: $SCOPE_TOL}"
check "kafka scope: kafka-exporter on scope nodes, tolerating the taint" \
  q kafka-scope Kafka scope-a ".spec.kafkaExporter.template.pod == {affinity: {nodeAffinity: $SCOPE_NODE_AFF}, tolerations: $SCOPE_TOL}"
check "kafka scope: no PersistentVolume, StorageClass or storage-init Job" \
  bash -c '! grep -qE "^kind: (PersistentVolume|StorageClass|Job)$" "$1"' _ "$WORK/kafka-scope.applied"
check "kafka scope: kafka-metrics and kafka-exporter-metrics Services in scope-a" \
  bash -c '[[ "$1" == "[\"kafka-exporter-metrics\",\"kafka-metrics\"]" ]]' _ "$(names kafka-scope Service scope-a)"
check "kafka scope: the JMX exporter rules ConfigMap kafka-metrics in scope-a" q kafka-scope ConfigMap/kafka-metrics scope-a '.data | has("kafka-metrics-config.yml")'
check "kafka scope: the cluster ID is recorded in ConfigMap scope-a/kafka-cluster-id" \
  q kafka-scope ConfigMap/kafka-cluster-id scope-a '.data.clusterId == "stub-cluster-id"'
check "kafka scope: no Kafbat UI (--skip-console)" none_of kafka-scope Deployment
run kafka-scope-console "$KAFKA_SCRIPT" "${SCOPE_KAFKA[@]}"
check "kafka scope: no Kafbat UI or console Ingress without --skip-console either" \
  bash -c '[[ "$(cat "$1.rc")" == 0 ]] && ! grep -qE "^kind: (Deployment|Ingress)$" "$1.applied"' _ "$WORK/kafka-scope-console"
run kafka-scope-force "$KAFKA_SCRIPT" "${SCOPE_KAFKA[@]}" -- --force-console
check "kafka scope: --force-console deploys the Kafbat UI in scope-a" q kafka-scope-force Deployment scope-a '.metadata.name == "kafbat-ui"'

# --- 3. shared operator, readiness --------------------------------------------------------------
check "operator: missing namespaces strimzi-operator and scope-b are created, scope-a is not" \
  bash -c 'grep -qx "kubectl create ns strimzi-operator" "$1" && grep -qx "kubectl create ns scope-b" "$1" && ! grep -qx "kubectl create ns scope-a" "$1"' _ "$WORK/kafka-scope.calls"
check "operator: one release in strimzi-operator watching scope-a,scope-b" \
  called kafka-scope "helm upgrade --install strimzi-cluster-operator oci://quay.io/strimzi-helm/strimzi-kafka-operator --namespace strimzi-operator --version 1.3.1 --skip-crds --set resources.requests.cpu=100m --set resources.requests.memory=384Mi --set resources.limits.memory=384Mi --set watchNamespaces={scope-a,scope-b} --wait --timeout 5m"
check "operator: CRDs still applied server-side" called kafka-scope "kubectl apply --server-side --force-conflicts --field-manager=infra-skills-strimzi-crds -f -"
STRIMZI_RELEASE='[{"name":"strimzi-cluster-operator","namespace":"strimzi-operator","status":"deployed","chart":"strimzi-kafka-operator-1.3.1"}]'
run kafka-union "$KAFKA_SCRIPT" "${SCOPE_KAFKA[@]}" STUB_HELM_LIST="$STRIMZI_RELEASE" STUB_HELM_VALUES='{"watchNamespaces":["scope-c","strimzi-operator"]}' -- --skip-console
check "operator: the release's current list is kept (scope-c), its own namespace left out" \
  called kafka-union "--set watchNamespaces={scope-a,scope-b,scope-c} --wait"
run kafka-same "$KAFKA_SCRIPT" "${SCOPE_KAFKA[@]}" STUB_DEPLOYS_FOUND=1 \
  STUB_HELM_LIST="$STRIMZI_RELEASE" \
  STUB_HELM_VALUES='{"watchNamespaces":["scope-b","scope-a"]}' -- --skip-console
check "operator: same version and list: no helm upgrade" \
  bash -c '[[ "$(cat "$1.rc")" == 0 ]] && grep -qF "already installed" "$1.out" && ! grep -q "^helm upgrade" "$1.calls"' _ "$WORK/kafka-same"
run kafka-new-scope "$KAFKA_SCRIPT" "${SCOPE_KAFKA[@]}" STUB_DEPLOYS_FOUND=1 \
  STUB_HELM_LIST="$STRIMZI_RELEASE" \
  STUB_HELM_VALUES='{"watchNamespaces":["scope-a"]}' -- --skip-console
check "operator: a new namespace in the list upgrades the release" called kafka-new-scope "--set watchNamespaces={scope-a,scope-b} --wait"
run kafka-skip-op "$KAFKA_SCRIPT" "${SCOPE_KAFKA[@]}" -- --skip-console --skip-operator
check "operator: --skip-operator still skips (no helm call)" \
  bash -c '[[ "$(cat "$1.rc")" == 0 ]] && ! grep -q "^helm " "$1.calls"' _ "$WORK/kafka-skip-op"
run kafka-two-ready "$KAFKA_SCRIPT" "${SCOPE_KAFKA[@]}" STUB_READY_PODS=2 -- --skip-console
check "readiness: 2 of 3 broker pods Ready is not ready" in_err kafka-two-ready "Kafka CR did not report Ready in time"
check "readiness: 3 of 3 broker pods Ready is ready" grep -qF "✓ Kafka CR Ready" "$WORK/kafka-scope.out"
check "readiness: the brokers are counted by pool labels" \
  called kafka-scope "kubectl -n scope-a get pods -l strimzi.io/cluster=kafka,strimzi.io/pool-name=dual-role"

# --- 4. credentials in a scope ------------------------------------------------------------------
run kafka-scope-creds "$KAFKA_SCRIPT" NAMESPACE_KAFKA=scope-a KAFKA_SCOPE=a KAFKA_TXN_PREFIX=teob- KAFKA_REPLICAS=3 \
  -- --provision-credentials app
USERS="$WORK/envs-kafka-scope-creds/fake/kafka-users"
check "credentials: ran (a KAFKA_REPLICAS from the scope does not stop a credentials run)" rc_is kafka-scope-creds 0
check "credentials: KafkaUser file in kafka-users/scope-a/, none at kafka-users/app.yaml" \
  bash -c 'test -f "$1/scope-a/app.yaml" && ! test -e "$1/app.yaml"' _ "$USERS"
check "credentials: the KafkaUser is in scope-a" \
  bash -c '[[ "$(yq -r .metadata.namespace "$1/scope-a/app.yaml")" == scope-a ]]' _ "$USERS"
check "credentials: KAFKA_TXN_PREFIX adds transactionalId prefix teob- with Write, Describe" \
  bash -c 'yq -o=json -I=0 ".spec.authorization.acls" "$1/scope-a/app.yaml" | jq -e "any(.[]; . == {resource: {type: \"transactionalId\", name: \"teob-\", patternType: \"prefix\"}, operations: [\"Write\", \"Describe\"], host: \"*\"})" >/dev/null' _ "$USERS"
check "credentials: the app's own ACLs stay (prefix app.)" \
  bash -c '[[ "$(yq -r "[.spec.authorization.acls[] | select(.resource.name == \"app.\")] | length" "$1/scope-a/app.yaml")" == 3 ]]' _ "$USERS"
check "credentials: secret file app-kafka-scope-a.secret.yaml; app Secret in scope-a" \
  bash -c 'f="$1/fake/secrets.plain/app-kafka-scope-a.secret.yaml"; test -f "$f" && [[ "$(yq -r "select(.metadata.name == \"app-kafka\") | .metadata.namespace" "$f")" == scope-a ]] && ! test -e "$1/fake/secrets.plain/app-kafka.secret.yaml"' _ "$WORK/envs-kafka-scope-creds"
check "credentials: without KAFKA_TXN_PREFIX the default ACLs are unchanged (golden)" \
  bash -c '[[ "$(grep -c transactionalId "$1")" == 1 ]]' _ "$WORK/envs-kafka-credentials/fake/kafka-users/app.yaml"
# re-apply: the default users and scope-a's users side by side
mkdir -p "$WORK/users-src"
cp -R "$HERE/envs/." "$WORK/users-src/"
cp -R "$WORK/envs-kafka-scope-creds/fake/kafka-users" "$WORK/users-src/fake/"
cp "$WORK/envs-kafka-credentials/fake/kafka-users/app.yaml" "$WORK/users-src/fake/kafka-users/app.yaml"
ENVS_SRC="$WORK/users-src" run kafka-reapply-scope "$KAFKA_SCRIPT" "${SCOPE_KAFKA[@]}" -- --skip-console
check "re-apply: a scope-a run applies kafka-users/scope-a/app.yaml only" \
  bash -c 'grep -qx "kubectl apply -f <envs>/fake/kafka-users/scope-a/app.yaml" "$1" && ! grep -qx "kubectl apply -f <envs>/fake/kafka-users/app.yaml" "$1"' _ "$WORK/kafka-reapply-scope.calls"
ENVS_SRC="$WORK/users-src" run kafka-reapply-default "$KAFKA_SCRIPT"
check "re-apply: a default run applies kafka-users/app.yaml only" \
  bash -c 'grep -qx "kubectl apply -f <envs>/fake/kafka-users/app.yaml" "$1" && ! grep -q "kafka-users/scope-a" "$1"' _ "$WORK/kafka-reapply-default.calls"

# --- 5. scylla.sh scope mode --------------------------------------------------------------------
SCOPE_SCYLLA=(NAMESPACE_SCYLLA=scope-a SCYLLA_SCOPE=a SCYLLA_MEMBERS=3 SCYLLA_STORAGE_CLASS=local-path)
run scylla-scope "$SCYLLA_SCRIPT" "${SCOPE_SCYLLA[@]}" -- --skip-console
check "scylla scope: ran" rc_is scylla-scope 0
check "scylla scope: rack members 3, storage class local-path" \
  q scylla-scope ScyllaCluster scope-a '.spec.datacenter.racks[0] | .members == 3 and .storage == {storageClassName: "local-path", capacity: "60Gi"}'
check "scylla scope: placement on infra-skills/scope=a, tolerating the taint, one member per host" \
  q scylla-scope ScyllaCluster scope-a ".spec.datacenter.racks[0].placement == {nodeAffinity: $SCOPE_NODE_AFF,
    podAntiAffinity: {requiredDuringSchedulingIgnoredDuringExecution: [{labelSelector: {matchLabels: {\"scylla/cluster\": \"scylla\"}}, topologyKey: \"kubernetes.io/hostname\"}]},
    tolerations: $SCOPE_TOL}"
check "scylla scope: developerMode as before" q scylla-scope ScyllaCluster scope-a '.spec.developerMode == true'
check "scylla scope: no PersistentVolume, StorageClass or storage-init Job" \
  bash -c '! grep -qE "^kind: (PersistentVolume|StorageClass|Job)$" "$1"' _ "$WORK/scylla-scope.applied"
check "scylla scope: scylla-metrics Service in scope-a" q scylla-scope Service scope-a '.metadata.name == "scylla-metrics"'
check "scylla scope: the operator stays in scylla-operator (cluster-wide)" called scylla-scope "helm upgrade --install scylla-operator scylla/scylla-operator --namespace scylla-operator"
check "scylla scope: waits for 3 ready members" grep -qF "✓ ScyllaCluster ready" "$WORK/scylla-scope.out"
run scylla-scope-two "$SCYLLA_SCRIPT" "${SCOPE_SCYLLA[@]}" STUB_READY_MEMBERS=2 -- --skip-console
check "scylla scope: 2 of 3 ready members is not ready" in_err scylla-scope-two "did not report 3 ready member(s) in time"
run scylla-scope-web "$SCYLLA_SCRIPT" "${SCOPE_SCYLLA[@]}"
check "scylla scope: no cassandra-web without --skip-web either" \
  bash -c '[[ "$(cat "$1.rc")" == 0 ]] && ! grep -qE "^kind: (Deployment|Ingress)$" "$1.applied"' _ "$WORK/scylla-scope-web"
run scylla-scope-force "$SCYLLA_SCRIPT" "${SCOPE_SCYLLA[@]}" -- --force-web
check "scylla scope: --force-web deploys cassandra-web in scope-a" q scylla-scope-force Deployment scope-a '.metadata.name == "cassandra-web"'
run scylla-snap "$SCYLLA_SCRIPT" "${SCOPE_SCYLLA[@]}" -- --snapshot-now
check "scylla scope: --snapshot-now is refused with a storage class" stopped scylla-snap "--snapshot-now archives"
run scylla-scope-creds "$SCYLLA_SCRIPT" NAMESPACE_SCYLLA=scope-a SCYLLA_SCOPE=a SCYLLA_RF=3 STUB_SCYLLA_MEMBERS=3 -- --provision-credentials app
check "scylla credentials: ran" rc_is scylla-scope-creds 0
check "scylla credentials: keyspace with {'dc1': 3}" \
  called scylla-scope-creds "CREATE KEYSPACE IF NOT EXISTS app_journal WITH replication = {'class': 'NetworkTopologyStrategy', 'dc1': 3} AND TABLETS = {'enabled': false};"
check "scylla credentials: the superuser password is in no argument, and cqlsh gets it on stdin" \
  bash -c '! grep -v "^stdin: " "$1" | grep -qF stub-password && grep -qxF "stdin: stub-password" "$1"' _ "$WORK/scylla-scope-creds.calls"
check "scylla credentials: nor is the application's new password" \
  bash -c 'p=$(yq -r .stringData.CASSANDRA_PASSWORD "$2/fake/secrets.plain/app-cassandra-scope-a.secret.yaml") && [[ ${#p} -ge 20 ]] && ! grep -v "^stdin: " "$1" | grep -qF -e "$p" && grep "^stdin: " "$1" | grep -qF -e "PASSWORD = '"'"'$p'"'"'"' _ \
  "$WORK/scylla-scope-creds.calls" "$WORK/envs-scylla-scope-creds"
check "scylla credentials: secret file app-cassandra-scope-a.secret.yaml, Secret in scope-a" \
  bash -c 'f="$1/fake/secrets.plain/app-cassandra-scope-a.secret.yaml"; test -f "$f" && [[ "$(yq -r .metadata.namespace "$f")" == scope-a ]]' _ "$WORK/envs-scylla-scope-creds"
run scylla-creds "$SCYLLA_SCRIPT" -- --provision-credentials app
check "scylla credentials: default RF 1 in dc1, secret file app-cassandra.secret.yaml in default" \
  bash -c 'grep -qF "{'"'"'class'"'"': '"'"'NetworkTopologyStrategy'"'"', '"'"'dc1'"'"': 1}" "$1/scylla-creds.calls" && [[ "$(yq -r .metadata.namespace "$1/envs-scylla-creds/fake/secrets.plain/app-cassandra.secret.yaml")" == default ]]' _ "$WORK"

# --- 5b. a failed read is not "not there" -------------------------------------------------------
# For each read that decides what the script writes: a timeout and a refusal stop the run with the
# object's name; "not found" and "found" go their own ways.
K="$KAFKA_SCRIPT"
for how in timeout forbidden; do
  n="read-$how"
  run "$n-recorded" "$K" STUB_READ="get configmap kafka-cluster-id" STUB_READ_IS=$how -- --skip-operator --skip-console
  check "the recorded cluster ID cannot be read ($how) -> no Kafka CR with a new ID" \
    bash -c '[[ "$(cat "$1.rc")" != 0 ]] && grep -qF "Could not read ConfigMap kafka/kafka-cluster-id" "$1.err" && ! grep -q "^kind: Kafka$" "$1.applied"' _ "$WORK/$n-recorded"
  run "$n-current" "$K" STUB_READ="get kafka.kafka.strimzi.io kafka " STUB_READ_IS=$how STUB_RECORDED_ID=old -- --skip-operator --skip-console
  check "the Kafka CR cannot be read ($how) -> it is not applied with another ID" \
    bash -c '[[ "$(cat "$1.rc")" != 0 ]] && grep -qF "Could not read Kafka kafka/kafka" "$1.err" && ! grep -q "^kind: Kafka$" "$1.applied"' _ "$WORK/$n-current"
  for r in "get crd kafkas.kafka.strimzi.io" "get kafka.kafka.strimzi.io kafka " "get configmap kafka-cluster-id"; do
    run "$n-force" "$K" STUB_READ="$r" STUB_READ_IS=$how STUB_CLUSTER_ID=live -- --force-cleanup --skip-console
    check "--force-cleanup: ${r#get } cannot be read ($how) -> the Kafka CR is not deleted" \
      bash -c '[[ "$(cat "$1.rc")" != 0 ]] && grep -qF "Could not read" "$1.err" && ! grep -q "delete kafka" "$1.calls"' _ "$WORK/$n-force"
  done
  run "$n-list" "$K" "${SCOPE_KAFKA[@]}" STUB_HELM_LIST=$how -- --skip-console
  check "operator: the releases cannot be read ($how) -> no upgrade with a shorter watch list" \
    bash -c '[[ "$(cat "$1.rc")" != 0 ]] && grep -qF "Could not read the Helm releases in strimzi-operator" "$1.err" && ! grep -q "^helm upgrade" "$1.calls"' _ "$WORK/$n-list"
  run "$n-list-default" "$K" STUB_HELM_LIST=$how -- --skip-console
  check "operator, default mode: the releases cannot be read ($how) -> no CRD is applied, no upgrade" \
    bash -c '[[ "$(cat "$1.rc")" != 0 ]] && grep -qF "Could not read the Helm releases in" "$1.err" && ! grep -qE "^helm upgrade|^kubectl .*(apply|create)" "$1.calls"' _ "$WORK/$n-list-default"
  run "$n-strimzi" "$K" STUB_READ="get deploy strimzi-cluster-operator" STUB_READ_IS=$how -- --skip-console
  check "operator: its Deployment cannot be read ($how) -> no CRD is applied, no upgrade" \
    bash -c '[[ "$(cat "$1.rc")" != 0 ]] && grep -q "Could not read .*strimzi-cluster-operator" "$1.err" && ! grep -qE "^helm upgrade|^kubectl .*(apply|create)" "$1.calls"' _ "$WORK/$n-strimzi"
  for r in "get crd scyllaclusters.scylla.scylladb.com" "get deploy scylla-operator"; do
    run "$n-scylla-operator" "$SCYLLA_SCRIPT" STUB_DEPLOYS_FOUND=1 STUB_READ="$r" STUB_READ_IS=$how -- --skip-console
    check "scylla operator: ${r#get } cannot be read ($how) -> no upgrade" \
      bash -c '[[ "$(cat "$1.rc")" != 0 ]] && grep -q "Could not read .*${2##* }" "$1.err" && ! grep -q "^helm upgrade" "$1.calls"' _ "$WORK/$n-scylla-operator" "$r"
  done
  run "$n-values" "$K" "${SCOPE_KAFKA[@]}" STUB_HELM_LIST="$STRIMZI_RELEASE" STUB_HELM_VALUES=$how -- --skip-console
  check "operator: the release's values cannot be read ($how) -> no upgrade with a shorter watch list" \
    bash -c '[[ "$(cat "$1.rc")" != 0 ]] && grep -qF "Could not read the values of the Strimzi release" "$1.err" && ! grep -q "^helm upgrade" "$1.calls"' _ "$WORK/$n-values"
  run "$n-password" "$K" STUB_READ="get secret app-kafka-password" STUB_READ_IS=$how -- --provision-credentials app
  check "credentials: the app's password cannot be read ($how) -> no new one is written" \
    bash -c '[[ "$(cat "$1/$2.rc")" != 0 ]] && grep -qF "Could not read Secret kafka/app-kafka-password" "$1/$2.err" && ! test -e "$1/envs-$2/fake/secrets.plain/app-kafka.secret.yaml"' _ "$WORK" "$n-password"
  run "$n-superuser" "$SCYLLA_SCRIPT" STUB_READ="get secret scylla-superuser" STUB_READ_IS=$how -- --provision-credentials app
  check "scylla: the superuser's Secret cannot be read ($how) -> the password is not changed" \
    bash -c '[[ "$(cat "$1.rc")" != 0 ]] && grep -qF "Could not read Secret scylla/scylla-superuser" "$1.err" && ! grep -qF "ALTER ROLE" "$1.calls"' _ "$WORK/$n-superuser"
done
n=0
for v in '{"watchNamespaces":"scope-c"}' '{"watchNamespaces":{"scope-c":true}}' '{"watchNamespaces":false}' '{"watchNamespaces":[1]}' '[]' '"text"' '{} {}' 'no JSON'; do
  n=$((n + 1))
  run "watch-odd-$n" "$K" "${SCOPE_KAFKA[@]}" STUB_HELM_LIST="$STRIMZI_RELEASE" STUB_HELM_VALUES="$v" -- --skip-console
  check "operator: the release's values are $v -> no upgrade with a shorter watch list" \
    bash -c '[[ "$(cat "$1.rc")" != 0 ]] && grep -qF "Could not read the values of the Strimzi release" "$1.err" && ! grep -q "^helm upgrade" "$1.calls"' _ "$WORK/watch-odd-$n"
done
for v in null '{}' '{"watchNamespaces":null}' '{"watchNamespaces":[]}'; do
  n=$((n + 1))
  run "watch-none-$n" "$K" "${SCOPE_KAFKA[@]}" STUB_HELM_LIST="$STRIMZI_RELEASE" STUB_HELM_VALUES="$v" -- --skip-console
  check "operator: the release's values are $v -> no other namespaces, the upgrade goes on" \
    bash -c '[[ "$(cat "$1.rc")" == 0 ]] && grep -q "^helm upgrade" "$1.calls"' _ "$WORK/watch-none-$n"
done
run read-none "$K" STUB_READ="get kafka.kafka.strimzi.io kafka " STUB_READ_IS=absent STUB_RECORDED_ID=old -- --skip-operator --skip-console
check "no Kafka CR, an ID is recorded -> the run restores that ID" grep -qF "gives old: applying it paused to restore the ID" "$WORK/read-none.out"
run read-found "$K" STUB_CLUSTER_ID=live STUB_RECORDED_ID=live -- --skip-operator --skip-console
check "the Kafka CR has the recorded ID -> nothing is restored or recorded" \
  bash -c '[[ "$(cat "$1.rc")" == 0 ]] && ! grep -q "create configmap kafka-cluster-id" "$1.calls"' _ "$WORK/read-found"
run read-no-crd "$K" STUB_NO_KAFKA_CRD=1 STUB_READ="get kafka.kafka.strimzi.io kafka " STUB_READ_IS=absent -- --force-cleanup --skip-console
check "--force-cleanup without the Kafka CRD -> goes on" called read-no-crd "delete kafka.kafka.strimzi.io kafka"
run read-force "$K" STUB_CLUSTER_ID=live -- --force-cleanup --skip-console
check "--force-cleanup with a Kafka CR -> its ID is recorded before the CR is deleted" \
  bash -c 'a=$(grep -n "create configmap kafka-cluster-id --from-literal=clusterId=live" "$1" | head -1); b=$(grep -n "delete kafka.kafka.strimzi.io" "$1" | head -1); [[ -n "$a" && -n "$b" && "${a%%:*}" -lt "${b%%:*}" ]]' _ "$WORK/read-force.calls"
run read-no-password "$K" STUB_READ="get secret app-kafka-password" STUB_READ_IS=absent -- --provision-credentials app
check "credentials: the app has no password -> a new one" grep -qF "Generated a new password" "$WORK/read-no-password.out"
check "credentials: the app has a password -> it is kept" grep -qF "Keeping the existing password" "$WORK/kafka-credentials.out"
run read-no-superuser "$SCYLLA_SCRIPT" STUB_READ="get secret scylla-superuser" STUB_READ_IS=absent -- --provision-credentials app
check "scylla: no superuser Secret -> the default password is changed" called read-no-superuser "ALTER ROLE cassandra"
check "scylla: the superuser Secret is there -> the password stays" \
  bash -c '! grep -qF "ALTER ROLE cassandra" "$1"' _ "$WORK/scylla-creds.calls"

# --- 6. validation ------------------------------------------------------------------------------
run v-isr "$KAFKA_SCRIPT" KAFKA_REPLICAS=3 KAFKA_RF=2 KAFKA_MIN_ISR=3 KAFKA_STORAGE_CLASS=local-path
check "validation: KAFKA_MIN_ISR > KAFKA_RF stops the run" stopped v-isr "Need 1 <= KAFKA_MIN_ISR <= KAFKA_RF <= KAFKA_REPLICAS"
run v-rf "$KAFKA_SCRIPT" KAFKA_REPLICAS=2 KAFKA_RF=3 KAFKA_MIN_ISR=2 KAFKA_STORAGE_CLASS=local-path
check "validation: KAFKA_RF > KAFKA_REPLICAS stops the run" stopped v-rf "Need 1 <= KAFKA_MIN_ISR <= KAFKA_RF <= KAFKA_REPLICAS"
run v-zero "$KAFKA_SCRIPT" KAFKA_MIN_ISR=0
check "validation: KAFKA_MIN_ISR=0 stops the run" stopped v-zero "KAFKA_MIN_ISR=0: not a number from 1 to 999"
run v-class "$KAFKA_SCRIPT" KAFKA_REPLICAS=3 KAFKA_RF=3 KAFKA_MIN_ISR=2
check "validation: KAFKA_REPLICAS > 1 without KAFKA_STORAGE_CLASS stops the run" stopped v-class "KAFKA_REPLICAS=3 needs KAFKA_STORAGE_CLASS"
run v-opns "$KAFKA_SCRIPT" STRIMZI_OPERATOR_NAMESPACE=strimzi-operator
check "validation: an operator namespace without STRIMZI_WATCH_NAMESPACES stops the run" stopped v-opns "set STRIMZI_WATCH_NAMESPACES"
run v-watch "$KAFKA_SCRIPT" NAMESPACE_KAFKA=scope-a STRIMZI_OPERATOR_NAMESPACE=strimzi-operator STRIMZI_WATCH_NAMESPACES=scope-b
check "validation: a watch list without NAMESPACE_KAFKA stops the run" stopped v-watch "does not list NAMESPACE_KAFKA=scope-a"
run v-scope "$KAFKA_SCRIPT" KAFKA_SCOPE=Bad_Scope
check "validation: a malformed KAFKA_SCOPE stops the run" stopped v-scope "KAFKA_SCOPE=Bad_Scope: not a scope name"
run v-txn "$KAFKA_SCRIPT" KAFKA_TXN_PREFIX='te ob' -- --provision-credentials app
check "validation: a KAFKA_TXN_PREFIX with a space stops the run" stopped v-txn "KAFKA_TXN_PREFIX=te ob"
run v-members "$SCYLLA_SCRIPT" SCYLLA_MEMBERS=3
check "validation: SCYLLA_MEMBERS > 1 without SCYLLA_STORAGE_CLASS stops the run" stopped v-members "SCYLLA_MEMBERS=3 needs SCYLLA_STORAGE_CLASS"
run v-srf "$SCYLLA_SCRIPT" NAMESPACE_SCYLLA=scope-a SCYLLA_RF=3 STUB_SCYLLA_MEMBERS=1 -- --provision-credentials app
check "validation: SCYLLA_RF above the live member count stops the credentials run" \
  stopped v-srf "SCYLLA_RF=3 is more than the 1 member(s) of ScyllaCluster scope-a/scylla"

echo
if (( failures > 0 )); then
  echo "$failures check(s) failed (work dir: $WORK)"
  exit 1
fi
echo "all checks passed"
rm -rf "$WORK"
