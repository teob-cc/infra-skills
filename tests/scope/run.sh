#!/usr/bin/env bash
# Checks tools/k3s/scope.sh (INFRA-269 entity scopes) and the scopes check of tools/doctor.sh
# without a cluster, a Hetzner
# project or the other scripts: kubectl, helm and curl are stand-ins (stubs/), and so are
# provision-hetzner-cloud.sh, kafka.sh and scylla.sh (scope.sh calls the paths in SCOPE_PROVISION_CLOUD,
# SCOPE_KAFKA_SH and SCOPE_SCYLLA_SH). The stub cluster is a few JSON files in a state directory per
# case; the environment is a fake (envs/fake: scopes primary, beta and gamma, tenant acme), copied
# to a work directory so that reports and state never land in the repo.
#
# What it checks:
#   1. up: creates primary-1..3 one after the other through the node script, waits for them, then runs
#      kafka.sh and scylla.sh with the scope-mode variables (the Strimzi watch list holds every scope
#      namespace that exists, scope-beta and scope-primary, not gamma's) and applies the namespace and
#      its NetworkPolicies (default deny; same namespace, the scope's app namespaces, Prometheus, the
#      operators); a Ready scope node is skipped; nodes that do not come up, or keep the quarantine
#      taint, stop the run before the data layer; NODE_REGISTRATION_ALLOWLIST plays no part (scope
#      nodes register quarantined like every worker);
#   2. --dry-run runs nothing: the node script only with --dry-run, no kafka.sh or scylla.sh, no
#      kubectl write;
#   3. down: refuses while app namespaces exist (without --with-apps) and without a typed confirmation;
#      with them it deletes in reverse order (apps, Kafka topics/users, Kafka, Scylla, namespace,
#      Strimzi watch list, nodes) and exits 0; a second run (nothing left) warns and exits 0; with no
#      scope left the Strimzi release is uninstalled; --dry-run deletes nothing;
#   3b. status: pods on scope nodes that are not the scope's (DaemonSets aside), Kafka, read-only;
#   4. measure: the report (pod-to-pod and private-network rows, control plane RTT, p99) and the latency
#      gate on canned ping outputs (pass; pod p99 above 1 ms; above twice the private p99); the pods
#      are deleted when the run fails too;
#   5. doctor.sh: per scope OK, INFO (down), WARN (missing node, lingering quarantine), CRIT (a pod
#      that is not the scope's on a scope node; DaemonSet pods do not count).
#
# Usage: tests/scope/run.sh   (needs bash and jq)
# The bash -c snippets below get their values as arguments; $1 in single quotes is meant.
# shellcheck disable=SC2016
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
SCOPE_SH="$REPO/tools/k3s/scope.sh"
command -v jq >/dev/null 2>&1 || { echo "Missing: jq" >&2; exit 1; }
WORK="$(mktemp -d -t scope-test-XXXX)"
cp -R "$HERE/envs" "$WORK/envs"
export KUBECONFIG=/dev/null PATH="$HERE/stubs:$PATH" INFRA_ENVS_ROOT="$WORK/envs"
export SCOPE_PROVISION_CLOUD="$HERE/stubs/provision-cloud" SCOPE_KAFKA_SH="$HERE/stubs/kafka.sh" \
       SCOPE_SCYLLA_SH="$HERE/stubs/scylla.sh" SCOPE_POLL_INTERVAL=0 SCOPE_NODE_TIMEOUT=5
unset TEST_ALLOWLIST STUB_HELM_LIST STUB_CLOUD_NO_JOIN STUB_CLOUD_QUARANTINE STUB_HELM_RELEASE STUB_FAIL_WAIT \
      STUB_POD_MS STUB_PRIV_MS STUB_CP_MS NAMESPACE_KAFKA KAFKA_MEMORY

failures=0
ok() { echo "ok    $*"; }
fail() { echo "FAIL  $*"; failures=$((failures + 1)); }
check() { # <description> <command...>
  local d="$1"; shift
  if "$@" >/dev/null; then ok "$d"; else fail "$d"; fi
}

