#!/usr/bin/env bash
# Checks tools/gate/gate.sh (docs/GATE.md) without a host: ssh, rsync and sops are stand-ins
# (stubs/), the tools of the host are stand-ins too (hoststubs/), and the environments are fakes
# (envs/, copied to a temporary directory for every run). Nothing leaves the machine and no real
# key is read or made, except the throw-away pair "init" makes with openssl.
#
# What it checks:
#   1. render: every peer with its one address, the firewall table, the unit, the routes, and that
#      it reads no secret and contacts nothing;
#   2. the gate's settings come from env.properties only, and values that do not fit are refused;
#   3. a peers file with a mistake is refused before anything is sent;
#   4. add-peer and remove-peer: one peer changes, the others stay as they were, the same call
#      again changes nothing, and a refused call leaves the file as it was;
#   5. init: the key pair, the obfuscation settings, no plaintext left behind, no key printed;
#   6. what goes to the host: the ssh command line is "bash -s" and nothing else, the script on
#      stdin parses, the tunnel settings arrive whole, the private key is on no command line;
#   7. client-config: what each kind of peer may send to, and never a private key;
#   8. down needs the environment's name; host-setup checks the binaries on this side first;
#   9. the host scripts, run here against the stand-ins: a first "up", a second one that changes
#      nothing, a refused firewall table, what "check" finds, the unit's helper, "down";
#  10. shellcheck of the script, the stand-ins and this file (when installed).
#
# Usage: tests/gate/run.sh        (needs bash, base64, openssl, and sha256sum or shasum)
# Literal ${...} in single quotes below are code for another shell, not expansions.
# shellcheck disable=SC2016
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
TOOL="$REPO/tools/gate/gate.sh"
WORK="$(mktemp -d -t gate-test-XXXX)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/home/.ssh" "$WORK/bin"
# The tool looks for a key pair; the stand-in ssh never reads it.
: > "$WORK/home/.ssh/id_ed25519"; : > "$WORK/home/.ssh/id_ed25519.pub"
# The host scripts call sha256sum; macOS has shasum.
if ! command -v sha256sum >/dev/null 2>&1; then
  printf '#!/usr/bin/env bash\nexec shasum -a 256 "$@"\n' > "$WORK/bin/sha256sum"; chmod +x "$WORK/bin/sha256sum"
fi
export HOME="$WORK/home" INFRA_ENVS_ROOT="$WORK/envs" PATH="$HERE/stubs:$WORK/bin:$PATH" STUB_LOG="$WORK/log"
unset STUB_SSH_OUT AGE_RECIPIENTS GATE_PORT GATE_SUBNET

failures=0
ok() { echo "ok    $*"; }
fail() { echo "FAIL  $*"; failures=$((failures + 1)); }
check() { # <description> <command...>
  local d="$1"; shift
  if "$@"; then ok "$d"; else fail "$d"; fi
}
contains() { [[ "$1" == *"$2"* ]]; }
lacks() { [[ "$1" != *"$2"* ]]; }
reset_log() { rm -f "$STUB_LOG".*; : > "$STUB_LOG.ssh"; : > "$STUB_LOG.rsync"; : > "$STUB_LOG.sops"; : > "$STUB_LOG.host"; }
ssh_calls() { wc -l < "$STUB_LOG.ssh" | tr -d ' '; }
sops_calls() { wc -l < "$STUB_LOG.sops" | tr -d ' '; }
gate() { "$TOOL" "$@" 2>&1; }
pk() { printf '%s%s=' "$1" "$(printf 'A%.0s' $(seq 1 $((43 - ${#1}))))"; } # a made-up key
PRIVATE="$(pk PRIVATE)"
# A fresh copy of the fake environments, with the "encrypted" settings of fake's gate (the
# stand-in sops prints a file without its marker line as it is).
fresh_envs() {
  rm -rf "$WORK/envs"; cp -R "$HERE/envs" "$WORK/envs"
  mkdir -p "$WORK/envs/fake/secrets.sops"
  printf '[Interface]\nPrivateKey = %s\nJc = 5\nJmin = 50\nJmax = 100\nS1 = 20\nS2 = 90\nH1 = 11\nH2 = 22\nH3 = 33\nH4 = 44\n' "$PRIVATE" > "$WORK/envs/fake/secrets.sops/gate.conf"
  printf 'creation_rules:\n  - age: age1test\n' > "$WORK/.sops.yaml"
}
PEERS="$WORK/envs/fake/gate/peers"
refused() { # <description> <text the refusal must hold> <gate args...>: refused, and no host contacted
  local d="$1" want="$2" out; shift 2
  reset_log
  if out="$(gate "$@")"; then fail "$d: was not refused"; return; fi
  if [[ "$out" != *"$want"* ]]; then fail "$d: refused with another message: $out"; return; fi
  check "$d" [ "$(ssh_calls)" = 0 ]
}

