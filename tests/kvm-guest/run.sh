#!/usr/bin/env bash
# Checks tools/kvm/guest.sh (docs/KVM-GUESTS.md) without a host: ssh, rsync and virsh are stand-ins
# (stubs/) and the environment is a fake (envs/). Nothing leaves the machine.
#
# What it checks:
#   1. render: the cloud-init files, the address, the virt-install call and the forward units, and
#      that it contacts nothing;
#   2. a guest's settings come from guest.properties only: not from the operator's shell and not
#      from the host's env.properties;
#   3. every value that would change the meaning of a command on the host is refused before
#      anything is sent;
#   4. what goes to the host: the ssh command line is "bash -s" and nothing else, the script on
#      stdin parses, the values in front of it come back out as they went in, and a cloud-config of
#      the operator's own arrives byte for byte;
#   5. which host is addressed: the environment's server, a worker (KVM_HOST), --ssh-host;
#   6. down needs the guest's name; backup --fetch and restore --push check the set on this side;
#   7. functions of the host script, run here against a stand-in virsh: directories that exist keep
#      their mode, the newest complete backup set is the one taken, an address is reserved once and
#      never taken from another guest;
#   8. shellcheck of the script, the stubs and this file (when installed).
#
# Usage: tests/kvm-guest/run.sh        (needs bash, base64, and sha256sum or shasum)
# Literal ${...} in single quotes below are code for another shell, not expansions.
# shellcheck disable=SC2016
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
TOOL="$REPO/tools/kvm/guest.sh"
WORK="$(mktemp -d -t kvm-guest-test-XXXX)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/home/.ssh" "$WORK/bin"
# The tool looks for a key pair; the stand-in ssh never reads it.
: > "$WORK/home/.ssh/id_ed25519"; : > "$WORK/home/.ssh/id_ed25519.pub"
# The host script calls sha256sum; macOS has shasum.
if ! command -v sha256sum >/dev/null 2>&1; then
  printf '#!/usr/bin/env bash\nexec shasum -a 256 "$@"\n' > "$WORK/bin/sha256sum"; chmod +x "$WORK/bin/sha256sum"
fi
export HOME="$WORK/home" INFRA_ENVS_ROOT="$HERE/envs" PATH="$HERE/stubs:$WORK/bin:$PATH" STUB_LOG="$WORK/log"
unset STUB_SSH_OUT STUB_SET

failures=0
ok() { echo "ok    $*"; }
fail() { echo "FAIL  $*"; failures=$((failures + 1)); }
check() { # <description> <command...>
  local d="$1"; shift
  if "$@"; then ok "$d"; else fail "$d"; fi
}
contains() { [[ "$1" == *"$2"* ]]; }
lacks() { [[ "$1" != *"$2"* ]]; }
reset_log() { rm -f "$STUB_LOG".*; : > "$STUB_LOG.ssh"; : > "$STUB_LOG.rsync"; }
ssh_calls() { wc -l < "$STUB_LOG.ssh" | tr -d ' '; }
guest() { "$TOOL" "$@" 2>&1; }

