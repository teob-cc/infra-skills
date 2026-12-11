#!/usr/bin/env bash
# Checks tools/provision-hetzner-cloud.sh --scope-worker / --scope-destroy (INFRA-269) end to end
# against stand-ins. Nothing leaves the machine: curl is a small stateful fake of the Hetzner Cloud and
# Tailscale APIs (stubs/curl), ssh, kubectl, nc and sleep are stand-ins, tools/k3s/join-worker.sh is
# replaced by stubs/join-worker.sh in a temp copy of tools/, the environment is a fake (envs/prod, a
# bare-metal-like cluster with scopes/primary), HOME is a temp directory and every token is a fake one.
#
# What it checks:
#   1. refusals before any call: a scope with a tenant tag, a scope naming another scope's tag, a
#      tenant worker naming a scope tag, a bad node name, n > NODES, NODES > 10, a network on k3s'
#      range; an exported SCOPE_TAILSCALE_TAG is not read;
#   2. --dry-run: every API call printed (method and URL), no writing call reaches the fake, no
#      file written; also without any token;
#   3. create: the call sequence (firewall, placement group, network, server in the placement group
#      and created stopped, attach with the node's address, power on), labels, the tagged one-off key
#      revoked by id, the generated env.properties, the join (no --tenant; labels, taint, REGISTRY_HOSTS)
#      and the postinstall role;
#   4. idempotency: a second create makes no writing Hetzner call and mints no key; a second node
#      reuses the shared resources;
#   5. the tailnet policy check: a missing grant or tag owner refuses before any write, with the
#      grant to add;
#   6. a shared resource of the same name without the scope's labels is refused;
#   7. destroy of one node: remove + uninstall, server deleted, env.properties cleared, shared kept
#      while a node is left; wrong confirmation changes nothing; --scope-destroy: every node, then
#      placement group, firewall, network; destroying what is gone only warns and exits 0;
#   8. under bash -x neither the Hetzner token nor a Tailscale key reaches the output or curl's
#      command line;
#   9. shellcheck of the script finds nothing new (when shellcheck is installed).
#
# Usage: tests/scope-worker/run.sh        (needs bash, jq, ssh-keygen)
# shellcheck disable=SC2016
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
command -v jq >/dev/null 2>&1 || { echo "Missing: jq" >&2; exit 1; }
WORK="$(mktemp -d -t scope-worker-test-XXXX)"
HCLOUD_TOKEN_VALUE="hcloud-test-token-SECRETVALUE123"
API_KEY="tskey-api-kApi1CNTRL-apisecretnotreal"; API_SECRET="apisecretnotreal"
AUTH_KEY="tskey-auth-kScope1CNTRL-notrealsecret"; AUTH_SECRET="notrealsecret"; AUTH_ID="kScope1CNTRL"

failures=0
ok() { echo "ok    $*"; }
fail() { echo "FAIL  $*"; failures=$((failures + 1)); }
check() { # <description> <command...>
  local d="$1"; shift
  if "$@"; then ok "$d"; else fail "$d"; fi
}
has() { grep -qF -- "$2" "$1" 2>/dev/null; }
hasnt() { ! grep -qF -- "$2" "$1" 2>/dev/null; }
no_secret_in() { # <file...>
  ! grep -qF -e "$HCLOUD_TOKEN_VALUE" -e "$API_KEY" -e "$API_SECRET" -e "$AUTH_KEY" -e "$AUTH_SECRET" "$@" 2>/dev/null
}
writes() { # Hetzner calls of the last run that change something
  grep -vE '^GET ' "$WORK/log.hcloud" 2>/dev/null || true
}
line_of() { grep -nF -- "$2" "$1" | head -1 | cut -d: -f1; }