# --- 1. render ----------------------------------------------------------------------------------
echo "== 1. render"
fresh_envs; reset_log
out="$(gate fake render)"
check "contacts nothing and reads no secret" [ "$(ssh_calls)$(sops_calls)" = 00 ]
check "no key and no setting of the secret in the output" lacks "$out" "$PRIVATE"
check "the header: interface, address, MTU, port" contains "$out" "interface: gate0   address: 10.90.0.1/24   mtu: 1280   port: 51900/udp"
check "routes for the peers outside the gate's network" contains "$out" "routes to peers outside 10.90.0.0/24: 10.99.0.10 10.99.0.5"
check "a peer: its key and its one address" contains "$out" $'[Peer]\n# worker1 (node)\nPublicKey = '"$(pk worker1)"$'\nAllowedIPs = 10.90.0.50/32'
check "five peers" [ "$(grep -c '^AllowedIPs = ' <<<"$out")" = 5 ]
check "no peer may send from more than one address" lacks "$(grep '^AllowedIPs = ' <<<"$out")" "/24"
check "the table is replaced, other tables are not touched" contains "$out" $'table inet infra_gate\ndelete table inet infra_gate\ntable inet infra_gate {'
check "no flush of the whole rule set" lacks "$out" "flush ruleset"
check "operators set" contains "$out" "set operators { type ipv4_addr; elements = { 10.99.0.10, 10.90.0.11 }; }"
check "nodes set" contains "$out" "set nodes { type ipv4_addr; elements = { 10.90.0.50, 10.90.0.51 }; }"
check "a node reaches the API and the ingress on the server" contains "$out" "ip saddr @nodes tcp dport { 443, 6443 } accept"
check "a node reaches flannel on the server" contains "$out" "ip saddr @nodes udp dport 8472 accept"
check "the server reaches kubelet and node exporter on a node" contains "$out" "ip daddr @nodes tcp dport { 9100, 10250 } accept"
check "a node's extra port" contains "$out" 'ip daddr 10.90.0.51 tcp dport { 9696 } accept comment "gpu"'
check "a target: its port only" contains "$out" 'ip daddr 10.99.0.5 tcp dport { 42422 } accept comment "store"'
check "a target is in no set: it reaches nothing" bash -c '[[ "$(grep "set " <<<"$1")" != *10.99.0.5* ]]' _ "$out"
check "what a peer may not reach is dropped" contains "$out" $'icmp type echo-request limit rate 5/second accept\n\t\tcounter drop'
check "nodes reach each other for flannel only" contains "$out" "ip saddr @nodes ip daddr @nodes udp dport 8472 accept"
check "operators reach nodes through the server" contains "$out" "ip saddr @operators ip daddr @nodes accept"
check "nothing new leaves the tunnel for another interface" contains "$out" $'iifname "gate0" ct state established,related accept\n\t\tiifname "gate0" counter drop'
check "the unit: rules before the interface" contains "$out" $'ExecStartPre=/usr/local/lib/infra-gate/gate-apply rules\nExecStart=/usr/local/bin/amneziawg-go -f gate0\nExecStartPost=/usr/local/lib/infra-gate/gate-apply start'
check "the unit starts before the cluster" contains "$out" "Before=k3s.service k3s-agent.service"
check "the digest in the table is 16 hex characters" bash -c '[[ "$1" =~ comment\ \"digest\ [0-9a-f]{16}\" ]]' _ "$out"
d1="$(sed -n 's/.*comment "digest \([0-9a-f]*\)".*/\1/p' <<<"$out")"
check "the same files give the same digest" contains "$(gate fake render)" "digest $d1"
sed -i.bak '/^phone /d' "$PEERS"
check "other peers give another digest" lacks "$(gate fake render)" "digest $d1"
: > "$PEERS"
out="$(gate fake render)"
check "no peers: empty sets, and the table still loads the drop rules" bash -c '[[ "$1" == *"set operators { type ipv4_addr; }"* && "$1" == *"counter drop"* ]]' _ "$out"
rm -f "$PEERS"
check "no peers file: the same as an empty one" contains "$(gate fake render)" "set nodes { type ipv4_addr; }"

# --- 2. settings --------------------------------------------------------------------------------
echo "== 2. settings"
fresh_envs
out="$(GATE_PORT=1 GATE_SUBNET=10.1.0.0/24 GATE_IFACE=evil0 gate fake render)"
check "the operator's shell does not set the port, the network or the interface" contains "$out" "interface: gate0   address: 10.90.0.1/24   mtu: 1280   port: 51900/udp"
envfile="$WORK/envs/fake/env.properties"
setting() { # <description> <text of the refusal> <sed expression on env.properties>
  fresh_envs; sed -i.bak "$3" "$envfile"
  refused "$1" "$2" fake render
}
setting "no GATE_PORT: refused, there is no default port" "GATE_PORT is not set" '/^GATE_PORT=/d'
setting "no GATE_SUBNET" "GATE_SUBNET is not set" '/^GATE_SUBNET=/d'
setting "a port that is not a number" "GATE_PORT: not a port" 's/^GATE_PORT=.*/GATE_PORT=udp51900/'
setting "a port above 65535" "GATE_PORT: not a port" 's/^GATE_PORT=.*/GATE_PORT=70000/'
setting "a network that is not a /24" "GATE_SUBNET: a /24" 's|^GATE_SUBNET=.*|GATE_SUBNET=10.90.0.0/16|'
setting "a network with a number above 255" "GATE_SUBNET: a /24" 's|^GATE_SUBNET=.*|GATE_SUBNET=10.900.0.0/24|'
setting "a device network equal to the gate's" "GATE_DEVICE_SUBNET is GATE_SUBNET" 's|^GATE_DEVICE_SUBNET=.*|GATE_DEVICE_SUBNET=10.90.0.0/24|'
setting "a server address outside the network" "GATE_ADDRESS: not a host address" '$a\
GATE_ADDRESS=10.91.0.1'
setting "an MTU below 1280" "GATE_MTU: 1280 to 1420" '$a\
GATE_MTU=576'
setting "an interface name with a shell character" "GATE_IFACE:" '$a\
GATE_IFACE="g0;reboot"'
setting "an endpoint with a shell character" "GATE_ENDPOINT:" '$a\
GATE_ENDPOINT="a.example.com;id"'
fresh_envs
refused "an environment name with a path in it" "Not an environment name" ../fake render
refused "an unknown command" "Unknown command" fake destroy
refused "an unknown flag" "Unknown flag" fake render --force

