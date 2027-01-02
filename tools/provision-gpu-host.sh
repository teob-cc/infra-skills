#!/usr/bin/env bash
set -euo pipefail

# Provision a GPU host for K3s worker duty.
# Assumes a bare Ubuntu 24.04 host reachable via SSH with root/sudo access.
# Installs: NVIDIA driver + CUDA, Docker CE + nvidia-ctk, UFW, Tailscale; then closes SSH down.
#
# Usage: provision-gpu-host.sh <env> <worker-name> [flags]
#   e.g.: provision-gpu-host.sh <env> gpu-worker --ssh-user <user>
#
# Reads env.properties from envs/<env>/<worker-name>/env.properties
# Expects: HOSTNAME, EXTERNAL_IP (reachable SSH address before Tailscale is up)
# Optional: VLAN_IP (the Tailscale address; used for SSH when EXTERNAL_IP does not answer)
#           UFW_ALLOW_SSH_FROM (networks that may reach 22/tcp besides the tailnet, e.g. the LAN:
#           "192.0.2.0/24", several separated by spaces or commas; default: none)
#
# SSH access: in the end 22/tcp is open on tailscale0 only, plus UFW_ALLOW_SSH_FROM. A host that is
# reached for the first time has it open on every interface until this machine has logged in over
# Tailscale; without that proof the open rule stays and the script prints how to close it.
# All rules here are about port 22: when the login did not come in on it, the script stops before it
# changes anything (--skip-ufw goes on without the firewall).
# A UFW that is off with a saved rule that could block this login is not switched on: the script
# stops and names the rule. A rule of the operator's own that may still open SSH is named, not deleted.
# sshd takes keys only (provision::sshd_hardening_script).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
source "${REPO_ROOT}/tools/provision-common.sh"

# --- Colors & logging ---
RED='\033[0;31m'; GREEN='\033[0;32m'; BLUE='\033[0;34m'; YELLOW='\033[1;33m'; NC='\033[0m'
info()  { echo -e "${BLUE}[INFO]${NC} $*" >&2; }
ok()    { echo -e "${GREEN}[OK]${NC} $*" >&2; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $*" >&2; }
err()   { echo -e "${RED}[ERROR]${NC} $*" >&2; }

# --- Defaults ---
SSH_USER=""
SSH_KEY=""
SKIP_NVIDIA=false
SKIP_DOCKER=false
SKIP_UFW=false
SKIP_TAILSCALE=false
DEBUG=false
NVIDIA_DRIVER="580"

# --- Usage ---
usage() {
  cat <<EOF
Usage: $(basename "$0") <env> <worker-name> [flags]

Provision a GPU host for K3s worker duty.

Arguments:
  env           Environment name (a directory under envs/)
  worker-name   Worker subdirectory under envs/<env>/ (e.g. gpu-worker)

Flags:
  --ssh-user USER       SSH username (default: auto-detect or 'admin')
  --ssh-key PATH        SSH private key (default: ~/.ssh/id_ed25519)
  --nvidia-driver VER   NVIDIA driver branch to install, as ubuntu-drivers names it:
                        580, 580-open, 580-server, 580-server-open (default: 580)
  --skip-nvidia         Skip NVIDIA driver + CUDA installation
  --skip-docker         Skip Docker CE installation
  --skip-ufw            Skip UFW firewall setup (SSH stays reachable as it is)
                        Needed when SSH does not reach the host on its port 22
  --skip-tailscale      Skip Tailscale installation
  --debug               Enable debug output
  -h, --help            Show this help

env.properties of the worker:
  UFW_ALLOW_SSH_FROM    Networks (CIDR) that may reach 22/tcp besides the tailnet, separated by
                        spaces or commas. Default: none, SSH over Tailscale only.
EOF
  exit 0
}

# --- Parse arguments ---
ENV_ARG=""
WORKER_ARG=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --ssh-user)    SSH_USER="$2"; shift 2 ;;
    --ssh-key)     SSH_KEY="$2"; shift 2 ;;
    --nvidia-driver) NVIDIA_DRIVER="$2"; shift 2 ;;
    --skip-nvidia) SKIP_NVIDIA=true; shift ;;
    --skip-docker) SKIP_DOCKER=true; shift ;;
    --skip-ufw)    SKIP_UFW=true; shift ;;
    --skip-tailscale) SKIP_TAILSCALE=true; shift ;;
    --debug)       DEBUG=true; shift ;;
    -h|--help)     usage ;;
    -*)            err "Unknown flag: $1"; usage ;;
    *)
      if [[ -z "$ENV_ARG" ]]; then
        ENV_ARG="$1"
      elif [[ -z "$WORKER_ARG" ]]; then
        WORKER_ARG="$1"
      else
        err "Unexpected argument: $1"; usage
      fi
      shift ;;
  esac
done

if [[ -z "$ENV_ARG" || -z "$WORKER_ARG" ]]; then
  err "Both <env> and <worker-name> are required."
  usage
