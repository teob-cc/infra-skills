#!/usr/bin/env bash
# Checks the host defaults of the provisioners (INFRA-285, INFRA-286, INFRA-287): firewall ports that are opt-in,
# sshd without password login, the optional Kubernetes API audit log, and doctor's look at the hosts.
# Nothing leaves the machine and nothing is changed on it: ssh, kubectl, helm and curl are stand-ins
# (stubs/), the sshd script runs against a fake root directory with a stand-in sshd, and the
# environments are fakes (envs/).
#
# What it checks:
#   1. provision::host_switch: true, false, unset, anything else; and an exported value does not count;
#   2. the postinstall of both scripts and all three places that fill it in: no placeholder left, the
#      result parses (bash -n), the inserted text arrives unchanged (& and \ included);
#   3. step 5 of the bare-metal postinstall, run against a stand-in ufw: which ports it opens;
#   4. the API audit log: files written only when asked for, levels None and Metadata only, size caps,
#      and step 14b takes the setting out again when the API does not come up, and only then;
#   5. the sshd script: what it writes, and every case in which it must change nothing;
#      and the NodePort guard, run against stand-ins that keep state (guard-stubs/): its rule, its units, every
#      write and every read that can fail, which interfaces it takes, and the cases it refuses; its check, against
#      tables that are not quite the guard's; that k3s does not start, no postinstall writes its completion marker
#      and no provisioner reports success while the check fails. live.sh shows the same with a real nft and systemd;
#   6. tools/doctor.sh: pending reboot, leftover rules, switches, unreachable hosts; only reads;
#   7. shellcheck of the generated scripts, the stubs, live.sh and this file (when installed).
#
# Usage: tests/host-hardening/run.sh        (needs bash, jq, yq, ssh-keygen)
# Literal ${...} in single quotes below are code for another shell, not expansions.
# shellcheck disable=SC2016
set -euo pipefail
export LC_ALL=C # bash 3.2 fills in the placeholders twelve times slower with a multi-byte one

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
# shellcheck source=tests/no-network.sh
source "$REPO/tests/no-network.sh"
for tool in jq yq ssh-keygen; do command -v "$tool" >/dev/null 2>&1 || { echo "Missing: $tool" >&2; exit 1; }; done
WORK="$(mktemp -d -t host-hardening-test-XXXX)"
mkdir -p "$WORK/home"
export HOME="$WORK/home" INFRA_ENVS_ROOT="$HERE/envs" KUBECONFIG=/dev/null PATH="$HERE/stubs:$PATH"
unset TAILSCALE_TAG TENANT UFW_ALLOW_MINECRAFT UFW_ALLOW_WG1 K3S_AUDIT_LOG PUBLIC_INTERFACES NODE_SSH_USER NODE_SSH_HOST

failures=0
ok() { echo "ok    $*"; }
fail() { echo "FAIL  $*"; failures=$((failures + 1)); }
check() { # <description> <command...>
  local d="$1"; shift
  if "$@"; then ok "$d"; else fail "$d"; fi
}
contains() { [[ "$1" == *"$2"* ]]; }
lacks() { [[ "$1" != *"$2"* ]]; }

BM="$REPO/tools/provision-hetzner-baremetal.sh"
CLOUD="$REPO/tools/provision-hetzner-cloud.sh"
# shellcheck disable=SC1091
source "$REPO/tools/provision-common.sh"

# --- 1. switches --------------------------------------------------------------------------------
echo "== 1. provision::host_switch"
check "unset -> false" [ "$(provision::host_switch UFW_ALLOW_WG1)" = false ]
check "empty -> false" [ "$(UFW_ALLOW_WG1='' provision::host_switch UFW_ALLOW_WG1)" = false ]
check "true -> true" [ "$(UFW_ALLOW_WG1=true provision::host_switch UFW_ALLOW_WG1)" = true ]
check "false -> false" [ "$(UFW_ALLOW_WG1=false provision::host_switch UFW_ALLOW_WG1)" = false ]
for bad in yes 1 TRUE "true;id" " true"; do
  if out="$(UFW_ALLOW_WG1="$bad" provision::host_switch UFW_ALLOW_WG1 envs/x/env.properties 2>&1)"; then
    fail "'$bad' accepted"
  else
    check "'$bad' refused, and the message names the key and the file" \
      bash -c '[[ "$1" == *UFW_ALLOW_WG1* && "$1" == *envs/x/env.properties* ]]' _ "$out"
  fi
done
# Every switch is dropped before the script sources env.properties (an exported value never counts)
# and goes through host_switch afterwards.
for pair in "$BM:UFW_ALLOW_MINECRAFT" "$BM:UFW_ALLOW_WG1" "$BM:K3S_AUDIT_LOG" "$CLOUD:K3S_AUDIT_LOG"; do
  f="${pair%:*}"; key="${pair##*:}"
  check "$(basename "$f"): $key is unset, then sourced, then checked" awk -v k="$key" '
    /^ *unset / && index($0, k) { u = NR }
    /^ *source "\$\{?ENV_FILE/ && u && !s { s = NR }
    index($0, k "=$(provision::host_switch " k) && s { c = NR }
    END { exit !(u && s > u && c > s) }' "$f"
done
out="$(export K3S_AUDIT_LOG=true UFW_ALLOW_WG1=true; provision::load_env fake >/dev/null 2>&1; echo "${K3S_AUDIT_LOG:-unset} ${UFW_ALLOW_WG1:-unset}")"
check "load_env: an exported switch does not count ($out)" [ "$out" = "unset unset" ]

# --- 2. rendered postinstalls -------------------------------------------------------------------
echo "== 2. rendered postinstalls"
template() { # <script>: the body of gen_postinstall, as the script prints it
  awk '/^function gen_postinstall\(\)\{/ { fn = 1; next }
    fn && /<<.POSTINSTALL_EOF.$/ { on = 1; next }
    on && $0 == "POSTINSTALL_EOF" { exit }
    on { print }' "$1"
}
server_block() { # <script>: the substitutions of the server path
  awk '/^    POSTINSTALL_CONTENT=\$\{POSTINSTALL_CONTENT\/\/@/ { on = 1 }
    on && /unset TAILSCALE_AUTHKEY/ { exit }
    on { print }' "$1"
}
tenant_block() { # the substitutions of tenant::provision (tenant and scope workers)
  awk '/^    content=\$\(gen_postinstall\)/ { on = 1; next }
    on && /info "Running postinstall/ { exit }
    on { print }' "$CLOUD"
}
# shellcheck disable=SC2034  # the blocks that are evaluated read these variables
render() { # <script> <minecraft> <wg1> <audit> [tenant] -> the filled-in postinstall
  (
    UFW_ALLOW_MINECRAFT="$2" UFW_ALLOW_WG1="$3" K3S_AUDIT_LOG="$4"
    VLAN_IP=192.168.100.1/24 HOSTNAME=fake.example.com EXTERNAL_IP=192.0.2.10 TAILSCALE_IP=100.100.0.1
    MASTER_VLAN_IP="" MASTER_PRIVATE_IP="" WORKER_MODE=false K3S_VERSION="" TAILSCALE_AUTHKEY="" PROVISION_TAILSCALE_LOGIN=""
    TAILSCALE_TAG=tag:env-fake PRIVATE_IP_ADDR=10.0.0.2 NODE_ROLE=server NODE_NAME=acme-1 SCOPE_UFW_RANGE=""
    if [[ "${5:-}" == tenant ]]; then
      NODE_ROLE=tenant-worker
      filled() { local content; content="$(template "$CLOUD")"; eval "$(tenant_block)"; printf '%s\n' "$content"; }
      filled
    else
      POSTINSTALL_CONTENT="$(template "$1")"
      eval "$(server_block "$1")"
      printf '%s\n' "$POSTINSTALL_CONTENT"
    fi
  )
}
render "$BM" false false false > "$WORK/bm-default.sh"
render "$BM" true true true > "$WORK/bm-all.sh"
render "$CLOUD" "" "" false > "$WORK/cloud-default.sh"
render "$CLOUD" "" "" true > "$WORK/cloud-audit.sh"
render "$CLOUD" "" "" "" tenant > "$WORK/tenant.sh"
provision::sshd_hardening_script admin > "$WORK/sshd.sh"
provision::k3s_audit_files_script > "$WORK/audit.sh"
provision::nodeport_guard_script > "$WORK/guard.sh"
provision::nodeport_guard_check "" > "$WORK/guard-check.sh"
within() { # <file> <text file>: the text is in the file as one block, unchanged
  local a b; a="$(cat "$1")"; b="$(cat "$2")"
  [[ "$a" == *"$b"* ]]
}
for r in bm-default bm-all cloud-default cloud-audit tenant; do
  check "$r: rendered (sanity)" [ "$(wc -l < "$WORK/$r.sh")" -gt 400 ]
  # Only the scope worker's path fills in SCOPE_UFW_RANGE; a server never reads it.
  left="$(grep -oE '@[A-Z][A-Z0-9_]+@' "$WORK/$r.sh" | sort -u | grep -vx '@SCOPE_UFW_RANGE@' | tr '\n' ' ' || true)"
  check "$r: no placeholder left (${left:-none})" [ -z "$left" ]
  check "$r: parses (bash -n)" bash -n "$WORK/$r.sh"
  check "$r: holds the sshd script unchanged" within "$WORK/$r.sh" "$WORK/sshd.sh"
  check "$r: holds the NodePort guard unchanged" within "$WORK/$r.sh" "$WORK/guard.sh"
done
for r in bm-default bm-all cloud-default cloud-audit; do
  check "$r: holds the audit files unchanged" within "$WORK/$r.sh" "$WORK/audit.sh"
done
check "tenant: no audit policy (an agent has no API server)" bash -c '! grep -q "audit.k8s.io/v1" "$1"' _ "$WORK/tenant.sh"
check "both scripts embed shared text, no copy of it" bash -c '! grep -lE "^PasswordAuthentication|audit.k8s.io/v1" "$@"' _ "$BM" "$CLOUD"

step() { # <rendered file> <n> <next>: one step of the postinstall
  awk -v a="^# Step $2: " -v b="^# Step $3: " '$0 ~ a { on = 1 } $0 ~ b { on = 0 } on' "$1"
}

# --- 3. firewall --------------------------------------------------------------------------------
echo "== 3. bare-metal postinstall step 5: UFW"
ufw_rules() { # <rendered file> -> the ufw calls of step 5
  mkdir -p "$WORK/default"; echo 'DEFAULT_FORWARD_POLICY="DROP"' > "$WORK/default/ufw"
  step "$1" 5 6 | sed -e "s#/etc/default/ufw#$WORK/default/ufw#g" > "$WORK/step5.sh"
  rm -f "$WORK/ufw.log"; touch "$WORK/ufw.log"
  UFW_LOG="$WORK/ufw.log" bash -c '
    set -euo pipefail
    skip_if_done(){ return 1; }; mark_step(){ :; }; ufw(){ printf "ufw %s\n" "$*" >> "$UFW_LOG"; }; sed(){ :; }
    VLAN_IP=192.168.100.1; source "$1"' _ "$WORK/step5.sh" >/dev/null 2>&1 || echo "step 5 failed" >> "$WORK/ufw.log"
  cat "$WORK/ufw.log"
}
rules="$(ufw_rules "$WORK/bm-default.sh")"
check "default: step 5 ran to its end" lacks "$rules" "step 5 failed"
check "default: 443/tcp open" contains "$rules" "ufw allow 443/tcp"
check "default: 80/udp open (VPN gateway)" contains "$rules" "ufw allow 80/udp"
check "default: 25565/tcp not opened" lacks "$rules" 25565
check "default: 81/udp not opened" lacks "$rules" "81/udp"
rules="$(ufw_rules "$WORK/bm-all.sh")"
check "both switches on: 25565/tcp open" contains "$rules" "ufw allow 25565/tcp"
check "both switches on: 81/udp open" contains "$rules" "ufw allow 81/udp"
render "$BM" false true false > "$WORK/bm-wg1.sh"
rules="$(ufw_rules "$WORK/bm-wg1.sh")"
check "only UFW_ALLOW_WG1: 81/udp and not 25565/tcp" bash -c '[[ "$1" == *"allow 81/udp"* && "$1" != *25565* ]]' _ "$rules"
check "the cloud postinstall opens neither" bash -c '! grep -qE "ufw allow (25565|81|80)/" "$1"' _ "$CLOUD"

