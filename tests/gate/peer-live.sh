#!/usr/bin/env bash
# Runs tools/gate/peer.sh against real tools: amneziawg-go, awg and ip in Linux containers on this
# machine. Two containers are servers with a gate each, set up by tools/gate/gate.sh as in
# tests/gate/live.sh; a third is the machine that dials them, set up by peer.sh alone. It shows
# what tests/gate/peer-run.sh cannot: that the machine installs the programs it was sent and makes
# its own key, that the tunnel comes up from the unit's own lines and reaches the gate, that a
# second "up" forces no new handshake, that two gates work on one interface and one can leave
# without the other noticing, and that "down" leaves nothing but the key.
#
# Not a host: no systemd (peer-live/systemctl and live/systemctl run the units' Exec lines), no
# ufw, and "ssh" and "rsync" are docker exec and docker cp. Keys are made for the run and gone
# with the containers.
#
# Usage: tests/gate/peer-live.sh [--keep]     (needs docker; pulls the image below and Alpine packages)
# GATE_TEST_BINARIES=DIR: the machine gets amneziawg-go and awg from DIR (tools/gate/build-binaries.sh),
# and the servers run them too. Without it, the image's own programs are sent to the machine.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
TOOL="$REPO/tools/gate/peer.sh"
GATE="$REPO/tools/gate/gate.sh"
IMAGE="${GATE_TEST_IMAGE:-amneziavpn/amneziawg-go:3.1.20260828}"
P="${GATE_TEST_PREFIX:-gatepeer}"
KEEP=false; [[ "${1:-}" != --keep ]] || KEEP=true
WORK="$(mktemp -d -t gate-peer-live-XXXX)"
cleanup() {
  if [[ $KEEP == true ]]; then echo "kept: containers ${P}-*, files in $WORK"; return; fi
  docker rm -f "$P-one" "$P-two" "$P-box" >/dev/null 2>&1 || true
  docker network rm "$P-net" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

failures=0
ok() { echo "ok    $*"; }
fail() { echo "FAIL  $*"; failures=$((failures + 1)); }
check() { local d="$1"; shift; if "$@"; then ok "$d"; else fail "$d"; fi; }
contains() { [[ "$1" == *"$2"* ]]; }
lacks() { [[ "$1" != *"$2"* ]]; }
quiet() { "$@" >/dev/null 2>&1; }
in_c() { local c="$1"; shift; docker exec -i "$P-$c" "$@"; }

# --- This side: a fake envs repo, stand-in sops, and "ssh" and "rsync" that are docker ----------
mkdir -p "$WORK/home/.ssh" "$WORK/bin" "$WORK/envs/one" "$WORK/envs/two"
: > "$WORK/home/.ssh/id_ed25519"; : > "$WORK/home/.ssh/id_ed25519.pub"
cp "$HERE/stubs/sops" "$HERE/peer-live/ssh" "$HERE/peer-live/rsync" "$WORK/bin/"
# docker finds its endpoint through HOME: keep it before HOME changes.
DOCKER_HOST="${DOCKER_HOST:-$(docker context inspect -f '{{.Endpoints.docker.Host}}')}"; export DOCKER_HOST
export HOME="$WORK/home" INFRA_ENVS_ROOT="$WORK/envs" PATH="$WORK/bin:$PATH" STUB_LOG="$WORK/log" GATE_TEST_HOSTS="$WORK/hosts"
printf 'creation_rules:\n  - age: age1test\n' > "$WORK/.sops.yaml"
gate() { "$GATE" "$@" 2>&1; }
# Everything peer.sh prints in this run is kept, to look for the private key in it at the end.
peer() { "$TOOL" box "$@" --ssh-host "$BOX_IP" 2>&1 | tee -a "$WORK/peer.out"; }
says() { # <description> <text> <peer.sh args...>: the command succeeds and its output holds the text
  local d="$1" want="$2" out; shift 2
  if out="$(peer "$@")"; then check "$d" contains "$out" "$want"; else fail "$d: $out"; fi
}
refuses() { # <description> <text> <peer.sh args...>
  local d="$1" want="$2" out; shift 2
  if out="$(peer "$@")"; then fail "$d: was not refused"; else check "$d" contains "$out" "$want"; fi
}

echo "== containers"
docker network create "$P-net" >/dev/null
: > "$GATE_TEST_HOSTS"
for c in one two box; do
  fwd=1; init=(); [[ $c != box ]] || { fwd=0; init=(--init); } # an init collects the tunnel program when the unit stops
  docker run -d --platform linux/amd64 --name "$P-$c" --network "$P-net" --cpus 1 --memory 256m \
    --cap-add NET_ADMIN --device /dev/net/tun --sysctl net.ipv4.ip_forward=$fwd ${init[@]+"${init[@]}"} \
    --entrypoint sleep "$IMAGE" 3600 >/dev/null
  in_c "$c" apk add --no-cache -q nftables iproute2 netcat-openbsd coreutils >/dev/null
  docker exec -d "$P-$c" nc -lk 8080
  in_c "$c" mkdir -p /etc/systemd/system
  echo "$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$P-$c") $P-$c" >> "$GATE_TEST_HOSTS"
