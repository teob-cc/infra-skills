#!/usr/bin/env bash
# Many values below are read by name only (prelude, the switch loops), which shellcheck cannot see.
# shellcheck disable=SC2034
set -euo pipefail

# KVM guests on a host of an environment (docs/KVM-GUESTS.md): create a guest from a cloud image and
# cloud-init, publish ports of it on the host, back it up while it runs, prove that the backup
# boots, and build the guest again from a backup.
#
# Usage: guest.sh <env> <guest> <command> [flags]
#
# Reads envs/<env>/guests/<guest>/guest.properties, and next to it authorized_keys (public keys of
# the guest's login) or user-data.yml (a cloud-config of your own, used as it is).
# The host is the environment's server (EXTERNAL_IP of envs/<env>/env.properties), or the worker
# named by KVM_HOST in guest.properties (envs/<env>/<KVM_HOST>/env.properties).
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
Usage: $(basename "$0") <env> <guest> <command> [flags]

Commands:
  render        Print what "up" would put on the host: cloud-init files, the virt-install call,
                the port-forward units. Contacts nothing.
  host-setup    Install qemu, libvirt and the tools this script calls on the host, and start the
                libvirt network.
  up            Create the guest when it is not there: download the image, build the disk and the
                cloud-init seed, define and start it. Always: reserve its address, set autostart,
                install the port forwards. A guest that exists keeps its disk and definition.
  status        State, address, forwards, disk and backup sets.
  backup        Copy the disk of the running guest at one point in time, compressed, with the
                guest's definition and checksums, into BACKUP_DIR/<guest>/<UTC time> on the host.
  boot-test     Start a backup set in a throwaway guest without a network and wait for its login
                prompt. The set is not written to.
  restore       Build the guest from a backup set. Refuses when the guest or its disk exists.
  down          Shut the guest down and remove its definition, its forwards and its address
                reservation. The disk stays.

Flags:
  --set NAME            boot-test, restore: the backup set (default: the newest)
  --fetch DIR           backup: afterwards copy the set to DIR/<guest>/<set> on this machine and
                        compare the checksums there
  --push DIR            restore: first copy the set DIR (a directory with SHA256SUMS) to the host
  --fresh-seed          restore: build the cloud-init seed from the config, not from the set
  --confirm GUEST       down: required, the guest's name
  --force               down: power the guest off when it does not shut down in two minutes
  --ssh-host ADDR       Address of the host (default: EXTERNAL_IP, or the address in VLAN_IP when
                        the host's env.properties has SSH_VIA=tailscale)
  --ssh-user USER       Login on the host (default: root; another login needs sudo without password)
  --ssh-key PATH        SSH private key (default: ~/.ssh/id_ed25519)
  -h, --help            This help
EOF
}

# --- Arguments ------------------------------------------------------------------------------
[[ "${1:-}" == "-h" || "${1:-}" == "--help" ]] && { usage; exit 0; }
[[ $# -ge 3 ]] || { usage >&2; exit 1; }
ENV_ARG="$1"; GUEST="$2"; COMMAND="$3"; shift 3

SET_NAME=""; FETCH_DIR=""; PUSH_DIR=""; FRESH_SEED=false; CONFIRM=""; FORCE=false
SSH_HOST_FLAG=""; SSH_USER="root"; SSH_KEY=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --set) SET_NAME="${2:?--set needs a name}"; shift 2 ;;
    --fetch) FETCH_DIR="${2:?--fetch needs a directory}"; shift 2 ;;
    --push) PUSH_DIR="${2:?--push needs a directory}"; shift 2 ;;
    --fresh-seed) FRESH_SEED=true; shift ;;
    --confirm) CONFIRM="${2:?--confirm needs the guest name}"; shift 2 ;;
    --force) FORCE=true; shift ;;
    --ssh-host) SSH_HOST_FLAG="${2:?--ssh-host needs an address}"; shift 2 ;;
    --ssh-user) SSH_USER="${2:?--ssh-user needs a login}"; shift 2 ;;
    --ssh-key) SSH_KEY="${2:?--ssh-key needs a path}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) die "Unknown flag: $1" ;;
  esac
done
case "$COMMAND" in
  render|host-setup|up|status|backup|boot-test|restore|down) ;;
  *) usage >&2; die "Unknown command: $COMMAND" ;;
esac

# --- Config ---------------------------------------------------------------------------------
ENVS_ROOT="$(provision::envs_root)"
ENV_DIR="${ENVS_ROOT}/${ENV_ARG}"
GUEST_DIR="${ENV_DIR}/guests/${GUEST}"
GUEST_FILE="${GUEST_DIR}/guest.properties"
[[ -f "${ENV_DIR}/env.properties" ]] || die "No ${ENV_DIR}/env.properties"
[[ -f "$GUEST_FILE" ]] || die "No ${GUEST_FILE} (docs/KVM-GUESTS.md lists its keys)"

# A guest's settings come from its own file only, never from the operator's shell.
unset KVM_HOST IMAGE_URL IMAGE_CHECKSUM OS_VARIANT FIRMWARE VCPUS MEMORY_MIB DISK_GIB CPU_MODEL MAC IP NETWORK \
  AUTOSTART LOGIN_USER LOGIN_SUDO INSTANCE_ID FORWARDS STORAGE_DIR BACKUP_DIR BOOT_TEST_SECONDS \
  EXTERNAL_IP VLAN_IP SSH_VIA
