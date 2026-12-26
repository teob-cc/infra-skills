#!/usr/bin/env bash
# Runs tools/gate/peer.sh against real tools: amneziawg-go, awg and ip in Linux containers on this
# machine. Two containers are servers with a gate each, set up by tools/gate/gate.sh as in
# tests/gate/live.sh; a third is the machine that dials them, set up by peer.sh alone. It shows
# what tests/gate/peer-run.sh cannot: that the machine installs the programs it was sent and makes
# its own key, that the tunnel comes up from the unit's own lines and reaches the gate, that a
# second "up" forces no new handshake, that two gates work on one interface and one can leave
# without the other noticing, and that "down" leaves nothing but the key.
#
# A fourth container is a machine like a NAS: its login is not root and answers on another port,
# its sudo runs programs and refuses shells, it has no tun device node, no rsync that runs under
# sudo, no ufw and no nft. It is a "target" of the first gate, set up with --allow-in. It shows
# that the unit makes the device, that the allowed port answers through the tunnel and another
# one does not, that replies and ping pass, and that the rules are gone when the tunnel stops.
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
  docker rm -f "$P-one" "$P-two" "$P-box" "$P-nas" >/dev/null 2>&1 || true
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
# The same for the machine with a login and a port of its own.
nas() { "$TOOL" nas "$@" --ssh-host "$NAS_IP" --ssh-user admin --ssh-port 2222 2>&1 | tee -a "$WORK/peer.out"; }
AS=peer # the machine "says" and "refuses" talk to: peer or nas
says() { # <description> <text> <peer.sh args...>: the command succeeds and its output holds the text
  local d="$1" want="$2" out; shift 2
  if out="$("$AS" "$@")"; then check "$d" contains "$out" "$want"; else fail "$d: $out"; fi
}
refuses() { # <description> <text> <peer.sh args...>
  local d="$1" want="$2" out; shift 2
  if out="$("$AS" "$@")"; then fail "$d: was not refused"; else check "$d" contains "$out" "$want"; fi
}

echo "== containers"
docker network create "$P-net" >/dev/null
: > "$GATE_TEST_HOSTS"
for c in one two box nas; do
  fwd=1; init=(); tun=(--device /dev/net/tun); pkgs="nftables iproute2 netcat-openbsd coreutils"; login=""
  case $c in
    box) fwd=0; init=(--init) ;; # an init collects the tunnel program when the unit stops
    # No device node, only the right to make and open it. No nft; iptables comes later in the run.
    nas) fwd=0; init=(--init); tun=(--device-cgroup-rule 'c 10:200 rwm'); pkgs="iproute2 netcat-openbsd coreutils sudo"; login=" admin 2222" ;;
  esac
  docker run -d --platform linux/amd64 --name "$P-$c" --network "$P-net" --cpus 1 --memory 256m \
    --cap-add NET_ADMIN "${tun[@]}" --sysctl net.ipv4.ip_forward=$fwd ${init[@]+"${init[@]}"} \
    --entrypoint sleep "$IMAGE" 3600 >/dev/null
  # shellcheck disable=SC2086
  in_c "$c" apk add --no-cache -q $pkgs >/dev/null
  docker exec -d "$P-$c" nc -lk 8080
  in_c "$c" mkdir -p /etc/systemd/system
  echo "$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$P-$c") $P-$c$login" >> "$GATE_TEST_HOSTS"
done
ip_of() { awk -v c="$P-$1" '$2 == c { print $1 }' "$GATE_TEST_HOSTS"; }
BOX_IP="$(ip_of box)"; NAS_IP="$(ip_of nas)"
# The login of the fourth machine: sudo without a password for every program but a shell.
in_c nas sh -c 'adduser -D admin && printf "%s\n" "Defaults logfile=/var/log/sudo.log, loglinelen=0" "admin ALL=(ALL) NOPASSWD: ALL, !/bin/ash, !/bin/sh, !/bin/bash, !/usr/bin/su" > /etc/sudoers.d/admin && chmod 0440 /etc/sudoers.d/admin' >/dev/null
docker exec -d "$P-nas" nc -lk 8081
# The image brings iptables: this machine starts without it, to show what --allow-in says then.
in_c nas sh -c 'apk del -q iptables >/dev/null 2>&1 || true'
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
for c in box nas; do
  docker cp -q "$HERE/peer-live/systemctl" "$P-$c:/usr/local/bin/systemctl"
  in_c "$c" rm -f /usr/bin/amneziawg-go /usr/bin/awg /usr/bin/awg-quick
