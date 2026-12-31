#!/usr/bin/env bash
# Runs the gate as the app for Home Assistant OS (tools/gate/haos) against real tools, in Linux
# containers on this machine. It builds the app's image and runs it from the files that
# "gate.sh <env> render --out DIR --with-secret" writes, next to an ordinary gate (the unit's
# lines, as in tests/gate/live.sh) that it dials: two linked gates, one of them the app.
#
# The app does not get this machine's network. A container that stands for the box holds a
# network namespace of its own, and the app joins it, as the app joins the network of the box. In
# that namespace the FORWARD chain of iptables has a policy of drop and a DOCKER-USER chain, as
# Docker leaves it on a real box. The directory of the files is a volume that the app reads and
# cannot write.
#
# It shows: what the app refuses to start from; that a peer of the app's gate gets a session;
# that an operator of the ordinary gate reaches a host behind the app's gate; that a machine of
# the box's own network and the exit work through the app's gate while the drop policy is there,
# and stop when the app's two iptables rules are taken out (the gate's nft table alone does not
# get a packet past another firewall's drop); that the gate's table still judges every packet;
# that changed files are applied without cutting the peers that stay, and files the gate cannot
# run from are not applied; that stop leaves no interface, no table and no iptables rule; and
# the same way through with the older kind of iptables, where the kernel has it.
#
# Not a box: no Supervisor (docker builds and starts the image), no Home Assistant, and the
# kernel is this machine's docker kernel.
#
# Usage: tests/gate/haos-live.sh [--keep]   (needs docker; pulls images and Alpine packages)
# GATE_TEST_BINARIES=DIR: the ordinary gate runs amneziawg-go and awg from DIR (tools/gate/build-binaries.sh).
# GATE_TEST_PLATFORM: what the app's image is built for (linux/amd64).
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
TOOL="$REPO/tools/gate/gate.sh"
IMAGE="${GATE_TEST_IMAGE:-amneziavpn/amneziawg-go:3.1.20260828}"
PLATFORM="${GATE_TEST_PLATFORM:-linux/amd64}"
P="${GATE_TEST_PREFIX:-gate-haos-test}"
APP_IMAGE="$P-app-image:test"
INTERNET="${GATE_TEST_INTERNET:-203.0.113.0/24}"
KEEP=false; [[ "${1:-}" != --keep ]] || KEEP=true
WORK="$(mktemp -d -t gate-haos-XXXX)"
cleanup() {
  if [[ $KEEP == true ]]; then echo "kept: containers ${P}-*, image $APP_IMAGE, files in $WORK"; return; fi
  docker rm -f "$P-app" "$P-try" "$P-box" "$P-server" "$P-laptop" "$P-phone" "$P-hostb" "$P-hostc" "$P-cam" "$P-web" >/dev/null 2>&1 || true
  docker network rm "$P-net" "$P-lan" "$P-inet" >/dev/null 2>&1 || true
  docker volume rm "$P-config" >/dev/null 2>&1 || true
  docker image rm "$APP_IMAGE" >/dev/null 2>&1 || true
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
says() { # <description> <text> <gate args...>: the command succeeds and its output holds the text
  local d="$1" want="$2" out; shift 2
  if out="$(gate "$@")"; then check "$d" contains "$out" "$want"; else fail "$d: $out"; fi
}
quietly() { local out; out="$("$@" 2>&1)" || fail "$* : $out"; }

# --- This side: a fake envs repo, stand-in sops, and an "ssh" that is docker exec ----------------
mkdir -p "$WORK/home/.ssh" "$WORK/bin" "$WORK/envs/live" "$WORK/envs/home" "$WORK/files"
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

echo "== the app's image"
if out="$(docker build --platform "$PLATFORM" -q -t "$APP_IMAGE" "$REPO/tools/gate/haos" 2>&1)"; then
  ok "built from tools/gate/haos for $PLATFORM ($(docker image inspect -f '{{.Size}}' "$APP_IMAGE" | awk '{printf "%.0f MB", $1 / 1000000}'))"
else
  fail "the image does not build: $out"; exit 1
fi
tools="$(docker run --rm --platform "$PLATFORM" --entrypoint sh "$APP_IMAGE" -c 'for t in bash ip nft awg amneziawg-go iptables-nft iptables-legacy; do command -v $t >/dev/null || echo "no $t"; done; amneziawg-go --version | head -n 1' 2>&1)"
check "the image holds bash, ip, nft, awg, amneziawg-go and both kinds of iptables" lacks "$tools" "no "
check "amneziawg-go is the pinned version" contains "$tools" "$(sed -n 's/^ARG GO_VERSION_NAME=v//p' "$REPO/tools/gate/haos/Dockerfile")"

export HOME="$WORK/home" INFRA_ENVS_ROOT="$WORK/envs" PATH="$WORK/bin:$PATH" STUB_LOG="$WORK/log"
printf 'creation_rules:\n  - age: age1test\n' > "$WORK/.sops.yaml"
gate() { "$TOOL" "${GATE_ENV:-live}" "$@" 2>&1; } # GATE_ENV=home: the app's gate

echo "== containers"
docker network create "$P-net" >/dev/null
docker network create "$P-lan" >/dev/null
docker network create --subnet "$INTERNET" "$P-inet" >/dev/null
docker volume create "$P-config" >/dev/null
machine() { # <name> <forwarding: 0 or 1> [network]
  docker run -d --platform linux/amd64 --name "$P-$1" --network "${3:-$P-net}" --cpus 1 --memory 256m \
    --cap-add NET_ADMIN --device /dev/net/tun --sysctl net.ipv4.ip_forward="$2" --init \
    --entrypoint sleep "$IMAGE" 3600 >/dev/null
  in_c "$1" apk add --no-cache -q nftables iproute2 netcat-openbsd coreutils >/dev/null
  # Something answers on every port the checks try, so a refusal is the firewall's and not a closed port.
  for port in 22 443 6443 8080 42422; do docker exec -d "$P-$1" nc -lk "$port"; done
}
addr_of() { docker inspect -f "{{(index .NetworkSettings.Networks \"$2\").IPAddress}}" "$P-$1"; } # <container> <network>
machine server 1
docker cp -q "$HERE/live/systemctl" "$P-server:/usr/local/bin/systemctl"
in_c server mkdir -p /etc/systemd/system
if [[ -n "${GATE_TEST_BINARIES:-}" ]]; then
  docker cp -q "$GATE_TEST_BINARIES/amneziawg-go" "$P-server:/usr/local/bin/amneziawg-go"
  docker cp -q "$GATE_TEST_BINARIES/awg" "$P-server:/usr/local/bin/awg"
else
  in_c server ln -s /usr/bin/amneziawg-go /usr/local/bin/amneziawg-go
fi
for c in laptop phone hostb hostc; do machine "$c" 0; done
machine cam 0 "$P-lan"; machine web 0 "$P-inet"
# The box: it holds the network that the app joins, and the directory of the files.
docker run -d --platform "$PLATFORM" --name "$P-box" --network "$P-net" --cpus 1 --memory 256m \
  --cap-add NET_ADMIN --sysctl net.ipv4.ip_forward=1 --init -v "$P-config:/config" \
  --entrypoint sleep "$APP_IMAGE" 3600 >/dev/null
docker network connect "$P-lan" "$P-box"; docker network connect "$P-inet" "$P-box"
SERVER_IP="$(addr_of server "$P-net")"; BOX_IP="$(addr_of box "$P-net")"
CAM_IP="$(addr_of cam "$P-lan")"; WEB="$(addr_of web "$P-inet")"
printf '%s %s\n' "$SERVER_IP" "$P-server" > "$WORK/hosts"
printf 'HOSTNAME=live.example.com\nEXTERNAL_IP=%s\nACME_EMAIL=ops@example.com\nGATE_PORT=51900\nGATE_SUBNET=10.90.0.0/24\nGATE_DEVICE_SUBNET=10.99.0.0/24\n' "$SERVER_IP" > "$WORK/envs/live/env.properties"
printf 'HOSTNAME=home.example.com\nEXTERNAL_IP=%s\nACME_EMAIL=ops@example.com\nGATE_PORT=51901\nGATE_SUBNET=10.91.0.0/24\nGATE_EXIT=yes\n' "$BOX_IP" > "$WORK/envs/home/env.properties"
ok "eight containers, the ordinary gate at $SERVER_IP, the box at $BOX_IP"

echo "== two gates, their peers, the files"
out="$(gate init)" || { fail "init: $out"; exit 1; }
out="$(GATE_ENV=home gate init --params-from live)" || { fail "init of the app's gate: $out"; exit 1; }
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
GATE_ENV=home join phone phone operator 10.91.0.10
GATE_ENV=home join hostb hostb host 10.91.0.60 tcp/22
# The app's gate dials the ordinary one, as a box behind a router does.
quietly "$TOOL" home add-peer live --role link --public-key "$(cat "$WORK/envs/live/gate/server.pub")" --address 10.90.0.1 --networks 10.90.0.0/24,10.99.0.0/24 --endpoint "$SERVER_IP:51900" --no-apply
line="$(GATE_ENV=home gate client-config live | grep 'add-peer home ')"
check "the ordinary gate is not told to dial the app's gate" lacks "$line" "--endpoint"
# shellcheck disable=SC2086
quietly "$TOOL" live ${line#*<its environment> } --no-apply
quietly "$TOOL" home add-peer cam --role target --lan "$CAM_IP" --address 10.91.0.200 --ports tcp/8080 --no-apply
quietly "$TOOL" live add-peer cam --role target --behind home --address 10.91.0.200 --ports tcp/8080 --no-apply
says "up of the ordinary gate: an operator and the app's gate" "2 peer(s)" up
[[ $failures -eq 0 ]] || { in_c server cat /var/log/gate.log 2>/dev/null || true; echo "the ordinary gate did not come up: stopping here"; exit 1; }
FILES="$WORK/files"
render() { # [--with-secret]: the files of the app's gate, new
  rm -rf "$FILES"; GATE_ENV=home gate render --out "$FILES" "$@" >/dev/null || fail "render --out"
}
put() { # <file...>: into the directory the app reads
  local f; for f in "$@"; do docker cp -q "$FILES/$f" "$P-box:/config/$f"; done
}
render --with-secret
check "render --out --with-secret: the files of the app's gate, forwarding asked for" grep -qx 'FORWARDING=yes' "$FILES/gate.env"

echo "== what the app refuses to start from"
attempt() { # <docker create args...>: the app once, with the files of $FILES in its own /config; prints its output
  docker rm -f "$P-try" >/dev/null 2>&1 || true
  docker create --platform "$PLATFORM" --name "$P-try" --network "$P-net" --cpus 1 --memory 256m --init "$@" "$APP_IMAGE" >/dev/null
  docker cp -q "$FILES/." "$P-try:/config/"
  timeout 60 docker start -a "$P-try" 2>&1 || true
  echo "exit=$(docker inspect -f '{{.State.ExitCode}}' "$P-try")"
  docker rm -f "$P-try" >/dev/null 2>&1 || true
}
refuses() { # <description> <text> <docker create args...>
  local d="$1" want="$2" out; shift 2
  out="$(attempt "$@")"
  check "$d" bash -c '[[ "$1" == *"not started: "*"$2"* && "$1" == *"exit=1"* && "$1" != *"[gate] up: "* ]]' _ "$out" "$want"
}
ALL=(--cap-add NET_ADMIN --device /dev/net/tun --sysctl net.ipv4.ip_forward=1)
refuses "no TUN device: refused" "no TUN device" --cap-add NET_ADMIN --sysctl net.ipv4.ip_forward=1
refuses "a box that does not pass packets on, and peers that need it: refused" "does not pass packets on" --cap-add NET_ADMIN --device /dev/net/tun --sysctl net.ipv4.ip_forward=0
refuses "nft cannot load the table (no right to change the network): refused, no tunnel started" "nft " --device /dev/net/tun --sysctl net.ipv4.ip_forward=1
rm "$FILES/gate-apply"
refuses "a file is missing: refused" "gate-apply is missing or empty" "${ALL[@]}"
render --with-secret; cp "$FILES/gate.nft" "$WORK/good.nft"
printf 'table inet infra_gate\ndelete table inet infra_gate\ntable inet infra_gate {\n\tchain forward {\n\t\tno such rule\n\t}\n}\n' > "$FILES/gate.nft"
refuses "a table that nft does not accept: refused, no tunnel started" "nft did not load" "${ALL[@]}"
render
refuses "files rendered without --with-secret: refused" "holds no private key" "${ALL[@]}"

echo "== the app as a gate"
# Docker's part of the box's firewall: forwarded packets are dropped unless a rule accepts them.
in_c box sh -c 'iptables-nft -P FORWARD DROP && iptables-nft -N DOCKER-USER && iptables-nft -A FORWARD -j DOCKER-USER && iptables-nft -A DOCKER-USER -j RETURN'
before_rules="$(in_c box iptables-nft -S)"
render --with-secret; put gate.conf gate.nft gate.env gate-apply
docker create --platform "$PLATFORM" --name "$P-app" --network "container:$P-box" --cpus 1 --memory 256m \
  --cap-add NET_ADMIN --device /dev/net/tun --init -e GATE_POLL_SECONDS=1 -v "$P-config:/config:ro" "$APP_IMAGE" >/dev/null
logs() { docker logs "$P-app" 2>&1; }
log_has() { # <text> [seconds]: the app's log gets the text within that time
  local t0=$SECONDS
  while (( SECONDS - t0 < ${2:-20} )); do if contains "$(logs)" "$1"; then return 0; fi; sleep 0.5; done
  return 1
}
log_count() { logs | grep -cF -- "$1" || true; }
docker start "$P-app" >/dev/null
check "the app comes up from the files: three peers with a tunnel" log_has "up: gate0, 51901/udp, 3 peer(s) with a tunnel"
[[ $failures -eq 0 ]] || { logs; echo "the app did not come up: stopping here"; exit 1; }
check "... and says which kind of iptables it opened" contains "$(logs)" "pass the host's FORWARD chain (iptables-nft, chain INFRA-GATE)"
check "the tunnel is in the box's network, with the gate's address" bash -c 'docker exec -i "$1" ip -4 -o address show dev gate0 | grep -q "10.91.0.1/24"' _ "$P-box"
check "the table carries the digest of the rendered rules" bash -c 'docker exec -i "$1" nft list table inet infra_gate | grep -q "digest $2"' _ "$P-box" "$(sed -n 's/.*comment "digest \([0-9a-f]*\)".*/\1/p' "$FILES/gate.nft")"
check "the app cannot write its files" bash -c '! docker exec -i "$1" sh -c ": > /config/x" 2>/dev/null' _ "$P-app"
dial laptop laptop
GATE_ENV=home dial phone phone; GATE_ENV=home dial hostb hostb

S=10.90.0.1; L=10.99.0.10; G=10.91.0.1; PH=10.91.0.10; HB=10.91.0.60; HC=10.91.0.61; CAM=10.91.0.200
tcp() { in_c "$1" nc -z -w 2 "$2" "$3" >/dev/null 2>&1; }
no_tcp() { ! tcp "$@"; }
hs() { in_c app awg show gate0 latest-handshakes | awk -v k="$1" '$1 == k {print $2}'; }
key_of() { awk -v n="$1" '$1 == n {print $4}' "$WORK/envs/home/gate/peers"; }
check "a peer of the app's gate: ping to the gate" quiet in_c phone ping -c 1 -W 3 $G
check "... and the gate has a session with it" [ "$(hs "$(key_of phone)")" -gt 0 ]
t0=$SECONDS; while (( SECONDS - t0 < 20 )) && ! quiet in_c box ping -c 1 -W 2 $S; do :; done
check "the app's gate dialled the ordinary gate: they reach each other" quiet in_c box ping -c 1 -W 3 $S
check "operator of the ordinary gate -> host behind the app's gate (22), with the answer" tcp laptop $HB 22
check "operator of the ordinary gate -> that host, any port (8080)" tcp laptop $HB 8080
check "operator of the ordinary gate -> the box itself" quiet in_c laptop ping -c 1 -W 3 $G
check "operator of the app's gate -> host of the same gate" tcp phone $HB 8080
check "operator of the app's gate -> the ordinary gate's server" tcp phone $S 22
# The machine of the box's own network: no tunnel and no route back; the gate answers for it.
check "operator of the ordinary gate -> the machine the app's gate answers for, its port" tcp laptop $CAM 8080
check "operator of the app's gate -> that machine, its port" tcp phone $CAM 8080
check "host of the app's gate -> that machine, its port" tcp hostb $CAM 8080
check "... another port of it: dropped" no_tcp phone $CAM 22
# The gate's own table judges, whatever iptables lets through.
check "host of the app's gate -> an operator of the other gate: dropped" no_tcp hostb $L 22
check "host of the app's gate -> an operator of its own gate: dropped" no_tcp hostb $PH 22
check "host of the app's gate -> the other gate's server: dropped" no_tcp hostb $S 22
in_c hostb ip route add "$CAM_IP/32" dev gate0
check "host of the app's gate -> the machine by its own address: dropped" no_tcp hostb "$CAM_IP" 8080
# The exit.
GATE_ENV=home gate client-config phone --exit | in_c phone bash -c 'umask 077; key="$(cat /root/key)"; sed "s|<the private key of this device>|$key|" > /etc/amnezia/amneziawg/gate0.conf; awg syncconf gate0 <(awg-quick strip gate0)' >/dev/null 2>&1 || fail "the exit settings in the phone"
in_c phone ip route add "$INTERNET" dev gate0
check "exit: operator of the app's gate -> the Internet machine, through the box" tcp phone "$WEB" 8080
HPUB="$(cat "$WORK/envs/home/gate/server.pub")"
in_c hostb sh -c "awg set gate0 peer '$HPUB' allowed-ips 0.0.0.0/0 && ip route add $INTERNET dev gate0" || fail "widening the host's tunnel"
check "exit: a host that sends everything to the gate does not get out" no_tcp hostb "$WEB" 8080

echo "== the other firewall's drop"
check "the box's FORWARD chain drops, and the app's chain is the first thing in it" bash -c 'r="$(docker exec -i "$1" iptables-nft -S)"; [[ "$r" == *"-P FORWARD DROP"* && "$(grep "^-A FORWARD" <<<"$r" | head -n 1)" == "-A FORWARD -j INFRA-GATE" ]]' _ "$P-box"
check "the app's chain: the tunnel interface in and out, nothing else" [ "$(in_c box iptables-nft -S INFRA-GATE | grep -c '^-A')$(in_c box iptables-nft -S INFRA-GATE | grep '^-A' | tr '\n' ' ')" = "2-A INFRA-GATE -i gate0 -j ACCEPT -A INFRA-GATE -o gate0 -j ACCEPT " ]
# The app's start script is held still, the tunnel runs on, and its rule is taken out of FORWARD.
in_c app pkill -STOP -f /run.sh
in_c box iptables-nft -D FORWARD -j INFRA-GATE
check "without the app's rule the gate's table is still loaded, with its accepts" bash -c 'docker exec -i "$1" nft list table inet infra_gate | grep -q "policy accept"' _ "$P-box"
check "... a peer still reaches the gate itself" quiet in_c phone ping -c 1 -W 3 $G
check "... but nothing passes from peer to peer: the drop of the other firewall wins" no_tcp laptop $HB 22
check "... nor to the machine of the box's network" no_tcp phone $CAM 8080
check "... nor out through the exit" no_tcp phone "$WEB" 8080
in_c app pkill -CONT -f /run.sh
t0=$SECONDS; while (( SECONDS - t0 < 10 )) && ! tcp laptop $HB 22; do :; done
check "the app puts its rule back by itself, and packets pass again" tcp laptop $HB 22
check "... to the machine of the box's network too" tcp phone $CAM 8080
in_c box nft delete table inet infra_gate
check "a table that is taken away is loaded again" log_has "is gone: loading it again" 10
check "... and holds a host as before" no_tcp hostb $L 22

echo "== files change, peers stay"
before="$(hs "$(key_of phone)")"; n="$(log_count "applied: ")"
GATE_ENV=home join hostc hostc host 10.91.0.61
render --with-secret; put gate.conf gate.nft gate.env
check "a new peer in the files is applied without a restart" log_has "applied: 4 peer(s) with a tunnel" 15
check "... once" [ "$(log_count "applied: ")" = $((n + 1)) ]
GATE_ENV=home dial hostc hostc
check "the new peer reaches the gate" quiet in_c hostc ping -c 1 -W 3 $G
check "... and an operator of the other gate reaches it" tcp laptop $HC 22
check "a peer that stays kept its session (no new handshake forced)" [ "$(hs "$(key_of phone)")" = "$before" ]
check "... and still passes" tcp phone $HB 8080
quietly "$TOOL" home remove-peer hostb --no-apply
render --with-secret; put gate.conf gate.nft gate.env
check "a removed peer in the files is applied" log_has "applied: 3 peer(s) with a tunnel" 15
check "... it is out of the tunnel" bash -c '! docker exec -i "$1" awg show gate0 allowed-ips | grep -q 10.91.0.60' _ "$P-app"
check "... and reaches nothing" bash -c '! docker exec -i "$1" ping -c 1 -W 2 -q 10.91.0.1 >/dev/null 2>&1' _ "$P-hostb"
check "the peers that stay kept their session again" [ "$(hs "$(key_of phone)")" = "$before" ]
# Files the gate cannot run from: nothing of them is applied, the gate runs on.
render; put gate.conf
check "settings without the key are not applied, and the log says why" log_has "the changed files are not applied: /config/gate.conf holds no private key" 15
check "... the tunnel keeps its key and its peers" bash -c '[[ "$(docker exec -i "$1" awg show gate0 private-key)" != "(none)" ]] && docker exec -i "$1" awg show gate0 allowed-ips | grep -q 10.91.0.61' _ "$P-app"
check "... and a peer still passes" tcp phone $HC 8080
render --with-secret; cp "$FILES/gate.nft" "$WORK/good.nft"
printf 'table inet infra_gate\ndelete table inet infra_gate\ntable inet infra_gate {\n\tchain forward {\n\t\tno such rule\n\t}\n}\n' > "$FILES/gate.nft"
put gate.conf gate.nft
check "a table that nft does not accept is not applied, and the log says so" log_has "the changed files are not applied in full" 15
check "... the table of before stays whole" bash -c 'docker exec -i "$1" nft list table inet infra_gate | grep -q "digest $2"' _ "$P-box" "$(sed -n 's/.*comment "digest \([0-9a-f]*\)".*/\1/p' "$WORK/good.nft")"
check "... and a peer still passes" tcp phone $HC 8080
n="$(log_count "applied: ")"
cp "$WORK/good.nft" "$FILES/gate.nft"; put gate.nft
check "good files again are applied" bash -c 't0=$SECONDS; while (( SECONDS - t0 < 15 )); do [[ "$(docker logs "$1" 2>&1 | grep -cF "applied: ")" -gt "$2" ]] && exit 0; sleep 0.5; done; exit 1' _ "$P-app" "$n"
check "no key in the app's log" bash -c '! docker logs "$1" 2>&1 | grep -qF "$(sed -n "s/^PrivateKey = //p" "$2")"' _ "$P-app" "$FILES/gate.conf"

echo "== stop, kill, start"
gone() { ! in_c box sh -c 'ip link show gate0 || nft list table inet infra_gate' >/dev/null 2>&1; }
# A gate that starts has forgotten every session. A peer notices when its own packets stay
# unanswered and dials again; a peer that sends nothing notices later. So each peer sends.
wake() { local t0=$SECONDS; while (( SECONDS - t0 < 60 )) && ! { quiet in_c phone ping -c 1 -W 2 $G && quiet in_c hostc ping -c 1 -W 2 $G; }; do :; done; }
docker stop -t 10 "$P-app" >/dev/null
check "stop: the app ends by itself, without an error" [ "$(docker inspect -f '{{.State.ExitCode}}' "$P-app")" = 0 ]
check "stop: no interface and no table in the box" gone
check "stop: the box's iptables rules are what they were before the app" [ "$(in_c box iptables-nft -S)" = "$before_rules" ]
docker start "$P-app" >/dev/null
check "start again: the gate is back" bash -c 't0=$SECONDS; while (( SECONDS - t0 < 20 )); do [[ "$(docker logs "$1" 2>&1 | grep -cF "[gate] up: ")" = 2 ]] && exit 0; sleep 0.5; done; exit 1' _ "$P-app"
wake
check "... and the peers come back by themselves, each with its next packet" tcp phone $HC 8080
# Killed: nothing cleans up. The tunnel is gone with its program; the table and the rule stay.
docker kill "$P-app" >/dev/null
check "killed: no tunnel is left, and the table stays loaded" bash -c '! docker exec -i "$1" ip link show gate0 >/dev/null 2>&1 && docker exec -i "$1" nft list table inet infra_gate >/dev/null' _ "$P-box"
docker start "$P-app" >/dev/null
check "start after a kill: the gate is back" bash -c 't0=$SECONDS; while (( SECONDS - t0 < 20 )); do [[ "$(docker logs "$1" 2>&1 | grep -cF "[gate] up: ")" = 3 ]] && exit 0; sleep 0.5; done; exit 1' _ "$P-app"
docker stop -t 10 "$P-app" >/dev/null
check "... and its stop leaves nothing: no interface, no table, the iptables rules of before" bash -c '! docker exec -i "$1" sh -c "ip link show gate0 || nft list table inet infra_gate" >/dev/null 2>&1 && [[ "$(docker exec -i "$1" iptables-nft -S)" == "$2" ]]' _ "$P-box" "$before_rules"

echo "== the older kind of iptables"
check "until now the app did not touch the older kind: the kernel has no table of it for the box" bash -c '! docker exec -i "$1" grep -qx filter /proc/net/ip_tables_names 2>/dev/null' _ "$P-box"
# The drop moves to iptables-legacy, where the box's kernel has it: the app must find it there.
in_c box sh -c 'iptables-nft -P FORWARD ACCEPT; iptables-nft -F FORWARD; iptables-nft -F DOCKER-USER; iptables-nft -X DOCKER-USER'
if in_c box sh -c 'iptables-legacy -P FORWARD DROP && iptables-legacy -N DOCKER-USER && iptables-legacy -A FORWARD -j DOCKER-USER' >/dev/null 2>&1; then
  before_legacy="$(in_c box iptables-legacy -S)"
  docker start "$P-app" >/dev/null
  check "the app finds the drop in iptables-legacy and opens it there" log_has "pass the host's FORWARD chain (iptables-legacy, chain INFRA-GATE)" 20
  wake
  check "peer to peer passes" tcp phone $HC 8080
  check "the machine of the box's network is reached" tcp phone $CAM 8080
  check "the gate's table judges as before" no_tcp hostc $PH 22
  docker stop -t 10 "$P-app" >/dev/null
  check "stop: the legacy rules are what they were, and iptables-nft got nothing" bash -c '[[ "$(docker exec -i "$1" iptables-legacy -S)" == "$2" ]] && ! docker exec -i "$1" iptables-nft -S 2>/dev/null | grep -q INFRA-GATE' _ "$P-box" "$before_legacy"
else
  echo "skip  this kernel has no iptables-legacy for a container"
fi
# No other firewall: the app adds nothing.
in_c box sh -c 'iptables-legacy -P FORWARD ACCEPT; iptables-legacy -F FORWARD; iptables-legacy -X DOCKER-USER' >/dev/null 2>&1 || true
n="$(log_count "no other firewall holds forwarded packets back")"
docker start "$P-app" >/dev/null
check "a box without another firewall: the app says so and adds nothing to iptables" bash -c 't0=$SECONDS; while (( SECONDS - t0 < 20 )); do [[ "$(docker logs "$1" 2>&1 | grep -cF "no other firewall holds forwarded packets back")" -gt "$3" ]] && break; sleep 0.5; done; ! docker exec -i "$2" iptables-nft -S 2>/dev/null | grep -q INFRA-GATE' _ "$P-app" "$P-box" "$n"
wake
check "... and packets pass" tcp phone $HC 8080
docker stop -t 10 "$P-app" >/dev/null

echo
if [[ $failures -gt 0 ]]; then echo "$failures check(s) FAILED"; logs | tail -n 40; exit 1; fi
echo "all checks passed"
