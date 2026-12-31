#!/usr/bin/env bash
# The bash -c snippets get their values from the environment; single quotes are meant.
# shellcheck disable=SC2016
set -euo pipefail
# shellcheck disable=SC1091
source "$(dirname "$0")/lib.sh"
B="$REPO/tools/k3s/ci-backends.sh"
SWEEP="$REPO/tools/k3s/ci-pool/sweep.sh"
SETTINGS="$WORK/envs/fake/ci-backends.properties"
OURS='{"metadata":{"labels":{"app.kubernetes.io/managed-by":"infra-skills-ci-backends"}}}'
reset() { rm -rf "$STUB_STATE"; mkdir -p "$STUB_STATE"; : >"$STUB_LOG"; }
with() { # <line> <command...>: with one more line in the settings
  local line="$1" status=0; shift
  cp "$SETTINGS" "$WORK/saved"; echo "$line" >>"$SETTINGS"
  "$@" || status=$?
  cp "$WORK/saved" "$SETTINGS"
  return "$status"
}

reset
m="$WORK/backends.json"
CI_BACKENDS_NODE=from-the-shell CI_BACKENDS_KAFKA_MEMORY=9Gi "$B" fake render >"$m"
check "render asks no cluster" test ! -s "$STUB_LOG"
check "three backends in one namespace" q '[.items[] | select(.kind == "Deployment") | .metadata.name] == ["kafka", "scylla", "postgres"] and ([.items[] | select(.kind != "Namespace") | .metadata.namespace] | unique) == ["shared-ci"]' "$m"
check "the alerts do not take the namespace for a pool" q '.items[] | select(.kind == "Namespace") | .metadata.name | startswith("ci-") | not' "$m"
check "the operator's shell does not change them" q '.items[] | select(.kind == "Deployment" and .metadata.name == "kafka") | .spec.template.spec | .nodeSelector == {"kubernetes.io/hostname": "seed"} and .containers[0].resources.limits.memory == "3Gi"' "$m"
check "by default nothing gets in or out" q '.items[] | select(.metadata.name == "closed") | .spec == {podSelector: {}, policyTypes: ["Ingress", "Egress"], ingress: [], egress: []}' "$m"
check "only the named pools get in, each backend at its one port" q '[.items[] | select(.kind == "NetworkPolicy" and .metadata.name != "closed") | .spec] | map(.ingress[0].ports) == [[{port: 19092, protocol: "TCP"}], [{port: 9042, protocol: "TCP"}], [{port: 5432, protocol: "TCP"}]] and all(.[]; (.ingress | length) == 1 and .ingress[0].from == [{namespaceSelector: {matchExpressions: [{key: "kubernetes.io/metadata.name", operator: "In", values: ["ci-acme", "ci-fixed"]}]}}])' "$m"
check "a rule selects the pod of its own backend" q '.items as $i | [$i[] | select(.kind == "Deployment")] | all(.[]; . as $d | [$i[] | select(.kind == "NetworkPolicy" and .metadata.name == $d.metadata.name)][0].spec.podSelector.matchLabels == {"app.kubernetes.io/name": $d.spec.template.metadata.labels["app.kubernetes.io/name"]})' "$m"
check "names resolve to the pods" q '[.items[] | select(.kind == "Service") | .spec.clusterIP] == ["None", "None", "None"]' "$m"
check "no Service sets an image's KAFKA_ variables, no pod has a token or the host's network" q '[.items[] | select(.kind == "Deployment") | .spec.template.spec] | all(.[]; .enableServiceLinks == false and .automountServiceAccountToken == false and (has("hostNetwork") | not))' "$m"
check "data is throw-away and has a limit" q '[.items[] | select(.kind == "Deployment") | .spec.template.spec.volumes[] | select(.name == "data")] == [range(3) | {name: "data", emptyDir: {sizeLimit: "20Gi"}}]' "$m"
check "never two pods of one backend" q '[.items[] | select(.kind == "Deployment") | .spec.strategy.type] | unique == ["Recreate"]' "$m"
check "the broker advertises the job's own address" q '.items[] | select(.kind == "Deployment" and .metadata.name == "kafka") | .spec.template.spec.containers[0].env | any(. == {name: "KAFKA_ADVERTISED_LISTENERS", value: "PLAINTEXT://127.0.0.1:19092"})' "$m"
check "Scylla gets 2 Gi less than its container: with 1 it does not start" q '.items[] | select(.kind == "Deployment" and .metadata.name == "scylla") | .spec.template.spec.containers[0] | .resources.limits.memory == "6Gi" and (.args | index("4G")) != null' "$m"
check "the clean-up runs beside each, with its own pattern" q '[.items[] | select(.kind == "Deployment") | .spec.template.spec.containers[1] | [.name, .command[4], (.env[] | select(.name == "SWEEP_PATTERN") | .value[0:6])]] == [["sweep", "kafka", "^acme-"], ["sweep", "scylla", "^acme_"], ["sweep", "postgres", "^acme_"]]' "$m"
with "CI_BACKENDS_SWEEP_NAMES=" "$B" fake render >"$WORK/nosweep.json"
check "without a pattern nothing is deleted" q '[.items[] | select(.kind == "Deployment") | .spec.template.spec.containers | length] == [2, 1, 1]' "$WORK/nosweep.json"

