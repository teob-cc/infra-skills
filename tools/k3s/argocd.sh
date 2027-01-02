#!/usr/bin/env bash
set -euo pipefail

# GitOps provisioning script for Kubernetes clusters.
# Provisions Argo CD with Dex SSO integration.
#
# Prerequisites:
#   - identity.sh must have been run first (provides Dex SSO)
#   - cert-manager must be installed
#   - GitHub OAuth App configured in Dex
#
# Usage:
#   tools/k3s/argocd.sh <env-name>
#
# Environment (env.properties or the shell):
#   ARGOCD_CHART_VERSION   argo-cd Helm chart version (default below)
#   ARGOCD_IMAGE_TAG       ArgoCD image tag for every component; empty = the chart's appVersion
#   ARGOCD_IMAGE_DIGEST    digest of that image (sha256:...). A tag set here without a digest is
#                          used by tag alone: the default digest belongs to the default tag
#   ARGOCD_ADMIN_ENABLED   the built-in local `admin` account (default false: Dex SSO only)
#   ARGOCD_FORCE_CONFLICTS true = pass --force-conflicts to a server-side-apply upgrade (Helm 4),
#                          see "argocd-secret and server-side apply" below
#   ARGOCD_ROOT_EXCLUDE    glob of files under envs/<env>/apps the root app skips (default
#                          '*/templates/*'; add directory-type apps, e.g. '{*/templates/*,gpu-status/*}').
#                          Ignored when envs/<env>/argocd/root-app.yaml exists: that file is applied.
#   ARGOCD_NETWORK_POLICIES the chart's own NetworkPolicies for controller, repo server, redis,
#                          notifications, ApplicationSet and commit server (default true). The
#                          chart's argocd-server policy (ingress from anywhere) is never created.

REPO_ROOT="$(cd "$(dirname "$0")"/../.. && pwd)"
# shellcheck disable=SC1091
source "$REPO_ROOT/tools/provision-common.sh"
ENVS_ROOT=$(provision::envs_root)

# --- Parse arguments ---
if [[ -z "${1:-}" ]]; then
  echo "Usage: $0 <env-name>" >&2
  echo "Available environments:" >&2
  find "$(provision::envs_root)" -maxdepth 2 -type f -name env.properties -print | sed "s#$(provision::envs_root)/##; s#/env.properties##" | sort || true
  exit 1
fi

if provision::load_env "${1:-}"; then
  shift
else
  echo "ERROR: Environment '$1' not found (envs/$1/env.properties missing)." >&2
  exit 1
fi

# --- Validation ---
need() { command -v "$1" >/dev/null 2>&1 || { echo "Missing $1" >&2; exit 1; }; }
need kubectl
need helm
need yq

if ! provision::require_tools; then
  exit 1
fi

# Validate kubectl context matches environment
if ! provision::validate_kubectl_context; then
  exit 1
fi

# --- Logging helpers ---
log() { echo "[gitops] $*"; }
info() { echo "[gitops:info] $*"; }
warn() { echo "[gitops:warn] $*" >&2; }
err() { echo "[gitops:error] $*" >&2; }

# --- Config defaults ---
NAMESPACE_ARGOCD="${NAMESPACE_ARGOCD:-argocd}"
NAMESPACE_SSO="${NAMESPACE_SSO:-sso}"

# Version pins (INFRA-274). Chart 10.20.12 ships ArgoCD 3.6.6, so chart, CRDs and image are one
# release. 3.6.6 has the fixes for the 2026-11-24 advisories (3.4.15, 3.5.9 and 3.6.3) and
# renders charts with Helm 4.3.3, which fixes the Helm advisories of 2026-12-06; the 3.5 line
# (3.5.12) still bundles Helm 4.2.1. Upstream supports the three newest minors, so 3.6 until 3.9
# comes out (planned for 2027-08).
# The chart has no digest value, so the digest goes behind the tag (tag@sha256:...). Chart, tag
# and digest move together; the digest is the multi-arch index. Before a move, read the upstream
# upgrade notes of every minor in between (argo-cd docs/operator-manual/upgrading) and the
# changelog in the chart's README. One helm upgrade may cross several minors: the chart carries
# the CRDs.
ARGOCD_CHART_VERSION="${ARGOCD_CHART_VERSION:-10.20.12}"
ARGOCD_NETWORK_POLICIES="${ARGOCD_NETWORK_POLICIES:-true}"
[[ "$ARGOCD_NETWORK_POLICIES" == true || "$ARGOCD_NETWORK_POLICIES" == false ]] || { echo "ARGOCD_NETWORK_POLICIES must be true or false" >&2; exit 1; }
# With a digest the runtime ignores the tag, so a tag from env.properties or the shell must not
# get the default digest: it would name one version and run another.
if [[ -n "${ARGOCD_IMAGE_TAG+x}" && -z "${ARGOCD_IMAGE_DIGEST+x}" ]]; then ARGOCD_IMAGE_DIGEST=""; fi
ARGOCD_IMAGE_TAG="${ARGOCD_IMAGE_TAG-v3.6.6}"
ARGOCD_IMAGE_DIGEST="${ARGOCD_IMAGE_DIGEST-sha256:f9e5538c04b2939ba54b4b880af4eeefd5cd8a87b4c64c8eb7bafb2e7fa057dc}"
# The built-in `admin` account is off: Dex SSO is configured below and the org's admins team
# maps to role:admin, so the script deletes argocd-initial-admin-secret. Break-glass: re-run
# with ARGOCD_ADMIN_ENABLED=true and set a password (see the summary at the end).
ARGOCD_ADMIN_ENABLED="${ARGOCD_ADMIN_ENABLED:-false}"
ARGOCD_FORCE_CONFLICTS="${ARGOCD_FORCE_CONFLICTS:-false}"
ARGOCD_ROOT_EXCLUDE="${ARGOCD_ROOT_EXCLUDE:-*/templates/*}"