fi
# It ends up in a root script on the host.
if [[ ! "$NVIDIA_DRIVER" =~ ^[0-9]+(-server)?(-open)?$ ]]; then
  err "--nvidia-driver: '${NVIDIA_DRIVER}' is not a driver branch such as 580 or 580-server"
  exit 1
fi

# --- Load environment ---
ENV_ROOT="$(provision::envs_root)"
ENV_FILE="${ENV_ROOT}/${ENV_ARG}/${WORKER_ARG}/env.properties"
if [[ ! -f "$ENV_FILE" ]]; then
  err "Environment file not found: ${ENV_FILE}"
  exit 1
fi
# The host, the tailnet tag and the SSH networks come from this file only, never from the operator's
# shell, where bash itself sets HOSTNAME; the Tailscale address comes from the host.
unset HOSTNAME EXTERNAL_IP VLAN_IP MASTER_VLAN_IP TAILSCALE_TAG UFW_ALLOW_SSH_FROM TS_IP
provision::xtrace_off  # the file can hold credentials
# shellcheck disable=SC1090
source "$ENV_FILE"
provision::xtrace_restore
for name in HOSTNAME EXTERNAL_IP; do
  if [[ -z "${!name:-}" ]]; then
    err "${name} is not set in ${ENV_FILE}"
    exit 1
  fi
done
ENV_NAME="$ENV_ARG"
export ENV_NAME

# The device's tailnet tag (TAILSCALE_TAG in the worker's env.properties, e.g. tag:gpu-worker): the
# auth key is minted with it and `tailscale up` advertises it. Unset: untagged, with a warning.
if $SKIP_TAILSCALE; then
  TAILSCALE_TAG=""
else
  TAILSCALE_TAG=$(provision::tailscale_tag "$ENV_FILE") || exit 1
fi

# Networks that keep SSH next to the tailnet. They end up in a root script on the host, so nothing
# but a CIDR passes; a /0 would be the open rule again.
SSH_FROM=()
ssh_from_list="${UFW_ALLOW_SSH_FROM:-}"; ssh_from_list="${ssh_from_list//,/ }"
read -ra ssh_from_words <<< "${ssh_from_list//$'\n'/ }"
for cidr in ${ssh_from_words[@]+"${ssh_from_words[@]}"}; do
  if [[ ! "$cidr" =~ ^([0-9]{1,3}(\.[0-9]{1,3}){3}|[0-9a-fA-F:]*:[0-9a-fA-F:]*)/0*[1-9][0-9]*$ ]]; then
    err "UFW_ALLOW_SSH_FROM: '${cidr}' is not a network in CIDR form such as 192.0.2.0/24 (${ENV_FILE})"
    exit 1
  fi
  SSH_FROM+=("$cidr")
done

info "Provisioning GPU host for ${ENV_NAME}/${WORKER_ARG}"
info "  Host: ${HOSTNAME} (${EXTERNAL_IP})"

# --- SSH setup ---
if [[ -z "$SSH_KEY" ]]; then
  SSH_KEY=$(provision::default_ssh_key_base) || { err "No SSH key found"; exit 1; }
fi
SSH_OPTS=(-o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 -i "$SSH_KEY")

# EXTERNAL_IP first. After the first run 22/tcp may be open on the tailnet only, so a re-run falls
# back to the Tailscale address (VLAN_IP; a placeholder is not an address).
SSH_HOST="$EXTERNAL_IP"
TS_ADDR="${VLAN_IP:-}"; TS_ADDR="${TS_ADDR%%/*}"
[[ "$TS_ADDR" =~ ^[0-9a-fA-F.:]+$ && "$TS_ADDR" != "$EXTERNAL_IP" ]] || TS_ADDR=""

if [[ -z "$SSH_USER" ]]; then
  # Try common users
  for h in "$EXTERNAL_IP" ${TS_ADDR:+"$TS_ADDR"}; do
    for u in admin tim root; do
      if ssh "${SSH_OPTS[@]}" "$u@${h}" "true" 2>/dev/null; then
        SSH_USER="$u"; SSH_HOST="$h"
        break 2
      fi
    done
  done
  if [[ -z "$SSH_USER" ]]; then
    err "Could not auto-detect SSH user. Use --ssh-user."
    exit 1
  fi
elif [[ -n "$TS_ADDR" ]] && ! ssh "${SSH_OPTS[@]}" "${SSH_USER}@${SSH_HOST}" "true" 2>/dev/null; then
  warn "Host not reachable at ${SSH_HOST}, falling back to its Tailscale address ${TS_ADDR}"
  SSH_HOST="$TS_ADDR"
fi

SSH_TARGET="${SSH_USER}@${SSH_HOST}"
info "  SSH: ${SSH_TARGET}"

# Helper: run command on remote host with sudo
remote() {
  ssh "${SSH_OPTS[@]}" "$SSH_TARGET" "sudo bash -c $(printf '%q' "$1")"
}

remote_script() {
  ssh "${SSH_OPTS[@]}" "$SSH_TARGET" "sudo bash -s" <<< "$1"
}

