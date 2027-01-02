#!/usr/bin/env bash
set -euo pipefail

# Claim a shared GPU worker for local (off-cluster) dev work, or release it back
# to the cluster. On a box that also runs local GPU workloads (ComfyUI, llama.cpp,
# a render loop) the node's single GPU is shared with cluster Jobs; claiming it
# cordons the node and evicts cluster GPU pods so local work gets the whole card,
# without parking/uninstalling the agent (unlike join-worker.sh --remove).
#
# Mechanism: cordon + drain (NOT a NoExecute taint — the NVIDIA device-plugin
# DaemonSet does not tolerate a custom taint and would be evicted too; drain
# --ignore-daemonsets keeps it running, so the GPU stays advertised and the node
# is reclaimable with a single `release`).
#
# A claim also lives on the box (INFRA-272). The cordon, the label and the annotations sit on
# the Node object, and a Node that is deleted (by hand, join-worker.sh --remove, the console's
# shutdown) registers again on the next agent start: schedulable, without gpu-mode, so cluster
# GPU pods could land on the card while local work runs. claim therefore writes a k3s config
# drop-in, applied only at registration, that brings a re-registered node back claimed: labelled
# gpu-mode=localdev and tainted gpu-mode=localdev:NoSchedule. That taint keeps every DaemonSet
# off a re-registered claimed node too (device plugin included), which is harmless while it is
# claimed. release removes the drop-in and the taint. Reaching the box uses SSH, as
# join-worker.sh does: EXTERNAL_IP first, then the Tailscale address.
#
# Usage: gpu-local.sh <env> <worker-name> <claim|release|status> [flags]
#   e.g.: gpu-local.sh test gpu-worker claim
#         gpu-local.sh test gpu-worker release
#         gpu-local.sh test gpu-worker status

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
source "${REPO_ROOT}/tools/provision-common.sh"

# --- Colors & logging ---
RED='\033[0;31m'; GREEN='\033[0;32m'; BLUE='\033[0;34m'; YELLOW='\033[1;33m'; NC='\033[0m'
info()  { echo -e "${BLUE}[INFO]${NC} $*" >&2; }
ok()    { echo -e "${GREEN}[OK]${NC} $*" >&2; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $*" >&2; }
err()   { echo -e "${RED}[ERROR]${NC} $*" >&2; }

# --- Defaults ---
NO_DRAIN=false
DRAIN_TIMEOUT=120
LABEL_KEY="gpu-mode"
ANNO_PREFIX="gpu.teob.cc"
SSH_USER=""
SSH_KEY=""
# Read by k3s only when the node registers; config.yaml itself belongs to join-worker.sh.
CLAIM_DROPIN="/etc/rancher/k3s/config.yaml.d/90-gpu-local-claim.yaml"

usage() {
  cat <<EOF
Usage: $(basename "$0") <env> <worker-name> <claim|release|status> [flags]

Claim a shared GPU worker for local dev work (cordon + evict cluster GPU pods),
or release it back to the cluster. Keeps the k3s-agent and NVIDIA device-plugin
running throughout (unlike join-worker.sh --remove, which parks the node).

Arguments:
  env           Environment name (e.g. test)
  worker-name   Worker subdirectory under envs/<env>/ (e.g. gpu-worker)
  action        claim   — cordon the node, evict cluster GPU pods, label gpu-mode=localdev,
                          and write the claim on the box so it survives re-registration
                release — remove the claim from the box, uncordon, label gpu-mode=cluster
                status  — show readiness, schedulability, gpu-mode, GPU allocatable, pods

Flags:
  --no-drain       (claim) cordon only — block new cluster pods but let running
                   GPU Jobs finish (use when nothing is running / you don't want
                   to interrupt an in-flight render)
  --timeout SEC    drain timeout in seconds (default: ${DRAIN_TIMEOUT})
  --ssh-user USER  SSH user on the box (default: the first of admin, \$USER, root that works)
  --ssh-key PATH   SSH private key (default: ~/.ssh/id_ed25519)
  -h, --help       Show this help
EOF
  exit 0
}

# --- Parse arguments ---
ENV_ARG=""; WORKER_ARG=""; ACTION=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-drain)  NO_DRAIN=true; shift ;;
    --timeout)   DRAIN_TIMEOUT="$2"; shift 2 ;;
    --ssh-user)  SSH_USER="$2"; shift 2 ;;
    --ssh-key)   SSH_KEY="$2"; shift 2 ;;
    -h|--help)   usage ;;
    -*)          err "Unknown flag: $1"; usage ;;
    *)
      if [[ -z "$ENV_ARG" ]]; then ENV_ARG="$1"
      elif [[ -z "$WORKER_ARG" ]]; then WORKER_ARG="$1"
      elif [[ -z "$ACTION" ]]; then ACTION="$1"
      else err "Unexpected argument: $1"; usage; fi
      shift ;;
  esac
done

if [[ -z "$ENV_ARG" || -z "$WORKER_ARG" || -z "$ACTION" ]]; then
  err "<env>, <worker-name> and <action> are all required."
  usage