# Derive hosts from HOSTNAME if not provided
if [[ -n "${HOSTNAME:-}" ]]; then
  ARGOCD_HOST="${ARGOCD_HOST:-argocd.${HOSTNAME}}"
  DEX_HOST="${DEX_HOST:-dex.${HOSTNAME}}"
  
  info "Service hosts:"
  info "  ARGOCD_HOST=${ARGOCD_HOST}"
  info "  DEX_HOST=${DEX_HOST}"
fi

# Validate required configuration
if [[ -z "${ARGOCD_HOST:-}" ]]; then
  err "ARGOCD_HOST is not set. Set HOSTNAME in env.properties or ARGOCD_HOST explicitly."
  exit 1
fi

if [[ -z "${DEX_HOST:-}" ]]; then
  err "DEX_HOST is not set. Set HOSTNAME in env.properties or DEX_HOST explicitly."
  exit 1
fi

if [[ -z "${EXTERNAL_IP:-}" ]]; then
  err "EXTERNAL_IP is not set in env.properties"
  exit 1
fi

# GitOps repo URL: REPO_URL env var wins; else GITOPS_REPO_URL from env.properties;
# else derived from the environment's GitHub org as https://github.com/<org>/infra-envs.git
if [[ -z "${REPO_URL:-}" ]]; then
  if [[ -n "${GITOPS_REPO_URL:-}" ]]; then
    REPO_URL="$GITOPS_REPO_URL"
  else
    gitops_org=$(provision::yaml_get "$ENVS_ROOT/${ENV_NAME}/secrets.plain/github-oauth-credentials.yaml" .stringData.githubOrg 2>/dev/null || true)
    if [[ -z "${gitops_org}" || "${gitops_org}" == "null" ]]; then
      err "Cannot determine the GitOps repo URL: set GITOPS_REPO_URL in env.properties (or REPO_URL in the environment)."
      exit 1
    fi
    REPO_URL="https://github.com/${gitops_org}/infra-envs.git"
  fi
fi

log "Starting GitOps provisioning for environment: ${ENV_NAME}"

# ============================================================================
# Phase 0: Prerequisites Validation
# ============================================================================

validate_prerequisites() {
  log "=== Phase 0: Prerequisites Validation ==="
  
  local validation_failed=false
  
  # Check if Dex is deployed
  info "Checking Dex SSO..."
  if ! kubectl get ns "$NAMESPACE_SSO" >/dev/null 2>&1; then
    err "Namespace ${NAMESPACE_SSO} not found. Run identity.sh first."
    validation_failed=true
  elif ! kubectl -n "$NAMESPACE_SSO" get deploy dex >/dev/null 2>&1; then
    err "Dex deployment not found in ${NAMESPACE_SSO}. Run identity.sh first."
    validation_failed=true
  else
    # The Deployment says when it is ready; that needs no pod label and holds for any replica count
    # but zero.
    if provision::deployment_ready "$NAMESPACE_SSO" dex 60s; then
      info "  ✓ Dex is running and ready"
    else
      warn "  ⚠ Dex is deployed but not ready (kubectl -n ${NAMESPACE_SSO} get pods -l app.kubernetes.io/name=dex)"
    fi
  fi
  
  # Check if Dex ConfigMap exists (required for client registration)
  info "Checking Dex configuration..."
  if kubectl -n "$NAMESPACE_SSO" get configmap dex-config >/dev/null 2>&1; then
    info "  ✓ Dex ConfigMap 'dex-config' exists"
  else
    err "  ✗ Dex ConfigMap 'dex-config' not found in ${NAMESPACE_SSO}."
    err "     This is required for Dex client registration. Run identity.sh first."
    validation_failed=true
  fi
  
  # Check cert-manager
  info "Checking cert-manager..."
  if kubectl get clusterissuer letsencrypt-prod >/dev/null 2>&1; then
    info "  ✓ ClusterIssuer 'letsencrypt-prod' exists"
  else
    warn "  ⚠ ClusterIssuer 'letsencrypt-prod' not found. TLS certificates may not be issued."
  fi
  
  if [[ "$validation_failed" == "true" ]]; then
    err ""
    err "Prerequisites validation failed. Please run identity.sh first:"
    err "  tools/k3s/identity.sh ${ENV_NAME}"
    exit 1
  fi
  
  info "✓ All prerequisites validated"
}

validate_prerequisites

# ============================================================================
# Phase 1: DNS Management
# ============================================================================

ensure_dns_records() {
  log "=== Phase 1: DNS Management ==="
  
  if ! provision::cloudflare_read_token 2>/dev/null; then
    warn "Cloudflare API token not found. Skipping DNS record creation."
    warn "DNS records must be created manually or via other means."
    return 0
  fi
  
  # Check for wildcard DNS record
  if [[ -n "${HOSTNAME:-}" ]] && provision::cloudflare_check_wildcard "$HOSTNAME"; then
    info "Wildcard DNS record found: ${WILDCARD_PATTERN} -> ${WILDCARD_IP}"
    info "Wildcard DNS covers Argo CD - skipping individual record creation"
  else
    # Create DNS record for Argo CD
    if [[ -n "${ARGOCD_HOST:-}" ]]; then
      provision::cloudflare_ensure_dns_record "$ARGOCD_HOST" "$EXTERNAL_IP" || \
        warn "Failed to create DNS record for $ARGOCD_HOST"
    fi
  fi
  
  info "✓ DNS records ensured"
}

ensure_dns_records

# ============================================================================
# Phase 2: Register Dex Client for Argo CD
# ============================================================================