# A fresh world: envs, tokens, HOME with an SSH key, an empty Hetzner project and cluster, a copy of
# tools/ with join-worker.sh replaced.
reset_world() {
  rm -rf "${WORK:?}/envs" "${WORK:?}/home" "${WORK:?}/repo" "${WORK:?}/state" "${WORK:?}"/log*
  mkdir -p "$WORK/home/.ssh" "$WORK/home/.config/sops/age" "$WORK/repo/tools/k3s" "$WORK/state"
  cp -R "$HERE/envs" "$WORK/envs"
  mkdir -p "$WORK/envs/shared/secrets.plain"
  printf '%s\n' "$HCLOUD_TOKEN_VALUE" > "$WORK/envs/shared/secrets.plain/hetzner-cloud-token.txt"
  printf '%s\n' "$API_KEY" > "$WORK/envs/shared/secrets.plain/tailscale-api-key.txt"
  printf 'apiVersion: v1\nkind: Config\n' > "$WORK/envs/prod/kubeconfig.yaml"
  ssh-keygen -q -t ed25519 -N '' -C scope-test -f "$WORK/home/.ssh/id_ed25519"
  echo '# no key: sops is not used in this test' > "$WORK/home/.config/sops/age/keys.txt"
  cp "$REPO/tools/provision-common.sh" "$REPO/tools/provision-hetzner-cloud.sh" "$WORK/repo/tools/"
  cp "$HERE/stubs/join-worker.sh" "$WORK/repo/tools/k3s/join-worker.sh"
}

# run <name> [-x] <args...>: the script under test; rc in $rc, stdout+stderr in $WORK/<name>.out.
# The call logs of this run only: $WORK/log.hcloud, .tailscale, .join, .keybody, .revoked, ...
run() {
  local name="$1"; shift
  local -a trace=()
  if [[ "${1:-}" == -x ]]; then trace=(bash -x); shift; fi
  rm -f "$WORK"/log "$WORK"/log.hcloud* "$WORK"/log.tailscale "$WORK"/log.join "$WORK"/log.keybody \
    "$WORK"/log.revoked "$WORK"/log.validate "$WORK"/log.ssh "$WORK"/log.kubectl*
  rc=0
  ( cd "$WORK"
    export HOME="$WORK/home" INFRA_ENVS_ROOT="$WORK/envs" PATH="$HERE/stubs:$PATH" STUB_LOG="$WORK/log" \
      STUB_STATE="$WORK/state" STUB_HCLOUD_TOKEN="$HCLOUD_TOKEN_VALUE" STUB_AUTHKEY="$AUTH_KEY" \
      STUB_DEVICES="${STUB_DEVICES:-$HERE/fixtures/devices.json}" STUB_POLICY="${STUB_POLICY:-$HERE/fixtures/policy.json}" \
      STUB_NODE_TAG=tag:scope-primary
    unset SOPS_AGE_KEY_FILE SOPS_AGE_KEY TAILSCALE_TAG TENANT HCLOUD_TOKEN
    ${trace[@]+"${trace[@]}"} "$WORK/repo/tools/provision-hetzner-cloud.sh" "$@"
  ) >"$WORK/$name.out" 2>&1 || rc=$?
}
no_call() { [ ! -s "$WORK/log.hcloud" ] && [ ! -s "$WORK/log.tailscale" ] && [ ! -e "$WORK/log.ssh" ]; }
node_env() { echo "$WORK/envs/prod/$1/env.properties"; }
state() { jq -c "$@" "$WORK/state/hcloud.json"; }

reset_world

# --- 1. refusals before any call ----------------------------------------------------------------
echo "== 1. refused before any API call"
run tenanttag prod --scope-worker tenanttag-1 --dry-run
check "scope with SCOPE_TAILSCALE_TAG=tag:tenant-acme: exit 1 (rc $rc)" [ "$rc" = 1 ]
check "scope with a tenant tag: names the problem" has "$WORK/tenanttag.out" "is a tenant tag"
check "scope with a tenant tag: no call" no_call
run othertag prod --scope-worker othertag-1 --dry-run
check "scope othertag with tag:scope-primary: exit 1 (rc $rc)" [ "$rc" = 1 ]
check "scope with another scope's tag: names the problem" has "$WORK/othertag.out" "is another scope's tag"
check "another scope's tag: no call" no_call
run tenantscope prod --worker acme-1 --dry-run
check "tenant worker acme-1 with TAILSCALE_TAG=tag:scope-primary: exit 1 (rc $rc)" [ "$rc" = 1 ]
check "tenant worker with a scope tag: names the problem" has "$WORK/tenantscope.out" "must carry tag:tenant-acme"
check "tenant worker with a scope tag: no call" no_call
run tenantplan prod --worker acme-2 --dry-run
check "tenant worker acme-2 (regression): dry-run runs (rc $rc)" [ "$rc" = 0 ]
check "tenant worker acme-2: its server starts at once, in no placement group, no scope network" \
  bash -c 'grep -qE "HCLOUD POST https://api.hetzner.cloud/v1/servers \{.*\"start_after_create\":true" "$1" \
    && ! grep -qE "placement_group|/networks|attach_to_network|poweron" <(grep -F "[DRY-RUN]" "$1")' _ "$WORK/tenantplan.out"
