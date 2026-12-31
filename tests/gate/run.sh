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
#  10. gates that are linked, hosts, a target behind a link, a machine of the server's own network
#      and the exit: what is rendered, what is refused, what each kind of peer is told, what goes
#      to the host and what the host scripts do with it;
#  11. render --out: the host's files in a directory, with the private key only when asked;
#  12. the app for Home Assistant OS (tools/gate/haos): the same pins as build-binaries.sh, what
#      the app asks of the box, and that it refuses files it cannot run a gate from;
#  13. shellcheck of the script, the stand-ins and this file (when installed).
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
check "a target is in the set of targets and in no other" bash -c '[[ "$(grep "set targets " <<<"$1")" == *"elements = { 10.99.0.5 }"* && "$(grep "set " <<<"$1" | grep -v "set targets ")" != *10.99.0.5* ]]' _ "$out"
check "no rule lets a target open a connection" lacks "$out" "ip saddr @targets"
check "operators reach targets through the server" contains "$out" "ip saddr @operators ip daddr @targets accept"
check "a node reaches a target on its port only" contains "$out" 'ip saddr @nodes ip daddr 10.99.0.5 tcp dport { 42422 } accept comment "store"'
check "operators do not reach each other" lacks "$out" "ip daddr @operators"
check "no exit: no address is changed, no private ranges, and render says so" bash -c '[[ "$1" != *masquerade* && "$1" != *"type nat"* && "$1" != *"set private"* && "$1" == *"# exit: no"* ]]' _ "$out"
check "render says that the host must pass packets on" contains "$out" "# forwarding on the host: needed"
check "what a peer may not reach is dropped" contains "$out" $'icmp type echo-request limit rate 5/second accept\n\t\tcounter drop'
check "nodes reach each other for flannel only" contains "$out" "ip saddr @nodes ip daddr @nodes udp dport 8472 accept"
check "operators reach nodes through the server" contains "$out" "ip saddr @operators ip daddr @nodes accept"
check "nothing leaves the tunnel for another interface but what the server itself hands to a pod" contains "$out" $'iifname "gate0" ct state established,related accept\n\t\tiifname "gate0" ct original ip daddr 10.90.0.1 jump to_local\n\t\tiifname "gate0" counter drop'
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
peers_line "an unknown role" "operator, node, host, target or link" "x admin 10.90.0.60 $(pk x)"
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
refused "add-peer without a key" "add-peer needs --public-key" fake add-peer ci-2 --role node --no-apply
refused "add-peer without a role" "add-peer needs --role" fake add-peer ci-2 --public-key "$(pk ci2)" --no-apply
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
check "the interface settings for the unit's helper" [ "$(value ENV_B64 | base64 -d)" = $'IFACE=gate0\nADDRESS=10.90.0.1/24\nMTU=1280\nPORT=51900\nROUTES="10.99.0.10 10.99.0.5"\nROUTE_PROTO=141\nFORWARDING=yes' ]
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
check "nothing leaves the tunnel for another interface: said so" [ "$(value LEAVES)" = false ]
sed -i.bak '/ node /d' "$PEERS"
reset_log; gate fake up >/dev/null
prelude="$(sed '/^set -euo pipefail$/,$d' "$STUB_LOG.stdin.1")"
check "operators and a target: forwarding is asked for, operators reach the target" [ "$(value FORWARDING)" = true ]
sed -i.bak '/ target /d' "$PEERS"
reset_log; gate fake up >/dev/null
prelude="$(sed '/^set -euo pipefail$/,$d' "$STUB_LOG.stdin.1")"
check "operators only: forwarding is not asked for" [ "$(value FORWARDING)" = false ]
check "... and the interface settings say so, for a host that 'up' does not prepare" contains "$(value ENV_B64 | base64 -d)" "FORWARDING=no"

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
check "a target answers the gate's network: the server, hosts, nodes, operators" contains "$(gate fake client-config store)" $'AllowedIPs = 10.90.0.0/24\nPersistentKeepalive'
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
check "second up: address and routes that are right are left alone" bash -c '[[ "$1" != *"address flush"* && "$1" != *"ip -4 route del"* ]]' _ "$log"
check "second up: no exit and no machine of the server's network, so ufw lets nothing leave the tunnel" bash -c 'grep -qx "ufw route delete allow in on gate0" <<<"$1" && ! grep -qx "ufw route allow in on gate0 comment infra-gate" <<<"$1"' _ "$log"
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
check "a removed peer: its route goes, the other stays" bash -c '[[ "$1" == *"ip -4 route del 10.99.0.5/32 dev gate0 proto 141"* && "$1" != *"route del 10.99.0.10"* ]]' _ "$(cat "$STUB_LOG.host")"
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
check "helper start: a stale route of its own goes, a wanted one stays" bash -c '[[ "$1" == *"route del 10.99.0.77/32 dev gate0 proto 141"* && "$1" == *"route replace 10.99.0.10/32 dev gate0 proto 141"* && "$1" != *"route del 10.99.0.10"* ]]' _ "$log"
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