# --- the stub cluster ---------------------------------------------------------------------
# node <name> <scope or -> [ready=true] [quarantine=false] [ip] [private ip or -]: one Node object
node() {
  jq -nc --arg n "$1" --arg s "$2" --argjson r "${3:-true}" --argjson q "${4:-false}" --arg ip "${5:-100.64.0.99}" --arg p "${6:--}" '
    {metadata: {name: $n,
       labels: (if $s == "-" then {"node-role.kubernetes.io/control-plane": "true"}
                else {"infra-skills/scope": $s, "node-restriction.kubernetes.io/scope": $s} end),
       annotations: (if $p == "-" then {} else {"infra-skills/private-ip": $p} end)},
     spec: {taints: ((if $s == "-" then [] else [{key: "infra-skills/scope", value: $s, effect: "NoSchedule"}] end)
       + (if $q then [{key: "infra-skills/quarantine", value: "true", effect: "NoExecute"}] else [] end))},
     status: {conditions: [{type: "Ready", status: (if $r then "True" else "False" end)}],
              addresses: [{type: "InternalIP", address: $ip}]}}'
}
nsobj() { # nsobj <name> [scope]
  jq -nc --arg n "$1" --arg s "${2:-}" '{metadata: {name: $n, labels: ({"kubernetes.io/metadata.name": $n}
    + (if $s == "" then {} else {"infra-skills/scope": $s} end))}}'
}
pod() { # pod <ns> <name> <node> [owner kind]
  jq -nc --arg ns "$1" --arg n "$2" --arg node "$3" --arg o "${4:-}" '{metadata: {namespace: $ns, name: $n,
    ownerReferences: (if $o == "" then [] else [{kind: $o, apiVersion: "apps/v1", name: "x"}] end)},
    spec: {nodeName: $node}, status: {phase: "Running"}}'
}
list() { jq -sc '{apiVersion: "v1", kind: "List", items: .}'; }
CP=$(node fake - true false 100.64.0.1)
# state <name>: a new state directory with the control plane only and the namespaces of a cluster
# where scope beta is up; sets ST and LOG
state() {
  ST="$WORK/$1"; LOG="$WORK/$1.log"
  mkdir -p "$ST"; : >"$LOG"
  echo "$CP" | list >"$ST/nodes.json"
  { nsobj default; nsobj kube-system; nsobj scope-beta beta; } | list >"$ST/ns.json"
}
add_nodes() { jq -c --argjson add "$(cat | jq -sc .)" '.items += $add' "$ST/nodes.json" >"$ST/t" && mv "$ST/t" "$ST/nodes.json"; }
add_ns() { jq -c --argjson add "$(cat | jq -sc .)" '.items += $add' "$ST/ns.json" >"$ST/t" && mv "$ST/t" "$ST/ns.json"; }
# scope <name> <args...>: run scope.sh fake primary <args> in state <name>; rc in $WORK/<name>.rc
scope() {
  local name=$1 rc=0; shift
  STUB_STATE="$WORK/$name" STUB_LOG="$WORK/$name.log" bash "$SCOPE_SH" fake primary "$@" \
    >"$WORK/$name.out" 2>"$WORK/$name.err" </dev/null || rc=$?
  echo "$rc" >"$WORK/$name.rc"
}
rc() { cat "$WORK/$1.rc"; }
calls() { grep -E "$2" "$WORK/$1.log" || true; }            # calls <name> <regex>: the matching log lines
line_of() { grep -nE "$2" "$WORK/$1.log" | head -1 | cut -d: -f1; }   # first log line number matching
in_order() { # in_order <name> <regex>...: each regex first matches after the previous one
  local n=$1 prev=0 l; shift
  for r in "$@"; do l=$(line_of "$n" "$r"); [[ -n "$l" ]] && (( l > prev )) || return 1; prev=$l; done
}
writes() { grep -E '^kubectl .*( apply | delete | create | label | patch | annotate | taint )' "$WORK/$1.log" || true; }

