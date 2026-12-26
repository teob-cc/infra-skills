#!/usr/bin/env bash
# Runs tools/gate/gate.sh against real tools: amneziawg-go, awg, nft and ip in Linux containers
# on this machine. One container is the server; four are peers (an operator, two nodes, a target).
# It shows what tests/gate/run.sh cannot: that nft accepts the firewall table, that the tunnel
# comes up from the unit's own lines, that each kind of peer reaches what the rules allow and
# nothing else, and that adding or removing a peer does not cut the others.
#
# Not a host: no systemd (live/systemctl runs the unit's Exec lines), no ufw, and "ssh" is
# docker exec. Keys are made for the run and gone with the containers.
#
# Usage: tests/gate/live.sh [--keep]     (needs docker; pulls the image below and Alpine packages)
# GATE_TEST_BINARIES=DIR: the server runs amneziawg-go and awg from DIR (tools/gate/build-binaries.sh).
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
TOOL="$REPO/tools/gate/gate.sh"
IMAGE="${GATE_TEST_IMAGE:-amneziavpn/amneziawg-go:3.1.20260828}"
P="${GATE_TEST_PREFIX:-gate-test}"
KEEP=false; [[ "${1:-}" != --keep ]] || KEEP=true
WORK="$(mktemp -d -t gate-live-XXXX)"
cleanup() {
  if [[ $KEEP == true ]]; then echo "kept: containers ${P}-*, files in $WORK"; return; fi
  docker rm -f "$P-server" "$P-laptop" "$P-w1" "$P-w2" "$P-store" >/dev/null 2>&1 || true
  docker network rm "$P-net" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

failures=0
ok() { echo "ok    $*"; }
fail() { echo "FAIL  $*"; failures=$((failures + 1)); }
check() { local d="$1"; shift; if "$@"; then ok "$d"; else fail "$d"; fi; }
contains() { [[ "$1" == *"$2"* ]]; }
quiet() { "$@" >/dev/null 2>&1; }
in_c() { local c="$1"; shift; docker exec -i "$P-$c" "$@"; }
says() { # <description> <text> <gate args...>: the command succeeds and its output holds the text
  local d="$1" want="$2" out; shift 2
  if out="$(gate "$@")"; then check "$d" contains "$out" "$want"; else fail "$d: $out"; fi
}

# --- This side: a fake envs repo, stand-in sops, and an "ssh" that is docker exec ----------------
mkdir -p "$WORK/home/.ssh" "$WORK/bin" "$WORK/envs/live"
: > "$WORK/home/.ssh/id_ed25519"; : > "$WORK/home/.ssh/id_ed25519.pub"
cp "$HERE/stubs/sops" "$WORK/bin/sops"
cat > "$WORK/bin/ssh" <<SSH
#!/usr/bin/env bash
# The last argument is the remote command; stdin is the host script.
exec docker exec -i "$P-server" sh -c "\${@: -1}"
SSH
chmod +x "$WORK/bin/ssh"
# docker finds its endpoint through HOME: keep it before HOME changes.
DOCKER_HOST="${DOCKER_HOST:-$(docker context inspect -f '{{.Endpoints.docker.Host}}')}"; export DOCKER_HOST
export HOME="$WORK/home" INFRA_ENVS_ROOT="$WORK/envs" PATH="$WORK/bin:$PATH" STUB_LOG="$WORK/log"
printf 'creation_rules:\n  - age: age1test\n' > "$WORK/.sops.yaml"
gate() { "$TOOL" live "$@" 2>&1; }

echo "== containers"
docker network create "$P-net" >/dev/null
for c in server laptop w1 w2 store; do
  fwd=0; [[ $c != server ]] || fwd=1
  docker run -d --platform linux/amd64 --name "$P-$c" --network "$P-net" --cpus 1 --memory 256m \
    --cap-add NET_ADMIN --device /dev/net/tun --sysctl net.ipv4.ip_forward=$fwd --init \
    --entrypoint sleep "$IMAGE" 3600 >/dev/null
  in_c "$c" apk add --no-cache -q nftables iproute2 netcat-openbsd coreutils >/dev/null
  # Something answers on every port the checks try, so a refusal is the firewall's and not a closed port.
  for port in 22 443 6443 8080 9100 9696 10250 42422; do docker exec -d "$P-$c" nc -lk "$port"; done
  docker exec -d "$P-$c" sh -c 'nc -ulk 8472 > /tmp/udp8472'
done
docker cp -q "$HERE/live/systemctl" "$P-server:/usr/local/bin/systemctl"
in_c server mkdir -p /etc/systemd/system
if [[ -n "${GATE_TEST_BINARIES:-}" ]]; then
  # The server runs the programs tools/gate/build-binaries.sh built; the peers run the image's own.
  docker cp -q "$GATE_TEST_BINARIES/amneziawg-go" "$P-server:/usr/local/bin/amneziawg-go"
  docker cp -q "$GATE_TEST_BINARIES/awg" "$P-server:/usr/local/bin/awg"
else
  in_c server ln -s /usr/bin/amneziawg-go /usr/local/bin/amneziawg-go
fi
SERVER_IP="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$P-server")"
printf 'HOSTNAME=live.example.com\nEXTERNAL_IP=%s\nACME_EMAIL=ops@example.com\nGATE_PORT=51900\nGATE_SUBNET=10.90.0.0/24\nGATE_DEVICE_SUBNET=10.99.0.0/24\n' "$SERVER_IP" > "$WORK/envs/live/env.properties"
ok "five containers, server at $SERVER_IP"