refuses "a pattern without an end" "must start with ^" with "CI_BACKENDS_SWEEP_NAMES='^acme_([0-9]{10})'" "$B" fake render
refuses "a pattern without the time" "must start with ^" with "CI_BACKENDS_SWEEP_TOPICS='^acme-.*\$'" "$B" fake render
refuses "a pattern with an alternative that has no time" "must start with ^" with "CI_BACKENDS_SWEEP_TOPICS='^a([0-9]{10})\$|^b\$'" "$B" fake render
refuses "a pattern whose first group is something else" "must start with ^" with "CI_BACKENDS_SWEEP_TOPICS='^(a)([0-9]{10})\$'" "$B" fake render
refuses "a pattern that is broken" "not a regular expression" with "CI_BACKENDS_SWEEP_TOPICS='^a([0-9]{10})[\$'" "$B" fake render
refuses "a clean-up that is younger than a job" "at least 3600" with "CI_BACKENDS_SWEEP_AGE=600" "$B" fake render
refuses "no pools" "CI_BACKENDS_POOLS is empty" with "CI_BACKENDS_POOLS=" "$B" fake render
refuses "a pool that is no name" "not a pool's name" with "CI_BACKENDS_POOLS=A_b" "$B" fake render
refuses "memory without a unit" "whole Gi" with "CI_BACKENDS_KAFKA_MEMORY=3" "$B" fake render
refuses "too little for Scylla" "at least 3Gi" with "CI_BACKENDS_SCYLLA_MEMORY=2Gi" "$B" fake render
refuses "more cores than Scylla has memory for" "1Gi per core" with "CI_BACKENDS_SCYLLA_CPUS=5" "$B" fake render
refuses "an unknown command" "Usage" "$B" fake start

"$B" fake up --dry-run >/dev/null
check "a dry run on an empty cluster asks about the namespace only" bash -c 'grep -q "dry-run=server" "$STUB_LOG" && [[ $(jq -r .kind "$STUB_STATE/applied.jsonl") == Namespace ]]'
reset; "$B" fake up >"$WORK/up.out"
check "up applies everything and waits for the pods" bash -c '[[ $(wc -l <"$STUB_STATE/applied.jsonl") -eq 11 ]] && grep -q " wait --for=condition=Available deployment --all" "$STUB_LOG"'
check "up says what the pool files need" grep -qF 'CI_BACKENDS="shared-ci/kafka:19092 shared-ci/scylla:9042 shared-ci/postgres:5432"' "$WORK/up.out"
reset; : >"$STUB_STATE/not-ready"
refuses "backends that do not start" "Not all backends answer" "$B" fake up
reset; echo '{"metadata":{"labels":{}}}' >"$STUB_STATE/shared-ci"
refuses "up in somebody else's namespace" "not made by this script" "$B" fake up
refuses "down of somebody else's namespace" "not made by this script" "$B" fake down
check "and nothing was changed" bash -c '! grep -qE " (apply|delete) " "$STUB_LOG"'
reset; echo "$OURS" >"$STUB_STATE/shared-ci"
"$B" fake down --dry-run >/dev/null
check "a dry run removes nothing" test -f "$STUB_STATE/shared-ci"
check "status" bash -c '"$0" fake status | grep -q "^kafka: ready"' "$B"
"$B" fake down >/dev/null
check "down removes the namespace" test ! -f "$STUB_STATE/shared-ci"
check "down again is fine" "$B" fake down
reset; : >"$STUB_STATE/down"
refuses "up without an answer from the cluster" "Cannot read namespace" "$B" fake up