# --- 10. linked gates, hosts, machines of the server's network, the exit ------------------------
echo "== 10. links, hosts, machines of the server's network, the exit"
# fake with a host, a link to another gate that it dials, a target behind that gate and a machine
# of the server's own network.
linked_envs() {
  fresh_envs
  { printf 'box host 10.90.0.60 %s tcp/22\n' "$(pk box)"
    printf 'hub link 10.91.0.1 %s 10.91.0.0/24,10.92.0.0/16 gate.other.example.com:51901\n' "$(pk hub)"
    printf 'far target 10.91.0.7 @hub tcp/22,udp/53\n'
    printf 'cam target 10.90.0.200 lan:192.168.7.20 tcp/80,tcp/554\n'; } >> "$PEERS"
}
chain() { sed -n $'/^\tchain '"$1"$' {/,/^\t}/p' <<<"$2"; } # <name> <rendered text>: that chain
linked_envs; reset_log
out="$(gate fake render)"
check "a link: the networks behind the other gate, where to dial, a keepalive" contains "$out" $'[Peer]\n# hub (link)\nPublicKey = '"$(pk hub)"$'\nAllowedIPs = 10.91.0.0/24, 10.92.0.0/16\nEndpoint = gate.other.example.com:51901\nPersistentKeepalive = 25'
check "the gate dials another gate and no other peer" [ "$(grep -c '^Endpoint = ' <<<"$out")" = 1 ]
check "a tunnel for each peer with a key, none for the two without" bash -c '[[ "$(grep -c "^AllowedIPs = " <<<"$1")" = 7 && "$1" != *"# far ("* && "$1" != *"# cam ("* ]]' _ "$out"
check "routes: the networks behind the link too" contains "$out" "routes to peers outside 10.90.0.0/24: 10.99.0.10 10.99.0.5 10.91.0.0/24 10.92.0.0/16"
check "hosts set" contains "$out" "set hosts { type ipv4_addr; elements = { 10.90.0.60 }; }"
check "links set: the networks" contains "$out" "set links { type ipv4_addr; flags interval; elements = { 10.91.0.0/24, 10.92.0.0/16 }; }"
check "a target behind a link and a machine of the server's network are in no set" bash -c 's="$(grep "set " <<<"$1")"; [[ "$s" != *10.91.0.7* && "$s" != *10.90.0.200* && "$s" != *192.168.7.20* ]]' _ "$out"
p2p="$(chain peer_to_peer "$out")"; fp="$(chain from_peer "$out")"; tp="$(chain to_peer "$out")"
tl="$(chain to_local "$out")"; fw="$(chain forward "$out")"
check "a packet to the server's own address that the server hands to a pod is judged apart" contains "$fw" 'iifname "gate0" ct original ip daddr 10.90.0.1 jump to_local'
check "... before the exit's rule and the drop" bash -c '[[ "$1" == *"jump to_local"*"iifname \"gate0\" counter drop"* && "${1%%jump to_local*}" != *"@private"* ]]' _ "$fw"
check "... as a packet to the server: operators and the other gate any port, a node the port it sent to" bash -c '[[ "$1" == *"ip saddr @operators accept"*"ip saddr @links accept"*"ip saddr @nodes meta l4proto tcp ct original proto-dst { 443, 6443 } accept"*"counter drop"* && "$1" != *"@hosts"* && "$1" != *"@targets"* ]]' _ "$tl"
check "operators reach hosts and what is behind a link" bash -c '[[ "$1" == *"ip saddr @operators ip daddr @hosts accept"* && "$1" == *"ip saddr @operators ip daddr @links accept"* ]]' _ "$p2p"
check "what comes over a link reaches nodes, hosts and targets" bash -c '[[ "$1" == *"ip saddr @links ip daddr @nodes accept"* && "$1" == *"ip saddr @links ip daddr @hosts accept"* && "$1" == *"ip saddr @links ip daddr @targets accept"* ]]' _ "$p2p"
check "... and neither an operator nor another link" bash -c '[[ "$1" != *"ip daddr @operators"* && "$1" != *"ip saddr @links ip daddr @links"* ]]' _ "$p2p"
check "a host reaches a target of this gate on its port" contains "$p2p" 'ip saddr @hosts ip daddr 10.99.0.5 tcp dport { 42422 } accept comment "store"'
check "a host and a node reach a target behind the link on its ports" bash -c '[[ "$1" == *"ip saddr @hosts ip daddr 10.91.0.7 tcp dport { 22 } accept comment \"far\""* && "$1" == *"ip saddr @hosts ip daddr 10.91.0.7 udp dport { 53 } accept comment \"far\""* && "$1" == *"ip saddr @nodes ip daddr 10.91.0.7 tcp dport { 22 } accept comment \"far\""* ]]' _ "$p2p"
check "a host opens nothing else: each of its rules names one target and its ports" bash -c '[[ "$(grep -c "ip saddr @hosts" <<<"$1")" = 3 ]] && ! grep "ip saddr @hosts" <<<"$1" | grep -qv "ip daddr [0-9.]* [a-z]* dport { [0-9, ]* } accept comment"' _ "$p2p"
check "what is not named is dropped" contains "$p2p" $'\t\tcounter drop\n\t}'
check "a host reaches the server for a ping and nothing else" lacks "$fp" "@hosts"
check "the other gate's peers reach the server as it let them" contains "$fp" "ip saddr @links accept"
check "the server reaches a host on its listed port" contains "$tp" 'ip daddr 10.90.0.60 tcp dport { 22 } accept comment "box"'
check "the server reaches a target behind a link on its ports" contains "$tp" 'ip daddr 10.91.0.7 udp dport { 53 } accept comment "far"'
check "a machine of the server's network: the gate answers for its address and passes the ports on" contains "$out" 'iifname "gate0" ip daddr 10.90.0.200 tcp dport { 80, 554 } dnat ip to 192.168.7.20 comment "cam"'
check "... for operators, hosts, nodes and the other gate" bash -c '[[ "$1" == *"iifname \"gate0\" ct original ip daddr 10.90.0.200 ip daddr 192.168.7.20 tcp dport { 80, 554 } jump to_lan comment \"cam\""* && "$2" == *"ip saddr @operators accept"*"ip saddr @hosts accept"*"ip saddr @nodes accept"*"ip saddr @links accept"*"counter drop"* ]]' _ "$out" "$(chain to_lan "$out")"
check "... with the server's address, so that the answer comes back" contains "$out" 'oifname != "gate0" ct original ip daddr 10.90.0.200 ip daddr 192.168.7.20 tcp dport { 80, 554 } masquerade comment "cam"'
check "... from the server too, by the same address" bash -c '[[ "$1" == *"oifname \"gate0\" ip daddr 10.90.0.200 tcp dport { 80, 554 } dnat ip to 192.168.7.20 comment \"cam\""* && "$2" == *"ct original ip daddr 10.90.0.200 ip daddr 192.168.7.20 tcp dport { 80, 554 } accept comment \"cam\""* ]]' _ "$out" "$tp"
check "... and nothing else of that network: five rules name it, each with the ports" bash -c '[[ "$(grep -c "192.168.7.20" <<<"$1")" = 5 && "$(grep "192.168.7.20" <<<"$1" | grep -c "tcp dport { 80, 554 }")" = 5 ]]' _ "$out"
check "no exit: no other address is changed, no packet leaves for the Internet" bash -c '[[ "$(grep -c masquerade <<<"$1")" = 1 && "$1" != *"set private"* && "$1" != *"@private"* ]]' _ "$out"
sed -i.bak 's| gate.other.example.com:51901$||' "$PEERS"
out="$(gate fake render)"
check "a link without an endpoint: the other gate dials, this one waits" bash -c '[[ "$1" != *"Endpoint = "* && "$1" != *PersistentKeepalive* && "$1" == *"AllowedIPs = 10.91.0.0/24, 10.92.0.0/16"* ]]' _ "$out"

