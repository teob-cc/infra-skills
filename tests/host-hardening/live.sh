#!/usr/bin/env bash
# Runs the NodePort guard (provision::nodeport_guard_script) against a real nft and a real systemd, in a container
# without a network on this machine. It shows what tests/host-hardening/run.sh cannot, because its nft and
# systemctl are stand-ins: that nft accepts the rules and lists them in the form the check reads, that the rule
# drops packets before a redirect like kube-proxy's sees them, that systemd accepts the units, and what happens to
# k3s and to everything else when the guard fails, comes back, is reloaded, replaced or stopped.
#
# Not a host: k3s is a stand-in with the settings of the unit that get.k3s.io writes, the interfaces are veth and
# dummy links, and the "Internet" is a second network namespace in the same container. A reboot is a restart of the
# container. The container gets CAP_NET_ADMIN and CAP_SYS_ADMIN (nft and systemd need them), and nothing of this
# machine: its own network namespace and its own cgroups, no mounts.
#
# Usage: tests/host-hardening/live.sh [ubuntu version...]     (default 24.04; needs docker; about a minute for each
#        version, and several runs can go side by side; the image is built with a network, for the Ubuntu packages,
#        and is kept as infra-nodeport-guard-live:<version>)
# Literal $ in single quotes below is code for the container.
# shellcheck disable=SC2016
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
# shellcheck disable=SC1091
source "$REPO/tools/provision-common.sh"
C="nodeport-guard-live-$$"
trap 'docker rm -f "$C" >/dev/null 2>&1 || true' EXIT
[[ $# -gt 0 ]] || set -- 24.04

failures=0
ok() { echo "ok    $*"; }
fail() { echo "FAIL  $*"; failures=$((failures + 1)); }
check() { local d="$1"; shift; if "$@"; then ok "$d"; else fail "$d"; fi; }
in_c() { docker exec -i "$C" bash -c "$1"; }
holds() { in_c "$1" >/dev/null 2>&1; }
fails() { ! in_c "$1" >/dev/null 2>&1; }
within() { # <seconds> <command>: it succeeds within that time
  local i; for ((i = 0; i < $1; i++)); do ! holds "$2" || return 0; sleep 1; done; return 1
}
install_guard() { # [interfaces]: as the skill says for a server that is already there: over standard input
  local rc=0 guard; guard="$(provision::nodeport_guard_script "${1:-}")" || return 1
  out="$(docker exec -i "$C" bash -s 2>&1 <<<"$guard")" || rc=$?
  return "$rc"
}
booted() { within 60 '[[ "$(systemctl is-active multi-user.target)" == active ]]'; }
pid_of() { in_c 'systemctl show -p MainPID --value k3s'; }
# From the "Internet", through eth0. 30080 is redirected in the nat table to a listener, as kube-proxy does.
answers() { holds "ip netns exec internet timeout 2 nc -z 192.0.2.10 $1"; }
silent() { ! answers "$1"; }

for version in "$@"; do
  echo "== Ubuntu $version"
  docker build -q -t "infra-nodeport-guard-live:$version" - >/dev/null <<DOCKERFILE
FROM ubuntu:$version
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
  nftables systemd systemd-sysv iproute2 netcat-openbsd && rm -rf /var/lib/apt/lists/*
STOPSIGNAL SIGRTMIN+3
CMD ["/bin/sh", "-c", "mount -o remount,rw /sys/fs/cgroup && exec /sbin/init"]
DOCKERFILE
  docker rm -f "$C" >/dev/null 2>&1 || true
  docker run -d --name "$C" --network none --cgroupns private --cap-add NET_ADMIN --cap-add SYS_ADMIN \
    --security-opt apparmor=unconfined --security-opt seccomp=unconfined --tmpfs /run --tmpfs /run/lock --tmpfs /tmp \
    "infra-nodeport-guard-live:$version" >/dev/null
  # The host: its links come up before network-online.target, as with Netplan. /etc/uplink names the public one.
  in_c 'echo eth0 > /etc/uplink
    cat > /usr/local/sbin/fake-net <<"NET"
#!/bin/bash
set -eu
uplink=$(cat /etc/uplink)
[ "$uplink" != none ] || exit 0
sysctl -qw net.ipv6.conf.all.disable_ipv6=0 || true
mkdir -p /run/netns
ip netns add internet
ip link add "$uplink" type veth peer name inet0 netns internet
ip addr add 192.0.2.10/24 dev "$uplink"; ip link set "$uplink" up
ip netns exec internet ip addr add 192.0.2.1/24 dev inet0; ip netns exec internet ip link set inet0 up
ip route add default via 192.0.2.1 dev "$uplink"
ip link add vlan4000 type dummy; ip addr add 192.168.100.1/24 dev vlan4000; ip link set vlan4000 up
nft add table ip nat; nft "add chain ip nat prerouting { type nat hook prerouting priority dstnat; }"
nft add rule ip nat prerouting tcp dport 30080 redirect to :8080
NET
    chmod 755 /usr/local/sbin/fake-net
    cat > /etc/systemd/system/fake-net.service <<"UNIT"
[Unit]
Before=network-online.target
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/fake-net
[Install]
RequiredBy=network-online.target
UNIT
    for port in 22 8080; do cat > "/etc/systemd/system/listen-$port.service" <<UNIT
[Service]
ExecStart=/usr/bin/nc -lk $port
Restart=always
[Install]
WantedBy=multi-user.target
UNIT
    done
    for name in k3s k3s-agent; do cat > "/etc/systemd/system/$name.service" <<UNIT
[Unit]
Wants=network-online.target
After=network-online.target
[Install]
WantedBy=multi-user.target
[Service]
Type=exec
KillMode=process
TimeoutStartSec=0
Restart=always
RestartSec=5s
ExecStart=/usr/bin/sleep infinity
UNIT
    done
    for i in $(seq 30); do systemctl show >/dev/null 2>&1 && break; sleep 1; done
    systemctl daemon-reload
    systemctl enable -q --now fake-net listen-22 listen-8080'
  in_c 'nft --version; systemctl --version | head -1'

  check "without the guard a NodePort answers from the Internet" within 10 'ip netns exec internet timeout 2 nc -z 192.0.2.10 30080'
  if install_guard; then ok "installs: $(tail -1 <<<"$out")"; else fail "installs: $out"; fi
  in_c 'nft list table inet infra_nodeports'
  check "the NodePort is closed" silent 30080
  check "SSH still answers" answers 22
  check "the port behind the NodePort still answers (the range alone is closed)" answers 8080
  check "the rule counted the dropped packets" holds 'nft list table inet infra_nodeports | grep -qE "counter packets [1-9]"'
  problems="$(in_c 'systemd-analyze verify infra-nodeport-guard.service k3s.service k3s-agent.service 2>&1' || true)"
  check "systemd-analyze verify: no word about the units (${problems:-nothing})" [ -z "$problems" ]

  echo "-- k3s and a guard that holds"
  in_c 'systemctl enable -q k3s; systemctl start k3s'
  check "k3s starts" within 10 'systemctl is-active -q k3s'
  pid="$(pid_of)"
  in_c 'systemctl reload infra-nodeport-guard; systemctl restart infra-nodeport-guard'
  install_guard || fail "installing again: $out"
  check "reload, restart and a second installation: the same k3s process ($pid)" [ "$pid" = "$(pid_of)" ]
  in_c 'systemctl stop infra-nodeport-guard'
  check "the guard's unit stopped: the same k3s process, the range stays closed" bash -c '[[ "$1" == "$2" ]]' _ "$pid" "$(pid_of)"
  check "the guard's unit stopped: the NodePort stays closed" silent 30080
  docker restart -t 20 "$C" >/dev/null; booted || fail "no multi-user.target after a reboot"
  check "reboot: k3s runs, the guard's unit is active" within 20 'systemctl is-active -q k3s && systemctl is-active -q infra-nodeport-guard'
  check "reboot: the NodePort is closed, SSH answers" bash -c '[[ "$1" == yes ]]' _ "$(silent 30080 && answers 22 && echo yes)"

  check "reboot: the guard's unit says that it loads the rules, and no ERROR" \
    holds 'journalctl -b -u infra-nodeport-guard --no-pager > /tmp/log; grep -q "No rules are loaded yet" /tmp/log && grep -q "are closed on eth0" /tmp/log && ! grep -q ERROR /tmp/log'

  echo "-- an outdated rules file on disk, and good rules loaded"
  within 10 'systemctl is-active -q k3s' || fail "k3s does not run"
  pid="$(pid_of)"; in_c 'cp /etc/infra-nodeport-guard.nft /root/good.nft; sed -i "s/\"eth0\"/\"vlan4000\"/" /etc/infra-nodeport-guard.nft'
  check "the file is outdated (sanity)" holds 'grep -q "iifname { \"vlan4000\" }" /etc/infra-nodeport-guard.nft && nft -c -f /etc/infra-nodeport-guard.nft'
  for verb in reload restart reload-or-restart; do
    check "$verb: succeeds, the good rules stay loaded" \
      holds "systemctl $verb infra-nodeport-guard && nft list table inet infra_nodeports | grep -q 'iifname \"eth0\"' && /usr/local/sbin/infra-nodeport-guard-check"
    check "$verb: the NodePort stays closed, the same k3s process" bash -c '[[ "$1" == yes && "$2" == "$3" ]]' _ "$(silent 30080 && echo yes)" "$pid" "$(pid_of)"
  done
  in_c 'ip route del default'
  check "no default route for a moment: a reload fails, and the good rules stay loaded" \
    holds '! systemctl reload infra-nodeport-guard && nft list table inet infra_nodeports | grep -q "iifname \"eth0\""'
  in_c 'ip route add default via 192.0.2.1 dev eth0; nft delete table inet infra_nodeports'
  check "no rules loaded: the unit loads the outdated file, and fails" \
    holds '! systemctl reload infra-nodeport-guard && nft list table inet infra_nodeports | grep -q "iifname \"vlan4000\""'
  in_c 'mv /root/good.nft /etc/infra-nodeport-guard.nft; systemctl reload-or-restart infra-nodeport-guard'
  check "the right file again: the unit replaces rules that do not pass" holds /usr/local/sbin/infra-nodeport-guard-check

  echo "-- the uplink has another name after a reboot (eth0 -> eth1)"
  in_c 'echo eth1 > /etc/uplink'; docker restart -t 20 "$C" >/dev/null
  check "the boot finishes" booted
  check "SSH answers" within 10 'ip netns exec internet timeout 2 nc -z 192.0.2.10 22'
  check "the guard's unit failed" within 10 'systemctl is-failed -q infra-nodeport-guard'
  sleep 12
  check "k3s does not run, and systemd keeps trying" holds '! systemctl is-active -q k3s && [[ "$(systemctl show -p NRestarts --value k3s)" -ge 1 ]] && [[ "$(systemctl show -p MainPID --value k3s)" == 0 ]]'
  check "its journal says why" holds 'journalctl -u k3s -u infra-nodeport-guard --no-pager | grep -q "closes the range on: eth0; wanted: eth1"'
  check "the check says why" fails /usr/local/sbin/infra-nodeport-guard-check
  if install_guard; then ok "installing the guard again: $(tail -1 <<<"$out")"; else fail "installing the guard again: $out"; fi
  check "k3s comes back by itself" within 20 'systemctl is-active -q k3s'
  check "the NodePort is closed on eth1" silent 30080

  echo "-- the network is late: no public interface at boot"
  in_c 'echo none > /etc/uplink'; docker restart -t 20 "$C" >/dev/null
  check "the boot finishes" booted
  sleep 7
  check "k3s does not run" holds '! systemctl is-active -q k3s && systemctl is-failed -q infra-nodeport-guard'
  in_c 'echo eth1 > /etc/uplink; /usr/local/sbin/fake-net'
  check "the network comes: k3s starts by itself, and so does the guard's unit" within 25 'systemctl is-active -q k3s && systemctl is-active -q infra-nodeport-guard'
  check "the NodePort is closed" silent 30080

  echo "-- the rules are lost while k3s runs"
  pid="$(pid_of)"; in_c 'nft delete table inet infra_nodeports'
  check "the check fails" fails /usr/local/sbin/infra-nodeport-guard-check
  check "nothing stops k3s: only its next start looks (documented)" [ "$pid" = "$(pid_of)" ]
  in_c 'systemctl restart k3s' >/dev/null 2>&1 || true; sleep 7
  check "k3s restarted: it does not run" fails 'systemctl is-active -q k3s'
  in_c 'systemctl start infra-nodeport-guard'
  check "'systemctl start' does nothing for an active unit" fails 'nft list table inet infra_nodeports'
  in_c 'systemctl reload-or-restart infra-nodeport-guard'
  check "'systemctl reload-or-restart' brings the rules and k3s back" within 20 '/usr/local/sbin/infra-nodeport-guard-check && systemctl is-active -q k3s'

  echo "-- forms in which nft lists the table"
  for names in "eth1 vlan4000" "eth1 vlan4000 d1 d2 d3 d4 d5"; do
    in_c 'for i in 1 2 3 4 5; do ip link add d$i type dummy 2>/dev/null; done; true'
    if install_guard "$names"; then ok "$names: $(tail -1 <<<"$out")"; else fail "$names: $out"; fi
  done
  for change in 'chain inet infra_nodeports prerouting { policy drop; }' 'rule inet infra_nodeports prerouting accept' \
    'chain inet infra_nodeports other'; do
    in_c "nft 'add $change'"; check "changed by hand (add $change): the check fails" fails /usr/local/sbin/infra-nodeport-guard-check
    install_guard "eth1 vlan4000" || fail "repair: $out"
  done
  # One name with a comma in it, which no interface has: it closes the range on neither of the two.
  for one in '"eth1,vlan4000"' '{ "eth1,vlan4000" }' '{ "vlan4000", "eth1,d1" }'; do
    in_c "sed 's/iifname { .* } ct/iifname $one ct/' /etc/infra-nodeport-guard.nft > /tmp/one.nft && nft -f /tmp/one.nft"
    check "a rule for $one: loaded, the NodePort is open, and the check fails" \
      holds 'nft list table inet infra_nodeports | grep -qE "\"eth1,(vlan4000|d1)\"" && ip netns exec internet timeout 2 nc -z 192.0.2.10 30080 && ! /usr/local/sbin/infra-nodeport-guard-check'
    in_c 'systemctl reload-or-restart infra-nodeport-guard'
    check "a rule for $one: a reload repairs it" silent 30080
  done
  in_c 'nft "flush table inet infra_nodeports"'; check "an empty chain: the check fails" fails /usr/local/sbin/infra-nodeport-guard-check
  install_guard "eth1 vlan4000" || fail "repair: $out"
  in_c 'nft "add table inet infra_nodeports { flags dormant; }"'
  check "a dormant table (all rules there, none in force): the NodePort is open, and the check fails" \
    holds 'ip netns exec internet timeout 2 nc -z 192.0.2.10 30080 && ! /usr/local/sbin/infra-nodeport-guard-check'
  install_guard "eth1 vlan4000" || fail "repair: $out"

  echo "-- undo, as the skill says"
  in_c 'rm /etc/systemd/system/k3s.service.d/infra-nodeport-guard.conf /etc/systemd/system/k3s-agent.service.d/infra-nodeport-guard.conf
    systemctl disable -q --now infra-nodeport-guard
    rm /etc/systemd/system/infra-nodeport-guard.service /etc/infra-nodeport-guard.nft /usr/local/sbin/infra-nodeport-guard-check
    systemctl daemon-reload; nft delete table inet infra_nodeports'
  check "the NodePort answers again" within 5 'ip netns exec internet timeout 2 nc -z 192.0.2.10 30080'
  check "k3s starts without the guard" holds 'systemctl restart k3s && systemctl is-active -q k3s'
done
if [[ $failures -gt 0 ]]; then echo "$failures check(s) failed"; exit 1; fi
echo "All checks passed"