# --- 4. API audit log ---------------------------------------------------------------------------
echo "== 4. Kubernetes API audit log"
provision::k3s_audit_policy > "$WORK/policy.yaml"
check "policy: is an audit.k8s.io/v1 Policy" [ "$(yq -r '.apiVersion + " " + .kind' "$WORK/policy.yaml")" = "audit.k8s.io/v1 Policy" ]
levels="$(yq -r '.rules[].level' "$WORK/policy.yaml" | sort -u | tr '\n' ' ')"
check "policy: no level that records a body ($levels)" [ "$levels" = "Metadata None " ]
check "policy: the last rule catches every other write" [ "$(yq -o=json -I=0 '.rules[-1]' "$WORK/policy.yaml")" = '{"level":"Metadata"}' ]
check "policy: reads of Secrets come before the rule that drops reads" bash -c '
  yq -o=json "$1" | jq -e "
    [.rules | to_entries[] | select(.value.level == \"Metadata\" and ([.value.resources[]?.resources[]?] | index(\"secrets\"))) | .key][0] as \$s
    | [.rules | to_entries[] | select(.value == {level: \"None\", verbs: [\"get\", \"list\", \"watch\"]}) | .key][0] as \$r
    | \$s != null and \$r != null and \$s < \$r" >/dev/null' _ "$WORK/policy.yaml"
audit_files() { # <rendered file> <dir> -> runs the audit part of step 13 with its paths under <dir>
  mkdir -p "$2"
  awk '/^    if \[\[ "(true|false)" == "true" \]\]; then$/ { on = 1; buf = "" } on { buf = buf $0 "\n" }
    on && /^    fi$/ { if (buf ~ /20-infra-audit/) { printf "%s", buf; exit } on = 0 }' "$1" \
    | sed -e "s#/etc/rancher#$2/etc/rancher#g" -e "s#/var/lib/rancher#$2/var/lib/rancher#g" > "$2/step.sh"
  [[ -s "$2/step.sh" ]] || { echo "audit part not found"; return 1; }
  bash -euo pipefail "$2/step.sh"
}
audit_files "$WORK/bm-default.sh" "$WORK/a-off" >/dev/null
check "bare metal, off: nothing written" [ ! -e "$WORK/a-off/etc" ]
audit_files "$WORK/cloud-default.sh" "$WORK/c-off" >/dev/null
check "cloud, off: nothing written" [ ! -e "$WORK/c-off/etc" ]
for r in bm-all cloud-audit; do
  d="$WORK/a-$r"; audit_files "$WORK/$r.sh" "$d" >/dev/null
  dropin="$d/etc/rancher/k3s/config.yaml.d/20-infra-audit.yaml"
  check "$r: the policy file is the policy" bash -c 'sed "s#$3##g" "$1" | cmp -s - "$2"' _ "$d/etc/rancher/k3s/audit-policy.yaml" "$WORK/policy.yaml" "$d"
  check "$r: the drop-in adds to kube-apiserver-arg" [ "$(yq -r 'keys | join(",")' "$dropin")" = "kube-apiserver-arg+" ]
  args="$(yq -r '.["kube-apiserver-arg+"][]' "$dropin" | sed "s#$d##" | tr '\n' ' ')"
  check "$r: arguments with rotation limits" [ "$args" = \
    "audit-policy-file=/etc/rancher/k3s/audit-policy.yaml audit-log-path=/var/lib/rancher/k3s/server/logs/audit.log audit-log-maxsize=100 audit-log-maxbackup=9 audit-log-maxage=30 " ]
  check "$r: policy, drop-in and log directory are root-only" bash -c '
    [ -z "$(find "$1/etc/rancher/k3s/audit-policy.yaml" "$1/etc/rancher/k3s/config.yaml.d" "$1/var/lib/rancher/k3s/server/logs" -perm +077 2>/dev/null \
      || find "$1/etc/rancher/k3s/audit-policy.yaml" "$1/etc/rancher/k3s/config.yaml.d" "$1/var/lib/rancher/k3s/server/logs" -perm /077)" ]' _ "$d"
done
fallback() { # <rendered file> <dir> <api: up|bad-audit|down> -> runs the fallback of step 14b
  mkdir -p "$2/k3s/config.yaml.d" "$2/systemd"; : > "$2/k3s/config.yaml.d/20-infra-audit.yaml"; : > "$2/log"
  awk '/^    K3S_AUDIT_DROP_IN=/ { on = 1 } on { print } on && /^    fi$/ { exit }' "$1" \
    | sed -e "s#/etc/rancher/k3s#$2/k3s#g" -e "s#/run/systemd/system#$2/systemd#g" > "$2/step.sh"
  [[ -s "$2/step.sh" ]] || { echo "fallback not found"; return 1; }
  API="$3" DIR="$2" bash -euo pipefail -c '
    kubectl(){ case "$API" in up) true ;; down) false ;; bad-audit) [[ ! -e "$DIR/k3s/config.yaml.d/20-infra-audit.yaml" ]] ;; esac; }
    systemctl(){ echo "systemctl $*" >> "$DIR/log"; }; timeout(){ shift; "$@"; }; sleep(){ :; }
    journalctl(){ echo "loading audit policy file: rules[0].level: Unsupported value"; }
    source "$DIR/step.sh"' 2>&1
}
for r in bm-all cloud-audit; do
  out="$(fallback "$WORK/$r.sh" "$WORK/f-$r-up" up)"
  check "$r, step 14b, API up: says and changes nothing" [ -z "$out" -a -e "$WORK/f-$r-up/k3s/config.yaml.d/20-infra-audit.yaml" -a ! -s "$WORK/f-$r-up/log" ]
  out="$(fallback "$WORK/$r.sh" "$WORK/f-$r-bad" bad-audit)"
  check "$r, step 14b, API down because of the audit log: ERROR with the cause" \
    bash -c '[[ "$1" == *"ERROR: the k3s API did not come up with the API audit log on"*"loading audit policy file"*"ERROR: k3s runs WITHOUT"* ]]' _ "$out"
  check "$r, step 14b: the drop-in is out of config.yaml.d and kept" \
    [ ! -e "$WORK/f-$r-bad/k3s/config.yaml.d/20-infra-audit.yaml" -a -e "$WORK/f-$r-bad/k3s/20-infra-audit.yaml.failed" ]
  check "$r, step 14b: k3s restarted once" [ "$(cat "$WORK/f-$r-bad/log")" = "systemctl restart k3s" ]
  out="$(fallback "$WORK/$r.sh" "$WORK/f-$r-down" down)"
  check "$r, step 14b, API down anyway: does not blame the audit log" contains "$out" "the cause is something else"
done

# --- 5. sshd ------------------------------------------------------------------------------------
echo "== 5. sshd script"
for bad in "" "a b" 'x;id' "../x" Root; do
  [[ -z "$bad" ]] && continue
  if provision::sshd_hardening_script "$bad" >/dev/null 2>&1; then fail "user name '$bad' accepted"; else ok "user name '$bad' refused"; fi
done
# The script runs against a fake root directory. Its stand-in sshd reads the drop-ins in order and
# then the main file, and keeps the first value, as sshd does.
ssh-keygen -q -t ed25519 -N '' -C test -f "$WORK/key"
cat > "$WORK/fake-sshd" <<'SSHD'
#!/usr/bin/env bash
root="${FAKE_ROOT:?}"
files=("$root"/etc/ssh/sshd_config.d/*.conf "$root/etc/ssh/sshd_config")
[[ -e "$root/main-first" ]] && files=("$root/etc/ssh/sshd_config" "$root"/etc/ssh/sshd_config.d/*.conf)
if cat "${files[@]}" 2>/dev/null | grep -q Bogus; then echo "Bad configuration option: Bogus" >&2; exit 255; fi
if [[ -e "$root/reject-new" && -e "$root/etc/ssh/sshd_config.d/00-infra-hardening.conf" && "$1" == -t ]]; then
  echo "rejected" >&2; exit 255
fi
[[ "$1" == -T ]] || exit 0
{ cat "${files[@]}" 2>/dev/null
  printf '%s\n' 'PasswordAuthentication yes' 'KbdInteractiveAuthentication yes' 'X11Forwarding no' \
    'PubkeyAuthentication yes' 'AuthorizedKeysFile .ssh/authorized_keys .ssh/authorized_keys2'; } \
  | awk 'NF && !/^#/ { k = tolower($1); if (!(k in s)) { s[k] = 1; $1 = k; print } }'
SSHD
chmod +x "$WORK/fake-sshd"
sshd_host() { # <name>: a fake host whose image ships password login; admin has a key
  local r="$WORK/h-$1"
  mkdir -p "$r/etc/ssh/sshd_config.d" "$r/home/admin/.ssh" "$r/systemd"
  printf 'PasswordAuthentication yes\n' > "$r/etc/ssh/sshd_config.d/50-cloud-init.conf"
  printf 'X11Forwarding yes\n' > "$r/etc/ssh/sshd_config"
  cp "$WORK/key.pub" "$r/home/admin/.ssh/authorized_keys"
  chmod 755 "$r/home/admin"; chmod 700 "$r/home/admin/.ssh"; chmod 600 "$r/home/admin/.ssh/authorized_keys"
  echo "$r"
}
DROP=etc/ssh/sshd_config.d/00-infra-hardening.conf
harden() { # <fake host dir> -> output in $out, exit code in $rc, systemctl calls in <dir>/systemctl
  local r="$1"; rc=0; : > "$r/systemctl"
  sed -e "s#/etc/ssh#$r/etc/ssh#g" -e "s#/run/sshd#$r/run-sshd#g" -e "s#/run/systemd/system#$r/systemd#g" \
    "$WORK/sshd.sh" > "$r/script.sh"
  out="$(FAKE_ROOT="$r" FAKE_SSHD="$WORK/fake-sshd" bash -c '
    id(){ echo "${FAKE_UID:-0}"; }
    getent(){ [[ -e "$FAKE_ROOT/no-admin" ]] || echo "admin:x:1000:27::$FAKE_ROOT/home/admin:/bin/bash"; }
    # GNU stat, on any machine: the owner is always admin, the mode is the real one
    stat(){ case "$3" in %U) echo admin ;; %a) command stat -L -c %a "$4" 2>/dev/null || command stat -L -f %Lp "$4" ;; esac; }
    command(){ if [[ "$1" == -v && "$2" == sshd ]]; then echo "$FAKE_SSHD"; else builtin command "$@"; fi; }
    systemctl(){ echo "systemctl $*" >> "$FAKE_ROOT/systemctl"; [[ "$1" != is-active || ! -e "$FAKE_ROOT/ssh-inactive" ]]; }
    source "$FAKE_ROOT/script.sh"' 2>&1)" || rc=$?
}
refused() { # <description> <fake host dir> <part of the message>
  harden "$2"
  check "$1: exit $rc, says why" bash -c '[[ "$1" != 0 && "$2" == *"$3"* && "$2" == *"Nothing changed"* ]]' _ "$rc" "$out" "$3"
  check "$1: no drop-in left, no reload" bash -c '[[ ! -e "$1" ]] && ! grep -q reload "$2"' _ "$2/$DROP" "$2/systemctl"
}
h="$(sshd_host good)"; harden "$h"
check "key in place, image ships 50-*.conf with password login: rc $rc" [ "$rc" = 0 ]
eff="$(FAKE_ROOT="$h" "$WORK/fake-sshd" -T | grep -E '^(password|kbd|x11)' | sort | tr '\n' ' ')"
check "in effect: $eff" [ "$eff" = "kbdinteractiveauthentication no passwordauthentication no x11forwarding no " ]
check "sshd reloaded, not restarted" [ "$(grep -v is-active "$h/systemctl")" = "systemctl reload ssh" ]
cp "$h/$DROP" "$WORK/dropin.1"; harden "$h"
check "second run: rc $rc, same file" cmp -s "$h/$DROP" "$WORK/dropin.1"
h="$(sshd_host inactive)"; touch "$h/ssh-inactive"; harden "$h"
check "sshd not running (socket activation): rc $rc, no reload" bash -c '[[ "$1" == 0 ]] && ! grep -q reload "$2"' _ "$rc" "$h/systemctl"
h="$(sshd_host nouser)"; touch "$h/no-admin"; refused "no such user" "$h" "no user admin"
h="$(sshd_host nokey)"; rm "$h/home/admin/.ssh/authorized_keys"; refused "no authorized_keys" "$h" "no valid public key"
h="$(sshd_host badkey)"; echo garbage > "$h/home/admin/.ssh/authorized_keys"; refused "no valid key" "$h" "no valid public key"
h="$(sshd_host stub)"; printf 'no-pty,command="echo Please login as the user admin" %s\n' "$(cat "$WORK/key.pub")" > "$h/home/admin/.ssh/authorized_keys"
refused "only a key with a forced command" "$h" "forced command"
h="$(sshd_host mixed)"; printf '# laptop\nno-pty,command="x" %s\n%s\n' "$(cat "$WORK/key.pub")" "$(cat "$WORK/key.pub")" > "$h/home/admin/.ssh/authorized_keys"; harden "$h"
check "a forced-command key next to a normal one is fine: rc $rc" [ "$rc" = 0 ]
h="$(sshd_host loose)"; chmod 777 "$h/home/admin"; refused "home writable by others" "$h" "writable by group or others"
h="$(sshd_host nopubkey)"; echo 'PubkeyAuthentication no' > "$h/etc/ssh/sshd_config.d/10-x.conf"; refused "key login off" "$h" "public key login is off"
h="$(sshd_host keysfile)"; echo 'AuthorizedKeysFile /etc/keys/%u' > "$h/etc/ssh/sshd_config.d/10-x.conf"; refused "keys read from elsewhere" "$h" "does not read"
h="$(sshd_host broken)"; echo 'Bogus yes' >> "$h/etc/ssh/sshd_config"; refused "configuration already broken" "$h" "does not accept its current configuration"
h="$(sshd_host rejected)"; touch "$h/reject-new"; refused "sshd -t rejects the new file" "$h" "rejects the new configuration"
h="$(sshd_host loses)"; touch "$h/main-first"; echo 'PasswordAuthentication yes' >> "$h/etc/ssh/sshd_config"; refused "the drop-in does not win" "$h" "is not in effect"
h="$(sshd_host restore)"; echo '# older version' > "$h/$DROP"; touch "$h/reject-new"; harden "$h"
check "rejected, with an older drop-in there: the older one is back" [ "$rc" != 0 -a "$(cat "$h/$DROP")" = "# older version" ]
h="$(sshd_host notroot)"; FAKE_UID=1000; export FAKE_UID; refused "not root" "$h" "must run as root"; unset FAKE_UID
# Step 16 around it: a failure must not stop the postinstall, and a rejected configuration is never loaded.
for r in bm-default cloud-default; do
  step "$WORK/$r.sh" 16 17 | awk '{ print } /mark_step "16-ssh-hardening"/ { getline; print; exit }' > "$WORK/step16.sh"
  check "$r: step 16 cut out (sanity)" bash -n "$WORK/step16.sh"
  for state in good bad; do
    h="$(sshd_host "step16-$r-$state")"; rm "$h/home/admin/.ssh/authorized_keys"; : > "$h/systemctl"
    [[ $state == bad ]] && echo 'Bogus yes' >> "$h/etc/ssh/sshd_config"
    sed -e "s#/etc/ssh#$h/etc/ssh#g" -e "s#/run/sshd#$h/run-sshd#g" -e "s#/run/systemd/system#$h/systemd#g" "$WORK/step16.sh" > "$h/step16.sh"
    out="$(FAKE_ROOT="$h" FAKE_SSHD="$WORK/fake-sshd" bash -euo pipefail -c '
      skip_if_done(){ return 1; }; mark_step(){ echo "marked $1"; }; sed(){ :; }; ps(){ echo systemd; }
      id(){ echo 0; }; getent(){ echo "admin:x:1000:27::$FAKE_ROOT/home/admin:/bin/bash"; }; stat(){ echo admin; }
      sshd(){ "$FAKE_SSHD" "$@"; }; pgrep(){ return 1; }; cat(){ command cat "$@"; }
      systemctl(){ echo "systemctl $*" >> "$FAKE_ROOT/systemctl"; }
      source "$FAKE_ROOT/step16.sh"' 2>&1)" || out+=" FAILED"
    check "$r, step 16, admin has no key ($state configuration): warns and goes on" \
      bash -c '[[ "$1" == *"WARNING: sshd still accepts"*"marked 16-ssh-hardening"* && "$1" != *FAILED* ]]' _ "$out"
    if [[ $state == bad ]]; then
      check "$r, step 16: a rejected configuration is not loaded" bash -c '[[ "$1" == *"NOT reloading"* && ! -s "$2" ]]' _ "$out" "$h/systemctl"
    fi
  done
done

# --- 5a. NodePort guard -------------------------------------------------------------------------
echo "== 5a. NodePort guard"
# The script runs against a fake root directory. The stand-ins of guard-stubs/ keep state: nft the loaded table,
# systemctl the units, whose commands it really runs, the installed check among them. What only a kernel or systemd
# itself can tell is in live.sh.
PART=main; GUARD_BIN="$WORK/guard-bin"; mkdir -p "$GUARD_BIN"
cp "$HERE/guard-stubs/ip" "$HERE/guard-stubs/systemctl" "$HERE/guard-stubs/apt-get" "$GUARD_BIN/"
cp "$HERE/guard-stubs/nft" "$GUARD_BIN/nft.package"
# shellcheck disable=SC2016  # their text, not expansions
{
  printf '#!/bin/sh\necho "${FAKE_UID:-0}"; exit "${FAKE_ID_RC:-0}"\n' > "$GUARD_BIN/id"
  printf '#!/bin/sh\n' > "$GUARD_BIN/sleep"
  printf '#!/bin/sh\necho reboot >> "$G/calls"\n' > "$GUARD_BIN/reboot"
  printf '#!/bin/sh\nexec "$@"\n' > "$GUARD_BIN/sudo"
}
chmod +x "$GUARD_BIN"/*
# The parts below do not depend on each other: four at a time, printed in the order given.
# shellcheck disable=SC2030,SC2031  # the count of a part leaves its subshell in a file
parts() { # <"function argument...">...: runs each in a process of its own, with hosts of its own ($PART)
  local p file
  for p in "$@"; do
    while (( $(jobs -rp | wc -l) >= 4 )); do sleep 0.2; done
    file="$WORK/part.${p//[^a-z0-9]/-}"
    # shellcheck disable=SC2086  # the function and its arguments
    ( failures=0; PART="${p//[^a-z0-9]/-}"; $p; echo "$failures" > "$file.failures" ) > "$file.out" 2>&1 &
  done
  wait
  for p in "$@"; do
    file="$WORK/part.${p//[^a-z0-9]/-}"; cat "$file.out"
    # A part that ended early has no number: that is a failure, not a pass.
    if [[ -s "$file.failures" ]]; then failures=$((failures + $(cat "$file.failures"))); else fail "'$p' did not run to its end"; fi
  done
}
host() { # <name>: a new fake host in $g, of the running part; eth0 is its public interface
  g="$WORK/h-$PART/$1"; mkdir -p "$g/etc/systemd/system" "$g/usr/local/sbin" "$g/net" "$g/kernel" "$g/systemd" "$g/fail" "$g/bin"; : > "$g/calls"
  cp "$GUARD_BIN/nft.package" "$g/bin/nft"
  touch "$g/net/if_inet6" "$g/net/dev"
  echo "inet 192.0.2.10/32" > "$g/net/addr.eth0"; echo "inet 198.51.100.7/24" > "$g/net/addr.eth1"
  echo "inet 192.168.100.1/24" > "$g/net/addr.vlan4000"; echo "inet 100.100.0.1/32" > "$g/net/addr.tailscale0"
  routes "default via 192.0.2.1 dev eth0 proto static onlink" "default via fe80::1 dev eth0 metric 1024 pref medium"
}
routes() { printf '%s\n' "$1" > "$g/net/route4"; printf '%s\n' "${2:-}" > "$g/net/route6"; }
breaks() { # [name [call]]: from now on that command fails on $g, or that call of it; without a name none does
  rm -rf "${g:?}/fail" "${g:?}"/count.*; mkdir -p "$g/fail"
  rm -f "${g:?}/bin"/{cat,chmod,mkdir,mktemp,mv,awk,sort}
  [[ $# -gt 0 ]] || return 0
  printf '%s' "${2:-}" > "$g/fail/$1"
  case "$1" in cat|chmod|mkdir|mktemp|mv|awk|sort) cp "$HERE/guard-stubs/fail-on-demand" "$g/bin/$1" ;; esac
}
rooted() { # the paths of a script moved below $g
  sed -e "s#/etc/#$g/etc/#g" -e "s#/proc/net/#$g/net/#g" -e "s#/usr/local/sbin/#$g/usr/local/sbin/#g"
}
in_host() { G="$g" PATH="$g/bin:$GUARD_BIN:$PATH" "$@"; }
on_host() { # <script> -> $out, $rc. As over SSH: the script is standard input's text.
  rc=0; out="$(in_host bash -s < "$1" 2>&1)" || rc=$?
}
guard() { # [interfaces]: runs the installer on $g
  : > "$g/calls"
  provision::nodeport_guard_script "${1:-}" | rooted > "$g/guard.sh"; on_host "$g/guard.sh"
}
CHECK=usr/local/sbin/infra-nodeport-guard-check
verify() { rc=0; out="$(in_host "$g/$CHECK" 2>&1)" || rc=$?; } # runs the installed check
with_k3s() { # the units that get.k3s.io writes, as far as they matter here
  local u; for u in k3s k3s-agent; do
    echo "$u" >> "$g/k3s-installed"
    printf '[Unit]\nWants=network-online.target\n[Service]\nRestart=always\nExecStart=/usr/local/bin/k3s\n' > "$g/etc/systemd/system/$u.service"
  done
  in_host systemctl daemon-reload
}
runs() { [[ -e "$g/systemd/active.$1" ]]; }
boot() { # a reboot: the kernel starts empty, systemd starts what is enabled, and k3s when it is installed
  rm -f "${g:?}/kernel/table" "${g:?}/systemd"/active.* "${g:?}/systemd"/loaded.* "${g:?}/systemd"/failed.* "${g:?}/systemd"/*.pid; : > "$g/calls"
  in_host systemctl daemon-reload
  [[ ! -e "$g/systemd/enabled.infra-nodeport-guard" ]] || in_host systemctl start infra-nodeport-guard.service >/dev/null 2>&1 || true
  local u; for u in k3s k3s-agent; do [[ ! -e "$g/k3s-installed" ]] || in_host systemctl start "$u" >/dev/null 2>&1 || true; done
}
closed_on() { # the interfaces of the loaded rule
  sed -n 's/^[[:space:]]*iifname \(.*\) ct state new .* drop$/\1/p' "$g/kernel/table" 2>/dev/null | tr -d '{}",' | xargs
}
says() { [[ "$rc" != 0 && "$out" == *"$1"* ]]; } # failed, for that reason
RULES=etc/infra-nodeport-guard.nft; UNIT=etc/systemd/system/infra-nodeport-guard.service
DROP_IN=etc/systemd/system/k3s.service.d/infra-nodeport-guard.conf; AGENT_DROP_IN=etc/systemd/system/k3s-agent.service.d/infra-nodeport-guard.conf
untouched() { [[ "$rc" != 0 && ! -e "$g/$RULES" && ! -e "$g/$UNIT" && ! -e "$g/$CHECK" && ! -e "$g/$DROP_IN" && ! -e "$g/kernel/table" && ! -e "$g/systemd/enabled.infra-nodeport-guard" ]] && no_leftovers; }
no_leftovers() { [[ -z "$(find "$g/etc" "$g/usr" -name 'infra-nodeport-guard*.??????')" ]]; }
refuses() { # <description> <part of the message>
  check "$1: refused, says why" says "$2"; check "$1: nothing written" untouched
}

moved() { host "$1"; guard; routes "default via 198.51.100.1 dev eth1"; } # protected on eth0, the uplink is now eth1

rules() { # the files, the rule, a reboot, a second run
  host plain; guard
  check "one uplink: exit 0, the range is closed on it" [ "$rc" = 0 -a "$(closed_on)" = eth0 ]
  check "the rule: new TCP, UDP and SCTP connections to the range, on the public interface only" grep -qxF \
    '    iifname { "eth0" } ct state new meta l4proto { tcp, udp, sctp } th dport 30000-32767 counter drop' "$g/$RULES"
  check "one drop and nothing else that decides about a packet" [ "$(grep -cE 'drop|reject|accept' "$g/$RULES")" = 2 ]
  check "before the redirect of kube-proxy (nat, priority -100)" grep -q 'hook prerouting priority mangle; policy accept;' "$g/$RULES"
  check "never flushes the ruleset of others" bash -c '! grep -rq "flush" "$1/etc"' _ "$g"
  check "files: readable for all, writable for root" bash -c '[[ -z "$(find "${@:2}" ! -perm 0644)" && -n "$(find "$1" -perm 0755)" ]]' _ \
    "$g/$CHECK" "$g/$RULES" "$g/$UNIT" "$g/$DROP_IN" "$g/$AGENT_DROP_IN"
  check "no temporary file is left" no_leftovers
  check "unit: after the network, whose interfaces it checks" [ "$(grep -cE '^(Wants|After)=network-online.target$' "$g/$UNIT")" = 2 ]
  # systemd's default dependencies bring local file systems (the rules, nft) and a stop at shutdown.
  check "unit: keeps systemd's default dependencies" bash -c '! grep -q DefaultDependencies "$1"' _ "$g/$UNIT"
  for d in k3s k3s-agent; do
    check "drop-in of $d: wants the guard's unit and starts after it" \
      [ "$(grep -cE '^(Wants|After)=infra-nodeport-guard.service$' "$g/etc/systemd/system/$d.service.d/infra-nodeport-guard.conf")" = 2 ]
  done
  check "unit: stopping it does not open the range" bash -c '! grep -q "^ExecStop" "$1"' _ "$g/$UNIT"
  boot; check "after a reboot the range is closed again" [ "$(closed_on)" = eth0 ]
  guard; check "again: exit 0, one rule" [ "$rc" = 0 -a "$(closed_on)" = eth0 ]
  check "again: never unprotected in between" bash -c '! grep -q UNPROTECTED "$1"' _ "$g/calls"
  check "again: the active unit is reloaded, not just started" grep -q '^systemctl reload-or-restart' "$g/calls"
  host numbers; touch "$g/no-protocol-names"; guard; check "nft lists the protocols as numbers: exit 0" [ "$rc" = 0 -a "$(closed_on)" = eth0 ]
}

replaced() { # rules that change
  echo "-- replacing rules"
  moved move; guard
  check "the uplink changed: closed on the new one" [ "$rc" = 0 -a "$(closed_on)" = eth1 ]
  check "the uplink changed: never unprotected in between" bash -c '! grep -q UNPROTECTED "$1"' _ "$g/calls"
  boot; check "the uplink changed: also after a reboot" [ "$(closed_on)" = eth1 ]
  moved load; breaks nft-load; guard
  check "the new rules do not load: exit code says so" [ "$rc" != 0 ]
  check "the new rules do not load: the old ones stay loaded" [ "$(closed_on)" = eth0 ]
  breaks; boot; check "the new rules do not load: the old ones come back after a reboot" [ "$(closed_on)" = eth0 ]
  moved stale; breaks nft-ignore; guard
  check "stale rules: not reported as success, and names what is loaded" says "closes the range on: eth0; wanted: eth1"
}
# Every write that can fail, call by call: the check, the rules, the unit, the two drop-ins. The stand-ins' own
# commands are not counted, so each number is a call of the script.
installed() { (cd "$g" && find etc usr -type f -exec cksum {} + | sort); }
writes() { # <command:call>...: every write that can fail
  for w in "$@"; do
    moved "w-${w/:/-}"; before="$(installed)"; breaks "${w%:*}" "${w#*:}"; guard
    check "write fails ($w): exit code says so, no success message, still protected, no temporary file" \
      [ "$rc" != 0 -a "$(lacks "$out" "are closed on" && echo yes)" = yes -a -n "$(closed_on)" -a "$(no_leftovers && echo yes)" = yes ]
    # Until the first mv everything is written beside its target.
    [[ "$w" == mv:* ]] || check "write fails ($w): every installed file is as it was" [ -n "$before" -a "$(installed)" = "$before" ]
    breaks; guard; check "write fails ($w): the next run repairs it" [ "$rc" = 0 -a "$(closed_on)" = eth1 ]
  done
}
units() { # every call of systemctl that can fail
  for v in daemon-reload enable reload-or-restart is-enabled; do
    host "s-$v"; breaks "systemctl-$v"; guard; check "systemctl $v fails: exit code says so" [ "$rc" != 0 ]
    moved "t-$v"; breaks "systemctl-$v"; guard; check "systemctl $v fails on a protected host: exit code says so, still protected" [ "$rc" != 0 -a -n "$(closed_on)" ]
  done
}

packages() { # nftables is missing
  echo "-- nft is not installed"
  host nonft; rm "${g:?}/bin/nft"; guard
  check "nftables is installed, then the range is closed" [ "$rc" = 0 -a "$(closed_on)" = eth0 -a "$(grep -c '^apt-get .*install -y nftables' "$g/calls")" = 1 ]
  check "apt does not read the script from standard input" [ ! -s "$g/apt-stdin" ]
  for v in update install; do
    host "nonft-$v"; rm "${g:?}/bin/nft"; breaks "apt-$v"; guard; check "apt-get $v fails: refused, nothing written" untouched
  done
  check "apt-get install fails: says that the package may be there" bash -c '[[ "$1" == *"nftables may be installed now. Nothing else changed."* && "$1" != *"Nothing changed."* ]]' _ "$out"
  host nonft-routes; rm "${g:?}/bin/nft"; routes "" ""; guard
  check "nftables installed, then refused: says that it was installed" bash -c '[[ "$1" == *"nftables was installed. Nothing else changed."* && "$1" != *"Nothing changed."* ]]' _ "$out"
  guard; check "the next run, with nft there: nothing changed" says "Nothing changed."
}

interfaces() { # which interfaces are closed
  echo "-- which interfaces"
  host two; routes "default via 192.0.2.1 dev eth0" "default via fe80::1 dev eth1"; guard
  check "IPv4 and IPv6 on different interfaces: both" [ "$rc" = 0 -a "$(closed_on)" = "eth0 eth1" ]
  host metric; routes $'default via 192.0.2.1 dev eth0 proto static\ndefault via 192.168.100.254 dev vlan4000 proto static metric 500'; guard
  check "a private default beside the public one: only the public interface" [ "$rc" = 0 -a "$(closed_on)" = eth0 ]
  check "a private default beside the public one: the output names it" contains "$out" "no public address: vlan4000"
  host multi; routes 'default proto static metric 100 \	nexthop via 192.0.2.1 dev eth0 weight 1 \	nexthop via 198.51.100.1 dev eth1 weight 1'; guard
  check "multipath default: every nexthop's interface" [ "$rc" = 0 -a "$(closed_on)" = "eth0 eth1" ]
  host unreach; routes "default via 192.0.2.1 dev eth0" "unreachable default dev lo metric 4294967295 error -101 pref medium"; guard
  check "an unreachable IPv6 default does not count" [ "$rc" = 0 -a "$(closed_on)" = eth0 ]
  host none; routes "" ""; guard; refuses "no default route" "no default route"
  host tailnet; routes "default dev tailscale0"; guard; refuses "default route through Tailscale only" "no interface with a default route has a public address"
  host exitnode; routes $'default dev tailscale0 metric 5\ndefault via 192.0.2.1 dev eth0'; guard; check "a default through Tailscale beside the public one: Tailscale is left alone" [ "$rc" = 0 -a "$(closed_on)" = eth0 ]
  host odd; routes 'default via 192.0.2.1 dev a"b'; guard; refuses "odd interface name" "unexpected interface name"
  for a in "inet 10.0.0.2/24" "inet 172.31.1.5/20" "inet 192.168.1.5/24" "inet 100.64.0.9/10" "inet6 fd00::5/64" ""; do
    host private; echo "$a" > "$g/net/addr.eth0"; guard
    check "only ${a:-no address} on the uplink: ambiguous, refused, names the key" [ "$(untouched && says PUBLIC_INTERFACES && echo yes)" = yes ]
  done
  for a in "inet 172.32.0.1/24" "inet 100.128.0.1/24" "inet6 2001:db8::1/64"; do
    host public; echo "$a" > "$g/net/addr.eth0"; guard; check "$a counts as public" [ "$rc" = 0 -a "$(closed_on)" = eth0 ]
  done

  echo "-- named interfaces"
  host nat; echo "inet 10.0.0.2/24" > "$g/net/addr.eth0"; guard eth0; check "named: taken although its address is private" [ "$rc" = 0 -a "$(closed_on)" = eth0 ]
  host names; guard "eth0, eth1"; check "two names, separated by a comma" [ "$rc" = 0 -a "$(closed_on)" = "eth0 eth1" ]
  host leaves; guard eth1; refuses "named, but the public uplink is left out" "leaves out eth0"
  host absent; guard "eth0 eth7"; refuses "a name that does not exist" "has no such interface"
  host alt; echo eth0 > "$g/net/altname.enp1s0"; guard "eth0 enp1s0"; refuses "an alternative name (nft would not match it)" "its name is eth0"
  host vlan; guard "eth0 vlan4000"; check "a VLAN interface can be named" [ "$rc" = 0 -a "$(closed_on)" = "eth0 vlan4000" ]
  for bad in tailscale0 lo cni0 flannel.1 'eth0;id' "eth0'" '*' 'a234567890123456' -eth0; do
    check "PUBLIC_INTERFACES=$bad: refused before anything runs" bash -c 'source "$1"; ! provision::nodeport_guard_script "$2" >/dev/null 2>&1' _ "$REPO/tools/provision-common.sh" "$bad"
  done
}

reads() { # <detected|names>: every read that can fail
  echo "-- a read that fails is not an answer"
  # Both ways in: detected and named interfaces. The stand-ins print their answer first and then fail.
  for names in "$@"; do
    names="${names#detected}"; how="${names:+named, }"; tag="${names:+-named}"
    host "nov6$tag"; touch "$g/net/route6.fails"; guard "$names"; refuses "${how}the IPv6 routes cannot be read" "routes of IPv6 cannot be read"
    rm "${g:?}/net/if_inet6"; guard "$names"; check "${how}a kernel without IPv6: the IPv4 routes are enough" [ "$rc" = 0 -a -n "$(closed_on)" ]
    host "noproc$tag"; touch "$g/net/route6.fails"; rm "${g:?}/net/if_inet6" "${g:?}/net/dev"; guard "$names"; refuses "${how}no /proc: says nothing about IPv6" "routes of IPv6 cannot be read"
    host "nov4$tag"; touch "$g/net/route4.fails"; guard "$names"; refuses "${how}the IPv4 routes cannot be read" "routes of IPv4 cannot be read"
    host "addr$tag"; routes "default via 192.0.2.1 dev eth0" "default via fe80::1 dev eth1"; touch "$g/net/addr.eth1.fails"; guard "$names"
    refuses "${how}the addresses of the second uplink cannot be read" "addresses of eth1 cannot be read"
    # awk: 1 the routes, 2 the addresses of eth0, 3 those of eth1.
    for c in awk:1 awk:2 awk:3 sort:1; do
      host "${c/:/-}$tag"; routes "default via 192.0.2.1 dev eth0" "default via fe80::1 dev eth1"; breaks "${c%:*}" "${c#*:}"; guard "$names"
      refuses "${how}$c fails" "cannot be sorted out"
    done
  done
}
refusals() { # what fails alike in both ways
  moved w-none; breaks cat 6; guard; check "writes: there is no sixth file (the list is complete)" [ "$rc" = 0 ]
  host link; touch "$g/net/link.eth0.fails"; guard eth0; refuses "ip link prints the name and fails" "has no such interface"
  host rejects; breaks nft-check; guard; refuses "nft rejects the rules" "nft rejects the rules"
  host user; export FAKE_UID=1000; guard; unset FAKE_UID; refuses "not root" "must run as root"
  host id; export FAKE_ID_RC=1; guard; unset FAKE_ID_RC; refuses "id prints 0 and fails" "must run as root"
  host id-nonft; rm "${g:?}/bin/nft"; export FAKE_ID_RC=1; guard; unset FAKE_ID_RC
  check "id prints 0 and fails, no nft: refused before a package is installed" [ "$(says "must run as root" && lacks "$(cat "$g/calls")" apt-get && echo yes)" = yes ]
  host id-check; guard; export FAKE_ID_RC=1; verify; unset FAKE_ID_RC; check "the check, id prints 0 and fails: fails" says "must run as root"
  # The rules are lost after the unit's own check: only the installer's last look can tell.
  host lost; breaks rules-lost; guard; check "the rules are gone at the very end: exit code says so" says "the check does not pass"
}

generated() { # the generators: all of the script or nothing
  echo "-- a script that is not complete is not printed"
  local n run='source "$1"
    count="$3"; echo 0 > "$count"; at="$2"
    cat() { local n; n=$(($(command cat "$count") + 1)); echo "$n" > "$count"; command cat "$@"; [[ "$n" != "$at" ]]; }
    printf() { builtin printf "$@"; [[ "$at" != printf || "$1" != public_interfaces* ]]; }
    if [[ "$4" == check ]]; then provision::nodeport_guard_check eth0; else provision::nodeport_guard_script eth0; fi'
  for n in 1 2 3 4 printf; do
    rc=0; out="$(bash -c "$run" _ "$REPO/tools/provision-common.sh" "$n" "$WORK/count-$PART" script 2>/dev/null)" || rc=$?
    check "the script, a write fails ($n): exit code says so, nothing printed" [ "$rc" != 0 -a -z "$out" ]
  done
  rc=0; out="$(bash -c "$run" _ "$REPO/tools/provision-common.sh" 5 "$WORK/count-$PART" script 2>/dev/null)" || rc=$?
  check "the script: there is no fifth write (the list is complete)" [ "$rc" = 0 -a -n "$out" ]
  for n in 1 2 printf; do
    rc=0; bash -c "$run" _ "$REPO/tools/provision-common.sh" "$n" "$WORK/count-$PART" check >/dev/null 2>&1 || rc=$?
    check "the check, a write fails ($n): exit code says so" [ "$rc" != 0 ]
  done
  # The command of the skill, as it stands there.
  local command; command="$(sed -n '/provision::nodeport_guard_script.)/s/<host>/h/p' "$REPO/.claude/skills/provision/SKILL.md")"
  mkdir -p "$WORK/no-cat"; printf '#!/bin/sh\nexit 1\n' > "$WORK/no-cat/cat"; chmod +x "$WORK/no-cat/cat"
  for n in works fails; do
    rm -f "$WORK/sent"
    (cd "$REPO" && SENT="$WORK/sent" bash -c 'ssh() { command -p cat > "$SENT"; }; [[ "$1" == works ]] || PATH="$2:$PATH"; eval "$3"' _ "$n" "$WORK/no-cat" "$command") >/dev/null 2>&1 || true
    if [[ $n == works ]]; then check "the skill's command sends the whole script" cmp -s "$WORK/sent" "$WORK/guard.sh"
    else check "the skill's command sends nothing when the script is not complete" [ -n "$command" -a ! -e "$WORK/sent" ]; fi
  done
}

tables() { # the installed check
  echo "-- the check: the loaded rules are right for the interfaces of now"
  host now; guard; verify; check "nothing changed: passes" [ "$rc" = 0 ]
  routes "default via 198.51.100.1 dev eth1"; verify; check "the uplink is eth1 now: fails" says "closes the range on: eth0; wanted: eth1"
  routes "default via 192.0.2.1 dev eth0" "default via fe80::1 dev eth1"; verify; check "IPv6 appeared on eth1: fails" says "closes the range on: eth0; wanted: eth0 eth1"
  in_host systemctl reload infra-nodeport-guard >/dev/null 2>&1 && rc=0 || rc=$?; check "IPv6 appeared on eth1: a reload of the unit fails too" [ "$rc" != 0 ]
  host less; routes "default via 192.0.2.1 dev eth0" "default via fe80::1 dev eth1"; guard; routes "default via 192.0.2.1 dev eth0"; verify
  check "one of two uplinks is gone: passes with a warning, k3s is not held back for a port too many closed" [ "$rc" = 0 -a "$(contains "$out" "WARNING: the range is closed on eth1 too" && echo yes)" = yes ]
  host edited; guard; cp "$g/kernel/table" "$g/good"
  edit() { sed "$2" "$g/good" > "$g/kernel/table"; verify; check "loaded table, $1: fails" [ "$rc" != 0 ]; }
  rm "${g:?}/kernel/table"; verify; check "no table: fails" says "not loaded"
  printf 'table inet infra_nodeports {\n}\n' > "$g/kernel/table"; verify; check "an empty table: fails" [ "$rc" != 0 ]
  edit "a chain without the rule" '/iifname/d'
  edit "dormant" $'1a\\\n\tflags dormant\n'
  edit "another hook" 's/hook prerouting/hook input/'
  edit "after the redirect" 's/priority mangle/priority filter/'
  edit "an accept before the rule" $'3a\\\n\t\taccept\n'
  edit "a part of the range" 's/30000-32767/30000-30100/'
  edit "a match more" 's/ct state new/ip saddr 192.0.2.0\/24 ct state new/'
  edit "all but the interface" 's/iifname "eth0"/iifname != "eth0"/'
  edit "a name that only begins like it" 's/"eth0"/"eth0.7"/'
  edit "TCP alone" 's/{ tcp, udp, sctp }/{ tcp }/'
  edit "no SCTP" 's/, sctp//'
  edit "counted and not dropped" 's/ drop$//'
  edit "accepted" 's/ drop$/ accept/'
  edit "cut off at the end" '$d'
  cp "$g/good" "$g/kernel/table"; breaks nft-list; verify; check "nft prints the table and fails: fails" says "not loaded"
  breaks; verify; check "the table as it was: passes" [ "$rc" = 0 ]
  host pair; routes "default via 192.0.2.1 dev eth0" "default via fe80::1 dev eth1"; guard; cp "$g/kernel/table" "$g/good"
  verify; check "two interfaces: passes" [ "$rc" = 0 ]
  odd() { edit "$1" "$2"; check "loaded table, $1: says why" says "the loaded rule is not the guard's"; }
  odd 'one name "eth0,eth1"' 's/{ "eth0", "eth1" }/"eth0,eth1"/'
  odd 'one name "eth0,eth1" in braces' 's/"eth0", "eth1"/"eth0,eth1"/'
  odd 'one name "eth0, eth1"' 's/{ "eth0", "eth1" }/"eth0, eth1"/'
  odd 'one name "eth0 eth1"' 's/{ "eth0", "eth1" }/"eth0 eth1"/'
  odd "names without a space between them" 's/"eth0", "eth1"/"eth0","eth1"/'
  odd "two names without braces" 's/{ "eth0", "eth1" }/"eth0", "eth1"/'
  odd "a brace that does not close" 's/"eth1" }/"eth1"/'
  odd "a name with a wildcard beside the two" 's/"eth1" }/"eth1", "eth*" }/'
  odd "protocols without a comma" 's/{ tcp, udp, sctp }/{ tcp udp sctp }/'
  odd "protocols without a space" 's/{ tcp, udp, sctp }/{ tcp,udp,sctp }/'
  odd "protocols in one name" 's/{ tcp, udp, sctp }/{ "tcp, udp, sctp" }/'
  odd "a protocol more" 's/{ tcp, udp, sctp }/{ icmp, tcp, udp, sctp }/'
}

keeps() { # the unit: loaded rules that pass are never replaced
  echo "-- an outdated rules file on disk"
  unit() { : > "$g/calls"; rc=0; out="$(in_host systemctl "$1" infra-nodeport-guard 2>&1)" || rc=$?; }
  host old; guard; with_k3s; boot; pid="$(cat "$g/systemd/k3s.pid")"; cp "$g/$RULES" "$g/good.nft"
  sed 's/{ "eth0" }/{ "vlan4000" }/' "$g/good.nft" > "$g/$RULES"
  for verb in reload restart reload-or-restart; do
    unit "$verb"
    check "$verb with good rules loaded: succeeds, they stay, the file is not loaded" [ "$rc" = 0 -a "$(closed_on)" = eth0 -a "$(grep -c '^nft -f' "$g/calls")" = 0 ]
    check "$verb with good rules loaded: the same k3s process" [ "$(cat "$g/systemd/k3s.pid")" = "$pid" ]
  done
  routes "" ""; unit reload
  check "no default route for a moment: a reload fails and says why, the loaded rules stay" [ "$(says "ERROR: no default route" && closed_on)" = eth0 ]
  routes "default via 192.0.2.1 dev eth0"; breaks nft-list; unit reload; breaks
  check "the loaded rules cannot be read: a reload fails, they stay" [ "$(says "cannot be read" && closed_on)" = eth0 ]
  # One bad moment only: the reads after it work, and still nobody has judged the loaded rules.
  breaks nft-list 1; unit reload; breaks
  check "only the first look at the loaded rules fails: a reload fails, they stay, the file is not loaded" \
    [ "$(says "cannot be read" && closed_on)" = eth0 -a "$(grep -c '^nft -f' "$g/calls")" = 0 ]
  for read in addr.eth0 route4; do
    rm -f "$g/net/$read.count"; echo 1 > "$g/net/$read.fails"; unit reload; rm "${g:?}/net/$read.fails"
    check "only the first look at the interfaces ($read) fails: a reload fails, they stay, the file is not loaded" \
      [ "$(says "cannot be read" && closed_on)" = eth0 -a "$(grep -c '^nft -f' "$g/calls")" = 0 ]
  done
  rm "${g:?}/kernel/table"; unit reload
  check "no rules loaded: the unit loads the outdated file and fails" [ "$(says "closes the range on: vlan4000; wanted: eth0" && closed_on)" = vlan4000 ]
  cp "$g/good.nft" "$g/$RULES"; unit reload
  check "loaded rules that do not pass, a good file: replaced, and says so without an ERROR" \
    [ "$rc" = 0 -a "$(closed_on)" = eth0 -a "$(contains "$out" "The loaded rules do not pass (" && lacks "$out" ERROR && echo yes)" = yes ]
  rm -f "${g:?}/kernel/table" "${g:?}/systemd/active.infra-nodeport-guard"; unit start
  check "a normal boot: says that it loads the rules, no ERROR" [ "$rc" = 0 -a "$(closed_on)" = eth0 -a "$(contains "$out" "No rules are loaded yet" && lacks "$out" ERROR && echo yes)" = yes ]
  rm -f "${g:?}/kernel/table" "${g:?}/$RULES"; unit reload; check "no rules and no file: fails, says why" says "does not load"
}

waits() { # <k3s|k3s-agent>
  echo "-- k3s waits for the guard"
  for u in "$@"; do
    host "k-$u"; guard; with_k3s; boot
    check "$u: starts after a reboot, the guard holds" runs "$u"
    check "$u: the rules come first" [ "$(grep -n '^nft -f' "$g/calls" | head -1 | cut -d: -f1)" -lt "$(grep -n "^$u runs" "$g/calls" | cut -d: -f1)" ]
    pid="$(cat "$g/systemd/$u.pid")"
    in_host systemctl reload infra-nodeport-guard 2>/dev/null; in_host systemctl restart infra-nodeport-guard 2>/dev/null; guard
    check "$u: a reload, a restart and a second installation of the guard leave the running process alone" [ "$rc" = 0 -a "$(cat "$g/systemd/$u.pid")" = "$pid" ]
    in_host systemctl stop infra-nodeport-guard; check "$u: a stop of the guard too, and the range stays closed" [ "$(cat "$g/systemd/$u.pid")" = "$pid" -a "$(closed_on)" = eth0 ]
    routes "default via 198.51.100.1 dev eth1"; boot
    check "$u, the uplink moved before the boot: does not run" bash -c '! grep -q "$1 runs" "$2"' _ "$u" "$g/calls"
    check "$u, the uplink moved before the boot: the guard's unit has failed" [ -e "$g/systemd/failed.infra-nodeport-guard" ]
    guard; in_host systemctl start "$u"; check "$u: runs once the guard is installed again" runs "$u"
    in_host systemctl stop "$u"; rm "${g:?}/kernel/table"; in_host systemctl start "$u" >/dev/null 2>&1 || true
    check "$u, the rules lost while the guard's unit is active: does not start" [ ! -e "$g/systemd/active.$u" ]
    in_host systemctl start infra-nodeport-guard; check "$u: 'systemctl start' of the active guard repairs nothing" [ ! -e "$g/kernel/table" ]
    in_host systemctl reload-or-restart infra-nodeport-guard 2>/dev/null || true; in_host systemctl start "$u" 2>/dev/null || true
    check "$u: 'systemctl reload-or-restart' does, and it runs" runs "$u"
  done
}

parts rules replaced "writes mkdir:1 mktemp:1 mktemp:2 mktemp:3 mktemp:4 mktemp:5" "writes cat:1 cat:2 cat:3 cat:4 cat:5" \
  "writes chmod:1 chmod:2 chmod:3 chmod:4 chmod:5" "writes mv:1 mv:2 mv:3 mv:4 mv:5" units packages interfaces \
  "reads detected" "reads eth0,eth1" refusals generated tables keeps "waits k3s" "waits k3s-agent"

# --- 5b. completion marker ----------------------------------------------------------------------
echo "== 5b. the postinstall never completes, and never starts k3s, without the guard"
# The postinstall's own text: everything before step 1, the step that holds the guard, and the last step.
completion() { # <rendered file> [command to run between the guard and the last step]
  awk -v between="${2:-:}" '
    function out() { if (n == 0 || chunk ~ /infra-nodeport-guard\.nft/) printf "%s", chunk; if (last) printf "%s\n%s", between, chunk }
    /^# Step [0-9]+[a-z]?: / { out(); chunk = ""; n++; last = ($3 == "17:") }
    { chunk = chunk $0 "\n" } END { out() }' "$1" | rooted > "$g/postinstall.sh"
}
finished() { [[ -e "$g/etc/infra-postinstall.done" ]]; }
line_of() { grep -nE "$2" "$1" | head -1 | cut -d: -f1; }
stopped() { [[ "$rc" != 0 ]] && ! finished && ! grep -qx reboot "$g/calls"; }
completes() { # <rendered file>
  for r in "$@"; do
    host "p-$r"; echo 'VERSION_CODENAME=noble' > "$g/etc/os-release"; routes "" ""
    completion "$WORK/$r.sh"; on_host "$g/postinstall.sh"
    check "$r, no default route: exit code says so, no completion marker, no reboot" stopped
    routes "default via 192.0.2.1 dev eth0"; on_host "$g/postinstall.sh"
    check "$r, next run: retries the guard, then completes and reboots" \
      [ "$rc" = 0 -a "$(closed_on)" = eth0 -a "$(finished && grep -qx reboot "$g/calls" && echo yes)" = yes ]
    boot; check "$r, after the reboot: protected" [ "$(closed_on)" = eth0 ]
    on_host "$g/postinstall.sh"; check "$r, completed: a further run does nothing" [ "$rc" = 0 -a "$(contains "$out" "already applied" && echo yes)" = yes ]
    # Finished once is not guarded now.
    routes "default via 198.51.100.1 dev eth1"; on_host "$g/postinstall.sh"; check "$r, completed, then the uplink moved: a further run fails" says "closes the range on: eth0; wanted: eth1"
    routes "default via 192.0.2.1 dev eth0" "default via fe80::1 dev eth1"; on_host "$g/postinstall.sh"; check "$r, completed, then IPv6 on eth1: a further run fails" says "wanted: eth0 eth1"
    routes "default via 192.0.2.1 dev eth0"; in_host systemctl disable infra-nodeport-guard; on_host "$g/postinstall.sh"
    check "$r, completed, then the unit disabled: a further run fails" says "does not hold"
    rm -f "${g:?}/${CHECK:?}"; on_host "$g/postinstall.sh"; check "$r, completed, then the check removed: a further run fails" [ "$rc" != 0 ]
    host "o-$r"; echo 'VERSION_CODENAME=noble' > "$g/etc/os-release"; mkdir -p "$g/etc/infra-postinstall.d"; touch "$g/etc/infra-postinstall.done"
    completion "$WORK/$r.sh"; on_host "$g/postinstall.sh"
    check "$r, completed before there was a guard: a warning, and nothing changes" \
      [ "$rc" = 0 -a "$(contains "$out" "WARNING: this server is from before the NodePort guard" && [[ ! -s "$g/calls" && ! -e "$g/$UNIT" ]] && echo yes)" = yes ]
    # An installation that an older version began: step 2 is done, and nftables was not in its list.
    host "i-$r"; echo 'VERSION_CODENAME=noble' > "$g/etc/os-release"; mkdir -p "$g/etc/infra-postinstall.d"; touch "$g/etc/infra-postinstall.d/02-apt-update-packages"
    rm "${g:?}/bin/nft"; completion "$WORK/$r.sh"; on_host "$g/postinstall.sh"
    check "$r, begun by an older version without nftables: installs it and completes" [ "$rc" = 0 -a "$(closed_on)" = eth0 -a "$(finished && echo yes)" = yes ]
    n=0
    for lost in "nft delete table inet infra_nodeports" \
      "nft delete table inet infra_nodeports; printf 'table inet infra_nodeports {\\\\n}\\\\n' > \"\$G/kernel/table\"" \
      "echo 'default via 198.51.100.1 dev eth1' > \"\$G/net/route4\"" \
      "echo 'default via fe80::1 dev eth1' > \"\$G/net/route6\"" "systemctl disable infra-nodeport-guard.service"; do
      n=$((n + 1)); host "l$n-$r"; echo 'VERSION_CODENAME=noble' > "$g/etc/os-release"; completion "$WORK/$r.sh" "$lost"; on_host "$g/postinstall.sh"
      check "$r, guard gone before the last step (${lost:0:44}): no completion marker, no reboot" stopped
    done
    # A stop has to leave the server as reachable as it was, and without a NodePort: before Tailscale, UFW, k3s, sshd.
    at="$(line_of "$WORK/$r.sh" '^rules=/etc/infra-nodeport-guard.nft')"
    for later in 'Step 4: ' 'Step 5: ' 'Step 11: ' 'Step 14: ' 'Step 15: ' 'Step 16: '; do
      check "$r: the guard comes before ${later%: }" [ "$at" -lt "$(line_of "$WORK/$r.sh" "^# $later")" ]
    done
  done
}
# Step 14b starts k3s during the setup, on a server that is not a worker.
starts() { # <rendered file>: step 14b
  for r in "$@"; do
    for state in holds moved; do
      host "14b-$r-$state"; guard; with_k3s; : > "$g/calls"; mkdir -p "$g/etc/rancher/k3s/config.yaml.d" "$g/run"
      audit="$g/etc/rancher/k3s/config.yaml.d/20-infra-audit.yaml"; echo x > "$audit"
      [[ $state == holds ]] || routes "default via 198.51.100.1 dev eth1"
      { echo 'set -euo pipefail; skip_if_done() { return 1; }; mark_step() { echo "marked $1"; }; timeout() { shift; "$@"; }; journalctl() { :; }
          kubectl() { [[ -e "$G/systemd/active.k3s" ]]; }'
        awk '/^# Step 14b: / { on = 1 } /^# Step / && !/^# Step 14b: / { on = 0 } on' "$WORK/$r.sh" | sed "s#/run/systemd/system#$g/run#g" | rooted; } > "$g/14b.sh"
      on_host "$g/14b.sh"
      if [[ $state == holds ]]; then check "$r, step 14b, the guard holds: k3s is started" grep -qx "k3s runs" "$g/calls"
      else
        check "$r, step 14b, the guard does not hold: stops, k3s is not started" [ "$rc" != 0 -a "$(grep -qE 'k3s runs|start k3s' "$g/calls" || echo yes)" = yes ]
        check "$r, step 14b, the guard does not hold: the audit log is not blamed" [ -e "$audit" ]
      fi
    done
  done
}
parts "completes bm-default" "completes cloud-default" "completes tenant" "starts bm-all" "starts cloud-audit"

# --- 5c. the operator's side --------------------------------------------------------------------
echo "== 5c. a provisioner never reports a server as finished without its marker and its guard"
flow() { # <bm|bm-end|cloud|tenant>: the script's own text, from the run of the postinstall to what follows it
  case "$1" in
    bm) echo 'if true; then if [[ $MARKED == 1 ]]; then SSH_HOST_AFTER_REBOOT=100.100.0.9; else'
      awk '/^    # Upload and execute postinstall script/ { on = 1 } /^# Post-provisioning: Configure Tailscale/ { exit } on' "$BM" ;;
    cloud) echo 'SSH_HOST=$EXTERNAL_IP; if true; then if [[ $MARKED == 0 ]]; then'
      awk '/^    # Upload and execute$/ { on = 1 } /^  # The device with the address on which/ { exit } on' "$CLOUD"; echo 'fi' ;;
    # The last block of the script, which needs admin, to the script's end.
    bm-end) echo 'SSH_HOST_AFTER_REBOOT=100.100.0.9 TAILSCALE_IP_AFTER_REBOOT=100.100.0.9 DEFAULT_RUN_ALL=true RUN_FOLLOWUP=true TAILSCALE_TAG=""'
      awk '/^if \$DEFAULT_RUN_ALL; then$/ { text = "" } { text = text $0 "\n" } END { printf "%s", text }' "$BM" ;;
    tenant) awk '/^function tenant::provision\(\)\{/ { on = 1 } on { print } on && /^}/ { exit }' "$CLOUD"; echo 'tenant::provision || exit 1' ;;
  esac
}
# The far end of ssh: a fake host in $g. Every question about its state really runs there, with dash, Ubuntu's sh,
# where this computer has it. $g/pending: the postinstall writes its marker. $g/unreachable: no answer after that.
FAR_SH=/bin/dash; [[ -x $FAR_SH ]] || FAR_SH=/bin/sh
ln -s "$FAR_SH" "$GUARD_BIN/sh"
far() { # <complete|incomplete|empty|moved|ipv6|gone|disabled|nocheck|undone|older|unreachable|booting>: makes the host
  host "far-$1"; rm -rf "${g:?}"; host "far-$1"; mkdir -p "$g/etc/infra-postinstall.d"
  if [[ "$1" != older && "$1" != undone ]]; then guard; touch "$g/etc/infra-postinstall.d/02c-nodeport-guard"; fi
  [[ "$1" == incomplete ]] || : > "$g/pending"
  case "$1" in
    empty) printf 'table inet infra_nodeports {\n}\n' > "$g/kernel/table" ;;
    moved) routes "default via 198.51.100.1 dev eth1" ;;
    ipv6) routes "default via 192.0.2.1 dev eth0" "default via fe80::1 dev eth1" ;;
    gone) rm "${g:?}/kernel/table" ;;
    disabled) in_host systemctl disable infra-nodeport-guard ;;
    nocheck) rm "${g:?}/${CHECK:?}" ;;
    # Added by hand to an older server; then only the rules were taken away.
    undone) guard; rm "${g:?}/kernel/table" ;;
    unreachable) : > "$g/unreachable" ;;
    # Just booted: SSH answers, the guard's unit has not run yet.
    booting) mv "$g/kernel/table" "$g/late"; echo 5 > "$g/booting" ;;
  esac
}
cat > "$WORK/far-ssh.sh" <<'FAR'
ssh() {
  local command="${*: -1}" user=root; case "$*" in *admin@*) user=admin ;; esac
  case "$command" in
    *cat*postinstall.sh*) cat > /dev/null; return "${UPLOAD:-0}" ;;
    *infra-postinstall.done*)
      [[ ! -e "$G/unreachable" || ! -e "$G/etc/infra-postinstall.done" ]] || return 255
      # Root login is off on a finished server. ANSWERS=root: there it is the only one that works.
      [[ "$user" == "${ANSWERS:-admin}" ]] || return 255
      if [[ -e "$G/booting" ]]; then
        echo $(($(cat "$G/booting") - 1)) > "$G/booting"; [[ "$(cat "$G/booting")" != 0 ]] || mv "$G/late" "$G/kernel/table"
      fi
      PATH="$G/bin:$GUARD_BIN:$PATH" sh -c "$(printf '%s' "$command" | sed -e "s#/etc/#$G/etc/#g" -e "s#/usr/local/sbin/#$G/usr/local/sbin/#g")" ;;
    *bash*postinstall.sh*) echo "postinstall runs" >> "$G/calls"; [[ ! -e "$G/pending" ]] || : > "$G/etc/infra-postinstall.done"; return "$RUN" ;;
    *k3s.yaml*) [[ "$user" == admin ]] || return 255; echo "server: https://127.0.0.1:6443" ;;
    true) return 255 ;;
  esac
}
FAR
functions() { # <file> <regular expression>: the text of the script's functions with such names
  awk -v name="^function ($2)[(][)][{]" '$0 ~ name { on = 1 } on { print } on && /}$/ && (/^}/ || /^function/) { on = 0 }' "$1"
}
functions "$BM" "fetch_kubeconfig|kubeconfig_not_fetched" > "$WORK/kubeconfig-bm.sh"
functions "$CLOUD" "fetch_kubeconfig|kubeconfig_not_fetched" > "$WORK/kubeconfig-cloud.sh"
provisioner() { # <flow> <exit code of the ssh that runs the postinstall> <state> [1: the marker was there before]
  flow "$1" > "$WORK/flow-$PART.sh"; far "$3"; [[ "${4:-0}" == 0 ]] || touch "$g/etc/infra-postinstall.done"; rc=0
  # shellcheck disable=SC2034  # read by the text that is sourced
  out="$(RUN="$2" G="$g" GUARD_BIN="$GUARD_BIN" MARKED="${4:-0}" bash -euo pipefail -c '
    source "$1"; source "$3"
    sleep() { :; }; ssh-keygen() { :; }
    info() { :; }; ok() { echo "OK $*"; }; warn() { :; }; dbg() { :; }; err() { echo "ERR $*"; }
    detect_tailscale_ip() { return 1; }; wait_for_ssh() { return 0; }; show_system_info() { :; }
    wait_for_ssh_user() { return "${ADMIN:-0}"; }; tailscale::read_api_token() { return 1; }; kubectl() { :; }
    tailscale::get_device_ip() { echo 100.100.0.9; }; env_set() { :; }; gen_postinstall() { echo "echo postinstall"; return "${GEN:-0}"; }
    tenant::lookup_server() { :; }; tenant::verify() { :; }; tenant::ssh() { shift; ssh admin@tenant "$@"; }
    HOSTNAME=fake.example.com EXTERNAL_IP=192.0.2.10 SSH_IP=192.0.2.10 PROVISION_HOST=192.0.2.10 PROVISION_USER=root POSTINSTALL_CONTENT=x
    ACTIVE_SSH_PORT=22 SSH_PORT_FINAL=22 SSH_PORT=22 SSH_OPTS=(-o BatchMode=yes) TAILSCALE_IP="" SKIP_TAILSCALE=true WORKER_MODE="${WORKER:-false}"
    PROVISION_NEEDS_AUTHKEY=true PROVISION_TAILSCALE_NAME_FREE=true PROVISION_TAILSCALE_LOGIN=""
    MASTER_HOSTNAME=master.example.com MASTER_VLAN_IP=192.168.100.1 ENV_NAME=fake ENV_DIR="$G/envs/fake" REPO_ROOT="$G/repo" HOME="$G/home"
    DRY_RUN=false NODE_NAME=acme-1 NODE_ROLE=tenant-worker TAILSCALE_TAG=tag:tenant-acme SCOPE_UFW_RANGE=""
    source "$4"; source "$2"; echo REPORTED-AS-FINISHED' _ "$REPO/tools/provision-common.sh" "$WORK/flow-$PART.sh" "$WORK/far-ssh.sh" \
    "$WORK/kubeconfig-$([[ "$1" == bm* ]] && echo bm || echo cloud).sh" 2>&1)" || rc=$?
}
goes_on() { [[ "$rc" == 0 && "$out" == *REPORTED-AS-FINISHED* && "$out" == *"$1"* ]]; }
stops() { [[ "$rc" != 0 && "$out" != *REPORTED-AS-FINISHED* && "$out" != *"OK Postinstall complete"* && "$out" == *"$1"* ]]; }
state_of() { # <state>: what provision::postinstall_state says about that host
  far "$1"; [[ "$1" == incomplete ]] || touch "$g/etc/infra-postinstall.done"
  G="$g" GUARD_BIN="$GUARD_BIN" bash -euo pipefail -c 'source "$1"; source "$2"; provision::postinstall_state 192.0.2.10 ssh -p 22 admin@192.0.2.10' _ "$REPO/tools/provision-common.sh" "$WORK/far-ssh.sh" 2>/dev/null
}
states() { # every state of a host, asked over SSH
  for pair in complete:complete incomplete:incomplete older:older unreachable:unknown undone:unguarded \
    gone:unguarded empty:unguarded moved:unguarded ipv6:unguarded disabled:unguarded nocheck:unguarded; do
    said="$(state_of "${pair%:*}" || true)"; check "asked over SSH, a host that is '${pair%:*}': ${pair#*:} ($said)" [ "$said" = "${pair#*:}" ]
  done
}
reports() { # <bm|cloud|tenant>
  for f in "$@"; do
    provisioner "$f" 255 complete; check "$f: complete, the connection cut by the reboot: goes on" goes_on ""
    provisioner "$f" 255 booting; check "$f: SSH answers before the guard is up: asks again, then goes on" goes_on "asking again"
    for c in "1 incomplete the postinstall stopped:did not complete" "255 incomplete no marker after the reboot:did not complete" \
      "255 gone the guard did not come back:guard does not hold" "255 moved the guard came back for another interface:guard does not hold" \
      "255 unreachable no answer:"; do
      read -r run state what <<<"${c%:*}"; provisioner "$f" "$run" "$state"; check "$f: $what: stops with an error that says so, no word of success" stops "${c##*:}"
    done
    provisioner "$f" 0 moved 1; check "$f, the marker was there before, the guard does not hold: stops with an error" stops "guard does not hold"
    provisioner "$f" 0 unreachable 1; check "$f, the marker was there before, no answer: stops with an error" stops "complete"
    provisioner "$f" 0 older 1; check "$f, a server from before the guard: goes on with a warning" goes_on "before the NodePort guard"
  done
}
rest() { # what only one of them does
  provisioner tenant 255 complete; check "tenant: the success message comes with the check" goes_on "OK Postinstall complete"
  export ADMIN=1; provisioner cloud 0 unreachable 1; check "cloud, a finished server without an admin login: stops with an error" stops "NOT counted as provisioned"
  # Without admin nothing was joined or fetched, whatever root says about the postinstall.
  export ANSWERS WORKER
  for ANSWERS in admin root; do
    for state in complete older incomplete gone unreachable; do
      for WORKER in false true; do
        what="NOT fetched"; [[ $WORKER == false ]] || what="fake.example.com has NOT joined the cluster of master.example.com"
        provisioner cloud 0 "$state" "$([[ $state == incomplete ]] || echo 1)"
        check "cloud, worker $WORKER, no admin login, $ANSWERS answers '$state': stops, says what was not done" stops "$what"
        check "cloud, worker $WORKER, no admin login, $ANSWERS answers '$state': says what to do next" stops "ssh -p 22 admin@192.0.2.10"
        check "cloud, worker $WORKER, no admin login, $ANSWERS answers '$state': the last lines are about the firewall" [ "$(contains "$out" "[warn] NOT CHECKED: " && notice_ends && echo yes)" = yes ]
      done
    done
  done
  for WORKER in false true; do
    what="NOT fetched"; [[ $WORKER == false ]] || what="fake.example.com has NOT joined the cluster of master.example.com"
    provisioner bm-end 0 complete 1; check "bare metal, worker $WORKER, no admin login: stops, says what was not done" stops "$what"
    check "bare metal, worker $WORKER, no admin login: says what to do next, no word of success" [ "$(stops "ssh -p 22 admin@100.100.0.9" && lacks "$out" "OK " && echo yes)" = yes ]
  done
  unset ADMIN ANSWERS WORKER
  provisioner bm-end 0 complete 1; check "bare metal, admin can log in: goes on to its end" goes_on "OK Provisioning steps completed"
  # A failed upload leaves the script of an earlier attempt there.
  for f in bm cloud tenant; do
    UPLOAD=255 provisioner "$f" 255 complete
    check "$f, the upload of the postinstall fails: stops, and runs none" [ "$(stops "" && ! grep -q "postinstall runs" "$g/calls" && echo yes)" = yes ]
  done
  for f in bm cloud; do
    PROVISION_POSTINSTALL_STATE=complete UPLOAD=255 provisioner "$f" 255 complete
    check "$f, the upload fails, PROVISION_POSTINSTALL_STATE=complete in the environment: not believed" [ "$(stops "" && not_by_hand && echo yes)" = yes ]
  done
  UPLOAD=255 provisioner tenant 255 complete
  check "tenant, the upload of the postinstall fails: says so" stops "could not be uploaded"
  GEN=1 provisioner tenant 255 complete; check "tenant, the postinstall cannot be put together: stops, and runs none" [ "$(stops "" && ! grep -q "postinstall runs" "$g/calls" && echo yes)" = yes ]
  hint="$(bash -c 'source "$1"; ssh() { return 4; }; sleep() { :; }; provision::require_postinstall h ssh' _ "$REPO/tools/provision-common.sh" 2>&1 || true)"
  check "the advice names what works on an active unit (reload, then the provisioner again), and how to see a disabled one" \
    bash -c '[[ "$1" == *"is-enabled infra-nodeport-guard"*"reload-or-restart infra-nodeport-guard"*"run the provisioner again"* && "$1" != *"systemctl start"* ]]' _ "$hint"
  for code in 3 4 255; do # incomplete, unguarded, unknown
    said="$(CODE=$code bash -c 'source "$1"; ssh() { return "$CODE"; }; sleep() { :; }; provision::require_postinstall h ssh' _ "$REPO/tools/provision-common.sh" 2>&1 || true)"
    check "the advice after exit code $code on the host: run it again without --wipe and --confirm-server-name" \
      [ "$(contains "$said" "run the provisioner again, without --wipe and --confirm-server-name" && lacks "$said" "this command" && echo yes)" = yes ]
  done
  # The advice, as it stands there, on the hosts it is for.
  repair="$(sed -n 's/.*\(sudo systemctl enable .*reload-or-restart infra-nodeport-guard\).*/\1/p' <<<"$hint")"
  for state in disabled gone; do
    far "$state"; touch "$g/etc/infra-postinstall.done"; in_host bash -c "$repair" >/dev/null 2>&1 || true
    said="$(G="$g" GUARD_BIN="$GUARD_BIN" bash -euo pipefail -c 'source "$1"; source "$2"; provision::postinstall_state 192.0.2.10 ssh -p 22 admin@192.0.2.10' _ "$REPO/tools/provision-common.sh" "$WORK/far-ssh.sh" 2>/dev/null || true)"
    check "the advice repairs a host that is '$state' ($said)" [ -n "$repair" -a "$said" = complete ]
  done
}
kubeconfig() { # <bm|cloud> <which readings of k3s.yaml give it: a number and all after it, or never> [what is wrong here]
  host "kubeconfig-$1"; rm -rf "${g:?}"; mkdir -p "$g/envs/fake" "$g/home" "$g/repo/tools/sops"
  printf '#!/bin/sh\necho "saved $*" >> "%s/calls"\nexit %s\n' "$g" "$([[ "${3:-}" == no-copy ]] && echo 1 || echo 0)" > "$g/repo/tools/sops/kubeconfig.sh"
  chmod +x "$g/repo/tools/sops/kubeconfig.sh"
  case "${3:-}" in
    unwritable) mkdir "$g/envs/fake/kubeconfig.yaml" ;;
    old) echo old > "$g/envs/fake/kubeconfig.yaml" ;;
  esac
  rc=0
  # shellcheck disable=SC2034  # read by the text that is sourced
  out="$(G="$g" FROM="$2" WRONG="${3:-}" bash -euo pipefail -c '
    source "$2"
    ssh() {
      [[ "$*" == *" admin@192.0.2.10 sudo cat /etc/rancher/k3s/k3s.yaml" ]] || return 64
      echo reading >> "$G/readings"
      [[ "$FROM" != never && "$(grep -c . "$G/readings")" -ge "$FROM" ]] || { [[ "$WRONG" == empty ]]; return; }
      printf "%s\n" "apiVersion: v1" "- cluster:" "    server: https://127.0.0.1:6443" "  name: default" "current-context: default"
    }
    sleep() { echo "$1" >> "$G/sleeps"; }; kubectl() { :; }
    info() { :; }; ok() { echo "OK $*"; }; warn() { echo "WARN $*"; }; err() { echo "ERR $*"; }
    HOSTNAME=fake.example.com TAILSCALE_IP="" SSH_PORT=22 SSH_PORT_FINAL=22 SSH_OPTS=(-o BatchMode=yes)
    ENV_NAME=fake ENV_DIR="$G/envs/fake" REPO_ROOT="$G/repo" HOME="$G/home"
    source "$1"; fetch_kubeconfig 192.0.2.10 100.64.0.1; echo REPORTED-AS-FINISHED' _ "$WORK/kubeconfig-$1.sh" "$REPO/tools/provision-common.sh" 2>&1)" || rc=$?
}
fetched() { goes_on "OK Wrote kubeconfig" && grep -qx "    server: https://100.64.0.1:6443" "$g/envs/fake/kubeconfig.yaml" && grep -qx "current-context: fake" "$g/envs/fake/kubeconfig.yaml"; }
not_fetched() { [[ "$rc" == 1 && "$out" == *"ERR The kubeconfig was NOT fetched"*"$1"*"ERR Then run: $2"* && "$out" != *"OK "* && "$out" != *REPORTED* && ! -e "$g/calls" ]]; }
kubeconfigs() { # the real fetch_kubeconfig of both provisioners
  for f in bm cloud; do
    again="tools/provision-hetzner-baremetal.sh fake"; [[ $f == bm ]] || again="tools/provision-hetzner-cloud.sh fake --provision-only"
    kubeconfig $f 1; check "$f, the kubeconfig is there: written, for the Tailscale address, and saved encrypted" [ "$(fetched && grep -c . "$g/readings")" = 1 -a "$(cat "$g/calls")" = "saved save fake" ]
    kubeconfig $f 6; check "$f, k3s needs a moment: asks until it is there" [ "$(fetched && grep -c . "$g/readings")" = 6 ]
    kubeconfig $f 6 empty; check "$f, the kubeconfig is empty at first: asks until it is there" [ "$(fetched && grep -c . "$g/readings")" = 6 ]
    kubeconfig $f never; check "$f, the kubeconfig cannot be read: stops, says so and what to do next" not_fetched "cannot be read or is empty" "$again"
    check "$f, the kubeconfig cannot be read: asked for two minutes, no longer" [ "$(awk '{ s += $1 } END { print s }' "$g/sleeps")" = 115 ]
    kubeconfig $f never empty; check "$f, the kubeconfig stays empty: stops, says so and what to do next" not_fetched "cannot be read or is empty" "$again"
    kubeconfig $f never old; check "$f, an old kubeconfig stays when there is no new one, and it says so" [ "$(not_fetched "missing, old or incomplete" "$again" && cat "$g/envs/fake/kubeconfig.yaml")" = old ]
    kubeconfig $f 1 unwritable; check "$f, the kubeconfig cannot be written here: stops, says so and what to do next" not_fetched "cannot be written" "$again"
    kubeconfig $f 1 no-copy; check "$f, no encrypted copy: a warning, as before" [ "$(fetched && contains "$out" "WARN Could not save an encrypted copy" && echo yes)" = yes ]
  done
}
# The cloud script from its first wait for SSH to the end of its work, with its own Tailscale functions. $g/at/<address>
# is the server that answers there: id, marker (finished), kubeconfig. $g/at/<address>.shut: that many calls get no
# answer first. $g/devices: the tailnet's devices, "<id> <address>" per line; $g/keeps-devices: none can be deleted;
# $g/no-list: they cannot be listed. The postinstall is the script's own text of Tailscale and the k3s config (steps 11 to
# 13) and of UFW (step 15), so what a rerun does again is decided there. A server's own state: steps/ (markers), etc/, ts
# (its address, while it is logged in), ts-down (its daemon does not answer), ufw (the firewall is on: only Tailscale
# addresses answer, or all with ufw-open), rescue (the rescue system runs, until installimage and its reboot; with locks,
# the fresh system then lets nobody in), no-k3s (k3s.yaml cannot be read), unguarded (the check of the NodePort guard
# fails), locks-after (after the postinstall nobody can log in), cuts-off (the connection ends before the postinstall has
# done anything, and comes back later), restarts (after the postinstall the first question, as root and as admin, gets no
# answer).
# $g/comes-in: devices that are in the tailnet from the start of the postinstall on. $g/dies-at: "<n> <pattern>"; the run
# gets a signal at the n-th command over SSH that matches, once server 4711 is finished. $g/dies-waiting: it gets one when
# it starts to wait for the reboot. $g/ctrl-c: "<n> <pattern>"; Ctrl-C at the n-th command over SSH, message or "sleep
# <seconds>" that matches. $g/upload-fails: the upload of the postinstall ends with an error.
# A login adds the line $g/joins to the devices, seen only after $g/late
# questions; without that file it fails.
functions "$CLOUD" "tailscale::[a-z_]+|wait_for_ssh|wait_for_ssh_user|cleanup_known_hosts" > "$WORK/cloud-functions.sh"
functions "$BM" "tailscale::(get|delete|cleanup)_[a-z_]+|wait_for_ssh|wait_for_ssh_user|try_ssh_via_tailscale|test_root_ssh|cleanup_known_hosts|detect_tailscale_ip" > "$WORK/bm-functions.sh"
grep -E '^  .*TAILSCALE_TAG=\$\(provision::tailscale_tag "\$\{ENV_FILE\}"\)' "$CLOUD" > "$WORK/cloud-tag.sh"
{ echo "if true; then"; awk '/^  cleanup_known_hosts$/ { on = 1 } on' "$CLOUD"; } > "$WORK/cloud-rerun.sh"
tailscale_steps() { # <script>: the marker functions and steps 11, 12, 12b, 13 and 15 of its postinstall
  template "$1" | awk '/^mark_step\(\) \{/ { on = 1 } /^if \[\[ -f "\$MARKER_COMPLETE" \]\]/ { on = 0 }
    /^# Step 11:/ { on = 1 } /^# Step 14:/ { on = 0 } /^# Step 15:/ { on = 1 } /^# Step 16:/ { exit } on'
}
tailscale_steps "$CLOUD" > "$WORK/steps-cloud.sh"; tailscale_steps "$BM" > "$WORK/steps-bm.sh"
for f in cloud bm; do
  check "$f: the steps of Tailscale, the k3s config and UFW are cut out (sanity)" bash -c 'bash -n "$1" && [[ "$(sed -nE "s/^ *mark_step \"([0-9]+b?)-.*/\1/p" "$1" | tr "\n" " ")" == "11 12 12b 13 15 " ]]' _ "$WORK/steps-$f.sh"