register_dex_client() {
  log "=== Phase 2: Register Dex Client for Argo CD ==="
  
  # Register Argo CD as a Dex client
  local redirect_uris="https://${ARGOCD_HOST}/api/dex/callback,https://${ARGOCD_HOST}/auth/callback"
  local dex_client_secret
  
  # bash -x would print the assignments
  provision::xtrace_off
  dex_client_secret=$(provision::dex_register_client "argocd" "Argo CD" "$redirect_uris" "$NAMESPACE_SSO") || {
    err "Failed to register Dex client for Argo CD"
    exit 1
  }
  
  # Export for use in Argo CD configuration
  export DEX_CLIENT_SECRET="$dex_client_secret"
  provision::xtrace_restore
  
  info "✓ Dex client registered for Argo CD"
  info "  Redirect URIs: ${redirect_uris}"
}

register_dex_client

# ============================================================================
# Phase 3: GitHub Credentials
# ============================================================================

# Apply the Secret that COMMAND prints, when COMMAND succeeds: one that failed can have printed all of
# it, or half. kubectl's message is not shown: it can quote the Secret.
apply_secret() { # NAME COMMAND...
  provision::without_xtrace _apply_secret "$@"
}
_apply_secret() {
  local manifest answer rc=0
  manifest=$(set -o pipefail; "${@:2}") && [[ -n "$manifest" ]] || {
    err "Could not make the manifest for Secret ${NAMESPACE_ARGOCD}/$1 - not applied"
    return 1
  }
  answer=$(printf '%s\n' "$manifest" | kubectl apply -f - 2>&1) || rc=$?
  [[ $rc == 0 ]] || { provision::_secret_write_error "Secret '$1'" "$NAMESPACE_ARGOCD" "$rc" "$answer"; return 1; }
}

apply_github_credentials() {
  log "=== Phase 3: GitHub Credentials ==="
  
  local github_app_file="$ENVS_ROOT/shared/secrets.plain/github-app-credentials.yaml"
  local github_oauth_file="$ENVS_ROOT/${ENV_NAME}/secrets.plain/github-oauth-credentials.yaml"
  
  # Validate files exist
  if [[ ! -f "$github_app_file" ]]; then
    err "GitHub App credentials file not found: $github_app_file"
    exit 1
  fi
  
  if [[ ! -f "$github_oauth_file" ]]; then
    err "GitHub OAuth credentials file not found: $github_oauth_file"
    exit 1
  fi
  
  # Create namespace
  kubectl get ns "$NAMESPACE_ARGOCD" >/dev/null 2>&1 || kubectl create ns "$NAMESPACE_ARGOCD"
  
  # Apply GitHub App credentials (for Argo CD repo access)
  info "Applying GitHub App credentials to ${NAMESPACE_ARGOCD}..."
  apply_secret github-app-credentials \
    yq eval ".metadata.namespace = \"$NAMESPACE_ARGOCD\" | .metadata.name = \"github-app-credentials\"" "$github_app_file" || {
    err "Failed to apply github-app-credentials to namespace $NAMESPACE_ARGOCD"
    exit 1
  }
  
  # Apply GitHub OAuth credentials (for Dex SSO - already in argocd namespace from identity.sh)
  info "Verifying GitHub OAuth credentials in ${NAMESPACE_ARGOCD}..."
  local live_oauth
  live_oauth=$(provision::read_live "Secret ${NAMESPACE_ARGOCD}/github-oauth-credentials" \
    -n "$NAMESPACE_ARGOCD" get secret github-oauth-credentials -o name) || exit 1
  if [[ -z "$live_oauth" ]]; then
    info "Applying GitHub OAuth credentials to ${NAMESPACE_ARGOCD}..."
    apply_secret github-oauth-credentials \
      yq eval ".metadata.namespace = \"$NAMESPACE_ARGOCD\" | .metadata.name = \"github-oauth-credentials\"" "$github_oauth_file" || {
      err "Failed to apply github-oauth-credentials to namespace $NAMESPACE_ARGOCD"
      exit 1
    }
  else
    info "  ✓ GitHub OAuth credentials already exist in ${NAMESPACE_ARGOCD}"
  fi
  
  info "✓ GitHub credentials applied"
}

apply_github_credentials

# ============================================================================
# Phase 4: Argo CD Provisioning
# ============================================================================

# Exports ARGOCD_WEBHOOK_SECRET: the one argocd-secret holds, a new one only when the API server says
# that there is no argocd-secret. After a failed read, or without the key in it, the run stops: GitHub
# signs with the secret it was given.
read_webhook_secret() {
  local live
  live=$(provision::_read_secret "$NAMESPACE_ARGOCD" argocd-secret webhook.github.secret) || return 1
  if [[ -n "$live" ]]; then
    ARGOCD_WEBHOOK_SECRET=$(printf '%s' "$live" | jq -j '."webhook.github.secret"') || return 1
    info "Using existing GitHub webhook secret"
  else
    ARGOCD_WEBHOOK_SECRET=$(openssl rand -hex 20) && [[ -n "$ARGOCD_WEBHOOK_SECRET" ]] || {
      err "Could not generate a GitHub webhook secret"
      return 1
    }
    info "Generated new GitHub webhook secret"
  fi
  export ARGOCD_WEBHOOK_SECRET
}