# --- 1. up ------------------------------------------------------------------------------------
state up
scope up up --yes
check "up: exits 0" bash -c '[[ "$1" == 0 ]]' _ "$(rc up)"
check "up: the node script ran once per node, in order, without --dry-run" \
  bash -c '[[ "$1" == "cloud fake --scope-worker primary-1
cloud fake --scope-worker primary-2
cloud fake --scope-worker primary-3" ]]' _ "$(calls up '^cloud ')"
check "up: kafka.sh with the scope-mode env (watch list scope-beta,scope-primary; gamma has no namespace)" \
  bash -c '[[ "$1" == "kafka.sh fake --skip-console | NAMESPACE_KAFKA=scope-primary KAFKA_SCOPE=primary KAFKA_REPLICAS=3 KAFKA_RF=3 KAFKA_MIN_ISR=2 KAFKA_STORAGE_CLASS=local-path STRIMZI_OPERATOR_NAMESPACE=strimzi-operator STRIMZI_WATCH_NAMESPACES=scope-beta,scope-primary KAFKA_MEMORY=6Gi" ]]' _ "$(calls up '^kafka.sh ')"
check "up: scylla.sh with the scope-mode env" \
  bash -c '[[ "$1" == "scylla.sh fake --skip-web | NAMESPACE_SCYLLA=scope-primary SCYLLA_SCOPE=primary SCYLLA_MEMBERS=3 SCYLLA_RF=3 SCYLLA_STORAGE_CLASS=local-path" ]]' _ "$(calls up '^scylla.sh ')"
check "up: nodes, then namespace, kafka.sh, scylla.sh, NetworkPolicies" \
  in_order up '^cloud .*primary-3' 'applied Namespace/scope-primary' '^kafka.sh ' '^scylla.sh ' 'applied NetworkPolicy/scope-default-deny-ingress'
NP=$(jq -s '[.[].items[] | select(.kind == "NetworkPolicy")]' "$WORK/up"/applied-*.json)
state strimzi
STUB_HELM_LIST='[{"name":"strimzi-cluster-operator","namespace":"kafka","status":"deployed","chart":"strimzi-kafka-operator-1.3.1"}]' scope strimzi up --yes
check "up: a Strimzi release outside strimzi-operator (kafka.sh's default Kafka) stops the run before any node" \
  bash -c '[[ "$1" != 0 ]] && grep -q "kafka/strimzi-cluster-operator" "$2" && ! grep -q "^cloud " "$3"' _ "$(rc strimzi)" "$WORK/strimzi.err" "$WORK/strimzi.log"
state strimzi-own
STUB_HELM_LIST='[{"name":"strimzi-cluster-operator","namespace":"strimzi-operator","status":"deployed","chart":"strimzi-kafka-operator-1.3.1"}]' scope strimzi-own up --yes
check "up: the scopes' own Strimzi release in strimzi-operator is fine" bash -c '[[ "$1" == 0 ]]' _ "$(rc strimzi-own)"
for how in timeout forbidden; do
  state "strimzi-$how"
  STUB_HELM_LIST=$how scope "strimzi-$how" up --yes
  check "up: the Helm releases cannot be read ($how) -> the run stops before any node" \
    bash -c '[[ "$1" != 0 ]] && grep -q "could not read the Helm releases" "$2" && ! grep -q "^cloud " "$3"' _ "$(rc "strimzi-$how")" "$WORK/strimzi-$how.err" "$WORK/strimzi-$how.log"