# --- 1. render ----------------------------------------------------------------------------------
echo "== 1. render"
reset_log
out="$(guest fake web1 render)"
check "meta-data: instance id and host name" contains "$out" $'instance-id: web1-001\nlocal-hostname: web1'
check "user-data: the login, its key, no password" contains "$out" $'  - name: admin\n    groups: [sudo]\n    shell: /bin/bash\n    lock_passwd: true\n    sudo: "ALL=(ALL) NOPASSWD:ALL"\n    ssh_authorized_keys:\n      - ssh-ed25519 '
check "user-data: comment lines of authorized_keys are left out" lacks "$out" "# the operators"
check "user-data: no password login over SSH" contains "$out" "ssh_pwauth: false"
mac="$(sed -n 's/^network=default mac=\([^ ]*\) ip=192.168.122.50$/\1/p' <<<"$out")"
check "a MAC is derived in libvirt's range ($mac)" bash -c '[[ "$1" =~ ^52:54:00(:[0-9a-f]{2}){3}$ ]]' _ "$mac"
check "the derived MAC is the same on the next run" contains "$(guest fake web1 render)" "mac=$mac ip="
check "another guest gets another MAC" lacks "$(guest fake onworker render)" "mac=$mac "
check "virt-install: sizes from guest.properties" contains "$out" "--name web1 --memory 4096 --vcpus 2 --cpu host-passthrough"
# A cloud kernel without a SATA driver never sees a seed on a CD-ROM, and then has no network.
check "virt-install: the seed is a read-only virtio disk" contains "$out" 'seed.img\,device=disk\,bus=virtio\,format=raw\,readonly=on'
check "virt-install: no CD-ROM" lacks "$out" "cdrom"
check "virt-install: autostart by default" contains "$out" "--noautoconsole --autostart"
check "forward on all addresses" contains "$out" "ExecStart=/usr/bin/socat TCP-LISTEN:2201,bind=0.0.0.0,fork,reuseaddr TCP:192.168.122.50:22"
check "forward bound to one address" contains "$out" "ExecStart=/usr/bin/socat TCP-LISTEN:8088,bind=127.0.0.1,fork,reuseaddr TCP:192.168.122.50:80"
check "forward units are named after guest and host port" contains "$out" "/etc/systemd/system/kvm-guest-web1-fwd-8088.service"

out="$(guest fake onworker render)"
check "LOGIN_USER is the login" contains "$out" "  - name: ops"
check "LOGIN_SUDO=false: no sudo rule" lacks "$out" "NOPASSWD"
check "no IP: said so, and no forward" bash -c '[[ "$1" == *"ip=<from DHCP, not reserved>"* && "$1" != *socat* ]]' _ "$out"

out="$(guest fake own render)"
check "user-data.yml of one's own is used as it is" contains "$out" "$(cat "$HERE/envs/fake/guests/own/user-data.yml")"
check "MAC, CPU model, firmware, OS name and instance id from the file" bash -c \
  '[[ "$1" == *"mac=52:54:00:aa:bb:cc "* && "$1" == *"--cpu EPYC --machine q35 --boot uefi\\,hd --import --osinfo debian12 "* && "$1" == *"instance-id: own-007"* ]]' _ "$out"
check "AUTOSTART=false: no --autostart" lacks "$out" "--autostart"
check "no IMAGE_URL: restore only" contains "$out" "<none: the guest can only be made by restore>"
check "render contacted nothing" [ "$(ssh_calls)" = 0 ]

# --- 2. where the settings come from -------------------------------------------------------------
echo "== 2. settings come from guest.properties only"
plain="$(guest fake web1 render)"
exported="$(export VCPUS=64 MEMORY_MIB=999999 IP=10.9.9.9 MAC=52:54:00:00:00:01 STORAGE_DIR=/evil FORWARDS=1:1 KVM_HOST=worker1 \
  LOGIN_USER=mallory IMAGE_URL=https://evil.example.com/x NETWORK=other INSTANCE_ID=x CPU_MODEL=x; guest fake web1 render)"
check "exported values do not count" [ "$plain" = "$exported" ]
check "the host's env.properties does not set a guest's values (VCPUS=99 there)" contains "$plain" "--vcpus 2 "