# The clean-up, with stand-ins for the clients: they print $NAMES and note what they are asked to delete.
mkdir -p "$WORK/clients"
cat >"$WORK/clients/kafka-topics.sh" <<'STUB'
#!/usr/bin/env bash
[[ " $* " != *" --list "* ]] || { [[ ! -f "$STUB_STATE/down" ]] || exit 1; cat "$NAMES"; exit; }
echo "$*" >>"$STUB_LOG"; [[ ! -f "$STUB_STATE/no-delete" ]]
STUB
cat >"$WORK/clients/psql" <<'STUB'
#!/usr/bin/env bash
[[ "$*" != *pg_database* ]] || { cat "$NAMES"; exit; }
echo "$*" >>"$STUB_LOG"
STUB
cat >"$WORK/clients/cqlsh" <<'STUB'
#!/usr/bin/env bash
[[ "$*" != *system_schema* ]] || { echo; echo " [json]"; echo "-----"; sed 's/.*/ {"keyspace_name": "&"}/' "$NAMES"; echo; echo "(9 rows)"; exit; }
echo "$*" >>"$STUB_LOG"
STUB
printf '#!/usr/bin/env bash\necho 10.0.0.9\n' >"$WORK/clients/hostname"
chmod +x "$WORK/clients"/*
export NAMES="$WORK/names"
now=$(date +%s); old=$((now - 30000)); young=$((now - 20000)); future=$((now + 90000))
sweep() { # <backend> <pattern>
  PATH="$WORK/clients:$PATH" SWEEP_PATTERN="$2" SWEEP_AGE=25200 SWEEP_EVERY=0 "$SWEEP" "$1"
}
topics='^acme-[a-z-]+-([0-9]{10})-[0-9a-f]{4}(\.[a-z-]+)?$'
names='^acme_[a-z_]+_([0-9]{10})_[0-9a-f]{4}$'
reset
printf '%s\n' "acme-a-$old-00aa" "acme-a-$old-00aa.dead" "acme-a-$young-00aa" "acme-a-$future-00aa" "other-$old-00aa" "x-acme-a-$old-00aa" __consumer_offsets >"$NAMES"
sweep kafka "$topics" >"$WORK/sweep.out"
check "only old topics that match are deleted, by their whole names" bash -c 'grep -qF -- "--topic ^(acme-a-$0-00aa|acme-a-$0-00aa\\.dead)\$" "$STUB_LOG" && [[ $(wc -l <"$STUB_LOG") -eq 1 ]]' "$old"
check "it says what it did" grep -qF "sweep kafka: 7 names, 2 older than 25200s, deleted" "$WORK/sweep.out"
reset; for i in $(seq 1001 1090); do echo "acme-a-$old-$i"; done >"$NAMES"
sweep kafka "$topics" >/dev/null
check "many topics go in portions" bash -c '[[ $(wc -l <"$STUB_LOG") -eq 3 ]]'
: >"$STUB_STATE/no-delete"; refuses "a failed deletion is not hidden" "NOT ALL DELETED" sweep kafka "$topics"
: >"$STUB_STATE/down"; refuses "a broker that does not answer" "cannot list" sweep kafka "$topics"
printf '%s\n' "acme_a_${old}_00aa" "acme_b_${old}_00aa" "acme_a_${young}_00aa" system postgres >"$NAMES"
reset; sweep scylla "$names" >/dev/null
check "old keyspaces are dropped at the node's own address" bash -c 'grep -qF "10.0.0.9 -e DROP KEYSPACE IF EXISTS \"acme_a_$0_00aa\"; DROP KEYSPACE IF EXISTS \"acme_b_$0_00aa\";" "$STUB_LOG" && ! grep -q "; \$" "$STUB_LOG" && [[ $(wc -l <"$STUB_LOG") -eq 1 ]]' "$old"
reset; sweep postgres "$names" >/dev/null
check "old databases are dropped one by one" bash -c '[[ $(grep -c "DROP DATABASE IF EXISTS \"acme_[ab]_$0_00aa\" WITH (FORCE)" "$STUB_LOG") -eq 2 && $(wc -l <"$STUB_LOG") -eq 2 ]]' "$old"
echo "acme_a\"; DROP DATABASE x; --_${old}_00aa" >"$NAMES"
reset; sweep postgres '^acme_.*_([0-9]{10})_[0-9a-f]{4}$' >/dev/null
check "a name with quotes is left alone" test ! -s "$STUB_LOG"
finish
