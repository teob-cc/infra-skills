#!/usr/bin/env bash
set -euo pipefail

# ============================================================================
# Apply Pomerium Routes
# ============================================================================
# Updates Pomerium routes configuration from environment-specific routes file.
# This script applies routes to an existing Pomerium installation without
# reinstalling the entire Pomerium deployment.
#
# Usage:
#   tools/k3s/apply-pomerium-routes.sh <env-name> [--allow-route-removal] [--force]
#
#   --allow-route-removal   drop live hosts that the routes file does not have
#   --force                 upgrade and restart even when nothing would change
#
# Every apply also brings the release up to the bundled chart: its defaults and
# its image (see "Values mode" below); the live secrets and ingress values stay.
#
# Header values may reference a secret: ${secret:<file>:<key>} is key <key> of the Secret manifest
# envs/<env-name>/secrets.sops/<file>, decrypted with sops for this apply only (see
# provision::pomerium_routes_resolve). An unresolvable reference stops the script before Helm runs
# and before any write or restart. The values are never printed: Helm's output is withheld, and a
# failure is reported in fixed text (provision::pomerium_upgrade).
#
# A run that would change nothing (same rendered release, same live config.yaml after the references
# are resolved, the live Deployment complete and with the release's image, no restart owed from a
# failed run) does not upgrade or restart. When that cannot be found out (a call to Helm or kubectl
# fails), the script stops before any write; --force leaves the comparison out.
#
# Prerequisites:
#   - Pomerium must be installed (via tools/k3s/identity.sh)
#   - Routes file must exist at: envs/<env-name>/pomerium-routes.yaml
# ============================================================================

REPO_ROOT="$(cd "$(dirname "$0")"/../.. && pwd)"
# shellcheck disable=SC1091
source "$REPO_ROOT/tools/provision-common.sh"
# An INT that reaches only this shell while it waits for a command ends the run too (bash ignores it
# otherwise and goes on): nothing more is applied after it.
trap 'exit 130' INT

# --- Argument parsing ---
if [[ -z "${1:-}" ]]; then
  cat >&2 <<EOF
Usage: $0 <env-name> [--allow-route-removal] [--force]

Applies Pomerium routes from envs/<env-name>/pomerium-routes.yaml

Available environments:
EOF
  find "$(provision::envs_root)" -maxdepth 2 -type f -name env.properties -print | \
    sed "s#$(provision::envs_root)/##; s#/env.properties##" | sort || true
  exit 1
fi

if provision::load_env "${1:-}"; then
  shift
else
  echo "ERROR: Environment '$1' not found (envs/$1/env.properties missing)." >&2
  exit 1
fi

ALLOW_ROUTE_REMOVAL=false
FORCE=false
for arg in "$@"; do
  case "$arg" in
    --allow-route-removal) ALLOW_ROUTE_REMOVAL=true ;;
    --force) FORCE=true ;;
    *) echo "Unknown option: $arg" >&2; exit 1 ;;
  esac
done

# --- Validation ---
need() { command -v "$1" >/dev/null 2>&1 || { echo "Missing: $1" >&2; exit 1; }; }
need kubectl
need helm
need jq
need yq

# Validate kubectl context matches environment
if ! provision::validate_kubectl_context; then
  exit 1
fi

# --- Logging helpers ---
log() { echo "[apply-pomerium-routes] $*"; }
info() { echo "[apply-pomerium-routes:info] $*"; }
warn() { echo "[apply-pomerium-routes:warn] $*" >&2; }
err() { echo "[apply-pomerium-routes:error] $*" >&2; }

# --- Configuration ---
NAMESPACE_SSO="${NAMESPACE_SSO:-sso}"

log "Applying Pomerium routes for environment: ${ENV_NAME}"

# Check if Pomerium is installed
live_proxy=$(provision::read_live "Deployment ${NAMESPACE_SSO}/pomerium-proxy" \
  -n "$NAMESPACE_SSO" get deploy pomerium-proxy -o name) || exit 1