hubline="hub link 10.91.0.1 $(pk hub) 10.91.0.0/24,10.92.0.0/16"
peers_line "a link without networks" "x is a link: name the networks" "x link 10.91.0.1 $(pk x)"
peers_line "a network not written as its first address" "networks of x" "x link 10.91.0.1 $(pk x) 10.91.0.5/24"
peers_line "a network that is everything" "networks of x" "x link 10.91.0.1 $(pk x) 0.0.0.0/0"
peers_line "a link network that holds the gate's own" "overlaps this gate's own network 10.90.0.0/24" "x link 10.0.0.1 $(pk x) 10.0.0.0/8"
peers_line "a link network that is the device network" "overlaps GATE_DEVICE_SUBNET 10.99.0.0/24" "x link 10.99.0.1 $(pk x) 10.99.0.0/24"
peers_line "a link whose address is in none of its networks" "must be in one of its networks" "x link 10.93.0.1 $(pk x) 10.91.0.0/24"
peers_line "an endpoint with a shell character" "endpoint of x" "x link 10.91.0.1 $(pk x) 10.91.0.0/24 a.example.com;id:51901"
peers_line "an endpoint without a port" "endpoint of x" "x link 10.91.0.1 $(pk x) 10.91.0.0/24 a.example.com"
peers_line "a seventh field" "more than six fields" "x link 10.91.0.1 $(pk x) 10.91.0.0/24 a.example.com:51901 extra"
peers_line "one network behind two links" "overlaps 10.92.1.0/24 behind x: a network is behind one gate only" "$hubline"$'\n'"x link 10.92.1.1 $(pk x) 10.92.1.0/24"
peers_line "a host outside the gate's network" "x is a host" "x host 10.99.0.60 $(pk x)"
peers_line "a node behind a link" "only a target can be" "$hubline"$'\n'"x node 10.90.0.61 @hub"
peers_line "a target behind a link that is not there" "and no peer has that name" "x target 10.91.0.7 @hub tcp/22"
peers_line "a target behind a peer that is no link" "which is not a link" "x target 10.91.0.7 @worker1 tcp/22"
peers_line "a target behind a link, outside its networks" "is in none of the networks of that link" "$hubline"$'\n'"x target 10.93.0.7 @hub tcp/22"
peers_line "a target behind a link without ports" "x is a target" "$hubline"$'\n'"x target 10.91.0.7 @hub"
peers_line "a machine of the server's network answered outside the gate's network" "the address the gate answers for it" "x target 10.99.0.9 lan:192.168.7.20 tcp/80"
peers_line "... whose own address is in the gate's network" "lan: names its address in the server's own network" "x target 10.90.0.200 lan:10.90.0.77 tcp/80"
peers_line "... whose own address is behind a link" "an address of 10.92.0.0/16 behind hub" "$hubline"$'\n'"x target 10.90.0.200 lan:10.92.3.4 tcp/80"
peers_line "... that is not a target" "only a target can be such a machine" "x host 10.90.0.200 lan:192.168.7.20"
peers_line "... with a name in place of its address" "not an IPv4 address" "x target 10.90.0.200 lan:store.example.com tcp/80"