provision_argocd() {
  log "=== Phase 4: Argo CD Provisioning ==="
  
  # Add Helm repo
  if ! helm repo list 2>/dev/null | grep -q "argo-cd"; then
    info "Adding Argo CD Helm repository..."
    helm repo add argo-cd https://argoproj.github.io/argo-helm
  fi
  helm repo update argo-cd
  
  # Load GitHub OAuth config
  local oauth_file="$ENVS_ROOT/${ENV_NAME}/secrets.plain/github-oauth-credentials.yaml"
  local github_org
  github_org=$(provision::yaml_get "$oauth_file" .stringData.githubOrg)
  
  if [[ -z "$github_org" ]]; then
    err "GitHub organization not found in github-oauth-credentials.yaml"
    exit 1
  fi
  
  # Get Dex issuer URL
  local dex_issuer="https://${DEX_HOST}"
  
  # Use Dex client secret from registration phase
  if ! provision::is_set DEX_CLIENT_SECRET; then
    err "DEX_CLIENT_SECRET not set. Dex client registration may have failed."
    exit 1
  fi
  
  # Generate or retrieve webhook secret for GitHub
  provision::without_xtrace read_webhook_secret || exit 1
  
  info "Configuring Argo CD with Dex SSO..."
  info "  Dex issuer: ${dex_issuer}"
  info "  GitHub org: ${github_org}"

  # Switching the admin account off leaves Dex as the only way in, so not while Dex does not
  # answer as this issuer: the account stays on for this run (and argocd-initial-admin-secret
  # stays), and a re-run once Dex is up switches it off.
  if [[ "$ARGOCD_ADMIN_ENABLED" != "true" ]] && \
     ! curl -fsS --max-time 15 "${dex_issuer}/.well-known/openid-configuration" 2>/dev/null \
       | jq -e --arg i "$dex_issuer" '.issuer == $i' >/dev/null 2>&1; then
    warn "Dex does not answer as ${dex_issuer} - keeping the built-in admin account ON for this run."
    warn "  Fix Dex (tools/k3s/identity.sh ${ENV_NAME}), then re-run this script to switch it off."
    ARGOCD_ADMIN_ENABLED=true
  fi

  # Render Helm values. They carry the Dex client secret and the webhook secret, so the file
  # is private to this user and removed on exit.
  local values_file
  values_file=$(umask 077; mktemp -t argocd-values-XXXX.yaml)
  # shellcheck disable=SC2064  # expand now: values_file is local to this function
  trap "rm -f '$values_file'" EXIT

  # argocd-secret and server-side apply. Helm 4 applies releases server-side (SSA), and a
  # field another manager wrote is a conflict for it unless Helm applies the same value.
  # Earlier versions of this script set oidc.default.clientSecret and webhook.github.secret
  # with `kubectl patch` after the install (field manager kubectl-patch); a release whose
  # values carried a different webhook secret then failed to upgrade with a conflict on
  # argocd-secret. Helm now owns both fields through the values below (configs.secret), fed
  # with the values argocd-secret already holds, so a re-run applies them unchanged and does
  # not conflict. If an upgrade still stops on a conflict (a value was changed by hand), check
  # the value in argocd-secret is the one wanted and re-run with ARGOCD_FORCE_CONFLICTS=true:
  # Helm takes the fields over (--force-conflicts).
  #
  # global.image.tag is always written, also when it is empty (the chart then takes its
  # appVersion): an upgrade reuses the release's stored values, so a tag left out here would be
  # the one an earlier run stored, and an old image would run under the new chart.
  local image_ref="$ARGOCD_IMAGE_TAG"
  [[ -n "$ARGOCD_IMAGE_TAG" && -n "$ARGOCD_IMAGE_DIGEST" ]] && image_ref+="@${ARGOCD_IMAGE_DIGEST}"
  # The two secrets as JSON strings, which YAML reads as they are. jq takes them from the environment,
  # so they are in no argument; bash -x would print the assignments. Not inside the text below: a
  # substitution that fails there does not stop the run.
  local webhook_json client_json
  provision::xtrace_off
  # shellcheck disable=SC2015  # not if-then-else: any step that fails ends in the error
  webhook_json=$(jq -n 'env.ARGOCD_WEBHOOK_SECRET') && client_json=$(jq -n 'env.DEX_CLIENT_SECRET') || {
    err "Could not encode the client secret and the webhook secret for the Helm values; Argo CD was not touched"
    exit 1
  }
  provision::xtrace_restore
  {
    # NetworkPolicies (INFRA-214). Chart 10.x turns global.networkPolicy.create on by default,
    # and its argocd-server policy is always `ingress: [{}]`: it admits every source, past the
    # default deny of network-policies.sh and past Pomerium, so any pod or node of the cluster
    # could reach argocd-server:8080 directly. Each component's template creates its
    # policy when its own flag OR the global one is set, so the global flag stays off, every
    # component except the server gets its own policy back (ARGOCD_NETWORK_POLICIES), and
    # argocd-server is left to network-policies.sh (same namespace, Traefik, Pomerium,
    # Prometheus). The same keys exist in chart 9.x, where all of them default to off.
    cat <<YAML
global:
  domain: ${ARGOCD_HOST}
  networkPolicy:
    create: false
    defaultDenyIngress: false
  image:
    tag: "${image_ref}"
configs:
  params:
    server.insecure: true
  secret:
    githubSecret: ${webhook_json}
    extra:
      oidc.default.clientSecret: ${client_json}
  cm:
    url: https://${ARGOCD_HOST}
    admin.enabled: "${ARGOCD_ADMIN_ENABLED}"

    # Reconciliation cadence (ARGOCD_RECONCILIATION_TIMEOUT, default 60s; upstream is 180s).
    # With Pomerium in front of ArgoCD the GitHub push webhook cannot reach /api/webhook,
    # so polling is how pushes get deployed: a change lands within about a minute. 10s
    # bought little and polled Git and regenerated manifests six times as often.
    timeout.reconciliation: ${ARGOCD_RECONCILIATION_TIMEOUT:-60s}

    # OIDC configuration pointing to external Dex
    oidc.config: |
      name: Dex
      issuer: ${dex_issuer}
      clientID: argocd
      clientSecret: \$oidc.default.clientSecret
      requestedScopes:
        - openid
        - profile
        - email
        - groups
      requestedIDTokenClaims:
        groups:
          essential: true
  
  rbac:
    policy.default: ''
    policy.csv: |
      # Grant admin role to GitHub organization admins
      g, ${github_org}:admins, role:admin
      
      # Admin role has full access to everything
      p, role:admin, applications, *, */*, allow
      p, role:admin, clusters, *, *, allow
      p, role:admin, repositories, *, *, allow
      p, role:admin, projects, *, *, allow
      p, role:admin, accounts, *, *, allow
      p, role:admin, certificates, *, *, allow
      p, role:admin, gpgkeys, *, *, allow
      p, role:admin, logs, *, *, allow
      p, role:admin, exec, *, *, allow
      
      # Readonly role - can view everything but not modify
      p, role:readonly, applications, get, */*, allow
      p, role:readonly, applications, list, */*, allow
      p, role:readonly, clusters, get, *, allow
      p, role:readonly, clusters, list, *, allow
      p, role:readonly, repositories, get, *, allow
      p, role:readonly, repositories, list, *, allow
      p, role:readonly, projects, get, *, allow
      p, role:readonly, projects, list, *, allow
      p, role:readonly, logs, get, */*, allow
      
      # Grant readonly role to all authenticated users from the org
      g, ${github_org}:*, role:readonly

repoServer:
  networkPolicy:
    create: ${ARGOCD_NETWORK_POLICIES}
  env:
    - name: ARGOCD_GIT_USE_SSH_AGENT
      value: "false"
    - name: GIT_SSH_COMMAND
      value: "ssh -o IdentityAgent=none -o IdentitiesOnly=yes"

# Disable embedded Dex (we use external Dex from identity.sh)
dex:
  enabled: false

controller:
  networkPolicy:
    create: ${ARGOCD_NETWORK_POLICIES}
redis:
  networkPolicy:
    create: ${ARGOCD_NETWORK_POLICIES}
notifications:
  networkPolicy:
    create: ${ARGOCD_NETWORK_POLICIES}
applicationSet:
  networkPolicy:
    create: ${ARGOCD_NETWORK_POLICIES}
commitServer:
  networkPolicy:
    create: ${ARGOCD_NETWORK_POLICIES}

server:
  # The chart's argocd-server policy admits ingress from anywhere; never create it (see global).
  networkPolicy:
    create: false
  service:
    type: ClusterIP
  # No direct ingress: argocd-server is reached via Pomerium (SSO / GitHub-team gate).
  # The Pomerium ingress for ${ARGOCD_HOST} is created below (in the sso namespace);
  # the Pomerium route lives in envs/<env>/pomerium-routes.yaml. argocd-server runs with
  # server.insecure=true (plain HTTP on :8080), so Pomerium proxies to it over HTTP.
  ingress:
    enabled: false
YAML
  } > "$values_file"
  if ! yq -e '(.configs.secret.githubSecret == strenv(ARGOCD_WEBHOOK_SECRET)) and
      (.configs.secret.extra."oidc.default.clientSecret" == strenv(DEX_CLIENT_SECRET))' "$values_file" >/dev/null 2>&1; then
    err "The Helm values do not hold the client secret and the webhook secret as they are; Argo CD was not touched"
    exit 1
  fi

  local helm_args=(--namespace "$NAMESPACE_ARGOCD" --version "$ARGOCD_CHART_VERSION" --wait --timeout 10m)
  # Helm refuses --force-conflicts for a release it applies client-side, which is what it does by
  # default for one installed with Helm 3; --server-side=true moves such a release over.
  [[ "$ARGOCD_FORCE_CONFLICTS" == "true" ]] && helm_args+=(--server-side=true --force-conflicts)
  info "  Chart argo-cd ${ARGOCD_CHART_VERSION}, image ${image_ref:-<chart appVersion>}, admin account enabled: ${ARGOCD_ADMIN_ENABLED}"

  # Check if Argo CD is already installed to avoid updating ingress
  local live_release
  live_release=$(provision::read_helm_release "$NAMESPACE_ARGOCD" argocd) || exit 1
  if [[ -n "$live_release" ]]; then
    # --reuse-values also carries the old chart's *defaults*, so an upgrade across chart versions
    # renders the new templates with values the old chart never had and fails (9.4.2 -> 9.4.15:
    # "deepCopy .Values.global.statefulsetLabels ... zero Value"). --reset-then-reuse-values
    # (Helm >= 3.14) takes the new chart's defaults and keeps the release's user-supplied values.
    local values_mode=(--reset-then-reuse-values)
    if ! helm upgrade --help 2>/dev/null | grep -q -- '--reset-then-reuse-values'; then
      warn "This Helm ($(helm version --short 2>/dev/null)) has no --reset-then-reuse-values (Helm >= 3.14);"
      warn "falling back to --reuse-values, which fails when the chart version changes."
      values_mode=(--reuse-values)
    fi
    info "Argo CD already installed - upgrading (release values reused, script values on top)..."
    # Helm's output is not shown: the values hold the webhook secret and the key of the Dex client.
    if ! provision::_helm_quiet upgrade --install argocd argo-cd/argo-cd "${helm_args[@]}" "${values_mode[@]}" -f "$values_file"; then
      err "helm upgrade of argocd failed. A 'conflict' (argocd-secret, argocd-cm, a CRD, ...) means a"
      err "field Helm sets was changed by another manager (kubectl patch/edit); see the comment above"
      err "the values in this script, then re-run with ARGOCD_FORCE_CONFLICTS=true."
      err "'invalid ownership metadata' means an object the chart now creates exists already and was"
      err "made by hand: check it, delete it and re-run."
      exit 1
    fi
  else
    info "Installing Argo CD via Helm..."
    provision::_helm_quiet upgrade --install argocd argo-cd/argo-cd "${helm_args[@]}" --create-namespace -f "$values_file" || {
      err "Argo CD could not be installed (see above)"
      exit 1
    }
  fi
  rm -f "$values_file"
  trap - EXIT

  if [[ "$ARGOCD_ADMIN_ENABLED" != "true" ]]; then
    # The initial admin password is useless with the account off; don't leave it lying around.
    kubectl -n "$NAMESPACE_ARGOCD" delete secret argocd-initial-admin-secret --ignore-not-found >/dev/null
    info "  ✓ Built-in admin account disabled (Dex SSO only); argocd-initial-admin-secret removed"
  fi
  
  # Pomerium ingress for the Argo CD UI/API (argocd-server has no direct ingress).
  # Pomerium gates access (GitHub team via Dex); ArgoCD's own Dex SSO + RBAC applies behind it.
  # The matching Pomerium route is in envs/<env>/pomerium-routes.yaml (apply-pomerium-routes.sh).
  info "Creating Pomerium ingress for ${ARGOCD_HOST} ..."
  kubectl apply -f - <<YAML
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: argocd-pomerium
  namespace: sso
  annotations:
    cert-manager.io/cluster-issuer: ${CLUSTER_ISSUER:-letsencrypt-prod}
    cert-manager.io/common-name: ${ARGOCD_HOST}
spec:
  ingressClassName: ${INGRESS_CLASS:-traefik}
  rules:
    - host: ${ARGOCD_HOST}
      http:
        paths:
          - backend:
              service:
                name: pomerium-proxy
                port:
                  number: 80
            path: /
            pathType: Prefix
  tls:
    - hosts:
        - ${ARGOCD_HOST}
      secretName: argocd-pomerium-tls
YAML

  # Register the matching Pomerium route. The ingress above only terminates TLS and hands the
  # host to Pomerium; without a route Pomerium answers 404 for argocd.<HOSTNAME>. Same helper
  # the database scripts use: it edits envs/<env>/pomerium-routes.yaml and reloads Pomerium.
  if provision::pomerium_routes_add "https://${ARGOCD_HOST}" \
       "http://argocd-server.${NAMESPACE_ARGOCD}.svc.cluster.local:80" "${NAMESPACE_SSO}" true true true; then
    info "Pomerium route ensured: https://${ARGOCD_HOST} -> argocd-server"
  else
    warn "Failed to ensure Pomerium route for https://${ARGOCD_HOST}; add it to envs/<env>/pomerium-routes.yaml and run tools/k3s/apply-pomerium-routes.sh"
  fi
  # Remove a leftover direct argocd-server ingress from older installs (now disabled in Helm values).
  kubectl -n "$NAMESPACE_ARGOCD" delete ingress argocd-server --ignore-not-found

  # The Dex client secret and the webhook secret are in argocd-secret through the Helm values
  # (configs.secret) - no kubectl patch, which is what made upgrades conflict under SSA.

  # Restart Argo CD server to pick up OIDC configuration
  info "Restarting Argo CD server to apply OIDC configuration..."
  kubectl -n "$NAMESPACE_ARGOCD" rollout restart deployment/argocd-server
  
  info "Waiting for Argo CD components to be ready..."
  kubectl -n "$NAMESPACE_ARGOCD" rollout status deploy/argocd-server --timeout=600s || true
  kubectl -n "$NAMESPACE_ARGOCD" rollout status deploy/argocd-repo-server --timeout=600s || true
  kubectl -n "$NAMESPACE_ARGOCD" rollout status deploy/argocd-applicationset-controller --timeout=600s || true
  
  info "✓ Argo CD provisioned successfully"
}