done
cat > "$WORK/tailnet-ssh.sh" <<'FAR'
# Ctrl-C reaches every process of the run's group, as in a terminal. own_group gave the run a group of its own.
ctrl_c() { # <command or message>
  local at
  [[ -e "$G/ctrl-c" ]] && at="$(cat "$G/ctrl-c")" && grep -qE -- "${at#* }" <<<"$1" || return 0
  [[ "$at" == "1 "* ]] || { echo "$((${at%% *} - 1)) ${at#* }" > "$G/ctrl-c"; return 0; }
  rm "$G/ctrl-c"; echo SIGNAL >> "$G/calls"; kill -INT 0
}
info() {
  ctrl_c "$1"
  # $G/silent-at: at that message the Tailscale address in it stops answering.
  if [[ -e "$G/silent-at" ]] && grep -qE -- "$(cat "$G/silent-at")" <<<"$1"; then
    local ip; ip="$(grep -oE '100([.][0-9]+){3}' <<<"$1")"; rm "$G/silent-at" "$G/at/$ip"; echo "SILENT $ip" >> "$G/calls"
  fi
  [[ "$1" == "Waiting for system to reboot"* && -e "$G/dies-waiting" ]] || return 0
  rm "$G/dies-waiting"; echo SIGNAL >> "$G/calls"; kill -TERM $$
}
on_host() ( # <the server's folder> <command>: runs it with the server's Tailscale and UFW, and none of this computer
  AT="$1"; PATH=/usr/bin:/bin
  tailscale() {
    case "$*" in
      "status --peers=false") [[ -e "$AT/ts" && ! -e "$AT/ts-down" ]] ;;
      "status "*--json*) [[ ! -e "$AT/ts-down" ]] || return 1
        if [[ -e "$AT/ts" ]]; then echo '  "BackendState": "Running",'; else echo '  "BackendState": "NeedsLogin",'; fi ;;
      "ip -4") cat "$AT/ts" ;;
      "up --authkey key "*) [[ ! -e "$G/breaks-off" ]] || { rm "$G/breaks-off"; exit 1; }
        [[ -e "$G/joins" ]] || return 1
        cp "$G/joins" "$G/joining"; cut -d' ' -f2 "$G/joins" > "$AT/ts"; ln -sfn "$AT" "$G/at/$(cat "$AT/ts")" ;;
      *) echo "tailscale stand-in: unexpected: $*" >&2; return 64 ;;
    esac
  }
  [[ ! -e "$AT/no-tailscale" ]] || unset -f tailscale
  if [[ -e "$AT/k3s" ]]; then k3s() { echo "k3s $*" >> "$G/calls"; }; fi
  ufw() {
    case "$*" in
      status*) [[ ! -e "$AT/ufw-silent" ]] || return 1; if [[ -e "$AT/ufw" ]]; then echo "Status: active"; else echo "Status: inactive"; fi ;;
      "--force enable") : > "$AT/ufw" ;;
    esac
  }
  sudo() { while [[ "$1" == env || "$1" == *=* ]]; do shift; done; "$@"; }
  ip() { [[ -e "$AT/ts" ]]; }; systemctl() { :; }; sleep() { :; }
  eval "$2"
)
postinstall_on() { # <the server's folder>: the postinstall that was uploaded last
  on_host "$1" "set -euo pipefail; MARKER_DIR='$1/steps'; $(sed -e "s|/etc/|$1/etc/|g" -e "s|/var/lib/|$1/var/lib/|g" "$1/postinstall.sh")"
}
ssh() {
  local command="${*: -1}" user="" ip="" word at shut
  for word in "$@"; do case "$word" in root@*|admin@*) user="${word%%@*}" ip="${word#*@}"; break ;; esac; done
  [[ "$command" != *" -s" && "$command" != -s ]] || command=agent
  echo "$user@$ip $(head -1 <<<"$command")" >> "$G/calls"
  ctrl_c "$command"
  if [[ -e "$G/dies-at" && -e "$G/server/4711/marker" ]] && grep -qE -- "$(cut -d' ' -f2- "$G/dies-at")" <<<"$command"; then
    word="$(cat "$G/dies-at")"; echo "$((${word%% *} - 1)) ${word#* }" > "$G/dies-at"
    [[ "$word" != "1 "* ]] || { rm "$G/dies-at"; echo SIGNAL >> "$G/calls"; kill -TERM $$; return 255; }
  fi
  at="$G/at/$ip"; [[ -d "$at" ]] || { echo "ssh: connect to host $ip port 22: Operation timed out" >&2; return 255; }
  if [[ -e "$at.shut" ]]; then
    shut="$(cat "$at.shut")"; [[ "$shut" == 1 ]] && rm "$at.shut" || echo $((shut - 1)) > "$at.shut"
    return 255
  fi
  [[ ! -e "$at/ufw" || -e "$at/ufw-open" || "$ip" == 100.* ]] || { echo "ssh: connect to host $ip port 22: Operation timed out" >&2; return 255; }
  [[ ! -e "$at/locked" ]] || { echo "$user@$ip: Permission denied (publickey)." >&2; return 255; }
  # On bare metal admin comes with the postinstall, and a setup that broke off late has it already. On a cloud server
  # (CLOUD_INIT) cloud-init has made it before. root's login goes with the postinstall.
  if [[ -e "$at/marker" || -e "$at/no-root" ]]; then [[ $user == admin ]]; else [[ $user == root || -e "$at/half" || -n "${CLOUD_INIT:-}" ]]; fi \
    || { echo "$user@$ip: Permission denied (publickey)." >&2; return 255; }
  case "$command" in
    true|"sudo -n true"|*/etc/sudoers.d/*|"cloud-init status --wait"|ping*|timeout*|"ip link show"*|*"kubectl get nodes"*) ;;
    "ip -4 addr show"*) echo 10.0.0.2 ;;
    *"grep -qi rescue"*) if [[ -e "$at/rescue" ]]; then echo rescue; else echo installed; fi ;;
    *"/installimage-bootstrap.sh"|*./run-installimage.sh) [[ -e "$at/rescue" ]] ;;
    reboot) rm "$at/rescue"; [[ ! -e "$at/locks" ]] || mv "$at/locks" "$at/locked"; return 255 ;;
    *instance-id*) cat "$at/id" ;;
    *nodeport-guard-check*) [[ -e "$at/marker" ]] || return 3; [[ ! -e "$at/unguarded" ]] || return 4 ;;
    *infra-postinstall.done*) [[ -e "$at/marker" ]] ;;
    "command -v tailscale"*|*"ufw status") on_host "$at" "$command" ;;
    "id -u admin"*boot_id*) if [[ -e "$at/marker" || -e "$at/half" || -n "${CLOUD_INIT:-}" ]]; then user=admin; else user=root; fi; echo "$user boot-$(cat "$at/id")" ;;
    *"cat >"*"/postinstall.sh"*) cat > "$at/postinstall.sh"; [[ ! -e "$G/upload-fails" ]] || return 255 ;;
    *"/bin/bash /"*"/postinstall.sh"*)
      [[ ! -e "$G/comes-in" ]] || { cat "$G/comes-in" >> "$G/devices"; rm "$G/comes-in"; }
      [[ ! -e "$at/cuts-off" ]] || { echo 2 > "$G/at/$ip.shut"; return 255; }
      at="$(cd -P "$at" && pwd)"; mkdir -p "$at/steps"
      postinstall_on "$at" || return 1
      touch "$at/marker"; [[ ! -e "$at/locks-after" ]] || touch "$at/locked"
      [[ ! -e "$at/restarts" ]] || echo 2 > "$G/at/$ip.shut"
      return 255 ;;
    *k3s.yaml*) [[ ! -e "$at/no-k3s" ]] || return 1; printf '%s\n' "server: https://127.0.0.1:6443" "# from $(cat "$at/id")" ;;
    *node-token*) echo token ;;
    agent) cat > "$G/agent" ;;
    *) echo "ssh stand-in: unexpected: $command" >&2; return 64 ;;
  esac
}
FAR
server() { # <id> [marker|half]
  mkdir -p "$g/server/$1/steps"; echo "$1" > "$g/server/$1/id"; [[ $# -lt 2 ]] || : > "$g/server/$1/$2"
  [[ $# -lt 2 ]] || k3s_config "$1" 100.64.0.1
  # Broken off after the k3s config, at step 14b say; or finished, with its firewall on.
  [[ "${2:-}" != half ]] || touch "$g/server/$1/steps/"{11-tailscale-up,12-tailscale-validate,12b-k3s-update-tailscale-ip,13-k3s-config}
  [[ "${2:-}" != marker ]] || touch "$g/server/$1/ufw"
}
k3s_config() { # <id> <address>: as an earlier run wrote it, for that Tailscale address
  mkdir -p "$g/server/$1/etc/rancher/k3s"
  printf '%s\n' "tls-san:" "  - fake.example.com" "  - 192.0.2.10" "  - $2" "  - localhost" "node-ip: 10.0.0.2" "# earlier" > "$g/server/$1/etc/rancher/k3s/config.yaml"
}
k3s_names() { # <address>: the k3s config of server 4711 has it as a whole tls-san entry
  awk -v entry="  - $1" '/^[^ ]/ { on = ($0 == "tls-san:") } on && $0 == entry { found = 1 } END { exit !found }' "$g/server/4711/etc/rancher/k3s/config.yaml"
}
k3s_kept() { grep -qxF "# earlier" "$g/server/4711/etc/rancher/k3s/config.yaml"; } # not written again
answers() { ln -s "$g/server/$1" "$g/at/$2"; [[ "$2" != 100.* ]] || echo "$2" > "$g/server/$1/ts"; } # <id> <address>
tailnet() { host "rerun-$PART"; rm -rf "${g:?}"; mkdir -p "$g/at" "$g/home/.ssh" "$g/envs/fake"; : > "$g/calls"; printf '%s\n' "$@" | sed '/^$/d' > "$g/devices"; }
# The Tailscale API. $g/devices has a line "<id> <address> [<name>]" per device. A device counts as connected while a server
# answers on its address; $g/state has lines "<id> <connectedToControl as JSON, or missing>" for others, and with a number
# in $g/lingers they are no longer connected after that many questions. $g/no-list, no-token, no-key: the list cannot be
# read, there is no API token, no key can be created; "until-setup" in such a file: until the postinstall is uploaded;
# a number: that many times.
# $g/list: the answer, whatever it is.
cat > "$WORK/tailnet-api.sh" <<'API'
fails() {
  local how; [[ -e "$G/$1" ]] || return 1
  how="$(cat "$G/$1")"
  case "$how" in
    until-setup) [[ ! -e "$G/server/4711/postinstall.sh" ]] ;;
    0) return 1 ;;
    [0-9]*) echo $((how - 1)) > "$G/$1" ;;
  esac
}
tailscale::read_api_token() { ! fails no-token || return 1; TS_API_TOKEN=x; }; tailscale::get_tailnet() { echo -; }
tailscale::server_authkey() { ! fails no-key || return 0; echo minted >> "$G/calls"; echo key; }
tailscale::api() {
  local address="" d
  echo "api $1" >> "$G/calls"
  case "$1" in
    GET)
      ! fails no-list && ! fails no-token || return 1
      [[ ! -e "$G/list" ]] || { cat "$G/list"; return; }
      if [[ -e "$G/joining" ]]; then
        echo $(($(cat "$G/late" 2>/dev/null || echo 1) - 1)) > "$G/late"
        [[ "$(cat "$G/late")" != 0 ]] || { cat "$G/joining" >> "$G/devices"; rm "$G/joining" "$G/late"; }
      fi
      if [[ -e "$G/lingers" ]]; then
        if [[ "$(cat "$G/lingers")" == 0 ]]; then sed -i.old 's/ .*/ false/' "$G/state"; rm "$G/lingers"
        else echo $(($(cat "$G/lingers") - 1)) > "$G/lingers"; fi
      fi
      while read -r d address name; do
        state="$(sed -n "s/^$d //p" "$G/state" 2>/dev/null)"
        [[ -n "$state" ]] || { [[ -e "$G/at/$address" ]] && state=true || state=false; }
        jq -cn --arg id "$d" --arg a "$address" --arg n "${name:-fake.example.com}" --arg s "$state" \
          '{id: $id, hostname: $n, addresses: ["fd7a::1", $a]} + if $s == "missing" then {} else {connectedToControl: ($s | fromjson)} end'
      done < "$G/devices" | jq -s '{devices: .}' ;;
    DELETE)
      echo "deleted ${2##*/}" >> "$G/calls"; [[ ! -e "$G/keeps-devices" ]] || return 1
      # The server of that device is logged out, and does not answer on that address any more.
      address="$(sed -n "s/^${2##*/} //p" "$G/devices")"; sed -i.old "/^${2##*/} /d" "$G/devices"
      rm -f "$G/at/$address"
      for d in "$G"/server/*/ts; do [[ ! -e "$d" || "$(cat "$d")" != "$address" ]] || rm "$d"; done ;;
  esac
}
API
# A process group of its own, in which SIGINT does what it does for a script in a terminal: a background child ignores it.
# The text runs from a file, like the provisioners: bash 3.2 now and then skips the EXIT trap after Ctrl-C with bash -c.
own_group() { # <text> <its arguments...>
  local text; text="$(mktemp "$WORK/own-group.XXXXXX")" && printf '%s\n' "$1" > "$text" || return 1; shift
  perl -e 'setpgrp(0, 0); $SIG{INT} = "DEFAULT"; exec @ARGV' bash -euo pipefail "$text" "$@"
}
rerun() { # <worker mode> [true: with --skip-tailscale]
  rc=0
  # shellcheck disable=SC2034  # read by the text that is sourced
  out="$(G="$g" WORKER="$1" SKIP="${2:-false}" CLOUD_INIT=1 own_group '
    source "$1"; source "$2"; source "$3"; source "$4"; source "$6"
    sleep() { echo "$1" >> "$G/slept"; ctrl_c "sleep $1"; }; ssh-keygen() { :; }; kubectl() { :; }; dbg() { :; }; STEPS="$7"; gen_postinstall() { cat "$STEPS"; }
    ok() { ctrl_c "$*"; echo "OK $*"; }; warn() { echo "WARN $*"; }; err() { echo "ERR $*"; }
    PROVISION_SERVER=true HCLOUD_SERVER_NAME=fake HOSTNAME=fake.example.com EXTERNAL_IP=192.0.2.10 HCLOUD_PUBLIC_IP=192.0.2.10 HCLOUD_SERVER_ID="${SERVER_ID-4711}" PRIVATE_IP_ADDR=10.0.0.2
    SSH_PORT=22 SSH_OPTS=(-o BatchMode=yes) SKIP_TAILSCALE="$SKIP" TAILSCALE_TAG="${TAG-tag:env-fake}" WORKER_MODE="$WORKER" NODE_ROLE=server
    MASTER_HOSTNAME=192.0.2.20 MASTER_PRIVATE_IP=10.0.0.1 K3S_TOKEN="${TOKEN-token}" K3S_AUDIT_LOG="${AUDIT:-false}" DRY_RUN=false ENV_FILE=env.properties
    source "$8"
    ENV_NAME=fake ENV_DIR="$G/envs/fake" REPO_ROOT="$G/repo" HOME="$G/home"
    [[ -z "${OUTSIDE:-}" ]] || source "$OUTSIDE"
    source "$5"; echo REPORTED-AS-FINISHED' "$REPO/tools/provision-common.sh" "$WORK/tailnet-ssh.sh" "$WORK/cloud-functions.sh" \
    "$WORK/kubeconfig-cloud.sh" "$WORK/cloud-rerun.sh" "$WORK/tailnet-api.sh" "$WORK/steps-cloud.sh" "$WORK/cloud-tag.sh" 2>&1)" || rc=$?
}
called() { grep -qxF "$1" "$g/calls"; } # deleted <device>, minted
# How a run ends: with the firewall on, and no word about it; or with the notice as its last lines.
walled() { [[ -e "$g/server/4711/ufw" && "$out" != *"firewall (UFW)"* ]]; }
open() { [[ ! -e "$g/server/4711/ufw" ]] && warned "NOT FINISHED: the firewall (UFW) of fake.example.com is OFF."; }
warned() { # <part of the notice>
  local end="${out##*"OK Provisioning "}"
  [[ "$rc" == 0 && "$out" == *"OK Provisioning "* && "$end" == *"[warn] $1"* ]] && notice_ends
}
notice_ends() { # the notice about the firewall is there once, and nothing comes after it
  [[ "$(grep -cE '^\[warn\] NOT (FINISHED|CHECKED): ' <<<"$out")" == 1 ]] || return 1
  grep -A99 -E '^\[warn\] NOT (FINISHED|CHECKED): ' <<<"$out" | awk '!/^\[warn\] / { bad = 1 } { last = $0 } END { exit bad || last !~ /see "Firewall off" in .claude\/skills\/provision\/SKILL.md\.$/ }'
}
# The run fails with that error, and still ends with the notice.
fails_open() { [[ ! -e "$g/server/4711/ufw" ]] && stops "$1" && notice_ends && contains "$out" "[warn] NOT FINISHED: the firewall (UFW) of fake.example.com is OFF."; }
kept_devices() { ! grep -qE "^deleted|^minted" "$g/calls"; } # and no key either
names_d0() { [[ "$out" == *"[warn] Another tailnet device is named fake.example.com too: d0 (fd7a::1, 100.64.0.9). It was not deleted."*"remove it in the Tailscale admin console"* ]]; }
# What the notice says about the next steps: the tag, the token, and what only a server with the control plane needs.
advises() { # <worker mode>
  local end="${out##*"NOT FINISHED: the firewall"}" api=true
  [[ "$end" == *"tls-san"*"new kubeconfig"* ]] || api=false
  [[ "$end" == *"sudo tailscale up --ssh --hostname fake.example.com --accept-routes --advertise-tags=tag:env-fake"* && "$end" == *"without "*"--skip-tailscale"*"readable Tailscale API token"* && "$api" != "$1" ]] \
    && { ! $1 || [[ "$end" != *"kubeconfig"* && "$end" != *"tls-san"* ]]; }
}
left_alone() { ! grep -qE "^deleted|^minted|/bin/bash /[a-z]*/postinstall.sh" "$g/calls"; } # no device deleted, no key, no setup
ran() { grep -qxF "$1 export TERM=xterm; /bin/bash /root/postinstall.sh" "$g/calls"; }
# What the later steps did, and where: the kubeconfig of server 4711 for that address, or the agent on it.
done_at() { # <worker mode> <address used for SSH> <server in the kubeconfig>
  [[ "$rc" == 0 && "$out" == *REPORTED-AS-FINISHED* ]] || return 1
  [[ "$1" == true || "$3" != 100.* ]] || k3s_names "$3" || return 1
  if $1; then grep -q "^admin@$2 agent" "$g/calls" && grep -q -- "--node-external-ip 192.0.2.10 " "$g/agent" && [[ ! -e "$g/envs/fake/kubeconfig.yaml" ]]
  else [[ "$(cat "$g/envs/fake/kubeconfig.yaml")" == "server: https://$3:6443"$'\n'"# from 4711" ]] && grep -q "^admin@$2 sudo cat /etc/rancher" "$g/calls"; fi
}
nothing_else_at() { [[ -z "$(grep "@$1 " "$g/calls" | grep -vF "admin@$1 sudo cat /var/lib/cloud/data/instance-id")" ]]; }
reruns() { # <worker mode>
  local w="$1" TS=100.64.0.1 NEW=100.64.0.2 OLD=100.64.0.9 PUBLIC=192.0.2.10
  local what="cloud, worker $w" time
  tailnet "d1 $TS"; server 4711 marker; answers 4711 $TS; rerun "$w"
  check "$what, finished, public SSH closed: the rerun gets through over Tailscale" done_at "$w" $TS $TS
  check "$what, finished, public SSH closed: no call to the public address, no postinstall, no device deleted" bash -c '! grep -qE "@192.0.2.10|postinstall.sh|deleted" "$1"' _ "$g/calls"
  tailnet "d1 $TS"; server 4711 marker; answers 4711 $TS; echo 9 > "$g/at/$TS.shut"; rerun "$w"
  check "$what, finished, Tailscale answers only after a while: gets through" done_at "$w" $TS $TS
  tailnet "d0 $OLD" "d1 $TS"; server 4711 marker; answers 4711 $TS; rerun "$w"
  check "$what, finished, an earlier server's device first, silent: finds the right one" done_at "$w" $TS $TS
  tailnet "d0 $OLD" "d1 $TS"; server 4711 marker; server 1000 marker; answers 4711 $TS; answers 1000 $OLD; rerun "$w"
  check "$what, finished, an earlier server's device first, and it answers: finds the right one" done_at "$w" $TS $TS
  check "$what, finished, an earlier server's device first, and it answers: asked for its id, nothing else" nothing_else_at $OLD
  check "$what, finished, an earlier server's device first: reports its own device" [ "$(grep -o "Device registered.*" <<<"$out")" = "Device registered in Tailscale: d1" ]
  answers 4711 $PUBLIC; rm "$g/server/4711/ufw"; rerun "$w"; check "$what, the same with public SSH open: uses the right device too" done_at "$w" $TS $TS
  tailnet "d0 $OLD"; server 1000 marker; answers 1000 $OLD; rerun "$w"
  check "$what, only an earlier server answers: stops, no kubeconfig, no agent" [ "$(stops "SSH did not become available on 192.0.2.10:22" && [[ ! -e "$g/agent" && ! -e "$g/envs/fake/kubeconfig.yaml" ]] && nothing_else_at $OLD && echo yes)" = yes ]
  : > "$g/server/1000/id"; SERVER_ID="" rerun "$w"; check "$what, neither id is known: not taken for this server" [ "$(stops "SSH did not become available" && nothing_else_at $OLD && echo yes)" = yes ]
  tailnet "d1 $TS"; server 4711 marker; answers 4711 $TS; rerun "$w" true
  check "$what, --skip-tailscale: Tailscale is not asked" [ "$(stops "SSH did not become available" && ! grep -q "@$TS" "$g/calls" && echo yes)" = yes ]
  # A new server, still booting. Another one with its name comes into the tailnet during the setup, and answers.
  tailnet; echo "d0 $OLD" > "$g/comes-in"; echo "d1 $TS" > "$g/joins"
  server 4711; server 1000 marker; answers 4711 $PUBLIC; answers 1000 $OLD; echo 20 > "$g/at/$PUBLIC.shut"
  echo 30 > "$g/at/$TS.shut"; rerun "$w"
  check "$what, a new server: set up over its public address" ran root@$PUBLIC
  check "$what, a new server: the later steps go over its own Tailscale address" [ "$(done_at "$w" $TS $TS && nothing_else_at $OLD && echo yes)" = yes ]
  check "$what, a new server: reports its own device, not the earlier one" [ "$(grep -o "Device registered.*" <<<"$out")" = "Device registered in Tailscale: d1" ]
  check "$what, a new server: ends with the firewall on, and no word about it" walled
  rm "${g:?}/joins" "${g:?}/server/4711/marker" "${g:?}/at/$TS" "${g:?}/server/4711/ts" "${g:?}/server/4711/ufw" "${g:?}/server/4711/steps/"*; : > "$g/devices"; echo "d0 $OLD" > "$g/comes-in"; rm -f "$g/envs/fake/kubeconfig.yaml" "$g/agent"; : > "$g/calls"; rerun "$w"
  check "$what, a new server that did not join the tailnet: goes on over its public address, not on the earlier server" [ "$(ran root@$PUBLIC && done_at "$w" $PUBLIC fake.example.com && nothing_else_at $OLD && echo yes)" = yes ]
  check "$what, a new server that did not join the tailnet: no device is reported as its own" lacks "$out" "Device registered"
  check "$what, a new server that did not join the tailnet: the last lines say that the firewall is off" warned "NOT FINISHED: the firewall (UFW) of fake.example.com is OFF."
  tailnet; echo "d1 $TS" > "$g/joins"; echo 12 > "$g/late"; server 4711; answers 4711 $PUBLIC; rerun "$w"
  check "$what, a new server whose device appears late: waits for it" done_at "$w" $TS $TS
  # Unfinished, but in the tailnet already: set up over its public address, and its own device stays.
  unfinished() { tailnet "$@"; echo "d2 $NEW" > "$g/joins"; server 4711 half; answers 4711 $PUBLIC; }
  unfinished "d1 $TS"; answers 4711 $TS; rerun "$w"
  check "$what, unfinished and in the tailnet: set up over its public address, goes on as before" [ "$(ran root@$PUBLIC && ! grep -q "@$TS .*bash /root" "$g/calls" && done_at "$w" $TS $TS && echo yes)" = yes ]
  check "$what, unfinished and in the tailnet: its device stays, no key is minted" bash -c '! grep -qE "^deleted|^minted" "$1"' _ "$g/calls"
  check "$what, unfinished and in the tailnet: ends with the firewall on" walled
  unfinished "d0 $OLD" "d1 $TS"; answers 4711 $TS; rerun "$w"
  check "$what, unfinished, another device with its name: named with its address, not deleted" [ "$(kept_devices && names_d0 && done_at "$w" $TS $TS && walled && echo yes)" = yes ]
  unfinished "d0 $OLD" "d1 $TS"; answers 4711 $TS; server 1000 marker; answers 1000 $OLD; rerun "$w"
  check "$what, unfinished, another server that is alive has its name: nothing is deleted, nothing else is done there" [ "$(kept_devices && nothing_else_at $OLD && done_at "$w" $TS $TS && walled && echo yes)" = yes ]
  unfinished "d1 $TS"; echo $TS > "$g/server/4711/ts"; rerun "$w"
  check "$what, unfinished, no login over Tailscale from here: its device stays, goes on over the public address" [ "$(kept_devices && done_at "$w" $PUBLIC fake.example.com && echo yes)" = yes ]
  check "$what, unfinished, no login over Tailscale from here: the firewall stays off, and it says why" [ "$(open && contains "$out" "NOT enabling UFW: it closes the public SSH" && echo yes)" = yes ]
  unfinished "d1 $TS"; server 1000 marker; answers 1000 $TS; echo $TS > "$g/server/4711/ts"; rerun "$w"
  check "$what, unfinished, another server answers on its address: the firewall stays off" [ "$(kept_devices && open && echo yes)" = yes ]
  unfinished "d1 $TS"; echo $TS > "$g/server/4711/ts"; touch "$g/server/4711/ufw" "$g/server/4711/ufw-open"; rerun "$w"
  check "$what, unfinished, no login over Tailscale from here, the firewall is on already: it stays on" [ "$(walled && lacks "$out" "NOT enabling UFW" && echo yes)" = yes ]
  unfinished "d1 $TS"; answers 4711 $TS; echo 2 > "$g/at/$TS.shut"; rerun "$w"
  check "$what, unfinished, the login over Tailscale works at the third try: the firewall is on" [ "$(done_at "$w" $TS $TS && walled && echo yes)" = yes ]
  tailnet "d1 $TS"; server 4711; answers 4711 $PUBLIC; answers 4711 $TS; rerun "$w"
  check "$what, logged in by hand before its first setup: root logs in there, no key, the firewall is on" [ "$(kept_devices && done_at "$w" $TS $TS && walled && echo yes)" = yes ]
  unfinished "d1 $TS"; answers 4711 $TS; rerun "$w" true
  check "$what, unfinished, --skip-tailscale after a login by hand: the firewall is on, and it goes on over Tailscale" [ "$(kept_devices && done_at "$w" $TS $TS && walled && echo yes)" = yes ]
  check "$what, unfinished, --skip-tailscale after a login by hand: no call to the Tailscale API" bash -c '! grep "^api" "$1"' _ "$g/calls"
  if $w; then
    unfinished "d1 $TS"; answers 4711 $TS; server 2000 marker; answers 2000 192.0.2.20; touch "$g/server/2000/ufw-open"; TOKEN="" rerun "$w" true
    check "$what, the same without K3S_TOKEN: the token of the master, and no call to the Tailscale API" \
      [ "$(done_at "$w" $TS $TS && called "admin@192.0.2.20 sudo cat /var/lib/rancher/k3s/server/node-token" && ! grep "^api" "$g/calls" && echo yes)" = yes ]
  fi
  unfinished "d1 $TS"; echo $TS > "$g/server/4711/ts"; rerun "$w" true
  check "$what, unfinished, --skip-tailscale and no login over Tailscale from here: the firewall stays off" [ "$(kept_devices && done_at "$w" $PUBLIC fake.example.com && open && echo yes)" = yes ]
  unfinished "d0 $OLD" "d1 $TS"; answers 4711 $TS; : > "$g/no-list"; rerun "$w"
  check "$what, unfinished, the devices cannot be listed: goes on, nothing is deleted, no key" [ "$(ran root@$PUBLIC && ! grep -qE "^deleted|^minted" "$g/calls" && [[ "$rc" == 0 && "$out" == *"devices of earlier servers with this name stay"* ]] && walled && echo yes)" = yes ]
  unfinished "d0 $OLD"; rerun "$w"
  check "$what, unfinished, its device was deleted and it is logged out: logs in anew, though step 11 is marked" [ "$(called minted && called "deleted d0" && done_at "$w" $NEW $NEW && open && echo yes)" = yes ]
  lost_login "$what" "rerun $w"
  namesakes "$what, unfinished" "rerun $w"
  unguarded "$what" "rerun $w"
  unfinished; : > "$g/server/4711/locks-after"; echo "3 nodeport-guard-check" > "$g/dies-at"; rerun "$w"
  check "$what, admin cannot log in after the postinstall, and the run is broken off while it asks why: NOT CHECKED" \
    [ "$(called SIGNAL && contains "$out" "admin SSH not available" && stops "NOT CHECKED" && notice_ends && echo yes)" = yes ]
  configs "$what" "rerun $w" "$w"
  later_failure "$what" "rerun $w" "$w"
  if $w; then
    tailnet; server 4711; answers 4711 $PUBLIC
    for time in "first run" rerun; do
      TOKEN="" rerun "$w" true
      check "$what, --skip-tailscale, the master is firewalled and there is no K3S_TOKEN, $time: fails, and the last lines say once that the firewall is off" fails_open "Failed to retrieve master node token"
    done
  fi
  unfinished "d0 $OLD"; echo $TS > "$g/server/4711/ts"; rerun "$w"
  check "$what, unfinished, its device was deleted and it still says it is logged in: stops, says what to do, touches nothing" [ "$(stops "sudo tailscale logout" && left_alone && echo yes)" = yes ]
  deleted_device "$what" "rerun $w"
  unfinished "d0 $OLD" "d1 $TS"; answers 4711 $TS; : > "$g/server/4711/ts-down"; rerun "$w"
  check "$what, unfinished, the server cannot tell: stops, says what to do, touches nothing" [ "$(stops "Nobody can tell whether fake.example.com is in the tailnet already" && left_alone && echo yes)" = yes ]
  tailnet "d0 $OLD"; echo "d2 $NEW" > "$g/joins"; server 4711; : > "$g/server/4711/no-tailscale"; answers 4711 $PUBLIC; rerun "$w"
  check "$what, Tailscale is not installed yet: the earlier device goes, a key is minted" [ "$(called "deleted d0" && called minted && ran root@$PUBLIC && echo yes)" = yes ]
  unfinished "d1 $TS"; answers 4711 $TS; touch "$g/server/4711/steps/15-ufw-enable"; rerun "$w"
  check "$what, unfinished, an earlier run left the firewall off: it is switched on now" [ "$(done_at "$w" $TS $TS && walled && echo yes)" = yes ]
  tailnet; server 4711; answers 4711 $PUBLIC; rerun "$w" true
  check "$what, a new server with --skip-tailscale: no key, and the last lines say that the firewall is off" [ "$(! called minted && warned "NOT FINISHED: the firewall (UFW) of fake.example.com is OFF." && echo yes)" = yes ]
  check "$what, a new server with --skip-tailscale: the notice has the tag, and says what the next run needs" advises "$w"
  check "$what, a new server with --skip-tailscale: the command that the postinstall prints has the tag too" contains "$out" "Run 'tailscale up --ssh --hostname fake.example.com --accept-routes --advertise-tags=tag:env-fake' manually"
  tailnet; server 4711; answers 4711 $PUBLIC; TAG="" rerun "$w" true
  check "$what, --skip-tailscale and no tag: no error, a command without a tag" [ "$([[ "$out" != *ERR* && "$out" != *"[error]"* ]] && open && lacks "$out" "--advertise-tags" && echo yes)" = yes ]
  tailnet "d1 $TS"; server 4711 marker; answers 4711 $TS; : > "$g/server/4711/ufw-silent"; rerun "$w"
  check "$what, the state of the firewall cannot be read: the last lines say so" warned "NOT CHECKED: nobody can tell whether the firewall (UFW) of fake.example.com is on."
  tailnet "d1 $TS"; server 4711 marker; answers 4711 $TS; rm "$g/server/4711/ufw"; rerun "$w"
  check "$what, finished in an earlier run with the firewall off: the last lines say so" warned "NOT FINISHED: the firewall (UFW) of fake.example.com is OFF."
}
# Another device has the name of a server that is not logged in. The callers define unfinished() and the addresses.
there() { grep -q "^$1 " "$g/devices" && ! called "deleted $1"; } # <device>: still in the tailnet, and no attempt to delete it
slept() { awk '{ n += $1 } END { print n + 0 }' "$g/slept" 2>/dev/null || echo 0; }
refused() { [[ "$rc" == 1 ]] && stops "$1" && contains "$out" "The postinstall did not start, and no device was deleted." && left_alone && [[ ! -e "$g/server/4711/postinstall.sh" && "$out" == *"run the provisioner again, without --wipe and --confirm-server-name"* ]]; }
namesakes() { # <what> <command that runs the provisioner>
  local what="$1, its name is taken" run="$2" taken="connected device with the name fake.example.com already"
  unfinished "d3 100.64.0.8" "d0 $OLD"; server 1000 marker; answers 1000 $OLD; $run
  check "$what by a running server: stops, both devices are still there, and the server is as it was" [ "$(refused "$taken" && there d0 && there d3 && echo yes)" = yes ]
  check "$what by a running server: names that one only, and says what to do in both cases" \
    [ "$([[ "$out" == *"d0 (fd7a::1, $OLD)"*"sudo tailscale set --hostname=<another name>"*"another HOSTNAME in its env.properties"*"remove the device in the"*"Tailscale admin console"* ]] && lacks "$out" "d3 (" && echo yes)" = yes ]
  check "$what by a running server: asked for about 2 minutes" [ "$([[ "$(slept)" -ge 100 && "$(slept)" -le 150 ]] && echo yes)" = yes ]
  echo "d0 $OLD other.example.com" > "$g/devices"; $run
  check "$what, the running server gets another name: the next run sets this one up, and that one stays" [ "$(called minted && there d0 && ran root@$PUBLIC && nothing_else_at $OLD && [[ "$rc" == 0 ]] && echo yes)" = yes ]
  unfinished "d0 $OLD"; echo "d0 true" > "$g/state"; $run
  check "$what, its server does not answer but is connected: stops" [ "$(refused "$taken" && there d0 && echo yes)" = yes ]
  : > "$g/devices"; $run
  check "$what, that device is removed by hand: the next run goes on" [ "$(called minted && ran root@$PUBLIC && [[ "$rc" == 0 ]] && echo yes)" = yes ]
  unfinished "d0 $OLD"; echo "d0 true" > "$g/state"; echo 5 > "$g/lingers"; $run
  check "$what by a server that was wiped just now: waits until it is not connected, then deletes it" [ "$(called "deleted d0" && called minted && ran root@$PUBLIC && [[ "$rc" == 0 && "$(slept)" -ge 30 ]] && echo yes)" = yes ]
  unfinished "d0 $OLD"; server 1000 marker; answers 1000 $OLD; : > "$g/no-list"; $run
  check "$what, but the devices cannot be listed: stops, says so" [ "$(refused "The list of tailnet devices cannot be read" && there d0 && echo yes)" = yes ]
  unfinished "d0 $OLD"; : > "$g/keeps-devices"; $run
  check "$what by a server that is gone, whose device cannot be deleted: stops, names it" \
    [ "$([[ "$rc" == 1 && "$out" == *"d0 (fd7a::1, $OLD)"*"Remove the device in the Tailscale"*"admin console"* ]] && stops "could not be deleted" && lacks "$out" "nothing was changed" && ! called minted && [[ ! -e "$g/server/4711/postinstall.sh" ]] && echo yes)" = yes ]
}
# The firewall is off, and the run ends at, or before, the check of the postinstall and the NodePort guard.
unguarded() { # <what> <command that runs the provisioner>
  local what="$1, the firewall is off" run="$2"
  unfinished; : > "$g/server/4711/unguarded"; $run
  check "$what, then the guard does not hold: fails, and the last lines say once that the firewall is off" fails_open "The NodePort guard does not hold"
  : > "$g/calls"; $run
  check "$what, then the guard does not hold, rerun: the same" fails_open "The NodePort guard does not hold"
  unfinished; : > "$g/dies-waiting"; $run
  check "$what, the run is broken off while it waits for the reboot: the last lines say so" [ "$(called SIGNAL && [[ "$rc" != 0 ]] && notice_ends && contains "$out" "[warn] NOT FINISHED" && echo yes)" = yes ]
  unfinished; : > "$g/server/4711/cuts-off"; $run
  check "$what, the postinstall turns out to be incomplete after the wait: says so, and does not advise to switch it on by hand" \
    [ "$(fails_open "The postinstall did not complete" && not_by_hand && echo yes)" = yes ]
}
# The last question about the firewall went to that address.
asked_at() { [[ "$(grep "ufw status$" "$g/calls" | tail -1)" == "admin@$1 "* ]]; }
# The run ended with the notice, which says how to switch the firewall on by hand; or that this is not the moment.
by_hand() { notice_ends && contains "$out" "sudo ufw --force enable" && lacks "$out" "Do not switch it on by hand now"; }
not_by_hand() { notice_ends && contains "$out" "Do not switch it on by hand now" && lacks "$out" "ufw --force enable"; }
# Ctrl-C from the start of the postinstall on, or on a server that an earlier run finished, while the firewall is off.
# The callers define unfinished(), the addresses and off, which this sets.
interrupted() { # <what> <command that runs the provisioner> <what is asked while it looks for the address of a finished server>
  local what="$1, Ctrl-C" run="$2"; off="[warn] NOT FINISHED: the firewall (UFW) of fake.example.com is OFF."
  broken() { called SIGNAL && [[ "$rc" == 130 && "$out" != *REPORTED* ]] && contains "$out" "$1"; } # <the notice>
  local upload="^cat >/[a-z]+/postinstall[.]sh" as
  for as in root admin; do
    [[ $as == root || "$run" == bm* ]] || continue # cloud uploads as root only
    unfinished; [[ $as == root ]] || : > "$g/server/4711/no-root"; echo "1 $upload" > "$g/ctrl-c"; $run
    check "$what during the upload ($as): exit status 130, the firewall is off, not to be switched on by hand" \
      [ "$(broken "$off" && not_by_hand && [[ ! -e "$g/server/4711/postinstall.sh" ]] && grep -qE "^$as@.* cat >/" "$g/calls" && echo yes)" = yes ]
    unfinished; [[ $as == root ]] || : > "$g/server/4711/no-root"; : > "$g/upload-fails"; $run
    check "$1, the upload fails ($as): the postinstall does not run, the firewall is off, not to be switched on by hand" \
      [ "$(fails_open "" && not_by_hand && grep -qE "^$as@.* cat >/" "$g/calls" && ! grep -q "bash /[a-z]*/postinstall.sh" "$g/calls" && echo yes)" = yes ]
  done
  unfinished; : > "$g/server/4711/unguarded"; : > "$g/server/4711/restarts"; echo "1 ^sleep 15$" > "$g/ctrl-c"; $run
  check "$what while it waits to ask for the guard again: exit status 130, the firewall is off, with the steps" [ "$(broken "$off" && by_hand && echo yes)" = yes ]
  # The new device has the name, and the run logs in there only after the reboot.
  unfinished; echo "1 ^Using Tailscale IP for (post-reboot )?SSH" > "$g/ctrl-c"; $run
  check "$what once the server answers over Tailscale after the reboot: the firewall is asked about there, with the steps" \
    [ "$(broken "$off" && by_hand && asked_at $NEW && echo yes)" = yes ]
  unfinished; echo "1 /bin/bash /[a-z]+/postinstall[.]sh" > "$g/ctrl-c"; $run
  check "$what during the postinstall: exit status 130, the firewall is off, not to be switched on by hand" [ "$(broken "$off" && not_by_hand && echo yes)" = yes ]
  tailnet; server 4711; answers 4711 $PUBLIC; answers 4711 fake.example.com; echo "1 /bin/bash /root/postinstall[.]sh" > "$g/ctrl-c"; $run
  if [[ "$run" == bm* ]]; then
    check "$what during the first postinstall, there is no admin yet: exit status 130, NOT CHECKED, not to be switched on by hand" [ "$(broken "[warn] NOT CHECKED: " && not_by_hand && echo yes)" = yes ]
  else
    check "$what during the first postinstall, admin is there from cloud-init: exit status 130, the firewall is off, not to be switched on by hand" [ "$(broken "$off" && not_by_hand && echo yes)" = yes ]
  fi
  unfinished; echo "1 nodeport-guard-check" > "$g/ctrl-c"; $run
  check "$what while it asks how the postinstall ended: exit status 130, the firewall is off, not to be switched on by hand" \
    [ "$(broken "$off" && not_by_hand && [[ -e "$g/server/4711/marker" ]] && echo yes)" = yes ]
  unfinished; echo "1 ^Waiting for system to reboot" > "$g/ctrl-c"; $run
  check "$what during the reboot of a server that said that it is complete: exit status 130, the firewall is off, with the steps" [ "$(broken "$off" && by_hand && echo yes)" = yes ]
  tailnet "d1 $TS"; server 4711 marker; rm "$g/server/4711/ufw"; answers 4711 $PUBLIC; answers 4711 fake.example.com; echo $TS > "$g/server/4711/ts"
  echo "$3" > "$g/ctrl-c"; $run
  check "$what on a finished server while it looks for its Tailscale address: exit status 130, the firewall is off, with the steps" \
    [ "$(broken "$off" && by_hand && ! grep -q "postinstall.sh" "$g/calls" && echo yes)" = yes ]
}
cloud_interrupted() { # <worker mode>
  local TS=100.64.0.1 NEW=100.64.0.2 PUBLIC=192.0.2.10 off at
  # The device is there, but does not answer: it is asked once before the server is recognised, and again after it.
  interrupted "cloud, worker $1" "rerun $1" "2 instance-id"
  for at in $PUBLIC $TS; do
    tailnet "d1 $TS"; server 4711 marker; rm "$g/server/4711/ufw"; answers 4711 $at
    echo "1 ^Postinstall already applied; skipping[.]" > "$g/ctrl-c"; rerun "$1"
    check "cloud, worker $1, Ctrl-C at the message that the server at $at is finished: exit status 130, the firewall is off, with the steps" \
      [ "$(broken "$off" && by_hand && asked_at $at && echo yes)" = yes ]
  done
}
bm_interrupted() { # <worker mode>
  local w="$1" TS=100.64.0.1 NEW=100.64.0.2 PUBLIC=192.0.2.10 PHASE off
  for PHASE in "" --run-followup --run-installimage; do interrupted "bare metal, worker $w, ${PHASE:-automatic}" "bm_rerun $w" "1 ^command -v tailscale"; done
  PHASE=""; unfinished; : > "$g/server/4711/no-root"; echo "1 /bin/bash /tmp/postinstall[.]sh" > "$g/ctrl-c"; NO_DNS=1 bm_rerun "$w"
  check "bare metal, worker $w, admin only and no DNS, Ctrl-C during the postinstall: the line in /etc/hosts goes once, then the notice, by address" \
    [ "$(broken "NOT FINISHED" && not_by_hand && [[ "$(grep -c "^here: sudo sed" "$g/calls")" == 1 && "$(tail -1 "$g/calls")" == "admin@$PUBLIC "*"ufw status" ]] && echo yes)" = yes ]
  local at
  for at in "once the public address answers|Successfully connected via public IP" "at the message that it tries the public address|Attempting public IP fallback"; do
    unfinished; echo $NEW > "$g/goes"; echo "1 ^${at#*|}" > "$g/ctrl-c"; bm_rerun "$w"
    check "bare metal, worker $w, Ctrl-C ${at%|*} in place of the Tailscale one: the firewall is asked about there, with the steps" \
      [ "$(broken "$off" && by_hand && asked_at $PUBLIC && echo yes)" = yes ]
  done
  # Set up over Tailscale, so the firewall is on; here it leaves the public SSH open. At the silent address: NOT CHECKED.
  tailnet "d1 $TS"; server 4711 half; answers 4711 $PUBLIC; answers 4711 fake.example.com; answers 4711 $TS; : > "$g/server/4711/ufw-open"
  echo "^Attempting to use Tailscale IP $TS after reboot" > "$g/silent-at"; echo "1 ^Tailscale IP not yet available, falling back" > "$g/ctrl-c"; bm_rerun "$w"
  check "bare metal, worker $w, Ctrl-C at the message that it goes back to the public address: the firewall is asked about there, and is on" \
    [ "$(called "SILENT $TS" && broken "" && asked_at $PUBLIC && [[ "$out" != *"firewall (UFW)"* ]] && echo yes)" = yes ]
  # Without the API token the run finds a finished server at its public address, and then asks it for the Tailscale one.
  tailnet "d1 $TS"; server 4711 marker; rm "$g/server/4711/ufw"; answers 4711 $PUBLIC; answers 4711 fake.example.com; answers 4711 $TS
  : > "$g/no-token"; echo "1 ^Will use Tailscale IP $TS for post-provisioning" > "$g/ctrl-c"; bm_rerun "$w"
  check "bare metal, worker $w, Ctrl-C at the message that a finished server is used over Tailscale: the firewall is asked about there, with the steps" \
    [ "$(broken "$off" && by_hand && asked_at $TS && echo yes)" = yes ]
}
# The server lost its login after step 11, and logs in anew: nobody has tried that login, so UFW stays off. When that run
# breaks off, a later run that can log in over Tailscale switches it on; after a run that completed, the operator does.
# The callers define unfinished().
lost_login() { # <what> <command that runs the provisioner>
  local what="$1, unfinished and logged out" run="$2"
  unfinished "d0 $OLD"; $run
  check "$what: logs in anew, the firewall stays off, and it says why" \
    [ "$(called minted && open && contains "$out" "had lost its Tailscale login and was logged in anew" && contains "$out" "NOT enabling UFW: it closes the public SSH" && lacks "$out" "could not log in to this server" && echo yes)" = yes ]
  rm "$g/server/4711/marker"; : > "$g/calls"; $run
  check "$what, broken off again after the new login: the next run checks the login, and the firewall is on" [ "$(kept_devices && walled && echo yes)" = yes ]
  unfinished "d0 $OLD"; $run; rm "$g/server/4711/marker" "$g/server/4711/steps/15-ufw-enable"; : > "$g/calls"
  # sudo bash /root/postinstall.sh, as our own message advises; it breaks off once more, after step 15.
  out="$(G="$g" bash -c 'source "$1"; postinstall_on "$(cd -P "$2" && pwd)"' _ "$WORK/tailnet-ssh.sh" "$g/server/4711" 2>&1)" || fail "$what, the postinstall by hand does not run: $out"
  check "$what, broken off after the new login, then the postinstall by hand: the firewall stays off, and it says why" \
    [ "$([[ -e "$g/server/4711/steps/15-ufw-enable" && ! -e "$g/server/4711/ufw" ]] && contains "$out" "nobody has checked yet that you can log in over Tailscale" && contains "$out" "NOT enabling UFW" && echo yes)" = yes ]
  $run
  check "$what, the next run of the provisioner checks the login: the firewall is on, and the server forgets the matter" \
    [ "$(kept_devices && walled && [[ -z "$(find "$g/server/4711/steps" -name '.*' -type f)" ]] && echo yes)" = yes ]
  unfinished "d0 $OLD"; : > "$g/breaks-off"; $run
  check "$what, broken off before the new login: stops, and the last lines say not to switch the firewall on by hand" \
    [ "$(fails_open "The postinstall did not complete" && not_by_hand && echo yes)" = yes ]
  $run; check "$what, broken off before the new login: the next run leaves the firewall off too" [ "$(called minted && open && echo yes)" = yes ]
  unfinished "d0 $OLD"; touch "$g/server/4711/ufw" "$g/server/4711/ufw-open"; $run
  check "$what, the firewall is on already: it stays on" [ "$(called minted && walled && lacks "$out" "NOT enabling UFW" && echo yes)" = yes ]
}
# The server says it is logged in, but its device is gone: after the logout that the message advises, the next run deletes
# the devices with its name that are not connected.
deleted_device() { # <what> <command that runs the provisioner>
  local what="$1, its device was deleted" run="$2" next="first deletes the other tailnet devices named fake.example.com that are not connected, and stops while one is"
  unfinished "d0 $OLD" "d3 100.64.0.8"; echo "$TS" > "$g/server/4711/ts"; $run
  check "$what, others have its name: they are listed, with what to do first when one is alive" \
    [ "$(stops "$next" && [[ "$out" == *"d0 (fd7a::1, $OLD)"*"d3 (fd7a::1, 100.64.0.8)"*"server that is alive"*"on that server: sudo tailscale set --hostname="* ]] && left_alone && echo yes)" = yes ]
  rm "$g/server/4711/ts"; $run
  check "$what, the run after the logout deletes the devices that were listed" [ "$(called "deleted d0" && called "deleted d3" && called minted && echo yes)" = yes ]
  unfinished; echo "$TS" > "$g/server/4711/ts"; $run
  check "$what, no other has its name: no word about others" [ "$(stops "sudo tailscale logout" && lacks "$out" "$next" && echo yes)" = yes ]
}
# A step after the postinstall fails, while the firewall is off: the run and its rerun say so all the same.
later_failure() { # <what> <command that runs the provisioner> <worker mode>
  local what="$1, a login renewed" run="$2" error="Failed to retrieve master node token" token="" time
  unfinished "d0 $OLD"; $3 || { error="The kubeconfig was NOT fetched" token=token; : > "$g/server/4711/no-k3s"; }
  for time in "first run" rerun; do
    TOKEN="$token" $run
    check "$what, then '$error', $time: fails, and the last lines say once that the firewall is off" fails_open "$error"
  done
  check "$what, then '$error': the rerun found a finished server (sanity)" [ "$(grep -c "/bin/bash /root/postinstall.sh" "$g/calls")" = 1 ]
}
# Steps 12 and 13 of a rerun: the k3s config names the server's own address. The callers define unfinished().
configs() { # <what> <command that runs the provisioner> <worker mode>
  local what="$1" run="$2" w="$3" TS=100.64.0.1 before
  if $w; then
    unfinished "d1 $TS"; k3s_config 4711 100.64.0.7; answers 4711 $TS; $run
    check "$what, unfinished, no control plane there: no k3s config is written" [ "$(walled && k3s_kept && echo yes)" = yes ]
    return
  fi
  unfinished "d1 $TS"; answers 4711 $TS; $run
  check "$what, unfinished, the k3s config has its address: not written again" [ "$(k3s_names $TS && k3s_kept && echo yes)" = yes ]
  for before in 100.64.0.7 100.64.0.10 '"100.64.0.11"'; do
    unfinished "d1 $TS"; k3s_config 4711 "$before"; answers 4711 $TS; touch "$g/server/4711/k3s"; $run
    check "$what, unfinished, logged in by hand, the k3s config has $before: written again with its own address, no key" [ "$(kept_devices && k3s_names $TS && ! k3s_names "$before" && walled && echo yes)" = yes ]
  done
  [[ "$run" != bm* ]] || check "$what, the same with k3s installed: flannel uses Tailscale, new certificates are asked for" \
    [ "$(grep -qx "flannel-iface: tailscale0" "$g/server/4711/etc/rancher/k3s/config.yaml" && called "k3s certificate rotate --service server" && echo yes)" = yes ]
  [[ "$run" != bm* ]] || check "$what, the same, reached over Tailscale: the k3s config has the public address too, and names it as the external one" \
    [ "$(ran root@$TS && k3s_names 192.0.2.10 && grep -qx "node-external-ip: 192.0.2.10" "$g/server/4711/etc/rancher/k3s/config.yaml" && echo yes)" = yes ]
  unfinished "d1 $TS"; answers 4711 $TS; rm "$g/server/4711/steps/"1{2b,3}-* "$g/server/4711/etc/rancher/k3s/config.yaml"; $run
  check "$what, broken off between steps 12 and 13: the k3s config has the address" [ "$(k3s_names $TS && walled && echo yes)" = yes ]
  unfinished "d1 $TS"; k3s_config 4711 100.64.0.7; answers 4711 $TS; touch "$g/server/4711/etc/rancher/k3s/20-infra-audit.yaml.failed"; AUDIT=true $run
  check "$what, k3s did not start with the audit log before: it stays out when the k3s config is written again" \
    [ "$(k3s_names $TS && [[ ! -e "$g/server/4711/etc/rancher/k3s/config.yaml.d" ]] && contains "$out" "The API audit log stays off" && echo yes)" = yes ]
  unfinished "d1 $TS"; k3s_config 4711 100.64.0.7; answers 4711 $TS; AUDIT=true $run
  check "$what, the k3s config is written again with the audit log on: with its drop-in" [ -e "$g/server/4711/etc/rancher/k3s/config.yaml.d/20-infra-audit.yaml" ]
}
# Bare metal: the script's own text, from its diagnosis to its end.
awk '/^if ! \$SKIP_DIAGNOSE; then$/ { on = 1 } on' "$BM" > "$WORK/bm-rerun.sh"
check "bare metal: the part from the diagnosis to the end is cut out (sanity)" \
  bash -c 'bash -n "$1" && grep -q "Checking if machine is registered in Tailscale" "$1" && grep -q "Attempting SSH via Tailscale IP" "$1" && grep -q "^ok \"Provisioning steps completed" "$1"' _ "$WORK/bm-rerun.sh"
check "bare metal: nothing overwrites EXTERNAL_IP, the public address of env.properties" bash -c '! grep -nE "^ *(export |local )?EXTERNAL_IP=[^0-9]" "$1"' _ "$BM"
bm_rerun() { # <worker mode>; PHASE=--run-followup or --run-installimage: with that option alone; NO_DNS: the name is unknown here
  rc=0
  # shellcheck disable=SC2034  # read by the text that is sourced
  out="$(G="$g" WORKER="$1" PHASE="${PHASE:-}" NO_DNS="${NO_DNS:-}" own_group '
    source "$1"; source "$2"; source "$3"; source "$4"; STEPS="$5"; gen_postinstall() { cat "$STEPS"; }
    sleep() { echo "$1" >> "$G/slept"; ctrl_c "sleep $1"; }; dbg() { :; }; warn() { ctrl_c "$*"; echo "WARN $*"; }; err() { echo "ERR $*"; }
    # $g/goes: the Tailscale address that is silent once the run has chosen it after the reboot.
    ok() { ctrl_c "$*"; [[ ! -e "$G/goes" || "$1" != "Using Tailscale IP for post-reboot SSH" ]] || rm "$G/at/$(cat "$G/goes")"; echo "OK $*"; }
    with_deadline() { shift; "$@"; }; kubectl() { :; }; ssh-keygen() { :; }; show_system_info() { :; }; tailscale::configure_device() { :; }
    host() { [[ -z "$NO_DNS" ]]; }; getent() { host; }; dig() { :; }; ping() { :; }
    sudo() { [[ "$1" != tee ]] || cat > /dev/null; echo "here: sudo $*" >> "$G/calls"; }
    HOSTNAME=fake.example.com EXTERNAL_IP=192.0.2.10 TAILSCALE_TAG="${TAG-tag:env-fake}" ENV_NAME=fake
    DEFAULT_RUN_ALL=true RUN_INSTALLIMAGE=true RUN_FOLLOWUP=true
    case "$PHASE" in
      --run-followup) DEFAULT_RUN_ALL=false RUN_INSTALLIMAGE=false ;;
      --run-installimage) DEFAULT_RUN_ALL=false RUN_FOLLOWUP=false ;;
    esac
    SKIP_DIAGNOSE=false WIPE=false SSH_PORT_RESCUE=22 SSH_PORT_FINAL=22 SSH_OPTS=(-o BatchMode=yes)
    WORKER_MODE="$WORKER" MASTER_HOSTNAME=192.0.2.20 MASTER_VLAN_IP=10.0.0.1 K3S_TOKEN="${TOKEN-token}"
    VLAN_IP=10.0.0.2/24 UFW_ALLOW_MINECRAFT=false UFW_ALLOW_WG1=false K3S_AUDIT_LOG="${AUDIT:-false}" ENV_DIR="$G/envs/fake" REPO_ROOT="$G/repo" HOME="$G/home"
    [[ -z "${OUTSIDE:-}" ]] || source "$OUTSIDE"
    source "$6"; echo REPORTED-AS-FINISHED' "$REPO/tools/provision-common.sh" "$WORK/tailnet-ssh.sh" "$WORK/bm-functions.sh" \
    "$WORK/tailnet-api.sh" "$WORK/steps-bm.sh" "$WORK/bm-rerun.sh" 2>&1)" || rc=$?
}
# The run ended well, and the server is known by <address>: in the kubeconfig, and in its k3s config when it is a Tailscale address.
bm_done() {
  [[ "$rc" == 0 && "$out" == *REPORTED-AS-FINISHED* ]] || return 1
  if $w; then grep -q -- '--node-external-ip 192.0.2.10"' "$g/agent" && [[ ! -e "$g/envs/fake/kubeconfig.yaml" ]]; return; fi
  k3s_names $PUBLIC || return 1
  [[ "$(cat "$g/envs/fake/kubeconfig.yaml")" == "server: https://$1:6443"$'\n'"# from 4711" ]] && { [[ "$1" != 100.* ]] || k3s_names "$1"; }
}
unfinished() { tailnet "$@"; echo "d2 $NEW" > "$g/joins"; server 4711 half; answers 4711 $PUBLIC; answers 4711 fake.example.com; } # cloud: reruns
bm_reruns() { # <worker mode>
  local w="$1" TS=100.64.0.1 NEW=100.64.0.2 OLD=100.64.0.9 PUBLIC=192.0.2.10 what="bare metal, worker $1" as
  for as in root admin; do
    unfinished "d1 $TS"; answers 4711 $TS; [[ $as == root ]] || : > "$g/server/4711/no-root"; bm_rerun "$w"
    check "$what, unfinished, its own device is found ($as): it stays, no key, the firewall is on" [ "$(bm_done $TS && walled && kept_devices && echo yes)" = yes ]
    unfinished "d1 $TS"; answers 4711 $TS; [[ $as == root ]] || : > "$g/server/4711/no-root"; : > "$g/no-list"; bm_rerun "$w"
    check "$what, unfinished, its own device was not found by name ($as): it stays all the same" [ "$(bm_done $TS && walled && kept_devices && echo yes)" = yes ]
  done
  unfinished "d0 $OLD" "d1 $TS"; answers 4711 $TS; server 1000 marker; answers 1000 $OLD; bm_rerun "$w"
  check "$what, unfinished, another server that is alive has its name: named with its address, nothing is deleted" [ "$(kept_devices && names_d0 && walled && echo yes)" = yes ]
  check "$what, unfinished, another server that is alive has its name: the later steps go to the right one" [ "$(bm_done $TS && nothing_else_at $OLD && echo yes)" = yes ]
  unfinished "d1 $TS"; echo $TS > "$g/server/4711/ts"; bm_rerun "$w"
  check "$what, unfinished, no login over Tailscale from here: the firewall stays off, and it says why" [ "$(kept_devices && bm_done fake.example.com && open && contains "$out" "NOT enabling UFW: it closes the public SSH" && echo yes)" = yes ]
  unfinished "d1 $TS"; server 1000 marker; answers 1000 $TS; echo $TS > "$g/server/4711/ts"
  echo 2 > "$g/at/$TS.shut"; bm_rerun "$w" # silent while the address for SSH is chosen, there only for the login check
  check "$what, unfinished, another server answers on its address: the firewall stays off" [ "$(bm_done fake.example.com && open && echo yes)" = yes ]
  unfinished "d1 $TS"; echo $TS > "$g/server/4711/ts"; touch "$g/server/4711/ufw" "$g/server/4711/ufw-open"; bm_rerun "$w"
  check "$what, unfinished, no login over Tailscale from here, the firewall is on already: it stays on" [ "$(walled && lacks "$out" "NOT enabling UFW" && echo yes)" = yes ]
  unfinished "d0 $OLD"; bm_rerun "$w"; cp "$g/server/4711/postinstall.sh" "$WORK/postinstall-$PART"
  check "$what, unfinished, only an earlier server's device has the name: the server logs in anew" [ "$(bm_done $NEW && open && called "deleted d0" && called minted && echo yes)" = yes ]
  unfinished; bm_rerun "$w"
  check "$what, unfinished, no device: the server logs in anew, though step 11 is marked" [ "$(bm_done $NEW && open && called minted && echo yes)" = yes ]
  check "$what, unfinished, only an earlier server's device has the name: its address is not in the setup" bash -c '[[ -s "$1" ]] && ! grep -qF "$2" "$1"' _ "$WORK/postinstall-$PART" "$OLD"
  lost_login "$what" "bm_rerun $w"
  unguarded "$what" "bm_rerun $w"
  unfinished "d0 $OLD"; echo $TS > "$g/server/4711/ts"; bm_rerun "$w"
  check "$what, unfinished, its device was deleted and it still says it is logged in: stops, says what to do, touches nothing" [ "$(stops "sudo tailscale logout" && left_alone && echo yes)" = yes ]
  deleted_device "$what" "bm_rerun $w"
  unfinished "d1 $TS"; answers 4711 $TS; : > "$g/server/4711/ts-down"; bm_rerun "$w"
  check "$what, unfinished, the server cannot tell: stops, says what to do, touches nothing" [ "$(stops "Nobody can tell whether" && left_alone && echo yes)" = yes ]
  unfinished "d1 $TS"; answers 4711 $TS; touch "$g/server/4711/steps/15-ufw-enable"; bm_rerun "$w"
  check "$what, unfinished, an earlier run left the firewall off: it is switched on now" [ "$(bm_done $TS && walled && echo yes)" = yes ]
  tailnet; server 4711; answers 4711 $PUBLIC; bm_rerun "$w"
  check "$what, a server that did not join the tailnet: the last lines say that the firewall is off, and what to do" [ "$(open && advises "$w" && echo yes)" = yes ]
  configs "$what" "bm_rerun $w" "$w"
  later_failure "$what" "bm_rerun $w" "$w"
  unfinished "d0 $OLD"; : > "$g/server/4711/no-root"; NO_DNS=1 bm_rerun "$w"
  check "$what, admin only and no DNS: the line in /etc/hosts goes at the end, and the notice comes too" \
    [ "$(open && [[ "$(grep -A99 "^admin@.* ufw status" "$g/calls" | grep -c "^here: sudo sed")" == 0 ]] && called 'here: sudo sed -i /^192.0.2.10 fake.example.com$/d /etc/hosts' && echo yes)" = yes ]
}
bm_namesakes() { # <worker mode>: another server that is alive and finished has the name; each way to start the provisioner
  local w="$1" TS=100.64.0.1 NEW=100.64.0.2 OLD=100.64.0.9 PUBLIC=192.0.2.10 PHASE what
  # Nothing about the state of the intended server is asked there.
  not_asked() { [[ -z "$(grep "@$OLD " "$g/calls" | grep -E "infra-postinstall|nodeport-guard|ufw|k3s|agent")" ]]; }
  # The first choice of the address goes by the name. In the automatic way the other server is silent then.
  namesake() { server 1000 marker; answers 1000 $OLD; [[ -n "$PHASE" ]] || echo 2 > "$g/at/$OLD.shut"; }
  # The run ended well, at that address. Only the automatic way fetches the kubeconfig or joins the worker.
  reached() {
    if [[ -z "$PHASE" ]]; then bm_done "$([[ "$1" == "$PUBLIC" ]] && echo fake.example.com || echo "$1")"
    else [[ "$rc" == 0 && "$out" == *REPORTED-AS-FINISHED* ]] && grep -q "^admin@$1 .*ufw status" "$g/calls"; fi
  }
  for PHASE in "" --run-followup --run-installimage; do
    what="bare metal, worker $w, ${PHASE:-automatic}"
    unfinished "d0 $OLD"; namesake; bm_rerun "$w"
    check "$what, unfinished, a finished server has its name: stops, that one keeps its device and is not asked" [ "$(refused "connected device with the name" && there d0 && not_asked && echo yes)" = yes ]
    sed -i.old 's/$/ other.example.com/' "$g/devices"; bm_rerun "$w"
    check "$what, the same, once that server has another name: the intended one gets its postinstall, the other is not asked" \
      [ "$(ran root@$PUBLIC && reached $NEW && open && there d0 && not_asked && echo yes)" = yes ]
    namesakes "$what, unfinished" "bm_rerun $w"
    # The API is out of order until the postinstall runs: the list and the key. Without a tag a missing key is no error.
    unfinished "d0 $OLD"; namesake; rm "$g/joins"; echo until-setup | tee "$g/no-list" > "$g/no-key"; TAG="" bm_rerun "$w"
    check "$what, the API does not answer, and another server has the name: stops, the other server is not asked" \
      [ "$(refused "The list of tailnet devices cannot be read" && there d0 && not_asked && echo yes)" = yes ]
    unfinished "d0 $OLD"; namesake; rm "$g/joins"; echo until-setup | tee "$g/no-token" > "$g/no-key"; TAG="" bm_rerun "$w"
    check "$what, no API token until the postinstall, and another server has the name: goes on over the public address, the other is not asked" \
      [ "$(ran root@$PUBLIC && reached $PUBLIC && open && there d0 && not_asked && echo yes)" = yes ]
    tailnet "d0 $OLD"; server 4711 marker; rm "$g/server/4711/ufw"; answers 4711 $PUBLIC; answers 4711 $TS; namesake; bm_rerun "$w"
    check "$what, finished with the firewall off, a finished server has its name: goes on at its own Tailscale address" [ "$(reached $TS && left_alone && not_asked && open && echo yes)" = yes ]
    rm "${g:?}/at/$TS"; : > "$g/calls"; [[ -n "$PHASE" ]] || echo 2 > "$g/at/$OLD.shut"; bm_rerun "$w"
    check "$what, the same, no login over Tailscale from here: stays at the public address" [ "$(reached $PUBLIC && left_alone && not_asked && open && echo yes)" = yes ]
    tailnet "d1 $TS"; server 4711 marker; answers 4711 $PUBLIC; answers 4711 $TS; bm_rerun "$w"
    check "$what, finished, public SSH closed: gets through over Tailscale" [ "$(reached $TS && left_alone && walled && echo yes)" = yes ]
  done
  PHASE=--run-installimage what="bare metal, worker $w, installimage"
  tailnet "d0 $OLD"; echo "d2 $NEW" > "$g/joins"; server 4711; : > "$g/server/4711/rescue"; answers 4711 $PUBLIC; answers 4711 fake.example.com; namesake; bm_rerun "$w"
  check "$what, a finished server has its name: stops after the installation, that one keeps its device" [ "$([[ ! -e "$g/server/4711/rescue" ]] && refused "connected device with the name" && there d0 && not_asked && echo yes)" = yes ]
  sed -i.old 's/$/ other.example.com/' "$g/devices"; PHASE="" bm_rerun "$w"
  check "$what, once that server has another name: the run that the message advises gives the fresh system its postinstall" [ "$([[ ! -e "$g/server/4711/rescue" ]] && ran root@$PUBLIC && reached $NEW && walled && not_asked && echo yes)" = yes ]
  tailnet "d0 $OLD"; server 4711; : > "$g/server/4711/rescue"; : > "$g/server/4711/locks"; answers 4711 $PUBLIC; answers 4711 fake.example.com; namesake; bm_rerun "$w"
  check "$what, a finished server has its name, the fresh system lets nobody in: stops, and does not ask that one" [ "$(stops "Cannot SSH as admin@fake.example.com" && not_asked && echo yes)" = yes ]
}
bm_lookup() { # a server is looked up by its name only while one device has it
  look() { rc=0; out="$(G="$g" bash -euo pipefail -c 'source "$1"; source "$2"; dbg() { :; }; ok() { :; }; warn() { echo "WARN $*"; }
    detect_tailscale_ip fake.example.com || echo "none:$TAILSCALE_IP"; echo "found:$TAILSCALE_IP"' _ "$WORK/bm-functions.sh" "$WORK/tailnet-api.sh" 2>&1)" || rc=$?; }
  tailnet "d1 100.64.0.1"; look; check "bare metal, one device has the name: its address is found" [ "$out" = "found:100.64.0.1" ]
  tailnet "d0 100.64.0.9" "d1 100.64.0.1"; look
  check "bare metal, two devices have the name: neither is taken, both are named" [ "$(contains "$out" "(100.64.0.9, 100.64.0.1): none is taken" && contains "$out" "none:" && [[ "$out" == *$'\n'"found:" ]] && echo yes)" = yes ]
}
free_name() { # provision::tailscale_free_name alone: what the tailnet can answer
  local OLD=100.64.0.9 state list
  free() { rc=0; : > "$g/calls"; rm -f "$g/slept"; out="$(G="$g" bash -euo pipefail -c 'source "$1"; source "$2"; source "$3"; ok() { :; }; info() { :; }; warn() { echo "WARN $*"; }
    sleep() { echo "$1" >> "$G/slept"; }; jq() { command jq "$@" && [[ "$1" != -r || ! -e "$G/jq-fails" ]]; }
    provision::tailscale_free_name fake.example.com || exit 1; echo "free:$PROVISION_TAILSCALE_NAME_FREE"' _ "$REPO/tools/provision-common.sh" "$WORK/bm-functions.sh" "$WORK/tailnet-api.sh" 2>&1)" || rc=$?; }
  held() { [[ "$rc" == 1 ]] && contains "$out" "$1" && ! grep -q "^deleted" "$g/calls"; }
  tailnet "d0 $OLD" "d3 100.64.0.8" "d4 100.64.0.7 other.example.com"; free
  check "a name to make free, two devices not connected: both are deleted, the one with another name is not, and nothing waits" \
    [ "$([[ "$out" == *"free:true" && "$(slept)" == 0 && "$(grep -c "^api GET" "$g/calls")" == 1 && "$(grep "^deleted" "$g/calls" | tr '\n' ' ')" == "deleted d0 deleted d3 " ]] && echo yes)" = yes ]
  tailnet "d4 100.64.0.7 other.example.com"; echo "d4 true" > "$g/state"; free
  check "a name to make free, no device has it: nothing is deleted, nothing waits" [ "$([[ "$out" == "free:true" && "$(slept)" == 0 ]] && ! grep -q "^deleted" "$g/calls" && echo yes)" = yes ]
  for state in true missing null '"false"' 0; do
    tailnet "d3 100.64.0.8" "d0 $OLD"; echo "d0 $state" > "$g/state"; free
    check "a name to make free, connectedToControl is $state: nothing is deleted, after 2 minutes" [ "$(held "d0 (fd7a::1, $OLD)" && [[ "$(slept)" == 120 ]] && echo yes)" = yes ]
  done
  for list in "" "no JSON" "{}" "[]" '{"devices":null}' '{"devices":{}}' '{"devices":["d0"]}' '{"message":"no access"}' \
    '{"devices":[{"hostname":"fake.example.com","connectedToControl":false}]}' '{"devices":[{}]}' '{"devices":[{"hostname":null,"id":7}]}' \
    '{"devices":[{"id":"d5","hostname":"other.example.com"},{"addresses":["100.64.0.9"]}]}' \
    '{"devices":[{"id":"d 0","hostname":"fake.example.com","connectedToControl":false}]}' \
    '{"devices":[{"hostname":"","connectedToControl":false}]}' '{"devices":[{"hostname":"","id":"d0\n"}]}' \
    '{"devices":[{"id":"d0\n","hostname":"fake.example.com","connectedToControl":false}]}' \
    '{"devices":[{"id":"d0?x","hostname":"fake.example.com","connectedToControl":false}]}'; do
    tailnet "d0 $OLD"; printf '%s' "$list" > "$g/list"; free
    check "a name to make free, the answer is '$list': not taken for an empty list" [ "$(held "The list of tailnet devices cannot be read" && echo yes)" = yes ]
  done
  check "a name to make free, the list cannot be read: the message claims no more than is true" \
    [ "$(contains "$out" "The postinstall did not start, and no device was deleted." && lacks "$out" "nothing was changed" && echo yes)" = yes ]
  tailnet "d0 $OLD"; : > "$g/jq-fails"; free
  check "a name to make free, jq fails after its output: not taken for the list, nothing is deleted" [ "$(held "The list of tailnet devices cannot be read" && echo yes)" = yes ]
  for list in '[{}]' '[null, 5]' '{}' '"100.64.0.9"' 5 null; do
    tailnet "d0 $OLD"; printf '{"devices":[{"id":"d0","hostname":"fake.example.com","connectedToControl":false,"addresses":%s}]}' "$list" > "$g/list"; free
    check "a name to make free, a device that is not connected has the addresses $list: deleted" [ "$([[ "$out" == *"free:true" ]] && called "deleted d0" && echo yes)" = yes ]
    sed -i.old 's/false/true/' "$g/list"; free
    check "a name to make free, a connected device has the addresses $list: named, nothing is deleted" [ "$(held "connected device with the name fake.example.com already" && contains "$out" "  d0 (" && echo yes)" = yes ]
  done
  for list in '100.64.0.9)\nfalse d9 (' '100.64.0.9\nfalse d9' '100.64.0.9\n' 'false d9'; do
    tailnet "d0 $OLD"; printf '{"devices":[{"id":"d0","hostname":"fake.example.com","connectedToControl":false,"addresses":["%s","fd7a::1"]}]}' "$list" > "$g/list"; free
    check "a name to make free, a device has the address '$list': no id is read from it, the one device is deleted" \
      [ "$([[ "$out" == *"free:true" && "$(grep "^deleted" "$g/calls")" == "deleted d0" ]] && echo yes)" = yes ]
  done
  tailnet; echo '{"devices":[{"id":"d5","hostname":"","connectedToControl":false}]}' > "$g/list"; free
  check "a name to make free, a device with an empty hostname and an id: counts as another one" [ "$rc:$out:$(grep -c "^deleted" "$g/calls")" = "0:free:true:0" ]
  tailnet; echo '{"devices":[{"id":"d5"},{"hostname":"other.example.com"}]}' > "$g/list"; free
  check "a name to make free, a device without a hostname and one with another name and no id: neither stops the run or is deleted" [ "$rc:$out:$(grep -c "^deleted" "$g/calls")" = "0:free:true:0" ]
  tailnet "d0 $OLD"; echo 2 > "$g/no-list"; free
  check "a name to make free, the list cannot be read twice, then it can: goes on" [ "$([[ "$out" == *"free:true" ]] && called "deleted d0" && echo yes)" = yes ]
  tailnet "d0 $OLD"; : > "$g/no-token"; free
  check "a name to make free, no API token: goes on without a question, and the name does not count as free" [ "$rc:$out:$(cat "$g/calls")" = "0:free:false:" ]
}
nothing_left() { # <process group>: pgrep could look, and found no process in it
  local status=0
  [[ "$1" =~ ^[1-9][0-9]*$ ]] || { echo "no process group to look for: '$1'" >&2; return 1; }
  pgrep -g "$1" >/dev/null || status=$?
  [[ $status == 0 || $status == 1 ]] || echo "pgrep could not look for processes: exit status $status" >&2
  [[ $status == 1 ]]
}
# Ctrl-C while a function runs whose output goes to /dev/null. Here every function of the provisioner is the shipped one, and
# only the programs that they start are stand-ins, found on PATH: a signal that a stand-in function sends arrives elsewhere.
OUT="$WORK/outside"; mkdir -p "$OUT/bin" "$OUT/tools" "$OUT/timeout"
for f in bash cat grep sed awk tr jq yq perl ps pgrep mktemp head tail cut wc ln rm mv cp mkdir touch chmod dirname basename date sort uniq tee env id uname find cksum readlink; do
  ln -s "$(command -v "$f")" "$OUT/tools/$f"
done
# No timeout there, as on macOS: with_deadline takes perl then. $OUT/timeout has the one of this computer, if any.
f="$(command -v timeout || command -v gtimeout || true)"; [[ -z "$f" ]] || ln -s "$f" "$OUT/timeout/timeout"
cat > "$OUT/interrupt.sh" <<'INTERRUPT'
# $G/interrupt: "<n> <program>"; Ctrl-C at the n-th start of it once server 4711 has completed its postinstall. The signal
# goes to the group of the run ($RUN), and to this program, which timeout puts in another group. $G/falls-silent: nobody can
# log in there any more from then on.
interrupt() { # <program>
  local n what
  [[ -e "$G/server/4711/marker" && -e "$G/interrupt" ]] && read -r n what < "$G/interrupt" && [[ "$what" == "$1" ]] || return 0
  [[ "$n" == 1 ]] || { echo "$((n - 1)) $what" > "$G/interrupt"; return 0; }
  rm "$G/interrupt"; echo SIGNAL >> "$G/calls"; [[ ! -e "$G/falls-silent" ]] || : > "$G/server/4711/locked"
  kill -INT "-$RUN"; kill -INT $$
}
INTERRUPT
# The question of wait_for_ssh_user, without the options that the other questions have.
cat > "$OUT/bin/ssh" <<'PROGRAM'
#!/bin/bash
source "$OUT/interrupt.sh"; source "$OUT/../tailnet-ssh.sh"
case "$*" in *" admin@192.0.2.20 "*node-token) echo token; exit ;; esac # the master
case "$*" in *ConnectTimeout=5*|*PreferredAuthentications*) ;; *" admin@"*" true") interrupt ssh ;; esac
ssh "$@"
PROGRAM
# The reading of a credential file ends in provision::trim, which is this awk program. Every other awk is the real one.
cat > "$OUT/bin/awk" <<'PROGRAM'
#!/bin/bash
[[ "$*" != *'$1 = $1; print'* ]] || { source "$OUT/interrupt.sh"; interrupt trim; }
exec "$OUT/tools/awk" "$@"
PROGRAM
cat > "$OUT/bin/curl" <<'PROGRAM'
#!/bin/bash
source "$OUT/../tailnet-api.sh"; method=GET path=""
while [[ $# -gt 0 ]]; do case "$1" in -X) method="$2"; shift ;; https://api.tailscale.com/api/v2/*) path="${1#*/api/v2}" ;; esac; shift; done
case "$method $path" in
  "GET /tailnet") echo '{"name":"-"}' ;;
  "POST "*/keys) echo minted >> "$G/calls"; echo '{"key":"key"}' ;;
  "GET "*/devices|"DELETE /device/"*) tailscale::api "$method" "$path" || { echo; echo 500; exit; } ;;
  *) echo '{}' ;;
