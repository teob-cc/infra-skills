#!/usr/bin/env bash
# Many values below are read by name only (prelude), which shellcheck cannot see.
# shellcheck disable=SC2034
set -euo pipefail

# The gate of an environment's server (docs/GATE.md): an AmneziaWG tunnel end on the host itself,
# outside Kubernetes, that operators' devices, servers, worker nodes and backup targets dial. Gates
# can be linked: a device that dials one gate then reaches the machines of every gate. It is a
# userspace amneziawg-go process under systemd, so it needs no kernel module and survives kernel
# updates. A firewall table of its own says what each kind of peer may reach; everything else that
# enters or leaves the tunnel is dropped. There is no controller and no page that hands out keys:
# the list of peers is a file in the envs repo, and this script puts it on the server.
#
# Usage: gate.sh <env> <command> [name] [flags]
#
# Reads envs/<env>/env.properties (GATE_* keys), envs/<env>/gate/peers (public keys only) and
# envs/<env>/secrets.sops/gate.conf (the server's key and the obfuscation settings).
#
# Everything on the host is done by a script sent over SSH on stdin. Values reach it as quoted
# assignments in front of that script, never on the ssh command line.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
# shellcheck disable=SC1091
source "${REPO_ROOT}/tools/provision-common.sh"

info() { echo "[info] $*" >&2; }
err() { echo "[error] $*" >&2; }
die() { err "$*"; exit 1; }

usage() {
  cat <<EOF
Usage: $(basename "$0") <env> <command> [name] [flags]

Commands:
  init                 Make the server's key and the obfuscation settings on this machine, encrypt
                       them into secrets.sops/gate.conf and write the public key to gate/server.pub.
                       Refuses when they exist.
  render               Print what "up" would put on the host: the tunnel's peers, the firewall
                       table, the systemd unit. Reads no secret and contacts nothing. With --out
                       DIR the files are written there instead, for a host that something other
                       than "up" sets up.
  host-setup           Check the host (TUN device, nftables) and, with --binaries, install
                       amneziawg-go and awg there.
  up                   Put the settings, the peers and the firewall table on the host and start the
                       gate. On a running gate only the differences are applied: tunnels of peers
                       that did not change stay up.
  status               The unit, the peers with their last handshake, what the firewall dropped.
  check                Compare the host with the files: unit, port, address, every peer, the
                       firewall table. Exits 1 on any difference. Changes nothing.
  add-peer NAME        Add a peer to gate/peers and apply. The same peer again changes nothing.
  remove-peer NAME     Take a peer out of gate/peers and apply: its tunnel ends at once.
  client-config NAME   Print the tunnel settings for the peer's own side, without a private key.
                       For a link: the add-peer call that makes this gate a link of the other one.
  down                 Stop the gate and remove its unit, settings, key and firewall table from the
                       host. The binaries stay.

Flags:
  --role ROLE          add-peer: operator, node, host, target or link (see docs/GATE.md)
  --public-key KEY     add-peer: the peer's public key; its private key never leaves the peer
  --networks LIST      add-peer, link: the networks behind the other gate, its own range first,
                       e.g. 10.91.0.0/24
  --endpoint HOST:PORT add-peer, link: where this gate dials the other one. Without it this gate
                       waits for the other to dial
  --behind LINK        add-peer, target: the machine is a peer of the gate behind that link; in
                       place of --public-key
  --lan ADDRESS        add-peer, target: the machine has no tunnel; it is at this address of the
                       gate's own network and the gate passes the ports on; in place of --public-key
  --address ADDR       add-peer: the peer's tunnel address (default: the lowest free one,
                       .50-.250 for a node or a host, .10-.49 otherwise; a link and a target
                       behind a link need it)
  --ports LIST         add-peer: what may be opened on the peer, e.g. tcp/22,udp/53
                       (target: required; node: in addition to the cluster's ports)
  --replace            add-peer: the name exists with another key, address, role or ports: take
                       the new ones
  --no-apply           add-peer, remove-peer: change the file only
  --params-from ENV    init: take the obfuscation settings of that environment's gate, so that one
                       device can reach both gates from one tunnel interface
  --rotate-key         init: replace the server's key and keep the obfuscation settings. Every
                       peer needs the new public key before it can connect again
  --binaries DIR       host-setup: a directory with amneziawg-go, awg and SHA256SUMS
  --restart            up: restart the gate (every tunnel drops for a few seconds); needed only
                       when the unit itself changed
  --peer-only          client-config: print only the [Peer] section, to add to an interface the
                       device already has
  --exit               client-config, operator: settings that send all traffic of the device
                       through the gate (needs GATE_EXIT=yes)
  --out DIR            render: write the files for the host into DIR
  --with-secret        render --out: put the private key and the obfuscation settings into
                       gate.conf (reads the secret); without it gate.conf lacks them
  --confirm ENV        down: required, the environment's name
  --ssh-host ADDR      Address of the host (default: EXTERNAL_IP)
  --ssh-user USER      Login on the host (default: root; another login needs sudo without password)
  --ssh-key PATH       SSH private key (default: ~/.ssh/id_ed25519)
  -h, --help           This help
EOF
}

# --- Arguments ------------------------------------------------------------------------------
[[ "${1:-}" == "-h" || "${1:-}" == "--help" ]] && { usage; exit 0; }
[[ $# -ge 2 ]] || { usage >&2; exit 1; }
ENV_ARG="$1"; COMMAND="$2"; shift 2
PEER_ARG=""
case "$COMMAND" in
  init|render|host-setup|up|status|check|down) ;;
  add-peer|remove-peer|client-config)
    [[ $# -ge 1 && "${1:0:1}" != "-" ]] || die "${COMMAND} needs the peer's name"
    PEER_ARG="$1"; shift ;;
  *) usage >&2; die "Unknown command: $COMMAND" ;;
esac

ROLE=""; PUBLIC_KEY=""; ADDRESS_FLAG=""; PORTS_FLAG=""; REPLACE=false; APPLY=true; PARAMS_FROM=""; ROTATE_KEY=false
NETWORKS_FLAG=""; ENDPOINT_FLAG=""; BEHIND_FLAG=""; LAN_FLAG=""; EXIT_FLAG=false; OUT_DIR=""; WITH_SECRET=false
BINARIES_DIR=""; RESTART=false; PEER_ONLY=false; CONFIRM=""; SSH_HOST_FLAG=""; SSH_USER="root"; SSH_KEY=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --role) ROLE="${2:?--role needs a role}"; shift 2 ;;
    --public-key) PUBLIC_KEY="${2:?--public-key needs a key}"; shift 2 ;;
    --address) ADDRESS_FLAG="${2:?--address needs an address}"; shift 2 ;;
    --ports) PORTS_FLAG="${2:?--ports needs a list}"; shift 2 ;;
    --networks) NETWORKS_FLAG="${2:?--networks needs a list}"; shift 2 ;;
    --endpoint) ENDPOINT_FLAG="${2:?--endpoint needs host:port}"; shift 2 ;;
    --behind) BEHIND_FLAG="${2:?--behind needs the name of a link}"; shift 2 ;;
    --lan) LAN_FLAG="${2:?--lan needs an address}"; shift 2 ;;
    --exit) EXIT_FLAG=true; shift ;;
    --out) OUT_DIR="${2:?--out needs a directory}"; shift 2 ;;
    --with-secret) WITH_SECRET=true; shift ;;
    --replace) REPLACE=true; shift ;;
    --no-apply) APPLY=false; shift ;;
    --params-from) PARAMS_FROM="${2:?--params-from needs an environment}"; shift 2 ;;
    --rotate-key) ROTATE_KEY=true; shift ;;
    --binaries) BINARIES_DIR="${2:?--binaries needs a directory}"; shift 2 ;;
    --restart) RESTART=true; shift ;;
    --peer-only) PEER_ONLY=true; shift ;;
    --confirm) CONFIRM="${2:?--confirm needs the environment name}"; shift 2 ;;
    --ssh-host) SSH_HOST_FLAG="${2:?--ssh-host needs an address}"; shift 2 ;;
    --ssh-user) SSH_USER="${2:?--ssh-user needs a login}"; shift 2 ;;
    --ssh-key) SSH_KEY="${2:?--ssh-key needs a path}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) die "Unknown flag: $1" ;;
  esac
done

# --- Config ---------------------------------------------------------------------------------
ENVS_ROOT="$(provision::envs_root)"
[[ "$ENV_ARG" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || die "Not an environment name: $ENV_ARG"
ENV_DIR="${ENVS_ROOT}/${ENV_ARG}"
ENV_FILE="${ENV_DIR}/env.properties"
[[ -f "$ENV_FILE" ]] || die "No ${ENV_FILE}"
PEERS_FILE="${ENV_DIR}/gate/peers"
SERVER_PUB_FILE="${ENV_DIR}/gate/server.pub"
SECRET_NAME="gate.conf"
SOPS_FILE="${ENV_DIR}/secrets.sops/${SECRET_NAME}"
PLAIN_FILE="${ENV_DIR}/secrets.plain/${SECRET_NAME}"

# The gate's settings come from the environment's file only, never from the operator's shell.
GATE_KEYS=(EXTERNAL_IP GATE_PORT GATE_SUBNET GATE_DEVICE_SUBNET GATE_ADDRESS GATE_MTU GATE_IFACE GATE_ENDPOINT GATE_EXIT GATE_EXIT_IFACE GATE_EXIT_DNS)
# shellcheck disable=SC1090
ENV_VALUES="$(unset "${GATE_KEYS[@]}"; source "$ENV_FILE" >/dev/null 2>&1; for k in "${GATE_KEYS[@]}"; do printf '%s\n' "${!k:-}"; done)"
i=0
for k in "${GATE_KEYS[@]}"; do i=$((i + 1)); printf -v "$k" '%s' "$(sed -n "${i}p" <<<"$ENV_VALUES")"; done

# --- Validation -----------------------------------------------------------------------------
# These values end up in a firewall table, a unit and commands on the host. Each one is held to
# the characters it needs.
ipv4() { # <value>
  local a b c d IFS=.
  [[ "$1" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]] || return 1
  read -r a b c d <<<"$1"
  ((10#$a <= 255 && 10#$b <= 255 && 10#$c <= 255 && 10#$d <= 255))
}
port() { [[ "$1" =~ ^[1-9][0-9]{0,4}$ ]] && ((10#$1 <= 65535)); }
wg_key() { [[ "$1" =~ ^[A-Za-z0-9+/]{43}=$ ]]; }
peer_name() { [[ "$1" =~ ^[a-z0-9]([a-z0-9-]{0,38}[a-z0-9])?$ ]]; }
ports_list() { # <value>: tcp/22,udp/53
  local item proto number items
  [[ "$1" =~ ^[a-z0-9/,]+$ ]] || return 1
  IFS=',' read -r -a items <<<"$1"
  for item in "${items[@]}"; do
    proto="${item%%/*}"; number="${item#*/}"
    [[ "$item" == */* && ( "$proto" == tcp || "$proto" == udp ) ]] && port "$number" || return 1
  done
}
ip_number() { # <address>: as one number
  local a b c d IFS=.
  read -r a b c d <<<"$1"
  echo $(((10#$a << 24) | (10#$b << 16) | (10#$c << 8) | 10#$d))
}
network() { # <value>: a.b.c.d/n, n from 8 to 32, written as its first address
  local bits="${1#*/}"
  [[ "$1" == */* && "$bits" =~ ^[0-9]{1,2}$ ]] && ipv4 "${1%/*}" && ((10#$bits >= 8 && 10#$bits <= 32)) || return 1
  (($(ip_number "${1%/*}") % (1 << (32 - 10#$bits)) == 0))
}
overlaps() { # <network> <network>: they share an address
  local lo1 lo2 hi1 hi2
  lo1="$(ip_number "${1%/*}")"; hi1=$((lo1 + (1 << (32 - 10#${1#*/})) - 1))
  lo2="$(ip_number "${2%/*}")"; hi2=$((lo2 + (1 << (32 - 10#${2#*/})) - 1))
  ((lo1 <= hi2 && lo2 <= hi1))
}
networks_list() { # <value>: 10.91.0.0/24,10.92.0.0/16
  local item items
  [[ "$1" =~ ^[0-9./,]+$ ]] || return 1
  IFS=',' read -r -a items <<<"$1"
  for item in "${items[@]}"; do network "$item" || return 1; done
}
endpoint() { # <value>: host:port
  [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?:[0-9]+$ ]] && port "${1##*:}"
}