# shellcheck disable=SC1090,SC1091
source "$GUEST_FILE"
HOST_FILE="${ENV_DIR}/env.properties"
if [[ -n "${KVM_HOST:-}" ]]; then
  [[ "$KVM_HOST" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || die "KVM_HOST: not a host directory name: $KVM_HOST"
  HOST_FILE="${ENV_DIR}/${KVM_HOST}/env.properties"
  [[ -f "$HOST_FILE" ]] || die "No ${HOST_FILE} (KVM_HOST=${KVM_HOST})"
fi
# Only the host's addresses are taken from its file; the subshell keeps the rest of it out.
# shellcheck disable=SC1090
HOST_ADDRS="$(unset EXTERNAL_IP VLAN_IP SSH_VIA; source "$HOST_FILE" >/dev/null 2>&1; printf '%s\n%s\n%s\n' "${EXTERNAL_IP:-}" "${VLAN_IP:-}" "${SSH_VIA:-}")"
HOST_EXTERNAL_IP="$(sed -n 1p <<<"$HOST_ADDRS")"
HOST_VLAN_IP="$(sed -n 2p <<<"$HOST_ADDRS")"; HOST_VLAN_IP="${HOST_VLAN_IP%%/*}"
HOST_SSH_VIA="$(sed -n 3p <<<"$HOST_ADDRS")"

OS_VARIANT="${OS_VARIANT:-}"; FIRMWARE="${FIRMWARE:-bios}"; VCPUS="${VCPUS:-2}"; MEMORY_MIB="${MEMORY_MIB:-2048}"; DISK_GIB="${DISK_GIB:-20}"
CPU_MODEL="${CPU_MODEL:-host-passthrough}"; NETWORK="${NETWORK:-default}"; AUTOSTART="${AUTOSTART:-true}"
LOGIN_USER="${LOGIN_USER:-admin}"; LOGIN_SUDO="${LOGIN_SUDO:-true}"; INSTANCE_ID="${INSTANCE_ID:-${GUEST}-001}"
FORWARDS="${FORWARDS:-}"; STORAGE_DIR="${STORAGE_DIR:-/data/kvm}"; BACKUP_DIR="${BACKUP_DIR:-/data/kvm-backup}"
IMAGE_URL="${IMAGE_URL:-}"; IMAGE_CHECKSUM="${IMAGE_CHECKSUM:-}"; IP="${IP:-}"; MAC="${MAC:-}"
BOOT_TEST_SECONDS="${BOOT_TEST_SECONDS:-300}"

# --- Validation -----------------------------------------------------------------------------
# These values end up in file names, unit names, XML attributes and virt-install options on the
# host, where a comma or a quote changes the meaning. Each one is held to the characters it needs.
ipv4() { # <value>
  local a b c d IFS=.
  [[ "$1" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]] || return 1
  read -r a b c d <<<"$1"
  ((10#$a <= 255 && 10#$b <= 255 && 10#$c <= 255 && 10#$d <= 255))
}
port() { [[ "$1" =~ ^[1-9][0-9]{0,4}$ ]] && ((10#$1 <= 65535)); }
[[ "$GUEST" =~ ^[a-z0-9]([a-z0-9-]{0,38}[a-z0-9])?$ ]] || die "Guest name: lower-case letters, digits and '-', at most 40 characters: $GUEST"
[[ "$VCPUS" =~ ^[1-9][0-9]{0,2}$ ]] || die "VCPUS: not a number: $VCPUS"
[[ "$MEMORY_MIB" =~ ^[1-9][0-9]{2,6}$ ]] || die "MEMORY_MIB: not a number of MiB: $MEMORY_MIB"
[[ "$DISK_GIB" =~ ^[1-9][0-9]{0,4}$ ]] || die "DISK_GIB: not a number of GiB: $DISK_GIB"
[[ "$BOOT_TEST_SECONDS" =~ ^[1-9][0-9]{1,3}$ ]] || die "BOOT_TEST_SECONDS: not a number of seconds: $BOOT_TEST_SECONDS"
[[ "$CPU_MODEL" =~ ^[A-Za-z0-9._+-]+$ ]] || die "CPU_MODEL: not a CPU model name: $CPU_MODEL"
[[ -z "$OS_VARIANT" || "$OS_VARIANT" =~ ^[a-z0-9._-]+$ ]] || die "OS_VARIANT: not an osinfo name: $OS_VARIANT"
[[ "$FIRMWARE" == bios || "$FIRMWARE" == uefi ]] || die "FIRMWARE: bios or uefi, not '$FIRMWARE'"
[[ "$NETWORK" =~ ^[A-Za-z0-9._-]+$ ]] || die "NETWORK: not a libvirt network name: $NETWORK"
[[ "$LOGIN_USER" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "LOGIN_USER: not a login name: $LOGIN_USER"
[[ "$INSTANCE_ID" =~ ^[A-Za-z0-9._-]+$ ]] || die "INSTANCE_ID: letters, digits, '.', '_' and '-' only: $INSTANCE_ID"
for sw in AUTOSTART LOGIN_SUDO; do
  [[ "${!sw}" == true || "${!sw}" == false ]] || die "$sw: true or false, not '${!sw}'"
done
for d in STORAGE_DIR BACKUP_DIR; do
  [[ "${!d}" =~ ^/[A-Za-z0-9._/-]+$ && "${!d}" != *..* ]] || die "$d: an absolute path of letters, digits, '.', '_', '-' and '/': ${!d}"
done
[[ -z "$IP" ]] || ipv4 "$IP" || die "IP: not an IPv4 address: $IP"
if [[ -z "$MAC" ]]; then
  # Stable per environment and guest, in the range libvirt uses for KVM guests.
  if command -v sha256sum >/dev/null 2>&1; then h="$(printf '%s/%s' "$ENV_ARG" "$GUEST" | sha256sum)"; else h="$(printf '%s/%s' "$ENV_ARG" "$GUEST" | shasum -a 256)"; fi
  MAC="52:54:00:${h:0:2}:${h:2:2}:${h:4:2}"
fi
[[ "$MAC" =~ ^52:54:00(:[0-9a-f]{2}){3}$ ]] || die "MAC: 52:54:00:xx:xx:xx in lower case: $MAC"
[[ -z "$IMAGE_URL" || "$IMAGE_URL" =~ ^https://[A-Za-z0-9._~/:+%-]+$ ]] || die "IMAGE_URL: an https URL without query: $IMAGE_URL"
[[ -z "$IMAGE_CHECKSUM" || "$IMAGE_CHECKSUM" =~ ^(sha256:[0-9a-f]{64}|sha512:[0-9a-f]{128})$ ]] || die "IMAGE_CHECKSUM: sha256:<64 hex> or sha512:<128 hex>"
[[ -z "$SET_NAME" || "$SET_NAME" =~ ^[A-Za-z0-9._-]+$ ]] || die "--set: not a backup set name: $SET_NAME"

# FORWARDS: "[bind:]hostport:guestport,..." -> "bind:hostport:guestport ..."
FORWARDS_NORM=""
if [[ -n "$FORWARDS" ]]; then
  [[ -n "$IP" ]] || die "FORWARDS needs IP: a forward points at a fixed address of the guest"
  IFS=',' read -r -a fw_items <<<"$FORWARDS"
  seen_ports=" "
  for item in "${fw_items[@]}"; do
    IFS=':' read -r -a p <<<"$item"
    case "${#p[@]}" in
      2) bind="0.0.0.0"; hp="${p[0]}"; gp="${p[1]}" ;;
      3) bind="${p[0]}"; hp="${p[1]}"; gp="${p[2]}" ;;
      *) die "FORWARDS: '[bind:]hostport:guestport', not '$item'" ;;
    esac
    ipv4 "$bind" || die "FORWARDS: bind address is not IPv4 in '$item'"
    { port "$hp" && port "$gp"; } || die "FORWARDS: not a port in '$item'"
    [[ "$seen_ports" != *" $hp "* ]] || die "FORWARDS: host port $hp twice"
    seen_ports+="$hp "
    FORWARDS_NORM+="${FORWARDS_NORM:+ }${bind}:${hp}:${gp}"
  done
fi

GUEST_PATH="${STORAGE_DIR}/${GUEST}"
UNIT_PREFIX="kvm-guest-${GUEST}-fwd-"

# --- What goes onto the host ----------------------------------------------------------------
render_meta_data() {
  printf 'instance-id: %s\nlocal-hostname: %s\n' "$INSTANCE_ID" "$GUEST"
}

render_user_data() {
  if [[ -f "${GUEST_DIR}/user-data.yml" ]]; then
    [[ "$(head -n 1 "${GUEST_DIR}/user-data.yml")" == "#cloud-config" ]] || die "${GUEST_DIR}/user-data.yml: the first line must be #cloud-config"
    cat "${GUEST_DIR}/user-data.yml"
    return
  fi
  local keys="${GUEST_DIR}/authorized_keys" line n=0
  [[ -f "$keys" ]] || die "No ${keys} (public keys of ${LOGIN_USER}) and no user-data.yml"
  printf '#cloud-config\nhostname: %s\nusers:\n  - name: %s\n    groups: [sudo]\n    shell: /bin/bash\n    lock_passwd: true\n' "$GUEST" "$LOGIN_USER"
  # A locked password and membership of sudo alone cannot become root: sudo would ask for the password.
  [[ "$LOGIN_SUDO" == true ]] && printf '    sudo: "ALL=(ALL) NOPASSWD:ALL"\n'
  printf '    ssh_authorized_keys:\n'
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ -z "$line" || "$line" == \#* ]] && continue
    [[ "$line" =~ ^(ssh-(ed25519|rsa)|ecdsa-sha2-nistp[0-9]+|sk-(ssh-ed25519|ecdsa-sha2-nistp256)@openssh\.com)\ [A-Za-z0-9+/=]+(\ [A-Za-z0-9@._:+-]+)*$ ]] \
      || die "${keys}: not a public key line (type, key, optional comment): ${line:0:40}..."
    printf '      - %s\n' "$line"; n=$((n + 1))
  done <"$keys"
  ((n > 0)) || die "${keys}: no public key in it"
  printf 'ssh_pwauth: false\npackage_update: false\n'
}

forward_unit() { # <bind> <host port> <guest port>
  cat <<EOF
[Unit]
Description=KVM guest ${GUEST}: ${1}:${2} on the host to ${IP}:${3} (tools/kvm/guest.sh)
After=network-online.target libvirtd.service
Wants=network-online.target

[Service]
ExecStart=/usr/bin/socat TCP-LISTEN:${2},bind=${1},fork,reuseaddr TCP:${IP}:${3}
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
}

BOOT_ARG=hd; [[ "$FIRMWARE" == uefi ]] && BOOT_ARG=uefi,hd
# virt-install refuses to go on without an OS name unless told that a guess is good enough.
OSINFO_ARG="detect=on,require=off"; [[ -n "$OS_VARIANT" ]] && OSINFO_ARG="$OS_VARIANT"
# The commas are part of virt-install's option values.
# shellcheck disable=SC2054
VIRT_ARGS=(--name "$GUEST" --memory "$MEMORY_MIB" --vcpus "$VCPUS" --cpu "$CPU_MODEL" --machine q35 --boot "$BOOT_ARG" --import
  --osinfo "$OSINFO_ARG"
  --disk "path=${GUEST_PATH}/disk.qcow2,format=qcow2,bus=virtio"
  --disk "path=${GUEST_PATH}/seed.img,device=disk,bus=virtio,format=raw,readonly=on"
  --network "network=${NETWORK},model=virtio,mac=${MAC}"
  --graphics none --console pty,target_type=serial
  --channel unix,target_type=virtio,name=org.qemu.guest_agent.0
  --rng /dev/urandom --noautoconsole)
[[ "$AUTOSTART" == true ]] && VIRT_ARGS+=(--autostart)

b64() { base64 | tr -d '\n'; }

if [[ "$COMMAND" == render ]]; then
  echo "# host: ${KVM_HOST:-$ENV_ARG}   guest directory: ${GUEST_PATH}"
  echo "# --- meta-data.yml"; render_meta_data
  echo "# --- user-data.yml"; render_user_data
  echo "# --- address"; echo "network=${NETWORK} mac=${MAC} ip=${IP:-<from DHCP, not reserved>}"
  echo "# --- image"; echo "${IMAGE_URL:-<none: the guest can only be made by restore>} ${IMAGE_CHECKSUM:-<no checksum>}"
  echo "# --- virt-install"; printf 'virt-install'; printf ' %q' "${VIRT_ARGS[@]}"; echo
  for f in $FORWARDS_NORM; do
    IFS=':' read -r bind hp gp <<<"$f"
    echo "# --- /etc/systemd/system/${UNIT_PREFIX}${hp}.service"; forward_unit "$bind" "$hp" "$gp"
  done
  exit 0
fi

# --- SSH ------------------------------------------------------------------------------------
SSH_HOST="$HOST_EXTERNAL_IP"
[[ "$HOST_SSH_VIA" == tailscale ]] && SSH_HOST="$HOST_VLAN_IP"
[[ -n "$SSH_HOST_FLAG" ]] && SSH_HOST="$SSH_HOST_FLAG"
[[ -n "$SSH_HOST" ]] || die "No address for the host: EXTERNAL_IP in ${HOST_FILE}, or --ssh-host"
[[ "$SSH_HOST" =~ ^[A-Za-z0-9._:-]+$ ]] || die "Not a host address: $SSH_HOST"
[[ "$SSH_USER" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "--ssh-user: not a login name: $SSH_USER"
if [[ -z "$SSH_KEY" ]]; then
  SSH_KEY="$(provision::default_ssh_key_base)" || die "No SSH key found (~/.ssh/id_ed25519 or id_rsa); pass --ssh-key"
fi
SSH_OPTS=(-o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 -i "$SSH_KEY")
SSH_TARGET="${SSH_USER}@${SSH_HOST}"
SUDO=""; [[ "$SSH_USER" == root ]] || SUDO="sudo -n "

# The assignments every host script starts with.
prelude() {
  local v
  for v in GUEST NETWORK STORAGE_DIR BACKUP_DIR GUEST_PATH UNIT_PREFIX IMAGE_URL IMAGE_CHECKSUM DISK_GIB MAC IP \
    AUTOSTART MEMORY_MIB VCPUS CPU_MODEL BOOT_ARG OSINFO_ARG SET_NAME FRESH_SEED FORCE BOOT_TEST_SECONDS META_B64 USER_B64; do
    printf '%s=%q\n' "$v" "${!v}"
  done
  printf 'VIRT_ARGS=('; printf '%q ' "${VIRT_ARGS[@]}"; printf ')\n'
  printf 'FORWARD_UNITS=('; [[ ${#FORWARD_UNITS[@]} -eq 0 ]] || printf '%q ' "${FORWARD_UNITS[@]}"; printf ')\n'
}

on_host() { # <script text>: run it on the host as root
  # shellcheck disable=SC2029  # SUDO is "" or "sudo -n " and is meant to expand here
  { prelude; printf '%s\n' "$REMOTE_LIB"; printf '%s\n' "$1"; } | ssh "${SSH_OPTS[@]}" "$SSH_TARGET" "${SUDO}bash -s"
}

META_B64=""; USER_B64=""; FORWARD_UNITS=()
case "$COMMAND" in
  up|restore)
    META_B64="$(render_meta_data | b64)"
    user_data="$(render_user_data)"; USER_B64="$(printf '%s\n' "$user_data" | b64)"
    ;;
esac
for f in $FORWARDS_NORM; do
  IFS=':' read -r bind hp gp <<<"$f"
  FORWARD_UNITS+=("${UNIT_PREFIX}${hp}.service:${hp}:$(forward_unit "$bind" "$hp" "$gp" | b64)")
done

# --- Host scripts ---------------------------------------------------------------------------
# bash 3.2 (macOS) cannot hold a here-document inside $(...), hence read -d ''.
read -r -d '' REMOTE_LIB <<'REMOTE_EOF' || true
set -euo pipefail
export LIBVIRT_DEFAULT_URI=qemu:///system LC_ALL=C
# Disks, seeds and backups hold what the guest holds: readable by root only. libvirt hands a
# guest's own files to its qemu user when the guest starts.
umask 077
say() { echo "[kvm-guest] $*"; }
refuse() { echo "[kvm-guest] ERROR: $*" >&2; exit 1; }
need_tools() { local t; for t in "$@"; do command -v "$t" >/dev/null 2>&1 || refuse "no $t on the host: run host-setup first"; done; }
# Creates the directories that are missing. One that exists keeps its owner and mode: install -d
# would reset both, on a directory that may hold other guests.
make_dirs() { local d; for d in "$@"; do [ -d "$d" ] || install -d -m 0711 "$d"; done; }
domain_exists() { virsh dominfo "$GUEST" >/dev/null 2>&1; }
domain_state() { virsh domstate "$GUEST" 2>/dev/null | head -n 1; }
# "<target> <source>" of each disk the guest writes to. The cloud-init seed is attached read-only.
writable_disks() {
  local dev
  virsh dumpxml "$GUEST" --xpath "//disk[@device='disk'][not(readonly)]/target/@dev" 2>/dev/null | sed -n 's/.*dev="\([^"]*\)".*/\1/p' | while read -r dev; do
    echo "$dev $(virsh domblklist "$GUEST" | awk -v d="$dev" '$1==d{print $2}')"
  done
}

write_seed() {
  need_tools cloud-localds
  printf '%s' "$META_B64" | base64 -d > "$GUEST_PATH/meta-data.yml"
  printf '%s' "$USER_B64" | base64 -d > "$GUEST_PATH/user-data.yml"
  cloud-localds "$GUEST_PATH/seed.img" "$GUEST_PATH/user-data.yml" "$GUEST_PATH/meta-data.yml"
}

# A forward points at a fixed address, so the guest's address is reserved in the libvirt network.
# Without it the address is whatever lease dnsmasq hands out and the forward breaks when it changes.
reserve_ip() {
  [ -n "$IP" ] || return 0
  local xml cur other entry="<host mac='$MAC' name='$GUEST' ip='$IP'/>"
  xml="$(virsh net-dumpxml "$NETWORK" --inactive)"
  cur="$(grep -F "mac='$MAC'" <<<"$xml" || true)"
  if [ -z "$cur" ]; then
    other="$(grep -F "<host " <<<"$xml" | grep -F "ip='$IP'" || true)"
    [ -z "$other" ] || refuse "address $IP is reserved for another guest in network $NETWORK:$other"
    other="$(virsh net-dhcp-leases "$NETWORK" | awk -v ip="$IP" -v mac="$MAC" '{sub(/\/.*/, "", $5)} $5==ip && $3!=mac {print $3}')"
    [ -z "$other" ] || refuse "address $IP is leased to $other in network $NETWORK right now: choose another IP"
    virsh net-update "$NETWORK" add-last ip-dhcp-host "$entry" --live --config >/dev/null
    say "reserved $IP for $MAC in network $NETWORK"
  elif ! grep -qF "ip='$IP'" <<<"$cur"; then
    virsh net-update "$NETWORK" modify ip-dhcp-host "$entry" --live --config >/dev/null
    say "reservation changed to $IP: the guest takes it at its next DHCP renewal or reboot"
  fi
}

apply_forwards() {
  local item unit hp text f want=" " changed
  need_tools socat ss
  for item in ${FORWARD_UNITS[@]+"${FORWARD_UNITS[@]}"}; do
    unit="${item%%:*}"; item="${item#*:}"; hp="${item%%:*}"; text="$(printf '%s' "${item#*:}" | base64 -d)"
    f="/etc/systemd/system/$unit"; want+="$unit "; changed=false
    if [ ! -f "$f" ] || [ "$(cat "$f")" != "$text" ]; then
      if ! systemctl is-active -q "$unit" && [ -n "$(ss -Hltn "sport = :$hp")" ]; then
        refuse "port $hp on the host already has a listener that is not $unit: $(ss -Hltnp "sport = :$hp" | awk '{print $NF}' | head -n 1)"
      fi
      printf '%s\n' "$text" > "$f"; chmod 0644 "$f"; changed=true
    fi
    systemctl daemon-reload
    systemctl enable -q "$unit"
    if [ "$changed" = true ]; then systemctl restart "$unit"; say "forward $unit installed"; else systemctl start "$unit"; fi
  done
  for f in /etc/systemd/system/"$UNIT_PREFIX"*.service; do
    [ -e "$f" ] || continue
    unit="$(basename "$f")"
    case "$want" in *" $unit "*) continue ;; esac
    systemctl disable -q --now "$unit" 2>/dev/null || true
    rm -f "$f"; systemctl daemon-reload
    say "forward $unit removed: it is not in FORWARDS"
  done
}

define_guest() {
  need_tools virt-install
  virsh net-info "$NETWORK" >/dev/null 2>&1 || refuse "no libvirt network $NETWORK on the host"
  reserve_ip
  local out
  out="$(virt-install "${VIRT_ARGS[@]}" 2>&1)" || refuse "virt-install: $out"
  say "guest $GUEST defined and started"
}

settle() { # what "up" and "restore" always do
  reserve_ip
  if [ "$AUTOSTART" = true ]; then virsh autostart "$GUEST" >/dev/null; else virsh autostart --disable "$GUEST" >/dev/null; fi
  apply_forwards
}

pick_set() { # sets S to the backup set directory
  local base="$BACKUP_DIR/$GUEST"
  if [ -n "$SET_NAME" ]; then
    S="$base/$SET_NAME"
  else
    # The newest complete one: SHA256SUMS is written last.
    S="$(find "$base" -mindepth 2 -maxdepth 2 -type f -name SHA256SUMS 2>/dev/null | sort | tail -n 1)"; S="${S%/SHA256SUMS}"
  fi
  { [ -n "$S" ] && [ -f "$S/SHA256SUMS" ] && [ -f "$S/disk.qcow2" ]; } || refuse "no backup set ${SET_NAME:-} under $base (a set has disk.qcow2 and SHA256SUMS)"
  say "backup set $S: comparing checksums"
  (cd "$S" && sha256sum -c --quiet SHA256SUMS) || refuse "the files in $S do not match its SHA256SUMS"
}
REMOTE_EOF

read -r -d '' HOST_SETUP <<'REMOTE_EOF' || true
export DEBIAN_FRONTEND=noninteractive
command -v apt-get >/dev/null 2>&1 || refuse "host-setup knows apt-get only; install qemu, libvirt, virtinst, cloud-image-utils, socat and zstd by hand"
apt-get update -qq
apt-get install -y -qq qemu-system-x86 qemu-utils libvirt-daemon-system virtinst cloud-image-utils socat zstd curl >/dev/null
virsh net-info "$NETWORK" >/dev/null 2>&1 || refuse "libvirt has no network $NETWORK; define it first"
virsh net-autostart "$NETWORK" >/dev/null
# Not "virsh | grep -q": under pipefail grep leaving early can fail the pipe.
grep -qE '^Active: +yes' <<<"$(virsh net-info "$NETWORK")" || virsh net-start "$NETWORK" >/dev/null
[ -c /dev/kvm ] || refuse "no /dev/kvm: this host cannot run KVM guests (virtualisation off in the firmware, or a VM without nested virtualisation)"
say "host ready: $(virsh version | grep -E 'Running hypervisor' | sed 's/^Running hypervisor: //'), network $NETWORK active"
REMOTE_EOF

read -r -d '' UP <<'REMOTE_EOF' || true
if domain_exists; then
  say "guest $GUEST exists ($(domain_state)): its disk and definition stay as they are"
else
  [ ! -e "$GUEST_PATH/disk.qcow2" ] || refuse "$GUEST_PATH/disk.qcow2 exists but no guest $GUEST is defined: move it away first"
  [ -n "$IMAGE_URL" ] || refuse "IMAGE_URL is not set: this guest can only be made by restore"
  need_tools virsh qemu-img curl
  make_dirs "$STORAGE_DIR" "$GUEST_PATH" "$STORAGE_DIR/_images"
  img="$STORAGE_DIR/_images/${IMAGE_URL##*/}"
  if [ ! -s "$img" ]; then
    say "downloading $IMAGE_URL"
    curl -fsSL --retry 3 -o "$img.partial" "$IMAGE_URL"
    mv "$img.partial" "$img"
  fi
  if [ -n "$IMAGE_CHECKSUM" ]; then
    echo "${IMAGE_CHECKSUM#*:}  $img" | "${IMAGE_CHECKSUM%%:*}sum" -c --quiet - \
      || refuse "$img does not match IMAGE_CHECKSUM (delete the file to download it again)"
  else
    say "WARNING: no IMAGE_CHECKSUM: the image is used as downloaded, unchecked"
  fi
  # A full copy, not an overlay: the guest's disk then needs no second file to be backed up or moved.
  qemu-img convert -O qcow2 "$img" "$GUEST_PATH/disk.qcow2.partial"
  qemu-img resize -q "$GUEST_PATH/disk.qcow2.partial" "${DISK_GIB}G"
  mv "$GUEST_PATH/disk.qcow2.partial" "$GUEST_PATH/disk.qcow2"
  write_seed
  define_guest
fi
settle
REMOTE_EOF

read -r -d '' STATUS <<'REMOTE_EOF' || true
if ! domain_exists; then
  say "guest $GUEST is not defined on this host"
else
  virsh dominfo "$GUEST" | grep -E '^(State|CPU\(s\)|Max memory|Autostart):'
  lease="$(virsh domifaddr "$GUEST" --source lease 2>/dev/null | awk '/ipv4/{sub(/\/.*/, "", $4); print $4; exit}')"
  echo "Address:        ${lease:-none} (configured: ${IP:-not reserved})"
  [ -z "$IP" ] || [ -z "$lease" ] || [ "$lease" = "$IP" ] || echo "WARNING: the guest holds $lease, the forwards point at $IP"
  writable_disks | while read -r _ src; do
    qemu-img info -U --backing-chain "$src" | grep -E '^(image|virtual size|disk size):' | sed 's/^/Disk:           /'
  done
  timeout 10 virsh qemu-agent-command "$GUEST" '{"execute":"guest-ping"}' >/dev/null 2>&1 \
    && echo "Guest agent:    answers (a backup freezes the filesystems)" \
    || echo "Guest agent:    does not answer (a backup is a point-in-time copy, as after a power cut)"
fi
for f in /etc/systemd/system/"$UNIT_PREFIX"*.service; do
  [ -e "$f" ] || continue
  echo "Forward:        $(basename "$f") $(systemctl is-active "$(basename "$f")" || true): $(sed -n 's/^ExecStart=[^ ]* //p' "$f")"
done
echo "Backup sets in $BACKUP_DIR/$GUEST:"
find "$BACKUP_DIR/$GUEST" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort | while read -r s; do
  echo "  $(basename "$s")  $(du -sh "$s" | cut -f1)"
done
REMOTE_EOF

read -r -d '' BACKUP <<'REMOTE_EOF' || true
need_tools virsh qemu-img sha256sum
domain_exists || refuse "guest $GUEST is not defined on this host"
state="$(domain_state)"
disks="$(writable_disks)"
[ "$(grep -c . <<<"$disks")" = 1 ] || refuse "this backup handles a guest with exactly one writable disk; $GUEST has: $(tr '\n' ' ' <<<"$disks")"
DEV="${disks%% *}"; SRC="${disks#* }"
TS="$(date -u +%Y-%m-%dT%H%MZ)"; B="$BACKUP_DIR/$GUEST/$TS"
[ ! -e "$B" ] || refuse "$B exists already"
make_dirs "$BACKUP_DIR" "$BACKUP_DIR/$GUEST" "$B"
# The compressed copy cannot be larger than what the disk and its backing files hold now.
need="$(qemu-img info -U --backing-chain "$SRC" | sed -n 's/^image: //p' | xargs -d '\n' du -cb | tail -n 1 | cut -f1)"
avail="$(df -B1 --output=avail "$B" | tail -n 1)"
if [ "$avail" -lt "$need" ]; then
  rmdir "$B"
  refuse "$BACKUP_DIR has $((avail >> 30)) GiB free and the disk of $GUEST holds up to $((need >> 30)) GiB"
fi

uuid="$(virsh domuuid "$GUEST")"
aa_files="/etc/apparmor.d/libvirt/libvirt-$uuid.files"
aa_saved=""; job=false; frozen=false; sock=""; done=false
cleanup() {
  if [ "$frozen" = true ]; then virsh domfsthaw "$GUEST" >/dev/null 2>&1 || true; frozen=false; fi
  if [ "$job" = true ]; then virsh domjobabort "$GUEST" >/dev/null 2>&1 || true; job=false; fi
  [ -z "$sock" ] || rm -f "$sock"
  rm -f "$B/scratch.qcow2" "$B/disk.qcow2.partial"
  if [ -n "$aa_saved" ]; then
    if cp -p "$aa_saved" "$aa_files" && apparmor_parser -r "${aa_files%.files}"; then
      rm -f "$aa_saved"; aa_saved=""
    else
      echo "[kvm-guest] WARNING: could not put $aa_files back; its original is $aa_saved" >&2
    fi
  fi
  # A set that did not finish is not a set: leave nothing that looks like one.
  if [ "$done" != true ] && [ -z "$aa_saved" ]; then rm -f "$B/backup.xml"; rmdir "$B" 2>/dev/null || true; fi
}
trap cleanup EXIT

# <source> [format]: -f keeps qemu-img from guessing the format from what the guest wrote to its disk.
convert() { nice -n 10 ionice -c3 qemu-img convert ${2:+-f "$2"} -c -W -m 8 -O qcow2 -o compression_type=zstd "$1" "$B/disk.qcow2.partial"; }
SRC_FORMAT="$(virsh dumpxml "$GUEST" --xpath "//disk[target/@dev='$DEV']/driver/@type" 2>/dev/null | sed -n 's/.*type="\([^"]*\)".*/\1/p' | head -n 1)"
case "$SRC_FORMAT" in qcow2|raw) ;; *) SRC_FORMAT="" ;; esac

case "$state" in
  running)
    # Pull mode: qemu serves the disk as it is at this moment over a socket and keeps the blocks the
    # guest overwrites meanwhile in a scratch file. Reading from the socket straight into the
    # compressed copy needs no uncompressed second copy on the host.
    domdir="$(find /var/lib/libvirt/qemu -maxdepth 1 -type d -name "domain-$(virsh domid "$GUEST")-*" | head -n 1)"
    [ -n "$domdir" ] || refuse "cannot find libvirt's directory of the running guest"
    sock="$domdir/backup-$TS.sock"
    {
      echo '<domainbackup mode="pull">'
      echo "  <server transport=\"unix\" socket=\"$sock\"/>"
      echo '  <disks>'
      echo "    <disk name=\"$DEV\" backup=\"yes\" type=\"file\"><scratch file=\"$B/scratch.qcow2\"/></disk>"
      virsh domblklist "$GUEST" --details | awk -v d="$DEV" 'NR>2 && $3!="" && $3!=d {print "    <disk name=\"" $3 "\" backup=\"no\"/>"}'
      echo '  </disks>'
      echo '</domainbackup>'
    } > "$B/backup.xml"
    if timeout 20 virsh domfsfreeze "$GUEST" >/dev/null 2>&1; then frozen=true; fi
    if ! out="$(virsh backup-begin "$GUEST" "$B/backup.xml" 2>&1)"; then
      # A guest that was started under an AppArmor profile stays confined by it, but libvirt extends
      # the profile for the scratch file only while its AppArmor driver is on. With
      # security_driver = "none" set after the guest started, qemu is refused the file. Then add
      # the one file the way libvirt would, and put the profile list back when the backup ends.
      qpid="$(pgrep -f "guest=${GUEST}[, ]" | head -n 1 || true)"
      confined="$(cat "/proc/${qpid:-0}/attr/current" 2>/dev/null || true)"
      if [ "${confined%% *}" = "libvirt-$uuid" ] && [ -f "$aa_files" ] && [ -x /usr/lib/libvirt/virt-aa-helper ]; then
        aa_saved="$B/apparmor.files.orig"; cp -p "$aa_files" "$aa_saved"
        virsh dumpxml "$GUEST" | /usr/lib/libvirt/virt-aa-helper -r -u "libvirt-$uuid" -F "$B/scratch.qcow2" 2>/dev/null
        say "AppArmor profile of the guest extended for the scratch file until the backup ends"
        out="$(virsh backup-begin "$GUEST" "$B/backup.xml" 2>&1)" || refuse "backup-begin: $out"
      else
        refuse "backup-begin: $out"
      fi
    fi
    job=true
    if [ "$frozen" = true ]; then virsh domfsthaw "$GUEST" >/dev/null; frozen=false; how="filesystems frozen through the guest agent while the copy was started"; else how="point in time, as after a power cut (the guest agent did not answer)"; fi
    say "copying $DEV of the running guest ($how)"
    convert "nbd+unix:///$DEV?socket=$sock" raw
    ;;
  "shut off")
    how="the guest was shut off"
    say "copying $SRC of the stopped guest"
    convert "$SRC" "$SRC_FORMAT"
    ;;
  *) refuse "guest $GUEST is '$state': back it up running or shut off" ;;
esac
qemu-img check -q "$B/disk.qcow2.partial" || refuse "qemu-img check found errors in the copy"
mv "$B/disk.qcow2.partial" "$B/disk.qcow2"
done=true; cleanup; trap - EXIT
[ -z "$aa_saved" ] || refuse "the AppArmor file list of the guest was not put back (see the warning above)"

mkdir "$B/host"
virsh dumpxml --inactive "$GUEST" > "$B/host/domain.xml"
virsh net-dumpxml --inactive "$NETWORK" > "$B/host/network-$NETWORK.xml" 2>/dev/null || true
qemu-img info -U --backing-chain "$SRC" > "$B/host/disk-chain.txt"
srcdir="$(dirname "$SRC")"
for f in seed.img meta-data.yml user-data.yml; do [ ! -f "$srcdir/$f" ] || cp -p "$srcdir/$f" "$B/host/"; done
# Forwards made by this script, and units made by hand that carry the guest's name.
for f in /etc/systemd/system/*"$GUEST"*.service; do [ ! -f "$f" ] || cp -p "$f" "$B/host/"; done
{
  echo "guest: $GUEST"
  echo "taken: $TS"
  echo "consistency: $how"
  echo "host: $(hostname) / $(virsh version | sed -n 's/^Running hypervisor: //p')"
  echo "disk.qcow2: $(qemu-img info "$B/disk.qcow2" | sed -n 's/^virtual size: //p'), no backing file, zstd-compressed"
} > "$B/MANIFEST.txt"
sums="$(cd "$B" && find . -type f | sed 's#^\./##' | sort | xargs -d '\n' sha256sum)"
printf '%s\n' "$sums" > "$B/SHA256SUMS"
say "backup set $B: $(du -sh "$B" | cut -f1)"
echo "BACKUP_SET=$B"
REMOTE_EOF

read -r -d '' BOOT_TEST <<'REMOTE_EOF' || true
need_tools virsh virt-install qemu-img
pick_set
T="$S/.boot-test"; name="$GUEST-boot-test"
[ ! -e "$T" ] || refuse "$T is left over from an earlier test: look at it and remove it"
! virsh dominfo "$name" >/dev/null 2>&1 || refuse "a guest $name exists already"
make_dirs "$T"
# libvirt hands the files a guest opens to its qemu user and does not always give them back.
owner="$(stat -c %u:%g "$S/disk.qcow2")"
end_test() {
  virsh destroy "$name" >/dev/null 2>&1 || true
  chown "$owner" "$S/disk.qcow2"
  rm -f "$T/overlay.qcow2" "$T/seed.img" "$T/console.log"; rmdir "$T" 2>/dev/null || true
}
trap end_test EXIT
# The guest writes to an overlay; the set is opened read-only. No network: the copy of a running
# service must not answer for it, call out, or take its address.
qemu-img create -q -f qcow2 -F qcow2 -b "$S/disk.qcow2" "$T/overlay.qcow2"
args=(--name "$name" --transient --memory "$MEMORY_MIB" --vcpus "$VCPUS" --cpu "$CPU_MODEL" --machine q35 --boot "$BOOT_ARG" --import
  --osinfo "$OSINFO_ARG" --disk "path=$T/overlay.qcow2,format=qcow2,bus=virtio"
  --network none --graphics none --serial "file,path=$T/console.log" --noautoconsole)
# With the seed of the set cloud-init finds the instance it already knows and does not wait for one.
if [ -f "$S/host/seed.img" ]; then cp "$S/host/seed.img" "$T/seed.img"; args+=(--disk "path=$T/seed.img,device=disk,bus=virtio,format=raw,readonly=on"); fi
out="$(virt-install "${args[@]}" 2>&1)" || refuse "virt-install: $out"
say "started $name from $S without a network; waiting up to ${BOOT_TEST_SECONDS}s for a login prompt on its console"
ok=false
for _ in $(seq 1 "$((BOOT_TEST_SECONDS / 5))"); do
  if grep -aq 'login:' "$T/console.log" 2>/dev/null; then ok=true; break; fi
  [ "$(virsh domstate "$name" 2>/dev/null | head -n 1)" = running ] || break
  sleep 5
done
if [ "$ok" = true ]; then
  say "BOOT TEST PASSED: $(grep -a 'login:' "$T/console.log" | tail -n 1 | tr -d '\r')"
else
  echo "[kvm-guest] last lines of the console:" >&2; tail -n 15 "$T/console.log" 2>/dev/null | tr -d '\r' >&2 || true
  refuse "BOOT TEST FAILED: no login prompt from $S within ${BOOT_TEST_SECONDS}s"
fi
REMOTE_EOF

read -r -d '' RESTORE <<'REMOTE_EOF' || true
need_tools virsh qemu-img
! domain_exists || refuse "guest $GUEST exists on this host: restore does not overwrite it (remove it with down, and move its disk away)"
[ ! -e "$GUEST_PATH/disk.qcow2" ] || refuse "$GUEST_PATH/disk.qcow2 exists: move it away first"
pick_set
make_dirs "$STORAGE_DIR" "$GUEST_PATH"
say "writing $GUEST_PATH/disk.qcow2 from $S"
qemu-img convert -O qcow2 "$S/disk.qcow2" "$GUEST_PATH/disk.qcow2.partial"
mv "$GUEST_PATH/disk.qcow2.partial" "$GUEST_PATH/disk.qcow2"
if [ "$FRESH_SEED" = true ] || [ ! -f "$S/host/seed.img" ]; then
  write_seed
else
  # The seed of the set carries the instance id the guest already knows, so cloud-init does not
  # run its first-boot steps again.
  for f in seed.img meta-data.yml user-data.yml; do [ ! -f "$S/host/$f" ] || cp -p "$S/host/$f" "$GUEST_PATH/"; done
fi
define_guest
settle
REMOTE_EOF

read -r -d '' DOWN <<'REMOTE_EOF' || true
for f in /etc/systemd/system/"$UNIT_PREFIX"*.service; do
  [ -e "$f" ] || continue
  systemctl disable -q --now "$(basename "$f")" 2>/dev/null || true
  rm -f "$f"; say "forward $(basename "$f") removed"
done
systemctl daemon-reload
if domain_exists; then
  if [ "$(domain_state)" = running ]; then
    virsh shutdown "$GUEST" >/dev/null
    for _ in $(seq 1 24); do [ "$(domain_state)" = running ] || break; sleep 5; done
    if [ "$(domain_state)" = running ]; then
      [ "$FORCE" = true ] || refuse "guest $GUEST did not shut down in two minutes; --force powers it off"
      virsh destroy "$GUEST" >/dev/null
    fi
  fi
  virsh undefine "$GUEST" --nvram >/dev/null 2>&1 || virsh undefine "$GUEST" >/dev/null
  say "guest $GUEST removed from libvirt"
else
  say "guest $GUEST was not defined"
fi
cur="$(virsh net-dumpxml "$NETWORK" --inactive 2>/dev/null | grep -F "mac='$MAC'" || true)"
if [ -n "$cur" ]; then
  virsh net-update "$NETWORK" delete ip-dhcp-host "${cur#"${cur%%[! ]*}"}" --live --config >/dev/null
  say "address reservation removed"
fi
say "the disk stays in $GUEST_PATH, backup sets stay in $BACKUP_DIR/$GUEST"
REMOTE_EOF

# --- Commands -------------------------------------------------------------------------------
local_sha256_check() { # <dir>
  if command -v sha256sum >/dev/null 2>&1; then (cd "$1" && sha256sum -c --quiet SHA256SUMS); else (cd "$1" && shasum -a 256 -c --quiet SHA256SUMS); fi
}
rsync_ssh() { # <rsync args...>: rsync over the same SSH options, as root on the host
  local rp=(); [[ -z "$SUDO" ]] || rp=(--rsync-path "sudo -n rsync")
  rsync -a --partial -e "ssh $(printf '%q ' "${SSH_OPTS[@]}")" ${rp[@]+"${rp[@]}"} "$@"
}

info "Host ${SSH_TARGET}, guest ${GUEST}, ${COMMAND}"
case "$COMMAND" in
  host-setup) on_host "$HOST_SETUP" ;;
  up) on_host "$UP" ;;
  status) on_host "$STATUS" ;;
  boot-test) on_host "$BOOT_TEST" ;;
  backup)
    if [[ -n "$FETCH_DIR" ]]; then
      command -v rsync >/dev/null 2>&1 || die "--fetch needs rsync on this machine"
      [[ -d "$FETCH_DIR" ]] || die "--fetch: no directory $FETCH_DIR"
    fi
    out="$(on_host "$BACKUP" | tee /dev/stderr)"
    set_path="$(sed -n 's/^BACKUP_SET=//p' <<<"$out" | tail -n 1)"
    [[ -n "$set_path" ]] || die "The host did not report a backup set"
    if [[ -n "$FETCH_DIR" ]]; then
      dest="${FETCH_DIR%/}/${GUEST}/$(basename "$set_path")"
      mkdir -p "$dest"
      info "Copying ${set_path} to ${dest}"
      rsync_ssh "${SSH_TARGET}:${set_path}/" "${dest}/"
      local_sha256_check "$dest" || die "Checksums of ${dest} do not match: the copy is not good"
      info "Copy in ${dest} matches the checksums of the set"
    fi
    ;;
  restore)
    if [[ -n "$PUSH_DIR" ]]; then
      command -v rsync >/dev/null 2>&1 || die "--push needs rsync on this machine"
      [[ -f "${PUSH_DIR%/}/SHA256SUMS" && -f "${PUSH_DIR%/}/disk.qcow2" ]] || die "--push: ${PUSH_DIR} is not a backup set (disk.qcow2, SHA256SUMS)"
      SET_NAME="$(basename "${PUSH_DIR%/}")"
      [[ "$SET_NAME" =~ ^[A-Za-z0-9._-]+$ ]] || die "--push: the directory name is not a backup set name: $SET_NAME"
      info "Copying ${PUSH_DIR} to ${BACKUP_DIR}/${GUEST}/${SET_NAME} on the host"
      # shellcheck disable=SC2016  # expands on the host, after the prelude
      on_host 'make_dirs "$BACKUP_DIR" "$BACKUP_DIR/$GUEST" "$BACKUP_DIR/$GUEST/$SET_NAME"'
      rsync_ssh "${PUSH_DIR%/}/" "${SSH_TARGET}:${BACKUP_DIR}/${GUEST}/${SET_NAME}/"
    fi
    on_host "$RESTORE"
    ;;
  down)
    [[ "$CONFIRM" == "$GUEST" ]] || die "down stops the guest and removes its definition. Repeat the name to go on: --confirm ${GUEST}"
    on_host "$DOWN"
    ;;
esac