echo "== the gate"
out="$(gate init)" || { fail "init: $out"; exit 1; }
says "host-setup finds the tools" "nft: nftables" host-setup
join() { # <container> <name> <role> <address> [ports]: a key made in the container, the peer added here
  local pub
  pub="$(in_c "$1" sh -c 'umask 077; awg genkey > /root/key; awg pubkey < /root/key')"
  gate add-peer "$2" --role "$3" --address "$4" --public-key "$pub" ${5:+--ports "$5"} --no-apply >/dev/null
}
dial() { # <container> <name>: the settings client-config prints, with the container's own key, through awg-quick
  gate client-config "$2" | in_c "$1" sh -c 'umask 077; mkdir -p /etc/amnezia/amneziawg; key="$(cat /root/key)"; sed "s|<the private key of this device>|$key|" > /etc/amnezia/amneziawg/gate0.conf; awg-quick up gate0 2>&1' >/dev/null \
    || fail "awg-quick up in $1"
}
join laptop laptop operator 10.99.0.10
join w1 worker1 node 10.90.0.50
join w2 worker2 node 10.90.0.51 tcp/9696
join store store target 10.99.0.5 tcp/42422
says "up: the unit's lines bring the tunnel up with four peers" "4 peer(s)" up
[[ $failures -eq 0 ]] || { in_c server cat /var/log/gate.log 2>/dev/null || true; echo "the gate did not come up: stopping here"; exit 1; }
says "up again changes nothing" "changed: nothing" up
for pair in "laptop laptop" "w1 worker1" "w2 worker2" "store store"; do
  # shellcheck disable=SC2086
  dial $pair
done
says "check: host and files agree" "the host matches the files: 4 peer(s)" check

echo "== who reaches what"
S=10.90.0.1; L=10.99.0.10; W1=10.90.0.50; W2=10.90.0.51; T=10.99.0.5
tcp() { in_c "$1" nc -z -w 2 "$2" "$3" >/dev/null 2>&1; }
no_tcp() { ! tcp "$@"; }
udp() { # <from> <to-container> <to-address>: one datagram to 8472 arrives
  local tag="m$RANDOM$RANDOM"
  in_c "$1" sh -c "echo $tag | nc -u -w 1 $3 8472" >/dev/null 2>&1 || true
  sleep 0.5
  in_c "$2" grep -q "$tag" /tmp/udp8472
}
no_udp() { ! udp "$@"; }
check "operator: ping to the server" quiet in_c laptop ping -c 1 -W 3 $S
check "node: ping to the server" quiet in_c w1 ping -c 1 -W 3 $S
check "operator -> server, any port (8080)" tcp laptop $S 8080
check "operator -> server, 22" tcp laptop $S 22
check "node -> server 6443" tcp w1 $S 6443
check "node -> server 443" tcp w1 $S 443
check "node -> server flannel (udp 8472)" udp w1 server $S
check "node -> server 22: dropped" no_tcp w1 $S 22
check "node -> server 8080: dropped" no_tcp w1 $S 8080
check "target -> server 22: dropped" no_tcp store $S 22
check "target -> server 6443: dropped" no_tcp store $S 6443
check "server -> node kubelet (10250)" tcp server $W1 10250
check "server -> node exporter (9100)" tcp server $W1 9100
check "server -> node flannel (udp 8472)" udp server w1 $W1
check "server -> node 22: refused" no_tcp server $W1 22
check "server -> node's extra port (9696 on worker2)" tcp server $W2 9696
check "server -> the same port on the other node: refused" no_tcp server $W1 9696
check "server -> target's port (42422)" tcp server $T 42422
check "server -> target 22: refused" no_tcp server $T 22
check "server -> operator 22: refused" no_tcp server $L 22
check "operator -> node through the server (22)" tcp laptop $W1 22
check "operator -> node through the server (10250)" tcp laptop $W2 10250
check "node -> node flannel through the server (udp 8472)" udp w1 w2 $W2
check "node -> node 10250: dropped" no_tcp w1 $W2 10250
check "node -> operator: dropped" no_tcp w1 $L 22
check "node -> target: dropped" no_tcp w1 $T 42422
check "operator -> target: dropped" no_tcp laptop $T 42422
check "target -> node: dropped" no_tcp store $W1 10250
# A peer that sends from another peer's address: the tunnel itself drops it (one address a key).
in_c w1 ip address add 10.99.0.10/32 dev gate0
check "a node with the operator's address as source reaches nothing new" bash -c '! docker exec -i "$1" nc -z -w 2 -s 10.99.0.10 10.90.0.1 22 >/dev/null 2>&1' _ "$P-w1"
in_c w1 ip address del 10.99.0.10/32 dev gate0
# Nothing leaves the tunnel for the server's other network.
GW="$(in_c server sh -c "ip -4 route show default | awk '{print \$3}'")"
check "a peer cannot use the server as a way out (forward to another interface)" bash -c '! docker exec -i "$1" sh -c "ip route add $2/32 dev gate0 && ping -c 1 -W 2 -q $2" >/dev/null 2>&1' _ "$P-laptop" "$GW"