[[ -n "$GATE_PORT" ]] || die "GATE_PORT is not set in ${ENV_FILE}: the UDP port that peers dial"
port "$GATE_PORT" || die "GATE_PORT: not a port: $GATE_PORT"
[[ -n "$GATE_SUBNET" ]] || die "GATE_SUBNET is not set in ${ENV_FILE}: the tunnel's network, for example 10.90.0.0/24"
{ [[ "$GATE_SUBNET" == *.0/24 ]] && ipv4 "${GATE_SUBNET%/24}"; } || die "GATE_SUBNET: a /24 written as a.b.c.0/24: $GATE_SUBNET"
SUBNET_PREFIX="${GATE_SUBNET%.0/24}"
GATE_ADDRESS="${GATE_ADDRESS:-${SUBNET_PREFIX}.1}"
in_subnet() { # <address>: a host address of GATE_SUBNET
  local last="${1##*.}"
  [[ "${1%.*}" == "$SUBNET_PREFIX" ]] && ((10#$last >= 1 && 10#$last <= 254))
}
{ ipv4 "$GATE_ADDRESS" && in_subnet "$GATE_ADDRESS"; } || die "GATE_ADDRESS: not a host address of ${GATE_SUBNET}: $GATE_ADDRESS"
# Optional: the network of devices that dial several gates and keep one address in all of them
# (an operator's laptop, a backup store). Nodes accept packets from it, so an operator reaches a
# node through the server.
DEVICE_PREFIX=""
if [[ -n "$GATE_DEVICE_SUBNET" ]]; then
  { [[ "$GATE_DEVICE_SUBNET" == *.0/24 ]] && ipv4 "${GATE_DEVICE_SUBNET%/24}"; } || die "GATE_DEVICE_SUBNET: a /24 written as a.b.c.0/24: $GATE_DEVICE_SUBNET"
  [[ "$GATE_DEVICE_SUBNET" != "$GATE_SUBNET" ]] || die "GATE_DEVICE_SUBNET is GATE_SUBNET: leave it out, or give the devices a network of their own"
  DEVICE_PREFIX="${GATE_DEVICE_SUBNET%.0/24}"
fi
in_device_subnet() { # <address>: a host address of GATE_DEVICE_SUBNET
  local last="${1##*.}"
  [[ -n "$DEVICE_PREFIX" && "${1%.*}" == "$DEVICE_PREFIX" ]] && ((10#$last >= 1 && 10#$last <= 254))
}
GATE_MTU="${GATE_MTU:-1280}"
{ [[ "$GATE_MTU" =~ ^1[234][0-9]{2}$ ]] && ((GATE_MTU >= 1280 && GATE_MTU <= 1420)); } || die "GATE_MTU: 1280 to 1420: $GATE_MTU"
GATE_IFACE="${GATE_IFACE:-gate0}"
[[ "$GATE_IFACE" =~ ^[a-z][a-z0-9]{1,13}$ ]] || die "GATE_IFACE: lower-case letters and digits, at most 14 characters: $GATE_IFACE"
GATE_ENDPOINT="${GATE_ENDPOINT:-$EXTERNAL_IP}"
[[ -z "$GATE_ENDPOINT" || "$GATE_ENDPOINT" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || die "GATE_ENDPOINT: an address or a host name: $GATE_ENDPOINT"
# Optional: operators' devices may send their Internet traffic out through this host.
case "$GATE_EXIT" in
  yes) GATE_EXIT=true ;;
  ""|no) GATE_EXIT=false ;;
  *) die "GATE_EXIT: yes or no, not '$GATE_EXIT'" ;;
esac
if $GATE_EXIT; then
  # Without GATE_EXIT_IFACE the host's own routes say where such a packet leaves.
  [[ -z "$GATE_EXIT_IFACE" || "$GATE_EXIT_IFACE" =~ ^[A-Za-z0-9_.-]{1,15}$ ]] || die "GATE_EXIT_IFACE: the name of a network interface: $GATE_EXIT_IFACE"
  [[ "$GATE_EXIT_IFACE" != "$GATE_IFACE" ]] || die "GATE_EXIT_IFACE is the tunnel interface itself: $GATE_EXIT_IFACE"
  # The resolvers a device uses while it sends everything through the gate. Its usual one is
  # often an address of the network it sits in, which the gate does not pass on.
  GATE_EXIT_DNS="${GATE_EXIT_DNS:-1.1.1.1,9.9.9.9}"
  for a in ${GATE_EXIT_DNS//,/ }; do ipv4 "$a" || die "GATE_EXIT_DNS: IPv4 addresses with commas between them: $GATE_EXIT_DNS"; done
  [[ "$GATE_EXIT_DNS" =~ ^[0-9.,]+$ ]] || die "GATE_EXIT_DNS: IPv4 addresses with commas between them: $GATE_EXIT_DNS"
else
  [[ -z "$GATE_EXIT_IFACE" && -z "$GATE_EXIT_DNS" ]] || die "GATE_EXIT_IFACE and GATE_EXIT_DNS need GATE_EXIT=yes"
fi
# Where a packet of an exit must not go: private, shared, link-local, multicast and reserved
# addresses. The server's own network, the pods and the services are among them.
PRIVATE_RANGES="0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.0.0.0/24, 192.168.0.0/16, 198.18.0.0/15, 224.0.0.0/3"
[[ -z "$PEER_ARG" ]] || peer_name "$PEER_ARG" || die "Peer name: lower-case letters, digits and '-', at most 40 characters: $PEER_ARG"

# What the cluster needs between its server and a node, and nothing else: the API and the ingress
# on the server, the kubelet and the node exporter on the node, flannel's VXLAN both ways.
NODE_TO_SERVER_TCP="443, 6443"
SERVER_TO_NODE_TCP="9100, 10250"
VXLAN_UDP="8472"
# The firewall table and the unit are one per host.
TABLE="infra_gate"
UNIT="infra-gate.service"
ETC_DIR="/etc/infra-gate"
LIB_DIR="/usr/local/lib/infra-gate"
UNIT_PATH="/etc/systemd/system/${UNIT}"
SYSCTL_PATH="/etc/sysctl.d/60-infra-gate.conf"
TUN_DEV="/dev/net/tun"
# Routes this script owns are marked with a protocol number of their own: one that no routing
# program has, so "ip route" shows the number and not the name of a program that is not there.
ROUTE_PROTO=141

# --- Peers ----------------------------------------------------------------------------------
# gate/peers: one peer a line; '#' starts a comment.
#   name operator address public-key
#   name node     address public-key [ports]
#   name host     address public-key [ports]
#   name target   address public-key|@link|lan:address ports
#   name link     address public-key networks [endpoint]
#   operator  a person's device: reaches the server, every other kind of peer of this gate and
#             everything behind a link; nothing opens a connection to it
#   node      a worker of the cluster: reaches the API, the ingress and flannel on the server;
#             the server and operators reach it; nodes reach each other for flannel only
#   host      a server that is a device of this gate: operators reach it; it reaches targets on
#             their ports and nothing else
#   target    a machine that others open connections to, on the listed ports only (a backup
#             store): the server, hosts and nodes do; it reaches nothing. "@link" in place of the
#             key: it is a peer of the gate behind that link. "lan:address": it has no tunnel, it
#             is in the server's own network and the gate passes the ports on to it
#   link      another gate. Its networks are routed to it, and what comes from them is let in
PEER_NAMES=(); PEER_ROLES=(); PEER_ADDRS=(); PEER_KEYS=(); PEER_PORTS=(); PEER_ENDS=()
# PEER_KEYS holds the fourth field as written; PEER_PORTS the fifth, which is a link's networks.
has_tunnel() { [[ "${PEER_KEYS[$1]}" != @* && "${PEER_KEYS[$1]}" != lan:* ]]; } # <index>
check_peer() { # <name> <role> <address> <key> <ports> <where> [<endpoint>]
  local name="$1" role="$2" addr="$3" key="$4" ports="$5" where="$6" end="${7:-}" net inside=false
  peer_name "$name" || die "${where}: not a peer name: $name"
  case "$role" in operator|node|host|target|link) ;; *) die "${where}: role of ${name}: operator, node, host, target or link, not '${role}'" ;; esac
  ipv4 "$addr" || die "${where}: address of ${name} is not IPv4: $addr"
  [[ "$addr" != "$GATE_ADDRESS" ]] || die "${where}: ${name} has the server's address ${addr}"
  [[ -z "$end" || "$role" == link ]] || die "${where}: more than five fields"
  case "$key" in
    @*)
      [[ "$role" == target ]] || die "${where}: ${name} is behind a link (${key}): only a target can be"
      peer_name "${key#@}" || die "${where}: ${name}: not the name of a link: ${key#@}" ;;
    lan:*)
      [[ "$role" == target ]] || die "${where}: ${name} has no tunnel (${key}): only a target can be such a machine"
      ipv4 "${key#lan:}" || die "${where}: ${name}: not an IPv4 address: ${key#lan:}" ;;
    *) wg_key "$key" || die "${where}: public key of ${name}: 44 characters of base64" ;;
  esac
  if [[ "$role" == link ]]; then
    [[ -n "$ports" ]] || die "${where}: ${name} is a link: name the networks behind the other gate, like 10.91.0.0/24"
    networks_list "$ports" || die "${where}: networks of ${name}: like 10.91.0.0/24,10.92.0.0/16, each written as its first address, not '${ports}'"
    for net in ${ports//,/ }; do
      ! overlaps "$net" "$GATE_SUBNET" || die "${where}: ${net} behind ${name} overlaps this gate's own network ${GATE_SUBNET}: every gate has a network of its own"
      [[ -z "$GATE_DEVICE_SUBNET" ]] || ! overlaps "$net" "$GATE_DEVICE_SUBNET" || die "${where}: ${net} behind ${name} overlaps GATE_DEVICE_SUBNET ${GATE_DEVICE_SUBNET}: a device that dials this gate itself is not behind another one"
      ! overlaps "${addr}/32" "$net" || inside=true
    done
    $inside || die "${where}: ${name} is a link: its address ${addr}, the other gate's own, must be in one of its networks (${ports})"
    [[ -z "$end" ]] || endpoint "$end" || die "${where}: endpoint of ${name}: host:port, not '${end}'"
    return 0
  fi
  case "$role" in
    operator) [[ -z "$ports" ]] || die "${where}: ${name} is an operator: nothing opens a connection to it, so it has no ports" ;;
    node|host) in_subnet "$addr" || die "${where}: ${name} is a ${role}: its address must be a host address of ${GATE_SUBNET}, not $addr" ;;
  esac
  case "$key" in
    @*) ;; # its address is in a network of the link: check_layout
    lan:*) in_subnet "$addr" || die "${where}: ${name} has no tunnel: the address the gate answers for it must be a host address of ${GATE_SUBNET}, not $addr" ;;
    # Nodes answer only addresses of these two networks, so a peer from anywhere else could not
    # reach one; and a route to a stray address must not appear on the server.
    *) in_subnet "$addr" || in_device_subnet "$addr" || die "${where}: address of ${name}: a host address of ${GATE_SUBNET}${GATE_DEVICE_SUBNET:+ or ${GATE_DEVICE_SUBNET}}, not $addr" ;;
  esac
  case "$role" in
    target) [[ -n "$ports" ]] || die "${where}: ${name} is a target: say what may be opened on it (ports)" ;;
  esac
  [[ -z "$ports" ]] || ports_list "$ports" || die "${where}: ports of ${name}: like tcp/22,udp/53, not '${ports}'"
}
check_free() { # <name> <address> <key> <where> <index to skip, or "">: no other peer has them
  local j
  for ((j = 0; j < ${#PEER_NAMES[@]}; j++)); do
    [[ "$j" != "$5" ]] || continue
    [[ "${PEER_NAMES[j]}" != "$1" ]] || die "$4: the name $1 is there twice"
    [[ "${PEER_ADDRS[j]}" != "$2" ]] || die "$4: $1 would have the address of ${PEER_NAMES[j]}"
    [[ "$3" == @* || "$3" == lan:* || "${PEER_KEYS[j]}" != "$3" ]] || die "$4: $1 would have the key of ${PEER_NAMES[j]}"
  done
}
# What only the whole file shows: one network behind two links, a target behind a link that is
# not there, a machine of the server's network with an address of a tunnel network.
check_layout() { # <where>
  local j k l net other lan found
  for ((j = 0; j < ${#PEER_NAMES[@]}; j++)); do
    if [[ "${PEER_ROLES[j]}" == link ]]; then
      for ((k = j + 1; k < ${#PEER_NAMES[@]}; k++)); do
        [[ "${PEER_ROLES[k]}" == link ]] || continue
        for net in ${PEER_PORTS[j]//,/ }; do
          for other in ${PEER_PORTS[k]//,/ }; do
            ! overlaps "$net" "$other" || die "$1: ${net} behind ${PEER_NAMES[j]} overlaps ${other} behind ${PEER_NAMES[k]}: a network is behind one gate only"
          done
        done
      done
    fi
    case "${PEER_KEYS[j]}" in
      @*)
        l="$(peer_index "${PEER_KEYS[j]#@}")" || die "$1: ${PEER_NAMES[j]} is behind ${PEER_KEYS[j]#@}, and no peer has that name"
        [[ "${PEER_ROLES[l]}" == link ]] || die "$1: ${PEER_NAMES[j]} is behind ${PEER_KEYS[j]#@}, which is not a link"
        found=false
        for net in ${PEER_PORTS[l]//,/ }; do ! overlaps "${PEER_ADDRS[j]}/32" "$net" || found=true; done
        $found || die "$1: ${PEER_NAMES[j]} is behind ${PEER_NAMES[l]}, and its address ${PEER_ADDRS[j]} is in none of the networks of that link (${PEER_PORTS[l]})" ;;
      lan:*)
        lan="${PEER_KEYS[j]#lan:}"
        ! overlaps "${lan}/32" "$GATE_SUBNET" || die "$1: ${PEER_NAMES[j]} is at ${lan}, an address of the tunnel's network ${GATE_SUBNET}: lan: names its address in the server's own network"
        [[ -z "$GATE_DEVICE_SUBNET" ]] || ! overlaps "${lan}/32" "$GATE_DEVICE_SUBNET" || die "$1: ${PEER_NAMES[j]} is at ${lan}, an address of GATE_DEVICE_SUBNET ${GATE_DEVICE_SUBNET}: lan: names its address in the server's own network"
        for ((k = 0; k < ${#PEER_NAMES[@]}; k++)); do
          [[ "${PEER_ROLES[k]}" == link ]] || continue
          for net in ${PEER_PORTS[k]//,/ }; do
            ! overlaps "${lan}/32" "$net" || die "$1: ${PEER_NAMES[j]} is at ${lan}, an address of ${net} behind ${PEER_NAMES[k]}: lan: names its address in the server's own network"
          done
        done ;;
    esac
  done
}
read_peers() {
  local line n=0 name role addr key ports end extra
  PEER_NAMES=(); PEER_ROLES=(); PEER_ADDRS=(); PEER_KEYS=(); PEER_PORTS=(); PEER_ENDS=()
  [[ -f "$PEERS_FILE" ]] || return 0
  while IFS= read -r line || [[ -n "$line" ]]; do
    n=$((n + 1))
    line="${line%%#*}"
    [[ "$line" =~ [^[:space:]] ]] || continue
    name=""; role=""; addr=""; key=""; ports=""; end=""; extra=""
    read -r name role addr key ports end extra <<<"$line"
    [[ -z "$extra" ]] || die "${PEERS_FILE}:${n}: more than six fields"
    check_peer "$name" "$role" "$addr" "$key" "$ports" "${PEERS_FILE}:${n}" "$end"
    check_free "$name" "$addr" "$key" "${PEERS_FILE}:${n}" ""
    PEER_NAMES+=("$name"); PEER_ROLES+=("$role"); PEER_ADDRS+=("$addr"); PEER_KEYS+=("$key"); PEER_PORTS+=("$ports"); PEER_ENDS+=("$end")
  done < "$PEERS_FILE"
  check_layout "$PEERS_FILE"
}
peer_index() { # <name>: prints the index, or returns 1
  local j
  for ((j = 0; j < ${#PEER_NAMES[@]}; j++)); do [[ "${PEER_NAMES[j]}" == "$1" ]] && { echo "$j"; return 0; }; done
  return 1
}
addrs_of() { # <role>: the addresses of its peers that have a tunnel to this gate, comma separated
  local j out=""
  for ((j = 0; j < ${#PEER_NAMES[@]}; j++)); do [[ "${PEER_ROLES[j]}" == "$1" ]] && has_tunnel "$j" && out+="${out:+, }${PEER_ADDRS[j]}"; done
  echo "$out"
}
link_networks() { # the networks behind every link, comma separated
  local j out=""
  for ((j = 0; j < ${#PEER_NAMES[@]}; j++)); do [[ "${PEER_ROLES[j]}" == link ]] && out+="${out:+, }${PEER_PORTS[j]//,/, }"; done
  echo "$out"
}
ports_of() { # <ports> <proto>: the numbers, comma separated
  local item out="" items
  [[ -n "$1" ]] || return 0
  IFS=',' read -r -a items <<<"$1"
  for item in "${items[@]}"; do [[ "${item%%/*}" == "$2" ]] && out+="${out:+, }${item#*/}"; done
  echo "$out"
}
write_peers() { # rewrites gate/peers from the arrays, keeping the comment lines at its top
  local tmp j
  mkdir -p "$(dirname "$PEERS_FILE")"
  tmp="$(mktemp "${PEERS_FILE}.XXXXXX")"
  if [[ -f "$PEERS_FILE" ]]; then sed -n '/^#/!q;p' "$PEERS_FILE" > "$tmp"; fi
  [[ -s "$tmp" ]] || printf '# Peers of the gate of %s: name role address public-key [ports]; a link has its\n# networks in place of ports, then the address to dial if this gate dials. Public keys only.\n# Managed with tools/gate/gate.sh add-peer and remove-peer; docs/GATE.md has the roles.\n' "$ENV_ARG" > "$tmp"
  for ((j = 0; j < ${#PEER_NAMES[@]}; j++)); do
    printf '%s %s %s %s%s%s\n' "${PEER_NAMES[j]}" "${PEER_ROLES[j]}" "${PEER_ADDRS[j]}" "${PEER_KEYS[j]}" "${PEER_PORTS[j]:+ ${PEER_PORTS[j]}}" "${PEER_ENDS[j]:+ ${PEER_ENDS[j]}}"
  done >> "$tmp"
  mv -f "$tmp" "$PEERS_FILE"
}

# --- What goes onto the host ----------------------------------------------------------------
sha256() { if command -v sha256sum >/dev/null 2>&1; then sha256sum | cut -c1-64; else shasum -a 256 | cut -c1-64; fi; }
b64() { base64 | tr -d '\n'; }

render_peers_conf() {
  local j
  for ((j = 0; j < ${#PEER_NAMES[@]}; j++)); do
    has_tunnel "$j" || continue
    if [[ "${PEER_ROLES[j]}" == link ]]; then
      # What the other gate may send from, and what is sent to it: its networks and nothing more.
      printf '\n[Peer]\n# %s (link)\nPublicKey = %s\nAllowedIPs = %s\n' "${PEER_NAMES[j]}" "${PEER_KEYS[j]}" "${PEER_PORTS[j]//,/, }"
      # The side that knows where the other one is dials, and keeps the path open.
      [[ -z "${PEER_ENDS[j]}" ]] || printf 'Endpoint = %s\nPersistentKeepalive = 25\n' "${PEER_ENDS[j]}"
    else
      printf '\n[Peer]\n# %s (%s)\nPublicKey = %s\nAllowedIPs = %s/32\n' "${PEER_NAMES[j]}" "${PEER_ROLES[j]}" "${PEER_KEYS[j]}" "${PEER_ADDRS[j]}"
    fi
  done
}

# Does anything pass from the tunnel to another interface of the host: an exit, or a machine of
# the server's network that the gate answers for.
has_lan() { local j; for ((j = 0; j < ${#PEER_NAMES[@]}; j++)); do [[ "${PEER_KEYS[j]}" != lan:* ]] || return 0; done; return 1; }
leaves_tunnel() { $GATE_EXIT || has_lan; }
# Does the host pass packets on at all. A gate with operators only does not.
forwards() {
  local j
  for ((j = 0; j < ${#PEER_NAMES[@]}; j++)); do [[ "${PEER_ROLES[j]}" == operator ]] || return 0; done
  $GATE_EXIT
}

# One line for each protocol of a peer's ports. <index> <text before "tcp dport"> <text after the ports>
port_rules() {
  local tcp udp
  tcp="$(ports_of "${PEER_PORTS[$1]}" tcp)"; udp="$(ports_of "${PEER_PORTS[$1]}" udp)"
  [[ -z "$tcp" ]] || printf '\t\t%s tcp dport { %s } %s comment "%s"\n' "$2" "$tcp" "$3" "${PEER_NAMES[$1]}"
  [[ -z "$udp" ]] || printf '\t\t%s udp dport { %s } %s comment "%s"\n' "$2" "$udp" "$3" "${PEER_NAMES[$1]}"
}
# The rules, without the line that carries their digest.
render_rules() {
  local operators nodes hosts targets links j out_if="oifname != \"${GATE_IFACE}\""
  operators="$(addrs_of operator)"; nodes="$(addrs_of node)"; hosts="$(addrs_of host)"; targets="$(addrs_of target)"; links="$(link_networks)"
  [[ -z "$operators" ]] || operators="elements = { ${operators} }; "
  [[ -z "$nodes" ]] || nodes="elements = { ${nodes} }; "
  [[ -z "$hosts" ]] || hosts="elements = { ${hosts} }; "
  [[ -z "$targets" ]] || targets="elements = { ${targets} }; "
  [[ -z "$links" ]] || links="elements = { ${links} }; "
  [[ -z "$GATE_EXIT_IFACE" ]] || out_if="oifname \"${GATE_EXIT_IFACE}\""
  cat <<EOF
	set operators { type ipv4_addr; ${operators}}
	set nodes { type ipv4_addr; ${nodes}}
	set hosts { type ipv4_addr; ${hosts}}
	# Targets that have a tunnel to this gate.
	set targets { type ipv4_addr; ${targets}}
	# The networks behind the other gates.
	set links { type ipv4_addr; flags interval; ${links}}
EOF
  if $GATE_EXIT; then
    cat <<EOF
	# Where a packet of the exit does not go: no network of this host, its pods or its services.
	set private { type ipv4_addr; flags interval; elements = { ${PRIVATE_RANGES} }; }
EOF
  fi
  cat <<EOF

	chain input {
		type filter hook input priority filter; policy accept;
		iifname "${GATE_IFACE}" jump from_peer
	}
	chain output {
		type filter hook output priority filter; policy accept;
		oifname "${GATE_IFACE}" jump to_peer
	}
	chain forward {
		type filter hook forward priority filter; policy accept;
		iifname "${GATE_IFACE}" oifname "${GATE_IFACE}" jump peer_to_peer
		iifname "${GATE_IFACE}" ct state established,related accept
EOF
  for ((j = 0; j < ${#PEER_NAMES[@]}; j++)); do
    [[ "${PEER_KEYS[j]}" == lan:* ]] || continue
    port_rules "$j" "iifname \"${GATE_IFACE}\" ct original ip daddr ${PEER_ADDRS[j]} ip daddr ${PEER_KEYS[j]#lan:}" "jump to_lan"
  done
  printf '\t\tiifname "%s" ct original ip daddr %s jump to_local\n' "$GATE_IFACE" "$GATE_ADDRESS"
  ! $GATE_EXIT || printf '\t\tiifname "%s" %s ip saddr @operators ip daddr != @private accept\n' "$GATE_IFACE" "$out_if"
  cat <<EOF
		iifname "${GATE_IFACE}" counter drop
		oifname "${GATE_IFACE}" jump to_peer
	}

	# A peer to the server itself.
	chain from_peer {
		ct state established,related accept
		ip saddr @operators accept
		ip saddr @links accept
		ip saddr @nodes tcp dport { ${NODE_TO_SERVER_TCP} } accept
		ip saddr @nodes udp dport ${VXLAN_UDP} accept
		icmp type echo-request limit rate 5/second accept
		counter drop
	}
	# A peer to the server's own address, where the server hands the packet to a pod or a container
	# of its own: judged as the packet to the server that the peer sent. The port is the one the
	# peer sent to, not the one the server put in.
	chain to_local {
		ip saddr @operators accept
		ip saddr @links accept
		ip saddr @nodes meta l4proto tcp ct original proto-dst { ${NODE_TO_SERVER_TCP} } accept
		counter drop
	}
	# The server, and pods on it, to a peer.
	chain to_peer {
		ct state established,related accept
		ip daddr @nodes udp dport ${VXLAN_UDP} accept
		ip daddr @nodes tcp dport { ${SERVER_TO_NODE_TCP} } accept
EOF
  for ((j = 0; j < ${#PEER_NAMES[@]}; j++)); do
    [[ -n "${PEER_PORTS[j]}" && "${PEER_ROLES[j]}" != link ]] || continue
    if [[ "${PEER_KEYS[j]}" == lan:* ]]; then
      # The server to a machine of its own network by the tunnel's address: the packet set out
      # for the tunnel, so it is judged here although it leaves by another interface.
      port_rules "$j" "ct original ip daddr ${PEER_ADDRS[j]} ip daddr ${PEER_KEYS[j]#lan:}" "accept"
    else
      port_rules "$j" "ip daddr ${PEER_ADDRS[j]}" "accept"
    fi
  done
  cat <<EOF
		icmp type echo-request accept
		counter reject with icmpx type admin-prohibited
	}
	# One peer to another through the server, and to and from the other gates. What comes from
	# another gate was judged there: that gate knows which of its peers is an operator.
	chain peer_to_peer {
		ct state established,related accept
		ip saddr @operators ip daddr @nodes accept
		ip saddr @operators ip daddr @hosts accept
		ip saddr @operators ip daddr @targets accept
		ip saddr @operators ip daddr @links accept
		ip saddr @links ip daddr @nodes accept
		ip saddr @links ip daddr @hosts accept
		ip saddr @links ip daddr @targets accept
		ip saddr @nodes ip daddr @nodes udp dport ${VXLAN_UDP} accept
EOF
  for ((j = 0; j < ${#PEER_NAMES[@]}; j++)); do
    [[ "${PEER_ROLES[j]}" == target && "${PEER_KEYS[j]}" != lan:* ]] || continue
    port_rules "$j" "ip saddr @hosts ip daddr ${PEER_ADDRS[j]}" "accept"
    port_rules "$j" "ip saddr @nodes ip daddr ${PEER_ADDRS[j]}" "accept"
  done
  cat <<EOF
		counter drop
	}
EOF
  if has_lan; then
    cat <<EOF
	# A peer to a machine of the server's own network, after its address was put in.
	chain to_lan {
		ip saddr @operators accept
		ip saddr @hosts accept
		ip saddr @nodes accept
		ip saddr @links accept
		counter drop
	}
	# The gate answers for the address of such a machine and passes the listed ports on.
	chain lan_from_peer {
		type nat hook prerouting priority dstnat; policy accept;
EOF
    for ((j = 0; j < ${#PEER_NAMES[@]}; j++)); do
      [[ "${PEER_KEYS[j]}" == lan:* ]] || continue
      port_rules "$j" "iifname \"${GATE_IFACE}\" ip daddr ${PEER_ADDRS[j]}" "dnat ip to ${PEER_KEYS[j]#lan:}"
    done
    cat <<EOF
	}
	chain lan_from_server {
		type nat hook output priority -100; policy accept;
EOF
    for ((j = 0; j < ${#PEER_NAMES[@]}; j++)); do
      [[ "${PEER_KEYS[j]}" == lan:* ]] || continue
      port_rules "$j" "oifname \"${GATE_IFACE}\" ip daddr ${PEER_ADDRS[j]}" "dnat ip to ${PEER_KEYS[j]#lan:}"
    done
    printf '\t}\n'
  fi
  if leaves_tunnel; then
    cat <<EOF
	# What leaves the tunnel for another interface goes out with the server's address there, so
	# the answer comes back to the server.
	chain leave {
		type nat hook postrouting priority srcnat; policy accept;
EOF
    for ((j = 0; j < ${#PEER_NAMES[@]}; j++)); do
      [[ "${PEER_KEYS[j]}" == lan:* ]] || continue
      port_rules "$j" "oifname != \"${GATE_IFACE}\" ct original ip daddr ${PEER_ADDRS[j]} ip daddr ${PEER_KEYS[j]#lan:}" "masquerade"
    done
    ! $GATE_EXIT || printf '\t\tiifname "%s" %s ip saddr @operators ip daddr != @private masquerade\n' "$GATE_IFACE" "$out_if"
    printf '\t}\n'
  fi
}
rules_digest() { render_rules | sha256 | cut -c1-16; }
# The file "nft -f" loads: the table is replaced in one transaction, other tables are not touched.
render_nft() {
  cat <<EOF
# Managed by infra-skills tools/gate/gate.sh. What may pass the tunnel interface ${GATE_IFACE}, and the
# address changes for what the gate lets out of it; other packets are not judged here. Changes
# made on the host are lost at the next "up".
table inet ${TABLE}
delete table inet ${TABLE}
table inet ${TABLE} {
	chain about {
		continue comment "digest $(rules_digest)"
	}
$(render_rules)
}
EOF
}

render_unit() {
  cat <<EOF
# Managed by infra-skills tools/gate/gate.sh.
[Unit]
Description=AmneziaWG gate (${GATE_IFACE})
After=network-online.target
Wants=network-online.target
# A cluster whose nodes talk over the gate must find the interface when it starts.
Before=k3s.service k3s-agent.service

[Service]
Type=simple
Environment=LOG_LEVEL=error
# The firewall table is loaded before the interface exists: no moment with a tunnel and no rules.
ExecStartPre=${LIB_DIR}/gate-apply rules
ExecStart=/usr/local/bin/amneziawg-go -f ${GATE_IFACE}
ExecStartPost=${LIB_DIR}/gate-apply start
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF
}

# A route to the interface for what is not in the gate's own network: a peer with another
# address, and the networks behind a link.
routes() {
  local j out=""
  for ((j = 0; j < ${#PEER_NAMES[@]}; j++)); do
    has_tunnel "$j" || continue
    if [[ "${PEER_ROLES[j]}" == link ]]; then out+="${out:+ }${PEER_PORTS[j]//,/ }"
    elif ! in_subnet "${PEER_ADDRS[j]}"; then out+="${out:+ }${PEER_ADDRS[j]}"; fi
  done
  echo "$out"
}
# FORWARDING is for a host that "up" does not prepare (render --out): there the one who starts the
# tunnel must see to it that the host passes packets on. The helper does not read it.
render_env() {
  local forwarding=no; ! forwards || forwarding=yes
  printf 'IFACE=%s\nADDRESS=%s/24\nMTU=%s\nPORT=%s\nROUTES="%s"\nROUTE_PROTO=%s\nFORWARDING=%s\n' "$GATE_IFACE" "$GATE_ADDRESS" "$GATE_MTU" "$GATE_PORT" "$(routes)" "$ROUTE_PROTO" "$forwarding"
}
# "name role address key allowed-ips" a line, for the peers that have a tunnel to this gate: what
# status and check compare the host with.
peers_table() {
  local j allowed
  for ((j = 0; j < ${#PEER_NAMES[@]}; j++)); do
    has_tunnel "$j" || continue
    allowed="${PEER_ADDRS[j]}/32"; [[ "${PEER_ROLES[j]}" != link ]] || allowed="${PEER_PORTS[j]}"
    printf '%s %s %s %s %s\n' "${PEER_NAMES[j]}" "${PEER_ROLES[j]}" "${PEER_ADDRS[j]}" "${PEER_KEYS[j]}" "$allowed"
  done
}

# The helper the unit calls on the host. Also run by "up" on a running gate (sync).
read -r -d '' GATE_APPLY <<'APPLY_EOF' || true
#!/usr/bin/env bash
# Managed by infra-skills tools/gate/gate.sh. Usage: gate-apply rules|start|sync
set -euo pipefail
dir="${GATE_ETC_DIR:-/etc/infra-gate}"
# shellcheck disable=SC1091
. "$dir/gate.env"
interface() {
  # Another address on the interface than the one wanted goes first.
  if [ "$(ip -4 -o address show dev "$IFACE" | awk '{print $4}')" != "$ADDRESS" ]; then
    ip -4 address flush dev "$IFACE"
    ip -4 address add "$ADDRESS" dev "$IFACE"
  fi
  ip link set dev "$IFACE" mtu "$MTU" up
  # A route is one address, or a network written with its length.
  local r have want=""
  for r in $ROUTES; do
    case "$r" in */*) ;; *) r="$r/32" ;; esac
    want="$want $r"
    ip -4 route replace "$r" dev "$IFACE" proto "$ROUTE_PROTO"
  done
  ip -4 route show dev "$IFACE" proto "$ROUTE_PROTO" | while read -r have _; do
    case "$have" in */*) ;; *) have="$have/32" ;; esac
    case "$want " in *" $have "*) ;; *) ip -4 route del "$have" dev "$IFACE" proto "$ROUTE_PROTO" ;; esac
  done
}
case "${1:-}" in
  rules) nft -f "$dir/gate.nft" ;;
  start)
    n=0
    until awg show "$IFACE" >/dev/null 2>&1; do
      n=$((n + 1)); [ "$n" -le 50 ] || { echo "amneziawg-go did not open $IFACE" >&2; exit 1; }
      sleep 0.2
    done
    # amneziawg-go opens the port the moment it gets its settings. Another program's outgoing socket
    # can hold that port for a moment: try for a few seconds before giving up.
    n=0
    until problem="$(awg setconf "$IFACE" "$dir/gate.conf" 2>&1)"; do
      n=$((n + 1)); [ "$n" -le 10 ] || { echo "$problem" >&2; exit 1; }
      sleep 0.5
    done
    interface ;;
  sync)
    # Rules first: a peer that was removed loses its rules before anything else happens.
    nft -f "$dir/gate.nft"
    awg syncconf "$IFACE" "$dir/gate.conf"
    interface ;;
  *) echo "usage: gate-apply rules|start|sync" >&2; exit 1 ;;
esac
APPLY_EOF

# --- The secret -----------------------------------------------------------------------------
# secrets.sops/gate.conf, decrypted, is the [Interface] part of the tunnel's settings: the
# server's private key and the obfuscation settings. It is held in a variable and sent to the
# host inside the script on stdin; it is never written to a file on this machine by "up".
SECRET_CONF=""
check_secret() { # <text> <where>
  local line keys=0
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    if [[ "$line" =~ ^PrivateKey\ =\ [A-Za-z0-9+/]{43}=$ ]]; then keys=$((keys + 1)); continue; fi
    [[ "$line" == "[Interface]" || "$line" =~ ^(Jc|Jmin|Jmax|S[1-4]|H[1-4])\ =\ [0-9]+(-[0-9]+)?$ ]] || die "$2: a line that is neither the key nor an obfuscation setting"
  done <<<"$1"
  [[ $keys -eq 1 ]] || die "$2: expected one PrivateKey line, found ${keys}"
}
decrypt_secret() { # <file>: prints it
  command -v sops >/dev/null 2>&1 || die "sops is not installed"
  provision::use_default_age_key 2>/dev/null || true
  sops --decrypt --input-type binary --output-type binary "$1" || die "Could not decrypt $1"
}
load_secret() {
  { set +x; } 2>/dev/null
  [[ -f "$SOPS_FILE" ]] || die "No ${SOPS_FILE}: run '$(basename "$0") ${ENV_ARG} init' first"
  SECRET_CONF="$(decrypt_secret "$SOPS_FILE")"
  check_secret "$SECRET_CONF" "$SOPS_FILE"
}
params_of() { grep -E '^(Jc|Jmin|Jmax|S[1-4]|H[1-4]) = ' <<<"$1" || true; }
server_public_key() {
  local key
  [[ -f "$SERVER_PUB_FILE" ]] || die "No ${SERVER_PUB_FILE}: run '$(basename "$0") ${ENV_ARG} init' first"
  key="$(tr -d '[:space:]' < "$SERVER_PUB_FILE")"
  wg_key "$key" || die "${SERVER_PUB_FILE} does not hold a public key"
  echo "$key"
}

rand_between() { # inclusive
  local n
  n="$(od -An -N4 -tu4 /dev/urandom | tr -d ' ')"
  echo $(($1 + n % ($2 - $1 + 1)))
}
new_params() {
  local jc jmin jmax s1 s2 h1 h2 h3 h4
  jc="$(rand_between 4 10)"; jmin="$(rand_between 40 60)"; jmax="$(rand_between 70 110)"
  s1="$(rand_between 15 150)"; s2="$(rand_between 15 150)"
  # The protocol requires S1 + 56 != S2.
  while ((s1 + 56 == s2)); do s2="$(rand_between 15 150)"; done
  h1="$(rand_between 5 2147483647)"; h2="$h1"; h3="$h1"; h4="$h1"
  while ((h2 == h1)); do h2="$(rand_between 5 2147483647)"; done
  while ((h3 == h1 || h3 == h2)); do h3="$(rand_between 5 2147483647)"; done
  while ((h4 == h1 || h4 == h2 || h4 == h3)); do h4="$(rand_between 5 2147483647)"; done
  printf 'Jc = %s\nJmin = %s\nJmax = %s\nS1 = %s\nS2 = %s\nH1 = %s\nH2 = %s\nH3 = %s\nH4 = %s\n' "$jc" "$jmin" "$jmax" "$s1" "$s2" "$h1" "$h2" "$h3" "$h4"
}

do_init() {
  local der private public params other
  { set +x; } 2>/dev/null
  command -v openssl >/dev/null 2>&1 || die "openssl is not installed"
  if [[ -f "$SOPS_FILE" ]] && ! $ROTATE_KEY; then
    die "${SOPS_FILE} exists. A new key cuts every peer off until it has the new public key: --rotate-key if that is meant"
  fi
  if $ROTATE_KEY; then
    [[ -f "$SOPS_FILE" ]] || die "--rotate-key: no ${SOPS_FILE} to rotate"
    [[ -z "$PARAMS_FROM" ]] || die "--rotate-key keeps the obfuscation settings; --params-from does not go with it"
    load_secret
    params="$(params_of "$SECRET_CONF")"
  elif [[ -n "$PARAMS_FROM" ]]; then
    [[ "$PARAMS_FROM" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || die "--params-from: not an environment name: $PARAMS_FROM"
    other="${ENVS_ROOT}/${PARAMS_FROM}/secrets.sops/${SECRET_NAME}"
    [[ -f "$other" ]] || die "--params-from: no ${other}"
    other="$(decrypt_secret "$other")"; check_secret "$other" "--params-from ${PARAMS_FROM}"
    params="$(params_of "$other")"
  else
    params="$(new_params)"
  fi
  [[ -n "$params" ]] || die "No obfuscation settings to write"

  der="$(openssl genpkey -algorithm X25519 -outform DER | b64)"
  private="$(printf '%s' "$der" | base64 -d | tail -c 32 | b64)"
  public="$(printf '%s' "$der" | base64 -d | openssl pkey -inform DER -pubout -outform DER | tail -c 32 | b64)"
  { wg_key "$private" && wg_key "$public"; } || die "openssl did not produce an X25519 key pair"

  provision::assert_plaintext_ignored "$PLAIN_FILE" || exit 1
  mkdir -p "$(dirname "$PLAIN_FILE")" "$(dirname "$SERVER_PUB_FILE")"
  (umask 077; printf '[Interface]\nPrivateKey = %s\n%s\n' "$private" "$params" > "$PLAIN_FILE")
  if ! "${REPO_ROOT}/tools/sops/encrypt.sh" "$ENV_ARG" "$SECRET_NAME" >&2; then
    rm -f "$PLAIN_FILE"; die "Encrypting ${SECRET_NAME} failed; nothing was kept"
  fi
  # The encrypted copy is the one that counts; the plaintext does not stay behind.
  rm -f "$PLAIN_FILE"
  printf '%s\n' "$public" > "$SERVER_PUB_FILE"
  info "Wrote secrets.sops/${SECRET_NAME} and gate/server.pub of ${ENV_ARG}; commit both in the envs repo"
  echo "$public"
}

# gate.conf as it is on the host, from the secret's lines and the peers.
render_conf() { # <the secret's text>
  printf '[Interface]\n'; grep -v '^\[Interface\]$' <<<"$1" | grep -v '^$'; printf 'ListenPort = %s\n' "$GATE_PORT"; render_peers_conf
}
# The files of the host in a directory of this machine, for a host that "up" does not reach.
render_out() {
  local where
  [[ ! -e "$OUT_DIR" || -d "$OUT_DIR" ]] || die "--out: not a directory: $OUT_DIR"
  mkdir -p "$OUT_DIR"
  where="$(cd "$OUT_DIR" && pwd -P)"
  if $WITH_SECRET; then
    [[ "${where}/" != "$(cd "$ENVS_ROOT" && pwd -P)/"* ]] || die "--with-secret writes the gate's private key: not into the environments' repository (${where})"
    load_secret
    { set +x; } 2>/dev/null
    (umask 077; render_conf "$SECRET_CONF" > "${where}/gate.conf")
  else
    (umask 077; { printf '# The private key and the obfuscation settings are not here: put the lines of secrets.sops/%s\n# under [Interface], or render with --with-secret.\n[Interface]\nListenPort = %s\n' "$SECRET_NAME" "$GATE_PORT"; render_peers_conf; } > "${where}/gate.conf")
  fi
  (umask 077; render_nft > "${where}/gate.nft"; render_env > "${where}/gate.env")
  printf '%s\n' "$GATE_APPLY" > "${where}/gate-apply"; chmod 0755 "${where}/gate-apply"
  render_unit > "${where}/${UNIT}"
  {
    echo "# The gate of ${ENV_ARG}, rendered by infra-skills tools/gate/gate.sh: file, its place on the host, mode."
    echo "gate.conf ${ETC_DIR}/gate.conf 0600"
    echo "gate.nft ${ETC_DIR}/gate.nft 0600"
    echo "gate.env ${ETC_DIR}/gate.env 0600"
    echo "gate-apply ${LIB_DIR}/gate-apply 0755"
    echo "${UNIT} ${UNIT_PATH} 0644"
    echo "# The host also needs: amneziawg-go and awg in /usr/local/bin, nft, ip, ${TUN_DEV}, ${GATE_PORT}/udp open."
    if forwards; then echo "# net.ipv4.ip_forward = 1: the gate passes packets on."; else echo "# No forwarding is needed."; fi
    ! leaves_tunnel || echo "# Packets leave the tunnel for another interface: another firewall of the host must let them pass."
    echo "# Where the files are in another directory, gate-apply finds them with GATE_ETC_DIR."
  } > "${where}/FILES"
  info "Wrote gate.conf$($WITH_SECRET && echo ' (with the private key)' || echo ' (without the private key)'), gate.nft, gate.env, gate-apply, ${UNIT} and FILES to ${where}"
}

do_render() {
  if [[ -n "$OUT_DIR" ]]; then render_out; return 0; fi
  echo "# host: ${ENV_ARG}   interface: ${GATE_IFACE}   address: ${GATE_ADDRESS}/24   mtu: ${GATE_MTU}   port: ${GATE_PORT}/udp"
  echo "# routes to peers outside ${GATE_SUBNET}: $(routes | sed 's/^$/<none>/')"
  if $GATE_EXIT; then
    echo "# exit: operators' devices may send their Internet traffic out through this host${GATE_EXIT_IFACE:+, by ${GATE_EXIT_IFACE}}"
  else
    echo "# exit: no"
  fi
  echo "# forwarding on the host: $(forwards && echo needed || echo 'not needed')"
  echo "# --- ${ETC_DIR}/gate.conf"
  printf '[Interface]\nPrivateKey = <from secrets.sops/%s>\nListenPort = %s\n<the obfuscation settings from secrets.sops/%s>\n' "$SECRET_NAME" "$GATE_PORT" "$SECRET_NAME"
  render_peers_conf
  echo "# --- ${ETC_DIR}/gate.nft"; render_nft
  echo "# --- ${UNIT_PATH}"; render_unit
}

do_client_config() {
  local j allowed server_key links
  j="$(peer_index "$PEER_ARG")" || die "No peer ${PEER_ARG} in ${PEERS_FILE}"
  has_tunnel "$j" || die "${PEER_ARG} has no tunnel to this gate (${PEER_KEYS[j]}): there are no settings for it"
  [[ -n "$GATE_ENDPOINT" ]] || die "No address for peers to dial: EXTERNAL_IP or GATE_ENDPOINT in ${ENV_FILE}"
  server_key="$(server_public_key)"
  if [[ "${PEER_ROLES[j]}" == link ]]; then
    # The other gate is set up from its own environment. This is its line for this gate.
    echo "# ${PEER_ARG} is another gate. In its environment, this gate is a link:"
    printf 'tools/gate/gate.sh <its environment> add-peer %s --role link --public-key %s --address %s --networks %s' "$ENV_ARG" "$server_key" "$GATE_ADDRESS" "$GATE_SUBNET"
    # One side dials. This one does when its line has the other's endpoint.
    [[ -n "${PEER_ENDS[j]}" ]] || printf ' --endpoint %s:%s' "$GATE_ENDPOINT" "$GATE_PORT"
    printf '\n'
    echo "# Both gates need the same obfuscation settings: init --params-from."
    return 0
  fi
  links="$(link_networks)"
  # What the peer sends into the tunnel, and whose packets it takes from it. The gate decides what
  # passes; these are the networks an answer may have to go to. An operator and a target may dial
  # several gates, so they do not get the device network, which those gates share.
  case "${PEER_ROLES[j]}" in
    node|host) allowed="${GATE_SUBNET}${GATE_DEVICE_SUBNET:+, ${GATE_DEVICE_SUBNET}}${links:+, ${links}}" ;;
    *) allowed="${GATE_SUBNET}${links:+, ${links}}" ;;
  esac
  if $EXIT_FLAG; then
    [[ "${PEER_ROLES[j]}" == operator ]] || die "--exit: ${PEER_ARG} is a ${PEER_ROLES[j]}; only an operator's device may use the gate as its way out"
    $GATE_EXIT || die "--exit: the gate of ${ENV_ARG} is no exit: GATE_EXIT=yes in ${ENV_FILE}, then up"
    # Everything goes into the tunnel. The gate carries no IPv6, so IPv6 ends there: the device
    # has none while this is on, and nothing leaves it beside the tunnel.
    allowed="0.0.0.0/0, ::/0"
  fi
  if ! $PEER_ONLY; then
    load_secret
    echo "# Tunnel settings of ${PEER_ARG} (${PEER_ROLES[j]}) for the gate of ${ENV_ARG}$($EXIT_FLAG && echo ', all traffic through the gate' || true)."
    echo "# The private key is made on the device and stays there. The obfuscation settings are"
    echo "# the same for every peer of this gate: treat this text as a secret."
    printf '[Interface]\nPrivateKey = <the private key of this device>\nAddress = %s/32\nMTU = %s\n' "${PEER_ADDRS[j]}" "$GATE_MTU"
    ! $EXIT_FLAG || printf 'DNS = %s\n' "${GATE_EXIT_DNS//,/, }"
    params_of "$SECRET_CONF"
    echo
  fi
  printf '[Peer]\n# gate of %s\nPublicKey = %s\nEndpoint = %s:%s\nAllowedIPs = %s\nPersistentKeepalive = 25\n' "$ENV_ARG" "$server_key" "$GATE_ENDPOINT" "$GATE_PORT" "$allowed"
}

do_add_peer() {
  local j n addr="" lo=10 hi=49 taken key fifth="$PORTS_FLAG" given=0
  [[ -n "$ROLE" ]] || die "add-peer needs --role"
  [[ -z "$PUBLIC_KEY" ]] || given=$((given + 1)); [[ -z "$BEHIND_FLAG" ]] || given=$((given + 1)); [[ -z "$LAN_FLAG" ]] || given=$((given + 1))
  [[ $given -eq 1 ]] || die "add-peer needs --public-key, or for a target without a tunnel to this gate one of --behind and --lan"
  key="$PUBLIC_KEY"; [[ -z "$BEHIND_FLAG" ]] || key="@${BEHIND_FLAG}"; [[ -z "$LAN_FLAG" ]] || key="lan:${LAN_FLAG}"
  if [[ "$ROLE" == link ]]; then
    [[ -z "$PORTS_FLAG" ]] || die "add-peer: a link has networks, not ports"
    fifth="$NETWORKS_FLAG"
  else
    [[ -z "$NETWORKS_FLAG" && -z "$ENDPOINT_FLAG" ]] || die "add-peer: --networks and --endpoint are for a link"
  fi
  if [[ -n "$ADDRESS_FLAG" ]]; then
    addr="$ADDRESS_FLAG"
  elif j="$(peer_index "$PEER_ARG")"; then
    addr="${PEER_ADDRS[j]}"
  else
    [[ "$ROLE" != link ]] || die "add-peer: a link needs --address, the other gate's own address in its network"
    [[ -z "$BEHIND_FLAG" ]] || die "add-peer: a target behind a link needs --address, the one it has in the other gate"
    [[ "$ROLE" != node && "$ROLE" != host && -z "$LAN_FLAG" ]] || { lo=50; hi=250; }
    taken=" ${GATE_ADDRESS} ${PEER_ADDRS[*]:-} "
    for ((n = lo; n <= hi; n++)); do
      [[ "$taken" == *" ${SUBNET_PREFIX}.${n} "* ]] || { addr="${SUBNET_PREFIX}.${n}"; break; }
    done
    [[ -n "$addr" ]] || die "No free address between ${SUBNET_PREFIX}.${lo} and ${SUBNET_PREFIX}.${hi}; pass --address"
  fi
  check_peer "$PEER_ARG" "$ROLE" "$addr" "$key" "$fifth" "add-peer" "$ENDPOINT_FLAG"
  if j="$(peer_index "$PEER_ARG")"; then
    if [[ "${PEER_ROLES[j]}" == "$ROLE" && "${PEER_ADDRS[j]}" == "$addr" && "${PEER_KEYS[j]}" == "$key" && "${PEER_PORTS[j]}" == "$fifth" && "${PEER_ENDS[j]}" == "$ENDPOINT_FLAG" ]]; then
      info "${PEER_ARG} is in ${PEERS_FILE} as given"
      return 0
    fi
    $REPLACE || die "${PEER_ARG} is in ${PEERS_FILE} with another role, address, key or ports: --replace takes the new ones"
    # An address or a key that another peer has is refused before the file is touched.
    check_free "$PEER_ARG" "$addr" "$key" "add-peer" "$j"
    PEER_ROLES[j]="$ROLE"; PEER_ADDRS[j]="$addr"; PEER_KEYS[j]="$key"; PEER_PORTS[j]="$fifth"; PEER_ENDS[j]="$ENDPOINT_FLAG"
  else
    check_free "$PEER_ARG" "$addr" "$key" "add-peer" ""
    PEER_NAMES+=("$PEER_ARG"); PEER_ROLES+=("$ROLE"); PEER_ADDRS+=("$addr"); PEER_KEYS+=("$key"); PEER_PORTS+=("$fifth"); PEER_ENDS+=("$ENDPOINT_FLAG")
  fi
  check_layout "add-peer"
  write_peers
  info "${PEER_ARG} (${ROLE}, ${addr}) is in ${PEERS_FILE}"
}

do_remove_peer() {
  local j k names=() roles=() addrs=() keys=() ports=() ends=()
  if ! j="$(peer_index "$PEER_ARG")"; then
    info "${PEER_ARG} is not in ${PEERS_FILE}"
    return 0
  fi
  for ((k = 0; k < ${#PEER_NAMES[@]}; k++)); do
    [[ $k -ne $j ]] || continue
    # A link goes after the targets that are behind it.
    [[ "${PEER_KEYS[k]}" != "@${PEER_ARG}" ]] || die "remove-peer: ${PEER_NAMES[k]} is behind ${PEER_ARG}: remove it first"
    names+=("${PEER_NAMES[k]}"); roles+=("${PEER_ROLES[k]}"); addrs+=("${PEER_ADDRS[k]}"); keys+=("${PEER_KEYS[k]}"); ports+=("${PEER_PORTS[k]}"); ends+=("${PEER_ENDS[k]}")
  done
  PEER_NAMES=(${names[@]+"${names[@]}"}); PEER_ROLES=(${roles[@]+"${roles[@]}"}); PEER_ADDRS=(${addrs[@]+"${addrs[@]}"})
  PEER_KEYS=(${keys[@]+"${keys[@]}"}); PEER_PORTS=(${ports[@]+"${ports[@]}"}); PEER_ENDS=(${ends[@]+"${ends[@]}"})
  write_peers
  info "${PEER_ARG} is out of ${PEERS_FILE}"
}

# --- Commands that contact nothing ------------------------------------------------------------
[[ -z "$OUT_DIR" || "$COMMAND" == render ]] || die "--out goes with render"
! $WITH_SECRET || [[ -n "$OUT_DIR" ]] || die "--with-secret goes with render --out"
! $EXIT_FLAG || [[ "$COMMAND" == client-config ]] || die "--exit goes with client-config"
read_peers
case "$COMMAND" in
  init) do_init; exit 0 ;;
  render) do_render; exit 0 ;;
  client-config) do_client_config; exit 0 ;;
  add-peer) do_add_peer; $APPLY || exit 0; COMMAND=up ;;
  remove-peer) do_remove_peer; $APPLY || exit 0; COMMAND=up ;;
  down) [[ "$CONFIRM" == "$ENV_ARG" ]] || die "down stops the gate: every peer loses its tunnel. Repeat the environment's name to go on: --confirm ${ENV_ARG}" ;;
esac

# --- SSH ------------------------------------------------------------------------------------
SSH_HOST="${SSH_HOST_FLAG:-$EXTERNAL_IP}"
[[ -n "$SSH_HOST" ]] || die "No address for the host: EXTERNAL_IP in ${ENV_FILE}, or --ssh-host"
[[ "$SSH_HOST" =~ ^[A-Za-z0-9._:-]+$ ]] || die "Not a host address: $SSH_HOST"
[[ "$SSH_USER" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "--ssh-user: not a login name: $SSH_USER"
if [[ -z "$SSH_KEY" ]]; then
  SSH_KEY="$(provision::default_ssh_key_base)" || die "No SSH key found (~/.ssh/id_ed25519 or id_rsa); pass --ssh-key"
fi
SSH_OPTS=(-o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 -i "$SSH_KEY")
SSH_TARGET="${SSH_USER}@${SSH_HOST}"
SUDO=""; [[ "$SSH_USER" == root ]] || SUDO="sudo -n "

CONF_B64=""; NFT_B64=""; ENV_B64=""; APPLY_B64=""; UNIT_B64=""; STAGED=false
FORWARDING=false; ! forwards || FORWARDING=true
LEAVES=false; ! leaves_tunnel || LEAVES=true
PEERS_TABLE="$(peers_table)"
DIGEST="$(rules_digest)"
ADDRESS_CIDR="${GATE_ADDRESS}/24"
if [[ "$COMMAND" == up ]]; then
  load_secret
  { set +x; } 2>/dev/null
  CONF_B64="$(render_conf "$SECRET_CONF" | b64)"
  NFT_B64="$(render_nft | b64)"; ENV_B64="$(render_env | b64)"; UNIT_B64="$(render_unit | b64)"
  APPLY_B64="$(printf '%s\n' "$GATE_APPLY" | b64)"
fi

# The assignments every host script starts with.
prelude() {
  local v
  for v in GATE_IFACE ADDRESS_CIDR GATE_MTU GATE_PORT TABLE UNIT UNIT_PATH SYSCTL_PATH TUN_DEV ETC_DIR LIB_DIR FORWARDING LEAVES RESTART STAGED DIGEST PEERS_TABLE \
    CONF_B64 NFT_B64 ENV_B64 APPLY_B64 UNIT_B64; do
    printf '%s=%q\n' "$v" "${!v}"
  done
}
on_host() { # <script text>: run it on the host as root
  # shellcheck disable=SC2029  # SUDO is "" or "sudo -n " and is meant to expand here
  { prelude; printf '%s\n' "$REMOTE_LIB"; printf '%s\n' "$1"; } | ssh "${SSH_OPTS[@]}" "$SSH_TARGET" "${SUDO}bash -s"
}

# --- Host scripts ---------------------------------------------------------------------------
# bash 3.2 (macOS) cannot hold a here-document inside $(...), hence read -d ''.
read -r -d '' REMOTE_LIB <<'REMOTE_EOF' || true
set -euo pipefail
export LC_ALL=C PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
say() { echo "[gate] $*"; }
refuse() { echo "[gate] ERROR: $*" >&2; exit 1; }
need_tools() { local t; for t in "$@"; do command -v "$t" >/dev/null 2>&1 || refuse "no $t on the host: run host-setup first"; done; }
# No pipe into grep -q here: under pipefail a reader that stops early turns a match into a failure.
ufw_active() { command -v ufw >/dev/null 2>&1 && grep -q '^Status: active' <<<"$(ufw status 2>/dev/null || true)"; }
# The peers the tunnel has now, "key allowed-ips endpoint handshake rx tx" a line. The first line
# of the dump is the interface with its private key: it is never read past this function.
live_peers() { awg show "$GATE_IFACE" dump | tail -n +2 | awk -F'\t' '{print $1, $4, $3, $5, $6, $7}'; }
name_of() { # <key>: the peer's name and role from the files, or "?"
  local name role addr key _
  while read -r name role addr key _; do
    [ "$key" = "$1" ] && { echo "$name ($role)"; return 0; }
  done <<<"$PEERS_TABLE"
  echo "?"
}
# A list of networks in one order, whatever order it came in.
sorted() { tr ',' '\n' <<<"$1" | sort | tr '\n' ',' | sed 's/,$//'; }
live_digest() { { nft list chain inet "$TABLE" about 2>/dev/null || true; } | sed -n 's/.*comment "digest \([0-9a-f]*\)".*/\1/p'; }
REMOTE_EOF

read -r -d '' HOST_SETUP <<'REMOTE_EOF' || true
[ -c "$TUN_DEV" ] || modprobe tun 2>/dev/null || true
[ -c "$TUN_DEV" ] || refuse "no $TUN_DEV: the userspace tunnel cannot run on this host"
if ! command -v nft >/dev/null 2>&1; then
  command -v apt-get >/dev/null 2>&1 || refuse "no nft on the host and no apt-get to install nftables with"
  say "installing nftables"
  DEBIAN_FRONTEND=noninteractive apt-get install -y -q nftables >/dev/null
fi
install -d -m 0755 "$LIB_DIR"
if [ "$STAGED" = true ]; then
  stage="$LIB_DIR/staging"
  (cd "$stage" && sha256sum -c --quiet SHA256SUMS) || refuse "the copied binaries do not match their checksums; nothing installed"
  install -m 0755 "$stage/amneziawg-go" /usr/local/bin/amneziawg-go
  install -m 0755 "$stage/awg" /usr/local/bin/awg
  install -m 0644 "$stage/SHA256SUMS" "$LIB_DIR/SHA256SUMS"
  rm -rf "$stage"
  say "installed amneziawg-go and awg in /usr/local/bin (a running gate keeps the old ones until it restarts)"
fi
for t in amneziawg-go awg; do
  if command -v "$t" >/dev/null 2>&1; then say "$t: $("$t" --version 2>&1 | head -n 1)"; else say "$t: MISSING (host-setup --binaries DIR)"; fi
done
say "nft: $(nft --version 2>&1 | head -n 1)"
if ufw_active; then say "ufw is active: 'up' opens the gate's port and interface in it"; else say "ufw is not active: open ${GATE_PORT}/udp in whatever firewall is in front of this host"; fi
REMOTE_EOF

read -r -d '' UP <<'REMOTE_EOF' || true
need_tools amneziawg-go awg nft ip systemctl base64 cmp
[ -c "$TUN_DEV" ] || refuse "no $TUN_DEV: run host-setup first"
umask 077
install -d -m 0700 "$ETC_DIR"; install -d -m 0755 "$LIB_DIR"
old_port=""; [ ! -f "$ETC_DIR/gate.env" ] || old_port="$(sed -n 's/^PORT=//p' "$ETC_DIR/gate.env")"

# The new firewall table must load before anything is replaced.
check_file="$(mktemp "$ETC_DIR/.gate.nft.XXXXXX")"
printf %s "$NFT_B64" | base64 -d > "$check_file"
if ! problem="$(nft -c -f "$check_file" 2>&1)"; then rm -f "$check_file"; refuse "nft does not accept the new firewall table; nothing changed: $problem"; fi
rm -f "$check_file"

changed=""
put() { # <base64> <path> <mode>: replace the file when its content differs
  local tmp
  tmp="$(mktemp "$2.XXXXXX")"
  printf %s "$1" | base64 -d > "$tmp"; chmod "$3" "$tmp"
  if [ -f "$2" ] && cmp -s "$tmp" "$2"; then rm -f "$tmp"; else mv -f "$tmp" "$2"; changed="$changed $(basename "$2")"; fi
}
put "$CONF_B64" "$ETC_DIR/gate.conf" 0600
put "$NFT_B64" "$ETC_DIR/gate.nft" 0600
put "$ENV_B64" "$ETC_DIR/gate.env" 0600
put "$APPLY_B64" "$LIB_DIR/gate-apply" 0755
put "$UNIT_B64" "$UNIT_PATH" 0644

if [ "$FORWARDING" = true ] && [ "$(sysctl -n net.ipv4.ip_forward)" != 1 ]; then
  # Peers reach each other, another gate or the Internet through the server.
  printf 'net.ipv4.ip_forward = 1\n' > "$SYSCTL_PATH"; chmod 0644 "$SYSCTL_PATH"
  sysctl -q -w net.ipv4.ip_forward=1
fi
if ufw_active; then
  ufw allow "$GATE_PORT/udp" comment "infra-gate" >/dev/null
  # ufw lets the interface through; the table of the gate decides what passes it.
  ufw allow in on "$GATE_IFACE" comment "infra-gate" >/dev/null
  ufw route allow in on "$GATE_IFACE" out on "$GATE_IFACE" comment "infra-gate" >/dev/null
  # An exit, or a machine of the server's network: packets leave the tunnel for another interface.
  if [ "$LEAVES" = true ]; then ufw route allow in on "$GATE_IFACE" comment "infra-gate" >/dev/null
  else ufw route delete allow in on "$GATE_IFACE" >/dev/null 2>&1 || true; fi
  if [ -n "$old_port" ] && [ "$old_port" != "$GATE_PORT" ]; then ufw delete allow "$old_port/udp" >/dev/null 2>&1 || true; fi
fi

case "$changed" in *"$UNIT"*) systemctl daemon-reload ;; esac
systemctl enable "$UNIT" >/dev/null 2>&1
if systemctl is-active --quiet "$UNIT"; then
  if [ "$RESTART" = true ]; then
    say "restarting the gate: every tunnel drops for a few seconds"
    systemctl restart "$UNIT"
  else
    "$LIB_DIR/gate-apply" sync
    case "$changed" in *"$UNIT"*|*gate-apply*) say "the unit or its helper changed: it takes effect at the next restart (up --restart)" ;; esac
  fi
else
  systemctl start "$UNIT"
fi

n=0
until awg show "$GATE_IFACE" listen-port >/dev/null 2>&1 && [ -n "$(ip link show dev "$GATE_IFACE" up 2>/dev/null || true)" ]; do
  n=$((n + 1)); [ "$n" -le 25 ] || refuse "the gate did not come up: journalctl -u $UNIT"
  sleep 0.2
done
[ "$(awg show "$GATE_IFACE" listen-port)" = "$GATE_PORT" ] || refuse "the gate listens on another port than $GATE_PORT"
say "up: $GATE_IFACE $ADDRESS_CIDR, ${GATE_PORT}/udp, $(live_peers | wc -l | tr -d ' ') peer(s); changed:${changed:- nothing}"
ufw_active || say "ufw is not active: ${GATE_PORT}/udp must be open in whatever firewall is in front of this host"
if [ -r /proc/sys/net/ipv4/ip_local_port_range ] && read -r low high < /proc/sys/net/ipv4/ip_local_port_range && [ "$GATE_PORT" -ge "$low" ] && [ "$GATE_PORT" -le "$high" ]; then
  say "note: ${GATE_PORT} is in the range this host gives to outgoing connections (${low}-${high}); a program that holds it when the gate starts delays the start. A port below ${low} cannot be taken that way"
fi
REMOTE_EOF

read -r -d '' STATUS <<'REMOTE_EOF' || true
say "unit: $(systemctl is-active "$UNIT" 2>/dev/null || true), $(systemctl is-enabled "$UNIT" 2>/dev/null || true)"
if ! command -v awg >/dev/null 2>&1 || ! awg show "$GATE_IFACE" listen-port >/dev/null 2>&1; then say "the interface $GATE_IFACE is not there"; exit 0; fi
say "interface: $GATE_IFACE $(ip -4 -o address show dev "$GATE_IFACE" | awk '{print $4}'), port $(awg show "$GATE_IFACE" listen-port)/udp"
now="$(date +%s)"
live_peers | while read -r key allowed endpoint handshake rx tx; do
  if [ "$handshake" = 0 ]; then seen="never"; else seen="$((now - handshake)) s ago"; fi
  say "peer $(name_of "$key"): $allowed, from $endpoint, handshake $seen, received $rx B, sent $tx B"
done
say "dropped by the firewall table (packets):"
nft list table inet "$TABLE" 2>/dev/null | awk '/^\tchain /{c=$2} /counter packets/{for(i=1;i<=NF;i++) if($i=="packets") print "  " c ": " $(i+1)}' || true
REMOTE_EOF

read -r -d '' CHECK <<'REMOTE_EOF' || true
problems=0
problem() { echo "[gate] PROBLEM: $*"; problems=$((problems + 1)); }
need_tools awg nft ip systemctl sysctl
systemctl is-active --quiet "$UNIT" || problem "the unit $UNIT is not active"
systemctl is-enabled --quiet "$UNIT" 2>/dev/null || problem "the unit $UNIT does not start at boot"
if awg show "$GATE_IFACE" listen-port >/dev/null 2>&1; then
  port="$(awg show "$GATE_IFACE" listen-port)"
  [ "$port" = "$GATE_PORT" ] || problem "listens on $port/udp, the files say $GATE_PORT"
  addr="$(ip -4 -o address show dev "$GATE_IFACE" | awk '{print $4}')"
  [ "$addr" = "$ADDRESS_CIDR" ] || problem "address is '$addr', the files say $ADDRESS_CIDR"
  mtu="$(ip -o link show dev "$GATE_IFACE" | sed -n 's/.* mtu \([0-9]*\).*/\1/p')"
  [ "$mtu" = "$GATE_MTU" ] || problem "MTU is $mtu, the files say $GATE_MTU"
  live="$(live_peers)"
  # Every peer the tunnel has must be in the files with this address, and the other way round.
  while read -r key allowed _; do
    [ -n "$key" ] || continue
    want=""
    while read -r name role addr fkey nets; do [ "$fkey" = "$key" ] && want="$nets"; done <<<"$PEERS_TABLE"
    if [ -z "$want" ]; then problem "the tunnel has a peer that is not in the files: $key ($allowed)"
    elif [ "$(sorted "$allowed")" != "$(sorted "$want")" ]; then problem "$(name_of "$key") may send from $allowed, the files say $want"; fi
  done <<<"$live"
  while read -r name role addr fkey _; do
    [ -n "$name" ] || continue
    awk -v k="$fkey" '$1 == k { found = 1 } END { exit !found }' <<<"$live" || problem "$name ($role) is in the files and not in the tunnel"
  done <<<"$PEERS_TABLE"
else
  problem "the interface $GATE_IFACE is not there"
fi
if [ "$FORWARDING" = true ] && [ "$(sysctl -n net.ipv4.ip_forward)" != 1 ]; then problem "the host does not pass packets on (net.ipv4.ip_forward is not 1)"; fi
loaded="$(live_digest)"
if [ -z "$loaded" ]; then problem "the firewall table $TABLE is not loaded"
elif [ "$loaded" != "$DIGEST" ]; then problem "the firewall table is not the one the files give (loaded $loaded, files $DIGEST)"; fi
if [ -f "$ETC_DIR/gate.conf" ]; then
  [ "$(stat -c %a "$ETC_DIR/gate.conf")" = 600 ] || problem "$ETC_DIR/gate.conf is readable by others than root"
fi
if [ "$problems" -gt 0 ]; then say "$problems problem(s). 'up' puts the files on the host again."; exit 1; fi
say "the host matches the files: $(grep -c . <<<"$PEERS_TABLE" || true) peer(s), firewall table $DIGEST"
REMOTE_EOF

read -r -d '' DOWN <<'REMOTE_EOF' || true
if grep -q "^$UNIT" <<<"$(systemctl list-unit-files "$UNIT" 2>/dev/null || true)"; then
  systemctl disable --now "$UNIT" >/dev/null 2>&1 || true
fi
port=""; [ ! -f "$ETC_DIR/gate.env" ] || port="$(sed -n 's/^PORT=//p' "$ETC_DIR/gate.env")"
rm -f "$UNIT_PATH" "$SYSCTL_PATH"
systemctl daemon-reload
if command -v nft >/dev/null 2>&1 && nft list table inet "$TABLE" >/dev/null 2>&1; then nft delete table inet "$TABLE"; fi
if ufw_active; then
  [ -z "$port" ] || ufw delete allow "$port/udp" >/dev/null 2>&1 || true
  ufw delete allow in on "$GATE_IFACE" >/dev/null 2>&1 || true
  ufw route delete allow in on "$GATE_IFACE" out on "$GATE_IFACE" >/dev/null 2>&1 || true
  ufw route delete allow in on "$GATE_IFACE" >/dev/null 2>&1 || true
fi
# The server's key goes with the settings.
rm -rf "$ETC_DIR" "$LIB_DIR/gate-apply"
say "the gate is down and removed; amneziawg-go and awg stay in /usr/local/bin"
REMOTE_EOF

# --- Commands -------------------------------------------------------------------------------
local_sha256_check() { # <dir>
  if command -v sha256sum >/dev/null 2>&1; then (cd "$1" && sha256sum -c --quiet SHA256SUMS); else (cd "$1" && shasum -a 256 -c --quiet SHA256SUMS); fi
}
rsync_ssh() { # <rsync args...>: rsync over the same SSH options, as root on the host
  local rp=(); [[ -z "$SUDO" ]] || rp=(--rsync-path "sudo -n rsync")
  rsync -a -e "ssh $(printf '%q ' "${SSH_OPTS[@]}")" ${rp[@]+"${rp[@]}"} "$@"
}

info "Host ${SSH_TARGET}, gate of ${ENV_ARG}, ${COMMAND}"
case "$COMMAND" in
  host-setup)
    if [[ -n "$BINARIES_DIR" ]]; then
      command -v rsync >/dev/null 2>&1 || die "--binaries needs rsync on this machine"
      BINARIES_DIR="${BINARIES_DIR%/}"
      for f in amneziawg-go awg SHA256SUMS; do [[ -f "${BINARIES_DIR}/${f}" ]] || die "--binaries: no ${f} in ${BINARIES_DIR}"; done
      for f in amneziawg-go awg; do grep -qE "^[0-9a-f]{64} [ *]${f}\$" "${BINARIES_DIR}/SHA256SUMS" || die "--binaries: SHA256SUMS has no line for ${f}"; done
      local_sha256_check "$BINARIES_DIR" >&2 || die "--binaries: ${BINARIES_DIR} does not match its SHA256SUMS"
      # shellcheck disable=SC2016  # expands on the host, after the prelude
      on_host 'rm -rf "$LIB_DIR/staging"; install -d -m 0755 "$LIB_DIR"; install -d -m 0700 "$LIB_DIR/staging"'
      rsync_ssh "${BINARIES_DIR}/amneziawg-go" "${BINARIES_DIR}/awg" "${BINARIES_DIR}/SHA256SUMS" "${SSH_TARGET}:${LIB_DIR}/staging/"
      STAGED=true
    fi
    on_host "$HOST_SETUP" ;;
  up) on_host "$UP" ;;
  status) on_host "$STATUS" ;;
  check) on_host "$CHECK" ;;
  down) on_host "$DOWN" ;;
esac