check "tenant worker acme-2: labels managed-by, node, tenant only" \
  grep -qF '"labels":{"managed-by":"infra-skills","node":"acme-2","tenant":"acme"}' "$WORK/tenantplan.out"
run noindex prod --scope-worker primary --dry-run
check "--scope-worker primary (no index): exit 1" bash -c '[ "$1" = 1 ] && grep -qF "takes <scope>-<n>" "$2"' _ "$rc" "$WORK/noindex.out"
run beyond prod --scope-worker primary-4 --dry-run
check "primary-4 with NODES=3: exit 1, names NODES" bash -c '[ "$1" = 1 ] && grep -qF "has NODES=3" "$2"' _ "$rc" "$WORK/beyond.out"
run toomany prod --scope-worker toomany-1 --dry-run
check "NODES=11: exit 1, names the spread limit" bash -c '[ "$1" = 1 ] && grep -qF "at most 10 servers" "$2"' _ "$rc" "$WORK/toomany.out"
run badnet prod --scope-worker badnet-1 --dry-run
check "SCOPE_NETWORK_RANGE=10.42.0.0/16: exit 1" bash -c '[ "$1" = 1 ] && grep -qF "SCOPE_NETWORK_RANGE=10.42.0.0/16" "$2"' _ "$rc" "$WORK/badnet.out"
check "refusals: no API call at all" no_call
SCOPE_TAILSCALE_TAG=tag:tenant-evil TENANT=evil run exported prod --scope-worker primary-2 --dry-run
check "exported SCOPE_TAILSCALE_TAG=tag:tenant-evil and TENANT=evil: not read (rc $rc)" [ "$rc" = 0 ]
check "exported tag: the key request is planned with tag:scope-primary" has "$WORK/exported.out" '"tags":["tag:scope-primary"]'
check "exported tag: tag:tenant-evil appears nowhere in the plan" hasnt "$WORK/exported.out" "tag:tenant-evil"
check "exported TENANT: the join is not a tenant join" hasnt "$WORK/exported.out" "--tenant"

# --- 2. dry-run ------------------------------------------------------------------------------------
echo "== 2. --dry-run prints every call and changes nothing"
run dry prod --scope-worker primary-2 --dry-run
check "dry-run: exit 0 (rc $rc)" [ "$rc" = 0 ]
check "dry-run: no writing Hetzner call reached the fake" [ -z "$(writes)" ]
check "dry-run: GETs ran read-only (sanity)" has "$WORK/log.hcloud" "GET /servers?name=primary-2"
check "dry-run: no Tailscale key minted, revoked or device deleted" \
  bash -c '[ ! -e "$1.keybody" ] && [ ! -e "$1.revoked" ] && [ ! -e "$1.device-deletes" ]' _ "$WORK/log"
check "dry-run: only GETs and the read-only acl/validate went to Tailscale" \
  bash -c '! grep -vE "^(GET |POST /tailnet/-/acl/validate$)" "$1"' _ "$WORK/log.tailscale"