# --- Verify connectivity ---
info "Verifying SSH connectivity..."
if ! ssh "${SSH_OPTS[@]}" "$SSH_TARGET" "true" 2>/dev/null; then
  err "Cannot SSH to ${SSH_TARGET}"
  exit 1
fi
ok "SSH connectivity verified"

# --- How the login reaches the host ---
# Run on the host as the login user (sudo can drop the variable), prints SSH_CONNECTION: "<client
# address> <port> <own address> <port>". Tailscale SSH runs a command through `su -l`, which drops the
# variable; such a login, which is to port 22 of the tailnet address, has tailscaled among its parent
# processes and prints "tailscaled". Prints nothing when neither is there.
# One line, with no exclamation mark: the login shell reads it first, and tcsh accepts no line break
# inside quotes.
# shellcheck disable=SC2016  # expanded on the host
LOGIN_PATH_CMD='sh -c '\''if [ -n "$SSH_CONNECTION" ]; then echo "$SSH_CONNECTION"; exit; fi; p=$$; '\
'while [ "${p:-0}" -gt 1 ]; do name=""; parent=""; '\
'while read -r k v; do case $k in Name:) name=$v ;; PPid:) parent=$v ;; esac; done <"/proc/$p/status"; '\
'if [ "$name" = tailscaled ]; then echo tailscaled; exit; fi; p=$parent; done'\'

# login_port_22 <output of LOGIN_PATH_CMD>: the login came in on port 22. Sets login_addr to the host's
# own address of this login, empty when that is not known (Tailscale SSH). Any other text fails.
login_port_22() {
  login_addr=""
  [[ "$1" != tailscaled ]] || return 0
  [[ "$1" =~ ^[0-9a-fA-F.:]+(%[^\ ]+)?\ [0-9]+\ ([0-9a-fA-F.:]+)(%[^\ ]+)?\ 22$ ]] || return 1
  login_addr="${BASH_REMATCH[2]}"
}

