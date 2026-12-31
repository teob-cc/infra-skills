#!/usr/bin/env bash
# Many values below are read by name only (prelude), which shellcheck cannot see.
# shellcheck disable=SC2034
set -euo pipefail

# The peer's side of a gate (docs/GATE.md) on a Linux machine with systemd: a worker node, a server
# that must dial one or more gates, or a NAS whose system is a Linux with systemd. One userspace
# amneziawg-go process under systemd holds one tunnel interface, with a [Peer] section for every
# gate. The machine's private key is made on the machine and stays there: this script reads the
# public key only, and the settings it sends carry a placeholder that the machine fills in itself.
#
# Usage: peer.sh <name> <command> --env <env> [--env <env2> ...] [flags]
#
# <name> is the peer's name in envs/<env>/gate/peers. The tunnel settings are what
# "gate.sh <env> client-config <name>" prints, so each gate's own files say what the peer may
# send to.
#
# Everything on the machine is done by a script sent over SSH on stdin. Values reach it as quoted
# assignments in front of that script, never on the ssh command line. A login that is not root
# runs no shell through sudo: the script becomes a file of root's on the machine, and sudo runs
# that file. So a sudoers file that forbids shells is enough, as long as it allows programs.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
# shellcheck disable=SC1091
source "${REPO_ROOT}/tools/provision-common.sh"
GATE="${SCRIPT_DIR}/gate.sh"

info() { echo "[info] $*" >&2; }
err() { echo "[error] $*" >&2; }
die() { err "$*"; exit 1; }

usage() {
  cat <<EOF
Usage: $(basename "$0") <name> <command> --env <env> [--env <env2> ...] [flags]

<name> is the peer's name in gate/peers of every environment given.

Commands:
  host-setup           Check the machine (TUN device; its module is loaded when the machine has
                       it and did not load it), with --binaries install amneziawg-go and awg
                       there, make the machine's private key when it has none, and print the
                       public key with the add-peer call an environment still needs.
  up                   Put the tunnel settings for the gates of every --env on the machine and
                       start the tunnel. Refuses unless every environment has the peer with the
                       machine's public key and one address. On a running tunnel only the
                       differences are applied: gates that stay are not cut.
  status               The unit, the interface, and every gate with its last handshake.
  down                 Stop the tunnel and remove its unit, helper and settings from the machine.
                       The private key and the binaries stay.

Flags:
  --env ENV            An environment whose gate the machine dials; repeat it for several gates
                       (host-setup and up need at least one)
  --iface NAME         up: the interface's name on the machine (default: gatep0)
  --allow-in PORTS     up: the machine itself admits from the tunnel only replies, ping and these
                       tcp ports (commas between them, e.g. 22,8080), with iptables. Without it
                       the machine has no filter of its own on the tunnel, and an "up" without
                       it takes the filter away
  --binaries DIR       host-setup: a directory with amneziawg-go, awg and SHA256SUMS
  --confirm NAME       down: required, the peer's name
  --forget-key         down: remove the private key too. The peer must then leave the peers file
                       of every gate
  --ssh-host ADDR      Address of the machine. Required
  --ssh-port PORT      SSH port of the machine (default: what ssh uses)
  --ssh-user USER      Login on the machine (default: root; another login needs sudo without
                       password for programs. No shell is run through sudo)
  --ssh-key PATH       SSH private key (default: ~/.ssh/id_ed25519)
  -h, --help           This help
EOF
}

# --- Arguments ------------------------------------------------------------------------------
[[ "${1:-}" == "-h" || "${1:-}" == "--help" ]] && { usage; exit 0; }
[[ $# -ge 2 ]] || { usage >&2; exit 1; }
PEER_NAME="$1"; COMMAND="$2"; shift 2
case "$COMMAND" in
  host-setup|up|status|down) ;;
  *) usage >&2; die "Unknown command: $COMMAND" ;;
esac

ENVS=(); IFACE="gatep0"; IFACE_GIVEN=false; BINARIES_DIR=""; CONFIRM=""; FORGET_KEY=false; SSH_HOST=""; SSH_USER="root"; SSH_KEY=""
ALLOW_IN_ARG=""; SSH_PORT=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --env) ENVS+=("${2:?--env needs an environment}"); shift 2 ;;
    --iface) IFACE="${2:?--iface needs a name}"; IFACE_GIVEN=true; shift 2 ;;
    --allow-in) ALLOW_IN_ARG="${2:?--allow-in needs a list of tcp ports}"; shift 2 ;;
    --ssh-port) SSH_PORT="${2:?--ssh-port needs a port}"; shift 2 ;;
    --binaries) BINARIES_DIR="${2:?--binaries needs a directory}"; shift 2 ;;
    --confirm) CONFIRM="${2:?--confirm needs the name of the peer}"; shift 2 ;;
    --forget-key) FORGET_KEY=true; shift ;;
    --ssh-host) SSH_HOST="${2:?--ssh-host needs an address}"; shift 2 ;;
    --ssh-user) SSH_USER="${2:?--ssh-user needs a login}"; shift 2 ;;
    --ssh-key) SSH_KEY="${2:?--ssh-key needs a path}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) die "Unknown flag: $1" ;;
  esac
done