done
ip_of() { awk -v c="$P-$1" '$2 == c { print $1 }' "$GATE_TEST_HOSTS"; }
BOX_IP="$(ip_of box)"
BINARIES="${GATE_TEST_BINARIES:-}"
if [[ -z "$BINARIES" ]]; then
  # No built programs: the image's own are what the machine is sent.
  BINARIES="$WORK/binaries"; mkdir -p "$BINARIES"
  docker cp -q -L "$P-box:/usr/bin/amneziawg-go" "$BINARIES/amneziawg-go"
  docker cp -q -L "$P-box:/usr/bin/awg" "$BINARIES/awg"
  in_c box sh -c 'cd /usr/bin && sha256sum amneziawg-go awg' > "$BINARIES/SHA256SUMS"
fi
for c in one two; do
  docker cp -q "$HERE/live/systemctl" "$P-$c:/usr/local/bin/systemctl"
  if [[ -n "${GATE_TEST_BINARIES:-}" ]]; then
    docker cp -q "$BINARIES/amneziawg-go" "$P-$c:/usr/local/bin/amneziawg-go"
    docker cp -q "$BINARIES/awg" "$P-$c:/usr/local/bin/awg"
  else
    in_c "$c" ln -s /usr/bin/amneziawg-go /usr/local/bin/amneziawg-go
  fi
done
# The machine starts without the programs: what runs there later is what host-setup installed.
docker cp -q "$HERE/peer-live/systemctl" "$P-box:/usr/local/bin/systemctl"
in_c box rm -f /usr/bin/amneziawg-go /usr/bin/awg /usr/bin/awg-quick
printf 'HOSTNAME=one.example.com\nEXTERNAL_IP=%s\nACME_EMAIL=ops@example.com\nGATE_PORT=51900\nGATE_SUBNET=10.90.0.0/24\nGATE_DEVICE_SUBNET=10.99.0.0/24\n' "$(ip_of one)" > "$WORK/envs/one/env.properties"
printf 'HOSTNAME=two.example.com\nEXTERNAL_IP=%s\nACME_EMAIL=ops@example.com\nGATE_PORT=51901\nGATE_SUBNET=10.91.0.0/24\nGATE_DEVICE_SUBNET=10.99.0.0/24\n' "$(ip_of two)" > "$WORK/envs/two/env.properties"
ok "three containers: gates at $(ip_of one) and $(ip_of two), the machine at $BOX_IP"

echo "== two gates, no peers yet"
out="$(gate one init)" || { fail "init of one: $out"; exit 1; }
# The second gate takes the obfuscation settings of the first: a device has one set for all its gates.
out="$(gate two init --params-from one)" || { fail "init of two: $out"; exit 1; }
for e in one two; do
  out="$(gate $e host-setup)" || fail "host-setup of the gate of $e: $out"
  out="$(gate $e up)" || { fail "up of the gate of $e: $out"; in_c $e cat /var/log/gate.log 2>/dev/null || true; }
done
[[ $failures -eq 0 ]] || { echo "the gates did not come up: stopping here"; exit 1; }
ok "both gates are up"
G1=10.90.0.1; G2=10.91.0.1; A=10.99.0.20
K1="$(cat "$WORK/envs/one/gate/server.pub")"; K2="$(cat "$WORK/envs/two/gate/server.pub")"

echo "== host-setup on the machine"
refuses "without the programs on the machine host-setup says what it needs" "host-setup --binaries DIR" host-setup --env one
out="$(peer host-setup --env one --env two --binaries "$BINARIES")" || { fail "host-setup: $out"; exit 1; }
PUB="$(sed -n 's/^\[peer\] public key: //p' <<<"$out")"
check "the programs are installed from --binaries, with their checksums" in_c box sh -c 'cd /usr/local/bin && sha256sum -c --quiet /usr/local/lib/infra-gate-peer/SHA256SUMS && [ ! -e /usr/local/lib/infra-gate-peer/staging ]'
check "the key is made on the machine: for root only, in a directory for root only" [ "$(in_c box stat -c %a /etc/infra-gate-peer /etc/infra-gate-peer/key | tr '\n' ' ')" = "700 600 " ]
check "it prints the public key of that key" [ "$PUB" = "$(in_c box sh -c 'awg pubkey < /etc/infra-gate-peer/key')" ]
check "it prints the add-peer call for each environment" bash -c '[[ "$1" == *"tools/gate/gate.sh one add-peer box --role <operator, node or target> --public-key $2"* && "$1" == *"tools/gate/gate.sh two add-peer box "* ]]' _ "$out" "$PUB"
out="$(peer host-setup --env one)" || fail "a second host-setup: $out"
check "a second host-setup keeps the key and prints the same public key" bash -c '[[ "$1" == *"stays as it is"* && "$1" == *"public key: $2"* ]]' _ "$out" "$PUB"
refuses "up before the peer is in the gate's file" "box is not in the peers of one" up --env one
check "... and nothing was installed for it" in_c box sh -c '[ ! -e /etc/infra-gate-peer/peer.conf ] && [ ! -e /etc/systemd/system/infra-gate-peer.service ]'

