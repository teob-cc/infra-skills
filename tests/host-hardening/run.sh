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
#      and the NodePort guard: its rule, its unit, and the cases it refuses;
#   6. tools/doctor.sh: pending reboot, leftover rules, switches, unreachable hosts; only reads;
#   7. shellcheck of the generated scripts, the stubs and this file (when installed).
#
# Usage: tests/host-hardening/run.sh        (needs bash, jq, yq, ssh-keygen)
# Literal ${...} in single quotes below are code for another shell, not expansions.
# shellcheck disable=SC2016
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
for tool in jq yq ssh-keygen; do command -v "$tool" >/dev/null 2>&1 || { echo "Missing: $tool" >&2; exit 1; }; done
WORK="$(mktemp -d -t host-hardening-test-XXXX)"
mkdir -p "$WORK/home"
export HOME="$WORK/home" INFRA_ENVS_ROOT="$HERE/envs" KUBECONFIG=/dev/null PATH="$HERE/stubs:$PATH"
unset TAILSCALE_TAG TENANT UFW_ALLOW_MINECRAFT UFW_ALLOW_WG1 K3S_AUDIT_LOG NODE_SSH_USER NODE_SSH_HOST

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
    MASTER_VLAN_IP="" MASTER_PRIVATE_IP="" WORKER_MODE=false K3S_VERSION="" TAILSCALE_AUTHKEY=""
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
# The script runs against a fake root directory with a stand-in ip, nft and systemctl. The rules
# themselves need a kernel; what is checked here is their text and every case that must change nothing.
guard() { # <name> <output of ip -4 route> [ip -6 route] -> $out, $rc, files in $g
  g="$WORK/g-$1"; mkdir -p "$g/etc/systemd/system" "$g/bin"; : > "$g/calls"; rc=0
  printf '#!/bin/sh\n[ -e "%s/nft-rejects" ] && [ "$1" = -c ] && { echo "syntax error"; exit 1; }\necho "nft $*" >> "%s/calls"\n' "$g" "$g" > "$g/bin/nft"
  chmod +x "$g/bin/nft"
  sed -e "s#/etc/infra-nodeport-guard#$g/etc/infra-nodeport-guard#g" -e "s#/etc/systemd/system#$g/etc/systemd/system#g" "$WORK/guard.sh" > "$g/guard.sh"
  out="$(G="$g" R4="$2" R6="${3:-}" PATH="$g/bin:$PATH" bash -c '
    id(){ echo "${FAKE_UID:-0}"; }; ip(){ if [ "$1" = -4 ]; then echo "$R4"; else echo "$R6"; fi; }
    systemctl(){ echo "systemctl $*" >> "$G/calls"; [ ! -e "$G/unit-fails" ] || [ "$1" != restart ]; }
    source "$G/guard.sh"' 2>&1)" || rc=$?
}
untouched() { [[ "$rc" != 0 && ! -e "$g/etc/infra-nodeport-guard.nft" && ! -e "$g/etc/systemd/system/infra-nodeport-guard.service" ]] && ! grep -q systemctl "$g/calls"; }
guard plain "default via 192.0.2.1 dev enp1s0 proto static onlink" "default via fe80::1 dev enp1s0 metric 1024 pref medium"
check "one uplink: exit 0" [ "$rc" = 0 ]
check "drops new TCP and UDP connections to the range, on the uplink only" grep -qxF \
  '    iifname { "enp1s0" } ct state new meta l4proto { tcp, udp } th dport 30000-32767 counter drop' "$g/etc/infra-nodeport-guard.nft"
check "before the redirect of kube-proxy (nat, priority -100)" grep -q 'hook prerouting priority mangle' "$g/etc/infra-nodeport-guard.nft"
check "never flushes the ruleset of others" bash -c '! grep -rq "flush" "$1/etc"' _ "$g"
check "unit: starts before the network, without a cycle through sysinit" \
  bash -c 'grep -qx "DefaultDependencies=no" "$1" && grep -q "^Before=network-pre.target" "$1"' _ "$g/etc/systemd/system/infra-nodeport-guard.service"
check "unit enabled and started" bash -c 'grep -q "systemctl enable .*infra-nodeport-guard" "$1" && grep -q "systemctl restart infra-nodeport-guard" "$1"' _ "$g/calls"
guard plain "default via 192.0.2.1 dev enp1s0"; check "again: exit 0" [ "$rc" = 0 ]
guard two "default via 192.0.2.1 dev enp1s0" "default via fe80::1 dev eth1"
check "IPv4 and IPv6 on different interfaces: both" grep -qF 'iifname { "enp1s0", "eth1" }' "$g/etc/infra-nodeport-guard.nft"
guard none ""; check "no default route: refused, nothing written" untouched
guard tailnet "default dev tailscale0"; check "default route through Tailscale: refused, nothing written" untouched
guard odd 'default via 192.0.2.1 dev a"b'; check "odd interface name: refused, nothing written" untouched
mkdir -p "$WORK/g-rejects"; touch "$WORK/g-rejects/nft-rejects"
guard rejects "default via 192.0.2.1 dev enp1s0"; check "nft rejects the rules: refused, nothing written" untouched
FAKE_UID=1000; export FAKE_UID; guard user "default via 192.0.2.1 dev enp1s0"; unset FAKE_UID; check "not root: refused, nothing written" untouched
mkdir -p "$WORK/g-unit"; touch "$WORK/g-unit/unit-fails"
guard unit "default via 192.0.2.1 dev enp1s0"; check "the unit does not start: exit code says so" [ "$rc" != 0 ]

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
  check "generated scripts, stubs and this file" shellcheck -S warning -s bash -e SC2174 "$WORK/sshd.sh" "$WORK/audit.sh" "$WORK/guard.sh" "$HERE"/stubs/* "$HERE/run.sh"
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
