#!/usr/bin/env bash
# shellcheck disable=SC2016
set -euo pipefail
# shellcheck disable=SC1091
source "$(dirname "$0")/lib.sh"
KEEPER="$REPO/tools/k3s/ci-pool/keeper.sh"
export PATH="$HERE/host:$PATH" KEEPER_ETC="$WORK/etc" KEEPER_VAR="$WORK/var" KEEPER_METRICS="$WORK/metrics" KEEPER_STOP_TRIES=2 KEEPER_STOP_SECONDS=0
S="$STUB_STATE" V="$KEEPER_VAR"
T0=1797508800 # 17 December 2026, 12:00 UTC
at() { export KEEPER_NOW=$((T0 + $1)); }
stamp() { jq -rn --argjson t "$((T0 + $1))" '$t | todate | sub("Z$"; "+00:00")'; }
server() { # <id> <name> <group> <created, seconds from T0> [<environment in the label>]
  jq -cn --argjson id "$1" --arg n "$2" --arg g "$3" --arg c "$(stamp "$4")" --arg e "${5:-fake}" '{id: $id, name: $n, created: $c, server_type: {name: ($g | split("-") | last)},
    labels: {"infra-skills/ci-pool": $e, "hcloud/node-group": $g}, public_net: {ipv4: {ip: "198.51.100.1"}}}'
}
node() { # <name> <provider id> <address>
  jq -cn --arg n "$1" --arg p "$2" --arg a "$3" '{metadata: {name: $n, labels: {}}, spec: {providerID: $p, taints: [{key: "infra-skills/quarantine", effect: "NoExecute"}, {key: "infra-skills/ci-pool", effect: "NoSchedule"}]},
    status: {addresses: [{type: "InternalIP", address: $a}]}}'
}
MASTER='{"metadata":{"name":"main","labels":{"node-role.kubernetes.io/control-plane":"true"}},"spec":{"providerID":"k3s://main"},"status":{"addresses":[{"type":"InternalIP","address":"10.90.0.1"}]}}'
servers() { printf '%s\n' "$@" | jq -s 'map(select(. != null))' >"$S/servers.json"; }
nodes() { printf '%s\n' "$MASTER" "$@" | jq -s . >"$S/nodes.json"; }
fresh() {
  rm -rf "$S" "$KEEPER_ETC" "$V" "$KEEPER_METRICS"; mkdir -p "$S" "$KEEPER_ETC"; : >"$STUB_LOG"
  servers; nodes; at 0
  echo 0 >"$S/tokens"; echo 0 >"$S/keys-made"; echo 1 >"$S/replicas"; echo "" >"$S/max"; echo gate-public >"$S/gate-key"
  printf 'laptop\t10.90.0.10/32\nheld-1\t10.90.0.50/32\nheld-2\t10.90.0.51/32\n' >"$S/peers"
  echo stub-token >"$KEEPER_ETC/hcloud-token"
  printf '[Interface]\nPrivateKey = gate-secret\nJc = 4\nS1 = 20\nH1 = 5-9\nListenPort = 42000\n\n[Peer]\nPublicKey = x\n' >"$WORK/gate.conf"
  jq -n --arg conf "$WORK/gate.conf" '{env: "fake", namespace: "cluster-autoscaler", deployment: "ci-autoscaler", location: "hel1", image: "ubuntu-24.04", maxServers: 2, monthlyLimit: 75,
    k3sVersion: "v1.36.7+k3s1", natIps: ["203.0.113.7"], gate: {iface: "gate0", conf: $conf, server: "10.90.0.1", endpoint: "203.0.113.7:42000", mtu: 1280},
    awg: {goUrl: "https://d.example.com/go", goSha256: "11", url: "https://d.example.com/awg", sha256: "22"},
    groups: [{name: "ci-fake-1-cpx42", type: "cpx42", address: "10.90.0.50"}, {name: "ci-fake-1-ccx23", type: "ccx23", address: "10.90.0.51"}]}' >"$KEEPER_ETC/config.json"
}
run() { "$KEEPER" run >"$WORK/out" 2>&1; }
says() { grep -qF -- "$1" "$WORK/out"; }
metric() { grep -q "^infra_ci_pool_$1{env=\"fake\"} $2\$" "$KEEPER_METRICS/ci-pool.prom"; }
peer() { grep -q "^$1	$2/32\$" "$S/peers"; }
A=ci-fake-1-cpx42
cluster() { jq -r '.stringData["cluster.json"]' "$S/secret.json" | jq -e "$1"; }