echo "== one gate"
join() { # <env>: the machine becomes a peer of the gate, an operator with the address of a device
  gate "$1" add-peer box --role operator --address $A --public-key "$PUB" --no-apply >/dev/null || fail "add-peer in $1"
  gate "$1" up >/dev/null || fail "up of the gate of $1 with the peer"
}
reach() { # <address>: a ping passes within about 15 seconds
  for _ in 1 2 3 4 5; do if quiet in_c box ping -c 1 -W 3 "$1"; then return 0; fi; done
  return 1
}
no_reach() { ! quiet in_c box ping -c 1 -W 2 "$1"; }
tcp() { quiet in_c box nc -z -w 3 "$1" 8080; }
hs() { in_c box awg show gatep0 latest-handshakes | awk -v k="$1" '$1 == k { print $2 }'; }
# What a restart or a new handshake would change: the process, its port, the time of the handshake
# as the machine has it and as the gate has it.
session() { # <env> <gate key>
  echo "pid $(in_c box pidof amneziawg-go) port $(in_c box awg show gatep0 listen-port) here $(hs "$2") there $(in_c "$1" awg show gate0 latest-handshakes | awk -v k="$PUB" '$1 == k { print $2 }')"
}
join one; f0=$failures
says "up: the unit's own lines bring the tunnel up" "up: gatep0 $A/32, 1 gate(s); changed: peer.conf peer.env peer-apply infra-gate-peer.service" up --env one
[[ $failures -eq $f0 ]] || { in_c box cat /var/log/gate-peer.log 2>/dev/null || true; echo "the tunnel did not come up: stopping here"; exit 1; }
check "the machine reaches the gate (ping)" reach $G1
check "the machine reaches a port on the server through the gate" tcp $G1
check "the tunnel runs the program host-setup installed" [ "$(in_c box sh -c 'tr "\0" " " < /proc/$(pidof amneziawg-go)/cmdline')" = "/usr/local/bin/amneziawg-go -f gatep0 " ]
check "the interface has the peer's address, and the gate's MTU" bash -c '[[ "$1" == *"mtu 1280"* && "$1" == *"inet $2/32"* ]]' _ "$(in_c box ip address show dev gatep0)" "$A"
check "the settings are for root only" [ "$(in_c box stat -c %a /etc/infra-gate-peer/peer.conf)" = 600 ]
before="$(session one "$K1")"
sleep 2
says "a second up changes nothing" "changed: nothing" up --env one
check "... same process, same port, no new handshake on either end ($before)" [ "$(session one "$K1")" = "$before" ]
check "... and the gate still answers" tcp $G1

echo "== two gates on one interface"
refuses "up with a gate that does not know the peer yet" "box is not in the peers of two" up --env one --env two
check "... leaves the tunnel as it was" [ "$(session one "$K1")" = "$before" ]
join two
says "up with a second gate" "2 gate(s); changed: peer.conf peer.env" up --env one --env two
check "the second gate answers (ping)" reach $G2
check "the second gate answers (a port on its server)" tcp $G2
check "the first gate was not cut: same process, same port, no new handshake" [ "$(session one "$K1")" = "$before" ]
check "the first gate still answers" tcp $G1
out="$(peer status)" || fail "status: $out"
check "status: the interface and both gates with their endpoints" bash -c '[[ "$1" == *"interface: gatep0 $2/32"* && "$1" =~ "gate one: $3:51900, handshake "[0-9]+" s ago, received "[1-9] && "$1" =~ "gate two: $4:51901, handshake "[0-9]+" s ago, received "[1-9] ]]' _ "$out" "$A" "$(ip_of one)" "$(ip_of two)"
before2="$(session two "$K2")"
sleep 2
says "up again with both changes nothing" "changed: nothing" up --env one --env two
check "... no new handshake with either gate" [ "$(session one "$K1") $(session two "$K2")" = "$before $before2" ]