# --- 3. the peers file --------------------------------------------------------------------------
echo "== 3. the peers file"
peers_line() { # <description> <text of the refusal> <line to add>
  fresh_envs; printf '%s\n' "$3" >> "$PEERS"
  refused "$1" "$2" fake up
}
peers_line "an unknown role" "operator, node or target" "x admin 10.90.0.60 $(pk x)"
peers_line "a name with a shell character" "not a peer name" "x;id operator 10.90.0.60 $(pk x)"
peers_line "a key that is not a key" "public key of x" "x operator 10.90.0.60 notakey"
peers_line "an address that is not IPv4" "is not IPv4" "x operator 10.90.0.600 $(pk x)"
peers_line "a network in place of an address" "is not IPv4" "x operator 0.0.0.0/0 $(pk x)"
peers_line "an address outside both networks" "a host address of 10.90.0.0/24 or 10.99.0.0/24" "x operator 192.0.2.99 $(pk x)"
peers_line "the server's own address" "has the server's address" "x operator 10.90.0.1 $(pk x)"
peers_line "the network's broadcast address" "a host address of" "x operator 10.90.0.255 $(pk x)"
peers_line "a node outside the gate's network" "x is a node" "x node 10.99.0.60 $(pk x)"
peers_line "a target without ports" "x is a target" "x target 10.90.0.60 $(pk x)"
peers_line "an operator with ports" "x is an operator" "x operator 10.90.0.60 $(pk x) tcp/22"
peers_line "ports that are not ports" "ports of x" "x target 10.90.0.60 $(pk x) tcp/22;udp/53"
peers_line "a protocol that is neither tcp nor udp" "ports of x" "x target 10.90.0.60 $(pk x) sctp/22"
peers_line "a sixth field" "more than five fields" "x target 10.90.0.60 $(pk x) tcp/22 extra"
peers_line "a name twice" "the name worker1 is there twice" "worker1 node 10.90.0.60 $(pk x)"
peers_line "the address of another peer" "x would have the address of worker1" "x node 10.90.0.50 $(pk x)"
peers_line "the key of another peer" "x would have the key of worker1" "x node 10.90.0.60 $(pk worker1)"

# --- 4. add-peer, remove-peer -------------------------------------------------------------------
echo "== 4. add-peer, remove-peer"
fresh_envs; reset_log
before="$(cat "$PEERS")"
out="$(gate fake add-peer ci-1 --role node --public-key "$(pk ci1)" --no-apply)"
check "a node gets the lowest free address from .50" contains "$(cat "$PEERS")" "ci-1 node 10.90.0.52 $(pk ci1)"
check "--no-apply contacts nothing" [ "$(ssh_calls)$(sops_calls)" = 00 ]
check "the peers that were there stay as they were, in their order" bash -c '[[ "$(grep -v "^ci-1 " "$2" | grep -v "^#" | sed "s/ *#.*//")" == "$(grep -v "^#" <<<"$1" | sed "s/ *#.*//")" ]]' _ "$before" "$PEERS"
check "the comment at the top of the file stays" contains "$(head -n 1 "$PEERS")" "# Peers of the gate of fake"
snapshot="$(cat "$PEERS")"
out="$(gate fake add-peer ci-1 --role node --public-key "$(pk ci1)" --no-apply)"
check "the same peer again changes nothing" bash -c '[[ "$(cat "$2")" == "$1" ]]' _ "$snapshot" "$PEERS"
check "... and says so" contains "$out" "ci-1 is in"
refused "the same name with another key needs --replace" "--replace takes the new ones" fake add-peer ci-1 --role node --public-key "$(pk ci1new)" --no-apply
check "... and the file is as it was" bash -c '[[ "$(cat "$2")" == "$1" ]]' _ "$snapshot" "$PEERS"
gate fake add-peer ci-1 --role node --public-key "$(pk ci1new)" --replace --no-apply >/dev/null
check "--replace: the new key, the address it had" contains "$(cat "$PEERS")" "ci-1 node 10.90.0.52 $(pk ci1new)"
check "--replace: the old key is gone" lacks "$(cat "$PEERS")" "$(pk ci1)"
snapshot="$(cat "$PEERS")"
refused "a new peer with the key of another" "ci-2 would have the key of worker1" fake add-peer ci-2 --role node --public-key "$(pk worker1)" --no-apply
refused "a new peer with the address of another" "ci-2 would have the address of gpu" fake add-peer ci-2 --role node --public-key "$(pk ci2)" --address 10.90.0.51 --no-apply
refused "--replace onto the key of another peer" "ci-1 would have the key of gpu" fake add-peer ci-1 --role node --public-key "$(pk gpu)" --replace --no-apply
refused "add-peer without a key" "needs --role and --public-key" fake add-peer ci-2 --role node --no-apply
refused "add-peer without a name" "needs the peer's name" fake add-peer --role node
check "refused calls left the file as it was" bash -c '[[ "$(cat "$2")" == "$1" ]]' _ "$snapshot" "$PEERS"
gate fake add-peer tablet --role operator --public-key "$(pk tablet)" --no-apply >/dev/null
check "an operator gets the lowest free address from .10" contains "$(cat "$PEERS")" "tablet operator 10.90.0.10 $(pk tablet)"
gate fake add-peer nas2 --role target --public-key "$(pk nas2)" --address 10.99.0.6 --ports tcp/22,udp/53 --no-apply >/dev/null
check "a target with an address of the device network and two ports" contains "$(cat "$PEERS")" "nas2 target 10.99.0.6 $(pk nas2) tcp/22,udp/53"
check "the file still reads" contains "$(gate fake render)" 'ip daddr 10.99.0.6 udp dport { 53 } accept comment "nas2"'
reset_log
gate fake remove-peer ci-1 --no-apply >/dev/null
check "remove-peer takes the peer out" lacks "$(cat "$PEERS")" "ci-1 "
check "... and no other" [ "$(grep -vc '^#' "$PEERS")" = 7 ]
out="$(gate fake remove-peer ci-1 --no-apply)"
check "a peer that is not there: nothing to do, no error" contains "$out" "ci-1 is not in"
check "remove-peer --no-apply contacts nothing" [ "$(ssh_calls)" = 0 ]
reset_log
gate fake add-peer ci-3 --role node --public-key "$(pk ci3)" >/dev/null
check "add-peer without --no-apply runs one 'up' on the host" [ "$(ssh_calls)" = 1 ]
check "... which carries the new peer" contains "$(cat "$STUB_LOG.stdin.1")" "ci-3 node 10.90.0.52 $(pk ci3)"
reset_log
gate fake remove-peer ci-3 >/dev/null
check "remove-peer runs one 'up' on the host, without the peer" bash -c '[[ "$1" = 1 && "$(cat "$2")" != *ci-3* ]]' _ "$(ssh_calls)" "$STUB_LOG.stdin.1"
rm -f "$PEERS"
gate fake add-peer first --role operator --public-key "$(pk first)" --no-apply >/dev/null
check "a first peer makes the file, with a comment that says what it is" bash -c '[[ "$(head -n 1 "$1")" == "# Peers of the gate of fake:"* && "$(tail -n 1 "$1")" == "first operator 10.90.0.10 "* ]]' _ "$PEERS"

