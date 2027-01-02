#!/usr/bin/env bash
# Hetzner Cloud provisioning helper
#
# Creates, provisions and destroys Hetzner Cloud VMs through the Hetzner Cloud API. Three kinds of node:
#
#   server          (default) a K3s server on a cloud VM, with a Hetzner Cloud private network.
#   private worker  MASTER_PRIVATE_IP set: a K3s agent that joins a cloud server over that network.
#   tenant worker   --worker <tenant>-<n>: a VM in the OPERATING org's Hetzner project (the env's ops
#                   token) that runs only one tenant's pods and joins an existing cluster (bare metal or
#                   cloud) over Tailscale as an isolated tenant worker, through tools/k3s/join-worker.sh
#                   --tenant. The ops org holds root and every key; the tenant gets no shell. No private
#                   network, no public inbound port but Tailscale's, no DNS records.
#                   See docs/HETZNER-CLOUD-TENANT.md.
#   scope worker    --scope-worker <scope>-<n>: a platform worker of an entity scope (INFRA-269): a VM in
#                   the ops project, in the scope's Hetzner placement group (spread), private network and
#                   firewall, that joins the cluster over Tailscale as a platform worker (join-worker.sh,
#                   no --tenant) with the scope's label and NoSchedule taint, so only the scope's own
#                   Kafka, Scylla and apps run there. Config: envs/<env>/scopes/<scope>/scope.properties;
#                   the node's envs/<env>/<scope>-<n>/env.properties is generated from it.
#
# Usage:
#   tools/provision-hetzner-cloud.sh <env-name> [--worker <tenant>-<n> | --scope-worker <scope>-<n>] [flags]
#   tools/provision-hetzner-cloud.sh <env-name> --scope-destroy <scope> [--confirm <scope>] [--dry-run]
#
# Flags:
#   --worker NAME           Tenant worker mode: config in envs/<env>/<NAME>/env.properties
#   --scope-worker NAME     Scope worker mode, NAME=<scope>-<n>: config in envs/<env>/scopes/<scope>/scope.properties
#   --scope-destroy SCOPE   Destroy every node of the scope (<scope>-1..NODES and any other server labelled
#                           with the scope), then its placement group, firewall and network. --confirm SCOPE
#   --ssh-key PATH          SSH key path (default: ~/.ssh/id_ed25519)
#   --create-server         Create server only (skip provisioning)
#   --provision-only        Provision existing server (skip creation)
#   --no-join               Tenant worker: provision the node but do not run join-worker.sh
#   --skip-diagnose         Skip pre-flight checks
#   --skip-dns              Skip Cloudflare DNS setup (never done for a tenant worker)
#   --skip-tailscale        Skip Tailscale setup (not possible for a tenant worker)
#   --destroy               Tear down server (with confirmation)
#   --confirm NAME          Answer the --destroy confirmation non-interactively (must equal the server name)
#   --dry-run               Print every API call (method, URL, body with secrets redacted) and every
#                           remote step instead of running it. GET calls still run when a token is
#                           available, so the plan reflects what exists; nothing is created or deleted.
#   --debug                 Verbose logging
#
# Server / private worker: envs/<env>/env.properties with
#   HOSTNAME=example.domain.tld
#   ACME_EMAIL=admin@example.com
#   HCLOUD_SERVER_TYPE=cpx32         # Hetzner Cloud server type
#   HCLOUD_LOCATION=hel1             # Location (fsn1, nbg1, hel1)
#   HCLOUD_IMAGE=ubuntu-24.04        # OS image
#   HCLOUD_NETWORK_ZONE=eu-central   # For private network
#   PRIVATE_IP=10.0.0.2/16           # Private network IP
#   TAILSCALE_TAG=tag:env-<env>      # the device's tailnet tag (auth key + --advertise-tags);
#                                    #   unset: the device joins untagged (user-owned), with a warning
#   K3S_AUDIT_LOG=true               # optional: the Kubernetes API audit log, about 1 GB at most (off by default)
#   PUBLIC_INTERFACES=eth0           # optional, in any mode: the interfaces on which the NodePort range is closed;
#                                    #   default: those with a default route and a public address
#   # Optional: private worker mode
#   # MASTER_PRIVATE_IP=10.0.0.1
#   # MASTER_HOSTNAME=master.example.domain.tld
#
# Tenant worker: envs/<env>/<tenant>-<n>/env.properties (the same file tools/k3s/join-worker.sh reads)
#   TENANT=symbioen                  # DNS label; the node is named <tenant>-*
#   MASTER_VLAN_IP=100.x.y.z         # the cluster server's Tailscale IP
#   MASTER_HOSTNAME=prod.example.com # the cluster server's hostname
#   HCLOUD_SERVER_TYPE=cx33          # default cx33
#   HCLOUD_LOCATION=hel1             # default hel1; put it where the cluster server is
#   HCLOUD_IMAGE=ubuntu-24.04
#   # Written by this script: EXTERNAL_IP (public IPv4), VLAN_IP (Tailscale IPv4), SSH_VIA=tailscale
#   # Optional: HCLOUD_TOKEN_FILE, TAILSCALE_TAG (default tag:tenant-<tenant>), HCLOUD_FIREWALL_SSH_CIDRS,
#   #           TAILSCALE_DENY_TESTS. Not REGISTRY_HOSTS: a tenant node pulls over public 443.
#   The API token is the ops org's: envs/shared/secrets.plain/hetzner-cloud-token.txt (or its sops copy
#   in secrets.sops/), or HCLOUD_TOKEN_FILE (relative to envs/) for an env whose nodes live in another
#   ops project. Every resource is labelled managed-by=infra-skills, tenant=<tenant>, node=<name>;
#   nothing without those labels is changed or deleted.
#
# Scope worker: envs/<env>/scopes/<scope>/scope.properties (read by provision::load_scope)
#   NODES=3                          # nodes <scope>-1..<scope>-NODES; at most 10 (one spread placement group)
#   HCLOUD_SERVER_TYPE=ccx23         # required; checked for stock and price in HCLOUD_LOCATION
#   HCLOUD_LOCATION=hel1             # one location for every node of the scope (low ping)
#   HCLOUD_IMAGE=ubuntu-24.04
#   # Optional: SCOPE_TAILSCALE_TAG (default tag:scope-<scope>), SCOPE_NETWORK_RANGE (default 10.90.0.0/16;
#   #   node n gets .<n+10> of its first /24), SCOPE_NETWORK_ZONE (default from the location),
#   #   MASTER_VLAN_IP / MASTER_HOSTNAME (default: the env's TAILSCALE_IP / HOSTNAME), SCOPE_REGISTRY_HOSTS
#   #   (default harbor.<HOSTNAME>, the platform-worker convention: Harbor pinned to the server's Tailscale IP),
#   #   HCLOUD_TOKEN_FILE, HCLOUD_FIREWALL_SSH_CIDRS, TAILSCALE_POLICY_CHECK=warn.
#   Shared resources <env>-<scope> (placement group, firewall) and <env>-<scope>-net (network) carry
#   managed-by=infra-skills, scope=<scope>, env=<env>; each server also node=<scope>-<n>.
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &>/dev/null && pwd)
REPO_ROOT=$(cd -- "${SCRIPT_DIR}/.." && pwd)
source "$REPO_ROOT/tools/provision-common.sh"
ENV_ROOT=$(provision::envs_root)

# Colors
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'

function usage() {
  cat <<USAGE
Hetzner Cloud provisioning
Usage: $0 <env-name> [--worker NAME | --scope-worker NAME | --scope-destroy SCOPE] [--ssh-key PATH] [--create-server] [--provision-only] [--no-join]
          [--skip-diagnose] [--skip-dns] [--skip-tailscale] [--destroy] [--confirm NAME] [--dry-run] [--debug]

Examples:
  $0 cloud-test --ssh-key ~/.ssh/id_ed25519
  $0 cloud-test --create-server           # Create server only
  $0 cloud-test --provision-only           # Provision existing server
  $0 cloud-test --destroy                  # Tear down server
  $0 prod --worker symbioen-1 --dry-run    # Tenant worker: print the plan
  $0 prod --worker symbioen-1              # Tenant worker: create, provision, join
  $0 prod --worker symbioen-1 --destroy    # Tenant worker: drain/remove from the cluster, then delete
  $0 prod --scope-worker primary-2 --dry-run   # Scope worker: print the plan
  $0 prod --scope-worker primary-2             # Scope worker: create, provision, join (labelled, tainted)
  $0 prod --scope-worker primary-2 --destroy   # Scope worker: remove + uninstall, delete; shared resources when empty
  $0 prod --scope-destroy primary --confirm primary   # Every node of scope primary, then its shared resources

Server / private worker: envs/<env>/env.properties with
  HOSTNAME=example.domain.tld
  ACME_EMAIL=admin@example.com
  HCLOUD_SERVER_TYPE=cax11         # Hetzner Cloud server type (default: cax11)
  HCLOUD_LOCATION=hel1             # Location (default: hel1)
  HCLOUD_IMAGE=ubuntu-24.04        # OS image (default: ubuntu-24.04)
  HCLOUD_NETWORK_ZONE=eu-central   # For private network (default: eu-central)
  PRIVATE_IP=10.0.0.2/16           # Private network IP
  # Optional: private worker mode
  # MASTER_PRIVATE_IP=10.0.0.1
  # MASTER_HOSTNAME=master.example.domain.tld

Tenant worker (--worker NAME): envs/<env>/NAME/env.properties with
  TENANT=<tenant>                  # NAME must be <tenant>-*
  MASTER_VLAN_IP=100.x.y.z         # cluster server's Tailscale IP
  MASTER_HOSTNAME=<server hostname>
  HCLOUD_SERVER_TYPE=cx33          # default: cx33
  HCLOUD_LOCATION=hel1             # default: hel1
  Token: the ops project's, envs/shared/secrets.plain/hetzner-cloud-token.txt (or HCLOUD_TOKEN_FILE)
  See docs/HETZNER-CLOUD-TENANT.md.

Scope worker (--scope-worker <scope>-<n>): envs/<env>/scopes/<scope>/scope.properties with
  NODES=3, HCLOUD_SERVER_TYPE=<type>, HCLOUD_LOCATION=hel1, HCLOUD_IMAGE=ubuntu-24.04
  Optional: SCOPE_TAILSCALE_TAG (tag:scope-<scope>), SCOPE_NETWORK_RANGE (10.90.0.0/16), SCOPE_REGISTRY_HOSTS
  Generates envs/<env>/<scope>-<n>/env.properties (the file join-worker.sh reads).
USAGE
}

function info(){ echo -e "${BLUE}[INFO]${NC} $*" >&2; }
function ok(){ echo -e "${GREEN}[OK]${NC} $*" >&2; }
function warn(){ echo -e "${YELLOW}[WARN]${NC} $*" >&2; }
function err(){ echo -e "${RED}[ERROR]${NC} $*" >&2; }
function debug(){ $DEBUG && echo -e "${YELLOW}[DEBUG]${NC} $*" >&2 || true; }
function dbg(){ if $DEBUG; then echo -e "${YELLOW}[DEBUG]${NC} $*" >&2; fi }
# Dry-run output goes to the script's stdout (fd 3, also from inside $(...)), so a plan can be
# captured with > plan.txt while the log stays on stderr.
exec 3>&1
function plan(){ echo -e "[DRY-RUN] $*" >&3; }

if [[ ${1:-} == "-h" || ${1:-} == "--help" ]]; then
  usage
  exit 0
fi

if [[ ${1:-} == "" ]]; then
  echo -e "${YELLOW}No env-name provided. Available environments:${NC}"
  find "${ENV_ROOT}" -maxdepth 2 -type f -name env.properties -print | sed "s#${ENV_ROOT}/##; s#/env.properties##" | sort || true
  echo
  usage
  exit 1
fi

ENV_NAME=$1; shift || true
CLUSTER_DIR="${ENV_ROOT}/${ENV_NAME}"
ENV_DIR="${CLUSTER_DIR}"

SSH_KEY="${SSH_KEY:-}"
CREATE_SERVER=true
PROVISION_SERVER=true
SKIP_DIAGNOSE=false
SKIP_DNS=false
SKIP_TAILSCALE=false
DESTROY=false
DESTROY_CONFIRM=""
DRY_RUN=false
DEBUG=false
WORKER_NAME=""
SCOPE_WORKER_NAME=""
SCOPE_DESTROY_NAME=""
NO_JOIN=false

# Default behavior: run everything unless specifically limited
DEFAULT_RUN_ALL=true

while [[ $# -gt 0 ]]; do
  case "$1" in
    --ssh-key)
      SSH_KEY="$2"; shift 2;;
    --worker)
      WORKER_NAME="$2"; shift 2;;
    --scope-worker)
      SCOPE_WORKER_NAME="$2"; shift 2;;
    --scope-destroy)
      SCOPE_DESTROY_NAME="$2"; shift 2;;
    --create-server)
      CREATE_SERVER=true; PROVISION_SERVER=false; DEFAULT_RUN_ALL=false; shift;;
    --provision-only)
      CREATE_SERVER=false; PROVISION_SERVER=true; DEFAULT_RUN_ALL=false; shift;;
    --no-join)
      NO_JOIN=true; shift;;
    --skip-diagnose)
      SKIP_DIAGNOSE=true; shift;;
    --skip-dns)
      SKIP_DNS=true; shift;;
    --skip-tailscale)
      SKIP_TAILSCALE=true; shift;;
    --destroy)
      DESTROY=true; shift;;
    --confirm)
      DESTROY_CONFIRM="$2"; shift 2;;
    --dry-run)
      DRY_RUN=true; shift;;
    --debug)
      DEBUG=true; shift;;
    -h|--help)
      usage; exit 0;;
    *)
      echo -e "${RED}Unknown argument: $1${NC}"; usage; exit 1;;
  esac
done

# Validate local keys before continuing (the SSH key goes onto the node; the age key decrypts sops copies)
if ! provision::validate_local_keys; then
  if $DRY_RUN; then
    provision::warn "Missing local keys (continuing: --dry-run)."
  else
    provision::warn "Missing required local keys. Aborting provisioning."
    exit 1
  fi
fi

# ============================================================================
# Scope worker setup (INFRA-269): helpers used before the node's env.properties is sourced
# ============================================================================

# A value of the cluster's own env.properties, read in a subshell: the server's keys (EXTERNAL_IP,
# VLAN_IP, TAILSCALE_TAG, ...) never become a scope node's.
function scope::cluster_value(){
  # shellcheck disable=SC1090,SC1091
  ( unset HOSTNAME TAILSCALE_IP HCLOUD_TOKEN_FILE "$1"; source "${CLUSTER_DIR}/env.properties" >/dev/null 2>&1
    printf '%s' "${!1:-}" )
}

# The Hetzner network zone of a location (the scope network's subnet must be in the servers' zone).
function scope::network_zone(){
  case "$1" in
    fsn1|nbg1|hel1) echo eu-central ;;
    ash) echo us-east ;;
    hil) echo us-west ;;
    sin) echo ap-southeast ;;
    *) return 1 ;;
  esac
}

# SCOPE_NETWORK_RANGE: 10.<a>.<b>.0/16..24, clear of the server path's lh-network (10.0.0.0/x) and of
# k3s' pod and service ranges (10.42/16, 10.43/16), which every node routes.
function scope::network_range_valid(){
  [[ "$1" =~ ^10\.([0-9]{1,3})\.([0-9]{1,3})\.0/(1[6-9]|2[0-4])$ ]] || return 1
  local a="${BASH_REMATCH[1]}" b="${BASH_REMATCH[2]}"
  (( a >= 1 && a <= 255 && b <= 255 && a != 42 && a != 43 ))
}

# Node n's address in the scope network: .(n+10) of the range's first /24 (10.90.0.0/16 -> 10.90.0.11
# for n=1). Hetzner keeps .1 for the network's gateway.
function scope::node_ip(){
  local base="${1%/*}"
  echo "${base%.*}.$(( $2 + 10 ))"
}

# The scope node's tailnet tag: SCOPE_TAILSCALE_TAG (default tag:scope-<scope>). One well-formed tag;
# never a tenant tag (provision::tailscale_tag refuses those for every non-tenant node) and never
# another scope's tag.
function scope::tailscale_tag(){
  local what="$1" tag
  if [[ -z "${SCOPE_TAILSCALE_TAG:-}" ]]; then
    err "SCOPE_TAILSCALE_TAG is empty (${what}): a scope worker joins the tailnet tagged (default tag:scope-${SCOPE_NAME})"
    return 1
  fi
  tag=$(TAILSCALE_TAG="$SCOPE_TAILSCALE_TAG" provision::tailscale_tag "$what") || return 1
  if [[ "$tag" == tag:scope-* && "$tag" != "tag:scope-${SCOPE_NAME}" ]]; then
    err "SCOPE_TAILSCALE_TAG '${tag}' is another scope's tag; a node of scope ${SCOPE_NAME} carries tag:scope-${SCOPE_NAME} (${what})"
    return 1
  fi
  printf '%s\n' "$tag"
}

# The keys of a scope node's env.properties that come from scope.properties and the cluster's
# env.properties; rewritten on every create, so the node file never drifts from the scope.
function scope::node_env_keys(){
  printf '%s\n' \
    "SCOPE=${SCOPE_NAME}" \
    "MASTER_VLAN_IP=${SCOPE_MASTER_VLAN_IP}" \
    "MASTER_HOSTNAME=${SCOPE_MASTER_HOSTNAME}" \
    "HCLOUD_SERVER_TYPE=${HCLOUD_SERVER_TYPE}" \
    "HCLOUD_LOCATION=${HCLOUD_LOCATION}" \
    "HCLOUD_IMAGE=${HCLOUD_IMAGE}" \
    "TAILSCALE_TAG=${SCOPE_TS_TAG}" \
    "NODE_LABELS=${SCOPE_LABELS}" \
    "NODE_TAINTS=${SCOPE_TAINT}" \
    "REGISTRY_HOSTS=${SCOPE_NODE_REGISTRY_HOSTS}" \
    "SCOPE_PRIVATE_IP=${SCOPE_PRIVATE_IP}"
}

# Set KEY=VALUE in FILE (replace the first, drop repeats, or append); VALUE is written verbatim.
function scope::upsert(){
  local file="$1" key="$2" val="$3"
  awk -v k="$key" -v v="$val" '
    index($0, k "=") == 1 { if (!done) print k "=" v; done = 1; next }
    { print }
    END { if (!done) print k "=" v }' "$file" > "${file}.tmp" && mv "${file}.tmp" "$file"
}

# Writes (creates or updates) the scope node's env.properties, the file tools/k3s/join-worker.sh reads:
# the scope's keys, plus EXTERNAL_IP, VLAN_IP and SSH_VIA=tailscale that this script maintains.
# --dry-run: writes a temporary copy and prints the changed keys instead. Prints the path to source.
function scope::write_node_env(){
  local file="$1" target line key val before=""
  if $DRY_RUN; then
    target=$(mktemp "${TMPDIR:-/tmp}/scope-node-env.XXXXXX")
    [[ -f "$file" ]] && cat "$file" > "$target"
  else
    target="$file"
    mkdir -p "$(dirname "$file")"
  fi
  [[ -f "$file" ]] && before=$(cat "$file")
  if [[ ! -s "$target" ]]; then
    cat > "$target" <<NODE_ENV_EOF
# Scope worker ${NODE_NAME} of scope ${SCOPE_NAME} on cluster ${ENV_NAME} (Hetzner Cloud, the ops project).
# Generated by tools/provision-hetzner-cloud.sh --scope-worker from scopes/${SCOPE_NAME}/scope.properties
# and the cluster's env.properties: change those, not the keys below (rewritten on every run).
# join-worker.sh reads NODE_LABELS / NODE_TAINTS: the scope label and NoSchedule taint are set at
# registration. EXTERNAL_IP and VLAN_IP are written by the provisioner (SSH_VIA=tailscale: the
# public :22 is closed by the scope's Hetzner firewall).
EXTERNAL_IP=
VLAN_IP=
SSH_VIA=tailscale
NODE_ENV_EOF
  fi
  while IFS= read -r line; do
    key="${line%%=*}"; val="${line#*=}"
    scope::upsert "$target" "$key" "$val"
  done < <(scope::node_env_keys)
  if [[ "$(cat "$target")" != "$before" ]]; then
    if $DRY_RUN; then
      plan "write ${file}:"
      diff <(printf '%s\n' "$before") "$target" | sed -n 's/^> /    /p' >&3 || true
    else
      info "Wrote $(basename "$(dirname "$file")")/env.properties from the scope"
    fi
  fi
  printf '%s\n' "$target"
}

# --- Node kind ---
# NODE_ROLE: server | private-worker | tenant-worker | scope-worker
TENANT_MODE=false
SCOPE_MODE=false
SCOPE_DESTROY_ALL=false
# A scope worker's ufw admits its scope network (postinstall step 5); empty for every other node.
SCOPE_UFW_RANGE=""
if [[ -n "$SCOPE_WORKER_NAME" || -n "$SCOPE_DESTROY_NAME" ]]; then
  if [[ -n "$WORKER_NAME" || ( -n "$SCOPE_WORKER_NAME" && -n "$SCOPE_DESTROY_NAME" ) ]]; then
    err "--worker, --scope-worker and --scope-destroy exclude each other"; exit 1
  fi
  SCOPE_MODE=true
  if [[ -n "$SCOPE_DESTROY_NAME" ]]; then
    SCOPE_DESTROY_ALL=true; DESTROY=true
  fi
elif [[ -n "$WORKER_NAME" ]]; then
  TENANT_MODE=true
  ENV_DIR="${CLUSTER_DIR}/${WORKER_NAME}"
fi

if $SCOPE_MODE; then
  # A scope worker's settings come from the scope's file and the cluster's, never from the
  # operator's shell: an exported tag, tenant or location must not become the node's.
  unset TAILSCALE_TAG TENANT NODES HCLOUD_SERVER_TYPE HCLOUD_LOCATION HCLOUD_IMAGE SCOPE_TAILSCALE_TAG \
    SCOPE_NETWORK_RANGE SCOPE_NETWORK_ZONE SCOPE_REGISTRY_HOSTS MASTER_VLAN_IP MASTER_HOSTNAME \
    HCLOUD_TOKEN_FILE HCLOUD_FIREWALL_SSH_CIDRS TAILSCALE_POLICY_CHECK TAILSCALE_DENY_TESTS
  if $SCOPE_DESTROY_ALL; then
    SCOPE_NAME="$SCOPE_DESTROY_NAME"; NODE_NAME=""; SCOPE_INDEX=""
  else
    NODE_NAME="${SCOPE_WORKER_NAME//_/-}"
    SCOPE_NAME="${NODE_NAME%-*}"; SCOPE_INDEX="${NODE_NAME##*-}"
    if [[ "$NODE_NAME" != *-* || ! "$SCOPE_INDEX" =~ ^[1-9][0-9]*$ ]]; then
      err "--scope-worker takes <scope>-<n> with n = 1, 2, ... (got ${NODE_NAME})"; exit 1
    fi
  fi
  if [[ ! -f "${CLUSTER_DIR}/env.properties" ]]; then
    err "Environment file not found: ${CLUSTER_DIR}/env.properties (the cluster the scope joins)"; exit 1
  fi
  provision::load_scope "$ENV_NAME" "$SCOPE_NAME" || exit 1
  SCOPE_FILE=$(provision::scope_file "$ENV_NAME" "$SCOPE_NAME")
  if [[ ! "$NODES" =~ ^[0-9]+$ ]] || (( NODES < 1 || NODES > 10 )); then
    err "NODES=${NODES} in ${SCOPE_FILE}: 1 to 10 (a Hetzner spread placement group holds at most 10 servers)"; exit 1
  fi
  if ! $SCOPE_DESTROY_ALL && ! $DESTROY && (( SCOPE_INDEX > NODES )); then
    err "${NODE_NAME}: scope ${SCOPE_NAME} has NODES=${NODES} (${SCOPE_NAME}-1..${SCOPE_NAME}-${NODES}); raise NODES in ${SCOPE_FILE} first"; exit 1
  fi
  if [[ -z "${HCLOUD_SERVER_TYPE:-}" ]] && ! $DESTROY; then
    err "Set HCLOUD_SERVER_TYPE in ${SCOPE_FILE} (e.g. ccx23): the scope's Kafka and Scylla size it"; exit 1
  fi
  SCOPE_TS_TAG=$(scope::tailscale_tag "$SCOPE_FILE") || exit 1
  SCOPE_NETWORK_RANGE="${SCOPE_NETWORK_RANGE:-10.90.0.0/16}"
  if ! scope::network_range_valid "$SCOPE_NETWORK_RANGE"; then
    err "SCOPE_NETWORK_RANGE=${SCOPE_NETWORK_RANGE} in ${SCOPE_FILE}: use 10.<a>.<b>.0/16..24, not 10.0/16 (lh-network) nor 10.42 or 10.43 (k3s pods and services)"; exit 1
  fi
  SCOPE_UFW_RANGE="${SCOPE_NETWORK_RANGE}"
  SCOPE_NETWORK_ZONE="${SCOPE_NETWORK_ZONE:-$(scope::network_zone "$HCLOUD_LOCATION" || true)}"
  if [[ -z "$SCOPE_NETWORK_ZONE" ]]; then
    err "No network zone known for HCLOUD_LOCATION=${HCLOUD_LOCATION}: set SCOPE_NETWORK_ZONE in ${SCOPE_FILE}"; exit 1
  fi
  SCOPE_MASTER_VLAN_IP="${MASTER_VLAN_IP:-$(scope::cluster_value TAILSCALE_IP)}"
  SCOPE_CLUSTER_HOSTNAME=$(scope::cluster_value HOSTNAME)
  SCOPE_MASTER_HOSTNAME="${MASTER_HOSTNAME:-${SCOPE_CLUSTER_HOSTNAME}}"
  # The platform-worker convention (e.g. a GPU worker): Harbor's hostname pinned to the server's
  # Tailscale IP, so images are pulled over the tailnet (the scope tag is granted tcp:443 there).
  SCOPE_NODE_REGISTRY_HOSTS="${SCOPE_REGISTRY_HOSTS-${SCOPE_CLUSTER_HOSTNAME:+harbor.${SCOPE_CLUSTER_HOSTNAME}}}"
  HCLOUD_TOKEN_FILE="${HCLOUD_TOKEN_FILE:-$(scope::cluster_value HCLOUD_TOKEN_FILE)}"
  [[ -n "$HCLOUD_TOKEN_FILE" ]] || unset HCLOUD_TOKEN_FILE
  HCLOUD_FIREWALL_SSH_CIDRS="${HCLOUD_FIREWALL_SSH_CIDRS:-}"
  if ! $DESTROY; then
    for v in SCOPE_MASTER_VLAN_IP SCOPE_MASTER_HOSTNAME; do
      if [[ -z "${!v}" ]]; then
        err "No ${v#SCOPE_}: set it in ${SCOPE_FILE}, or TAILSCALE_IP / HOSTNAME in ${CLUSTER_DIR}/env.properties"; exit 1
      fi
    done
  fi
  # Tailscale is the only way in: the node's public interface admits nothing else.
  if $SKIP_TAILSCALE; then
    err "--skip-tailscale is not possible for a scope worker: it joins the cluster over Tailscale"; exit 1
  fi
  # Shared by every node of the scope; each is labelled with the scope and the env.
  SCOPE_SHARED_NAME="${ENV_NAME}-${SCOPE_NAME}"
  SCOPE_PLACEMENT_GROUP_NAME="${SCOPE_SHARED_NAME}"
  SCOPE_NETWORK_NAME="${SCOPE_SHARED_NAME}-net"
  SCOPE_LABELS_JSON=$(jq -cn --arg scope "$SCOPE_NAME" --arg env "$ENV_NAME" \
    '{"managed-by": "infra-skills", scope: $scope, env: $env}')
  NODE_ROLE="scope-worker"
  SKIP_DNS=true
  WORKER_MODE=true
  HCLOUD_FIREWALL_NAME="${SCOPE_SHARED_NAME}"
  # The firewall is the scope's (no node label), like the placement group and the network.
  HCLOUD_FIREWALL_LABELS_JSON="${SCOPE_LABELS_JSON}"
  TAILSCALE_TAG="${SCOPE_TS_TAG}"
  # Device lookups match the tag too (never another owner's same-named device).
  TS_DEVICE_TAG="${SCOPE_TS_TAG}"
  if ! $SCOPE_DESTROY_ALL; then
    ENV_DIR="${CLUSTER_DIR}/${NODE_NAME}"
    ENV_FILE="${ENV_DIR}/env.properties"
    SCOPE_PRIVATE_IP=$(scope::node_ip "$SCOPE_NETWORK_RANGE" "$SCOPE_INDEX")
    if ! $DESTROY; then
      SCOPE_NODE_ENV_SOURCE=$(scope::write_node_env "$ENV_FILE") || exit 1
      unset PUBLIC_INTERFACES  # from the file only, like the keys of the other modes below
      provision::xtrace_off  # the file can hold credentials
      # shellcheck disable=SC1090
      source "$SCOPE_NODE_ENV_SOURCE"
      provision::xtrace_restore
      $DRY_RUN && rm -f "$SCOPE_NODE_ENV_SOURCE"
    elif [[ -f "$ENV_FILE" ]]; then
      provision::xtrace_off  # the file can hold credentials
      # shellcheck disable=SC1090
      source "$ENV_FILE"
      provision::xtrace_restore
    fi
    TAILSCALE_TAG="${SCOPE_TS_TAG}"
  fi
  HOSTNAME="${NODE_NAME}"
  HCLOUD_SERVER_NAME="${NODE_NAME}"
  PRIVATE_IP_ADDR=""