# --- 3. refusals --------------------------------------------------------------------------------
echo "== 3. values that are refused"
BAD="$WORK/envs"
refused() { # <description> <guest.properties line...>: web1 with these lines added
  local d="$1" rc=0 out; shift
  rm -rf "$BAD"; cp -R "$HERE/envs" "$BAD"
  printf '%s\n' "$@" >> "$BAD/fake/guests/web1/guest.properties"
  reset_log
  out="$(INFRA_ENVS_ROOT="$BAD" guest fake web1 up)" || rc=$?
  if [[ $rc -ne 0 && "$(ssh_calls)" = 0 && "$out" == *"[error]"* ]]; then ok "refused: $d"; else fail "accepted: $d ($out)"; fi
}
refused "VCPUS=0" "VCPUS=0"
refused "MEMORY_MIB not a number" "MEMORY_MIB=4G"
refused "DISK_GIB with an option in it" "DISK_GIB=30,cache=unsafe"
refused "CPU_MODEL with a comma (a virt-install option)" "CPU_MODEL=host-passthrough,disable=svm"
refused "OS_VARIANT with a space" "OS_VARIANT='debian12 --wait'"
refused "FIRMWARE other than bios or uefi" "FIRMWARE=efi"
refused "NETWORK with a quote (XML attribute)" "NETWORK=\"default'\""
refused "LOGIN_USER in upper case" "LOGIN_USER=Root"
refused "INSTANCE_ID with a line break" 'INSTANCE_ID=$'"'"'a\nb'"'"
refused "AUTOSTART=yes" "AUTOSTART=yes"
refused "LOGIN_SUDO=1" "LOGIN_SUDO=1"
refused "IP out of range" "IP=192.168.122.256"
refused "IP with a mask" "IP=192.168.122.50/24"
refused "MAC in upper case" "MAC=52:54:00:AA:BB:CC"
refused "MAC outside 52:54:00" "MAC=00:11:22:33:44:55"
refused "IMAGE_URL over http" "IMAGE_URL=http://images.example.com/x.qcow2"
refused "IMAGE_URL with a query" "IMAGE_URL=https://images.example.com/x.qcow2?a=b"
refused "IMAGE_CHECKSUM too short" "IMAGE_CHECKSUM=sha256:abc"
refused "STORAGE_DIR relative" "STORAGE_DIR=data/kvm"
refused "STORAGE_DIR with .." "STORAGE_DIR=/data/../etc"
refused "BACKUP_DIR with a space" "BACKUP_DIR='/data/kvm backup'"
refused "BOOT_TEST_SECONDS=0" "BOOT_TEST_SECONDS=0"
refused "FORWARDS without a guest port" "FORWARDS=2201"
refused "FORWARDS: port 0" "FORWARDS=0:22"
refused "FORWARDS: port above 65535" "FORWARDS=70000:22"
refused "FORWARDS: bind address not IPv4" "FORWARDS=localhost:2201:22"
refused "FORWARDS: a host port twice" "FORWARDS=2201:22,2201:80"
refused "FORWARDS without IP" "IP="
refused "KVM_HOST that is not a directory name" "KVM_HOST=../other"
refused "KVM_HOST without env.properties" "KVM_HOST=worker9"

reset_log
for name in Web1 web_1 -web1 "web1;id" "$(printf 'a%.0s' {1..41})"; do
  if guest fake "$name" up >/dev/null; then fail "guest name '$name' accepted"; else ok "refused: guest name '${name:0:20}'"; fi
done
rm -rf "$BAD"; cp -R "$HERE/envs" "$BAD"
echo "ssh-ed25519 AAAA\$(id) x" >> "$BAD/fake/guests/web1/authorized_keys"
if INFRA_ENVS_ROOT="$BAD" guest fake web1 up >/dev/null; then fail "bad key line accepted"; else ok "refused: a line in authorized_keys that is not a public key"; fi
: > "$BAD/fake/guests/web1/authorized_keys"
if INFRA_ENVS_ROOT="$BAD" guest fake web1 up >/dev/null; then fail "empty authorized_keys accepted"; else ok "refused: authorized_keys without a key"; fi
rm "$BAD/fake/guests/web1/authorized_keys"
if INFRA_ENVS_ROOT="$BAD" guest fake web1 up >/dev/null; then fail "no keys and no user-data accepted"; else ok "refused: neither authorized_keys nor user-data.yml"; fi
printf 'users: []\n' > "$BAD/fake/guests/web1/user-data.yml"
if INFRA_ENVS_ROOT="$BAD" guest fake web1 up >/dev/null; then fail "user-data.yml without #cloud-config accepted"; else ok "refused: user-data.yml that does not start with #cloud-config"; fi
if guest fake web1 restore --set ../other >/dev/null; then fail "--set ../other accepted"; else ok "refused: --set with a path in it"; fi
if guest fake web1 status --ssh-host 'h;id' >/dev/null; then fail "--ssh-host with ; accepted"; else ok "refused: --ssh-host with a ';'"; fi
if guest fake web1 status --ssh-user 'root -oProxyCommand=id' >/dev/null; then fail "--ssh-user with an option accepted"; else ok "refused: --ssh-user with an ssh option in it"; fi
if guest fake web1 destroy >/dev/null; then fail "unknown command accepted"; else ok "refused: an unknown command"; fi
if guest fake nosuch status >/dev/null; then fail "a guest without a file accepted"; else ok "refused: a guest without guest.properties"; fi
check "none of these reached ssh" [ "$(ssh_calls)" = 0 ]