done
# A release counts in every state it can be left in, and behind any number of others.
for status in failed pending-install pending-upgrade pending-rollback uninstalling; do
  state "strimzi-$status"
  STUB_HELM_LIST='[{"name":"strimzi-cluster-operator","namespace":"kafka","status":"'$status'","chart":"strimzi-kafka-operator-1.3.1"}]' scope "strimzi-$status" up --yes
  check "up: a Strimzi release elsewhere that is $status stops the run before any node" \
    bash -c '[[ "$1" != 0 ]] && grep -q "kafka/strimzi-cluster-operator" "$2" && ! grep -q "^cloud " "$3"' _ "$(rc "strimzi-$status")" "$WORK/strimzi-$status.err" "$WORK/strimzi-$status.log"
done
state strimzi-many
STUB_HELM_LIST=$(jq -nc '[range(300) | {name: "app-\(.)", namespace: "apps", status: "deployed", chart: "app-1.0.0"}]
  + [{name: "strimzi-cluster-operator", namespace: "kafka", status: "deployed", chart: "strimzi-kafka-operator-1.3.1"}]') scope strimzi-many up --yes
check "up: a Strimzi release behind 300 others stops the run before any node" \
  bash -c '[[ "$1" != 0 ]] && grep -q "kafka/strimzi-cluster-operator" "$2" && ! grep -q "^cloud " "$3"' _ "$(rc strimzi-many)" "$WORK/strimzi-many.err" "$WORK/strimzi-many.log"
n=0
for bad in 'not JSON' '[{"name":"strimzi-cluster-operator","namespace":"kafka"' '{"message":"busy"}' \
  '[{"name":"strimzi-cluster-operator","namespace":"kafka","status":"deployed"}]' \
  '[{"name":"strimzi-cluster-operator","status":"deployed","chart":"strimzi-kafka-operator-1.3.1"}]'; do
  n=$((n + 1)); state "strimzi-bad$n"
  STUB_HELM_LIST=$bad scope "strimzi-bad$n" up --yes
  check "up: Helm answers $bad -> the run stops before any node" \
    bash -c '[[ "$1" != 0 ]] && grep -q "could not read the Helm releases" "$2" && ! grep -q "^cloud " "$3"' _ "$(rc "strimzi-bad$n")" "$WORK/strimzi-bad$n.err" "$WORK/strimzi-bad$n.log"
done
check "up: five NetworkPolicies in scope-primary, managed by infra-skills-scope" \
  jq -e 'length == 5 and all(.[]; .metadata.namespace == "scope-primary" and .metadata.labels["app.kubernetes.io/managed-by"] == "infra-skills-scope")' <<<"$NP"
check "up: default deny ingress selects every pod" \
  jq -e '.[] | select(.metadata.name == "scope-default-deny-ingress") | .spec == {podSelector: {}, policyTypes: ["Ingress"]}' <<<"$NP"
check "up: the scope's app namespaces (label infra-skills/scope=primary) are admitted" \
  jq -e '.[] | select(.metadata.name == "scope-allow-from-scope-apps") | .spec.ingress == [{from: [{namespaceSelector: {matchLabels: {"infra-skills/scope": "primary"}}}]}]' <<<"$NP"
check "up: Prometheus is admitted with the platform's peer (observability, app.kubernetes.io/name=prometheus)" \
  jq -e '.[] | select(.metadata.name == "scope-allow-from-prometheus") | .spec.ingress[0].from == [{namespaceSelector: {matchLabels: {"kubernetes.io/metadata.name": "observability"}}, podSelector: {matchLabels: {"app.kubernetes.io/name": "prometheus"}}}]' <<<"$NP"
check "up: the namespace carries infra-skills/scope=primary" \
  jq -e '.items[] | select(.metadata.name == "scope-primary") | .metadata.labels["infra-skills/scope"] == "primary"' "$WORK/up/ns.json"
check "up: the summary names the bootstrap address and the Scylla contact point" \
  bash -c 'grep -qF "kafka-kafka-bootstrap.scope-primary.svc.cluster.local:9093" "$1" && grep -qF "scylla-client.scope-primary.svc.cluster.local:9042" "$1"' _ "$WORK/up.err"

state skip
node primary-1 primary | add_nodes
scope skip up --yes
check "up: a node already Ready with the scope label is skipped" \
  bash -c '[[ "$1" == 0 && "$2" == "cloud fake --scope-worker primary-2
cloud fake --scope-worker primary-3" ]]' _ "$(rc skip)" "$(calls skip '^cloud ')"

state nojoin
STUB_CLOUD_NO_JOIN=1 SCOPE_NODE_TIMEOUT=0 scope nojoin up --yes
check "up: nodes that never come up stop the run before kafka.sh/scylla.sh" \
  bash -c '[[ "$1" != 0 && -z "$2" ]] && grep -q "nodes not ready" "$3"' _ "$(rc nojoin)" "$(calls nojoin '^(kafka|scylla).sh ')" "$WORK/nojoin.err"
state quarantine
STUB_CLOUD_QUARANTINE=1 SCOPE_NODE_TIMEOUT=0 scope quarantine up --yes
check "up: a lingering quarantine taint stops the run before the data layer" \
  bash -c '[[ "$1" != 0 && -z "$2" ]]' _ "$(rc quarantine)" "$(calls quarantine '^(kafka|scylla).sh ')"
state noallow
TEST_ALLOWLIST="" scope noallow up --yes
check "up: does not look at NODE_REGISTRATION_ALLOWLIST (an env without one proceeds; nodes join quarantined, the wait wants it lifted)" \
  bash -c '[[ "$1" == 0 && "$(grep -c "^cloud " "$2")" == 3 ]] && ! grep -q validatingadmissionpolicy "$2"' _ "$(rc noallow)" "$WORK/noallow.log"
state notty
scope notty up
check "up: without --yes and without a terminal it asks nobody and creates nothing" \
  bash -c '[[ "$1" != 0 && -z "$2" ]]' _ "$(rc notty)" "$(calls notty '^cloud ')"

# --- 2. dry-run ---------------------------------------------------------------------------
state dry
scope dry up --dry-run
check "dry-run: exits 0" bash -c '[[ "$1" == 0 ]]' _ "$(rc dry)"
check "dry-run: the node script runs only with --dry-run (3 times)" \
  bash -c '[[ "$(grep -c "^cloud .*--scope-worker primary-[123] --dry-run$" "$1")" == 3 && -z "$(grep "^cloud " "$1" | grep -v -- --dry-run)" ]]' _ "$WORK/dry.log"
check "dry-run: no kafka.sh, no scylla.sh, no kubectl write" \
  bash -c '[[ -z "$1" && -z "$2" ]]' _ "$(calls dry '^(kafka|scylla).sh ')" "$(writes dry)"
check "dry-run: the plan names the kafka.sh call with its env" \
  grep -qE 'dry-run: env NAMESPACE_KAFKA=scope-primary .*STRIMZI_WATCH_NAMESPACES=scope-beta,scope-primary .*kafka.sh fake --skip-console$' "$WORK/dry.out"

# --- 3. down ------------------------------------------------------------------------------
populated() { # a cluster where scope primary is up, with one app namespace
  state "$1"
  { node primary-1 primary; node primary-2 primary; node primary-3 primary; } | add_nodes
  { nsobj scope-primary primary; nsobj pekko-app primary; } | add_ns
}
populated refuse
scope refuse down --yes
check "down: refuses while an app namespace exists (no --with-apps), names it, deletes nothing" \
  bash -c '[[ "$1" != 0 && -z "$2" && -z "$3" ]] && grep -q "pekko-app" "$4"' _ "$(rc refuse)" "$(writes refuse)" "$(calls refuse '^cloud ')" "$WORK/refuse.err"
populated noconfirm
scope noconfirm down --with-apps
check "down: without --yes and without a terminal (no typed name) deletes nothing" \
  bash -c '[[ "$1" != 0 && -z "$2" && -z "$3" ]]' _ "$(rc noconfirm)" "$(writes noconfirm)" "$(calls noconfirm '^cloud ')"
populated down
scope down down --with-apps --yes
check "down: exits 0 with nothing left" bash -c '[[ "$1" == 0 ]] && grep -q "nothing of scope primary remains" "$2"' _ "$(rc down)" "$WORK/down.err"
check "down: apps, topics/users, Kafka, Scylla, namespace, Strimzi watch list, nodes, in that order" \
  in_order down 'delete namespace pekko-app' 'delete kafkatopics.kafka.strimzi.io,kafkausers' 'delete kafkas.kafka.strimzi.io,kafkanodepools' \
    'delete scyllaclusters' 'delete namespace scope-primary' '^kafka.sh ' '^cloud fake --scope-destroy primary --confirm primary$'
check "down: the Strimzi operator is re-pointed at scope-beta by a kafka.sh run for scope beta" \
  bash -c '[[ "$1" == *"NAMESPACE_KAFKA=scope-beta KAFKA_SCOPE=beta "*"STRIMZI_WATCH_NAMESPACES=scope-beta "* ]]' _ "$(calls down '^kafka.sh ')"
check "down: scope beta's kafka.sh run does not inherit primary's sizing (KAFKA_MEMORY)" \
  bash -c '[[ "$1" == *"KAFKA_MEMORY=<unset>"* ]]' _ "$(calls down '^kafka.sh ')"
scope down down --yes
check "down: a second run (nothing left) warns and exits 0" \
  bash -c '[[ "$1" == 0 ]] && grep -q "namespace scope-primary absent" "$2"' _ "$(rc down)" "$WORK/down.err"
state last
jq -c '.items |= map(select(.metadata.name != "scope-beta"))' "$ST/ns.json" >"$ST/t" && mv "$ST/t" "$ST/ns.json"
nsobj scope-primary primary | add_ns
STUB_HELM_RELEASE=1 scope last down --yes
check "down: with no scope left the scopes' Strimzi release is uninstalled, kafka.sh not run" \
  bash -c '[[ "$1" == 0 && -z "$2" ]] && grep -q "^helm -n strimzi-operator uninstall strimzi-cluster-operator" "$3"' _ "$(rc last)" "$(calls last '^kafka.sh ')" "$WORK/last.log"
populated downdry
scope downdry down --with-apps --dry-run
check "down: --dry-run deletes nothing (node script with --dry-run only, no kafka.sh, no helm uninstall)" \
  bash -c '[[ "$1" == 0 && -z "$2" && -z "$3" && -z "$4" ]] && grep -q "^cloud fake --scope-destroy primary --confirm primary --dry-run$" "$5"' _ \
    "$(rc downdry)" "$(writes downdry)" "$(calls downdry '^kafka.sh |^helm .*uninstall')" "$(grep '^cloud ' "$WORK/downdry.log" | grep -v -- --dry-run || true)" "$WORK/downdry.log"

# --- 3b. status --------------------------------------------------------------------------
state status
{ node primary-1 primary; node primary-2 primary; node primary-3 primary; } | add_nodes
nsobj scope-primary primary | add_ns
{ jq -nc '{metadata: {namespace: "scope-primary", name: "kafka-dual-role-0"}, spec: {nodeName: "primary-1"},
           status: {phase: "Running", containerStatuses: [{ready: true}]}}'
  pod default stray-0 primary-2; pod kube-system svclb-x primary-3 DaemonSet; } | list >"$ST/pods.json"