fi
case "$ACTION" in
  claim|release|status) ;;
  *) err "Unknown action: ${ACTION} (expected claim|release|status)"; usage ;;
esac

provision::require_tools kubectl

# --- Load environment (for the node name) ---
ENV_ROOT="$(provision::envs_root)"
ENV_FILE="${ENV_ROOT}/${ENV_ARG}/${WORKER_ARG}/env.properties"
if [[ ! -f "$ENV_FILE" ]]; then
  err "Environment file not found: ${ENV_FILE}"
  exit 1
fi
NODE_NAME="${WORKER_ARG//_/-}"
# EXTERNAL_IP, VLAN_IP, SSH_VIA: how to reach the box for the claim drop-in.
provision::xtrace_off  # the file can hold credentials
# shellcheck source=/dev/null
source "$ENV_FILE"
provision::xtrace_restore

# --- Reach the box (claim and release only) ---
# Same order as join-worker.sh: EXTERNAL_IP, unless SSH_VIA=tailscale, then the Tailscale
# address. BatchMode, so a host that wants a password fails instead of prompting.
SSH_TARGET=""
resolve_ssh() {
  if [[ -z "$SSH_KEY" ]]; then
    SSH_KEY=$(provision::default_ssh_key_base) || { err "No SSH key found (--ssh-key)"; return 1; }
  fi
  SSH_OPTS=(-o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=8 -i "$SSH_KEY")
  local vlan="${VLAN_IP:-}" hosts=() users=() h u
  vlan="${vlan%%/*}"
  [[ "${SSH_VIA:-}" != tailscale && -n "${EXTERNAL_IP:-}" ]] && hosts+=("$EXTERNAL_IP")
  [[ -n "$vlan" ]] && hosts+=("$vlan")
  if [[ ${#hosts[@]} -eq 0 ]]; then
    err "No EXTERNAL_IP or VLAN_IP in ${ENV_FILE}: cannot reach the box to record the claim"
    return 1
  fi
  if [[ -n "$SSH_USER" ]]; then users=("$SSH_USER"); else users=(admin ${USER:+"$USER"} root); fi
  for h in "${hosts[@]}"; do
    for u in "${users[@]}"; do
      if ssh "${SSH_OPTS[@]}" "${u}@${h}" true 2>/dev/null; then
        SSH_TARGET="${u}@${h}"
        return 0
      fi
    done
  done
  err "Cannot reach ${NODE_NAME} over SSH (tried ${hosts[*]:-no address} as ${users[*]}). Use --ssh-user/--ssh-key."
  return 1
}

write_claim_on_box() {
  # The heredoc is the file's content, piped to tee on the box: expanding it here is the point.
  # shellcheck disable=SC2087
  ssh "${SSH_OPTS[@]}" "$SSH_TARGET" \
    "sudo -n install -d -m 755 '$(dirname "$CLAIM_DROPIN")' && sudo -n tee '${CLAIM_DROPIN}' >/dev/null" <<DROPIN
# Managed by infra-skills gpu-local.sh: ${NODE_NAME} is claimed for local GPU work.
# k3s reads this only when the node registers, so a Node deleted and registered again while
# claimed comes back claimed instead of schedulable. 'gpu-local.sh ... release' removes it.
node-label+:
  - "${LABEL_KEY}=localdev"
node-taint+:
  - "${LABEL_KEY}=localdev:NoSchedule"
DROPIN
}

remove_claim_from_box() {
  ssh "${SSH_OPTS[@]}" "$SSH_TARGET" "sudo -n rm -f '${CLAIM_DROPIN}'"
}

# --- Target the env's cluster ---
KUBECONFIG_FILE="$(provision::ensure_kubeconfig "${ENV_ARG}")" || exit 1
export KUBECONFIG="$KUBECONFIG_FILE"

if ! kubectl get node "$NODE_NAME" >/dev/null 2>&1; then
  err "Node ${NODE_NAME} not found in ${ENV_ARG} cluster. Is it joined? (join-worker.sh ${ENV_ARG} ${WORKER_ARG})"
  exit 1
fi

print_status() {
  local unsched mode gpu_alloc ready heartbeat claim_taint
  unsched=$(kubectl get node "$NODE_NAME" -o jsonpath='{.spec.unschedulable}' 2>/dev/null)
  mode=$(kubectl get node "$NODE_NAME" -o jsonpath="{.metadata.labels.${LABEL_KEY}}" 2>/dev/null)
  gpu_alloc=$(kubectl get node "$NODE_NAME" -o jsonpath='{.status.allocatable.nvidia\.com/gpu}' 2>/dev/null)
  ready=$(kubectl get node "$NODE_NAME" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)
  heartbeat=$(kubectl get node "$NODE_NAME" -o jsonpath='{.status.conditions[?(@.type=="Ready")].lastHeartbeatTime}' 2>/dev/null)
  claim_taint=$(kubectl get node "$NODE_NAME" -o jsonpath="{.spec.taints[?(@.key==\"${LABEL_KEY}\")].effect}" 2>/dev/null)
  # Schedulability alone says nothing about a node that stopped reporting: a NotReady node
  # used to show "schedulable=yes" here (INFRA-272).
  if [[ "$ready" == "True" ]]; then
    info "Node ${NODE_NAME}: Ready"
  else
    warn "Node ${NODE_NAME}: NOT Ready (Ready=${ready:-unknown}, last heartbeat ${heartbeat:-never}); what follows is stale"
  fi
  info "  schedulable=$([[ "$unsched" == "true" ]] && echo 'NO (cordoned)' || echo yes)  ${LABEL_KEY}=${mode:-<unset>}${claim_taint:+  taint ${LABEL_KEY}:${claim_taint}}  nvidia.com/gpu alloc=${gpu_alloc:-0}"
  # jsonpath reads a dot as a path separator, so the dots of the annotation prefix must be
  # escaped; unescaped, both lookups return nothing and the claim is never shown.
  local claimed_by claimed_at anno_path="${ANNO_PREFIX//./\\.}"
  claimed_by=$(kubectl get node "$NODE_NAME" -o jsonpath="{.metadata.annotations.${anno_path}/claimed-by}" 2>/dev/null)
  claimed_at=$(kubectl get node "$NODE_NAME" -o jsonpath="{.metadata.annotations.${anno_path}/claimed-at}" 2>/dev/null)
  [[ -n "$claimed_by" ]] && info "  claimed-by=${claimed_by} claimed-at=${claimed_at}"
  info "  non-daemonset pods on node:"
  kubectl get pods -A --field-selector "spec.nodeName=${NODE_NAME}" \
    -o custom-columns='NS:.metadata.namespace,POD:.metadata.name,OWNER:.metadata.ownerReferences[0].kind' 2>/dev/null \
    | awk 'NR==1 || $3!="DaemonSet"' >&2
}

case "$ACTION" in
  status)
    print_status
    exit 0
    ;;

  claim)
    info "Claiming ${NODE_NAME} for local dev work..."
    resolve_ssh || exit 1
    kubectl cordon "$NODE_NAME" >&2
    ok "Cordoned (no new cluster pods will schedule here)"
    if $NO_DRAIN; then
      warn "--no-drain: leaving running pods in place (they keep using the GPU until they finish)"
    else
      info "Evicting cluster pods (daemonsets kept)..."
      if kubectl drain "$NODE_NAME" --ignore-daemonsets --delete-emptydir-data \
           --timeout="${DRAIN_TIMEOUT}s" >&2; then
        ok "Drained — cluster GPU workloads evicted, device-plugin kept running"
      else
        # Not claimed: a pod still on the node may hold the GPU, and labelling now would let
        # local work start next to it — the one thing a claim is for (INFRA-272).
        err "Drain did not complete within ${DRAIN_TIMEOUT}s, so ${NODE_NAME} is NOT claimed (cordoned, not labelled)."
        err "Check: kubectl get pods -A --field-selector spec.nodeName=${NODE_NAME} ; then re-run claim, or release to undo the cordon"
        exit 1
      fi
    fi
    if ! write_claim_on_box; then
      err "Could not write ${CLAIM_DROPIN} on ${SSH_TARGET} (needs passwordless sudo), so ${NODE_NAME} is NOT claimed (cordoned, not labelled)."
      exit 1
    fi
    ok "Claim written on the box (${CLAIM_DROPIN}): a re-registered node comes back claimed"
    kubectl label node "$NODE_NAME" "${LABEL_KEY}=localdev" --overwrite >&2
    kubectl annotate node "$NODE_NAME" \
      "${ANNO_PREFIX}/claimed-by=${USER:-unknown}@$(hostname -s 2>/dev/null || echo host)" \
      "${ANNO_PREFIX}/claimed-at=$(date -u +%Y-%m-%dT%H:%M:%SZ)" --overwrite >&2
    ok "Node ${NODE_NAME} is yours. The GPU is free for local ComfyUI/llama/render work."
    info "Release it when done:  $(basename "$0") ${ENV_ARG} ${WORKER_ARG} release"
    print_status
    ;;

  release)
    info "Releasing ${NODE_NAME} back to the cluster..."
    # A drop-in left behind only errs on the safe side (a later re-registration comes back
    # claimed), so failing to remove it warns instead of blocking the release.
    if resolve_ssh && remove_claim_from_box; then
      ok "Claim removed from the box (${CLAIM_DROPIN})"
    else
      warn "Could not remove ${CLAIM_DROPIN} from the box; until it is gone, a re-registered node comes back claimed."
      warn "On the box: sudo rm -f ${CLAIM_DROPIN}"
    fi
    kubectl uncordon "$NODE_NAME" >&2
    # Present only when the node registered while claimed (the drop-in's taint).
    kubectl taint node "$NODE_NAME" "${LABEL_KEY}:NoSchedule-" >/dev/null 2>&1 || true
    kubectl label node "$NODE_NAME" "${LABEL_KEY}=cluster" --overwrite >&2
    kubectl annotate node "$NODE_NAME" \
      "${ANNO_PREFIX}/claimed-by-" "${ANNO_PREFIX}/claimed-at-" >/dev/null 2>&1 || true
    ok "Node ${NODE_NAME} is back in the cluster GPU pool."
    print_status
    ;;
esac