# --- 4. what goes to the host -------------------------------------------------------------------
echo "== 4. what goes to the host"
for cmd in host-setup up status backup boot-test restore "down --confirm web1"; do
  reset_log
  # shellcheck disable=SC2086  # "down --confirm web1" is three words
  STUB_SSH_OUT="BACKUP_SET=/data/kvm-backup/web1/2026-01-01T0000Z" guest fake web1 $cmd >/dev/null || fail "$cmd: exit $?"
  check "$cmd: one ssh call, to root at the server, running bash -s and nothing else" [ "$(cat "$STUB_LOG.ssh")" = "root@192.0.2.10 | bash -s" ]
  check "$cmd: the script on stdin parses" bash -n "$STUB_LOG.stdin.1"
done
reset_log
guest fake web1 status --ssh-user ops >/dev/null
check "--ssh-user: sudo without a password, still nothing else on the command line" [ "$(cat "$STUB_LOG.ssh")" = "ops@192.0.2.10 | sudo -n bash -s" ]

# The values in front of the host script, read back the way the host reads them.
reset_log
guest fake own restore >/dev/null
prelude="$(sed -n '/^set -euo pipefail$/q;p' "$STUB_LOG.stdin.1")"
back() { ( eval "$prelude"; eval "$1" ); }
check "prelude: only assignments" bash -c '! grep -vqE "^[A-Z_0-9]+=" <<<"$1"' _ "$prelude"
check "prelude: the guest and its paths" [ "$(back 'echo "$GUEST $GUEST_PATH $BACKUP_DIR $MAC $CPU_MODEL $BOOT_ARG $OSINFO_ARG $AUTOSTART"')" = "own /data/kvm/own /data/kvm-backup 52:54:00:aa:bb:cc EPYC uefi,hd debian12 false" ]
want="$(guest fake own render | sed -n 's/^virt-install //p')"
check "prelude: the virt-install arguments arrive as rendered" [ "$(back 'printf "%q " "${VIRT_ARGS[@]}"' | sed 's/ $//')" = "$want" ]
check "prelude: a cloud-config of one's own arrives byte for byte" \
  [ "$(back 'printf %s "$USER_B64"' | base64 -d)" = "$(cat "$HERE/envs/fake/guests/own/user-data.yml")" ]
check "prelude: its shell characters are not in the script as text" bash -c '! grep -qF "\$(id)" "$1"' _ "$STUB_LOG.stdin.1"
check "prelude: meta-data" [ "$(back 'printf %s "$META_B64"' | base64 -d)" = $'instance-id: own-007\nlocal-hostname: own' ]

reset_log
guest fake web1 up >/dev/null
prelude="$(sed -n '/^set -euo pipefail$/q;p' "$STUB_LOG.stdin.1")"
check "prelude: one forward unit per host port, text as rendered" bash -c '
  eval "$1"; [ "${#FORWARD_UNITS[@]}" = 2 ] || exit 1
  item="${FORWARD_UNITS[1]}"; [ "${item%%:*}" = kvm-guest-web1-fwd-8088.service ] || exit 1
  item="${item#*:}"; [ "${item%%:*}" = 8088 ] || exit 1
  printf %s "${item#*:}" | base64 -d | grep -qxF "ExecStart=/usr/bin/socat TCP-LISTEN:8088,bind=127.0.0.1,fork,reuseaddr TCP:192.168.122.50:80"' _ "$prelude"