provision_argocd

# ============================================================================
# Phase 5: Configure Argo CD Resources
# ============================================================================

# The repository credential of the envs repo, from the GitHub App file. The private key stays in pipes: no
# variable, no argument, no here-document.
repo_credential() { # APP_FILE REPO_URL
  yq -o=json '.stringData' "$1" | jq --arg ns "$NAMESPACE_ARGOCD" --arg url "$2" '{
    apiVersion: "v1", kind: "Secret",
    metadata: {name: "repo-argocd-infra", namespace: $ns,
               labels: {"argocd.argoproj.io/secret-type": "repository"}},
    stringData: {type: "git", url: $url,
                 githubAppID: (.githubAppID | tostring),
                 githubAppInstallationID: (.githubAppInstallationID | tostring),
                 githubAppPrivateKey: (.githubAppPrivateKey | sub("\n+$"; "") + "\n")}
  }'
}

configure_argocd_resources() {
  log "=== Phase 5: Configure Argo CD Resources ==="
  
  local repo_url="${REPO_URL}"
  
  # Create AppProject for environment
  info "Creating AppProject for ${ENV_NAME}..."
  kubectl apply -f - <<YAML
apiVersion: argoproj.io/v1alpha1
kind: AppProject
metadata:
  name: ${ENV_NAME}
  namespace: ${NAMESPACE_ARGOCD}
spec:
  description: ArgoCD project for ${ENV_NAME} environment
  sourceRepos:
    - '*'
  destinations:
    - namespace: '*'
      server: '*'
  clusterResourceWhitelist:
    - group: '*'
      kind: '*'
YAML
  
  info "✓ AppProject '${ENV_NAME}' created"
  
  # Configure repository credentials using GitHub App
  info "Configuring repository credentials..."
  local app_file="$ENVS_ROOT/shared/secrets.plain/github-app-credentials.yaml"
  
  if [[ ! -f "$app_file" ]]; then
    warn "GitHub App credentials file not found: $app_file"
    warn "Repository credentials not configured - you'll need to add them manually"
  else
    local complete
    complete=$(yq -o=json '.stringData // {}' "$app_file" |
      jq '[.githubAppID, .githubAppInstallationID, .githubAppPrivateKey] | all((. // "") != "")') || {
      err "Could not read $app_file"
      exit 1
    }
    if [[ "$complete" == true ]]; then
      apply_secret repo-argocd-infra repo_credential "$app_file" "$repo_url" || {
        err "Repository credentials not configured"
        exit 1
      }
      info "✓ Repository credentials configured for ${repo_url}"
    else
      warn "GitHub App credentials incomplete in github-app-credentials.yaml"
      warn "Repository credentials not configured"
    fi
  fi
  
  # Credential for the app charts in Harbor (oci://harbor.<HOSTNAME>/library/charts), needed
  # once harbor.sh has made the library project private. From harbor.sh's pull-only robot.
  local charts_rc=0
  provision::argocd_harbor_charts_repo "harbor.${HOSTNAME}" "$NAMESPACE_ARGOCD" || charts_rc=$?
  case "$charts_rc" in
    0) info "✓ Repository credential repo-harbor-charts (harbor.${HOSTNAME}/library/charts)" ;;
    2) warn "No harbor/harbor-node-pull secret yet - repo-harbor-charts not created; run tools/k3s/harbor.sh ${ENV_NAME}" ;;
    *) err "Repository credential repo-harbor-charts not written (see above)"; exit 1 ;;
  esac

  # Create root application (apps-of-apps pattern).
  # The root renders envs/<env>/apps recursively: the <app>-app.yaml Applications plus plain
  # manifests no other Application renders (chart-root files such as <app>/pomerium-ingress.yaml;
  # Helm renders only templates/). It must NOT read a chart's templates/ as plain YAML: those
  # objects belong to the chart's own Application, and reading them here double-claims them
  # (SharedResourceWarning; with prune on both apps, either one can delete them) and puts
  # namespace-less copies into the argocd namespace. ArgoCD matches the exclude glob against the
  # path relative to apps/ with no separators, so '*' crosses '/'.
  # An env repo can own the definition: envs/<env>/argocd/root-app.yaml is applied as-is when it
  # exists (keep it outside apps/ so the root cannot prune itself).
  local root_app_file="$ENVS_ROOT/${ENV_NAME}/argocd/root-app.yaml"
  if [[ -f "$root_app_file" ]]; then
    info "Applying root application from ${root_app_file}..."
    kubectl apply -f "$root_app_file"
    info "✓ Root application applied from the env repo"
    return 0
  fi
  info "Creating root application for ${ENV_NAME} (exclude: ${ARGOCD_ROOT_EXCLUDE})..."
  kubectl apply -f - <<YAML
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: ${ENV_NAME}-root
  namespace: ${NAMESPACE_ARGOCD}