else
  ENV_FILE="${ENV_DIR}/env.properties"

  if [[ ! -f "${ENV_FILE}" ]]; then
    echo -e "${RED}Environment file not found: ${ENV_FILE}${NC}"
    exit 1
  fi

  # bash sets HOSTNAME to the local machine's name; a tenant worker's env.properties need not set it.
  $TENANT_MODE && unset HOSTNAME
  # The tailnet tag, the tenant and the audit switch come from this file only, never from the operator's shell.
  unset TAILSCALE_TAG TENANT K3S_AUDIT_LOG PUBLIC_INTERFACES
  provision::xtrace_off  # the file can hold credentials
  # shellcheck disable=SC1090
  source "${ENV_FILE}"
  provision::xtrace_restore
fi
# Names of interfaces, checked now rather than on a server that has been created.
$DESTROY || provision::nodeport_guard_script "${PUBLIC_INTERFACES:-}" >/dev/null || exit 1

if $SCOPE_MODE; then
  :  # set up above
elif $TENANT_MODE; then
  NODE_ROLE="tenant-worker"
  NODE_NAME="${WORKER_NAME//_/-}"
  if [[ -z "${TENANT:-}" ]]; then
    err "--worker is the tenant worker mode: set TENANT=<tenant> in ${ENV_FILE}"; exit 1
  fi
  if [[ ! "$TENANT" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]]; then
    err "TENANT must be a DNS label: ${TENANT}"; exit 1
  fi
  if [[ ! "$NODE_NAME" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ || "$NODE_NAME" != "${TENANT}-"* ]]; then
    err "A worker of tenant ${TENANT} must be named ${TENANT}-<n> (got ${NODE_NAME}): the admission policies recognise tenant nodes by name"
    exit 1
  fi
  for v in MASTER_VLAN_IP MASTER_HOSTNAME; do
    if [[ -z "${!v:-}" ]]; then
      err "Missing required variable ${v} in ${ENV_FILE}"; exit 1
    fi
  done
  # Tailscale is the only way in: the node's public interface admits nothing else.
  if $SKIP_TAILSCALE; then
    err "--skip-tailscale is not possible for a tenant worker: it joins the cluster over Tailscale"; exit 1
  fi
  SKIP_DNS=true
  HOSTNAME="${NODE_NAME}"
  HCLOUD_SERVER_TYPE="${HCLOUD_SERVER_TYPE:-cx33}"
  HCLOUD_LOCATION="${HCLOUD_LOCATION:-hel1}"
  HCLOUD_IMAGE="${HCLOUD_IMAGE:-ubuntu-24.04}"
  HCLOUD_SERVER_NAME="${NODE_NAME}"
  HCLOUD_FIREWALL_NAME="${HCLOUD_FIREWALL_NAME:-${NODE_NAME}}"
  HCLOUD_FIREWALL_SSH_CIDRS="${HCLOUD_FIREWALL_SSH_CIDRS:-}"
  # A tenant worker carries tag:tenant-<TENANT> and nothing else (provision::tailscale_tag refuses any
  # other value before an API call; the policy check below cannot be relaxed past it).
  TAILSCALE_TAG=$(provision::tailscale_tag "${ENV_FILE}" "${TENANT}") || exit 1
  # Device lookups match the tag too, so a same-named device of someone else on a shared tailnet is
  # never matched (or deleted).
  TS_DEVICE_TAG="${TAILSCALE_TAG}"
  PRIVATE_IP_ADDR=""
  WORKER_MODE=true