echo "== a gate leaves, a restart"
says "up without the first gate" "1 gate(s); changed: peer.conf peer.env" up --env two
check "the first gate is out of the tunnel, with its route" bash -c '[[ "$1" != *"$2"* && "$3" != *10.90.0.0/24* && "$3" == *10.91.0.0/24* ]]' _ "$(in_c box awg show gatep0 peers)" "$K1" "$(in_c box ip -4 route show dev gatep0)"
check "the machine no longer reaches the first gate" no_reach $G1
check "the gate that stays was not cut: same process, same port, no new handshake" [ "$(session two "$K2")" = "$before2" ]
check "the gate that stays still answers" tcp $G2
# A restart of the unit, as at boot: its own files are enough, nothing comes from this side.
in_c box systemctl restart infra-gate-peer.service || fail "the unit did not restart"
check "after a restart the unit brings the tunnel back by itself" reach $G2
check "... with address and route" bash -c '[[ "$1" == *"inet $2/32"* && "$3" == *10.91.0.0/24* ]]' _ "$(in_c box ip address show dev gatep0)" "$A" "$(in_c box ip -4 route show dev gatep0)"
# Another interface name is another unit: the one change that "up" applies with a restart.
refuses "a name that another interface has" "an interface eth0 is on this machine already" up --env two --iface eth0
check "... and the tunnel is as it was" reach $G2
says "another interface name: the tunnel restarts under it" "the unit changed: restarting the tunnel" up --env two --iface gatep1
check "... the old interface is gone, and the gate answers through the new one" bash -c '! docker exec "$1" ip link show gatep0 >/dev/null 2>&1 && docker exec "$1" ping -c 1 -W 3 "$2" >/dev/null 2>&1' _ "$P-box" $G2
says "status finds the interface that is installed" "interface: gatep1 $A/32" status
says "... and the first name again" "up: gatep0 $A/32, 1 gate(s); changed: peer.env infra-gate-peer.service" up --env two
check "... brings the gate back under it" reach $G2

echo "== the private key stays where it was made"
check "no command line on the machine carries it" in_c box sh -c '! cat /proc/[0-9]*/cmdline 2>/dev/null | tr "\0" "\n" | grep -qFf /etc/infra-gate-peer/key'
check "on the machine it is in the key file and the tunnel settings, and in no other file of the tunnel" [ "$(in_c box sh -c 'grep -rlF "$(cat /etc/infra-gate-peer/key)" /etc /usr/local /run /var/log 2>/dev/null | sort | tr "\n" " "')" = "/etc/infra-gate-peer/key /etc/infra-gate-peer/peer.conf " ]
in_c box cat /etc/infra-gate-peer/key > "$WORK/key"   # this run's key, to look for; gone with $WORK

echo "== down"
refuses "down without --confirm" "--confirm box" down
out="$(peer down --confirm box)" || fail "down: $out"
check "down: no interface, no process, no route" in_c box sh -c '! ip link show gatep0 >/dev/null 2>&1 && ! pidof amneziawg-go >/dev/null && [ -z "$(ip -4 route show | grep gatep0)" ]'
check "down: of the tunnel's files nothing is left but the key (and the checksums of the programs)" [ "$(in_c box sh -c 'find /etc/infra-gate-peer /usr/local/lib/infra-gate-peer /etc/systemd/system /run/gate-peer-test -type f | sort | tr "\n" " "')" = "/etc/infra-gate-peer/key /usr/local/lib/infra-gate-peer/SHA256SUMS " ]
check "down: the key is the one it was, and the programs stay" in_c box sh -c 'cmp -s /etc/infra-gate-peer/key - && [ -x /usr/local/bin/amneziawg-go ] && [ -x /usr/local/bin/awg ]' < "$WORK/key"
out="$(peer down --confirm box)" || fail "a second down: $out"
check "down again finds nothing to do and says so" contains "$out" "the tunnel is down and removed"
says "after down, up brings the tunnel back with the same key" "1 gate(s); changed: peer.conf peer.env peer-apply infra-gate-peer.service" up --env two
check "... and the gate answers" reach $G2
out="$(peer down --confirm box --forget-key --env one --env two)" || fail "down --forget-key: $out"
check "down --forget-key: the key and its directory are gone" in_c box sh -c '[ ! -e /etc/infra-gate-peer ] && ! ip link show gatep0 >/dev/null 2>&1'
check "... and it names the call that takes the peer out of each gate" contains "$out" $'tools/gate/gate.sh one remove-peer box\ntools/gate/gate.sh two remove-peer box'
check "the private key is in nothing peer.sh printed in this run" bash -c '! grep -qF "$(cat "$1")" "$2"' _ "$WORK/key" "$WORK/peer.out"

echo
if [[ $failures -gt 0 ]]; then echo "$failures check(s) FAILED"; exit 1; fi
echo "all checks passed"