fresh
check "first run" run
check "each group has its own key and its own first-start script" cluster '[.nodeConfigs[].cloudInit | capture("PRIVATE_KEY=(?<k>.*)").k] | unique | length == 2'
check "a script is runnable bash" bash -c 'jq -r ".stringData[\"cluster.json\"]" "$STUB_STATE/secret.json" | jq -r ".nodeConfigs[].cloudInit" | bash -n'
check "it carries the gate's obfuscation settings and not the gate's key" cluster 'all(.nodeConfigs[].cloudInit; contains("Jc = 4") and contains("H1 = 5-9") and (contains("gate-secret") or contains("ListenPort") | not))'
check "servers get the environment's label" cluster 'all(.nodeConfigs[]; .serverLabels == {"infra-skills/ci-pool": "fake"})'
check "the gate knows the new keys, and only at their addresses" bash -c '[[ $(wc -l <"$STUB_STATE/peers") -eq 3 ]] && ! grep -q held "$STUB_STATE/peers"'
check "other peers of the gate stay" peer laptop 10.90.0.10
check "the autoscaler runs, with room for two servers" bash -c '[[ $(cat "$STUB_STATE/replicas") == 1 && $(cat "$STUB_STATE/max") == 3 ]]'
check "metrics are written" metric last_run_seconds "$T0"
check "no key is readable by others" bash -c '[[ -z "$(find "$KEEPER_VAR/keys" -type f \( -perm -040 -o -perm -004 \))" ]]'
at 60; run
check "a second run renews nothing" bash -c '[[ $(cat "$STUB_STATE/tokens") == 1 && $(cat "$STUB_STATE/keys-made") == 2 ]]'

at 3600
servers "$(server 7 $A-aa $A 3000)"; nodes "$(node $A-aa hcloud://7 10.90.0.50)"
check "a server of ours joins" run
check "its quarantine is lifted, its pool taint stays" q '.[1].spec.taints | map(.key) == ["infra-skills/ci-pool"]' "$S/nodes.json"
servers "$(server 7 $A-aa $A 3000)" "$(server 8 other-aa x-cpx42 0 prod)"; nodes "$(node $A-aa hcloud://8 10.90.0.50)"
check "the provider id of somebody else's server: a problem" bash -c '! "$0" run' "$KEEPER"
check "... and it stays in quarantine" q '.[1].spec.taints | length == 2' "$S/nodes.json"
nodes "$(node $A-aa hcloud://7 10.90.0.51)"; run || true
check "wrong address: it stays in quarantine" q '.[1].spec.taints | length == 2' "$S/nodes.json"
nodes "$(node $A-aa hcloud://7 10.90.0.50)" "$(node $A-zz hcloud://99 10.90.0.51)" "$(node $A-yy k3s://x 10.90.0.51)" "$(node gpu hcloud://98 10.90.0.60)"; run || true
check "a node whose server is gone is deleted" q 'map(.metadata.name) | index("ci-fake-1-cpx42-zz") == null' "$S/nodes.json"
check "nodes that are not the pool's are left alone" q 'map(.metadata.name) | index("gpu") != null and index("main") != null' "$S/nodes.json"
check "a name without a server never leaves quarantine" q '.[] | select(.metadata.name == "ci-fake-1-cpx42-yy") | .spec.taints | length == 2' "$S/nodes.json"

fresh; run
servers "$(server 7 $A-aa $A 0)" "$(server 9 other-aa x-cpx42 -90000 prod)"; nodes; at 1200; run
check "a server without a node gets time" metric servers_without_node 1
at 1900; run
check "after half an hour it is deleted" q 'map(.id) == [9]' "$S/servers.json"
check "a server with another environment's label is never touched" bash -c '! grep -q "DELETE /servers/9" "$STUB_LOG"'
servers "$(server 7 $A-aa $A 0)"; : >"$S/sticky"
check "a server that cannot be deleted is a problem" bash -c '! "$0" run' "$KEEPER"
check "... which the metrics show" metric problems 1