check "up: the image and its checksum" bash -c 'eval "$1"; [ "$IMAGE_URL $IMAGE_CHECKSUM $DISK_GIB" = "https://images.example.com/debian-12-genericcloud-amd64.qcow2 sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef 30" ]' _ "$prelude"

# --- 5. which host ------------------------------------------------------------------------------
echo "== 5. which host"
reset_log; guest fake onworker status >/dev/null
check "KVM_HOST: the worker, over its tailnet address (SSH_VIA=tailscale), mask cut off" [ "$(cat "$STUB_LOG.ssh")" = "root@100.64.0.11 | bash -s" ]
reset_log; guest fake web1 status --ssh-host kvm.example.com >/dev/null
check "--ssh-host wins" [ "$(cat "$STUB_LOG.ssh")" = "root@kvm.example.com | bash -s" ]

# --- 6. down, backup --fetch, restore --push -------------------------------------------------------
echo "== 6. down, backup --fetch, restore --push"
reset_log
if guest fake web1 down >/dev/null; then fail "down without --confirm ran"; else ok "down without --confirm is refused"; fi
if guest fake web1 down --confirm web2 >/dev/null; then fail "down with another name ran"; else ok "down --confirm with another name is refused"; fi
check "neither reached ssh" [ "$(ssh_calls)" = 0 ]
guest fake web1 down --confirm web1 --force >/dev/null
check "--force reaches the host script" grep -qx 'FORCE=true' "$STUB_LOG.stdin.1"

reset_log
if out="$(guest fake web1 backup)"; then fail "backup without an answer from the host passed"; else check "backup: no set reported by the host is an error" contains "$out" "did not report a backup set"; fi
reset_log
if guest fake web1 backup --fetch "$WORK/nowhere" >/dev/null; then fail "--fetch into a missing directory ran"; else check "--fetch: a missing directory is refused before the backup starts" [ "$(ssh_calls)" = 0 ]; fi

SET="$WORK/set/2026-01-01T0000Z"; mkdir -p "$SET/host" "$WORK/fetched"
echo disk > "$SET/disk.qcow2"; echo xml > "$SET/host/domain.xml"
(cd "$SET" && sha256sum disk.qcow2 host/domain.xml > SHA256SUMS)
reset_log
out="$(STUB_SSH_OUT="BACKUP_SET=/data/kvm-backup/web1/2026-01-01T0000Z" STUB_SET="$SET" guest fake web1 backup --fetch "$WORK/fetched")" || fail "backup --fetch: exit $?"
check "--fetch: copies the set the host named into <dir>/<guest>/<set>" bash -c \
  '[[ "$1" == *"root@192.0.2.10:/data/kvm-backup/web1/2026-01-01T0000Z/ $2/fetched/web1/2026-01-01T0000Z/" ]]' _ "$(cat "$STUB_LOG.rsync")" "$WORK"
check "--fetch: says that the copy matches" contains "$out" "matches the checksums of the set"
echo changed > "$SET/disk.qcow2"; rm -rf "$WORK/fetched/web1"
if out="$(STUB_SSH_OUT="BACKUP_SET=/data/kvm-backup/web1/2026-01-01T0000Z" STUB_SET="$SET" guest fake web1 backup --fetch "$WORK/fetched")"; then
  fail "--fetch: a copy that does not match its checksums passed"
else
  check "--fetch: a copy that does not match its checksums is an error" contains "$out" "the copy is not good"
fi