esac
echo 200
PROGRAM
# The notice's own limit of 30 seconds stays.
printf '#!/bin/bash\n[[ "$1" != 30 ]] || exec /bin/sleep 30\n' > "$OUT/bin/sleep"
printf '#!/bin/bash\n[[ "$1" != tee ]] || cat >/dev/null\n' > "$OUT/bin/sudo"
for f in kubectl ssh-keygen host getent dig ping; do printf '#!/bin/bash\n' > "$OUT/bin/$f"; done
chmod +x "$OUT/bin/"*
for f in bm cloud; do
  { cat <<'SHIPPED'
unset -f ssh sleep kubectl ssh-keygen host getent dig ping sudo ctrl_c with_deadline info ok || true
export G OUT RUN=$$ PATH="$OUT/bin:$OUT/tools${DEADLINE:+:$OUT/$DEADLINE}"
DEBUG=false RED="" GREEN="" YELLOW="" BLUE="" NC="" ENV_ROOT="$G/envs"
[[ ! -e "$G/to-a-file" ]] || exec 2> "$G/stderr"
SHIPPED
    functions "$([[ $f == bm ]] && echo "$BM" || echo "$CLOUD")" \
      "(tailscale::(api|read_api_token|validate_api_key|get_tailnet|create_authkey|server_authkey)(__impl)?|info|ok|warn|err|dbg|with_deadline)"
  } > "$OUT/$f.sh"