# --- 5. init ------------------------------------------------------------------------------------
echo "== 5. init"
fresh_envs
refused "init on a gate that has a key" "--rotate-key if that is meant" fake init
secret_of() { # <env>: the settings as the stand-in sops gives them back
  sops --decrypt --input-type binary --output-type binary "$WORK/envs/$1/secrets.sops/gate.conf"
}
reset_log
out="$(gate other init)"
pub="$(tail -n 1 <<<"$out")"
sec="$(secret_of other)"
priv="$(sed -n 's/^PrivateKey = //p' <<<"$sec")"
check "a key pair: 32 bytes each" bash -c '[[ "$1" =~ ^[A-Za-z0-9+/]{43}=$ && "$2" =~ ^[A-Za-z0-9+/]{43}=$ && "$1" != "$2" ]]' _ "$priv" "$pub"
check "the public key is in gate/server.pub" [ "$(cat "$WORK/envs/other/gate/server.pub")" = "$pub" ]
check "the private key is not printed" lacks "$out" "$priv"
check "no plaintext stays behind" [ ! -e "$WORK/envs/other/secrets.plain/gate.conf" ]
check "encrypted with the envs repo's rules, as a binary file" contains "$(cat "$STUB_LOG.sops")" "--encrypt --input-type binary --output-type binary --config $WORK/.sops.yaml"
check "nine obfuscation settings" [ "$(grep -cE '^(Jc|Jmin|Jmax|S1|S2|H1|H2|H3|H4) = [0-9]+$' <<<"$sec")" = 9 ]
check "S1 + 56 is not S2, and the four headers differ" bash -c '
  v() { sed -n "s/^$1 = //p" <<<"$sec"; }; sec="$1"
  (( $(v S1) + 56 != $(v S2) )) && [[ "$(printf "%s\n" "$(v H1)" "$(v H2)" "$(v H3)" "$(v H4)" | sort -u | wc -l | tr -d " ")" = 4 ]]' _ "$sec"
check "the public key belongs to the private key" bash -c '
  # the public half, computed again from the stored private key
  der="$( { printf "\x30\x2e\x02\x01\x00\x30\x05\x06\x03\x2b\x65\x6e\x04\x22\x04\x20"; printf %s "$1" | base64 -d; } | openssl pkey -inform DER -pubout -outform DER | tail -c 32 | base64)"
  [[ "$der" == "$2" ]]' _ "$priv" "$pub"
refused "init again" "--rotate-key if that is meant" other init
gate other init --rotate-key >/dev/null
sec2="$(secret_of other)"
check "--rotate-key: another key" bash -c '[[ "$(sed -n "s/^PrivateKey = //p" <<<"$1")" != "$2" ]]' _ "$sec2" "$priv"
check "--rotate-key: the obfuscation settings stay" [ "$(grep -v '^PrivateKey' <<<"$sec2")" = "$(grep -v '^PrivateKey' <<<"$sec")" ]
rm -f "$WORK/envs/other/secrets.sops/gate.conf"
refused "--params-from an environment without a gate" "--params-from: no " other init --params-from nowhere
gate other init --params-from fake >/dev/null
sec3="$(secret_of other)"
check "--params-from: the other gate's obfuscation settings" contains "$sec3" $'Jc = 5\nJmin = 50\nJmax = 100\nS1 = 20\nS2 = 90\nH1 = 11\nH2 = 22\nH3 = 33\nH4 = 44'
check "--params-from: a key of its own" lacks "$sec3" "$PRIVATE"
refused "--rotate-key with --params-from" "does not go with it" fake init --rotate-key --params-from other
# In a repository that does not ignore secrets.plain, nothing is written.
fresh_envs; rm -f "$WORK/envs/other/secrets.sops/gate.conf"
git -C "$WORK/envs" init -q
refused "secrets.plain not ignored by git: refused" "is not git-ignored" other init
check "... and nothing written" bash -c '[ ! -e "$1/secrets.plain/gate.conf" ] && [ ! -e "$1/secrets.sops/gate.conf" ]' _ "$WORK/envs/other"
rm -rf "$WORK/envs/.git"
printf 'not a key file\nPrivateKey = %s\n' "$PRIVATE" > "$WORK/envs/fake/secrets.sops/gate.conf"
refused "a secret with a line that is not a setting" "neither the key nor an obfuscation setting" fake up