check "dry-run: no ssh, no join" bash -c '[ ! -e "$1.ssh" ] && [ ! -e "$1.join" ]' _ "$WORK/log"
check "dry-run: the node's env.properties is not written" [ ! -e "$(node_env primary-2)" ]
check "dry-run: the env.properties it would write is shown" has "$WORK/dry.out" "NODE_TAINTS=infra-skills/scope=primary:NoSchedule"
for call in "HCLOUD POST https://api.hetzner.cloud/v1/placement_groups" "HCLOUD POST https://api.hetzner.cloud/v1/networks" \
            "HCLOUD POST https://api.hetzner.cloud/v1/firewalls" "HCLOUD POST https://api.hetzner.cloud/v1/servers " \
            "/actions/attach_to_network" "/actions/poweron" "TAILSCALE POST https://api.tailscale.com/api/v2/tailnet/-/keys" \
            "TAILSCALE DELETE https://api.tailscale.com/api/v2/tailnet/-/keys/" "join-worker.sh prod primary-2 --ssh-user admin"; do
  check "dry-run plan shows: ${call}" grep -qF -- "$call" <(grep -F '[DRY-RUN]' "$WORK/dry.out")
done
check "dry-run plan: server body has placement_group and start_after_create false" \
  grep -qE 'HCLOUD POST https://api.hetzner.cloud/v1/servers \{.*"start_after_create":false.*"placement_group":' "$WORK/dry.out"
check "dry-run plan: user data shown by size only" has "$WORK/dry.out" '"user_data":"<cloud-init: '
check "dry-run: no token in the plan" no_secret_in "$WORK/dry.out"
mv "$WORK/envs/shared/secrets.plain" "$WORK/envs/shared/secrets.hidden"
run drynotoken prod --scope-worker primary-2 --dry-run
mv "$WORK/envs/shared/secrets.hidden" "$WORK/envs/shared/secrets.plain"
check "dry-run without any token: exit 0 (rc $rc)" [ "$rc" = 0 ]
check "dry-run without any token: nothing reached the fakes" no_call
check "dry-run without any token: the POSTs are still planned" \
  bash -c 'grep -qF "HCLOUD POST https://api.hetzner.cloud/v1/placement_groups" "$1" && grep -qF "HCLOUD POST https://api.hetzner.cloud/v1/servers " "$1"' _ "$WORK/drynotoken.out"

# --- 3. create -------------------------------------------------------------------------------------
echo "== 3. create primary-2"
run create prod --scope-worker primary-2
check "create: exit 0 (rc $rc)" [ "$rc" = 0 ]
expected=$'POST /ssh_keys\nPOST /firewalls\nPOST /placement_groups\nPOST /networks\nPOST /servers'
check "create: writing calls in order ssh key, firewall, placement group, network, server, attach, poweron" \
  bash -c '[ "$(sed -E "s#/servers/[0-9]+/#/servers/ID/#" <<<"$1")" = "$2" ]' _ "$(writes)" \
  "$expected"$'\nPOST /servers/ID/actions/attach_to_network\nPOST /servers/ID/actions/poweron'
pg_id="$(state '.placement_groups[0].id')"; net_id="$(state '.networks[0].id')"; fw_id="$(state '.firewalls[0].id')"
check "create: placement group prod-primary, spread, scope labels" \
  [ "$(state '.placement_groups[0] | [.name, .type, .labels]')" = '["prod-primary","spread",{"managed-by":"infra-skills","scope":"primary","env":"prod"}]' ]
check "create: network prod-primary-net 10.90.0.0/16, subnet in eu-central, scope labels" \
  [ "$(state '.networks[0] | [.name, .ip_range, .subnets[0].network_zone, .labels.scope]')" = '["prod-primary-net","10.90.0.0/16","eu-central","primary"]' ]
check "create: firewall prod-primary, inbound udp/41641 only, scope labels (no node label)" \
  [ "$(state '.firewalls[0] | [.name, (.rules | map("\(.direction) \(.protocol) \(.port)")), .labels]')" = '["prod-primary",["in udp 41641"],{"managed-by":"infra-skills","scope":"primary","env":"prod"}]' ]
body="$(grep '^POST /servers ' "$WORK/log.hcloud-bodies" | cut -d' ' -f3-)"
check "create: server body: placement group, firewall, stopped, labels with node" \
  [ "$(jq -c --argjson pg "$pg_id" --argjson fw "$fw_id" '[.placement_group == $pg, (.firewalls[0].firewall == $fw), .start_after_create, .labels]' <<<"$body")" \
    = '[true,true,false,{"managed-by":"infra-skills","scope":"primary","env":"prod","node":"primary-2"}]' ]