jq -n '{status: {conditions: [{type: "Ready", status: "True"}]},
  spec: {kafka: {config: {"transaction.state.log.replication.factor": 3, "transaction.state.log.min.isr": 2, "min.insync.replicas": 2}}}}' >"$ST/kafka.json"
scope status status
check "status: a pod that is not the scope's on a scope node is listed and fails the status (DaemonSet pods do not count)" \
  bash -c '[[ "$1" != 0 ]] && grep -q "FOREIGN default/stray-0 on primary-2" "$2" && ! grep -q svclb "$2"' _ "$(rc status)" "$WORK/status.err"
check "status: Kafka Ready, the transaction state log settings and the broker pods" \
  bash -c 'grep -q "Ready: True" "$1" && grep -q "transaction.state.log.min.isr=2" "$1" && grep -q "broker pods ready: 1/1" "$1"' _ "$WORK/status.err"
check "status: kafka.sh --watch health runs in scope mode, read-only" \
  bash -c '[[ "$1" == "kafka.sh fake --watch health | NAMESPACE_KAFKA=scope-primary KAFKA_SCOPE=primary "* && -z "$2" ]]' _ "$(calls status '^kafka.sh ')" "$(writes status)"

# --- 4. measure ----------------------------------------------------------------------------
measured() { # measured <name> [VAR=value ...]: scope primary up (primary-3's private IP only in its env.properties)
  local name=$1; shift
  state "$name"
  sleep 1; touch "$WORK/$name.start"   # the report's name has a one-second resolution
  { node primary-1 primary true false 100.64.0.11 10.90.0.11; node primary-2 primary true false 100.64.0.12 10.90.0.12
    node primary-3 primary true false 100.64.0.13 -; } | add_nodes
  env "$@" bash -c 'STUB_STATE="$1/$2" STUB_LOG="$1/$2.log" bash "$3" fake primary measure --duration 5s --count 5 >"$1/$2.out" 2>"$1/$2.err" </dev/null; echo $? >"$1/$2.rc"' \
    _ "$WORK" "$name" "$SCOPE_SH"
}
report_of() { find "$WORK/envs/fake/scopes/primary" -name 'measure-*.md' -newer "$WORK/$1.start" | head -1; }
measured mpass STUB_POD_MS="0.30 0.35 0.40 0.32 0.45" STUB_PRIV_MS="0.25 0.30 0.28 0.27 0.29" STUB_CP_MS="18.1 18.4 18.2 18.3 25.0"
check "measure: exits 0 and prints the gate: pass (p99 0.45 <= 1 ms and <= 2 x 0.30)" \
  bash -c '[[ "$1" == 0 ]] && grep -qx "GATE: pass -- pod RTT p99 0.450 ms <= 1 ms and <= 2x private-network p99 0.300 ms" "$2"' _ "$(rc mpass)" "$WORK/mpass.out"
