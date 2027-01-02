#!/usr/bin/env bash
# shellcheck disable=SC2016
set -euo pipefail
# shellcheck disable=SC1091
source "$(dirname "$0")/lib.sh"
AS="$REPO/tools/k3s/ci-autoscaler.sh"
P="$WORK/envs/fake/ci-autoscaler.properties"
mkdir -p "$STUB_STATE"; : >"$STUB_LOG"
with() { # <property line>: render with it added
  cp "$P" "$WORK/saved"; echo "$1" >>"$P"
  local rc=0; "$AS" fake render || rc=$?
  cp "$WORK/saved" "$P"; return "$rc"
}

"$AS" fake render >"$WORK/both.json"
jq -s '.[0]' "$WORK/both.json" >"$WORK/manifest.json"; jq -s '.[1]' "$WORK/both.json" >"$WORK/config.json"
check "render asks no cluster" bash -c '[[ ! -s "$STUB_LOG" ]]'
check "a group per place and type, one address each" q '.groups | map(.address) == ["10.90.0.50", "10.90.0.51", "10.90.0.52", "10.90.0.53"] and (map(.name) | unique | length == 4)' "$WORK/config.json"
check "no group can have two servers" q '[.items[] | select(.kind == "Deployment") | .spec.template.spec.containers[0].command[] | select(startswith("--nodes="))] | length == 4 and all(startswith("--nodes=0:1:"))' "$WORK/manifest.json"
check "autoscaler and keeper name the same groups" bash -c '[[ "$(jq -r ".groups[].name" "$0" | sort)" == "$(jq -r ".items[] | select(.kind == \"Deployment\") | .spec.template.spec.containers[0].command[] | select(startswith(\"--nodes=\")) | split(\":\") | last" "$1" | sort)" ]]' "$WORK/config.json" "$WORK/manifest.json"
check "the first type is preferred" q '.items[] | select(.metadata.name == "cluster-autoscaler-priority-expander") | .data.priorities | test("20:\n  - \\^ci-fake-\\[0-9\\]-cpx42")' "$WORK/manifest.json"
check "the manifest sets neither replicas nor the limit: the keeper does" q '.items[] | select(.kind == "Deployment") | (.spec | has("replicas") | not) and (.spec.template.spec.containers[0].env | any(.name == "MAX_NODES_TOTAL") | not)' "$WORK/manifest.json"
check "the autoscaler cannot read Secrets through the API" q '[.items[] | .rules[]? | .resources[]] | index("secrets") == null' "$WORK/manifest.json"
check "no secret in what is rendered" bash -c '! grep -qi "privatekey\|K10" "$0"' "$WORK/both.json"
check "the peers are printed as gate commands" bash -c '[[ $("$0" fake peers | grep -c "add-peer ci-fake-[12]-[a-z0-9]* --role node --public-key [A-Za-z0-9+/]*= --address 10.90.0.5[0-3]$") -eq 4 ]]' "$AS"
refuses "an address outside the gate's network" "is not in GATE_SUBNET" with "CI_BURST_FIRST_ADDRESS=10.77.0.50"
refuses "addresses that run out of the network" "do not fit" with "CI_BURST_FIRST_ADDRESS=10.90.0.252"
refuses "more than five servers" "CI_BURST_SERVERS" with "CI_BURST_SERVERS=6"
refuses "a type named twice" "names a type twice" with 'CI_BURST_TYPES="cpx42 cpx42"'
refuses "no monthly limit" "CI_BURST_MONTHLY_LIMIT" with "CI_BURST_MONTHLY_LIMIT="
refuses "a download without a checksum" "CI_BURST_AWG_SHA256" with "CI_BURST_AWG_SHA256="
refuses "down without confirmation" "--confirm fake" "$AS" fake down
refuses "up without a token file" "No Hetzner API token" "$AS" fake up