check "create: server cpx41 in hel1" [ "$(jq -c '[.server_type, .location]' <<<"$body")" = '["cpx41","hel1"]' ]
check "create: attached to the network as 10.90.0.12 before power on" \
  [ "$(state --argjson n "$net_id" '.servers[0].private_net')" = "[{\"network\":${net_id},\"ip\":\"10.90.0.12\"}]" ]
check "create: server running, in the placement group" [ "$(state '[.servers[0].status, .placement_groups[0].servers == [.servers[0].id]]')" = '["running",true]' ]
check "create: one key minted, tagged tag:scope-primary, single use, 1 h" \
  [ "$(jq -sc '[length, .[0].capabilities.devices.create.tags, .[0].capabilities.devices.create.reusable, .[0].expirySeconds]' "$WORK/log.keybody")" = '[1,["tag:scope-primary"],false,3600]' ]
check "create: the key revoked by id, once" [ "$(cat "$WORK/log.revoked")" = "$AUTH_ID" ]
check "create: the stale tagged device primary-2 deleted, the untagged one of the same name kept" \
  [ "$(cat "$WORK/log.device-deletes")" = 7 ]
check "create: the tailnet policy was checked (3 flows)" [ "$(wc -l < "$WORK/log.validate" | tr -d ' ')" = 3 ]
f="$(node_env primary-2)"
for kv in SCOPE=primary MASTER_VLAN_IP=100.100.0.1 MASTER_HOSTNAME=prod.example.com TAILSCALE_TAG=tag:scope-primary \
          NODE_LABELS=infra-skills/scope=primary,node-restriction.kubernetes.io/scope=primary \
          NODE_TAINTS=infra-skills/scope=primary:NoSchedule REGISTRY_HOSTS=harbor.prod.example.com \
          SCOPE_PRIVATE_IP=10.90.0.12 SSH_VIA=tailscale "EXTERNAL_IP=192.0.2." "VLAN_IP=100.100.1."; do
  check "env.properties: ${kv}" grep -q "^${kv}" "$f"
done
check "env.properties: no TENANT" bash -c '! grep -q "^TENANT=" "$1"' _ "$f"
check "join: join-worker.sh prod primary-2 --ssh-user admin --ssh-key ... --token bootstrap, no --tenant" \
  bash -c 'grep -qE "^join-worker.sh prod primary-2 --ssh-user admin( --ssh-key [^ ]+)? --token bootstrap \|" "$1" && ! grep -q -- "--tenant" "$1"' _ "$WORK/log.join"
check "join: saw the scope labels and taint, REGISTRY_HOSTS, no TENANT" \
  has "$WORK/log.join" "NODE_LABELS=infra-skills/scope=primary,node-restriction.kubernetes.io/scope=primary NODE_TAINTS=infra-skills/scope=primary:NoSchedule REGISTRY_HOSTS=harbor.prod.example.com TENANT= "
check "join: the cluster's own kubeconfig" has "$WORK/log.join" "KUBECONFIG=$WORK/envs/prod/kubeconfig.yaml"
check "create: the node carries the scope label and taint (checked after the join)" has "$WORK/create.out" "carries infra-skills/scope=primary and its NoSchedule taint"
check "postinstall: role scope-worker, the scope network address" \
  bash -c 'grep -qx "NODE_ROLE=\"scope-worker\"" "$1" && grep -qF "inet 10.90.0.12/" "$1"' _ "$WORK/log.postinstall"
check "postinstall: ufw admits the scope network 10.90.0.0/16 (scope workers only)" \
  bash -c 'grep -qx "  SCOPE_UFW_RANGE=\"10.90.0.0/16\"" "$1" && grep -qF "ufw allow from \"\$SCOPE_UFW_RANGE\"" "$1"' _ "$WORK/log.postinstall"
