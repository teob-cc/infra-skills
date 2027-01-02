#!/usr/bin/env bash
# Checks the SSH access that tools/provision-gpu-host.sh leaves behind, without a host: ssh and the
# host's ufw are stand-ins (stubs/, remote/), and the ssh stand-in honours the firewall rules, so a
# lockout would show. The environment is a fake (envs/).
#
#   1. new host, tailnet login works: 22/tcp is opened first, closed after the login, sshd hardened;
#   2. tailnet login not confirmed (unreachable, waiting for a browser, another host, no Tailscale):
#      the open rule stays, the script says what to do and still ends well; an inherited TS_IP is
#      not used, the address is the one of the host's tailscale0;
#   3. re-runs: a host that is closed already is not opened again (VLAN_IP is used); a running host
#      reached over the LAN is closed only with a tailnet login;
#   4. UFW_ALLOW_SSH_FROM: rules for each network; a value that is no network, or an exported one, is
#      not used; a network ufw refuses stops the run before the firewall is on;
#   5. an sshd that cannot be hardened is a warning; --skip-ufw leaves the firewall alone; another
#      rule that may open SSH is reported, and then the script does not call SSH closed; a rule in
#      front of the tailscale0 rule that can block SSH over Tailscale keeps the open rule; a firewall
#      that is off, with a saved rule that could block the login in use, is not switched on, also when
#      ufw lists that rule behind an allow: it may be one for IPv6 that really comes first, and the
#      allow of a profile such as OpenSSH may be for another port;
#   6. --nvidia-driver reaches the script sent to the host; a value that is no driver branch is refused;
#   7. a tool that fails, here or on the host, is not taken for an answer;
#   8. a login that does not come in on port 22 of the host, or not known where, stops the run before
#      anything is changed, but not with --skip-ufw; Tailscale SSH, which does not say, is known by its
#      process; a login is over the tailnet when it comes in on the address of tailscale0, whatever the
#      network; a login that the SSH configuration sends elsewhere proves nothing about Tailscale; the
#      host's name and addresses come from env.properties only;
#   9. the command that asks how the login came in is one line that tcsh, bash, dash and zsh accept.
# Usage: tests/gpu-host/run.sh
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
SCRIPT="$REPO/tools/provision-gpu-host.sh"
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/home"
export HOME="$WORK/home" PATH="$HERE/stubs:$PATH" KUBECONFIG=/dev/null
unset TAILSCALE_TAG UFW_ALLOW_SSH_FROM EXTERNAL_IP VLAN_IP MASTER_VLAN_IP TS_IP
fails=0
check() { local name=$1; shift; if "$@" >/dev/null 2>&1; then echo "ok    $name"; else echo "FAIL  $name"; fails=$((fails+1)); fi; }
hasnt() { ! grep -qE -- "$1" "$2"; }