done
printf 'HOSTNAME=one.example.com\nEXTERNAL_IP=%s\nACME_EMAIL=ops@example.com\nGATE_PORT=51900\nGATE_SUBNET=10.90.0.0/24\nGATE_DEVICE_SUBNET=10.99.0.0/24\n' "$(ip_of one)" > "$WORK/envs/one/env.properties"
printf 'HOSTNAME=two.example.com\nEXTERNAL_IP=%s\nACME_EMAIL=ops@example.com\nGATE_PORT=51901\nGATE_SUBNET=10.91.0.0/24\nGATE_DEVICE_SUBNET=10.99.0.0/24\n' "$(ip_of two)" > "$WORK/envs/two/env.properties"
ok "four containers: gates at $(ip_of one) and $(ip_of two), the machines at $BOX_IP and $NAS_IP"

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
check "it prints the add-peer call for each environment" bash -c '[[ "$1" == *"tools/gate/gate.sh one add-peer box --role <operator, node, host or target> --public-key $2"* && "$1" == *"tools/gate/gate.sh two add-peer box "* ]]' _ "$out" "$PUB"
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

echo "== a machine like a NAS: its own login and port, a sudo that runs no shell, no tun device"
AS=nas
N=10.99.0.30
as_admin() { docker exec -i -u admin "$P-nas" "$@"; }
check "the login's sudo runs a program" quiet as_admin sudo -n true
in_c nas sh -c ': > /var/log/sudo.log'
check "the machine has no tun device node" in_c nas sh -c '[ ! -e /dev/net/tun ]'
if out="$("$TOOL" nas status --ssh-host "$NAS_IP" --ssh-user admin 2>&1)"; then fail "the machine answered on the default port"; else check "without --ssh-port the machine is not reached" contains "$out" "port 22: Connection refused"; fi
out="$(nas host-setup --env one --binaries "$BINARIES")" || { fail "host-setup of the machine with a login of its own: $out"; exit 1; }
NPUB="$(sed -n 's/^\[peer\] public key: //p' <<<"$out")"
check "host-setup made the device: the kernel has the driver, nothing had made the node" bash -c '[[ "$1" == *"/dev/net/tun was not there"* ]] && docker exec "$2" test -c /dev/net/tun' _ "$out" "$P-nas"
check "the programs came without rsync and are root's, with their checksums; no staging and no script is left" in_c nas sh -c 'cd /usr/local/bin && sha256sum -c --quiet /usr/local/lib/infra-gate-peer/SHA256SUMS && [ "$(stat -c %U:%a amneziawg-go awg | sort -u)" = root:755 ] && [ ! -e /usr/local/lib/infra-gate-peer/staging ] && [ ! -e /usr/local/lib/infra-gate-peer/run ]'
check "the key is root's alone, and the login cannot read it" bash -c '[ "$(docker exec "$1" stat -c %U:%a /etc/infra-gate-peer /etc/infra-gate-peer/key | tr "\n" " ")" = "root:700 root:600 " ] && ! docker exec -u admin "$1" cat /etc/infra-gate-peer/key >/dev/null 2>&1' _ "$P-nas"
check "it prints the public key of that key" [ "$NPUB" = "$(in_c nas sh -c 'awg pubkey < /etc/infra-gate-peer/key')" ]
check "nothing of the login's is left in /tmp" [ -z "$(in_c nas find /tmp -mindepth 1)" ]
# A target: the server of the gate may open these two ports on it, and it opens nothing.
gate one add-peer nas --role target --address $N --ports tcp/8080,tcp/8081 --public-key "$NPUB" --no-apply >/dev/null || fail "add-peer of the target"
gate one up >/dev/null || fail "up of the gate with the target"
if quiet in_c nas sh -c 'command -v iptables'; then
  echo "note: the image has iptables: the refusal of --allow-in without it is not shown here"
else
  refuses "--allow-in on a machine without iptables" "--allow-in needs iptables" up --env one --allow-in 8080
  check "... and nothing was installed for it" in_c nas sh -c '[ ! -e /etc/infra-gate-peer/peer.conf ] && [ ! -e /etc/systemd/system/infra-gate-peer.service ]'
  in_c nas apk add --no-cache -q iptables >/dev/null
fi
IPT_KIND="$(in_c nas iptables -V 2>&1 || true)"