echo "== one peer changes, the others stay"
hs() { in_c server awg show gate0 latest-handshakes | awk -v k="$1" '$1 == k {print $2}'; }
wkey="$(awk '$1 == "worker1" {print $4}' "$WORK/envs/live/gate/peers")"
before="$(hs "$wkey")"
gate remove-peer store >/dev/null || fail "remove-peer"
check "a removed peer is out of the tunnel" bash -c '! docker exec -i "$1" awg show gate0 allowed-ips | grep -q 10.99.0.5' _ "$P-server"
check "... and its rule is out of the table" bash -c '! docker exec -i "$1" nft list table inet infra_gate | grep -q 42422' _ "$P-server"
check "... and its route is gone" bash -c '! docker exec -i "$1" ip route show dev gate0 | grep -q 10.99.0.5' _ "$P-server"
check "the others kept their session (no new handshake forced)" [ "$(hs "$wkey")" = "$before" ]
check "the others still pass" tcp w1 $S 6443
check "the removed peer reaches nothing" bash -c '! docker exec -i "$1" ping -c 1 -W 2 -q 10.90.0.1 >/dev/null 2>&1' _ "$P-store"
# The slot of a CI node gets a new key: the old key is out, the new one in, on the same address.
newpub="$(in_c w2 sh -c 'umask 077; awg genkey > /root/key; awg pubkey < /root/key')"
gate add-peer worker2 --role node --public-key "$newpub" --replace >/dev/null || fail "add-peer --replace"
check "--replace: the old key no longer passes" no_tcp w2 $S 6443
in_c w2 awg-quick down gate0 >/dev/null 2>&1 || true
dial w2 worker2
check "--replace: the new key passes on the same address" tcp w2 $S 6443
says "check after the changes" "3 peer(s)" check
out="$(gate status)"; check "status names the peers and prints no key of the server" bash -c '[[ "$1" == *"peer worker1 (node)"* && "$1" != *PrivateKey* ]]' _ "$out"

echo "== drift, restart, down"
in_c server awg set gate0 peer "$wkey" allowed-ips 10.90.0.0/24
if out="$(gate check)"; then fail "check missed a widened peer"; else check "check finds a peer widened by hand" contains "$out" "worker1 (node) may send from 10.90.0.0/24"; fi
gate up >/dev/null; says "up puts it back" "the host matches the files" check
out="$(gate up --restart)" || fail "up --restart: $out"
# The server forgot every session; a peer notices when its packets stay unanswered and dials again.
t0=$SECONDS; back=false
while (( SECONDS - t0 < 60 )); do if tcp w1 $S 6443; then back=true; break; fi; done
if [[ $back == true ]]; then ok "after a restart a peer comes back by itself ($((SECONDS - t0)) s)"; else fail "after a restart a peer did not come back within 60 s"; fi
# Another program holds the port for the first seconds of a start: the helper waits for it.
in_c server systemctl stop infra-gate.service
docker exec -d "$P-server" sh -c 'timeout 4 nc -ul 51900 >/dev/null 2>&1'; sleep 0.5
says "a port that is held for a moment delays the start, it does not fail it" "3 peer(s)" up
check "(the port was held: the tunnel program was refused it at first)" in_c server grep -q "address already in use" /var/log/gate.log
# The obfuscation settings must be the same on both ends: a peer without them gets nothing.
in_c w1 sh -c 'awg-quick down gate0 >/dev/null 2>&1; sed -i "/^\(Jc\|Jmin\|Jmax\|S1\|S2\|H[1-4]\) = /d" /etc/amnezia/amneziawg/gate0.conf; awg-quick up gate0 >/dev/null 2>&1' || true
check "a peer without the obfuscation settings (plain WireGuard) gets no session" no_tcp w1 $S 6443
out="$(gate down --confirm live)" || fail "down: $out"
check "down: no interface, no table, no key on the host" bash -c '! docker exec -i "$1" sh -c "ip link show gate0 || nft list table inet infra_gate || test -e /etc/infra-gate" >/dev/null 2>&1' _ "$P-server"

echo
if [[ $failures -gt 0 ]]; then echo "$failures check(s) FAILED"; exit 1; fi
echo "all checks passed"