# --- 6. what goes to the host -------------------------------------------------------------------
echo "== 6. what goes to the host"
fresh_envs; reset_log
gate fake up >/dev/null
check "one ssh call" [ "$(ssh_calls)" = 1 ]
check "to root at the environment's address, running bash -s and nothing else" [ "$(cat "$STUB_LOG.ssh")" = "root@192.0.2.10 | bash -s" ]
check "the private key is not on the command line" lacks "$(cat "$STUB_LOG.ssh")" "$PRIVATE"
check "the script on stdin parses" bash -n "$STUB_LOG.stdin.1"
prelude="$(sed '/^set -euo pipefail$/,$d' "$STUB_LOG.stdin.1")"
value() { (eval "$prelude"; printf '%s' "${!1}"); }
conf="$(value CONF_B64 | base64 -d)"
check "the tunnel settings: key, obfuscation, port" contains "$conf" $'[Interface]\nPrivateKey = '"$PRIVATE"$'\nJc = 5\nJmin = 50\nJmax = 100\nS1 = 20\nS2 = 90\nH1 = 11\nH2 = 22\nH3 = 33\nH4 = 44\nListenPort = 51900\n'
check "the tunnel settings: five peers" [ "$(grep -c '^\[Peer\]$' <<<"$conf")" = 5 ]
check "one [Interface] section" [ "$(grep -c '^\[Interface\]$' <<<"$conf")" = 1 ]
check "the private key travels in the tunnel settings only" lacks "$(grep -v '^CONF_B64=' "$STUB_LOG.stdin.1")" "$PRIVATE"
check "the firewall table arrives as render prints it" contains "$(gate fake render)" "$(value NFT_B64 | base64 -d)"
check "the unit arrives as render prints it" contains "$(gate fake render)" "$(value UNIT_B64 | base64 -d)"
check "the interface settings for the unit's helper" [ "$(value ENV_B64 | base64 -d)" = $'IFACE=gate0\nADDRESS=10.90.0.1/24\nMTU=1280\nPORT=51900\nROUTES="10.99.0.10 10.99.0.5"\nROUTE_PROTO=186' ]
check "the helper parses" bash -n <(value APPLY_B64 | base64 -d)
check "the peers as the host compares them" contains "$(value PEERS_TABLE)" "gpu node 10.90.0.51 $(pk gpu)"
check "forwarding is asked for when there are nodes" [ "$(value FORWARDING)" = true ]
check "no restart unless asked" [ "$(value RESTART)" = false ]
reset_log; gate fake up --restart >/dev/null
prelude="$(sed '/^set -euo pipefail$/,$d' "$STUB_LOG.stdin.1")"
check "--restart is passed on" [ "$(value RESTART)" = true ]
reset_log; gate fake status --ssh-user admin >/dev/null
check "another login: sudo without a password" [ "$(cat "$STUB_LOG.ssh")" = "admin@192.0.2.10 | sudo -n bash -s" ]
check "status sends no secret" [ "$(sops_calls)" = 0 ] && lacks "$(cat "$STUB_LOG.stdin.1")" "$PRIVATE"
reset_log; gate fake check --ssh-host 198.51.100.7 >/dev/null
check "--ssh-host" [ "$(cat "$STUB_LOG.ssh")" = "root@198.51.100.7 | bash -s" ]
check "check sends no secret" [ "$(sops_calls)" = 0 ] && lacks "$(cat "$STUB_LOG.stdin.1")" "$PRIVATE"
refused "--ssh-host with an option in it" "Not a host address" fake status --ssh-host "-oProxyCommand=id"
refused "--ssh-user with a shell character" "not a login name" fake status --ssh-user 'a;id'
sed -i.bak '/ node /d' "$PEERS"
reset_log; gate fake up >/dev/null
prelude="$(sed '/^set -euo pipefail$/,$d' "$STUB_LOG.stdin.1")"
check "no nodes: forwarding is not asked for" [ "$(value FORWARDING)" = false ]

# --- 7. client-config ---------------------------------------------------------------------------
echo "== 7. client-config"
fresh_envs; reset_log
out="$(gate fake client-config laptop)"
check "contacts no host" [ "$(ssh_calls)" = 0 ]
check "no private key, a placeholder" bash -c '[[ "$1" != *"$2"* && "$1" == *"PrivateKey = <the private key of this device>"* ]]' _ "$out" "$PRIVATE"
check "the device's address and the MTU" contains "$out" $'Address = 10.99.0.10/32\nMTU = 1280'
check "the gate's obfuscation settings" contains "$out" $'Jc = 5\nJmin = 50\nJmax = 100\nS1 = 20\nS2 = 90\nH1 = 11'
check "the server's public key and where to dial" contains "$out" "PublicKey = $(pk server)"$'\nEndpoint = 192.0.2.10:51900'
check "an operator sends to the gate's network" contains "$out" $'AllowedIPs = 10.90.0.0/24\nPersistentKeepalive = 25'
check "a node also answers the device network" contains "$(gate fake client-config worker1)" "AllowedIPs = 10.90.0.0/24, 10.99.0.0/24"
check "a target answers the server only" contains "$(gate fake client-config store)" "AllowedIPs = 10.90.0.1/32"
reset_log
out="$(gate fake client-config laptop --peer-only)"
check "--peer-only: the [Peer] section alone, and no secret read" bash -c '[[ "$1" == "[Peer]"* && "$1" != *Interface* && "$2" = 0 ]]' _ "$out" "$(sops_calls)"
refused "a peer that is not in the file" "No peer nobody" fake client-config nobody
pk server > "$WORK/envs/other/gate.tmp"; mkdir -p "$WORK/envs/other/gate"; mv "$WORK/envs/other/gate.tmp" "$WORK/envs/other/gate/server.pub"
printf 'dev operator 10.91.0.10 %s\n' "$(pk dev)" > "$WORK/envs/other/gate/peers"
check "GATE_ENDPOINT is where peers dial" contains "$(gate other client-config dev --peer-only)" "Endpoint = gate.other.example.com:51901"
rm -f "$WORK/envs/other/gate/server.pub"
refused "no server.pub: init first" "init' first" other client-config dev --peer-only