reset_log
if guest fake web1 restore --push "$WORK/set" >/dev/null; then fail "--push of a directory that is no set ran"; else check "--push: a directory without disk.qcow2 and SHA256SUMS is refused" [ "$(ssh_calls)" = 0 ]; fi
guest fake web1 restore --push "$SET/" >/dev/null || fail "restore --push: exit $?"
check "--push: copies to BACKUP_DIR/<guest>/<set> on the host" bash -c \
  '[[ "$1" == *"/set/2026-01-01T0000Z/ root@192.0.2.10:/data/kvm-backup/web1/2026-01-01T0000Z/" ]]' _ "$(cat "$STUB_LOG.rsync")"
check "--push: then restores exactly that set" grep -qx 'SET_NAME=2026-01-01T0000Z' "$STUB_LOG.stdin.2"

# --- 7. functions of the host script --------------------------------------------------------------
echo "== 7. functions of the host script"
LIB="$WORK/lib.sh"
awk '/^read -r -d .. REMOTE_LIB <<.REMOTE_EOF. \|\| true$/ { on = 1; next } on && $0 == "REMOTE_EOF" { exit } on { print }' "$TOOL" > "$LIB"
check "the library of the host script was found" [ -s "$LIB" ]
export STUB_VIRSH="$WORK/virsh"; mkdir -p "$STUB_VIRSH"
lib() { # <assignments> <code>: run code with the library loaded; prints its output, returns its status
  # shellcheck disable=SC1090
  ( eval "$1"; source "$LIB"; eval "$2" ) 2>&1
}

mkdir -p "$WORK/d/existing"; chmod 0755 "$WORK/d/existing"
lib "" "make_dirs '$WORK/d/existing' '$WORK/d/new'" >/dev/null
# shellcheck disable=SC2012  # ls prints the mode the same way on Linux and macOS; stat does not
mode() { ls -ld "$1" | cut -c1-10; }
check "make_dirs: a directory that exists keeps its mode" [ "$(mode "$WORK/d/existing")" = "drwxr-xr-x" ]
check "make_dirs: a new one is closed to listing by others" [ "$(mode "$WORK/d/new")" = "drwx--x--x" ]

B="$WORK/backups"; mkdir -p "$B/web1/2026-01-01T0000Z" "$B/web1/2026-01-02T0000Z" "$B/web1/2026-01-03T0000Z"
for s in 2026-01-01T0000Z 2026-01-02T0000Z; do echo "disk $s" > "$B/web1/$s/disk.qcow2"; (cd "$B/web1/$s" && sha256sum disk.qcow2 > SHA256SUMS); done
echo "unfinished" > "$B/web1/2026-01-03T0000Z/disk.qcow2.partial"
pick() { lib "GUEST=web1 BACKUP_DIR='$B' SET_NAME='${1:-}'" 'pick_set >/dev/null && echo "$S"'; }
check "pick_set: the newest set that is complete, not the unfinished one" [ "$(pick)" = "$B/web1/2026-01-02T0000Z" ]
check "pick_set: --set names one" [ "$(pick 2026-01-01T0000Z)" = "$B/web1/2026-01-01T0000Z" ]
if pick 2026-01-03T0000Z >/dev/null; then fail "pick_set took an unfinished set"; else ok "pick_set: an unfinished set is refused"; fi
echo "bit rot" > "$B/web1/2026-01-02T0000Z/disk.qcow2"
if out="$(pick)"; then fail "pick_set took a set that does not match its checksums"; else check "pick_set: a set that does not match its checksums is refused" contains "$out" "do not match"; fi

net() { # <host lines>
  { echo "<network><ip><dhcp><range start='192.168.122.2' end='192.168.122.254'/>"; printf '      %s\n' "$@"; echo "</dhcp></ip></network>"; } > "$STUB_VIRSH/net.xml"
  printf ' Expiry Time           MAC address         Protocol   IP address           Hostname   Client ID\n---\n' > "$STUB_VIRSH/leases"
  : > "$STUB_VIRSH/changes"
}
reserve() { lib "GUEST=web1 NETWORK=default MAC=52:54:00:11:22:33 IP='${1-192.168.122.50}'" reserve_ip; }
net "<host mac='52:54:00:ab:10:01' name='other' ip='192.168.122.180'/>"
reserve >/dev/null
check "reserve_ip: adds the guest's entry, live and in the config" \
  [ "$(cat "$STUB_VIRSH/changes")" = "net-update default add-last ip-dhcp-host <host mac='52:54:00:11:22:33' name='web1' ip='192.168.122.50'/> --live --config" ]