setting "GATE_EXIT that is neither yes nor no" "GATE_EXIT: yes or no" '$a\
GATE_EXIT=maybe'
setting "the tunnel as the way out" "is the tunnel interface itself" '$a\
GATE_EXIT=yes\
GATE_EXIT_IFACE=gate0'
setting "an exit interface with a shell character" "GATE_EXIT_IFACE: the name of a network interface" '$a\
GATE_EXIT=yes\
GATE_EXIT_IFACE="eth0;id"'
setting "a name as the exit's resolver" "GATE_EXIT_DNS: IPv4 addresses" '$a\
GATE_EXIT=yes\
GATE_EXIT_DNS=dns.example.com'
setting "an exit interface on a gate that is no exit" "need GATE_EXIT=yes" '$a\
GATE_EXIT_IFACE=eth0'
fresh_envs
d0="$(gate fake render | sed -n 's/.*comment "digest \([0-9a-f]*\)".*/\1/p')"
printf 'GATE_EXIT=yes\n' >> "$envfile"
out="$(gate fake render)"
check "exit: render says so" contains "$out" "# exit: operators' devices may send their Internet traffic out through this host"
check "exit: operators leave the tunnel, and not for a private range; the rest is dropped" contains "$out" $'iifname "gate0" oifname != "gate0" ip saddr @operators ip daddr != @private accept\n\t\tiifname "gate0" counter drop'
check "exit: with the server's address" contains "$out" 'iifname "gate0" oifname != "gate0" ip saddr @operators ip daddr != @private masquerade'
check "exit: the private ranges" contains "$out" "set private { type ipv4_addr; flags interval; elements = { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.0.0.0/24, 192.168.0.0/16, 198.18.0.0/15, 224.0.0.0/3 }; }"
check "exit: only operators: two rules let a packet out or change its address, both name them" bash -c '[[ "$(grep -cE "masquerade|oifname != " <<<"$1")" = 2 ]] && ! grep -E "masquerade|oifname != " <<<"$1" | grep -qv "ip saddr @operators ip daddr != @private"' _ "$out"
check "exit: another digest than without" lacks "$out" "digest $d0"
printf 'GATE_EXIT_IFACE=eth9\n' >> "$envfile"
out="$(gate fake render)"
check "exit by a named interface" bash -c '[[ "$1" == *", by eth9"* && "$(grep -c "iifname \"gate0\" oifname \"eth9\" ip saddr @operators ip daddr != @private" <<<"$1")" = 2 ]]' _ "$out"