# --- 8. down, host-setup ------------------------------------------------------------------------
echo "== 8. down, host-setup"
fresh_envs
refused "down without --confirm" "--confirm fake" fake down
refused "down with another name" "--confirm fake" fake down --confirm other
reset_log; gate fake down --confirm fake >/dev/null
check "down with the environment's name goes to the host" [ "$(ssh_calls)" = 1 ]
bins="$WORK/bins"; mkdir -p "$bins"
refused "--binaries: a directory without the files" "no amneziawg-go in" fake host-setup --binaries "$bins"
printf 'go\n' > "$bins/amneziawg-go"; printf 'tool\n' > "$bins/awg"
(cd "$bins" && sha256sum amneziawg-go > SHA256SUMS)
refused "--binaries: checksums that do not name both files" "SHA256SUMS has no line for awg" fake host-setup --binaries "$bins"
(cd "$bins" && sha256sum amneziawg-go awg > SHA256SUMS)
printf 'changed\n' > "$bins/awg"
refused "--binaries: a file that does not match its checksum" "does not match its SHA256SUMS" fake host-setup --binaries "$bins"
(cd "$bins" && sha256sum amneziawg-go awg > SHA256SUMS)
reset_log; gate fake host-setup --binaries "$bins" >/dev/null
check "--binaries: copied to a staging directory on the host" contains "$(cat "$STUB_LOG.rsync")" "$bins/amneziawg-go $bins/awg $bins/SHA256SUMS root@192.0.2.10:/usr/local/lib/infra-gate/staging/"
check "... and the host checks them again before it installs" bash -c '[[ "$(cat "$1")" == *"STAGED=true"* && "$(cat "$1")" == *"sha256sum -c --quiet SHA256SUMS"* ]]' _ "$STUB_LOG.stdin.2"
reset_log; gate fake host-setup >/dev/null
check "host-setup without --binaries copies nothing" [ ! -s "$STUB_LOG.rsync" ]

# --- 9. the host scripts, against stand-ins -----------------------------------------------------
echo "== 9. the host scripts"
export STUB_HOST="$WORK/host" GATE_ETC_DIR="$WORK/host/etc"
# The script as it went to the host, with the paths of this test and the stand-ins on PATH.
host() { # <command> [gate flags]: run that command's host script here; prints its output
  local rc=0
  reset_log
  gate fake "$@" >/dev/null
  sed -e '/^export LC_ALL=C PATH=/d' \
      -e "s|^ETC_DIR=.*|ETC_DIR=$STUB_HOST/etc|" -e "s|^LIB_DIR=.*|LIB_DIR=$STUB_HOST/lib|" \
      -e "s|^TUN_DEV=.*|TUN_DEV=/dev/null|" -e "s|^UNIT_PATH=.*|UNIT_PATH=$STUB_HOST/systemd/infra-gate.service|" -e "s|^SYSCTL_PATH=.*|SYSCTL_PATH=$STUB_HOST/sysctl.conf|" \
      "$STUB_LOG.stdin.1" > "$WORK/host-script.sh"
  PATH="$HERE/hoststubs:$PATH" bash "$WORK/host-script.sh" 2>&1 || rc=$?
  return "$rc"
}
dump() { # the tunnel's peers as "awg show dump" prints them, from the peers file
  printf '%s\t%s\t51900\toff\n' "$PRIVATE" "$(pk server)"
  grep -v '^#' "$PEERS" | while read -r _ _ addr key _; do printf '%s\t(none)\t203.0.113.9:4000\t%s/32\t1700000000\t10\t20\toff\n' "$key" "$addr"; done
}
new_host() { rm -rf "$STUB_HOST"; mkdir -p "$STUB_HOST/systemd"; echo 51900 > "$STUB_HOST/want-port"; }
mode() { "$HERE/hoststubs/stat" -c %a "$1"; }