net "<host mac='52:54:00:11:22:33' name='web1' ip='192.168.122.50'/>"
reserve >/dev/null
check "reserve_ip: an entry that is right is left alone" [ ! -s "$STUB_VIRSH/changes" ]
net "<host mac='52:54:00:11:22:33' name='web1' ip='192.168.122.60'/>"
reserve >/dev/null
check "reserve_ip: another address for the same guest changes its entry" contains "$(cat "$STUB_VIRSH/changes")" "net-update default modify ip-dhcp-host <host mac='52:54:00:11:22:33' name='web1' ip='192.168.122.50'/>"
net "<host mac='52:54:00:ab:10:01' name='other' ip='192.168.122.50'/>"
if out="$(reserve)"; then fail "reserve_ip took an address reserved for another guest"; else check "reserve_ip: an address reserved for another guest is refused, nothing changed" [ ! -s "$STUB_VIRSH/changes" ]; fi
net
echo " 2026-01-01 00:00:00   52:54:00:99:99:99   ipv4       192.168.122.50/24    other      -" >> "$STUB_VIRSH/leases"
if out="$(reserve)"; then fail "reserve_ip took an address leased to another guest"; else check "reserve_ip: an address leased to another guest is refused, nothing changed" [ ! -s "$STUB_VIRSH/changes" ]; fi
net
echo " 2026-01-01 00:00:00   52:54:00:11:22:33   ipv4       192.168.122.50/24    web1       -" >> "$STUB_VIRSH/leases"
reserve >/dev/null
check "reserve_ip: the guest's own lease is no conflict" contains "$(cat "$STUB_VIRSH/changes")" "add-last"
net; reserve "" >/dev/null
check "reserve_ip: no IP, nothing reserved" [ ! -s "$STUB_VIRSH/changes" ]

# The seed is a disk too, but read-only: a backup must not count it.
printf ' dev="vda"\n' > "$STUB_VIRSH/xpath"
printf ' Target   Source\n---\n vda      /data/kvm/web1/disk.qcow2\n vdb      /data/kvm/web1/seed.img\n' > "$STUB_VIRSH/blk"
check "writable_disks: target and source of the disk the guest writes to" [ "$(lib "GUEST=web1" writable_disks)" = "vda /data/kvm/web1/disk.qcow2" ]

# --- 8. shellcheck ------------------------------------------------------------------------------
echo "== 8. shellcheck"
if command -v shellcheck >/dev/null 2>&1; then
  check "tools/kvm/guest.sh" shellcheck -x "$TOOL"
  check "stubs and this file" shellcheck "$HERE"/stubs/* "$HERE/run.sh"
  for part in HOST_SETUP UP STATUS BACKUP BOOT_TEST RESTORE DOWN; do
    { echo '#!/usr/bin/env bash'; cat "$LIB"
      awk -v p="$part" '$0 == "read -r -d \x27\x27 " p " <<\x27REMOTE_EOF\x27 || true" { on = 1; next } on && $0 == "REMOTE_EOF" { exit } on { print }' "$TOOL"
    } > "$WORK/$part.sh"
    # The values the host script reads arrive in the prelude (SC2154); some are used by one part only.
    check "host script $part" shellcheck -e SC2154,SC2034,SC2317,SC2329 "$WORK/$part.sh"
  done
else
  echo "skip  shellcheck is not installed"
fi

echo
if [[ $failures -gt 0 ]]; then echo "$failures check(s) FAILED"; exit 1; fi
echo "all checks passed"