fresh_envs; reset_log
gate fake add-peer box --role host --public-key "$(pk box)" --ports tcp/22 --no-apply >/dev/null
check "add-peer: a host gets the lowest free address from .50" contains "$(cat "$PEERS")" "box host 10.90.0.52 $(pk box) tcp/22"
refused "add-peer: a link without --address" "a link needs --address" fake add-peer hub --role link --public-key "$(pk hub)" --networks 10.91.0.0/24 --no-apply
refused "add-peer: a link without --networks" "name the networks" fake add-peer hub --role link --public-key "$(pk hub)" --address 10.91.0.1 --no-apply
refused "add-peer: a link with ports" "a link has networks, not ports" fake add-peer hub --role link --public-key "$(pk hub)" --address 10.91.0.1 --ports tcp/22 --no-apply
refused "add-peer: --networks for a peer that is no link" "--networks and --endpoint are for a link" fake add-peer x --role host --public-key "$(pk x)" --networks 10.91.0.0/24 --no-apply
gate fake add-peer hub --role link --public-key "$(pk hub)" --address 10.91.0.1 --networks 10.91.0.0/24,10.92.0.0/16 --endpoint gate.other.example.com:51901 --no-apply >/dev/null
check "add-peer: a link with its networks and where to dial" contains "$(cat "$PEERS")" "hub link 10.91.0.1 $(pk hub) 10.91.0.0/24,10.92.0.0/16 gate.other.example.com:51901"
snapshot="$(cat "$PEERS")"
out="$(gate fake add-peer hub --role link --public-key "$(pk hub)" --address 10.91.0.1 --networks 10.91.0.0/24,10.92.0.0/16 --endpoint gate.other.example.com:51901 --no-apply)"
check "add-peer: the same link again changes nothing" bash -c '[[ "$(cat "$2")" == "$1" && "$3" == *"hub is in"* ]]' _ "$snapshot" "$PEERS" "$out"
refused "add-peer: a link without the endpoint it had needs --replace" "--replace takes the new ones" fake add-peer hub --role link --public-key "$(pk hub)" --address 10.91.0.1 --networks 10.91.0.0/24,10.92.0.0/16 --no-apply
refused "add-peer: a second link with a network of the first" "a network is behind one gate only" fake add-peer hub2 --role link --public-key "$(pk hub2)" --address 10.92.9.1 --networks 10.92.9.0/24 --no-apply
refused "add-peer: --behind without --address" "a target behind a link needs --address" fake add-peer far --role target --behind hub --ports tcp/22 --no-apply
refused "add-peer: --behind a link that is not there" "no peer has that name" fake add-peer far --role target --behind nohub --address 10.91.0.7 --ports tcp/22 --no-apply
refused "add-peer: a key and --behind" "add-peer needs --public-key, or" fake add-peer far --role target --public-key "$(pk far)" --behind hub --address 10.91.0.7 --ports tcp/22 --no-apply
refused "add-peer: --lan with an address of the gate's network" "lan: names its address in the server's own network" fake add-peer cam --role target --lan 10.90.0.77 --ports tcp/80 --no-apply
check "refused calls left the file as it was" bash -c '[[ "$(cat "$2")" == "$1" ]]' _ "$snapshot" "$PEERS"
gate fake add-peer far --role target --behind hub --address 10.91.0.7 --ports tcp/22 --no-apply >/dev/null
check "add-peer: a target behind a link, without a key" contains "$(cat "$PEERS")" "far target 10.91.0.7 @hub tcp/22"
gate fake add-peer cam --role target --lan 192.168.7.20 --ports tcp/80 --no-apply >/dev/null
check "add-peer: a machine of the server's network gets an address of the gate's network" contains "$(cat "$PEERS")" "cam target 10.90.0.53 lan:192.168.7.20 tcp/80"
refused "remove-peer: a link that a target is behind" "far is behind hub: remove it first" fake remove-peer hub --no-apply
gate fake remove-peer far --no-apply >/dev/null; gate fake remove-peer hub --no-apply >/dev/null
check "remove-peer: the target, then the link" bash -c '[[ "$(cat "$1")" != *" link "* && "$(cat "$1")" != *"far "* ]]' _ "$PEERS"
check "the file still reads" contains "$(gate fake render)" 'dnat ip to 192.168.7.20 comment "cam"'