fresh_envs; new_host; : > "$STUB_HOST/ufw"; echo 0 > "$STUB_HOST/ip_forward"
out="$(host up)" || fail "a first up failed: $out"
log="$(cat "$STUB_LOG.host")"
check "first up: the new table is checked before anything is written" contains "$(head -n 1 "$STUB_LOG.host")" "nft -c -f"
check "first up: the settings are for root only" [ "$(mode "$STUB_HOST/etc/gate.conf")$(mode "$STUB_HOST/etc")" = 600700 ]
check "first up: the settings hold the key and the peers" bash -c '[[ "$(cat "$1")" == *"PrivateKey = $2"* && "$(grep -c "^\[Peer\]" "$1")" = 5 ]]' _ "$STUB_HOST/etc/gate.conf" "$PRIVATE"
check "first up: helper and unit are in place" bash -c '[ -x "$1/lib/gate-apply" ] && [ -s "$1/systemd/infra-gate.service" ]' _ "$STUB_HOST"
check "first up: the unit is enabled and started, not restarted" bash -c '[[ "$1" == *"systemctl daemon-reload"* && "$1" == *"systemctl enable infra-gate.service"* && "$1" == *"systemctl start infra-gate.service"* && "$1" != *"systemctl restart"* ]]' _ "$log"
check "first up: forwarding is switched on and kept" bash -c '[[ "$1" == *"sysctl -q -w net.ipv4.ip_forward=1"* && "$(cat "$2")" == "net.ipv4.ip_forward = 1" ]]' _ "$log" "$STUB_HOST/sysctl.conf"
check "first up: ufw opens the port and the interface" bash -c '[[ "$1" == *"ufw allow 51900/udp comment infra-gate"* && "$1" == *"ufw allow in on gate0 comment infra-gate"* && "$1" == *"ufw route allow in on gate0 out on gate0 comment infra-gate"* ]]' _ "$log"
check "first up: says what it did" contains "$out" "up: gate0 10.90.0.1/24, 51900/udp"
check "the private key is not in the output" lacks "$out" "$PRIVATE"

# The stand-in systemctl does not run the unit: give the tunnel the state the unit would.
dump > "$STUB_HOST/dump"; echo 10.90.0.1/24 > "$STUB_HOST/addr"; echo 1280 > "$STUB_HOST/mtu"
cp "$STUB_HOST/etc/gate.nft" "$STUB_HOST/loaded.nft"; printf '10.99.0.10 scope link\n10.99.0.5 scope link\n' > "$STUB_HOST/routes"
echo 1 > "$STUB_HOST/ip_forward"
: > "$WORK/marker"
out="$(host up)" || fail "a second up failed: $out"
log="$(cat "$STUB_LOG.host")"
check "second up: nothing changed" contains "$out" "changed: nothing"
check "second up: no file was written again" [ -z "$(find "$STUB_HOST/etc" "$STUB_HOST/lib" "$STUB_HOST/systemd" -type f -newer "$WORK/marker")" ]
check "second up: applied without a restart, peers that stay are not cut" bash -c '[[ "$1" == *"awg syncconf gate0"* && "$1" != *"systemctl restart"* && "$1" != *"systemctl start"* && "$1" != *"awg setconf"* ]]' _ "$log"
check "second up: the rules go in before the peers" bash -c '[[ "$(grep -n "nft -f" <<<"$1" | head -n 1 | cut -d: -f1)" -lt "$(grep -n "awg syncconf" <<<"$1" | cut -d: -f1)" ]]' _ "$log"
check "second up: address and routes that are right are left alone" bash -c '[[ "$1" != *"address flush"* && "$1" != *"route del"* ]]' _ "$log"
out="$(host up --restart)" || fail "up --restart failed: $out"
check "up --restart restarts" contains "$(cat "$STUB_LOG.host")" "systemctl restart infra-gate.service"

if out="$(host check)"; then check "check: host and files agree" contains "$out" "the host matches the files: 5 peer(s)"; else fail "check found problems on a host that matches: $out"; fi
check "check changes nothing" bash -c '[[ "$1" != *"nft -f"* && "$1" != *syncconf* && "$1" != *"systemctl start"* && "$1" != *"ufw allow"* ]]' _ "$(cat "$STUB_LOG.host")"
found() { # <description> <text of the problem>: check exits 1 and names it
  local out
  if out="$(host check)"; then fail "$1: check found nothing"; else check "$1" contains "$out" "$2"; fi
}
printf '%s\t(none)\t(none)\t10.90.0.77/32\t0\t0\t0\toff\n' "$(pk stranger)" >> "$STUB_HOST/dump"
found "check: a peer in the tunnel that is in no file" "a peer that is not in the files: $(pk stranger)"
dump | sed 's|10.90.0.50/32|10.90.0.0/24|' > "$STUB_HOST/dump"
found "check: a peer that may send from more than its address" "worker1 (node) may send from 10.90.0.0/24, the files say 10.90.0.50/32"
dump | grep -v "^$(pk gpu)" > "$STUB_HOST/dump"
found "check: a peer of the files that the tunnel lacks" "gpu (node) is in the files and not in the tunnel"
dump > "$STUB_HOST/dump"
sed -i.bak 's/digest [0-9a-f]*/digest 0000000000000000/' "$STUB_HOST/loaded.nft"
found "check: another firewall table than the files give" "the firewall table is not the one the files give"
rm -f "$STUB_HOST/loaded.nft"
found "check: no firewall table" "the firewall table infra_gate is not loaded"
cp "$STUB_HOST/etc/gate.nft" "$STUB_HOST/loaded.nft"
echo 51999 > "$STUB_HOST/port"
found "check: another port" "listens on 51999/udp, the files say 51900"
echo 51900 > "$STUB_HOST/port"; echo 1420 > "$STUB_HOST/mtu"
found "check: another MTU" "MTU is 1420, the files say 1280"
echo 1280 > "$STUB_HOST/mtu"; chmod 644 "$STUB_HOST/etc/gate.conf"
found "check: settings readable by others" "gate.conf is readable by others than root"
chmod 600 "$STUB_HOST/etc/gate.conf"; rm -f "$STUB_HOST/active"
found "check: the unit is not running" "the unit infra-gate.service is not active"
: > "$STUB_HOST/active"
out="$(host check)" || fail "check after the repairs: $out"

