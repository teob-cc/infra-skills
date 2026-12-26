#!/usr/bin/env bash
# Runs tools/gate/gate.sh against real tools: amneziawg-go, awg, nft and ip in Linux containers
# on this machine. One container is the server; four are peers (an operator, two nodes, a target).
# It shows what tests/gate/run.sh cannot: that nft accepts the firewall table, that the tunnel
# comes up from the unit's own lines, that each kind of peer reaches what the rules allow and
# nothing else, and that adding or removing a peer does not cut the others.
# Then a second gate, linked to the first, with a host on each, a target, a machine of the first
# gate's own network and a machine that stands for the Internet: what passes from one gate to the
# other, what the exit lets out and for whom, and what a gate without its rules can do to the other.
#
# Not a host: no systemd (live/systemctl runs the unit's Exec lines), no ufw, and "ssh" is
# docker exec. Keys are made for the run and gone with the containers.
#
# Usage: tests/gate/live.sh [--keep]     (needs docker; pulls the image below and Alpine packages)
# GATE_TEST_INTERNET=NETWORK: the docker network that stands for the Internet (203.0.113.0/24).
# GATE_TEST_BINARIES=DIR: the server runs amneziawg-go and awg from DIR (tools/gate/build-binaries.sh).
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
TOOL="$REPO/tools/gate/gate.sh"
IMAGE="${GATE_TEST_IMAGE:-amneziavpn/amneziawg-go:3.1.20260828}"
P="${GATE_TEST_PREFIX:-gate-test}"
INTERNET="${GATE_TEST_INTERNET:-203.0.113.0/24}"
KEEP=false; [[ "${1:-}" != --keep ]] || KEEP=true
WORK="$(mktemp -d -t gate-live-XXXX)"
cleanup() {
  if [[ $KEEP == true ]]; then echo "kept: containers ${P}-*, files in $WORK"; return; fi
  docker rm -f "$P-server" "$P-laptop" "$P-w1" "$P-w2" "$P-store" "$P-gate2" "$P-box" "$P-hostb" "$P-cam" "$P-web" >/dev/null 2>&1 || true
  docker network rm "$P-net" "$P-lan" "$P-inet" >/dev/null 2>&1 || true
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
# The last argument is the remote command, the one before it the target; stdin is the host script.
target="\${*: -2:1}"
c="\$(awk -v a="\${target#*@}" '\$1 == a {print \$2}' "$WORK/hosts")"
[ -n "\$c" ] || { echo "ssh stand-in: no container at \$target" >&2; exit 255; }
exec docker exec -i "\$c" sh -c "\${@: -1}"
SSH
chmod +x "$WORK/bin/ssh"
# docker finds its endpoint through HOME: keep it before HOME changes.
DOCKER_HOST="${DOCKER_HOST:-$(docker context inspect -f '{{.Endpoints.docker.Host}}')}"; export DOCKER_HOST
export HOME="$WORK/home" INFRA_ENVS_ROOT="$WORK/envs" PATH="$WORK/bin:$PATH" STUB_LOG="$WORK/log"
printf 'creation_rules:\n  - age: age1test\n' > "$WORK/.sops.yaml"
gate() { "$TOOL" "${GATE_ENV:-live}" "$@" 2>&1; } # GATE_ENV=far: the second gate

echo "== containers"
docker network create "$P-net" >/dev/null
docker network create "$P-lan" >/dev/null
docker network create --subnet "$INTERNET" "$P-inet" >/dev/null
machine() { # <name> <forwarding: 0 or 1> [network]
  docker run -d --platform linux/amd64 --name "$P-$1" --network "${3:-$P-net}" --cpus 1 --memory 256m \
    --cap-add NET_ADMIN --device /dev/net/tun --sysctl net.ipv4.ip_forward="$2" --init \
    --entrypoint sleep "$IMAGE" 3600 >/dev/null
  in_c "$1" apk add --no-cache -q nftables iproute2 netcat-openbsd coreutils >/dev/null
  # Something answers on every port the checks try, so a refusal is the firewall's and not a closed port.
  for port in 22 443 6443 8080 9100 9696 10250 42422; do docker exec -d "$P-$1" nc -lk "$port"; done
  docker exec -d "$P-$1" sh -c 'nc -ulk 8472 > /tmp/udp8472'
}
as_gate() { # <container>: the stand-in for systemd, and the tunnel programs where the unit looks for them
  docker cp -q "$HERE/live/systemctl" "$P-$1:/usr/local/bin/systemctl"
  in_c "$1" mkdir -p /etc/systemd/system
  if [[ -n "${GATE_TEST_BINARIES:-}" ]]; then
    # A gate runs the programs tools/gate/build-binaries.sh built; the peers run the image's own.
    docker cp -q "$GATE_TEST_BINARIES/amneziawg-go" "$P-$1:/usr/local/bin/amneziawg-go"
    docker cp -q "$GATE_TEST_BINARIES/awg" "$P-$1:/usr/local/bin/awg"
  else
    in_c "$1" ln -s /usr/bin/amneziawg-go /usr/local/bin/amneziawg-go
  fi
}
addr_of() { docker inspect -f "{{(index .NetworkSettings.Networks \"$2\").IPAddress}}" "$P-$1"; } # <container> <network>
for c in server gate2; do machine "$c" 1; as_gate "$c"; done
for c in laptop w1 w2 store box hostb; do machine "$c" 0; done
machine cam 0 "$P-lan"; machine web 0 "$P-inet"
SERVER_IP="$(addr_of server "$P-net")"; GATE2_IP="$(addr_of gate2 "$P-net")"
printf '%s %s\n%s %s\n' "$SERVER_IP" "$P-server" "$GATE2_IP" "$P-gate2" > "$WORK/hosts"
printf 'HOSTNAME=live.example.com\nEXTERNAL_IP=%s\nACME_EMAIL=ops@example.com\nGATE_PORT=51900\nGATE_SUBNET=10.90.0.0/24\nGATE_DEVICE_SUBNET=10.99.0.0/24\n' "$SERVER_IP" > "$WORK/envs/live/env.properties"
ok "ten containers, the first gate at $SERVER_IP, the second at $GATE2_IP"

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
check "node -> target through the server, its port (42422)" tcp w1 $T 42422
check "node -> target, another port: dropped" no_tcp w1 $T 22
# The gate lets an operator through to a target. This one has an address of the device network,
# and a target sends only to the gate's own network and to what is behind its links.
check "operator at an address of the device network -> target: no answer" no_tcp laptop $T 42422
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

echo "== a second gate, linked to the first"
# The first gate dials the second. A host on each, a target on the second, a machine of the first
# gate's own network that it answers for, and the first gate is an exit to a machine that stands
# for the Internet.
docker network connect "$P-lan" "$P-server"; docker network connect "$P-inet" "$P-server"
CAM_IP="$(addr_of cam "$P-lan")"; WEB="$(addr_of web "$P-inet")"
mkdir -p "$WORK/envs/far"
printf 'HOSTNAME=far.example.com\nEXTERNAL_IP=%s\nACME_EMAIL=ops@example.com\nGATE_PORT=51901\nGATE_SUBNET=10.91.0.0/24\n' "$GATE2_IP" > "$WORK/envs/far/env.properties"
out="$(GATE_ENV=far gate init --params-from live)" || { fail "init of the second gate: $out"; exit 1; }
quietly() { local out; out="$("$@" 2>&1)" || fail "$* : $out"; }
quietly gate add-peer gateb --role link --public-key "$(cat "$WORK/envs/far/gate/server.pub")" --address 10.91.0.1 --networks 10.91.0.0/24 --endpoint "$GATE2_IP:51901" --no-apply
join box box host 10.90.0.60 tcp/22
quietly gate add-peer store --role target --behind gateb --address 10.91.0.5 --ports tcp/42422 --no-apply
quietly gate add-peer cam --role target --lan "$CAM_IP" --address 10.90.0.200 --ports tcp/8080 --no-apply
printf 'GATE_EXIT=yes\n' >> "$WORK/envs/live/env.properties"
# The second gate gets the line the first one prints for it, and the first gate's device network.
line="$(gate client-config gateb | grep 'add-peer live ')"
check "client-config of a link prints the call for the other gate, which is not told to dial" bash -c '[[ "$1" == *"--networks 10.90.0.0/24" ]]' _ "$line"
# shellcheck disable=SC2086
quietly "$TOOL" far ${line#*<its environment> },10.99.0.0/24 --no-apply
in_c store awg-quick down gate0 >/dev/null 2>&1 || true
GATE_ENV=far join hostb hostb host 10.91.0.60
GATE_ENV=far join store store target 10.91.0.5 tcp/42422
quietly "$TOOL" far add-peer cam --role target --behind live --address 10.90.0.200 --ports tcp/8080 --no-apply
before="$(hs "$wkey")"; f0=$failures
says "up of the first gate: five peers have a tunnel, one of them the other gate" "5 peer(s)" up
check "... and the peers that stay kept their session" [ "$(hs "$wkey")" = "$before" ]
GATE_ENV=far says "up of the second gate: the first gate, a host, a target" "3 peer(s)" up
[[ $failures -eq $f0 ]] || { in_c gate2 cat /var/log/gate.log 2>/dev/null || true; echo "the gates did not come up: stopping here"; exit 1; }
# The peers of before take their new settings (more networks to send to); the new ones dial.
for c in laptop w1; do in_c "$c" awg-quick down gate0 >/dev/null 2>&1 || true; done
dial laptop laptop; dial w1 worker1; dial box box
GATE_ENV=far dial hostb hostb; GATE_ENV=far dial store store
says "check: the first gate matches its files" "the host matches the files: 5 peer(s)" check
GATE_ENV=far says "check: the second gate matches its files" "the host matches the files: 3 peer(s)" check
G2=10.91.0.1; BOX=10.90.0.60; HB=10.91.0.60; TB=10.91.0.5; CAM=10.90.0.200
t0=$SECONDS; while (( SECONDS - t0 < 20 )) && ! quiet in_c server ping -c 1 -W 2 $G2; do :; done
check "the gates reach each other" quiet in_c server ping -c 1 -W 3 $G2
check "operator on one gate -> host on the other, any port (22), with the answer" tcp laptop $HB 22
check "operator on one gate -> host on the other (8080)" tcp laptop $HB 8080
check "operator on one gate -> target on the other" tcp laptop $TB 22
check "operator on one gate -> the other gate itself" tcp laptop $G2 8080
check "operator -> host of its own gate" tcp laptop $BOX 8080
check "host -> target behind the other gate, its port (42422)" tcp box $TB 42422
check "host -> target behind the other gate, another port: dropped" no_tcp box $TB 22
check "node -> target behind the other gate, its port" tcp w1 $TB 42422
check "node -> target behind the other gate, another port: dropped" no_tcp w1 $TB 22
check "host -> host on the other gate: dropped" no_tcp box $HB 22
check "host -> the other gate itself: dropped" no_tcp box $G2 22
check "host -> node of its own gate: dropped" no_tcp box $W1 10250
check "host -> operator: dropped" no_tcp box $L 22
check "host: ping to its gate" quiet in_c box ping -c 1 -W 3 $S
check "host -> its gate, 22: dropped" no_tcp box $S 22
check "host -> its gate, 6443: dropped" no_tcp box $S 6443
check "server -> host's listed port (22)" tcp server $BOX 22
check "server -> host, another port: refused" no_tcp server $BOX 8080
check "server -> target behind the other gate, its port" tcp server $TB 42422
check "server -> target behind the other gate, another port: refused" no_tcp server $TB 22
check "host on the second gate -> host on the first: dropped" no_tcp hostb $BOX 22
check "host on the second gate -> the first gate itself: dropped" no_tcp hostb $S 22
check "target -> host of its own gate: dropped" no_tcp store $HB 22
check "target -> host on the other gate: dropped" no_tcp store $BOX 22
# The machine of the first gate's own network has no tunnel and no route back: the gate answers
# for 10.90.0.200 and sends on with its own address.
check "operator -> the machine the gate answers for, its port (8080)" tcp laptop $CAM 8080
check "operator -> that machine, another port: dropped" no_tcp laptop $CAM 22
check "host -> that machine, its port" tcp box $CAM 8080
check "host on the other gate -> that machine, its port (a target behind a link there)" tcp hostb $CAM 8080
check "host on the other gate -> that machine, another port: dropped" no_tcp hostb $CAM 22
check "the gate's own server -> that machine by the tunnel's address" tcp server $CAM 8080
# The server hands two ports of its own address to a machine behind it, as a cluster does with
# its pods and Docker with its containers. A stand-in table does it here: 443 and 8443 go to the
# machine of the other network, port 8080. The gate judges such a packet as one to the server.
in_c server nft -f - <<NFT
table ip standin {
	chain pre { type nat hook prerouting priority -110; policy accept;
		iifname "gate0" ip daddr $S tcp dport { 443, 8443 } dnat to $CAM_IP:8080
	}
	chain post { type nat hook postrouting priority 90; policy accept;
		ip daddr $CAM_IP tcp dport 8080 ct status dnat masquerade
	}
}
NFT
check "operator -> a port of the server that the server hands to a pod (8443)" tcp laptop $S 8443
check "node -> 443 of the server, handed to a pod" tcp w1 $S 443
check "node -> another port that is handed on (8443): dropped" no_tcp w1 $S 8443
check "host -> 443 of the server, handed to a pod: dropped" no_tcp box $S 443
check "host on the other gate -> the same: dropped" no_tcp hostb $S 443
in_c server nft delete table ip standin
# The exit. The laptop takes what client-config --exit prints (awg's part; the routes by hand:
# a container has no place for awg-quick's routing of everything). The Internet machine has no
# route to the tunnel's addresses, so an answer shows that the gate sent on with its own address.
gate client-config laptop --exit | in_c laptop bash -c 'umask 077; key="$(cat /root/key)"; sed "s|<the private key of this device>|$key|" > /etc/amnezia/amneziawg/gate0.conf; awg syncconf gate0 <(awg-quick strip gate0)' >/dev/null 2>&1 || fail "the exit settings in the laptop"
check "exit: the device sends everything to the gate, IPv6 too" bash -c 'a="$(docker exec -i "$1" awg show gate0 allowed-ips)"; [[ "$a" == *"0.0.0.0/0"* && "$a" == *"::/0"* ]]' _ "$P-laptop"
in_c laptop ip route add "$INTERNET" dev gate0; in_c laptop ip route add "$CAM_IP/32" dev gate0
check "exit: operator -> the Internet machine, through the gate" tcp laptop "$WEB" 8080
check "exit: operator -> a private address by the same way: dropped" no_tcp laptop "$CAM_IP" 8080
check "exit: operator -> the machine the gate answers for, as before" tcp laptop $CAM 8080
check "exit: operator -> host on the other gate, as before" tcp laptop $HB 22
APUB="$(cat "$WORK/envs/live/gate/server.pub")"
in_c box sh -c "awg set gate0 peer '$APUB' allowed-ips 0.0.0.0/0 && ip route add $INTERNET dev gate0" || fail "widening the host's tunnel"
check "exit: a host that sends everything to the gate does not get out" no_tcp box "$WEB" 8080
check "... while its tunnel works" quiet in_c box ping -c 1 -W 3 $S
in_c w1 sh -c "awg set gate0 peer '$APUB' allowed-ips 0.0.0.0/0 && ip route add $INTERNET dev gate0" || fail "widening the node's tunnel"
check "exit: nor does a node" no_tcp w1 "$WEB" 8080
in_c hostb sh -c "awg set gate0 peer '$(cat "$WORK/envs/far/gate/server.pub")' allowed-ips 0.0.0.0/0 && ip route add $INTERNET dev gate0" || fail "widening the tunnel of the host on the second gate"
check "a gate that is no exit lets nothing out" no_tcp hostb "$WEB" 8080
# What one gate can do to the other when it is taken over: here the second gate loses its rules.
in_c gate2 nft delete table inet infra_gate
check "a gate without its rules reaches the other gate's server" tcp gate2 $S 22
check "... and its hosts" tcp gate2 $BOX 8080
check "... and its nodes" tcp gate2 $W1 22
check "... and the machine it answers for, on its port only" bash -c 'docker exec -i "$1" nc -z -w 2 10.90.0.200 8080 >/dev/null 2>&1 && ! docker exec -i "$1" nc -z -w 2 10.90.0.200 22 >/dev/null 2>&1' _ "$P-gate2"
check "... but no operator of the other gate" no_tcp gate2 $L 22
in_c gate2 sh -c "awg set gate0 peer '$APUB' allowed-ips 0.0.0.0/0 && ip route add $INTERNET dev gate0" || fail "widening the second gate's link"
check "... and it does not get out by the other gate's exit" no_tcp gate2 "$WEB" 8080
check "... while the link works" tcp gate2 $S 22
in_c gate2 ip route del "$INTERNET" dev gate0
if out="$(GATE_ENV=far gate check)"; then fail "check missed the missing rules"; else ok "check on the second gate finds its rules missing"; fi
GATE_ENV=far gate up >/dev/null; GATE_ENV=far says "up puts the rules back" "the host matches the files" check
check "... and a host there is held again" no_tcp hostb $BOX 22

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
says "a port that is held for a moment delays the start, it does not fail it" "5 peer(s)" up
check "(the port was held: the tunnel program was refused it at first)" in_c server grep -q "address already in use" /var/log/gate.log
# The obfuscation settings must be the same on both ends: a peer without them gets nothing.
in_c w1 sh -c 'awg-quick down gate0 >/dev/null 2>&1; sed -i "/^\(Jc\|Jmin\|Jmax\|S1\|S2\|H[1-4]\) = /d" /etc/amnezia/amneziawg/gate0.conf; awg-quick up gate0 >/dev/null 2>&1' || true
check "a peer without the obfuscation settings (plain WireGuard) gets no session" no_tcp w1 $S 6443
out="$(gate down --confirm live)" || fail "down: $out"
check "down: no interface, no table, no key on the host" bash -c '! docker exec -i "$1" sh -c "ip link show gate0 || nft list table inet infra_gate || test -e /etc/infra-gate" >/dev/null 2>&1' _ "$P-server"
out="$(GATE_ENV=far gate down --confirm far)" || fail "down of the second gate: $out"
check "down of the second gate: the same" bash -c '! docker exec -i "$1" sh -c "ip link show gate0 || nft list table inet infra_gate || test -e /etc/infra-gate" >/dev/null 2>&1' _ "$P-gate2"

echo
if [[ $failures -gt 0 ]]; then echo "$failures check(s) FAILED"; exit 1; fi
echo "all checks passed"