linked_envs; reset_log
check "client-config: an operator sends to the gate's network and to what is behind its links" contains "$(gate fake client-config laptop --peer-only)" $'AllowedIPs = 10.90.0.0/24, 10.91.0.0/24, 10.92.0.0/16\n'
check "client-config: a host also answers the device network" contains "$(gate fake client-config box --peer-only)" "AllowedIPs = 10.90.0.0/24, 10.99.0.0/24, 10.91.0.0/24, 10.92.0.0/16"
check "client-config: a target answers the gate's network and what is behind its links" contains "$(gate fake client-config store --peer-only)" $'AllowedIPs = 10.90.0.0/24, 10.91.0.0/24, 10.92.0.0/16\n'
check "client-config without --exit: no resolver, no IPv6" bash -c '[[ "$1" != *"DNS = "* && "$1" != *"::/0"* ]]' _ "$(gate fake client-config laptop)"
reset_log
out="$(gate fake client-config hub)"
check "client-config of a link: the line for the other gate's environment, which does not dial" contains "$out" "add-peer fake --role link --public-key $(pk server) --address 10.90.0.1 --networks 10.90.0.0/24"$'\n'
check "... reads no secret, contacts nothing, and names the obfuscation settings" bash -c '[[ "$2" = 00 && "$1" == *"init --params-from"* ]]' _ "$out" "$(ssh_calls)$(sops_calls)"
refused "client-config of a target behind a link" "far has no tunnel to this gate" fake client-config far
refused "client-config of a machine of the server's network" "cam has no tunnel to this gate" fake client-config cam
refused "--exit on a gate that is no exit" "is no exit: GATE_EXIT=yes" fake client-config laptop --exit
sed -i.bak 's| gate.other.example.com:51901$||' "$PEERS"
check "client-config of a link this gate does not dial: the other gate gets where to dial" contains "$(gate fake client-config hub)" "--networks 10.90.0.0/24 --endpoint 192.0.2.10:51900"
printf 'GATE_EXIT=yes\n' >> "$envfile"
out="$(gate fake client-config laptop --exit)"
check "--exit: everything goes into the tunnel, IPv6 too, where it ends" contains "$out" $'AllowedIPs = 0.0.0.0/0, ::/0\nPersistentKeepalive = 25'
check "--exit: resolvers that are reached through the tunnel" contains "$out" $'MTU = 1280\nDNS = 1.1.1.1, 9.9.9.9\nJc = 5'
check "--exit: said at the top, and no private key" bash -c '[[ "$1" == *"all traffic through the gate"* && "$1" != *"$2"* ]]' _ "$out" "$PRIVATE"
refused "--exit for a host" "only an operator's device" fake client-config box --exit
refused "--exit for a node" "only an operator's device" fake client-config worker1 --exit
refused "--exit with another command" "--exit goes with client-config" fake render --exit
check "an exit gate: settings without --exit are as before" contains "$(gate fake client-config laptop --peer-only)" $'AllowedIPs = 10.90.0.0/24, 10.91.0.0/24, 10.92.0.0/16\n'
printf 'GATE_EXIT_DNS=192.0.2.53\n' >> "$envfile"
check "GATE_EXIT_DNS names the resolvers" contains "$(gate fake client-config laptop --exit)" $'DNS = 192.0.2.53\n'

linked_envs; reset_log
gate fake up >/dev/null
prelude="$(sed '/^set -euo pipefail$/,$d' "$STUB_LOG.stdin.1")"
conf="$(value CONF_B64 | base64 -d)"
check "to the host: the link with its endpoint, seven peers" bash -c '[[ "$1" == *"Endpoint = gate.other.example.com:51901"* && "$(grep -c "^\[Peer\]$" <<<"$1")" = 7 ]]' _ "$conf"
check "to the host: a link is compared by its networks" contains "$(value PEERS_TABLE)" "hub link 10.91.0.1 $(pk hub) 10.91.0.0/24,10.92.0.0/16"
check "to the host: a host by its one address" contains "$(value PEERS_TABLE)" "box host 10.90.0.60 $(pk box) 10.90.0.60/32"
check "to the host: no peer without a tunnel" bash -c '[[ "$1" != *far* && "$1" != *cam* ]]' _ "$(value PEERS_TABLE)"
check "to the host: routes for the networks too" contains "$(value ENV_B64 | base64 -d)" 'ROUTES="10.99.0.10 10.99.0.5 10.91.0.0/24 10.92.0.0/16"'
check "to the host: a machine of the server's network means packets leave the tunnel" [ "$(value LEAVES)" = true ]
fresh_envs; sed -i.bak -e '/ node /d' -e '/ target /d' "$PEERS"; printf 'GATE_EXIT=yes\n' >> "$envfile"
reset_log; gate fake up >/dev/null
prelude="$(sed '/^set -euo pipefail$/,$d' "$STUB_LOG.stdin.1")"
check "to the host: an exit with operators only still needs forwarding" [ "$(value FORWARDING)$(value LEAVES)" = truetrue ]