else
  # Defaults for cloud-specific properties
  HCLOUD_SERVER_TYPE="${HCLOUD_SERVER_TYPE:-cax11}"
  HCLOUD_LOCATION="${HCLOUD_LOCATION:-hel1}"
  HCLOUD_IMAGE="${HCLOUD_IMAGE:-ubuntu-24.04}"
  HCLOUD_NETWORK_ZONE="${HCLOUD_NETWORK_ZONE:-eu-central}"
  # The server's tailnet tag (TAILSCALE_TAG, e.g. tag:env-prod): its auth key is minted with it and
  # postinstall passes --advertise-tags, so a re-provision keeps the tag. Unset: untagged, with a
  # warning. Devices are matched by hostname alone, so a re-provision also removes the old device of
  # the same name, tagged or not.
  # --skip-tailscale keeps it too, for the `tailscale up` command that the run prints.
  TAILSCALE_TAG=$(provision::tailscale_tag "${ENV_FILE}") || exit 1
  TS_DEVICE_TAG=""
  K3S_AUDIT_LOG=$(provision::host_switch K3S_AUDIT_LOG "${ENV_FILE}") || exit 1

  # Validate required properties
  REQUIRED=(HOSTNAME PRIVATE_IP)
  for v in "${REQUIRED[@]}"; do
    if [[ -z "${!v:-}" ]]; then
      echo -e "${RED}Missing required variable ${v} in ${ENV_FILE}${NC}"; exit 1
    fi
  done

  # Ensure PRIVATE_IP has CIDR notation
  if [[ "${PRIVATE_IP}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    PRIVATE_IP="${PRIVATE_IP}/16"
  fi
  PRIVATE_IP_ADDR="${PRIVATE_IP%/*}"

  # Determine if this node should join an existing master as a worker
  WORKER_MODE=false
  NODE_ROLE=server
  if [[ -n "${MASTER_PRIVATE_IP:-}" ]]; then
    WORKER_MODE=true
    NODE_ROLE=private-worker
    if [[ -z "${MASTER_HOSTNAME:-}" ]]; then
      echo -e "${RED}MASTER_PRIVATE_IP is set but MASTER_HOSTNAME is missing in ${ENV_FILE}${NC}"; exit 1
    fi
  fi

  # Derive server name from env name (Hetzner Cloud server names)
  HCLOUD_SERVER_NAME="${ENV_NAME}"

  # Network name derived from hostname base domain
  HCLOUD_NETWORK_NAME="lh-network"
fi

# Labels on every Hetzner resource this script creates, so destroy and a later run find them.
# A scope node: the scope's labels plus node=<name> (scope::select_node sets them per node).
HCLOUD_LABELS_JSON=$(jq -cn --arg node "$HCLOUD_SERVER_NAME" --arg tenant "${TENANT:-}" --argjson scope "${SCOPE_LABELS_JSON:-null}" \
  '{"managed-by": "infra-skills", "node": $node} + (if $tenant != "" then {tenant: $tenant} else {} end) + ($scope // {})')

SSH_PORT=22

SSH_OPTS=(
  -o BatchMode=yes
  -o StrictHostKeyChecking=accept-new
  -o UserKnownHostsFile=${HOME}/.ssh/known_hosts
  -o ConnectTimeout=10
)
[[ -n "${SSH_KEY}" ]] && SSH_OPTS+=(-i "${SSH_KEY}")

# Determine SSH key for cloud-init
if [[ -n "${SSH_KEY}" ]]; then
  PROV_SSH_KEY="${SSH_KEY}"
  PROV_SSH_PUB="${SSH_KEY}.pub"
else
  PROV_SSH_KEY=$(provision::default_ssh_key_base) || { err "No SSH key found"; exit 1; }
  PROV_SSH_PUB="${PROV_SSH_KEY}.pub"
fi
if [[ ! -f "${PROV_SSH_PUB}" ]]; then
  err "SSH public key not found: ${PROV_SSH_PUB}"
  exit 1
fi
SSH_PUBKEY_CONTENT=$(cat "${PROV_SSH_PUB}")

# ============================================================================
# Hetzner Cloud API functions
# ============================================================================

HCLOUD_API="${HCLOUD_API:-https://api.hetzner.cloud/v1}"
HCLOUD_TOKEN=""

# Where the API token of the project the node lives in is read from: the ops org's project (a
# tenant worker too: the ops org owns the VM, so nobody else has its console, rescue system or
# root password reset). HCLOUD_TOKEN_FILE, relative to envs/, points at another ops project. An
# HCLOUD_TOKEN in the environment is never used (the hcloud CLI's variable may hold any project).
function hcloud::token_file(){
  if [[ -n "${HCLOUD_TOKEN_FILE:-}" ]]; then
    if [[ "$HCLOUD_TOKEN_FILE" == /* ]]; then echo "$HCLOUD_TOKEN_FILE"; else echo "${ENV_ROOT}/${HCLOUD_TOKEN_FILE}"; fi
  else
    echo "${ENV_ROOT}/shared/secrets.plain/hetzner-cloud-token.txt"
  fi
}

function hcloud::read_token__impl(){
  local token_file sops_file
  token_file=$(hcloud::token_file)
  if [[ -f "$token_file" ]]; then
    HCLOUD_TOKEN=$(tr -d '\n\r' < "$token_file" | provision::trim)
  else
    sops_file="${token_file/\/secrets.plain\//\/secrets.sops\/}"
    if [[ "$sops_file" != "$token_file" && -f "$sops_file" ]]; then
      HCLOUD_TOKEN=$(sops -d "$sops_file" 2>/dev/null | tr -d '\n\r' | provision::trim) || HCLOUD_TOKEN=""
      [[ -z "$HCLOUD_TOKEN" ]] && { err "Cannot decrypt ${sops_file} (SOPS_AGE_KEY_FILE?)"; return 1; }
    else
      err "Hetzner Cloud API token not found: $token_file"
      err ""
      err "Create this file with the project's Hetzner Cloud API token:"
      err "  1. Go to https://console.hetzner.cloud → Project → Security → API Tokens"
      err "  2. Create a Read & Write token in your own (operating org's) project"
      err "  3. Save it to: $token_file"
      err "  4. Encrypt with: tools/sops/encrypt.sh $(basename "$(dirname "$(dirname "$token_file")")") $(basename "$token_file")"
      return 1
    fi
  fi
  if [[ -z "${HCLOUD_TOKEN:-}" ]]; then
    err "Hetzner Cloud API token file is empty: $token_file"
    return 1
  fi
  dbg "Hetzner Cloud token read from $(hcloud::token_file) (or its sops copy)"
}
# Holds the Hetzner token: runs with xtrace off, so `bash -x` cannot print it (INFRA-237).
function hcloud::read_token(){ provision::without_xtrace hcloud::read_token__impl; }

# Body shown in a dry-run plan: user_data (it carries a Tailscale auth key) is replaced by its size.
function hcloud::redact_body(){
  jq -c 'if type == "object" and has("user_data") then .user_data = "<cloud-init: \(.user_data | length) bytes, not shown>" else . end' 2>/dev/null <<<"$1" || echo "<body>"
}

# Curl wrapper for the Hetzner Cloud API.
# Usage: hcloud::api METHOD PATH [JSON_BODY]
# The token goes to curl through a config on a file descriptor and the body through a 0600 temp file,
# so neither shows up in the process list. The answer that creates or rebuilds a server holds its root
# password, which nothing here uses: it is left out of the body, so that no caller, message or trace has it. Of
# an answer that is not JSON the caller gets only the size (provision::redacted_answer).
# --dry-run: a GET runs when a token is loaded (read-only) and is only printed otherwise; every other
# method is printed and never sent, and answers with a stand-in so the plan can go on.
function hcloud::api__impl(){
  local method="$1" path="$2" data="${3:-}"
  local url="${HCLOUD_API}${path}"
  dbg "HCLOUD ${method} ${url}"

  if $DRY_RUN && { [[ "$method" != GET ]] || ! provision::_is_set HCLOUD_TOKEN || [[ "$path" == *"<"* ]]; }; then
    if [[ -n "$data" ]]; then plan "HCLOUD ${method} ${url} $(hcloud::redact_body "$data")"; else plan "HCLOUD ${method} ${url}"; fi
    HCLOUD_LAST_HTTP="000"; HCLOUD_LAST_BODY=""
    case "${method} ${path}" in
      "POST /ssh_keys")  printf '%s' '{"ssh_key":{"id":"<ssh-key-id>"}}' ;;
      "POST /firewalls") printf '%s' '{"firewall":{"id":"<firewall-id>"}}' ;;
      "POST /placement_groups") printf '%s' '{"placement_group":{"id":"<placement-group-id>"}}' ;;
      "POST /networks")  printf '%s' '{"network":{"id":"<network-id>"}}' ;;
      "POST /servers")   printf '%s' '{"server":{"id":"<server-id>","status":"running","public_net":{"ipv4":{"ip":"<public-ipv4>"},"firewalls":[]}},"action":{"id":"<action-id>"}}' ;;
      "DELETE /servers/"*) printf '%s' '{"action":{"id":"<action-id>","status":"success"}}' ;;
      *) printf '%s' '{}' ;;
    esac
    return 0
  fi

  $DRY_RUN && plan "HCLOUD ${method} ${url}  (read-only, run)"
  local response http body body_file="" curl_rc
  local -a data_args=()
  if [[ -n "$data" ]]; then
    body_file=$(umask 077; mktemp "${TMPDIR:-/tmp}/hcloud-body.XXXXXX")
    printf '%s' "$data" >"$body_file"
    data_args=(--data-binary "@${body_file}")
  fi
  set +e
  response=$(curl -sS -X "$method" "$url" \
    -K <(printf 'header = "Authorization: Bearer %s"\n' "$HCLOUD_TOKEN") \
    -H "Content-Type: application/json" \
    ${data_args[@]+"${data_args[@]}"} -w "\n%{http_code}")
  curl_rc=$?
  set -e
  [[ -n "$body_file" ]] && rm -f "$body_file"

  if [[ $curl_rc -ne 0 ]]; then
    # curl has printed its own message. What it had received by then can hold a root password: not shown.
    err "HCLOUD curl failed with exit code $curl_rc"
    HCLOUD_LAST_HTTP="000"
    HCLOUD_LAST_BODY="(curl failed with exit code $curl_rc)"
    return 22
  fi

  http=$(printf "%s" "$response" | tail -n1)
  body=$(printf "%s\n" "$response" | sed '$d' | provision::redacted_answer)
  HCLOUD_LAST_HTTP="$http"
  HCLOUD_LAST_BODY="$body"

  dbg "HCLOUD status=${http}"
  if [[ ${#HCLOUD_LAST_BODY} -lt 500 ]]; then
    dbg "HCLOUD response: ${HCLOUD_LAST_BODY}"
  else
    dbg "HCLOUD response (truncated): ${HCLOUD_LAST_BODY:0:500}..."
  fi

  if [[ "$http" =~ ^2[0-9][0-9]$ ]]; then
    printf "%s" "$body"
    return 0
  else
    dbg "HCLOUD API error: HTTP ${http}, body: ${HCLOUD_LAST_BODY}"
    return 22
  fi
}
# Holds the Hetzner token (curl reads it from a config on a file descriptor, whose printf would
# show up in a trace): runs with xtrace off, so `bash -x` cannot print it (INFRA-237).
function hcloud::api(){ provision::without_xtrace hcloud::api__impl "$@"; }

# The API's own error message of the last failed call, one line.
function hcloud::last_error(){
  printf '%s' "${HCLOUD_LAST_BODY:-}" | jq -r '.error | "\(.code): \(.message)"' 2>/dev/null || printf '%s' "${HCLOUD_LAST_BODY:-no response}"
}

# Get server by name
# Returns server JSON or empty string
function hcloud::get_server(){
  local name="$1"
  local out
  out=$(hcloud::api GET "/servers?name=${name}" 2>/dev/null) || return 1
  local server
  server=$(printf '%s' "$out" | jq -c '.servers[0] // empty' 2>/dev/null)
  if [[ -n "$server" && "$server" != "null" ]]; then
    printf '%s' "$server"
    return 0
  fi
  return 1
}

# Check that a server type exists, is x86 or ARM as expected, is not deprecated and is currently
# available in the location (server_types[].locations[].available; GET /datacenters is gone since
# 2026-10-01). Prints the monthly price. On "not available" it lists what is available there.
function hcloud::check_server_type(){
  local type="$1" location="$2" out st
  out=$(hcloud::api GET "/server_types?name=${type}") || { err "Cannot read server type ${type}: $(hcloud::last_error)"; return 1; }
  st=$(printf '%s' "$out" | jq -c '.server_types[0] // empty')
  if [[ -z "$st" ]]; then
    if $DRY_RUN && ! provision::is_set HCLOUD_TOKEN; then
      plan "(no token: server type ${type} in ${location} not checked)"
      return 0
    fi
    err "Unknown Hetzner Cloud server type: ${type}"
    return 1
  fi
  local summary available deprecated
  summary=$(printf '%s' "$st" | jq -r --arg loc "$location" '
    "\(.name): \(.architecture), \(.cores) vCPU (\(.cpu_type)), \(.memory) GB RAM, \(.disk) GB disk, " +
    ((.prices[] | select(.location == $loc) | "EUR \(.price_monthly.net | tonumber * 100 | round / 100)/month net in \($loc)") // "no price in \($loc)")')
  available=$(printf '%s' "$st" | jq -r --arg loc "$location" '[.locations[]? | select(.name == $loc) | .available] | if length == 0 then "unknown" else (first | tostring) end')
  deprecated=$(printf '%s' "$st" | jq -r --arg loc "$location" '(.deprecation.unavailable_after // ([.locations[]? | select(.name == $loc) | .deprecation.unavailable_after // empty] | first)) // empty')
  info "Server type ${summary}"
  if [[ -n "$deprecated" ]]; then
    err "Server type ${type} is deprecated in ${location} (unavailable after ${deprecated})"
  fi
  if [[ "$available" != "true" || -n "$deprecated" ]]; then
    [[ -z "$deprecated" ]] && err "Server type ${type} is not available in ${location} right now (available=${available})"
    local mem arch all
    mem=$(printf '%s' "$st" | jq -r '.memory')
    arch=$(printf '%s' "$st" | jq -r '.architecture')
    all=$(hcloud::api GET "/server_types?per_page=50") || all='{}'
    info "Available ${arch} types in ${location} with at least ${mem} GB (set HCLOUD_SERVER_TYPE):"
    printf '%s' "$all" | jq -r --arg loc "$location" --arg arch "$arch" --argjson mem "$mem" '
      [.server_types[]? | select(.architecture == $arch and .memory >= $mem and .deprecation == null)
        | select(any(.locations[]?; .name == $loc and .available == true))
        | {name, cores, memory, disk, cpu_type, price: ([.prices[] | select(.location == $loc) | .price_monthly.net | tonumber] | first)}]
      | sort_by(.price)[] | "  \(.name)\t\(.cores) vCPU \(.cpu_type)\t\(.memory) GB\t\(.disk) GB\tEUR \(.price * 100 | round / 100)/month net"' >&2
    if $DRY_RUN; then
      warn "(--dry-run: continuing with ${type} anyway)"
      return 0
    fi
    return 1
  fi
  ok "Server type ${type} is available in ${location}"
}

# Register SSH public key (idempotent)
# Returns key ID
function hcloud::create_ssh_key(){
  local name="$1" pubkey="$2"
  # Check if key already exists by name
  local out existing_id
  out=$(hcloud::api GET "/ssh_keys?name=${name}" 2>/dev/null) || true
  existing_id=$(printf '%s' "$out" | jq -r '.ssh_keys[0].id // empty' 2>/dev/null)
  if [[ -n "$existing_id" && "$existing_id" != "null" ]]; then
    dbg "SSH key '${name}' already exists with ID ${existing_id}"
    echo "$existing_id"
    return 0
  fi
  # Create new key. It is the operator's provisioning key, shared by every node in the ops
  # project, so it carries no node or tenant label.
  local create_out body
  body=$(jq -cn --arg name "$name" --arg key "$pubkey" --argjson labels "$HCLOUD_LABELS_JSON" \
    '{name: $name, public_key: $key, labels: ($labels | {"managed-by"})}')
  create_out=$(hcloud::api POST "/ssh_keys" "$body" 2>/dev/null) || {
    # Key might exist with different name but same fingerprint
    local error_code
    error_code=$(printf '%s' "${HCLOUD_LAST_BODY}" | jq -r '.error.code // empty' 2>/dev/null)
    if [[ "$error_code" == "uniqueness_error" ]]; then
      # Find key by public key
      local all_keys
      all_keys=$(hcloud::api GET "/ssh_keys?per_page=50" 2>/dev/null) || return 1
      existing_id=$(printf '%s' "$all_keys" | jq -r --arg key "$pubkey" '.ssh_keys[] | select(.public_key == $key) | .id' 2>/dev/null | head -1)
      if [[ -n "$existing_id" ]]; then
        dbg "SSH key already exists with different name, ID ${existing_id}"
        echo "$existing_id"
        return 0
      fi
    fi
    err "Failed to create SSH key: $(hcloud::last_error)"
    return 1
  }
  local key_id
  key_id=$(printf '%s' "$create_out" | jq -r '.ssh_key.id' 2>/dev/null)
  ok "Registered SSH key '${name}' (ID: ${key_id})"
  echo "$key_id"
}

# Ensure Cloud Network exists and return its ID
# Creates network + subnet if not existing
function hcloud::ensure_network(){
  local name="$1" network_zone="$2" ip_range="$3"
  # Check if network exists
  local out existing_id
  out=$(hcloud::api GET "/networks?name=${name}" 2>/dev/null) || return 1
  existing_id=$(printf '%s' "$out" | jq -r '.networks[0].id // empty' 2>/dev/null)
  if [[ -n "$existing_id" && "$existing_id" != "null" ]]; then
    dbg "Network '${name}' already exists with ID ${existing_id}"
    echo "$existing_id"
    return 0
  fi
  # Create network
  info "Creating Hetzner Cloud Network '${name}' (${ip_range})..."
  local create_out
  create_out=$(hcloud::api POST "/networks" \
    "$(jq -cn --arg name "$name" --arg range "$ip_range" '{name: $name, ip_range: $range}')" 2>/dev/null) || {
    err "Failed to create network '${name}': $(hcloud::last_error)"
    return 1
  }
  local network_id
  network_id=$(printf '%s' "$create_out" | jq -r '.network.id // "<network-id>"' 2>/dev/null)
  ok "Created network '${name}' (ID: ${network_id})"

  # Create subnet
  info "Creating subnet in network ${network_id}..."
  hcloud::api POST "/networks/${network_id}/actions/add_subnet" \
    "$(jq -cn --arg zone "$network_zone" --arg range "$ip_range" '{type: "cloud", network_zone: $zone, ip_range: $range}')" >/dev/null 2>&1 || {
    err "Failed to create subnet in network '${name}': $(hcloud::last_error)"
    return 1
  }
  ok "Created subnet ${ip_range} in network '${name}'"

  echo "$network_id"
}

# Attach server to network with static IP
function hcloud::attach_to_network(){
  local server_id="$1" network_id="$2" ip="$3"
  info "Attaching server ${server_id} to network ${network_id} with IP ${ip}..."

  # Check if already attached
  local server_out
  server_out=$(hcloud::api GET "/servers/${server_id}" 2>/dev/null) || { $DRY_RUN || return 1; }
  local attached_network
  attached_network=$(printf '%s' "$server_out" | jq -r --arg net "$network_id" '.server.private_net[]? | select((.network | tostring) == $net) | .ip // empty' 2>/dev/null)
  if [[ -n "$attached_network" ]]; then
    ok "Server already attached to network with IP ${attached_network}"
    return 0
  fi

  set +e
  local attach_out
  attach_out=$(hcloud::api POST "/servers/${server_id}/actions/attach_to_network" \
    "$(jq -cn --arg net "$network_id" --arg ip "$ip" '{network: ($net | tonumber? // $net), ip: $ip}')")
  local attach_rc=$?
  set -e
  if [[ $attach_rc -ne 0 ]]; then
    err "Failed to attach server to network"
    err "API response: $(hcloud::last_error)"
    return 1
  fi
  ok "Attached server to network with IP ${ip}"
}

# The firewall rules of a tenant worker. Inbound is default-deny: a Hetzner Cloud firewall drops
# every inbound packet no rule matches. The only rule is Tailscale's direct-connection port
# (WireGuard, udp/41641); without it Tailscale still works through DERP relays, only slower.
# HCLOUD_FIREWALL_SSH_CIDRS (space- or comma-separated) adds public SSH for those sources: a
# break-glass for when Tailscale on the node is down (the Hetzner console is the other one).
# No outbound rule, so outbound stays open (apt, get.k3s.io, registries, Tailscale coordination).
function hcloud::tenant_firewall_rules(){
  jq -cn --arg ssh "${HCLOUD_FIREWALL_SSH_CIDRS:-}" '
    [{direction: "in", protocol: "udp", port: "41641", source_ips: ["0.0.0.0/0", "::/0"],
      description: "tailscale direct connections"}]
    + (($ssh | split(",") | map(split(" ")) | add // [] | map(select(. != ""))) as $cidrs
       | if ($cidrs | length) > 0
         then [{direction: "in", protocol: "tcp", port: "22", source_ips: $cidrs, description: "ssh break-glass"}]
         else [] end)'
}

# Ensure the node's firewall exists with exactly the tenant rules; return its ID.
# HCLOUD_FIREWALL_LABELS_JSON (default HCLOUD_LABELS_JSON): the labels it must carry, and is created
# with (a scope's firewall is shared by its nodes, so it has the scope's labels and no node label).
function hcloud::ensure_firewall(){
  local name="$1" rules out fw_id labels="${HCLOUD_FIREWALL_LABELS_JSON:-$HCLOUD_LABELS_JSON}"
  rules=$(hcloud::tenant_firewall_rules)
  out=$(hcloud::api GET "/firewalls?name=${name}" 2>/dev/null) || { err "Cannot list firewalls: $(hcloud::last_error)"; return 1; }
  fw_id=$(printf '%s' "$out" | jq -r '.firewalls[0].id // empty')
  if [[ -n "$fw_id" ]]; then
    # The ops project holds other resources: never take over a firewall this script did not label.
    if ! printf '%s' "$out" | jq -e --argjson want "$labels" \
         '.firewalls[0].labels as $l | all($want | to_entries[]; $l[.key] == .value)' >/dev/null; then
      err "Firewall '${name}' (ID: ${fw_id}) exists without the labels $(jq -r 'to_entries | map("\(.key)=\(.value)") | join(",")' <<<"$labels"): not this node's; set HCLOUD_FIREWALL_NAME"
      return 1
    fi
    if [[ "$(printf '%s' "$out" | jq -c '.firewalls[0].rules | map({direction, protocol, port, source_ips})')" \
       == "$(printf '%s' "$rules" | jq -c 'map({direction, protocol, port, source_ips})')" ]]; then
      ok "Firewall '${name}' exists with the expected rules (ID: ${fw_id})" >&2
    else
      info "Firewall '${name}' (ID: ${fw_id}) has other rules; setting the tenant rules..."
      hcloud::api POST "/firewalls/${fw_id}/actions/set_rules" "$(jq -cn --argjson rules "$rules" '{rules: $rules}')" >/dev/null \
        || { err "Cannot set firewall rules: $(hcloud::last_error)"; return 1; }
      ok "Firewall rules set"
    fi
    echo "$fw_id"
    return 0
  fi
  info "Creating firewall '${name}' (inbound: udp/41641 only$([[ -n "${HCLOUD_FIREWALL_SSH_CIDRS:-}" ]] && echo ", tcp/22 from ${HCLOUD_FIREWALL_SSH_CIDRS}"))..."
  out=$(hcloud::api POST "/firewalls" "$(jq -cn --arg name "$name" --argjson rules "$rules" --argjson labels "$labels" \
    '{name: $name, labels: $labels, rules: $rules}')") || { err "Cannot create firewall: $(hcloud::last_error)"; return 1; }
  fw_id=$(printf '%s' "$out" | jq -r '.firewall.id')
  ok "Created firewall '${name}' (ID: ${fw_id})"
  echo "$fw_id"
}

# True when the firewall is applied to the server's public interface.
function hcloud::firewall_applied(){
  local server_id="$1" fw_id="$2" out
  out=$(hcloud::api GET "/servers/${server_id}") || return 1
  printf '%s' "$out" | jq -e --arg fw "$fw_id" \
    'any(.server.public_net.firewalls[]?; (.id | tostring) == $fw and .status == "applied")' >/dev/null
}

function hcloud::apply_firewall(){
  local server_id="$1" fw_id="$2"
  hcloud::api POST "/firewalls/${fw_id}/actions/apply_to_resources" \
    "$(jq -cn --arg id "$server_id" '{apply_to: [{type: "server", server: {id: ($id | tonumber? // $id)}}]}')" >/dev/null \
    || { err "Cannot apply firewall ${fw_id} to server ${server_id}: $(hcloud::last_error)"; return 1; }
}

# Create a server via Hetzner Cloud API
# Usage: hcloud::create_server NAME TYPE IMAGE LOCATION SSH_KEY_ID USER_DATA [FIREWALL_ID]
#          [PLACEMENT_GROUP_ID] [START_AFTER_CREATE=true]
# Sets HCLOUD_SERVER_ID, HCLOUD_PUBLIC_IP and HCLOUD_CREATE_ACTION_ID (the create action, to wait on
# when the server is created stopped).
function hcloud::create_server(){
  local name="$1" server_type="$2" image="$3" location="$4" ssh_key_id="$5" user_data="$6" firewall_id="${7:-}"
  local placement_group="${8:-}" start="${9:-true}"

  info "Creating Hetzner Cloud server '${name}' (${server_type} in ${location})..."

  # Build request body. A firewall given here is in force from the first boot. The user data goes to jq on
  # stdin: a tenant or scope worker's holds its Tailscale auth key, and arguments are in the process list.
  local request_body
  request_body=$(printf '%s' "$user_data" | jq -Rs \
    --arg name "$name" \
    --arg server_type "$server_type" \
    --arg image "$image" \
    --arg location "$location" \
    --arg ssh_key "$ssh_key_id" \
    --arg firewall "$firewall_id" \
    --arg pg "$placement_group" \
    --argjson start "$start" \
    --argjson labels "$HCLOUD_LABELS_JSON" \
    '. as $user_data | {
      name: $name,
      server_type: $server_type,
      image: $image,
      location: $location,
      ssh_keys: [($ssh_key | tonumber? // $ssh_key)],
      user_data: $user_data,
      labels: $labels,
      public_net: {enable_ipv4: true, enable_ipv6: true},
      start_after_create: $start
    } + (if $firewall != "" then {firewalls: [{firewall: ($firewall | tonumber? // $firewall)}]} else {} end)
      + (if $pg != "" then {placement_group: ($pg | tonumber? // $pg)} else {} end)') || {
    err "Failed to build server creation request JSON"
    return 1
  }

  local create_out
  set +e
  create_out=$(hcloud::api POST "/servers" "$request_body")
  local create_rc=$?
  set -e
  if [[ $create_rc -ne 0 ]]; then
    err "Failed to create server '${name}'"
    err "API response: $(hcloud::last_error)"
    return 1
  fi

  local server_id public_ip
  server_id=$(printf '%s' "$create_out" | jq -r '.server.id // empty' 2>/dev/null) || server_id=""
  if [[ -z "$server_id" ]]; then
    err "Hetzner accepted the request for server '${name}', but its answer has no server id: ${create_out:-(empty)}"
    err "The server may exist: look for it in the Hetzner console before you create it again"
    return 1
  fi
  public_ip=$(printf '%s' "$create_out" | jq -r '.server.public_net.ipv4.ip' 2>/dev/null)

  ok "Created server '${name}' (ID: ${server_id}, IP: ${public_ip})"
  HCLOUD_SERVER_ID="$server_id"
  HCLOUD_PUBLIC_IP="$public_ip"
  HCLOUD_CREATE_ACTION_ID=$(printf '%s' "$create_out" | jq -r '.action.id // empty' 2>/dev/null)
}

# Wait for server action to complete
function hcloud::wait_for_action(){
  local action_id="$1" timeout="${2:-120}"
  $DRY_RUN && return 0
  local elapsed=0
  while [[ $elapsed -lt $timeout ]]; do
    local out status
    out=$(hcloud::api GET "/actions/${action_id}" 2>/dev/null) || true
    status=$(printf '%s' "$out" | jq -r '.action.status // empty' 2>/dev/null)
    if [[ "$status" == "success" ]]; then
      return 0
    elif [[ "$status" == "error" ]]; then
      err "Action ${action_id} failed"
      return 1
    fi
    sleep 5
    elapsed=$((elapsed + 5))
  done
  err "Action ${action_id} timed out after ${timeout}s"
  return 1
}

# Wait for server to have status "running"
function hcloud::wait_for_running(){
  local server_id="$1" timeout="${2:-120}"
  if $DRY_RUN; then plan "wait until server ${server_id} is running"; return 0; fi
  info "Waiting for server ${server_id} to be running..."
  local elapsed=0
  while [[ $elapsed -lt $timeout ]]; do
    local out status
    out=$(hcloud::api GET "/servers/${server_id}" 2>/dev/null) || true
    status=$(printf '%s' "$out" | jq -r '.server.status // empty' 2>/dev/null)
    if [[ "$status" == "running" ]]; then
      ok "Server is running"
      return 0
    fi
    dbg "Server status: ${status}"
    sleep 5
    elapsed=$((elapsed + 5))
  done
  err "Server did not become running within ${timeout}s"
  return 1
}

# Delete server and wait for the deletion to finish
function hcloud::delete_server(){
  local server_id="$1" out action_id
  info "Deleting server ${server_id}..."
  out=$(hcloud::api DELETE "/servers/${server_id}") || {
    err "Failed to delete server ${server_id}: $(hcloud::last_error)"
    return 1
  }
  action_id=$(printf '%s' "$out" | jq -r '.action.id // empty')
  [[ -n "$action_id" ]] && { hcloud::wait_for_action "$action_id" 180 || return 1; }
  ok "Server ${server_id} deleted"
}

# Set reverse DNS on server's primary IPv4
function hcloud::set_rdns(){
  local server_id="$1" ip="$2" hostname="$3"
  info "Setting reverse DNS for ${ip} -> ${hostname}..."
  hcloud::api POST "/servers/${server_id}/actions/change_dns_ptr" \
    "$(jq -cn --arg ip "$ip" --arg ptr "$hostname" '{ip: $ip, dns_ptr: $ptr}')" >/dev/null 2>&1 || {
    warn "Failed to set reverse DNS (non-fatal)"
    return 0
  }
  ok "Reverse DNS set: ${ip} -> ${hostname}"
}

# ============================================================================
# Tailscale API functions (same pattern as baremetal script)
# ============================================================================

TS_API_TOKEN=""

function tailscale::read_api_token__impl(){
  local ts_file="${ENV_ROOT}/shared/secrets.plain/tailscale-api-key.txt"
  if [[ ! -f "$ts_file" ]]; then
    return 1
  fi
  dbg "Reading Tailscale API token from: $ts_file"
  TS_API_TOKEN=$(tr -d '\n\r' < "$ts_file" | provision::trim)
  [[ -n "${TS_API_TOKEN:-}" ]]
}
# Holds the Tailscale API key or an auth key: runs with xtrace off, so `bash -x` cannot print them.
function tailscale::read_api_token(){ provision::without_xtrace tailscale::read_api_token__impl; }

# Usage: tailscale::api METHOD PATH [JSON_BODY]  (dry-run: as hcloud::api)
function tailscale::api__impl(){
  local method="$1" path="$2" data="${3:-}"
  local url="https://api.tailscale.com/api/v2${path}"
  dbg "TAILSCALE ${method} ${url}"

  # POST .../acl/validate only evaluates tests against the live policy and changes nothing: it runs
  # in a dry-run like a GET.
  local read_only=false
  [[ "$method" == GET || ( "$method" == POST && "$path" == */acl/validate ) ]] && read_only=true
  if $DRY_RUN && { ! $read_only || [[ -z "$TS_API_TOKEN" ]] || [[ "$path" == *"<"* ]]; }; then
    plan "TAILSCALE ${method} ${url}${data:+ ${data}}"
    TS_LAST_HTTP="000"; TS_LAST_BODY=""
    if [[ "$method" == POST && "$path" == */keys ]]; then
      printf '%s' '{"key":"<tailscale-auth-key>"}'
    else
      printf '%s' '{}'
    fi
    return 0
  fi

  $DRY_RUN && plan "TAILSCALE ${method} ${url}  (read-only, run)"
  local response http body curl_rc
  local -a data_args=()
  [[ -n "$data" ]] && data_args=(--data-binary "$data")
  set +e
  response=$(curl -sS -X "$method" \
    -K <(printf 'user = "%s:"\n' "$TS_API_TOKEN") \
    -H 'Content-Type: application/json' -H 'Accept: application/json' \
    "$url" ${data_args[@]+"${data_args[@]}"} -w "\n%{http_code}")
  curl_rc=$?
  set -e

  if [[ $curl_rc -ne 0 ]]; then
    # curl has printed its own message. What it had received by then can hold a key: not shown.
    err "TAILSCALE curl failed with exit code $curl_rc"
    TS_LAST_HTTP="000"
    TS_LAST_BODY="(curl failed with exit code $curl_rc)"
    return 22
  fi

  http=$(printf "%s" "$response" | tail -n1)
  body=$(printf "%s\n" "$response" | sed '$d')
  TS_LAST_HTTP="$http"
  TS_LAST_BODY=$(printf '%s' "$body" | provision::redacted_answer)
  dbg "TAILSCALE status=${http}"

  if [[ "$http" =~ ^2[0-9][0-9]$ ]]; then
    printf "%s" "$body"
    return 0
  else
    dbg "TAILSCALE API error: HTTP ${http}, body: ${TS_LAST_BODY}"
    return 22
  fi
}
# Holds the Tailscale API key or an auth key: runs with xtrace off, so `bash -x` cannot print them.
function tailscale::api(){ provision::without_xtrace tailscale::api__impl "$@"; }

# "-" is the API's alias for the tailnet of the key.
function tailscale::get_tailnet(){
  echo "-"
}

# Create a one-off auth key: single use, valid one hour, preauthorized.
# Usage: tailscale::create_authkey HOSTNAME [EPHEMERAL] [PREAUTHORIZED] [TAG]
# With TAG the device joins as that tag (tagged devices have key expiry off by default). Minting a
# tagged key needs the API key's owner to be an admin or an owner of the tag in the tailnet policy
# file (tagOwners).
function tailscale::create_authkey__impl(){
  local hostname="$1"
  local ephemeral="${2:-false}"
  local preauthorized="${3:-true}"
  local tag="${4:-}"

  info "Creating Tailscale auth key for ${hostname}${tag:+ (${tag})}..."

  local json_data out key
  json_data=$(provision::tailscale_authkey_body "$hostname" "$ephemeral" "$preauthorized" "$tag") || return 1

  if out=$(tailscale::api POST "/tailnet/$(tailscale::get_tailnet)/keys" "$json_data"); then
    key=$(printf '%s' "$out" | jq -r '.key // empty' 2>/dev/null)
    if [[ -n "$key" ]]; then
      ok "Created Tailscale auth key"
      echo "$key"
      return 0
    fi
  fi

  warn "Failed to create Tailscale auth key via API (HTTP: ${TS_LAST_HTTP:-unknown}): $(printf '%s' "${TS_LAST_BODY:-}" | jq -r '.message // empty' 2>/dev/null)"
  [[ -n "$tag" ]] && warn "A tagged key needs ${tag} in tagOwners of the tailnet policy, owned by the API key's user (or an admin)"
  return 1
}
# Holds the Tailscale API key or an auth key: runs with xtrace off, so `bash -x` cannot print them.
function tailscale::create_authkey(){ provision::without_xtrace tailscale::create_authkey__impl "$@"; }

# The server's (or private worker's) auth key for postinstall, printed on stdout. With TAILSCALE_TAG
# set, a refused or failed tagged mint returns 1 and the caller stops: there is no untagged
# fallback. Unset: a failure warns and prints nothing (Tailscale is then set up by hand).
# Call it with xtrace off (provision::xtrace_off): its output is the key.
function tailscale::server_authkey(){
  local hostname="$1" key
  if key=$(tailscale::create_authkey "$hostname" "false" "true" "${TAILSCALE_TAG:-}") && [[ -n "$key" ]]; then
    printf '%s\n' "$key"
    return 0
  fi
  if [[ -n "${TAILSCALE_TAG:-}" ]]; then
    err "Could not mint a Tailscale auth key tagged ${TAILSCALE_TAG} for ${hostname}: stopping, no untagged fallback."
    err "Put ${TAILSCALE_TAG} in tagOwners of the tailnet policy, owned by the API key's user (or an admin), then re-run."
    return 1
  fi
  warn "Failed to create a Tailscale auth key: postinstall goes on without one; run 'tailscale up' on the host by hand"
  return 0
}

# The devices of one node: same hostname, and in tenant mode also carrying the tenant tag, so that
# a same-named device of someone else on a shared tailnet is never matched (or deleted).
function tailscale::devices(){
  local hostname="$1" out
  out=$(tailscale::api GET "/tailnet/$(tailscale::get_tailnet)/devices" 2>/dev/null) || return 0
  printf '%s' "$out" | jq -c --arg h "$hostname" --arg tag "${TS_DEVICE_TAG:-}" \
    '.devices[]? | select(.hostname == $h) | select($tag == "" or ((.tags // []) | index($tag)))' 2>/dev/null || true
}

function tailscale::get_device_id(){
  tailscale::devices "$1" | jq -r '.id' | head -1
}

function tailscale::get_device_ip(){
  tailscale::devices "$1" | jq -r '.addresses[]? | select(test("^100\\."))' | head -1
}

# Prints the Tailscale address on which admin can log in to this server, the one with HCLOUD_SERVER_ID. The name alone
# does not tell: a device of an earlier server with the same name can still be listed, and can even answer. On Hetzner
# Cloud the instance id that cloud-init keeps on the host is the id of the server.
function tailscale::this_server(){
  local ip id
  for ip in $(tailscale::devices "${HOSTNAME}" | jq -r '.addresses[]? | select(test("^100\\."))'); do
    id=$(ssh -p ${SSH_PORT} "${SSH_OPTS[@]}" admin@"${ip}" 'sudo cat /var/lib/cloud/data/instance-id' 2>/dev/null </dev/null) || continue
    [[ -n "$id" && "$id" == "${HCLOUD_SERVER_ID:-}" ]] || continue
    echo "$ip"
    return 0
  done
  return 1
}

function tailscale::delete_device(){
  local device_id="$1"
  info "Deleting Tailscale device ${device_id}..."
  tailscale::api DELETE "/device/${device_id}" >/dev/null 2>&1 || {
    warn "Failed to delete Tailscale device ${device_id}"
    return 1
  }
  ok "Deleted Tailscale device ${device_id}"
}

# A tagged tenant node is only as isolated as the tailnet policy makes it. The tailnet is segmented
# by tags (INFRA-219): operators (autogroup:member) reach everything, each env's servers carry an
# env tag, and a tenant tag reaches only its cluster server's tcp:6443 (k3s supervisor and API) and
# udp:8472 (flannel VXLAN). Read-only check of the policy and the device list:
#   REFUSE  the tag is not in tagOwners (Tailscale refuses the tagged auth key);
#   REFUSE  a rule whose source can be the node ("*", the tag, autogroup:tagged, a 100.x range
#           wider than /32, 0.0.0.0/0) reaches anything but the cluster server on tcp:6443 or
#           udp:8472 (the tag's other nodes on udp:8472 are allowed too). The server is SERVER_IP,
#           a hosts alias of it, or a tag that only the device with SERVER_IP carries;
#   REFUSE  nothing grants the tag the server's tcp:6443 or udp:8472 (the node could not join);
#   REFUSE  an ssh rule's source can be the node (Tailscale SSH from the tenant node);
#   REFUSE  Tailscale's own evaluator (POST /acl/validate, tests only) fails tailscale::policy_tests;
#   WARN    the evaluator says the server (its first tag, else its address) does not reach the
#           tag on udp:8472, tcp:10250 and tcp:9100; the policy has no tests entry for the tag.
# Usage: tailscale::policy_problems TAG SERVER_IP. Prints "REFUSE ..." and "WARN ..." lines; returns
# 1 when there is a REFUSE line. TAILSCALE_POLICY_CHECK=warn downgrades the refusal in
# tenant::preflight (a throwaway test tailnet only). docs/HETZNER-CLOUD-TENANT.md has a policy.
function tailscale::policy_problems(){
  local tag="$1" server_ip="${2%%/*}" policy devices out
  policy=$(tailscale::api GET "/tailnet/$(tailscale::get_tailnet)/acl") || {
    echo "REFUSE cannot read the tailnet policy (HTTP ${TS_LAST_HTTP:-?}): check it by hand"; return 1; }
  devices=$(tailscale::api GET "/tailnet/$(tailscale::get_tailnet)/devices") || {
    echo "REFUSE cannot list the tailnet devices (HTTP ${TS_LAST_HTTP:-?})"; return 1; }
  out=$(jq -rn --slurpfile p <(printf '%s' "$policy") --slurpfile d <(printf '%s' "$devices") \
    --arg tag "$tag" --arg ip "$server_ip" '
    $p[0] as $pol | ($d[0].devices // []) as $devs | ($pol.hosts // {}) as $hosts
    | def ip_of($sel): ($hosts[$sel] // $sel) | tostring | sub("/32$"; "");
      def tag_devices($t): [$devs[] | select((.tags // []) | index($t))];
      def is_server($sel):
        if ($sel | startswith("tag:")) then
          tag_devices($sel) as $td | ($td | length) > 0 and all($td[]; (.addresses // []) | index($ip))
        else ip_of($sel) == $ip end;
      def can_be_node:
        . == "*" or . == $tag or . == "autogroup:tagged" or . == "0.0.0.0/0" or . == "::/0"
        or (test("^100\\.[0-9.]+/[0-9]+$") and ((split("/")[1] | tonumber) < 32));
      def proto: if . == "tcp" or . == "6" then "tcp" elif . == "udp" or . == "17" then "udp" else "" end;
      # Every accept rule as {kind, src, targets: [{sel, ports: ["tcp:6443", "*", ...]}]}.
      def rules:
        ( ($pol.grants // [])[] | . as $g
          | {kind: "grants", src: (.src // []),
             targets: [(.dst // [])[] | {sel: ., ports: ($g.ip // ["<app capabilities>"])}]} ),
        ( ($pol.acls // [])[] | select((.action // "accept") == "accept") | ((.proto // "") | proto) as $pr
          | {kind: "acls", src: (.src // []),
             targets: [(.dst // [])[] | capture("^(?<sel>.*):(?<ports>[^:]*)$")
                       | {sel, ports: (.ports | split(",") | map(if $pr == "" then . else "\($pr):\(.)" end))}]} );
      def allowed($t): ($t.ports - ["tcp:6443", "udp:8472"] | length) == 0 and is_server($t.sel)
                       or ($t.sel == $tag and ($t.ports - ["udp:8472"] | length) == 0);
      def desc: "\(.kind) rule src=\(.src | join(","))";
      ([$devs[] | select((.addresses // []) | index($ip))] | first) as $srv
    | (if (($pol.tagOwners // {}) | has($tag)) then empty
       else "REFUSE \($tag) is not in tagOwners: Tailscale refuses an auth key with it" end),
      (rules | select(any(.src[]; can_be_node)) as $r | $r.targets[] | select(allowed(.) | not)
       | "REFUSE \($r | desc) lets \($tag) reach \(.sel) on \(.ports | join(","))"
         + (if (.sel | startswith("tag:")) and .sel != $tag
            then " (\(.sel) is on: \([tag_devices(.sel)[] | .hostname // "?"] | join(", ") | if . == "" then "no device" else . end))"
            else "" end)),
      ([rules | select(any(.src[]; can_be_node)) | .targets[] | select(is_server(.sel)) | .ports[]] as $granted
       | ("tcp:6443", "udp:8472") | select(. as $want | $granted | index($want) | not)
       | "REFUSE nothing grants \($tag) the cluster server \($ip) on \(.): the node cannot join"),
      (if $srv == null then "WARN no tailnet device has the cluster server address \($ip)" else empty end),
      (($pol.ssh // [])[] | select(any((.src // [])[]; can_be_node))
       | "REFUSE ssh rule src=\(.src | join(",")) lets \($tag) open Tailscale SSH sessions to \((.dst // []) | join(","))"),
      (if any(($pol.tests // [])[]; .src == $tag) then empty
       else "WARN the policy has no tests entry with src \($tag)" end)
  ') || { echo "REFUSE cannot evaluate the tailnet policy (jq)"; return 1; }

  # The same questions put to Tailscale's own evaluator: POST /acl/validate with tests only runs
  # them against the live policy and changes nothing. It answers 200 either way; a "message" in
  # the body means a test failed.
  local tests verdict msg
  tests=$(tailscale::policy_tests "$tag" "$server_ip" "$devices")
  if verdict=$(tailscale::api POST "/tailnet/$(tailscale::get_tailnet)/acl/validate" "$tests"); then
    msg=$(printf '%s' "$verdict" | jq -r '(.message // empty) as $m | if $m == "" then empty
            else ([$m] + ([.data[]? | (.errors // [])[]] | unique) | join("; ")) end' 2>/dev/null)
    [[ -n "$msg" ]] && out+=$'\n'"REFUSE Tailscale's test run ($(jq 'length' <<<"$tests") tests): ${msg}"
  else
    out+=$'\n'"REFUSE cannot run the policy tests (HTTP ${TS_LAST_HTTP:-?})"
  fi

  # The way back, a warning only: the server reaches the node's flannel (udp:8472) and kubelet
  # (tcp:10250, metrics-server and Prometheus) and node-exporter (tcp:9100, Prometheus).
  # Source: the server's first tag, else its address.
  local server_src
  server_src=$(printf '%s' "$devices" | jq -r --arg ip "$server_ip" \
    '[.devices[]? | select((.addresses // []) | index($ip))] | first | if . == null then empty else ((.tags // [])[0] // $ip) end')
  if [[ -n "$server_src" ]]; then
    tests=$(jq -cn --arg s "$server_src" --arg tag "$tag" \
      '[{src: $s, proto: "udp", accept: ["\($tag):8472"]}, {src: $s, proto: "tcp", accept: ["\($tag):10250", "\($tag):9100"]}]')
    if verdict=$(tailscale::api POST "/tailnet/$(tailscale::get_tailnet)/acl/validate" "$tests"); then
      msg=$(printf '%s' "$verdict" | jq -r '(.message // empty) as $m | if $m == "" then empty
              else ([$m] + ([.data[]? | (.errors // [])[]] | unique) | join("; ")) end' 2>/dev/null)
      [[ -n "$msg" ]] && out+=$'\n'"WARN the cluster server (${server_src}) does not reach ${tag} on udp:8472, tcp:10250 and tcp:9100 (pod traffic, kubelet metrics and node-exporter scrapes from the server would be dropped): ${msg}"
    fi
  fi

  out=$(sed '/^$/d' <<<"$out")
  [[ -n "$out" ]] && printf '%s\n' "$out"
  ! grep -q '^REFUSE' <<<"$out"
}

# Tests for /acl/validate: the tag reaches the cluster server on tcp:6443 and udp:8472 and nothing
# else there (22, 443, 10250, 5432), and no other tailnet device (its own tenant's nodes aside) on
# 22, 443, 6443 or udp:8472. TAILSCALE_DENY_TESTS adds "host:port" destinations it must not reach
# either (subnet routes such as a home LAN, which the device list does not show).
# Usage: tailscale::policy_tests TAG SERVER_IP DEVICES_JSON
function tailscale::policy_tests(){
  jq -cn --slurpfile d <(printf '%s' "$3") --arg tag "$1" --arg ip "$2" --arg extra "${TAILSCALE_DENY_TESTS:-}" '
    [($d[0].devices // [])[] | select((.addresses // []) | index($ip) | not)
     | select((.tags // []) | index($tag) | not) | (.addresses // [])[] | select(test("^100\\."))] as $others
    | ($extra | split(",") | map(split(" ")) | add // [] | map(select(. != ""))) as $x
    | [{src: $tag, proto: "tcp", accept: ["\($ip):6443"],
        deny: ["\($ip):22", "\($ip):443", "\($ip):10250", "\($ip):5432"]},
       {src: $tag, proto: "udp", accept: ["\($ip):8472"]}]
      + (if ($others | length) > 0 then
           [{src: $tag, proto: "tcp", deny: [$others[] | "\(.):22", "\(.):443", "\(.):6443"]},
            {src: $tag, proto: "udp", deny: [$others[] | "\(.):8472"]}]
         else [] end)
      + (if ($x | length) > 0 then [{src: $tag, deny: $x}] else [] end)'
}

function tailscale::cleanup_stale_devices__impl(){
  local hostname="$1"
  if ! provision::is_set TS_API_TOKEN && ! tailscale::read_api_token 2>/dev/null; then
    return 0
  fi
  local device_ids
  device_ids=$(tailscale::devices "$hostname" | jq -r '.id')
  [[ -z "$device_ids" ]] && return 0
  info "Cleaning up stale Tailscale devices for ${hostname}${TS_DEVICE_TAG:+ (${TS_DEVICE_TAG})}..."
  while IFS= read -r did; do
    [[ -n "$did" ]] && tailscale::delete_device "$did" || true
  done <<< "$device_ids"
}
# Holds the Tailscale API key or an auth key: runs with xtrace off, so `bash -x` cannot print them.
function tailscale::cleanup_stale_devices(){ provision::without_xtrace tailscale::cleanup_stale_devices__impl "$@"; }

# ============================================================================
# Cloudflare DNS functions (reuse from baremetal pattern)
# ============================================================================

function cloudflare::read_token(){ provision::without_xtrace cloudflare::read_token__impl; }
function cloudflare::read_token__impl(){
  local cf_file="${ENV_ROOT}/shared/secrets.plain/cloudflare.yaml"
  if [[ ! -f "$cf_file" ]]; then
    return 1
  fi
  CF_API_TOKEN=$(grep -iE '^[[:space:]]*(cloudflare[-_]?api[-_]?token|api[-_]?token|token|api[-_]?key)[[:space:]]*:[[:space:]]*' "$cf_file" | head -1 | sed -E 's/^[^:]*:[[:space:]]*//' | provision::trim)
  if [[ -z "${CF_API_TOKEN:-}" || "${CF_API_TOKEN}" == "cloudflare-api-token" ]]; then
    CF_API_TOKEN=$(grep -oE '[A-Za-z0-9_-]{32,}' "$cf_file" | head -1)
  fi
  [[ -n "${CF_API_TOKEN:-}" && "${CF_API_TOKEN}" != "cloudflare-api-token" ]]
}

function cloudflare::api(){ provision::without_xtrace cloudflare::api__impl "$@"; }
function cloudflare::api__impl(){
  local method="$1" path="$2"; shift 2
  local url="https://api.cloudflare.com/client/v4${path}"
  dbg "CLOUDFLARE ${method} ${url}"
  if $DRY_RUN && [[ "$method" != GET ]]; then plan "CLOUDFLARE ${method} ${url} $*"; printf "%s" '{"success":true,"result":[]}'; return 0; fi
  curl -sS -X "$method" "$url" \
    -K <(provision::curl_auth_cfg Bearer "$CF_API_TOKEN") \
    -H "Content-Type: application/json" \
    "$@"
}

function cloudflare::create_or_update_dns_record(){
  local zone_id="$1" name="$2" ip="$3"

  info "Checking DNS record: ${name} -> ${ip}"
  local existing record_id
  existing=$(cloudflare::api GET "/zones/${zone_id}/dns_records?type=A&name=${name}" 2>/dev/null)
  record_id=$(printf '%s' "$existing" | jq -r '.result[0].id // empty' 2>/dev/null)

  if [[ -n "$record_id" && "$record_id" != "null" ]]; then
    local current_ip
    current_ip=$(printf '%s' "$existing" | jq -r '.result[0].content // empty' 2>/dev/null)
    if [[ "$current_ip" == "$ip" ]]; then
      ok "DNS record already correct: ${name} -> ${ip}"
      return 0
    fi
    info "Updating DNS record: ${name} from ${current_ip} to ${ip}"
    local update_response
    update_response=$(cloudflare::api PUT "/zones/${zone_id}/dns_records/${record_id}" \
      -d "{\"type\":\"A\",\"name\":\"${name}\",\"content\":\"${ip}\",\"ttl\":120,\"proxied\":false}" 2>/dev/null)
    if printf '%s' "$update_response" | jq -e '.success == true' >/dev/null 2>&1; then
      ok "Updated DNS record: ${name} -> ${ip}"
      return 0
    fi
    err "Failed to update DNS record: ${name}"
    return 1
  fi

  info "Creating DNS record: ${name} -> ${ip}"
  local create_response
  create_response=$(cloudflare::api POST "/zones/${zone_id}/dns_records" \
    -d "{\"type\":\"A\",\"name\":\"${name}\",\"content\":\"${ip}\",\"ttl\":120,\"proxied\":false}" 2>/dev/null)
  if printf '%s' "$create_response" | jq -e '.success == true' >/dev/null 2>&1; then
    ok "Created DNS record: ${name} -> ${ip}"
    return 0
  fi
  err "Failed to create DNS record: ${name}"
  return 1
}

function cloudflare::delete_dns_record(){
  local zone_id="$1" name="$2"
  local existing record_id
  existing=$(cloudflare::api GET "/zones/${zone_id}/dns_records?type=A&name=${name}" 2>/dev/null)
  record_id=$(printf '%s' "$existing" | jq -r '.result[0].id // empty' 2>/dev/null)
  if [[ -n "$record_id" && "$record_id" != "null" ]]; then
    cloudflare::api DELETE "/zones/${zone_id}/dns_records/${record_id}" >/dev/null 2>&1 || {
      warn "Failed to delete DNS record: ${name}"
      return 1
    }
    ok "Deleted DNS record: ${name}"
  else
    debug "DNS record not found: ${name} (nothing to delete)"
  fi
}

function dns::cleanup_cloudflare(){
  if ! cloudflare::read_token; then
    warn "Cloudflare API token not found (skipping DNS cleanup)"
    return 0
  fi
  local base_domain
  base_domain=$(printf '%s' "$HOSTNAME" | awk -F. '{if (NF>=2){print $(NF-1)"."$NF}else{print $0}}')
  local zones_response zone_id
  zones_response=$(cloudflare::api GET "/zones?name=${base_domain}" 2>/dev/null)
  zone_id=$(printf '%s' "$zones_response" | jq -r '.result[0].id // empty' 2>/dev/null)
  if [[ -z "$zone_id" || "$zone_id" == "null" ]]; then
    warn "Cloudflare zone not found for domain: $base_domain (skipping DNS cleanup)"
    return 0
  fi
  cloudflare::delete_dns_record "$zone_id" "$HOSTNAME" || true
  cloudflare::delete_dns_record "$zone_id" "*.${HOSTNAME}" || true
  ok "DNS records cleaned up from Cloudflare"
}

function dns::setup_cloudflare(){
  local target_ip="$1"
  if ! cloudflare::read_token; then
    warn "Cloudflare API token not found (skipping DNS setup)"
    return 0
  fi

  local base_domain
  base_domain=$(printf '%s' "$HOSTNAME" | awk -F. '{if (NF>=2){print $(NF-1)"."$NF}else{print $0}}')

  local zones_response zone_id
  zones_response=$(cloudflare::api GET "/zones?name=${base_domain}" 2>/dev/null)
  zone_id=$(printf '%s' "$zones_response" | jq -r '.result[0].id // empty' 2>/dev/null)

  if [[ -z "$zone_id" || "$zone_id" == "null" ]]; then
    err "Cloudflare zone not found for domain: $base_domain"
    return 1
  fi
  ok "Found Cloudflare zone for ${base_domain}"

  # A record for HOSTNAME
  cloudflare::create_or_update_dns_record "$zone_id" "$HOSTNAME" "$target_ip" || return 1
  # Wildcard A record
  cloudflare::create_or_update_dns_record "$zone_id" "*.${HOSTNAME}" "$target_ip" || return 1
  ok "DNS records configured in Cloudflare"
}

# ============================================================================
# SSH helpers
# ============================================================================

function cleanup_known_hosts(){
  if [[ -n "${HCLOUD_PUBLIC_IP:-}" ]]; then
    ssh-keygen -R "${HCLOUD_PUBLIC_IP}" 2>/dev/null || true
  fi
  ssh-keygen -R "${HOSTNAME}" 2>/dev/null || true
}

function wait_for_ssh(){
  local ip=$1 port=$2 tries=${3:-120}
  info "Waiting for SSH on ${ip}:${port} ..."
  for ((i=1; i<=tries; i++)); do
    set +e
    local out
    out=$(ssh -p "$port" "${SSH_OPTS[@]}" -o PreferredAuthentications=publickey -o NumberOfPasswordPrompts=0 root@"$ip" 'true' 2>&1)
    local ec=$?
    set -e
    if [[ $ec -eq 0 ]] || grep -qiE 'permission denied|authentication failed' <<<"$out"; then
      ok "SSH is available on ${ip}:${port}"
      return 0
    fi
    sleep 5
  done
  return 1
}

function wait_for_ssh_user(){
  local host=$1 port=$2 user=$3 tries=${4:-120}
  info "Waiting for SSH on ${user}@${host}:${port} ..."
  for ((i=1; i<=tries; i++)); do
    if ssh -p "$port" "${SSH_OPTS[@]}" "${user}@${host}" 'true' >/dev/null 2>&1; then
      ok "SSH is available on ${user}@${host}:${port}"
      return 0
    fi
    sleep 5
  done
  return 1
}

# ============================================================================
# Cloud-init user-data generation
# ============================================================================

function gen_cloud_init(){
  local ssh_pubkey="$1"
  cat <<CLOUDINIT_EOF
#cloud-config
package_update: true
packages:
  - curl
  - jq
users:
  - name: admin
    sudo: ALL=(ALL) NOPASSWD:ALL
    ssh_authorized_keys:
      - ${ssh_pubkey}
    shell: /bin/bash
  - name: root
    ssh_authorized_keys:
      - ${ssh_pubkey}
CLOUDINIT_EOF
}

# Tenant worker: the public interface admits no SSH (Hetzner firewall), so the node must reach the
# tailnet on its own at first boot. cloud-init installs Tailscale and joins with a one-off, one-hour,
# tagged auth key, then deletes the key file and cloud-init's copy of the user data. The key is
# single-use: once the node has joined, the copy Hetzner's metadata service keeps serving is spent.
# Root logs in with no key; admin (passwordless sudo) carries the operator's key.
function gen_cloud_init_tenant(){
  local ssh_pubkey="$1" ts_authkey="$2" node="$3" tag="$4"
  cat <<CLOUDINIT_EOF
#cloud-config
hostname: ${node}
preserve_hostname: false
disable_root: true
ssh_pwauth: false
users:
  - name: admin
    groups: [sudo]
    sudo: ALL=(ALL) NOPASSWD:ALL
    shell: /bin/bash
    lock_passwd: true
    ssh_authorized_keys:
      - ${ssh_pubkey}
write_files:
  - path: /run/infra-skills/ts-authkey
    permissions: '0600'
    owner: root:root
    content: ${ts_authkey}
  - path: /usr/local/sbin/infra-skills-tailscale-up
    permissions: '0700'
    owner: root:root
    content: |
      #!/bin/bash
      # Managed by infra-skills (provision-hetzner-cloud.sh --worker): first-boot Tailscale join.
      set -euo pipefail
      trap 'rm -f /run/infra-skills/ts-authkey /var/lib/cloud/instance/user-data.txt /var/lib/cloud/instance/user-data.txt.i' EXIT
      . /etc/os-release
      for i in 1 2 3 4 5 6; do
        curl -fsSL "https://pkgs.tailscale.com/stable/ubuntu/\${VERSION_CODENAME}.noarmor.gpg" -o /usr/share/keyrings/tailscale-archive-keyring.gpg \\
          && curl -fsSL "https://pkgs.tailscale.com/stable/ubuntu/\${VERSION_CODENAME}.tailscale-keyring.list" -o /etc/apt/sources.list.d/tailscale.list \\
          && break
        sleep 10
      done
      # First boot: unattended-upgrades may hold the dpkg lock; wait for it instead of failing.
      apt-get -o DPkg::Lock::Timeout=600 update -q
      DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=600 install -y -q tailscale
      systemctl enable --now tailscaled
      tailscale up --auth-key=file:/run/infra-skills/ts-authkey --hostname=${node} --advertise-tags=${tag}
      echo "[infra-skills] tailscale up: \$(tailscale ip -4 | head -1)"
runcmd:
  - [/usr/local/sbin/infra-skills-tailscale-up]
CLOUDINIT_EOF
}

# ============================================================================
# Postinstall script generation (cloud-adapted from baremetal)
# ============================================================================

function gen_postinstall(){
  cat <<'POSTINSTALL_EOF'
set -euo pipefail
export TERM=${TERM:-dumb}
export DEBIAN_FRONTEND=noninteractive
export LANG=${LANG:-en_US.UTF-8}
export LC_ALL=${LC_ALL:-en_US.UTF-8}
export LC_CTYPE=${LC_CTYPE:-en_US.UTF-8}

MARKER_DIR="/etc/infra-postinstall.d"
MARKER_COMPLETE="/etc/infra-postinstall.done"
mkdir -p "$MARKER_DIR"

mark_step() {
  local step_name="$1"
  touch "$MARKER_DIR/$step_name" || true
  echo "[postinstall] ✓ Marked step complete: $step_name"
}

is_step_done() {
  local step_name="$1"
  [[ -f "$MARKER_DIR/$step_name" ]]
}

skip_if_done() {
  local step_name="$1"
  local step_desc="$2"
  if is_step_done "$step_name"; then
    echo "[postinstall] ⊘ Skipping (already done): $step_desc"
    return 0
  fi
  return 1
}

if [[ -f "$MARKER_COMPLETE" ]]; then
  # Finished once is not guarded now: ask again. A server from before the guard (step 2c) stays as it is.
  if ! is_step_done "02c-nodeport-guard" && [[ ! -e /etc/systemd/system/infra-nodeport-guard.service ]]; then
    echo "[postinstall] WARNING: this server is from before the NodePort guard: ports 30000-32767 answer on its public address."
  elif ! /usr/local/sbin/infra-nodeport-guard-check || ! systemctl is-enabled --quiet infra-nodeport-guard.service; then
    echo "[postinstall] ERROR: postinstall already applied, but the NodePort guard does not hold now (see NodePorts in .claude/skills/provision/SKILL.md)."
    exit 1
  fi
  echo "[INFO] Postinstall already applied; exiting."
  exit 0
fi

echo "[postinstall] Starting postinstall provisioning (Hetzner Cloud, @NODE_ROLE@)..."
NODE_ROLE="@NODE_ROLE@"
. /etc/os-release
echo "[postinstall] Step markers stored in: $MARKER_DIR"

# Step 1: Tailscale APT repository
if skip_if_done "01-tailscale-repo" "Tailscale APT repository"; then
  :
else
  echo "[postinstall] Adding Tailscale APT repository ..."
  curl -fsSL "https://pkgs.tailscale.com/stable/ubuntu/${VERSION_CODENAME}.noarmor.gpg" | sudo tee /usr/share/keyrings/tailscale-archive-keyring.gpg >/dev/null
  curl -fsSL "https://pkgs.tailscale.com/stable/ubuntu/${VERSION_CODENAME}.tailscale-keyring.list" | sudo tee /etc/apt/sources.list.d/tailscale.list
  echo "[postinstall] Tailscale APT repository configured"
  mark_step "01-tailscale-repo"
fi

# Step 2: Update apt and install packages (no vlan package needed for cloud)
if skip_if_done "02-apt-update-packages" "APT update and package installation"; then
  :
else
  echo "[postinstall] Updating apt cache ..."
  apt update && apt -y dist-upgrade && apt -y autoremove

  echo "[postinstall] Installing base packages ..."
  if [[ "$NODE_ROLE" == "tenant-worker" || "$NODE_ROLE" == "scope-worker" ]]; then
    # A tenant or scope worker carries only what the k3s agent and the host firewall need.
    apt install -y locales ufw curl iptables apt-transport-https gnupg2 sudo tailscale
  else
    # The HWE kernel metapackage exists per LTS release (linux-generic-hwe-24.04, ...).
    HWE_PKG="linux-generic-hwe-${VERSION_ID}"
    apt-cache show "$HWE_PKG" >/dev/null 2>&1 || HWE_PKG=""
    apt install -y --install-recommends ${HWE_PKG} \
      locales ufw git binutils make \
      libcurl4-openssl-dev libsqlite3-dev curl \
      apt-transport-https gnupg2 sudo kubetail tailscale
  fi
  mark_step "02-apt-update-packages"
fi

# Step 2a: Prevent needrestart from auto-restarting k3s/containerd/cron on package upgrades.
# A k3s restart unmounts /var/lib/rancher/k3s/storage bind mounts and pod
# volume mounts, leaving services (Harbor, Nexus, Loki, Grafana) with stale
# mounts. Restart k3s manually during a maintenance window instead.
# needrestart matches override_rc keys against the full unit name ("k3s.service"),
# so the keys must carry the .service suffix (the earlier ^k3s$ keys never matched).
if skip_if_done "02a-needrestart-override-k3s-v2" "needrestart override for k3s"; then
  :
else
  mkdir -p /etc/needrestart/conf.d
  cat > /etc/needrestart/conf.d/k3s.conf <<'NEEDRESTART_EOF'
# Managed by infra-skills (provision-hetzner-*.sh). Never auto-restart these from needrestart:
# needrestart matches override_rc keys as regexes against the full systemd unit name
# ("k3s.service", not "k3s"), so keys must account for the ".service" suffix.
#  - k3s / k3s-agent: a restart unmounts pod volumes and bind mounts (stale Harbor/Nexus/Loki
#    mounts) and bounces every workload on the node; do it in a maintenance window.
#  - containerd (+ its shims, which live in the k3s unit's cgroup on k3s): same blast radius.
#  - cron: a restart kills in-flight cron jobs (nightly rdiff-backup); it picks up new libs at reboot.
$nrconf{override_rc}{qr(^k3s(-agent)?\.service$)} = 0;
$nrconf{override_rc}{qr(^containerd\.service$)} = 0;
$nrconf{override_rc}{qr(^cron\.service$)} = 0;
NEEDRESTART_EOF
  mark_step "02a-needrestart-override-k3s-v2"
fi

# Step 2b: Bound the apt timers. apt-daily(-upgrade).service default to TimeoutStartSec=infinity,
# so one hung run (a stuck dpkg lock or mirror) keeps the unit "activating" and every later timer
# tick is skipped: hosting got no security updates for six months that way (INFRA-26).
if skip_if_done "02b-apt-daily-timeout" "apt-daily timeout drop-ins"; then
  :
else
  for unit in apt-daily apt-daily-upgrade; do
    mkdir -p "/etc/systemd/system/${unit}.service.d"
    cat > "/etc/systemd/system/${unit}.service.d/timeout.conf" <<'APT_TIMEOUT_EOF'
# Managed by infra-skills (provision-hetzner-*.sh): a hung run must not block every later one.
[Service]
TimeoutStartSec=2h
APT_TIMEOUT_EOF
  done
  systemctl daemon-reload
  mark_step "02b-apt-daily-timeout"
fi

# Step 2c: Close the NodePort range on the public interfaces. UFW cannot: Kubernetes redirects those ports before
# UFW sees them. The text comes from provision::nodeport_guard_script.
# It runs before Tailscale and k3s and stops the postinstall when it fails: until then there are no NodePorts, SSH
# is open as it was, and no completion marker is written, so the next run starts here again. It is not skipped
# when it has run before: it replaces its rules in one step. It also installs nftables when that is missing, which
# is why step 2 does not: an installation that an older version began has step 2 behind it.
echo "[postinstall] Closing the NodePort range on the public interfaces"
if (
@NODEPORT_GUARD@
); then
  mark_step "02c-nodeport-guard"
else
  echo "[postinstall] ERROR: the NodePort range is not closed (see [nodeport-guard] above). Stopped; nothing after this step has run."
  exit 1
fi

# Step 3: Configure locales
if skip_if_done "03-configure-locales" "Locale configuration"; then
  :
else
  echo "[postinstall] Configuring locales ..."
  sed -i 's/^# *en_US.UTF-8/en_US.UTF-8/' /etc/locale.gen || true
  sed -i 's/^# *C.UTF-8/C.UTF-8/' /etc/locale.gen || true
  locale-gen en_US.UTF-8 C.UTF-8
  update-locale LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 LC_CTYPE=en_US.UTF-8
  printf '%s\n' 'LANG="en_US.UTF-8"' 'LC_ALL="en_US.UTF-8"' 'LC_CTYPE="en_US.UTF-8"' > /etc/default/locale
  mark_step "03-configure-locales"
fi

# Step 4: Create admin user with sudo
# A tenant or scope worker's admin comes from cloud-init with its own key. Copying root's
# authorized_keys would replace that key with cloud-init's disable_root stub and lock admin out.
if skip_if_done "04-admin-user" "Admin user creation"; then
  :
elif [[ "$NODE_ROLE" == "tenant-worker" || "$NODE_ROLE" == "scope-worker" ]]; then
  echo "[postinstall] ${NODE_ROLE}: 'admin' comes from cloud-init; nothing to do"
  mark_step "04-admin-user"
else
  echo "[postinstall] Ensuring 'admin' user exists and has passwordless sudo ..."
  if ! id admin >/dev/null 2>&1; then
    useradd admin -g sudo -s /bin/bash || true
    echo "[postinstall] Created user 'admin'"
  else
    echo "[postinstall] User 'admin' already exists"
  fi
  mkdir -p ~admin/.ssh
  if [[ -d ~/.ssh ]]; then cp -r ~/.ssh/authorized_keys ~admin/.ssh/ 2>/dev/null || true; fi
  chown -R admin:"$(id -gn admin 2>/dev/null || echo sudo)" ~admin 2>/dev/null || true
  sed -i 's/) ALL/) NOPASSWD: ALL/' /etc/sudoers
  echo "[postinstall] 'admin' user configured with SSH and sudo"
  mark_step "04-admin-user"
fi

# Step 5: Configure UFW rules (using Cloud Network interface instead of vlan4000)
if skip_if_done "05-ufw-rules" "UFW rules configuration"; then
  :
elif [[ "$NODE_ROLE" == "tenant-worker" || "$NODE_ROLE" == "scope-worker" ]]; then
  # Tenant or scope worker: no ingress. The Hetzner Cloud firewall in front already drops every
  # inbound packet but udp/41641; ufw is the same policy on the host, plus the k3s overlay.
  # Everything from the cluster arrives over tailscale0 (API tunnel, kubelet 10250, node-exporter
  # 9100, flannel VXLAN 8472/udp), and what may arrive there is decided by the tailnet policy.
  # Narrowing the tailscale0 rule to ports must keep 10250, 9100 and 8472/udp.
  # A scope worker also sits on the scope's Hetzner private network (no Hetzner firewall there):
  # the 41641/udp rule is on every interface, so Tailscale's direct path between the scope's
  # nodes runs over that LAN; nothing else is allowed in on it.
  echo "[postinstall] Preparing UFW rules (${NODE_ROLE}) ..."
  ufw --force reset >/dev/null 2>&1 || true
  ufw default deny incoming >/dev/null 2>&1 || true
  ufw default allow outgoing >/dev/null 2>&1 || true
  ufw allow 41641/udp comment 'tailscale direct' >/dev/null 2>&1 || true
  ufw allow in on tailscale0 comment 'allow all via tailscale (tailnet policy decides)' >/dev/null 2>&1 || true
  ufw allow from 10.42.0.0/16 to any comment 'k3s pods' >/dev/null 2>&1 || true
  ufw allow from 10.43.0.0/16 to any comment 'k3s services' >/dev/null 2>&1 || true
  ufw allow in on cni0 comment 'k3s cni0' >/dev/null 2>&1 || true
  ufw allow in on flannel.1 comment 'flannel overlay' >/dev/null 2>&1 || true
  # Scope worker: everything from the scope's own private network. It holds only the scope's nodes
  # (and Hetzner's gateway), and Hetzner Cloud firewalls do not filter private networks, so ufw is
  # the only filter there; scope.sh measure runs iperf3 (tcp/5201) and ping between the nodes over
  # it. Empty for every other role. ufw skips a rule it already has, so a re-run adds nothing.
  SCOPE_UFW_RANGE="@SCOPE_UFW_RANGE@"
  if [[ "$NODE_ROLE" == "scope-worker" && -n "$SCOPE_UFW_RANGE" ]]; then
    ufw allow from "$SCOPE_UFW_RANGE" comment 'scope private network (own nodes only)' >/dev/null 2>&1 || true
  fi
  if grep -q '^DEFAULT_FORWARD_POLICY=' /etc/default/ufw 2>/dev/null; then
    sed -i 's/^DEFAULT_FORWARD_POLICY=.*/DEFAULT_FORWARD_POLICY="ACCEPT"/' /etc/default/ufw || true
  else
    echo 'DEFAULT_FORWARD_POLICY="ACCEPT"' >> /etc/default/ufw
  fi
  echo "[postinstall] UFW rules configured (not enabled yet):"
  ufw show added || true
  mark_step "05-ufw-rules"
else
  echo "[postinstall] Preparing UFW rules ..."

  # Auto-detect the Cloud Network interface by finding which interface has our private IP
  CLOUD_NET_IFACE=""
  CLOUD_NET_IFACE=$(ip -o addr show | grep "@PRIVATE_IP_ADDR@" | awk '{print $2}' | head -1 || true)
  if [[ -z "$CLOUD_NET_IFACE" ]]; then
    # Fallback: find any non-lo, non-tailscale, non-eth0 interface in 10.x range
    CLOUD_NET_IFACE=$(ip -o addr show | grep 'inet 10\.' | grep -v ' lo ' | awk '{print $2}' | head -1 || true)
  fi
  if [[ -z "$CLOUD_NET_IFACE" ]]; then
    echo "[postinstall] WARNING: Could not detect Cloud Network interface, defaulting to enp7s0"
    CLOUD_NET_IFACE="enp7s0"
  fi
  echo "[postinstall] Detected Cloud Network interface: $CLOUD_NET_IFACE"
  # Persist for later steps
  echo "$CLOUD_NET_IFACE" > /etc/infra-postinstall.d/cloud-net-iface

  ufw --force reset >/dev/null 2>&1 || true
  ufw default deny incoming >/dev/null 2>&1 || true
  ufw default allow outgoing >/dev/null 2>&1 || true

  # HTTPS from Internet
  ufw allow 443/tcp comment 'https' >/dev/null 2>&1 || true
  ufw deny 80/tcp comment 'deny http' >/dev/null 2>&1 || true

  # SSH via Tailscale and Cloud Network
  ufw allow in on tailscale0 to any port 22 proto tcp comment 'ssh via tailscale' >/dev/null 2>&1 || true
  ufw allow in on "$CLOUD_NET_IFACE" to any port 22 proto tcp comment 'ssh via cloud network' >/dev/null 2>&1 || true

  # Allow all traffic on Tailscale interface
  ufw allow in on tailscale0 comment 'allow all via tailscale' >/dev/null 2>&1 || true

  # K3s internal networks
  ufw allow from 10.42.0.0/16 to any comment 'k3s pods' >/dev/null 2>&1 || true
  ufw allow from 10.43.0.0/16 to any comment 'k3s services' >/dev/null 2>&1 || true

  # k3s/Flannel specifics
  ufw allow in on cni0 comment 'k3s cni0' >/dev/null 2>&1 || true
  ufw allow in on flannel.1 comment 'flannel overlay' >/dev/null 2>&1 || true
  ufw allow from 10.42.0.0/16 to any port 10250 proto tcp comment 'kubelet' >/dev/null 2>&1 || true

  # Kubernetes API on Cloud Network only
  ufw allow in on "$CLOUD_NET_IFACE" to any port 6443 proto tcp comment 'k8s api on cloud network' >/dev/null 2>&1 || true

  # Enable forwarding for Kubernetes networking
  if grep -q '^DEFAULT_FORWARD_POLICY=' /etc/default/ufw 2>/dev/null; then
    sed -i 's/^DEFAULT_FORWARD_POLICY=.*/DEFAULT_FORWARD_POLICY="ACCEPT"/' /etc/default/ufw || true
  else
    echo 'DEFAULT_FORWARD_POLICY="ACCEPT"' >> /etc/default/ufw
  fi

  echo "[postinstall] UFW rules configured (not enabled yet):"
  ufw status verbose || true
  mark_step "05-ufw-rules"
fi

# Step 6: Skip VLAN 8021q module (not needed for Hetzner Cloud)
mark_step "06-vlan-8021q"

# Step 7: Validate Cloud Network interface (instead of VLAN 4000 setup)
if skip_if_done "07-cloud-network" "Cloud Network interface validation"; then
  :
elif [[ "$NODE_ROLE" == "tenant-worker" ]]; then
  echo "[postinstall] Tenant worker: no Cloud Network (the cluster is reached over Tailscale)"
  mark_step "07-cloud-network"
elif [[ "$NODE_ROLE" == "scope-worker" ]]; then
  # The scope network carries only Tailscale's direct path between the scope's nodes; the cluster
  # is reached over Tailscale. Its interface is configured by cloud-init (DHCP) at first boot.
  SCOPE_NET_IFACE=""
  for i in {1..30}; do
    SCOPE_NET_IFACE=$(ip -o addr show | grep "inet @PRIVATE_IP_ADDR@/" | awk '{print $2}' | head -1 || true)
    [[ -n "$SCOPE_NET_IFACE" ]] && break
    sleep 1
  done
  if [[ -n "$SCOPE_NET_IFACE" ]]; then
    echo "[postinstall] Scope network interface ${SCOPE_NET_IFACE} has @PRIVATE_IP_ADDR@"
  else
    echo "[postinstall] WARNING: no interface has the scope network address @PRIVATE_IP_ADDR@; Tailscale between scope nodes goes over the public path"
  fi
  mark_step "07-cloud-network"
else
  echo "[postinstall] Validating Cloud Network interface ..."
  # Read the detected interface from step 5, or re-detect
  if [[ -f /etc/infra-postinstall.d/cloud-net-iface ]]; then
    CLOUD_NET_IFACE=$(cat /etc/infra-postinstall.d/cloud-net-iface)
  else
    CLOUD_NET_IFACE=$(ip -o addr show | grep "@PRIVATE_IP_ADDR@" | awk '{print $2}' | head -1 || true)
  fi
  # Wait up to 30 seconds for the interface to appear
  for i in {1..30}; do
    if [[ -n "$CLOUD_NET_IFACE" ]] && ip link show "$CLOUD_NET_IFACE" >/dev/null 2>&1; then
      echo "[postinstall] Cloud Network interface ($CLOUD_NET_IFACE) is present"
      break
    fi
    # Re-detect in case it appeared with a different name
    CLOUD_NET_IFACE=$(ip -o addr show | grep "@PRIVATE_IP_ADDR@" | awk '{print $2}' | head -1 || true)
    sleep 1
  done
  if [[ -z "$CLOUD_NET_IFACE" ]] || ! ip link show "$CLOUD_NET_IFACE" >/dev/null 2>&1; then
    echo "[postinstall] WARNING: Cloud Network interface not found"
    echo "[postinstall] Server may not be attached to a Hetzner Cloud Network yet"
  fi
  (ip -brief addr || ip addr) 2>/dev/null | sed 's/^/[postinstall]   /' || true
  mark_step "07-cloud-network"
fi

# Step 8: Disable swap
if skip_if_done "08-disable-swap" "Disable swap"; then
  :
else
  echo "[postinstall] Disabling swap ..."
  sed -i '/\sswap\s/d' /etc/fstab || true
  swapoff -a 2>/dev/null || true
  mark_step "08-disable-swap"
fi

# Step 9: Network tuning
if skip_if_done "09-network-tuning" "Network tuning (fq qdisc and BBR)"; then
  :
else
  echo "[postinstall] Applying network tuning ..."
  if ! grep -q 'net.core.default_qdisc=fq' /etc/sysctl.conf 2>/dev/null; then echo 'net.core.default_qdisc=fq' >> /etc/sysctl.conf; fi
  if ! grep -q 'net.ipv4.tcp_congestion_control=bbr' /etc/sysctl.conf 2>/dev/null; then echo 'net.ipv4.tcp_congestion_control=bbr' >> /etc/sysctl.conf; fi
  mark_step "09-network-tuning"
fi

# Step 9a: Increase inotify limits
if skip_if_done "09a-inotify-limits" "inotify limits configuration"; then
  :
else
  echo "[postinstall] Increasing inotify limits ..."
  if ! grep -q 'fs.inotify.max_user_instances' /etc/sysctl.conf 2>/dev/null; then
    echo 'fs.inotify.max_user_instances=8192' >> /etc/sysctl.conf
  fi
  if ! grep -q 'fs.inotify.max_user_watches' /etc/sysctl.conf 2>/dev/null; then
    echo 'fs.inotify.max_user_watches=524288' >> /etc/sysctl.conf
  fi
  if ! grep -q 'fs.inotify.max_queued_events' /etc/sysctl.conf 2>/dev/null; then
    echo 'fs.inotify.max_queued_events=32768' >> /etc/sysctl.conf
  fi
  mark_step "09a-inotify-limits"
fi

# Step 10: Enable Tailscale
if skip_if_done "10-tailscale-enable" "Tailscale service enablement"; then
  :
else
  echo "[postinstall] Enabling Tailscale ..."
  if command -v systemctl >/dev/null 2>&1; then
    systemctl enable --now tailscaled 2>/dev/null || systemctl enable tailscaled || true
  fi
  mark_step "10-tailscale-enable"
fi

# Step 11: Bring up Tailscale with auth key
# A server that lost its login since that step (its device was deleted, or the login failed) logs in anew, when there
# is a key for it. Nobody has checked the new login, so step 15 does not switch UFW on; the server remembers that in a
# file (its dot: step 17 lists the finished steps), also for this script run by hand later. The marker stays: a run that
# breaks off before the new login finds the same state.
TS_LOGIN_LOST=false
if is_step_done "11-tailscale-up" && [[ -n "@TAILSCALE_AUTHKEY@" ]] && ! tailscale status --peers=false >/dev/null 2>&1; then
  echo "[postinstall] Tailscale is not logged in, although an earlier run did that step: doing it again."
  TS_LOGIN_LOST=true
  touch "$MARKER_DIR/.tailscale-login-unchecked"
fi
if [[ "$TS_LOGIN_LOST" != true ]] && skip_if_done "11-tailscale-up" "Tailscale authentication"; then
  :
else
  echo "[postinstall] Bringing up Tailscale with provided auth key..."
  TS_CONFIGURED=false
  # TAILSCALE_TAG of env.properties (or the tenant tag): the auth key is minted with it, and
  # --advertise-tags keeps it, so the device stays owned by the tag. Empty: untagged (user-owned).
  TS_TAG="@TAILSCALE_TAG@"
  TS_TAG_ARGS=()
  [[ -n "$TS_TAG" ]] && TS_TAG_ARGS=(--advertise-tags="$TS_TAG")
  if ! tailscale status --peers=false >/dev/null 2>&1; then
    TS_AUTHKEY="@TAILSCALE_AUTHKEY@"
    if [[ -n "$TS_AUTHKEY" ]]; then
      if tailscale up --authkey "$TS_AUTHKEY" --ssh --hostname "@PUBLIC_HOSTNAME@" --accept-routes ${TS_TAG_ARGS[@]+"${TS_TAG_ARGS[@]}"}; then
        echo "[postinstall] Tailscale brought up successfully${TS_TAG:+ as ${TS_TAG}}."
        TS_CONFIGURED=true
      else
        echo "[postinstall] WARNING: Tailscale up command failed${TS_TAG:+ (is the auth key tagged ${TS_TAG}?)}."
      fi
    else
      echo "[postinstall] No Tailscale auth key provided; skipping automatic login."
      echo "[postinstall] Run 'tailscale up --ssh --hostname @PUBLIC_HOSTNAME@ --accept-routes${TS_TAG:+ --advertise-tags=${TS_TAG}}' manually to complete Tailscale setup."
    fi
  else
    echo "[postinstall] Tailscale is already logged in."
    if [[ -n "$TS_TAG" ]] && ! tailscale status --peers=false --json 2>/dev/null | grep -q "\"${TS_TAG}\""; then
      echo "[postinstall] WARNING: this device does not carry ${TS_TAG}; tag it in the admin console (Edit ACL tags), or tools/doctor.sh keeps warning."
    fi
    TS_CONFIGURED=true
  fi
  mark_step "11-tailscale-up"
fi

# Step 12: Validate Tailscale and get IP
# Step 13 writes the server's Tailscale address into the k3s config. When the current address is not a tls-san entry
# there (a login by hand since then, a new device), step 13 runs again. It gets the address from step 12, which so runs
# again whenever step 13 still has to.
if [[ "@WORKER_MODE@" != "true" ]] && is_step_done "13-k3s-config" && tailscale status --peers=false >/dev/null 2>&1; then
  TS_NOW=$(tailscale ip -4 2>/dev/null | head -1 || true)
  if [[ -n "$TS_NOW" ]] && ! awk -v ip="$TS_NOW" '/^[^ #-]/ { on = /^tls-san:/; next }
    on { sub(/^ *- */, ""); gsub(/["\047 ]/, ""); if ($0 == ip) found = 1 } END { exit !found }' /etc/rancher/k3s/config.yaml; then
    echo "[postinstall] The k3s config does not have this server's Tailscale address ${TS_NOW}: writing it again."
    rm -f "$MARKER_DIR/13-k3s-config"
  fi
fi
is_step_done "13-k3s-config" || rm -f "$MARKER_DIR/12-tailscale-validate"
if skip_if_done "12-tailscale-validate" "Tailscale validation and IP detection"; then
  :
else
  echo "[postinstall] Validating Tailscale connectivity..."
  TS_CONFIGURED=false
  TS_IP=""
  if tailscale status --peers=false >/dev/null 2>&1; then
    TS_CONFIGURED=true
  fi
  if [[ "$TS_CONFIGURED" == "true" ]]; then
    TS_INTERFACE_UP=false
    for i in {1..60}; do
      if ip link show tailscale0 >/dev/null 2>&1; then
        echo "[postinstall] Tailscale interface (tailscale0) is up."
        TS_INTERFACE_UP=true
        break
      fi
      sleep 1
    done
    if [[ "$TS_INTERFACE_UP" == "true" ]]; then
      TS_IP=$(tailscale ip -4 2>/dev/null | head -1 || true)
      if [[ -n "$TS_IP" ]]; then
        echo "[postinstall] Tailscale IP: $TS_IP"
      fi
    fi
  fi
  mark_step "12-tailscale-validate"
fi

# Step 12b is merged into step 13 (Tailscale IP now written directly into k3s config)
mark_step "12b-k3s-update-tailscale-ip"

# Step 13: Configure k3s (master nodes only, using Cloud Network IP)
if skip_if_done "13-k3s-config" "k3s configuration"; then
  :
else
  if [[ "@WORKER_MODE@" != "true" ]]; then
    echo "[postinstall] Writing k3s config with TLS SANs..."
    # Read the detected Cloud Network interface
    if [[ -f /etc/infra-postinstall.d/cloud-net-iface ]]; then
      K3S_FLANNEL_IFACE=$(cat /etc/infra-postinstall.d/cloud-net-iface)
    else
      K3S_FLANNEL_IFACE=$(ip -o addr show | grep "@PRIVATE_IP_ADDR@" | awk '{print $2}' | head -1 || true)
      K3S_FLANNEL_IFACE=${K3S_FLANNEL_IFACE:-enp7s0}
    fi
    echo "[postinstall] Using flannel interface: $K3S_FLANNEL_IFACE"
    mkdir -p /etc/rancher/k3s

    # Build tls-san list — include Tailscale IP if available from step 12
    K3S_TLS_SANS="  - @PUBLIC_HOSTNAME@
  - @EXTERNAL_IP@
  - localhost"
    if [[ -n "${TS_IP:-}" ]]; then
      K3S_TLS_SANS="  - @PUBLIC_HOSTNAME@
  - @EXTERNAL_IP@
  - ${TS_IP}
  - localhost"
      echo "[postinstall] Including Tailscale IP ${TS_IP} in k3s TLS SANs"
    else
      echo "[postinstall] WARNING: Tailscale IP not available; k3s TLS SANs will not include it"
    fi

    # secrets-encryption: Secrets are stored AES-CBC encrypted in the datastore. k3s generates
    # the key on first start into /var/lib/rancher/k3s/server/cred/encryption-config.json;
    # without that file a datastore backup's Secrets cannot be read, so tools/backup.sh copies
    # server/cred/ along with the datastore. Check: k3s secrets-encrypt status. Turning it on
    # for a running cluster is a separate procedure (k3s secrets-encrypt enable + reencrypt),
    # not something this file does.
    cat >/etc/rancher/k3s/config.yaml <<K3S_EOF
write-kubeconfig-mode: "0600"
secrets-encryption: true
tls-san:
${K3S_TLS_SANS}
node-ip: @PRIVATE_IP_ADDR@
flannel-iface: ${K3S_FLANNEL_IFACE}
K3S_EOF

    # Kubelet image garbage collection. The defaults (85/80, no max age) let one image
    # tag per CI build pile up until the disk is nearly full -- a node that deploys a
    # few times a day accumulates tens of GiB of tags nothing references any more.
    # imageMaximumGCAge is the real lever: an image no container has used for 48h is
    # evicted regardless of disk pressure, so a node keeps roughly the last two days of
    # builds and everything else is re-pulled from the environment's own registry. It
    # has to go through a config file -- there is no --image-maximum-gc-age kubelet flag.
    # Only safe while no CronJob runs less often than the max age; raise it first if you
    # add a weekly or monthly job.
    #
    # The thresholds are only a backstop, deliberately not tuned tight: they are a
    # percentage of the *imagefs*, and kubelet can only ever delete images. On a node
    # whose non-image data already exceeds the low threshold -- local-path PVCs sharing
    # the root filesystem, say -- kubelet would re-run GC every cycle, evict every image
    # not currently running, and still never reach the target. Keep the low threshold
    # above the node's non-image floor; let imageMaximumGCAge do the actual work.
    cat >/etc/rancher/k3s/kubelet.config <<KUBELET_EOF
apiVersion: kubelet.config.k8s.io/v1beta1
kind: KubeletConfiguration
imageMinimumGCAge: 2m
imageMaximumGCAge: 48h
imageGCHighThresholdPercent: 80
imageGCLowThresholdPercent: 70
KUBELET_EOF
    printf 'kubelet-arg:\n  - "config=/etc/rancher/k3s/kubelet.config"\n' >>/etc/rancher/k3s/config.yaml
    echo "[postinstall] Wrote kubelet image-GC config (max age 48h, thresholds 80/70)"

    # Bundled Traefik: HTTP->HTTPS redirect, HSTS, externalTrafficPolicy=Local. Rendered on the
    # provisioning machine by provision::k3s_traefik_config (tools/provision-common.sh) and in
    # place before k3s first starts, so Traefik's first install already has it.
    mkdir -p /var/lib/rancher/k3s/server/manifests
    ( umask 077; cat >/var/lib/rancher/k3s/server/manifests/traefik-config.yaml <<'TRAEFIK_EOF'
@TRAEFIK_CONFIG_YAML@
TRAEFIK_EOF
    )
    echo "[postinstall] Wrote Traefik HelmChartConfig (server/manifests/traefik-config.yaml)"

    # Kubernetes API audit log, opt-in (env.properties K3S_AUDIT_LOG). The text comes from
    # provision::k3s_audit_files_script; step 14b checks that k3s starts with it.
    # What step 14b took out, because k3s did not start with it, stays out.
    if [[ "@K3S_AUDIT_LOG@" == "true" ]]; then
      if [[ -e /etc/rancher/k3s/20-infra-audit.yaml.failed ]]; then
        echo "[postinstall] The API audit log stays off: k3s did not start with it (/etc/rancher/k3s/20-infra-audit.yaml.failed)"
      else
      (
@K3S_AUDIT_FILES@
      )
      echo "[postinstall] Wrote the API audit policy and its k3s drop-in (config.yaml.d/20-infra-audit.yaml)"
      fi
    fi
  else
    echo "[postinstall] Worker mode detected; skipping k3s server config"
  fi
  mark_step "13-k3s-config"
fi

# Step 14: Install k3s (master nodes only)
if skip_if_done "14-k3s-install" "k3s installation"; then
  :
else
  if [[ "@WORKER_MODE@" != "true" ]]; then
    echo "[postinstall] Installing k3s server @K3S_VERSION@ ..."
    # An empty INSTALL_K3S_VERSION means the stable channel of the day (env.properties K3S_VERSION pins it).
    curl -sfL https://get.k3s.io | INSTALL_K3S_VERSION="@K3S_VERSION@" INSTALL_K3S_SKIP_START=true sh - >/root/k3s-install.log 2>&1 || true
  else
    echo "[postinstall] Worker mode detected; skipping k3s server installation"
  fi
  mark_step "14-k3s-install"
fi

# Step 14b: Configure Traefik (master nodes only)
# The HelmChartConfig from step 13 already declares externalTrafficPolicy: Local, so this patch
# normally changes nothing; it stays as the fallback for a chart that ignores service.spec.
if skip_if_done "14b-traefik-config" "Traefik externalTrafficPolicy configuration"; then
  :
else
  if [[ "@WORKER_MODE@" != "true" ]]; then
    # systemd would hold k3s back too (its drop-in from step 2c), but the wait below would blame the audit log.
    if ! /usr/local/sbin/infra-nodeport-guard-check; then
      echo "[postinstall] ERROR: the NodePort guard does not hold (see [nodeport-guard] above), so k3s is not started. Stopped."
      exit 1
    fi
    echo "[postinstall] Starting k3s temporarily to configure Traefik..."
    systemctl start k3s 2>/dev/null || true

    echo "[postinstall] Waiting for k3s API server..."
    for i in {1..24}; do
      if kubectl get nodes >/dev/null 2>&1; then
        echo "[postinstall] k3s API server is ready"
        break
      fi
      sleep 5
    done

    # kube-apiserver does not start with an audit policy or flag it cannot use, and the wait above
    # ends without a word. An audit log is not worth a cluster that stays down: take it out again,
    # and say so. tools/doctor.sh (k3s-server) keeps warning while K3S_AUDIT_LOG=true has no effect.
    K3S_AUDIT_DROP_IN=/etc/rancher/k3s/config.yaml.d/20-infra-audit.yaml
    if [[ -f "$K3S_AUDIT_DROP_IN" && -d /run/systemd/system ]] && ! kubectl get nodes >/dev/null 2>&1; then
      echo "[postinstall] ERROR: the k3s API did not come up with the API audit log on; turning the audit log off and restarting k3s"
      journalctl -u k3s --no-pager -n 400 2>/dev/null | grep -i audit | tail -5 || true
      mv "$K3S_AUDIT_DROP_IN" /etc/rancher/k3s/20-infra-audit.yaml.failed
      timeout 300 systemctl restart k3s 2>/dev/null || true
      for i in {1..24}; do
        if kubectl get nodes >/dev/null 2>&1; then break; fi
        sleep 5
      done
      if kubectl get nodes >/dev/null 2>&1; then
        echo "[postinstall] ERROR: k3s runs WITHOUT the API audit log; the drop-in is kept as /etc/rancher/k3s/20-infra-audit.yaml.failed"
      else
        echo "[postinstall] ERROR: the k3s API is down without the audit log too, so the cause is something else: journalctl -u k3s"
      fi
    fi

    echo "[postinstall] Waiting for Traefik service..."
    for i in {1..24}; do
      if kubectl -n kube-system get svc traefik >/dev/null 2>&1; then
        echo "[postinstall] Traefik service found"
        break
      fi
      sleep 5
    done

    if kubectl -n kube-system get svc traefik >/dev/null 2>&1; then
      echo "[postinstall] Configuring Traefik externalTrafficPolicy=Local..."
      kubectl -n kube-system patch svc traefik -p '{"spec":{"externalTrafficPolicy":"Local"}}' 2>/dev/null || true
      POLICY=$(kubectl -n kube-system get svc traefik -o jsonpath='{.spec.externalTrafficPolicy}' 2>/dev/null || echo "")
      if [[ "$POLICY" == "Local" ]]; then
        echo "[postinstall] ✓ Traefik configured with externalTrafficPolicy=Local"
      fi
    fi

    echo "[postinstall] Stopping k3s (will auto-start after reboot)..."
    systemctl stop k3s 2>/dev/null || true
  fi
  mark_step "14b-traefik-config"
fi

# Step 15: Enable UFW after Tailscale is confirmed
# An earlier run that left it off, for want of Tailscale, does not count.
if is_step_done "15-ufw-enable" && ! LC_ALL=C ufw status 2>/dev/null | grep "^Status: active" >/dev/null; then
  rm -f "$MARKER_DIR/15-ufw-enable"
fi
if skip_if_done "15-ufw-enable" "UFW enablement after Tailscale"; then
  :
else
  echo "[postinstall] Checking Tailscale before enabling UFW..."
  TS_CONFIGURED=false
  # A server that was in the tailnet before this run (no auth key): UFW closes the public SSH, so it goes on only when
  # the provisioner could log in at this address. The same after a new login of step 11, in this run or an
  # earlier one: UFW stays off until a run of the provisioner that comes here has checked it. None does once this
  # script has completed: then the operator switches UFW on by hand (provision::firewall_notice). UFW that is on
  # already stays on.
  TS_LOGIN=true
  if LC_ALL=C ufw status 2>/dev/null | grep "^Status: active" >/dev/null; then
    :
  elif [[ -e "$MARKER_DIR/.tailscale-login-unchecked" || -z "@TAILSCALE_AUTHKEY@" ]]; then
    [[ -n "@TAILSCALE_LOGIN_IP@" && "@TAILSCALE_LOGIN_IP@" == "$(tailscale ip -4 2>/dev/null | head -1)" ]] || TS_LOGIN=false
  fi
  if tailscale status --peers=false >/dev/null 2>&1; then
    TS_CONFIGURED=true
  fi

  if [[ "$TS_CONFIGURED" == "true" && "$TS_LOGIN" != "true" ]]; then
    if [[ -n "@TAILSCALE_AUTHKEY@" ]]; then
      echo "[postinstall] WARNING: this server had lost its Tailscale login and was logged in anew: nobody has checked yet that you can log in over Tailscale."
    else
      echo "[postinstall] WARNING: the computer that runs the provisioner could not log in to this server over Tailscale."
    fi
    echo "[postinstall] NOT enabling UFW: it closes the public SSH, and that would lock you out."
  elif [[ "$TS_CONFIGURED" == "true" ]]; then
    TS_INTERFACE_UP=false
    for i in {1..60}; do
      if ip link show tailscale0 >/dev/null 2>&1; then
        TS_INTERFACE_UP=true
        break
      fi
      sleep 1
    done

    if [[ "$TS_INTERFACE_UP" != "true" ]]; then
      echo "[postinstall] WARNING: Tailscale interface did not come up. NOT enabling UFW."
    else
      echo "[postinstall] Enabling UFW ..."
      ufw --force enable >/dev/null 2>&1 || true
      if command -v systemctl >/dev/null 2>&1; then
        systemctl enable ufw || true
      fi
      ufw status verbose || true
    fi
  else
    echo "[postinstall] WARNING: Tailscale not configured. NOT enabling UFW to avoid lockout."
  fi
  mark_step "15-ufw-enable"
fi
if LC_ALL=C ufw status 2>/dev/null | grep "^Status: active" >/dev/null; then
  rm -f "$MARKER_DIR/.tailscale-login-unchecked"
fi

# Step 16: SSH hardening - disable root login, password login and X11 forwarding
if skip_if_done "16-ssh-hardening" "SSH hardening (keys only, no root login)"; then
  :
else
  echo "[postinstall] Disabling SSH root login ..."
  mkdir -p /etc/ssh/sshd_config.d
  cat >/etc/ssh/sshd_config.d/99-disable-root.conf <<'SSHD_EOF'
# Managed by infra postinstall
PermitRootLogin no
SSHD_EOF
  if [[ -f /etc/ssh/sshd_config ]]; then
    if grep -q '^[#[:space:]]*PermitRootLogin' /etc/ssh/sshd_config 2>/dev/null; then
      sed -ri 's/^[#[:space:]]*PermitRootLogin.*/PermitRootLogin no/' /etc/ssh/sshd_config || true
    else
      echo 'PermitRootLogin no' >> /etc/ssh/sshd_config || true
    fi
  fi
  # Password login and X11 forwarding off, only once 'admin' has a key sshd accepts. The text comes from
  # provision::sshd_hardening_script; on any doubt it leaves sshd as it was and fails.
  if ! (
@SSHD_HARDENING@
  ); then
    echo "[postinstall] WARNING: sshd still accepts what it accepted before (see [sshd-hardening] above)"
  fi
  # Never reload a configuration sshd rejects.
  mkdir -p -m 0755 /run/sshd
  if command -v sshd >/dev/null 2>&1 && ! sshd -t; then
    echo "[postinstall] ERROR: sshd rejects its configuration (above); NOT reloading it. Fix it before the next reboot."
  elif command -v systemctl >/dev/null 2>&1; then
    systemctl reload sshd 2>/dev/null || systemctl reload ssh 2>/dev/null || true
  fi
  mark_step "16-ssh-hardening"
fi

# Step 17: Mark completion and reboot
# Never complete while NodePorts may be open (step 2c): no marker, no reboot, and the next run repeats step 2c.
if ! is_step_done "02c-nodeport-guard" || ! /usr/local/sbin/infra-nodeport-guard-check \
  || ! systemctl is-enabled --quiet infra-nodeport-guard.service; then
  echo "[postinstall] ERROR: the NodePort guard does not hold (sudo /usr/local/sbin/infra-nodeport-guard-check). Not marked as complete."
  echo "[postinstall] Fix the cause, then run this script again on the host, as root: bash $0"
  exit 1
fi
echo "[postinstall] Postinstall completion summary:"
echo "[postinstall] ============================================"
ls -1 "$MARKER_DIR" | sed 's/^/[postinstall]   ✓ /'
echo "[postinstall] ============================================"

date +"%Y-%m-%dT%H:%M:%S%z" > "$MARKER_COMPLETE" || touch "$MARKER_COMPLETE" || true
echo "[postinstall] Postinstall completed successfully."
echo "[postinstall] Now rebooting to apply all changes..."
sleep 2
reboot
POSTINSTALL_EOF
}

# ============================================================================
# Kubeconfig extraction
# ============================================================================

# Ends the run: without the kubeconfig the environment cannot be used from here.
# Usage: kubeconfig_not_fetched <ssh host> <reason>
function kubeconfig_not_fetched(){
  err "The kubeconfig was NOT fetched: $2. ${ENV_DIR}/kubeconfig.yaml is missing, old or incomplete."
  err "See how k3s is doing: ssh -p ${SSH_PORT} admin@$1 sudo systemctl status k3s"
  err "Then run: tools/provision-hetzner-cloud.sh ${ENV_NAME} --provision-only"
  exit 1
}

function fetch_kubeconfig(){
  local host="${1:-${HOSTNAME}}" tailscale_ip="${2:-}"
  local out_dir="${ENV_DIR}"
  mkdir -p "${out_dir}" 2>/dev/null || true

  # On a first run k3s may still be starting, so ask 24 times, 5 seconds apart.
  # The file holds the cluster-admin key: no trace from here until it is written.
  local tries=0
  provision::xtrace_off
  until KCFG_CONTENT=$(ssh -p ${SSH_PORT} "${SSH_OPTS[@]}" admin@"${host}" 'sudo cat /etc/rancher/k3s/k3s.yaml' 2>/dev/null) \
    && [[ -n "${KCFG_CONTENT}" ]]; do
    tries=$((tries + 1))
    [[ $tries -lt 24 ]] || kubeconfig_not_fetched "${host}" "/etc/rancher/k3s/k3s.yaml on ${host} cannot be read or is empty"
    [[ $tries -gt 1 ]] || info "Waiting for the kubeconfig of k3s on ${host} ..."
    sleep 5
  done

  local api_server_host="${HOSTNAME}"
  if [[ -n "${tailscale_ip}" ]]; then
    api_server_host="${tailscale_ip}"
    info "Using Tailscale IP ${tailscale_ip} for kubeconfig API server"
  fi

  local adjusted
  adjusted=$(printf "%s" "${KCFG_CONTENT}" \
    | awk -v env="${ENV_NAME}" -v host="${api_server_host}" '
      {
        gsub(/server: https:\/\/127\.0\.0\.1:6443/, "server: https://" host ":6443")
      }
      /^[[:space:]]*(-[[:space:]]*)?name:[[:space:]]*default[[:space:]]*$/ { sub(/default[[:space:]]*$/, env) }
      /^[[:space:]]*cluster:[[:space:]]*default[[:space:]]*$/ { sub(/default[[:space:]]*$/, env) }
      /^[[:space:]]*user:[[:space:]]*default[[:space:]]*$/ { sub(/default[[:space:]]*$/, env) }
      /^[[:space:]]*current-context:/ { print "current-context: " env; next }
      { print }
    ')
  ( umask 077; echo "${adjusted}" > "${out_dir}/kubeconfig.yaml" ) && chmod 600 "${out_dir}/kubeconfig.yaml" \
    || kubeconfig_not_fetched "${host}" "${out_dir}/kubeconfig.yaml cannot be written"
  provision::xtrace_restore
  ok "Wrote kubeconfig to ${out_dir}/kubeconfig.yaml (context: ${ENV_NAME}, server: https://${api_server_host}:6443)"
  # The plaintext is git-ignored; commit the encrypted copy so another checkout can restore it.
  "${REPO_ROOT}/tools/sops/kubeconfig.sh" save "${ENV_NAME}" \
    || warn "Could not save an encrypted copy; run: tools/sops/kubeconfig.sh save ${ENV_NAME}"

  local kube_home="${HOME}/.kube" merged=""
  mkdir -p "${kube_home}"
  if command -v kubectl >/dev/null 2>&1; then
    if [[ -f "${kube_home}/config" ]]; then
      # The name is this run's own, and only the operator can read it: it holds the key of every cluster.
      if merged=$(mktemp "${kube_home}/.config.XXXXXX") && provision::_guard_add "$merged" &&
          KUBECONFIG="${out_dir}/kubeconfig.yaml:${kube_home}/config" kubectl config view --flatten >"$merged" 2>/dev/null && mv "$merged" "${kube_home}/config"; then
        ok "Merged ${ENV_NAME} context into ${kube_home}/config"
      else
        warn "Failed to merge kubeconfig"
      fi
      provision::_guard_drop "$merged"
    else
      cp "${out_dir}/kubeconfig.yaml" "${kube_home}/config"
      ok "Created ${kube_home}/config with ${ENV_NAME} context"
    fi
    kubectl --kubeconfig "${kube_home}/config" config use-context "${ENV_NAME}" >/dev/null 2>&1 || true
  fi
}

# ============================================================================
# env.properties writes
# ============================================================================

# Set KEY=VALUE in ENV_FILE (replace or append). --dry-run prints it instead.
function env_set(){
  local key="$1" val="$2"
  if $DRY_RUN; then plan "set ${key}=${val} in ${ENV_FILE}"; return 0; fi
  if grep -q "^${key}=" "${ENV_FILE}"; then
    local current
    current=$(grep "^${key}=" "${ENV_FILE}" | head -1 | cut -d= -f2-)
    [[ "$current" == "$val" ]] && return 0
    info "Updating ${key} in $(basename "$(dirname "${ENV_FILE}")")/env.properties: ${current:-<empty>} -> ${val:-<empty>}"
    sed -i.bak "s|^${key}=.*|${key}=${val}|" "${ENV_FILE}"
    rm -f "${ENV_FILE}.bak"
  else
    printf '%s=%s\n' "$key" "$val" >> "${ENV_FILE}"
  fi
}

# ============================================================================
# Tenant worker (--worker): a node in the ops org's Hetzner project, running one tenant's pods,
# that joins the cluster over Tailscale through tools/k3s/join-worker.sh --tenant.
# docs/HETZNER-CLOUD-TENANT.md.
# ============================================================================

# True when a Hetzner resource (JSON with .labels) carries all of this node's labels: the ops
# project holds other servers and firewalls, and only this node's may be changed or deleted.
function tenant::ours(){
  jq -e --argjson want "$HCLOUD_LABELS_JSON" '.labels as $l | all($want | to_entries[]; $l[.key] == .value)' \
    >/dev/null 2>&1 <<<"$1"
}
HCLOUD_LABELS_TEXT=$(jq -r 'to_entries | map("\(.key)=\(.value)") | join(",")' <<<"$HCLOUD_LABELS_JSON")

JOIN_WORKER="${REPO_ROOT}/tools/k3s/join-worker.sh"
CLUSTER_KUBECONFIG="${CLUSTER_DIR}/kubeconfig.yaml"

# Run a command on the node as admin over Tailscale; --dry-run prints it.
function tenant::ssh(){
  local host="$1"; shift
  if $DRY_RUN; then plan "ssh admin@${host} $*"; return 0; fi
  ssh -p "${SSH_PORT}" "${SSH_OPTS[@]}" "admin@${host}" "$@"
}

function tenant::kubectl(){
  KUBECONFIG="${CLUSTER_KUBECONFIG}" kubectl "$@"
}

# join-worker.sh with this script's SSH key; the kubeconfig is pinned to the cluster's own file so a
# different current context can never receive the node.
function tenant::join_worker(){
  local -a args=("$ENV_NAME" "$WORKER_NAME" --ssh-user admin)
  [[ -n "${SSH_KEY}" ]] && args+=(--ssh-key "${SSH_KEY}")
  args+=("$@")
  if $DRY_RUN; then plan "KUBECONFIG=${CLUSTER_KUBECONFIG} ${JOIN_WORKER} ${args[*]}"; return 0; fi
  KUBECONFIG="${CLUSTER_KUBECONFIG}" "${JOIN_WORKER}" "${args[@]}"
}

function tenant::preflight(){
  info "Tenant worker ${NODE_NAME} of tenant ${TENANT} for cluster ${ENV_NAME}"
  info "  Hetzner: ${HCLOUD_SERVER_TYPE} in ${HCLOUD_LOCATION}, image ${HCLOUD_IMAGE}, firewall '${HCLOUD_FIREWALL_NAME}'"
  info "  Tailscale: hostname ${NODE_NAME}, tag ${TAILSCALE_TAG}; cluster server ${MASTER_HOSTNAME} (${MASTER_VLAN_IP%%/*})"
  info "  Token: $(hcloud::token_file) (the ops project); labels ${HCLOUD_LABELS_TEXT}"

  if ! hcloud::read_token; then
    if $DRY_RUN; then warn "(--dry-run: continuing without a token; GET calls are printed, not run)"; HCLOUD_TOKEN=""; else return 1; fi
  fi
  if ! tailscale::read_api_token; then
    if $DRY_RUN; then
      warn "(--dry-run: no Tailscale API key; Tailscale calls are printed, not run)"
    else
      err "Tailscale API key not found (${ENV_ROOT}/shared/secrets.plain/tailscale-api-key.txt): a tenant worker is reached only over Tailscale"
      return 1
    fi
  fi

  # join-worker.sh pins REGISTRY_HOSTS to the server's Tailscale IP. The tenant tag is granted
  # no 443 there (and 100.64/10 is a trust signal for platform allowlists): pull over public 443.
  if [[ -n "${REGISTRY_HOSTS:-}" ]] && ! $DESTROY; then
    if $DRY_RUN; then warn "(--dry-run) REGISTRY_HOSTS is set in ${ENV_FILE}: remove it"; else
      err "REGISTRY_HOSTS is set in ${ENV_FILE}: a tenant node pulls images over public 443, not through the server's Tailscale IP (the tag is granted no 443). Remove it."
      return 1
    fi
  fi

  # Only for creating a node: destroy and re-provision must work whatever the policy says.
  if $CREATE_SERVER && ! $DESTROY && provision::is_set TS_API_TOKEN; then
    local problems p
    if problems=$(tailscale::policy_problems "$TAILSCALE_TAG" "$MASTER_VLAN_IP"); then
      while IFS= read -r p; do [[ -n "$p" ]] && warn "Tailnet policy: ${p#WARN }"; done <<<"$problems"
      ok "Tailnet policy: ${TAILSCALE_TAG} is owned and confined"
    else
      while IFS= read -r p; do
        case "$p" in
          REFUSE*) err "Tailnet policy: ${p#REFUSE }";;
          WARN*) warn "Tailnet policy: ${p#WARN }";;
        esac
      done <<<"$problems"
      if $DRY_RUN || [[ "${TAILSCALE_POLICY_CHECK:-}" == "warn" ]]; then
        warn "(continuing: $($DRY_RUN && echo --dry-run || echo TAILSCALE_POLICY_CHECK=warn))"
      else
        err "Fix the tailnet policy first (docs/HETZNER-CLOUD-TENANT.md, \"Tailnet policy\"); TAILSCALE_POLICY_CHECK=warn overrides"
        return 1
      fi
    fi
  fi

  if ! $NO_JOIN || $DESTROY; then
    if [[ ! -f "$CLUSTER_KUBECONFIG" ]]; then
      if $DRY_RUN; then warn "(--dry-run) ${CLUSTER_KUBECONFIG} not found"; else
        err "${CLUSTER_KUBECONFIG} not found (restore it: tools/sops/kubeconfig.sh restore ${ENV_NAME}), or use --no-join"; return 1; fi
    fi
    # The tenant join (bootstrap token, tenant registries.yaml, taints) lives in join-worker.sh.
    if ! grep -q -- '--tenant' "$JOIN_WORKER"; then
      if $DRY_RUN; then warn "(--dry-run) ${JOIN_WORKER} has no --tenant yet"; else
        err "${JOIN_WORKER} has no --tenant: it needs the tenant join (infra-skills INFRA-214). Use --no-join until then."; return 1; fi
    fi
  fi
}

function tenant::create(){
  local existing fw_id ssh_key_id fingerprint
  existing=$(hcloud::get_server "${HCLOUD_SERVER_NAME}" 2>/dev/null || true)
  if [[ -n "$existing" ]]; then
    HCLOUD_SERVER_ID=$(printf '%s' "$existing" | jq -r '.id')
    HCLOUD_PUBLIC_IP=$(printf '%s' "$existing" | jq -r '.public_net.ipv4.ip // empty')
    ok "Server '${HCLOUD_SERVER_NAME}' already exists (ID: ${HCLOUD_SERVER_ID}, IP: ${HCLOUD_PUBLIC_IP})"
    if ! tenant::ours "$existing"; then
      err "Server '${HCLOUD_SERVER_NAME}' in the ops project lacks the labels ${HCLOUD_LABELS_TEXT}: not this node; refusing to touch it"
      return 1
    fi
    fw_id=$(hcloud::ensure_firewall "${HCLOUD_FIREWALL_NAME}") || return 1
    if ! hcloud::firewall_applied "$HCLOUD_SERVER_ID" "$fw_id"; then
      info "Applying firewall '${HCLOUD_FIREWALL_NAME}' to the server..."
      hcloud::apply_firewall "$HCLOUD_SERVER_ID" "$fw_id" || return 1
    fi
    # A scope worker: its placement group, location and the scope network (scope::check_existing).
    if [[ "${SCOPE_MODE:-false}" == true ]]; then scope::check_existing "$existing" || return 1; fi
  else
    hcloud::check_server_type "${HCLOUD_SERVER_TYPE}" "${HCLOUD_LOCATION}" || return 1

    fingerprint=$(ssh-keygen -lf "${PROV_SSH_PUB}" 2>/dev/null | awk '{print $2}' | sed 's/^SHA256://' | tr -cd 'A-Za-z0-9' | cut -c1-12)
    ssh_key_id=$(hcloud::create_ssh_key "infra-skills-${fingerprint:-operator}" "${SSH_PUBKEY_CONTENT}") || {
      err "Failed to register SSH key"; return 1; }

    fw_id=$(hcloud::ensure_firewall "${HCLOUD_FIREWALL_NAME}") || return 1
    # A scope worker: the scope's placement group and network (SCOPE_PG_ID, SCOPE_NET_ID); the
    # server is created stopped, attached to the network with its address, then powered on.
    if [[ "${SCOPE_MODE:-false}" == true ]]; then scope::ensure_shared || return 1; fi

    # A device left by an earlier node of the same name and tag would make the new one "<name>-1".
    tailscale::cleanup_stale_devices "${NODE_NAME}"
    # From here until the node has enrolled, an unrevoked auth key sits in the server's user data:
    # any exit revokes it (tenant::revoke_key does nothing once it has run).
    # The trap exits non-zero when the key is still live and the node never enrolled.
    trap 'tenant::revoke_key || exit 1' EXIT
    provision::without_xtrace tenant::create_server_with_key "${ssh_key_id}" "${fw_id}" || return 1
    if [[ "${SCOPE_MODE:-false}" == true ]]; then scope::attach_and_start || return 1; fi
    hcloud::wait_for_running "${HCLOUD_SERVER_ID}" 180 || return 1
    tenant::await_enrollment || return 1
  fi

  # The firewall must be in force before anything listens: refuse to go on without it.
  if ! $DRY_RUN; then
    local i
    for i in $(seq 1 24); do
      hcloud::firewall_applied "$HCLOUD_SERVER_ID" "$fw_id" && break
      sleep 5
    done
    if ! hcloud::firewall_applied "$HCLOUD_SERVER_ID" "$fw_id"; then
      err "Firewall '${HCLOUD_FIREWALL_NAME}' is not applied to server ${HCLOUD_SERVER_ID}; stopping"; return 1
    fi
    ok "Firewall '${HCLOUD_FIREWALL_NAME}' applied (inbound default-deny)"
  else
    plan "check GET /servers/${HCLOUD_SERVER_ID}: public_net.firewalls[] has ${fw_id} with status applied"
  fi

  EXTERNAL_IP="${HCLOUD_PUBLIC_IP}"
  env_set EXTERNAL_IP "${EXTERNAL_IP}"
  # join-worker.sh: SSH straight to VLAN_IP; the public :22 is closed.
  env_set SSH_VIA tailscale
}

# Mints the node's auth key (single use, preauthorized, one hour, tag:tenant-<tenant>, or a scope
# worker's tag:scope-<scope>), puts it in the cloud-init user data and creates the server (a scope
# worker's in its placement group, stopped: SCOPE_PG_ID, SCOPE_START_AFTER_CREATE=false). Run it with xtrace off: it holds the key, and
# the user data is an argument of hcloud::create_server. Sets TENANT_TS_KEY_ID for the revoke.
# Usage: provision::without_xtrace tenant::create_server_with_key SSH_KEY_ID FIREWALL_ID
function tenant::create_server_with_key(){
  local ssh_key_id="$1" fw_id="$2" ts_authkey user_data
  ts_authkey=$(tailscale::create_authkey "${NODE_NAME}" false true "${TAILSCALE_TAG}") || {
    err "No Tailscale auth key: the node would be unreachable (its public interface admits no SSH)"; return 1; }
  TENANT_TS_ENROLLED=false
  if ! TENANT_TS_KEY_ID=$(provision::tailscale_key_id "$ts_authkey"); then
    if $DRY_RUN; then
      TENANT_TS_KEY_ID="<key-id>"
    else
      TENANT_TS_KEY_ID=""
      warn "The new auth key has no id this script can read: it cannot be revoked after enrolment and stays valid for up to an hour"
    fi
  fi
  user_data=$(gen_cloud_init_tenant "${SSH_PUBKEY_CONTENT}" "${ts_authkey}" "${NODE_NAME}" "${TAILSCALE_TAG}")
  unset ts_authkey
  if ! hcloud::create_server "${HCLOUD_SERVER_NAME}" "${HCLOUD_SERVER_TYPE}" "${HCLOUD_IMAGE}" \
      "${HCLOUD_LOCATION}" "${ssh_key_id}" "${user_data}" "${fw_id}" \
      "${SCOPE_PG_ID:-}" "${SCOPE_START_AFTER_CREATE:-true}"; then
    unset user_data
    tenant::revoke_key
    return 1
  fi
  unset user_data
}

# Revokes the auth key minted for this node (DELETE /tailnet/-/keys/<id>). Hetzner's metadata
# service keeps serving the user data, key included, for the server's whole life, to anything on
# the node that asks. A one-off key the node used is spent already (Tailscale revokes it on use);
# the risk is a key nobody consumed, which stays valid until it expires (one hour). Revoking does
# not remove the device that joined with the key.
# Tries up to 3 times (2 s, then 4 s apart). TENANT_TS_KEY_ID is cleared only once the DELETE
# succeeded (2xx, or 404: already gone), so the EXIT trap tries again after a failure.
# When it still fails: the node enrolled (TENANT_TS_ENROLLED=true) -> a warning with the key id,
# returns 0; the node did not enrol -> an error with the key id and the manual revoke, returns 1.
# Never prints the key itself.
function tenant::revoke_key(){
  [[ -n "${TENANT_TS_KEY_ID:-}" ]] || return 0
  local id="$TENANT_TS_KEY_ID" attempt
  for attempt in 1 2 3; do
    if tailscale::api DELETE "/tailnet/$(tailscale::get_tailnet)/keys/${id}" >/dev/null || [[ "${TS_LAST_HTTP:-}" == 404 ]]; then
      TENANT_TS_KEY_ID=""
      ok "Revoked the node's Tailscale auth key ${id}: the copy in the server's user data is dead"
      return 0
    fi
    if (( attempt < 3 )); then sleep $((attempt * 2)); fi
  done
  if [[ "${TENANT_TS_ENROLLED:-false}" == true ]]; then
    warn "Could not revoke Tailscale auth key ${id} (HTTP ${TS_LAST_HTTP:-unknown}, 3 attempts). The node enrolled with it, so the one-off key is spent; revoke it in the Tailscale admin console (Settings, Keys, ${id}) to tidy up"
    return 0
  fi
  err "Could not revoke Tailscale auth key ${id} (HTTP ${TS_LAST_HTTP:-unknown}, 3 attempts), and ${NODE_NAME} did not enrol: the unused key in the server's user data stays valid until it expires, one hour after it was minted."
  err "Revoke it now: Tailscale admin console, Settings, Keys, key ${id}, Revoke (or DELETE https://api.tailscale.com/api/v2/tailnet/-/keys/${id} with your API key). Then --destroy the node."
  return 1
}

# Waits for the new node to enrol on the tailnet (cloud-init installs Tailscale and joins with the
# key), then revokes the key, whether the node enrolled or not. TS_ENROLL_TRIES x 5 s (default 120: 10 min).
function tenant::await_enrollment(){
  local i ip="" tries="${TS_ENROLL_TRIES:-120}"
  if $DRY_RUN; then
    plan "wait for Tailscale device ${NODE_NAME} with ${TAILSCALE_TAG}, then revoke its auth key"
    tenant::revoke_key
    return 0
  fi
  info "Waiting for ${NODE_NAME} to enrol on the tailnet (cloud-init installs Tailscale; up to $((tries * 5 / 60)) min)..."
  for ((i = 1; i <= tries; i++)); do
    ip=$(tailscale::get_device_ip "${NODE_NAME}" 2>/dev/null || true)
    [[ -n "$ip" ]] && break
    sleep 5
  done
  if [[ -n "$ip" ]]; then TENANT_TS_ENROLLED=true; fi
  if ! tenant::revoke_key; then
    err "${NODE_NAME} did not appear on the tailnet with ${TAILSCALE_TAG}, and its auth key could not be revoked (above)."
    return 1
  fi
  if [[ -z "$ip" ]]; then
    err "${NODE_NAME} did not appear on the tailnet with ${TAILSCALE_TAG}; its auth key is revoked, so a retry needs --destroy first."
    err "Look at the Hetzner console of server ${HCLOUD_SERVER_ID}: /var/log/cloud-init-output.log"
    return 1
  fi
  ok "${NODE_NAME} enrolled on the tailnet as ${TAILSCALE_TAG} (${ip})"
}

function tenant::lookup_server(){
  [[ -n "${HCLOUD_SERVER_ID:-}" ]] && return 0
  local existing
  existing=$(hcloud::get_server "${HCLOUD_SERVER_NAME}" 2>/dev/null || true)
  if [[ -z "$existing" ]]; then
    if $DRY_RUN; then HCLOUD_SERVER_ID="<server-id>"; HCLOUD_PUBLIC_IP="<public-ipv4>"; return 0; fi
    err "Server '${HCLOUD_SERVER_NAME}' not found in the ops project. Run without --provision-only first."
    return 1
  fi
  HCLOUD_SERVER_ID=$(printf '%s' "$existing" | jq -r '.id')
  HCLOUD_PUBLIC_IP=$(printf '%s' "$existing" | jq -r '.public_net.ipv4.ip // empty')
  EXTERNAL_IP="${HCLOUD_PUBLIC_IP}"
}

function tenant::provision(){
  tenant::lookup_server || return 1

  # cloud-init installs Tailscale and joins; wait for the tagged device.
  TAILSCALE_IP=""
  if $DRY_RUN; then
    plan "wait for Tailscale device ${NODE_NAME} with ${TAILSCALE_TAG} (GET /tailnet/-/devices)"
    TAILSCALE_IP=$(tailscale::get_device_ip "${NODE_NAME}" 2>/dev/null || true)
    TAILSCALE_IP="${TAILSCALE_IP:-<tailscale-ip>}"
  else
    info "Waiting for ${NODE_NAME} on the tailnet (cloud-init installs Tailscale; up to 10 min)..."
    local i
    for i in $(seq 1 120); do
      TAILSCALE_IP=$(tailscale::get_device_ip "${NODE_NAME}" 2>/dev/null || true)
      [[ -n "$TAILSCALE_IP" ]] && break
      sleep 5
    done
    if [[ -z "$TAILSCALE_IP" ]]; then
      err "${NODE_NAME} did not appear on the tailnet with ${TAILSCALE_TAG}."
      err "Look at the Hetzner console of server ${HCLOUD_SERVER_ID}: /var/log/cloud-init-output.log"
      return 1
    fi
    ok "Tailscale IP of ${NODE_NAME}: ${TAILSCALE_IP}"
  fi
  env_set VLAN_IP "${TAILSCALE_IP}"

  ssh-keygen -R "${TAILSCALE_IP}" >/dev/null 2>&1 || true
  if ! $DRY_RUN; then
    wait_for_ssh_user "${TAILSCALE_IP}" "${SSH_PORT}" admin 60 || {
      err "No SSH to admin@${TAILSCALE_IP}: the tailnet policy must let this machine reach ${TAILSCALE_TAG}:22"; return 1; }
  fi
  tenant::ssh "${TAILSCALE_IP}" 'cloud-init status --wait >/dev/null 2>&1 || true'

  if ! $DRY_RUN && tenant::ssh "${TAILSCALE_IP}" 'sudo test -f /etc/infra-postinstall.done' 2>/dev/null; then
    info "Postinstall already applied; skipping."
  else
    local content
    content=$(gen_postinstall) || return 1
    content=${content//@NODE_ROLE@/${NODE_ROLE}}
    content=${content//@PRIVATE_IP_ADDR@/${SCOPE_PRIVATE_IP:-}}
    content=${content//@SCOPE_UFW_RANGE@/${SCOPE_UFW_RANGE}}
    content=${content//@PUBLIC_HOSTNAME@/${NODE_NAME}}
    content=${content//@EXTERNAL_IP@/${EXTERNAL_IP:-}}
    content=${content//@MASTER_PRIVATE_IP@/}
    content=${content//@WORKER_MODE@/true}
    content=${content//@K3S_VERSION@/}
    content=${content//@TAILSCALE_AUTHKEY@/}
    content=${content//@TAILSCALE_TAG@/${TAILSCALE_TAG}}
    # The postinstall itself is uploaded over this address.
    content=${content//@TAILSCALE_LOGIN_IP@/${TAILSCALE_IP}}
    content=${content//@TRAEFIK_CONFIG_YAML@/}
    # An agent has no API server, so no audit log; `:` keeps the unused branch valid shell.
    content=${content//@K3S_AUDIT_LOG@/false}
    content=${content//@K3S_AUDIT_FILES@/:}
    # Quoted: bash 5.2 turns an unquoted & of the inserted text into the matched placeholder.
    local sshd_hardening nodeport_guard
    sshd_hardening=$(provision::sshd_hardening_script admin) || return 1
    content=${content//@SSHD_HARDENING@/"${sshd_hardening}"}
    nodeport_guard=$(provision::nodeport_guard_script "${PUBLIC_INTERFACES:-}") || return 1
    content=${content//@NODEPORT_GUARD@/"${nodeport_guard}"}
    info "Running postinstall on ${NODE_NAME} (reboots at the end)..."
    if $DRY_RUN; then
      plan "upload postinstall ($(printf '%s\n' "$content" | wc -l | tr -d ' ') lines, role ${NODE_ROLE}) to admin@${TAILSCALE_IP}:/root/postinstall.sh and run it with sudo; it reboots"
    else
      printf '%s\n' "$content" | tenant::ssh "${TAILSCALE_IP}" 'sudo sh -c "umask 077; cat > /root/postinstall.sh"' \
        || { err "The postinstall could not be uploaded to ${NODE_NAME}, so it was not run. Rerun with --provision-only"; return 1; }
      tenant::ssh "${TAILSCALE_IP}" 'sudo env TERM=xterm bash /root/postinstall.sh' || true
      info "Waiting for the reboot..."
      local i
      for i in $(seq 1 30); do
        ssh -p "${SSH_PORT}" "${SSH_OPTS[@]}" -o ConnectTimeout=5 "admin@${TAILSCALE_IP}" true >/dev/null 2>&1 || break
        sleep 2
      done
      wait_for_ssh_user "${TAILSCALE_IP}" "${SSH_PORT}" admin 60 || { err "${NODE_NAME} did not come back after the reboot"; return 1; }
      tenant::ssh "${TAILSCALE_IP}" 'sudo test -f /etc/infra-postinstall.done' \
        || { err "Postinstall did not complete on ${NODE_NAME}: sudo cat /root/postinstall.sh, rerun with --provision-only"; return 1; }
    fi
  fi
  if ! $DRY_RUN; then
    provision::require_postinstall "${TAILSCALE_IP}" ssh -p "${SSH_PORT}" "${SSH_OPTS[@]}" || return 1
    ok "Postinstall complete"
  fi
  tenant::verify "${TAILSCALE_IP}"
}

# What can be checked from here without the cluster: ufw active, Tailscale up with the tag,
# and the public SSH port closed (the Hetzner firewall drops it unless HCLOUD_FIREWALL_SSH_CIDRS).
function tenant::verify(){
  local ts_ip="$1"
  if $DRY_RUN; then
    plan "verify on ${NODE_NAME}: ufw active, tailscale up; from here: ${EXTERNAL_IP:-<public-ipv4>}:22 closed"
    return 0
  fi
  if tenant::ssh "$ts_ip" 'sudo ufw status | head -1' 2>/dev/null | grep -q 'Status: active'; then
    ok "ufw active on ${NODE_NAME}"
  else
    warn "ufw is not active on ${NODE_NAME}"
  fi
  if [[ -z "${HCLOUD_FIREWALL_SSH_CIDRS:-}" && -n "${EXTERNAL_IP:-}" ]]; then
    if nc -z -w 5 "${EXTERNAL_IP}" 22 >/dev/null 2>&1; then
      err "${EXTERNAL_IP}:22 answers from the internet: the Hetzner firewall is not in force"; return 1
    fi
    ok "${EXTERNAL_IP}:22 is closed from the internet"
  fi
}

function tenant::join(){
  info "Joining ${NODE_NAME} to ${ENV_NAME} as a worker of tenant ${TENANT} (join-worker.sh --tenant)..."
  tenant::join_worker --tenant "$TENANT"
}

function tenant::destroy(){
  local existing server_id fw_out fw_id
  echo -e "${RED}WARNING: This will remove node '${NODE_NAME}' from cluster ${ENV_NAME} and permanently delete server '${HCLOUD_SERVER_NAME}' in the ops Hetzner project${NC}" >&2
  if $DRY_RUN; then
    plan "confirm: type the server name ${HCLOUD_SERVER_NAME}"
  else
    local confirm="$DESTROY_CONFIRM"
    [[ -z "$confirm" ]] && read -rp "Type the server name to confirm deletion [${HCLOUD_SERVER_NAME}]: " confirm
    if [[ "$confirm" != "$HCLOUD_SERVER_NAME" ]]; then
      err "Confirmation failed. Aborting."; return 1
    fi
  fi

  existing=$(hcloud::get_server "${HCLOUD_SERVER_NAME}" 2>/dev/null || true)
  if [[ -n "$existing" ]] && ! tenant::ours "$existing"; then
    err "Server '${HCLOUD_SERVER_NAME}' lacks the labels ${HCLOUD_LABELS_TEXT}: refusing to delete what this script did not create"
    return 1
  fi

  # 1. Out of the cluster first: drain and delete the node object, stop the agent.
  if $DRY_RUN || tenant::kubectl get node "${NODE_NAME}" >/dev/null 2>&1; then
    tenant::join_worker --remove || { err "join-worker.sh --remove failed; the server is kept"; return 1; }
  else
    info "Node ${NODE_NAME} is not in cluster ${ENV_NAME}"
  fi

  # 2. The server.
  if [[ -n "$existing" ]]; then
    server_id=$(printf '%s' "$existing" | jq -r '.id')
    hcloud::delete_server "$server_id" || return 1
  elif $DRY_RUN; then
    hcloud::delete_server "<server-id>"
  else
    warn "Server '${HCLOUD_SERVER_NAME}' not found in the ops project"
  fi

  # 3. Its firewall (only one this script labelled for this node and tenant).
  fw_out=$(hcloud::api GET "/firewalls?name=${HCLOUD_FIREWALL_NAME}" 2>/dev/null || echo '{}')
  fw_id=""
  if tenant::ours "$(printf '%s' "$fw_out" | jq -c '.firewalls[0] // {}')"; then
    fw_id=$(printf '%s' "$fw_out" | jq -r '.firewalls[0].id')
  elif [[ "$(printf '%s' "$fw_out" | jq -r '.firewalls | length' 2>/dev/null)" -gt 0 ]]; then
    warn "Firewall '${HCLOUD_FIREWALL_NAME}' lacks the labels ${HCLOUD_LABELS_TEXT}: left in place"
  fi
  $DRY_RUN && [[ -z "$fw_id" ]] && fw_id="<firewall-id>"
  if [[ -n "$fw_id" ]]; then
    local i
    for i in 1 2 3 4 5 6; do
      hcloud::api DELETE "/firewalls/${fw_id}" >/dev/null 2>&1 && { ok "Deleted firewall '${HCLOUD_FIREWALL_NAME}'"; break; }
      # still in use until the server deletion has detached it
      [[ $i -eq 6 ]] && warn "Could not delete firewall ${fw_id}: $(hcloud::last_error)"
      sleep 5
    done
  fi

  # 4. The tailnet device(s) of this node, with the tenant tag only.
  tailscale::cleanup_stale_devices "${NODE_NAME}"

  env_set VLAN_IP ""
  env_set EXTERNAL_IP ""
  info "Left in place: the operator's SSH key 'infra-skills-*' in the ops project (free; shared by every node)"
  ok "Destroy complete"
}

function tenant::main(){
  tenant::preflight || exit 1
  if $DESTROY; then
    tenant::destroy || exit 1
    exit 0
  fi
  if $CREATE_SERVER; then tenant::create || exit 1; fi
  if $PROVISION_SERVER; then
    tenant::provision || exit 1
    if $NO_JOIN; then
      info "--no-join: join later with: KUBECONFIG=${CLUSTER_KUBECONFIG} ${JOIN_WORKER} ${ENV_NAME} ${WORKER_NAME} --tenant ${TENANT} --ssh-user admin"
    else
      tenant::join || exit 1
    fi
  fi
  ok "Tenant worker ${NODE_NAME} done$($DRY_RUN && echo ' (dry-run: nothing was changed)')"
  info "Server: ${HCLOUD_SERVER_NAME} (${HCLOUD_PUBLIC_IP:-unknown}), Tailscale: ${TAILSCALE_IP:-unknown}"
  exit 0
}

# ============================================================================
# Scope worker (--scope-worker <scope>-<n>, --scope-destroy <scope>; INFRA-269): a platform worker of an
# entity scope. The VM is in the ops project like a tenant worker's and is created, enrolled (one-off
# tagged auth key, revoked by id) and provisioned by the same tenant::* steps, but it is no tenant's:
# no TENANT, no tenant tag or admission, and it joins through join-worker.sh as a platform worker
# with the scope's label and NoSchedule taint (NODE_LABELS / NODE_TAINTS of its env.properties) and
# the server's registries.yaml (REGISTRY_HOSTS pins Harbor to the server's Tailscale IP).
# Per scope, shared by its nodes and labelled managed-by=infra-skills, scope=<scope>, env=<env>:
#   placement group <env>-<scope> (spread: no two nodes on one host; at most 10 servers),
#   network <env>-<scope>-net (SCOPE_NETWORK_RANGE; node n at .<n+10>: Tailscale's direct path
#   between the scope's nodes runs over Hetzner's LAN), firewall <env>-<scope> (inbound udp/41641 only).
# The node registration allowlist is not needed: join-worker.sh registers the node with the
# quarantine taint (tenant-admission.sh) and lifts it once its InternalIP checks out.
# ============================================================================

# A scope worker's server is created stopped (attached to the scope network before its first boot);
# every other node starts at once.
SCOPE_START_AFTER_CREATE=true
$SCOPE_MODE && SCOPE_START_AFTER_CREATE=false
SCOPE_PG_ID=""
SCOPE_NET_ID=""
# Servers deleted by this run (their ids): they no longer hold the shared resources, also in a
# dry-run, where nothing is deleted.
SCOPE_GONE_SERVER_IDS=""

# True when a Hetzner resource (JSON with .labels) carries the scope's labels.
function scope::ours(){
  jq -e --argjson want "$SCOPE_LABELS_JSON" '.labels as $l | all($want | to_entries[]; $l[.key] == .value)' \
    >/dev/null 2>&1 <<<"$1"
}

function scope::labels_text(){
  jq -r 'to_entries | map("\(.key)=\(.value)") | join(",")' <<<"$1"
}

# The Hetzner label selector of the scope, URL-encoded.
function scope::selector(){
  jq -rn --arg s "$(scope::labels_text "$SCOPE_LABELS_JSON")" '$s | @uri'
}

# Sets the per-node globals for node NAME (a scope-wide destroy walks several nodes).
function scope::select_node(){
  NODE_NAME="$1"; WORKER_NAME="$1"; HOSTNAME="$1"; HCLOUD_SERVER_NAME="$1"
  ENV_DIR="${CLUSTER_DIR}/$1"; ENV_FILE="${ENV_DIR}/env.properties"
  HCLOUD_LABELS_JSON=$(jq -c --arg node "$1" '. + {node: $node}' <<<"$SCOPE_LABELS_JSON")
  HCLOUD_LABELS_TEXT=$(scope::labels_text "$HCLOUD_LABELS_JSON")
  HCLOUD_SERVER_ID=""; HCLOUD_PUBLIC_IP=""
}

# "placement group", "network", "firewall": the resource kind of an API path, for messages.
function scope::kind_label(){ local k="${1%s}"; echo "${k//_/ }"; }

# A shared resource of the scope by name. KIND: placement_groups | networks | firewalls.
# Prints its JSON, or nothing when there is none; returns 1 on an API error or when a resource of
# that name lacks the scope's labels (someone else's: never changed or deleted).
function scope::find(){
  local kind="$1" name="$2" out item
  out=$(hcloud::api GET "/${kind}?name=${name}") || { err "Cannot list ${kind}: $(hcloud::last_error)"; return 1; }
  item=$(printf '%s' "$out" | jq -c --arg k "$kind" '.[$k][0] // empty' 2>/dev/null)
  [[ -n "$item" ]] || return 0
  if ! scope::ours "$item"; then
    err "$(scope::kind_label "$kind") '${name}' exists without the labels $(scope::labels_text "$SCOPE_LABELS_JSON"): not this scope's; refusing to touch it"
    return 1
  fi
  printf '%s' "$item"
}

# The scope's spread placement group; prints its id.
function scope::ensure_placement_group(){
  local pg id out n
  pg=$(scope::find placement_groups "$SCOPE_PLACEMENT_GROUP_NAME") || return 1
  id=$(printf '%s' "$pg" | jq -r '.id // empty')
  if [[ -n "$id" ]]; then
    if [[ "$(printf '%s' "$pg" | jq -r '.type')" != spread ]]; then
      err "Placement group '${SCOPE_PLACEMENT_GROUP_NAME}' is not of type spread"; return 1
    fi
    n=$(printf '%s' "$pg" | jq '.servers | length')
    if (( n >= 10 )) && ! printf '%s' "$pg" | jq -e --arg id "${HCLOUD_SERVER_ID:-}" '.servers | map(tostring) | index($id)' >/dev/null; then
      err "Placement group '${SCOPE_PLACEMENT_GROUP_NAME}' already holds ${n} servers, Hetzner's limit for a spread group"; return 1
    fi
    ok "Placement group '${SCOPE_PLACEMENT_GROUP_NAME}' exists (ID: ${id}, ${n} servers)"
    echo "$id"; return 0
  fi
  info "Creating placement group '${SCOPE_PLACEMENT_GROUP_NAME}' (spread: each node on another host)..."
  out=$(hcloud::api POST "/placement_groups" "$(jq -cn --arg name "$SCOPE_PLACEMENT_GROUP_NAME" --argjson labels "$SCOPE_LABELS_JSON" \
    '{name: $name, type: "spread", labels: $labels}')") || { err "Cannot create placement group: $(hcloud::last_error)"; return 1; }
  id=$(printf '%s' "$out" | jq -r '.placement_group.id // "<placement-group-id>"')
  ok "Created placement group '${SCOPE_PLACEMENT_GROUP_NAME}' (ID: ${id})"
  echo "$id"
}

# The scope's private network with one subnet in the location's zone; prints its id.
function scope::ensure_network(){
  local net id out range
  net=$(scope::find networks "$SCOPE_NETWORK_NAME") || return 1
  id=$(printf '%s' "$net" | jq -r '.id // empty')
  if [[ -n "$id" ]]; then
    range=$(printf '%s' "$net" | jq -r '.ip_range')
    if [[ "$range" != "$SCOPE_NETWORK_RANGE" ]]; then
      err "Network '${SCOPE_NETWORK_NAME}' has ip_range ${range}, scope.properties says ${SCOPE_NETWORK_RANGE}: set SCOPE_NETWORK_RANGE=${range} (a network's range cannot change under its servers)"
      return 1
    fi
    ok "Network '${SCOPE_NETWORK_NAME}' exists (ID: ${id}, ${range})"
    echo "$id"; return 0
  fi
  info "Creating network '${SCOPE_NETWORK_NAME}' (${SCOPE_NETWORK_RANGE}, subnet in ${SCOPE_NETWORK_ZONE})..."
  out=$(hcloud::api POST "/networks" "$(jq -cn --arg name "$SCOPE_NETWORK_NAME" --arg range "$SCOPE_NETWORK_RANGE" \
    --arg zone "$SCOPE_NETWORK_ZONE" --argjson labels "$SCOPE_LABELS_JSON" \
    '{name: $name, ip_range: $range, labels: $labels, subnets: [{type: "cloud", network_zone: $zone, ip_range: $range}]}')") \
    || { err "Cannot create network: $(hcloud::last_error)"; return 1; }
  id=$(printf '%s' "$out" | jq -r '.network.id // "<network-id>"')
  ok "Created network '${SCOPE_NETWORK_NAME}' (ID: ${id})"
  echo "$id"
}

function scope::ensure_shared(){
  SCOPE_PG_ID=$(scope::ensure_placement_group) || return 1
  SCOPE_NET_ID=$(scope::ensure_network) || return 1
}

# POST a server action and wait for it. Usage: scope::server_action SERVER_ID ACTION [JSON_BODY]
function scope::server_action(){
  local out action_id
  out=$(hcloud::api POST "/servers/$1/actions/$2" "${3:-}") || { err "${2} on server $1 failed: $(hcloud::last_error)"; return 1; }
  action_id=$(printf '%s' "$out" | jq -r '.action.id // empty' 2>/dev/null)
  if [[ -n "$action_id" ]]; then hcloud::wait_for_action "$action_id" 180 || return 1; fi
}

# Attach the server to the scope network with the node's address (nothing when it already is).
function scope::attach_network(){
  local server_id="$1" out ip
  out=$(hcloud::api GET "/servers/${server_id}") || { $DRY_RUN || { err "Cannot read server ${server_id}: $(hcloud::last_error)"; return 1; }; }
  ip=$(printf '%s' "$out" | jq -r --arg net "$SCOPE_NET_ID" '.server.private_net[]? | select((.network | tostring) == $net) | .ip' 2>/dev/null | head -1)
  if [[ -n "$ip" ]]; then
    [[ "$ip" == "$SCOPE_PRIVATE_IP" ]] || warn "${NODE_NAME} has ${ip} in '${SCOPE_NETWORK_NAME}', not ${SCOPE_PRIVATE_IP} (left as is)"
    ok "${NODE_NAME} is on '${SCOPE_NETWORK_NAME}' (${ip})"
    return 0
  fi
  info "Attaching ${NODE_NAME} to '${SCOPE_NETWORK_NAME}' as ${SCOPE_PRIVATE_IP}..."
  scope::server_action "$server_id" attach_to_network \
    "$(jq -cn --arg net "$SCOPE_NET_ID" --arg ip "$SCOPE_PRIVATE_IP" '{network: ($net | tonumber? // $net), ip: $ip}')" || return 1
  ok "Attached ${NODE_NAME} to '${SCOPE_NETWORK_NAME}' (${SCOPE_PRIVATE_IP})"
}

# A new server is created stopped: attach the network first, so the interface is there at first boot.
function scope::attach_and_start(){
  if [[ -n "${HCLOUD_CREATE_ACTION_ID:-}" ]]; then hcloud::wait_for_action "$HCLOUD_CREATE_ACTION_ID" 180 || return 1; fi
  scope::attach_network "$HCLOUD_SERVER_ID" || return 1
  info "Powering on ${NODE_NAME}..."
  scope::server_action "$HCLOUD_SERVER_ID" poweron || return 1
}

# An existing server of the scope: in the location, in the placement group (Hetzner adds a server
# to one only while it is off: warn), on the network (attached now if not).
function scope::check_existing(){
  local server="$1" loc pg
  loc=$(printf '%s' "$server" | jq -r '.datacenter.location.name // empty')
  [[ -z "$loc" || "$loc" == "$HCLOUD_LOCATION" ]] || warn "${NODE_NAME} is in ${loc}, the scope in ${HCLOUD_LOCATION}: destroy and recreate it to move it"
  SCOPE_PG_ID=$(scope::ensure_placement_group) || return 1
  pg=$(printf '%s' "$server" | jq -r '.placement_group.name // empty')
  if [[ "$pg" != "$SCOPE_PLACEMENT_GROUP_NAME" ]]; then
    warn "${NODE_NAME} is not in placement group '${SCOPE_PLACEMENT_GROUP_NAME}' (it is in ${pg:-none}): power it off and POST /servers/${HCLOUD_SERVER_ID}/actions/add_to_placement_group, or destroy and recreate it"
  fi
  SCOPE_NET_ID=$(scope::ensure_network) || return 1
  scope::attach_network "$HCLOUD_SERVER_ID"
}

# The tailnet policy for a scope tag: a platform worker that reaches the cluster server's k3s API,
# flannel and Harbor, is reached by it on flannel, kubelet and node-exporter, and talks flannel with
# the scope's other nodes. Read-only: the policy, the device list and Tailscale's own evaluator
# (POST /acl/validate with tests only, which changes nothing).
#   REFUSE  the tag is not in tagOwners (Tailscale refuses the tagged auth key);
#   REFUSE  a required flow is not granted; the line carries the grant to add:
#             node -> server  tcp:6443 (k3s API), udp:8472 (flannel), tcp:443 (Harbor, REGISTRY_HOSTS)
#             server -> node  udp:8472, tcp:10250 (kubelet), tcp:9100 (node-exporter)
#             node <-> node   udp:8472
#   WARN    no tailnet device has the server address (the grants then name the address).
# The server is named by its first tag, else its address. Usage: scope::policy_problems TAG SERVER_IP
function scope::policy_problems(){
  local tag="$1" server_ip="${2%%/*}" policy devices out="" server_src i desc tests grant verdict msg
  policy=$(tailscale::api GET "/tailnet/$(tailscale::get_tailnet)/acl") || {
    echo "REFUSE cannot read the tailnet policy: check it by hand"; return 1; }
  devices=$(tailscale::api GET "/tailnet/$(tailscale::get_tailnet)/devices") || {
    echo "REFUSE cannot list the tailnet devices"; return 1; }
  if ! printf '%s' "$policy" | jq -e --arg t "$tag" '(.tagOwners // {}) | has($t)' >/dev/null 2>&1; then
    out+="REFUSE ${tag} is not in tagOwners: Tailscale refuses an auth key with it. Add to \"tagOwners\": \"${tag}\": [\"autogroup:admin\"]"$'\n'
  fi
  server_src=$(printf '%s' "$devices" | jq -r --arg ip "$server_ip" \
    '[.devices[]? | select((.addresses // []) | index($ip))] | first | if . == null then empty else ((.tags // [])[0] // $ip) end' 2>/dev/null)
  if [[ -z "$server_src" ]]; then
    out+="WARN no tailnet device has the cluster server address ${server_ip}"$'\n'
    server_src="$server_ip"
  fi
  for i in 1 2 3; do
    case $i in
      1) desc="${tag} -> the cluster server (${server_src}) on tcp:6443, udp:8472, tcp:443"
         tests=$(jq -cn --arg t "$tag" --arg ip "$server_ip" \
           '[{src: $t, proto: "tcp", accept: ["\($ip):6443", "\($ip):443"]}, {src: $t, proto: "udp", accept: ["\($ip):8472"]}]')
         grant=$(jq -cn --arg t "$tag" --arg s "$server_src" '{src: [$t], dst: [$s], ip: ["tcp:6443", "udp:8472", "tcp:443"]}') ;;
      2) desc="the cluster server (${server_src}) -> ${tag} on udp:8472, tcp:10250, tcp:9100"
         tests=$(jq -cn --arg t "$tag" --arg s "$server_src" \
           '[{src: $s, proto: "udp", accept: ["\($t):8472"]}, {src: $s, proto: "tcp", accept: ["\($t):10250", "\($t):9100"]}]')
         grant=$(jq -cn --arg t "$tag" --arg s "$server_src" '{src: [$s], dst: [$t], ip: ["udp:8472", "tcp:10250", "tcp:9100"]}') ;;
      3) desc="${tag} <-> ${tag} on udp:8472"
         tests=$(jq -cn --arg t "$tag" '[{src: $t, proto: "udp", accept: ["\($t):8472"]}]')
         grant=$(jq -cn --arg t "$tag" '{src: [$t], dst: [$t], ip: ["udp:8472"]}') ;;
    esac
    if verdict=$(tailscale::api POST "/tailnet/$(tailscale::get_tailnet)/acl/validate" "$tests"); then
      msg=$(printf '%s' "$verdict" | jq -r '(.message // empty) as $m | if $m == "" then empty
              else ([$m] + ([.data[]? | (.errors // [])[]] | unique) | join("; ")) end' 2>/dev/null)
      [[ -z "$msg" ]] || out+="REFUSE not granted: ${desc} (${msg}). Add to \"grants\": ${grant}"$'\n'
    else
      out+="REFUSE cannot run the policy tests for ${desc}"$'\n'
    fi
  done
  out=$(sed '/^$/d' <<<"$out")
  [[ -n "$out" ]] && printf '%s\n' "$out"
  ! grep -q '^REFUSE' <<<"$out"
}

function scope::preflight(){
  if $SCOPE_DESTROY_ALL; then
    info "Scope ${SCOPE_NAME} of cluster ${ENV_NAME}: destroy nodes ${SCOPE_NAME}-1..${SCOPE_NAME}-${NODES} (and any other server labelled with the scope), then its shared resources"
  else
    info "Scope worker ${NODE_NAME} of scope ${SCOPE_NAME} for cluster ${ENV_NAME}"
    info "  Hetzner: ${HCLOUD_SERVER_TYPE:-?} in ${HCLOUD_LOCATION}, image ${HCLOUD_IMAGE}; network '${SCOPE_NETWORK_NAME}' as ${SCOPE_PRIVATE_IP}"
    info "  Cluster: ${SCOPE_MASTER_HOSTNAME:-?} (${SCOPE_MASTER_VLAN_IP:-?}); labels ${SCOPE_LABELS}; taint ${SCOPE_TAINT}"
  fi
  info "  Shared: placement group '${SCOPE_PLACEMENT_GROUP_NAME}' (spread), firewall '${HCLOUD_FIREWALL_NAME}', network '${SCOPE_NETWORK_NAME}' (${SCOPE_NETWORK_RANGE})"
  info "  Tailscale: tag ${SCOPE_TS_TAG}; token: $(hcloud::token_file) (the ops project); labels $(scope::labels_text "$SCOPE_LABELS_JSON")"

  if ! hcloud::read_token; then
    if $DRY_RUN; then warn "(--dry-run: continuing without a token; GET calls are printed, not run)"; HCLOUD_TOKEN=""; else return 1; fi
  fi
  if ! tailscale::read_api_token; then
    if $DRY_RUN; then
      warn "(--dry-run: no Tailscale API key; Tailscale calls are printed, not run)"
    else
      err "Tailscale API key not found (${ENV_ROOT}/shared/secrets.plain/tailscale-api-key.txt): a scope worker is reached only over Tailscale"
      return 1
    fi
  fi

  # Only for creating a node: destroy and re-provision must work whatever the policy says.
  if $CREATE_SERVER && ! $DESTROY && provision::is_set TS_API_TOKEN; then
    local problems p
    if problems=$(scope::policy_problems "$SCOPE_TS_TAG" "$SCOPE_MASTER_VLAN_IP"); then
      while IFS= read -r p; do [[ -n "$p" ]] && warn "Tailnet policy: ${p#WARN }"; done <<<"$problems"
      ok "Tailnet policy: ${SCOPE_TS_TAG} is owned and granted the scope's flows"
    else
      while IFS= read -r p; do
        case "$p" in
          REFUSE*) err "Tailnet policy: ${p#REFUSE }";;
          WARN*) warn "Tailnet policy: ${p#WARN }";;
        esac
      done <<<"$problems"
      if $DRY_RUN || [[ "${TAILSCALE_POLICY_CHECK:-}" == "warn" ]]; then
        warn "(continuing: $($DRY_RUN && echo --dry-run || echo TAILSCALE_POLICY_CHECK=warn))"
      else
        err "Add the grants above to the tailnet policy (Tailscale admin console, Access controls); TAILSCALE_POLICY_CHECK=warn in scope.properties overrides"
        return 1
      fi
    fi
  fi

  if ! $NO_JOIN || $DESTROY; then
    if [[ ! -f "$CLUSTER_KUBECONFIG" ]]; then
      if $DRY_RUN; then warn "(--dry-run) ${CLUSTER_KUBECONFIG} not found"
      elif ! provision::ensure_kubeconfig "$ENV_NAME" >/dev/null; then
        err "${CLUSTER_KUBECONFIG} not found (restore it: tools/sops/kubeconfig.sh restore ${ENV_NAME}), or use --no-join"; return 1
      fi
    fi
  fi
}

# Out of the cluster, then out of the project: drain, delete the node object and uninstall the
# agent (join-worker.sh --remove --uninstall; it tolerates a node already gone or unreachable),
# delete the server, its tailnet device(s) with the scope tag, and clear EXTERNAL_IP / VLAN_IP in
# its env.properties. A missing resource only warns. The scope's shared resources are left to
# scope::cleanup_shared.
function scope::destroy_node(){
  local existing server_id
  existing=$(hcloud::get_server "${HCLOUD_SERVER_NAME}" 2>/dev/null || true)
  if [[ -n "$existing" ]] && ! tenant::ours "$existing"; then
    err "Server '${HCLOUD_SERVER_NAME}' lacks the labels ${HCLOUD_LABELS_TEXT}: refusing to delete what this script did not create"
    return 1
  fi

  # 1. Out of the cluster.
  if $DRY_RUN; then
    tenant::join_worker --remove --uninstall
  elif tenant::kubectl get node "${NODE_NAME}" >/dev/null 2>&1; then
    if [[ -f "$ENV_FILE" ]] && grep -q '^VLAN_IP=.' "$ENV_FILE" && grep -q '^EXTERNAL_IP=.' "$ENV_FILE"; then
      tenant::join_worker --remove --uninstall || { err "join-worker.sh --remove --uninstall failed for ${NODE_NAME}; the server is kept"; return 1; }
    else
      warn "${ENV_FILE} has no VLAN_IP / EXTERNAL_IP: draining and deleting node ${NODE_NAME} without join-worker.sh"
      tenant::kubectl drain "${NODE_NAME}" --ignore-daemonsets --delete-emptydir-data --timeout=120s >/dev/null 2>&1 || warn "Drain of ${NODE_NAME} failed"
      tenant::kubectl delete node "${NODE_NAME}" >/dev/null 2>&1 || warn "Could not delete node ${NODE_NAME}"
    fi
  else
    info "Node ${NODE_NAME} is not in cluster ${ENV_NAME}"
  fi

  # 2. The server.
  if [[ -n "$existing" ]]; then
    server_id=$(printf '%s' "$existing" | jq -r '.id')
    hcloud::delete_server "$server_id" || return 1
    SCOPE_GONE_SERVER_IDS+=" ${server_id}"
  elif $DRY_RUN && ! provision::is_set HCLOUD_TOKEN; then
    hcloud::delete_server "<server-id>"
  else
    warn "Server '${HCLOUD_SERVER_NAME}' not found in the ops project"
  fi

  # 3. Its tailnet device(s), with the scope tag only.
  tailscale::cleanup_stale_devices "${NODE_NAME}"

  # 4. Its env.properties: the addresses are gone (the scope's keys stay for a re-create).
  if [[ -f "$ENV_FILE" ]]; then
    env_set VLAN_IP ""
    env_set EXTERNAL_IP ""
  fi
  ok "${NODE_NAME} destroyed$($DRY_RUN && echo ' (dry-run)')"
}

# Ids from a JSON list of {id} or ids, minus the servers this run deleted.
function scope::still_there(){
  jq -r --arg gone "$SCOPE_GONE_SERVER_IDS" '($gone | split(" ") | map(select(. != ""))) as $g
    | [.[]? | (if type == "object" then (.id // .server.id // .server) else . end) | tostring
       | select(. as $i | $g | index($i) | not)] | join(" ")' 2>/dev/null <<<"$1"
}

# Delete a shared resource by id, a few tries (a server's deletion detaches it a moment later).
function scope::delete_shared(){
  local kind="$1" id="$2" name="$3" i
  for i in 1 2 3 4 5 6; do
    if hcloud::api DELETE "/${kind}/${id}" >/dev/null; then ok "Deleted $(scope::kind_label "$kind") '${name}' (ID: ${id})"; return 0; fi
    [[ $i -eq 6 ]] && { warn "Could not delete $(scope::kind_label "$kind") '${name}' (ID: ${id}): $(hcloud::last_error)"; return 0; }
    sleep 5
  done
}

# Deletes the scope's placement group, firewall and network once no server of the scope is left
# (servers deleted by this run count as gone). Only resources with the scope's labels; a missing one
# only warns. With servers left, everything is kept.
function scope::cleanup_shared(){
  local out left kind name item id holders no_token=false
  provision::is_set HCLOUD_TOKEN || no_token=true
  out=$(hcloud::api GET "/servers?label_selector=$(scope::selector)") || { warn "Cannot list the scope's servers: $(hcloud::last_error); shared resources kept"; return 0; }
  left=$(scope::still_there "$(printf '%s' "$out" | jq -c '[.servers[]? | .id]')")
  if [[ -n "$left" ]]; then
    info "Kept the scope's placement group, firewall and network: servers of scope ${SCOPE_NAME} remain ($(printf '%s' "$out" | jq -r --arg l " $left " '[.servers[]? | select(. as $s | $l | contains(" \($s.id) ")) | .name] | join(", ")'))"
    return 0
  fi
  info "No server of scope ${SCOPE_NAME} is left: deleting its shared resources..."
  for kind in placement_groups firewalls networks; do
    case "$kind" in
      placement_groups) name="$SCOPE_PLACEMENT_GROUP_NAME" ;;
      firewalls) name="$HCLOUD_FIREWALL_NAME" ;;
      networks) name="$SCOPE_NETWORK_NAME" ;;
    esac
    item=$(scope::find "$kind" "$name") || { warn "$(scope::kind_label "$kind") '${name}' left in place"; continue; }
    id=$(printf '%s' "$item" | jq -r '.id // empty' 2>/dev/null)
    if [[ -z "$id" ]]; then
      if $DRY_RUN && $no_token; then id="<$(scope::kind_label "$kind" | tr ' ' -)-id>"; else warn "$(scope::kind_label "$kind") '${name}' not found"; continue; fi
    fi
    case "$kind" in
      placement_groups) holders=$(scope::still_there "$(printf '%s' "$item" | jq -c '.servers // []')") ;;
      firewalls) holders=$(scope::still_there "$(printf '%s' "$item" | jq -c '[.applied_to[]? | select(.type == "server") | .server.id]')") ;;
      networks) holders=$(scope::still_there "$(printf '%s' "$item" | jq -c '.servers // []')") ;;
    esac
    if [[ -n "$holders" ]]; then
      warn "$(scope::kind_label "$kind") '${name}' still holds servers ${holders} (not labelled with the scope?): left in place"
      continue
    fi
    scope::delete_shared "$kind" "$id" "$name"
  done
}

function scope::confirm(){
  local what="$1" want="$2" confirm="$DESTROY_CONFIRM"
  echo -e "${RED}WARNING: This will ${what}${NC}" >&2
  if $DRY_RUN; then plan "confirm: type ${want}"; return 0; fi
  [[ -z "$confirm" ]] && read -rp "Type ${want} to confirm: " confirm
  if [[ "$confirm" != "$want" ]]; then err "Confirmation failed. Aborting."; return 1; fi
}

function scope::destroy(){
  scope::confirm "remove node '${NODE_NAME}' from cluster ${ENV_NAME} and permanently delete server '${HCLOUD_SERVER_NAME}' (scope ${SCOPE_NAME}) in the ops Hetzner project" \
    "${HCLOUD_SERVER_NAME}" || return 1
  scope::destroy_node || return 1
  scope::cleanup_shared
  ok "Destroy complete$($DRY_RUN && echo ' (dry-run: nothing was changed)')"
}

# Every node of the scope: <scope>-1..NODES and any other server labelled with the scope (e.g. left
# by a lower NODES), then the shared resources. Usable by tools/k3s/scope.sh.
function scope::destroy_all(){
  local out names extra n failed=0
  scope::confirm "remove every node of scope ${SCOPE_NAME} from cluster ${ENV_NAME}, delete their servers and the scope's placement group, firewall and network in the ops Hetzner project" \
    "${SCOPE_NAME}" || return 1
  names=$(provision::scope_node_names "$SCOPE_NAME" "$NODES")
  out=$(hcloud::api GET "/servers?label_selector=$(scope::selector)") || { err "Cannot list the scope's servers: $(hcloud::last_error)"; return 1; }
  extra=$(printf '%s' "$out" | jq -r '.servers[]? | .name' 2>/dev/null)
  for n in $extra; do
    grep -qxF "$n" <<<"$names" || names+=$'\n'"$n"
  done
  for n in $names; do
    info "--- ${n} ---"
    scope::select_node "$n"
    scope::destroy_node || failed=$((failed + 1))
  done
  if (( failed > 0 )); then
    err "${failed} node(s) of scope ${SCOPE_NAME} could not be destroyed (above): the shared resources are kept; re-run"
    return 1
  fi
  scope::cleanup_shared
  ok "Scope ${SCOPE_NAME} destroyed$($DRY_RUN && echo ' (dry-run: nothing was changed)')"
}

# Server names are unique per Hetzner project and <scope>-<n> is also the k8s node name, so two envs
# whose nodes share one ops project cannot both have a scope of the same name. A server of that name
# that is not this env's scope node (label env=<env>, scope=<scope>) is never adopted: stop before
# anything is created, changed or joined.
function scope::guard_name(){
  local existing
  existing=$(hcloud::get_server "${HCLOUD_SERVER_NAME}" 2>/dev/null || true)
  [[ -n "$existing" ]] || return 0
  if ! printf '%s' "$existing" | jq -e --arg env "$ENV_NAME" --arg scope "$SCOPE_NAME" \
       '.labels.env == $env and .labels.scope == $scope' >/dev/null 2>&1; then
    err "A server named '${HCLOUD_SERVER_NAME}' already exists in the ops project with labels $(printf '%s' "$existing" | jq -r '.labels // {} | to_entries | map("\(.key)=\(.value)") | join(",") | if . == "" then "(none)" else . end'),"
    err "  not env=${ENV_NAME}, scope=${SCOPE_NAME}: it is another env's node (or not infra-skills'), and server names are unique per project."
    err "  Not adopting it. Use another scope name for ${ENV_NAME}, or put this env's nodes in another project (HCLOUD_TOKEN_FILE in ${SCOPE_FILE})."
    return 1
  fi
}

function scope::join(){
  info "Joining ${NODE_NAME} to ${ENV_NAME} as a platform worker of scope ${SCOPE_NAME} (join-worker.sh, labels ${SCOPE_LABELS}, taint ${SCOPE_TAINT})..."
  tenant::join_worker --token bootstrap || return 1
  $DRY_RUN && return 0
  if tenant::kubectl get node "${NODE_NAME}" -o json 2>/dev/null | jq -e --arg k "$SCOPE_LABEL_KEY" --arg s "$SCOPE_NAME" \
      '(.metadata.labels[$k] == $s) and any(.spec.taints[]?; .key == $k and .value == $s and .effect == "NoSchedule")' >/dev/null; then
    ok "${NODE_NAME} carries ${SCOPE_LABEL_KEY}=${SCOPE_NAME} and its NoSchedule taint"
  else
    warn "${NODE_NAME} lacks ${SCOPE_LABEL_KEY}=${SCOPE_NAME} or the taint ${SCOPE_TAINT}: kubectl get node ${NODE_NAME} -o yaml"
  fi
}

function scope::main(){
  scope::preflight || exit 1
  if $SCOPE_DESTROY_ALL; then
    scope::destroy_all || exit 1
    exit 0
  fi
  scope::select_node "$NODE_NAME"
  if $DESTROY; then
    scope::destroy || exit 1
    exit 0
  fi
  scope::guard_name || exit 1
  if $CREATE_SERVER; then tenant::create || exit 1; fi
  if $PROVISION_SERVER; then
    tenant::provision || exit 1
    if $NO_JOIN; then
      info "--no-join: join later with: KUBECONFIG=${CLUSTER_KUBECONFIG} ${JOIN_WORKER} ${ENV_NAME} ${WORKER_NAME} --ssh-user admin --token bootstrap"
    else
      scope::join || exit 1
    fi
  fi
  ok "Scope worker ${NODE_NAME} done$($DRY_RUN && echo ' (dry-run: nothing was changed)')"
  info "Server: ${HCLOUD_SERVER_NAME} (${HCLOUD_PUBLIC_IP:-unknown}), Tailscale: ${TAILSCALE_IP:-unknown}, scope network: ${SCOPE_PRIVATE_IP}"
  exit 0
}

# ============================================================================
# MAIN FLOW
# ============================================================================

# Validate required tools
provision::require_tools || exit 1
if ! command -v curl >/dev/null 2>&1; then err "curl is required"; exit 1; fi

# Scope worker: its own flow (shared scope resources, create, provision over Tailscale, join-worker.sh)
if $SCOPE_MODE; then
  scope::main
fi

# Tenant worker: its own flow (create, provision over Tailscale, join-worker.sh --tenant)
if $TENANT_MODE; then
  tenant::main
fi

# Read Hetzner Cloud token
if ! hcloud::read_token; then
  if $DRY_RUN; then warn "(--dry-run: continuing without a token; GET calls are printed, not run)"; HCLOUD_TOKEN=""; else exit 1; fi
fi

# --- DESTROY MODE ---
if $DESTROY; then
  echo -e "${RED}WARNING: This will permanently delete the server '${HCLOUD_SERVER_NAME}'${NC}"
  echo -e "${RED}All data on the server will be lost!${NC}"
  confirm="$DESTROY_CONFIRM"
  if $DRY_RUN; then confirm="$HCLOUD_SERVER_NAME"; plan "confirm: type the server name ${HCLOUD_SERVER_NAME}"; fi
  [[ -z "$confirm" ]] && read -rp "Type the server name to confirm deletion [${HCLOUD_SERVER_NAME}]: " confirm
  if [[ "$confirm" != "$HCLOUD_SERVER_NAME" ]]; then
    err "Confirmation failed. Aborting."
    exit 1
  fi

  # Find and delete server
  info "Looking up server '${HCLOUD_SERVER_NAME}'..."
  server_json=$(hcloud::get_server "${HCLOUD_SERVER_NAME}" 2>/dev/null || true)
  if [[ -z "$server_json" ]]; then
    warn "Server '${HCLOUD_SERVER_NAME}' not found in Hetzner Cloud"
  else
    server_id=$(printf '%s' "$server_json" | jq -r '.id' 2>/dev/null)
    hcloud::delete_server "$server_id"
  fi

  # Clean up Tailscale device
  if ! $SKIP_TAILSCALE && tailscale::read_api_token 2>/dev/null; then
    tailscale::cleanup_stale_devices "${HOSTNAME}"
  fi

  # Clean up Cloudflare DNS records
  if ! $SKIP_DNS; then
    dns::cleanup_cloudflare
  fi

  ok "Destroy complete"
  exit 0
fi

# --- PRE-FLIGHT CHECKS ---
if ! $SKIP_DIAGNOSE; then
  info "Running pre-flight checks..."

  # Validate Tailscale API key
  if ! $SKIP_TAILSCALE; then
    if tailscale::read_api_token; then
      ok "Tailscale API key loaded"
    else
      warn "Tailscale API key not found; Tailscale setup will be skipped"
    fi
  fi
fi

# --- SERVER CREATION ---
if $CREATE_SERVER; then
  # Check if server already exists
  existing_server=$(hcloud::get_server "${HCLOUD_SERVER_NAME}" 2>/dev/null || true)
  if [[ -n "$existing_server" ]]; then
    HCLOUD_SERVER_ID=$(printf '%s' "$existing_server" | jq -r '.id' 2>/dev/null)
    HCLOUD_PUBLIC_IP=$(printf '%s' "$existing_server" | jq -r '.public_net.ipv4.ip' 2>/dev/null)
    ok "Server '${HCLOUD_SERVER_NAME}' already exists (ID: ${HCLOUD_SERVER_ID}, IP: ${HCLOUD_PUBLIC_IP})"
  else
    hcloud::check_server_type "${HCLOUD_SERVER_TYPE}" "${HCLOUD_LOCATION}" || exit 1

    # Register SSH key
    info "Registering SSH public key in Hetzner Cloud..."
    SSH_KEY_ID=$(hcloud::create_ssh_key "infra-provisioning" "${SSH_PUBKEY_CONTENT}") || {
      err "Failed to register SSH key"
      exit 1
    }

    # Ensure Cloud Network exists
    # Derive IP range from PRIVATE_IP CIDR
    NETWORK_CIDR="${PRIVATE_IP#*/}"
    NETWORK_IP_RANGE="10.0.0.0/${NETWORK_CIDR}"
    info "Ensuring Cloud Network '${HCLOUD_NETWORK_NAME}' exists..."
    HCLOUD_NETWORK_ID=$(hcloud::ensure_network "${HCLOUD_NETWORK_NAME}" "${HCLOUD_NETWORK_ZONE}" "${NETWORK_IP_RANGE}") || {
      err "Failed to create/get Cloud Network"
      exit 1
    }
    ok "Cloud Network ready (ID: ${HCLOUD_NETWORK_ID})"

    # Generate cloud-init user data
    USER_DATA=$(gen_cloud_init "${SSH_PUBKEY_CONTENT}")

    # Create server
    hcloud::create_server "${HCLOUD_SERVER_NAME}" "${HCLOUD_SERVER_TYPE}" "${HCLOUD_IMAGE}" \
      "${HCLOUD_LOCATION}" "${SSH_KEY_ID}" "${USER_DATA}" || {
      err "Failed to create server"
      exit 1
    }

    # Wait for server to be running
    hcloud::wait_for_running "${HCLOUD_SERVER_ID}" 120 || {
      err "Server did not start"
      exit 1
    }

    # Attach to Cloud Network with static IP
    hcloud::attach_to_network "${HCLOUD_SERVER_ID}" "${HCLOUD_NETWORK_ID}" "${PRIVATE_IP_ADDR}" || {
      err "Failed to attach server to Cloud Network"
      exit 1
    }

    # Set reverse DNS
    hcloud::set_rdns "${HCLOUD_SERVER_ID}" "${HCLOUD_PUBLIC_IP}" "${HOSTNAME}"
  fi

  # Update EXTERNAL_IP in env.properties if it changed
  if [[ -n "${HCLOUD_PUBLIC_IP:-}" ]]; then
    EXTERNAL_IP="${HCLOUD_PUBLIC_IP}"
    env_set EXTERNAL_IP "${EXTERNAL_IP}"
    ok "Server public IP: ${EXTERNAL_IP}"
  fi

  # DNS setup
  if ! $SKIP_DNS && [[ -n "${EXTERNAL_IP:-}" ]]; then
    info "Setting up Cloudflare DNS records..."
    dns::setup_cloudflare "${EXTERNAL_IP}" || warn "DNS setup failed (non-fatal)"
  fi
fi

# --- PROVISIONING ---
if $DRY_RUN && $PROVISION_SERVER; then
  plan "provision ${HCLOUD_SERVER_NAME} over SSH (postinstall as ${NODE_ROLE}, k3s, kubeconfig): not simulated further"
  PROVISION_SERVER=false
fi
if $PROVISION_SERVER; then
  # If we didn't create the server, look it up
  if [[ -z "${HCLOUD_PUBLIC_IP:-}" ]]; then
    existing_server=$(hcloud::get_server "${HCLOUD_SERVER_NAME}" 2>/dev/null || true)
    if [[ -z "$existing_server" ]]; then
      err "Server '${HCLOUD_SERVER_NAME}' not found. Run with --create-server first."
      exit 1
    fi
    HCLOUD_SERVER_ID=$(printf '%s' "$existing_server" | jq -r '.id' 2>/dev/null)
    HCLOUD_PUBLIC_IP=$(printf '%s' "$existing_server" | jq -r '.public_net.ipv4.ip' 2>/dev/null)
    EXTERNAL_IP="${HCLOUD_PUBLIC_IP}"
  fi

  # Ensure Cloud Network is set up (for --provision-only case)
  if [[ -z "${HCLOUD_NETWORK_ID:-}" ]]; then
    NETWORK_CIDR="${PRIVATE_IP#*/}"
    NETWORK_IP_RANGE="10.0.0.0/${NETWORK_CIDR}"
    HCLOUD_NETWORK_ID=$(hcloud::ensure_network "${HCLOUD_NETWORK_NAME}" "${HCLOUD_NETWORK_ZONE}" "${NETWORK_IP_RANGE}") || true
    if [[ -n "${HCLOUD_NETWORK_ID}" ]]; then
      hcloud::attach_to_network "${HCLOUD_SERVER_ID}" "${HCLOUD_NETWORK_ID}" "${PRIVATE_IP_ADDR}" || true
    fi
  fi

  # Wait for SSH. A finished server may answer over Tailscale only, so look there too. An unfinished one is set up over
  # its public address: that is where root can log in, also when the server is in the tailnet already.
  cleanup_known_hosts
  POSTINSTALL_DONE=false
  TAILSCALE_IP=""
  SSH_HOST="${EXTERNAL_IP}"
  info "Waiting for SSH to become available on ${EXTERNAL_IP}, or over Tailscale when the server is finished..."
  for round in {1..20}; do
    if ! $SKIP_TAILSCALE && tailscale::read_api_token 2>/dev/null && TS_FOUND=$(tailscale::this_server) \
      && ssh -p ${SSH_PORT} "${SSH_OPTS[@]}" admin@"${TS_FOUND}" 'sudo test -f /etc/infra-postinstall.done' 2>/dev/null; then
      POSTINSTALL_DONE=true
      TAILSCALE_IP="${TS_FOUND}"
      SSH_HOST="${TS_FOUND}"
      # Finished in an earlier run: from here on the run ends with the firewall notice, also after Ctrl-C.
      PROVISION_POSTINSTALL_STATE=complete
      provision::notice_at_exit "${HOSTNAME}" "${TAILSCALE_TAG}" "${WORKER_MODE}" ssh -p "${SSH_PORT}" "${SSH_OPTS[@]}" admin@"${SSH_HOST}"
      ok "Postinstall already applied; skipping. Using Tailscale IP for SSH: ${TAILSCALE_IP}"
      break
    fi
    ! wait_for_ssh "${EXTERNAL_IP}" ${SSH_PORT} 6 || break
    if [[ $round -eq 20 ]]; then
      err "SSH did not become available on ${EXTERNAL_IP}:${SSH_PORT}"
      exit 1
    fi
  done

  if [[ "$POSTINSTALL_DONE" == "false" ]]; then
    # Wait for cloud-init to complete
    info "Waiting for cloud-init to finish..."
    for i in {1..60}; do
      if ssh -p ${SSH_PORT} "${SSH_OPTS[@]}" root@"${EXTERNAL_IP}" 'cloud-init status --wait' >/dev/null 2>&1; then
        ok "cloud-init completed"
        break
      fi
      # Alternative check
      if ssh -p ${SSH_PORT} "${SSH_OPTS[@]}" root@"${EXTERNAL_IP}" 'test -f /var/lib/cloud/instance/boot-finished' 2>/dev/null; then
        ok "cloud-init completed (boot-finished marker found)"
        break
      fi
      sleep 5
    done

    # Check if postinstall already done
    if ssh -p ${SSH_PORT} "${SSH_OPTS[@]}" root@"${EXTERNAL_IP}" 'test -f /etc/infra-postinstall.done' 2>/dev/null \
      || ssh -p ${SSH_PORT} "${SSH_OPTS[@]}" admin@"${EXTERNAL_IP}" 'sudo test -f /etc/infra-postinstall.done' 2>/dev/null; then
      POSTINSTALL_DONE=true
      # As above. The address may change below.
      PROVISION_POSTINSTALL_STATE=complete
      provision::notice_at_exit "${HOSTNAME}" "${TAILSCALE_TAG}" "${WORKER_MODE}" ssh -p "${SSH_PORT}" "${SSH_OPTS[@]}" admin@"${SSH_HOST}"
      info "Postinstall already applied; skipping."
    fi
  fi

  if [[ "$POSTINSTALL_DONE" == "false" ]]; then
    # Generate and upload postinstall script
    POSTINSTALL_CONTENT=$(gen_postinstall)

    # Create Tailscale auth key. With TAILSCALE_TAG set, no key means stop: never an untagged fallback.
    TAILSCALE_AUTHKEY=""
    # xtrace off from here: the cleanup and the mint use the API key, and the substitutions below print
    # the whole postinstall, key included.
    provision::xtrace_off
    PROVISION_NEEDS_AUTHKEY=false
    if ! $SKIP_TAILSCALE && tailscale::read_api_token 2>/dev/null; then
      provision::tailscale_cleanup "${HOSTNAME}" ssh -p "${SSH_PORT}" "${SSH_OPTS[@]}" root@"${EXTERNAL_IP}" || exit 1
    elif ! $SKIP_TAILSCALE && [[ -n "$TAILSCALE_TAG" ]]; then
      err "TAILSCALE_TAG is ${TAILSCALE_TAG} but no Tailscale API key is readable (envs/shared/secrets.plain/tailscale-api-key.txt): stopping, no tagged key can be minted"
      exit 1
    fi
    if $PROVISION_NEEDS_AUTHKEY; then
      TAILSCALE_AUTHKEY=$(tailscale::server_authkey "${HOSTNAME}") || exit 1
    fi
    provision::tailscale_login ssh -p "${SSH_PORT}" "${SSH_OPTS[@]}" root@"${EXTERNAL_IP}"

    # Template substitutions
    POSTINSTALL_CONTENT=${POSTINSTALL_CONTENT//@PRIVATE_IP_ADDR@/${PRIVATE_IP_ADDR}}
    POSTINSTALL_CONTENT=${POSTINSTALL_CONTENT//@PUBLIC_HOSTNAME@/${HOSTNAME}}
    POSTINSTALL_CONTENT=${POSTINSTALL_CONTENT//@EXTERNAL_IP@/${EXTERNAL_IP}}
    POSTINSTALL_CONTENT=${POSTINSTALL_CONTENT//@MASTER_PRIVATE_IP@/${MASTER_PRIVATE_IP:-}}
    POSTINSTALL_CONTENT=${POSTINSTALL_CONTENT//@WORKER_MODE@/${WORKER_MODE}}
    POSTINSTALL_CONTENT=${POSTINSTALL_CONTENT//@NODE_ROLE@/${NODE_ROLE}}
    POSTINSTALL_CONTENT=${POSTINSTALL_CONTENT//@K3S_VERSION@/${K3S_VERSION:-}}
    POSTINSTALL_CONTENT=${POSTINSTALL_CONTENT//@TAILSCALE_AUTHKEY@/${TAILSCALE_AUTHKEY}}
    POSTINSTALL_CONTENT=${POSTINSTALL_CONTENT//@TAILSCALE_TAG@/${TAILSCALE_TAG}}
    POSTINSTALL_CONTENT=${POSTINSTALL_CONTENT//@TAILSCALE_LOGIN_IP@/${PROVISION_TAILSCALE_LOGIN}}
    TRAEFIK_CONFIG_YAML=$(provision::k3s_traefik_config) || exit 1
    POSTINSTALL_CONTENT=${POSTINSTALL_CONTENT//@TRAEFIK_CONFIG_YAML@/${TRAEFIK_CONFIG_YAML}}
    POSTINSTALL_CONTENT=${POSTINSTALL_CONTENT//@K3S_AUDIT_LOG@/${K3S_AUDIT_LOG}}
    # Quoted: bash 5.2 turns an unquoted & of the inserted text into the matched placeholder.
    K3S_AUDIT_FILES=$(provision::k3s_audit_files_script) || exit 1
    POSTINSTALL_CONTENT=${POSTINSTALL_CONTENT//@K3S_AUDIT_FILES@/"${K3S_AUDIT_FILES}"}
    SSHD_HARDENING=$(provision::sshd_hardening_script admin) || exit 1
    POSTINSTALL_CONTENT=${POSTINSTALL_CONTENT//@SSHD_HARDENING@/"${SSHD_HARDENING}"}
    NODEPORT_GUARD=$(provision::nodeport_guard_script "${PUBLIC_INTERFACES:-}") || exit 1
    POSTINSTALL_CONTENT=${POSTINSTALL_CONTENT//@NODEPORT_GUARD@/"${NODEPORT_GUARD}"}
    unset TAILSCALE_AUTHKEY
    provision::xtrace_restore

    # Upload and execute
    # From here on the run ends with the firewall notice, also after Ctrl-C and when the postinstall stops on the way. The
    # address may change below.
    provision::notice_at_exit "${HOSTNAME}" "${TAILSCALE_TAG}" "${WORKER_MODE}" ssh -p "${SSH_PORT}" "${SSH_OPTS[@]}" admin@"${PROVISION_TAILSCALE_LOGIN:-${EXTERNAL_IP}}"
    info "Uploading and running postinstall script..."
    ssh -p ${SSH_PORT} "${SSH_OPTS[@]}" root@"${EXTERNAL_IP}" "cat >/root/postinstall.sh && chmod +x /root/postinstall.sh" <<< "$POSTINSTALL_CONTENT"
    # No final marker: it stopped on the way, and there is no reboot to wait for. Anything else is judged after it.
    if ! ssh -p ${SSH_PORT} "${SSH_OPTS[@]}" root@"${EXTERNAL_IP}" "export TERM=xterm; /bin/bash /root/postinstall.sh"; then
      PROVISION_POSTINSTALL_STATE=$(provision::postinstall_state "${EXTERNAL_IP}" ssh -p "${SSH_PORT}" "${SSH_OPTS[@]}")
      if [[ "$PROVISION_POSTINSTALL_STATE" == incomplete ]]; then
        provision::require_postinstall "${EXTERNAL_IP}" ssh -p "${SSH_PORT}" "${SSH_OPTS[@]}" || exit 1
      fi
    fi

    # Wait for reboot
    info "Waiting for system to reboot after postinstall..."
    for i in {1..30}; do
      if ! ssh -p ${SSH_PORT} "${SSH_OPTS[@]}" -o ConnectTimeout=5 root@"${EXTERNAL_IP}" 'true' >/dev/null 2>&1; then
        break
      fi
      sleep 2
    done

    # The address that this run logged in to, also with --skip-tailscale: UFW may have closed the public one.
    if [[ -n "$PROVISION_TAILSCALE_LOGIN" ]]; then
      TAILSCALE_IP="$PROVISION_TAILSCALE_LOGIN"
      SSH_HOST="$PROVISION_TAILSCALE_LOGIN"
    fi
  fi

  # After reboot, detect Tailscale IP
  if ! $SKIP_TAILSCALE && [[ -z "$TAILSCALE_IP" ]] && tailscale::read_api_token 2>/dev/null; then
    info "Detecting Tailscale IP after reboot..."
    for i in {1..72}; do
      if TAILSCALE_IP=$(tailscale::this_server); then
        SSH_HOST="${TAILSCALE_IP}"
        provision::notice_at_exit "${HOSTNAME}" "${TAILSCALE_TAG}" "${WORKER_MODE}" ssh -p "${SSH_PORT}" "${SSH_OPTS[@]}" admin@"${SSH_HOST}"
        ok "Using Tailscale IP for SSH: ${TAILSCALE_IP}"
        break
      fi
      # One minute for a device of this name to appear; then the server has the rest of the time to answer there.
      if [[ $i -ge 12 && -z "$(tailscale::get_device_ip "${HOSTNAME}" 2>/dev/null || true)" ]]; then break; fi
      sleep 5
    done
    [[ -n "$TAILSCALE_IP" ]] || warn "No Tailscale device named ${HOSTNAME} answers as this server; going on with ${SSH_HOST}"
  fi

  # The address is final.
  provision::notice_at_exit "${HOSTNAME}" "${TAILSCALE_TAG}" "${WORKER_MODE}" ssh -p "${SSH_PORT}" "${SSH_OPTS[@]}" admin@"${SSH_HOST}"

  # Wait for admin SSH
  info "Waiting for admin SSH on ${SSH_HOST}..."
  if wait_for_ssh_user "${SSH_HOST}" ${SSH_PORT} admin 240; then
    ok "admin SSH is available"

    # Nothing below may count the server as provisioned before its own marker and the NodePort guard say so.
    provision::require_postinstall "${SSH_HOST}" ssh -p "${SSH_PORT}" "${SSH_OPTS[@]}" || exit 1

    if $WORKER_MODE; then
      # Worker node provisioning
      info "Worker mode: joining cluster via master ${MASTER_HOSTNAME}..."

      # Validate Cloud Network connectivity to master
      info "Testing connectivity to master ${MASTER_PRIVATE_IP} via Cloud Network..."
      if ! ssh -p ${SSH_PORT} "${SSH_OPTS[@]}" admin@"${SSH_HOST}" "ping -c3 -W2 ${MASTER_PRIVATE_IP}" >/dev/null 2>&1; then
        err "Cannot ping master ${MASTER_PRIVATE_IP} from worker via Cloud Network"
        exit 1
      fi
      ok "Cloud Network connectivity verified"

      # Test k3s API port
      if ! ssh -p ${SSH_PORT} "${SSH_OPTS[@]}" admin@"${SSH_HOST}" "timeout 5 bash -c 'cat < /dev/null > /dev/tcp/${MASTER_PRIVATE_IP}/6443'" 2>/dev/null; then
        err "Cannot reach k3s API port 6443 on master ${MASTER_PRIVATE_IP}"
        exit 1
      fi
      ok "k3s API port reachable on master"

      # Get master node token
      # No trace while the token is in a test, an assignment or a command's output. The heredoc
      # below that passes it on is not in a trace.
      provision::xtrace_off
      if [[ -n "${K3S_TOKEN:-}" ]]; then
        MASTER_NODE_TOKEN="${K3S_TOKEN}"
      else
        info "Fetching master node-token from ${MASTER_HOSTNAME}..."
        MASTER_SSH_HOST="${MASTER_HOSTNAME}"
        if ! $SKIP_TAILSCALE && [[ -n "${TAILSCALE_IP:-}" ]] && tailscale::read_api_token 2>/dev/null; then
          MASTER_TS_IP=$(tailscale::get_device_ip "${MASTER_HOSTNAME}" 2>/dev/null || true)
          if [[ -n "${MASTER_TS_IP}" ]]; then
            MASTER_SSH_HOST="${MASTER_TS_IP}"
          fi
        fi
        set +e
        MASTER_NODE_TOKEN=$(ssh -p ${SSH_PORT} "${SSH_OPTS[@]}" admin@"${MASTER_SSH_HOST}" 'sudo cat /var/lib/rancher/k3s/server/node-token' 2>/dev/null)
        rc_token=$?
        set -e
        if [[ $rc_token -ne 0 || -z "${MASTER_NODE_TOKEN}" ]]; then
          err "Failed to retrieve master node token from ${MASTER_SSH_HOST}"
          err "Set K3S_TOKEN env var and retry, or SSH to master and get it manually."
          exit 1
        fi
        ok "Retrieved master node token"
      fi
      provision::xtrace_restore

      # Install k3s agent — detect Cloud Network interface dynamically
      info "Installing k3s agent on worker ${HOSTNAME}..."
      set +e
      ssh -p ${SSH_PORT} "${SSH_OPTS[@]}" admin@"${SSH_HOST}" bash -s <<AGENT
set -euo pipefail
# Auto-detect Cloud Network interface
CLOUD_NET_IFACE=""
if [[ -f /etc/infra-postinstall.d/cloud-net-iface ]]; then
  CLOUD_NET_IFACE=\$(cat /etc/infra-postinstall.d/cloud-net-iface)
else
  CLOUD_NET_IFACE=\$(ip -o addr show | grep "${PRIVATE_IP_ADDR}" | awk '{print \$2}' | head -1 || true)
  CLOUD_NET_IFACE=\${CLOUD_NET_IFACE:-enp7s0}
fi
echo "Using flannel interface: \$CLOUD_NET_IFACE"
export K3S_URL="https://${MASTER_PRIVATE_IP}:6443"
export K3S_TOKEN="${MASTER_NODE_TOKEN}"
curl -sfL https://get.k3s.io | INSTALL_K3S_VERSION="${K3S_VERSION:-}" INSTALL_K3S_EXEC="agent \
  --node-ip ${PRIVATE_IP_ADDR} \
  --node-external-ip ${EXTERNAL_IP} \
  --flannel-iface \$CLOUD_NET_IFACE" sh -

if ! systemctl is-active --quiet k3s-agent; then
  echo "[ERROR] k3s-agent service failed to start"
  systemctl status k3s-agent --no-pager || true
  journalctl -u k3s-agent -n 50 --no-pager || true
  exit 1
fi
AGENT
      agent_rc=$?
      set -e

      if [[ $agent_rc -ne 0 ]]; then
        err "k3s agent installation failed on ${HOSTNAME}"
        exit 1
      fi
      ok "k3s agent installed on ${HOSTNAME}"

      # Validate node registration
      VALIDATION_HOST="${MASTER_SSH_HOST:-${MASTER_HOSTNAME}}"
      if ssh -p ${SSH_PORT} "${SSH_OPTS[@]}" admin@"${VALIDATION_HOST}" 'sudo k3s kubectl get nodes -o wide' 2>/dev/null; then
        ok "Node registration validated"
      else
        warn "Could not validate node registration; check manually"
      fi
    else
      # Master node - extract kubeconfig
      fetch_kubeconfig "${SSH_HOST}" "${TAILSCALE_IP}"
    fi
  else
    warn "admin SSH not available on ${SSH_HOST}:${SSH_PORT}"
    # No admin login: the postinstall may have stopped before step 4, or finished and be out of reach. Ask, to say
    # which; whatever the answer is, the steps that need admin have not run, so this is an error.
    provision::require_postinstall "${SSH_HOST}" ssh -p "${SSH_PORT}" "${SSH_OPTS[@]}" || true
    if $WORKER_MODE; then
      err "Not done, because admin cannot log in: ${HOSTNAME} has NOT joined the cluster of ${MASTER_HOSTNAME}."
    else
      err "Not done, because admin cannot log in: the kubeconfig was NOT fetched, so ${ENV_DIR}/kubeconfig.yaml is missing or old."
    fi
    err "Next: make this login work: ssh -p ${SSH_PORT} admin@${SSH_HOST}"
    err "Then run: tools/provision-hetzner-cloud.sh ${ENV_NAME} --provision-only"
    exit 1
  fi

  # The device with the address on which this very server answered; another one can have the same name.
  if ! $SKIP_TAILSCALE && [[ -n "$TAILSCALE_IP" ]]; then
    DEVICE_ID=$(tailscale::devices "${HOSTNAME}" | jq -r --arg ip "$TAILSCALE_IP" 'select((.addresses // []) | index($ip)) | .id' || true)
    if [[ -n "$DEVICE_ID" ]]; then ok "Device registered in Tailscale: ${DEVICE_ID}"; fi
  fi
fi

ok "Provisioning complete for ${ENV_NAME}"
info "Server: ${HCLOUD_SERVER_NAME} (${HCLOUD_PUBLIC_IP:-unknown})"
info "Private IP: ${PRIVATE_IP_ADDR}"
[[ -n "${TAILSCALE_IP:-}" ]] && info "Tailscale IP: ${TAILSCALE_IP}"
info ""
info "Next steps:"
info "  kubectl get nodes                        # Verify K3s is running"
info "  tools/k3s/identity.sh ${ENV_NAME}        # Set up Dex + Pomerium"
info "  tools/k3s/argocd.sh ${ENV_NAME}          # Set up ArgoCD"