nas_reach() { for _ in 1 2 3 4 5; do if quiet in_c nas ping -c 1 -W 3 $G1; then return 0; fi; done; return 1; }
from_gate() { quiet in_c one nc -z -w 3 $N "$1"; }            # <port>: the server opens it on the machine
no_from_gate() { ! quiet in_c one nc -z -w 2 $N "$1"; }
gate_pings() { quiet in_c one ping -c 1 -W 3 $N; }
nsession() { echo "pid $(in_c nas pidof amneziawg-go) here $(in_c nas awg show gatep0 latest-handshakes | awk '{ print $2 }') there $(in_c one awg show gate0 latest-handshakes | awk -v k="$NPUB" '$1 == k { print $2 }')"; }
jumps() { in_c nas iptables -w -S INPUT | grep -c -- "-j INFRA-GATE-PEER" || true; }
one_jump() { [ "$(jumps)" = 1 ]; }
same_session() { [ "$(nsession)" = "$nbefore" ]; }
no_filter() { in_c nas sh -c '! iptables -w -S | grep -q INFRA-GATE-PEER && [ ! -e /run/infra-gate-peer.filter ]'; }

echo "== ... without --allow-in the gate alone decides"
f0=$failures
says "up, as the login, through sudo" "up: gatep0 $N/32, 1 gate(s); changed: peer.conf peer.env peer-apply infra-gate-peer.service" up --env one
[[ $failures -eq $f0 ]] || { in_c nas cat /var/log/gate-peer.log 2>/dev/null || true; echo "the tunnel of the fourth machine did not come up: stopping here"; exit 1; }
check "the machine reaches the gate (ping)" nas_reach
check "the server opens both ports the gate allows" eval 'from_gate 8080 && from_gate 8081'
check "no rule of the tool is on the machine" no_filter
says "status says so" "filter: none on this machine" status

echo "== ... --allow-in ($IPT_KIND)"
nbefore="$(nsession)"
out="$(nas up --env one --allow-in 8080)" || fail "up --allow-in: $out"
check "up --allow-in 8080: only the settings change" contains "$out" $'changed: peer.env\n'
check "... and it says what the machine admits" contains "$out" "filter: from the tunnel this machine admits replies, ping and tcp 8080"
check "... the tunnel was not restarted: same process, no new handshake" [ "$(nsession)" = "$nbefore" ]
check "the allowed port answers through the tunnel" from_gate 8080
check "the other port does not, though the gate lets it through" no_from_gate 8081
check "replies pass: the machine's ping to the gate comes back" nas_reach
check "ping from the gate passes" gate_pings
check "the chain: replies, ping, the port, and nothing more" [ "$(in_c nas iptables -w -S INFRA-GATE-PEER | tr '\n' ' ')" = "-N INFRA-GATE-PEER -A INFRA-GATE-PEER -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT -A INFRA-GATE-PEER -p icmp -m icmp --icmp-type 8 -j ACCEPT -A INFRA-GATE-PEER -p tcp -m tcp --dport 8080 -j ACCEPT -A INFRA-GATE-PEER -j DROP " ]
check "INPUT got one rule, the jump for the interface, and its policy is as it was" [ "$(in_c nas iptables -w -S INPUT | tr '\n' ' ')" = "-P INPUT ACCEPT -A INPUT -i gatep0 -j INFRA-GATE-PEER " ]
check "no other chain got a rule" [ "$(in_c nas iptables -w -S | grep -c -v -e INFRA-GATE-PEER -e '^-P ' || true)" = 0 ]
nbefore="$(nsession)"
says "a second up changes nothing" "changed: nothing" up --env one --allow-in 8080
check "... no new handshake, still one jump" [ "$(nsession) $(jumps)" = "$nbefore 1" ]
says "status shows the filter" "filter: from the tunnel this machine admits replies, ping and tcp 8080" status