spec:
  project: ${ENV_NAME}
  source:
    repoURL: ${repo_url}
    targetRevision: HEAD
    path: envs/${ENV_NAME}/apps
    directory:
      recurse: true
      exclude: '${ARGOCD_ROOT_EXCLUDE}'
  destination:
    server: https://kubernetes.default.svc
    namespace: ${NAMESPACE_ARGOCD}
  syncPolicy:
    automated:
      prune: true
      selfHeal: false
    syncOptions:
      - CreateNamespace=true
YAML
  
  info "✓ Root application '${ENV_NAME}-root' created"
  info "  Repository: ${repo_url}"
  info "  Path: envs/${ENV_NAME}/apps"
}

configure_argocd_resources

# ============================================================================
# Phase 6: Validation
# ============================================================================

# The client secret Argo CD logs in with is the one the live Dex configuration has, compared in base64
# to the byte. Returns 1 when it is not, 2 when one of them could not be read. Call it through
# provision::without_xtrace.
# shellcheck disable=SC2329  # invoked through provision::without_xtrace
oidc_secret_matches_dex() {
  local ours dex
  ours=$(kubectl -n "$NAMESPACE_ARGOCD" get secret argocd-secret --ignore-not-found -o jsonpath='{.data.oidc\.default\.clientSecret}') || return 2
  dex=$(provision::dex_client_secret_b64 argocd "$NAMESPACE_SSO") || { [[ $? == 4 ]] && return 1; return 2; }
  [[ -n "$ours" && "$ours" == "$dex" ]]
}