# --- Validation -----------------------------------------------------------------------------
# These values end up in a unit and in commands on the machine. Each one is held to the
# characters it needs.
ipv4() { # <value>
  local a b c d IFS=.
  [[ "$1" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]] || return 1
  read -r a b c d <<<"$1"
  ((10#$a <= 255 && 10#$b <= 255 && 10#$c <= 255 && 10#$d <= 255))
}
wg_key() { [[ "$1" =~ ^[A-Za-z0-9+/]{43}=$ ]]; }

[[ "$PEER_NAME" =~ ^[a-z0-9]([a-z0-9-]{0,38}[a-z0-9])?$ ]] || die "Peer name: lower-case letters, digits and '-', at most 40 characters: $PEER_NAME"
[[ "$IFACE" =~ ^[a-z][a-z0-9]{1,13}$ ]] || die "--iface: lower-case letters and digits, at most 14 characters: $IFACE"
# status and down work on the interface that is installed. A name given to them could only point
# them at an interface that is not this tunnel's.
if $IFACE_GIVEN && [[ "$COMMAND" != up ]]; then die "--iface goes with up only: ${COMMAND} uses the interface that is installed"; fi
port() { [[ "$1" =~ ^[0-9]{1,5}$ ]] && ((10#$1 >= 1 && 10#$1 <= 65535)); }
# The tcp ports the machine admits from the tunnel, with spaces between them; empty: no filter.
ALLOW_IN=""
if [[ -n "$ALLOW_IN_ARG" ]]; then
  [[ "$COMMAND" == up ]] || die "--allow-in goes with up only: ${COMMAND} leaves the filter as up made it"
  [[ "$ALLOW_IN_ARG" =~ ^[0-9]+(,[0-9]+){0,14}$ ]] || die "--allow-in: tcp ports with commas between them, at most 15: $ALLOW_IN_ARG"
  for p in ${ALLOW_IN_ARG//,/ }; do
    port "$p" || die "--allow-in: not a port: $p"
    p=$((10#$p))
    [[ " ${ALLOW_IN} " != *" ${p} "* ]] || die "--allow-in: ${p} is there twice"
    ALLOW_IN+="${ALLOW_IN:+ }${p}"
  done
fi
[[ -z "$SSH_PORT" ]] || port "$SSH_PORT" || die "--ssh-port: not a port: $SSH_PORT"
ENVS_ROOT="$(provision::envs_root)"
seen=" "
for e in ${ENVS[@]+"${ENVS[@]}"}; do
  [[ "$e" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || die "Not an environment name: $e"
  [[ -f "${ENVS_ROOT}/${e}/env.properties" ]] || die "No ${ENVS_ROOT}/${e}/env.properties"
  [[ "$seen" != *" ${e} "* ]] || die "--env ${e} is there twice"
  seen+="${e} "
done
case "$COMMAND" in
  host-setup|up) [[ ${#ENVS[@]} -gt 0 ]] || die "${COMMAND} needs --env: an environment whose gate the machine dials" ;;
  down) [[ "$CONFIRM" == "$PEER_NAME" ]] || die "down stops the tunnel: the machine loses every gate, and a worker its cluster. Repeat the peer's name to go on: --confirm ${PEER_NAME}" ;;
esac

# The unit and the tunnel are one per machine.
UNIT="infra-gate-peer.service"
ETC_DIR="/etc/infra-gate-peer"
LIB_DIR="/usr/local/lib/infra-gate-peer"
UNIT_PATH="/etc/systemd/system/${UNIT}"
TUN_DEV="/dev/net/tun"
# Routes this script owns are marked with a protocol number of their own (the gate's is 141).
ROUTE_PROTO=142
# The line of "gate.sh client-config" where the private key goes.
KEY_PLACEHOLDER="PrivateKey = <the private key of this device>"

# --- The peer in the environments' files ----------------------------------------------------
# The peer's line in gate/peers of an environment ("name role address public-key [ports]"). Sets
# P_ROLE, P_ADDR, P_KEY and P_PORTS; all are empty when the peer is not there. gate.sh is the
# judge of the whole file; this only refuses a line it could not pass on.
P_ROLE=""; P_ADDR=""; P_KEY=""; P_PORTS=""
read_peer() { # <env>
  local file="${ENVS_ROOT}/$1/gate/peers" line
  P_ROLE=""; P_ADDR=""; P_KEY=""; P_PORTS=""
  [[ -f "$file" ]] || return 0
  line="$(sed 's/#.*//' "$file" | awk -v n="$PEER_NAME" '$1 == n { print $2, $3, $4, $5; exit }')"
  [[ -n "$line" ]] || return 0
  read -r P_ROLE P_ADDR P_KEY P_PORTS <<<"$line"
  { [[ "$P_ROLE" =~ ^(operator|node|host|target)$ ]] && ipv4 "$P_ADDR" && wg_key "$P_KEY" && [[ "$P_PORTS" =~ ^[a-z0-9/,]*$ ]]; } \
    || die "${file}: the line of ${PEER_NAME} does not read; '$(basename "$GATE") $1 render' says what is wrong"
}
# The call that puts the machine's key into an environment's peers file. After read_peer.
add_peer_line() { # <env>
  if [[ -n "$P_KEY" ]]; then
    echo "tools/gate/gate.sh $1 add-peer ${PEER_NAME} --role ${P_ROLE} --public-key ${MACHINE_KEY}${P_PORTS:+ --ports ${P_PORTS}} --replace"
  else
    echo "tools/gate/gate.sh $1 add-peer ${PEER_NAME} --role <operator, node, host or target> --public-key ${MACHINE_KEY} [--address <its address, the same in every gate>] [--ports <list>]"
  fi
}

# --- What goes onto the machine -------------------------------------------------------------
b64() { base64 | tr -d '\n'; }

# Every directive is one that systemd 219 has: the unit is the same on an old system and a new one.
# It does not depend on --allow-in, so the filter comes and goes without a restart of the tunnel.
render_unit() {
  cat <<EOF
# Managed by infra-skills tools/gate/peer.sh.
[Unit]
Description=AmneziaWG peer of a gate (${IFACE})
After=network-online.target
Wants=network-online.target
# A node that reaches its cluster over the gate must find the interface when k3s starts.
Before=k3s-agent.service k3s.service

[Service]
Type=simple
Environment=LOG_LEVEL=error
# A machine that does not load the tun module by itself gets it loaded before every start.
ExecStartPre=${LIB_DIR}/peer-apply tun
ExecStart=/usr/local/bin/amneziawg-go -f ${IFACE}
ExecStartPost=${LIB_DIR}/peer-apply start
# The filter of --allow-in goes with the tunnel; without one this does nothing.
ExecStopPost=${LIB_DIR}/peer-apply stop
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF
}

# The device the userspace tunnel opens, for the machine scripts and for the unit's helper. A
# machine that has the tun module and did not load it gets it loaded. The node is made by hand
# only when the kernel has the driver and nothing made the node.
read -r -d '' TUN_LIB <<'TUN_EOF' || true
tun_device() { # <device>: 0 when it is there, or could be made to be
  local dev="$1" root="${GATE_PEER_ROOT:-}" minor n=0
  [ ! -c "$dev" ] || return 0
  modprobe tun >/dev/null 2>&1 || insmod "$root/lib/modules/tun.ko" >/dev/null 2>&1 || true
  minor="$(awk '$2 == "tun" { print $1 }' "$root/proc/misc" 2>/dev/null || true)"
  [ -n "$minor" ] || return 1
  until [ -c "$dev" ] || [ "$n" -ge 5 ]; do n=$((n + 1)); sleep 0.2; done
  if [ ! -c "$dev" ]; then
    mkdir -p "${dev%/*}"
    mknod -m 0666 "$dev" c 10 "$minor"
  fi
  [ -c "$dev" ]
}
TUN_EOF

# The helper the unit calls on the machine. Also run by "up" on a running tunnel (sync), by
# "status" (filter-check) and by "down" (stop). It is APPLY_HEAD, TUN_LIB and APPLY_BODY.
read -r -d '' APPLY_HEAD <<'APPLY_EOF' || true
#!/usr/bin/env bash
# Managed by infra-skills tools/gate/peer.sh. Usage: peer-apply tun|start|sync|stop|filter-check
set -euo pipefail
dir="${GATE_PEER_ETC_DIR:-/etc/infra-gate-peer}"
# A prefix for the paths of the system that this helper reads or writes; only tests set it.
root="${GATE_PEER_ROOT:-}"
IFACE=""; ALLOW_IN=""
# shellcheck disable=SC1091
if [ -f "$dir/peer.env" ]; then . "$dir/peer.env"; fi
settings() { [ -n "$IFACE" ] || { echo "no settings in $dir/peer.env" >&2; exit 1; }; }
APPLY_EOF

read -r -d '' APPLY_BODY <<'APPLY_EOF' || true
interface() {
  # Another address on the interface than the one wanted goes first.
  if [ "$(ip -4 -o address show dev "$IFACE" | awk '{print $4}')" != "$ADDRESS" ]; then
    ip -4 address flush dev "$IFACE"
    ip -4 address add "$ADDRESS" dev "$IFACE"
  fi
  ip link set dev "$IFACE" mtu "$MTU" up
  # One route for every network a gate lets this machine send to. A route of this helper that no
  # gate asks for any more goes.
  local r have
  for r in $ROUTES; do ip -4 route replace "$r" dev "$IFACE" proto "$ROUTE_PROTO"; done
  ip -4 route show dev "$IFACE" proto "$ROUTE_PROTO" | while read -r have _; do
    case "$have" in */*) ;; *) have="$have/32" ;; esac
    case " $ROUTES " in *" $have "*) ;; *) ip -4 route del "$have" dev "$IFACE" proto "$ROUTE_PROTO" ;; esac
  done
}

# --allow-in: what this machine itself admits from the tunnel, whatever the gate lets through.
# One chain of this helper's own, and one jump to it from INPUT for the interface; no other chain
# is touched. The tunnel carries IPv4 only, so this is iptables only. The file says that the chain
# was made: a machine that never had the filter is never asked for its tables (asking loads kernel
# modules on some machines). Rules and file are both gone after a reboot; the unit makes them again.
chain="INFRA-GATE-PEER"
mark="$root/run/infra-gate-peer.filter"
ipt() { iptables -w "$@"; }
filter_rules() {
  local p
  echo "*filter"
  echo ":$chain - [0:0]"
  echo "-A $chain -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT"
  echo "-A $chain -p icmp --icmp-type echo-request -j ACCEPT"
  for p in $ALLOW_IN; do echo "-A $chain -p tcp --dport $p -j ACCEPT"; done
  echo "-A $chain -j DROP"
  echo "COMMIT"
}
# In one commit: the chain is never empty and never half filled. --noflush leaves every other chain
# as it is.
filter_load() { filter_rules | iptables-restore -w --noflush; }
# The interfaces INPUT sends to the chain.
filter_jumps() { ipt -S INPUT | awk -v c="$chain" '$1 == "-A" && $3 == "-i" && $5 == "-j" && $6 == c && NF == 6 { print $4 }'; }
filter_on() {
  local have kept=false m
  : > "$mark"
  if ! filter_load 2>/dev/null; then
    # A kernel that does not load what the rules need by itself: by name, then once more.
    for m in x_tables ip_tables iptable_filter nf_conntrack xt_conntrack xt_tcpudp; do
      modprobe "$m" >/dev/null 2>&1 || insmod "$root/lib/modules/$m.ko" >/dev/null 2>&1 || true
    done
    filter_load
  fi
  # One jump, for this interface, in front of everything else in INPUT.
  for have in $(filter_jumps); do
    if [ "$have" = "$IFACE" ] && [ "$kept" = false ]; then kept=true; else ipt -D INPUT -i "$have" -j "$chain"; fi
  done
  [ "$kept" = true ] || ipt -I INPUT 1 -i "$IFACE" -j "$chain"
}
filter_off() {
  local have
  [ -e "$mark" ] || return 0
  for have in $(filter_jumps); do ipt -D INPUT -i "$have" -j "$chain"; done
  if ipt -S "$chain" >/dev/null 2>&1; then ipt -F "$chain"; ipt -X "$chain"; fi
  rm -f "$mark"
}
filter() { if [ -n "$ALLOW_IN" ]; then filter_on; else filter_off; fi; }

case "${1:-}" in
  tun)
    tun_device "$root/dev/net/tun" || { echo "no /dev/net/tun, and no tun module that loads" >&2; exit 1; } ;;
  start)
    settings
    n=0
    until awg show "$IFACE" >/dev/null 2>&1; do
      n=$((n + 1)); [ "$n" -le 50 ] || { echo "amneziawg-go did not open $IFACE" >&2; exit 1; }
      sleep 0.2
    done
    # The filter is there before the interface has an address. When it cannot be made the unit
    # fails, and the interface goes with it.
    filter
    awg setconf "$IFACE" "$dir/peer.conf"
    interface ;;
  sync)
    settings
    filter
    # The settings name no port: the tunnel keeps the one it has, and a gate that stays keeps
    # its session.
    awg syncconf "$IFACE" "$dir/peer.conf"
    interface ;;
  stop)
    # After the tunnel: the interface is gone, so nothing passes while the filter goes.
    filter_off || true ;;
  filter-check)
    # For "up" and "status": the jump is there, and the chain is as long as this helper made it
    # and ends in the drop. It changes nothing.
    settings
    ipt -C INPUT -i "$IFACE" -j "$chain" >/dev/null 2>&1 || exit 1
    rules="$(ipt -S "$chain" 2>/dev/null | grep '^-A ' || true)"
    # shellcheck disable=SC2086  # one word a port
    set -- $ALLOW_IN
    [ "$(grep -c . <<<"$rules")" = "$(($# + 3))" ] || exit 1
    case "$(tail -n 1 <<<"$rules")" in *" -j DROP") ;; *) exit 1 ;; esac ;;
  *) echo "usage: peer-apply tun|start|sync|stop|filter-check" >&2; exit 1 ;;
esac
APPLY_EOF
PEER_APPLY="${APPLY_HEAD}"$'\n'"${TUN_LIB}"$'\n'"${APPLY_BODY}"

# The tunnel settings: the [Interface] part of the first environment's gate and the [Peer]
# section of every gate. They hold the obfuscation settings, so they go to the machine inside the
# script on stdin and are never written to a file here. Sets CONF, MTU and ROUTES.
CONF=""; MTU=""; ROUTES=""
build_settings() {
  local e part entry params first_params="" first=true
  { set +x; } 2>/dev/null
  CONF="# Managed by infra-skills tools/gate/peer.sh."
  for e in "${ENVS[@]}"; do
    part="$("$GATE" "$e" client-config "$PEER_NAME")" || die "No tunnel settings for ${PEER_NAME} from the gate of ${e}"
    params="$(grep -E '^(Jc|Jmin|Jmax|S[1-4]|H[1-4]) = ' <<<"$part" || true)"
    if $first; then
      first_params="$params"
      MTU="$(sed -n 's/^MTU = //p' <<<"$part")"
      # The address and the MTU are not for awg: the unit's helper sets them.
      part="$(sed -n '/^\[Interface\]$/,$p' <<<"$part" | grep -v -e '^Address = ' -e '^MTU = ')"
      first=false
    else
      # One interface has one set of obfuscation settings. A gate with other numbers would never
      # answer, and nothing on the machine would say why.
      [[ "$params" == "$first_params" ]] \
        || die "The gate of ${e} has other obfuscation settings than the gate of ${ENVS[0]}: one tunnel cannot dial both. A gate takes the settings of another one when it is made: init --params-from"
      part="$(sed -n '/^\[Peer\]$/,$p' <<<"$part")"
    fi
    CONF+=$'\n'"${part}"$'\n'
  done
  [[ "$MTU" =~ ^1[234][0-9]{2}$ && "$(grep -cFx "$KEY_PLACEHOLDER" <<<"$CONF" || true)" == 1 && "$(grep -c '^\[Peer\]$' <<<"$CONF" || true)" == "${#ENVS[@]}" ]] \
    || die "'$(basename "$GATE") client-config' printed settings this script does not know"
  while read -r entry; do
    { [[ "$entry" =~ ^[0-9.]+/[0-9]{1,2}$ ]] && ipv4 "${entry%/*}" && ((10#${entry#*/} <= 32)); } || die "AllowedIPs: not a network: ${entry}"
    # awg gives an address to one peer only: the gate named last would take it from the other.
    [[ " ${ROUTES} " != *" ${entry} "* ]] || die "${entry} is behind two of the gates: give every environment a GATE_SUBNET of its own"
    ROUTES+="${ROUTES:+ }${entry}"
  done <<<"$(sed -n 's/^AllowedIPs = //p' <<<"$CONF" | tr ',' '\n' | tr -d ' ')"
}

# --- SSH ------------------------------------------------------------------------------------
[[ -n "$SSH_HOST" ]] || die "--ssh-host is needed: the machine's address is in no environment's files"
[[ "$SSH_HOST" =~ ^[A-Za-z0-9._:-]+$ ]] || die "Not a host address: $SSH_HOST"
[[ "$SSH_USER" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "--ssh-user: not a login name: $SSH_USER"
if [[ -z "$SSH_KEY" ]]; then
  SSH_KEY="$(provision::default_ssh_key_base)" || die "No SSH key found (~/.ssh/id_ed25519 or id_rsa); pass --ssh-key"
fi
SSH_OPTS=(-o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 -i "$SSH_KEY")
[[ -z "$SSH_PORT" ]] || SSH_OPTS+=(-p "$SSH_PORT")
SSH_TARGET="${SSH_USER}@${SSH_HOST}"
# A login that is not root gets root's rights from sudo, for programs only: many machines forbid
# "sudo <shell>". What the login's own shell does: keep stdin in a directory of its own, have
# install make it a file of root's (RUN_FILE: the machine script; staging/: the binaries, from a
# tar stream), and have sudo run that file. The temporary directory is not run from: it may be on
# a file system that forbids it.
RUN_FILE="${LIB_DIR}/run"
read -r -d '' SUDO_RUN <<EOF || true
sh -c 'set -e; umask 077; d=\$(mktemp -d); trap "rm -rf \$d" EXIT; cat > "\$d/run"; sudo -n install -d -m 0755 -o 0 -g 0 ${LIB_DIR}; sudo -n install -m 0700 -o 0 -g 0 "\$d/run" ${RUN_FILE}; rc=0; sudo -n ${RUN_FILE} < /dev/null || rc=\$?; sudo -n rm -f ${RUN_FILE}; exit \$rc'
EOF
read -r -d '' SUDO_STAGE <<EOF || true
sh -c 'set -e; umask 077; d=\$(mktemp -d); trap "rm -rf \$d" EXIT; tar -xf - -C "\$d"; sudo -n rm -rf ${LIB_DIR}/staging; sudo -n install -d -m 0755 -o 0 -g 0 ${LIB_DIR}; sudo -n install -d -m 0700 -o 0 -g 0 ${LIB_DIR}/staging; sudo -n install -m 0755 -o 0 -g 0 "\$d/amneziawg-go" "\$d/awg" "\$d/SHA256SUMS" ${LIB_DIR}/staging/'
EOF

MACHINE_KEY=""; ADDRESS_CIDR=""; CONF_B64=""; ENV_B64=""; APPLY_B64=""; UNIT_B64=""; STAGED=false

# The assignments every machine script starts with.
prelude() {
  local v
  for v in IFACE ADDRESS_CIDR UNIT UNIT_PATH TUN_DEV ETC_DIR LIB_DIR STAGED FORGET_KEY MACHINE_KEY KEY_PLACEHOLDER \
    ALLOW_IN CONF_B64 ENV_B64 APPLY_B64 UNIT_B64; do
    printf '%s=%q\n' "$v" "${!v}"
  done
}
on_host() { # <script text>: run it on the machine as root
  if [[ "$SSH_USER" == root ]]; then
    { prelude; printf '%s\n' "$REMOTE_LIB" "$TUN_LIB" "$1"; } | ssh "${SSH_OPTS[@]}" "$SSH_TARGET" "bash -s"
  else
    # shellcheck disable=SC2029  # SUDO_RUN is made here and is for the login's shell there
    { echo '#!/usr/bin/env bash'; prelude; printf '%s\n' "$REMOTE_LIB" "$TUN_LIB" "$1"; } | ssh "${SSH_OPTS[@]}" "$SSH_TARGET" "$SUDO_RUN"
  fi
}

# --- Machine scripts ------------------------------------------------------------------------
# bash 3.2 (macOS) cannot hold a here-document inside $(...), hence read -d ''.
read -r -d '' REMOTE_LIB <<'REMOTE_EOF' || true
set -euo pipefail
export LC_ALL=C PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
KEY_FILE="$ETC_DIR/key"
say() { echo "[peer] $*"; }
refuse() { echo "[peer] ERROR: $*" >&2; exit 1; }
need_tools() { local t; for t in "$@"; do command -v "$t" >/dev/null 2>&1 || refuse "no $t on the machine: run host-setup first"; done; }
# No pipe into grep -q here: under pipefail a reader that stops early turns a match into a failure.
ufw_active() { command -v ufw >/dev/null 2>&1 && grep -q '^Status: active' <<<"$(ufw status 2>/dev/null || true)"; }
# The private key is read by awg from its file: it is in no command line and in no output.
public_key() {
  [ -s "$KEY_FILE" ] || refuse "no private key on the machine: run host-setup first"
  awg pubkey < "$KEY_FILE"
}
# The interface of the tunnel that is installed; --iface names it for a first "up" only.
installed_iface() { [ ! -f "$ETC_DIR/peer.env" ] || sed -n 's/^IFACE=//p' "$ETC_DIR/peer.env"; }
# The tcp ports of the --allow-in that is installed; nothing when there is no filter.
installed_allow_in() { [ ! -f "$ETC_DIR/peer.env" ] || sed -n 's/^ALLOW_IN="\(.*\)"$/\1/p' "$ETC_DIR/peer.env"; }
# The gates the tunnel has now, "key allowed-ips endpoint handshake rx tx" a line. The first line
# of the dump is the interface with its private key: it is never read past this function.
live_peers() { awg show "$IFACE" dump | tail -n +2 | awk -F'\t' '{print $1, $4, $3, $5, $6, $7}'; }
REMOTE_EOF

read -r -d '' HOST_SETUP <<'REMOTE_EOF' || true
if [ ! -c "$TUN_DEV" ]; then
  tun_device "$TUN_DEV" || refuse "no $TUN_DEV, and no tun module that loads: the userspace tunnel cannot run on this machine"
  say "$TUN_DEV was not there: loaded the tun module. The tunnel's unit does the same before every start"
fi
install -d -m 0755 "$LIB_DIR"
if [ "$STAGED" = true ]; then
  stage="$LIB_DIR/staging"
  (cd "$stage" && sha256sum -c --quiet SHA256SUMS) || refuse "the copied binaries do not match their checksums; nothing installed"
  install -m 0755 "$stage/amneziawg-go" /usr/local/bin/amneziawg-go
  install -m 0755 "$stage/awg" /usr/local/bin/awg
  install -m 0644 "$stage/SHA256SUMS" "$LIB_DIR/SHA256SUMS"
  rm -rf "$stage"
  say "installed amneziawg-go and awg in /usr/local/bin (a running tunnel keeps the old ones until it restarts)"
fi
for t in amneziawg-go awg; do
  command -v "$t" >/dev/null 2>&1 || refuse "no $t on the machine: host-setup --binaries DIR"
  say "$t: $("$t" --version 2>&1 | head -n 1)"
done
if ufw_active; then say "ufw is active: 'up' lets the tunnel's interface through it"; fi
install -d -m 0700 "$ETC_DIR"
if [ -s "$KEY_FILE" ]; then
  say "the private key in $KEY_FILE stays as it is"
else
  (umask 077; awg genkey > "$KEY_FILE")
  say "made the private key of this machine in $KEY_FILE; it does not leave the machine"
fi
chmod 0600 "$KEY_FILE"
public="$(public_key)"
say "public key: $public"
REMOTE_EOF

read -r -d '' PUBLIC_KEY <<'REMOTE_EOF' || true
need_tools awg
public_key
REMOTE_EOF

read -r -d '' UP <<'REMOTE_EOF' || true
need_tools amneziawg-go awg ip systemctl base64 cmp
if [ -n "$ALLOW_IN" ]; then
  for t in iptables iptables-restore; do
    command -v "$t" >/dev/null 2>&1 || refuse "no $t on the machine: --allow-in needs iptables; nothing changed"
  done
fi
tun_device "$TUN_DEV" || refuse "no $TUN_DEV: run host-setup first"
public="$(public_key)"
[ "$public" = "$MACHINE_KEY" ] || refuse "the key of the machine is not the one the peers files were checked for; nothing changed"
umask 077
install -d -m 0700 "$ETC_DIR"; install -d -m 0755 "$LIB_DIR"
old_iface="$(installed_iface)"; old_allow="$(installed_allow_in)"
# The helper gives its settings to whatever answers under the interface's name. A name that is
# taken, by a gate on this machine or by anything else, must not get them.
if [ "$old_iface" != "$IFACE" ] && [ -n "$(ip link show dev "$IFACE" 2>/dev/null || true)" ]; then
  refuse "an interface $IFACE is on this machine already and is not this tunnel's; nothing changed. --iface gives the tunnel another name"
fi

changed=""
put() { # <base64> <path> <mode> [key]: replace the file when its content differs
  local tmp line key
  tmp="$(mktemp "$2.XXXXXX")"
  if [ "${4:-}" = key ]; then
    # The machine's private key goes where the placeholder is. Shell builtins write it: no
    # command line carries it.
    read -r key < "$KEY_FILE" || [ -n "$key" ]
    printf %s "$1" | base64 -d | while IFS= read -r line; do
      if [ "$line" = "$KEY_PLACEHOLDER" ]; then printf 'PrivateKey = %s\n' "$key"; else printf '%s\n' "$line"; fi
    done > "$tmp"
  else
    printf %s "$1" | base64 -d > "$tmp"
  fi
  chmod "$3" "$tmp"
  if [ -f "$2" ] && cmp -s "$tmp" "$2"; then rm -f "$tmp"; else mv -f "$tmp" "$2"; changed="$changed $(basename "$2")"; fi
}
put "$CONF_B64" "$ETC_DIR/peer.conf" 0600 key
put "$ENV_B64" "$ETC_DIR/peer.env" 0600
put "$APPLY_B64" "$LIB_DIR/peer-apply" 0755
put "$UNIT_B64" "$UNIT_PATH" 0644

if ufw_active; then
  # ufw lets the interface through; the gate decides what reaches this machine.
  ufw allow in on "$IFACE" comment "infra-gate-peer" >/dev/null
  if [ -n "$old_iface" ] && [ "$old_iface" != "$IFACE" ]; then ufw delete allow in on "$old_iface" >/dev/null 2>&1 || true; fi
fi

case "$changed" in *"$UNIT"*) systemctl daemon-reload ;; esac
systemctl enable "$UNIT" >/dev/null 2>&1
if systemctl is-active --quiet "$UNIT"; then
  case "$changed" in
    *"$UNIT"*) say "the unit changed: restarting the tunnel"; systemctl restart "$UNIT" ;;
    *) "$LIB_DIR/peer-apply" sync ;;
  esac
else
  systemctl start "$UNIT"
fi

n=0
until awg show "$IFACE" >/dev/null 2>&1 && [ -n "$(ip link show dev "$IFACE" up 2>/dev/null || true)" ]; do
  n=$((n + 1)); [ "$n" -le 25 ] || refuse "the tunnel did not come up: journalctl -u $UNIT"
  sleep 0.2
done
say "up: $IFACE $ADDRESS_CIDR, $(live_peers | wc -l | tr -d ' ') gate(s); changed:${changed:- nothing}"
if [ -n "$ALLOW_IN" ]; then
  "$LIB_DIR/peer-apply" filter-check || refuse "the filter of --allow-in is not in place: journalctl -u $UNIT"
  say "filter: from the tunnel this machine admits replies, ping and tcp $ALLOW_IN"
elif [ -n "$old_allow" ]; then
  say "filter: gone. This 'up' had no --allow-in (before: tcp $old_allow); the gate alone decides what reaches this machine"
fi
REMOTE_EOF

read -r -d '' STATUS <<'REMOTE_EOF' || true
iface="$(installed_iface)"; IFACE="${iface:-$IFACE}"
say "unit: $(systemctl is-active "$UNIT" 2>/dev/null || true), $(systemctl is-enabled "$UNIT" 2>/dev/null || true)"
if ! command -v awg >/dev/null 2>&1 || ! awg show "$IFACE" >/dev/null 2>&1; then say "the interface $IFACE is not there"; exit 0; fi
say "interface: $IFACE $(ip -4 -o address show dev "$IFACE" | awk '{print $4}')"
allow="$(installed_allow_in)"
if [ -z "$allow" ]; then
  say "filter: none on this machine; the gate decides what reaches it"
elif "$LIB_DIR/peer-apply" filter-check; then
  say "filter: from the tunnel this machine admits replies, ping and tcp $allow"
else
  say "filter: NOT in place, and tcp $allow is wanted: 'up' puts it back"
fi
gate_of() { # <key>: the environment of the gate with this key, from the comments in the settings
  [ -f "$ETC_DIR/peer.conf" ] || { echo "?"; return 0; }
  awk -v k="$1" '/^# gate of / { g = $4 } $1 == "PublicKey" && $3 == k { print g; found = 1 } END { if (!found) print "?" }' "$ETC_DIR/peer.conf"
}
now="$(date +%s)"
live_peers | while read -r key allowed endpoint handshake rx tx; do
  if [ "$handshake" = 0 ]; then seen="never"; else seen="$((now - handshake)) s ago"; fi
  say "gate $(gate_of "$key"): $endpoint, handshake $seen, received $rx B, sent $tx B"
done
REMOTE_EOF

read -r -d '' DOWN <<'REMOTE_EOF' || true
iface="$(installed_iface)"; IFACE="${iface:-$IFACE}"
if grep -q "^$UNIT" <<<"$(systemctl list-unit-files "$UNIT" 2>/dev/null || true)"; then
  # Two calls: an old systemctl has no "disable --now".
  systemctl stop "$UNIT" >/dev/null 2>&1 || true
  systemctl disable "$UNIT" >/dev/null 2>&1 || true
fi
# The unit takes the filter of --allow-in away when it stops. This is for one that was left behind.
if [ -x "$LIB_DIR/peer-apply" ]; then "$LIB_DIR/peer-apply" stop >/dev/null 2>&1 || true; fi
# amneziawg-go takes the interface with it, and the routes go with the interface. This is for an
# interface that was left behind.
ip link del dev "$IFACE" 2>/dev/null || true
rm -f "$UNIT_PATH"
systemctl daemon-reload
if ufw_active; then ufw delete allow in on "$IFACE" >/dev/null 2>&1 || true; fi
rm -f "$ETC_DIR/peer.conf" "$ETC_DIR/peer.env" "$LIB_DIR/peer-apply"
if [ "$FORGET_KEY" = true ]; then
  rm -rf "$ETC_DIR"
  say "the tunnel is down and removed, and the private key is gone: take this peer out of the peers file of every gate"
else
  say "the tunnel is down and removed; the private key stays in $KEY_FILE, amneziawg-go and awg in /usr/local/bin"
fi
REMOTE_EOF

# --- Commands -------------------------------------------------------------------------------
local_sha256_check() { # <dir>
  if command -v sha256sum >/dev/null 2>&1; then (cd "$1" && sha256sum -c --quiet SHA256SUMS); else (cd "$1" && shasum -a 256 -c --quiet SHA256SUMS); fi
}
rsync_ssh() { # <rsync args...>: rsync over the same SSH options
  rsync -a -e "ssh $(printf '%q ' "${SSH_OPTS[@]}")" "$@"
}
machine_key() { # <text the machine printed>: keeps it as MACHINE_KEY when it is a public key
  MACHINE_KEY="$1"
  wg_key "$MACHINE_KEY" || die "The machine did not answer with a public key"
}

info "Machine ${SSH_TARGET}, peer ${PEER_NAME}, ${COMMAND}"
case "$COMMAND" in
  host-setup)
    if [[ -n "$BINARIES_DIR" ]]; then
      BINARIES_DIR="${BINARIES_DIR%/}"
      for f in amneziawg-go awg SHA256SUMS; do [[ -f "${BINARIES_DIR}/${f}" ]] || die "--binaries: no ${f} in ${BINARIES_DIR}"; done
      for f in amneziawg-go awg; do grep -qE "^[0-9a-f]{64} [ *]${f}\$" "${BINARIES_DIR}/SHA256SUMS" || die "--binaries: SHA256SUMS has no line for ${f}"; done
      local_sha256_check "$BINARIES_DIR" >&2 || die "--binaries: ${BINARIES_DIR} does not match its SHA256SUMS"
      if [[ "$SSH_USER" == root ]]; then
        command -v rsync >/dev/null 2>&1 || die "--binaries needs rsync on this machine"
        # shellcheck disable=SC2016  # expands on the machine, after the prelude
        on_host 'rm -rf "$LIB_DIR/staging"; install -d -m 0755 "$LIB_DIR"; install -d -m 0700 "$LIB_DIR/staging"'
        rsync_ssh "${BINARIES_DIR}/amneziawg-go" "${BINARIES_DIR}/awg" "${BINARIES_DIR}/SHA256SUMS" "${SSH_TARGET}:${LIB_DIR}/staging/"
      else
        command -v tar >/dev/null 2>&1 || die "--binaries needs tar on this machine"
        # No rsync under sudo here: a NAS's rsync may answer to its own service only. tar is on
        # every machine. Plain ustar, so that no attribute of this machine's file system travels.
        # shellcheck disable=SC2029  # SUDO_STAGE is made here and is for the login's shell there
        COPYFILE_DISABLE=1 tar --format=ustar -h -cf - -C "$BINARIES_DIR" amneziawg-go awg SHA256SUMS \
          | ssh "${SSH_OPTS[@]}" "$SSH_TARGET" "$SUDO_STAGE"
      fi
      STAGED=true
    fi
    out="$(on_host "$HOST_SETUP")" || { [[ -z "$out" ]] || printf '%s\n' "$out"; exit 1; }
    printf '%s\n' "$out"
    machine_key "$(sed -n 's/^\[peer\] public key: //p' <<<"$out")"
    for e in "${ENVS[@]}"; do
      read_peer "$e"
      if [[ "$P_KEY" == "$MACHINE_KEY" ]]; then
        info "${PEER_NAME} is in the peers of ${e} with this key"
      else
        add_peer_line "$e"
      fi
    done ;;
  up)
    machine_key "$(on_host "$PUBLIC_KEY")"
    address=""
    for e in "${ENVS[@]}"; do
      read_peer "$e"
      [[ -n "$P_KEY" ]] || die "${PEER_NAME} is not in the peers of ${e}. First: $(add_peer_line "$e")"
      [[ "$P_KEY" == "$MACHINE_KEY" ]] || die "${PEER_NAME} is in the peers of ${e} with another public key than the machine has. First: $(add_peer_line "$e")"
      [[ -z "$address" || "$P_ADDR" == "$address" ]] || die "${PEER_NAME} is ${address} in ${ENVS[0]} and ${P_ADDR} in ${e}: a device has one address in every gate"
      address="$P_ADDR"
    done
    ADDRESS_CIDR="${address}/32"
    build_settings
    CONF_B64="$(printf '%s' "$CONF" | b64)"
    # The line of --allow-in is there only with the option: without it the file is what it always was.
    ENV_B64="$({ printf 'IFACE=%s\nADDRESS=%s\nMTU=%s\nROUTES="%s"\nROUTE_PROTO=%s\n' "$IFACE" "$ADDRESS_CIDR" "$MTU" "$ROUTES" "$ROUTE_PROTO"
      [[ -z "$ALLOW_IN" ]] || printf 'ALLOW_IN="%s"\n' "$ALLOW_IN"; } | b64)"
    APPLY_B64="$(printf '%s\n' "$PEER_APPLY" | b64)"; UNIT_B64="$(render_unit | b64)"
    on_host "$UP" ;;
  status) on_host "$STATUS" ;;
  down)
    on_host "$DOWN"
    if $FORGET_KEY; then for e in ${ENVS[@]+"${ENVS[@]}"}; do echo "tools/gate/gate.sh ${e} remove-peer ${PEER_NAME}"; done; fi ;;
esac