# The IPv4 address of the host's own tailscale0 interface; fails when there is none, or more than one.
tailscale0_ip() {
  local out ip
  out=$(ssh "${SSH_OPTS[@]}" "$SSH_TARGET" "ip -4 -o addr show dev tailscale0 2>/dev/null") || return 1
  ip=$(awk '$2 == "tailscale0" && $3 == "inet" {sub("/.*", "", $4); print $4}' <<<"$out") || return 1
  [[ "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
  printf '%s\n' "$ip"
}

# The firewall rules below are about port 22, so a login that comes in elsewhere would be shut out.
over_tailnet=false
if ! $SKIP_UFW; then
  # shellcheck disable=SC2029  # one text, expanded on the host
  login_path=$(ssh "${SSH_OPTS[@]}" "$SSH_TARGET" "$LOGIN_PATH_CMD" 2>/dev/null) || login_path=""
  if ! login_port_22 "$login_path"; then
    if [[ "$login_path" =~ ^[^\ ]+\ [0-9]+\ [^\ ]+\ ([0-9]+)$ ]]; then
      err "This login reaches the host on port ${BASH_REMATCH[1]}, not 22: the firewall would shut it out. Nothing was changed."
    else
      err "Could not tell on which port of the host this login comes in, so the firewall could shut it out. Nothing was changed."
    fi
    err "  Let sshd listen on 22 and log in there (check Port for this host: ssh -G ${SSH_TARGET}),"
    err "  or leave the firewall alone with --skip-ufw. Then re-run."
    exit 1
  fi
  # Over the tailnet: the host's address of this login is the one on tailscale0. An address in
  # 100.64.0.0/10 alone does not say so, other networks use that range too. Not known: not over it.
  if [[ -n "$login_addr" ]] && ts_addr=$(tailscale0_ip) && [[ "$login_addr" == "$ts_addr" ]]; then over_tailnet=true; fi
fi

# --- Step 1: NVIDIA driver + CUDA ---
if ! $SKIP_NVIDIA; then
  info "Step 1/5: Checking NVIDIA driver + CUDA..."
  if ssh "${SSH_OPTS[@]}" "$SSH_TARGET" "command -v nvidia-smi >/dev/null 2>&1 && nvidia-smi >/dev/null 2>&1"; then
    DRIVER_VER=$(ssh "${SSH_OPTS[@]}" "$SSH_TARGET" "nvidia-smi --query-gpu=driver_version --format=csv,noheader 2>/dev/null | head -1")
    ok "NVIDIA driver already installed (version ${DRIVER_VER})"
  else
    info "Installing NVIDIA driver ${NVIDIA_DRIVER} + CUDA toolkit..."
    nvidia_script="$(cat <<'SCRIPT'
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq build-essential dkms curl wget gnupg lsb-release \
  ca-certificates software-properties-common ubuntu-drivers-common

# NVIDIA driver
ubuntu-drivers install nvidia:NVIDIA_DRIVER_PLACEHOLDER

# CUDA toolkit repo + install
ARCH=$(dpkg --print-architecture)
if [[ "$ARCH" == "amd64" ]]; then
  CUDA_ARCH="x86_64"
else
  CUDA_ARCH="$ARCH"
fi
wget -q "https://developer.download.nvidia.com/compute/cuda/repos/ubuntu2404/${CUDA_ARCH}/cuda-keyring_1.1-1_all.deb" -O /tmp/cuda-keyring.deb
dpkg -i /tmp/cuda-keyring.deb
apt-get update -qq
apt-get install -y -qq cuda-toolkit
rm -f /tmp/cuda-keyring.deb
echo "NVIDIA driver + CUDA installed. A reboot may be required."
SCRIPT
)"
    remote_script "${nvidia_script//NVIDIA_DRIVER_PLACEHOLDER/$NVIDIA_DRIVER}"
    warn "NVIDIA driver installed. If this is a fresh install, reboot the host and re-run with --skip-nvidia."
  fi
else
  info "Step 1/5: Skipping NVIDIA driver + CUDA (--skip-nvidia)"
fi

# --- Step 2: Docker CE + nvidia-ctk ---
if ! $SKIP_DOCKER; then
  info "Step 2/5: Checking Docker CE..."
  if ssh "${SSH_OPTS[@]}" "$SSH_TARGET" "command -v docker >/dev/null 2>&1"; then
    DOCKER_VER=$(ssh "${SSH_OPTS[@]}" "$SSH_TARGET" "docker --version 2>/dev/null")
    ok "Docker already installed (${DOCKER_VER})"
  else
    info "Installing Docker CE..."
    remote "curl -fsSL https://get.docker.com | sh"
    ok "Docker CE installed"
  fi

  # nvidia-container-toolkit for Docker
  info "Checking nvidia-container-toolkit..."
  if ssh "${SSH_OPTS[@]}" "$SSH_TARGET" "command -v nvidia-ctk >/dev/null 2>&1"; then
    ok "nvidia-container-toolkit already installed"
  else
    info "Installing nvidia-container-toolkit..."
    remote_script "$(cat <<'SCRIPT'
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey | \
  gpg --dearmor -o /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg
distribution=$(. /etc/os-release; echo $ID$VERSION_ID)
curl -s -L "https://nvidia.github.io/libnvidia-container/${distribution}/libnvidia-container.list" | \
  sed 's#deb https://#deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg] https://#g' | \
  tee /etc/apt/sources.list.d/nvidia-container-toolkit.list
apt-get update -qq
apt-get install -y -qq nvidia-container-toolkit
SCRIPT
)"
    ok "nvidia-container-toolkit installed"
  fi

  # Configure Docker runtime
  info "Configuring NVIDIA Docker runtime..."
  remote "nvidia-ctk runtime configure --runtime=docker && systemctl restart docker"
  ok "NVIDIA Docker runtime configured"

  # Verify Docker GPU access
  info "Verifying Docker GPU access..."
  if ssh "${SSH_OPTS[@]}" "$SSH_TARGET" "docker run --rm --gpus all nvidia/cuda:12.8.0-base-ubuntu24.04 nvidia-smi >/dev/null 2>&1"; then
    ok "Docker GPU access verified"
  else
    warn "Docker GPU test failed. The NVIDIA driver may need a reboot to take effect."
  fi

  # Ensure SSH user is in docker group
  remote "usermod -aG docker ${SSH_USER} 2>/dev/null || true"
else
  info "Step 2/5: Skipping Docker CE (--skip-docker)"
fi