validate_deployment() {
  log "=== Phase 6: Validation ==="
  
  local validation_failed=false
  
  # Validate Argo CD pods
  info "Validating Argo CD deployment..."
  
  # A bounded wait on the rollout, not one look at the pods: the server was restarted above, and
  # while the old pod terminates (or with more than one replica) the pod list holds several
  # Ready conditions.
  if provision::deployment_ready "$NAMESPACE_ARGOCD" argocd-server 120s; then
    info "  ✓ Argo CD server is ready"
  else
    warn "  ✗ Argo CD server not ready: no finished rollout within 120s, or no available replica (kubectl -n ${NAMESPACE_ARGOCD} get pods -l app.kubernetes.io/name=argocd-server)"
    validation_failed=true
  fi
  
  # Check Argo CD service
  if kubectl -n "$NAMESPACE_ARGOCD" get svc argocd-server >/dev/null 2>&1; then
    info "  ✓ Argo CD server service exists"
  else
    warn "  ✗ Argo CD server service not found"
    validation_failed=true
  fi
  
  # Check Argo CD Pomerium ingress (argocd-server has no direct ingress; it's behind Pomerium)
  if kubectl -n sso get ingress argocd-pomerium >/dev/null 2>&1; then
    info "  ✓ Argo CD Pomerium ingress exists"
  else
    warn "  ✗ Argo CD Pomerium ingress not found (sso/argocd-pomerium)"
    validation_failed=true
  fi
  
  # Check OIDC configuration
  info "Validating OIDC configuration..."
  
  local oidc_rc=0
  provision::without_xtrace oidc_secret_matches_dex || oidc_rc=$?
  case "$oidc_rc" in
    0) info "  ✓ OIDC client secret configured, the same as in Dex" ;;
    1) warn "  ✗ argocd-secret (oidc.default.clientSecret) does not hold the secret of Dex's client 'argocd': SSO login fails" ;;
    *) warn "  ✗ Could not compare argocd-secret (oidc.default.clientSecret) with the secret of Dex's client 'argocd' (see the message above); re-run" ;;
  esac
  [[ "$oidc_rc" == 0 ]] || validation_failed=true
  
  # Test Argo CD endpoint
  if [[ -n "${ARGOCD_HOST:-}" ]]; then
    info "Testing Argo CD endpoint..."
    
    # Check if TLS certificate is ready (on the Pomerium ingress, in the sso namespace)
    local cert_ready=false
    if kubectl -n sso get certificate argocd-pomerium-tls >/dev/null 2>&1; then
      local cert_status
      cert_status=$(kubectl -n sso get certificate argocd-pomerium-tls -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo "Unknown")
      
      if [[ "$cert_status" == "True" ]]; then
        info "  ✓ TLS certificate ready"
        cert_ready=true
      else
        warn "  ⚠ TLS certificate not ready yet (status: ${cert_status})"
      fi
    fi
    
    # Test endpoint (with retry)
    local max_attempts=5
    local attempt=0
    local endpoint_ok=false
    
    while [[ $attempt -lt $max_attempts ]]; do
      if curl -sSf -k --max-time 10 "https://${ARGOCD_HOST}" >/dev/null 2>&1; then
        info "  ✓ Argo CD endpoint responding"
        endpoint_ok=true
        break
      fi
      
      attempt=$((attempt + 1))
      if [[ $attempt -lt $max_attempts ]]; then
        sleep 5
      fi
    done
    
    if [[ "$endpoint_ok" != "true" ]]; then
      warn "  ⚠ Argo CD endpoint not responding after ${max_attempts} attempts"
      warn "    URL: https://${ARGOCD_HOST}"
      warn "    This may be normal if DNS/certificate is still propagating"
    fi
  fi
  
  # Summary
  if [[ "$validation_failed" == "true" ]]; then
    warn ""
    warn "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    warn "  Some validations failed"
    warn "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    warn ""
    warn "Some components may need additional time to become ready."
    warn "Run the following commands to check status:"
    warn ""
    warn "  kubectl -n ${NAMESPACE_ARGOCD} get pods"
    warn "  kubectl -n ${NAMESPACE_ARGOCD} get ingress"
    warn "  kubectl -n ${NAMESPACE_ARGOCD} get certificate"
    warn "  curl -k https://${ARGOCD_HOST}"
    warn ""
    return 1
  elif ! provision::deployment_ready "$NAMESPACE_SSO" dex 10s; then
    # Registering the client can have restarted Dex. Not an error of Argo CD; said again in the last lines.
    DEX_READY=false
    warn "  ⚠ Argo CD passed its validations, but Dex is not ready"
  else
    info "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    info "  ✓ All validations passed"
    info "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    return 0
  fi
}