cp "$WORK/log.postinstall" "$WORK/scope-postinstall.sh"
check "postinstall: the rendered script parses (bash -n)" bash -n "$WORK/scope-postinstall.sh"
check "create: the cluster env.properties is untouched" bash -c 'diff -q "$1" "$2" >/dev/null' _ "$HERE/envs/prod/env.properties" "$WORK/envs/prod/env.properties"

# --- 4. idempotency --------------------------------------------------------------------------------
echo "== 4. idempotency"
run again prod --scope-worker primary-2
check "second create: exit 0 (rc $rc)" [ "$rc" = 0 ]
check "second create: no writing Hetzner call ($(writes | tr '\n' ' '))" [ -z "$(writes)" ]
check "second create: no key minted" [ ! -e "$WORK/log.keybody" ]
check "second create: still one server, one of each shared resource" \
  [ "$(state '[.servers, .placement_groups, .networks, .firewalls] | map(length)')" = '[1,1,1,1]' ]
run second prod --scope-worker primary-1
check "primary-1: exit 0 (rc $rc)" [ "$rc" = 0 ]
check "primary-1: only the server is created (no shared resource)" \
  [ "$(writes | grep -vE '^POST /servers/[0-9]+/actions/' | tr '\n' ' ')" = "POST /servers " ]
check "primary-1: in the same placement group, as 10.90.0.11" \
  [ "$(state '[(.placement_groups[0].servers | length), (.servers[] | select(.name == "primary-1") | .private_net[0].ip)]')" = '[2,"10.90.0.11"]' ]

# --- 5. tailnet policy -----------------------------------------------------------------------------
echo "== 5. tailnet policy check"
STUB_POLICY_DENY='10250' run policy prod --scope-worker primary-3
check "server -> node not granted: exit 1 (rc $rc)" [ "$rc" = 1 ]
check "server -> node not granted: names the flow and the grant to add" \
  has "$WORK/policy.out" 'Add to "grants": {"src":["tag:env-prod"],"dst":["tag:scope-primary"],"ip":["udp:8472","tcp:10250","tcp:9100"]}'
check "server -> node not granted: no writing Hetzner call, no key" bash -c '[ -z "$1" ] && [ ! -e "$2.keybody" ]' _ "$(writes)" "$WORK/log"
STUB_POLICY="$HERE/fixtures/policy-no-owner.json" run policy2 prod --scope-worker primary-3
check "tag not in tagOwners: exit 1, says what to add" \
  bash -c '[ "$1" = 1 ] && grep -qF "tag:scope-primary is not in tagOwners" "$2" && grep -qF "\"tag:scope-primary\": [\"autogroup:admin\"]" "$2"' _ "$rc" "$WORK/policy2.out"
check "tag not in tagOwners: no writing Hetzner call" [ -z "$(writes)" ]
check "primary-3 got no env.properties values from a refused run (no server)" bash -c '! grep -q "^EXTERNAL_IP=." "$1"' _ "$(node_env primary-3)"

# --- 6. a resource of the same name that is not the scope's ---------------------------------------
echo "== 6. a server or placement group of the same name that is not this scope's"
cp "$WORK/state/hcloud.json" "$WORK/state/hcloud.saved"
jq -c '.servers += [{id: 900, name: "primary-3", status: "running", labels: {"managed-by": "infra-skills", scope: "primary", env: "test", node: "primary-3"},
  public_net: {ipv4: {ip: "192.0.2.90"}, firewalls: []}, private_net: [], placement_group: null}]' "$WORK/state/hcloud.saved" > "$WORK/state/hcloud.json"
run othersenv prod --scope-worker primary-3
check "server primary-3 of env test: exit 1 (rc $rc)" [ "$rc" = 1 ]
check "server primary-3 of env test: says it is another env's and is not adopted" \
  bash -c 'grep -qF "already exists in the ops project with labels managed-by=infra-skills,scope=primary,env=test" "$1" && grep -qF "Not adopting it" "$1"' _ "$WORK/othersenv.out"
check "server primary-3 of env test: no writing call, no key, no ssh, no join" \
  bash -c '[ -z "$1" ] && [ ! -e "$2.keybody" ] && [ ! -e "$2.ssh" ] && [ ! -e "$2.join" ]' _ "$(writes)" "$WORK/log"