if [[ -z "$live_proxy" ]]; then
  err "Pomerium is not installed in namespace: ${NAMESPACE_SSO}"
  err "Please run: tools/k3s/identity.sh ${ENV_NAME}"
  exit 1
fi

# Resolve envs root (sibling infra-envs checkout in the split-repo layout).
envs_root="$(provision::envs_root)"

# Check if routes file exists
env_routes_file="${envs_root}/${ENV_NAME}/pomerium-routes.yaml"
if [[ ! -f "$env_routes_file" ]]; then
  err "Routes file not found: ${env_routes_file}"
  err ""
  err "Create a routes file with the following structure:"
  err "  config:"
  err "    routes:"
  err "      - from: https://example.com"
  err "        to: http://service.namespace.svc.cluster.local"
  err "        policy:"
  err "          - allow:"
  err "              or:"
  err "                - email:"
  err "                    is: user@example.com"
  exit 1
fi

info "Loading Pomerium routes from: ${env_routes_file}"

# Get current Helm release values to preserve configuration
log "Retrieving current Pomerium configuration..."
helm_release="pomerium"

release_status=$(provision::read_helm_release "$NAMESPACE_SSO" "$helm_release") || exit 1
if [[ -z "$release_status" ]]; then
  err "Pomerium Helm release '${helm_release}' not found in namespace: ${NAMESPACE_SSO}"
  err "Please run: tools/k3s/identity.sh ${ENV_NAME}"
  exit 1
fi

# --- Route-drift guard ------------------------------------------------------
# The helm upgrade below replaces config.routes wholesale (last writer wins).
# Applying from a stale envs checkout silently deletes every route committed
# since it was last pulled — an entire app's hostname goes dark with no error.
# Compare live route hosts against the file and refuse to drop any unless
# --allow-route-removal is passed (deliberate removals are rare; pulls aren't).
# Neither list may count as empty when it could not be read. The errors of these commands can quote
# header values, so they are not shown.
if ! live_hosts=$(helm get values "$helm_release" -n "$NAMESPACE_SSO" -o json 2>/dev/null |
     jq -rn 'input | .config.routes // [] | .[].from' 2>/dev/null | sort -u); then
  err "Cannot read the live routes from the Helm release ${helm_release} - nothing applied"
  exit 1
fi
if ! file_hosts=$(yq eval '.config.routes // [] | .[].from' "$env_routes_file" 2>/dev/null | sort -u) ||
   ! image_pin=$(yq eval '.image // ""' "$env_routes_file" 2>/dev/null); then
  err "${env_routes_file} cannot be read or parsed as YAML - nothing applied"
  exit 1
fi
dropped_hosts=$(comm -23 <(echo "$live_hosts") <(echo "$file_hosts") | sed '/^$/d')
if [[ -n "$dropped_hosts" ]]; then
  if [[ "$ALLOW_ROUTE_REMOVAL" == "true" ]]; then
    warn "Removing routes for hosts (per --allow-route-removal):"
    while IFS= read -r h; do warn "  - $h"; done <<< "$dropped_hosts"
  else
    err "Refusing to apply: these hosts have live routes but none in ${env_routes_file}:"
    while IFS= read -r h; do err "  - $h"; done <<< "$dropped_hosts"
    err ""
    err "Most likely the envs checkout is stale — git pull it and retry."
    err "To deliberately remove these hosts' routes, re-run with --allow-route-removal."
    exit 1
  fi
fi

# --- Values mode --------------------------------------------------------------
# --reuse-values carries over the previous release's *chart defaults* as well as
# its user-supplied values, so a chart bump never reaches the cluster through this
# script: hosting kept pomerium v0.26.0 under chart 0.2.0 (image v0.33.1) until the
# tag was forced by hand, and an older Pomerium silently ignores runtimeFlags.mcp.
# --reset-then-reuse-values (Helm >= 3.14) renders the new chart's defaults and
# keeps the live user-supplied values (secrets, ingress, middleware).
#
# The image is the chart's, not the release's: a hand fix (`--set image.tag=...`)
# leaves image.tag among the user-supplied values, where it would pin the release
# for good. So every apply sets image.repository/tag to the chart's own defaults,
# unless the routes file pins them deliberately (image: in pomerium-routes.yaml).
chart_dir="$(provision::chart_path pomerium)"
values_mode=(--reset-then-reuse-values)
if ! helm upgrade --help 2>/dev/null | grep -q -- '--reset-then-reuse-values'; then
  warn "This Helm ($(helm version --short 2>/dev/null)) has no --reset-then-reuse-values (Helm >= 3.14);"
  warn "falling back to --reuse-values: the chart's image is forced, other new chart defaults are not."
  values_mode=(--reuse-values)