DEX_READY=true
validate_deployment

# ============================================================================
# Summary
# ============================================================================

log "=== GitOps provisioning completed for environment: ${ENV_NAME} ==="
info ""
info "Services provisioned:"
info "  ✓ Argo CD (namespace: ${NAMESPACE_ARGOCD})"
info ""
info "Endpoints:"
info "  Argo CD: https://${ARGOCD_HOST}"
info ""
info "Authentication:"
info "  SSO via Dex: ${DEX_HOST}"
info "  GitHub organization: $(provision::yaml_get "$ENVS_ROOT/${ENV_NAME}/secrets.plain/github-oauth-credentials.yaml" .stringData.githubOrg)"
info ""
info "Argo CD Resources:"
info "  ✓ AppProject: ${ENV_NAME}"
info "  ✓ Repository: ${REPO_URL}"
info "  ✓ Root Application: ${ENV_NAME}-root"
info "    Path: envs/${ENV_NAME}/apps"
info ""
info "GitHub Webhook (for instant sync on push):"
info "  Webhook URL: https://${ARGOCD_HOST}/api/webhook"
info "  Content type: application/json"
info "  Secret: kubectl -n ${NAMESPACE_ARGOCD} get secret argocd-secret -o jsonpath='{.data.webhook\\.github\\.secret}' | base64 -d"
info "  Events: Just the push event"
info ""
info "Sync Behavior:"
info "  ✓ Webhook triggers instant sync on git push"
info "  ✓ Manual changes persist until next git sync (selfHeal disabled)"
info "  ✓ Pruning enabled (deleted resources are removed)"
info ""
info "Next steps:"
info "  1. Access Argo CD: https://${ARGOCD_HOST}"
info "  2. Login with GitHub SSO"
info "  3. Configure GitHub webhook in repo Settings > Webhooks"
info "  4. Root application will auto-sync apps from envs/${ENV_NAME}/apps"
info ""
if [[ "$ARGOCD_ADMIN_ENABLED" == "true" ]]; then
  info "Built-in admin account: ENABLED (ARGOCD_ADMIN_ENABLED=true). Initial password, if not yet changed:"
  info "  kubectl -n ${NAMESPACE_ARGOCD} get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d"
else
  info "Built-in admin account: disabled - log in with Dex SSO. Break-glass, when SSO is down:"
  info "  1. ARGOCD_ADMIN_ENABLED=true tools/k3s/argocd.sh ${ENV_NAME}"
  info "  2. kubectl -n ${NAMESPACE_ARGOCD} patch secret argocd-secret --type merge -p \\"
  info "       '{\"stringData\":{\"admin.password\":\"<bcrypt from: argocd account bcrypt --password ...>\",\"admin.passwordMtime\":\"<date -u +%FT%TZ>\"}}'"
  info "  3. Re-run without ARGOCD_ADMIN_ENABLED afterwards to switch it off again."
fi
info ""
[[ "$DEX_READY" == true ]] || provision::warn_dex_not_ready "$NAMESPACE_SSO"