# --- Step 3: UFW firewall ---
# The judgement of UFW rules that steps 3 and 5 share, as functions for a script on the host. They
# take a rule as `ufw show added` prints it, without its comment; a form they do not know is never
# "spared", so it counts as one that concerns SSH.
ufw_rule_functions() {
  cat <<'SCRIPT'
has22() { # has22 <ports>: a UFW port list (22 | 80,443 | 20:25) that holds 22
  local p
  for p in ${1//,/ }; do
    if [ "${p%%:*}" -le 22 ] && [ "${p##*:}" -ge 22 ]; then return 0; fi
  done
  return 1
}
spares_ssh() { # spares_ssh <rule>: this rule cannot match a login on 22/tcp, wherever it comes from
  local r=$1
  if [[ "$r" =~ ^ufw\ (allow|limit|deny|reject)\ out(\ |$) ]]; then return 0; fi
  if [[ "$r" =~ (/|\ proto\ )udp(\ |$) ]]; then return 0; fi
  if [[ "$r" =~ ^ufw\ (allow|limit|deny|reject)\ (in\ )?(log\ |log-all\ )?([0-9][0-9,:]*)(/tcp)?$ ]] && ! has22 "${BASH_REMATCH[4]}"; then return 0; fi
  if [[ "$r" =~ \ to\ [^\ ]+\ port\ ([0-9][0-9,:]*)(\ |$) ]] && ! has22 "${BASH_REMATCH[1]}"; then return 0; fi
  return 1
}
spares_tailnet_ssh() { # spares_tailnet_ssh <rule>: this rule cannot match an IPv4 login over tailscale0
  local r=$1
  if spares_ssh "$r"; then return 0; fi
  if [[ "$r" =~ \ in\ on\ ([^ ]+) && "${BASH_REMATCH[1]}" != tailscale0 && "${BASH_REMATCH[1]}" != *+ ]]; then return 0; fi
  # A source outside the tailnet (100.64.0.0/10): IPv6, or an IPv4 network of /8 or smaller that
  # does not begin with 100.
  if [[ "$r" =~ \ from\ [0-9a-fA-F]*:[0-9a-fA-F:]*(/[0-9]+)?(\ |$) ]]; then return 0; fi
  if [[ "$r" =~ \ from\ ([0-9]+)\.[0-9.]+(/([0-9]+))?(\ |$) ]] &&
     [ "${BASH_REMATCH[1]}" != 100 ] && [ "${BASH_REMATCH[3]:-32}" -ge 8 ]; then return 0; fi
  return 1
}
opens_ssh_everywhere() { # opens_ssh_everywhere <rule>: this rule admits 22/tcp on every interface, from everywhere
  # `ssh` is the service, 22/tcp. The name of a profile, OpenSSH too, does not tell its ports.
  [[ "$1" =~ ^ufw\ (allow|limit)\ (in\ )?(log\ |log-all\ )?(ssh|([0-9][0-9,:]*)(/tcp)?)$ ]] || return 1
  [ -z "${BASH_REMATCH[5]}" ] || has22 "${BASH_REMATCH[5]}"
}
names_ipv4() { # names_ipv4 <rule>: this rule has an IPv4 address, so it exists for IPv4 only
  [[ "$1" =~ \ (from|to)\ [0-9]{1,3}(\.[0-9]{1,3}){3}(/[0-9]+)?(\ |$) ]]
}
SCRIPT
}

# SSH_FROM holds checked CIDRs only. A firewall that is already on let this session in, so its rules
# are enough and 22/tcp is not opened again; otherwise it opens on every interface until step 5 has
# seen a login over Tailscale. The rules come before the default, so there is no moment without them.
#
# A firewall that is off can have saved rules, and the rules added here go behind them. The first
# match decides, so a saved deny can shut this login out the moment the firewall goes on: then nothing
# is changed and the firewall stays off. The order of an operator's rules is the operator's decision.
# A deny behind a rule that admits SSH is harmless only when the listed order is the real one for this
# login. `ufw show added` lists all IPv4 rules first and the IPv6 ones behind them, and it leaves out
# the address ::/0: "deny in on eth0 from ::/0" is listed as "ufw deny in on eth0". So a deny in the
# list can be one for IPv6 that really comes first, unless it names an IPv4 address.
#
# Prints the script; fails when a part of it could not be printed.
ufw_script() {
  printf "ssh_from='%s'\nover_tailnet=%s\n" "${SSH_FROM[*]:-}" "$over_tailnet" && ufw_rule_functions && cat <<'SCRIPT'
set -euo pipefail
export LC_ALL=C
nl=$'\n'
status=$nl$(ufw status verbose)
if [[ "$status" != *"${nl}Status: active"* ]]; then
  saved=$(ufw show added)
  admitted=false
  while IFS= read -r line; do
    rule=${line%% comment \'*}
    if opens_ssh_everywhere "$rule" || { $over_tailnet && [ "$rule" = "ufw allow in on tailscale0" ]; }; then admitted=true; fi
    case "$rule" in
      "ufw deny "*|"ufw reject "*)
        if spares_ssh "$rule" || { $over_tailnet && spares_tailnet_ssh "$rule"; }; then continue; fi
        # A login over the tailnet is IPv4, so there the listed order holds. Any other may be IPv6.
        if $admitted && { $over_tailnet || names_ipv4 "$rule"; }; then continue; fi
        echo "[ufw] ERROR: UFW is off, and this saved rule could block the SSH login in use once it is on:" >&2
        echo "$line" >&2
        echo "[ufw] No rule was changed, UFW stays off. Delete the rule on the host, then re-run:" >&2
        echo "[ufw]   sudo ufw delete ${rule#ufw }" >&2
        echo "[ufw] If it is still wanted, add it again afterwards: it then comes behind the rules that admit SSH." >&2
        exit 1 ;;
    esac
  done <<<"$saved" || exit 1 # set -e does not see a loop whose input fails
fi
ufw allow in on tailscale0 comment 'Tailscale'
for cidr in $ssh_from; do
  ufw allow from "$cidr" to any port 22 proto tcp comment 'SSH from UFW_ALLOW_SSH_FROM'
done
if [[ "$status" != *"${nl}Default: deny (incoming)"* && "$status" != *"${nl}Default: reject (incoming)"* ]]; then ufw allow 22/tcp comment 'SSH'; fi
ufw default deny incoming
ufw default allow outgoing
ufw --force enable
SCRIPT
}

if ! $SKIP_UFW; then
  info "Step 3/5: Configuring UFW firewall..."
  # Built on its own first: a failure inside the argument would send an empty script, which succeeds.
  { step_script=$(ufw_script) && remote_script "$step_script"; } || { err "Could not configure UFW (see the message above)"; exit 1; }
  ok "UFW configured (deny incoming, allow Tailscale${SSH_FROM[*]:+, SSH from ${SSH_FROM[*]}})"
else
  info "Step 3/5: Skipping UFW (--skip-ufw)"
fi

# --- Step 4: Tailscale ---
if ! $SKIP_TAILSCALE; then
  info "Step 4/5: Setting up Tailscale..."

  # Check if already connected
  TS_STATUS=$(ssh "${SSH_OPTS[@]}" "$SSH_TARGET" "tailscale status --json 2>/dev/null | jq -r '.BackendState // empty' 2>/dev/null" || echo "")
  if [[ "$TS_STATUS" == "Running" ]]; then
    TS_IP=$(ssh "${SSH_OPTS[@]}" "$SSH_TARGET" "tailscale ip -4 2>/dev/null")
    ok "Tailscale already running (IP: ${TS_IP})"
    if [[ -n "$TAILSCALE_TAG" ]] && ! ssh "${SSH_OPTS[@]}" "$SSH_TARGET" "tailscale status --peers=false --json 2>/dev/null" | grep -q "\"${TAILSCALE_TAG}\""; then
      warn "This device does not carry ${TAILSCALE_TAG}: tag it in the Tailscale admin console (Edit ACL tags); tools/doctor.sh warns until then"
    fi
  else
    # Install if needed
    if ! ssh "${SSH_OPTS[@]}" "$SSH_TARGET" "command -v tailscale >/dev/null 2>&1"; then
      info "Installing Tailscale..."
      remote "curl -fsSL https://tailscale.com/install.sh | sh"
      ok "Tailscale installed"
    fi

    # The API key and the new auth key live only inside this function, which runs with xtrace
    # off (bash -x would print both); curl gets the API key in a config on a file descriptor.
    gpu_tailscale_join() {
      # Read Tailscale API token
      TS_TOKEN_FILE="${ENV_ROOT}/shared/secrets.plain/tailscale-api-key.txt"
      if [[ ! -f "$TS_TOKEN_FILE" ]]; then
        err "Tailscale API key not found: ${TS_TOKEN_FILE}"
        err "Cannot create auth key. Install Tailscale manually on the host."
        exit 1
      fi
      TS_API_TOKEN=$(tr -d '\n\r' < "$TS_TOKEN_FILE" | provision::trim)

      # Clean up stale devices
      TS_HOSTNAME="${HOSTNAME%%.*}"
      info "Cleaning up stale Tailscale devices for ${TS_HOSTNAME}..."
      STALE_IDS=$(curl -sS -K <(printf 'user = "%s:"\n' "$TS_API_TOKEN") \
        "https://api.tailscale.com/api/v2/tailnet/-/devices" 2>/dev/null \
        | jq -r ".devices[] | select(.hostname == \"${TS_HOSTNAME}\") | .id" 2>/dev/null || true)
      if [[ -n "$STALE_IDS" ]]; then
        while IFS= read -r did; do
          [[ -n "$did" ]] && curl -sS -K <(printf 'user = "%s:"\n' "$TS_API_TOKEN") -X DELETE \
            "https://api.tailscale.com/api/v2/device/${did}" >/dev/null 2>&1 && \
            info "  Removed stale device ${did}" || true
        done <<< "$STALE_IDS"
      fi

      # Create pre-authorized, non-ephemeral auth key, tagged with TAILSCALE_TAG when set
      TS_AUTHKEY=$(curl -sS -K <(printf 'user = "%s:"\n' "$TS_API_TOKEN") -X POST \
        -H 'Content-Type: application/json' \
        "https://api.tailscale.com/api/v2/tailnet/-/keys" \
        -d "$(provision::tailscale_authkey_body "$TS_HOSTNAME" false true "$TAILSCALE_TAG")" \
        | jq -r '.key')

      if [[ -z "$TS_AUTHKEY" || "$TS_AUTHKEY" == "null" ]]; then
        err "Failed to create Tailscale auth key"
        [[ -n "$TAILSCALE_TAG" ]] && err "A tagged key needs ${TAILSCALE_TAG} in tagOwners of the tailnet policy, owned by the API key's user (or an admin)"
        exit 1
      fi
      ok "Created Tailscale auth key"

      # Join tailnet
      info "Joining Tailscale tailnet as ${TS_HOSTNAME}${TAILSCALE_TAG:+ (${TAILSCALE_TAG})}..."
      # The key goes over stdin: in the command it would be an argument of ssh on this machine.
      printf '%s\n' "$TS_AUTHKEY" | ssh "${SSH_OPTS[@]}" "$SSH_TARGET" \
        "IFS= read -r k; sudo tailscale up --authkey \"\$k\" --ssh --hostname '${TS_HOSTNAME}'${TAILSCALE_TAG:+ --advertise-tags='${TAILSCALE_TAG}'}"
      TS_IP=$(ssh "${SSH_OPTS[@]}" "$SSH_TARGET" "tailscale ip -4 2>/dev/null")
      ok "Tailscale connected (IP: ${TS_IP})"
      unset TS_AUTHKEY TS_API_TOKEN
    }
    provision::without_xtrace gpu_tailscale_join
  fi

  # Update env.properties with actual Tailscale IP if placeholder
  if [[ -n "${TS_IP:-}" ]]; then
    if grep -q '<cit-gpu-worker-tailscale-ip>' "$ENV_FILE" 2>/dev/null; then
      sed -i.bak "s/<cit-gpu-worker-tailscale-ip>/${TS_IP}/" "$ENV_FILE"
      rm -f "${ENV_FILE}.bak"
      info "Updated VLAN_IP in env.properties to ${TS_IP}"
    fi
    if [[ "${VLAN_IP:-}" != "$TS_IP" ]]; then
      info "Note: Tailscale IP is ${TS_IP}. Ensure VLAN_IP in env.properties matches."
    fi
  fi

  # Verify connectivity to master
  if [[ -n "${MASTER_VLAN_IP:-}" ]]; then
    info "Verifying Tailscale connectivity to master (${MASTER_VLAN_IP})..."
    if ssh "${SSH_OPTS[@]}" "$SSH_TARGET" "tailscale ping -c 1 ${MASTER_VLAN_IP} >/dev/null 2>&1"; then
      ok "Tailscale connectivity to master verified"
    else
      warn "Cannot reach master at ${MASTER_VLAN_IP} via Tailscale. Check Tailscale admin console."
    fi
  fi
else
  info "Step 4/5: Skipping Tailscale (--skip-tailscale)"
fi

# --- Step 5: SSH access ---
info "Step 5/5: Closing down SSH..."

# Keys only. The script changes nothing unless SSH_USER has a key that sshd accepts.
if sshd_script=$(provision::sshd_hardening_script "$SSH_USER") && remote_script "$sshd_script" >&2; then
  ok "sshd takes keys only"
else
  warn "sshd still accepts what it accepted before (see the message above); fix that and re-run"
fi

# Log in over Tailscale from this machine, as the operator would, and print how that login reached the
# host (LOGIN_PATH_CMD) and, on the next line, its machine id.
# Bounded: Tailscale SSH in check mode waits for a browser login, and macOS has no timeout(1).
# A connection of its own (no multiplexing), so an open session cannot stand in for it.
ssh_over_tailscale() {
  local out pid waited=0 rc=0
  out=$(mktemp) || return 1
  ssh "${SSH_OPTS[@]}" -o ControlMaster=no -o ControlPath=none "${SSH_USER}@${TS_IP}" \
    "${LOGIN_PATH_CMD}; sudo -n cat /etc/machine-id" </dev/null >"$out" 2>/dev/null &
  pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    if (( waited >= 20 )); then kill "$pid" 2>/dev/null || true; break; fi
    sleep 1; waited=$((waited + 1))
  done
  wait "$pid" 2>/dev/null || rc=$?
  cat "$out" || rc=1 # what a failed cat has printed proves nothing
  rm -f "$out"
  return "$rc"
}

# The host behind TS_IP must be this one: compare its machine id with the one seen on the
# connection used so far. The operator's SSH configuration can send a login to TS_IP elsewhere, to the
# LAN address of the same host for one, so it must have come in on port 22 of TS_IP. Three tries, a
# tailnet path can take a moment after the join.
tailscale_ssh_works() {
  local want got login_addr _
  [[ -n "$TS_IP" ]] || return 1
  want=$(ssh "${SSH_OPTS[@]}" "$SSH_TARGET" "sudo -n cat /etc/machine-id" 2>/dev/null) || return 1
  [[ -n "$want" ]] || return 1
  for _ in 1 2 3; do
    if got=$(ssh_over_tailscale) && [[ "${got#*$'\n'}" == "$want" ]] && login_port_22 "${got%%$'\n'*}" &&
      [[ -z "$login_addr" || "$login_addr" == "$TS_IP" ]]; then return 0; fi
    sleep 3
  done
  return 1
}

# Removes the rule that opens 22/tcp on every interface; tailscale0 and UFW_ALLOW_SSH_FROM stay.
# Exit code 0: SSH is open on tailscale0 and for UFW_ALLOW_SSH_FROM only; 3: the rule is gone, but
# others may still open SSH (they are named, and stay); anything else: SSH is not known to be closed.
#
# UFW applies the first rule that matches, so the tailscale0 rule proves access only when nothing in
# front of it can stop a login over the tailnet. The login seen before does not prove it either: the
# open rule may have let it in. Whatever this script cannot rule out counts as in the way.
close_open_ssh_script() {
  printf "ssh_from='%s'\n" "${SSH_FROM[*]:-}" && ufw_rule_functions && cat <<'SCRIPT'
set -euo pipefail
export LC_ALL=C
nl=$'\n'
rules=$(ufw show added)
admitted=false
while IFS= read -r rule; do
  rule=${rule%% comment \'*}
  case "$rule" in
    "ufw allow in on tailscale0") admitted=true; break ;;
    "ufw deny "*|"ufw reject "*)
      if ! spares_tailnet_ssh "$rule"; then
        echo "[ssh-access] ERROR: this rule comes before the one for tailscale0 and can block SSH over Tailscale; 22/tcp stays open:" >&2
        echo "$rule" >&2
        exit 1
      fi ;;
  esac
done <<<"$rules"
if ! $admitted; then
  echo "[ssh-access] ERROR: no UFW rule admits tailscale0; 22/tcp stays open" >&2
  exit 1
fi
if [[ "$nl$rules$nl" == *"${nl}ufw allow 22/tcp"[\ $nl]* ]]; then
  ufw delete allow 22/tcp
  rules=$(ufw show added)
fi
# The rules of UFW_ALLOW_SSH_FROM as UFW writes them: the shortest form of an address, no /32 or
# /128, and the host bits cleared (UFW 0.36 does that for IPv4 only, so IPv6 is expected both ways).
expected=""
for cidr in $ssh_from; do
  nets=$(python3 -I -c 'import ipaddress, sys
i = ipaddress.ip_interface(sys.argv[1])
full = i.network.prefixlen == i.max_prefixlen
for a in {i.network.network_address, i.ip if i.version == 6 else i.network.network_address}:
    print(a if full else "%s/%d" % (a, i.network.prefixlen))' "$cidr" 2>/dev/null) || nets=$cidr
  for net in $nets; do expected+="ufw allow from $net to any port 22 proto tcp"$'\n'; done
done
left=""
while IFS= read -r line; do
  rule=${line%% comment \'*}
  case "$rule" in
    "ufw allow in on tailscale0"|"ufw allow in on tailscale0 "*|"ufw limit in on tailscale0"|"ufw limit in on tailscale0 "*) ;;
    "ufw allow "*|"ufw limit "*)
      if ! spares_ssh "$rule" && [[ "$nl$expected" != *"$nl$rule$nl"* ]]; then left+="$line"$'\n'; fi ;;
  esac
done <<<"$rules" || exit 1
if [ -n "$left" ]; then
  echo "[ssh-access] WARNING: these rules may still open SSH to more than Tailscale; delete what is not wanted:" >&2
  printf '%s' "$left" >&2
  exit 3
fi
SCRIPT
}