R=$(report_of mpass)
check "measure: the report is written under envs/<env>/scopes/<scope>/" bash -c '[[ -f "$1" ]]' _ "$R"
check "measure: 3 pod-to-pod rows with min/avg/p99/max/loss and throughput" \
  bash -c '[[ "$(sed -n "/^## Pod to pod/,/^## Node/p" "$1" | grep -c "^| primary-")" == 3 ]] && grep -qF "| primary-1 | primary-2 | 0.300 | 0.364 | 0.450 | 0.450 | 0 | 940 |" "$1"' _ "$R"
check "measure: 3 private-network rows (primary-3's address from its env.properties)" \
  bash -c '[[ "$(sed -n "/^## Node to node/,/^## RTT/p" "$1" | grep -c "^| primary-")" == 3 ]]' _ "$R"
check "measure: RTT to the control plane, from pods and from nodes" \
  bash -c 'grep -qF "| primary-1 | pod | 18.100 |" "$1" && grep -qF "| primary-1 | node | 18.100 |" "$1" && grep -qF "(fake 100.64.0.1)" "$1"' _ "$R"
check "measure: hostNetwork pods bind iperf3 to the private address, pinned per node with the scope toleration" \
  jq -se '[.[].items[] | select(.kind == "Pod")] as $p | ($p | length) == 6
    and ($p[] | select(.metadata.name == "scope-measure-host-3") | .spec.hostNetwork and .spec.nodeName == "primary-3"
         and .spec.containers[0].command == ["iperf3", "-s", "-B", "10.90.0.13"])
    and all($p[]; .spec.tolerations == [{key: "infra-skills/scope", operator: "Equal", value: "primary", effect: "NoSchedule"}])' "$WORK/mpass"/applied-*.json