fi
image_args=()
if [[ -n "$image_pin" ]]; then
  info "Image pinned by ${env_routes_file#"${envs_root}/"} (image:) - not forcing the chart's"
else
  chart_repo=$(yq eval '.image.repository // ""' "$chart_dir/values.yaml")
  chart_tag=$(yq eval '.image.tag // ""' "$chart_dir/values.yaml")
  [[ -n "$chart_repo" ]] && image_args+=(--set "image.repository=${chart_repo}")
  [[ -n "$chart_tag" ]] && image_args+=(--set "image.tag=${chart_tag}")
fi

if ! image_before=$(kubectl -n "$NAMESPACE_SSO" get deploy pomerium-proxy \
     -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null); then
  err "Cannot read the image of deployment/pomerium-proxy in ${NAMESPACE_SSO} - nothing applied"
  exit 1
fi

helm_upgrade_args=(upgrade "$helm_release" "$chart_dir"
  --namespace "$NAMESPACE_SSO"
  "${values_mode[@]}"
  ${image_args[@]+"${image_args[@]}"}
  --wait --timeout=3m)

# Check, compare and upgrade on one resolved copy of the routes (provision::pomerium_upgrade).
# Nothing to change: no upgrade and, above all, no restart. Otherwise the live Secret says that a
# restart is owed until the one below has finished, so a rerun after a failure restarts again.
log "Updating Pomerium routes via Helm (${values_mode[*]})..."
upgrade_mode=if-changed
[[ "$FORCE" != true ]] || upgrade_mode=always
rc=0
provision::pomerium_upgrade "$upgrade_mode" "$env_routes_file" "$NAMESPACE_SSO" "${helm_upgrade_args[@]}" || rc=$?
case "$rc" in
  0) ;;
  2)
    info "Pomerium already has these routes, settings and image (unchanged) - not upgraded, not restarted"
    info "Use --force to upgrade and restart anyway"
    exit 0 ;;
  *)
    err "The upgrade failed or was not started (see above) - Pomerium not restarted"
    exit 1 ;;
esac

# Only shown: a failed read here must not keep the restart below from running.
image_after=$(kubectl -n "$NAMESPACE_SSO" get deploy pomerium-proxy \
  -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null) || image_after="unknown (could not be read)"
if [[ "$image_before" != "$image_after" ]]; then
  info "Pomerium image: ${image_before:-<none>} -> ${image_after}"
else
  info "Pomerium image: ${image_after} (unchanged)"
fi

# Force restart to pick up config changes (Pomerium doesn't auto-reload)
info "Restarting Pomerium to apply route changes..."
provision::pomerium_restart "$NAMESPACE_SSO" || rc=$?
case "$rc" in
  0) ;;
  1) err "Restarting deployment/pomerium-proxy failed - the next run restarts it again"; exit 1 ;;
  *)
    warn "The restart of deployment/pomerium-proxy is not known to have finished (60 s ran out, or its status could not be read) - routes may not be active yet"
    warn "Check: kubectl -n ${NAMESPACE_SSO} rollout status deployment/pomerium-proxy; the next run of this script restarts it again" ;;
esac

route_count=$(provision::pomerium_route_count "$NAMESPACE_SSO")

if (( rc == 0 )); then info "✓ Pomerium routes applied successfully"
else info "Pomerium routes written; the restart is not confirmed (see the warning above)"; fi
info "  Routes configured: ${route_count}"
info "  Namespace: ${NAMESPACE_SSO}"

log "=== Route application completed for environment: ${ENV_NAME} ==="