# The first start of a server, with everything it calls replaced and its files under a directory.
BIN="$WORK/bin"; R="$WORK/root"; mkdir -p "$BIN" "$R"
cat >"$BIN/curl" <<'STUB'
#!/usr/bin/env bash
out=""; url=""
while (($#)); do case "$1" in -o) out="$2"; shift ;; http*) url="$1" ;; esac; shift; done
echo "curl $url" >>"$STUB_LOG"
case "$url" in
  */instance-id) echo 4711 ;;
  */bad) echo tampered >"$out" ;;
  https://d.example.com/*) echo binary >"$out" ;;
  https://get.k3s.io) echo 'echo "install $INSTALL_K3S_VERSION $INSTALL_K3S_EXEC" >>"$STUB_LOG"' >"$out" ;;
esac
STUB
printf '%s\n' '#!/usr/bin/env bash' 'echo "systemctl $*" >>"$STUB_LOG"' >"$BIN/systemctl"
printf '%s\n' '#!/usr/bin/env bash' 'echo ci-fake-1-cpx42-ab12' >"$BIN/hostname"
printf '%s\n' '#!/usr/bin/env bash' 'exec shasum -a 256 "$@"' >"$BIN/sha256sum"
chmod +x "$BIN"/*
SUM=$(echo binary | shasum -a 256 | cut -d' ' -f1)
first_start() { # <url of awg>
  { echo '#!/bin/bash'
    printf '%s=%q\n' ENV_NAME fake GROUP ci-fake-1-cpx42 ADDRESS 10.90.0.50 GATE_SERVER 10.90.0.1 GATE_ENDPOINT 203.0.113.7:42000 GATE_PUBLIC_KEY gatekey= \
      GATE_PARAMS "Jc = 4"$'\n'"S1 = 20" GATE_MTU 1280 PRIVATE_KEY nodekey= JOIN_TOKEN K10abc::id.secret K3S_VERSION v1.36.7+k3s1 NAT_IPS "203.0.113.7 10.0.0.2" \
      AWG_GO_URL https://d.example.com/go AWG_GO_SHA256 "$SUM" AWG_URL "$1" AWG_SHA256 "$SUM"
    cat "$REPO/tools/k3s/ci-pool/node-init.sh"; } >"$WORK/init"
  PATH="$BIN:$PATH" CI_ROOT="$R" CI_RETRY_SECONDS=0 bash "$WORK/init"
}
: >"$STUB_LOG"
check "first start" first_start https://d.example.com/awg
check "it installs the cluster's k3s version as an agent" grep -qx 'install v1.36.7+k3s1 agent' "$STUB_LOG"
check "the tunnel starts before k3s" bash -c '[[ $(grep -n "enable --now infra-ci-gate" "$STUB_LOG" | cut -d: -f1) -lt $(grep -n "^install" "$STUB_LOG" | cut -d: -f1) ]]'
check "the node registers in quarantine" grep -q 'infra-skills/quarantine=true:NoExecute' "$R/etc/rancher/k3s/config.yaml"
check "it gives the server's id as provider id" grep -q 'provider-id=hcloud://4711' "$R/etc/rancher/k3s/config.yaml"
check "the tunnel's settings are complete" bash -c 'grep -q "^S1 = 20" "$0" && grep -q "^AllowedIPs = 10.90.0.1/32" "$0"' "$R/etc/infra-ci/gate.conf"
check "the script for the tunnel is runnable bash" bash -n "$R/etc/infra-ci/gate-up"
check "every address of the API server leads to the gate" bash -c '[[ $(grep -c "OUTPUT -d .*--to-destination 10.90.0.1:6443" "$0") -eq 2 ]]' "$R/etc/infra-ci/gate-up"
check "pods cannot read the metadata service" grep -q 'PREROUTING -d 169.254.169.254/32 -j DROP' "$R/etc/infra-ci/gate-up"
check "keys and token are readable by root only" bash -c '[[ -z "$(find "$0" -type f \( -perm -040 -o -perm -004 \) ! -path "*/bin/*")" ]]' "$R/etc"
: >"$STUB_LOG"
refuses "a download with another checksum" "Wrong checksum" first_start https://d.example.com/bad
check "... and then nothing joins" bash -c '! grep -q "^install" "$STUB_LOG"'

# up and down, with a cluster, a Hetzner project and a server that are stand-ins (up/).
up() { PATH="$HERE/up:$PATH" CI_DOWN_SECONDS=0 "$AS" fake "$@" --ssh-key "$WORK/key"; }
mkdir -p "$WORK/envs/shared/secrets.plain"; echo stubtoken >"$WORK/envs/shared/secrets.plain/hetzner-cloud-token.txt"
echo '[]' >"$STUB_STATE/servers.json"; : >"$STUB_LOG"
for case in "no-policy|without quarantine" "old-flannel|flannel address is not its gate address" "no-peers|The gate has no peer for" "open|must have no inbound rule"; do
  : >"$STUB_STATE/${case%%|*}"; [[ "$case" != open* ]] || : >"$STUB_STATE/firewall"
  refuses "up: ${case%%|*}" "${case#*|}" up up
  rm -f "$STUB_STATE/${case%%|*}" "$STUB_STATE/firewall"
done
check "... and none of these changed anything" bash -c '! grep -qE "POST|DELETE|kubectl .*(apply|delete)" "$STUB_LOG"'
check "check" up check
check "... changes nothing" bash -c '! grep -qE "POST|DELETE|kubectl .*(apply|delete)" "$STUB_LOG"'
: >"$STUB_STATE/no-secret"
refuses "up: the token's Secret is refused" "Could not write Secret cluster-autoscaler/ci-autoscaler-token" up up
check "... and the token is not shown" bash -c '! "$@" 2>&1 | grep -q stubtoken' _ env PATH="$HERE/up:$PATH" CI_DOWN_SECONDS=0 "$AS" fake up --ssh-key "$WORK/key"
rm -f "$STUB_STATE/no-secret" "$STUB_STATE/firewall"; : >"$STUB_LOG"
check "up" up up
check "the firewall is made" grep -q "POST /firewalls" "$STUB_LOG"
check "the keeper gets its settings from the cluster" q '.k3sVersion == "v1.36.7+k3s1" and .natIps == ["203.0.113.7"] and .gate.server == "10.90.0.1"' "$STUB_STATE/host/config.json"
check "it gets the token as a file" grep -qx stubtoken "$STUB_STATE/host/hcloud-token"
check "the token is in no command" bash -c '! grep -q stubtoken "$STUB_LOG"'
traced() { grep -qE "^[+]+ $1" "$WORK/trace"; } # <start of a command, a pattern>
up_x() { PATH="$HERE/up:$PATH" CI_DOWN_SECONDS=0 bash -x "$AS" fake "$@" --ssh-key "$WORK/key" >"$WORK/trace" 2>&1; }
check "up with a trace" up_x up
check "... which does not show the token" bash -c '[[ -s "$0" ]] && ! grep -q stubtoken "$0"' "$WORK/trace"
check "... and goes on after the token is read" traced check_cluster
check "... after a request" traced "jq -e '.ssh_keys"
check "... after the Secret" traced apply_manifest
check "... and after the keeper's file" traced "tar -C|^[+]+ COPYFILE_DISABLE=1"
echo '[{"id":7,"name":"ci-fake-1-cpx42-aa","labels":{"infra-skills/ci-pool":"fake"}},{"id":9,"name":"other","labels":{}}]' >"$STUB_STATE/servers.json"
: >"$STUB_LOG"; check "down" up down --confirm fake
cp "$STUB_STATE/servers.json" "$WORK/servers-after"
check "down with a trace" up_x down --confirm fake
check "... which does not show the token" bash -c '[[ -s "$0" ]] && ! grep -q stubtoken "$0"' "$WORK/trace"
cp "$WORK/servers-after" "$STUB_STATE/servers.json"
check "it deletes the pool's servers and no other" q 'map(.id) == [9]' "$STUB_STATE/servers.json"
check "it stops the keeper before anything else" bash -c 'grep -m1 -E "^ssh|^DELETE|delete" "$STUB_LOG" | grep -q "^ssh.*disable"'
finish