check "measure: the pods are deleted at the end" grep -q -- '-n scope-primary delete pods -l infra-skills/scope-measure=' "$WORK/mpass.log"
measured mslow STUB_POD_MS="0.8 0.9 1.6 0.9 0.9" STUB_PRIV_MS="0.25 0.30 0.28 0.27 0.29"
check "measure: gate trips when the pod p99 is above 1 ms" \
  grep -qx "GATE: consider hostNetwork on the private network (follow-up) -- pod RTT p99 1.600 ms > 1 ms > 2x private-network p99 0.300 ms" "$WORK/mslow.out"
measured mratio STUB_POD_MS="0.5 0.6 0.7 0.6 0.6" STUB_PRIV_MS="0.2 0.25 0.3 0.2 0.2"
check "measure: gate trips when the pod p99 is below 1 ms but above twice the private p99" \
  grep -qx "GATE: consider hostNetwork on the private network (follow-up) -- pod RTT p99 0.700 ms > 2x private-network p99 0.300 ms" "$WORK/mratio.out"
measured mfail STUB_FAIL_WAIT=1
check "measure: pods that never get Ready fail the run, and are deleted all the same" \
  bash -c '[[ "$1" != 0 ]] && grep -q -- "delete pods -l infra-skills/scope-measure=" "$2"' _ "$(rc mfail)" "$WORK/mfail.log"