done
check "the shipped functions are cut out (sanity)" bash -c 'for f in "$1" "$2"; do bash -n "$f" && grep -q "provision::trim)$" "$f" && grep -q "curl -sS" "$f" || exit 1; done
  grep -q "^function with_deadline" "$1" && grep -q "perl -e .alarm shift" "$1" && ! PATH="$3/bin:$3/tools" command -v timeout gtimeout' _ "$OUT/bm.sh" "$OUT/cloud.sh" "$OUT"
redirected() { # <bm|cloud> <worker mode>
  local TS=100.64.0.1 NEW=100.64.0.2 PUBLIC=192.0.2.10 run=rerun what="cloud" off="[warn] NOT FINISHED: the firewall (UFW) of fake.example.com is OFF."
  local silent n deadline deadlines=perl reads=1
  [[ "$1" == cloud ]] || { run=bm_rerun what="bare metal"; [[ ! -e "$OUT/timeout/timeout" ]] || deadlines="perl timeout"; }
  [[ "$1" == cloud ]] || reads=2
  ! $2 || reads=$((reads + 1))
  what="$what, worker $2, Ctrl-C"
  # shellcheck disable=SC2097,SC2098  # OUT is the same in the run
  outside() { # <"n program"> [silent] [with: perl|timeout] [file]: a server that logs in anew, so its firewall stays off
    unfinished; mkdir -p "$g/envs/shared/secrets.plain"; echo dummy > "$g/envs/shared/secrets.plain/tailscale-api-key.txt"
    echo "$1" > "$g/interrupt"; [[ "${2:-}" != silent ]] || : > "$g/falls-silent"; [[ -z "${4:-}" ]] || : > "$g/to-a-file"
    OUT="$OUT" DEADLINE="$([[ "${3:-}" != timeout ]] || echo timeout)" OUTSIDE="$OUT/$platform.sh" TOKEN="" $run "$worker"
  }
  look() { notice_ends && contains "$out" "Look on the server: sudo ufw status." && lacks "$out" "Do not switch it on"; }
  ended() { # [silent]: the notice, once and last, with the exit status of Ctrl-C
    called SIGNAL && [[ "$rc" == 130 && "$out" != *REPORTED* ]] || return 1
    if [[ "${1:-}" == silent ]]; then contains "$out" "[warn] NOT CHECKED: " && look; else contains "$out" "$off" && by_hand; fi
  }
  local platform="$1" worker="$2"
  outside "0 nothing"
  check "${what%, Ctrl-C}, every function the shipped one and no Ctrl-C: the run goes to its end, with the notice (sanity)" \
    [ "$([[ "$rc" == 0 && "$out" == *REPORTED-AS-FINISHED* ]] && notice_ends && contains "$out" "$off" && echo yes)" = yes ]
  for silent in "" silent; do
    for deadline in $deadlines; do
      outside "1 ssh" "$silent" "$deadline"
      check "$what while it waits for the login of admin ($deadline), the firewall is ${silent:-off}: exit status 130, the notice once" \
        [ "$(ended "$silent" && { [[ -n "$silent" ]] || asked_at $NEW; } && echo yes)" = yes ]
    done
    # Every reading of the API token after the postinstall. A worker reads it once more, for the address of its master.
    for n in 1 2 3 4 5; do
      outside "$n trim" "$silent"; called SIGNAL || break
      check "$what while it reads the API token, time $n after the postinstall, the firewall is ${silent:-off}: exit status 130, the notice once" \
        [ "$(ended "$silent" && echo yes)" = yes ]
    done
    check "$what while it reads the API token: there are $reads such times (sanity)" [ "$((n - 1))" = "$reads" ]
  done
  outside "1 trim" "" perl file
  check "$what while it reads the API token, stderr goes to a file: the notice is in the file, once" \
    [ "$([[ "$out" != *"NOT FINISHED"* ]] && out="$(cat "$g/stderr")" && ended && echo yes)" = yes ]
}
# provision::notice_at_exit alone: how a script can end.
endings() {
  local how want what
  mkdir -p "$WORK/quick"; printf '#!/bin/sh\n[ "$1" != 30 ] || exec /bin/sleep 1\nexec /bin/sleep "$1"\n' > "$WORK/quick/sleep"; chmod +x "$WORK/quick/sleep"
  ending() { # <text of the script after the notice was asked for> [text before it] [what the server answers]
    rc=0; out="$(PATH="$WORK/quick:$PATH" own_group "source \"\$1\"; far() { ${3:-echo Status: inactive}; }
      ${2:-}
      provision::notice_at_exit fake.example.com '' false far admin@192.0.2.10
      $1" "$REPO/tools/provision-common.sh" 2>&1)" || rc=$?
  }
  while IFS='|' read -r want how what; do
    ending "$how"; check "the notice at the end, $what: once, last, exit status $want" [ "$(notice_ends && echo "$rc")" = "$want" ]
    ending "$how" "trap 'echo EARLIER \$?; false' EXIT"
    check "the notice at the end, $what, with an EXIT trap from before: both, the notice last, exit status $want" \
      [ "$(notice_ends && [[ "$(grep -c '^EARLIER ' <<<"$out")" == 1 ]] && echo "$rc")" = "$want" ]
  done <<'ENDINGS'
0|:|no error
7|exit 7|exit
3|(exit 3); echo WENT-ON|set -e
0|if (exit 4); then :; fi; x="$(echo; exit 0)"|subshells that end before it
130|kill -INT $$; echo WENT-ON|Ctrl-C
7|provision::notice_at_exit fake.example.com '' true far admin@192.0.2.11; exit 7|asked for twice
130|f() { /bin/sh -c 'kill -INT 0'; }; f 2>/dev/null; echo WENT-ON|Ctrl-C in a function without stderr
130|f() { provision::notice_at_exit fake.example.com '' false far admin@192.0.2.11; /bin/sh -c 'kill -INT 0'; }; f 2>/dev/null; echo WENT-ON|Ctrl-C in a function without stderr that asks for it again
ENDINGS
  # Ctrl-C in a function without output, and what else holds or needs the stderr of the run.
  local cut="f() { /bin/sh -c 'kill -INT 0'; }; f >/dev/null 2>&1; echo WENT-ON"
  ending "$cut" "trap 'echo EARLIER \$? >&2' EXIT"
  check "the notice at the end, Ctrl-C in a function without output: the EXIT trap from before has its stderr back" \
    [ "$(notice_ends && contains "$out" "EARLIER 130" && echo "$rc")" = 130 ]
  ending "$cut" "exec 2>'$WORK/ending.stderr'"
  check "the notice at the end, Ctrl-C in a function without output, stderr is a file: it is there, once" \
    [ "$([[ -z "$out" ]] && out="$(cat "$WORK/ending.stderr")" && notice_ends && echo "$rc")" = 130 ]
  ending "exit 7" "ulimit -n 100"
  check "the notice at the end, stderr cannot be kept: the run goes on, and the notice comes" [ "$(notice_ends && echo "$rc")" = 7 ]
  SECONDS=0; ending "exit 7" "" "(exec /bin/sleep 8 >/dev/null 2>&1 </dev/null) & echo Status: inactive"
  check "the notice at the end, a program that it started stays: whoever reads the output does not wait for it" \
    [ "$(notice_ends && [[ $SECONDS -lt 6 ]] && echo "$rc")" = 7 ]
  if [[ -e "$OUT/timeout/timeout" ]]; then
    functions "$BM" with_deadline > "$WORK/with-deadline.sh"; SECONDS=0
    ending "(/bin/sleep 1; kill -TERM \$\$) >/dev/null 2>&1 & with_deadline 30 /bin/sleep 8 >/dev/null 2>&1" "PATH='$OUT/tools:$OUT/timeout'; source '$WORK/with-deadline.sh'"
    check "a run that is killed while timeout runs: whoever reads the output does not wait for timeout" [ "$([[ $SECONDS -lt 6 ]] && echo "$rc")" = 143 ]
  else
    echo "skip  no timeout here: what it holds open after a run that is killed"
  fi
  ending "exit 7" "PROVISION_POSTINSTALL_STATE=complete"; what="$(sed -n 's/^.warn.  *\(sudo tailscale up .*\)$/\1/p' <<<"$out")"
  check "\"Firewall off\" in the skill has the tailscale up command of the notice" bash -c '[[ -n "$1" ]] && grep -qF -- "\`$1 --advertise-tags=<TAILSCALE_TAG>\`" "$2"' _ \
    "${what/fake.example.com/<HOSTNAME>}" "$REPO/.claude/skills/provision/SKILL.md"
  ending "exit 7" "trap 'echo EARLIER \$?' EXIT"; check "the notice at the end: the EXIT trap from before sees the exit status" contains "$out" "EARLIER 7"
  ending "exit 7" "" "echo Status: active"; check "the notice at the end, the firewall is on: no word, exit status 7" [ "$rc:$out" = "7:" ]
  ending "exit 7" "" "echo Status: active; return 255"
  check "the notice at the end, 'active' from a login that ended with an error: NOT CHECKED" [ "$(notice_ends && contains "$out" "NOT CHECKED" && echo "$rc")" = 7 ]
  ending "exit 7" "" "echo Status: inactive; return 255"
  check "the notice at the end, 'inactive' from a login that ended with an error: NOT FINISHED" [ "$(notice_ends && contains "$out" "NOT FINISHED" && echo "$rc")" = 7 ]
  check "the notice while the postinstall is not complete, and \"Firewall off\", name the saved postinstall where the provisioners put it" [ "$(
    for how in "$out" "$(cat "$REPO/.claude/skills/provision/SKILL.md")"; do contains "$how" "sudo bash /root/postinstall.sh" && contains "$how" "/tmp/postinstall.sh" || exit; done
    grep -q '"cat >/root/postinstall.sh ' "$CLOUD" && grep -q '"cat >/root/postinstall.sh ' "$BM" && grep -q '"cat >/tmp/postinstall.sh ' "$BM" && echo yes)" = yes ]
  ending "provision::notice_at_exit fake.example.com '' false far admin@192.0.2.11; exit 7" "" '[[ "$1" != admin@192.0.2.11 ]] || echo Status: active'
  check "the notice at the end, asked for twice: the later address is asked" [ "$rc:$out" = "7:" ]
  for how in "exit 7" "kill -INT \$\$; echo WENT-ON"; do
    # Ctrl-C goes to every process of the group; here the script has one of its own.
    ending "echo GROUP \$\$; $how" "" "kill -INT 0; /bin/sleep 0.3; echo Status: inactive"
    check "the notice at the end, Ctrl-C while it asks ($how): it comes all the same, and no process is left" \
      [ "$(notice_ends && contains "$out" "NOT FINISHED" && nothing_left "$(sed -n 's/^GROUP //p' <<<"$out")" && echo "$rc")" = "$([[ "$how" == exit* ]] && echo 7 || echo 130)" ]
  done
  perl -e 'setpgrp(0, 0); exec "/bin/sleep", "20"' & what=$!
  for how in 1 2 3 4 5 6 7 8 9 10; do [[ "$(ps -o command= -p "$what")" != /bin/sleep* ]] || break; /bin/sleep 0.1; done
  check "the check for processes that are left: finds one, and fails when pgrep does or there is no group (sanity)" \
    [ "$(! nothing_left "$what" && ! (pgrep() { return 3; }; nothing_left "$what") 2>/dev/null && ! nothing_left "" 2>/dev/null && echo yes)" = yes ]
  kill "$what"; wait "$what" 2>/dev/null || true
  for what in "" unknown incomplete complete unguarded older; do
    for how in "echo Status: inactive" "return 255"; do
      ending "exit 7" "PROVISION_POSTINSTALL_STATE=$what" "$how"
      case "$what:$how" in
        complete:echo*|unguarded:echo*|older:echo*) want=by_hand ;;
        complete:*|unguarded:*|older:*) want=look ;;
        *) want=not_by_hand ;;
      esac
      look() { notice_ends && contains "$out" "Look on the server: sudo ufw status." && lacks "$out" "Do not switch it on"; }
      check "the notice at the end, the postinstall is '$what', the server says '$how': $want" [ "$($want && echo "$rc")" = 7 ]
    done
  done
  for how in "complete 255 complete" "older 255 older" "complete 3 incomplete" "complete 4 unguarded" "incomplete 0 complete" ":255 unknown"; do
    read -r what want how <<<"${how/#:/- }"
    what="${what#-}"; check "the state '$what', then the server answers $want: $how" [ "$(CODE="$want" WHAT="$what" bash -c 'source "$1"; PROVISION_POSTINSTALL_STATE="$WHAT"; ssh() { return "$CODE"; }; sleep() { :; }
      provision::require_postinstall h ssh >/dev/null 2>&1; echo "$PROVISION_POSTINSTALL_STATE"' _ "$REPO/tools/provision-common.sh")" = "$how" ]
  done
  check "the server answers 'unguarded' once, and then not at all: unguarded" [ "$(bash -c 'source "$1"; ssh() { return "$CODE"; }; CODE=4; sleep() { CODE=255; }
    provision::require_postinstall h ssh >/dev/null 2>&1; echo "$PROVISION_POSTINSTALL_STATE"' _ "$REPO/tools/provision-common.sh")" = unguarded ]
  check "a state in the environment is not believed" [ "$(PROVISION_POSTINSTALL_STATE=complete bash -c 'source "$1"; echo "<$PROVISION_POSTINSTALL_STATE>"' _ "$REPO/tools/provision-common.sh")" = "<>" ]
  SECONDS=0; ending "exit 7" "" "exec /bin/sleep 20"
  check "the notice at the end, the server never answers: NOT CHECKED, and it does not wait for it" [ "$(notice_ends && contains "$out" "NOT CHECKED" && [[ $SECONDS -lt 15 ]] && echo "$rc")" = 7 ]
}
parts states "reports bm" "reports cloud" "reports tenant" rest kubeconfigs "reruns false" "reruns true" "bm_reruns false" "bm_reruns true" "bm_namesakes false" "bm_namesakes true" "cloud_interrupted false" "cloud_interrupted true" "bm_interrupted false" "bm_interrupted true" "redirected bm false" "redirected bm true" "redirected cloud false" "redirected cloud true" bm_lookup free_name endings

# Bare metal: SSH answers, but nobody can log in. That says nothing about the server.
awk '/^    if \[\[ -z "\$\{ACTIVE_SSH_PORT\}" \]\]; then$/ { held = $0; next }
  held != "" { if (/^      if \$auth_failed; then$/) { on = 1; print held } held = "" }
  on { print } on && /^    fi$/ { exit }' "$BM" > "$WORK/detect.sh"
check "the detection of a server without a login: cut out (sanity)" bash -c 'bash -n "$1" && grep -q "auth_failed" "$1"' _ "$WORK/detect.sh"
for ip in 100.100.0.9 ""; do
  rc=0; out="$(TAILSCALE_IP="$ip" bash -euo pipefail -c '
    ssh() { return 255; }; info() { :; }; ok() { :; }; warn() { :; }; err() { echo "ERR $*"; }
    auth_failed=true ACTIVE_SSH_PORT="" EXTERNAL_IP=192.0.2.10 HOSTNAME=fake.example.com SSH_OPTS=(-o BatchMode=yes)
    source "$1"; echo WENT-ON' _ "$WORK/detect.sh" 2>&1)" || rc=$?
  check "bare metal, neither root nor admin can log in (${ip:-no Tailscale address}): an error, the state is unknown" says "state is unknown"
  check "bare metal, neither root nor admin can log in (${ip:-no Tailscale address}): run it again without --wipe" says "run this again, without --wipe"
done
check "no text tells the operator to run the same command again, whatever its options were" bash -c \
  '! grep -niE "run (this|the same) (command )?again" "$@" | grep -v "without --wipe"' _ "$REPO/tools/provision-common.sh" "$BM" "$CLOUD" "$REPO/.claude/skills/provision/SKILL.md"
# Every text that names --wipe or --destroy, other than as "without --wipe". Left out: comments, the usage, the reading of
# the options and the block that asks for the confirmation. What is left was read and judged: none of these sends an
# operator to erase a server because a connection failed. A line that is not listed fails; judge it, then list it.
erasing() { # <file...>: the lines, without the white space around them
  awk 'FNR == 1 { off = 0 } /^function usage\(\)/ || (/^if \$WIPE; then$/ && !asked++) { off = 1 }
    off { if (/^(}|fi)$/) off = 0; next }
    FILENAME !~ /\.md$/ && /^ *#/ { next }
    /^ *--(wipe|destroy)\)/ { next }
    { text = $0; gsub(/`/, "", text); gsub(/without --(wipe|destroy)/, "", text) }
    text ~ /--(wipe|destroy)/ { sub(/^ +/, ""); print }' "$@"
}
cat > "$WORK/judged" <<'JUDGED'
info "--wipe flag provided. Proceeding to rescue mode activation..."
warn "Cannot establish SSH connectivity, but --wipe flag provided."
err "Then run the provisioner again, without --wipe and --confirm-server-name: --wipe erases the server."
warn "--wipe flag provided. Will activate rescue mode and reprovision the server."
ok "Remote is already in installed state; skipping --wipe"
err "Revoke it now: Tailscale admin console, Settings, Keys, key ${id}, Revoke (or DELETE https://api.tailscale.com/api/v2/tailnet/-/keys/${id} with your API key). Then --destroy the node."
err "${NODE_NAME} did not appear on the tailnet with ${TAILSCALE_TAG}; its auth key is revoked, so a retry needs --destroy first."
`--wipe`, and do not proceed with a FAIL.
5. **Reprovisioning an existing environment:** before `--wipe`, list what the server holds that
tools/provision-hetzner-baremetal.sh <env> --wipe
**WARNING:** `--wipe` is destructive — it reinstalls the OS. `tools/validate-keys.sh` prints the
tools/provision-hetzner-cloud.sh <env> --destroy            # Tear down (server + Tailscale + DNS)
Requires `envs/shared/secrets.plain/hetzner-cloud-token.txt`. **`--destroy`** removes the server,
tools/provision-hetzner-cloud.sh <env> --worker <tenant>-1 --destroy   # remove from cluster, delete
`--confirm-server-name`: `--wipe` reinstalls the server and erases it. k3s starts only while the
JUDGED
unjudged() { erasing "$@" | grep -vxFf "$WORK/judged" || true; }
check "no new text sends an operator to --wipe or --destroy" [ -z "$(unjudged "$BM" "$CLOUD" "$REPO/tools/provision-common.sh" "$REPO/.claude/skills/provision/SKILL.md" | tee /dev/stderr)" ]
{ cat "$BM"; echo '      err "Use --wipe flag to force rescue mode activation and provisioning."'; echo '  provision::error "No answer, without --wipe nothing helps: use --wipe."'; } > "$WORK/planted.sh"
check "the same: two planted messages are found, one that says 'without --wipe' among them (sanity)" [ "$(unjudged "$WORK/planted.sh" | wc -l | tr -d ' ')" = 2 ]
check "the same: usage text and the confirmation prompt are there and are not taken for messages (sanity)" \
  bash -c 'grep -q "^    err \"--wipe will reinstall the OS" "$1" && grep -q "^Usage: .*--wipe" "$1" && ! grep -qE "^(Usage|err .--wipe (will|refused))" <<< "$2"' _ "$BM" "$(erasing "$BM")"
check "the skill: the provisioner is run again without --wipe and --confirm-server-name" \
  bash -c 'tr -s "\n " " " < "$1" | grep -qF "run the provisioner again, without \`--wipe\` and \`--confirm-server-name\`"' _ "$REPO/.claude/skills/provision/SKILL.md"
for f in "$BM" "$CLOUD"; do
  check "$(basename "$f"): PUBLIC_INTERFACES is unset, then sourced, then checked" awk '
    /^ *unset / && /PUBLIC_INTERFACES/ { u = NR }
    /^ *source "\$\{?ENV_FILE/ && u { s = NR }
    /nodeport_guard_script "\$\{PUBLIC_INTERFACES:-\}" >\/dev\/null \|\| exit 1/ && s && !c { c = NR }
    END { exit !(u && s > u && c > s) }' "$f"
done

# --- 6. doctor ----------------------------------------------------------------------------------
echo "== 6. tools/doctor.sh: hosts and the audit switch"
probe() { # <file> <reboot epoch or ""> <ufw state> [rule...]: a host's answer
  local f="$1" reboot="$2" state="$3"; shift 3
  { echo "probe begin"; echo "kernel 6.8.0-1-generic"; [[ -n "$reboot" ]] && echo "reboot $reboot"
    echo "ufw $state"; [[ $# -gt 0 ]] && printf '%s\n' "Added user rules (see 'ufw status' for running firewall):" "$@"
    echo "probe end"; } > "$f"
}
hosts() { STUB_HOSTS="$WORK/hosts-$1"; mkdir -p "$STUB_HOSTS"; export STUB_HOSTS; }
doctor() { # <env> -> every host finding and k3s-server as "check|status|detail|remedy"
  STUB_LOG="$WORK/doctor.log" STUB_CONTEXT_ENV="$1" "$REPO/tools/doctor.sh" "$1" --json 2>"$WORK/doctor.err" \
    | jq -r '.checks[] | select(.check | startswith("host:") or . == "k3s-server") | "\(.check)|\(.status)|\(.detail)|\(.remedy)"'
}
line() { grep "^$1|" <<<"$2" || true; }
HTTPS="ufw allow 443/tcp comment 'https'"
MC="ufw allow 25565/tcp comment 'minecraft'"; WG1="ufw allow 81/udp comment 'wireguard-wg1'"; WG0="ufw allow 80/udp comment 'wireguard-wg0'"

hosts old
probe "$STUB_HOSTS/100.100.0.1" "$(( $(date +%s) - 3 * 86400 - 60 ))" read "$HTTPS" "$MC" "$WG0" "$WG1"
probe "$STUB_HOSTS/192.0.2.20" "" read "$HTTPS" "$WG0" "ufw allow 8181/udp" "ufw allow 25565/udp" "ufw deny 81/udp"
out="$(K3S_AUDIT_LOG=true UFW_ALLOW_WG1=true doctor fake)"
l="$(line host:server "$out")"
check "reboot pending and both rules -> WARN" contains "$l" "host:server|WARN|waits for a reboot (asked for 3 day(s) ago; runs kernel 6.8.0-1-generic)"
check "names 25565/tcp and its switch" contains "$l" "UFW allows 25565/tcp but UFW_ALLOW_MINECRAFT is not true"
check "names 81/udp and its switch (an exported switch does not count)" contains "$l" "UFW allows 81/udp but UFW_ALLOW_WG1 is not true"
check "the remedy has the command" contains "$l" "ufw delete allow 81/udp"
check "other ports and deny rules do not count; EXTERNAL_IP is the fallback" contains "$(line host:gpu-worker "$out")" "host:gpu-worker|OK|no reboot pending; no leftover firewall rules"
l="$(line host:off-worker "$out")"
check "host that does not answer -> UNKN, not checked, with the reason" bash -c '[[ "$1" == "host:off-worker|UNKN|"*"not checked"*"100.100.0.3"*"timed out"* ]]' _ "$l"
check "host without an address -> SKIP, not checked" contains "$(line host:noaddr-worker "$out")" "host:noaddr-worker|SKIP|not checked"
check "an unreachable host is tried once, not once per user" [ "$(grep -c '@100.100.0.3 ' "$WORK/doctor.log.ssh")" = 1 ]
check "ssh never asks, never hangs, never writes known_hosts" bash -c '
  ! grep -vE "BatchMode=yes.*ConnectTimeout=.*StrictHostKeyChecking=yes.*UpdateHostKeys=no" "$1"' _ "$WORK/doctor.log.ssh"
check "the remote command only reads" bash -c '
  [[ "$(grep -oE "ufw [a-z]+ ?[a-z]*" "$1" | sort -u | grep -v "^ufw \(absent\|read\|denied\|show added\)")" == "" ]] \
  && ! grep -qE "(^|[ ;])(rm|mv|cp|tee|touch|systemctl|reboot now|shutdown|apt|apt-get) |[^2]>[^&]" "$1"' _ "$WORK/doctor.log.remote"
check "the remote command parses (sh -n)" sh -n "$WORK/doctor.log.remote"
STUB_LOG="$WORK/doctor.log" STUB_CONTEXT_ENV=fake "$REPO/tools/doctor.sh" fake --strict >/dev/null 2>&1 && rc=0 || rc=$?
check "--strict: the warning counts (exit $rc)" [ "$rc" = 1 ]

hosts user; probe "$STUB_HOSTS/100.100.0.1" "" read "$HTTPS"; echo root > "$STUB_HOSTS/100.100.0.1.user"
out="$(doctor fake)"
check "admin refused: root is tried" contains "$(line host:server "$out")" "host:server|OK|"
echo ops > "$STUB_HOSTS/100.100.0.1.user"; out="$(doctor fake)"
check "every user refused -> UNKN with the reason" bash -c '[[ "$1" == "host:server|UNKN|"*"Permission denied"* ]]' _ "$(line host:server "$out")"
out="$(NODE_SSH_USER=ops doctor fake)"
check "NODE_SSH_USER overrides the user" contains "$(line host:server "$out")" "host:server|OK|"
probe "$STUB_HOSTS/198.51.100.7" "" read; out="$(NODE_SSH_HOST=198.51.100.7 doctor fake)"
check "NODE_SSH_HOST overrides the server's address" contains "$(line host:server "$out")" "host:server|OK|"

hosts states; probe "$STUB_HOSTS/100.100.0.1" "" denied; probe "$STUB_HOSTS/192.0.2.20" "" absent
out="$(doctor fake)"
check "no sudo: the firewall is reported as not checked" contains "$(line host:server "$out")" "host:server|UNKN|no reboot pending; firewall rules not checked"
check "no ufw: says so" contains "$(line host:gpu-worker "$out")" "firewall rules not checked (no ufw on this host)"
probe "$STUB_HOSTS/100.100.0.1" "$(date +%s)" denied
check "reboot pending without sudo: both are said" bash -c '[[ "$1" == *"|WARN|waits for a reboot"*"firewall rules not checked"* ]]' _ "$(line host:server "$(doctor fake)")"

hosts optin; probe "$STUB_HOSTS/100.100.1.1" "" read "$MC" "$WG1"
ENC='"server","--secrets-encryption","true"'
out="$(STUB_NODE_ARGS="[$ENC]" doctor optin)"
check "rules that env.properties asks for are fine" contains "$(line host:server "$out")" "host:server|OK|"
check "K3S_AUDIT_LOG=true without effect -> k3s-server warns" contains "$(line k3s-server "$out")" "K3S_AUDIT_LOG=true, but the API server runs without an audit log"
out="$(STUB_NODE_ARGS="[$ENC,\"--kube-apiserver-arg\",\"audit-log-path=/x\"]" doctor optin)"
check "K3S_AUDIT_LOG=true and in effect: no warning about it" bash -c '[[ -n "$1" && "$1" != *K3S_AUDIT_LOG* ]]' _ "$(line k3s-server "$out")"
hosts old
out="$(STUB_NODE_ARGS="[$ENC]" K3S_AUDIT_LOG=true doctor fake)"
check "K3S_AUDIT_LOG not set in the file (exported only): no warning about it" bash -c '[[ -n "$1" && "$1" != *K3S_AUDIT_LOG* ]]' _ "$(line k3s-server "$out")"
check "doctor made no writing call" [ ! -e "$WORK/doctor.log.writes" ]

# --- 7. shellcheck ------------------------------------------------------------------------------
echo "== 7. shellcheck"
if command -v shellcheck >/dev/null 2>&1; then
  check "generated scripts, stubs and this file" shellcheck -S warning -s bash -e SC2174 "$WORK/sshd.sh" "$WORK/audit.sh" "$WORK/guard.sh" "$HERE"/stubs/* "$WORK/guard-check.sh" "$HERE"/guard-stubs/* "$HERE/live.sh" "$HERE/run.sh"
else
  echo "skip  shellcheck not installed"
fi

echo
if (( failures > 0 )); then
  echo "$failures check(s) failed. Work dir: $WORK"
  exit 1
fi
rm -rf "$WORK"
echo "All checks passed."