fresh; run; at 80000
servers "$(server 7 $A-aa $A 79000)"; nodes "$(node $A-aa hcloud://7 10.90.0.50)"; run
at 86500; run
check "a day later the join token is new" bash -c '[[ $(cat "$STUB_STATE/tokens") == 2 ]]'
check "a running server keeps its key" peer public-1 10.90.0.50
check "a free group has a new one" peer public-3 10.90.0.51
at 86560; run
check "a running server does not make it renew every minute" bash -c '[[ $(cat "$STUB_STATE/tokens") == 2 ]]'
servers; nodes; at 87000; run
check "its key is renewed when it is gone" peer public-4 10.90.0.50

fresh; run; at 86500
server 7 $A-aa $A 86490 | jq -s . >"$S/rent"; run
check "a server rented while the autoscaler was stopping keeps its key" peer public-1 10.90.0.50
fresh; run; at 86500; : >"$S/no-stop"
check "an autoscaler that does not stop is a problem" bash -c '! "$0" run' "$KEEPER"
check "... and no key changes under it" bash -c '[[ $(cat "$STUB_STATE/keys-made") == 2 ]]'
rm "$S/no-stop"; run
check "... and the next run puts it right" bash -c '[[ $(cat "$STUB_STATE/replicas") == 1 && $(cat "$STUB_STATE/tokens") == 2 ]]'

fresh; : >"$S/no-secret"
check "node settings that the API server refuses are a problem" bash -c '! "$0" run >"$1" 2>&1' "$KEEPER" "$WORK/out"
check "... which names the Secret" says "Secret cluster-autoscaler/ci-autoscaler-nodes"
check "... and shows no key or join token" bash -c '! grep -qE "PRIVATE_KEY|JOIN_TOKEN|the patch" "$0"' "$WORK/out"
rm "$S/no-secret"; run
check "... and the next run puts it right" test -s "$S/secret.json"

# With a trace: no key, no join token, no API token, and the trace goes on after each of them.
traced() { grep -qE "^[+]+ $1" "$WORK/out"; } # <start of a command, a pattern>
fresh
check "a run with a trace" bash -c 'bash -x "$0" run >"$1" 2>&1' "$KEEPER" "$WORK/out"
check "... which shows no API token" bash -c '[[ -s "$0" ]] && ! grep -q stub-token "$0"' "$WORK/out"
check "... no join token" bash -c '[[ -s "$0" ]] && ! grep -q "K10abc" "$0"' "$WORK/out"
check "... no key of a server and none of the gate" bash -c '[[ -s "$0" ]] && ! grep -qE "private-[0-9]|gate-secret" "$0"' "$WORK/out"
check "... goes on after a request" traced "\\[\\[ 200 == 200"
check "... after the join token" traced "cp $V/state.json"
check "... after the first-start script" traced "size="
check "... and its servers get the keys" cluster 'all(.nodeConfigs[].cloudInit; contains("JOIN_TOKEN=K10abc::id1.secret") and contains("PRIVATE_KEY=private-"))'

fresh; run
servers "$(server 7 $A-aa $A 0)"; nodes "$(node $A-aa hcloud://7 10.90.0.50)"; at 3700; run
check "started hours are counted whole" metric month_cost_euros 0.2
at $((3600 * 24 * 15)); servers; nodes; run
check "a new month starts at nothing" metric month_cost_euros 0
fresh; run; jq '.monthlyLimit = 3' "$KEEPER_ETC/config.json" >"$WORK/c"; cp "$WORK/c" "$KEEPER_ETC/config.json"
servers "$(server 7 $A-aa $A 0)"; nodes "$(node $A-aa hcloud://7 10.90.0.50)"; at 25000; run
check "near the limit nothing new is rented" bash -c '[[ $(cat "$STUB_STATE/max") == 1 && $(cat "$STUB_STATE/replicas") == 1 ]]'
check "... and what runs goes on" q 'length == 1' "$S/servers.json"
check "... and the metrics say so" metric budget_stop 1

fresh; run; : >"$KEEPER_ETC/paused"; run
check "paused: the autoscaler is stopped" bash -c '[[ $(cat "$STUB_STATE/replicas") == 0 ]]'
fresh; run; nodes "$(node $A-aa hcloud://7 10.90.0.50)"; : >"$S/api-down"; at 60; : >"$STUB_LOG"
check "no answer from Hetzner: the run fails" bash -c '! "$0" run' "$KEEPER"
check "... and changes nothing" bash -c '! grep -qE "kubectl (delete|taint)|scale|DELETE" "$STUB_LOG"'
finish