# --- 5. doctor.sh: the scopes check ----------------------------------------------------------
doctor() { # doctor <name>: tools/doctor.sh fake --json on state <name>; the scope checks as "name status detail" lines
  STUB_STATE="$WORK/$1" STUB_LOG="$WORK/$1.log" bash "$REPO/tools/doctor.sh" fake --json 2>"$WORK/$1.err" \
    | jq -r '.checks[] | select(.check | startswith("scope")) | "\(.check) \(.status) \(.detail)"' >"$WORK/$1.doctor"
}
dline() { grep "^scope:$2 " "$WORK/$1.doctor" || true; }
state dok
{ node primary-1 primary; node primary-2 primary; node primary-3 primary; } | add_nodes
nsobj scope-primary primary | add_ns
{ pod scope-primary kafka-dual-role-0 primary-1; pod pekko-app app-0 primary-2
  pod observability node-exporter-x primary-3 DaemonSet; } | list >"$ST/pods.json"
nsobj pekko-app primary | add_ns
doctor dok
check "doctor: scope primary OK (scope and app pods, a DaemonSet pod)" bash -c '[[ "$1" == "scope:primary OK "* ]]' _ "$(dline dok primary)"
check "doctor: scope beta (no nodes) is INFO down, not a fault" bash -c '[[ "$1" == "scope:beta INFO down: "* ]]' _ "$(dline dok beta)"
check "doctor: scope gamma (NODES=2) is INFO down" bash -c '[[ "$1" == "scope:gamma INFO down: none of gamma-1, gamma-2 in the cluster" ]]' _ "$(dline dok gamma)"
state dforeign
{ node primary-1 primary; node primary-2 primary; node primary-3 primary; } | add_nodes
pod default stray-0 primary-2 | list >"$ST/pods.json"
doctor dforeign
check "doctor: a pod that is not the scope's on a scope node is CRIT" \
  bash -c '[[ "$1" == "scope:primary CRIT "*"default/stray-0 on primary-2"* ]]' _ "$(dline dforeign primary)"
state dwarn
{ node primary-1 primary; node primary-2 primary true true; } | add_nodes
doctor dwarn
check "doctor: a missing node and a lingering quarantine taint are WARN" \
  bash -c '[[ "$1" == "scope:primary WARN "*"primary-3 absent"*"primary-2 still quarantined"* ]]' _ "$(dline dwarn primary)"

echo
if (( failures > 0 )); then
  echo "$failures check(s) failed (work dir: $WORK)"
  exit 1
fi
echo "all checks passed"
[[ -n "${KEEP_WORK:-}" ]] || rm -rf "${WORK:?}"