# The host scripts with a link and an exit.
dump_linked() { # as dump, for peers with a tunnel; the link's networks in another order than the files'
  printf '%s\t%s\t51900\toff\n' "$PRIVATE" "$(pk server)"
  grep -v '^#' "$PEERS" | while read -r _ role addr key _; do
    case "$key" in @*|lan:*) continue ;; esac
    if [[ "$role" == link ]]; then printf '%s\t(none)\t192.0.2.20:51901\t10.92.0.0/16,10.91.0.0/24\t1700000000\t10\t20\t25\n' "$key"
    else printf '%s\t(none)\t203.0.113.9:4000\t%s/32\t1700000000\t10\t20\toff\n' "$key" "$addr"; fi
  done
}
linked_envs; printf 'GATE_EXIT=yes\n' >> "$envfile"; new_host; : > "$STUB_HOST/ufw"; echo 0 > "$STUB_HOST/ip_forward"
out="$(host up)" || fail "up with a link and an exit failed: $out"
check "up on an exit: ufw lets packets leave the tunnel" grep -qx "ufw route allow in on gate0 comment infra-gate" "$STUB_LOG.host"
check "up on an exit: forwarding is switched on" contains "$(cat "$STUB_LOG.host")" "sysctl -q -w net.ipv4.ip_forward=1"
dump_linked > "$STUB_HOST/dump"; echo 10.90.0.1/24 > "$STUB_HOST/addr"; echo 1280 > "$STUB_HOST/mtu"
cp "$STUB_HOST/etc/gate.nft" "$STUB_HOST/loaded.nft"; echo 1 > "$STUB_HOST/ip_forward"
if out="$(host check)"; then check "check: a link's networks in any order" contains "$out" "the host matches the files: 7 peer(s)"; else fail "check found problems on a host with a link that matches: $out"; fi
dump_linked | sed 's|10.92.0.0/16,10.91.0.0/24|10.91.0.0/24|' > "$STUB_HOST/dump"
found "check: a link that lacks one of its networks" "hub (link) may send from 10.91.0.0/24, the files say 10.91.0.0/24,10.92.0.0/16"
dump_linked | sed 's|10.92.0.0/16,10.91.0.0/24|10.92.0.0/16,10.91.0.0/24,10.90.0.0/24|' > "$STUB_HOST/dump"
found "check: a link that may send from more than its networks" "hub (link) may send from 10.92.0.0/16,10.91.0.0/24,10.90.0.0/24"
dump_linked > "$STUB_HOST/dump"; echo 0 > "$STUB_HOST/ip_forward"
found "check: a host that does not pass packets on" "the host does not pass packets on"
echo 1 > "$STUB_HOST/ip_forward"
printf '10.99.0.10 scope link\n10.91.0.0/24 scope link\n10.93.0.0/24 scope link\n' > "$STUB_HOST/routes"
helper start >/dev/null
log="$(cat "$STUB_LOG.host")"
check "helper start: a network behind a link gets its route, a right one stays, a stale one goes" bash -c '[[ "$1" == *"route replace 10.92.0.0/16 dev gate0 proto 141"* && "$1" == *"route del 10.93.0.0/24 dev gate0 proto 141"* && "$1" != *"route del 10.91.0.0/24"* && "$1" != *"route del 10.99.0.10"* ]]' _ "$log"
out="$(host down --confirm fake)" || fail "down of a gate with an exit failed: $out"
check "down: ufw no longer lets packets leave the tunnel" grep -qx "ufw route delete allow in on gate0" "$STUB_LOG.host"

# --- 11. render --out ---------------------------------------------------------------------------
echo "== 11. render --out"
linked_envs; reset_log
dir="$WORK/out"
out="$(gate fake render --out "$dir")"
check "contacts nothing and reads no secret" [ "$(ssh_calls)$(sops_calls)" = 00 ]
check "six files" [ "$(cd "$dir" && echo *)" = "FILES gate-apply gate.conf gate.env gate.nft infra-gate.service" ]
check "the settings without the key: the port and the peers" bash -c '[[ "$(cat "$1")" != *"PrivateKey = "* && "$(cat "$1")" == *"ListenPort = 51900"* && "$(grep -c "^\[Peer\]$" "$1")" = 7 ]]' _ "$dir/gate.conf"
check "... and says so" contains "$out" "gate.conf (without the private key)"
check "settings, table and interface for the owner; the helper can be run" [ "$(mode "$dir/gate.conf")$(mode "$dir/gate.nft")$(mode "$dir/gate.env")$(mode "$dir/gate-apply")" = 600600600755 ]
reset_log; gate fake up >/dev/null
prelude="$(sed '/^set -euo pipefail$/,$d' "$STUB_LOG.stdin.1")"
check "the table is the one 'up' sends" [ "$(cat "$dir/gate.nft")" = "$(value NFT_B64 | base64 -d)" ]
check "the interface settings are the ones 'up' sends" [ "$(cat "$dir/gate.env")" = "$(value ENV_B64 | base64 -d)" ]
check "the helper is the one 'up' sends" [ "$(cat "$dir/gate-apply")" = "$(value APPLY_B64 | base64 -d)" ]
check "the unit is the one 'up' sends" [ "$(cat "$dir/infra-gate.service")" = "$(value UNIT_B64 | base64 -d)" ]
check "FILES: where each file goes, and what the host must do" bash -c '[[ "$(cat "$1")" == *"gate.conf /etc/infra-gate/gate.conf 0600"* && "$(cat "$1")" == *"gate-apply /usr/local/lib/infra-gate/gate-apply 0755"* && "$(cat "$1")" == *"net.ipv4.ip_forward = 1"* && "$(cat "$1")" == *"another firewall of the host must let them pass"* ]]' _ "$dir/FILES"
refused "--with-secret into the environments' repository" "not into the environments' repository" fake render --out "$WORK/envs/fake/out" --with-secret
check "... and no file was written there" [ -z "$(find "$WORK/envs/fake/out" -type f 2>/dev/null)" ]
reset_log
out="$(gate fake render --out "$dir" --with-secret)"
check "--with-secret: the settings as 'up' sends them" [ "$(cat "$dir/gate.conf")" = "$(value CONF_B64 | base64 -d)" ]
check "--with-secret: for the owner only, and said" bash -c '[[ "$1" = 600 && "$2" == *"gate.conf (with the private key)"* ]]' _ "$(mode "$dir/gate.conf")" "$out"
check "--with-secret: the key is printed nowhere and is in no other file" bash -c '[[ "$3" != *"$2"* ]] && ! grep -rl "$2" "$1" | grep -qv "/gate.conf$"' _ "$dir" "$PRIVATE" "$out"
check "--with-secret contacts no host" [ "$(ssh_calls)" = 0 ]
refused "--out with another command" "--out goes with render" fake status --out "$dir"
refused "--with-secret without --out" "--with-secret goes with render --out" fake render --with-secret
: > "$WORK/afile"
refused "--out that is a file" "not a directory" fake render --out "$WORK/afile"