echo "== ... the unit owns the rules and the device"
in_c nas systemctl stop infra-gate-peer.service || fail "the unit did not stop"
check "a stop of the unit takes the rules, the chain and the jump away" no_filter
# As after a reboot: no device node, no rules, and nothing comes from this side.
in_c nas rm -f /dev/net/tun
in_c nas systemctl start infra-gate-peer.service || fail "the unit did not start"
check "a start of the unit makes the device again and brings the tunnel back" eval 'in_c nas test -c /dev/net/tun && nas_reach'
check "... with the filter: the allowed port answers, the other does not" eval 'from_gate 8080 && no_from_gate 8081 && one_jump'
# Another program rewrote INPUT: the jump is gone, the chain is not.
in_c nas iptables -w -D INPUT -i gatep0 -j INFRA-GATE-PEER
out="$(nas status)" || true
check "status sees a filter that is not in place" contains "$out" "filter: NOT in place, and tcp 8080 is wanted"
says "up puts it back" "filter: from the tunnel this machine admits replies, ping and tcp 8080" up --env one --allow-in 8080
check "... one jump, and the other port is closed again" eval 'one_jump && no_from_gate 8081 && from_gate 8080'
says "another list of ports" "filter: from the tunnel this machine admits replies, ping and tcp 8080 8081" up --env one --allow-in 8080,8081
check "... both answer now, through one jump" eval 'from_gate 8080 && from_gate 8081 && one_jump'
nbefore="$(nsession)"
says "up without --allow-in removes the filter and says so" "filter: gone. This 'up' had no --allow-in (before: tcp 8080 8081)" up --env one
check "... nothing of it is left, the tunnel was not restarted, and the gate decides again" eval 'no_filter && same_session && from_gate 8081'

echo "== ... down, and what sudo ran"
in_c nas cat /etc/infra-gate-peer/key > "$WORK/nas-key"   # this run's key, to look for; gone with $WORK
says "up --allow-in once more" "filter: from the tunnel this machine admits replies, ping and tcp 8080" up --env one --allow-in 8080
out="$(nas down --confirm nas)" || fail "down: $out"
check "down: no interface, no process, no rule, no chain" eval 'no_filter && in_c nas sh -c "! ip link show gatep0 >/dev/null 2>&1 && ! pidof amneziawg-go >/dev/null"'
check "down: of the tunnel's files nothing is left but the key (and the checksums of the programs)" [ "$(in_c nas sh -c 'find /etc/infra-gate-peer /usr/local/lib/infra-gate-peer /etc/systemd/system /run/gate-peer-test -type f | sort | tr "\n" " "')" = "/etc/infra-gate-peer/key /usr/local/lib/infra-gate-peer/SHA256SUMS " ]
# The other iptables of the two (the one over nf_tables, the older one over ip_tables), when the
# image and the kernel have it: the same rules must load and hold through it.
case "$IPT_KIND" in *nf_tables*) other=xtables-legacy-multi; quiet in_c nas apk add --no-cache -q iptables-legacy || true ;; *) other=xtables-nft-multi ;; esac
if in_c nas sh -c "command -v $other >/dev/null && $other iptables -w -S INPUT >/dev/null 2>&1"; then
  in_c nas sh -c "ln -s \"\$(command -v $other)\" /usr/local/bin/iptables && ln -s \"\$(command -v $other)\" /usr/local/bin/iptables-restore"
  says "the other iptables ($(in_c nas iptables -V 2>&1 || true)): up --allow-in" "filter: from the tunnel this machine admits replies, ping and tcp 8080" up --env one --allow-in 8080
  check "... the machine reaches the gate, the allowed port answers, the other does not" eval 'nas_reach && from_gate 8080 && no_from_gate 8081 && one_jump'
  out="$(nas down --confirm nas)" || fail "down with the other iptables: $out"
  check "... and down leaves no rule of it" no_filter
  in_c nas rm -f /usr/local/bin/iptables /usr/local/bin/iptables-restore
else
  echo "note: no second iptables ($other) that works here: the rules were shown with $IPT_KIND only"
fi
check "sudo ran install, rm and the script of root's, and nothing else" [ "$(in_c nas sed -n 's/.* COMMAND=\([^ ]*\).*/\1/p' /var/log/sudo.log | sed 's|.*/||' | sort -u | tr '\n' ' ')" = "install rm run " ]
if quiet as_admin sudo -n sh -c true || quiet as_admin sudo -n bash -c true; then fail "the login's sudo ran a shell"; else ok "the login's sudo still refuses a shell"; fi
out="$(nas down --confirm nas --forget-key --env one)" || fail "down --forget-key: $out"
check "down --forget-key: the key and its directory are gone" in_c nas sh -c '[ ! -e /etc/infra-gate-peer ]'
check "the private key of this machine is in nothing peer.sh printed either" bash -c '! grep -qF "$(cat "$1")" "$2"' _ "$WORK/nas-key" "$WORK/peer.out"

echo
if [[ $failures -gt 0 ]]; then echo "$failures check(s) FAILED"; exit 1; fi
echo "all checks passed"