# A peer leaves: the next up drops its rules and its tunnel and no other.
gate fake remove-peer store --no-apply >/dev/null
out="$(host up)" || fail "up after remove-peer failed: $out"
check "a removed peer: settings and table change, the unit does not" contains "$out" "changed: gate.conf gate.nft gate.env"
check "a removed peer: its route goes, the other stays" bash -c '[[ "$1" == *"ip -4 route del 10.99.0.5/32 dev gate0 proto 186"* && "$1" != *"route del 10.99.0.10"* ]]' _ "$(cat "$STUB_LOG.host")"
check "a removed peer: its port rule is out of the table" lacks "$(cat "$STUB_HOST/loaded.nft")" "42422"

# A firewall table the host does not accept: nothing is replaced.
gate fake add-peer late --role node --public-key "$(pk late)" --no-apply >/dev/null
: > "$STUB_HOST/nft-refuses"
before="$(cat "$STUB_HOST/etc/gate.conf" "$STUB_HOST/etc/gate.nft" | cksum)"
if out="$(host up)"; then fail "up went on with a firewall table the host refused"; else
  check "a refused table: said so" contains "$out" "nft does not accept the new firewall table; nothing changed"
  check "a refused table: settings and table are as they were" [ "$(cat "$STUB_HOST/etc/gate.conf" "$STUB_HOST/etc/gate.nft" | cksum)" = "$before" ]
  check "a refused table: the tunnel was not touched" lacks "$(cat "$STUB_LOG.host")" "syncconf"
fi
rm -f "$STUB_HOST/nft-refuses"

# The unit's helper.
helper() { reset_log; PATH="$HERE/hoststubs:$PATH" "$STUB_HOST/lib/gate-apply" "$@" 2>&1; }
helper rules >/dev/null
check "helper rules: loads the table and nothing else" [ "$(cat "$STUB_LOG.host")" = "nft -f $STUB_HOST/etc/gate.nft" ]
echo 10.90.0.9/24 > "$STUB_HOST/addr"; printf '10.99.0.10 scope link\n10.99.0.77 scope link\n' > "$STUB_HOST/routes"
helper start >/dev/null
log="$(cat "$STUB_LOG.host")"
check "helper start: waits for the tunnel, then gives it the settings" bash -c '[[ "$(grep -n "awg show gate0" <<<"$1" | head -n 1 | cut -d: -f1)" -lt "$(grep -n "awg setconf gate0" <<<"$1" | cut -d: -f1)" ]]' _ "$log"
check "helper start: a wrong address is replaced" bash -c '[[ "$1" == *"ip -4 address flush dev gate0"* && "$1" == *"ip -4 address add 10.90.0.1/24 dev gate0"* ]]' _ "$log"
check "helper start: MTU and up" contains "$log" "ip link set dev gate0 mtu 1280 up"
check "helper start: a stale route of its own goes, a wanted one stays" bash -c '[[ "$1" == *"route del 10.99.0.77/32 dev gate0 proto 186"* && "$1" == *"route replace 10.99.0.10/32 dev gate0 proto 186"* && "$1" != *"route del 10.99.0.10"* ]]' _ "$log"
rm -f "$STUB_HOST/port"
if out="$(helper start)"; then fail "helper start went on without a tunnel"; else check "helper start: no tunnel after the wait is an error" contains "$out" "did not open gate0"; fi
if out="$(helper nonsense)"; then fail "helper took an unknown mode"; else ok "helper: an unknown mode is refused"; fi

echo 51900 > "$STUB_HOST/port"
out="$(host down --confirm fake)" || fail "down failed: $out"
log="$(cat "$STUB_LOG.host")"
check "down: unit stopped and removed, table deleted" bash -c '[[ "$1" == *"systemctl disable --now infra-gate.service"* && "$1" == *"nft delete table inet infra_gate"* && ! -e "$2/systemd/infra-gate.service" ]]' _ "$log" "$STUB_HOST"
check "down: the key is gone from the host" [ ! -e "$STUB_HOST/etc" ]
check "down: the ufw rules are taken back" bash -c '[[ "$1" == *"ufw delete allow 51900/udp"* && "$1" == *"ufw delete allow in on gate0"* && "$1" == *"ufw route delete allow in on gate0 out on gate0"* ]]' _ "$log"
out="$(host down --confirm fake)" || fail "a second down failed: $out"
check "down again: nothing left to do, no error" contains "$out" "the gate is down"

# --- 10. shellcheck -----------------------------------------------------------------------------
echo "== 10. shellcheck"
if command -v shellcheck >/dev/null 2>&1; then
  check "tools/gate/gate.sh" shellcheck -x "$TOOL"
  check "stand-ins and this file" shellcheck "$HERE"/stubs/* "$HERE"/hoststubs/* "$HERE/run.sh"
  part_of() { awk -v p="$1" -v e="$2" '$0 == "read -r -d \x27\x27 " p " <<\x27" e "\x27 || true" { on = 1; next } on && $0 == e { exit } on { print }' "$TOOL"; }
  part_of GATE_APPLY APPLY_EOF > "$WORK/gate-apply.sh"
  check "the unit's helper" shellcheck "$WORK/gate-apply.sh"
  for part in HOST_SETUP UP STATUS CHECK DOWN; do
    { echo '#!/usr/bin/env bash'; part_of REMOTE_LIB REMOTE_EOF; part_of "$part" REMOTE_EOF; } > "$WORK/$part.sh"
    # The values the host script reads arrive in the prelude (SC2154); some are used by one part only.
    check "host script $part" shellcheck -e SC2154,SC2034,SC2317,SC2329 "$WORK/$part.sh"
  done
else
  echo "skip  shellcheck is not installed"
fi

echo
if [[ $failures -gt 0 ]]; then echo "$failures check(s) FAILED"; exit 1; fi
echo "all checks passed"