mv "$WORK/state/hcloud.saved" "$WORK/state/hcloud.json"
jq -c '.placement_groups[0].labels = {"managed-by": "someone-else"}' "$WORK/state/hcloud.json" > "$WORK/state/h.tmp"
cp "$WORK/state/hcloud.json" "$WORK/state/hcloud.saved"; mv "$WORK/state/h.tmp" "$WORK/state/hcloud.json"
run foreign prod --scope-worker primary-3
check "foreign placement group: exit 1, refuses to touch it" \
  bash -c '[ "$1" = 1 ] && grep -qF "placement group '"'"'prod-primary'"'"' exists without the labels" "$2"' _ "$rc" "$WORK/foreign.out"
check "foreign placement group: no server created" [ -z "$(writes | grep '^POST /servers' || true)" ]
mv "$WORK/state/hcloud.saved" "$WORK/state/hcloud.json"

# --- 6b. a tenant worker's postinstall does not admit a scope network ----------------------------
echo "== 6b. tenant worker (regression): no scope network rule"
rm -f "$WORK/log.postinstall"
run tenantcreate prod --worker acme-2 --no-join
check "tenant worker acme-2 create --no-join: exit 0 (rc $rc)" [ "$rc" = 0 ]
check "tenant worker: postinstall role tenant-worker, SCOPE_UFW_RANGE empty" \
  bash -c 'grep -qx "NODE_ROLE=\"tenant-worker\"" "$1" && grep -qx "  SCOPE_UFW_RANGE=\"\"" "$1" && ! grep -qF "10.90.0.0" "$1"' _ "$WORK/log.postinstall"
check "tenant worker: no placement group, network attach or power on" \
  bash -c '! grep -qE "placement_groups|/networks|attach_to_network|poweron" <<<"$1"' _ "$(writes)"
rm -f "$WORK/log.postinstall"
jq -c '.servers |= map(select(.name != "acme-2")) | .firewalls |= map(select(.name != "acme-2"))' "$WORK/state/hcloud.json" > "$WORK/state/h.tmp" \
  && mv "$WORK/state/h.tmp" "$WORK/state/hcloud.json"

# --- 7. destroy ------------------------------------------------------------------------------------
echo "== 7. destroy"
run wrongconfirm prod --scope-worker primary-2 --destroy --confirm primary-1
check "wrong confirmation: exit 1, nothing deleted, no removal" \
  bash -c '[ "$1" = 1 ] && [ -z "$2" ] && [ ! -e "$3.join" ]' _ "$rc" "$(writes)" "$WORK/log"
p2_id="$(state '.servers[] | select(.name == "primary-2") | .id')"
run destroy2 prod --scope-worker primary-2 --destroy --confirm primary-2
check "destroy primary-2: exit 0 (rc $rc)" [ "$rc" = 0 ]
check "destroy primary-2: join-worker.sh --remove --uninstall first" \
  grep -qE "^join-worker.sh prod primary-2 --ssh-user admin( --ssh-key [^ ]+)? --remove --uninstall " "$WORK/log.join"
check "destroy primary-2: only its server deleted (primary-1 holds the shared resources)" \
  [ "$(writes | tr '\n' ' ')" = "DELETE /servers/${p2_id} " ]
check "destroy primary-2: says the shared resources are kept" has "$WORK/destroy2.out" "servers of scope primary remain (primary-1)"
check "destroy primary-2: the node left the cluster" bash -c '! grep -qx primary-2 "$1"' _ "$WORK/state/nodes"
check "destroy primary-2: EXTERNAL_IP and VLAN_IP cleared, scope keys kept" \
  bash -c 'grep -qx "EXTERNAL_IP=" "$1" && grep -qx "VLAN_IP=" "$1" && grep -q "^NODE_TAINTS=infra-skills/scope=primary:NoSchedule" "$1"' _ "$(node_env primary-2)"
