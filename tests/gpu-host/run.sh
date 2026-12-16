#!/usr/bin/env bash
# Checks the SSH access that tools/provision-gpu-host.sh leaves behind, without a host: ssh and the
# host's ufw are stand-ins (stubs/, remote/), and the ssh stand-in honours the firewall rules, so a
# lockout would show. The environment is a fake (envs/).
#
#   1. new host, tailnet login works: 22/tcp is opened first, closed after the login, sshd hardened;
#   2. tailnet login not confirmed (unreachable, waiting for a browser, another host, no Tailscale):
#      the open rule stays, the script says what to do and still ends well;
#   3. re-runs: a host that is closed already is not opened again (VLAN_IP is used); a running host
#      reached over the LAN is closed only with a tailnet login;
#   4. UFW_ALLOW_SSH_FROM: rules for each network; a value that is no network, or an exported one, is
#      not used; a network ufw refuses stops the run before the firewall is on;
#   5. an sshd that cannot be hardened is a warning; --skip-ufw leaves the firewall alone; another
#      rule that opens SSH is reported;
#   6. --nvidia-driver reaches the script sent to the host; a value that is no driver branch is refused.
# Usage: tests/gpu-host/run.sh
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
SCRIPT="$REPO/tools/provision-gpu-host.sh"
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/home"
export HOME="$WORK/home" PATH="$HERE/stubs:$PATH" KUBECONFIG=/dev/null
unset TAILSCALE_TAG UFW_ALLOW_SSH_FROM VLAN_IP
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
check "two networks: a rule for each, tailscale0, nothing else" test "$(cut -d"'" -f1 "$STUB_HOST/rules" | sort)" = "$(sort <<'R'
ufw allow in on tailscale0 comment 
ufw allow from 192.0.2.0/24 to any port 22 proto tcp comment 
ufw allow from 2001:db8::/32 to any port 22 proto tcp comment 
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
check "another rule opens SSH: kept and reported" bash -c 'grep -q "^ufw limit OpenSSH" "$1" && grep -q "another rule opens SSH" "$2"' _ "$STUB_HOST/rules" "$WORK/other.out"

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

echo
if (( fails )); then echo "$fails check(s) failed" >&2; exit 1; fi
echo "All checks passed"