# --- 12. the app for Home Assistant OS -----------------------------------------------------------
echo "== 12. the app for Home Assistant OS"
APP="$REPO/tools/gate/haos"
# One source for each program, in two files: the default in build-binaries.sh and the ARG here.
for name in GO_REPO GO_COMMIT GO_VERSION_NAME TOOLS_REPO TOOLS_COMMIT GO_IMAGE C_IMAGE; do
  theirs="$(sed -n "s|^${name}=\"\${GATE_${name}:-\(.*\)}\"\$|\1|p" "$REPO/tools/gate/build-binaries.sh")"
  ours="$(sed -n "s|^ARG ${name}=||p" "$APP/Dockerfile")"
  check "the image builds from the same $name as build-binaries.sh" bash -c '[[ -n "$1" && "$1" == "$2" ]]' _ "$theirs" "$ours"
done
for line in 'go build -trimpath -ldflags '"'-s -w'"' -o /out/amneziawg-go .' 'LDFLAGS=-static WITH_WGQUICK=no WITH_BASHCOMPLETION=no WITH_SYSTEMDUNITS=no'; do
  check "... and with the same build line (${line%% *} ...)" bash -c 'grep -qF -- "$1" "$2" && grep -qF -- "$1" "$3"' _ "$line" "$APP/Dockerfile" "$REPO/tools/gate/build-binaries.sh"
done
cfg="$(cat "$APP/config.yaml")"
check "the app asks for the box's network, NET_ADMIN and the TUN device, and no more privilege" bash -c '[[ "$1" == *"host_network: true"* && "$1" == *$'"'"'privileged:\n  - NET_ADMIN\ndevices:\n  - /dev/net/tun\n'"'"'* && "$1" != *full_access* && "$1" != *SYS_ADMIN* && "$1" != *SYS_MODULE* ]]' _ "$cfg"
check "... and reads its files without being able to change them" contains "$cfg" $'map:\n  - type: addon_config\n    read_only: true'
# The start script against rendered files: what it refuses needs no tool of the host.
linked_envs; reset_log
dir="$WORK/app"
gate fake render --out "$dir" >/dev/null
check "render --out says whether the gate passes packets on" grep -qx 'FORWARDING=yes' "$dir/gate.env"
app() { GATE_ETC_DIR="$1" bash "$APP/run.sh" 2>&1; }
if out="$(app "$WORK/nothing")"; then fail "the app started without files"; else check "the app without files: refused, and told which" contains "$out" "gate.conf is missing or empty"; fi
if out="$(app "$dir")"; then fail "the app started without a private key"; else check "files rendered without --with-secret: refused, and told why" contains "$out" "holds no private key: it was rendered without --with-secret"; fi
gate fake render --out "$dir" --with-secret >/dev/null
rm "$dir/gate.nft"
if out="$(app "$dir")"; then fail "the app started without the firewall table"; else check "no firewall table among the files: refused" contains "$out" "gate.nft is missing or empty"; fi
gate fake render --out "$dir" --with-secret >/dev/null
sed -i.bak '/^FORWARDING=/d' "$dir/gate.env"
if out="$(app "$dir")"; then fail "the app started with files of an older gate.sh"; else check "files that do not say whether the gate passes packets on: refused" contains "$out" "does not say whether the gate passes packets on"; fi
check "a refusal prints no key" lacks "$out" "$PRIVATE"

# --- 13. shellcheck -----------------------------------------------------------------------------
echo "== 13. shellcheck"
if command -v shellcheck >/dev/null 2>&1; then
  check "tools/gate/gate.sh" shellcheck -x "$TOOL"
  check "stand-ins and this file" shellcheck "$HERE"/stubs/* "$HERE"/hoststubs/* "$HERE/run.sh"
  check "the app's start script" shellcheck "$REPO/tools/gate/haos/run.sh"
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