run destroy2again prod --scope-worker primary-2 --destroy --confirm primary-2
check "destroy primary-2 again: exit 0 (rc $rc)" [ "$rc" = 0 ]
check "destroy primary-2 again: warns, deletes nothing, no removal" \
  bash -c 'grep -qF "Server '"'"'primary-2'"'"' not found" "$1" && [ -z "$2" ] && [ ! -e "$3.join" ]' _ "$WORK/destroy2again.out" "$(writes)" "$WORK/log"
p1_id="$(state '.servers[] | select(.name == "primary-1") | .id')"
run dryall prod --scope-destroy primary --dry-run
check "--scope-destroy --dry-run: exit 0, deletes nothing" bash -c '[ "$1" = 0 ] && [ -z "$2" ]' _ "$rc" "$(writes)"
check "--scope-destroy --dry-run: plans the server, then the shared resources" \
  bash -c 'grep -qF "HCLOUD DELETE https://api.hetzner.cloud/v1/servers/$2" "$1" && grep -qF "HCLOUD DELETE https://api.hetzner.cloud/v1/networks/" "$1"' _ "$WORK/dryall.out" "$p1_id"
run all prod --scope-destroy primary --confirm primary
check "--scope-destroy primary: exit 0 (rc $rc)" [ "$rc" = 0 ]
check "--scope-destroy: server, then placement group, firewall, network" \
  [ "$(writes | sed -E 's#/[0-9]+$#/ID#' | tr '\n' ' ')" = "DELETE /servers/ID DELETE /placement_groups/ID DELETE /firewalls/ID DELETE /networks/ID " ]
check "--scope-destroy: the project is empty but the shared SSH key" \
  [ "$(state '[.servers, .placement_groups, .networks, .firewalls, .ssh_keys] | map(length)')" = '[0,0,0,0,1]' ]
check "--scope-destroy: primary-1 removed with --remove --uninstall" grep -qE "^join-worker.sh prod primary-1 .*--remove --uninstall" "$WORK/log.join"
run allagain prod --scope-destroy primary --confirm primary
check "--scope-destroy again: exit 0 (rc $rc)" [ "$rc" = 0 ]
check "--scope-destroy again: warns about what is gone, deletes nothing" \
  bash -c 'grep -qF "placement group '"'"'prod-primary'"'"' not found" "$1" && grep -qF "network '"'"'prod-primary-net'"'"' not found" "$1" && [ -z "$2" ]' _ "$WORK/allagain.out" "$(writes)"

# --- 8. no secret in a trace -------------------------------------------------------------------------
echo "== 8. bash -x: no token or key in the output"
reset_world
run tracecreate -x prod --scope-worker primary-2
check "create under bash -x: exit 0 (rc $rc)" [ "$rc" = 0 ]
check "create under bash -x: the trace is on and reached the Hetzner and Tailscale calls (sanity)" \
  bash -c 'grep -q "^+" "$1" && grep -q "hcloud::api POST /placement_groups" "$1" && grep -q "without_xtrace tenant::create_server_with_key" "$1" && [ -s "$2.keybody" ]' _ "$WORK/tracecreate.out" "$WORK/log"
check "create under bash -x: no Hetzner token, API key or auth key in the output" no_secret_in "$WORK/tracecreate.out"
check "create: no secret on curl's command line" no_secret_in "$WORK/log"
run tracedestroy -x prod --scope-destroy primary --confirm primary
check "--scope-destroy under bash -x: exit 0 (rc $rc)" [ "$rc" = 0 ]
check "--scope-destroy under bash -x: no secret in the output" no_secret_in "$WORK/tracedestroy.out"
run tracedry -x prod --scope-worker primary-2 --dry-run
check "dry-run under bash -x: no secret in the output (rc $rc)" no_secret_in "$WORK/tracedry.out"

# --- 9. shellcheck -----------------------------------------------------------------------------------
echo "== 9. shellcheck"
if command -v shellcheck >/dev/null 2>&1; then
  check "shellcheck: the test's stubs are clean" shellcheck -S warning "$HERE"/stubs/* "$HERE/run.sh"
else
  echo "skip  shellcheck not installed"
fi

echo
if (( failures > 0 )); then
  echo "$failures check(s) failed. Work dir: $WORK"
  exit 1
fi
echo "All checks passed. Work dir: $WORK"