if $SKIP_UFW; then
  info "Firewall left alone (--skip-ufw): who can reach 22/tcp is unchanged"
else
  # The address a login over Tailscale goes to is what the host's tailscale0 interface has now,
  # whatever an earlier step or a variable says: a LAN address here would "prove" access that ends
  # with the open rule. With --skip-tailscale the host may be on the tailnet already.
  TS_IP=$(tailscale0_ip) || TS_IP=""
  if tailscale_ssh_works; then
    # Built on its own first, as in step 3.
    close_rc=0
    if step_script=$(close_open_ssh_script); then remote_script "$step_script" >&2 || close_rc=$?; else close_rc=1; fi
    case "$close_rc" in
      0) ok "SSH over Tailscale works (${SSH_USER}@${TS_IP}); UFW no longer opens 22/tcp on every interface${SSH_FROM[*]:+ (the rules for ${SSH_FROM[*]} stay)}" ;;
      3) warn "SSH over Tailscale works (${SSH_USER}@${TS_IP}), but other rules may still open SSH (see above); it is not closed" ;;
      *) warn "Could not close 22/tcp (see the message above); check 'ufw show added' on the host" ;;
    esac
    if [[ "$close_rc" == 0 || "$close_rc" == 3 ]] && [[ -z "$TAILSCALE_TAG" ]]; then
      warn "If this device is untagged, its Tailscale key expires and SSH with it: tag it (TAILSCALE_TAG) or turn key expiry off in the admin console"
    fi
  else
    warn "SSH over Tailscale is not confirmed from this machine, so the firewall keeps the access it has now."
    warn "  1. Log in over Tailscale:  ssh ${SSH_USER}@${TS_IP:-<tailscale-ip>}"
    warn "     (this machine on the tailnet? does the tailnet policy allow SSH without a browser check?)"
    warn "  2. Then re-run this script, or on the host, if it has the open rule:  sudo ufw delete allow 22/tcp"
    [[ ${#SSH_FROM[@]} -gt 0 ]] || warn "  To keep SSH from a LAN as well, set UFW_ALLOW_SSH_FROM=<cidr> in ${ENV_FILE} first."
  fi
fi

echo ""
info "=== GPU host provisioning complete ==="
info "  Host:      ${HOSTNAME} (${EXTERNAL_IP})"
info "  Tailscale: ${TS_IP:-unknown}"
info ""
info "Next steps:"
info "  1. Join K3s:  tools/k3s/join-worker.sh ${ENV_ARG} ${WORKER_ARG}"
info "  2. GPU setup: tools/k3s/gpu-nvidia.sh ${ENV_ARG} ${WORKER_ARG}"