fresh() { # fresh <name> [env line...]: a new host without a firewall, and its environment
  local name=$1; shift
  export STUB_HOST="$WORK/$name" INFRA_ENVS_ROOT="$WORK/$name-envs"
  mkdir -p "$STUB_HOST"; echo allow >"$STUB_HOST/default"; : >"$STUB_HOST/rules"; : >"$STUB_HOST/events"
  cp -R "$HERE/envs" "$INFRA_ENVS_ROOT"
  [[ $# -eq 0 ]] || printf '%s\n' "$@" >>"$INFRA_ENVS_ROOT/fake/gpu-worker/env.properties"
}
running() { # the host has a firewall that is on, with these rules
  touch "$STUB_HOST/on"; echo deny >"$STUB_HOST/default"; printf '%s\n' "$@" >"$STUB_HOST/rules"
}
saved() { # the host's firewall is off, with these rules from before
  printf '%s\n' "$@" >"$STUB_HOST/rules"; cp "$STUB_HOST/rules" "$STUB_HOST/saved"
}
run() { # run <tag> [flags]: output in $WORK/<tag>.out, exit code in $WORK/<tag>.rc
  local tag=$1 rc=0; shift
  bash "$SCRIPT" fake gpu-worker --ssh-user stub --ssh-key /dev/null --skip-nvidia --skip-docker "$@" \
    >"$WORK/$tag.out" 2>&1 </dev/null || rc=$?
  echo "$rc" >"$WORK/$tag.rc"
}
rc() { cat "$WORK/$1.rc"; }
OPEN='^ufw allow 22/tcp( |$)'
TS="ufw allow in on tailscale0 comment 'Tailscale'"
before() { # before <file> <a> <b>: line a comes before line b
  local a b; a=$(grep -nF -- "$2" "$1" | head -1 | cut -d: -f1); b=$(grep -nF -- "$3" "$1" | head -1 | cut -d: -f1)
  [[ -n "$a" && -n "$b" && "$a" -lt "$b" ]]
}
reach() { ssh "stub@$1" true; }

echo "== 1. new host"
fresh new; run new
check "new: exits 0" test "$(rc new)" = 0
check "new: 22/tcp is open before the firewall goes on" before "$STUB_HOST/events" "ufw allow 22/tcp comment SSH" "ufw --force enable"
check "new: the rule goes only after a login over Tailscale" before "$STUB_HOST/events" "login stub@100.100.0.2" "ufw delete allow 22/tcp"
check "new: no rule opens 22/tcp on every interface" hasnt "$OPEN" "$STUB_HOST/rules"
check "new: tailscale0 is the only way in" test "$(cat "$STUB_HOST/rules")" = "$TS"
check "new: the host is reachable over Tailscale" reach 100.100.0.2
check "new: sshd hardened for the login user" grep -qx "sshd-hardening login_user='stub'" "$STUB_HOST/events"

echo "== 2. tailnet login not confirmed"
for how in down hang other; do
  fresh "$how"; STUB_TAILNET=$how run "$how"
  check "$how: exits 0" test "$(rc "$how")" = 0
  check "$how: the open rule stays" grep -qE "$OPEN" "$STUB_HOST/rules"
  check "$how: the host is still reachable over the LAN" reach 192.0.2.20
  check "$how: says so, with the command to close it" \
    bash -c 'grep -q "not confirmed" "$1" && grep -q "sudo ufw delete allow 22/tcp" "$1"' _ "$WORK/$how.out"
done
fresh nots; STUB_TS_STATE="" run nots --skip-tailscale
check "no Tailscale: exits 0" test "$(rc nots)" = 0
check "no Tailscale: the open rule stays" grep -qE "$OPEN" "$STUB_HOST/rules"
for ip in 192.0.2.20 100.100.0.2; do
  fresh "inherit-$ip"; STUB_TS_STATE="" TS_IP=$ip run "inherit-$ip" --skip-tailscale
  check "no Tailscale, inherited TS_IP=$ip: the open rule stays, the LAN works" reach 192.0.2.20
  check "no Tailscale, inherited TS_IP=$ip: not reported as verified" hasnt "SSH over Tailscale works" "$WORK/inherit-$ip.out"
done
fresh infile 'TS_IP=192.0.2.20'; STUB_TS_STATE="" run infile --skip-tailscale
check "no Tailscale, TS_IP in env.properties: the open rule stays, the LAN works" reach 192.0.2.20
fresh nodev; STUB_TS_DEV="" run nodev
check "a Tailscale without the interface tailscale0: the open rule stays" grep -qE "$OPEN" "$STUB_HOST/rules"
fresh inherited; TS_IP=192.0.2.20 run inherited --skip-tailscale
check "--skip-tailscale on a tailnet host, inherited TS_IP: the login goes to tailscale0" grep -qx "login stub@100.100.0.2" "$STUB_HOST/events"
fresh skipts; run skipts --skip-tailscale
check "--skip-tailscale on a tailnet host: closed after a login" hasnt "$OPEN" "$STUB_HOST/rules"

echo "== 3. re-runs"
fresh closed; running "$TS"; run closed
check "closed host: exits 0" test "$(rc closed)" = 0
check "closed host: falls back to VLAN_IP" grep -q "falling back to its Tailscale address 100.100.0.2" "$WORK/closed.out"
check "closed host: 22/tcp is never opened again" hasnt "^ufw allow 22/tcp" "$STUB_HOST/events"
fresh lan; running "$TS" "ufw allow 22/tcp comment 'SSH'"; STUB_TAILNET=down run lan
check "running host over the LAN, no tailnet login: the open rule stays" grep -qE "$OPEN" "$STUB_HOST/rules"
check "running host over the LAN, no tailnet login: still reachable" reach 192.0.2.20
run lan2
check "running host over the LAN, tailnet login: closed" hasnt "$OPEN" "$STUB_HOST/rules"
fresh auto; running "$TS"; rc=0
bash "$SCRIPT" fake gpu-worker --ssh-key /dev/null --skip-nvidia --skip-docker >"$WORK/auto.out" 2>&1 </dev/null || rc=$?
check "closed host, no --ssh-user: found over VLAN_IP" bash -c '[[ $1 == 0 ]] && grep -q "SSH: admin@100.100.0.2" "$2"' _ "$rc" "$WORK/auto.out"
fresh placeholder 'VLAN_IP="<tailscale-ip>"'; run placeholder
check "VLAN_IP is a placeholder: the run works over EXTERNAL_IP" test "$(rc placeholder)" = 0

echo "== 4. UFW_ALLOW_SSH_FROM"
fresh cidr 'UFW_ALLOW_SSH_FROM="192.0.2.0/24, 2001:db8::/32"'; run cidr
check "two networks: exits 0" test "$(rc cidr)" = 0
check "two networks: a rule for each, tailscale0, nothing else" test "$(cut -d"'" -f1 "$STUB_HOST/rules" | sed 's/ comment $//' | sort)" = "$(sort <<'R'
ufw allow in on tailscale0
ufw allow from 192.0.2.0/24 to any port 22 proto tcp
ufw allow from 2001:db8::/32 to any port 22 proto tcp
R
)"
check "LAN network: reachable over the LAN after the open rule is gone" reach 192.0.2.20
# shellcheck disable=SC2016  # literal text, not an expansion
for bad in '0.0.0.0/0' '::/0' '192.0.2.0' 'any' '192.0.2.0/24;reboot' "192.0.2.0/24'" '$(id)/24' '*'; do
  fresh bad "UFW_ALLOW_SSH_FROM=$(printf %q "$bad")"; run bad
  check "refused before any change: $bad" bash -c '[[ $1 != 0 && ! -s "$2/events" ]] && grep -q "UFW_ALLOW_SSH_FROM: " "$3"' _ "$(rc bad)" "$STUB_HOST" "$WORK/bad.out"
  rm -rf "$STUB_HOST" "$INFRA_ENVS_ROOT"
done
fresh exported; UFW_ALLOW_SSH_FROM=198.51.100.0/24 run exported
check "an exported value is not used" hasnt "198.51.100" "$STUB_HOST/rules"
fresh reject 'UFW_ALLOW_SSH_FROM=192.0.2.0/99'; STUB_UFW_REJECT=/99 run reject
check "a network ufw refuses: the run stops, the firewall is not on" bash -c '[[ $1 != 0 && ! -e "$2/on" ]]' _ "$(rc reject)" "$STUB_HOST"

echo "== 5. sshd, --skip-ufw, other rules"
fresh sshd; STUB_SSHD_RC=1 run sshd
check "sshd not hardened: exits 0 with a warning" bash -c '[[ $1 == 0 ]] && grep -q "sshd still accepts" "$2"' _ "$(rc sshd)" "$WORK/sshd.out"
fresh skipufw; run skipufw --skip-ufw
check "--skip-ufw: exits 0, no ufw call" bash -c '[[ $1 == 0 ]] && ! grep -q "^ufw" "$2"' _ "$(rc skipufw)" "$STUB_HOST/events"
check "--skip-ufw: sshd is hardened all the same" grep -q "^sshd-hardening" "$STUB_HOST/events"
fresh other; running "ufw allow 22/tcp" "ufw limit OpenSSH"; run other
check "another rule opens SSH: kept and reported" bash -c 'grep -q "^ufw limit OpenSSH" "$1" && grep -q "may still open SSH" "$2"' _ "$STUB_HOST/rules" "$WORK/other.out"
n=0
for r in "ufw limit OpenSSH" "ufw allow 22" "ufw limit 22/tcp" "ufw allow ssh" "ufw allow 20:25/tcp" "ufw allow 22,443/tcp comment 'admin'" \
  "ufw allow in on eth0" "ufw allow in on eth0 to any port 22 proto tcp" "ufw allow from 192.0.2.0/24" "ufw allow from 192.0.2.7 to any port 22 proto tcp" \
  "ufw allow Admin" "ufw limit 'Admin tools'" "ufw allow from any port 80" "ufw allow log 22/tcp" "ufw allow something new"; do
  n=$((n+1)); fresh "left$n"; running "$TS" "ufw allow 22/tcp" "$r"; run "left$n"
  check "'$r' is left: named in a warning, kept, and no claim that SSH is closed" bash -c \
    'grep -q "may still open SSH" "$1" && ! grep -q "no longer opens" "$1" && grep -qxF -- "$2" "$1" && grep -qxF -- "$2" "$3"' _ \
    "$WORK/left$n.out" "$r" "$STUB_HOST/rules"
done
fresh leftall; running "$TS" "ufw allow in on eth0" "ufw allow 22/tcp" "ufw allow 443/tcp" "ufw allow from 10.0.0.0/8" "ufw limit Admin"; run leftall
check "several rules are left: each of them is named, and no other" test \
  "$(grep '^ufw ' "$WORK/leftall.out")" = "$(printf '%s\n' "ufw allow in on eth0" "ufw allow from 10.0.0.0/8" "ufw limit Admin")"
check "several rules are left: only the open rule is deleted" test "$(grep -c "^ufw delete" "$STUB_HOST/events")" = 1
fresh nets 'UFW_ALLOW_SSH_FROM="192.0.2.7/24 198.51.100.7/32 2001:DB8:0::1/32"'
running "$TS" "ufw allow 22/tcp" "ufw allow from 192.0.2.0/24 to any port 22 proto tcp comment 'SSH from UFW_ALLOW_SSH_FROM'" \
  "ufw allow from 198.51.100.7 to any port 22 proto tcp" "ufw allow from 2001:db8::1/32 to any port 22 proto tcp"
run nets --skip-tailscale
check "rules of UFW_ALLOW_SSH_FROM as ufw writes them are not called left over" bash -c 'grep -q "no longer opens" "$1" && ! grep -E "^ufw .*(192.0.2.0/24|198.51.100.7 |2001:db8::1/32)" "$1"' _ "$WORK/nets.out"
fresh dropped; running "$TS" "ufw allow 22/tcp" "ufw allow from 192.0.2.0/24 to any port 22 proto tcp comment 'SSH from UFW_ALLOW_SSH_FROM'"; run dropped
check "a network taken out of UFW_ALLOW_SSH_FROM is named" grep -q "^ufw allow from 192.0.2.0/24" "$WORK/dropped.out"
fresh leftnot; running "$TS" "ufw allow 80,443/tcp" "ufw allow 2222/tcp" "ufw allow 22/tcp" "ufw allow 22/udp" "ufw allow out 22/tcp" \
  "ufw route allow in on eth0 out on eth1" "ufw allow in on eth0 to any port 9100 proto tcp" "ufw allow in on tailscale0 to any port 22 proto tcp" "ufw deny from 10.0.0.0/8"; run leftnot
check "rules for other ports: SSH is reported closed" grep -q "UFW no longer opens 22/tcp on every interface" "$WORK/leftnot.out"
for r in "ufw deny in on tailscale0 to any port 22 proto tcp" "ufw reject in on tailscale0 to any port 22 proto tcp comment 'in on eth0'" \
  "ufw deny 22" "ufw deny OpenSSH" "ufw deny 20:25/tcp" "ufw deny 22,80/tcp" "ufw deny from 100.64.0.0/10" "ufw deny from 0.0.0.0/1"; do
  n=$((n+1)); fresh "deny$n"; running "ufw allow 22/tcp comment 'SSH'" "$r" "$TS"; run "deny$n"
  check "'$r' before tailscale0: exits 0, the open rule stays" bash -c '[[ $1 == 0 ]] && grep -qE "$2" "$3"' _ "$(rc "deny$n")" "$OPEN" "$STUB_HOST/rules"
  check "'$r' before tailscale0: still reachable, and the rule is named" bash -c \
    'ssh stub@192.0.2.20 true && grep -q "can block SSH over Tailscale" "$1" && ! grep -q "no longer opens" "$1"' _ "$WORK/deny$n.out"
done
for r in "ufw deny out 25/tcp" "ufw deny in on eth0 to any port 22 proto tcp" "ufw deny 3389" "ufw deny 80,443/tcp" "ufw deny 22/udp" \
  "ufw deny from 203.0.113.7" "ufw deny from 2001:db8:bad::/48" "ufw reject from 198.51.100.0/24 to any port 22 proto tcp" "ufw deny in on tailscale0 to any port 9100 proto tcp"; do
  n=$((n+1)); fresh "spare$n"; running "ufw allow 22/tcp" "$r" "$TS"; run "spare$n"
  check "'$r' before tailscale0: does not concern SSH over Tailscale, closed" hasnt "$OPEN" "$STUB_HOST/rules"
  check "'$r' before tailscale0: still reachable over Tailscale" reach 100.100.0.2
done
fresh swap; running "ufw allow 22/tcp" "ufw deny in on tailscale0"; run swap
check "'ufw deny in on tailscale0' becomes the allow, as ufw does it: closed, reachable over Tailscale" bash -c \
  '! grep -qE "$1" "$2" && ssh stub@100.100.0.2 true' _ "$OPEN" "$STUB_HOST/rules"
fresh after; running "ufw allow 22/tcp" "$TS" "ufw deny 22/tcp"; run after
check "a deny after tailscale0: closed, reachable over Tailscale" bash -c '! grep -qE "$1" "$2" && ssh stub@100.100.0.2 true' _ "$OPEN" "$STUB_HOST/rules"

echo "-- a firewall that is off, with saved rules"
stays_off() { # stays_off <tag> <rule>: the run stops, names the rule, and has changed nothing; SSH works both ways
  [[ "$(rc "$1")" != 0 && ! -e "$STUB_HOST/on" ]] && cmp -s "$STUB_HOST/rules" "$STUB_HOST/saved" &&
    grep -qxF -- "$2" "$WORK/$1.out" && reach 192.0.2.20 && reach 100.100.0.2
}
for r in "ufw deny 22" "ufw deny 22/tcp" "ufw reject 22/tcp comment 'no ssh'" "ufw deny OpenSSH" "ufw deny 20:25/tcp" "ufw deny in on eth0" \
  "ufw deny from 192.0.2.0/24" "ufw deny from 192.0.2.7 to any port 22 proto tcp" "ufw deny Admin" "ufw deny something new"; do
  n=$((n+1)); fresh "saved$n"; saved "ufw allow 443/tcp" "$r"; run "saved$n"
  check "saved '$r', login over the LAN: the firewall stays off, the rule is named" stays_off "saved$n" "$r"
done
fresh savedcidr 'UFW_ALLOW_SSH_FROM=192.0.2.0/24'; saved "ufw deny 22"; run savedcidr
check "saved 'ufw deny 22' with UFW_ALLOW_SSH_FROM: the firewall stays off" stays_off savedcidr "ufw deny 22"
for r in "ufw deny 22" "ufw deny in on tailscale0" "ufw deny from 100.64.0.0/10"; do
  n=$((n+1)); fresh "savedts$n" 'EXTERNAL_IP=100.100.0.2'; saved "$r"; run "savedts$n"
  check "saved '$r', login over Tailscale: the firewall stays off, the rule is named" stays_off "savedts$n" "$r"
done
for r in "ufw deny in on eth0" "ufw deny from 192.0.2.0/24"; do
  n=$((n+1)); fresh "savedok$n" 'EXTERNAL_IP=100.100.0.2'; saved "$r"; run "savedok$n"
  check "saved '$r', login over Tailscale: the firewall goes on, still reachable" bash -c '[[ $1 == 0 && -e "$2/on" ]] && ssh stub@100.100.0.2 true' _ "$(rc "savedok$n")" "$STUB_HOST"
done
for r in "ufw deny 3389" "ufw deny out 25/tcp" "ufw deny 22/udp" "ufw reject in on eth0 to any port 9100 proto tcp"; do
  n=$((n+1)); fresh "savedspare$n"; saved "$r"; run "savedspare$n"
  check "saved '$r': does not concern SSH, the firewall goes on, reachable over Tailscale" bash -c \
    '[[ $1 == 0 && -e "$2/on" ]] && ssh stub@100.100.0.2 true' _ "$(rc "savedspare$n")" "$STUB_HOST"
done
for port in 22 2222; do
  n=$((n+1)); fresh "savedprofile$n"; saved "ufw allow OpenSSH" "ufw deny from 192.0.2.0/24"; STUB_OPENSSH=$port STUB_TAILNET=down run "savedprofile$n"
  check "saved profile OpenSSH ($port) in front of a deny: proves nothing, the firewall stays off, the deny is named" stays_off "savedprofile$n" "ufw deny from 192.0.2.0/24"
  n=$((n+1)); fresh "savedprofile$n"; saved "ufw allow OpenSSH" "ufw deny 3389"; STUB_OPENSSH=$port STUB_TAILNET=down run "savedprofile$n"
  check "saved profile OpenSSH ($port) without a deny for SSH: the firewall goes on, reachable over the LAN" bash -c '[[ $1 == 0 && -e "$2/on" ]] && ssh stub@192.0.2.20 true' _ "$(rc "savedprofile$n")" "$STUB_HOST"
done
for r in "ufw allow 22/tcp" "ufw limit ssh"; do
  n=$((n+1)); fresh "savedfirst$n"; saved "$r" "ufw deny from 192.0.2.0/24"; STUB_TAILNET=down run "savedfirst$n"
  check "saved '$r' in front of a deny with an IPv4 address: the firewall goes on, reachable over the LAN" bash -c '[[ $1 == 0 && -e "$2/on" ]] && ssh stub@192.0.2.20 true' _ "$(rc "savedfirst$n")" "$STUB_HOST"
done
for r in "ufw deny from 2001:db8::/32" "ufw reject from 2001:db8::7 to any port 22 proto tcp" "ufw deny to 2001:db8::20 port 22 proto tcp" "ufw deny in on eth0 from 2001:db8::/32"; do
  n=$((n+1)); fresh "saved6$n" 'EXTERNAL_IP=2001:db8::20'; saved "$r" "ufw allow 22/tcp"; run "saved6$n"
  check "saved '$r', listed behind an allow: the firewall stays off, the rule is named" stays_off "saved6$n" "$r"
  check "saved '$r', listed behind an allow: the host is still reachable over IPv6" reach 2001:db8::20
done
for r in "ufw deny in on eth0 from ::/0|ufw deny in on eth0" "ufw reject from ::/0 to any port 22 proto tcp|ufw reject 22/tcp"; do
  for ip in 2001:db8::20 192.0.2.20; do # the login over the LAN need not suffer, but the list does not tell
    n=$((n+1)); fresh "savedany$n" "EXTERNAL_IP=$ip"; saved "${r%|*}" "ufw allow 22/tcp"; run "savedany$n"
    check "saved '${r%|*}', listed as '${r#*|}' behind an allow, login to $ip: the firewall stays off, the rule is named" stays_off "savedany$n" "${r#*|}"
    check "saved '${r%|*}', login to $ip: the host is still reachable over IPv6" reach 2001:db8::20
  done
done
for r in "ufw deny 22" "ufw deny in on eth0"; do
  n=$((n+1)); fresh "savedboth$n"; saved "ufw allow 22/tcp" "$r"; run "savedboth$n"
  check "saved '$r' behind an allow, no address that tells IPv4 from IPv6: the firewall stays off, the rule is named" stays_off "savedboth$n" "$r"
done
for r in "ufw deny from 2001:db8::/32 to any port 443 proto tcp" "ufw deny from 192.0.2.0/24" "ufw deny to 192.0.2.20 port 22 proto tcp"; do
  n=$((n+1)); fresh "savedbehind$n" 'EXTERNAL_IP=2001:db8::20'; saved "ufw allow 22/tcp" "$r"; STUB_TAILNET=down run "savedbehind$n"
  check "saved '$r' behind an allow: harmless, the firewall goes on, reachable over IPv6 and the LAN" bash -c \
    '[[ $1 == 0 && -e "$2/on" ]] && ssh stub@2001:db8::20 true && ssh stub@192.0.2.20 true' _ "$(rc "savedbehind$n")" "$STUB_HOST"
done
for r in "ufw deny to 2001:db8::20 port 22 proto tcp" "ufw deny in on tailscale0 from ::/0" "ufw deny 22"; do
  n=$((n+1)); fresh "savedts6$n" 'EXTERNAL_IP=100.100.0.2'; saved "ufw allow in on tailscale0" "$r"; run "savedts6$n"
  check "saved '$r' behind an allow, login over Tailscale, which is IPv4: the firewall goes on, still reachable" bash -c \
    '[[ $1 == 0 && -e "$2/on" ]] && ssh stub@100.100.0.2 true' _ "$(rc "savedts6$n")" "$STUB_HOST"
done

echo "== 6. --nvidia-driver"
nvidia() { # nvidia <tag> [flags]: like run, with the driver step
  local tag=$1 rc=0; shift
  bash "$SCRIPT" fake gpu-worker --ssh-user stub --ssh-key /dev/null --skip-docker "$@" >"$WORK/$tag.out" 2>&1 </dev/null || rc=$?
  echo "$rc" >"$WORK/$tag.rc"
}
for v in "" 575 580-server 580-open 580-server-open; do
  fresh "drv$v"; nvidia "drv$v" ${v:+--nvidia-driver "$v"}
  check "driver ${v:-default}: exits 0, the host installs ${v:-580}" \
    bash -c '[[ $1 == 0 ]] && grep -qx "ubuntu-drivers install nvidia:$2" "$3"' _ "$(rc "drv$v")" "${v:-580}" "$STUB_HOST/nvidia.sh"
  check "driver ${v:-default}: no placeholder, valid bash" \
    bash -c '! grep -q PLACEHOLDER "$1" && bash -n "$1"' _ "$STUB_HOST/nvidia.sh"
done
# shellcheck disable=SC2016  # literal text, not an expansion
for bad in '' server 580-foo '580 ' '580;reboot' '$(id)' '580/x' '580,amdgpu'; do
  fresh bad; nvidia bad --nvidia-driver "$bad"
  check "refused before any change: '$bad'" \
    bash -c '[[ $1 != 0 && ! -s "$2/events" && ! -e "$2/nvidia.sh" ]] && grep -q -- "--nvidia-driver: " "$3"' _ "$(rc bad)" "$STUB_HOST" "$WORK/bad.out"
  rm -rf "$STUB_HOST" "$INFRA_ENVS_ROOT"
done

echo "== 7. a tool that fails is not an answer"
hostgrep() { # hostgrep <text in its arguments>: grep on the host fails when called with it
  mkdir -p "$STUB_HOST/bin"
  printf '#!/bin/bash\n[[ "$*" != *%q* ]] || { echo "grep: killed" >&2; exit 2; }\nexec %q "$@"\n' "$1" "$(command -v grep)" >"$STUB_HOST/bin/grep"
  chmod +x "$STUB_HOST/bin/grep"
}
fresh nodefault; running "$TS"; hostgrep incoming; run nodefault
check "the default policy cannot be told: 22/tcp is not opened on a closed host" hasnt "^ufw allow 22/tcp" "$STUB_HOST/events"
fresh nostatus; running "ufw allow from 192.0.2.0/24" "ufw deny 22" "$TS"; hostgrep active; run nostatus
check "on or off cannot be told: a firewall that is on is not called off" bash -c '[[ $1 == 0 ]] && ! grep -q "UFW is off" "$2"' _ "$(rc nostatus)" "$WORK/nostatus.out"
mkdir "$WORK/shims" # a cat that fails, without output, when its input has the text $BROKEN_CAT
# shellcheck disable=SC2016  # the text of the stand-in
printf '#!/bin/bash\n[[ $# == 0 ]] || exec /bin/cat "$@"\nt=$(/bin/cat; echo x)\n[[ -z "${BROKEN_CAT:-}" || "$t" != *"$BROKEN_CAT"* ]] || { echo "cat: killed" >&2; exit 5; }\nprintf %%s "${t%%x}"\n' >"$WORK/shims/cat"
chmod +x "$WORK/shims/cat"
for text in "has22()" "ufw --force enable"; do
  n=$((n+1)); fresh "build$n"; BROKEN_CAT=$text PATH="$WORK/shims:$PATH" run "build$n"
  check "the firewall script cannot be built ($text): the run stops, nothing changed" bash -c \
    '[[ $1 != 0 ]] && ! grep -q "^ufw" "$2/events" && ! grep -q "UFW configured" "$3"' _ "$(rc "build$n")" "$STUB_HOST" "$WORK/build$n.out"
done
fresh buildclose; BROKEN_CAT="can block SSH over Tailscale" PATH="$WORK/shims:$PATH" run buildclose
check "the closing script cannot be built: the open rule stays, SSH is not called closed" bash -c \
  '[[ $1 == 0 ]] && grep -qE "$2" "$3" && ! grep -q "no longer opens" "$4" && grep -q "Could not close 22/tcp" "$4"' _ "$(rc buildclose)" "$OPEN" "$STUB_HOST/rules" "$WORK/buildclose.out"
for c in "mktemp|" "awk|tailscale0" "cat|$WORK/late/file"; do # here, on the operator's side: the right output and then a failure
  tool=${c%%|*}; mkdir -p "$WORK/late"; rm -f "$WORK/late"/*
  # mktemp gives one fixed name, by which the stand-in for cat knows the file with the login's answer
  printf '#!/bin/bash\n: >%q; echo %q\n' "$WORK/late/file" "$WORK/late/file" >"$WORK/late/mktemp"
  # shellcheck disable=SC2016  # the text of the stand-in
  [[ "$tool" == mktemp ]] || printf '#!/bin/bash\n%q "$@"; rc=$?\n[[ "$*" != *%q* ]] || exit 5\nexit $rc\n' "$(command -v "$tool")" "${c#*|}" >"$WORK/late/$tool"
  [[ "$tool" != mktemp ]] || echo 'exit 5' >>"$WORK/late/mktemp"
  chmod +x "$WORK/late/mktemp" "$WORK/late/$tool"
  fresh "late-$tool"; PATH="$WORK/late:$PATH" run "late-$tool"
  check "$tool fails after it has printed the right text: no proof of a login, the open rule stays" bash -c \
    '[[ $1 == 0 ]] && grep -qE "$2" "$3" && grep -q "not confirmed" "$4"' _ "$(rc "late-$tool")" "$OPEN" "$STUB_HOST/rules" "$WORK/late-$tool.out"
done

echo "== 8. which host, port and interface"
PORT22="Let sshd listen on 22"
stopped() { # stopped <tag> <text>: the run ended before any change, and says so and what to do
  [[ "$(rc "$1")" != 0 && ! -s "$STUB_HOST/events" && ! -s "$STUB_HOST/rules" && ! -e "$STUB_HOST/on" ]] &&
    grep -qF -- "$2" "$WORK/$1.out" && grep -qF "$PORT22" "$WORK/$1.out" && grep -q -- "--skip-ufw" "$WORK/$1.out"
}
fresh port; STUB_PORT=2222 run port
check "the login comes in on port 2222: stops before any change, says which port and what to do" stopped port "on port 2222, not 22"
fresh portskip; STUB_PORT=2222 run portskip --skip-ufw
check "port 2222 with --skip-ufw: runs, no ufw call" bash -c '[[ $1 == 0 ]] && ! grep -q "^ufw" "$2"' _ "$(rc portskip)" "$STUB_HOST/events"
for c in "" "198.51.100.7 50000 192.0.2.20" "198.51.100.7 50000 192.0.2.20 22 x" "198.51.100.7 22 192.0.2.20 022" "22" "a b c 22" "tailscaled 22" \
  "198.51.100.7 50000 192.0.2.20;id 22" "198.51.100.7 50000 192.0.2.20 22"$'\n'"198.51.100.7 50000 192.0.2.20 22"; do
  n=$((n+1)); fresh "conn$n"; STUB_CONN=$c run "conn$n"
  check "SSH_CONNECTION is '${c//$'\n'/ / }': stops before any change" stopped "conn$n" "the firewall"
done
fresh connfail; STUB_CONN_FAIL=1 run connfail
check "the read of SSH_CONNECTION gives the right answer and fails: stops before any change" stopped connfail "Could not tell on which port"
fresh scope 'EXTERNAL_IP=2001:db8::20'; STUB_CONN='fe80::7%eth0 50000 fe80::20%eth0 22' run scope
check "a link-local IPv6 login: runs" test "$(rc scope)" = 0
fresh tsssh; running "$TS"; STUB_TS_SSH=1 run tsssh
check "closed host behind Tailscale SSH: a re-run works, stays closed" bash -c \
  '[[ $1 == 0 ]] && ! grep -qE "$2" "$3" && ssh stub@100.100.0.2 true && grep -q "no longer opens" "$4"' _ "$(rc tsssh)" "$OPEN" "$STUB_HOST/rules" "$WORK/tsssh.out"
fresh tssshnew; STUB_TS_SSH=1 run tssshnew
check "new host, Tailscale SSH proves the login: closed" bash -c '[[ $1 == 0 ]] && ! grep -qE "$2" "$3"' _ "$(rc tssshnew)" "$OPEN" "$STUB_HOST/rules"
for r in "ufw deny in on eth0" "ufw deny from 100.64.0.0/10"; do
  n=$((n+1)); fresh "cgnat$n" 'EXTERNAL_IP=100.80.0.20'; saved "$r"; STUB_LAN=100.80.0.20 run "cgnat$n"
  check "saved '$r', login over a LAN that uses 100.64.0.0/10: the firewall stays off, the rule is named, still reachable" bash -c \
    '[[ "$1" == yes ]] && STUB_LAN=100.80.0.20 ssh stub@100.80.0.20 true' _ "$(stays_off "cgnat$n" "$r" && echo yes)"
done
n=$((n+1)); fresh "cgnat$n" 'EXTERNAL_IP=100.100.0.2'; saved "ufw deny in on eth0"; STUB_TS_DEV="" run "cgnat$n"
check "the address of tailscale0 cannot be told: the strict check" stays_off "cgnat$n" "ufw deny in on eth0"
fresh redirected; STUB_TS_TO=192.0.2.20 run redirected
check "a login to the Tailscale address ends on the LAN address: no proof, the open rule stays" bash -c \
  '[[ $1 == 0 ]] && grep -qE "$2" "$3" && grep -q "not confirmed" "$4" && ssh stub@192.0.2.20 true' _ "$(rc redirected)" "$OPEN" "$STUB_HOST/rules" "$WORK/redirected.out"
fresh tsport; STUB_TS_PORT=2222 run tsport
check "a login to the Tailscale address comes in on port 2222: no proof, the open rule stays" bash -c \
  '[[ $1 == 0 ]] && grep -qE "$2" "$3" && grep -q "not confirmed" "$4"' _ "$(rc tsport)" "$OPEN" "$STUB_HOST/rules" "$WORK/tsport.out"
envfile() { printf '%s\n' "$@" >"$INFRA_ENVS_ROOT/fake/gpu-worker/env.properties"; } # the whole file
fresh noext; envfile HOSTNAME=gpu-worker.fake.example.com TAILSCALE_TAG=tag:gpu-worker
EXTERNAL_IP=192.0.2.20 VLAN_IP=100.100.0.2 run noext
check "EXTERNAL_IP only in the shell: stops, no login, names the file" bash -c \
  '[[ $1 != 0 && ! -s "$2/events" ]] && grep -q "EXTERNAL_IP is not set in .*gpu-worker/env.properties" "$3"' _ "$(rc noext)" "$STUB_HOST" "$WORK/noext.out"
fresh novlan; running "$TS"; envfile HOSTNAME=gpu-worker.fake.example.com EXTERNAL_IP=192.0.2.20 TAILSCALE_TAG=tag:gpu-worker
VLAN_IP=100.100.0.2 run novlan
check "VLAN_IP only in the shell: not used, no login" bash -c \
  '[[ $1 != 0 && ! -s "$2/events" ]] && ! grep -q "100.100.0.2" "$3" && grep -q "Cannot SSH to stub@192.0.2.20" "$3"' _ "$(rc novlan)" "$STUB_HOST" "$WORK/novlan.out"
fresh noname; envfile EXTERNAL_IP=192.0.2.20 TAILSCALE_TAG=tag:gpu-worker; HOSTNAME=operator.example.com run noname
check "HOSTNAME only in the shell: stops, names the file" bash -c \
  '[[ $1 != 0 && ! -s "$2/events" ]] && grep -q "HOSTNAME is not set in .*gpu-worker/env.properties" "$3"' _ "$(rc noname)" "$STUB_HOST" "$WORK/noname.out"

echo "== 9. the question to the login shell"
# The login shell of the host reads LOGIN_PATH_CMD first, whichever shell that is.
# shellcheck disable=SC2016
( eval "$(sed -n '/^LOGIN_PATH_CMD=/,/^$/p' "$SCRIPT")"; printf '%s' "$LOGIN_PATH_CMD" ) >"$WORK/question"
check "the command is one line" bash -c '[[ -s "$1" && "$(wc -l <"$1" | tr -d " ")" == 0 ]]' _ "$WORK/question"
check "the command has no exclamation mark (history in tcsh)" hasnt '!' "$WORK/question"
answers() { # answers <shell>: it runs the command and prints the connection; tcsh can loop on a command it cannot read
  local pid i
  SSH_CONNECTION="192.0.2.9 50000 192.0.2.20 22" "$1" -f -c "$(cat "$WORK/question")" >"$WORK/answer" 2>&1 </dev/null & pid=$!
  for i in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$pid" 2>/dev/null || break; /bin/sleep 0.5; done
  kill -KILL "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true
  [[ "$(cat "$WORK/answer")" == "192.0.2.9 50000 192.0.2.20 22" ]]
}
tried=0
for shell in tcsh bash dash zsh; do
  path=$(PATH=/bin:/usr/bin:/usr/local/bin:/opt/homebrew/bin command -v "$shell") || { echo "skip  $shell is not installed"; continue; }
  tried=$((tried+1))
  check "$shell -c: answers with the connection" answers "$path"
done
check "at least one shell was tried" test "$tried" -gt 0

echo
if (( fails )); then echo "$fails check(s) failed" >&2; exit 1; fi
echo "All checks passed"
